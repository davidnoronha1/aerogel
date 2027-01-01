# Aerogel Manifest

Dependency inventory for the Linux target. Basic POSIX facilities (open/read/write/close, fork/exec basics, poll-free stdio, etc.) are omitted; only notable kernel interfaces and Linux-specific behavior are listed.

## 1. Linux APIs / Kernel Interfaces

### Sandboxing
- **Landlock LSM** — filesystem rights and TCP network rights (`LANDLOCK_ACCESS_NET_BIND_TCP/CONNECT_TCP`, ABI 4 on Linux 6.7+; Landlock introduced in Linux 5.13). Applied per native worker thread; kernel without Landlock logs a security warning and runs unsandboxed.
  - `src-zig/platform/linux/sandbox.zig`: `landlock_create_ruleset`, `landlock_add_rule`, `landlock_restrict_self`, `prctl(PR_SET_NO_NEW_PRIVS)`.
  - Caller: `src-zig/security/sandbox.zig`.

### Event loop / wakeups
- **eventfd** — daemon wake signal (`src-zig/platform/linux/event.zig`); falls back to a self-pipe on non-Linux.
- **inotify**: `src-zig/platform/linux/watch.zig`, so that the daemon's file name index follows changes.
- **poll(2)** — daemon/browser/control sockets and `wlproxy` I/O loops.

### Filesystem / memory
- **statx** (`AT_EMPTY_PATH`, `AT_SYMLINK_NOFOLLOW`, `AT_FDCWD`) — `src-zig/platform/linux/fs.zig`, `wlproxy`.
- **sendfile(2)** and **copy_file_range(2)** — with fallbacks (`src-zig/platform/linux/fs.zig`, `platform/posix/fs.zig`).
- **posix_fadvise(WILLNEED)** — file prefetch.
- **O_PATH**, **O_DIRECTORY**, **O_NOFOLLOW**, **O_CLOEXEC** fd opening.
- **getrandom(2)** — CSPRNG (fallback `/dev/urandom`).
- **memfd_create(MFD_CLOEXEC)** — loads native modules from RAM; library loaded via `/proc/self/fd/<N>` (`src-zig/platform/linux/dynlib.zig`, `packager/package.zig`).
- **mmap/munmap** — `wl_shm` pool mapping (`wlproxy/src/keyer.zig`).
- **`/dev/shm`** — RAM-backed temp dir for UPX output (`platform/linux/fs.zig`).
- **`/proc/self/fd/N`** — canonical/load path for memfd-backed libraries (`platform/linux/fs.zig`, `dynlib.zig`).
- **`/dev/urandom`**, **`/dev/null`** — entropy fallback, child stdio redirection.

### IPC / sockets
- **AF_UNIX SOCK_STREAM** — daemon control socket, layer-proxy control socket, Wayland client/upstream sockets (`platform/posix/ipc.zig`, `platform/linux/window.zig`, `wlproxy`).
- **SO_PEERCRED** — daemon IPC peer-uid authentication (`platform/linux/ipc.zig`).
- **SCM_RIGHTS fd passing** via `recvmsg`/`sendmsg` (`MSG_CMSG_CLOEXEC`, `MSG_CMSG_TRUNC`, `MSG_NOSIGNAL`) — Wayland `wl_shm` pool fds (`wlproxy/src/socket.zig`).
- **SO_ERROR**, **SO_REUSEADDR**, **accept4(CLOEXEC|NONBLOCK)**, **shutdown(SHUT_WR)**.
- **Loopback TCP** on `127.0.0.1` and `[::1]` — embedded HTTP/WebSocket bridge server (`platform/posix/ipc.zig`, `net/socket.zig`, `std.http`).
- **flock** — single-instance locks (daemon, `wayland-md-N.lock`).
- **umask** syscall — create 0600 control sockets.
- `fcntl(F_DUPFD_CLOEXEC)` / `F_SETFD`.

### Process lifecycle
- **fork/execve/dup2/pipe/setsid/waitpid** — browser launch with CDP pipes on fds 3/4; detached daemon spawning; `wlproxy` execs the wrapped command.
- **sigaction** (SIGINT, SIGTERM, SIGPIPE), **kill(pid, 0)**.
- **pidfd_open** (Linux 5.3+) — child process tracking in `wlproxy` (fallback: kill-0 polling).
- **close_range** (Linux 5.9+) — drop inherited fds (`wlproxy/src/main.zig`).
- **clock_gettime(CLOCK_MONOTONIC)**.

### Wayland protocols (wire-level, no libwayland)
- Hand-coded protocol client/translator in `wlproxy/src/wire.zig`: core Wayland (`wl_display`, `wl_registry`, `wl_compositor`, `wl_surface`, `wl_region`, `wl_shm*`, `wl_output`, `wl_seat`, `wl_pointer`, `wl_keyboard`), `xdg-shell` v7, `xdg-decoration-unstable-v1` v2, `linux-dmabuf-v1` v6, `viewporter` v1, `cursor-shape-v1` v2, `wlr-layer-shell-unstable-v1` v5 (`zwlr_layer_shell_v1`).
- Runtime requires a compositor implementing `zwlr_layer_shell_v1` (e.g. niri/sway) plus `XDG_RUNTIME_DIR` and `WAYLAND_DISPLAY` for desktop/widget windows and `md-layer-proxy`.
- `wlr-virtual-pointer-unstable-v1` used only by live test scripts.

### Not used
No X11/XCB, D-Bus, systemd/logind, libinput/DRM/EGL/Vulkan, PipeWire/PulseAudio, rcgroups/seccomp/ptrace, epoll/io_uring/fanotify, netlink/BPF, OpenSSL.

---

## 2. Libraries and Header Files Linked Against

### Compile/link-time (build requirements)

| Library | Headers | Linked where | Used by |
|---|---|---|---|
| **SQLite3** (`sqlite3`) | `<sqlite3.h>` via generated `sqlite3_c.h` + `addTranslateC` | `build.zig` `linkSystemLibrary("sqlite3")` | Host runtime, `aerogel` public module, tests; file search index (`file-index.sqlite`) |
| **GStreamer 1.0** (`gstreamer-1.0`) | `<gst/gst.h>` + gst headers | `build.zig` / `gsnode/native/build.zig` | `gsnode-native` C library only |
| **GLib 2.0** (`glib-2.0`) | `<glib.h>` | `build.zig` / `gsnode/native/build.zig` | `gsnode-native` C library only |
| **GObject 2.0** (`gobject-2.0`) | via glib/gobject headers | `build.zig` / `gsnode/native/build.zig` | `gsnode-native` C library only |
| **libc / pthreads / libdl** | Standard C/POSIX (`<dlfcn.h>`, `<pthread.h>`, `<spawn.h>`, `<sys/...>`, `<dirent.h>`, `<unistd.h>`, etc.) | `link_libc = true` on host/C modules/tool/tests | All libc host binaries and native C libraries |

Notes:
- SQLite headers are required for default libc builds; `aerogel-nolibc` (`-Dnolibc`) skips SQLite and uses raw Linux syscalls.
- GStreamer/GLib/GObject dev files are required only when building `gsnode-native` / `all-native`. GStreamer runtime plugins are also needed when running gsnode apps.
- The C ABI header `runtime/aerogel.h` (+ `aerogel_export.h`, `aerogel.zig`) is used by native C modules (diskspace, gsnode); it is first-party, header-only, generated by no external tool.

### Dynamically loaded at runtime

| Target | Mechanism / names | Used by |
|---|---|---|
| **libarchive** (`libarchive.so.13`/`.so.18`/`.so.19`/`libarchive.so`, plus macOS/Windows names) | `dlopen`/`dlsym`; symbols declared by hand, no `<archive.h>` | `diskspace` archive scanning/extraction (soft dependency) |
| **Application native modules** (`native/libnative.so`, etc.) | `std.DynLib` / `dlopen`; via `memfd_create` + `/proc/self/fd/N` on Linux | `src-zig/native.zig` and packager |
| **libc-dependent module detection** | scans module bytes for `"libc.so"`, `"GLIBC_"`, `"libm.so"`, `"libpthread.so"` | `nolibc` host rejects libc modules |

### Pure-Zig (no external library)
HTTP/WebSocket server & client (`std.http`, custom RFC6455), gzip/deflate (`std.compress.flate`), SHA-256/timing-safe compare (`std.crypto`), tar (`std.tar`), JSON (`std.json`), threads (`std.Thread`), and the Wayland protocol implementation. No zlib, OpenSSL, libwebsockets, nghttp2, or libwayland.

---

## 3. Command Line Tools Used / Needed

### Build-time

| Tool | Requirement | Notes |
|---|---|---|
| **zig** | Required, `>= 0.17.0-dev.1893+78e3b1c73` (`build.zig.zon`) | Builds host, tool, wlproxy, native C modules, tests |
| **make** | Required for documented flows | Wraps `zig build`, `zig build all-native/package/test` |
| **bun** | Required for frontend/workspace installs and UI builds | `bun install`, `bun run build`; pulls `vite`/`tsc` |
| **vite**, **tsc** | Installed via `bun install` | UI dev/build/typecheck |
| **upx** | Optional | Packaging-time: `upx --best -q`; skipped with warning if absent |
| **python3** | Tests only | `wlproxy` live test harness |
| **niri**, **chromium** | Tests only | Live proxy/browser-hook tests |
| **bash / coreutils** (`mktemp`, `cmp`, ...) | Tests/build scripts | `tests/*.sh`, Makefiles |

### Runtime

| Tool | Used for |
|---|---|
| **Chromium-family browser** — `google-chrome`, `google-chrome-stable`, `microsoft-edge`, `brave-browser`, `chromium`, `chromium-browser` | Window/PWA host; probed under `/usr/bin`, `/usr/local/bin`, `/snap/bin`, `/var/lib/flatpak/exports/bin`, `/opt/google/chrome`, then `$PATH`. PWA install defaults to `/usr/bin/chromium`. |
| **md-layer-proxy** | Browser wrapper for layer-shell windows; found via `AEROGEL_LAYER_PROXY`, executable dir, `$PATH`, or `~/.local/bin/md-layer-proxy` |
| **aerogel-prod / aerogel** (daemon binary) | Auto-started daemon; resolved via `--daemon-binary`, `AEROGEL_DAEMON`, sibling next to self, or `$PATH` |
| **`autoRun` command from app config** | Spawned argv-only at app start (shipped dev configs use `bun run dev`); disabled/forbidden in packaged variants |
| **`--browser-wrapper` / `AEROGEL_BROWSER_WRAPPER` command** | Resolved on `$PATH`, prepended to browser argv |
| **xdg-open** | Open files/folders (only via `diskspace` native hooks) |
| **zenity**, **kdialog** | Folder picker fallback chain in `diskspace` |
| **upx** | Optional at `aerogel-tool package` time; searched in standard `/usr/bin` dirs then `$PATH` |

Explicitly not invoked: shell (`no shell` — argv-only), `tar`/`gzip`/7z/grim/wl-copy/ffmpeg/notify-send/dotnet/hermes.

---

## 4. Folders / Folder Structure Depended On

### Project-local (build-time layout)

| Path | Purpose |
|---|---|
| `src-zig/` | Host runtime sources (`main.zig`, `lib.zig`, `tool.zig`, platform/daemon/server/etc.) |
| `runtime/` | Must exist; `aerogel.js` is embedded in every host/test module; `aerogel.h`, `aerogel_export.h`, `aerogel.zig` are C include paths for native libs |
| `src-zig/browser/shim.js` | Embedded browser shim |
| `wlproxy/` | Pure-Zig Wayland layer proxy (`src/`, `tests/`, `testdata/` recorded fixtures); built on Linux only |
| `diskspace/native/src/` | `diskspace` C sources (submodule) |
| `gsnode/native/src/` | `gsnode` C sources (submodule) |
| `demos/bridge_demo/`, `demos/install_demo/` | Demo apps |
| `ui/` | Bun workspace UI package |
| `node_modules/`, `package.json`, `bun.lock`, `bunfig.toml` | Bun workspace (hoisted node_modules for `ui`, `diskspace`, `gsnode`) |
| `zig-out/bin/` | Build outputs: `aerogel-prod`, `aerogel-debug`, `aerogel`, `aerogel-tool`, `aerogel-nolibc`, `md-layer-proxy` |
| `.zig-cache/` | Zig cache |
| `test.zig`, `test_runtime.zig` | Test targets |

### Packaging layout (`aerogel-tool package`)

- `aerogel.cfg.json` / `config.json` (+ variant sidecars `<stem>.<variant><ext>`) in working dir or `--config`.
- Frontend `appDirectory` containing `index.html` unless config is embedded JSON.
- Native libraries at `native/<basename>` (e.g. `./native/libnative.so`).
- Ignore files read from frontend dir: `.gitignore`, `.aerogelignore`; default excludes `.git/`, `node_modules/`, `native/`, `.zig-cache/`, `zig-out/`, `dist-native/`, `*.so`.
- Self-extracting package contains `config` and `native/` entries.

### Runtime (Linux paths)

| Path | Use |
|---|---|
| `$XDG_DATA_HOME` or `~/.local/share` | Base user data dir |
| `…/aerogel/browser`, `…/aerogel/daemon-browser`, `…/aerogel/webapps` | Chromium profiles for standalone/daemon/PWA |
| `…/applications/<id>.desktop` | Installed shortcuts; also scanned/deleted after PWA install |
| `…/Trash/{files,info}` | Freedesktop trash (diskspace) |
| `$HOME/.cache/aerogel/file-index.sqlite` | File search index |
| `$XDG_RUNTIME_DIR/aerogel/` | `daemon.sock`, `daemon.lock`, `daemon.log`, `layer.sock` (mode 0700) |
| `/tmp/aerogel-<uid>` | Runtime dir fallback when `XDG_RUNTIME_DIR` unset |
| `$TMPDIR` / `/tmp` | Temp files, UPX output, native-lib extraction |
| `/dev/shm` | Preferred RAM-backed temp dir for UPX |
| `/proc/self/fd/<N>` | memfd-backed native library path |
| `/dev/urandom`, `/dev/null` | RNG fallback, stdio redirection |
| `<profile>/SingletonLock`, `SingletonSocket` | Chromium single-instance detection/handoff |
| `<profile>/aerogel-app.log`, `<profile>/aerogel-web-apps.tsv`, `<profile>/Default/Web Applications/Manifest Resources/<app_id>` | App log, PWA manifest map, installed PWA |
| `/usr/bin`, `/usr/local/bin`, `/snap/bin`, `/var/lib/flatpak/exports/bin`, `/opt/google/chrome`, `$PATH` | Browser probing dirs; `$PATH` also for upx/wrappers/daemon |
| `~/.local/bin/md-layer-proxy` | Proxy discovery fallback |
| `$XDG_CONFIG_HOME` / `~/.config` | GTK icon theme (`gtk-3.0/settings.ini`) and `.desktop` parsing |
| `$XDG_DATA_DIRS` (default `/usr/local/share:/usr/share`), `/usr/share/pixmaps` | Icon/theme/desktop search dirs |
| `$XDG_RUNTIME_DIR/$WAYLAND_DISPLAY` | Wayland compositor socket for `md-layer-proxy` |
| `$XDG_RUNTIME_DIR/wayland-md-N` + `.lock` | Proxy's own listening socket/lock |
| `appDirectory`, default `./www` (fileServer) or `.` | Static frontend root |
| `./native/libnative.so` (etc.) | Loaded native libraries |
| `manifest.json`; `icon.svg`, `icon.png`, `icon.ico`, `favicon.*` | Shortcut metadata/icons |
| Landlock allow-read/write paths from config (`allowRead`/`allowWrite`) | Sandbox policy |
| Localhost HTTP ports (configured/auto) and hub port `47311` | HTTP bridge and WebSocket hub |
| `/lib/x86_64-linux-gnu/libarchive.so.13`, `/usr/lib/x86_64-linux-gnu/...`, `/usr/lib/libarchive.so*` | `dlopen` candidates for diskspace |

### Key environment variables

`HOME`, `XDG_DATA_HOME`, `XDG_RUNTIME_DIR`, `XDG_CONFIG_HOME`, `XDG_DATA_DIRS`, `TMPDIR`, `PATH`, `WAYLAND_DISPLAY`, `AEROGEL_DAEMON`, `AEROGEL_LAYER_PROXY`, `AEROGEL_NO_DAEMON`, `AEROGEL_BROWSER_WRAPPER`, `AEROGEL_BROWSER_ARGS`, `AEROGEL_DEV_URL`. Env allow-list forwarded to the daemon includes `LANG`, `LC_*`, `TERM`, `USER`, `DISPLAY`, `XDG_*`, `TMPDIR`, `HOME`, `PATH`.
