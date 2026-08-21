# The bridge: what it costs now, and what to do instead

## TL;DR

Protobuf is not the bottleneck. The **transport** is.

Every `callFn` currently costs **five CDP WebSocket round-trips**, two base64
conversions, a `new Function`-grade V8 source parse, and a char-by-char `atob`
decode. A protobuf encode/decode of a few-KB message is *microseconds* against
that. Swapping protobuf for MessagePack / CBOR / a hand-rolled format while
keeping this transport wins approximately nothing.

The ordered fix:

1. **Move the data plane off CDP onto a WebSocket** served by the existing
   `HttpListener`. One round-trip, raw binary, no base64. Keep CDP for what it
   is good at: window control, lifecycle, script injection.
2. **Give large blobs their own path** — an HTTP `GET` handle served straight
   off the native pointer, so bytes never enter the JS heap unless asked for.
3. **Only then** revisit the schema layer. Three options are laid out below,
   cheapest first.

Steps 1 and 2 need **zero application code changes** — `callFn(name, Uint8Array)
→ Promise<Uint8Array>` is the only surface `diskscan.ts` and `gst.ts` touch, and
it keeps that exact signature.

---

## 1. What a single call costs today

Trace one `getTreeNode()` from `diskspace/src/services/diskscan.ts`:

| # | Where | What happens |
|---|-------|--------------|
| 1 | `JSApi.cs:16-25` | `callFn` wraps params in a `Blob`, pushes a descriptor to `outbox`, pings the CDP binding |
| 2 | `WorkSystem.cs:41` | host → browser: `Runtime.evaluate("…outbox.pop()")` — **RTT 1**, V8 parses and runs a source string |
| 3 | `WorkSystem.cs:55` | host → browser: `Runtime.evaluate("…blobStore.pop()")` — **RTT 2** |
| 4 | `WorkSystem.cs:69` | `IO.resolveBlob` — **RTT 3** |
| 5 | `WorkSystem.cs:72` | `IO.read` — **RTT 4**, payload arrives **base64** |
| 6 | `NativeCapablility.cs:128` | the actual native call (the only part that is real work) |
| 7 | `NativeCapablility.cs:141` | result → **base64** |
| 8 | `WorkSystem.cs:32` | host → browser: `Runtime.evaluate` with the entire base64 payload **interpolated into a JS source string** — **RTT 5**. V8 must parse a source literal the size of your result. |
| 9 | `JSApi.cs:38` | `Uint8Array.from(atob(resp), c => c.charCodeAt(0))` — a closure call **per byte** |

Five serialized round-trips over a WebSocket that also carries every other CDP
event, ~33% size inflation twice over, and two O(n) passes in the slowest
possible JS idiom. That is the latency budget. Protobuf is a rounding error
inside step 6.

### Bugs that fall out of the same design

These are worth listing because the redesign deletes them rather than fixing
them:

- **`WorkSystem.cs:74` truncates at 1 MB.** `IO.read` is called with
  `size: (int)1e6` and no `eof` loop. Any payload above that is *silently*
  truncated. Do not port this cap forward.
- **`NativeCapablility.cs:139` leaks on every call.** Every output pointer is
  appended to `_danglingNativePtrs` and only freed in `Dispose()`. `scan_step`
  runs per tick and `get_tree_node` per navigation, so this grows without bound
  for the entire process lifetime.
- **The `pop()` pairing is accidental.** `outbox.pop()` and `blobStore.pop()`
  are both LIFO, and `newWork.msg` (the blob token that exists precisely to
  correlate them) is never read. It works only because every live call is
  `kind: 2` and handlers do not interleave. Two concurrent `callFn`s that
  interleave across an `await` will pair the wrong blob with the wrong function.
- **Kinds 0/3/4 never resolve.** `send`, `fcallFn` and `xcallFn` push to the
  outbox but hit `default:` in `WorkSystem.cs:80`, which returns without ever
  calling back — the JS promise hangs forever. Either implement them or delete
  them.

---

## 2. The replacement: a WebSocket data plane

`HttpListener` supports `AcceptWebSocketAsync()`, so there is no new dependency.

```
browser page ──ws://localhost:<bridgePort>/_aerogel/ws──> HttpListener ──> native fn
```

### Where it listens

The bridge must **not** depend on the file server being on. Every app config
(`diskspace/config.json`, `gsnode/config.json`, and the macOS/Windows variants)
sets `fileServer: false` and lets Vite serve the page on `port` — so gating the
bridge on the file server would mean it never runs for any real app.

Two modes, decided in `Program.cs`:

| `fileServer` | Bridge listens on | Origin relationship |
|---|---|---|
| `true` | the file server's own listener, `port` | same-origin — no CORS |
| `false` (all app configs) | its own `HttpListener` on a probed free port | cross-origin from Vite's `port` |

The allowed origin is always the **app's** origin (`http://localhost:{port}`),
never the bridge's own. In the cross-origin case the blob response carries
`Access-Control-Allow-Origin` for it, and `blobUrl()` returns an **absolute**
URL so it resolves against the bridge rather than the Vite dev server.

### Frame layout

8-byte header, little-endian, payload 8-byte aligned so a `DataView` or a
typed-array view over the body needs no re-copy.

**Request** (JS → host):

```
 0  u32  token      correlation id
 4  u16  fnId       index into the manifest table
 6  u16  flags      bit 0 = want a blob handle instead of inline bytes
 8  ...  payload    the encoded request message, raw
```

**Response** (host → JS):

```
 0  u32  token      echoes the request, or 0 for an unsolicited push
 4  u16  status     0 = ok, 1 = error (payload is UTF-8 text), 2 = event
 6  u16  flags
 8  ...  payload    raw result bytes
```

Correlation is by **token in the header**, which is what kills the `pop()`
pairing bug: concurrent and out-of-order calls are correct by construction.

### Handshake, and why it also answers the "dynamic" question

On connect the client sends the shared secret; the host replies with a JSON
manifest built from `__aerogel_export_functions`:

```json
{ "functions": [ { "id": 0, "name": "start_scan",
                   "inputType": "start_scan_request",
                   "outputType": "scan_ack" } ] }
```

The native library already declares `input_type` / `output_type` per function
(`native.h:88`) and nothing consumes them today. Now they arrive in the browser
at runtime, which is the hook every "dynamic" option in §4 hangs off.

After the handshake, a call is: build header, `ws.send(buffer)`, resolve the
promise from the token map on the reply. **One round-trip, no base64, no
`Runtime.evaluate`, no `IO.read`, no V8 source parse.**

### It also gets you push

Nothing in the CDP design let the host initiate. A WebSocket does. `scan_step`
today is a JS poll loop — one full five-RTT call per tick just to ask "done
yet?". With `status: 2` event frames, the native side pushes progress and the
poll loop disappears. That is a latency win no serialization format can give
you.

### Auth — do not skip this

A CDP binding is only reachable from the attached target. **An open localhost
WebSocket is reachable by any page in the browser and any local process.**
Without a check you are handing arbitrary native function invocation — including
`move_to_trash` — to anything that can open a socket to `127.0.0.1`.

Mitigation is cheap:

- Host generates a random 128-bit secret at startup.
- It is baked into the injected shim source, which only the attached target
  receives (via `Page.addScriptToEvaluateOnNewDocument`).
- First frame on the socket must present it; wrong or missing → close.
- Validate the `Origin` header against the app's origin.

Blob handle ids are random 64-bit rather than sequential — the URL is the only
thing guarding that buffer from another local process, and `1, 2, 3…` is
guessable.

---

## 3. Large blobs

Two cases that should not be conflated:

**JS → native (upload).** The payload *is* the frame body. `HttpListener`
reassembles it, and it reaches `CallByteFn` as a `Span<byte>` — which is already
the signature. Nothing extra needed; the 1 MB `IO.read` cap simply does not
exist here.

**native → JS (download).** Two sub-cases:

- *You want the bytes in JS* (parse a protobuf, feed a WASM decoder): inline in
  the response frame. `event.data` is already an `ArrayBuffer` when
  `binaryType = "arraybuffer"` — one copy, no base64, no `atob`.

  **There is a ceiling on inline frames.** A WebSocket message is delivered
  whole, so the client buffers the entire thing; measured here, 64 MB inline is
  fine, and a 256 MB frame makes the client reset the connection. Treat
  ~32 MB as the practical inline limit and use a blob handle above it.

- *You want the browser to consume them* (image, video, font, a file to
  download, anything you'd hand to `createImageBitmap`): use a **blob handle**.
  Native calls `ag_blob(data, len, "image/png", AG_BLOB_OWNED)`, which routes to
  the host through the callback table installed at load, parks the `(ptr, len,
  mime)` in a one-shot table, and returns a `u64` the message carries as a `blob`
  field. The JS accessor turns it into a URL:

  ```
  GET /_aerogel/blob/{id}
  ```

  served with `UnmanagedMemoryStream` **directly off the native pointer** —
  zero copy on the host side, streamed by the browser's network stack, freed
  after the read. The page does `<img src={url}>` or
  `fetch(url).then(r => r.arrayBuffer())` and the bytes never touch the JS heap
  unless it explicitly asks for them.

  Handles are one-shot and expire, so they cannot be replayed by another local
  process that guesses an id.

---

## 4. The schema layer — implemented: flat arena

**Status: done.** `runtime/aerogel.h` + `runtime/aerogel.js` implement the flat
arena described as option (c) below, and `diskspace` runs on it. There is no
`app.proto`, no `protoc-c`, no `protobufjs-cli`, no `pbts`, and no generated
files: the schema is C macros in `native/src/schema.h`, and the layout is
published at runtime from descriptors the compiler filled in.

`demo/` and `gsnode/` still use protobuf-c and their own `native.h`. That works
unchanged — the bridge only moves bytes, and `callFn` remains the raw layer
beneath the schema-driven `call`.

The original three options are kept below for the reasoning.

### The options as originally assessed

Do this **after** step 1, and measure first (§5). If the transport fix moves you
from ~1 ms to ~30 µs per call, the format may genuinely stop mattering.

### (a) Cheapest: drop the codegen, keep protobuf

`make build-proto-js` already emits `native/schemas.json` — the protobufjs JSON
descriptor. `gsnode/native/schemas.json` and `demo/native/schemas.json` exist
right now and nothing reads them.

Serve that file from the host and build codecs at runtime:

```js
const root = protobuf.Root.fromJSON(await (await fetch("/_aerogel/schema")).json());
const start_scan_request = root.lookupType("start_scan_request");
```

- Kills the `pbts` + static-module step.
- Kills **140 KB of generated `types.js`** per app from the bundle (replaced by
  ~6 KB of JSON + the ~35 KB protobufjs runtime).
- `protoc-c` still runs on the native side.

This is a build-system simplification, not a latency change. Worth doing on its
own merits.

### (b) What you actually asked for: X-macro reflection, no codegen at all

Make the **C struct the single source of truth**. One macro describes the fields
once, and expands twice — once to define the struct, once to emit a runtime
field-descriptor table:

```c
#define FIELDS_scan_ack(F)          \
    F(bool,     ok,           1)    \
    F(str,      error,        2)    \
    F(u32,      root_node_id, 3)

AEROGEL_MESSAGE(scan_ack, FIELDS_scan_ack)
```

Export the descriptor table next to `__aerogel_export_functions`. The host ships
it to the browser at handshake, and JS **compiles a codec at runtime** —
`new Function` over the descriptor, so each message type gets a monomorphic,
JIT-friendly encoder/decoder rather than an interpreter loop.

- No `protoc`, no `protoc-c`, no `pbts`, no generated files in the tree.
- Adding a field means editing one macro line.
- The descriptor is ~200 bytes per message; the runtime codec builder is a few
  hundred lines of JS, replacing the protobufjs dependency entirely.

**This is the recommendation** if measurement says format still matters.

### (c) Fastest and most invasive: flat zero-copy arena

Native writes a flat buffer; JS reads it in place with a `DataView`. No
encode/decode pass at all.

**There is a trap in the existing sketch.** `native.h:17-36` already gestures at
this with `aerogel_string` / `aerogel_array`, but both hold a raw `char *data`.
JS cannot write a native pointer, and pointer width differs between 32- and
64-bit — so `AEROGEL_FBYTEFN(test_packing, …)` in `demo/native/src/api.c` is
**unsound as written for JS → native input**. Making it work requires **u32
relative offsets** instead of pointers, which in turn means every native
function must copy into an arena rather than pointing at things it already
has — `gst_version_string()`'s result, a `GArray`'s backing store. That is a
real cost, paid on every call, in exchange for removing a pass that step 1 may
have already made irrelevant.

Don't start here.

### Not worth it: MessagePack / CBOR / JSON

Dynamic and schema-free, yes — but per-field allocation on decode and slower
than protobuf for this message shape. They solve the "no codegen step" problem
that (b) solves better, and cost latency doing it.

---

## 5. Measured

The transport in §2/§3 is implemented (`src/Bridge.cs`) and was exercised
against a stub native library speaking the `AerogelFnDef` ABI — `noop` (returns
16 bytes), `echo`, and `bigblob` — driven by a client using the exact framing
the browser shim uses.

**Correctness**

| Check | Result |
|---|---|
| 4 KB echo round-trips byte-exact | pass |
| 5 concurrent calls each resolve with *their own* result | pass |
| 1 / 8 / 64 MB results arrive whole | pass (the old `IO.read` path truncated at 1 MB) |
| Blob handle → HTTP GET streams 16 MB whole | pass |
| Blob handle replay → 404 (one-shot) | pass |
| Empty native result rejects instead of hanging | pass |
| Standalone (no file server) bridge serves calls | pass |
| Cross-origin blob GET carries CORS header, streams whole | pass |
| Connection from a foreign `Origin` rejected at handshake | pass |
| Correct origin + wrong token → close 1008, no manifest leaked | pass |

**Latency** (localhost, stub native fn, so this is transport cost only)

| | µs/call |
|---|---|
| sequential `noop` (16 B out) | 155 |
| sequential `echo` (4 KB each way) | 162 |
| pipelined `noop` (10 000 in flight) | 33 |

Payload size is *free* at these scales — 4 KB costs the same as 16 B, which is
the point: you are paying for round-trips, not for bytes, and certainly not for
the format. A meaningful chunk of the 155 µs is the test client's own event loop
rather than the host.

**Throughput**

| Path | Size | Rate |
|---|---|---|
| inline frame | 16 MB | 259 MB/s |
| inline frame | 64 MB | 217 MB/s |
| inline frame | 256 MB | client reset — use a handle |
| blob handle | 64 MB | 181 MB/s |
| blob handle | 256 MB | 258 MB/s |
| blob handle | 512 MB | 293 MB/s |

**Not measured: the old CDP path.** The project does not build on this machine
(`../cdp/CdpClient.csproj` is absent — pre-existing, unrelated), so the
five-round-trip figure in §1 is read off the code, not timed. Before/after on
one machine is still worth doing; the harness makes it a small job.

**Whether §4 is worth doing.** At 33–155 µs/call for the whole transport, a
protobuf encode/decode of a few-hundred-byte message is well under 1% of the
budget. Unless a profile says otherwise, the schema work in §4 is a
build-simplification and bundle-size argument (option **a** — kill the codegen
step, drop 140 KB per app), not a latency one.

---

## 6. Status

Done:

- [x] WebSocket data plane behind an **unchanged** `callFn` signature — no app
      code changed (`src/Bridge.cs`, `src/JSApi.cs`, `src/FileServer.cs`,
      `src/Program.cs`). The CDP path remains only as a fallback for when the
      socket cannot be established at all.
- [x] Runs with or without the file server (§2 "Where it listens") — the
      `fileServer: false` case is the one every app actually uses.
- [x] Token + `Origin` auth on the socket.
- [x] Native output pointers freed immediately after the frame is written;
      `__aerogel_free_ptr` moved into `native.h` so every app gets it on
      recompile (`NativeCapability.CallBytes` / `FreeOutput`).
- [x] Blob handles + `GET /_aerogel/blob/{id}`, exposed as
      `window["🦆"].blobUrl(name, params)`.
- [x] Correctness + latency + throughput measured (§5).

Known, deliberate:

- Native calls are **serialized** (`_nativeLock`) because the libraries keep
  global state (`scan_state`, `gs_init_done`) and were only ever called from a
  single CDP handler. The receive loop is not serialized, so a slow call no
  longer blocks reading the next request off the wire.
- Because dispatch goes through `Task.Run`, two calls sent back-to-back may
  reach the native library in either order. Not a regression — `outbox.pop()`
  was LIFO, so the old path reordered too — but if strict FIFO is ever wanted,
  chain dispatch per connection instead of `Task.Run`.

Not done:

- [ ] Time the old CDP path on a machine where the project builds, for a real
      before/after.
- [ ] Decide on §4. Do not touch the three apps' `.proto` files before then.
- [ ] Delete or implement the dead `send`/`fcallFn`/`xcallFn` kinds — the new
      shim no longer defines them, but `WorkSystem.cs`'s `switch` still has the
      unreachable arms.

## 7. Update: async functions replaced the push-frame plan

The "convert scan_step's poll loop to a subscription" item above shipped, but
not as a push-frame/feedback stream. `scan_step` is gone entirely, along with
any notion of the client polling progress. Instead:

- A native function can be declared `AEROGEL_EXPORT_ASYNC`/
  `AEROGEL_EXPORTA_ASYNC` (`runtime/aerogel_export.h`): it's invoked
  synchronously just long enough to kick off real work (typically a spawned
  thread) and replies later via a generated `fn##_complete()` helper, on
  whatever thread finishes the work. The host defers that call's `StatusOk`/
  `StatusError` reply until then — no new status code, no new client API, the
  existing `call()`/`callFn()` promise just resolves late.
- `diskspace`'s `start_scan` uses this: `scan.c` spawns a real background
  thread that walks the whole tree, guarded by a `platform_mutex` embedded in
  `scan_state` (new: `diskspace/native/src/platform_thread.h/.c`) so
  `get_tree_node`/`get_node_path` can keep serving concurrently. There is no
  more `current_path`/live-progress field — `scan_result` is counts-only,
  delivered once. `useScan.ts` gets live tree fill-in by refetching on its
  own timer instead of consuming server-pushed progress.
- Separately, a generic pub/sub primitive shipped too (`ag_send`/
  `window["🦆"].onMessage`/`.send`, `status: 5`) — unrelated to the async-call
  mechanism, for push that isn't tied to any particular call. Nothing uses it
  yet.
- Response compression (gzip/brotli for blobs above a size threshold, gzip
  for large inline WS frames) also shipped, gated on the same "payload size
  is free, round trips aren't" finding from §5 — see `CLAUDE.md` for the
  fuller writeup of all of the above; this section is intentionally just a
  pointer so the "not done" list above isn't misread as still open.
