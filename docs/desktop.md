# Desktop windows on Wayland

For a Zig app with a file server, call `app.runDesktopWindow` after adding your middleware. Serve your page at `/` or put an `index.html` in the app directory. Aerogel uses the app ID to generate a unique launch URL, maps that URL to the index route and opens one shared-daemon window. You can leave `launchBrowser` at its default.

## A transparent top bar

```zig
_ = try app.runDesktopWindow(init, .{
    .widget = .{
        .anchor = &.{ .top, .left, .right },
        .width = 0,
        .height = 34,
        .exclusive = 34,
        .transparent = true,
        .popouts = true,
    },
});
```

A zero dimension stretches between opposite anchors. A positive exclusive zone reserves workspace even when a panel grows. Widgets also accept `layer` (background, bottom, top or overlay), `margin`, `output` and `keyboard` (none, on_demand or exclusive). An empty anchor centers a fixed-size widget.

For transparency, import `@aerogel/ui/widget.css` in the page and use `hasBackground={false}` on the Radix theme. Paint the visible parts of the UI yourself. The proxy makes exact matches of the reserved colour `#010302` transparent in shared-memory buffers. Keep it out of icons and other visible content.

## A popout below the bar

```ts
import { createPopout } from "@aerogel/ui/popout";

const panel = createPopout({ gap: 6, maxHeight: 520 });
```

Set `.popouts = true` in the widget declaration above. The authenticated bridge supplies the bar height and forwards updates to that window. Aerogel's file server injects the bridge automatically. If your middleware builds its own HTML, serve the result of `server.injectShim(html)` and free it after sending.

1. Call `panel.prepare()` on hover so the compositor can grant keyboard focus on the first click.
2. Call `panel.show(element)` after mounting the panel. It observes resizes. For animations, pass the final `{ left, width, height }` in CSS pixels. An optional `top` overrides the default of bar height plus gap.
3. Call `panel.hide()` on close and `panel.dispose()` on teardown.

The helper grows a top strip downward. Input outside the strip and panel passes through. Set `keyboard: false` in the helper for a pointer-only panel.

The helper sets two CSS properties after the bridge handshake. Use them to keep layout and input geometry aligned.

```css
.bar { height: var(--aerogel-bar-height, 100vh); }
.panel { position: fixed; top: calc(var(--aerogel-bar-height) + var(--aerogel-popout-gap)); }
```

For tests or a custom host, pass `barHeight` and `send(surface)` explicitly. The callback receives the requested surface height, keyboard mode and optional clickable rectangle. Returning a promise keeps updates in order.

## Fixed-size and ordinary windows

```zig
_ = try app.runDesktopWindow(init, .{
    .fixed_size = .{ .width = 400, .height = 205 },
    .allow_fallback = true,
});
```

Aerogel puts a random access token in the window's URL (`?k=`), and its file server only serves HTML pages to requests that have it. The page carries the bridge's secret, so without this any local process could fetch it. If your own middleware serves the page or checks requests, pass 32 random characters as `.token` and compare them yourself. The window ID is public, so it can't be used for this.

Choose one of `fixed_size` or `widget`. Omit both for an ordinary Chromium `--app` window. On niri, `prefer-no-csd` provides the frameless appearance for ordinary app windows. Decorations still depend on the compositor. Fixed-size windows have equal minimum and maximum dimensions. On niri and sway this makes them float.

## Managing your own event loop

If the host also waits for stdin, timers or other events, call `app.prepareDesktopWindow(init, opts)` once after registering middleware and before `app.start()`. It accepts the same options and returns the argument for `aerogel.client.openWindow(init, options)`. Run that blocking call on a worker while your loop serves the page.

The lower-level `aerogel.DesktopWindow.init` remains available for a custom server that needs to handle the generated route itself.

## Startup and lifetime

On Linux `zig build` also builds [`md-layer-proxy`](../wlproxy/README.md). Install it alongside the executable, on PATH or in `~/.local/bin`. Override discovery with `AEROGEL_LAYER_PROXY` or the `proxy` option. Use the same executable for every app sharing the daemon. With `allow_fallback`, a missing proxy or absent WAYLAND_DISPLAY gives an ordinary window. A rejected registration or a mismatched running wrapper still fails explicitly.

On Linux the first desktop app starts the daemon browser through the wrapper with software rendering. The daemon registers each rule at `$XDG_RUNTIME_DIR/aerogel/layer.sock` before opening its URL. It waits up to three seconds for acknowledgement and releases the registration on failure or close. Runtime popout messages are one-way. Reopen a window to apply a different role or base size. A browser flag or wrapper binary change requires restarting the shared daemon, which closes its windows. Installed PWAs use a separate launch path.
