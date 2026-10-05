# DiskSpace

DiskSpace is a high-performance disk usage visualizer and in-memory archive inspector built on the Aerogel microapp framework. It combines a multi-threaded native C scanner with a 60 FPS HTML5 Canvas squarified treemap.

---

## Core Capabilities

- **Native Multi-Threaded Scanner**: High-throughput filesystem indexing written in C with budget-aware directory traversal and fast metadata caching.
- **Squarified Canvas Treemap**: Smooth deep zoom up to 20,000x, interactive area compression (`size^0.7`), and progressive tile rendering at 60 FPS.
- **In-Memory Archive Inspection**: Inspects `.tar.zst`, `.tar.gz`, `.zip`, `.rar`, `.7z`, `.iso`, `.tar.bz2`, `.tar.xz`, `.cpio`, and `.deb` archives directly in RAM with zero disk writes or full extraction passes.
- **On-Demand Aggregate Explosion**: Grouped "N smaller items" summary tiles dynamically explode into individual items as the user zooms into specific subdirectories.
- **Single-File Preview Extraction**: Double-clicking any file nested inside a compressed archive extracts only that individual file to a temporary preview path and opens it in the system default application (`xdg-open` / OS viewer).
- **Search and Navigation**: Instant `⌘F` / `Ctrl+F` query filtering, keyboard traversal, and breadcrumb drill-down.
- **Theme Engine**: Built-in Monochrome, Pastel, Emerald, Sunset, Midnight, and Category color palettes.

---

## Architecture

```mermaid
flowchart TD
    subgraph Frontend ["Web UI (React + Canvas)"]
        UI["Treemap Canvas View"]
        Hook["useScan / Services"]
        BridgeClient["window.aerogel / JS Bridge"]
    end

    subgraph Host ["Aerogel Runtime (Zig)"]
        WS["WebSocket Dataplane (:5174)"]
        BridgeServer["Bridge Server"]
    end

    subgraph Native ["Native C Library (libnative.so)"]
        Scanner["Multi-Threaded Scanner"]
        ArchiveEngine["libarchive In-Memory Parser"]
        Arena["Flat Arena Allocator"]
    end

    UI --> Hook
    Hook --> BridgeClient
    BridgeClient <-->|"Binary RPC"| WS
    WS <--> BridgeServer
    BridgeServer <-->|"C ABI / dlopen"| Native
    Scanner --> Arena
    ArchiveEngine --> Arena
```

---

## Building and Packaging

### Standalone Production Binary (~500 KB)

To build the native library, bundle the frontend, and emit the self-extracting single binary:

```bash
make package
./diskspace-package
```

### Development Mode

For local development with live frontend hot reloading:

```bash
# Terminal 1: Run Vite dev server
bun run dev

# Terminal 2: Run Aerogel host
../zig-out/bin/aerogel --config aerogel.cfg.json
```

---

## Security and Permissions

DiskSpace is configured with least-privilege security controls in `aerogel.cfg.json`:

- **Exported Function Whitelist**: Only exposes `start_scan`, `get_tree_node`, `get_node_path`, `pick_folder`, `reveal_in_file_manager`, `move_to_trash`, and `open_with_default_app`.
- **Origin Enforcement**: Validates that WebSocket connections originate strictly from `http://localhost:5174`.
- **Subprocess Policy**: Configured with `allowSubprocess: true` to allow dispatching system file viewers and desktop file managers.
