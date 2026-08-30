# Aerogel C Interface & Flat Memory Arena

Aerogel provides a zero-copy, zero-codegen C Application Binary Interface (ABI) for microapps. This document details the memory model, schema declaration system, export macros, and native compilation toolchains.

---

## 1. Why Flat Memory Arenas?

Traditional foreign function interfaces (FFI) and RPC frameworks (e.g. JSON-RPC, protobuf, flatbuffers) introduce several fundamental performance bottlenecks:

1. **Per-Object Allocation Overhead**: Dynamically allocating every string, array element, or sub-struct via `malloc()` and `free()` causes heap fragmentation and CPU lock contention.
2. **Pointer Representation Mismatches**: Pointer widths differ between 32-bit and 64-bit architectures, and raw memory addresses cannot be shared across address spaces or directly read by JavaScript engines.
3. **Double Serialization Cost**: Wire protocols require serializing C structs into intermediate byte streams on the host and reconstructing objects inside the JavaScript heap, copying data multiple times.
4. **Complex Error Cleanup & Leaks**: When an operation fails halfway through assembling a nested struct tree, traversing and freeing partial allocations across language boundaries is error-prone.

### The Aerogel Model

Aerogel represents an entire message as a **single contiguous memory buffer**:
- **Offset-Based Addressing**: Pointers are replaced with `u32` byte offsets from the start of the message buffer.
- **Monotonic Bump Allocation**: Native functions allocate strings, arrays, and child structs sequentially into an `aerogel_arena`.
- **Zero-Decode Client Access**: The browser reads fields directly from the `ArrayBuffer` using JIT-compiled `DataView` accessors without any decoding pass.
- **O(1) Single Free**: When a function completes, the host deallocates the entire contiguous buffer in a single free operation (`__aerogel_free_ptr`), guaranteeing zero memory leaks.

```
Message Buffer Layout (Contiguous Memory):
┌───────────────────────────────────────────────┬───────────────────────────────────────────────┐
│ Root Struct (Fixed Size)                      │ Tail Allocations                              │
│                                               │                                               │
│ [field_a: u32] [field_b: str {off:24, len:5}] │ [nested_structs] ["hello" (UTF-8)] [arrays]   │
│ 0x00                                          │ 0x18                                          │
└───────────────────────────────────────────────┴───────────────────────────────────────────────┘
```

---

## 2. Schema Declaration System (`schema.h`)

Schemas in Aerogel are declared once using the `FIELDS` macro pattern. The header `runtime/aerogel.h` uses double expansion:
1. First expansion defines the native C `struct`.
2. Second expansion computes field metadata, types, and byte offsets using compiler `offsetof()`.

The C compiler is the sole authority on layout and alignment. JavaScript never guesses C struct padding.

### Scalar and Compound Types

| Macro Callback | Schema Definition | Wire Representation | Description |
|---|---|---|---|
| `F(type, name)` | Scalar field | Primitive value (`u32`, `i64`, `f64`, `bool`, `str`, `bytes`) | Fixed-size scalar in the root struct |
| `M(MsgType, name)` | Nested message | `uint32_t off` (byte offset) | Offset to a nested struct in the buffer |
| `A(MsgType, name)` | Message array | `aerogel_array { off, count }` | Array of child struct instances |
| `AS(type, name)` | Scalar array | `aerogel_array { off, count }` | Contiguous array of primitive values |

### Example `schema.h`

```c
#ifndef SCHEMA_H
#define SCHEMA_H

#include "aerogel.h"

#define FIELDS_file_item(F, M, A, AS) \
    F(u32,  id) \
    F(str,  name) \
    F(u64,  size_bytes) \
    F(bool, is_directory)

#define FIELDS_dir_request(F, M, A, AS) \
    F(str, path) \
    F(bool, recursive)

#define FIELDS_dir_response(F, M, A, AS) \
    F(bool, ok) \
    F(str,  error_message) \
    A(file_item, items)

AEROGEL_MESSAGE(file_item, FIELDS_file_item)
AEROGEL_MESSAGE(dir_request, FIELDS_dir_request)
AEROGEL_MESSAGE(dir_response, FIELDS_dir_response)

#endif
```

---

## 3. Native Function Implementation

Native functions receive a pointer to the monotonic arena `aerogel_arena *a`, a read-only input struct pointer `const RequestType *in`, and an output struct pointer `ResponseType *out`.

```c
#include "aerogel.h"
#include "schema.h"
#include "exported.h"

void read_directory(aerogel_arena *a, const dir_request *in, dir_response *out) {
    // 1. Strings are sliced from the input buffer
    // in->path.off and in->path.len index the input buffer directly

    out->ok = true;
    out->error_message = ag_str(a, "");

    // 2. Allocate an array of child structs inside the arena
    file_item *items = ag_array_alloc(a, file_item, &out->items, 2);

    items[0].id = 1;
    items[0].name = ag_str(a, "src");
    items[0].size_bytes = 4096;
    items[0].is_directory = true;

    items[1].id = 2;
    items[1].name = ag_str(a, "main.c");
    items[1].size_bytes = 1024;
    items[1].is_directory = false;
}
```

---

## 4. Export Macros

Functions are exported to the Aerogel host via `exported.h`:

```c
AEROGEL_BEGIN_EXPORT
AEROGEL_EXPORT(read_directory, dir_request, dir_response)
AEROGEL_END_EXPORT
```

### Asynchronous and Streaming Exports

For long-running tasks or background threads:

```c
// Async function taking a completion token
AEROGEL_EXPORT_ASYNC(scan_filesystem, scan_request, scan_response)

// Push real-time messages to the frontend over named topics
void stream_progress(const char *topic, const void *data, uint32_t len) {
    if (__ag_host && __ag_host->send_message) {
        __ag_host->send_message(topic, data, len);
    }
}
```

---

## 5. Building the Native Library

Aerogel native libraries are standard dynamic shared objects (`.so` on Linux, `.dylib` on macOS, `.dll` on Windows).

### Build with Zig (`build.zig`)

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

### Build with CMake (`CMakeLists.txt`)

```cmake
cmake_minimum_required(VERSION 3.20)
project(microapp_native C)

set(CMAKE_C_STANDARD 11)
set(CMAKE_POSITION_INDEPENDENT_CODE ON)

include_directories(
    ${CMAKE_CURRENT_SOURCE_DIR}/src
    ${CMAKE_CURRENT_SOURCE_DIR}/../../runtime
)

add_library(native SHARED
    src/api.c
)

set_target_properties(native PROPERTIES
    PREFIX "lib"
    OUTPUT_NAME "native"
)
```

Build command:
```bash
cmake -B build -DCMAKE_BUILD_TYPE=Release
cmake --build build
```

### Build with Meson (`meson.build`)

```meson
project('microapp-native', 'c',
  version: '0.1.0',
  default_options: ['c_std=c11', 'warning_level=2', 'b_ndebug=if-release'])

inc = include_directories('src', '../../runtime')

shared_library('native',
  sources: ['src/api.c'],
  include_directories: inc,
  name_prefix: 'lib',
  install: true)
```

Build command:
```bash
meson setup build --buildtype=release
meson compile -C build
```
