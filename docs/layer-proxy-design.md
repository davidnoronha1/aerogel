# md-layer-proxy: design

These are the original design notes. The current [control protocol](../wlproxy/README.md) also supports runtime registration and targeted updates. See [Desktop windows](desktop.md) for the app API.

## Problem

We want rich widgets (media, notification history, dashboards) built with aerogel and shown as
real desktop panels: anchored to a screen edge, present on every workspace, above other windows.

On Wayland that is what `zwlr_layer_shell_v1` is for, but Chromium only creates normal windows
(`xdg_toplevel`). niri window rules can float, place and round such a window, but it still
belongs to one workspace.

## Idea

A small proxy sits between Chromium and niri. It forwards everything unchanged, except that
windows on a widget list are turned into layer surfaces.

```
Chromium  <-- wayland-md-0 -->  md-layer-proxy  <-- wayland-1 -->  niri
                                      ^
                                      | control socket (placement)
                                   md-bar
```

Chromium believes it has a normal window. niri believes it has a normal panel.

### Goals

- No Chromium patch and no `LD_PRELOAD`.
- Ordinary windows on the same connection behave exactly as without the proxy.
- No pixel copies: buffers are file descriptors, which are passed on. Only `key` rules touch pixels,
  in place.
- Unknown protocols pass through without the proxy having to understand them.

### Non-goals

- Turning arbitrary apps into panels. Only aerogel widgets are targeted.
- X11, or compositors without `zwlr_layer_shell_v1`.
- Real Chromium transparency; `key` rules imitate it (see [Popouts and transparency](#popouts-and-transparency)).

## Choosing which windows to convert

The match key is the Wayland `app_id`. aerogel's daemon notes (`aerogel/docs/daemon.md`) record:

| Opened with | `app_id` | Usable |
|---|---|---|
| `PWA.launch` (`"pwa": true`) | `chrome-<32-char-id>-Default`, unique and stable | yes |
| `Target.createTarget` | `chromium` for every window | no |

**Widgets use `chromium --app=URL`**, which reports `chrome-<host>__<path>-<profile>`. PWAs also have a
unique ID, but Chromium always draws its own frame on them; see
[Which kind of Chromium window](#which-kind-of-chromium-window). Titles are not a safe fallback: they can change,
and may arrive after the decision has to be made.

## Translation

### Object IDs: reuse, don't renumber

Wayland clients number their objects, and the server expects new IDs without gaps. A proxy that
adds or drops objects would normally have to renumber every ID in every message, which needs a
signature table for every protocol.

This can be avoided. A normal window uses two IDs and a layer surface also needs two, so each
widget reuses its own:

| Client's ID | Client thinks it is | niri sees |
|---|---|---|
| `A` | `xdg_surface` | a `zwlr_layer_shell_v1` binding private to this widget |
| `B` | `xdg_toplevel` | the `zwlr_layer_surface_v1` |

Both sides therefore use the same numbers all the time. The proxy only tracks the few object
types it rewrites, and forgets an ID when niri sends `wl_display.delete_id`.

Binding needs the layer-shell global's name and the client's `wl_registry` ID. The proxy sees
both pass by.

### Creating a window

The client creates `A` and `B` before sending `set_app_id`, and that choice can't be undone
later. So the proxy pauses that connection's requests from `get_xdg_surface` onwards, keeping
bytes and file descriptors in order, until the first of these:

| Event | Decision |
|---|---|
| `set_app_id` on the list | widget |
| `set_app_id` not on the list | normal window |
| `get_popup` on that `xdg_surface` | normal popup |
| first commit of that surface | normal window |
| `wl_display.sync`, or a 100 ms timeout | normal window (prevents a deadlock) |

A normal window's held messages are released unchanged. For a widget, the proxy sends:

```
wl_registry.bind(layer_shell_name, "zwlr_layer_shell_v1", version, A)
A.get_layer_surface(B, wl_surface, output or null, layer, "md-widget")
B.set_size / set_anchor / set_margin / set_exclusive_zone / set_keyboard_interactivity
```

It then replays the remaining held messages through the rules below.

### Requests (Chromium to niri)

| Chromium sends | Proxy sends |
|---|---|
| `xdg_surface.ack_configure(serial)` | `layer_surface.ack_configure(serial)` |
| `xdg_surface.set_window_geometry(w, h)` | dropped: the configured size is authoritative (forwarding it makes the two sides resize each other forever) |
| `xdg_surface.get_popup(id, parent = A, pos)` | the same with a null parent, then `B.get_popup(id)` |
| `xdg_toplevel.destroy` | `layer_surface.destroy` |
| `xdg_surface.destroy` | `layer_shell.destroy` (needs version 3; niri offers 5) |
| `set_title`, `move`, `resize`, min/max size, minimise | dropped |
| maximise, fullscreen | dropped, answered with a repeat of the last configure |
| another window's `set_parent(B)` | `set_parent(null)` |
| nested popups (parent is a popup) | unchanged |

A repeated configure needs a serial that niri never issued. The proxy remembers it and swallows
the matching `ack_configure`.

### Events (niri to Chromium)

| niri sends | Chromium receives |
|---|---|
| `layer_surface.configure(serial, w, h)` | `xdg_toplevel.configure(w, h, states)`, then `xdg_surface.configure(serial)` |
| `layer_surface.closed` | `xdg_toplevel.close` |

`states` contains `activated` and the four `tiled_*` states.

### Which kind of Chromium window

Widgets must be plain app windows (`chromium --app=URL`), **not installed PWAs**. In Chromium 159,
`BrowserNativeWidgetAuraLinux::UseCustomFrame()` returns true for every PWA window, whatever the page,
the manifest or the "use system title bar" setting says. A plain app window gets no Chromium frame as
long as the compositor offers server-side decorations, and the proxy answers that it does.

Tested with a 360x260 widget unless noted:

| Window | Result |
|---|---|
| **`--app=URL`** | page only, exactly the configured size (160x60 also works), `display-mode: standalone` |
| PWA | title bar, 10 px margin, never narrower than 500 px |
| PWA with `browser.custom_chrome_frame = false` | same as PWA |
| PWA with `window-controls-overlay` and `DesktopPWAsWindowControlsOverlayWithNoToggle` (600x400) | page fills the window, but Chromium draws an address, menu and close button in the corner; the margin stays |
| PWA with `borderless` or `unframed` (600x400) | same as PWA; the code requires an Isolated Web App |
| PWA told it is `fullscreen` | page only, but shows "To exit full screen" for about 4 seconds |

Consequences:

- The app ID is `chrome-<host>__<path>-<profile>`, for example
  `chrome-127.0.0.1__widget-a_index.html-Default`. The port and query are not part of it, so each widget
  needs its own path or host.
- To open a widget in a running browser, start a second `chromium --app=URL` with the same
  `--user-data-dir`. It hands the URL over and exits. CDP's `Target.createTarget` opens ordinary windows.
- Chromium builds without Google API keys show a warning bar that shrinks the page. Setting
  `GOOGLE_API_KEY`, `GOOGLE_DEFAULT_CLIENT_ID` and `GOOGLE_DEFAULT_CLIENT_SECRET` to any value removes it.

### Window decorations

`zxdg_decoration_manager_v1.get_toplevel_decoration(D, B)` would be a protocol error, because `B`
is no longer a toplevel. Dropping it would leave a gap at ID `D`.

The proxy instead creates a harmless `wl_region` with ID `D` through the client's own
`wl_compositor`, and answers with "server-side decorations". `destroy` maps to the region's
`destroy`; `set_mode` and `unset_mode` are dropped.

Any other request that takes an `xdg_surface` or `xdg_toplevel` needs the same check. Of the
globals niri offers today, decoration is the only extension I know of that does. New globals must
be reviewed when niri or Chromium is updated.

## File descriptors

Descriptors travel beside the byte stream (`SCM_RIGHTS`), and receivers consume them in order.
The proxy never needs to know which message owns one, as long as it:

- forwards descriptors in order, no later than the bytes they arrived with;
- never drops or invents a message that carries one (none of the rewritten ones do);
- closes its own copies after sending;
- uses a control buffer large enough that descriptors are never truncated.

## Placement and control

Defaults are per widget:

```
app_id     chrome-<id>-Default
layer      background | bottom | top | overlay
anchor     any of top, bottom, left, right
size       width x height (0 = stretch between two anchored edges)
margin     top right bottom left
exclusive  pixels to reserve, 0 for none
keyboard   none | on-demand | exclusive
output     name, or unset for the compositor's choice
```

`keyboard` defaults to `none`. Widgets with text fields need `on-demand`.

md-bar must be able to open a widget under a button, so it can override placement through a Unix
socket in `$XDG_RUNTIME_DIR` (mode 0600), before launching a widget or while it is open:

```
place chrome-<id>-Default anchor=top,right margin=4,8,0,0 size=400x600
```

Live changes are sent as layer-surface requests followed by a surface commit. That commit could
also apply state Chromium has queued but not committed, so the proxy should wait for Chromium's
next commit, and force one only after a short timeout.

### Popouts and transparency

Two optional widget fields let one widget show popouts without a second window (md-bar's panels):

```json
"control": "/run/user/1000/md-bar-layer.sock",
"keys": [{ "from": "010302", "to": "00000000" }]
```

`control` is a datagram socket taking `resize` messages (`wlproxy/README.md`). `keys` (up to 4) shows
pixels of the colour `from` as `to`. The config file is JSON, typed by `src-zig/protocol/layer.zig`.

A datagram sends `set_size`, `set_keyboard_interactivity` and an input region (the rule's strip
plus the rectangle) and commits, unless the client is between `attach` and `commit`. The
exclusive zone is unchanged. The region is the `wl_region` that stands in for the decoration,
because the proxy can't allocate object IDs of its own. A window title would need no socket, but
Chromium delays title changes by 200 ms.

niri gives an on-demand surface the keyboard only on a click made while it is already on-demand,
so a page asks for the keyboard as the pointer reaches a button that opens a popout.

With `keys`, the proxy maps the client's shm pools, rewrites exact key pixels in each committed
ARGB buffer (all of it, as Chromium carries pixels between buffers) and clears the surface's
opaque region. Frames are blanked until one holds a key, which hides Chromium's white first
frame. Pools are paired with descriptors by kind: `create_pool` is the only request that passes
a regular file.

## Process and launching

- Zig, single-threaded, `poll` loop, no libwayland. Same approach as `wallpaper/src/wayland.zig`.
- One upstream connection per client connection.
- Bounded queues. When one side is slow, the proxy stops reading from the other.
- It lives in aerogel, which registers windows with it over a private protocol, but as a program of its
  own: it is Linux-only, and the aerogel runtime stays portable.

aerogel's daemon starts one Chromium for all apps, so `WAYLAND_DISPLAY` has to be set when *that
process* starts. Setting it on a later widget launch does nothing.

The simplest launcher is a wrapper used as the browser path: it starts the proxy, sets
`WAYLAND_DISPLAY`, then `exec`s Chromium. It must preserve the inherited descriptors, because
aerogel talks to Chromium over `--remote-debugging-pipe`. `aerogel daemon`
already has a `--browser <path>` option, but daemons started by a launcher don't get it, so
aerogel needs a small generic hook: a command to run the browser through.

## Failure behaviour

| Failure | Result |
|---|---|
| Proxy crashes | Chromium loses its display: **every aerogel window closes**, including ordinary ones |
| niri lacks layer shell | widgets open as normal windows |
| Unknown `app_id` | normal window |
| Malformed message | that connection is closed; others continue |
| Missed rewrite | niri raises a protocol error and disconnects Chromium |

The first row is the main risk. If it proves a problem, widgets can use a second Chromium with its
own profile, at the cost of that browser's memory.

One side effect: niri will probably report the proxy's PID for these windows, not Chromium's.

## Alternatives considered

| Option | Why not |
|---|---|
| niri rules plus the bar moving windows over IPC | no proxy needed and fine for click-away popups, but widgets may jump on workspace changes and don't sit above fullscreen windows |
| `LD_PRELOAD` shim | only works if Chromium loads a shared libwayland, and `ldd` showed no link to one |
| Patching Chromium | far too expensive to maintain |
| Headless Chromium drawn into a native surface | copies every frame; input, IME and popups must be rebuilt |

## Plan

1. **Pass-through.** Chromium runs through the proxy with video, clipboard, drag and drop, and
   resizing all working. This tests descriptors and back-pressure alone.
2. **One hardcoded widget** in a corner. Stop here and reassess if Chromium rejects the
   configure sequence or draws unwanted borders.
3. **Popups, decorations, keyboard focus and closing.**
4. **Widget list, control socket and aerogel launch.**

**Tests:** replay recorded byte streams through the translator and compare the output, including
messages split at every byte and descriptors arriving early. Run live tests in a nested niri, so
a protocol error can't take down real windows.

**Measure:** proxy memory, plus input latency and frame pacing with and without it.

## What is verified and what is not

Checked on this machine (niri 26.04, Chromium 159):

- niri offers `zwlr_layer_shell_v1` version 5, `xdg_wm_base` 7 and `zxdg_decoration_manager_v1` 1.
- A PWA window with an `app_id` of the form `chrome-<id>-Default` was open in niri.
- `ldd` on the Chromium binaries lists no libwayland. It could still be loaded at runtime.
- aerogel spawns one Chromium per daemon, using `--remote-debugging-pipe`.

- Chromium sends `set_app_id` before the first commit, with no `sync` in between (logged with
  `WAYLAND_DEBUG=1`). The whole approach depends on this. The order is `get_xdg_surface`,
  `get_toplevel`, `get_toplevel_decoration`, `set_app_id`, `set_title`, size limits, `set_mode`,
  `commit`. The decoration request comes *before* the app ID, so it must be held too.
- niri accepts one layer-shell binding per widget. The widget is listed by `niri msg layers`, not by
  `niri msg windows`, and stays when the workspace changes.
- Real pointer clicks, typing with `keyboard=on-demand`, and dropdowns work. With `keyboard=none` the
  widget never gets the keyboard.
- PWA windows ask for client-side decorations (`set_mode(1)`).
- A page that calls `requestFullscreen()` keeps its configured size, and nothing loops.
- One Chromium process opens two Wayland connections; only one creates the window.

Not tested:

- aerogel can't open widgets this way yet: its daemon uses `PWA.launch` or `Target.createTarget`.
- Message names and versions above were written from knowledge of the protocols and must be
  checked against the XML files during implementation.

## Open questions

1. **Transparency.** Can an app window have a transparent background? If not, niri layer rules may
   still give rounded corners, but not see-through panels.
2. **Background widgets.** Does Chromium throttle a widget that never has keyboard focus?
3. **Fractional scaling.** Expected to pass through, but untested.
4. **Show and hide.** Is closing and relaunching fast enough, or should the proxy unmap and remap
   the surface?
