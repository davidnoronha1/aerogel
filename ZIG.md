# Rewriting the host in Zig: implementation plan

## Status

**Planning only — nothing below is implemented.** This doc exists so the
rewrite is scoped, subsystem-by-subsystem, before anyone starts deleting `.cs`
files. See the "why Zig" discussion that prompted this (binary size) in
conversation history; the short version is below.

## TL;DR

The host today is self-contained .NET 10, `PublishAot` + `PublishTrimmed`,
size-optimized (`OptimizationPreference=Size`, `InvariantGlobalization`, every
optional runtime feature switched off) — and it still publishes to **~7.4 MB**
on `linux-x64`, because a self-contained AOT binary always carries the CLR's
GC, exception machinery, and reflection-stripped-but-still-present type system
baked in. That floor doesn't move regardless of how little BCL surface the
code touches.

The good news: this codebase already hand-rolls almost everything a rewrite
would otherwise have to fight the runtime to avoid — `RawHttp.cs`,
`wsclient/src/RawWebSocket.cs`, `bidi/src/BidiSession.cs`, and
`cdp/src/CdpSession.cs` are already raw-socket HTTP/WebSocket/JSON-RPC clients
with zero framework dependency, specifically so `System.Net.Http`/
`ClientWebSocket`'s TLS stack doesn't get pulled into the AOT graph (see
`wsclient/src/RawWebSocket.cs`'s own doc comment). A Zig port isn't "replace a
framework" — there is no framework to replace. It's "port hand-rolled socket
code that already has no framework gap," which is the easy case. A statically
linked Zig `ReleaseSmall` binary doing equivalent work is realistically
**a few hundred KB to ~1.5 MB** — no GC, no reflection, no boxed exception
machinery, and the compiler only emits code for what's actually called
(comptime monomorphization, not a runtime type system).

## 1. Why Zig, not Rust or C

- **C** would be smaller still, but this project didn't choose C for the host
  in the first place — `Program.cs`'s async orchestration (`Task.WhenAll` over
  the file server, bridge, and browser launch), `Configuration.cs`'s JSON
  config surface, and `Package.cs`'s manifest handling are all things C makes
  needlessly painful (manual error-code plumbing everywhere, no built-in JSON,
  no RAII-adjacent cleanup). Zig gets C's size and ABI-transparency without
  that tax — `errdefer`/`defer` for cleanup, `std.json` for the config/
  manifest format, no manual `free()` bookkeeping via arena allocators scoped
  to a request or a call.
- **Rust** would also shrink the binary a lot (typically 1–2 MB for an
  equivalent program) and has a far larger ecosystem/safety net, but its
  binaries tend to run larger than Zig's for the same logic because of
  panic-unwinding tables and monomorphization bloat unless actively fought
  with `panic = "abort"`, `opt-level = "z"`, and LTO tuning. More importantly,
  **Rust's ownership model actively fights this codebase's actual shape**:
  `Bridge.cs`'s native calls hand back a raw `(IntPtr, uint)` the native
  library allocated and the host frees later (`NativeCapability.FreeOutput`,
  called from a different code path than the allocation) — that's exactly the
  "unsafe pointer with externally-tracked lifetime" pattern Rust is designed
  to make hard to write by accident, and here it's the *normal* case (every
  native call works this way), not an edge case. Zig's `?*anyopaque` +
  explicit free is a closer match to what the C ABI (and this project's own
  `runtime/aerogel.h` contract) already looks like — no fighting the borrow
  checker over pointers the host never owns for more than one call.
- **C#/.NET AOT** (status quo) is kept as the baseline for comparison, not
  eliminated as an option — see Roadmap. This doc plans a from-scratch Zig
  host, not an incremental migration, because the two languages' concurrency
  models are different enough (§4) that a mixed codebase isn't practical.

## 2. What does *not* change

- **`runtime/aerogel.h`, `runtime/aerogel_export.h`, `runtime/aerogel.js`** —
  all C/JS, already portable, already the actual ABI contract every native
  library and every browser-side shim is built against. The Zig host is a
  drop-in replacement for the process that loads `.so`/`.dylib`/`.dll` files
  built against these headers — no changes to `diskspace/native/`,
  `demo/native/`, `gsnode/native/`, or their `runtime.js` consumers.
- **The wire protocols** — the bridge's `u32 token | u16 status | u16 flags |
  payload` framing (`src/Bridge.cs`), the CDP/BiDi JSON-RPC envelopes, and
  `Package.cs`'s `AERG`-magic container format are all just byte layouts.
  Porting them is transcription, not redesign.
- **The browser-side JS** (`runtime/aerogel.js`, `src/JSApi.cs`'s
  `ShimTemplate`) — the shim template string moves into Zig as a comptime
  string constant (`@embedFile` for `aerogel.js`, matching the existing
  `EmbeddedResource`/`LogicalName="aerogel.js"` precedent in `aerogel.csproj`)
  with the same `__AEROGEL_BRIDGE_URL__`-style placeholder substitution.

## 3. Subsystem port map

| # | C# today | Lines | Zig equivalent | Confidence |
|---|---|---|---|---|
| 1 | `wsclient/src/RawWebSocket.cs` | 324 | `std.net.Stream` + hand-rolled RFC 6455 framing (same masking/opcode logic, direct port) | confirmed — same approach, just different socket API |
| 2 | `src/RawHttp.cs` | 104 | `std.net.Stream` + manual `GET`/status-line/`Content-Length` parsing (same fix this file already needed — read to `Content-Length`, not EOF) | confirmed |
| 3 | `cdp/src/CdpSession.cs`, `bidi/src/BidiSession.cs` | 277 + 265 | JSON-RPC client over (1)'s WebSocket — `std.json.Value`/`std.json.parseFromSlice` in, `std.json.Stringify` out, pending-request table keyed by id (`std.AutoHashMap(u32, ...)`) | confirmed — same shape, `JsonElement`→`std.json.Value`, `Utf8JsonWriter`→`std.json.Stringify` |
| 4 | `src/Platform.cs` | 295 | `std.fs` path probing (`std.fs.accessAbsolute`) for browser discovery, `std.process` for `KillBrowsersUsingDir`'s process enumeration (Linux: `/proc` scan, matching today's cmdline-contains-userDataDir filter; the .NET `Process.GetProcessesByName` convenience has no Zig std equivalent — this is genuinely more code in Zig, not less) | mostly confirmed, process enumeration needs its own design (§5) |
| 5 | `src/LaunchBrowser.cs` | 99 | `std.process.Child` for spawn, same arg-building logic | confirmed |
| 6 | `src/RemoteDebugging.cs`, `src/FirefoxRemote.cs` | 107 + 94 | Sequential `SendAsync` calls over (3)'s client — no `async`/`await` needed at all once (§4)'s threading model is chosen, since these are inherently sequential handshakes | confirmed |
| 7 | `src/NativeCapablility.cs` | 523 | `std.DynLib` for `dlopen`/`LoadLibrary`, **direct `extern struct` casts** instead of `Marshal.PtrToStructure` — `AgField`/`AgMsg`/`AerogelFnDef` become real Zig `extern struct`s with identical layout to the C structs in `runtime/aerogel.h`, read via `@ptrCast`/`@alignCast`, no marshaling step at all | confirmed — this is a *simplification* versus the C# version, not a like-for-like port (see §6) |
| 8 | `src/Bridge.cs` | 896 | The one genuinely hard piece — see §4 | needs a real design pass, not just transcription |
| 9 | `src/FileServer.cs`, `src/Package.cs` | 235 + 288 | HTTP request routing over (2)'s listener; `Package.cs`'s binary framing (`AERG` magic/manifest/blobs/footer) is pure `std.io.Writer`/`Reader` + `std.compress.gzip` (in std since early Zig, API has churned across versions — verify against whatever Zig version implementation actually targets) | confirmed for framing, needs a routing-loop design matching (4)'s connection model |
| 10 | `src/Configuration.cs` | 179 | `std.json.parseFromSlice` into a struct, or kept as a thin `std.json.Value` wrapper matching today's dotted-path `TryResolvePath` API (`config.Get("installer.appId")`) if that path-based dotted lookup is worth preserving | confirmed, straightforward |
| 11 | `src/Installer.cs` | 56 | Direct port — no runtime-specific tricks in the original | confirmed |
| 12 | `src/Program.cs` | 250 | `pub fn main() !void` — CLI flag parsing is already hand-rolled (`ParseOptions`, justified in a comment as deliberately avoiding `System.CommandLine`); the Zig version needs the exact same hand-rolled parser, just in Zig | confirmed |
| 13 | `src/MimeTypes.cs` | 582 | A big static `std.StaticStringMap([]const u8)` (or a `comptime` table) — same 400+ extension→MIME-type entries, verbatim data, different container syntax | confirmed, mechanical |

## 4. The hard part: concurrency

.NET's `Task`/`async`/`await` gives `Bridge.cs` its structure for free:
`PumpAsync`'s receive loop `Task.Run`s each `DispatchAsync` so one slow native
call doesn't stall the socket read; `_nativeLock` (a `SemaphoreSlim`)
serializes actual native calls without blocking that loop; async native
functions (`AEROGEL_EXPORT_ASYNC`) reply from **an arbitrary native thread**
via `DeliverAsyncResult`, which schedules a `Task.Run` to send the reply.

Zig has **no built-in async runtime** to reach for here (async/await was
removed from the language itself in recent versions — verify current status
against whatever Zig release implementation targets, since this has been in
flux). The realistic options, in order of how closely they map to the
existing design:

- **Thread-per-connection, explicit mutex** (recommended): each accepted
  WebSocket connection gets its own OS thread running a blocking receive
  loop, matching `PumpAsync` structurally. `_nativeLock` becomes a real
  `std.Thread.Mutex` guarding native calls exactly as today. A slow native
  call is handled by spawning a `std.Thread` per dispatch (mirroring
  `Task.Run(() => DispatchAsync(...))`) rather than pooling — this codebase's
  own concurrency comment (`_nativeLock`'s doc in `Bridge.cs`) already assumes
  calls are rare/serialized enough that this isn't a hot path worth a thread
  pool. `DeliverAsyncResult`'s "reply from any thread" requirement is
  *native* to this model — any thread can already just take the mutex-free
  send path (sends are per-socket-mutex-guarded, not global) and write.
- **Single-threaded event loop (epoll/kqueue)**: closer to Node.js's model,
  smaller memory footprint per connection, but is a bigger structural rewrite
  of `DispatchAsync`'s call-then-reply shape into an explicit state machine,
  and doesn't obviously buy anything here — this host serves one browser
  window's WebSocket connections (single digits, not thousands), so
  thread-per-connection's simplicity wins over an event loop's scalability
  that nothing here needs.
- **A userspace async runtime library** (Zig has a few in the ecosystem) —
  explicitly **not** recommended: pulling in a third-party async runtime to
  replicate what `Task` gave for free reintroduces exactly the kind of
  dependency weight this whole rewrite exists to shed, and this project's own
  precedent (zero third-party dependencies anywhere, confirmed by grepping
  every `.csproj` — see `CLAUDE.md`) argues against it.

`Program.cs`'s `Task.WhenAll(tasks)` (file server + bridge + browser launch
all running concurrently) becomes three `std.Thread.spawn` calls joined at
the end, or — since the browser launch's `LaunchWithDebugging` already
`await`s `process.WaitForExitAsync()` as its last step (i.e., it's the one
that determines when the whole process should exit) — the file server and
standalone-bridge listeners can run on detached threads while the main thread
blocks on the browser subprocess exiting, closer to how a synchronous CLI
tool would naturally be structured.

## 5. Native library loading (simplification, not just a port)

`NativeCapablility.cs` is 523 lines primarily because of C#'s marshaling
ceremony: `Marshal.GetDelegateForFunctionPointer<T>`, `Marshal.PtrToStructure<T>`,
manual `UnmanagedFunctionPointer(CallingConvention.Cdecl)` delegate
declarations for every native call shape, `Marshal.AllocHGlobal`/
`Marshal.WriteIntPtr` to hand-build the host-API callback block. In Zig:

```zig
const AgField = extern struct {
    name: [*:0]const u8,
    type: u8,
    elem_type: u8,
    offset: u32,
    msg: ?*const AgMsg,
};
```

...is the *complete* equivalent of `NativeCapablility.cs`'s `AgField` struct
plus every line of `Marshal.PtrToStructure<AgField>` call-site code — the
struct layout *is* the marshaling, no separate step. Function pointers are
called directly (`fn_ptr(input, input_len, &output, &output_len)`) with no
delegate-wrapper type needed. `std.DynLib.open`/`.lookup` replace
`NativeLibrary.TryLoad`/`TryGetExport` directly, and `UnmanagedCallersOnly`
static callbacks (`Bridge.cs`'s `PublishBlobCallback`/`SendMessageCallback`/
`AsyncResultCallback`) become plain `export fn` symbols with C calling
convention, callable from native code with zero wrapper machinery. Expect
this file to shrink to roughly a third of its current size.

## 6. Process enumeration gap (`Platform.KillBrowsersUsingDir`)

.NET's `Process.GetProcessesByName` + reading a process's command line
(`GetProcessCommandLine`, used to filter to only *this* app's browser
instances) has no Zig std equivalent. On Linux this means hand-rolling a
`/proc` scan: iterate `/proc/*/cmdline` (NUL-separated argv, matching what
`GetProcessCommandLine` already parses), filter by process name and the
`userDataDir` substring check exactly as today. This is a real, if small,
net-new piece of code — flagged so it isn't assumed free. Windows/macOS
equivalents (`EnumProcesses`+`QueryFullProcessImageName` /
`proc_pidpath`+`sysctl`) are out of scope for the same reason the current
Firefox rollout scoped Windows/macOS to a later phase (see `FIREFOX_IMPL.md`
§12) — prove Linux first.

## 7. Build system

Replace `aerogel.csproj` + the root `Makefile`'s `dotnet publish -r linux-x64
-c Release` with a `build.zig` (`std.Build`) targeting `ReleaseSmall`. No
`PublishTrimmed`/`PublishAot`-equivalent flags are needed — Zig only ever
emits code reachable from `main`, there's no "opt into trimming" step because
there's no untrimmed baseline to trim from. `gsnode`'s/`demo`'s/`diskspace`'s
native `meson.build`s are untouched (`runtime/aerogel.h` doesn't move). The
self-extracting package format (`Package.cs` → `src/package.zig`) needs the
same "append container after the executable, read own trailing footer at
startup" trick — `std.fs.selfExePath()` is the Zig equivalent of
`Environment.ProcessPath`.

## 8. What gets harder, honestly

- **Debuggability.** .NET's stack traces, `dotnet watch` hot reload, and
  general tooling maturity are real productivity wins this rewrite gives up.
  Zig's tooling is improving fast but is not at parity.
- **Zig's pre-1.0 stability.** Unlike targeting a released .NET LTS, Zig has
  had breaking standard-library and even language changes between minor
  versions historically (async/await's removal being the most relevant one
  here). A rewrite locks to a specific compiler version and accepts some
  migration cost keeping current — worth deciding a minimum supported Zig
  version once implementation starts and recording it here, same as
  `FIREFOX_IMPL.md` does for its Firefox version floor.
- **No package ecosystem to lean on** for the things C#'s BCL gives for free
  even in a trimmed build — `System.Security.Cryptography.RandomNumberGenerator`
  (used for the bridge secret and blob ids) becomes `std.crypto.random`,
  fine; but anything more exotic than what's already used today (nothing is,
  per the "zero NuGet packages" audit) would need to be hand-rolled or
  vendored, same tax this project already deliberately accepted for the
  wsclient/cdp/bidi split.
- **Cross-platform native loading differences** (`.so`/`.dylib`/`.dll`,
  different `dlopen` flag semantics) are somewhat papered over by
  `std.DynLib`, but the calling-convention/struct-packing assumptions in
  `runtime/aerogel.h`'s `packed_struct` macro need re-verification against
  Zig's `extern struct` layout rules per-platform, not assumed identical to
  C#'s `[StructLayout(LayoutKind.Sequential)]` behavior.

## 9. Roadmap

Staged the same way `FIREFOX_IMPL.md` staged Firefox support — prove the
hardest, most load-bearing piece once, on one platform, before replicating
across the rest:

1. **Prove the socket/JSON core.** Port `wsclient`+`RawHttp`+one of
   `cdp`/`bidi` (§3 items 1–3) as a standalone Zig module with no host
   attached yet. This validates the "hand-rolled sockets port cleanly" thesis
   the whole size argument rests on, before committing to the rest.
2. **Prove the concurrency model** (§4) against `Bridge.cs`'s actual shape —
   build the WebSocket bridge + native call dispatch end-to-end against
   `diskspace`'s existing `libnative.so` (no native-side changes needed,
   `runtime/aerogel.h` is untouched), including the async-function
   (`start_scan`) and pub/sub paths, since those are the parts most likely to
   reveal the thread-per-connection design doesn't actually fit somewhere.
3. **Browser control** (§3 items 4–6): Linux Chrome/CDP first (the
   already-proven, non-experimental path), matching how the Firefox/BiDi work
   itself was sequenced.
4. **File server + package format** (§3 item 9, §7): serve `diskspace`'s
   built frontend, then wire up the self-extracting package format and
   confirm a Zig-built `diskspace-package` behaves identically to the
   existing C# one (§ verification below).
5. **Feature-parity pass**: Firefox/BiDi (`FirefoxRemote.cs`'s handshake),
   the installer/shortcut flow, Windows/macOS process enumeration and browser
   discovery — each gated the same way the original Firefox rollout gated
   them, not attempted in parallel with the core port.
6. **Only then** consider retiring the C# host — until step 5 reaches feature
   parity against `diskspace`, `demo`, and `gsnode` all launching correctly,
   the C# binary remains the shipped one.

## 10. Verification plan (once step 1 exists)

No app-level changes needed for validation, same reasoning as
`FIREFOX_IMPL.md` §10 — `diskspace` is the target since it's on the flat-arena
schema (no protobuf dependency) and already has a package-format round trip
to compare against:

1. Build the Zig host, `zig build -Doptimize=ReleaseSmall`.
2. Run it against `diskspace/config.json` unmodified; confirm the browser
   launches, the bridge authenticates, and `get_tree_node`/`start_scan`
   round-trip correctly — same manual check used to validate the C# bridge
   rewrite originally (`docs/BRIDGE.md`).
3. Build a `diskspace-package` with the Zig host (once §7 lands) and diff its
   behavior against the existing C#-built one — same manifest format, so a
   package built by one host should be byte-for-byte loadable by the other
   until the container format itself changes, which is a useful interop
   sanity check even before the full rewrite is feature-complete.
4. Compare `ls -la` on both binaries. The whole point of this document is
   that number going from ~7.4 MB to well under 2 MB — record the actual
   figure here once measured, don't assume the estimate in §TL;DR holds
   without checking.
