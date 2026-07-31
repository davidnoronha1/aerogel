import { useCallback, useEffect, useState } from "react";
import "./App.css";
import { useScan } from "./hooks/useScan";
import { getTreeNode, type TreeNodeChild } from "./services/diskscan";
import EntryView from "./components/EntryView";
import Treemap from "./components/Treemap";
import Breadcrumb, { type BreadcrumbEntry } from "./components/Breadcrumb";
import Toolbar from "./components/Toolbar";
import ScanStatusBar from "./components/ScanStatusBar";

function basename(path: string): string {
  const trimmed = path.replace(/\/+$/, "");
  const idx = trimmed.lastIndexOf("/");
  return idx >= 0 ? trimmed.slice(idx + 1) || trimmed : trimmed;
}

export default function App() {
  const { progress, scanning, scanError, refreshTick, begin } = useScan();

  const [rootPath, setRootPath] = useState<string | null>(null);
  const [trail, setTrail] = useState<BreadcrumbEntry[]>([]);
  const [currentNodeId, setCurrentNodeId] = useState(0);
  const [currentChildren, setCurrentChildren] = useState<TreeNodeChild[]>([]);
  const [treeError, setTreeError] = useState<string | null>(null);
  const [hovered, setHovered] = useState<TreeNodeChild | null>(null);

  const handleScanRequested = useCallback(
    async (path: string) => {
      const ok = await begin(path);
      if (!ok) return;
      setRootPath(path);
      setTrail([{ nodeId: 0, name: basename(path) || path }]);
      setCurrentNodeId(0);
      setCurrentChildren([]);
      setTreeError(null);
    },
    [begin],
  );

  // Refetch the currently-visible node's children whenever the scan reports progress
  // (refreshTick, bounded to the active-scan window) or the user navigates the treemap.
  useEffect(() => {
    if (rootPath === null) return;
    let cancelled = false;
    getTreeNode(currentNodeId).then((res) => {
      if (cancelled) return;
      if (!res.ok) {
        setTreeError(res.error || "Failed to load folder contents");
        return;
      }
      setTreeError(null);
      setCurrentChildren(res.children);
    });
    return () => {
      cancelled = true;
    };
  }, [rootPath, currentNodeId, refreshTick]);

  const handleDrillDown = useCallback((nodeId: number, name: string) => {
    setCurrentNodeId(nodeId);
    setTrail((t) => [...t, { nodeId, name }]);
  }, []);

  const handleBreadcrumbJump = useCallback(
    (index: number) => {
      setTrail((t) => {
        const next = t.slice(0, index + 1);
        setCurrentNodeId(next[next.length - 1].nodeId);
        return next;
      });
    },
    [],
  );

  const handleTrashed = useCallback((nodeId: number) => {
    // The native scan tree is immutable for the rest of the session (v1 doesn't
    // re-scan) — reflect the deletion by dropping it from the current view locally.
    setCurrentChildren((children) => children.filter((c) => c.nodeId !== nodeId));
  }, []);

  const handleNewScan = useCallback(() => {
    setRootPath(null);
    setTrail([]);
    setCurrentNodeId(0);
    setCurrentChildren([]);
  }, []);

  if (rootPath === null) {
    return (
      <div className="app-container">
        <EntryView onScan={handleScanRequested} />
      </div>
    );
  }

  return (
    <div className="app-container">
      <div className="toolbar">
        <Breadcrumb trail={trail} onJump={handleBreadcrumbJump} />
        <Toolbar hovered={hovered} onTrashed={handleTrashed} />
        <button className="toolbar__new-scan" onClick={handleNewScan}>
          New Scan
        </button>
      </div>

      {progress && !progress.done && <ScanStatusBar progress={progress} />}
      {scanError && <div className="app-error">{scanError}</div>}
      {treeError && <div className="app-error">{treeError}</div>}

      <div className="app-treemap-column">
        <Treemap nodeChildren={currentChildren} onDrillDown={handleDrillDown} onHoverChange={setHovered} />
      </div>

      {!scanning && currentChildren.length === 0 && !treeError && (
        <div className="app-empty-state">This folder has no files.</div>
      )}
    </div>
  );
}
