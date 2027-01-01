<p align="center">
  <img src="assets/aerogel-banner.svg" alt="Aerogel" width="700" />
</p>

<p align="center">
  <b>Ultra-lightweight microapp framework and single-binary packager written in Zig.</b>
</p>

<p align="center">
  <a href="#core-principles">Core Principles</a> •
  <a href="#architecture">Architecture</a> •
  <a href="#documentation">Documentation</a> •
  <a href="#c-api-and-memory-arena-design">C API &amp; Arena</a> •
  <a href="#example-microapps">Microapps</a> •
  <a href="#building-and-usage">Quickstart</a>
</p>

---

**Aerogel** is an ultra-lightweight microapp framework and self-extracting packager written in [Zig](https://ziglang.org/). It enables building desktop applications using modern web technologies (Preact, Vite, HTML/CSS/JS) backed by native C and Zig libraries, compiled and packaged into a **single standalone executable under 500 KB** without Electron.

---

## Core Principles

- **Compact Binary Footprint**: Complete standalone microapps package into approximately 500 KB total binary size, including the compressed Web UI bundle, native dynamic libraries, configuration, and host runtime.
- **Zero-Codegen Binary Protocol**: Flat memory arena buffers and offset-based references (`aerogel.h`) eliminate serialization boilerplate and codegen build steps between TypeScript and native C/Zig.
- **Native Browser Engine Integration**: Attaches directly to installed system browsers via Chrome DevTools Protocol (CDP) with isolated user data profiles and custom window frames.
- **Solid Single-Binary Packaging**: Combines frontend distribution assets, native binaries, and the host executable into a single self-extracting archive using solid Gzip Level 9 and optional UPX compression.
- **Granular Security and Sandboxing**: Linux Landlock LSM sandbox restricts filesystem, network, and subprocess access per thread, combined with strict origin validation and Content-Security-Policy (CSP) headers.
- **Dynamic Runtime Linking**: Resolves system libraries (such as `libarchive` or `libgstreamer-1.0`) at runtime via `dlopen`/`LoadLibrary` without static bloat.

---

## Architecture

Aerogel runs every app on one non-blocking `poll()` event loop. The loop serves the web assets over HTTP, carries the binary WebSocket bridge, and talks to the browser over its CDP pipe, with no thread per connection. Native calls go to a worker thread per app that is sandboxed with Landlock before it runs any native code. A standalone app runs the same loop as the shared daemon, with one app in it. [daemon.md](docs/daemon.md) has the full thread budget.

### 1. Thread Model & Dataplane Architecture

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
        subgraph LoopThread ["Event Loop Thread (one poll() loop)"]
            CLI["CLI & Config Loader"]
            CDP["CDP Pipe / Browser Supervisor"]
            BridgeHttpServer["Streaming HTTP Server"]
            ShimInjector["HTML Token & Shim Injector"]
            BlobServer["Raw Binary Blob Endpoint"]
            WSServer["WebSocket Bridge (:PORT/_aerogel/ws)"]
            OriginValidator["Strict Origin & Token Validator"]
            Gatekeeper["Function Permission Gatekeeper"]
            TopicQueue["Outbox & Topic Messages"]
        end

        subgraph WorkerThread ["Sandboxed Worker Thread, one per app (Landlock LSM)"]
            SandboxEnv["Landlock LSM + PR_SET_NO_NEW_PRIVS"]
            BridgeDispatcher["Call Queue & Dispatcher"]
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
    Gatekeeper <-->|"Call Queue"| BridgeDispatcher

    BridgeDispatcher --> SandboxEnv
    SandboxEnv --> CExport
    CExport --> ArenaAlloc
    CExport -.->|"Spawns (Inherits Sandbox)"| AsyncThread
    AsyncThread -->|"send_message 'topic' (wakes the loop)"| TopicQueue
    TopicQueue --> WSServer
    WSServer --> JSBridge
```

### 2. Binary Framing & Frame Lifecycle

Aerogel avoids JSON-RPC overhead over the WebSocket connection by using an 8-byte fixed binary header followed by contiguous payload buffers:

```
┌─────────────────┬──────────────────┬─────────────────┬──────────────────────────────────────┐
│  Token (4 bytes)│ Function ID /    │  Flags (2 bytes)│           Payload Buffer             │
│   uint32_le     │ Status (2 bytes) │    uint16_le    │       (Flat Message Arena)           │
└─────────────────┴──────────────────┴─────────────────┴──────────────────────────────────────┘
```

```mermaid
sequenceDiagram
    autonumber
    participant UI as Browser JS Runtime
    participant Host as Aerogel Host (Zig)
    participant Nat as Native C/Zig Library

    Note over UI,Host: WebSocket Upgrade Handshake
    UI->>Host: Connect ws://localhost:PORT/_aerogel/ws (Origin verified)
    UI->>Host: Send secret handshake token
    Host->>UI: Emit JSON Function & Message Schema Manifest
    UI->>UI: JIT-compile accessors directly over ArrayBuffer

    Note over UI,Nat: Function Invocation
    UI->>Host: Binary Frame (Token=1, FnID=4, Flags=0, Payload=ArenaBuffer)
    Host->>Host: Check permissions.isFunctionAllowed()
    Host->>Nat: scan_start(input_bytes, &out_ptr, &out_len)
    Nat->>Nat: Execute in flat arena (bump allocations)
    Nat-->>Host: Return out_ptr and out_len
    Host->>UI: Binary Frame (Token=1, Status=0 [OK], Flags=0, Payload=out_bytes)
    Host->>Nat: __aerogel_free_ptr(out_ptr) [Single Free]
    UI->>UI: Read output properties with zero decode pass
```

---

## C API & Memory Arena Design

### Why Does the C API Look the Way It Does?

Traditional foreign function interfaces (FFI) and RPC libraries suffer from several critical performance and safety drawbacks:
1. **Per-Field Allocation Overhead**: Dynamically allocating individual strings or sub-objects with `malloc`/`free` leads to heap fragmentation and high allocator contention.
2. **Complex Ownership & Memory Leaks**: When an error occurs midway through nested struct allocation across language boundaries, unwinding and freeing partially constructed structures is error-prone.
3. **Pointer Representation Mismatches**: Pointer widths vary (32-bit vs 64-bit), and JavaScript cannot directly read or write host raw pointers.
4. **Intermediate Serialization Costs**: Protobuf or JSON libraries require serializing into wire format on one side and deserializing into objects on the other, creating duplicate memory allocations and CPU overhead.

### Aerogel Flat-Arena Model

Aerogel solves these challenges by storing entire messages inside a **single contiguous memory buffer**:
- **Offset-Based References**: Strings (`aerogel_str`), byte slices (`aerogel_bytes`), and arrays (`aerogel_array`) are represented as `{ uint32_t off; uint32_t len; }` offsets relative to the start of the message buffer—never raw memory pointers.
- **One Field List per Message**: `AEROGEL_MESSAGE(name, fields...)` in `schema.h` defines both the standard C `struct` layout and automatically extracts byte offsets using the C compiler's `offsetof()`. The C compiler remains the sole authority on layout and struct padding.
- **Zero-Decode Frontend Access**: When the browser receives the message buffer, JavaScript views are instantiated directly over `ArrayBuffer` and `DataView`. Reading a string or array computes `buffer.slice(off, off + len)` on access with zero upfront deserialization.
- **Single-Reset Cleanup**: When the function finishes, the entire response buffer is reclaimed in a single free (`__aerogel_free_ptr`), guaranteeing zero memory leaks.

### Schema Definition (`schema.h`)

```c
AEROGEL_MESSAGE(node_request,
    F(u32, node_id))

AEROGEL_MESSAGE(node_child,
    F(u32,  node_id)
    F(str,  name)
    F(u64,  size)
    F(bool, is_dir))

AEROGEL_MESSAGE(node_response,
    F(bool, ok)
    F(str,  error)
    A(node_child, children))

```

### Native Implementation (`native/src/api.c`)

```c
#include "aerogel.h"
#include "exported.h"

void get_tree_node(aerogel_arena *a, const node_request *in, node_response *out) {
    out->ok = true;
    out->error = ag_str(a, "");

    // Allocate an array of children in the flat arena
    node_child *items = ag_array_alloc(a, node_child, &out->children, 2);
    items[0].node_id = 101;
    items[0].name = ag_str(a, "src");
    items[0].size = 4096;
    items[0].is_dir = true;

    items[1].node_id = 102;
    items[1].name = ag_str(a, "README.md");
    items[1].size = 1200;
    items[1].is_dir = false;
}

AEROGEL_BEGIN_EXPORT
AEROGEL_EXPORT(get_tree_node, node_request, node_response)
AEROGEL_END_EXPORT
```

### Client TypeScript Usage

```typescript
import { bridge } from "./aerogel-types"; // generated by `aerogel-tool types`

// Typed call resolving to zero-copy ArrayBuffer property accessors
const node = await bridge.getTreeNode({ nodeId: 101 });
console.log(node.ok);                 // true
console.log(node.children[0].name);   // "src"
```

---

## Documentation

Comprehensive guides and specifications:

- **[Developer Guide](docs/dev.md)**: The whole API in one place, from config and capabilities to the page API, files, desktop windows, the daemon and the channel hub, with examples from minidesktop.
- **[Shared Daemon Mode](docs/daemon.md)**: Run many microapp windows inside one warm host + shared Chromium instance with per-app origins, lazy native loading, Landlock worker threads, and `aerogel.client.launch`.
- **[Front-End-Only Web Apps (`aerogel app`)](docs/web_app.md)**: Serve a plain web folder in a window or install it and open a file in it, with no bridge, shim or secret.
- **[Creating a New Microapp](docs/new_microapp.md)**: End-to-end tutorial covering project setup, `aerogel.cfg.json`, schema definition, native compilation (Zig, CMake, Meson), and frontend integration.
- **[Using Aerogel as a Zig Library](docs/library.md)**: Consume `aerogel` as a Zig package dependency, attach middleware to `BridgeHttpServer`, and package/install custom host executables.
- **[C Interface & Arena Memory Model](docs/c_interface.md)**: In-depth technical specification of the flat arena allocator, the `AEROGEL_MESSAGE` macros, wire types, and export dispatchers.
- **[Bridge & Dataplane Architecture](docs/bridge.md)**: Specification of the binary WebSocket dataplane, 8-byte framing format, token authentication, and security sandbox policies.
- **[File Grants (`/_aerogel/file/<token>`)](docs/files.md)**: Capability tokens for streaming large local files in both directions, with byte ranges, atomic saves and strong ETags.
- **[Built-in Filesystem Functions (`builtinFs`)](docs/builtin_fs.md)**: Read and save files from an app without writing a native library. Off by default.
- **[Desktop Windows on Wayland](docs/desktop.md)**: Widgets, fixed-size dialogs and popouts with `app.runDesktopWindow`.
- **[md-layer-proxy](wlproxy/README.md)** and its **[design notes](docs/layer-proxy-design.md)**: Showing Chromium windows as Wayland layer-shell panels (Linux only).
- **[Progressive Web Apps & Window Controls Overlay](PWA.md)**: PWA installation, custom title bars, and OS shortcuts.
- **[Platform Layer](docs/platform.md)**: Where OS-specific code lives, and how to keep other targets compiling.
- **[Manifest](MANIFEST.md)**: Every Linux kernel interface, library, tool and path aerogel depends on.

---

## Example Microapps

| Project | Description | Documentation |
|---|---|---|
| **DiskSpace** | High-performance disk usage visualizer with 60 FPS Canvas treemap and in-memory archive inspection. | [diskspace/README.md](diskspace/README.md) |
| **GSNode** | Node-based GStreamer pipeline designer, registry inspector, and real-time log streamer. | [gsnode/README.md](gsnode/README.md) |
| **Bridge Demo** | Minimal pure-Zig microapp demonstrating flat-arena message packing, `TypedBridgeClient`, and `aerogel-tool` codegen. | [bridge_demo/](demos/bridge_demo/) |
| **Install Demo** | Example illustrating progressive web app (PWA) installation and desktop shortcut integration. | [install_demo/](demos/install_demo/) |

---

## Prerequisites

- **[Zig](https://ziglang.org/)**: `0.17` (at least `0.17.0-dev.1893`, from `build.zig.zon`)
- **[Bun](https://bun.sh/)**: For frontend asset bundling (the Makefiles call `bun`)
- **[UPX](https://github.com/upx/upx)** *(optional)*: For binary compression

---

## Building and Usage

### 1. Build the Aerogel Runtime & Tool

```bash
# Build development runtime and aerogel-tool
make build

# Build production runtime (stripped ReleaseSmall)
make build-prod

# Show compile errors as you save; does not update zig-out
make watch

# Generate typed bindings for the pure-Zig bridge demo
make -C demos/bridge_demo generate-types  # or: aerogel-tool types --library demos/bridge_demo/native/libnative.so --output demos/bridge_demo/js/aerogel-types.ts
```

### 2. Package a Microapp into a Standalone Binary

```bash
# Build the production host, then package DiskSpace into a single executable
make package-diskspace
./diskspace/diskspace-package

# Or package the bridge demo as ./demo-app
make package
```

### 3. Run in Development Mode

Clone with `--recurse-submodules`, or run `git submodule update --init`: `diskspace/` and `gsnode/` are submodules.

```bash
# Build the demos' native libraries first (or use make run-diskspace, which does both)
make build-native

# Run Aerogel with live frontend reload (standalone mode; the config starts `bun run dev`)
./zig-out/bin/aerogel --config diskspace/aerogel.cfg.json

# Or launch via the shared daemon (autostarts on demand, exits when idle)
./zig-out/bin/aerogel launch --config demos/bridge_demo/aerogel.cfg.json -- file.txt

# Start the shared daemon yourself, with the channel hub also listening on port 47311
./zig-out/bin/aerogel daemon --hub
```

---

## Project Structure

```text
aerogel/
├── src-zig/              # Aerogel host runtime & tool written in Zig
│   ├── main.zig          # CLI entry point: standalone, `daemon`, `launch`, `app` (delegates runtime to app.zig)
│   ├── lib.zig           # Public library API (`@import("aerogel")`)
│   ├── app.zig           # App lifecycle, package detection, middleware hooks, installer wiring
│   ├── app_core.zig      # What an app needs behind its pages, in standalone mode and in the daemon
│   ├── config.zig        # Configuration parser, variant merger, and permissions validator
│   ├── capability.zig    # Native features a program compiles in and hands to `App.init`
│   ├── desktop.zig       # Localhost app windows through the daemon (widgets, dialogs; docs/desktop.md)
│   ├── web_app.zig       # `aerogel app`: front-end-only web apps
│   ├── pwa_install.zig   # `aerogel install-pwa`: installing a front-end-only web app
│   ├── tool.zig          # `aerogel-tool`: package / inspect / unpack / types
│   ├── packager/         # Build, inspect and unpack self-extracting packages; TypeScript codegen
│   ├── daemon/           # Shared daemon: control socket, launch, windows, idle exit, channel hub, file search
│   ├── bridge/           # Binary WebSocket bridge, function gatekeeper, channels, and blob server
│   ├── browser/          # Browser launch flags, JS API shim, wrapper and singleton handling
│   ├── protocol/         # CDP, PWA, layer-proxy and the shared JSON message format
│   ├── files/            # File grants, built-in filesystem functions, previews
│   ├── server/           # Embedded streaming HTTP server, the poll() event loop and its tasks
│   ├── net/              # Loopback sockets and WebSocket framing
│   ├── security/         # Sandbox config (Landlock backend lives in platform/)
│   ├── util/             # Logging, MIME, compression, caching, paths, SQLite
│   └── platform/         # The only OS-specific code: fs, ipc, event, process, dynlib, sandbox… (docs/platform.md)
├── wlproxy/              # md-layer-proxy: Chromium windows as Wayland panels (Linux only)
├── runtime/              # Zero-copy ABI headers and client-side bridge runtime
│   ├── aerogel.h         # Flat memory arena allocator (C) and struct wire descriptors
│   ├── aerogel.zig       # Pure-Zig SDK: arena, reflection, comptime exportLibrary
│   ├── aerogel_export.h  # RPC export dispatcher macros (C)
│   └── aerogel.js        # JavaScript runtime with JIT accessor compiler and frame decoder
├── ui/                   # @aerogel/ui: Preact components and design tokens for microapp frontends
├── docs/                 # Guides and specifications (see Documentation above)
├── tests/                # Zig and shell tests (`zig build test`)
├── diskspace/            # Submodule: DiskSpace microapp (Preact Canvas + C libarchive engine)
├── gsnode/               # Submodule: GSNode microapp (ReactFlow + C GStreamer engine)
└── demos/
    ├── bridge_demo/      # Minimal pure-Zig microapp (TypedBridgeClient demo)
    └── install_demo/     # Installer and PWA desktop shortcut demo
```

---

## License

MIT License. Developed using Zig, C, and Web Technologies.
