import { useCallback, useEffect, useState } from "react";
import "./App.css";
import { useScan } from "./hooks/useScan";
import { getTreeNode, type TreeNodeChild } from "./services/diskscan";
import { isHiddenName } from "./lib/entries";
import EntryView from "./components/EntryView";
import Treemap from "./components/Treemap";
import Breadcrumb, { type BreadcrumbEntry } from "./components/Breadcrumb";
import ScanStatusBar from "./components/ScanStatusBar";
import SearchBar from "./components/SearchBar";
import Sidebar from "./components/Sidebar";
import ColorSchemeSelector from "./components/ColorSchemeSelector";
import type { ColorSchemeId } from "./lib/colorSchemes";

function basename(path: string): string {
  const trimmed = path.replace(/\/+$/, "");
  const idx = trimmed.lastIndexOf("/");
  return idx >= 0 ? trimmed.slice(idx + 1) || trimmed : trimmed;
}

export default function App() {
  const { scanning, scanError, refreshTick, begin } = useScan();

  const [rootPath, setRootPath] = useState<string | null>(null);
  const [trail, setTrail] = useState<BreadcrumbEntry[]>([]);
  const [currentNodeId, setCurrentNodeId] = useState(0);
  const [currentChildren, setCurrentChildren] = useState<TreeNodeChild[]>([]);
  const [treeError, setTreeError] = useState<string | null>(null);
  const [hideHidden, setHideHidden] = useState(false);
  const [zoomTargetNodeId, setZoomTargetNodeId] = useState<number | null>(null);
  const [showSidebar, setShowSidebar] = useState(true);
  const [colorScheme, setColorScheme] = useState<ColorSchemeId>(() => {
    try {
      const saved = localStorage.getItem("aerogel:diskspace:colorscheme");
      if (
        saved === "monochrome" ||
        saved === "category" ||
        saved === "ocean" ||
        saved === "sunset" ||
        saved === "neon" ||
        saved === "forest"
      ) {
        return saved;
      }
    } catch (_) {}
    return "monochrome";
  });

  const handleColorSchemeChange = useCallback((newScheme: ColorSchemeId) => {
    setColorScheme(newScheme);
    try {
      localStorage.setItem("aerogel:diskspace:colorscheme", newScheme);
    } catch (_) {}
  }, []);

  const handleScanRequested = useCallback(
    (path: string) => {
      begin(path);
      setRootPath(path);
      setTrail([{ nodeId: 0, name: basename(path) || path }]);
      setCurrentNodeId(0);
      setCurrentChildren([]);
      setTreeError(null);
      setZoomTargetNodeId(null);
    },
    [begin],
  );

  useEffect(() => {
    if (rootPath === null) return;
    let cancelled = false;
    getTreeNode(currentNodeId).then((res) => {
      if (cancelled) return;
      if (!res.ok) {
        setTreeError(res.error || "Failed to load folder contents");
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
    setZoomTargetNodeId(null);
  }, []);

  const handleBreadcrumbJump = useCallback(
    (index: number) => {
      setTrail((t) => {
        const next = t.slice(0, index + 1);
        setCurrentNodeId(next[next.length - 1].nodeId);
        return next;
      });
      setZoomTargetNodeId(null);
    },
    [],
  );

  const handleNewScan = useCallback(() => {
    setRootPath(null);
    setTrail([]);
    setCurrentNodeId(0);
    setCurrentChildren([]);
    setZoomTargetNodeId(null);
  }, []);

  const handleZoomToChild = useCallback((child: TreeNodeChild) => {
    setZoomTargetNodeId(child.nodeId);
  }, []);

  const visibleCount = currentChildren.filter((c) => {
    if (hideHidden && !c.isAggregate && isHiddenName(c.name)) return false;
    return true;
  }).length;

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
        <div className="toolbar__left">
          <button
            className={`toolbar__sidebar-btn ${showSidebar ? "toolbar__sidebar-btn--active" : ""}`}
            onClick={() => setShowSidebar((s) => !s)}
            title={showSidebar ? "Hide file tree sidebar" : "Show file tree sidebar"}
            aria-label="Toggle file tree sidebar"
          >
            <svg viewBox="0 0 16 16" fill="currentColor" className="toolbar__sidebar-icon">
              <path d="M1.5 2.5A1 1 0 0 1 2.5 1.5h11a1 1 0 0 1 1 1v11a1 1 0 0 1-1 1h-11a1 1 0 0 1-1-1v-11zm5 0v11h7a.5.5 0 0 0 .5-.5v-10a.5.5 0 0 0-.5-.5h-7zm-1 0h-3a.5.5 0 0 0-.5.5v10a.5.5 0 0 0 .5.5h3v-11z" />
            </svg>
            <span>Tree</span>
          </button>
          <Breadcrumb trail={trail} onJump={handleBreadcrumbJump} />
        </div>

        <div className="toolbar__right">
          <SearchBar children={currentChildren} onZoomToChild={handleZoomToChild} />
          <ColorSchemeSelector value={colorScheme} onChange={handleColorSchemeChange} />
          <label className="toolbar__toggle" title="Hide dot-prefixed files and folders at every level">
            <input
              type="checkbox"
              checked={hideHidden}
              onChange={(e) => setHideHidden(e.target.checked)}
            />
            <span>Hide hidden</span>
          </label>
          <button className="toolbar__new-scan" onClick={handleNewScan}>
            New Scan
          </button>
        </div>
      </div>

      {scanning && (
        <ScanStatusBar
          path={rootPath}
          itemsCount={currentChildren.length}
          totalSize={currentChildren.reduce((sum, c) => sum + (c.size || 0), 0)}
        />
      )}
      {scanError && <div className="app-error">{scanError}</div>}
      {treeError && <div className="app-error">{treeError}</div>}

      <div className="app-main-layout">
        {showSidebar && (
          <Sidebar
            rootPath={rootPath}
            currentNodeId={currentNodeId}
            trail={trail}
            refreshTick={refreshTick}
            hideHidden={hideHidden}
            onSelectFolder={(nodeId, newTrail) => {
              setCurrentNodeId(nodeId);
              setTrail(newTrail);
              setZoomTargetNodeId(null);
            }}
            onSelectFile={(child, parentTrail) => {
              if (parentTrail.length > 0) {
                const parentNode = parentTrail[parentTrail.length - 1];
                setCurrentNodeId(parentNode.nodeId);
                setTrail(parentTrail);
              }
              setZoomTargetNodeId(child.nodeId);
            }}
            onClose={() => setShowSidebar(false)}
          />
        )}

        <div className="app-treemap-column">
          <Treemap
            key={currentNodeId}
            nodeChildren={currentChildren}
            rootNodeId={currentNodeId}
            hideHidden={hideHidden}
            colorScheme={colorScheme}
            refreshTick={refreshTick}
            scanning={scanning}
            zoomTargetNodeId={zoomTargetNodeId}
            onDrillDown={handleDrillDown}
          />

          {!scanning && visibleCount === 0 && !treeError && (
            <div className="app-empty-state">
              {currentChildren.length === 0 ? "This folder has no files." : "Everything here is filtered out."}
            </div>
          )}
        </div>
      </div>
    </div>
  );
}
