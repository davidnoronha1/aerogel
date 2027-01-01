# Built-in filesystem functions (`builtinFs`)

An app that only needs to read and save files can skip writing a native library.
Aerogel offers seven bridge functions for that, built into the host. They are
**off by default**, and they work the same standalone and in the shared daemon.

Source: `src-zig/files/builtin_fs.zig` (path checks, functions), with the
platform calls in `src-zig/platform/fs.zig` (`fdPath`, `linkNoReplace`,
`readDirNames`, `verifies_open_paths`).

## Opting in

Two keys in `aerogel.cfg.json`. Both are required.

```json
{
  "appId": "notes",
  "permissions": {
    "functions": ["fs_roots", "fs_stat", "fs_list", "fs_open", "fs_revoke", "fs_save_as", "fs_mkdir"]
  },
  "builtinFs": {
    "roots": [
      { "path": "documents", "access": "read_write" },
      { "path": "/usr/share/doc", "access": "read" }
    ]
  }
}
```

- `builtinFs.roots` turns the capability on. Each root is a directory. A relative
  path is resolved against the app's working directory. The root is canonicalized
  (symlinks resolved) when the app loads. A root that is missing or not a directory
  disables the capability and logs an error; the app still runs without it.
- A leading `~` or `~/` in a root path is the user's `HOME` (from the launching
  environment). Without a `HOME`, such a root fails to start, like any other bad root.
- `access` is `"read"` (the default) or `"read_write"`. A read root never grants
  write access, neither through `fs_open` nor `fs_save_as`.
- Each function must also be named in `permissions.functions`. Unlike native
  functions, a missing `functions` list does **not** allow built-ins. Listing `"*"`
  does.
- Apps without `builtinFs` get none of these functions, and no new access.

## Paths

- A path is an **absolute** string. A relative path is refused.
- A `..` component is **refused**, not resolved.
- Every symlink is followed (middle components too), and the result must lie inside
  one root. A symlink that points outside a root is refused, as is a path that only
  shares a prefix with a root (`/data/in` is not inside `/data/inside`).
- The file is then opened without following links, and the host asks the kernel
  which path the open descriptor refers to. That path must also lie inside the root.
  Platforms that cannot answer that (anything other than Linux and macOS) refuse to
  run the capability at all.
- Use `fs_roots` to learn the canonical root paths. Build every other path from them.

## Functions

All functions are synchronous and take and return JSON (`aerogel.call`), except
`fs_save_as`, which takes bytes (`aerogel.callRaw`, see below). An error arrives as a rejected
promise whose message is the error name, for example `OutsideRoots`,
`PathAlreadyExists`, `ReadOnlyRoot`, `SymlinkRefused`, `NotRegularFile`.

| Function | Request | Reply |
|---|---|---|
| `fs_roots` | `{}` | `{ roots: [{ path, access }], home }` — `path` is canonical, `access` is `read` or `read_write`; `home` is the canonical `HOME` if it is inside a root, else `""` |
| `fs_stat` | `{ path }` | `{ exists: false }` if missing, else `{ exists: true, kind: "file"\|"directory"\|"other", size, mtimeMs, mode, access }` |
| `fs_list` | `{ path }` (a directory) | `{ entries: [{ name, kind, size, mtimeMs }] }`, sorted by name, no `.` or `..` |
| `fs_open` | `{ path }` (a regular file) | `{ token, path, etag, size, mtimeMs, mode, read, write }` |
| `fs_revoke` | `{ token }` | `{ ok }` — `false` if the token is unknown or already revoked |
| `fs_save_as` | binary, see below | `{ path, size, mtimeMs, mode }` |
| `fs_mkdir` | `{ path }` (parent in a writable root) | `{ path }` |
| `fs_search` | `{ query, limit?, root?, maxDepth? }` | `{ matches: [{ path, name, size, mtimeMs, kind, mime, language }] }` |
| `fs_preview` | `{ path }` (a regular file) | `{ path, kind, mime, language, text, token, size }` |

An app with its window in the shared daemon has `fs_search` answered by the daemon
(`files.search` in [daemon.md](daemon.md)). The daemon keeps the index in memory and watches
its folders, so a search lists only the folders in which names changed since the last one.

Without a daemon, or where folders cannot be watched (only Linux has a watcher so far),
`fs_search` keeps its own index. When it is more than 2 seconds old, a search
walks the roots again and waits up to 250 ms for the result. If the walk takes longer, that
search answers from the old index and later ones use the new one. Pass `refresh: true` to
always wait. Hidden files, `node_modules` and anything below `maxDepth` are not indexed.

`fs_open` makes a file grant, the same kind as `/_aerogel/file/<token>`. Read the
bytes with `fetch(window.aerogel.fileUrl(token))`, including `Range` requests. Writes
go back through a `PUT` to the same URL, with the usual `If-Match` check. A grant
from a read root has `write: false`, and `PUT` returns `403`. Grants stay valid until
`fs_revoke` or until the app unloads. Revoke a grant when you replace the document.

`fs_save_as` creates a file, or replaces one when asked. The request is a header
length, a JSON header and then the raw bytes:

```
u32 LE header length | JSON header {"path": "...", "overwrite": false} | file bytes
```

- Without `overwrite: true`, an existing target fails with `PathAlreadyExists`, and
  nothing is written.
- Writes go to a temp file in the same directory, which is created exclusively and
  not followed. The temp file is fsynced, then committed. An overwrite is an atomic
  `rename`. A new file is committed with a no-clobber `link` (so a file that appears
  in the meantime is never replaced), and then the temp file is removed. The
  directory is then fsynced.
- An overwrite keeps the existing file's permission bits.
- The target must not be a symlink (`SymlinkRefused`), and its directory must be a
  writable root.

## Example (page JavaScript)

```js
const { aerogel } = window;
const enc = new TextEncoder();

// Save text as a new file, or replace an existing one.
async function saveAs(path, text, overwrite = false) {
  const header = enc.encode(JSON.stringify({ path, overwrite }));
  const body = enc.encode(text);
  const frame = new Uint8Array(4 + header.length + body.length);
  new DataView(frame.buffer).setUint32(0, header.length, true);
  frame.set(header, 4);
  frame.set(body, 4 + header.length);
  return JSON.parse(new TextDecoder().decode(await aerogel.callRaw("fs_save_as", frame)));
}

const { roots } = await aerogel.call("fs_roots", {});
const docRoot = roots.find((r) => r.access === "read_write").path;

const doc = await aerogel.call("fs_open", { path: `${docRoot}/notes.md` });
const text = await (await fetch(window.aerogel.fileUrl(doc.token))).text();

await saveAs(`${docRoot}/notes-copy.md`, text + "\nsaved\n"); // throws PathAlreadyExists if present
await aerogel.call("fs_revoke", { token: doc.token });
```

## Sandbox and daemon

- **Standalone:** the functions run on the app's worker loop. When `sandbox.enabled`
  is set, the Landlock sandbox for that thread also allows each root (read, plus write
  for `read_write` roots).
- **Daemon:** the functions run on the app's sandboxed worker thread, with the same
  Landlock rules. Each app has its own grant registry, so a token from one app is
  refused on another app's origin, as for native grants.
- Landlock is the second layer. The host-side checks above run on every platform.
  Where Landlock is missing, they are the only layer.

## Limits

- Hard links are not detected. A file inside a root can also be reachable through a
  hard link from outside it.
- `fs_list` follows a symlink only when its target is inside a root. Any other
  link, and anything that is not a file or directory, has kind `"other"`.
- There is no delete or rename. Add one if an app needs it.
- Windows has no built-in filesystem capability. Its roots fail to start, and the
  app runs without the functions.
