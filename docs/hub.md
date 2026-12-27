# Channel hub (`aerogel daemon --hub`)

The hub is an optional, in-memory store of named JSON **channels** inside the shared daemon. It
lets something outside aerogel, such as a browser extension or a local script, publish state that
desktop tools can read, watch and send commands back to, without either side knowing about the
other.

md-launch's `@t` mode is the first user: the **md-launch Tabs** Chromium extension keeps the
`tabs` channel up to date with your open tabs, and md-launch reads it and sends back `focus` and
`close` commands.

Source: `src-zig/daemon/hub.zig` (channels, HTTP and WebSocket handling, auth, and `Server`, the
hub's own listener) and the `hub.*`
handlers in `src-zig/daemon/daemon.zig`. Client helpers are in `src-zig/daemon/client.zig`.

---

## 1. Turning it on

The hub is off by default. Start the daemon with any of the hub flags:

```sh
aerogel daemon --hub
aerogel daemon --hub-origin chrome-extension://<extension-id>
aerogel daemon --hub-token "$(openssl rand -hex 16)"
```

| Flag | Effect |
|---|---|
| `--hub` | Enable `/_hub/<channel>` on the hub's own port and the `hub.*` control-socket methods |
| `--hub-origin <origins>` | Comma-separated list of exact `Origin` values to accept. Implies `--hub` |
| `--hub-token <token>` | Bearer token required from clients that send no `Origin` header. Implies `--hub` |
| `--hub-port <port>` | Port for the hub's own listener (default 47311). Implies `--hub` |

**Port.** The hub has its own loopback listener, on **47311** (`hub.default_port`) unless you pass
`--hub-port`, so extensions and scripts need no configuration. The daemon's app port doesn't change:
it stays the stable port derived from the profile directory (or `--port`). That matters because
the app port is part of every app's origin (`http://<app>.localhost:<port>`), and a new origin
means a page starts without its stored data. If 47311 is taken, the hub logs a warning and listens
on another port, and clients that expect 47311 won't connect. `aerogel daemon ping` reports the
port in use as `hubPort`.

**Autostart.** A launcher that starts the daemon passes `--hub` when the environment has
`AEROGEL_HUB=1`. Set it once in your session (for example in niri's `environment {}` block), so the
hub is on whichever tool starts the daemon first. Without it, start the daemon yourself with
`--hub` before any launcher does. `--hub-origin` and `--hub-token` are not passed on autostart.

**Lifetime.** Channels live in memory only. They are lost when the daemon exits, and the hub does
not keep the daemon alive: it still exits after the idle timeout (5 minutes with no windows by
default). Producers like the Tabs extension reconnect and push their state again when the daemon
comes back. Add `--idle-timeout 0` if the hub should stay up all session.

---

## 2. Channels

- A channel name is 1 to 64 bytes of `[A-Za-z0-9._-]`, and not `.` or `..`.
- Each channel holds the **latest JSON value** pushed to it and when it was last updated.
- Channels are created on first write. Up to 128 channels, 32 producer WebSockets and 64
  control-socket subscribers at a time. A value can be up to 4 MiB.

---

## 3. Who may connect

Every HTTP or WebSocket request to `/_hub/<channel>` is checked in this order:

1. **Host header.** It must be `127.0.0.1:<port>` or `localhost:<port>`. Anything else gets
   `403 Forbidden host`, which blocks DNS-rebinding pages.
2. **Origin, if the request has one.**
   - With `--hub-origin`, the origin must exactly match one of the listed values.
   - Without it, any `chrome-extension://…` origin is accepted.
   - Ordinary web pages (`http://`, `https://`, `null`) are always rejected.
3. **No Origin (local scripts, curl).**
   - With `--hub-token`, the request needs `Authorization: Bearer <token>`. The comparison is
     constant-time.
   - Without a token, local requests are accepted.

The Origin check keeps web pages out. It does not keep local programs out: any process on the
machine, from any user, can reach `127.0.0.1:47311` and send an `Origin: chrome-extension://…`
header, which passes the check whether or not `--hub-token` is set (the token only applies to
requests with no Origin). Treat channels as readable and writable by everything local, and don't
put secrets in them.

The control socket (`daemon.sock`, mode `0600`, same-user peer check) needs none of this.

---

## 4. HTTP API

All on the hub's port (47311 by default), under `/_hub/<channel>`.

| Request | Body | Response |
|---|---|---|
| `GET` | | `200` with the channel's latest JSON, or `null` if it has none |
| `POST` or `PUT` | a JSON value | `200 {"ok":true}`. The value is stored and pushed to the channel's WebSockets and subscribers |
| `GET` with `Upgrade: websocket` | | A producer WebSocket on that channel (below) |

Errors: `400` for a bad channel name or invalid JSON, `403` for host or auth failures, `405` for
other methods, `413` over 4 MiB, `429` past 128 channels, `503` past 32 WebSockets.

```sh
curl -s http://127.0.0.1:47311/_hub/now-playing
curl -s -X PUT http://127.0.0.1:47311/_hub/now-playing \
     -H 'Authorization: Bearer <token>' \
     -d '{"title":"Song","artist":"Band"}'
```

---

## 5. Producer WebSocket

A WebSocket to `ws://127.0.0.1:47311/_hub/<channel>` is a two-way pipe for one channel:

- **Text frames you send** must be JSON. Each one replaces the channel's value and notifies
  subscribers. It is not echoed back to the WebSockets on that channel. Frames that aren't valid
  JSON are ignored.
- **Text frames you receive** are values written through HTTP or `hub.set`, and commands sent with
  `hub.send`. Your producer decides what a command means.
- Ping is answered with pong. Close is answered and the connection ends.

This is the shape the Tabs extension uses: it pushes `{tabs, favicons}` whenever tabs change,
and acts on `{"action":"focus","tabId":…}` and `{"action":"close","tabId":…}` that come down.

---

## 6. Control-socket methods

Desktop tools use the daemon's control socket, in the same line-delimited format as the other
methods in [daemon.md](daemon.md#3-control-socket-protocol). When the hub is off, each of these
returns the error `hub_disabled`.

| Method | `params` | `result` |
|---|---|---|
| `hub.list` | `{}` | `{"channels":[{"name":"tabs","hasValue":true,"clients":1,"subscribers":0,"updatedAtMs":…}]}` |
| `hub.get` | `{"channel":"tabs"}` | `{"channel":"tabs","value":…,"connected":true,"updatedAtMs":…}` |
| `hub.set` | `{"channel":"tabs","value":…}` | `{"ok":true}`. Stores the value and pushes it to the channel's WebSockets and subscribers |
| `hub.send` | `{"channel":"tabs","value":…}` | `{"sent":N}`. Sends the value to the channel's producer WebSockets only, without storing it |
| `hub.subscribe` | `{"channel":"tabs"}` | The same reply as `hub.get`, then the connection stays open |

After `hub.subscribe`, every update on that channel arrives as an event line:

```json
{"method":"hub.event","params":{"channel":"tabs","value":{…}}}
```

`connected` tells you whether a producer WebSocket is attached, for example whether the extension
is running.

### From Zig

```zig
const aerogel = @import("aerogel");

const snap = try aerogel.client.hubGet(arena, environ_map, null, "tabs");
_ = try aerogel.client.hubSend(arena, environ_map, null, "tabs",
    \\{"action":"focus","tabId":42}
);
```

`hubList`, `hubGet`, `hubSet` and `hubSend` are available. `null` uses the default socket path.
There is no client helper for `hub.subscribe` yet.

---

## 7. Example: md-launch tabs

1. Set `AEROGEL_HUB=1` in your session, or start the daemon yourself with `aerogel-prod daemon --hub`.
2. Load `minidesktop/launch/chromium-tabs/` as an unpacked extension in Chromium. It connects to
   `ws://127.0.0.1:47311/_hub/tabs` and reconnects with backoff.
3. In md-launch, type `@t`. `launch/src/tabs.zig` reads the channel with `hubGet` and sends
   `focus` and `close` with `hubSend`.

If the hub is off, md-launch shows "Start aerogel daemon with --hub to enable browser tabs".
