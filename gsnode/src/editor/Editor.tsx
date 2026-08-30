import { useCallback, useEffect, useMemo, useRef, useState } from "react";
import {
  addEdge,
  Background,
  ConnectionMode,
  Controls,
  MiniMap,
  ReactFlow,
  ReactFlowProvider,
  useEdgesState,
  useNodesState,
  useReactFlow,
  type Connection,
  type Edge,
  type EdgeChange,
  type NodeChange,
  type NodeTypes,
} from "@xyflow/react";
import "@xyflow/react/dist/style.css";
import { GStreamerFlowNode } from "./GStreamerFlowNode.tsx";
import {
  buildPipeline,
  capsAreCompatible,
  createFlowNode,
  findPadForHandle,
  getCapMediaType,
  instantiatePadId,
  isRequestPad,
  type EditorContext,
  type FlowNode,
  type PresetNodeSpec,
} from "./logic";
import { type gs_element_info as GsElementInfo, type Igs_pad_info } from "../proto/types";

function firstPadId(pads: Igs_pad_info[]): string | null {
  if (pads.length === 0) return null;
  const pad = pads[0];
  if (isRequestPad(pad)) return instantiatePadId(pad.name ?? "pad_%u", 0);
  return pad.name ?? null;
}

interface EditorProps {
  onReady: (context: EditorContext | null) => void;
}

type PendingConn = {
  connection: Connection;
  reason: string;
  suggestions: string[];
};

const nodeTypes: NodeTypes = {
  gstreamer: GStreamerFlowNode,
};

function makeConverterElement(name: string): GsElementInfo {
  return {
    name,
    longname: name,
    class: "Converter",
    iconName: "",
    description: "",
    documentationUri: "",
    inputPads: [],
    outputPads: [],
    options: [],
  } as unknown as GsElementInfo;
}

function FlowCanvas({ onReady }: EditorProps) {
  const [nodes, setNodes, onNodesChangeBase] = useNodesState<FlowNode>([]);
  const [edges, setEdges, onEdgesChangeBase] = useEdgesState<Edge>([]);
  const [pendingConn, setPendingConn] = useState<PendingConn | null>(null);
  const nodesRef = useRef(nodes);
  const edgesRef = useRef(edges);
  const nextOffsetRef = useRef(0);
  const reactFlow = useReactFlow<FlowNode, Edge>();

  useEffect(() => { nodesRef.current = nodes; }, [nodes]);
  useEffect(() => { edgesRef.current = edges; }, [edges]);

  const onNodesChange = (changes: NodeChange<FlowNode>[]) => onNodesChangeBase(changes);
  const onEdgesChange = (changes: EdgeChange<Edge>[]) => onEdgesChangeBase(changes);

  const bumpInstancePad = useCallback((nodeId: string, templatePadName: string) => {
    setNodes((nds) =>
      nds.map((n) => {
        if (n.id !== nodeId) return n;
        const current = n.data.instancePads[templatePadName] ?? 0;
        return {
          ...n,
          data: { ...n.data, instancePads: { ...n.data.instancePads, [templatePadName]: current + 1 } },
        };
      }),
    );
  }, [setNodes]);

  const commitConnection = useCallback((connection: Connection) => {
    setEdges((cur) => addEdge({ ...connection, animated: true }, cur));

    const srcNode = nodesRef.current.find((n) => n.id === connection.source);
    const tgtNode = nodesRef.current.find((n) => n.id === connection.target);

    if (srcNode && connection.sourceHandle) {
      const pad = findPadForHandle(srcNode.data.elementInfo.outputPads ?? [], connection.sourceHandle);
      if (pad && isRequestPad(pad as Igs_pad_info)) bumpInstancePad(connection.source!, pad.name ?? "");
    }
    if (tgtNode && connection.targetHandle) {
      const pad = findPadForHandle(tgtNode.data.elementInfo.inputPads ?? [], connection.targetHandle);
      if (pad && isRequestPad(pad as Igs_pad_info)) bumpInstancePad(connection.target!, pad.name ?? "");
    }
  }, [setEdges, bumpInstancePad]);

  const onConnect = useCallback((connection: Connection) => {
    const srcNode = nodesRef.current.find((n) => n.id === connection.source);
    const tgtNode = nodesRef.current.find((n) => n.id === connection.target);

    if (!srcNode || !tgtNode) { commitConnection(connection); return; }

    const srcPad = findPadForHandle(srcNode.data.elementInfo.outputPads ?? [], connection.sourceHandle ?? "");
    const tgtPad = findPadForHandle(tgtNode.data.elementInfo.inputPads ?? [], connection.targetHandle ?? "");

    const srcCaps = (srcPad as Igs_pad_info | undefined)?.caps ?? [];
    const tgtCaps = (tgtPad as Igs_pad_info | undefined)?.caps ?? [];

    if (capsAreCompatible(srcCaps, tgtCaps)) { commitConnection(connection); return; }

    const srcType = getCapMediaType(srcCaps);
    const tgtType = getCapMediaType(tgtCaps);
    const suggestions =
      srcType === tgtType
        ? srcType === "video" ? ["videoconvert", "videoscale", "videorate"]
        : srcType === "audio" ? ["audioconvert", "audioresample"]
        : []
      : [];

    setPendingConn({
      connection,
      reason: `${srcCaps[0]?.name ?? "unknown"} → ${tgtCaps[0]?.name ?? "unknown"}`,
      suggestions,
    });
  }, [commitConnection]);

  const insertConverter = useCallback((name: string) => {
    if (!pendingConn) return;
    const { connection } = pendingConn;
    const srcNode = nodesRef.current.find((n) => n.id === connection.source);
    const tgtNode = nodesRef.current.find((n) => n.id === connection.target);
    if (!srcNode || !tgtNode) { setPendingConn(null); return; }

    const pos = {
      x: (srcNode.position.x + tgtNode.position.x) / 2,
      y: (srcNode.position.y + tgtNode.position.y) / 2,
    };
    const conv = createFlowNode(makeConverterElement(name), pos);

    setNodes((nds) => [...nds, conv]);
    setEdges((cur) => {
      const e1 = addEdge({ source: connection.source!, target: conv.id, sourceHandle: connection.sourceHandle, targetHandle: null, animated: true }, cur);
      return addEdge({ source: conv.id, target: connection.target!, sourceHandle: null, targetHandle: connection.targetHandle, animated: true }, e1);
    });
    setPendingConn(null);
  }, [pendingConn, setNodes, setEdges]);

  const editorContext = useMemo<EditorContext>(() => ({
    addGsNode: (element: GsElementInfo) => {
      const index = nextOffsetRef.current++;
      const position = reactFlow.screenToFlowPosition({
        x: 420 + (index % 4) * 40,
        y: 160 + Math.floor(index / 4) * 40,
      });
      setNodes((cur) => [...cur, createFlowNode(element, position)]);
      requestAnimationFrame(() => { void reactFlow.fitView({ padding: 0.2, duration: 250 }); });
    },
    loadPreset: (specs: PresetNodeSpec[], edgePairs: Array<[number, number]>) => {
      const newNodes = specs.map((spec) => {
        const node = createFlowNode(spec.element, spec.position);
        if (spec.properties) node.data.properties = spec.properties;
        return node;
      });
      const newEdges: Edge[] = edgePairs.map(([si, ti]) => {
        const srcPads = newNodes[si].data.elementInfo.outputPads ?? [];
        const tgtPads = newNodes[ti].data.elementInfo.inputPads ?? [];
        const srcHandle = firstPadId(srcPads);
        const tgtHandle = firstPadId(tgtPads);
        return {
          id: crypto.randomUUID(),
          source: newNodes[si].id,
          target: newNodes[ti].id,
          sourceHandle: srcHandle,
          targetHandle: tgtHandle,
          animated: true,
        };
      });
      setNodes((cur) => [...cur, ...newNodes]);
      setEdges((cur) => [...cur, ...newEdges]);
      requestAnimationFrame(() => { void reactFlow.fitView({ padding: 0.2, duration: 250 }); });
    },
    generatePipeline: () => buildPipeline(nodesRef.current, edgesRef.current),
    clear: () => { setNodes([]); setEdges([]); },
  }), [reactFlow, setEdges, setNodes]);

  useEffect(() => {
    onReady(editorContext);
    return () => { onReady(null); };
  }, [editorContext, onReady]);

  useEffect(() => {
    if (nodes.length > 0) {
      requestAnimationFrame(() => { void reactFlow.fitView({ padding: 0.2, duration: 250 }); });
    }
  }, [nodes.length, reactFlow]);

  return (
    <div className="editor-shell">
      <ReactFlow
        colorMode="dark"
        nodes={nodes}
        edges={edges}
        nodeTypes={nodeTypes}
        onNodesChange={onNodesChange}
        onEdgesChange={onEdgesChange}
        onConnect={onConnect}
        fitView
        deleteKeyCode={["Backspace", "Delete"]}
        connectionMode={ConnectionMode.Strict}
        proOptions={{ hideAttribution: true }}
        className="editor-flow"
      >
        <Background gap={24} size={1.5} color="rgba(148, 163, 184, 0.12)" />
        <MiniMap pannable zoomable />
        <Controls />
      </ReactFlow>

      {pendingConn && (
        <div className="converter-dialog-backdrop" onClick={() => setPendingConn(null)}>
          <div className="converter-dialog" onClick={(e) => e.stopPropagation()}>
            <div className="converter-dialog__title">Incompatible Caps</div>
            <div className="converter-dialog__reason">{pendingConn.reason}</div>
            {pendingConn.suggestions.length > 0 && (
              <>
                <div className="converter-dialog__label">Insert converter</div>
                <div className="converter-dialog__suggestions">
                  {pendingConn.suggestions.map((s) => (
                    <button key={s} className="converter-dialog__suggestion" onClick={() => insertConverter(s)}>
                      {s}
                    </button>
                  ))}
                </div>
              </>
            )}
            <div className="converter-dialog__actions">
              <button
                className="converter-dialog__connect-anyway"
                onClick={() => { commitConnection(pendingConn.connection); setPendingConn(null); }}
              >
                Connect anyway
              </button>
              <button className="converter-dialog__cancel" onClick={() => setPendingConn(null)}>
                Cancel
              </button>
            </div>
          </div>
        </div>
      )}
    </div>
  );
}

export function Editor({ onReady }: EditorProps) {
  return (
    <ReactFlowProvider>
      <FlowCanvas onReady={onReady} />
    </ReactFlowProvider>
  );
}
