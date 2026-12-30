# Platform layer (`src-zig/platform/`)

aerogel is platform independent: standalone mode, the bridge, file grants, the
sandbox, packaging and the shared daemon all run on top of **one** platform
layer. Every OS-specific call lives under `src-zig/platform/`; nothing else in
`src-zig/` may use `std.os.linux`, `std.os.windows`, raw `std.c` / `std.posix`
syscalls, `/proc`, or `builtin.os.tag` switches for behavior.

Check it with:

```sh
git grep -n -E 'std\.os\.linux|linux\.|std\.os\.windows|posix\.[a-z]+\(|/proc/|builtin\.os\.tag' \
  -- src-zig ':!src-zig/platform'
```

which must print nothing.

## Layout

```
src-zig/platform/
├── platform.zig      # entry point: re-exports every module, picks backends at comptime
├── handle.zig        # Handle type, read/write/close, non-blocking mode, pipe
├── event.zig         # poll many handles, loop wake signal
├── fs.zig            # no-follow open, identity, pread, send-file slice, atomic replace, copy range, private dirs
├── ipc.zig           # control socket, peer-is-same-user, single-instance lock, runtime dir
├── process.zig       # browser spawn with CDP pipes, detached spawn, exit/kill, stop signal, user dirs
├── browser.zig       # where browsers live on each OS (pure path probing)
├── dynlib.zig        # load native modules; load from memory where the OS can
├── sandbox.zig       # per-thread sandbox (Landlock), or an explicit "not sandboxed"
├── shortcuts.zig     # desktop shortcuts (.desktop / .app / Start Menu)
├── random.zig        # CSPRNG
├── watch.zig         # which folders had names added, removed or renamed in them
├── tests.zig         # native backend vs. generic fallback equivalence tests
├── linux/            # Linux-only backends
├── posix/            # generic POSIX backends (macOS and the BSDs use these today)
├── windows/          # Windows backends
└── none/             # "no such feature" backends (sandbox)
```

Each `<area>.zig` is the interface: documented functions with a stable error
set, and a comptime `impl` switch that selects `linux/<area>.zig`,
`windows/<area>.zig` or `posix/<area>.zig`. A backend only exists where the
OSes differ; e.g. `linux/ipc.zig` re-exports the POSIX socket code and only
overrides the peer check and the runtime directory.

Call sites import the root: `const platform = @import("../platform/platform.zig");`
then use `platform.fs.openReadNoFollow(...)`, `platform.event.poll(...)`, etc.

## Modules and backends

| Module | Function(s) | Linux | posix (macOS/BSD) | Windows | Generic fallback |
|---|---|---|---|---|---|
| handle | `read`, `write`, `writeAll`, `close`, `setNonBlocking`, `pipe` | libc fd I/O | libc fd I/O | `close` only; rest `Unsupported` | — |
| handle | `shutdownWrite` (lingering close) | shutdown(SHUT_WR) | shutdown(SHUT_WR) | no-op (winsock `shutdown(SD_SEND)` planned) | — |
| event | `poll`, `pollFd`, `POLL` | poll | poll | `Unsupported` (WSAPoll planned) | poll |
| event | `WakeSignal` (`init`/`signal`/`drain`) | eventfd | self-pipe | `Unsupported` (loopback socket pair planned) | self-pipe |
| fs | `openReadNoFollow`, `openDirNoFollow`, `createExclusive` | O_NOFOLLOW | O_NOFOLLOW | `Unsupported` | O_NOFOLLOW |
| fs | `fstat` / `stat` (identity, mode, kind, uid) | statx (dev major:minor + inode) | fstat (dev + inode) | `Unsupported` (volume serial + file index planned) | fstat |
| fs | `pread`, `preadAll`, `writeAll` | pread / write | pread / write | `Unsupported` | — |
| fs | `sendFileSlice` | sendfile | BSD sendfile (macOS and FreeBSD signatures) | `Unsupported` (TransmitFile planned) | pread + write, one bounded buffer |
| fs | `adviseWillNeed` (read-ahead hint) | posix_fadvise(WILLNEED) | no-op | no-op | no-op |
| fs | `copyRange` | copy_file_range | copy_file_range on FreeBSD | `Unsupported` | pread + write |
| fs | `syncFile`, `syncDir`, `atomicReplace` | fsync, rename | F_FULLFSYNC on macOS, rename | `Unsupported` (FlushFileBuffers, ReplaceFileW/MoveFileExW planned) | fsync, rename |
| fs | `canonicalize`, `isWritable`, `chmod`, `fchmod`, `unlink`, `symlink` | libc | libc | `Unsupported` | libc |
| fs | `ensurePrivateDir` | open no-follow + statx, owner + 0700 | open no-follow + fstat, owner + 0700 | `Unsupported` | same as posix |
| fs | `setExecutable`, `memoryTempDir` | std.Io; `/dev/shm` | std.Io; none | no-op; none | — |
| ipc | `listen`, `connect`, `accept` (any stream listener, incl. the daemon's TCP one; close-on-exec), `removeEndpoint` | AF_UNIX | AF_UNIX (FD_CLOEXEC via fcntl where SOCK_CLOEXEC is missing) | `Unsupported` (AF_UNIX or named pipe planned) | AF_UNIX |
| ipc | `peerIsSameUser` | SO_PEERCRED | getpeereid | refuses (false) | refuses |
| ipc | `InstanceLock` | flock | flock | `Unsupported` (named mutex planned) | flock |
| ipc | `defaultRuntimeDir` | `$XDG_RUNTIME_DIR/aerogel`, else `/tmp/aerogel-<uid>` | same, plus `$TMPDIR/aerogel-<uid>` (per-user on macOS) | `%LOCALAPPDATA%\aerogel\run` | — |
| process | `spawnBrowserWithPipes` (CDP on fds 3/4) | fork + dup2 + execve | same | `UnsupportedOs` | — |
| process | `spawnBackground` | fork + setsid + execve, output to log | same | `UnsupportedOs` (DETACHED_PROCESS planned) | — |
| process | `spawnDetached` (a program from `$PATH`, nothing to reap) | double fork + setsid + execve | same | `UnsupportedOs` | — |
| process | `hasExited`, `waitExit`, `terminate`, `forceKill` | waitpid(WNOHANG), SIGTERM, SIGKILL | same | WaitForSingleObject, TerminateProcess (unverified) | — |
| process | `ExitWaiter` (one thread that blocks until the child exits, then calls back; reaps it) | waitpid(0) on a 1 MiB thread | same | WaitForSingleObject on a thread (unverified) | — |
| process | `installStopHandler` | sigaction INT/TERM | same | not installed | — |
| process | `currentPid`, `effectiveUserId`, `getTempDir`, `userDataDir`, `findProgram`, `findInstalledProgram` | env + XDG | env + `~/Library` on macOS | env + `%LOCALAPPDATA%` | — |
| browser | `findBrowser` | bin dirs + `$PATH` | `/Applications` on macOS | Program Files / LocalAppData | — |
| dynlib | `Library.open/lookup/close` | std.DynLib | std.DynLib | LoadLibraryW / GetProcAddress / FreeLibrary shim | std.DynLib |
| dynlib | `MemoryImage` | memfd + `/proc/self/fd/N` | none, so a temp file is used | none, so a temp file is used | none |
| sandbox | `apply`, `abiVersion`, `available` | Landlock | none: `apply` returns `.unsupported_os` | same | none |
| shortcuts | `createShortcut`, `deleteShortcut`, `shortcutExists` | XDG `.desktop` | `.app` bundle (macOS) | Start Menu `.bat` | — |
| watch | `FolderWatcher` (names added, removed or renamed in a folder) | inotify | `Unsupported` (kqueue planned) | `Unsupported` (ReadDirectoryChangesW planned) | none: callers list folders again |
| random | `fill`, `hex16` | getrandom (falls back to `/dev/urandom`) | arc4random_buf where libc has it | RtlGenRandom (unverified) | `/dev/urandom` |

"libc" is `std.posix.system`: in a Linux build without libc (`zig build nolibc`) the
same code makes the system calls itself. `canonicalize` then asks `/proc/self/fd`.

"Unsupported" means the function compiles and returns `error.Unsupported`
(or `UnsupportedOs`). It never does something partial or unsafe. The sandbox
never pretends: where there is no backend, `security/sandbox.zig` logs a
`[SECURITY WARNING]` and the app runs unsandboxed, as before.

## What works where today

- **Linux**: everything (standalone, daemon, file grants, Landlock).
- **macOS / FreeBSD** (posix backends, cross-compiled and not run): standalone
  mode, daemon mode (AF_UNIX + getpeereid + flock + self-pipe wake), file
  grants, no sandbox (reported).
- **Windows** (cross-compiles; not run): the binaries build, native modules
  load through the LoadLibraryW shim, and shortcuts, the CSPRNG and the
  user-directory helpers are implemented. Spawning Chromium over CDP pipes
  (so standalone Chromium windows too), daemon mode and file grants return
  `Unsupported`. None of it has been run on Windows.

Build checks (all must pass):

```sh
zig build -Dtarget=x86_64-macos
zig build -Dtarget=aarch64-macos
zig build -Dtarget=x86_64-windows
zig build -Dtarget=x86_64-freebsd
```

These install into `zig-out/` and overwrite the native binaries, so add
`-p <dir>` to keep them apart.

## Porting aerogel to a new OS

1. **Build it.** `zig build -Dtarget=<arch>-<os>`. A new Unix compiles against
   the `posix/` backends and needs no new code, since every interface has a
   generic fallback. Fix compile errors inside `src-zig/platform/` only.
2. **Run the tests on the target** (`zig build test`). `platform/tests.zig`
   checks the native backends against the generic fallbacks (send-file slices,
   copy range, identity, atomic replace, private dirs). `event.zig` checks the
   wake signal, and `ipc.zig` checks the socket, peer check and lock.
3. **Add a native backend only where it's needed** (faster or more correct):
   create `platform/<os>/<area>.zig`, re-export the generic functions you keep
   (see `linux/fs.zig`), and add the OS to that area's `impl` switch. Keep the
   interface's function names, signatures and error sets.
4. **Security pieces need a real implementation or an explicit refusal:**
   `ipc.peerIsSameUser` must return false if it can't check.
   `fs.ensurePrivateDir` must return `Unsupported` if it can't enforce owner-only
   access. `sandbox.apply` must return `.unsupported_os`, not success.
5. **Windows to-do list** (each currently returns `Unsupported`):
   - `handle`/`event`: WSAPoll over sockets, a loopback socket pair for
     `WakeSignal`, and the CDP channel over a socket or overlapped pipe.
   - `process.spawnBrowserWithPipes`: CreateProcessW with inherited pipe
     handles (`--remote-debugging-io-pipes`). `spawnBackground`: DETACHED_PROCESS.
   - `ipc`: AF_UNIX (Windows 10 1803+) or a named pipe, a client-token or ACL
     peer check, and a named-mutex `InstanceLock`.
   - `fs`: CreateFileW with FILE_FLAG_OPEN_REPARSE_POINT (refusing reparse
     points), GetFileInformationByHandle identity, ReadFile with an offset,
     TransmitFile, FlushFileBuffers, ReplaceFileW/MoveFileExW, and an owner-only
     ACL for private dirs.

## Rules

- OS-specific code goes only in `src-zig/platform/`. Outside it, use a
  platform function or add one.
- `builtin.os.tag` is fine inside `platform/`, and also outside it for
  non-behavioral uses (none exist today).
- Every new platform function needs a generic fallback where one is possible,
  a doc comment, and an entry in the table above.
