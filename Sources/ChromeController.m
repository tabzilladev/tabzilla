//
//  ChromeController.m
//  Tabzilla
//
//  Chrome browser control via Scripting Bridge
//

#import "ChromeController.h"
#import "Chrome.h"
#import "ChromeProcessLocator.h"
#import <ScriptingBridge/ScriptingBridge.h>
#import <os/log.h>

static os_log_t ChromeLogger(void) {
    static os_log_t log;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{ log = os_log_create("dev.tabzilla.Tabzilla", "chrome"); });
    return log;
}

NSErrorDomain const TabzillaErrorDomain = @"dev.tabzilla.Tabzilla";

static NSArray<NSString *> *TabTitles(SBElementArray<ChromeTab *> *tabs) {
    @try {
        return [tabs valueForKey:@"title"];
    } @catch (NSException *exception) {
        if (![exception.name isEqualToString:NSUndefinedKeyException]) {
            @throw;
        }
        // Newer Chrome versions expose the same scripting property as "name".
        return [tabs valueForKey:@"name"];
    }
}

@implementation ChromeTabInfo
@end

@implementation ChromeController

+ (instancetype)shared {
    static ChromeController *instance = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{ instance = [[ChromeController alloc] init]; });
    return instance;
}

- (nullable ChromeApplication *)chromeAppForBundleId:(NSString *)bundleId {
    // Prefer addressing a specific PID: when an automation Chrome (--user-data-dir) runs
    // alongside the user's normal Chrome, bundle-id targeting resolves to an arbitrary
    // one. The locator picks the intended instance and returns 0 when it can't decide, in
    // which case we keep the original bundle-id behavior.
    pid_t pid = [ChromeProcessLocator resolvePIDForBundleId:bundleId preferredUserDataDir:nil];
    if (pid > 0) {
        return (ChromeApplication *)[SBApplication applicationWithProcessIdentifier:pid];
    }
    return (ChromeApplication *)[SBApplication applicationWithBundleIdentifier:bundleId];
}

// "Find-or-create" path: searches for an existing window by name and creates one if not found.
// This is intentionally asymmetric with openURL:inWindowWithId:bundleId:error:, which expects
// the window to already exist and returns an error if not found.
- (BOOL)openURL:(NSString *)urlString
       inWindow:(NSString *)windowName
       bundleId:(NSString *)bundleId
          error:(NSError **)error {
    ChromeApplication *chrome = [self chromeAppForBundleId:bundleId];
    if (!chrome) {
        if (error) {
            *error = [NSError errorWithDomain:TabzillaErrorDomain
                                         code:1
                                     userInfo:@{NSLocalizedDescriptionKey : @"Chrome not available"}];
        }
        return NO;
    }

    // Find existing window with matching givenName (case-insensitive exact match)
    // Store the window ID since Scripting Bridge proxies can be unstable
    NSString *targetWindowId = nil;

    for (ChromeWindow *window in chrome.windows) {
        NSString *givenName = window.givenName;
        BOOL hasGivenName = (givenName != nil && givenName.length > 0);
        if (hasGivenName && [givenName caseInsensitiveCompare:windowName] == NSOrderedSame) {
            targetWindowId = [window id];
            break;
        }
    }

    if (targetWindowId) {
        // Get window directly by ID using SBObject's objectWithID:
        // This gives us a stable reference (iterating windows array gives unstable proxies)
        ChromeWindow *targetWindow = (ChromeWindow *)[[chrome windows] objectWithID:targetWindowId];

        // Bring window to front and activate Chrome
        [targetWindow setIndex:1];
        [chrome activate];

        // Create new tab in target window
        @try {
            ChromeTab *newTab = [[[chrome classForScriptingClass:@"tab"] alloc] init];
            [[targetWindow tabs] addObject:newTab];
            [newTab setURL:urlString];
        } @catch (NSException *exception) {
            if (error) {
                *error = [NSError
                    errorWithDomain:TabzillaErrorDomain
                               code:3
                           userInfo:@{NSLocalizedDescriptionKey : exception.reason ?: @"Scripting Bridge error"}];
            }
            return NO;
        }
    } else {
        // No matching window - create new one
        @try {
            ChromeWindow *newWindow = [[[chrome classForScriptingClass:@"window"] alloc] init];
            [chrome.windows addObject:newWindow];
            newWindow.givenName = windowName;

            // Set URL on the default tab
            ChromeTab *activeTab = newWindow.activeTab;
            activeTab.URL = urlString;
        } @catch (NSException *exception) {
            if (error) {
                *error = [NSError
                    errorWithDomain:TabzillaErrorDomain
                               code:3
                           userInfo:@{NSLocalizedDescriptionKey : exception.reason ?: @"Scripting Bridge error"}];
            }
            return NO;
        }

        [chrome activate];
    }

    return YES;
}

- (BOOL)openURL:(NSString *)urlString
    inWindowWithId:(NSString *)windowId
          bundleId:(NSString *)bundleId
             error:(NSError **)error {
    ChromeApplication *chrome = [self chromeAppForBundleId:bundleId];
    if (!chrome) {
        if (error) {
            *error = [NSError errorWithDomain:TabzillaErrorDomain
                                         code:1
                                     userInfo:@{NSLocalizedDescriptionKey : @"Chrome not available"}];
        }
        return NO;
    }

    // Get window by ID for stable reference
    ChromeWindow *targetWindow = (ChromeWindow *)[[chrome windows] objectWithID:windowId];
    if (!targetWindow) {
        if (error) {
            *error = [NSError errorWithDomain:TabzillaErrorDomain
                                         code:2
                                     userInfo:@{NSLocalizedDescriptionKey : @"Window not found"}];
        }
        return NO;
    }

    // Bring window to front and activate Chrome
    [targetWindow setIndex:1];
    [chrome activate];

    // Create new tab in target window
    @try {
        ChromeTab *newTab = [[[chrome classForScriptingClass:@"tab"] alloc] init];
        [[targetWindow tabs] addObject:newTab];
        [newTab setURL:urlString];
    } @catch (NSException *exception) {
        if (error) {
            *error =
                [NSError errorWithDomain:TabzillaErrorDomain
                                    code:3
                                userInfo:@{NSLocalizedDescriptionKey : exception.reason ?: @"Scripting Bridge error"}];
        }
        return NO;
    }

    return YES;
}

- (nullable NSArray<ChromeTabInfo *> *)getAllTabsForBundleId:(NSString *)bundleId {
    ChromeApplication *chrome = [self chromeAppForBundleId:bundleId];
    if (!chrome)
        return nil;

    // Check if browser is running
    if (![chrome isRunning])
        return @[];

    NSMutableArray<ChromeTabInfo *> *allTabs = [NSMutableArray array];

    // Batch fetch window properties (1 IPC call per property across all windows)
    SBElementArray<ChromeWindow *> *windows = chrome.windows;
    NSArray *windowIds = [windows valueForKey:@"id"];
    NSArray *windowNames = [windows valueForKey:@"givenName"];

    // For each window, batch fetch tab properties (2 IPC calls per window)
    NSInteger windowIndex = 0;
    for (ChromeWindow *window in windows) {
        NSString *windowId = windowIds[windowIndex];
        NSString *windowName = windowNames[windowIndex];
        if ([windowName isEqual:[NSNull null]])
            windowName = @"";

        SBElementArray<ChromeTab *> *tabs = window.tabs;
        NSArray *tabIds = [tabs valueForKey:@"id"];
        NSArray *tabURLs = [tabs valueForKey:@"URL"];

        for (NSInteger tabIndex = 0; tabIndex < tabIds.count; tabIndex++) {
            ChromeTabInfo *info = [[ChromeTabInfo alloc] init];
            info.windowId = windowId;
            info.tabId = tabIds[tabIndex];
            info.tabIndex = tabIndex + 1;  // 1-based for activeTabIndex
            info.windowName = windowName;
            NSString *url = tabURLs[tabIndex];
            info.tabURL = [url isEqual:[NSNull null]] ? @"" : url;
            [allTabs addObject:info];
        }
        windowIndex++;
    }

    return allTabs;
}

- (nullable ChromeTabInfo *)findTabMatchingPattern:(NSString *)pattern
                                   preferredWindow:(nullable NSString *)preferredWindow
                                          bundleId:(NSString *)bundleId
                                      fromTabCache:(nullable NSArray<ChromeTabInfo *> *)cachedTabs {
    NSError *regexError = nil;
    NSRegularExpression *regex = [NSRegularExpression regularExpressionWithPattern:pattern options:0 error:&regexError];
    if (regexError) {
        os_log_error(ChromeLogger(), "ChromeController: Invalid regex pattern: %{private}@", pattern);
        return nil;
    }

    // Use cached tabs if provided, otherwise fetch fresh
    NSArray<ChromeTabInfo *> *tabs = cachedTabs ?: [self getAllTabsForBundleId:bundleId];
    if (!tabs)
        return nil;

    // Early termination optimization: if preferredWindow is specified,
    // search that window first and return immediately on match
    if (preferredWindow && preferredWindow.length > 0) {
        for (ChromeTabInfo *info in tabs) {
            if ([info.windowName caseInsensitiveCompare:preferredWindow] == NSOrderedSame) {
                NSRange range = NSMakeRange(0, info.tabURL.length);
                if ([regex firstMatchInString:info.tabURL options:0 range:range]) {
                    return info;
                }
            }
        }
    }

    // Search all tabs for first match (skip preferred window tabs already searched above)
    for (ChromeTabInfo *info in tabs) {
        if (preferredWindow && preferredWindow.length > 0 &&
            [info.windowName caseInsensitiveCompare:preferredWindow] == NSOrderedSame) {
            continue;
        }
        NSRange range = NSMakeRange(0, info.tabURL.length);
        if ([regex firstMatchInString:info.tabURL options:0 range:range]) {
            return info;
        }
    }

    return nil;
}

- (void)focusTabWithWindowId:(NSString *)windowId tabIndex:(NSInteger)tabIndex bundleId:(NSString *)bundleId {
    pid_t pid = [ChromeProcessLocator resolvePIDForBundleId:bundleId preferredUserDataDir:nil];
    ChromeApplication *chrome = pid > 0 ? (ChromeApplication *)[SBApplication applicationWithProcessIdentifier:pid]
                                        : (ChromeApplication *)[SBApplication applicationWithBundleIdentifier:bundleId];
    if (!chrome)
        return;

    // Get window by ID for stable reference
    ChromeWindow *window = (ChromeWindow *)[[chrome windows] objectWithID:windowId];
    if (!window)
        return;

    // Set active tab and bring window to front
    [window setActiveTabIndex:tabIndex];
    [window setIndex:1];

    NSRunningApplication *target = [NSRunningApplication runningApplicationWithProcessIdentifier:pid];
    NSURL *applicationURL = target.bundleURL;
    if (!NSApp || !applicationURL ||
        [NSRunningApplication runningApplicationsWithBundleIdentifier:bundleId].count != 1) {
        [chrome activate];
        return;
    }

    NSWorkspace *workspace = NSWorkspace.sharedWorkspace;
    NSWorkspaceOpenConfiguration *configuration = [NSWorkspaceOpenConfiguration configuration];
    configuration.activates = YES;
    configuration.createsNewApplicationInstance = NO;
    configuration.addsToRecentItems = NO;
    configuration.promptsUserIfNeeded = NO;
    os_log_info(
        ChromeLogger(), "Requesting Chrome activation for PID %d, window %{public}@, foreground PID %d", pid, windowId,
        workspace.frontmostApplication.processIdentifier);
    [workspace openApplicationAtURL:applicationURL
                      configuration:configuration
                  completionHandler:^(NSRunningApplication *application, NSError *error) {
                      if (error) {
                          os_log_error(ChromeLogger(), "Chrome activation request failed: %{private}@", error);
                          return;
                      }
                      os_log_info(
                          ChromeLogger(), "Chrome activation requested PID %d, returned PID %d, foreground PID %d", pid,
                          application.processIdentifier, workspace.frontmostApplication.processIdentifier);
                  }];
}

- (void)navigateTabWithWindowId:(NSString *)windowId
                          tabId:(NSString *)tabId
                          toURL:(NSString *)urlString
                       bundleId:(NSString *)bundleId {
    ChromeApplication *chrome = [self chromeAppForBundleId:bundleId];
    if (!chrome)
        return;

    // Get window by ID for stable reference
    ChromeWindow *window = (ChromeWindow *)[[chrome windows] objectWithID:windowId];
    if (!window)
        return;

    // Get tab by ID for stable reference
    ChromeTab *tab = (ChromeTab *)[[window tabs] objectWithID:tabId];
    if (!tab)
        return;

    [tab setURL:urlString];
}

- (nullable NSArray<NSDictionary *> *)getAllWindowsForBundleId:(NSString *)bundleId {
    ChromeApplication *chrome = [self chromeAppForBundleId:bundleId];
    if (!chrome)
        return nil;

    // Check if browser is running
    if (![chrome isRunning])
        return @[];

    NSMutableArray<NSDictionary *> *result = [NSMutableArray array];

    // Batch fetch window properties (1 IPC call per property across all windows)
    SBElementArray<ChromeWindow *> *windows = chrome.windows;
    NSArray *windowIds = [windows valueForKey:@"id"];
    NSArray *givenNames = [windows valueForKey:@"givenName"];
    NSArray *activeTabIndices = [windows valueForKey:@"activeTabIndex"];
    if (windowIds.count != givenNames.count || windowIds.count != activeTabIndices.count) {
        // Chrome may open or close a window between the property requests.
        return nil;
    }

    NSInteger windowIndex = 0;
    for (ChromeWindow *window in windows) {
        if (windowIndex >= windowIds.count) {
            return nil;
        }
        NSString *windowId = windowIds[windowIndex];
        NSString *givenName = givenNames[windowIndex];
        if ([givenName isEqual:[NSNull null]])
            givenName = @"";
        NSInteger activeTabIdx = [activeTabIndices[windowIndex] integerValue];

        // Batch fetch all tab properties for this window
        SBElementArray<ChromeTab *> *tabsArray = window.tabs;
        NSArray *tabIds = [tabsArray valueForKey:@"id"];
        NSArray *tabURLs = [tabsArray valueForKey:@"URL"];
        NSArray *tabTitles = TabTitles(tabsArray);
        if (tabIds.count != tabURLs.count || tabIds.count != tabTitles.count) {
            // Avoid pairing properties from different tabs when the list changes mid-read.
            return nil;
        }

        NSMutableArray<NSDictionary *> *tabs = [NSMutableArray array];
        for (NSInteger tabIndex = 0; tabIndex < tabIds.count; tabIndex++) {
            NSString *tabId = tabIds[tabIndex];
            NSString *tabURL = tabURLs[tabIndex];
            NSString *tabTitle = tabTitles[tabIndex];
            if ([tabURL isEqual:[NSNull null]])
                tabURL = @"";
            if ([tabTitle isEqual:[NSNull null]])
                tabTitle = @"";
            BOOL isActive = (tabIndex + 1 == activeTabIdx);

            [tabs addObject:@{
                @"id" : tabId ?: @"",
                @"index" : @(tabIndex + 1),
                @"url" : tabURL,
                @"title" : tabTitle,
                @"active" : @(isActive)
            }];
        }

        [result addObject:@{
            @"id" : windowId ?: @"",
            @"givenName" : givenName,
            @"tabCount" : @(tabs.count),
            @"tabs" : tabs
        }];
        windowIndex++;
    }

    return windowIndex == windowIds.count ? result : nil;
}

@end
