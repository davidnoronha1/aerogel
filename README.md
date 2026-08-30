<p align="center">
  <img src="assets/aerogel-banner.svg" alt="Aerogel" width="700" />
</p>

<p align="center">
  <b>Ultra-lightweight microapp framework &amp; single-binary packager written in Zig.</b>
</p>

<p align="center">
  <a href="#core-principles">Core Principles</a> •
  <a href="#architecture">Architecture</a> •
  <a href="#spotlight-microapp-diskspace">DiskSpace Demo</a> •
  <a href="#building--usage">Quickstart</a>
</p>

---

**Aerogel** is an ultra-lightweight microapp framework and self-extracting packager written in [Zig](https://ziglang.org/). It lets you build desktop applications using standard web technologies (React, Vite, HTML/CSS/JS) backed by fast native C/Zig code—packaged into a **single standalone executable under 500 KB** with zero Electron bloat.

---

## Core Principles

* **⚡ Ultra-Compact Footprint**: Complete standalone microapps package into **~500 KB total binary size** (including Web UI, native `.so`/`.dll` libraries, embedded config, and compressed runtime).
* **🚀 Zero-Copy Native Bridge**: Binary RPC protocol with memory arena allocators (`aerogel.h`) for instant communication between TypeScript and native C/Zig.
* **🌐 Native Browser Integration**: Connects directly to system browsers via Chrome DevTools Protocol (CDP) with isolated user data profiles.
* **📦 Solid Single-Binary Packaging**: Combines frontend assets, native code, and runtime into a self-extracting executable using solid Gzip Level 9 + UPX compression.
* **🔌 Dynamic Runtime Linking**: Binds to OS-level system libraries (like `libarchive`) via `dlopen`/`LoadLibrary` at runtime—adding zero binary overhead.

---

## Architecture

```
┌──────────────────────────────────────────────────────────┐
│              Single Standalone Binary                    │
│   (e.g., ./diskspace-package • ~500 KB)                  │
├──────────────────────────┬───────────────────────────────┤
│    Aerogel Zig Host      │      Embedded Payload         │
│  - Embedded HTTP Server  │  - Web UI (HTML/CSS/JS)       │
│  - WebSocket Bridge      │  - Native Library (.so / .dll)│
│  - CDP Browser Launcher  │  - Config (aerogel.cfg.json)  │
└────────────┬─────────────┴───────────────┬───────────────┘
             │ WebSocket                   │ dlopen()
             ▼                             ▼
   ┌───────────────────┐         ┌───────────────────┐
   │    Web UI View    │ ◄═════► │  Native C/Zig Lib │
   │ (React / Canvas)  │  Binary │ (Filesystem / JIT │
   │                   │   RPC   │  Archive Engine)  │
   └───────────────────┘         └───────────────────┘
```

1. **Host Execution**: The single binary extracts payload files in memory/file-descriptors and starts an ephemeral local file server on a dynamic port.
2. **Browser Attachment**: Launches an isolated browser window via CDP with app-specific window bounds and user data directory.
3. **Binary RPC Bridge**: The frontend calls native C/Zig functions over typed binary frames (`aerogel_export.h`) with zero JSON serialization overhead.

---

## Spotlight Microapp: DiskSpace

**DiskSpace** is a high-performance disk space visualizer and in-memory archive explorer built on Aerogel.

* **60 FPS Squarified Treemap**: Deep zoom up to 20,000x, interactive area compression (`size^0.7`), and progressive tile rendering.
* **📦 In-Memory Archive Exploration**: Inspects `.tar.zst`, `.tar.gz`, `.zip`, `.rar`, `.7z`, `.iso`, `.tar.bz2`, `.tar.xz`, `.cpio`, and `.deb` archives in RAM **without extracting any files to disk**.
* **💥 On-Demand Aggregate Explosion**: Grouped `"N smaller items"` tiles explode into their full individual contents as you zoom in.
* **📂 Single-File On-Demand Extraction**: Double-clicking any file inside an archive extracts only that single file to a temporary preview path and opens it in your default system application (`xdg-open` / OS viewer).
* **🔍 Instant Search & Navigation**: `⌘F` / `Ctrl+F` quick search, keyboard selection, and interactive breadcrumbs.
* **🎨 Color Schemes**: Easily switch between Monochrome, Pastel, Emerald, Sunset, Midnight, and Category palettes.

---

## Prerequisites

* **[Zig](https://ziglang.org/)**: `0.17.0-dev` (or latest master)
* **[Bun](https://bun.sh/)** or **Node.js / npm**: For building frontend assets
* **[UPX](https://github.com/upx/upx)** *(optional)*: For host runtime compression
* **[libarchive](https://www.libarchive.org/)** *(optional)*: Pre-installed on Linux (`libarchive.so.13`), macOS (`/usr/lib/libarchive.dylib`), and Windows (`archive.dll`) for archive inspection.

---

## Building & Usage

### 1. Build the Aerogel Runtime & Packager
```bash
# Build development runtime and packager
make build

# Build production runtime (stripped ReleaseSmall)
make build-prod
```

### 2. Build & Package DiskSpace
```bash
# Build native library, bundle frontend, and produce standalone binary
make -C diskspace package
```

The standalone binary is created at `diskspace/diskspace-package`:
```bash
./diskspace/diskspace-package
```

### 3. Run in Development Mode
To run an app in development mode with live frontend reloading:
```bash
./zig-out/bin/aerogel --config diskspace/aerogel.cfg.json
```

---

## Creating an Aerogel Microapp

### 1. Configuration (`aerogel.cfg.json`)
```json
{
  "id": "my-app",
  "name": "My App",
  "root": "dist",
  "nativeLibrary": "native/libnative.so",
  "window": {
    "width": 1100,
    "height": 750,
    "title": "My App"
  }
}
```

### 2. Schema Definition (`schema.h`)
```c
#include "aerogel.h"

AEROGEL_MESSAGE(my_request,
    F(aerogel_str, query)
)

AEROGEL_MESSAGE(my_response,
    F(bool, ok),
    F(aerogel_str, message)
)
```

### 3. Native Export (`native/src/main.c`)
```c
#include "aerogel.h"
#include "schema.h"
#include "aerogel_export.h"

void do_something(aerogel_arena *a, const my_request *in, my_response *out) {
    out->ok = true;
    out->message = ag_str(a, "Hello from native C!");
}

AEROGEL_BEGIN_EXPORT
AEROGEL_EXPORT(do_something, my_request, my_response)
AEROGEL_END_EXPORT
```

### 4. Frontend Call (`src/App.tsx`)
```typescript
import { callFn } from "./services/aerogel";

const res = await callFn("do_something", { query: "test" });
console.log(res.message); // "Hello from native C!"
```

---

## Project Structure

```text
aerogel/
├── src-zig/              # Aerogel host runtime & packager written in Zig
│   ├── main.zig          # Runtime entry point & CLI
│   ├── packager.zig      # Solid archive packager & compressor
│   ├── bridge/           # Native binary RPC server & WebSocket dispatcher
│   ├── browser/          # CDP browser launcher & lifecycle management
│   ├── server/           # Embedded streaming HTTP file server
│   └── net/              # Networking & WebSocket implementation
├── runtime/              # Zero-copy C ABI headers & JS shims
│   ├── aerogel.h         # Memory arena allocator & wire serialization macros
│   ├── aerogel_export.h  # RPC export dispatcher glue
│   └── aerogel.js        # Client-side TypeScript/JS bridge library
├── diskspace/            # DiskSpace microapp
│   ├── native/           # C disk scanner & in-memory archive engine
│   └── src/              # React + Vite canvas treemap UI
└── demo/                 # Minimal example Aerogel microapp
```

---

## License

MIT License. Developed with ❤️ using Zig, C, and Web Technologies.
