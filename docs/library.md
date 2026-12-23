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

    // Middleware and routes are added before the built-in defaults are
    // appended, so they run first (Express-style order).
    try server.useSimple(logRequest);
    try server.get("/api/health", health);
    try server.post("/api/echo", echo);

    try app.run();
}

fn logRequest(req: *aerogel.Request, res: *aerogel.Response, next: *const aerogel.Next) anyerror!void {
    _ = res;
    std.debug.print("{s} {s}\n", .{ req.method, req.path });
    try next.run();
}

fn health(_: *aerogel.Request, res: *aerogel.Response) anyerror!void {
    try res.json(Health{ .ok = true });
}

fn echo(req: *aerogel.Request, res: *aerogel.Response) anyerror!void {
    try res.text(req.body);
}
```

`App.init` owns and frees its loaded config/package resources, bridge, server,
and duplicated option paths (`working_dir`, `browser_prefix`). Passing a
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
| `browser_prefix` | Custom browser executable/prefix |
| `auto_run_override` | Overrides `config.autoRun` (`""` clears it) |
| `allow_embedded_package` | Detect an attached self-extracting package (default `true`) |
| `default_installer` | Wire built-in installer/uninstaller bridge hooks (default `true`) |

---

## 3. HTTP Server & Middleware

`BridgeHttpServer` serves both the app's pages and the bridge they talk to. It
answers the bridge's own paths under `/_aerogel/` first (WebSocket, blobs, file
grants and the JS shim), then runs an ordered middleware list. `App.init` puts
`file_server` in that list: static files (embedded package or disk), HTML shim
injection, manifest origin rewrite, directory listing.

Routes and middleware added after `App.init` therefore see only requests that
the file server passes on. To run before it, insert at the front:

```zig
try server.middlewares.insert(0, .{ .name = "custom", .ctx = ctx, .handler = ctxMiddleware });
```

### Route shortcuts

```zig
const server = app.server.?;

try server.get("/hello", handler);
try server.post("/submit", handler);
try server.put("/item", handler);
try server.patch("/item", handler);
try server.del("/item", handler);

// Route with captured context:
try server.addRouteWithCtx("GET", "/items", ctx, handlerWithCtx);
```

Route handlers receive `*Request` and `*Response`.

### Custom middleware

```zig
// No captured state:
fn auth(req: *aerogel.Request, res: *aerogel.Response, next: *const aerogel.Next) anyerror!void {
    if (req.header("Authorization") == null) {
        try res.sendEmpty(401);
        return;
    }
    try next.run();
}
try server.useSimple(auth);

// With captured context:
try server.use(ctx, ctxMiddleware);
try server.useNamed("custom", ctx, ctxMiddleware);
```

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
try res.sendWithHeaders(200, "text/plain", "ok", "X-Custom: 1\r\n");
try res.sendEmpty(204);
try res.text("ok");
try res.html("<h1>Hello</h1>");
try res.json(Health{ .ok = true });
try res.jsonStatus(201, Health{ .ok = true });
try res.notFound("missing");
try res.redirect("/login");
```

`App` owns a `FileGrants` registry (`app.files`) serving `/_aerogel/file/<token>` with byte-range `GET`/`HEAD` and atomic/incremental `PUT`. See [docs/files.md](files.md).

```zig
const info = try app.files.?.grantWithInfo("/path/to/doc.pdf", .{ .read = true, .write = true });
// Revoke later (App.deinit() revokes any remaining grants):
_ = app.files.?.revoke(&info.token);
```

---

## 4. Packaging & Installer Hooks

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

Running `my-app-package` opens the embedded config/assets/native library through
`App.init` with no extra code.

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
