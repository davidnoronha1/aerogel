# GSNode

GSNode is a visual, node-based GStreamer pipeline editor, element inspector, and real-time execution environment built on the Aerogel microapp framework.

---

## Core Capabilities

- **In-Process Registry Introspection**: Dynamically queries the host GStreamer registry (`get_gs_elements`) to inspect all available element factories, static pad templates, presence rules, caps features, and typed GObject property specifications.
- **Node-Based Pipeline Graph Editor**: Interactive canvas for assembling complex GStreamer pipelines, connecting compatible pads, and configuring runtime properties.
- **Live Pipeline Execution & Control**: Compiles pipeline graphs into GStreamer pipelines via `gst_parse_launch`, manages state transitions (`GST_STATE_PLAYING`, `GST_STATE_PAUSED`, `GST_STATE_NULL`), and watches the GStreamer bus for EOS and error messages.
- **Real-Time Log Streaming**: Multiplexes GStreamer debug levels (`GST_DEBUG`), GLib logs, and terminal diagnostics directly to the frontend web terminal over the binary WebSocket message topic `pipeline_log`.
- **Zero-Copy Host API**: Communicates between TypeScript and native C GStreamer bindings using Aerogel's flat memory arena messages and binary frame dispatch.

---

## Architecture

```mermaid
flowchart TD
    subgraph Frontend ["Web UI (React + ReactFlow)"]
        Canvas["Node Graph Canvas"]
        GstService["gst.ts Service"]
        Terminal["Web Log Terminal"]
        BridgeClient["window.aerogel / JS Bridge"]
    end

    subgraph Host ["Aerogel Runtime (Zig)"]
        WS["WebSocket Dataplane (:5173)"]
        BridgeServer["Bridge Server"]
        MsgQueue["Topic Message Queue"]
    end

    subgraph Native ["Native C Library (libnative.so)"]
        Registry["GStreamer Registry Scanner"]
        PipelineEngine["gst_parse_launch & GMainLoop"]
        LogHook["GLib / GstDebug Log Hook"]
    end

    Canvas --> GstService
    GstService --> BridgeClient
    BridgeClient <-->|"Binary Frames"| WS
    WS <--> BridgeServer
    BridgeServer <-->|"C ABI / dlopen"| Native

    LogHook -->|"send_message pipeline_log"| MsgQueue
    MsgQueue --> WS
    WS --> Terminal
```

---

## Building and Packaging

### Standalone Production Binary

To compile the native GStreamer shared library, bundle the React frontend, and build the standalone Aerogel binary:

```bash
make -C gsnode package
./gsnode/gsnode-package
```

### Development Mode

For local development with live frontend hot-reloading:

```bash
# Terminal 1: Run Vite dev server
cd gsnode && bun run dev

# Terminal 2: Run Aerogel host
./zig-out/bin/aerogel --config gsnode/aerogel.cfg.json
```

---

## Security and Permissions

GSNode enforces fine-grained permissions defined in `gsnode/aerogel.cfg.json`:

- **Function Whitelist**: Only allows calling `get_gs_elements`, `run_pipeline`, and `stop_pipeline`.
- **Topic Subscriptions**: Emits real-time pipeline events over `pipeline_log`.
- **Subprocess Policy**: Configured with `allowSubprocess: true` to support GStreamer's isolated plugin scanner (`gst-plugin-scanner`) and external hardware helper binaries.
- **Network Permissions**: Configured with `allowConnect: true` and `allowBind: true` to support networked streaming pipelines (RTSP, TCP, UDP).
