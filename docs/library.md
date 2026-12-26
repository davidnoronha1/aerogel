# Using Aerogel as a Zig Library

Aerogel can be consumed as a normal Zig package/submodule. A consumer executable
gets the app lifecycle, config loading, embedded-package detection, browser
launch, native bridge, installer hooks, and an Express-style HTTP server with
only a few lines of code.

---

## 1. Add the Dependency

```zig
// build.zig.zon
.{
    .name = .my_app,
    .version = "0.1.0",
    .minimum_zig_version = "0.17.0-dev.1893+78e3b1c73",
    .dependencies = .{
        // Path/submodule dependency:
        .aerogel = .{ .path = "../aerogel" },

        // Or a git URL (pin the hash via `zig fetch --save git+...`):
        // .aerogel = .{
        //     .url = "https://example.com/aerogel.tar.gz",
        //     .hash = "...",
        // },
    },
    .paths = .{""},
}
```

```zig
// build.zig
const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const exe = b.addExecutable(.{
        .name = "my-app",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
    });

    const aerogel = b.dependency("aerogel", .{
        .target = target,
        .optimize = optimize,
    });
    exe.root_module.addImport("aerogel", aerogel.module("aerogel"));

    b.installArtifact(exe);
}
```

The `aerogel` module embeds `runtime/aerogel.js` automatically, so consumers do
not need any extra anonymous imports.

---

## 2. Minimal Consumer App

```zig
const std = @import("std");
const aerogel = @import("aerogel");

const Health = struct { ok: bool };

pub fn main(init: std.process.Init) !void {
    const app = try aerogel.App.init(init, .{
        .config = .{
            .appId = "com.example.myapp",
            .appName = "My App",
            .port = 8080,
            .appDirectory = "www",
            .loadLibrary = &.{"./native/libnative.so"},
            .allowedPaths = &.{"."},
        },
        .working_dir = ".",
    });
    defer app.deinit();

    const server = app.server.?;

    // Ahead of the file server. The last one added runs first.
    try server.useFirst(null, api);
    try server.useFirst(null, logRequest);

    try app.run();
}

fn logRequest(_: ?*anyopaque, req: *aerogel.Request, res: *aerogel.Response, next: *const aerogel.Next) anyerror!void {
    _ = res;
    std.debug.print("{s} {s}\n", .{ req.method, req.path });
    try next.run();
}

fn api(_: ?*anyopaque, req: *aerogel.Request, res: *aerogel.Response, next: *const aerogel.Next) anyerror!void {
    if (std.mem.eql(u8, req.path, "/api/health")) return res.json(Health{ .ok = true });
    if (std.mem.eql(u8, req.path, "/api/echo")) return res.text(req.body);
    try next.run();
}
```

`App.init` owns and frees its loaded config/package resources, bridge, server,
and duplicated option paths (`working_dir`). Passing a
heap-backed config such as one returned by `Config.fromFile` via
`options.config` transfers that value's ownership to the `App`; do not call
`deinit` on your copy separately. Any other strings placed directly inside an
in-code `options.config` must outlive the `App` (literals are fine).
`defer app.deinit()` stops and frees everything.

### Config sources

`App.init` resolves configuration in this order:

1. Config embedded in a self-extracting package appended to the executable.
2. `options.config_path` (with optional `options.variant`).
3. `options.config` as an in-code `aerogel.Config`.

If none is available, `App.init` returns `error.MissingConfig`.

```zig
// Config file + variant (same as the CLI host):
const app = try aerogel.App.init(init, .{
    .config_path = "aerogel.cfg.json",
    .variant = "package",
    .working_dir = ".",
});

// External package file listed in config ("package": "app.aerogel")
// is opened automatically during App.init as well.
```

Useful `options` fields:

| Option | Description |
|---|---|
| `config` | In-code `aerogel.Config` |
| `config_path` | Path to `aerogel.cfg.json` |
| `variant` | Config variant name |
| `working_dir` | Working directory for assets/config resolution |
| `auto_run_override` | Overrides `config.autoRun` (`""` clears it) |
| `allow_embedded_package` | Detect an attached self-extracting package (default `true`) |
| `assets` | Files compiled into the program (`.{ .path = "index.html", .bytes = @embedFile(...) }`), served instead of `config.appDirectory` |
| `capabilities` | Native features compiled into the program, see [Capabilities](#5-capabilities) |
| `default_installer` | Wire built-in installer/uninstaller bridge hooks (default `true`) |

---

## 3. HTTP Server & Middleware

`BridgeHttpServer` serves both the app's pages and the bridge they talk to. It
answers the bridge's own paths under `/_aerogel/` first (WebSocket, blobs, file
grants and the JS shim), then runs its middleware in order. `App.init` adds one:
the file server, for static files (embedded package or disk), HTML shim
injection, manifest origin rewrite and directory listings.

### Middleware

```zig
const Api = struct {
    greeting: []const u8,

    fn handle(ctx: ?*anyopaque, req: *aerogel.Request, res: *aerogel.Response, next: *const aerogel.Next) anyerror!void {
        const self: *Api = @ptrCast(@alignCast(ctx.?));
        if (!std.mem.eql(u8, req.path, "/hello")) return next.run();
        try res.text(self.greeting);
    }
};

try server.useFirst(&api, Api.handle); // ahead of the file server
try server.use(null, fallback);        // behind it: only what it passes on
```

`ctx` is handed to the handler unchanged and must outlive the server.
Middleware that does not finish the response must call `try next.run()`. If the
response is not sent after the chain completes, the server sends `404`.

### Request helpers

`Request` exposes `method`, `raw_url`, `path` (URL-decoded, without query),
`query`, `headers`, `body` (buffered up to 8 MB, supports `Content-Length` and
chunked transfer encoding), and `header(name)`.

`BridgeHttpServer` uses `std.http.Server` for request parsing, body decoding, response
framing (including `HEAD` and keep-alive handling), and WebSocket upgrades.
`Request.http` and `Response.http` expose the underlying
`*std.http.Server.Request` for advanced use.

### Response helpers

```zig
try res.send(200, "text/plain; charset=utf-8", "ok");
try res.sendEmpty(204);
try res.text("ok");
try res.html("<h1>Hello</h1>");
try res.json(Health{ .ok = true });
try res.jsonStatus(201, Health{ .ok = true });
try res.notFound("missing");
```

`App` owns a `FileGrants` registry (`app.files`) serving `/_aerogel/file/<token>` with byte-range `GET`/`HEAD` and atomic/incremental `PUT`. See [docs/files.md](files.md).

```zig
const info = try app.files.?.grantWithInfo("/path/to/doc.pdf", .{ .read = true, .write = true });
// Revoke later (App.deinit() revokes any remaining grants):
_ = app.files.?.revoke(&info.token);
```

---

## 4. Background Work

Native code needs no threads, locks or queues of its own. `app.tasks()` is the app's own event loop,
which runs inside `run` or `wait`; anything quick can run there. `worker()` is a second loop on a
thread aerogel starts when it is first asked for, shared by everything that takes a while.

```zig
const loop = app.tasks().?;
const worker = try loop.worker();

// A source: runs `step` when a descriptor is ready or its deadline has come.
try loop.add(.init(&watcher));

try worker.post(&reader, Reader.read);              // soon
try worker.postOnce(&reader, Reader.read, 200);     // in 200 ms, however often it is asked for
try worker.postWith(&reader, Reader.open, .{ .path = path }); // with a copy of the argument
```

A source is any type with `deadline() ?i64` and `step(fds, now_ms)`, and `pollfds()` if it waits for
descriptors:

```zig
pub fn pollfds(self: *const Watcher) [1]aerogel.PollFd { ... }
pub fn deadline(self: *const Watcher) ?i64 { return self.at; }
pub fn step(self: *Watcher, fds: []const aerogel.PollFd, now: i64) void { ... }
```

All of these can be called from any thread. Before freeing what was handed to a loop, call
`remove(&it)`: it drops what is still waiting and returns once nothing of it is running.

`app.runInDaemonWindow(init, options)` opens the app in a window of the shared daemon and serves it
until that closes.

## 5. Capabilities

A capability is a native feature compiled into the program. `App.init` starts it, connects it to the
pages, and `app.deinit()` stops it, so the program needs no HTTP routes or message handling for it:

```zig
var lamp: Lamp = .{};
const app = try aerogel.App.init(init, .{
    .config = config,
    .capabilities = &.{.init("lamp", &lamp)},
});
```

```zig
const Lamp = struct {
    host: aerogel.CapabilityHost = undefined,

    pub const Command = union(enum) { level: struct { percent: i32 }, off };

    pub fn start(self: *Lamp, host: aerogel.CapabilityHost) !void {
        self.host = host; // allocator, io, environ_map, loop
        host.publish("level", 10);
    }
    pub fn stop(self: *Lamp) void { ... }

    pub fn run(self: *Lamp, command: Command) !void {
        switch (command) {
            .level => |l| self.host.publish("level", l.percent),
            .off => self.host.publish("level", 0),
        }
    }
};
```

```js
await aerogel.call("lamp.level", { percent: 40 });

const level = new aerogel.Channel("lamp.level"); // works like a BroadcastChannel
level.onmessage = (event) => show(event.data);   // or addEventListener("message", ...)
level.close();
```

- Each field of `Command` is a function. Its input is JSON. `run` may return `!void` (resolves to `null`/`undefined`), or any JSON-serializable value (or `protocol.message.Raw` for pre-serialized JSON). It may also take a call-scoped `arena: std.mem.Allocator` as its second parameter (`fn run(self: *T, arena: std.mem.Allocator, command: Command)`). An error rejects the call with the error name. `permissions.functions` applies to these names too.
- `run` is called on the app's loop, so it must not wait for long. Hand slow work to `host.loop.worker()`.
- `host.publish` works from any thread. aerogel keeps the latest value of each channel: a new or
  reloaded page gets all of them at once, and later only those that changed.
- `Command` and `run` can be left out. A capability that fails to start is logged and left out.

## 6. Packaging & Installer Hooks

`App` detects a self-extracting package appended to its own executable
automatically. Package the consumer binary with `aerogel-tool` (built from the
Aerogel repository):

```bash
# Build the consumer executable first, then attach the package payload:
zig build -Doptimize=ReleaseSmall

aerogel-tool package \
  --config aerogel.cfg.json \
  --buildPackage zig-out/bin/my-app-package \
  --aerogelBinary zig-out/bin/my-app
```

Running `my-app-package` opens the embedded config and assets through `App.init`.
Native libraries are optional. Omit `loadLibrary` when the app has none.

For a host that supplies its own configuration to `App.init`, pass the frontend
directory directly. This skips config discovery and keeps the archive uncompressed
so the executable can memory-map it.

```bash
aerogel-tool package --aerogelBinary zig-out/bin/my-app \
  --appDirectory dist --buildPackage zig-out/bin/my-app-package
```

The same arguments work with `aerogel` without the `package` subcommand.
Keep embedded package detection enabled in the host and use a separate output path.

### First-run installer flow

If the config has `"performInstallOnFirstRun": true` and a `variants.installer`
section, `App.init` checks the OS shortcut via `installer.isInstalled` and serves
the installer variant UI on first run. Once installed, the original app config is
used for the install/uninstall hooks and for the normal app UI.

### Custom install/uninstall hooks

By default (`default_installer = true`), the bridge's install/uninstall handlers
are wired to `app.install()` / `app.uninstall()`, which call
`installer.installApp` / `installer.uninstallApp` with the target app config and
the original config path/working directory. Override them if desired:

```zig
fn onInstall(ctx: *anyopaque) void {
    const app: *aerogel.App = @ptrCast(@alignCast(ctx));
    app.install() catch |err| std.debug.print("install failed: {any}\n", .{err});
}

fn onUninstall(ctx: *anyopaque) void {
    const app: *aerogel.App = @ptrCast(@alignCast(ctx));
    app.uninstall() catch |err| std.debug.print("uninstall failed: {any}\n", .{err});
}

app.setInstallHandler(app, onInstall);
app.setUninstallHandler(app, onUninstall);
```

Pass `.default_installer = false` to `App.init` if you want full control and
will install your own handlers. `App.install()`, `App.uninstall()`,
`setInstallHandler`, and `setUninstallHandler` still work either way.
