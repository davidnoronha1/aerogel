import { useCallback, useEffect, useState } from "react";
import "./App.css";
import { useScan } from "./hooks/useScan";
import { getTreeNode, type TreeNodeChild } from "./services/diskscan";
import { isHiddenName } from "./lib/entries";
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
  // Off by default: on a home directory the dot-folders (.cache, .local, .mozilla)
  // are frequently most of the usage, so hiding them by default would make a
  // disk-usage tool quietly lie about where the space went.
  const [hideHidden, setHideHidden] = useState(false);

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
        // Drop the stale tiles too. Leaving the previous folder's rects on screen
        // made them still clickable, so each further click drilled into a node id
        // from a different subtree and pushed another bogus breadcrumb entry.
        setCurrentChildren([]);
        return;
      }
      setTreeError(null);
      setCurrentChildren(res.children);
    });
    return () => {
      cancelled = true;
    };
  }, [rootPath, currentNodeId, refreshTick]);

  // Confirm the folder actually loads before committing to it. Updating the trail
  // first meant a failed drill still pushed a breadcrumb entry, so the crumbs
  // drifted away from what was on screen and "back" landed somewhere unrelated.
  const handleDrillDown = useCallback(async (nodeId: number, name: string) => {
    const res = await getTreeNode(nodeId);
    if (!res.ok) {
      setTreeError(res.error || "Failed to open folder");
      return;
    }
    setTreeError(null);
    setCurrentNodeId(nodeId);
    setCurrentChildren(res.children);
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

  const visibleCount = hideHidden
    ? currentChildren.filter((c) => c.isAggregate || !isHiddenName(c.name)).length
    : currentChildren.length;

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
        <label className="toolbar__toggle" title="Hide dot-prefixed files and folders at every level">
          <input
            type="checkbox"
            checked={hideHidden}
            onChange={(e) => setHideHidden(e.target.checked)}
          />
          Hide hidden
        </label>
        <button className="toolbar__new-scan" onClick={handleNewScan}>
          New Scan
        </button>
      </div>

      {progress && !progress.done && <ScanStatusBar progress={progress} />}
      {scanError && <div className="app-error">{scanError}</div>}
      {treeError && <div className="app-error">{treeError}</div>}

      <div className="app-treemap-column">
        <Treemap
          // Remounting on navigation resets zoom/pan and the per-folder caches,
          // which is both simpler and safer than reaching in to reset them.
          key={currentNodeId}
          nodeChildren={currentChildren}
          rootNodeId={currentNodeId}
          hideHidden={hideHidden}
          onDrillDown={handleDrillDown}
          onHoverChange={setHovered}
        />
      </div>

      {!scanning && visibleCount === 0 && !treeError && (
        <div className="app-empty-state">
          {currentChildren.length === 0 ? "This folder has no files." : "Everything here is hidden."}
        </div>
      )}
    </div>
  );
}
