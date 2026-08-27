# Firefox support: implementation plan

## Status

**Planning only — nothing below is implemented.** This doc exists so the
work is scoped and the open risks are named before anyone starts writing
`src/FirefoxRemote.cs`. See `CLAUDE.md`'s "Browser support" note for the
one-paragraph summary and how this fits the rest of the architecture.

## TL;DR

Aerogel's browser launch/attach code (`src/Platform.cs`,
`src/LaunchBrowser.cs`, `src/RemoteDebugging.cs`, the vendored
`cdp/`) is Chrome-DevTools-Protocol-specific end to end — browser discovery,
launch flags, and the attach/inject handshake all assume a Chromium-family
binary. Firefox removed CDP support entirely as of Firefox 141 (non-ESR), so
a Firefox backend has to target **WebDriver BiDi** instead — the protocol
Firefox is standardizing on, which Chromium also implements.

The good news: the part of the architecture that actually moves application
data — the WebSocket bridge described in `docs/BRIDGE.md` and `CLAUDE.md` —
is already 100% browser-agnostic. It's a plain WebSocket the page's own JS
opens to the host; CDP touches none of it today (`CLAUDE.md`'s "Control
plane" section is explicit that CDP is only used for lifecycle, window
management, and script injection). So Firefox support is scoped entirely to
the **control plane**: discovering the binary, launching it with the right
flags, and getting `window["🦆"]`'s shim injected before app code runs. No
change to `src/Bridge.cs`, `runtime/aerogel.js`, or any microapp frontend
code is required.

## 1. Why WebDriver BiDi, not CDP

Firefox's CDP implementation was always labeled experimental. Firefox 129
disabled it by default; Firefox 141 removed it from all non-ESR channels.
Building a new backend on a removed feature makes no sense, so this plan
targets WebDriver BiDi — the actively-developed, W3C-standardized protocol
Mozilla is converging on, and which Chromium also implements (so it's not a
Firefox-only detour; it's arguably the more future-proof protocol overall).

Modern Firefox exposes BiDi **directly** over `--remote-debugging-port
<port>` — there is no geckodriver or Marionette-TCP hop required. Launch
`firefox --remote-debugging-port <port>` and connect a WebSocket straight to
`ws://127.0.0.1:{port}/session` once the process is up. This is *simpler*
than the current CDP path in one respect: there's no `/json/version` HTTP
discovery step — the WS URL is deterministic once you've picked the port
yourself (which Aerogel already does — see `Program.cs`'s random
`debuggingPort` in `Microapp()`).

## 2. CDP → BiDi mapping

The entire CDP surface Aerogel uses today (`src/RemoteDebugging.cs`) is 8
calls. Here's the BiDi equivalent for each:

| # | CDP (today) | BiDi equivalent | Confidence |
|---|---|---|---|
| 1 | `GET /json/version` poll for `webSocketDebuggerUrl` | not needed — WS URL is deterministic (`ws://127.0.0.1:{port}/session`); poll by retrying the WS connect itself, same 200ms/15s retry shape as `GetConnectionInfo` | confirmed (MDN) |
| 2 | Connect CDP WebSocket | Connect BiDi WebSocket to the same deterministic URL | confirmed |
| 3 | `Target.getTargets` (find `type == "page"`) | `browsingContext.getTree` (returns the top-level context tree) | confirmed |
| 4 | `Target.attachToTarget` → `sessionId` | `session.new` with `{"capabilities":{"alwaysMatch":{"browserName":"firefox"}}}` → `{sessionId, capabilities}` | confirmed exact shape (MDN) |
| 5 | `Browser.getWindowForTarget` → `windowId` | not needed — this result isn't used for anything but logging today (confirmed via repo grep: `_windowId` has no other reader) | n/a |
| 6 | `Page.enable` | not needed — BiDi commands don't require an enable gate the way CDP domains do | inferred from BiDi's design |
| 7 | `Page.addScriptToEvaluateOnNewDocument` (`source`, `persistScript: true`) | `script.addPreloadScript` (`functionDeclaration`, `contexts: [contextId]`) | command confirmed to exist; **timing guarantee not confirmed — see §11** |
| 8 | `Page.reload` | `browsingContext.reload` (`wait: "none"`, matching today's fire-and-forget) | confirmed exact params (MDN) |

`Target`/`Browser`/`Page` (CDP domains) become `session`/`browsingContext`/
`script` (BiDi modules) — different envelope, different module names, but a
1:1 mapping exists for every call Aerogel actually makes.

## 3. Launch mechanics

```
firefox -no-remote -profile "<dataDir>" --remote-debugging-port {port} [-kiosk|-new-window] "<url>"
```

- **`-profile "<dataDir>"`** is Firefox's equivalent of Chromium's
  `--user-data-dir`. Single dash, not double.
- **`-no-remote`** has no Chromium analogue and is required for Firefox: by
  default Firefox tries to hand a new invocation off to an already-running
  instance (its own single-instance "remoting" behavior). Without this flag,
  launching a second Firefox process while one is already open could attach
  to the wrong window entirely, or silently do nothing. Chromium doesn't
  have this behavior, which is why `LaunchBrowser.cs`'s current
  `--user-data-dir` alone is sufficient for Chromium but wouldn't be for
  Firefox.
- **App-mode window — open UX decision, not a lookup fact:** Chromium's
  `--app="<url>"` (windowed, minimal chrome, resizable) has no exact Firefox
  equivalent. Two candidates:
  - `-kiosk <url>` — fullscreen, chromeless, and **disables right-click and
    most keyboard shortcuts**. Closest functional match to "single-purpose
    app window" but a materially different UX (fullscreen-on-launch,
    blocked context menu) that may or may not be acceptable for a given
    microapp.
  - `-new-window <url>` — normal windowed Firefox with full toolbar/URL bar
    visible. Closer to "just open this URL" but doesn't hide chrome the way
    `--app` does.

  **This needs to be decided before implementation, not defaulted silently**
  — flagging it here rather than picking one.

## 4. Handshake sequence

1. Spawn the process with the flags above.
2. Poll-connect a plain WebSocket to `ws://127.0.0.1:{port}/session` every
   ~200ms for up to 15s (mirrors `RemoteDebugging.cs`'s existing
   `GetConnectionInfo` retry loop/deadline, minus the HTTP step).
3. `session.new` with `{"capabilities":{"alwaysMatch":{"browserName":"firefox"}}}`
   → `sessionId` (kept for parity/logging, same as `_windowId` today).
4. `browsingContext.getTree` → first top-level context id.
5. `script.addPreloadScript` with the shim source as `functionDeclaration`,
   scoped via `contexts: [contextId]`.
6. `browsingContext.reload` on that context, `wait: "none"` — mirrors the
   existing `Page.reload` fire-and-forget call, needed for the same reason:
   the browser is already loading the target URL by the time the WS attach
   completes, so the preload script (registered after that first load
   started) needs a reload to actually take effect on a fresh document load.

## 5. Binary discovery per OS

Mirror `Platform.FindBrowserWindows/Mac/Linux` (`src/Platform.cs:17-53`).
**Not independently verified against real installs — verify during
implementation**, these are standard, well-known default paths:

- **Windows:** add `Mozilla Firefox\firefox.exe` to the existing
  relative-paths array, searched under the same `ProgramFiles`/
  `ProgramFiles(x86)`/`LocalAppData` roots. Firefox ESR installs to the same
  default path unless the user customized it, so no separate ESR path is
  needed on Windows.
- **macOS:** `/Applications/Firefox.app/Contents/MacOS/firefox` and
  `/Applications/Firefox ESR.app/Contents/MacOS/firefox`. Skip Developer
  Edition/Nightly for v1.
- **Linux:** add binary names `firefox`, `firefox-esr` to the existing
  `binaries` array; the existing `searchPaths` (`/usr/bin/`,
  `/usr/local/bin/`, `/snap/bin/`, flatpak exports bin) already cover the
  common distribution channels.

  **Caveat, unverified — validate on a real machine:** on Ubuntu 22.04+,
  Firefox ships as a strictly-confined snap by default
  (`/snap/bin/firefox`). Snap confinement restricts filesystem access to a
  sandboxed path set; whether a `-profile` dir under
  `Environment.SpecialFolder.ApplicationData` is reachable/writable from
  inside the snap sandbox is not confirmed and could silently break profile
  creation on the most common Ubuntu install. This is a materially different
  risk than Chromium poses on the same distros (Chrome/Chromium aren't
  typically snap-packaged the same way).

## 6. Abstraction design

Keep the existing partial-class style of `BrowserConn`
(`LaunchBrowser.cs`/`RemoteDebugging.cs`/`JSApi.cs`) rather than introducing
a new interface for two implementations — consistent with the codebase's
stated preference for minimal indirection (see `Program.cs`'s own comment
on why it hand-rolls `ParseOptions` instead of pulling in
`System.CommandLine`). An `IBrowserEngine` interface can be introduced later
if a third engine (e.g. WebKit/Safari) is ever added; for two, a field-level
enum branch is enough.

**New/changed files:**

- **`src/Platform.cs`** — add Firefox paths/names to the discovery methods
  (§5) and to `KillBrowsersUsingDir`'s per-OS process-name arrays (§9).
  `FindBrowserPath()` needs an engine parameter (or a parallel
  `FindFirefoxPath()`), since it currently always returns the first
  Chromium-family match.
- **`src/LaunchBrowser.cs`** — `BrowserConn` gains a `BrowserEngine`
  (`Chromium`/`Firefox`) field, set from the constructor alongside
  `_browserPrefix`/`_userDataDir`. `GetArguments(url)` grows a branch for
  the Firefox flag set (§3), parallel to the existing `browserPrefix`
  if/else.
- **`src/FirefoxRemote.cs`** (new) — a `partial class BrowserConn` file
  mirroring `RemoteDebugging.cs`'s shape: owns the BiDi poll-connect,
  `session.new`, `browsingContext.getTree`, `script.addPreloadScript`,
  `browsingContext.reload` sequence (§4). `LaunchWithDebugging`
  (`LaunchBrowser.cs`) dispatches to this or the existing
  `SetupRemoteDebugging` based on the engine field.
- **`src/JSApi.cs`** — no changes to `BuildJSApiSource()`/`ShimTemplate`.
  The same generated string is handed to BiDi's `script.addPreloadScript`
  instead of CDP's `Page.addScriptToEvaluateOnNewDocument` — only the
  delivery mechanism differs. **Unconfirmed:** BiDi's `functionDeclaration`
  parameter expects a JS function, not a bare top-level script the way
  CDP's `source` does — the shim source likely needs wrapping (e.g.
  `() => { <shim source> }`) before being passed. Verify the exact expected
  shape during implementation; a wrong wrapping should fail loudly (a BiDi
  "invalid argument" error) rather than silently misbehave.
- **New sibling project `bidi/`** (parallel to `cdp/`) — a new
  `BidiSession` class modeled tightly on `cdp/src/CdpSession.cs`'s shape
  (same AOT-safe `Utf8JsonWriter`/`JsonElement` discipline, same
  pending-request-by-id dictionary pattern) but **not a reuse of
  `CdpSession`** — the response-disambiguation logic differs: CDP keys
  success/error on the presence of an `"error"` member
  (`CdpSession.cs:169`), BiDi keys on an explicit `"type": "success"|"error"|"event"`
  field. `cdp/src/RawWebSocket.cs`, on the other hand, **is** already
  generic (a plain RFC 6455 client with no CDP-specific assumptions) and
  should be extracted into its own small shared project (e.g. `wsclient/`)
  referenced by both `cdp/` and `bidi/`, rather than duplicated or
  CDP-project-internal-only.

## 7. Configuration surface

Add to `src/Configuration.cs`'s microapp section:

```csharp
public string Browser => Get("browser", "auto", new[] { "auto", "chrome", "firefox" });
```

This reuses the existing `Get<T>(path, defaultValue, allowedValues)`
overload (`Configuration.cs:113-124`) — no new validation machinery needed.

- **`"auto"`** resolves Chromium-first, falling back to Firefox if no
  Chromium-family binary is found. This preserves exact backward
  compatibility: every existing microapp config (`diskspace/config*.json`,
  `gsnode/config.json`, `install_demo/config.json`) has no `browser` key
  today, so `"auto"` becomes their default, and on a machine with only
  Chromium installed the behavior is unchanged. Do **not** pick "whichever
  is installed with no defined order" — on a machine with both installed,
  that could silently switch a previously-Chromium deployment to Firefox
  depending on machine state, which is a correctness/reproducibility risk
  for what's meant to be a kiosk-style deployment tool.
- **Threading through `Program.cs`:** `Microapp()` reads the new
  `config.Browser` alongside the existing `config.LaunchBrowser`/
  `config.BrowserDataDir`, resolves it to a concrete engine + binary path via
  the now-engine-aware `Platform.FindBrowserPath(...)`, and passes both into
  `BrowserConn`'s constructor alongside the existing
  `(logger, debuggingPort, dataDir, browserPrefix, nativeCapabilities)`
  parameters.

## 8. `browserPrefix`/wrapped-shortcut interaction

`Platform.cs`'s `WrapShortcutWithPreCommand`/`WrapDesktopFile`/
`WrapAppBundle` rewrite an existing shortcut's `Exec=`/executable to prepend
Aerogel, and `LaunchBrowser.cs` then appends `--remote-debugging-port={port}`
to whatever the original Exec line pointed at — implicitly assuming that
target is Chromium-flag-compatible.

Making this Firefox-aware for real would mean sniffing the wrapped binary
(matching it against the binary names/paths from §5, or reading a version
string) *before* deciding which profile/mode flags to append — there's no
existing hook point for that today.

**Recommendation: leave `browserPrefix` Chromium-only, with a documented
limitation** (e.g., "the wrapped-shortcut installer flow does not yet
support Firefox; `browser: firefox` requires `launchBrowser: true` so
Aerogel launches the browser itself"). Lifting this is real but separable
work, not a blocker for the rest of this plan.

## 9. Stale-process cleanup

Add to `Platform.KillBrowsersUsingDir`'s per-OS `names` arrays:

- **Windows:** `"firefox"`
- **macOS:** `"firefox"` — **unverified**, confirm the actual
  `Process.GetProcessesByName` match string against a real Mac (macOS
  process names sometimes diverge from `.app` bundle display names; the
  existing Chromium entries use display-style names like `"Google Chrome"`,
  so `"Firefox"` is the likely match but not confirmed).
- **Linux:** `"firefox"`, `"firefox-esr"`, and possibly `"firefox-bin"`
  (some distros run the real binary under a different name than the
  launcher script) — **verify**. Firefox's multi-process architecture also
  spawns child content processes that likely match `"firefox"` by name too;
  the existing `cmdline.Contains(userDataDir)` filter should still correctly
  scope the kill to only processes pointed at this app's profile, the same
  way it already does for Chromium's renderer subprocesses — no new logic
  needed there, just new names to check.

## 10. Testing/validation plan

No app-level code changes are needed for validation — `diskspace` is the
right target: it runs on the flat-arena schema with no protobuf dependency,
and its config already sets `fileServer: false`, matching the standard
standalone-bridge-port path.

1. Build the Firefox backend behind `browser: "firefox"`.
2. Add `"browser": "firefox"` to a scratch copy of `diskspace/config.json`
   (don't touch the checked-in config until this is validated) on Linux.
3. Run the existing `diskspace` launch flow unmodified otherwise. Confirm:
   - Firefox launches with the profile dir and `-no-remote`.
   - The BiDi WebSocket connects within the poll window.
   - The `🦆 aerogel ready` console log (from `JSApi.cs`'s `ShimTemplate`)
     appears — proof the shim landed and connected *before* `diskscan.ts`'s
     app code ran.
   - A `callFn`/`call` round-trip succeeds through the bridge (this mainly
     re-confirms the data plane needs no Firefox-specific changes, since
     it's just a WebSocket the shim opens the same way regardless of
     engine).

## 11. Open risks — validate, don't assume

These surfaced during research (including filed, currently-open Mozilla and
W3C bugs) and should be treated as real unknowns going into implementation,
not glossed over:

- **`script.addPreloadScript` first-navigation timing.** Whether it has the
  same "registered after the first document already started loading" race
  CDP's `Page.addScriptToEvaluateOnNewDocument` has, and whether the same
  reload-as-workaround pattern cleanly fixes it for BiDi too. There are open
  upstream issues specifically about preload-script timing relative to
  navigation and about newly-created contexts not reliably receiving
  preload scripts — don't assume the CDP pattern transfers 1:1; validate
  empirically per §10.
- **`functionDeclaration` wrapping** (§6) — exact shape BiDi expects for the
  shim source is not confirmed.
- **BiDi command/parameter drift across Firefox releases.** Individual BiDi
  commands (including `session.subscribe` and `script.addPreloadScript`)
  have changed parameter shape release-over-release. Pin a minimum
  supported Firefox version once validated against a specific release, and
  record it here.
- **Snap-packaged Firefox on Ubuntu** (§5) — profile-dir writability under
  confinement is unverified.
- **`-kiosk` vs `-new-window`** (§3) — a product decision this doc
  surfaces rather than resolves.

## 12. Roadmap

Full parity across OSes, engine auto-selection, and wrapped-shortcut
support are all in scope for this plan (not deferred indefinitely) — but
the work is sequenced so the shared, hardest-to-verify piece (the BiDi
handshake itself, §4/§11) is proven correct once before being replicated
across the OS-specific launch/discovery details that vary per platform:

1. **Prove the handshake.** Linux, `diskspace`, `browser: "firefox"`
   explicit, `launchBrowser: true`, no `browserPrefix`. Delivers: the
   `bidi`/shared-`wsclient` projects, `src/FirefoxRemote.cs`, Linux Firefox
   discovery, the `-kiosk`/`-new-window` decision made and implemented,
   Linux stale-process cleanup, full §10 validation, and §11's timing/
   wrapping risks resolved from "open question" to "confirmed behavior."
2. **Extend to Windows and macOS.** Binary discovery and stale-process
   names (§5, §9) for both, plus re-validating `-no-remote`/profile
   behavior per OS rather than assuming it's identical to Linux (Windows in
   particular has its own single-instance-remoting quirks worth
   re-checking).
3. **Wire up `browser: "auto"`** (§7) with Chromium-first fallback, plus a
   regression pass confirming every existing config with no `browser` key
   is unaffected.
4. **Lift the `browserPrefix` limitation** (§8) — engine-sniffing for the
   wrapped-shortcut installer flow, once a real deployment scenario needs
   it.
5. **Roll out to other microapps** (`gsnode`, `demo`) — expected to be
   config-only additions (`"browser": "firefox"` in their configs) once
   step 1 proves the host-side mechanism is app-agnostic, per the
   architecture's own principle that `callFn`'s signature and app code
   shouldn't need to change for host-level changes like this.
