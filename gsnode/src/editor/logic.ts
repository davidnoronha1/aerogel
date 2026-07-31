import { type Edge, type Node, type XYPosition } from "@xyflow/react";
import { type gs_element_info as GsElementInfo, type Igs_capability, type Igs_pad_info } from "../proto/types";

export type NodeProperty = {
  key: string;
  value: string;
};

export type FlowNodeData = {
  elementInfo: GsElementInfo;
  properties: NodeProperty[];
  instancePads: Record<string, number>; // template pad name → number of instances created
};

export type FlowNode = Node<FlowNodeData, "gstreamer">;

export interface PresetNodeSpec {
  element: GsElementInfo;
  properties?: NodeProperty[];
  position: XYPosition;
}

export interface EditorContext {
  addGsNode: (element: GsElementInfo) => void;
  loadPreset: (nodes: PresetNodeSpec[], edges: Array<[number, number]>) => void;
  generatePipeline: () => string;
  clear: () => void;
}

export function createFlowNode(element: GsElementInfo, position: XYPosition): FlowNode {
  return {
    id: crypto.randomUUID(),
    type: "gstreamer",
    position,
    data: {
      elementInfo: element,
      properties: [],
      instancePads: {},
    },
  };
}

// ── Cap compatibility ─────────────────────────────────────────────────────────

export function getCapMediaType(caps: Igs_capability[] | null | undefined): string | null {
  if (!caps || caps.length === 0) return null;
  const name = caps[0].name;
  if (!name) return null;
  return name.split("/")[0]; // "video/x-raw" → "video"
}

export function capsAreCompatible(
  srcCaps: Igs_capability[] | null | undefined,
  sinkCaps: Igs_capability[] | null | undefined,
): boolean {
  const srcType = getCapMediaType(srcCaps);
  const sinkType = getCapMediaType(sinkCaps);
  // Either side is ANY (empty caps) → compatible
  if (!srcType || !sinkType) return true;
  return srcType === sinkType;
}

// ── Pad utilities ─────────────────────────────────────────────────────────────

export function isRequestPad(pad: Pick<Igs_pad_info, "name" | "presence">): boolean {
  return pad.presence === "request" || (pad.name ?? "").includes("%");
}

export function instantiatePadId(templateName: string, index: number): string {
  return templateName.replace(/%[ud]/, String(index));
}

export function findPadForHandle(pads: Igs_pad_info[], handleId: string): Igs_pad_info | undefined {
  const exact = pads.find((p) => p.name === handleId);
  if (exact) return exact;
  // template match: "src_0" → "src_%u"
  const templateId = handleId.replace(/_\d+$/, "_%u");
  return pads.find((p) => p.name === templateId);
}

// ── Element string ────────────────────────────────────────────────────────────

function getElementString(node: FlowNode, nameOverride?: string): string {
  let s = node.data.elementInfo.name || "";
  if (nameOverride) s += ` name=${nameOverride}`;
  if (node.data.properties.length > 0) {
    s += " " + node.data.properties.map((p) => `${p.key}=${p.value}`).join(" ");
  }
  return s;
}

function sortNodes(nodes: FlowNode[]): FlowNode[] {
  return [...nodes].sort((a, b) =>
    a.position.x !== b.position.x ? a.position.x - b.position.x : a.position.y - b.position.y,
  );
}

// ── Pipeline builder ──────────────────────────────────────────────────────────

export function buildPipeline(nodes: FlowNode[], edges: Edge[]): string {
  if (nodes.length === 0) return "";

  const orderedNodes = sortNodes(nodes);
  const nodeMap = new Map(orderedNodes.map((n) => [n.id, n]));

  const buildBranch = (startNode: FlowNode, visited: Set<string>): string => {
    const branch: string[] = [];
    let current: FlowNode | undefined = startNode;

    while (current && !visited.has(current.id)) {
      const currentId = current.id;
      visited.add(currentId);

      const outEdges = edges.filter((e) => e.source === currentId);

      if (outEdges.length > 1) {
        const elemName = `e${current.id.replace(/-/g, "").slice(0, 8)}`;
        const isTee = current.data.elementInfo.name === "tee";
        branch.push(getElementString(current, elemName));

        const subBranches = outEdges.map((edge) => {
          const next = nodeMap.get(edge.target);
          if (!next) return null;
          const padName = edge.sourceHandle || "src_0";
          const sub = buildBranch(next, new Set(visited));
          if (!sub) return null;
          const mid = isTee ? "queue ! " : "";
          return `${elemName}.${padName} ! ${mid}${sub}`;
        }).filter(Boolean);

        return `${branch.join(" ! ")} ${subBranches.join("  ")}`.trim();
      }

      branch.push(getElementString(current));
      if (outEdges.length === 0) break;

      const [next] = outEdges.sort((a, b) => {
        return orderedNodes.findIndex((n) => n.id === a.target) -
               orderedNodes.findIndex((n) => n.id === b.target);
      });
      current = nodeMap.get(next.target);
    }

    return branch.join(" ! ");
  };

  const sourceNodes = orderedNodes.filter((n) => !edges.some((e) => e.target === n.id));
  if (sourceNodes.length === 0) return "Error: No source node found.";

  return sourceNodes
    .map((n) => buildBranch(n, new Set<string>()))
    .filter(Boolean)
    .join("  ");
}
