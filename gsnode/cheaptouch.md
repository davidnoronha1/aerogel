# Plan: Script Nodes — TouchDesigner-lite Custom Processing

## Context

Extend the GStreamer pipeline editor into a lightweight TouchDesigner equivalent. The core addition: **Script nodes** — nodes containing user-written Python/OpenCV code dropped anywhere in the pipeline graph. Standard GStreamer elements continue as before; script nodes execute as Python transform functions bridged by GStreamer `appsink`/`appsrc` pairs.

## Runtime Architecture

```
[GStreamer segment 0]  →  appsink  →  Python process(frame)  →  appsrc  →  [GStreamer segment 1]
```

- **No script nodes** → existing native C `gst_parse_launch` path, unchanged.
- **Script nodes present** → native C serializes config to JSON, spawns `python3 native/src/bridge.py` with JSON on stdin. The bridge builds one GStreamer pipeline string with `appsink`/`appsrc` pairs at each script node, wires callbacks, runs the GLib main loop. Output is piped back to C and returned in `gs_pipeline_output`.

Example bridge-constructed pipeline:
```
videotestsrc ! videoconvert ! video/x-raw,format=BGR ! appsink name=in_abc emit-signals=true sync=false   appsrc name=out_abc format=time is-live=true caps=video/x-raw,format=BGR ! videoconvert ! autovideosink
```

User code API:
```python
import numpy as np, cv2

def process(frame):  # np.ndarray (H, W, 3) BGR uint8
    return frame
```

---

## Implementation Plan

### 1. `app.proto` — extend schema

```proto
message gs_script_node {
  string id   = 1;
  string code = 2;
}

message gs_run_pipeline_request {
  string pipeline                       = 1;  // used unchanged when no scripts
  repeated string pipeline_segments     = 2;  // sub-pipeline strings split at script nodes
  repeated gs_script_node script_nodes  = 3;
}
```

Regenerate: `make build-proto` (runs `protobufjs-cli` → TS, `protoc-c` → C, outputs to `src/proto/types.{js,ts}` and `native/src/app.pb-c.{h,c}`).

### 2. `src/editor/logic.ts` — PipelineResult type + buildPipeline

Change `buildPipeline` return type:
```typescript
export type PipelineResult = {
  pipeline: string;                            // flat string, no scripts
  segments: string[];                          // sub-strings split at script nodes
  scriptNodes: { id: string; code: string }[];
  hasScripts: boolean;
};
```

Script nodes (`node.type === "script"`) act as split points — the branch string ending at a script node becomes `segments[i]`, the next segment continues from the script node's output. Also add `createScriptNode(pos)` factory and `DEFAULT_SCRIPT` constant.

Update `EditorContext.generatePipeline` return type → `PipelineResult`.

### 3. `src/editor/ScriptFlowNode.tsx` — new component

New `"script"` React Flow node type:
- Single `target` handle on the left (`"sink"`), single `source` handle on the right (`"src"`)
- Header: "Script" + "Python" badge  
- Collapsible `<textarea className="script-node__code nodrag nopan">` — starts collapsed
- Default code pre-filled with `DEFAULT_SCRIPT` template
- `node.data`: `{ code: string }` (no `elementInfo`)
- Code changes call `updateNodeData(id, { code: newCode })`

Register in `Editor.tsx`:
```typescript
const nodeTypes = { gstreamer: GStreamerFlowNode, script: ScriptFlowNode };
```

### 4. `src/editor/Editor.tsx` — addScriptNode

Add to `EditorContext`:
```typescript
addScriptNode: () => {
  const position = reactFlow.screenToFlowPosition({ x: 420 + (nextOffsetRef.current++ % 4) * 40, y: 260 });
  setNodes(cur => [...cur, createScriptNode(position)]);
}
```

### 5. `src/App.tsx` + `src/components/Sidebar.tsx`

- "Script" button in the toolbar (next to Generate/Run) calls `editorContext.addScriptNode()`
- `handleRun` passes full `PipelineResult` to `runPipeline()`
- Toolbar pipeline display: if `hasScripts`, show `"[script pipeline: N segments]"` instead of raw string

### 6. `src/services/gst.ts` — update runPipeline signature

```typescript
export async function runPipeline(result: PipelineResult): Promise<...> {
  const request = gs_run_pipeline_request.create(
    result.hasScripts
      ? { pipelineSegments: result.segments, scriptNodes: result.scriptNodes.map(sn => gs_script_node.create(sn)) }
      : { pipeline: result.pipeline }
  );
  ...
}
```

### 7. `native/src/bridge.py` — new Python runner

Reads one-line JSON from stdin: `{ pipeline_segments: string[], script_nodes: [{id, code}] }`.

Flow:
1. Compile each script's code with `exec()` → extract `process` function
2. Build combined pipeline string: `seg[0] ! videoconvert ! video/x-raw,format=BGR ! appsink name=in_{id}   appsrc name=out_{id} caps=video/x-raw,format=BGR ! videoconvert ! seg[1] ...`
3. `Gst.parse_launch(combined)` → single pipeline, multiple disconnected sub-graphs
4. Connect `appsink.new-sample` → numpy conversion → `process(frame)` → push to `appsrc`
5. Run `GLib.MainLoop()` until EOS or error

Caps: use `video/x-raw,format=BGR` on both appsink and appsrc; bridge reads actual `width`/`height` from the first sample's caps and updates the appsrc caps before the first push.

### 8. `native/src/api.c` — run_pipeline extension

At the top of `run_pipeline()`, before the existing path:
```c
if (request->n_script_nodes > 0) {
    // 1. Build JSON string from request->pipeline_segments + request->script_nodes
    // 2. Find bridge.py path relative to working dir
    // 3. popen("python3 native/src/bridge.py", "w") → write JSON → close stdin
    //    + separate read pipe for stdout
    // 4. Capture all output into g_string
    // 5. Wait for process exit, set output->exit_code
    output->output = captured_output;
    return;
}
// existing gst_parse_launch path below (unchanged)
```

Use `pipe()` + `fork()` + `execvp()` (or `g_spawn_async_with_pipes`) for proper bidirectional pipe handling.

### 9. `src/App.css` — script node styles

- `.script-node` — dark blue-purple background to visually distinguish from GStreamer nodes
- `.script-node__code` — monospace, dark bg, min-height 140px, full width, resize vertical
- Reuse `.gst-node__props-toggle` pattern for collapse chevron

---

## Files to Change

| File | Change |
|------|--------|
| `app.proto` | Add `gs_script_node`; extend `gs_run_pipeline_request` |
| `native/src/app.pb-c.{h,c}` | Regenerated |
| `src/proto/types.{js,ts}` | Regenerated |
| `src/editor/logic.ts` | `PipelineResult` type; `buildPipeline` handles script nodes; `createScriptNode` |
| `src/editor/ScriptFlowNode.tsx` | New component |
| `src/editor/Editor.tsx` | Register `"script"` type; `addScriptNode` in context |
| `src/services/gst.ts` | Updated `runPipeline` signature |
| `src/App.tsx` | Script button; pass `PipelineResult` to `runPipeline` |
| `src/App.css` | Script node styles |
| `native/src/bridge.py` | New Python GStreamer + OpenCV bridge |
| `native/src/api.c` | Detect `n_script_nodes > 0`, spawn bridge via `g_spawn_async_with_pipes` |

## Dependency Check (before running)

```bash
python3 -c "import numpy; import cv2; print('ok')"
```

If missing: `pip install numpy opencv-python`. `gi.repository.Gst` and `gstreamer-app-1.0` already confirmed available.

## Verification

1. `make build-proto && make build-native`
2. `bun run dev` + `make run`
3. Click "Script" in toolbar → script node appears on canvas
4. Add `videotestsrc` → connect to script → add `autovideosink` → connect
5. Enter in script node:
   ```python
   import numpy as np, cv2
   def process(frame):
       edges = cv2.Canny(frame, 100, 200)
       return cv2.cvtColor(edges, cv2.COLOR_GRAY2BGR)
   ```
6. Click Run → native window shows edge-detected video
7. Regression: pipeline with no script nodes still uses native C path (fast, no Python spawn)
