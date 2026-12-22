# Aerogel Shared Daemon Mode

Daemon mode lets many independent microapp launchers (for example `md-pdf file.pdf`) share **one warm Aerogel host and one Chromium instance**, so opening a window takes ~140–160 ms (and ~39 ms to reuse an existing single-instance window) instead of a cold browser start. The daemon starts on demand and exits cleanly after an idle timeout with no open windows.

Standalone mode (`aerogel --config ...`) continues to work unchanged.

---

## 1. Architecture

Implemented as the `aerogel daemon` subcommand on the existing `aerogel` binary (rather than a separate `aerogeld` executable) to avoid duplicating build targets, packaging logic, and dependencies. Both `aerogel` and `aerogel-prod` default to stripped `ReleaseSmall` (~722 KB); `aerogel-debug` stays `Debug` (~30 MB). Client autostart prefers a sibling `aerogel-prod`, then `aerogel`.

One long-lived `aerogel daemon` process owns:

1. **One event-loop thread** (main thread): a single `poll()` loop multiplexes the Unix control socket, the HTTP listener, every bridge WebSocket (`src-zig/daemon/ws_conn.zig`), the Chromium CDP pipe (`src-zig/daemon/cdp_host.zig`), and an `eventfd` wakeup for native worker replies/pub-sub.
   - Zero `std.Io.Threaded` pool threads, zero CDP reader thread, zero thread per WebSocket connection.
   - Evaluated Zig 0.17.1's `std.Io.Uring` backend, which is not wired into `std.process.Init` by default and depends on kernel `io_uring` being enabled (often disabled in hardened containers); a small explicit `poll()` loop is simpler, portable across Linux kernels, and avoids fiber/runtime overhead.
   - Window opening (`PendingLaunch` state machine in `src-zig/daemon/daemon.zig`) uses non-blocking `cdp.sendAsync` callbacks so `Page.navigate` and `PWA.install` never deadlock the single event loop while Chromium fetches HTTP/WebSocket resources from the daemon.
2. **One Chromium instance** with an isolated profile (`$XDG_DATA_HOME/aerogel/daemon-browser` or `--profile-dir`), launched lazily on the first `launch` request with `--remote-debugging-pipe` and `--no-startup-window`.
3. **One HTTP server** bound to `127.0.0.1:<port>` (ephemeral port by default, or `--port`) with a top-level `Host`-header router (`daemon_router`).
   - Each app gets an unbound `HTTPServer` (`HTTPServer.initUnbound`) mounted with `bridge_mount.mountWithOptions(..., .{ .exact_origin = true, .ws_upgrade_cb = ... })` and the standard static file server, reusing HTML shim injection, manifest rewriting, mtime-keyed gzip caching (4 MB bounded cap; flate window and ~224 KB `Compress` struct are heap-allocated off-stack), CSP headers, and `isPathAllowed`.
4. **Per-app native modules & Landlock worker threads** (explicit 512 KB stack; `std_options.signal_stack_size = null` removes Zig's 256 KB `.tdata` TLS block per thread):
   - Loaded lazily via `dlopen` (`NativeCapability.load`) the first time an app is launched.
   - Each app with a native library gets **1** dedicated worker thread that applies Landlock (`PR_SET_NO_NEW_PRIVS` + `landlock_restrict_self`, resolving relative paths against the app's `working_dir`) before draining `bridge.native_work_queue`.
   - Native calls are serialized **per app**, not globally across apps.
   - `BridgeServer.installHostApi()` allocates one of 64 comptime-generated C callback trampoline slots so `publish_blob`, `send_message`, and `async_result` always route to the owning app's bridge — even from native pthreads.
5. **Control Unix socket**: `$XDG_RUNTIME_DIR/aerogel/daemon.sock` (fallback `/tmp/aerogel-<uid>/daemon.sock`). `ensurePrivateDir` opens the dir with `O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC`, verifies real directory + `euid` ownership via `statx(AT_EMPTY_PATH)`, and enforces mode `0700` via `fchmod` (failing on error). `daemon.sock` is bound with mode `0600`, `daemon.log` and `daemon.lock` are opened with `O_NOFOLLOW`, and both daemon and client verify peer UID via `SO_PEERCRED`.

---

## 2. Origin & Security Model

- Each app gets a distinct origin: `http://<slug>.localhost:<port>`.
  - `<slug>` is a DNS-safe label (≤ 63 chars) derived from `appId` by `src-zig/daemon/origin.zig`. Already-clean lowercase DNS labels (including UUIDs and names like `md-pdf`) pass through verbatim; anything else is normalized and suffixed with an 8-hex Wyhash so distinct app IDs cannot collide.
  - If two different config files declare the same `appId`, the second slug is salted with the config key hash so they still get distinct origins.
- Chromium resolves `*.localhost` to loopback (RFC 6761) without DNS or `/etc/hosts`, giving each app isolated `localStorage`, IndexedDB, cookies, permissions, and service workers.
- **Host-header routing** requires the exact daemon port and a single `<slug>.localhost` label (rejects bare `localhost`, `127.0.0.1`, nested subdomains like `a.b.localhost`, and mismatched ports with `404`).
- **Strict Origin validation** (`exact_origin = true`) rejects cross-app origins (`http://app-a.localhost:<port>` → `app-b`'s `/_aerogel/ws`) and loopback aliases (`http://127.0.0.1:<port>`) with `403`.
- **Per-app CSPRNG bridge secrets**: each daemon app generates a fresh 128-bit secret from `getrandom(2)` / `/dev/urandom` (`socket_util.secureRandomHex16`). Presenting App A's secret on App B's WebSocket closes the socket immediately.
- **Blob isolation**: `/_aerogel/blob/<id>` is routed through the `Host` header to that app's `BridgeServer` only.
- **Environment forwarding**: launchers forward only an explicit allowlist (`LANG`, `LC_ALL`, `LC_CTYPE`, `TERM`, `HOME`, `USER`, `TMPDIR`, `DISPLAY`, `WAYLAND_DISPLAY`, `XDG_*`) plus any caller-specified `extra_env_keys`.

---

## 3. Control Socket Protocol (`v = 1`)

Newline-delimited JSON objects over the Unix domain socket (max 256 KB per message):

| Command | Request | Response |
|---|---|---|
| `ping` | `{"v":1,"cmd":"ping"}` | `{"v":1,"ok":true,"pid":...,"port":...,"browserAlive":true,"apps":1,"windows":1,"idleExitMs":300000,"uptimeMs":...}` |
| `list` | `{"v":1,"cmd":"list"}` | `{"v":1,"ok":true,"apps":[{"appId":"...","origin":"...","windows":1,"nativeLoaded":true,"singleInstance":false,"unloadOnClose":false,"targets":["..."]}]}` |
| `launch` | `{"v":1,"cmd":"launch","configPath":"...","appDir":"...","variant":"...","argv":["..."],"cwd":"...","env":{...},"instanceKey":"..."}` | `{"v":1,"ok":true,"appId":"...","origin":"...","url":"...","targetId":"...","reused":false}` |
| `shutdown` | `{"v":1,"cmd":"shutdown"}` | `{"v":1,"ok":true}` |

Errors return `{"v":1,"ok":false,"code":"...","error":"..."}`.

---

## 4. Launch Args & Window Opening

- **Standard apps**: `Target.createTarget({ url: "about:blank", newWindow: true })` → `Target.attachToTarget({ flatten: true })` → `Page.addScriptToEvaluateOnNewDocument` (injects bridge shim + initial `launchArgs` **before** any app JS runs, avoiding both races and extra reloads) → `Page.navigate`.
- **PWA apps** (`"pwa": true`): installs the manifest into the shared daemon profile if needed via `PWA.install` + `PWA.changeAppUserSettings`, then opens via `PWA.launch` (standalone frame / Window Controls Overlay), attaching and reloading with the injected shim; falls back to `Target.createTarget` if `PWA.launch` fails.
- **In-page API** (`window["🦆"]` / `window.aerogel`):
  - `launchArgs` (read-only getter): `{ launchId, argv, cwd, env, reused, instanceKey? }` (or `null` in standalone mode).
  - `onLaunch(cb)`: subscribes to subsequent launches pushed to a reused window; returns an unsubscribe function.
  - Subsequent launches are also broadcast as topic `"launch"` over the existing bridge pub/sub, so `onMessage("launch", cb)` receives the UTF-8 JSON bytes as well.
- **Window reuse**:
  - `"singleInstance": true` in `aerogel.cfg.json`: reuses the app's existing window, focuses it via `Target.activateTarget`, and pushes the new `launch` payload.
  - `instanceKey` on the `launch` request (e.g. a canonical file path for single-window-per-file tools like `md-pdf`): reuses the window matching that exact key and pushes the new `launch` payload.

---

## 5. Lifecycle & Crash Recovery

- **Tracking**: `Target.targetDestroyed` and `Target.detachedFromTarget` remove targets from the app and decrement `IdleTimer.active_windows`.
- **Native module retention**: configured per app via `"unloadOnClose"` in `aerogel.cfg.json` (default `false` — keep warm until daemon exit, because `dlclose` is unsafe for some native libraries such as GStreamer). When `true`, the daemon drains in-flight HTTP refs, stops the worker thread, tears down the bridge/sub-server, and calls `dlclose` when the app's last window closes.
- **Idle exit**: `--idle-timeout <ms>` (default `300000` = 5 min; `0` disables). When no windows are open for the full timeout, the daemon sends `Browser.close`, waits briefly (falling back to SIGTERM/SIGKILL), stops the HTTP server, unlinks `daemon.sock`, and exits `0`.
- **Chromium crash recovery**: EOF on the CDP pipe marks `browserAlive = false`, clears tracked targets, unloads `unloadOnClose` apps, and restarts the idle clock. The next `launch` request respawns Chromium and re-attaches automatically.

---

## 6. CLI & Launcher Client API

### CLI

```bash
# Start daemon manually (normally autostarted by launchers)
aerogel daemon [--socket <path>] [--port <port>] [--idle-timeout <ms>] [--profile-dir <dir>] [--browser <path>]

# Inspect / control running daemon
aerogel daemon ping [--socket <path>]
aerogel daemon list [--socket <path>]
aerogel daemon shutdown [--socket <path>]

# Launch an app through the daemon (autostarts daemon if needed)
aerogel launch --config <path> [--variant <name>] [--workingDir <dir>] [--instance-key <key>] [--no-daemon] [-- <argv...>]
```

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

When no daemon is running, `aerogel.client.launch` acquires `$XDG_RUNTIME_DIR/aerogel/daemon.lock` (`flock`), re-checks the socket (avoiding races when two launchers start simultaneously), spawns `aerogel daemon` detached (`setsid`, stdout/stderr redirected to `daemon.log`), waits for `ping`, and sends `launch`.

**Fallback to standalone** happens **only** if:
- `AEROGEL_NO_DAEMON=1` (or `true`) is set,
- `--no-daemon` / `options.no_daemon = true` is passed,
- the app's `aerogel.cfg.json` sets `"daemon": false`, or
- the daemon binary cannot be started or reached (when `fallback_standalone = true`, the default).

Once the daemon accepts the launch request, **the client never falls back to standalone** (even on error or disconnect); it logs the daemon error and exits non-zero so a duplicate standalone browser window is never spawned.

---

## 7. Wayland Window Identity & Sizing (niri / Chrome 159)

Measured live with `/usr/bin/chromium` (`Chrome/159.0.8154.58`) and `niri msg --json windows`:

- **`Target.createTarget` (`newWindow: true`)**: reports generic `app_id: "chromium"` and `title: "<page title> - Chromium"`. Compositor rules can only match by `title`, not `app_id`.
- **`Target.createTarget` `width`/`height`**: ignored on initial tiled map (`640×420` opened at `[936, 1014]`).
- **`Browser.getWindowForTarget` + `Browser.setWindowBounds`**: **works on Wayland/niri** — `setWindowBounds({ width: 520, height: 340 })` resized the window to `[500, 298]` (Chromium reported bounds `532×340`, clamped near its minimum width).
- **`PWA.launch` (`"pwa": true`)**: gives each app a **unique, stable Wayland `app_id`** of the form `chrome-<32-char-id>-Default` (observed: `chrome-bghbgolbicbimfpeeeicllaejfcaggid-Default`) and omits `" - Chromium"` from the title (`"Aerogel PWA Probe"`), so niri rules can match per app via `match app-id="^chrome-<id>-Default$"`.
  - Follow-up bug observed: in the current `PendingLaunch` PWA path, `Page.addScriptToEvaluateOnNewDocument` on the session returned by `PWA.launch` failed with `'Page.addScriptToEvaluateOnNewDocument' wasn't found` (though the page still connected over `/_aerogel/ws` via the HTML-injected `<meta>` + `<script src="/_aerogel/aerogel.js">`).

---

## 8. Known Limitations

- **Max 64 concurrent native-library apps** per daemon process (fixed comptime callback-slot table in `src-zig/bridge/bridge.zig`).
- **Identical `.so` path sharing**: `dlopen` deduplicates by path/inode, so two distinct apps should ship separate `.so` files (distinct `.so` files are isolated via `RTLD_LOCAL`).
- **No port-per-app fallback implemented**: relies on Chromium's RFC 6761 `*.localhost` loopback resolution. (Confirmed working on `/usr/bin/chromium` on Linux.)
- **`fileServer: false` (dev server) apps** are not yet proxied/bridged through the daemon; use `"daemon": false` or `AEROGEL_NO_DAEMON=1` for Vite dev workflows.
- **Linux-only control socket / Landlock / `SO_PEERCRED`**: daemon Unix socket + `flock` + `setsid` autostart targets POSIX/Linux; Windows falls back to standalone.
- **Single-app `onLaunch` delivery**: pushed via `bridge.enqueueMessage("launch", ...)` which broadcasts to all connected WebSocket clients of that app. For multi-window apps (`singleInstance: false`) reusing a specific `instanceKey` window, the page should check `args.instanceKey` (or `window["🦆"].launchArgs.instanceKey`) to filter.
- **File grants (`/_aerogel/file/<token>`, see docs/files.md) don't work in daemon mode yet.** Daemon-hosted apps get no `FileGrants` registry, so `ag_file_grant` returns -1. The native callbacks are already routed per app (each callback slot carries `grant_file`/`revoke_file`), so only the registry and launch-argument grants are missing.
- **HTTP requests are handled to completion on the event loop thread.** `acceptHttpConnections` calls `handleConnection` synchronously, so a slow client, a large static file, or (once grants are wired in) a large file GET/PUT blocks every app's windows until it finishes. Normal page loads are small enough not to notice. Slow work needs to move off the loop (non-blocking writes driven by POLLOUT, or a small worker pool for file I/O).
