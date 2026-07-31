import {
  start_scan_request,
  scan_ack,
  scan_progress,
  get_tree_node_request,
  tree_node_children,
  get_node_path_request,
  node_path_result,
  path_request,
  op_result,
  pick_folder_result,
} from "../proto/types";

declare global {
  interface Window {
    "🦆": {
      callFn(name: string, params?: Uint8Array): Promise<Uint8Array>;
    };
  }
}

// A plain (non-protobuf-class) shape with size/nodeId normalized to `number` —
// uint64 fields decode as `number | Long` in the generated types, but this app
// never bundles the `long` package, so protobufjs's own fallback already hands
// back plain numbers at runtime (see proto/types.js's `$util.Long ? ... : 0`
// branch); coercing here just makes that guarantee visible to the type system.
export interface TreeNodeChild {
  nodeId: number;
  name: string;
  size: number;
  isDir: boolean;
  isSymlink: boolean;
  complete: boolean;
  isAggregate: boolean;
}

// The native glue's unpack-failure path sets outputDataSize to 0 and leaves
// outputData uninitialized (see native/src/native.h's AEROGEL_EXPORT macro) —
// every caller must check for that before handing the buffer to .decode().
function assertNonEmpty(name: string, response: Uint8Array): void {
  if (!response || response.length === 0) {
    throw new Error(`Native call '${name}' returned no data (bad input or native-side error)`);
  }
}

async function call(name: string, params?: Uint8Array): Promise<Uint8Array> {
  const response = await window["🦆"].callFn(name, params);
  assertNonEmpty(name, response);
  return response;
}

export async function startScan(path: string): Promise<{ ok: boolean; error: string; rootNodeId: number }> {
  const request = start_scan_request.create({ path });
  const requestData = start_scan_request.encode(request).finish();
  const response = await call("start_scan", requestData);
  const result = scan_ack.decode(response);
  return { ok: result.ok, error: result.error || "", rootNodeId: result.rootNodeId || 0 };
}

export async function scanStep(): Promise<{
  done: boolean;
  filesScanned: number;
  dirsScanned: number;
  bytesScanned: number;
  currentPath: string;
}> {
  const response = await call("scan_step");
  const result = scan_progress.decode(response);
  return {
    done: result.done,
    filesScanned: result.filesScanned || 0,
    dirsScanned: result.dirsScanned || 0,
    bytesScanned: Number(result.bytesScanned || 0),
    currentPath: result.currentPath || "",
  };
}

export async function getTreeNode(nodeId: number): Promise<{
  ok: boolean;
  error: string;
  children: TreeNodeChild[];
  totalChildCount: number;
}> {
  const request = get_tree_node_request.create({ nodeId });
  const requestData = get_tree_node_request.encode(request).finish();
  const response = await call("get_tree_node", requestData);
  const result = tree_node_children.decode(response);
  return {
    ok: result.ok,
    error: result.error || "",
    children: (result.children || []).map((c) => ({
      nodeId: c.nodeId || 0,
      name: c.name || "",
      size: Number(c.size || 0),
      isDir: !!c.isDir,
      isSymlink: !!c.isSymlink,
      complete: !!c.complete,
      isAggregate: !!c.isAggregate,
    })),
    totalChildCount: result.totalChildCount || 0,
  };
}

export async function getNodePath(nodeId: number): Promise<{ ok: boolean; path: string }> {
  const request = get_node_path_request.create({ nodeId });
  const requestData = get_node_path_request.encode(request).finish();
  const response = await call("get_node_path", requestData);
  const result = node_path_result.decode(response);
  return { ok: result.ok, path: result.path || "" };
}

async function pathOp(fnName: string, path: string): Promise<{ ok: boolean; error: string }> {
  const request = path_request.create({ path });
  const requestData = path_request.encode(request).finish();
  const response = await call(fnName, requestData);
  const result = op_result.decode(response);
  return { ok: result.ok, error: result.error || "" };
}

export const revealInFileManager = (path: string) => pathOp("reveal_in_file_manager", path);
export const moveToTrash = (path: string) => pathOp("move_to_trash", path);
export const openWithDefaultApp = (path: string) => pathOp("open_with_default_app", path);

export type PickFolderStatus = "OK" | "CANCELLED" | "UNAVAILABLE" | "ERROR";

export async function pickFolder(): Promise<{ status: PickFolderStatus; path: string; error: string }> {
  const response = await call("pick_folder");
  const result = pick_folder_result.decode(response);
  const status = pick_folder_result.status[result.result] as PickFolderStatus;
  return { status, path: result.path || "", error: result.error || "" };
}

// Sentinel node id for the synthetic "N smaller items" aggregate row — must never
// be treated as a real node (it's not 0/root, and get_node_path rejects it cleanly).
export const AGGREGATE_NODE_ID = 0xffffffff;
