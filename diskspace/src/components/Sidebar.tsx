import React, { useCallback, useEffect, useRef, useState } from "react";
import { getTreeNode, openNodeWithDefaultApp, type TreeNodeChild } from "../services/diskscan";
import { humanSize } from "../lib/format";
import { isHiddenName } from "../lib/entries";
import type { BreadcrumbEntry } from "./Breadcrumb";

export interface SidebarProps {
  rootPath: string;
  currentNodeId: number;
  trail: BreadcrumbEntry[];
  refreshTick: number;
  hideHidden: boolean;
  onSelectFolder: (nodeId: number, trail: BreadcrumbEntry[]) => void;
  onSelectFile?: (child: TreeNodeChild, parentTrail: BreadcrumbEntry[]) => void;
  onHoverChange?: (child: TreeNodeChild | null) => void;
  onClose?: () => void;
}

function getFileIcon(isDir: boolean, name: string) {
  if (isDir) return null;
  const ext = name.split(".").pop()?.toLowerCase() || "";
  switch (ext) {
    case "png":
    case "jpg":
    case "jpeg":
    case "gif":
    case "webp":
    case "svg":
    case "ico":
      return "🖼️";
    case "mp4":
    case "mov":
    case "mkv":
    case "webm":
    case "avi":
      return "🎬";
    case "mp3":
    case "wav":
    case "flac":
    case "aac":
    case "ogg":
      return "🎵";
    case "zip":
    case "tar":
    case "gz":
    case "zst":
    case "7z":
    case "rar":
    case "bz2":
      return "📦";
    case "ts":
    case "tsx":
    case "js":
    case "jsx":
    case "zig":
    case "c":
    case "cpp":
    case "h":
    case "rs":
    case "go":
    case "py":
    case "json":
    case "html":
    case "css":
      return "📄";
    case "pdf":
    case "doc":
    case "docx":
    case "txt":
    case "md":
      return "📝";
    default:
      return "📄";
  }
}

interface TreeNodeItemProps {
  nodeId: number;
  name: string;
  size: number;
  isDir: boolean;
  isArchive?: boolean;
  isAggregate?: boolean;
  depth: number;
  trail: BreadcrumbEntry[];
  currentNodeId: number;
  expandedMap: Record<number, boolean>;
  childrenMap: Record<number, TreeNodeChild[]>;
  loadingMap: Record<number, boolean>;
  hideHidden: boolean;
  onToggleExpand: (nodeId: number, e: React.MouseEvent) => void;
  onFolderClick: (nodeId: number, name: string, itemTrail: BreadcrumbEntry[]) => void;
  onFileClick: (child: TreeNodeChild, parentTrail: BreadcrumbEntry[]) => void;
  onHoverChange?: (child: TreeNodeChild | null) => void;
}

function TreeNodeItem({
  nodeId,
  name,
  size,
  isDir,
  isArchive,
  isAggregate,
  depth,
  trail,
  currentNodeId,
  expandedMap,
  childrenMap,
  loadingMap,
  hideHidden,
  onToggleExpand,
  onFolderClick,
  onFileClick,
  onHoverChange,
}: TreeNodeItemProps) {
  const isContainer = isDir || !!isArchive || !!isAggregate;
  const isExpanded = !!expandedMap[nodeId];
  const isLoading = !!loadingMap[nodeId];
  const isSelected = nodeId === currentNodeId;
  const rawChildren = childrenMap[nodeId] || [];

  const visibleChildren = rawChildren
    .filter((c) => {
      if (hideHidden && !c.isAggregate && isHiddenName(c.name)) return false;
      return true;
    })
    .sort((a, b) => {
      if (a.isAggregate) return 1;
      if (b.isAggregate) return -1;
      if ((b.size || 0) !== (a.size || 0)) {
        return (b.size || 0) - (a.size || 0);
      }
      return a.name.localeCompare(b.name);
    });

  const currentTrail: BreadcrumbEntry[] = isContainer
    ? [...trail, { nodeId, name }]
    : trail;

  const handleClick = (e: React.MouseEvent) => {
    e.stopPropagation();
    if (isContainer) {
      onFolderClick(nodeId, name, currentTrail);
    } else {
      // Single click on a file: zoom into its parent folder and focus file
      onFileClick(
        {
          nodeId,
          name,
          size,
          isDir: false,
          isSymlink: false,
          complete: true,
          isAggregate: false,
          isArchive: false,
        },
        trail, // parent folder's trail
      );
    }
  };

  const handleDoubleClick = (e: React.MouseEvent) => {
    e.stopPropagation();
    if (!isContainer) {
      // Double clicking on a file opens it with default app
      openNodeWithDefaultApp(nodeId);
    }
  };

  const handleMouseEnter = () => {
    onHoverChange?.({
      nodeId,
      name,
      size,
      isDir: isContainer,
      isSymlink: false,
      complete: true,
      isAggregate: !!isAggregate,
      isArchive: !!isArchive,
    });
  };

  const handleMouseLeave = () => {
    onHoverChange?.(null);
  };

  return (
    <div className="sidebar-tree-branch">
      <div
        className={`sidebar-tree-item ${isSelected ? "sidebar-tree-item--selected" : ""} ${
          isContainer ? "sidebar-tree-item--dir" : "sidebar-tree-item--file"
        }`}
        style={{ paddingLeft: `${depth * 14 + 8}px` }}
        onClick={handleClick}
        onDoubleClick={handleDoubleClick}
        onMouseEnter={handleMouseEnter}
        onMouseLeave={handleMouseLeave}
        title={`${name} (${humanSize(size)})\n${isContainer ? "Click to open/expand" : "Click to view in parent folder, Double-click to open"}`}
      >
        <span className="sidebar-tree-item__arrow">
          {isContainer ? (
            <button
              type="button"
              className="sidebar-tree-item__toggle-btn"
              onClick={(e) => onToggleExpand(nodeId, e)}
              aria-label={isExpanded ? "Collapse" : "Expand"}
            >
              <svg
                className={`sidebar-tree-item__chevron ${isExpanded ? "sidebar-tree-item__chevron--expanded" : ""}`}
                viewBox="0 0 16 16"
                fill="currentColor"
              >
                <path d="M6.22 3.22a.75.75 0 0 1 1.06 0l4.25 4.25a.75.75 0 0 1 0 1.06l-4.25 4.25a.75.75 0 0 1-1.06-1.06L9.94 8 6.22 4.28a.75.75 0 0 1 0-1.06z" />
              </svg>
            </button>
          ) : (
            <span className="sidebar-tree-item__spacer" />
          )}
        </span>

        <span className="sidebar-tree-item__icon">
          {isArchive ? (
            <span className="sidebar-tree-item__file-emoji" title="Archive">📦</span>
          ) : (isDir || isAggregate) ? (
            <svg
              className={`sidebar-tree-item__folder-svg ${isExpanded ? "sidebar-tree-item__folder-svg--open" : ""}`}
              viewBox="0 0 16 16"
              fill="currentColor"
            >
              <path d="M1.75 2.5a.25.25 0 0 0-.25.25v10.5c0 .138.112.25.25.25h12.5a.25.25 0 0 0 .25-.25v-8.5a.25.25 0 0 0-.25-.25H7.81a1.75 1.75 0 0 1-1.237-.513L5.44 2.81A.25.25 0 0 0 5.263 2.5H1.75z" />
            </svg>
          ) : (
            <span className="sidebar-tree-item__file-emoji">{getFileIcon(false, name)}</span>
          )}
        </span>

        <span className="sidebar-tree-item__name">{name}</span>
        <span className="sidebar-tree-item__size">{humanSize(size)}</span>
      </div>

      {isContainer && isExpanded && (
        <div className="sidebar-tree-children">
          {isLoading && rawChildren.length === 0 ? (
            <div
              className="sidebar-tree-loading"
              style={{ paddingLeft: `${(depth + 1) * 14 + 20}px` }}
            >
              Loading archive contents...
            </div>
          ) : visibleChildren.length === 0 ? (
            <div
              className="sidebar-tree-empty"
              style={{ paddingLeft: `${(depth + 1) * 14 + 20}px` }}
            >
              (empty)
            </div>
          ) : (
            visibleChildren.map((child) => (
              <TreeNodeItem
                key={`${nodeId}-${child.nodeId}-${child.name}`}
                nodeId={child.nodeId}
                name={child.name}
                size={child.size}
                isDir={child.isDir}
                isArchive={child.isArchive}
                isAggregate={child.isAggregate}
                depth={depth + 1}
                trail={currentTrail}
                currentNodeId={currentNodeId}
                expandedMap={expandedMap}
                childrenMap={childrenMap}
                loadingMap={loadingMap}
                hideHidden={hideHidden}
                onToggleExpand={onToggleExpand}
                onFolderClick={onFolderClick}
                onFileClick={onFileClick}
                onHoverChange={onHoverChange}
              />
            ))
          )}
        </div>
      )}
    </div>
  );
}

export default function Sidebar({
  rootPath,
  currentNodeId,
  trail,
  refreshTick,
  hideHidden,
  onSelectFolder,
  onSelectFile,
  onHoverChange,
  onClose,
}: SidebarProps) {
  const [expandedMap, setExpandedMap] = useState<Record<number, boolean>>({ 0: true });
  const [childrenMap, setChildrenMap] = useState<Record<number, TreeNodeChild[]>>({});
  const [loadingMap, setLoadingMap] = useState<Record<number, boolean>>({});
  const [sidebarWidth, setSidebarWidth] = useState(300);
  const [isResizing, setIsResizing] = useState(false);
  const resizeRef = useRef<HTMLDivElement>(null);

  const fetchNodeChildren = useCallback(async (nodeId: number) => {
    setLoadingMap((prev) => ({ ...prev, [nodeId]: true }));
    try {
      const res = await getTreeNode(nodeId);
      if (res.ok) {
        setChildrenMap((prev) => ({ ...prev, [nodeId]: res.children }));
      }
    } finally {
      setLoadingMap((prev) => ({ ...prev, [nodeId]: false }));
    }
  }, []);

  // Fetch children for expanded nodes when expandedMap or refreshTick updates
  useEffect(() => {
    for (const [nodeIdStr, isExpanded] of Object.entries(expandedMap)) {
      if (isExpanded) {
        const id = Number(nodeIdStr);
        fetchNodeChildren(id);
      }
    }
  }, [expandedMap, refreshTick, fetchNodeChildren]);

  // Ensure all ancestors in the trail are expanded
  useEffect(() => {
    if (trail.length === 0) return;
    setExpandedMap((prev) => {
      let changed = false;
      const next = { ...prev };
      for (const entry of trail) {
        if (!next[entry.nodeId]) {
          next[entry.nodeId] = true;
          changed = true;
        }
      }
      return changed ? next : prev;
    });
  }, [trail]);

  const handleToggleExpand = useCallback(
    (nodeId: number, e: React.MouseEvent) => {
      e.stopPropagation();
      setExpandedMap((prev) => {
        const willExpand = !prev[nodeId];
        if (willExpand && !childrenMap[nodeId]) {
          fetchNodeChildren(nodeId);
        }
        return { ...prev, [nodeId]: willExpand };
      });
    },
    [childrenMap, fetchNodeChildren],
  );

  const handleFolderClick = useCallback(
    (nodeId: number, _name: string, itemTrail: BreadcrumbEntry[]) => {
      // "clicking on a folder should select it or open it if folded"
      setExpandedMap((prev) => {
        if (!prev[nodeId]) {
          // Open if folded
          fetchNodeChildren(nodeId);
          return { ...prev, [nodeId]: true };
        }
        return prev;
      });
      // Select it
      onSelectFolder(nodeId, itemTrail);
    },
    [fetchNodeChildren, onSelectFolder],
  );

  const handleFileClick = useCallback(
    (child: TreeNodeChild, parentTrail: BreadcrumbEntry[]) => {
      if (onSelectFile) {
        onSelectFile(child, parentTrail);
      }
    },
    [onSelectFile],
  );

  // Resize handler
  const startResize = useCallback((e: React.MouseEvent) => {
    e.preventDefault();
    setIsResizing(true);
    const startX = e.clientX;
    const startWidth = sidebarWidth;

    const onMouseMove = (moveEvent: MouseEvent) => {
      const delta = moveEvent.clientX - startX;
      const newWidth = Math.max(200, Math.min(600, startWidth + delta));
      setSidebarWidth(newWidth);
    };

    const onMouseUp = () => {
      setIsResizing(false);
      window.removeEventListener("mousemove", onMouseMove);
      window.removeEventListener("mouseup", onMouseUp);
    };

    window.addEventListener("mousemove", onMouseMove);
    window.addEventListener("mouseup", onMouseUp);
  }, [sidebarWidth]);

  const rootName = trail[0]?.name || rootPath;
  const rootChildren = childrenMap[0] || [];
  const rootTotalSize = rootChildren.reduce((sum, c) => sum + (c.size || 0), 0);

  return (
    <aside
      className={`app-sidebar ${isResizing ? "app-sidebar--resizing" : ""}`}
      style={{ width: `${sidebarWidth}px` }}
    >
      <div className="sidebar__header">
        <div className="sidebar__header-left">
          <svg className="sidebar__header-icon" viewBox="0 0 16 16" fill="currentColor">
            <path d="M1 3.5A1.5 1.5 0 0 1 2.5 2h3.879a1.5 1.5 0 0 1 1.06.44l1.122 1.12A.5.5 0 0 0 8.914 4H13.5A1.5 1.5 0 0 1 15 5.5v7a1.5 1.5 0 0 1-1.5 1.5h-11A1.5 1.5 0 0 1 1 12.5v-9z" />
          </svg>
          <span className="sidebar__title">File Tree</span>
          <span className="sidebar__badge" title="Sorted by size">by size</span>
        </div>

        <div className="sidebar__header-actions">
          {onClose && (
            <button
              type="button"
              className="sidebar__close-btn"
              onClick={onClose}
              title="Close sidebar"
              aria-label="Close sidebar"
            >
              <svg viewBox="0 0 16 16" fill="currentColor" width="12" height="12">
                <path d="M3.72 3.72a.75.75 0 0 1 1.06 0L8 6.94l3.22-3.22a.75.75 0 1 1 1.06 1.06L9.06 8l3.22 3.22a.75.75 0 1 1-1.06 1.06L8 9.06l-3.22 3.22a.75.75 0 0 1-1.06-1.06L6.94 8 3.72 4.78a.75.75 0 0 1 0-1.06z" />
              </svg>
            </button>
          )}
        </div>
      </div>

      <div className="sidebar__tree-container">
        <TreeNodeItem
          nodeId={0}
          name={rootName}
          size={rootTotalSize}
          isDir={true}
          depth={0}
          trail={[]}
          currentNodeId={currentNodeId}
          expandedMap={expandedMap}
          childrenMap={childrenMap}
          loadingMap={loadingMap}
          hideHidden={hideHidden}
          onToggleExpand={handleToggleExpand}
          onFolderClick={handleFolderClick}
          onFileClick={handleFileClick}
          onHoverChange={onHoverChange}
        />
      </div>

      <div
        ref={resizeRef}
        className="sidebar__resize-handle"
        onMouseDown={startResize}
        title="Drag to resize sidebar"
      />
    </aside>
  );
}
