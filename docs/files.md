# Aerogel File Capability (`/_aerogel/file/<token>`)

Aerogel provides a generic, capability-based HTTP endpoint for streaming large local files in both directions without loading them into WebSocket frames or buffering whole payloads in memory.

## Design

- **Grants** (`src-zig/files/grants.zig`): `FileGrants` maps random **128-bit CSPRNG** tokens (32 lowercase hex characters, generated via `platform.random`: `getrandom(2)` on Linux, `arc4random_buf` on macOS/BSD, `/dev/urandom` fallback) to:
  - one canonical absolute regular file path (`realpath`),
  - explicit rights (`read`, `write`),
  - the file's `(dev, ino, size, mtime_sec, mtime_nsec)` strong identity and POSIX mode,
  - an optional owner `scope` (default `0` = app-wide).
- **URLs never carry paths.** Unknown, malformed, or revoked tokens return `404 Not Found`.
- **Two grant sources** (page JS can never mint grants):
  1. **Host / launcher (Zig library API)**:
     ```zig
     const info = try app.files.?.grantWithInfo(path, .{ .read = true, .write = true });
     // or: const token = try app.files.?.grant(path, .{ .read = true, .write = true });
     // or scoped: app.files.?.grantWithInfoScoped(path, .{ .read = true }, scope)
     _ = app.files.?.revoke(&info.token);
     // later: _ = app.files.?.revokeScope(scope);
     ```
  2. **Native module (optional host API callbacks, ABI backwards-compatible)**:
     - C (`runtime/aerogel.h`): `ag_file_grant(path, AG_FILE_READ | AG_FILE_WRITE, out_token, 32)` / `ag_file_revoke(token)`
     - Pure Zig (`runtime/aerogel.zig`): `aerogel.ag_file_grant(path_z, aerogel.AG_FILE_READ | aerogel.AG_FILE_WRITE, &token)` / `aerogel.ag_file_revoke(token_z)`
     - Older native libraries that only know the first 3 fields of `aerogel_host_api` continue to load unchanged.
- **Lifecycle**: revoke explicitly when replacing a document; `revokeScope(scope)` drops every grant tagged with that scope; all remaining grants are revoked automatically in standalone `App.deinit()` and in daemon `DaemonApp.deinit()` (after the bridge/sub-server stop).
- **JS helper**: `window.aerogel.fileUrl(token)` (also `AEROGEL.fileUrl(base, token)` in `runtime/aerogel.js`) returns the absolute URL `<origin>/_aerogel/file/<token>`.

## Daemon Mode

Each daemon-hosted app has its own `FileGrants` registry created when the app is lazily loaded and freed when the app unloads. The registry is attached to the app's `BridgeServer` (`BridgeServer.files`) and served by the app's unbound sub-server, so `/_aerogel/file/<token>` is routed by the `Host` header to that app's registry only:

- Tokens are **isolated per app origin**. Presenting app A's valid token on app B's origin (`Host: app-b.localhost:<port>`) returns `404` for `GET`, `HEAD`, `PUT`, and `OPTIONS`; app A's own origin still resolves it.
- Native `ag_file_grant`/`ag_file_revoke` callbacks operate on the owning app's registry under scope `0` (app-wide: valid until revoked or the app unloads). They are not automatically revoked when a window closes; per-window native scoping is not implemented.
- **Explicit launcher files are granted; `argv` is never scanned implicitly.** Bare `argv` entries stay unchanged in `launchArgs.argv` and grant nothing by default. Launchers request grants explicitly:
  - CLI: `aerogel launch --config ... --file PATH --file-rw PATH -- <argv...>` (repeatable; `--file` gives read, `--file-rw` requests read-write).
  - Zig client API: `LaunchOptions.files: []const LaunchFileRequest` where `LaunchFileRequest = { path, access: .read | .read_write }` (defaults to empty). Paths resolve in the launcher process against its `cwd`/credentials (`realpath` + `O_NOFOLLOW` + readable regular file) and deduplicate by canonical path, keeping the strongest requested access. Missing/unreadable/non-regular explicit requests fail the launch. A `.read_write` request on a file the launcher cannot write is downgraded to read-only and reported in `LaunchResult.files` (`{ path, requested, granted }`, also printed as `files` in CLI JSON output).
  - The client sends only those resolved requests in the control-socket `launch` request's optional `files` array (`{path, read, write}`); the daemon rejects relative paths and re-opens/re-stats each entry (regular file, `O_NOFOLLOW`) before granting. Grant failures are logged and skipped so a bad file never blocks opening a window.
- **Optional positional-argument opt-in** (`aerogel.cfg.json`): `"launch": { "grantArgFiles": "none" | "read" | "read_write" }`, default `"none"`. When enabled, the daemon grants non-flag positional `argv` entries naming readable regular files (resolved against the launch `cwd`), at most at the configured access level. `"read"` never grants write; `"read_write"` falls back to read-only if the daemon lacks write permission. Paths already requested explicitly are not duplicated or escalated.
- **Launch grants are exposed in `launchArgs.files`**:
  ```json
  {
    "launchId": 1,
    "argv": ["/abs/doc.pdf"],
    "cwd": "/abs",
    "reused": false,
    "files": [
      {
        "path": "/abs/doc.pdf",
        "token": "<32-hex>",
        "etag": "\"<dev>-<ino>-<size>-<mtime_sec>-<mtime_nsec>\"",
        "size": 12345,
        "mtimeMs": 1700000000000,
        "mode": 33188,
        "read": true,
        "write": true
      }
    ]
  }
  ```
  Pages call `window.aerogel.fileUrl(args.files[0].token)` (or `<origin>/_aerogel/file/<token>`) to stream or range-fetch the argument. `files` is omitted when no explicit/config-opted-in file was granted.
- **Where `launchArgs` comes from**: the page gets it from the copy of the shim that the browser launch injects through CDP (`Page.addScriptToEvaluateOnNewDocument`), which runs before any page script. The HTTP-served `/_aerogel/aerogel.js` is fetchable by any local process on the port, so it never carries launch args, tokens or paths; it is built with `launchArgs` null, and its guard leaves the injected object untouched. Without CDP injection (no injected shim), `launchArgs` stays `null` until a `launch` message arrives over the bridge (the daemon's reuse path); the served script itself never supplies it.
- **Window scope and revocation**: launcher grants receive a fresh non-zero scope per launch, owned by the requesting window. Reusing a single-instance / `instanceKey` window revokes the old scope before installing the new one; closing a target (`Target.targetDestroyed` / `detachedFromTarget`) or removing it revokes that window's scope, leaving app-wide scope-`0` grants intact. Failed/pending launches revoke their untransferred scope. Unloading the app or exiting the daemon revokes everything in its registry.

## HTTP Semantics

All responses set `Cache-Control: no-store`, `X-Content-Type-Options: nosniff`, and are **never compressed**.

### `GET` / `HEAD /_aerogel/file/<token>`
- `Accept-Ranges: bytes`, exact `Content-Length`, `Content-Type` from file extension (`src-zig/util/mime.zig`), strong `ETag` (`"<dev>-<ino>-<size>-<mtime_sec>-<mtime_nsec>"`).
- **Range requests**: supports `bytes=a-b`, `bytes=a-`, `bytes=-n` → `206 Partial Content` + `Content-Range`; unsatisfiable → `416 Range Not Satisfiable`. For multi-range headers, Aerogel serves the **first satisfiable range**.
- **Conditional requests**: honours `If-Range` (strong ETag only; mismatch falls back to `200 OK` full file) and `If-None-Match` (`304 Not Modified`).
- **External change detection**: if the file's `(dev, ino, size, mtime)` changed since the grant or last save, returns `412 Precondition Failed` with the current `ETag` instead of mixing bytes from two versions.
- **Platform calls**: every syscall here (`realpath`, `O_NOFOLLOW` opens, `statx`/`fstat` identity, `pread`, `fsync`/`F_FULLFSYNC`, `rename`, `copy_file_range`) goes through `platform.fs` (`src-zig/platform/fs.zig`, see `docs/platform.md`). On Windows those return `error.Unsupported`, so file grants are not available there yet.
- **Bounded memory**: standalone mode streams via `pread(2)` in 256 KiB chunks; `HEAD` writes exact `Content-Length` without reading file data.
- **Daemon mode never blocks on a transfer**: the handler writes only the head and hands the open file and range back to the event loop (`Response.deferred = .file`), which sends at most 256 KiB per `POLLOUT` with `platform.fs.sendFileSlice` and hints read-ahead for the next slice (`platform.fs.adviseWillNeed`). A slow or stalled reader holds only its own connection and is closed after 60 s without progress. See `docs/daemon.md` §1.

### `PUT /_aerogel/file/<token>` (write grants only)
- Returns `403 Forbidden` for read-only grants.
- Requires `If-Match: "<etag>"` matching the current file unless `X-Aerogel-Force: 1` is sent; missing or mismatched → `412 Precondition Failed` with current `ETag`, `X-Aerogel-Size`, `X-Aerogel-Mtime-Ms`, and JSON body.
- **Streaming atomic save**: in standalone mode, `BridgeHttpServer.handleConnection()` defers body reading for `PUT /_aerogel/file/*` so the body streams directly into a unique temp file in the same directory (`O_CREAT|O_EXCL|O_WRONLY|O_NOFOLLOW`), preserves POSIX mode via `fchmod`, calls `fsync`, closes, atomically `rename`s over the target, `fsync`s the parent directory, and updates the grant's stored identity.
- **Append-style incremental save** (for formats like PDF): send `X-Aerogel-Base-Length: <N>` and `X-Aerogel-Base-Sha256: <64-hex>` with only the bytes after offset `N` as the request body. The host verifies the first `N` bytes hash to that value (mismatch or `N > size` → `409 Conflict` so the client falls back to a full `PUT`), copies the verified prefix using `copy_file_range(2)` (with 256 KiB `pread`/`write` fallback), appends the streamed body, `fsync`s, and atomically `rename`s.
- Replies `200 OK` with `ETag`, `X-Aerogel-Size`, `X-Aerogel-Mtime-Ms`, and JSON `{ ok, etag, size, mtimeMs, mode }`.
- **Daemon mode**: the request is dispatched as soon as its head arrives. All checks that need only the headers and a `stat` (`403`, `If-Match`/`412`, base-header `400`s, `N > size` → `409`) run immediately; then the handler creates the temp file and returns an `UploadJob` (`src-zig/files/grants.zig`). Everything that blocks runs on the daemon's single worker thread: before the body, the append's base hash check (`409` on mismatch) and prefix copy; during it, the writes of body chunks (`Content-Length` or chunked, at most 128 KiB in memory); after it, `fsync`, atomic `rename` and the directory sync. The loop then sends the reply. The response bytes and status codes are the same as in standalone mode.

### `OPTIONS /_aerogel/file/<token>`
- CORS preflight for cross-origin dev setups (`fileServer: false`), allowing only the app's own origin (plus its matching `localhost`/`127.0.0.1` loopback alias).

## Security Model

Because the HTTP server thread is **not** Landlock-sandboxed (unlike the native worker thread), the grant token is the entire HTTP-side security boundary:
- Tokens are 128-bit CSPRNG hex strings (`getrandom(2)`).
- Every `GET`/`HEAD`/`PUT` re-opens the target with `O_NOFOLLOW | O_CLOEXEC`, verifies `S_ISREG`, and checks the strong `(dev, ino, size, mtime)` identity. Symlink swaps fail with `412`.
- Path traversal (`..`, extra slashes) cannot match the strict `[0-9a-f]{32}` token check and returns `404`.
- Strict `Origin` validation rejects cross-origin callers with `403`, and CORS headers are echoed only for the app's own origin.
- In daemon mode, each app has a separate registry served only on that app's `Host`/origin, so a token from one app cannot be used on another app's origin (`404`), and unloading the app drops all of its grants.
- Native code cannot bypass the HTTP layer's Landlock rules when the worker thread is sandboxed; `grant_file` itself validates with `O_NOFOLLOW` and `realpath`. Explicit launch-file grants are resolved against the launcher's cwd/credentials (and downgraded to read-only if the launcher cannot write), then independently re-opened and re-stated by the daemon (regular file, `O_NOFOLLOW`) before minting a token. Config-opted-in positional args are validated and access-capped by the daemon (never escalated beyond `grantArgFiles`).

## Built-in filesystem functions

Apps that only need to open and save files can opt in to six built-in bridge
functions (`fs_roots`, `fs_stat`, `fs_list`, `fs_open`, `fs_revoke`, `fs_save_as`)
instead of a native library. They are off unless `builtinFs.roots` is set, and each
must also be listed in `permissions.functions`. `fs_open` returns a grant from this
document's registry. See `docs/builtin_fs.md`.
