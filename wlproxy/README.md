# md-layer-proxy

A small, single-threaded Wayland wire proxy (pure Zig, Linux-only, no
`libwayland`, no libc) that converts selected `xdg_toplevel` windows into
`zwlr_layer_shell_v1` layer surfaces while leaving all other windows and
protocols untouched.

See `../docs/layer-proxy-design.md` for the full design. This directory implements
steps 1 and 2 (pass-through with `SCM_RIGHTS` forwarding, and widget
conversion with config file, popups, decorations, synthetic configures, and
`delete_id` tracking). Aerogel registers widgets and fixed-size dialogs at runtime.

## Build and test

It is a program of its own that shares no code with the aerogel runtime. On Linux,
aerogel's `zig build` puts it in `zig-out/bin/md-layer-proxy`, and `zig build test`
runs its tests (unit and recorded fixture replay).

```sh
make -C .. test-live-proxy  # nested-niri scenarios, in parallel
```

## Usage

```sh
md-layer-proxy [--config FILE | --control PATH] [--log] -- COMMAND ARGS...
```

- Creates a listening socket `wayland-md-N` (mode `0600`) in
  `$XDG_RUNTIME_DIR`, guarded by an exclusive `flock` on `wayland-md-N.lock`.
- Connects upstream to the original `$WAYLAND_DISPLAY` (absolute paths are
  allowed).
- Forks the proxy loop into a child process and `exec`s `COMMAND` in the
  original process, preserving PID, signals, exit status, and all inherited
  file descriptors (such as aerogel's `--remote-debugging-pipe` on fds 3 and 4).
  The proxy closes all unowned inherited descriptors so the other end sees EOF
  when `COMMAND` exits.
- Exits and removes its socket once `COMMAND` has exited and no client remains.

## Minimizing

A window without an `app_id` that asks to be minimized is taken off the screen until it closes. That is
Chromium's "is sharing your screen" bar, whose Hide button does nothing on compositors that can't
minimize. Windows with an `app_id` are left alone, since nothing could bring them back.

## Runtime registration

Aerogel apps can use [runDesktopWindow](../docs/desktop.md) directly. Each dynamic widget registration matches one live surface. The proxy only buffers new surface requests while a widget is waiting. It checks the exact app ID so a browser prompt arriving first cannot take the widget role. Dialog sizing works on ordinary toplevels without buffering.

Use `--control "$XDG_RUNTIME_DIR/my-app.sock"` for one shared browser. The proxy
binds a private Linux UNIX datagram socket (mode `0600`) before executing the
browser. In this mode the proxy starts with an empty registry, including no
default dialog prefixes. It tracks shared memory from the first connection
so even a later launch can request transparency.

1. Bind a datagram client socket, for example with Linux abstract autobind.
   Send one `register` request per launch, in aerogel's message format
   ([message.zig](../src-zig/protocol/message.zig)). Wait for the reply before
   opening the window: `{"id":1,"result":{}}`, or
   `{"id":1,"error":{"code":"...","message":"..."}}` if the proxy rejected it.

   ```json
   {"id":1,"method":"register","params":{"window":"bar1","widget":{"app_id":"chrome-bar-Default","size":{"height":34},"control":"popout"}}}
   ```

   ```json
   {"id":1,"method":"register","params":{"window":"choice1","dialog":{"app_id":"chrome-choice-Default","width":400,"height":200}}}
   ```

2. Send a `resize` event to expand that widget and enable its keyboard:

   ```json
   {"method":"resize","params":{"window":"bar1","surface":{"height":400,"keyboard":1,"x":20,"y":34,"w":300,"h":366}}}
   ```

   and one with `{"height":34,"keyboard":0}` to collapse it. Set `control` to `"popout"`
   to let clicks through outside the base strip and optional rectangle.
   Omit it to keep the whole widget interactive. All updates use the same socket.
3. Send `{"method":"unregister","params":{"window":"bar1"}}` on close or failed launch. Updates
   and unregister need no return address and receive no reply. Unregister
   immediately stops matching new windows and applying updates. Existing
   surfaces retain their Wayland roles until destruction.

Use a unique launch ID of 1–128 printable ASCII bytes without spaces and an
exact app ID of 1–255 bytes without wildcards. Each must be unique among
active registrations. Retrying an identical datagram is safe. The proxy accepts
up to 256 active registrations and 8192 bytes per datagram. Widgets use the
fields below. At runtime a fixed-size widget can also use `"anchor":[]` to
center the window. Dialogs require positive width and height.

## Static config format

A JSON file, typed by [layer.zig](../src-zig/protocol/layer.zig). An unknown field or value is an error,
reported with its line and column; no comments or trailing commas.

```json
{
  "widgets": [
    {
      "app_id": "chrome-iloihpalnoaamidgnejmjbndibbcddll-Default",
      "layer": "top",
      "anchor": ["top", "right"],
      "size": { "width": 360, "height": 260 },
      "margin": { "top": 12, "right": 12 },
      "keyboard": "on_demand"
    }
  ]
}
```

Fields of a widget (only `app_id` is required):

- `app_id`: exact, or a prefix ending in `*`. The first matching widget wins.
- `layer`: `background`, `bottom`, `top` (default) or `overlay`
- `anchor`: any of `top`, `bottom`, `left`, `right` (default `["top", "right"]`)
- `size`: `width` (default `400`) and `height` (default `300`). `0` stretches between opposite
  anchored edges; `0` on an unstretched axis is an error.
- `margin`: `top`, `right`, `bottom`, `left` (default `0`)
- `exclusive`: exclusive zone in pixels (default `0`)
- `keyboard`: `none` (default), `on_demand` or `exclusive`
- `output`: `wl_output` name
- `control`: path of a datagram socket the proxy creates. A `resize` event (above, without `window`)
  sets the surface height (never below `size`), whether it takes the keyboard on demand, and a
  rectangle that takes input besides the top `size` rows. The rest lets clicks through.
- `keys`: up to 4 `{ "from": "RRGGBB", "to": "RRGGBBAA" }`. Pixels of exactly `from` are rewritten
  as `to` in the client's shm buffers, for see-through widgets. Frames stay blank until one
  contains a key.

### Static dialogs

Beside `widgets`, `dialogs` lists app_id prefixes of windows to keep at one size, so niri and sway
float them as dialogs. The size follows the prefix: `<prefix><width>x<height>`, then nothing or
`-...`. The proxy sends it as both the minimum and the maximum size and drops the window's own
limits. The default is `["chrome-localhost__md-dialog-"]`; `[]` turns this off.

## Behavior notes

- Open widgets as plain app windows (`chromium --app=URL`), not installed PWAs.
  Chromium always draws its own title bar and margin on PWAs. The app ID is
  `chrome-<host>__<path>-<profile>`, so give each widget its own URL path.
- Builds of Chromium without Google API keys show a warning bar above the page.
  Setting `GOOGLE_API_KEY`, `GOOGLE_DEFAULT_CLIENT_ID` and
  `GOOGLE_DEFAULT_CLIENT_SECRET` to any value (e.g. `no`) removes it.
- Widget configures send `xdg_toplevel` states `{activated, tiled_*}`, and
  `xdg_surface.set_window_geometry` is dropped so the configured size is
  authoritative.
- Maximize and fullscreen requests from the client are dropped and answered with
  a synthetic configure carrying the same states and size; matching
  `ack_configure` serials are swallowed.
- `--log` prefixes lines with monotonic `[+<ms>ms]` timestamps and logs
  `xdg_popup` lifecycle, `wl_pointer`/`wl_keyboard` enter/leave/button events,
  dropped `set_window_geometry`, and synthetic configures.

## Protocol references

Opcodes, argument orders, and enum values in `src/wire.zig` are verified against
upstream XML (not vendored):

- `wayland.xml` (wayland 1.26.0)
- `xdg-shell.xml` (wayland-protocols 1.49, v7)
- `xdg-decoration-unstable-v1.xml` (wayland-protocols 1.49, v2)
- `linux-dmabuf-v1.xml` (wayland-protocols 1.49, v6)
- `cursor-shape-v1.xml` (wayland-protocols 1.49, v2)
- `wlr-layer-shell-unstable-v1.xml` (wlroots/wlr-protocols master, v5)
- `wlr-virtual-pointer-unstable-v1.xml` (swaywm/wlr-protocols, v2; used by `tests/vpointer.py`)
