# Aerogel Bridge & Dataplane Architecture

The Aerogel bridge provides a high-throughput binary communication channel between web frontend views and native C/Zig libraries.

---

## 1. Architectural Overview & Thread Model

Aerogel uses a strict multi-threaded architecture across process boundaries to separate UI rendering, HTTP asset streaming, WebSocket frame dispatch, and sandboxed native execution.

```mermaid
flowchart TD
    subgraph BrowserProcess ["Browser Process (Chromium family)"]
        subgraph BrowserMainThread ["Browser Main / Renderer Thread"]
            UI["Web UI (Preact / DOM / Canvas)"]
            DOMHead["DOM Meta Tag (Bridge Token)"]
            JSBridge["aerogel.js (Private Closure)"]
        end
    end

    subgraph HostProcess ["Aerogel Host Process (Zig)"]
        subgraph MainThread ["Main / Supervisor Thread"]
            CLI["CLI & Config Loader"]
            CDP["CDP / Browser Supervisor"]
        end

        subgraph HTTPServerThread ["HTTP Server Thread"]
            BridgeHttpServer["Streaming HTTP Server"]
            ShimInjector["HTML Token & Shim Injector"]
            BlobServer["Raw Binary Blob Endpoint"]
        end

        subgraph BridgeThread ["WebSocket Bridge Thread"]
            WSServer["WebSocket Server (:PORT/_aerogel/ws)"]
            OriginValidator["Strict Origin & Token Validator"]
            Gatekeeper["Function Permission Gatekeeper"]
            TopicQueue["Topic Message Dispatcher"]
        end

        subgraph WorkerThread ["Sandboxed Worker Thread (Landlock LSM)"]
            SandboxEnv["Landlock LSM + PR_SET_NO_NEW_PRIVS"]
            BridgeDispatcher["Call Dispatcher"]
            ArenaAlloc["Monotonic Arena Allocator"]
        end
    end

    subgraph NativeThreads ["Native Library Threads (libnative.so)"]
        subgraph NativeExecution ["Native Execution (Inherits Landlock)"]
            CExport["Exported C ABI Handlers"]
            AsyncThread["Async Worker Threads (e.g. GStreamer / Scanner)"]
        end
    end

    CLI --> CDP
    CDP -.->|"Launches Process"| BrowserProcess

    UI -->|"HTTP GET /"| BridgeHttpServer
    BridgeHttpServer --> ShimInjector
    ShimInjector -->|"Injects HTML Token"| DOMHead
    DOMHead -->|"Extracts & Deletes Tag"| JSBridge

    JSBridge <-->|"ws://localhost:PORT/_aerogel/ws"| OriginValidator
    OriginValidator --> WSServer
    WSServer <--> Gatekeeper
    Gatekeeper <-->|"In-Memory Queue"| BridgeDispatcher

    BridgeDispatcher --> SandboxEnv
    SandboxEnv --> CExport
    CExport --> ArenaAlloc
    CExport -.->|"Spawns (Inherits Sandbox)"| AsyncThread
    AsyncThread -->|"send_message 'topic'"| TopicQueue
    TopicQueue --> WSServer
    WSServer --> JSBridge
```

### Thread Responsibilities

| Thread | Process | Responsibility |
|---|---|---|
| **Browser Main Thread** | Browser Process | Renders DOM / Canvas, executes `aerogel.js`, reads JIT `DataView` properties. |
| **Main / Supervisor Thread** | Aerogel Host (Zig) | Parses CLI flags & config, manages CDP connection and browser lifecycle. |
| **HTTP File Server Thread** | Aerogel Host (Zig) | Streams static web files, injects handshake `<meta>` token, serves binary blobs. |
| **WebSocket Bridge Thread** | Aerogel Host (Zig) | Handles WebSocket upgrades, validates `Origin` headers, parses 8-byte binary frames, gatekeeps RPCs against `permissions.functions`. |
| **Sandboxed Worker Thread** | Aerogel Host (Zig) | Locked down via **Linux Landlock LSM** (`PR_SET_NO_NEW_PRIVS`), executes native C ABI functions, manages flat arena allocations. |
| **Native Library Worker Threads** | Shared Library (`.so`) | Background threads spawned by native code (e.g. GStreamer pipeline threads, disk scanning thread pools). Automatically inherit Landlock restrictions. |

---

## 2. Binary Framing Protocol

All communication over the WebSocket connection uses a compact, 8-byte binary frame header followed by contiguous payload bytes:

```
 0                   1                   2                   3
 0 1 2 3 4 5 6 7 8 9 0 1 2 3 4 5 6 7 8 9 0 1 2 3 4 5 6 7 8 9 0 1
+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+
|                       Token (uint32_le)                       |
+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+
|   Function ID / Status (u16)  |        Flags (uint16_le)      |
+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+
|                        Payload Buffer                         |
|                             ...                               |
+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+
```

### Header Fields

- **Token (`uint32_le`)**: Unique sequential request identifier matching the client promise to the native response.
- **Function ID / Status (`uint16_le`)**:
  - *Client to Host*: Index of the target function to invoke (matching the runtime manifest).
  - *Host to Client*: Status code (`0 = Success`, `1 = Error`).
- **Flags (`uint16_le`)**: `0x1` = a message outside the call model, whose payload is `u16 topic length | topic | bytes` (both directions); `0x2` = the payload is gzipped.
- **Payload Buffer**: The contiguous flat memory arena buffer.

### JSON messages

Only bytes use that frame. Everything that is JSON goes in WebSocket text frames, in the format aerogel uses everywhere (`src-zig/protocol/message.zig`, also on the daemon's socket and to `md-layer-proxy`):

```
{"id":1,"method":"fs_stat","params":{"path":"/tmp"}}     page -> host
{"id":1,"result":{...}}                                  host -> page, or
{"id":1,"error":{"code":"...","message":"..."}}
{"method":"progress","params":{...}}                     event: no id, no reply
```

`aerogel.call(name, input)` makes a JSON request when the function's `inputType` is `"json"`, or a schema-encoded binary frame for native library functions. `aerogel.callRaw(name, bytes)` is the low-level escape hatch that always sends a raw binary frame (no schema), for `fs_save_as` or custom binary codecs. Multiple shared libraries may be loaded; function IDs span them in load order (`lib0 sync`, `lib0 async`, `lib1 sync`, ...), and each library receives its own `host_api` context so async replies and owned blobs are freed by the library that allocated them. The host's own methods are `aerogel.hello`, `aerogel.popout`, `aerogel.install` and `aerogel.uninstall`. `onMessage(name, cb)` receives a value from an event and a `Uint8Array` from a binary message.

---

## 3. Security & Handshake Authentication

### Injected Handshake Token

To prevent unauthorized local processes or cross-site scripts from connecting to the bridge WebSocket:

1. During page load, the embedded HTTP server generates a cryptographically random token and injects it into `<head>`:
   ```html
   <meta name="aerogel-bridge-token" content="0a3f9e...">
   ```
2. The bundled `aerogel.js` runtime immediately extracts the token from the DOM and removes the `<meta>` element before any user scripts execute.
3. The extracted token is held in a private IIFE closure variable that is never attached to global `window` properties.
4. The first message on the WebSocket is the request `aerogel.hello` with the token; its result is the function manifest. A connection that says anything else first, or has the wrong token, is closed.

### Strict Origin Checking

When a browser initiates the WebSocket upgrade request to `/_aerogel/ws`, the host validates the `Origin` header against the expected application origin (e.g. `http://localhost:5173`). Cross-origin upgrade attempts are rejected.

### Content Security Policy (CSP) & Defense-in-Depth

The HTTP server injects security headers on all responses:
- `Content-Security-Policy`: Restricts scripts, styles, and connections strictly to `'self'` and local WebSocket ports.
- `X-Content-Type-Options: nosniff`
- `X-Frame-Options: SAMEORIGIN`

---

## 4. Function Gatekeeping & Manifest Filtering

Aerogel enforces granular RPC access control via `aerogel.cfg.json`:

```json
"permissions": {
  "functions": [
    "start_scan",
    "get_tree_node"
  ]
}
```

1. **Manifest Filtering**: The host only transmits metadata for allowed functions in the handshake schema manifest.
2. **Server-Side Gatekeeping**: If a client attempts to invoke a function not present in `permissions.functions`, the bridge immediately returns an error without executing native code.

---

## 5. Topic Streaming & Event Channels

Native libraries can push asynchronous events or log streams to the frontend using named topics:

```c
// Native C
__ag_host->send_message(__ag_host->ctx, "pipeline_log", log_data, log_len);
```

On the frontend, components subscribe to topic streams:

```typescript
import { onMessage } from "./services/aerogel";

onMessage("pipeline_log", (payload: Uint8Array) => {
    const text = new TextDecoder().decode(payload);
    console.log("[Pipeline Log]", text);
});
```

---

## 6. Large Blob Streaming

For large multimedia assets or uncompressed frames that should not enter the WebSocket pipeline, Aerogel provides a direct streaming endpoint:

```
GET /_aerogel/blob/{blob_id}
```

The host streams bytes directly from the native memory handle with zero intermediate copies or base64 decoding.
