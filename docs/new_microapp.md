# Creating a New Aerogel Microapp

This guide walks through creating a high-performance Aerogel desktop microapp from scratch, including configuration, schema definitions, native library compilation across different build systems (Zig, CMake, Meson), and frontend integration.

---

## 1. Project Directory Structure

```text
my-microapp/
├── aerogel.cfg.json          # Microapp configuration & permissions
├── native/                   # Native C/Zig implementation
│   ├── src/
│   │   ├── schema.h          # Data structures & wire schema
│   │   └── api.c             # Exported C functions
│   ├── build.zig             # Zig build definition (or CMakeLists.txt / meson.build)
│   └── libnative.so          # Compiled shared library
├── src/                      # Frontend web application (React, Vite, HTML/JS)
│   ├── App.tsx
│   └── main.tsx
├── index.html
├── package.json
└── vite.config.ts
```

---

## 2. Obtaining Aerogel Headers

Native Aerogel microapps require two core header files located in the `runtime/` directory:
- **`aerogel.h`**: The flat memory arena allocator, wire types, and `FIELDS` macro expansions.
- **`aerogel_export.h`**: The export table dispatcher and host ABI glue.

When compiling your native library, add the `runtime/` path to your compiler include directories:
- **GCC / Clang**: `-I../../runtime`
- **Zig**: `mod.addIncludePath(b.path("../../runtime"))`
- **CMake**: `include_directories(${AEROGEL_ROOT}/runtime)`
- **Meson**: `include_directories('../../runtime')`

---

## 3. Step 1: Configuration (`aerogel.cfg.json`)

Create `aerogel.cfg.json` in the root of your microapp:

```json
{
  "appId": "my-app-unique-id",
  "appName": "My Microapp",
  "port": 5175,
  "fileServer": false,
  "appDirectory": ".",
  "autoRun": "bun run dev",
  "loadLibrary": [
    "./native/libnative.so"
  ],
  "permissions": {
    "functions": [
      "calculate_stats",
      "process_data"
    ],
    "strictOrigin": true,
    "csp": "default-src 'self'; script-src 'self' 'unsafe-inline'; style-src 'self' 'unsafe-inline'; connect-src 'self' ws://localhost:* ws://127.0.0.1:* http://localhost:* http://127.0.0.1:*;",
    "sandbox": {
      "enabled": true,
      "allowSubprocess": false,
      "filesystem": {
        "allowRead": ["."],
        "allowWrite": ["/tmp"]
      },
      "network": {
        "allowConnect": false,
        "allowBind": false
      }
    }
  },
  "variants": {
    "package": {
      "fileServer": true,
      "appDirectory": "./dist",
      "autoRun": ""
    },
    "firefox": {
      "browser": "firefox"
    },
    "macos": {
      "loadLibrary": ["./native/libnative.dylib"]
    },
    "windows": {
      "loadLibrary": ["./native/native.dll"]
    }
  }
}
```

---

## 4. Step 2: Schema Definition (`native/src/schema.h`)

Define input and output message structures:

```c
#ifndef SCHEMA_H
#define SCHEMA_H

#include "aerogel.h"

// Define a request struct
#define FIELDS_calc_request(F, M, A, AS) \
    F(u32, count) \
    F(f64, multiplier)

// Define an item struct
#define FIELDS_data_item(F, M, A, AS) \
    F(u32, id) \
    F(str, label) \
    F(f64, value)

// Define a response struct
#define FIELDS_calc_response(F, M, A, AS) \
    F(bool, ok) \
    F(str,  message) \
    A(data_item, items)

AEROGEL_MESSAGE(calc_request, FIELDS_calc_request)
AEROGEL_MESSAGE(data_item, FIELDS_data_item)
AEROGEL_MESSAGE(calc_response, FIELDS_calc_response)

#endif
```

---

## 5. Step 3: Native Library Implementation (`native/src/api.c`)

Implement exported functions using the monotonic arena:

```c
#include "aerogel.h"
#include "schema.h"
#include "exported.h"

void calculate_stats(aerogel_arena *a, const calc_request *in, calc_response *out) {
    out->ok = true;
    out->message = ag_str(a, "Calculation completed successfully");

    uint32_t count = in->count > 0 ? in->count : 1;
    data_item *items = ag_array_alloc(a, data_item, &out->items, count);

    for (uint32_t i = 0; i < count; i++) {
        items[i].id = i + 1;
        items[i].label = ag_str(a, "Sample Metric");
        items[i].value = (double)(i + 1) * in->multiplier;
    }
}

AEROGEL_BEGIN_EXPORT
AEROGEL_EXPORT(calculate_stats, calc_request, calc_response)
AEROGEL_END_EXPORT
```

---

## 6. Step 4: Compiling the Native Library

### Option A: Building with Zig (`native/build.zig`)

```zig
const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const mod = b.createModule(.{
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    mod.addIncludePath(b.path("src"));
    mod.addIncludePath(b.path("../../runtime"));
    mod.addCSourceFiles(.{
        .root = b.path("src"),
        .files = &.{"api.c"},
        .flags = &.{"-Wall", "-Wextra"},
    });

    const lib = b.addLibrary(.{
        .name = "native",
        .root_module = mod,
        .linkage = .dynamic,
    });

    const dest = if (target.result.os.tag == .windows)
        "native.dll"
    else if (target.result.os.tag == .macos)
        "libnative.dylib"
    else
        "libnative.so";

    const copy_bin = b.addUpdateSourceFiles();
    copy_bin.addCopyFileToSource(lib.getEmittedBin(), dest);
    copy_bin.step.dependOn(&lib.step);

    b.default_step.dependOn(&copy_bin.step);
}
```

Run:
```bash
cd native && zig build
```

### Option B: Building with CMake (`native/CMakeLists.txt`)

```cmake
cmake_minimum_required(VERSION 3.20)
project(microapp_native C)

set(CMAKE_C_STANDARD 11)
set(CMAKE_POSITION_INDEPENDENT_CODE ON)

include_directories(
    ${CMAKE_CURRENT_SOURCE_DIR}/src
    ${CMAKE_CURRENT_SOURCE_DIR}/../../runtime
)

add_library(native SHARED src/api.c)

set_target_properties(native PROPERTIES
    PREFIX "lib"
    OUTPUT_NAME "native"
    LIBRARY_OUTPUT_DIRECTORY "${CMAKE_CURRENT_SOURCE_DIR}"
)
```

Run:
```bash
cd native
cmake -B build -DCMAKE_BUILD_TYPE=Release
cmake --build build
```

### Option C: Building with Meson (`native/meson.build`)

```meson
project('microapp-native', 'c',
  version: '0.1.0',
  default_options: ['c_std=c11', 'warning_level=2', 'b_ndebug=if-release'])

inc = include_directories('src', '../../runtime')

shared_library('native',
  sources: ['src/api.c'],
  include_directories: inc,
  name_prefix: 'lib',
  install: false)
```

Run:
```bash
cd native
meson setup build --buildtype=release
meson compile -C build
cp build/libnative.so .
```

---

## 7. Step 5: Frontend Development

In your web application (e.g. React/Vite in `src/App.tsx`), call native functions using the injected `window.aerogel` client:

```typescript
import React, { useState } from "react";

export function App() {
  const [result, setResult] = useState<string>("Ready");

  async function handleCompute() {
    try {
      // Direct binary RPC call over WebSocket bridge
      const res = await (window as any).aerogel.call("calculate_stats", {
        count: 5,
        multiplier: 2.5,
      });

      console.log("Calculated items:", res.items);
      setResult(`${res.message} (${res.items.length} items)`);
    } catch (err) {
      console.error("RPC Error:", err);
      setResult(`Error: ${err}`);
    }
  }

  return (
    <div style={{ padding: 24, fontFamily: "sans-serif" }}>
      <h1>My Aerogel Microapp</h1>
      <button onClick={handleCompute}>Run Calculation</button>
      <p>Status: {result}</p>
    </div>
  );
}
```

---

## 8. Step 6: Testing & Packaging

### Run in Development Mode

```bash
# Terminal 1: Run Vite dev server
bun run dev

# Terminal 2: Run Aerogel host
./zig-out/bin/aerogel --config aerogel.cfg.json
```

### Package into a Standalone Single Binary

```bash
# 1. Build production frontend bundle
bun run build

# 2. Package into a single standalone binary (~500 KB)
./zig-out/bin/aerogel-packager \
  --config aerogel.cfg.json \
  --variant package \
  --buildPackage my-app-package \
  --aerogelBinary ./zig-out/bin/aerogel-prod

# 3. Run the standalone binary
./my-app-package
```
