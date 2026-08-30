# DiskSpace (Aerogel Microapp)

**DiskSpace** is an ultra-fast, interactive disk space visualizer and in-memory archive explorer built on the **Aerogel** framework.

---

## Key Features

- **⚡ Blazing Fast Native Scanner**: Multi-threaded, budget-aware filesystem indexing written in C.
- **🎨 60 FPS Squarified Canvas Treemap**: Smooth deep zoom up to 20,000x, dynamic area compression (`size^0.7`), and progressive rendering.
- **📦 In-Memory Archive Exploration**: Inspect `.tar.zst`, `.tar.gz`, `.zip`, `.rar`, `.7z`, `.iso`, `.tar.bz2`, `.tar.xz`, `.cpio`, and `.deb` archives with **zero disk writes or extractions**.
- **💥 "N Smaller Items" On-Demand Explosion**: Grouped aggregate tiles expand into their complete individual items as you zoom in.
- **📂 Single-File Extraction on Double-Click**: Double-clicking any file inside an archive extracts only that file to a temporary preview path and opens it in your default system application.
- **🔍 Quick Search & Shortcuts**: `⌘F` / `Ctrl+F` instant search, keyboard selection, and breadcrumb drill-down.
- **🎨 Color Themes**: Monochrome, Pastel, Emerald, Sunset, Midnight, and Category color schemes.

---

## Build & Run

### Package as Standalone Binary (~500 KB)
```bash
make package
./diskspace-package
```

### Development Mode (with Live Reload)
```bash
# Terminal 1: run Vite dev server
bun run dev

# Terminal 2: run Aerogel host
../zig-out/bin/aerogel --config aerogel.cfg.json
```
