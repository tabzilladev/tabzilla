# Plan: Host `ASWebAuthenticationSession` and delegate the auth flow to Chrome

Status: Not started. Speculative — gated by a spike (Workstream A).
Date: 2026-07-09

## Problem

Some Mac apps (notably **Claude Desktop**) start SSO logins via Apple's
`ASWebAuthenticationSession` (the *"'Claude' Wants to Use 'api.workos.com' to Sign
In"* system sheet) instead of `-[NSWorkspace open:]`. That API does **not** consult
Launch Services and never sends Tabzilla the URL. Instead, on macOS it routes the
auth session to the **user's default web browser — but only if that browser declares
the Info.plist capability key**:

```
ASWebAuthenticationSessionWebBrowserSupportCapabilities = {
    IsSupported = true;
    CallbackURLMatchingIsSupported = true;
    EphemeralBrowserSessionIsSupported = true;
}
```

Verified on this machine: **Chrome, Chrome Beta, and Safari all declare it; Tabzilla
declares nothing.** So when Tabzilla is the default `http`/`https` handler, macOS finds
no capable default browser and **falls back to Safari**. For Airbnb SSO this is fatal:
the login runs in Safari's cookie jar / WebKit context, which has no Tuxedo device-trust
cert, so `tuxedo.airbnb.biz` returns *"your device or browser is not recognized"* and
login fails.

Current workaround: manually switch the default browser to Chrome in System Settings,
log in to Claude, then switch back to Tabzilla. When Chrome is default, macOS routes the
`ASWebAuthenticationSession` to real Chrome (using the real, Tuxedo-trusted profile) and
login succeeds. This is tedious and defeats the point of running Tabzilla as the default
handler.

### Why the trivial fix does not work

Simply adding the `...WebBrowserSupportCapabilities` key to Tabzilla's `Info.plist` makes
macOS route the session **to Tabzilla** — but the OS then expects *Tabzilla itself* to
render the auth flow via the `ASWebAuthenticationSessionWebBrowserSessionHandling`
protocol. The naive implementation (host a `WKWebView`) has its **own** cookie store,
distinct from Chrome's, so Tuxedo would reject it exactly as it rejects Safari. The device
trust lives in the **real Chrome profile**; only Chrome-as-host reuses it.

So the capability key is necessary but not sufficient. The interesting idea in this plan
is: **claim the capability, but delegate the actual browsing to real Chrome** (which
Tabzilla already drives via Scripting Bridge), then capture the `claude://…` callback and
hand it back to the OS. If it works, Claude logins "just work" with Tabzilla as default,
zero prompts, using the trusted Chrome profile.

> ⚠️ This is a **speculative** plan. The load-bearing assumption (that we can observe the
> custom-scheme callback URL from a Chrome tab, or intercept it, before Chrome swallows it)
> is unproven. Workstream A is a spike to kill or confirm the idea *before* any real build.

## Background: how the browser-side of ASWebAuth works

When an app calls `-[ASWebAuthenticationSession start]` with a callback scheme (here Claude
passes `"claude"`, i.e. `claude://` — confirmed by decompiling
`Claude.app/.../@ant/claude-native/claude-native-binding.node`, which calls
`AuthRequest.start(url, "claude", nativeWindowHandle)`), macOS:

1. Finds the default `http`/`https` handler.
2. Checks that app's `ASWebAuthenticationSessionWebBrowserSupportCapabilities`.
3. If capable, launches/activates it and delivers the request via the
   **`ASWebAuthenticationSessionWebBrowserSessionHandling`** protocol
   (`AuthenticationServices`), giving the browser an
   `ASWebAuthenticationSessionRequest` with:
   - `.url` — the authorization URL to load
   - `.callbackURLScheme` — e.g. `claude`
   - `.shouldUseEphemeralSession` — honor or ignore existing cookies
   - `.uuid` — correlation id
4. The browser is expected to open a browsing surface, load `.url`, and when navigation
   hits a URL whose scheme == `.callbackURLScheme`, call
   `-[ASWebAuthenticationSessionRequest completeWithCallbackURL:]`
   (or `completeWithError:` on cancel). AppKit hands that back to the originating app's
   completion handler.

Apple designed this protocol specifically so third-party browsers (Chrome, Firefox, etc.)
can host web-auth. Chrome/Firefox implement it *internally* against their own engines. Our
twist: implement the protocol in Tabzilla, but **use real Chrome as the rendering surface**
so we inherit its cookies/device trust.

**Note — you cannot delegate the protocol itself to Chrome.** The session handler is a
single in-process object registered via
`ASWebAuthenticationSessionWebBrowserSessionManager.shared.sessionHandler`; there is no OS
primitive to forward an `ASWebAuthenticationSessionRequest` to another app. If you want
*Chrome* to receive the request from the OS, Chrome must be the default browser. So the
delegation is necessarily **app-level**: Tabzilla stays the registered handler and drives
Chrome. What's negotiable is only what Tabzilla does with the eventual `claude://` callback
— and the **preferred** design (Workstream A0) is to do *nothing* with it and let it flow
to Claude Desktop directly, rather than capturing/bridging it.

Key references:
- `ASWebAuthenticationSessionWebBrowserSessionHandling` (the app-side protocol)
- `ASWebAuthenticationSessionRequest`
- `ASWebAuthenticationSessionWebBrowserSessionManager.sharedManager.sessionHandler`
- Info.plist: `ASWebAuthenticationSessionWebBrowserSupportCapabilities`

## Goals

- With Tabzilla as the default `http`/`https` handler, complete a Claude Desktop SSO login
  **without** switching the default browser and **without** landing in Safari.
- Reuse the **real Chrome profile** so Airbnb Tuxedo device trust is satisfied.
- No new per-login prompts beyond the initial system "Wants to Use … to Sign In" sheet
  (which now shows the Tabzilla / Chrome icon instead of Safari).
- Degrade safely: if anything in the delegated flow fails, fall back to opening the auth
  URL in Chrome the normal way (best effort) or surface an actionable error — never hang
  the caller.

## Non-goals

- Becoming a general-purpose web browser or rendering pages in-process.
- Supporting ephemeral sessions faithfully (we can't easily give Chrome a throwaway cookie
  jar; see risks). Initial target is the non-ephemeral case Claude/WorkOS uses.
- Firefox/Arc/other engines as the delegated surface. Chrome only (matches Tabzilla's
  existing `ChromeController` scope). Others fall back.
- Fixing this for apps that use `-[NSWorkspace open:]` for login (those already route
  through Tabzilla today).

## Design

### Workstream A — Spike: how does the `claude://` callback get home? (DO FIRST)

All strategies share the same first two steps — Tabzilla receives the
`ASWebAuthenticationSessionRequest` and opens `request.url` in **real Chrome** (real
profile → Tuxedo device trust satisfied). They differ only in **who catches the final
`claude://…?code=…` redirect and what they do with it.** Spike them in the order below;
the first that works wins because it is strictly less code and less blast radius.

**Key structural fact (verified in Claude's bundle):** the function Claude runs on the
ASWebAuth completion, `vqe(p.callbackUrl, …)`, **is the same `claudeURLHandler`** wired to
Claude's `claude://` deep-link registration — it dispatches on `Ng.Login` /
`sso-callback` / `magic-link` and reads `code`/params straight off the URL. The PKCE
`code_verifier` is persisted module-side (`saveCodeVerifier`), **not** trapped in the
session closure. So a `claude://…` arriving as a plain Launch Services deep link goes
through the *same* processing as one arriving via session completion — which is what makes
A0 plausible. `claude:` is owned by `com.anthropic.claudefordesktop` (verified
`LSHandlerRoleAll`).

#### A0 — Passive handoff (PREFERRED: least code, no interception)

Open the auth URL in Chrome and then do **nothing** with the callback. Chrome sees the
`claude://…` redirect as an unknown scheme, hands it to Launch Services, LS routes it to
its owner (Claude Desktop), and **Claude finishes login on its own deep-link path** — the
same `vqe`/`claudeURLHandler` code. Tabzilla never registers a `claude:` handler, never
polls, never calls `completeWithCallbackURL:`.

- Pro: trivial — declare the capability, register a handler that just opens the URL in
  Chrome, done. No callback capture anywhere.
- **Open bet #1 (the whole go/no-go):** does macOS let `claude://` reach Launch Services
  *while Claude's ASWebAuth session is live*? The OS may reserve the callback scheme for
  the active session (to prevent scheme leakage) and try to funnel the callback back
  through the session handler (= Tabzilla, who isn't watching) instead of LS. If it
  reserves, A0 fails and we need A2. If it only reserves for its *own* Safari-hosted
  sessions and leaves third-party-hosted sessions to normal LS routing, A0 works.
- **Open bet #2 (the dangling session):** if Tabzilla never calls `completeWithCallbackURL:`
  nor `completeWithError:`, the request sits uncompleted. Check: does the system consent
  sheet auto-dismiss once Chrome navigates away? Does Claude's `await wk.start()` hang and
  spin forever? (Claude clears a stale `wk` on the *next* attempt — `wk && (wk.cancel(),
  wk=null)` — so it self-heals across attempts, but the current attempt's UX may be a
  spinner that never resolves.) **Mitigation (hybrid A0):** after Chrome navigates to the
  callback (or a short timeout), have Tabzilla call `completeWithError(.canceledLogin)`
  purely to dismiss the sheet — login already happened via the deep link, so the session
  completion is cosmetic. Verify empirically that a late `completeWithError` doesn't
  *undo* or race the deep-link login.

#### A2 — Temporary `claude:` scheme claim (FALLBACK if A0's deep link doesn't complete login)

Only needed if the spike shows Claude requires the *session* to complete (not just the deep
link), or that the callback doesn't naturally reach Claude. Before opening Chrome, Tabzilla
transiently claims the `claude:` scheme
(`LSSetDefaultHandlerForURLScheme("claude", "dev.tabzilla.tabzilla")`, saving the prior
owner). Chrome's redirect → LS → **Tabzilla's existing `handleGetURLEvent`** receives the
callback URL → match by `request.uuid` → `request.completeWithCallbackURL(url)` → AppKit
delivers it back through Claude's session completion (the `p.callbackUrl` → `vqe` path).
Then **restore** `claude:` to `com.anthropic.claudefordesktop`.

- **Risk — race window:** between claim and restore, *any* `claude://` link system-wide is
  misrouted to Tabzilla. If Tabzilla crashes mid-flow, Claude's scheme stays hijacked until
  manually restored, silently breaking Claude's own deep links. The claim/restore must be
  crash-safe (restore on launch if a sentinel shows we were mid-session).
- **Risk — registration latency:** `LSSetDefaultHandlerForURLScheme` may not take effect
  synchronously; the redirect can fire before the new handler is live and reach Claude
  anyway — i.e. A2 can nondeterministically *degrade into* A0.
- Note A0 and A2 fail under **opposite** OS behaviors (A0 needs LS routing to Claude; A2
  needs the callback to come to the session handler / claimed scheme), so mapping both is
  what lets the spike branch correctly.

#### A3 — Observe the Chrome tab (poll / CDP) — LAST RESORT

Only if both A0 and A2 fail. Either poll the auth window's active-tab `URL` via Scripting
Bridge for `^claude:` (**risk:** Chrome likely navigates away to the scheme rather than
leaving `claude://…` visible, so the poll may only ever see the last `https` URL), or drive
Chrome over `--remote-debugging-port` / CDP and watch navigations for the `claude:` scheme
(**risk:** needs a debugging-port flag, so it won't attach to the user's already-running
trusted Chrome — conflicts with the reuse-the-real-profile goal). Both are more code and
more fragile than A0/A2; documented for completeness.

**Exit criteria for A:** a runnable proof (ObjC/Swift throwaway, like the 0001 spike) that,
starting from a real WorkOS auth URL rendered in real Chrome, **Claude Desktop reaches a
logged-in state** with Tabzilla as default browser — via A0 if possible, else A2. If none
of A0/A2/A3 works, **stop** — Option B is not viable and we fall back to a plan-0004-style
default-browser-swap helper (Option A from the investigation).

### Workstream B — Declare the capability + minimal session handler

Once A proves a callback strategy (A0 preferred) gets Claude logged in:

- Add to `Sources/Resources/Info.plist`:
  ```xml
  <key>ASWebAuthenticationSessionWebBrowserSupportCapabilities</key>
  <dict>
      <key>IsSupported</key><true/>
      <key>CallbackURLMatchingIsSupported</key><true/>
      <key>EphemeralBrowserSessionIsSupported</key><false/>
  </dict>
  ```
  (`EphemeralBrowserSessionIsSupported=false` until/unless we solve ephemeral; see risks.)
- Link `AuthenticationServices.framework` (Xcode target; SPM target is tests-only so no
  `Package.swift` change needed, but keep the new file SPM-excluded like the other
  app-only sources).
- In `applicationDidFinishLaunching` (daemon mode only), set
  `ASWebAuthenticationSessionWebBrowserSessionManager.shared.sessionHandler` to a new
  `AuthSessionHandler` conforming to `ASWebAuthenticationSessionWebBrowserSessionHandling`:
  - `beginHandlingWebAuthenticationSessionRequest(_:)` → start a delegated Chrome flow
    (Workstream C), keyed by `request.uuid`.
  - `cancelWebAuthenticationSessionRequest(_:)` → tear down that flow, close the Chrome
    window if we own it.

### Workstream C — Delegate rendering to Chrome + handle the callback

Wire whichever strategy A proved. **A0 (preferred):**

- On `beginHandling…`:
  1. Create/track a session record `{uuid, request, chromeWindowId?}`.
  2. Open `request.url` in a **dedicated Chrome window** via `ChromeController`
     (a fresh givenName like `Tabzilla-Auth-<uuid>` so we can find/close it), in the
     **real default profile** (no `--user-data-dir`, so cookies/device trust apply).
  3. Do **not** touch the callback — Chrome's `claude://` redirect flows through Launch
     Services to Claude Desktop, which completes login on its own deep-link path.
  4. (Hybrid, only if bet #2 requires it) after the Chrome tab reaches the callback or a
     short timeout, call `request.completeWithError(.canceledLogin)` *purely to dismiss the
     system sheet* — login already happened via the deep link. Verify a late
     `completeWithError` doesn't race/undo the deep-link login before enabling this.
  5. Close the auth window and clear the session record.

**A2 (fallback, only if A0 leaves login incomplete):** additionally claim/restore the
`claude:` scheme around the flow and, on the callback arriving at `handleGetURLEvent`,
match by `uuid` and call `request.completeWithCallbackURL(url)`. **A3 (last resort):** run
the poll/CDP capture and complete the same way.

- Common: on user-cancel / window closed / timeout → `request.completeWithError(…)`
  (`ASWebAuthenticationSessionError.canceledLogin`).
- Concurrency: keep a `[UUID: Session]` map on the main actor (auth is user-driven and
  serial in practice, but don't assume singleton).
- Reuse the existing `ChromeProcessLocator` work (0001) so we target the **real** Chrome
  instance, not a stray Playwright/automation instance.

### Workstream D — Fallbacks & diagnostics

- If Chrome is not installed / not resolvable, or the flow times out, call
  `completeWithError:` and *also* best-effort `NSWorkspace.open` the auth URL in Chrome so
  the user can finish manually. Never leave the caller hanging.
- Extend `tabz doctor` to report: whether Tabzilla is the default browser, whether the
  capability key is present in the *running* bundle, and whether `AuthenticationServices`
  registration succeeded. This is the natural place to warn "ASWebAuth hosting requires a
  signed build registered with Launch Services."
- Rich `os_log` around begin/open-in-chrome/complete/cancel with the `uuid` for debugging.

## Affected files

| File | Change |
|------|--------|
| `Sources/Resources/Info.plist` | Add `ASWebAuthenticationSessionWebBrowserSupportCapabilities` dict. |
| `Sources/AuthSessionHandler.swift` (new) | `ASWebAuthenticationSessionWebBrowserSessionHandling` conformer; owns the `[UUID: Session]` map; begin/cancel; opens `request.url` in Chrome. A0: does nothing with the callback (optional cosmetic `completeWithError:` to dismiss the sheet). A2/A3 only: `completeWithCallbackURL:` once the callback is captured. SPM-excluded. |
| `Sources/ChromeController.{h,m}` | Add helpers as needed: open in a named auth window in the default profile, and close a window by givenName. (Polling/active-tab-URL read only if A3.) |
| `Sources/TabzillaApp.swift` | In `applicationDidFinishLaunching` (daemon branch only), install `ASWebAuthenticationSessionWebBrowserSessionManager.shared.sessionHandler`. **A2 only:** add crash-safe transient `claude:` scheme claim/restore (sentinel-based restore-on-launch) and route the callback from the existing `handleGetURLEvent` into `AuthSessionHandler`. |
| `Sources/Doctor.swift` | Add ASWebAuth-hosting status checks (Workstream D). |
| Xcode target (`project.pbxproj`) | Link `AuthenticationServices.framework`; add new source file. |
| `README.md` / `DEVELOPMENT.md` | Document that Tabzilla can host SSO logins for apps that use ASWebAuth, the Chrome-profile requirement, and known limits (ephemeral, signing). |

## Testing

- **Spike (A):** manual — trigger a real Claude Desktop login with Tabzilla as default and
  confirm **Claude reaches a logged-in state** (via A0 if the `claude://` deep link
  completes login on its own; else A2). This is the go/no-go. Observe both bets: does
  `claude://` reach Launch Services while the session is live (#1), and what happens to the
  uncompleted session / consent sheet (#2).
- **Unit:** `AuthSessionHandler` session bookkeeping (begin adds, complete/cancel removes,
  unknown uuid is a no-op) with `ChromeController` and the request stubbed behind a small
  protocol. Follow the existing pure-core/side-effect split (cf. `RouteResolver`/`Executor`).
- **Integration (manual):** full Claude login end-to-end; verify the system sheet shows the
  Tabzilla/Chrome icon (not Safari), login completes, the consent sheet dismisses, and the
  auth Chrome window is cleaned up. Re-verify the fallback path by forcing failure.
- **Regression:** normal URL routing unaffected; `tabz doctor` still green;
  `make build`/`lint`/`format-check`.

## Open questions / risks

1. **Does `claude://` reach Launch Services while the session is live? (the whole
   ballgame, A0's bet #1).** If macOS reserves the callback scheme for the active
   third-party-hosted session, the deep link never reaches Claude and A0 fails → fall to A2.
   If instead it routes normally to LS → Claude, A0 works. Unknowable without the spike.
2. **The dangling uncompleted session (A0's bet #2).** Not calling `completeWith…` may hang
   `await wk.start()` / leave the consent sheet up. Mitigation: cosmetic
   `completeWithError(.canceledLogin)` after the deep link fires — but verify it doesn't
   race/undo the login.
3. **Stealing the `claude:` scheme (A2 fallback)** races with Claude Desktop's own deep-link
   handler and must be crash-safe (restore-on-launch sentinel). High blast radius — a
   botched restore could break Claude's other deep links; registration latency can make it
   silently degrade into A0.
4. **Code signing / Launch Services registration.** ASWebAuth browser hosting may require a
   properly signed, LS-registered app; ad-hoc/dev builds might not be offered the session at
   all. Confirm early — could gate the spike itself.
5. **Ephemeral sessions.** We can't easily give real Chrome a throwaway cookie jar, so we
   declare `EphemeralBrowserSessionIsSupported=false`. Verify WorkOS/Claude don't *require*
   ephemeral (they appear not to). If an app requests ephemeral and we can't honor it,
   error out rather than silently using the persistent profile.
6. **Right Chrome instance/profile.** Must reuse the *real* trusted profile. Leans on the
   0001 instance-targeting work; a wrong-instance/wrong-profile window would reproduce the
   Safari failure (untrusted cookie jar).
7. **We become the default for *all* ASWebAuth logins**, not just Claude, once the
   capability is declared. Any other app using ASWebAuth would now be delegated to Chrome
   via Tabzilla. Probably fine (Chrome is trusted broadly) but it widens scope; the fallback
   path must be solid for apps/URLs we don't recognize. (A0's passivity actually helps here:
   for an unrecognized app we can just open the URL in Chrome and let its own callback route.)
8. **macOS version drift.** The `...WebBrowserSessionHandling` protocol details have shifted
   across releases; pin behavior to the current `LSMinimumSystemVersion` (macOS 13+) and
   re-verify on the user's actual OS (Darwin 25 / macOS "26"-era).

## Recommended sequencing

1. **A — spike, trying A0 first** (go/no-go). Nothing else is worth building until Claude
   reaches a logged-in state. Confirm signing/LS-registration requirements as part of the
   spike. Only reach for A2/A3 if A0's deep link doesn't complete login.
2. **B — declare capability + install a minimal session handler** that just logs the
   incoming `ASWebAuthenticationSessionRequest` (prove macOS offers us the session at all).
3. **C — wire the Chrome delegation** using the strategy proven in A (A0: open-and-let-go;
   A2/A3: capture + `completeWithCallbackURL:`).
4. **D — fallbacks + `tabz doctor` checks + docs.**

If A fails, pivot to the lightweight **default-browser-swap helper** (Option A from the
investigation: a `tabz` subcommand that flips the default handler to Chrome, launches
Claude, and restores Tabzilla) and file the Anthropic feature request (Option C: a "use
system browser for sign-in" setting, which their code already has a fallback branch for).
