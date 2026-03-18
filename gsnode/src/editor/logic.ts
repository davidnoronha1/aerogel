import { type Edge, type Node, type XYPosition } from "@xyflow/react";
import { type gs_element_info as GsElementInfo } from "../proto/types";
export type NodeProperty = {
  key: string;
  value: string;
};

export type FlowNodeData = {
  elementInfo: GsElementInfo;
  properties: NodeProperty[];
};

export type FlowNode = Node<FlowNodeData, "gstreamer">;

export interface EditorContext {
  addGsNode: (element: GsElementInfo) => void;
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
    },
  };
}

function getElementString(node: FlowNode, nameOverride?: string): string {
  let elementStr = node.data.elementInfo.name || "";

  if (nameOverride) {
    elementStr += ` name=${nameOverride}`;
  }

  if (node.data.properties.length > 0) {
    const propStrings = node.data.properties.map((property: NodeProperty) => `${property.key}=${property.value}`);
    elementStr += ` ${propStrings.join(" ")}`;
  }

  return elementStr;
}

function sortNodes(nodes: FlowNode[]): FlowNode[] {
  return [...nodes].sort((a, b) => {
    if (a.position.x !== b.position.x) {
      return a.position.x - b.position.x;
    }

    return a.position.y - b.position.y;
  });
}

export function buildPipeline(nodes: FlowNode[], edges: Edge[]): string {
  if (nodes.length === 0) {
    return "";
  }

  const orderedNodes = sortNodes(nodes);
  const nodeMap = new Map(orderedNodes.map((node) => [node.id, node]));

  const buildBranch = (startNode: FlowNode, visited: Set<string>): string => {
    const branch: string[] = [];
    let currentNode: FlowNode | undefined = startNode;

    while (currentNode && !visited.has(currentNode.id)) {
      const currentNodeId = currentNode.id;
      visited.add(currentNodeId);

      const outConnections = edges.filter((edge) => edge.source === currentNodeId);
      const isTee = currentNode.data.elementInfo.name === "tee";

      if (isTee && outConnections.length > 1) {
        const teeName = `t${currentNode.id.replace(/-/g, "")}`;
        branch.push(getElementString(currentNode, teeName));

        const branches: string[] = [];

        for (const connection of outConnections) {
          const nextNode = nodeMap.get(connection.target);

          if (!nextNode) {
            continue;
          }

          const padName = connection.sourceHandle || "src_0";
          const subbranch = buildBranch(nextNode, new Set(visited));

          if (subbranch) {
            branches.push(`${teeName}.${padName} ! queue ! ${subbranch}`);
          }
        }

        return `${branch.join(" ! ")} ${branches.join(" ")}`.trim();
      }

      branch.push(getElementString(currentNode));

      if (outConnections.length === 0) {
        break;
      }

      const [nextConnection] = outConnections.sort((a, b) => {
        const aIndex = orderedNodes.findIndex((node) => node.id === a.target);
        const bIndex = orderedNodes.findIndex((node) => node.id === b.target);
        return aIndex - bIndex;
      });

      currentNode = nodeMap.get(nextConnection.target);
    }

    return branch.join(" ! ");
  };

  const sourceNodes = orderedNodes.filter((node) => !edges.some((edge) => edge.target === node.id));

  if (sourceNodes.length === 0) {
    return "Error: No source node found.";
  }

  if (sourceNodes.length > 1) {
    console.warn("Multiple source nodes found, using the left-most one.");
  }

  return buildBranch(sourceNodes[0], new Set<string>());
}
