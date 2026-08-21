// Native call surface.
//
// There is no generated code here any more: no app.proto, no protoc-c, no
// protobufjs static module. The native library publishes its message layout at
// load time (see native/src/schema.h and runtime/aerogel.h) and the browser
// runtime compiles accessors from it at handshake. `call()` returns a lazy view
// over the reply buffer — fields are read straight out of the ArrayBuffer when
// touched, with no decode pass.

/** A field view over an arena message: camelCase getters, read on access.
 *  Genuinely untyped at compile time — the field set comes from the descriptor
 *  the native library publishes at runtime, not from anything TypeScript sees. */
// eslint-disable-next-line @typescript-eslint/no-explicit-any
type MessageView = Record<string, any>;

declare global {
  interface Window {
    "🦆": {
      /** Schema-driven call: writes an arena request, resolves to a view over the reply. */
      call(name: string, input?: Record<string, unknown>): Promise<MessageView>;
      /** Raw byte layer, for libraries that bring their own encoding. */
      callFn(name: string, params?: Uint8Array): Promise<Uint8Array>;
      ready: Promise<unknown>;
    };
  }
}

const duck = () => window["🦆"];

export interface TreeNodeChild {
  nodeId: number;
  name: string;
  size: number;
  isDir: boolean;
  isSymlink: boolean;
  complete: boolean;
  isAggregate: boolean;
}

// start_scan is declared AEROGEL_EXPORT_ASYNC (see native/src/exported.h): the native side
// spawns a background thread and this promise doesn't resolve until that thread finishes the
// whole walk — there is no separate "started" step and nothing to poll. See useScan.ts for
// how the UI still gets live incremental updates in the meantime (by refetching the tree
// itself, not by polling scan progress).
export async function scanDirectory(path: string): Promise<{
  ok: boolean;
  filesScanned: number;
  dirsScanned: number;
  bytesScanned: number;
  rootNodeId: number;
}> {
  const r = await duck().call("start_scan", { path });
  return {
    ok: r.ok,
    filesScanned: r.filesScanned,
    dirsScanned: r.dirsScanned,
    bytesScanned: r.bytesScanned,
    rootNodeId: r.rootNodeId,
  };
}

export async function getTreeNode(nodeId: number): Promise<{
  ok: boolean;
  error: string;
  children: TreeNodeChild[];
  totalChildCount: number;
}> {
  const r = await duck().call("get_tree_node", { nodeId });
  // Materialised into plain objects because App.tsx keeps these in React state
  // and filters them. For a hot path that only needs one or two fields, the view
  // itself can be walked directly (`r.children.at(i).size`) with no allocation.
  return {
    ok: r.ok,
    error: r.error,
    children: r.ok ? r.children.map((c: MessageView) => ({
      nodeId: c.nodeId,
      name: c.name,
      size: c.size,
      isDir: c.isDir,
      isSymlink: c.isSymlink,
      complete: c.complete,
      isAggregate: c.isAggregate,
    })) : [],
    totalChildCount: r.totalChildCount,
  };
}

export async function getNodePath(nodeId: number): Promise<{ ok: boolean; path: string }> {
  const r = await duck().call("get_node_path", { nodeId });
  return { ok: r.ok, path: r.path };
}

async function pathOp(fnName: string, path: string): Promise<{ ok: boolean; error: string }> {
  const r = await duck().call(fnName, { path });
  return { ok: r.ok, error: r.error };
}

export const revealInFileManager = (path: string) => pathOp("reveal_in_file_manager", path);
export const moveToTrash = (path: string) => pathOp("move_to_trash", path);
export const openWithDefaultApp = (path: string) => pathOp("open_with_default_app", path);

export type PickFolderStatus = "OK" | "CANCELLED" | "UNAVAILABLE" | "ERROR";

// Mirrors the status values in native/src/schema.h.
const PICK_FOLDER_STATUS: PickFolderStatus[] = ["OK", "CANCELLED", "UNAVAILABLE", "ERROR"];

export async function pickFolder(): Promise<{ status: PickFolderStatus; path: string; error: string }> {
  const r = await duck().call("pick_folder");
  return { status: PICK_FOLDER_STATUS[r.result] ?? "ERROR", path: r.path, error: r.error };
}

// Sentinel node id for the synthetic "N smaller items" aggregate row — must never
// be treated as a real node (it's not 0/root, and get_node_path rejects it cleanly).
export const AGGREGATE_NODE_ID = 0xffffffff;
