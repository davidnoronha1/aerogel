# Developing with aerogel

This is the whole aerogel API in one place: what to build, how the native side and the page talk,
and how windows, files and the shared daemon work. Every section shows where
[minidesktop](https://github.com/davidnoronha1/minidesktop) uses it, so there is always a real,
working example to copy. The other files in `docs/` go deeper on single topics and are linked from
each section.

- [1. Three ways to build an app](#1-three-ways-to-build-an-app)
- [2. A Zig host app](#2-a-zig-host-app)
- [3. Configuration](#3-configuration)
- [4. Capabilities: native features for the page](#4-capabilities-native-features-for-the-page)
- [5. The page API (`window.aerogel`)](#5-the-page-api-windowaerogel)
- [6. Native C or Zig libraries](#6-native-c-or-zig-libraries)
- [7. Files](#7-files)
- [8. Desktop windows, panels and dialogs](#8-desktop-windows-panels-and-dialogs)
- [9. The shared daemon and launching](#9-the-shared-daemon-and-launching)
- [10. The channel hub](#10-the-channel-hub)
- [11. HTTP server and background work](#11-http-server-and-background-work)
- [12. Development workflow](#12-development-workflow)
- [13. Packaging](#13-packaging)
- [14. Environment variables](#14-environment-variables)

---

## 1. Three ways to build an app

| You need | Build | Example in minidesktop |
|---|---|---|
| A web page in a window, and nothing native | `aerogel app --dir <webroot>`, no config | — |
| A page plus file access or a native library, no Zig of your own | an `aerogel.cfg.json`, opened with `aerogel launch --app-dir` | md-pdf, md-image-viewer, md-font, md-record |
| Native features of your own, panels, dialogs, OS integration | a Zig program that imports `aerogel` and calls `App.init` | md-launch, md-bar, md-dialog, md-chat |

All three run in the same shared daemon and the same Chromium, so a window opens in about 100 ms.
The page is ordinary web code: minidesktop uses Preact, Radix Themes and `@aerogel/ui`, built with
Vite or Bun.

---

## 2. A Zig host app

Add aerogel as a dependency (`build.zig.zon`, see [library.md](library.md#1-add-the-dependency)),
then:

```zig
const std = @import("std");
const aerogel = @import("aerogel");

pub fn main(init: std.process.Init) !u8 {
    var lamp: Lamp = .{};
    const app = try aerogel.App.init(init, .{
        .config = .{
            .appId = "my-tool",
            .port = 0,
            .appDirectory = "ui/dist",
            .permissions = .{ .functions = &.{"lamp.level"} },
        },
        .capabilities = &.{.init("lamp", &lamp)},
    });
    defer app.deinit();
    _ = try app.runDesktopWindow(init, .{});
    return 0;
}
```

`App.init` options:

| Option | What it does |
|---|---|
| `config` or `config_path` | The configuration, inline or from a JSON file ([§3](#3-configuration)) |
| `variant` | A named override block from the config's `variants` |
| `working_dir` | Where relative paths in the config resolve |
| `capabilities` | Native features the page can call and subscribe to ([§4](#4-capabilities-native-features-for-the-page)) |
| `assets` | Pages compiled into the binary instead of read from `appDirectory` |
| `allow_embedded_package` | Serve the package appended to the binary, if there is one (default `true`) |
| `watch_ui` | Reload the page whenever `index.html` in `appDirectory` changes |
| `default_installer` | Offer the first-run installer (default `true`) |
| `browser_wrapper` | Run the browser through a wrapper, such as `md-layer-proxy` |

Then either `app.run()` (a normal window), `app.runDesktopWindow(init, opts)` (a window, panel or
dialog in the shared daemon, [§8](#8-desktop-windows-panels-and-dialogs)), or `app.start()` and
`app.wait()` to run the loop yourself.

**In minidesktop:** [launch/src/main.zig](https://github.com/davidnoronha1/minidesktop/blob/master/launch/src/main.zig)
registers eight capabilities (apps, windows, tabs, files, clipboard, AI…) and opens an overlay
panel. [chat/src/chat.zig](https://github.com/davidnoronha1/minidesktop/blob/master/chat/src/chat.zig)
is the smallest: one capability and `runDesktopWindow(init, .{})`.

---

## 3. Configuration

The same fields work in `aerogel.cfg.json` and in `.config = .{ ... }`.

| Field | Default | What it does |
|---|---|---|
| `appId` | | Identifies the app: its origin, profile data and windows |
| `appName` | | Window and shortcut title |
| `appDirectory` | | The page's files. `index.html` is served at `/` |
| `fileServer` | `true` | Serve `appDirectory`. `false` for a page served elsewhere (a Vite dev server) |
| `port` | `8080` | Preferred port in standalone mode. `0` derives a stable one from the app id |
| `loadLibrary` | | Native libraries to load, `.so`/`.dylib`/`.dll` ([§6](#6-native-c-or-zig-libraries)) |
| `permissions.functions` | all | Which native functions and capability commands the page may call. `[]` for none, `"*"` for all |
| `permissions.csp` | | The page's Content-Security-Policy |
| `permissions.strictOrigin` | | Refuse bridge connections from any other origin |
| `permissions.sandbox` | | Landlock for native code: `enabled`, `allowSubprocess`, `filesystem.allowRead`/`allowWrite`, `network` |
| `builtinFs.roots` | off | Folders the page may list, open and save in without a native library ([§7](#7-files)) |
| `launch.grantArgFiles` | `none` | Grant files named as plain arguments: `read` or `read_write` |
| `launch.requireDaemon` | `false` | Never open a standalone browser |
| `launch.preferLayerProxy` | `false` | Start the daemon through `md-layer-proxy` when it can |
| `singleInstance` | `false` | Reuse the open window instead of opening another |
| `unloadOnClose` | `false` | Unload native libraries when the last window closes |
| `pwa`, `requirePwa` | `false` | Install the page as a PWA with its own window frame ([PWA.md](../PWA.md)) |
| `browser` | `auto` | `auto` or `chrome` |
| `allowedPaths` | | Extra folders the file server may read |
| `autoRun` | | A command to run in the background at startup |
| `variants` | | Named blocks that override the fields above, picked with `--variant` |

**In minidesktop:** [pdf/aerogel.cfg.json](https://github.com/davidnoronha1/minidesktop/blob/master/pdf/aerogel.cfg.json)
is a whole app's config: no native functions, a strict CSP for pdf.js, and the daemon required.

```json
{
  "appId": "md-pdf",
  "launch": { "requireDaemon": true, "preferLayerProxy": true },
  "permissions": { "functions": [], "csp": "default-src 'none'; script-src 'self' 'wasm-unsafe-eval'; ..." }
}
```

---

## 4. Capabilities: native features for the page

A capability is a Zig type with `start` and `stop`, and optionally a `Command` union and `run`.
`App.init` starts it, wires it to every page, and `app.deinit()` stops it. There are no routes or
message formats to write.

```zig
const Lamp = struct {
    host: aerogel.CapabilityHost = undefined,

    pub const Command = union(enum) {
        level: struct { percent: i32 },
        off,
    };

    pub fn start(self: *Lamp, host: aerogel.CapabilityHost) !void {
        self.host = host;
        host.publish("level", 10);
    }

    pub fn stop(self: *Lamp) void {
        _ = self;
    }

    pub fn run(self: *Lamp, command: Command) !void {
        switch (command) {
            .level => |l| self.host.publish("level", l.percent),
            .off => self.host.publish("level", 0),
        }
    }
};
```

On the page:

```js
await aerogel.call("lamp.level", { percent: 40 });

const level = new aerogel.Channel("lamp.level");
level.onmessage = (event) => show(event.data);
```

- Each field of `Command` becomes a function named `<capability>.<field>`, taking JSON.
- `run` can return nothing, any JSON-serializable value, or `aerogel.JsonRaw` for JSON you already
  have. It can take an `arena: std.mem.Allocator` as a second parameter. An error rejects the call
  with the error's name.
- `run` runs on the app's loop, so it must return quickly. Hand slow work to `host.loop.worker()`
  ([§11](#11-http-server-and-background-work)).
- `host.publish(channel, value)` works from any thread. aerogel keeps the latest value of each
  channel, so a page that opens or reloads gets them all at once.
- `permissions.functions` applies to capability commands too.

`CapabilityHost` gives you `allocator`, `io`, `environ_map`, `loop` and `publish`.

**In minidesktop:** [md-shared](https://github.com/davidnoronha1/minidesktop/tree/master/md-shared)
is a library of capabilities shared by several tools. md-bar uses
[`niri`](https://github.com/davidnoronha1/minidesktop/blob/master/md-shared/src/niri/niri.zig),
which publishes `workspaces` and `windows` and takes `focus_window`, `close_window` and more, plus
`sysinfo` and `tray`. The page reads them like this
([md-shared/ui/signals.ts](https://github.com/davidnoronha1/minidesktop/blob/master/md-shared/ui/signals.ts)):

```ts
export function follow<T = any>(name: string) {
  const value = signal<T | undefined>(undefined);
  const channel = new aerogel.Channel(name);
  channel.onmessage = (event: MessageEvent<T>) => (value.value = event.data);
  return Object.assign(value, { close: () => channel.close() });
}

const windows = follow<Window[]>("niri.windows");
await aerogel.call("niri.focus_window", id);
```

More detail: [library.md §5](library.md#5-capabilities).

---

## 5. The page API (`window.aerogel`)

aerogel injects this into the page before any of its scripts run.

| Member | What it does |
|---|---|
| `ready` | A promise that resolves once the bridge is connected |
| `call(name, input)` | Call a native function or capability command. JSON in and out for capabilities and built-ins, typed schema messages for C/Zig libraries |
| `callRaw(name, bytes)` | Call a native function with raw bytes, get a `Uint8Array` back |
| `new Channel(name)` | Subscribe to a published channel. Works like a `BroadcastChannel`: `onmessage`, `addEventListener`, `close()` |
| `onMessage(topic, cb)` | Receive events a native library or host pushes, such as streamed results. Returns an unsubscribe function |
| `send(topic, data)` | Send bytes to a native library that listens |
| `launchArgs` | `{ argv, cwd, files }` for this window: what the launcher was started with, and the file grants |
| `onLaunch(cb)` | Called when a single-instance app is launched again with new arguments |
| `fileUrl(token)` | The URL to read or write a granted file ([§7](#7-files)) |
| `popoutHeight`, `setPopout(surface)` | Popouts under a desktop panel ([§8](#8-desktop-windows-panels-and-dialogs)) |
| `installer.install()`, `installer.uninstall()` | Install or remove the app's shortcuts |

**In minidesktop:** md-chat streams an AI answer
([chat/src/app.ts](https://github.com/davidnoronha1/minidesktop/blob/master/chat/src/app.ts)):

```ts
await aerogel.call("chat.send", { prompt });
aerogel.onMessage("chat.delta", (data) => append(data.text));
aerogel.onMessage("chat.done", () => finish());
aerogel.onMessage("chat.error", (data) => fail(data.message));
```

[md-shared/ui/capabilities.ts](https://github.com/davidnoronha1/minidesktop/blob/master/md-shared/ui/capabilities.ts)
wraps `call` in a typed client, so `call("apps.launch", { id })` is checked against the capability's
command list at build time.

More detail: [bridge.md](bridge.md).

---

## 6. Native C or Zig libraries

For native code that isn't in your host program (an existing C library, or an app with only a
config), aerogel loads a shared library and calls its exported functions. Messages are flat arenas:
one buffer, offsets instead of pointers, read by the page with no decode step.

```c
AEROGEL_MESSAGE(node_request, F(u32, node_id))
AEROGEL_MESSAGE(node_response, F(bool, ok) F(str, error) A(node_child, children))

void get_tree_node(aerogel_arena *a, const node_request *in, node_response *out) { ... }

AEROGEL_BEGIN_EXPORT
AEROGEL_EXPORT(get_tree_node, node_request, node_response)
AEROGEL_END_EXPORT
```

```ts
const node = await bridge.getTreeNode({ nodeId: 101 }); // types from `aerogel-tool types`
```

The pure-Zig SDK in `runtime/aerogel.zig` does the same with comptime reflection. DiskSpace and
GSNode in this repo are built this way. minidesktop doesn't need it: its native code lives in
capabilities instead.

More detail: [new_microapp.md](new_microapp.md), [c_interface.md](c_interface.md).

---

## 7. Files

There are three ways for a page to get at files, from narrowest to widest.

**Launch grants.** A launcher names files, and the page gets a token for each, nothing else. The
token's URL supports `GET`/`HEAD` with byte ranges and `PUT` for an atomic save, with an `ETag`
that refuses to overwrite a file someone else changed.

```sh
aerogel launch --app-dir share/md-pdf --file-rw=report.pdf
```

```ts
const [file] = aerogel.launchArgs.files;
const pdf = await fetch(aerogel.fileUrl(file.token)).then((r) => r.arrayBuffer());

await fetch(aerogel.fileUrl(file.token), {
  method: "PUT",
  headers: { "If-Match": file.etag },
  body: saved,
});
```

**In minidesktop:** md-pdf saves annotations in place this way, and
[viewers/launch.sh](https://github.com/davidnoronha1/minidesktop/blob/master/viewers/launch.sh)
is the launcher. [md-shared/ui/files.ts](https://github.com/davidnoronha1/minidesktop/blob/master/md-shared/ui/files.ts)
has the helpers for conditional writes and conflicts.

**Built-in filesystem functions.** `builtinFs.roots` lets the page list, open and save inside chosen
folders, with no native code: `fs_roots`, `fs_stat`, `fs_list`, `fs_open`, `fs_revoke`, `fs_save_as`,
`fs_mkdir`, and `fs_search` to find files by name. Each must also be in `permissions.functions`.
When the window runs in the shared daemon, the daemon answers `fs_search` from one index that it
keeps up to date by watching the folders, so a search only looks at folders whose names changed.

```zig
const roots = [_]aerogel.builtin_fs.Root{.{ .path = "~", .access = .read }};
.config = .{ .builtinFs = .{ .roots = &roots }, ... }
```

**In minidesktop:** md-launch's file search uses a read-only root at `~`, and finds files as you type.

**Blobs.** Native code that produces something for the browser to show (an image, a video) can hand
it over as a one-shot blob URL instead of inline bytes.

More detail: [files.md](files.md), [builtin_fs.md](builtin_fs.md), [bridge.md §6](bridge.md#6-large-blob-streaming).

---

## 8. Desktop windows, panels and dialogs

`app.runDesktopWindow(init, opts)` opens the app in the shared daemon and serves it until the window
closes. On Wayland, `md-layer-proxy` turns the window into a layer-shell surface, so a Chromium
window can be a panel, an overlay or a fixed-size dialog.

| Option | What it does |
|---|---|
| `widget.layer` | `background`, `bottom`, `top` (default) or `overlay` |
| `widget.anchor` | Screen edges to attach to: `top`, `bottom`, `left`, `right` |
| `widget.width`, `widget.height` | Size. `0` stretches between opposite anchors |
| `widget.margin` | Space from the anchored edges |
| `widget.exclusive` | Space to reserve, so other windows don't cover it |
| `widget.keyboard` | `none`, `exclusive` or `on_demand` |
| `widget.output` | Which screen |
| `widget.transparent` | See-through background |
| `widget.popouts` | Allow popout panels below it (`aerogel.setPopout`) |
| `fixed_size` | A normal window that keeps this size, for dialogs |
| `allow_fallback` | Open an ordinary window if the layer proxy isn't there |

**In minidesktop:** three different shapes from the same call.

```zig
// md-bar: a full-width strip along the top, with popouts
.widget = .{ .anchor = &.{ .top, .left, .right }, .width = 0, .height = 35, .popouts = true, ... }

// md-launch: a keyboard-grabbing overlay near the top of the screen
.widget = .{ .layer = .overlay, .anchor = &.{.top}, .width = 1040, .height = 600,
             .margin = .{ .top = 120 }, .keyboard = .exclusive, .transparent = true }

// md-dialog: a plain window of a fixed size
.fixed_size = .{ .width = w, .height = h }
```

More detail: [desktop.md](desktop.md), [layer-proxy-design.md](layer-proxy-design.md),
[wlproxy/README.md](../wlproxy/README.md).

---

## 9. The shared daemon and launching

One daemon process holds one warm Chromium for every app. It starts on the first launch and exits
after 5 minutes with no windows. Each app gets its own origin, `http://<app>.localhost:<port>`, so
apps keep separate storage. The port comes from the profile folder, so it stays the same across
restarts and apps keep their data. `--port` picks one yourself.

```sh
aerogel launch --app-dir <dir> [--file <path>] [--file-rw <path>] [-- <argv...>]
aerogel daemon [--port <port>] [--idle-timeout <ms>] [--hub] [--hub-port <port>] ...
aerogel daemon ping | list | close --target <id> | shutdown
```

From Zig, `aerogel.client.launch(init, .{ .config_path = ..., .argv = ... })` does the same as
`aerogel launch`, and `aerogel.client.openWindow` opens a window for a page you serve yourself.

**In minidesktop:** md-pdf, md-image-viewer, md-font and md-record have no Zig of their own. Each is a
config plus a page, and [viewers/launch.sh](https://github.com/davidnoronha1/minidesktop/blob/master/viewers/launch.sh)
runs `aerogel launch` for them. The Zig tools use `runDesktopWindow`, which talks to the same daemon.

More detail: [daemon.md](daemon.md).

---

## 10. The channel hub

With `aerogel daemon --hub`, the daemon also listens on `127.0.0.1:47311` (`--hub-port` to change it)
and keeps named JSON channels that programs outside aerogel
can write to, such as a browser extension, and that desktop tools can read and send commands
through.

| From | How |
|---|---|
| A browser extension or script | `GET`, `POST`, `PUT` or a WebSocket on `http://127.0.0.1:47311/_hub/<channel>` |
| A desktop tool | `aerogel.client.hubGet`, `hubSet`, `hubSend`, `hubList`, or `hub.subscribe` on the control socket |

`--hub-origin <origins>` limits which extension origins may connect, and `--hub-token <token>`
requires a bearer token from clients with no `Origin`. Apps keep their own port, so turning the hub
on or off doesn't touch their data.

An app that needs the hub sets `.hub = true` in its window options. When that app is the one that
starts the daemon, the daemon starts with `--hub`. A daemon that is already running without it is
left as it is.

**In minidesktop:** md-launch and md-bar set `.hub = true`
([launch/src/main.zig](https://github.com/davidnoronha1/minidesktop/blob/master/launch/src/main.zig)), so
whichever starts first brings the hub up. The md-launch Tabs extension
([launch/chromium-tabs/](https://github.com/davidnoronha1/minidesktop/tree/master/launch/chromium-tabs))
keeps the `tabs` channel up to date over a WebSocket. md-launch's `@t` mode reads it with `hubGet`
and sends `{"action":"focus","tabId":…}` back down with `hubSend`
([md-shared/src/tabs.zig](https://github.com/davidnoronha1/minidesktop/blob/master/md-shared/src/tabs.zig)).

---

## 11. HTTP server and background work

`app.server` is an Express-style server. `useFirst` puts middleware ahead of the file server, `use`
puts it behind.

```zig
try app.server.?.useFirst(null, health);

fn health(_: ?*anyopaque, req: *aerogel.Request, res: *aerogel.Response, next: *const aerogel.Next) anyerror!void {
    if (!std.mem.eql(u8, req.path, "/api/health")) return next.run();
    try res.text("ok");
}
```

`app.tasks()` is the app's event loop. Use it instead of your own threads:

```zig
const loop = app.tasks().?;
try loop.post(&apps, loadApps);               // soon, on the loop
const worker = try loop.worker();             // a second loop for slow work
try worker.postOnce(&reader, Reader.read, 200);
```

**In minidesktop:** md-launch posts `loadApps` to the loop so the desktop entries load while the
window opens.

More detail: [library.md](library.md).

---

## 12. Development workflow

- **Live page reload.** Pass `watch_ui = true` and serve from a folder, and the page reloads
  whenever `index.html` changes.
- **Hot module reload with the real host.** Set `AEROGEL_DEV_URL` to a Vite dev server and aerogel
  loads the page from it. minidesktop's
  [ui/viteAerogel.ts](https://github.com/davidnoronha1/minidesktop/blob/master/ui/viteAerogel.ts)
  plugin does this for you: `bun run dev` in a tool folder starts Vite, starts the tool with
  `AEROGEL_DEV_URL`, and proxies `/_aerogel` to it.
- **Fast compile errors.** `make watch` (`zig build check --watch -fincremental`) reports errors as
  you save.
- **Tests.** `zig build test`.

---

## 13. Packaging

`aerogel-tool` turns an app into one self-extracting binary, and generates TypeScript types for
native libraries.

```sh
aerogel-tool package --workingDir <app> --config aerogel.cfg.json --buildPackage out --aerogelBinary zig-out/bin/aerogel-prod
aerogel-tool inspect out
aerogel-tool types --library native/libnative.so --output js/aerogel-types.ts
```

A Zig host app can embed its page instead: minidesktop's production builds serve the page from
the package appended to each tool (`allow_embedded_package`).

More detail: [library.md §6](library.md#6-packaging--installer-hooks), [PWA.md](../PWA.md).

---

## 14. Environment variables

| Variable | What it does |
|---|---|
| `AEROGEL_DAEMON` | Path of the daemon binary launchers start |
| `AEROGEL_NO_DAEMON` | `1` to run standalone instead of in the daemon |
| `AEROGEL_BROWSER_WRAPPER` | Run the browser through this command |
| `AEROGEL_BROWSER_ARGS` | Extra browser arguments |
| `AEROGEL_LAYER_PROXY` | Path of `md-layer-proxy` |
| `AEROGEL_DEV_URL` | Load the page from this dev server |

---

## Further reading

[daemon.md](daemon.md) · [bridge.md](bridge.md) · [library.md](library.md) ·
[c_interface.md](c_interface.md) · [new_microapp.md](new_microapp.md) · [files.md](files.md) ·
[builtin_fs.md](builtin_fs.md) · [desktop.md](desktop.md) · [web_app.md](web_app.md) ·
[platform.md](platform.md) · [PWA.md](../PWA.md)
