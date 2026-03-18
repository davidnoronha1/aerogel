import { useEffect, useMemo, useRef } from "react";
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
  createFlowNode,
  type EditorContext,
  type FlowNode,
} from "./logic";
import { type gs_element_info as GsElementInfo } from "../proto/types";

interface EditorProps {
  onReady: (context: EditorContext | null) => void;
}

const nodeTypes: NodeTypes = {
  gstreamer: GStreamerFlowNode,
};

function FlowCanvas({ onReady }: EditorProps) {
  const [nodes, setNodes, onNodesChangeBase] = useNodesState<FlowNode>([]);
  const [edges, setEdges, onEdgesChangeBase] = useEdgesState<Edge>([]);
  const nodesRef = useRef(nodes);
  const edgesRef = useRef(edges);
  const nextOffsetRef = useRef(0);
  const reactFlow = useReactFlow<FlowNode, Edge>();

  useEffect(() => {
    nodesRef.current = nodes;
  }, [nodes]);

  useEffect(() => {
    edgesRef.current = edges;
  }, [edges]);

  const onNodesChange = (changes: NodeChange<FlowNode>[]) => {
    onNodesChangeBase(changes);
  };

  const onEdgesChange = (changes: EdgeChange<Edge>[]) => {
    onEdgesChangeBase(changes);
  };

  const editorContext = useMemo<EditorContext>(() => ({
    addGsNode: (element: GsElementInfo) => {
      const index = nextOffsetRef.current++;
      const position = reactFlow.screenToFlowPosition({
        x: 420 + (index % 4) * 40,
        y: 160 + Math.floor(index / 4) * 40,
      });

      setNodes((current: FlowNode[]) => [...current, createFlowNode(element, position)]);

      requestAnimationFrame(() => {
        void reactFlow.fitView({ padding: 0.2, duration: 250 });
      });
    },
    generatePipeline: () => buildPipeline(nodesRef.current, edgesRef.current),
    clear: () => {
      setNodes([]);
      setEdges([]);
    },
  }), [reactFlow, setEdges, setNodes]);

  useEffect(() => {
    onReady(editorContext);

    return () => {
      onReady(null);
    };
  }, [editorContext, onReady]);

  const onConnect = (connection: Connection) => {
    setEdges((current: Edge[]) => addEdge({ ...connection, animated: true }, current));
  };

  useEffect(() => {
    if (nodes.length > 0) {
      requestAnimationFrame(() => {
        void reactFlow.fitView({ padding: 0.2, duration: 250 });
      });
    }
  }, [nodes.length, reactFlow]);

  return (
    <div className="editor-shell">
      <ReactFlow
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
        <Background gap={20} size={1} />
        <MiniMap pannable zoomable />
        <Controls />
      </ReactFlow>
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