# Pure Zig Native Runtime, Bridge Demo & Aerogel Tool Implementation Plan

## Goal Description
1. **Pure Zig Native Runtime (`runtime/aerogel.zig`)**: Provide a pure Zig native library SDK for writing Aerogel microapp native extensions with zero C macros, leveraging Zig comptime reflection for automatic schema generation (`AgMsg`/`AgField`), type-safe arena allocation, bounds checking, and C ABI exports.
2. **Unified Build Tool (`aerogel-tool`)**: Rename `aerogel-packager` to `aerogel-tool` (`src-zig/tool.zig`), consolidating all development, packaging, inspection, and build-time tooling (including the TypeScript type generator) into a single CLI tool.
3. **TypeScript Type Generation**: Add a `types` / `generate-types` command to `aerogel-tool` that queries the compiled native library's self-describing ABI exports (`__aerogel_export_messages` and `__aerogel_export_functions`) to generate type-safe TypeScript interfaces (`aerogel-types.ts`) and a typed RPC client (`TypedBridgeClient`).
4. **Migrate `demo/` to `bridge_demo/`**: Rename `demo/` to `bridge_demo/`, eliminate legacy protobuf-c code and `.proto` definitions, implement a pure Zig native library in `bridge_demo/native/src/main.zig`, generate TypeScript types using `aerogel-tool`, and connect a type-safe web frontend.
5. **Update Root Build & Repo Configuration**: Update `build.zig`, `Makefile`, and documentation to wire up `aerogel-tool`, `aerogel` module, and `bridge_demo`.

---

## How Does `aerogel-tool` Discover Types? (No C Header Parsing)

```
┌──────────────────────────────────────────────────────────────────────────┐
│  Compiled Native Library (.so / .dll / .dylib)                            │
│  (Written in Pure Zig with runtime/aerogel.zig OR in C with schema.h)    │
│                                                                          │
│  Exported C ABI Symbols:                                                 │
│    __aerogel_export_functions() -> [*]AerogelFnDef                       │
│    __aerogel_export_async_functions() -> [*]AerogelAsyncFnDef             │
│    __aerogel_export_messages()  -> [*]AgMsg                              │
└─────────────────────────────────────┬────────────────────────────────────┘
                                      │
                                      │ DynLib.lookup() & call
                                      ▼
┌──────────────────────────────────────────────────────────────────────────┐
│  aerogel-tool types --library libnative.so --output aerogel-types.ts     │
│                                                                          │
│  1. Loads library into memory (dlopen / DynLib)                          │
│  2. Calls __aerogel_export_messages() & __aerogel_export_functions()     │
│  3. Reads AgMsg structs (names, field types, offsets, nested msg ptrs)   │
│  4. Converts snake_case field names -> camelCase                         │
│  5. Emits TypeScript interfaces, function map & TypedBridgeClient        │
└─────────────────────────────────────┬────────────────────────────────────┘
                                      │
                                      │ Writes
                                      ▼
┌──────────────────────────────────────────────────────────────────────────┐
│  bridge_demo/js/aerogel-types.ts                                         │
│  (100% in sync with exact native memory layout and aerogel.js runtime)   │
└──────────────────────────────────────────────────────────────────────────┘
```

### Why Query the Compiled Library Rather Than Parse C Headers?

1. **Self-Describing ABI**:
   Aerogel native libraries already embed their full schema and function signatures into the compiled binary as static metadata for the host to discover at handshake time:
   - `__aerogel_export_functions()` returns function names, input type names, and output type names.
   - `__aerogel_export_messages()` returns the exact message descriptors:
     ```zig
     pub const AgMsg = extern struct {
         name: ?[*:0]const u8,
         size: u32,
         align_: u32,
         n_fields: u32,
         fields: ?[*]const AgField,
     };
     pub const AgField = extern struct {
         name: ?[*:0]const u8,
         type: u8,        // 1=bool, 2=i32, ..., 8=str, 9=bytes, 10=blob, 11=msg, 12=array
         elem_type: u8,   // element type for arrays
         offset: u32,     // struct byte offset
         msg: ?*const AgMsg, // nested message pointer
     };
     ```
2. **Zero Fragility / No C Parser Needed**:
   Parsing C header files requires a full C preprocessor and AST parser (like `libclang` or tree-sitter) which is brittle and fails on complex macros, include paths, or different compiler extensions. With self-describing query exports, `aerogel-tool` simply reads the structured structs from the binary in < 1ms.
3. **Universal Across Languages**:
   Whether the native library is written in **pure Zig** (`runtime/aerogel.zig`), **C** (`schema.h`), or in the future **Rust** or **C++**, `aerogel-tool` works identically without changing a single line of tooling code!
4. **Single Source of Truth**:
   The generated `.ts` types are guaranteed to match the exact schema that `aerogel.js` compiles at runtime.

---

## User Review Required

> [!IMPORTANT]
> **Tooling Workflow**:
> The workflow for building a microapp with typed bindings:
> 1. Build the native library: `zig build` (creates `libnative.so`).
> 2. Generate TypeScript types: `aerogel-tool types --library ./native/libnative.so --output ./js/aerogel-types.ts`.
> 3. Build the frontend: `bun build js/app.ts ...` (consumes `aerogel-types.ts` with 100% type safety).
> 4. Package for distribution: `aerogel-tool package --config aerogel.cfg.json --buildPackage app-bin`.

> [!IMPORTANT]
> **Renaming `demo/` to `bridge_demo/`**:
> - Replaces legacy C/protobuf code with pure Zig in `bridge_demo/native/src/main.zig`.
> - Root Makefile supports `run-bridge-demo` (and `run-demo` as alias).

---

## Proposed Changes

### Component 1: Unified CLI Tool (`aerogel-tool`)

#### [NEW] `src-zig/tool.zig` (renamed & expanded from `src-zig/packager.zig`)
Consolidates all build-time tooling:
- **`types` command**:
  - `aerogel-tool types --library <path> --output <path>`
  - Loads library via `NativeCapability.load(allocator, io, library_path)`.
  - Iterates over `native.messages` and `native.functions` / `native.async_functions`.
  - Converts field names: `snake_case` -> `camelCase` (matching `aerogel.js`'s `camel(name)` logic).
  - Emits:
    - Interfaces for all structs (`AgMsg`).
    - `AerogelFunctions` mapping type table.
    - `TypedBridgeClient` helper class.
  - Supports `--dump-schema` to output JSON schema manifest.
- **`package` command**:
  - Creates self-extracting single-file bundles (gzip compressed solid tar payload + aerogel binary).
- **`inspect` command**:
  - Displays package details, solid compression savings, file tree.
- **`unpack` command**:
  - Extracts all contents of a package.

#### [DELETE] `src-zig/packager.zig`

---

### Component 2: Pure Zig Native Runtime (`runtime/aerogel.zig`)

#### [NEW] `runtime/aerogel.zig`
Pure Zig native runtime module:
1. **Wire Types**:
   - `String`: `extern struct { off: u32 = 0, len: u32 = 0 }` with `.slice(raw_buf)`.
   - `Bytes`: `extern struct { off: u32 = 0, len: u32 = 0 }` with `.slice(raw_buf)`.
   - `Blob`: `extern struct { id: u64 = 0 }`.
   - `Array(T)`: `extern struct { off: u32 = 0, count: u32 = 0 }` with `.slice(raw_buf)` and `.get(raw_buf, i)`.
2. **Arena Allocator (`aerogel.Arena`)**:
   - Manages memory allocation, root struct reservation, string/bytes copying, and typed array storage.
3. **Validator (`aerogel.validate`)**:
   - Validates memory bounds and alignments of incoming messages from JavaScript.
4. **Comptime Schema Reflection (`messageDescriptor(T)`)**:
   - Uses Zig `@typeInfo` to reflect `extern struct` types.
   - Automatically builds `AgMsg` and `AgField` hierarchy without manual macros.
5. **Declarative Export Helper (`exportLibrary`)**:
   - Emits `__aerogel_export_functions`, `__aerogel_export_async_functions`, `__aerogel_export_messages`, `__aerogel_set_host`, `__aerogel_free_ptr`, `__aerogel_on_message`.

---

### Component 3: Rename `demo/` to `bridge_demo/` & Pure Zig Native Library

#### [DELETE] Legacy protobuf and C files in `demo/`:
- `demo/native/src/api.c`
- `demo/native/src/api.h`
- `demo/native/src/app.pb-c.c`
- `demo/native/src/app.pb-c.h`
- `demo/native/src/protobuf-c.c`
- `demo/native/src/protobuf-c.h`
- `demo/native/src/native.h`
- `demo/native/src/exported.h`
- `demo/native/schemas.json`
- `demo/app.proto`
- `demo/js/app.d.js`
- `demo/js/app.d.ts`
- `demo/js/app.js`
- `demo/js/pb_example.ts`

#### [NEW] `bridge_demo/native/src/main.zig`
Pure Zig native implementation:
```zig
const std = @import("std");
const aerogel = @import("aerogel");

pub const ParentInfo = extern struct {
    first_name: aerogel.String,
    last_name: aerogel.String,
};

pub const ChildInfo = extern struct {
    age: i32,
    parent: ParentInfo,
};

pub const PackingTest = extern struct {
    value: i32,
    name: aerogel.String,
    is_active: bool,
    child: ChildInfo,
    numbers: aerogel.Array(i32),
};

pub const DetailsInfo = extern struct {
    description: aerogel.String,
    is_valid: bool,
};

pub const ExtraInfo = extern struct {
    id: i32,
    details: DetailsInfo,
};

pub const UnpackInput = extern struct {
    name: aerogel.String,
};

pub const UnpackResult = extern struct {
    reply: aerogel.String,
    result: i32,
    value: f32,
    extra_info: ExtraInfo,
};

pub const HelloInput = extern struct {
    name: aerogel.String,
};

pub const HelloOutput = extern struct {
    reply: aerogel.String,
    result: i32,
};

fn testPacking(arena: *aerogel.Arena, input: *const PackingTest, raw_in: []const u8) !void {
    _ = arena;
    const name = input.name.slice(raw_in);
    const p_first = input.child.parent.first_name.slice(raw_in);
    const p_last = input.child.parent.last_name.slice(raw_in);
    const numbers = input.numbers.slice(raw_in);
    std.debug.print("[NATIVE ZIG] PackingTest: value={d}, name={s}, active={}, child.age={d}, parent={s} {s}, numbers={any}\n", .{
        input.value, name, input.is_active, input.child.age, p_first, p_last, numbers,
    });
}

fn testUnpacking(arena: *aerogel.Arena, input: *const UnpackInput, raw_in: []const u8) !UnpackResult {
    const name = input.name.slice(raw_in);
    std.debug.print("[NATIVE ZIG] Unpacking Test: Name={s}\n", .{name});
    return .{
        .reply = try arena.string("Hello from pure Zig native library!"),
        .result = 123,
        .value = 3.14159,
        .extra_info = .{
            .id = 456,
            .details = .{
                .description = try arena.string("extra info from Zig"),
                .is_valid = true,
            },
        },
    };
}

fn hello(arena: *aerogel.Arena, input: *const HelloInput, raw_in: []const u8) !HelloOutput {
    const name = input.name.slice(raw_in);
    std.debug.print("[NATIVE ZIG] Hello called with name: {s}\n", .{name});
    var buf: [128]u8 = undefined;
    const greeting = try std.fmt.bufPrint(&buf, "Hello {s}, greetings from Zig!", .{name});
    return .{
        .reply = try arena.string(greeting),
        .result = 42,
    };
}

fn onMessage(topic: [:0]const u8, data: []const u8) void {
    std.debug.print("[NATIVE ZIG] Received message on topic '{s}': {s}\n", .{ topic, data });
}

pub usingnamespace aerogel.exportLibrary(.{
    .functions = .{
        aerogel.fnDef("test_packing", testPacking),
        aerogel.fnDef("test_unpacking", testUnpacking),
        aerogel.fnDef("hello", hello),
    },
    .on_message = onMessage,
});
```

#### [MODIFY] `bridge_demo/native/build.zig`
Build dynamic library using the Zig `aerogel` module:
```zig
const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const target_os = target.result.os.tag;

    const aerogel_mod = b.createModule(.{
        .root_source_file = b.path("../../runtime/aerogel.zig"),
    });

    const mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    mod.addImport("aerogel", aerogel_mod);

    const lib = b.addLibrary(.{
        .name = "native",
        .root_module = mod,
        .linkage = .dynamic,
    });

    const lib_dest = if (target_os == .windows)
        "native.dll"
    else if (target_os == .macos)
        "libnative.dylib"
    else
        "libnative.so";

    const copy_to_native = b.addUpdateSourceFiles();
    copy_to_native.addCopyFileToSource(lib.getEmittedBin(), lib_dest);
    copy_to_native.step.dependOn(&lib.step);

    const native_step = b.step("native", "Build bridge demo native shared library");
    native_step.dependOn(&copy_to_native.step);
    b.default_step.dependOn(&copy_to_native.step);
}
```

#### [NEW] `bridge_demo/js/app.ts`
Type-safe frontend code consuming generated `aerogel-types.ts`:
```ts
import { TypedBridgeClient, PackingTest, UnpackInput, HelloInput } from "./aerogel-types";

const client = new TypedBridgeClient();

document.querySelector("#helloBtn")!.addEventListener("click", async () => {
  window.agLog("call", 'call("hello", { name: "Jeffery" })');
  try {
    const res = await client.hello({ name: "Jeffery" });
    window.agLog("ok", "reply:", `${res.reply} (result: ${res.result})`);
  } catch (e: any) {
    window.agLog("err", "error:", e.message);
  }
});

document.querySelector("#packingBtn")!.addEventListener("click", async () => {
  window.agLog("call", 'call("test_packing", ...)');
  try {
    await client.testPacking({
      value: 100,
      name: "Packing Test payload",
      isActive: true,
      child: {
        age: 10,
        parent: {
          firstName: "Alice",
          lastName: "Smith",
        },
      },
      numbers: [10, 20, 30, 42],
    });
    window.agLog("ok", "test_packing succeeded");
  } catch (e: any) {
    window.agLog("err", "error:", e.message);
  }
});

document.querySelector("#unpackingBtn")!.addEventListener("click", async () => {
  window.agLog("call", 'call("test_unpacking", ...)');
  try {
    const res = await client.testUnpacking({ name: "Query" });
    window.agLog("ok", "result:", JSON.stringify(res));
  } catch (e: any) {
    window.agLog("err", "error:", e.message);
  }
});
```

#### [MODIFY] `bridge_demo/index.html`
Interactive buttons for Hello, Packing, Unpacking, Pub/Sub Send, and live log display.

#### [MODIFY] `bridge_demo/Makefile`
```makefile
all: build

build-native:
	cd native && zig build

generate-types: build-native
	../../zig-out/bin/aerogel-tool types --library ./native/libnative.so --output ./js/aerogel-types.ts

build-js:
	bun build js/app.ts --bundle --outdir=js_dist --target=browser
	mkdir -p dist/js_dist
	cp -r js_dist/* dist/js_dist/
	cp index.html dist/index.html

build: build-native generate-types build-js

run: build-native
	$(MAKE) -C .. build
	../zig-out/bin/aerogel --config aerogel.cfg.json
```

---

### Component 4: Root Workspace Updates

#### [MODIFY] `build.zig`
- Build `aerogel-tool` binary:
  ```zig
  const exe_tool = b.addExecutable(.{
      .name = "aerogel-tool",
      .root_module = b.createModule(.{
          .root_source_file = b.path("src-zig/tool.zig"),
          .target = target,
          .optimize = optimize,
          .link_libc = true,
      }),
  });
  b.installArtifact(exe_tool);
  ```
- Expose `aerogel` module pointing to `runtime/aerogel.zig`.
- Update `demo-native` -> `bridge-demo-native` targeting `bridge_demo/native/src/main.zig`.
- Update `all-native` step to depend on `bridge-demo-native`.
- Add unit tests for `runtime/aerogel.zig` and `src-zig/tool.zig` in `zig build test`.

#### [MODIFY] `Makefile`
- Update targets to use `aerogel-tool`.
- Update `run-demo` -> `run-bridge-demo` (with `run-demo` alias).
- Update `package`, `package-diskspace`, `clean` targets.

#### [MODIFY] `diskspace/Makefile`
- Update `aerogel-packager` references to `aerogel-tool`.

#### [MODIFY] `CLAUDE.md` and `README.md`
- Document `aerogel-tool` and pure Zig native development with `runtime/aerogel.zig`.

---

## Verification Plan

### Automated Tests
1. **Host & Runtime Unit Tests**:
   ```bash
   zig build test
   ```
2. **Build aerogel-tool**:
   ```bash
   zig build
   ./zig-out/bin/aerogel-tool --help
   ```
3. **Build Native Libraries**:
   ```bash
   zig build all-native
   ```
4. **Generate TypeScript Types**:
   ```bash
   ./zig-out/bin/aerogel-tool types --library bridge_demo/native/libnative.so --output bridge_demo/js/aerogel-types.ts
   ```
5. **Build Frontend Bundle**:
   ```bash
   cd bridge_demo && bun build js/app.ts --bundle --outdir=js_dist --target=browser
   ```

### Manual Verification
1. **Launch Bridge Demo**:
   ```bash
   make run-bridge-demo
   ```
2. **Verify Browser Functionality**:
   - Click "Hello Test", "Packing Test", "Unpacking Test", and "Test Bridge (send)" to verify two-way communication and type handling.
3. **Verify Self-Extracting Packaging**:
   ```bash
   make package
   ./demo-app
   ```
