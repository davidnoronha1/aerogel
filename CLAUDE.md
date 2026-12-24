# Aerogel

Aerogel runs a native-code "microapp" inside a real browser window: a native Zig host
launches a browser, points it at a local web page (its own file server, or a
Vite dev server), and gives that page's JS a fast, authenticated channel to
call into a native (C/Zig) library. `diskspace`, `gsnode`, and `bridge_demo`
(`demo`) are three such microapps built on the same host.

## Repo layout

- `src-zig/` — the native Zig host (`main.zig`, `lib.zig` public package API, `app.zig` app
  lifecycle, `bridge/bridge.zig`, `browser/js_api.zig`,
  `browser/launch.zig`, `protocol/cdp.zig`, `protocol/pwa.zig`, `server/bridge_http_server.zig`,
  `net/ws_frame.zig`, `net/socket.zig`, `native.zig`, `config.zig`,
  `package.zig`, `tool.zig` (`aerogel-tool`), `installer.zig`, `util/`).
- `runtime/aerogel.h` / `aerogel.js` / `aerogel_export.h` / `aerogel.zig` — the native-side and
  JS-side runtime shared by every microapp (the flat-arena schema layer, blob
  helpers, function export macros; `aerogel.zig` is the pure-Zig SDK with comptime reflection).
- `diskspace/`, `gsnode/`, `demos/bridge_demo/` — individual microapps. Each has its own
  `native/` (C or Zig sources) and a TypeScript frontend: Preact in `diskspace` (Vite) and
  `bridge_demo` (`bun build`), Preact with `@xyflow/react` in `gsnode` (Vite).
- `ui/` — `@aerogel/ui`: `AppTheme` (Radix Themes, set up the same for every app; wrap the page in it
  once) and the few components Radix has no equivalent for. Apps use `@radix-ui/themes` and
  `lucide-preact` directly; what little CSS is left goes in the component's own `*.module.css`.
  `ui`, `diskspace` and `gsnode` are one bun workspace: run
  `bun install` in the repo root. Nothing in this repo may import from outside it.
- `src-zig/platform/` — the single platform layer (see `docs/platform.md`). **Rule: OS-specific
  code goes only in `src-zig/platform/`.** Everywhere else, no `std.os.linux`, `std.os.windows`,
  raw `std.c`/`std.posix` syscalls, `/proc`, or `builtin.os.tag` behavior switches; call a
  `platform.*` function (add one, with a generic fallback, if it's missing). Keep
  `zig build -Dtarget=x86_64-macos|aarch64-macos|x86_64-windows|x86_64-freebsd` compiling.
- `wlproxy/` — `md-layer-proxy`, a separate Linux-only program that shows Chromium windows as
  layer-shell panels. The rule above doesn't apply to it. `src/wayland.zig` exports its wire format
  and socket code as the package's `wayland` module, for small Wayland clients. `desktop.zig` speaks its control
  protocol; `tests/desktop.zig` checks the two against each other.
- `docs/daemon.md` — shared daemon mode architecture, control socket protocol, origin isolation, lifecycle, and launcher client API.
- `docs/bridge.md` — deep-dive design doc for the data-plane rewrite (read
  this for full rationale; the summary below is derived from it).
- `demos/install_demo/` — installer flow prototype (Preact + htm, no build step).
- `build.zig` — Zig build definitions for `aerogel-prod`, `aerogel-debug`, `aerogel-tool`, etc.

## Data architecture: two planes, kept deliberately separate

Each microapp window has **two independent channels** to the host process,
each doing one job:

### 1. Control plane — CDP (`src-zig/protocol/cdp.zig`, `src-zig/daemon/cdp_host.zig`)

The host launches the browser with remote debugging enabled and attaches over
the Chrome DevTools Protocol. CDP is used **only** for what it's good at:

- launching/positioning the browser window,
- page lifecycle,
- injecting the JS shim (`Page.addScriptToEvaluateOnNewDocument`) that seeds
  `window["🦆"]` with the bridge URL, origin, and one-time secret before any
  app script runs.

CDP is *not* used to move application data anymore — see below.

### 2. Data plane — WebSocket bridge (`src-zig/bridge/bridge.zig`)

JSON goes in WebSocket text frames, in the one format of
`src-zig/protocol/message.zig` (`{id, method, params}` → `{id, result}` or
`{id, error}`; an event has no `id`), which the daemon's socket and
`md-layer-proxy` use too. Pages reach it with `aerogel.call(name, params)`.
Don't add another format.

Bytes go in one binary frame:
`callFn(name, Uint8Array) -> Promise<Uint8Array>` is the entire surface the
app code (`aerogel-types.ts`, `gst.ts`) touches. Underneath, `src-zig/bridge/bridge.zig` opens a
WebSocket to `BridgeServer` and every call is one round-trip:

```
 request:  u32 token | u16 fnId  | u16 flags | payload   (JS -> host)
 response: u32 token | u16 status| u16 flags | payload   (host -> JS)
```

Correlation is by `token` in the header (not FIFO pop order), so concurrent/
out-of-order calls resolve correctly.

This replaced the old design (`WorkSystem.cs`, now deleted) which piggybacked
data on CDP: each `callFn` cost **five** `Runtime.evaluate`/`IO.*` round-trips,
two base64 conversions, and a full V8 source-string parse per call, and
silently truncated any payload over 1 MB. See `docs/BRIDGE.md` §1 for the full
trace and the bugs (unbounded pointer leak, LIFO pairing that breaks under
concurrency, dead `send`/`fcallFn`/`xcallFn` message kinds) that the rewrite
deletes rather than patches.

**Where the bridge listens** (decided per-app from config, see `src-zig/app.zig`):

| `fileServer` | Bridge listens on | Origin relationship |
|---|---|---|
| `true` | the file server's own `HttpListener`, on `port` | same-origin, no CORS |
| `false` (every current app config) | its own `HttpListener` on a probed free port | cross-origin from Vite's `port` |

**Auth, because a local WebSocket is reachable by any page/process, unlike a
CDP binding:**

- `BridgeServer.Secret` — random 128-bit, generated per process, delivered
  only inside the injected shim source (so only the attached target ever sees
  it). First frame on the socket must present it or the connection is closed.
- `Origin` header is validated against the app's own origin.
- Blob handle ids (below) are random 64-bit and one-shot, not sequential.

### 3. Large payloads — blob handles (`GET /_aerogel/blob/{id}`) and file grants (`/_aerogel/file/{token}`)

See `docs/files.md` for the capability-based file streaming endpoint (`GET`/`HEAD` byte ranges with `pread`, `PUT` atomic streaming save, incremental `copy_file_range` append save, 128-bit CSPRNG tokens, `O_NOFOLLOW` + strong ETag checks, never compressed). Use file grants whenever reading or writing large local files; use blob handles for generated in-memory payloads.

Two directions, handled differently:

- **JS → native (upload):** no special path needed. `HttpListener` reassembles
  the frame body and it reaches `CallByteFn` as a `Span<byte>`; there is no
  1 MB cap like the old `IO.read`.
- **native → JS (download):**
  - *small/consumed-as-bytes* results (parse a message, feed a decoder):
    inline in the response frame body (`ArrayBuffer`, no base64). Practical
    ceiling ~32 MB per frame — a WebSocket message is delivered whole, and
    very large single frames make the client reset the connection.
  - *browser-consumed* payloads (image, video, downloadable file): native
    calls `ag_blob(data, len, mime, AG_BLOB_OWNED)`, which parks
    `(ptr, len, mime)` host-side and returns a `u64` handle. JS turns that into
    `blobUrl()`, an absolute URL (so it resolves against the bridge even when
    the bridge is cross-origin from the Vite dev server) served straight off
    the native pointer via `UnmanagedMemoryStream` — zero copy, freed after
    read, one-shot (a replay 404s).

### 4. Long-running native work — async functions, not polling

A native function can be declared `AEROGEL_EXPORT_ASYNC(fn, in_t, out_t)` /
`AEROGEL_EXPORTA_ASYNC(fn, out_t)` (`runtime/aerogel_export.h`) instead of the
plain `AEROGEL_EXPORT`/`AEROGEL_EXPORTA`. Such a function is called
synchronously just long enough to kick off real work — typically spawning an
OS thread — and returns nothing itself; whenever the result is actually ready
(inline, for a fast validation failure, or from a background thread minutes
later) it calls a generated `fn##_complete(token, &out_t)` helper, which
delivers the reply through `aerogel_host_api.async_result`.

**This needs no new wire protocol and no new JS API.** The host simply holds
the call's `token` open in `src-zig/bridge/bridge.zig`'s pending-call table and sends the
normal `StatusOk`/`StatusError` reply once `async_result` fires — `call()`/
`callFn()` on the JS side are unchanged; their promise just resolves later.
The manifest marks each function `"async": true` for introspection, but
callers don't need to check it.

`diskspace`'s `start_scan` is the example: `scan.c` no longer has a
`scan_step` RPC or any polling — `start_scan` spawns a background thread that
walks the whole tree via `scan_slice_locked()` and delivers one `scan_result`
(counts only) when done. Everything else (`get_tree_node`, `get_node_path`)
can run concurrently with an in-progress scan; both sides of that
concurrency are guarded by a `platform_mutex` embedded in `scan_state`
(`diskspace/native/src/platform_thread.h/.c`, a tiny pthreads/Win32 shim —
**alignment matters**: the mutex storage must be `_Alignas(max_align_t)` or a
misaligned embedded `pthread_mutex_t` corrupts its futex word and aborts the
process; this was a real, TSan-confirmed bug during development, not a
hypothetical). `diskspace/src/useScan.ts` has no server-driven progress
either — it refetches the visible tree on its own timer while `scanning` is
true, which works because `get_tree_node` is safe to call concurrently with
the scan thread.

### 5. Basic pub/sub — messages outside the call/reply model

Independent of both the above: `ag_send(topic, data, len)`
(`runtime/aerogel.h`) lets native code push a named, un-requested message to
every attached page (`aerogel_host_api.send_message` → `src-zig/bridge/outbox.zig`'s
`Outbox.sendBytes`, flag `FlagMessage`, always token 0), and
`window["🦆"].send(topic, bytes)` lets JS push one to native (relayed to the
library's *optional* `__aerogel_on_message` export via
`NativeCapability.TrySendMessageToNative` — a library that doesn't define it
just doesn't receive messages, silently). `window["🦆"].onMessage(topic, cb)`
subscribes on the JS side. Nothing in `diskspace`/`gsnode`/`demo` uses this
yet; it exists as generic infrastructure for the next thing that needs
push-without-a-request (a device-attached event, a log stream), so it isn't
coupled to any one app's schema.

### 6. Compression

`docs/BRIDGE.md` §5 found payload size "free" up to tens of MB — round trips,
not bytes, were the cost — so compression is scoped narrowly, to where it
actually matters:

- **Blob GET** (`/_aerogel/blob/{id}`) negotiates real `Content-Encoding:
  br`/`gzip` against `Accept-Encoding`, but only for text/structured mime
  types above `CompressionThreshold` (8 KB) — re-gzipping an already-
  compressed image/video/audio blob wastes CPU and can grow it.
- **Large inline WS response frames** (e.g. a `get_tree_node` reply with
  thousands of entries) get gzip applied host-side above the same threshold,
  flagged via response `flags` bit 1 (`FlagCompressed`), only when it actually
  shrinks the payload (`GzipJob` in `src-zig/server/bridge_http_server.zig`) — otherwise the original
  zero-copy path (`SendNativeAsync`) is used untouched. Decompressed
  client-side with the browser's built-in `DecompressionStream`
  (`runtime/aerogel.js`'s `gunzip`), so there's no bundled inflate library.
- **Not done**: WebSocket `permessage-deflate` (RFC 7692) — .NET's
  `HttpListener`-based `AcceptWebSocketAsync` has no extension-negotiation
  API for it (that's a Kestrel-only feature), and hand-rolling the extension
  wasn't judged worth it given the "bytes are free" finding above.

### Schema layer (message encoding) — separate concern from the transport

`docs/bridge.md` §4 is explicit that the wire format was never the bottleneck
(transport was) and measures ~33–155 µs/call after the rewrite, payload-size
mostly free at that scale. Status:

- `diskspace` runs on the **flat arena** scheme: `runtime/aerogel.h` +
  `runtime/aerogel.js`, no codegen, no `.proto`, no generated files — layout
  comes from C macros in each app's `native/src/schema.h`, published to the
  browser at handshake time.
- `bridge_demo` runs on the **pure Zig** flat-arena SDK: `runtime/aerogel.zig` +
  `runtime/aerogel.js`, no codegen, no `.proto` — layout comes from Zig
  `extern struct` comptime reflection (`AgMsg`/`AgField`), with
  `aerogel-tool types` generating `aerogel-types.ts` via `TypedBridgeClient`.
- `gsnode` also runs on the **flat arena** scheme: `runtime/aerogel.h` +
  `runtime/aerogel.js`, with `native/src/schema.h` and `native/src/exports.c`,
  no `.proto`, no generated code, and no protobuf-c dependency. `call()` writes
  typed arena requests and resolves to lazy views; its TS service converts
  those views into plain objects for the UI (including mapping repeated
  key/value entries back to `Record<string, string>`).
- Do not port more apps to protobuf, and do not add a new schema mechanism,
  without re-reading `docs/bridge.md` §4 — the options (keep protobuf but
  runtime-load the JSON descriptor / X-macro reflection / flat arena) and why
  flat arena won for `diskspace` are laid out there.

### Known/deliberate limitations

- Native calls are serialized host-side (`_nativeLock`) because the native
  libraries hold non-reentrant global state (`diskspace`'s `scan_state`,
  `gsnode`'s `gs_init_done`); the receive loop itself is not serialized. This
  only covers calls made *through the dispatch path* — an async function's
  spawned background thread (§4) runs unserialized against everything else by
  design, and is responsible for its own locking if it touches shared state
  (see `scan_state.lock` above).
- Dispatch via `Task.Run` means back-to-back calls can reach native in either
  order — not a regression (the old CDP-era LIFO path reordered too), but not
  FIFO either.
- `WorkSystem.cs`'s dead message kinds are gone with the file; check for any
  other now-unreachable code referencing the old CDP data path before adding
  new call kinds.
- The Zig host (`src-zig/`) builds clean with `zig build` (and tests pass via `zig build test`).
  The native C side (`diskspace/native`) was built, run, and stress-tested (ThreadSanitizer,
  a multi-threaded scan-vs-concurrent-reads harness) — see git history around this note for
  what that surfaced (a real misaligned-mutex bug, now fixed in `platform_thread.h`).

## Browser support

The host supports Chromium-family browsers (Chrome/Edge/Brave/Chromium) via CDP
(`src-zig/protocol/cdp.zig`). Firefox is not supported.

The data plane described above (the bridge WebSocket) is browser-agnostic: it's
a plain `WebSocket` the page's own JS opens. The control plane handles browser
discovery, launch flags, and shim injection.

## Working in this repo

- Build host binaries: `zig build` (outputs `aerogel-prod`, `aerogel-debug`, `aerogel`, `aerogel-tool` in `zig-out/bin/`)
- Run daemon host / client: `aerogel daemon [ping|list|shutdown]` and `aerogel launch --config <path> [-- <argv...>]` (see `docs/daemon.md`; `aerogel --config <path>` remains standalone)
- Run tests: `zig build test`
- Package an app: `make package` or `zig build package -- ...`
- Generate typed bindings: `aerogel-tool types --library ./native/libnative.so --output ./js/aerogel-types.ts`
- `callFn`'s signature (`name, Uint8Array -> Promise<Uint8Array>`) is a
  contract every app frontend relies on; changes to the framing above it
  should not require app code changes, per the design goal in `docs/bridge.md`.
- Each microapp's `aerogel.cfg.json` sets `fileServer` — check it before assuming
  same-origin behavior; every current app config uses `fileServer: false`
  (Vite serves the page), which is the standalone-bridge-port path.
