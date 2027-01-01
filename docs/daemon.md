# Aerogel Shared Daemon Mode

Daemon mode lets many independent microapp launchers (for example `md-pdf file.pdf`) share **one warm Aerogel host and one Chromium instance**, so opening a window takes ~140–160 ms (and ~39 ms to reuse an existing single-instance window) instead of a cold browser start. The daemon starts on demand and exits cleanly after an idle timeout with no open windows.

Standalone mode (`aerogel --config ...`) continues to work unchanged.

For per-window Wayland widgets, fixed-size dialogs and popouts, see [Desktop windows](desktop.md).

---

## 1. Architecture

One Chromium profile serves everything in each mode: standalone apps share `<data>/aerogel/browser` and the daemon uses `<data>/aerogel/daemon-browser`. No app or launch creates its own. The two are separate because Chromium allows one browser process per profile, and the daemon drives its browser over its own CDP pipe.

Implemented as the `aerogel daemon` subcommand on the existing `aerogel` binary (rather than a separate `aerogeld` executable) to avoid duplicating build targets, packaging logic, and dependencies. Both `aerogel` and `aerogel-prod` default to stripped `ReleaseSmall` (~722 KB); `aerogel-debug` stays `Debug` (~30 MB). Client autostart prefers a sibling `aerogel-prod`, then `aerogel`.

One long-lived `aerogel daemon` process owns:

1. **One event-loop thread** (main thread): a single `poll()` loop multiplexes the Unix control socket, the HTTP listener and every HTTP connection (`src-zig/daemon/http_conn.zig`), every bridge WebSocket (`src-zig/daemon/ws_conn.zig`), the Chromium CDP pipe (`src-zig/daemon/cdp_host.zig`), and a wake signal for native worker replies/pub-sub and finished saves (`platform.event.WakeSignal`: `eventfd` on Linux, a self-pipe on other POSIX systems). All OS calls the daemon makes go through `src-zig/platform/` (see `docs/platform.md`).
   - Zero `std.Io.Threaded` pool threads, zero CDP reader thread, zero thread per WebSocket or HTTP connection.
   - **No transfer can block the loop.** HTTP connections are non-blocking state records (`src-zig/daemon/http_conn.zig`), advanced one step whenever `poll` says they are ready:
     - *head*: read into an 8 KiB buffer; `std.http` finds the end of the head and parses it (pipelined bytes stay in the buffer; >8 KiB → 431, bad request line or headers → 400, unknown transfer coding → 501, both `Content-Length` and `Transfer-Encoding` → 400).
     - *body*: small bodies (≤ 8 MiB, `Content-Length` or chunked) are read into memory.
     - Once buffered, the request runs through the same middleware stack as standalone mode (`BridgeHttpServer.dispatch`): `std.http.Server` parses the buffered head and writes the response into memory, which the loop writes out; a short write waits for `POLLOUT`.
     - *large bodies*: handlers hand back `Response.deferred` instead of writing inline (standalone mode runs the same work in place). A file-grant `GET` or a static file returns its open file and range; the loop sends at most 256 KiB per `POLLOUT` with `platform.fs.sendFileSlice` (sendfile on Linux, BSD sendfile on macOS/FreeBSD, pread + write elsewhere) and hints read-ahead for the next slice (`platform.fs.adviseWillNeed`: `posix_fadvise(WILLNEED)` on Linux, a no-op elsewhere). Memory does not grow with file size.
     - *upload*: a file-grant `PUT` is dispatched as soon as its head arrives. The handler checks the grant, `If-Match` and the append headers, creates the temp file and returns an `UploadJob`; body bytes are gathered into chunks of at most 128 KiB (sending `100 Continue` if asked) and written on the worker. The socket is not read while a chunk is in flight, which bounds memory and keeps order.
     - *gzip*: the first request for a compressible static file (≤ 4 MiB) defers to the worker (`GzipJob`), then the request is dispatched again with the result, which fills the cache on the loop thread. The job holds no pointer into the app, so the app may unload meanwhile.
     - *worker*: all blocking work — upload chunk writes, the append's base hash and prefix copy, `fsync` + atomic replace + directory sync, and first-time gzip — runs on **one worker thread** (`src-zig/daemon/worker.zig`, explicit 512 KiB stack, of which only touched pages are resident). It starts on demand, exits after 5 s without work, and posts completion through the wake signal. There is never more than one. Short jobs (chunk writes, gzip) are queued ahead of long ones, but a long `fsync` or append copy that has already started delays them until it finishes.
     - *deadlines*: 30 s to receive a head, 60 s without any byte moving mid-transfer (none while the worker owns a connection). The loop's sweep closes stalled peers, so a client that stops reading only ever holds its own connection. A reply sent before the whole request was read is followed by a lingering close (shut down writes, drain input for up to 2 s) so the client sees the reply instead of a reset.
     - *keep-alive*: an HTTP/1.1 connection is reused when the request had no chunked body and was read completely, it did not send `Connection: close`, and the response is self-delimiting and not an error (4xx/5xx close). Bytes of a pipelined request already buffered are kept. Each request is parsed and routed afresh, so Host routing, Origin and grant checks apply to every one. HTTP/1.0 is closed. A connection idle between requests is dropped after 30 s; at the 256-connection cap the longest-idle one is dropped to make room. Idle connections hold nothing of an app, so they delay neither app unload nor daemon exit. Standalone mode still closes after each response.
   - Thread budget: the loop thread, one worker per app with a native module, and the on-demand worker only while it has work.
   - Evaluated Zig 0.17.1's `std.Io.Uring` backend, which is not wired into `std.process.Init` by default and depends on kernel `io_uring` being enabled (often disabled in hardened containers); a small explicit `poll()` loop is simpler, portable across Linux kernels, and avoids fiber/runtime overhead.
   - Window opening (`PendingLaunch` state machine in `src-zig/daemon/launch.zig`) uses non-blocking `cdp.sendAsync` callbacks so `Page.navigate` and `PWA.install` never deadlock the single event loop while Chromium fetches HTTP/WebSocket resources from the daemon.
2. **One Chromium instance** with an isolated profile (`$XDG_DATA_HOME/aerogel/daemon-browser` or `--profile-dir`), launched lazily on the first `launch` request with `--remote-debugging-pipe` and `--no-startup-window`.
3. **One HTTP server** bound to `127.0.0.1:<port>` (`--port`, else a port in 20000–29999 derived from the profile directory, so origins survive restarts; if it is taken, the next 50 and then any port, with a warning). The same port is reserved on `[::1]`, because Chromium resolves `*.localhost` to both with a top-level `Host`-header router (`daemon_router`).
   - Each app gets its own `BridgeHttpServer` that does not listen (`.listen = false`) and hands upgraded WebSockets to the event loop (`.ws_handoff`), with the standard static file server, reusing HTML shim injection, manifest rewriting, mtime-keyed gzip caching (4 MB bounded cap; flate window and ~224 KB `Compress` struct are heap-allocated off-stack), CSP headers, and `isPathAllowed`.
4. **Per-app native modules, file grants & Landlock worker threads** (explicit 512 KB stack; `std_options.signal_stack_size = null` removes Zig's 256 KB `.tdata` TLS block per thread):
   - Loaded lazily via `dlopen` (`NativeCapability.load`) the first time an app is launched.
   - Each app with a native library gets **1** dedicated worker thread that applies Landlock (`PR_SET_NO_NEW_PRIVS` + `landlock_restrict_self`, resolving relative paths against the app's `working_dir`) before serving the bridge's call queue (`app_core.serveCalls`, the same loop standalone mode runs).
   - Native calls are serialized **per app**, not globally across apps.
   - `BridgeServer.installHostApi()` passes `ctx = self` inside `AerogelHostApi` so `publish_blob`, `send_message`, `async_result`, `grant_file`, and `revoke_file` always route directly to the owning app's bridge — even from native pthreads.
   - Each app also owns its own `FileGrants` registry (`src-zig/files/grants.zig`), wired into the app's `BridgeServer` (serving `/_aerogel/file/<token>` from the app's sub-server) and the native `grant_file`/`revoke_file` callbacks. Registries are isolated per app and freed after the bridge/sub-server on unload.
5. **Control Unix socket**: `$XDG_RUNTIME_DIR/aerogel/daemon.sock` (fallback `/tmp/aerogel-<uid>/daemon.sock`; `platform.ipc.defaultRuntimeDir`). `platform.fs.ensurePrivateDir` opens the dir with `O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC`, verifies real directory + `euid` ownership via `statx(AT_EMPTY_PATH)` (`fstat` on other POSIX systems), and enforces mode `0700` via `fchmod` (failing on error). `daemon.sock` is bound with mode `0600` (`platform.ipc.listen`), `daemon.log` and `daemon.lock` are opened with `O_NOFOLLOW`, and both daemon and client verify the peer is the same user (`platform.ipc.peerIsSameUser`: `SO_PEERCRED` on Linux, `getpeereid` on macOS/BSD). `src-zig/daemon/socket_util.zig` keeps only the runtime-path logic.

---

## 2. Origin & Security Model

- **Port squatting.** The port is predictable. A local process that takes it first only forces the daemon onto another port (new origins, so stored data is not visible until it is free). It could, however, serve its own page at the old origin to a window or installed PWA shortcut that still points there, and that page could read what the origin had stored in the shared profile. It gets no bridge secret or file token: those are injected per window by the daemon over CDP, and the daemon only opens its own port.

- Each app gets a distinct origin: `http://<slug>.localhost:<port>`.
  - `<slug>` is a DNS-safe label (≤ 63 chars) derived from `appId` by `src-zig/daemon/origin.zig`. Already-clean lowercase DNS labels (including UUIDs and names like `md-pdf`) pass through verbatim; anything else is normalized and suffixed with an 8-hex Wyhash so distinct app IDs cannot collide.
  - If two different config files declare the same `appId`, the second slug is salted with the config key hash so they still get distinct origins.
- Chromium resolves `*.localhost` to loopback (RFC 6761) without DNS or `/etc/hosts`, giving each app isolated `localStorage`, IndexedDB, cookies, permissions, and service workers.
- **Host-header routing** requires the exact daemon port and a single `<slug>.localhost` label (rejects bare `localhost`, `127.0.0.1`, nested subdomains like `a.b.localhost`, and mismatched ports with `404`).
- **Strict Origin validation** (`strictOrigin`, on by default) rejects cross-app origins (`http://app-a.localhost:<port>` → `app-b`'s `/_aerogel/ws`) and loopback aliases (`http://127.0.0.1:<port>`) with `403`.
- **Per-app CSPRNG bridge secrets**: each daemon app generates a fresh 128-bit secret from the OS CSPRNG (`platform.random`: `getrandom(2)` on Linux, `arc4random_buf` on macOS/BSD, `/dev/urandom` fallback). Presenting App A's secret on App B's WebSocket closes the socket immediately.
- **Blob isolation**: `/_aerogel/blob/<id>` is routed through the `Host` header to that app's `BridgeServer` only.
- **File-grant isolation**: `/_aerogel/file/<token>` is served by the app's own sub-server using that app's `FileGrants` registry. A token minted for one app returns `404` (for `GET`, `HEAD`, `PUT`, and `OPTIONS`) when presented on another app's origin, even with a valid token and matching `Origin`.
- **Environment forwarding**: launchers forward only an explicit allowlist (`LANG`, `LC_ALL`, `LC_CTYPE`, `TERM`, `HOME`, `USER`, `TMPDIR`, `DISPLAY`, `WAYLAND_DISPLAY`, `XDG_*`) plus any caller-specified `extra_env_keys`.

---

## 3. Control Socket Protocol

The messages of `src-zig/protocol/message.zig`, one per line over the Unix domain socket (max 256 KB each):

```
{"id":1,"method":"window","params":{"url":"http://localhost:PORT/path"}}   request
{"id":1,"result":{"targetId":"..."}}                                       reply, or
{"id":1,"error":{"code":"...","message":"..."}}
{"method":"closed","params":{}}                                            event
```

| Method | `params` | `result` |
|---|---|---|
| `ping` | `{}` | `{"pid":...,"port":...,"browserAlive":true,"apps":1,"windows":1,"idleExitMs":300000,"uptimeMs":...,"browserWrapper":["..."]}` |
| `list` | `{}` | `{"apps":[{"appId":"...","origin":"...","windows":1,"nativeLoaded":true,"singleInstance":false,"unloadOnClose":false,"targets":["..."]}],"browserWrapper":["..."]}` |
| `launch` | `{"configPath":"...","appDir":"...","variant":"...","argv":["..."],"cwd":"...","env":{...},"instanceKey":"...","files":[{"path":"/abs/file.pdf","read":true,"write":false}]}` | `{"appId":"...","origin":"...","url":"...","targetId":"...","reused":false,"windowIdentity":"chrome-<id>-Default"}` |
| `window` | `{"url":"http://localhost:PORT/path"}` | `{"targetId":"..."}` (the connection stays open; the event `closed` ends it) |
| `close` | `{"targetId":"..."}` | `{}` |
| `files.search` | `{"roots":["/home/me"],"maxDepth":10,"query":"...","limit":50}` | `{"found":[{"path":"...","size":1,"mtimeMs":1,"kind":"text"}]}`. Runs on the worker ([file_search.zig](../src-zig/daemon/file_search.zig)). The first search of the same roots and depth walks them; later ones follow changes |
| `shutdown` | `{}` | `{}` |

A launcher that meets a daemon from before this format reports `DaemonVersionMismatch`; end that daemon process and launch again.

`browserWrapper`, `browserArgs` (on `ping`/`list`), and `windowIdentity` (on `launch`) are all optional and omitted when absent.

The `window` command opens a plain app window of the daemon's running Chromium for a caller-owned local HTTP server (no bridge shim, secret, or file token is injected). Only `http://` URLs on `localhost`, `127.0.0.1`, or `*.localhost` are accepted, and the daemon's own HTTP port is refused. Because CDP cannot open plain `--app=` windows, the daemon sends `--app=<url>` to the running browser the way a second browser process does, through the `SingletonSocket` in the profile (`src-zig/browser/singleton.zig`; under 1 ms instead of about 100). Where that can't be reached, it spawns `<browser> --user-data-dir=<daemon profile> --app=<url>` (bypassing `--browser-wrapper`), which hands over the URL and exits. It then matches the new page target over CDP (`Target.getTargets` snapshot plus `Target.targetCreated`/`Target.targetInfoChanged`). The control connection stays open for the lifetime of the window: when the target closes, the browser exits, or the daemon shuts down, the daemon sends the event `closed` and closes the socket; when the client disconnects, the daemon sends `Target.closeTarget`. These windows count toward idle exit.

`files` is optional and contains **only explicitly requested** grants (older clients omit it; bare `argv` entries are never promoted implicitly). Each entry is resolved by the launcher against its own `cwd`/credentials (`realpath`, `O_NOFOLLOW`, regular-file/readability checks) and carries explicit `read`/`write` rights; a `read_write` request is downgraded to read-only if the launcher cannot write the file. The daemon re-stats/re-opens each path, rejects relative or non-regular paths, and grants tokens best-effort before the window opens; individual failures are logged and skipped so they never prevent the window from opening. See `docs/files.md` for the full daemon file-grant lifecycle and the optional config-level opt-in for positional arguments.

---

## 4. Launch Args & Window Opening

- **Standard apps**: `Target.createTarget({ url: "about:blank", newWindow: true })` → `Target.attachToTarget({ flatten: true })` → `Page.addScriptToEvaluateOnNewDocument` (injects bridge shim + initial `launchArgs` **before** any app JS runs, avoiding both races and extra reloads) → `Page.navigate`.
- **PWA apps** (`"pwa": true`): installs the manifest into the shared daemon profile if needed via `PWA.install` + `PWA.changeAppUserSettings`, then opens via `PWA.launch` (standalone frame / Window Controls Overlay), attaching and reloading with the injected shim; falls back to `Target.createTarget` if `PWA.launch` fails.
- **In-page API** (`window["🦆"]` / `window.aerogel`):
  - `launchArgs` (read-only getter): `{ launchId, argv, cwd, env, reused, instanceKey?, files? }` (`null` in standalone mode, unless the launch carried files: then standalone sets the same object, with `files` granted in that process). `files` is present only when explicit launcher file requests (or an app config opt-in) were successfully granted: each entry is `{ path, token, etag, size, mtimeMs, mode, read, write }`, and `<origin>/_aerogel/file/<token>` streams the granted file (see `docs/files.md`).
  - `onLaunch(cb)`: subscribes to subsequent launches pushed to a reused window; returns an unsubscribe function.
  - Subsequent launches are also sent as the event `launch`, so `onMessage("launch", cb)` receives the same object.
- **Explicit launcher files**: bare `argv` entries are passed through unchanged and are **never** granted implicitly. Launchers opt in explicitly:
  - CLI: `aerogel launch --config ... --file PATH --file-rw PATH -- <argv...>` (both repeatable; `--file` grants read, `--file-rw` requests read-write).
  - Zig client API: `LaunchOptions.files: []const LaunchFileRequest` with `{ path, access: .read | .read_write }` (default empty). Paths resolve against the launcher's `cwd`/credentials in the launcher process (`realpath` + `O_NOFOLLOW` + regular-file checks); missing/invalid explicit files fail the launch. A `.read_write` request on a file the launcher cannot write is downgraded to read-only rather than failing, and `LaunchResult.files` reports `{ path, requested, granted }` for each resolved file (also included in CLI JSON output). The daemon re-stats/re-opens each path and grants it fresh tokens before injecting `launchArgs`.
- **App-level positional opt-in** (`aerogel.cfg.json`): `"launch": { "grantArgFiles": "none" | "read" | "read_write" }`, default `"none"`. When enabled, the daemon grants readable regular positional (non-flag) `argv` entries resolved against the launch `cwd`, capped at the configured access level (`read` never grants write; `read_write` falls back to read-only if the daemon cannot write the file). This is additive to explicit requests and deduplicated against them; variants merge normally (a variant may override `grantArgFiles`).
- **Window reuse**:
  - `"singleInstance": true` in `aerogel.cfg.json`: reuses the app's existing window, focuses it via `Target.activateTarget`, and pushes the new `launch` payload.
  - `instanceKey` on the `launch` request (e.g. a canonical file path for single-window-per-file tools like `md-pdf`): reuses the window matching that exact key and pushes the new `launch` payload.

---

## 5. Lifecycle & Crash Recovery

- **Tracking**: `Target.targetDestroyed` and `Target.detachedFromTarget` remove targets from the app, revoke that window's launcher-granted file scope (`FileGrants.revokeScope`), and decrement `IdleTimer.active_windows`.
- **File grant lifecycle**: grants are per-app and isolated by origin. Launcher-argument grants belong to a fresh non-zero scope owned by the requesting window; reusing a window for another launch revokes the old scope and installs the new one before injecting the payload. Removing a target revokes its window scope; every remaining grant (including app-wide grants created by native `grant_file` callbacks, which use scope `0`) is revoked when the app unloads or the daemon exits. A failed launch revokes its not-yet-transferred scope; a pending scope is transferred to the target entry only when the target is fully created.
- **Native module retention**: configured per app via `"unloadOnClose"` in `aerogel.cfg.json` (default `false` — keep warm until daemon exit, because `dlclose` is unsafe for some native libraries such as GStreamer). When `true`, the daemon drains in-flight HTTP refs, stops the worker thread, tears down the bridge/sub-server, frees the app's `FileGrants` registry (dropping all its grants), and calls `dlclose` when the app's last window closes.
- **Channel hub**: `--hub` also listens on `127.0.0.1:47311` (`--hub-port`), so that browser extensions can exchange JSON with desktop tools over `/_hub/<channel>` ([hub.zig](../src-zig/daemon/hub.zig)). Apps keep their own port and origins. An app that needs it sets `.hub = true` in its window options, which adds the flag when it starts the daemon. A daemon already running without it is left as it is.
- **Idle exit**: `--idle-timeout <ms>` (default `300000` = 5 min; `0` disables). When no windows are open for the full timeout, the daemon sends `Browser.close`, waits briefly (falling back to SIGTERM/SIGKILL), stops the HTTP server, unlinks `daemon.sock`, and exits `0`.
- **Chromium crash recovery**: EOF on the CDP pipe marks `browserAlive = false`, clears tracked targets, unloads `unloadOnClose` apps, and restarts the idle clock. The next `launch` request respawns Chromium and re-attaches automatically.

---

## 6. CLI & Launcher Client API

### CLI

```bash
# Start daemon manually (normally autostarted by launchers)
aerogel daemon [--socket <path>] [--port <port>] [--idle-timeout <ms>] [--profile-dir <dir>] [--browser <path>] [--browser-wrapper <cmd>] [--browser-args <str>] [--hub] [--hub-port <port>] [--hub-origin <origins>] [--hub-token <token>]

# Inspect / control running daemon
aerogel daemon ping [--socket <path>]
aerogel daemon list [--socket <path>]
aerogel daemon close --target <id> [--socket <path>]
aerogel daemon shutdown [--socket <path>]

# Launch an app through the daemon (autostarts daemon if needed)
aerogel launch [--config <path>] [--app-dir <dir>] [--variant <name>] [--instance-key <key>] [--browser-wrapper <cmd>] [--browser-args <str>] [--file <path>] [--file-rw <path>] [--daemon-only | --no-daemon] [-- <argv...>]
```

Use `--app-dir` to load `aerogel.cfg.json` (or `config.json`) from an app's directory.
Use `--config` with it if the config lives elsewhere. Relative paths for files passed with
`--file` or `--file-rw` resolve against the caller's working directory.

Apps can set `"launch": { "requireDaemon": true, "preferLayerProxy": true }` in their config.
`requireDaemon` disallows a standalone launch, as does `--daemon-only` for a single invocation.
`preferLayerProxy` uses `md-layer-proxy` when starting a daemon on Wayland and the proxy is
available. It reuses an existing daemon with its current wrapper. Explicit browser wrapper
and browser argument overrides take precedence.

### Zig client API (`aerogel.client`)

```zig
const std = @import("std");
const aerogel = @import("aerogel");

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.gpa);
    var res = try aerogel.client.launch(init, .{
        .config_path = "/path/to/aerogel.cfg.json",
        .argv = if (args.len > 1) args[1..] else &.{},
        .instance_key = if (args.len > 1) args[1] else null,
    });
    defer res.deinit(init.gpa);
}
```

When no daemon is running, `aerogel.client.launch` acquires `$XDG_RUNTIME_DIR/aerogel/daemon.lock` (`platform.ipc.InstanceLock`, `flock`), re-checks the socket (avoiding races when two launchers start simultaneously), spawns `aerogel daemon` detached (`platform.process.spawnBackground`: `setsid`, stdout/stderr redirected to `daemon.log`), waits for `ping`, and sends `launch`.

Standalone fallback must be enabled and one of the following conditions must hold:
- `AEROGEL_NO_DAEMON=1` (or `true`) is set,
- `--no-daemon` / `options.no_daemon = true` is passed,
- the app's `aerogel.cfg.json` sets `"daemon": false`, or
- the daemon binary cannot be started or reached (when `fallback_standalone = true`, the default).

Once the daemon accepts the launch request, **the client never falls back to standalone** (even on error or disconnect); it logs the daemon error and exits non-zero so a duplicate standalone browser window is never spawned.

For caller-owned local HTTP pages, `aerogel.client.openWindow(init, .{ .url = ..., .browser_wrapper = ..., .browser_args = ..., .stop_flag = &stop_flag })` autostarts the daemon (forwarding `--browser-wrapper` and `--browser-args`, and enforcing the wrapper mismatch check), sends `window`, and blocks until the daemon sends the event `closed`, disconnects, or `stop_flag` is set (which closes the control connection and closes the window).

---

## 7. Browser Wrapper, Browser Args & Window Identity Hooks

Two generic hooks let an external tool wrap the browser process and match the windows it creates.

### Browser wrapper (`--browser-wrapper` / `AEROGEL_BROWSER_WRAPPER`)

Runs the browser through an argv prefix:

```
<wrapper argv...> <browser path> <browser args...>
```

- **Configuration and precedence**: set via the `AEROGEL_BROWSER_WRAPPER` environment variable or `--browser-wrapper <cmd>` (supported on `aerogel daemon`, `aerogel launch`, and standalone `aerogel`). The CLI flag always wins over the environment variable, including an explicit empty value (`--browser-wrapper=`) to disable an inherited environment variable. `aerogel.cfg.json` deliberately cannot set this value, so an app cannot execute commands outside its sandbox.
- **Argv format (never passed to a shell)**: whitespace-separated tokens parsed by `src-zig/browser/wrapper.zig`:
  - Single quotes `'...'`: all characters are literal.
  - Double quotes `"..."`: `\"` and `\\` are unescaped; all other characters (including `$`, `~`, `*`, `|`, and other backslashes) stay literal.
  - Unquoted `\x`: escapes the next character (for example `\ ` for a space).
  - Empty quoted arguments (`""` / `''`) are preserved except as `argv[0]`, which must be non-empty.
  - An empty or whitespace-only string means no wrapper. Unclosed quotes and trailing backslashes fail immediately.
  - No environment-variable, tilde, or glob expansion is performed.
- **Executable resolution**: if `argv[0]` contains a path separator, it is resolved relative to the current directory; bare command names are searched in `$PATH` only. A missing, non-executable, or directory target fails immediately with a clear error (`BrowserWrapperNotFound` / `BrowserWrapperNotExecutable`).
- **Scope**: applies to every real browser launch — daemon mode and standalone mode. It is **not** applied to the short-lived headless PWA install run (`pwa.performHeadlessInstall`), which runs with `--headless=new`, creates no visible window, writes manifest state to disk, and exits; wrapping it would run an extra side-effecting wrapper instance for a non-window process.
- **Descriptors**: Chromium's `--remote-debugging-pipe` descriptors (fds 3 and 4) are cleared of `FD_CLOEXEC` before `exec`, so they reach the browser as long as the wrapper preserves them and `exec`s the browser.
- **Daemon lifecycle and mismatch handling**:
  - When `aerogel launch` autostarts a daemon, it passes `--browser-wrapper=<raw>` forward.
  - If a daemon is already running and the launcher specifies a wrapper (or explicitly clears it with `--browser-wrapper=`) that differs from the daemon's active resolved wrapper argv, the launch fails immediately with `DaemonBrowserWrapperMismatch` and logs both values. It does **not** ignore the wrapper, restart the in-use daemon, or fall back to standalone.
  - If the launcher specifies neither the flag nor `AEROGEL_BROWSER_WRAPPER`, it accepts any running daemon regardless of whether that daemon uses a wrapper.
  - Both `ping` and `list` replies expose the active resolved wrapper argv as `browserWrapper: ["..."]` (omitted when unset).

### Extra browser arguments (`--browser-args` / `AEROGEL_BROWSER_ARGS`)

Daemon-only flags appended **after** aerogel's own browser arguments when starting Chromium:

```
<wrapper argv...> <browser path> <aerogel browser args...> <browser args...>
```

- **Configuration and precedence**: set via `AEROGEL_BROWSER_ARGS` or `--browser-args <str>` (on `aerogel daemon` and forwarded on autostart by `aerogel launch` / `aerogel.client.launch` / `aerogel.client.openWindow`). The CLI flag / option always wins over the environment variable, including an explicit empty value (`--browser-args=`). `aerogel.cfg.json` deliberately cannot set this value.
- **Argv format**: uses the same non-shell tokenizer as `--browser-wrapper` (quotes and escapes preserved, no variable/glob expansion, no executable resolution).
- **Reporting**: `ping` and `list` expose the parsed extra args as optional `browserArgs: ["..."]` (omitted when unset).

### Window identity (`windowIdentity`)

When known, the daemon's `launch` response (and `aerogel.client.LaunchResult.window_identity`, plus `aerogel launch` JSON output) includes `windowIdentity`:

- For installed standalone PWA launches (`PWA.launch` succeeded and `PWA.changeAppUserSettings(displayMode=standalone)` did not error), aerogel computes the 32-character Chromium app ID from the normalized manifest ID (`pwa.appIdFromManifestId`, matching `GenerateAppIdFromManifestId`: strip `#fragment`, double SHA-256, map the first 16 bytes' nibbles to `a`–`p`), verifies `<profile_dir>/Default/Web Applications/Manifest Resources/<id>` exists on disk, and emits `chrome-<id>-Default`.
- Reused PWA windows return the same `windowIdentity` stored on the target entry.
- Plain windows (`Target.createTarget`), including fallback launches where `PWA.launch` failed, omit `windowIdentity`.
- If `PWA.changeAppUserSettings(displayMode=standalone)` returned an error or the installed app directory is not found under the computed ID, `windowIdentity` is omitted rather than guessed.

---

## 8. Wayland Window Identity & Sizing (niri / Chrome 159)

Measured live with `/usr/bin/chromium` (`Chrome/159.0.8154.58`) and `niri msg --json windows`:

- **`Target.createTarget` (`newWindow: true`)**: reports generic `app_id: "chromium"` and `title: "<page title> - Chromium"`. Compositor rules can only match by `title`, not `app_id`.
- **`Target.createTarget` `width`/`height`**: ignored on initial tiled map (`640×420` opened at `[936, 1014]`).
- **`Browser.getWindowForTarget` + `Browser.setWindowBounds`**: **works on Wayland/niri** — `setWindowBounds({ width: 520, height: 340 })` resized the window to `[500, 298]` (Chromium reported bounds `532×340`, clamped near its minimum width).
- **`PWA.launch` (`"pwa": true`)**: gives each app a **unique, stable Wayland `app_id`** of the form `chrome-<32-char-id>-Default` (observed: `chrome-bghbgolbicbimfpeeeicllaejfcaggid-Default`) and omits `" - Chromium"` from the title (`"Aerogel PWA Probe"`), so niri rules can match per app via `match app-id="^chrome-<id>-Default$"`.
  - Fixed (`PendingLaunch` `.pwa_auto_attach` stage): `PWA.launch` returns a target of type `"tab"` whose session has no `Page` domain, which previously caused `'Page.addScriptToEvaluateOnNewDocument' wasn't found`. The daemon now enables `Target.setAutoAttach({ autoAttach: true, waitForDebuggerOnStart: false, flatten: true })` on that tab session, waits for the child `Target.attachedToTarget` event with `targetInfo.type == "page"` matching that parent `sessionId` (regardless of event/reply order, ignoring non-page children), injects the preload shim and calls `Page.reload` on the page session, and tracks/returns only the **page** `targetId` and `sessionId`. Because default `Target.setDiscoverTargets` omits `"tab"` targets, tracking the page target also ensures window close (`Target.targetDestroyed` / `Target.detachedFromTarget`, deduplicated via `target_to_slug.fetchRemove`), app unload, and idle exit fire exactly once.

---

## 9. Known Limitations

- **Max 64 concurrent native-library apps** per daemon process (fixed comptime callback-slot table in `src-zig/bridge/bridge.zig`).
- **Identical `.so` path sharing**: `dlopen` deduplicates by path/inode, so two distinct apps should ship separate `.so` files (distinct `.so` files are isolated via `RTLD_LOCAL`).
- **No port-per-app fallback implemented**: relies on Chromium's RFC 6761 `*.localhost` loopback resolution. (Confirmed working on `/usr/bin/chromium` on Linux.)
- **`fileServer: false` (dev server) apps** are not yet proxied/bridged through the daemon; use `"daemon": false` or `AEROGEL_NO_DAEMON=1` for Vite dev workflows.
- **Platform coverage**: daemon mode runs on Linux and is built (not run) for macOS/FreeBSD through the generic POSIX backends (AF_UNIX + `getpeereid` + `flock` + self-pipe wake). Landlock is Linux-only; elsewhere the worker runs unsandboxed with a logged `[SECURITY WARNING]`. On Windows the IPC, event-loop and fd backends return `error.Unsupported`, so launchers fall back to standalone. See `docs/platform.md` for the porting plan.
- **Single-app `onLaunch` delivery**: sent as the event `launch` to all connected WebSocket clients of that app. For multi-window apps (`singleInstance: false`) reusing a specific `instanceKey` window, the page should check `args.instanceKey` (or `window["🦆"].launchArgs.instanceKey`) to filter.
- **Native file grants are app-scoped, not window-scoped.** `ag_file_grant`/`ag_file_revoke` create grants in the app's registry under scope `0`; they stay valid until revoked by the module or the app unloads, regardless of which window called them. Only launcher-argument grants are automatically window-scoped and revoked on target close. Per-window native scoping would require passing a window identity through the native host API.
- **One worker for all blocking work.** A long save (`fsync`, or an append's hash and copy of a large base) delays chunk writes and first-time gzip queued behind it. The loop itself keeps serving.
- **Still compressed on the loop thread:** large blobs (`/_aerogel/blob/<id>`), large bridge reply frames, and packaged (non-disk) assets.
- **Standalone mode does not keep HTTP connections alive** (only the daemon does).
