# Aerogel Bridge & Dataplane Architecture

The Aerogel bridge provides a high-throughput binary communication channel between web frontend views and native C/Zig libraries.

---

## 1. Architectural Overview

Aerogel separates the application runtime into two independent planes:
1. **Control Plane (CDP / BiDi)**: Manages window geometry, user data profiles, and browser lifecycle.
2. **Dataplane (Binary WebSocket)**: Handles high-throughput, low-latency RPC invocations, event streaming, and large binary blobs.

```mermaid
flowchart TD
    subgraph Client ["Browser Process (Frontend)"]
        UI[Web UI Application]
        JSBridge["aerogel.js (Private Closure)"]
        DOMHead["<head> Meta Tag (Token)"]
    end

    subgraph Host ["Aerogel Host (Zig)"]
        HTTPServer[Embedded HTTP Server]
        WSServer[WebSocket Server :PORT/_aerogel/ws]
        OriginValidator[Strict Origin & Token Validator]
        BridgeEngine[Bridge Dispatcher]
        Sandbox[Linux Landlock LSM Sandbox]
    end

    subgraph Native ["Native Shared Library (.so / .dll)"]
        CFunctions[Exported C ABI Handlers]
        TopicQueue[Event Topic Emitter]
    end

    UI --> JSBridge
    HTTPServer -->|Injects Token| DOMHead
    DOMHead -->|Token Extracted & Deleted| JSBridge

    JSBridge <-->|ws://localhost:PORT/_aerogel/ws| OriginValidator
    OriginValidator --> WSServer
    WSServer <--> BridgeEngine
    BridgeEngine -->|Enforces Permissions| Sandbox
    Sandbox --> CFunctions
    TopicQueue -->|send_message| WSServer
    WSServer --> JSBridge
```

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
  - *Host to Client*: Status code (`0 = Success`, `1 = Error`, `2 = Access Denied`).
- **Flags (`uint16_le`)**: Bitmask flags for streaming, compression, or error indicators.
- **Payload Buffer**: The contiguous flat memory arena buffer.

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
4. The client transmits the token upon WebSocket upgrade. Handshakes without matching tokens are immediately terminated with HTTP `403 Forbidden`.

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
2. **Server-Side Gatekeeping**: If a client attempts to invoke a function not present in `permissions.functions`, the bridge immediately returns an access denial error (`Status = 2`) without executing native code.

---

## 5. Topic Streaming & Event Channels

Native libraries can push asynchronous events or log streams to the frontend using named topics:

```c
// Native C
__ag_host->send_message("pipeline_log", log_data, log_len);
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
