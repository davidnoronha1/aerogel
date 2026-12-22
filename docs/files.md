# Aerogel File Capability (`/_aerogel/file/<token>`)

Aerogel provides a generic, capability-based HTTP endpoint for streaming large local files in both directions without loading them into WebSocket frames or buffering whole payloads in memory.

## Design

- **Grants** (`src-zig/files/grants.zig`): `FileGrants` maps random **128-bit CSPRNG** tokens (32 lowercase hex characters, generated via `getrandom(2)` on Linux / `std.Io.random` elsewhere) to:
  - one canonical absolute regular file path (`realpath`),
  - explicit rights (`read`, `write`),
  - the file's `(dev, ino, size, mtime_sec, mtime_nsec)` strong identity and POSIX mode.
- **URLs never carry paths.** Unknown, malformed, or revoked tokens return `404 Not Found`.
- **Two grant sources** (page JS can never mint grants):
  1. **Host / launcher (Zig library API)**:
     ```zig
     const info = try app.files.?.grantWithInfo(path, .{ .read = true, .write = true });
     // or: const token = try app.files.?.grant(path, .{ .read = true, .write = true });
     _ = app.files.?.revoke(&info.token);
     ```
  2. **Native module (optional host API callbacks, ABI backwards-compatible)**:
     - C (`runtime/aerogel.h`): `ag_file_grant(path, AG_FILE_READ | AG_FILE_WRITE, out_token, 32)` / `ag_file_revoke(token)`
     - Pure Zig (`runtime/aerogel.zig`): `aerogel.ag_file_grant(path_z, aerogel.AG_FILE_READ | aerogel.AG_FILE_WRITE, &token)` / `aerogel.ag_file_revoke(token_z)`
     - Older native libraries that only know the first 3 fields of `aerogel_host_api` continue to load unchanged.
- **Lifecycle**: revoke explicitly when replacing a document; all remaining grants are revoked automatically in `App.deinit()`.
- **JS helper**: `window.aerogel.fileUrl(token)` (also `AEROGEL.fileUrl(base, token)` in `runtime/aerogel.js`) returns the absolute URL `<origin>/_aerogel/file/<token>`.

## HTTP Semantics

All responses set `Cache-Control: no-store`, `X-Content-Type-Options: nosniff`, and are **never compressed**.

### `GET` / `HEAD /_aerogel/file/<token>`
- `Accept-Ranges: bytes`, exact `Content-Length`, `Content-Type` from file extension (`src-zig/util/mime.zig`), strong `ETag` (`"<dev>-<ino>-<size>-<mtime_sec>-<mtime_nsec>"`).
- **Range requests**: supports `bytes=a-b`, `bytes=a-`, `bytes=-n` → `206 Partial Content` + `Content-Range`; unsatisfiable → `416 Range Not Satisfiable`. For multi-range headers, Aerogel serves the **first satisfiable range**.
- **Conditional requests**: honours `If-Range` (strong ETag only; mismatch falls back to `200 OK` full file) and `If-None-Match` (`304 Not Modified`).
- **External change detection**: if the file's `(dev, ino, size, mtime)` changed since the grant or last save, returns `412 Precondition Failed` with the current `ETag` instead of mixing bytes from two versions.
- **Bounded memory**: streams via `pread(2)` in 256 KiB chunks; `HEAD` writes exact `Content-Length` without reading file data.

### `PUT /_aerogel/file/<token>` (write grants only)
- Returns `403 Forbidden` for read-only grants.
- Requires `If-Match: "<etag>"` matching the current file unless `X-Aerogel-Force: 1` is sent; missing or mismatched → `412 Precondition Failed` with current `ETag`, `X-Aerogel-Size`, `X-Aerogel-Mtime-Ms`, and JSON body.
- **Streaming atomic save**: `HTTPServer.handleConnection()` defers body reading for `PUT /_aerogel/file/*` so the body streams directly into a unique temp file in the same directory (`O_CREAT|O_EXCL|O_WRONLY|O_NOFOLLOW`), preserves POSIX mode via `fchmod`, calls `fsync`, closes, atomically `rename`s over the target, `fsync`s the parent directory, and updates the grant's stored identity.
- **Append-style incremental save** (for formats like PDF): send `X-Aerogel-Base-Length: <N>` and `X-Aerogel-Base-Sha256: <64-hex>` with only the bytes after offset `N` as the request body. The host verifies the first `N` bytes hash to that value (mismatch or `N > size` → `409 Conflict` so the client falls back to a full `PUT`), copies the verified prefix using `copy_file_range(2)` (with 256 KiB `pread`/`write` fallback), appends the streamed body, `fsync`s, and atomically `rename`s.
- Replies `200 OK` with `ETag`, `X-Aerogel-Size`, `X-Aerogel-Mtime-Ms`, and JSON `{ ok, etag, size, mtimeMs, mode }`.

### `OPTIONS /_aerogel/file/<token>`
- CORS preflight for cross-origin dev setups (`fileServer: false`), allowing only the app's own origin (plus its matching `localhost`/`127.0.0.1` loopback alias).

## Security Model

Because the HTTP server thread is **not** Landlock-sandboxed (unlike the native worker thread), the grant token is the entire HTTP-side security boundary:
- Tokens are 128-bit CSPRNG hex strings (`getrandom(2)`).
- Every `GET`/`HEAD`/`PUT` re-opens the target with `O_NOFOLLOW | O_CLOEXEC`, verifies `S_ISREG`, and checks the strong `(dev, ino, size, mtime)` identity. Symlink swaps fail with `412`.
- Path traversal (`..`, extra slashes) cannot match the strict `[0-9a-f]{32}` token check and returns `404`.
- Strict `Origin` validation rejects cross-origin callers with `403`, and CORS headers are echoed only for the app's own origin.
- Native code cannot bypass the HTTP layer's Landlock rules when the worker thread is sandboxed; `grant_file` itself validates with `O_NOFOLLOW` and `realpath`.
