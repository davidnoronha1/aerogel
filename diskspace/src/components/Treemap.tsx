import { useCallback, useEffect, useRef, useState } from "react";
import { compressAreas, squarify } from "../hooks/useTreemapLayout";
import { getNodePath, getTreeNode, openNodeWithDefaultApp, type TreeNodeChild } from "../services/diskscan";
import { humanSize } from "../lib/format";
import { isHiddenName } from "../lib/entries";
import { getColorForChild, type ColorSchemeId } from "../lib/colorSchemes";

const HOVER_DEBOUNCE_MS = 150;

// Displayed area is proportional to size^AREA_GAMMA, which compresses the range
// so a dominant folder cannot blot out its siblings while keeping area strictly
// monotonic in size. 1.0 would be exactly proportional; lower flattens more.
// See compressAreas() for why a hard maximum-size cap is the wrong tool here.
const AREA_GAMMA = 0.7;

// Zoom limits and nesting thresholds. A tile only expands its own children once
// it is big enough on screen to show them usefully, which is what makes the
// recursion self-limiting: zooming in reveals depth, zooming out collapses it.
const MIN_SCALE = 1;
const MAX_SCALE = 20000;
const EXPAND_MIN_W = 75;
const EXPAND_MIN_H = 50;
const AGGREGATE_EXPAND_MIN_W = 180;
const AGGREGATE_EXPAND_MIN_H = 130;
const HEADER_H = 15;
const MAX_DEPTH = 12;

// A tile smaller than this on screen is not drawn at all. Because a tile's pixel
// size scales with zoom, this is what makes the view declutter at low zoom and
// progressively reveal small entries as you zoom in — the hidden ones simply show
// their parent's fill, so no gaps appear.
const MIN_TILE_PX = 12;

/** Keeps the root rect covering the viewport, so panning and zooming can never
 *  strand the canvas on empty space beside the treemap. */
function clampView(v: { scale: number; tx: number; ty: number }, cw: number, ch: number) {
  const scale = Math.min(MAX_SCALE, Math.max(MIN_SCALE, v.scale));
  return {
    scale,
    tx: Math.min(0, Math.max(cw - cw * scale, v.tx)),
    ty: Math.min(0, Math.max(ch - ch * scale, v.ty)),
  };
}

function easeOutQuint(t: number): number {
  return 1 - Math.pow(1 - t, 5);
}

const ANIM_DURATION_MS = 420;

/** A child's slot inside its parent, in parent-relative 0..1 coordinates, so the
 *  layout survives any zoom level and is computed once per folder. */
interface Slot {
  child: TreeNodeChild;
  capped: boolean;
  x: number;
  y: number;
  w: number;
  h: number;
}

interface Hit {
  child: TreeNodeChild;
  x: number;
  y: number;
  w: number;
  h: number;
  depth: number;
}

interface HoverInfo {
  child: TreeNodeChild;
  clientX: number;
  clientY: number;
  path: string | null;
}

export interface TreemapProps {
  nodeChildren: TreeNodeChild[];
  rootNodeId: number;
  /** Hide dot-prefixed entries at every level of the tree. */
  hideHidden: boolean;
  /** Minimum file/folder size threshold in bytes to show. */
  minSize?: number;
  /** Active palette or category color scheme. */
  colorScheme?: ColorSchemeId;
  refreshTick?: number;
  scanning?: boolean;
  /** Programmatic node to smoothly zoom into (e.g. from search). */
  zoomTargetNodeId?: number | null;
  onDrillDown: (nodeId: number, name: string) => void;
  onHoverChange?: (child: TreeNodeChild | null) => void;
}

/** Lays a folder's children out, largest first, area-compressed.
 *
 *  `aspect` is the width/height of the rect these slots will be drawn into, and
 *  it matters: squarify optimises aspect ratios against the box it is given, so
 *  laying out in a unit square and then stretching to a 1.94:1 canvas turns every
 *  carefully-squared tile into a 1.94:1 rectangle and every slightly-off one into
 *  a sliver. Lay out in (aspect x 1), then normalise back to 0..1 for storage so
 *  the slots stay zoom-independent.
 *
 *  This is the same squarified approach WizTree uses, and WinDirStat's
 *  SequoiaView mode — the aspect handling is what was wrong, not the algorithm. */
function layoutSlots(children: TreeNodeChild[], aspect: number, hideHidden: boolean, minSize: number): Slot[] {
  const a = Number.isFinite(aspect) && aspect > 0 ? aspect : 1;
  let visible = hideHidden ? children.filter((c) => c.isAggregate || !isHiddenName(c.name)) : children;
  if (minSize > 0) {
    visible = visible.filter((c) => c.isAggregate || c.isDir || c.isArchive || c.size >= minSize);
  }
  const items = compressAreas(
    visible.map((c) => ({ id: c.nodeId, value: Math.max(1, c.size) })),
    AREA_GAMMA,
  );
  const byId = new Map(visible.map((c) => [c.nodeId, c] as [number, TreeNodeChild]));
  const shrunkIds = new Set(items.filter((i) => i.shrunk).map((i) => i.id));
  return squarify(items, 0, 0, a, 1)
    .filter((r) => byId.has(r.id))
    .map((r) => ({ child: byId.get(r.id)!, capped: shrunkIds.has(r.id), x: r.x / a, y: r.y, w: r.w / a, h: r.h }));
}

/** Layouts are cached per aspect bucket so that zooming (which nudges a tile's
 *  usable aspect via the fixed-pixel header inset) doesn't re-layout every frame
 *  and make tiles visibly jump. */
function aspectBucket(aspect: number): number {
  return Math.round(Math.log2(aspect > 0 ? aspect : 1) * 3);
}

export default function Treemap({ 
  nodeChildren, 
  rootNodeId, 
  hideHidden, 
  minSize = 0, 
  colorScheme = "monochrome",
  refreshTick = 0, 
  scanning = false,
  zoomTargetNodeId = null,
  onDrillDown, 
  onHoverChange 
}: TreemapProps) {
  const canvasRef = useRef<HTMLCanvasElement | null>(null);
  const containerRef = useRef<HTMLDivElement>(null);
  const sizeRef = useRef<{ w: number; h: number }>({ w: 0, h: 0 });
  const rafRef = useRef<number | null>(null);

  // Viewport: screen = tree * scale + translate, with the root filling the
  // canvas at scale 1.
  const viewRef = useRef({ scale: 1, tx: 0, ty: 0 });
  const animRef = useRef<{ from: typeof viewRef.current; to: typeof viewRef.current; start: number } | null>(null);
  const highlightRef = useRef<{ nodeId: number; start: number } | null>(null);

  // Children fetched on demand as tiles grow large enough to expand, plus their
  // memoised unit-square layouts. Both survive zooming; only navigation clears them.
  const childrenCacheRef = useRef<Map<number, TreeNodeChild[]>>(new Map());
  const layoutCacheRef = useRef<Map<number, { bucket: number; hidden: boolean; minSize: number; slots: Slot[] }>>(new Map());
  const pendingRef = useRef<Set<number>>(new Set());
  const foldedNodeIdsRef = useRef<Set<number>>(new Set());

  const [hover, setHover] = useState<HoverInfo | null>(null);
  const hoverTimerRef = useRef<number | null>(null);
  const hoverPathCacheRef = useRef<Map<number, string>>(new Map());
  const dragRef = useRef<{ x: number; y: number; tx: number; ty: number } | null>(null);
  // Mirrored into state because refs read during render neither re-render nor are
  // legal — without this the grab cursor never actually changed.
  const [dragging, setDragging] = useState(false);
  const [zoomLabel, setZoomLabel] = useState(1);
  const lastHoverIdRef = useRef<number | null>(null);

  const requestDraw = useCallback(() => {
    if (rafRef.current !== null) return;
    rafRef.current = requestAnimationFrame(() => {
      rafRef.current = null;
      drawRef.current();
    });
  }, []);

  // Redraw whenever the color scheme changes
  useEffect(() => {
    requestDraw();
  }, [colorScheme, requestDraw]);

  /** Fetch a folder's children once it becomes worth expanding. */
  const ensureChildren = useCallback(
    (nodeId: number) => {
      if (childrenCacheRef.current.has(nodeId) || pendingRef.current.has(nodeId)) return;
      pendingRef.current.add(nodeId);
      getTreeNode(nodeId)
        .then((res) => {
          pendingRef.current.delete(nodeId);
          if (!res.ok) return;
          childrenCacheRef.current.set(nodeId, res.children);
          layoutCacheRef.current.delete(nodeId); // laid out on demand, at the right aspect
          requestDraw();
        })
        .catch(() => pendingRef.current.delete(nodeId));
    },
    [requestDraw],
  );

  const slotsFor = useCallback(
    (nodeId: number, aspect: number): Slot[] | null => {
      const bucket = aspectBucket(aspect);
      const cached = layoutCacheRef.current.get(nodeId);
      if (cached && cached.bucket === bucket && cached.hidden === hideHidden && cached.minSize === minSize) return cached.slots;
      const children = childrenCacheRef.current.get(nodeId);
      if (!children) return null;
      const slots = layoutSlots(children, aspect, hideHidden, minSize);
      layoutCacheRef.current.set(nodeId, { bucket, hidden: hideHidden, minSize, slots });
      return slots;
    },
    [hideHidden, minSize],
  );

  /** Walks the visible tree. `visit` gets screen-space rects, parents first. */
  const walk = useCallback(
    (visit: (slot: Slot, x: number, y: number, w: number, h: number, depth: number, isExpanded: boolean, isFolded: boolean) => void, load: boolean) => {
      const { w: cw, h: ch } = sizeRef.current;
      if (cw <= 0 || ch <= 0) return;
      const { scale, tx, ty } = viewRef.current;

      const recurse = (nodeId: number, sx: number, sy: number, sw: number, sh: number, depth: number) => {
        if (depth > MAX_DEPTH || sw < MIN_TILE_PX || sh < MIN_TILE_PX) return;
        const slots = slotsFor(nodeId, sw / sh);
        if (!slots) return;

        for (const s of slots) {
          const x = sx + s.x * sw;
          const y = sy + s.y * sh;
          const w = s.w * sw;
          const h = s.h * sh;
          // Cull anything fully off-canvas — this is what keeps deep zoom cheap.
          if (x + w < 0 || y + h < 0 || x > cw || y > ch) continue;
          if (w < MIN_TILE_PX || h < MIN_TILE_PX) continue;

          const isAgg = !!s.child.isAggregate;
          const minW = isAgg ? AGGREGATE_EXPAND_MIN_W : EXPAND_MIN_W;
          const minH = isAgg ? AGGREGATE_EXPAND_MIN_H : EXPAND_MIN_H;

          const expandable = (s.child.isDir || s.child.isArchive || isAgg) && !s.child.isSymlink;
          const isFolded = foldedNodeIdsRef.current.has(s.child.nodeId);
          const isExpanded = expandable && !isFolded && w >= minW && h >= minH && childrenCacheRef.current.has(s.child.nodeId);

          visit(s, x, y, w, h, depth, isExpanded, isFolded);

          if (expandable && !isFolded && w >= minW && h >= minH) {
            if (!childrenCacheRef.current.has(s.child.nodeId)) {
              if (load) ensureChildren(s.child.nodeId);
              continue;
            }
            recurse(s.child.nodeId, x + 2, y + HEADER_H, w - 4, h - HEADER_H - 2, depth + 1);
          }
        }
      };

      recurse(rootNodeId, tx, ty, cw * scale, ch * scale, 0);
    },
    [rootNodeId, slotsFor, ensureChildren],
  );

  const draw = useCallback(() => {
    const canvas = canvasRef.current;
    if (!canvas) return;
    const { w, h } = sizeRef.current;
    if (w <= 0 || h <= 0) return;

    const dpr = window.devicePixelRatio || 1;
    if (canvas.width !== Math.round(w * dpr) || canvas.height !== Math.round(h * dpr)) {
      canvas.width = Math.round(w * dpr);
      canvas.height = Math.round(h * dpr);
      canvas.style.width = `${w}px`;
      canvas.style.height = `${h}px`;
    }
    const ctx = canvas.getContext("2d");
    if (!ctx) return;

    const now = performance.now();

    // Advance any in-flight zoom-to-fit animation before drawing this frame.
    const anim = animRef.current;
    if (anim) {
      const t = Math.min(1, (now - anim.start) / ANIM_DURATION_MS);
      const e = easeOutQuint(t);
      viewRef.current = {
        scale: anim.from.scale + (anim.to.scale - anim.from.scale) * e,
        tx: anim.from.tx + (anim.to.tx - anim.from.tx) * e,
        ty: anim.from.ty + (anim.to.ty - anim.from.ty) * e,
      };
      if (t >= 1) animRef.current = null;
    }

    const hl = highlightRef.current;
    const hlAge = hl ? now - hl.start : 9999;
    if (hl && hlAge >= 1500) {
      highlightRef.current = null;
    }

    ctx.setTransform(dpr, 0, 0, dpr, 0, 0);
    ctx.clearRect(0, 0, w, h);
    walk((s, x, y, tw, th, depth, isExpanded, isFolded) => drawTile(ctx, s, x, y, tw, th, depth, isExpanded, isFolded, hl?.nodeId ?? null, hlAge, colorScheme), true);

    if (animRef.current || (hl && hlAge < 1500)) requestDraw();
  }, [walk, requestDraw, colorScheme]);

  // Latest-callback ref so requestAnimationFrame always invokes the current draw
  // (which closes over the current view and caches) rather than a stale one.
  // Standard latest-callback ref: requestDraw is stable (so it can be a dependency
  // of draw without a cycle) and reaches the current draw through here. The lint
  // rule flags the write because the ref is both seeded from and reachable by
  // render, but the read only ever happens inside a requestAnimationFrame
  // callback, never during render.
  const drawRef = useRef(draw);
  useEffect(() => {
    // react-hooks/immutability objects because `draw` is also passed to a hook
    // (useCallback) below. This is the standard latest-callback ref: requestDraw
    // stays stable so it can be a dependency of draw without forming a cycle, and
    // the ref is only ever read inside a requestAnimationFrame callback, never
    // during render.
    // eslint-disable-next-line react-hooks/immutability
    drawRef.current = draw;
  }, [draw]);

  // Refreshes the root level in place — this fires repeatedly while a scan is
  // running. Navigation resets the view by remounting instead (App keys this
  // component on the current node), which keeps this effect free of setState.
  useEffect(() => {
    childrenCacheRef.current.set(rootNodeId, nodeChildren);
    layoutCacheRef.current.delete(rootNodeId);
    requestDraw();
  }, [nodeChildren, rootNodeId, requestDraw]);

  // Refresh incomplete subfolders as background scan progresses
  useEffect(() => {
    if (scanning && refreshTick > 0) {
      for (const [nodeId, children] of childrenCacheRef.current.entries()) {
        if (nodeId === rootNodeId) continue;
        const needsRefresh = children.length === 0 || children.some((c) => !c.complete && !c.isAggregate);
        if (needsRefresh && !pendingRef.current.has(nodeId)) {
          pendingRef.current.add(nodeId);
          getTreeNode(nodeId)
            .then((res) => {
              pendingRef.current.delete(nodeId);
              if (!res.ok) return;
              childrenCacheRef.current.set(nodeId, res.children);
              layoutCacheRef.current.delete(nodeId);
              requestDraw();
            })
            .catch(() => pendingRef.current.delete(nodeId));
        }
      }
    }
  }, [refreshTick, scanning, rootNodeId, requestDraw]);

  // Toggling the filter changes every layout, and slotsFor rebuilds them on the
  // next pass — but only a frame actually being drawn will pick that up, and no
  // pointer or zoom event has happened to schedule one.
  useEffect(() => {
    requestDraw();
  }, [hideHidden, minSize, requestDraw]);

  useEffect(() => {
    const el = containerRef.current;
    if (!el) return;
    const ro = new ResizeObserver((entries) => {
      const { width, height } = entries[0].contentRect;
      const prev = sizeRef.current;
      sizeRef.current = { w: width, h: height };
      // The container's aspect feeds every layout, so a resize invalidates them.
      if (prev.h > 0 && height > 0 && aspectBucket(prev.w / prev.h) !== aspectBucket(width / height)) {
        layoutCacheRef.current.clear();
      }
      requestDraw();
    });
    ro.observe(el);
    return () => ro.disconnect();
  }, [requestDraw]);

  const hitAtPoint = useCallback(
    (px: number, py: number): Hit | null => {
      // Parents are visited before children, so the last match is the deepest.
      let found: Hit | null = null;
      walk((s, x, y, w, h, depth) => {
        if (px >= x && px <= x + w && py >= y && py <= y + h) {
          found = { child: s.child, x, y, w, h, depth };
        }
      }, false);
      return found;
    },
    [walk],
  );

  const hitHeaderAtPoint = useCallback(
    (px: number, py: number): Hit | null => {
      let target: Hit | null = null;
      walk((slot, x, y, w, h, depth, isExpanded, isFolded) => {
        if ((!slot.child.isDir && !slot.child.isArchive) || slot.child.isAggregate || slot.child.isSymlink) return;
        if (isExpanded) {
          // Expanded folder/archive: right click on the top header bar (y .. y + HEADER_H + 4)
          if (px >= x && px <= x + w && py >= y && py <= y + HEADER_H + 4) {
            target = { child: slot.child, x, y, w, h, depth };
          }
        } else if (isFolded) {
          // Folded folder/archive: right click anywhere on the tile to unfold it
          if (px >= x && px <= x + w && py >= y && py <= y + h) {
            target = { child: slot.child, x, y, w, h, depth };
          }
        }
      }, false);
      return target;
    },
    [walk],
  );

  const zoomToHit = useCallback(
    (hit: Hit) => {
      const { w, h } = sizeRef.current;
      const v = viewRef.current;
      const margin = 0.88;
      const k = Math.min((w * margin) / hit.w, (h * margin) / hit.h);
      const nextScale = Math.min(MAX_SCALE, Math.max(MIN_SCALE, v.scale * k));
      const kk = nextScale / v.scale;
      const cx = hit.x + hit.w / 2;
      const cy = hit.y + hit.h / 2;
      animRef.current = {
        from: { ...v },
        to: clampView({ scale: nextScale, tx: w / 2 - (cx - v.tx) * kk, ty: h / 2 - (cy - v.ty) * kk }, w, h),
        start: performance.now(),
      };
      highlightRef.current = { nodeId: hit.child.nodeId, start: performance.now() };
      setZoomLabel(nextScale);
      requestDraw();
    },
    [requestDraw],
  );

  // Zoom to programmatically requested target (e.g. search select)
  useEffect(() => {
    if (zoomTargetNodeId === null) return;
    const { w, h } = sizeRef.current;
    if (w <= 0 || h <= 0) return;

    let targetHit: Hit | null = null;
    walk((s, x, y, tw, th, depth) => {
      if (s.child.nodeId === zoomTargetNodeId) {
        targetHit = { child: s.child, x, y, w: tw, h: th, depth };
      }
    }, false);

    if (targetHit) {
      zoomToHit(targetHit);
    }
  }, [zoomTargetNodeId, walk, zoomToHit]);

  // --- interaction ---------------------------------------------------------

  const applyZoom = useCallback(
    (deltaScale: number, cx: number, cy: number) => {
      const { w, h } = sizeRef.current;
      const v = viewRef.current;
      const nextScale = Math.min(MAX_SCALE, Math.max(MIN_SCALE, v.scale * deltaScale));
      if (nextScale === v.scale) return;
      const k = nextScale / v.scale;
      viewRef.current = clampView({ scale: nextScale, tx: cx - (cx - v.tx) * k, ty: cy - (cy - v.ty) * k }, w, h);
      animRef.current = null;
      setZoomLabel(nextScale);
      requestDraw();
    },
    [requestDraw],
  );

  useEffect(() => {
    const el = containerRef.current;
    if (!el) return;
    const onWheel = (e: WheelEvent) => {
      e.preventDefault();
      const rect = el.getBoundingClientRect();
      const cx = e.clientX - rect.left;
      const cy = e.clientY - rect.top;
      const factor = e.deltaY < 0 ? 1.15 : 1 / 1.15;
      applyZoom(factor, cx, cy);
    };
    el.addEventListener("wheel", onWheel, { passive: false });
    return () => el.removeEventListener("wheel", onWheel);
  }, [applyZoom]);

  const resetView = useCallback(() => {
    animRef.current = { from: { ...viewRef.current }, to: { scale: 1, tx: 0, ty: 0 }, start: performance.now() };
    setZoomLabel(1);
    requestDraw();
  }, [requestDraw]);

  const handleMouseDown = useCallback((e: React.MouseEvent<HTMLCanvasElement>) => {
    if (e.button !== 0) return; // only left click drags
    const v = viewRef.current;
    dragRef.current = { x: e.clientX, y: e.clientY, tx: v.tx, ty: v.ty };
    setDragging(true);
  }, []);

  const endDrag = useCallback(() => {
    dragRef.current = null;
    setDragging(false);
  }, []);

  const handleMouseMove = useCallback(
    (e: React.MouseEvent<HTMLCanvasElement>) => {
      const drag = dragRef.current;
      if (drag) {
        const { w, h } = sizeRef.current;
        viewRef.current = clampView(
          { ...viewRef.current, tx: drag.tx + (e.clientX - drag.x), ty: drag.ty + (e.clientY - drag.y) },
          w,
          h,
        );
        animRef.current = null;
        setHover(null);
        requestDraw();
        return;
      }

      const rect = canvasRef.current?.getBoundingClientRect();
      if (!rect) return;
      const hit = hitAtPoint(e.clientX - rect.left, e.clientY - rect.top);

      if (!hit) {
        setHover(null);
        if (lastHoverIdRef.current !== null) {
          lastHoverIdRef.current = null;
          onHoverChange?.(null);
        }
        return;
      }

      if (lastHoverIdRef.current !== hit.child.nodeId) {
        lastHoverIdRef.current = hit.child.nodeId;
        onHoverChange?.(hit.child);
      }

      setHover((prev) =>
        prev && prev.child.nodeId === hit.child.nodeId && prev.child.isAggregate === hit.child.isAggregate
          ? { ...prev, clientX: e.clientX, clientY: e.clientY }
          : { child: hit.child, clientX: e.clientX, clientY: e.clientY, path: null },
      );

      if (hoverTimerRef.current !== null) window.clearTimeout(hoverTimerRef.current);
      if (hit.child.isAggregate) return; // non-interactive: name/size only, no path lookup

      hoverTimerRef.current = window.setTimeout(() => {
        const cached = hoverPathCacheRef.current.get(hit.child.nodeId);
        if (cached) {
          setHover((h) => (h && h.child.nodeId === hit.child.nodeId ? { ...h, path: cached } : h));
          return;
        }
        getNodePath(hit.child.nodeId).then((res) => {
          if (!res.ok) return;
          hoverPathCacheRef.current.set(hit.child.nodeId, res.path);
          setHover((h) => (h && h.child.nodeId === hit.child.nodeId ? { ...h, path: res.path } : h));
        });
      }, HOVER_DEBOUNCE_MS);
    },
    [hitAtPoint, onHoverChange, requestDraw],
  );

  const handleMouseLeave = useCallback(() => {
    dragRef.current = null;
    setDragging(false);
    setHover(null);
    lastHoverIdRef.current = null;
    onHoverChange?.(null);
    if (hoverTimerRef.current !== null) window.clearTimeout(hoverTimerRef.current);
  }, [onHoverChange]);

  // Click opens (drills down into) a folder — re-rooting the breadcrumb and
  // fetching its children directly, independent of the tile's on-screen
  // size. This is the reliable way to reveal a folder's contents: the
  // in-place zoom-to-expand gesture (below, on double-click) only loads
  // children once a tile's pixel size crosses EXPAND_MIN_W/H, so a small
  // folder buried among big siblings could never cross that threshold no
  // matter how much its *parent* was zoomed — opening bypasses that
  // entirely. Symlinked dirs are sized-as-leaf and never scanned into
  // (native/src/scan.c), so opening one would show a confusingly empty
  // folder — treated as non-directory here.
  //
  // A click and the first click of a double-click are indistinguishable
  // when they land, so opening is deferred briefly; a following
  // double-click cancels it and runs the zoom gesture instead.
  const clickTimerRef = useRef<number | null>(null);

  const handleClick = useCallback(
    (e: React.MouseEvent<HTMLCanvasElement>) => {
      const rect = canvasRef.current?.getBoundingClientRect();
      if (!rect) return;
      const px = e.clientX - rect.left;
      const py = e.clientY - rect.top;
      const hit = hitAtPoint(px, py);
      if (!hit) return;

      if (clickTimerRef.current !== null) window.clearTimeout(clickTimerRef.current);
      clickTimerRef.current = window.setTimeout(() => {
        clickTimerRef.current = null;
        if (hit.child.isAggregate) {
          zoomToHit(hit);
          if (onHoverChange) onHoverChange(hit.child);
          return;
        }
        // Only standard directories drill down on single click; archive items and files do nothing on single click
        if (hit.child.isDir && !hit.child.isArchive && !hit.child.isSymlink) {
          onDrillDown(hit.child.nodeId, hit.child.name);
        }
      }, 220);
    },
    [hitAtPoint, onDrillDown, zoomToHit, onHoverChange],
  );

  // Right-click on header line folds / unfolds the folder or archive
  const handleContextMenu = useCallback(
    (e: React.MouseEvent<HTMLCanvasElement>) => {
      e.preventDefault();
      const rect = canvasRef.current?.getBoundingClientRect();
      if (!rect) return;
      const px = e.clientX - rect.left;
      const py = e.clientY - rect.top;
      const hit = hitHeaderAtPoint(px, py);
      if (!hit || hit.child.isAggregate || (!hit.child.isDir && !hit.child.isArchive) || hit.child.isSymlink) return;

      const id = hit.child.nodeId;
      if (foldedNodeIdsRef.current.has(id)) {
        foldedNodeIdsRef.current.delete(id);
      } else {
        foldedNodeIdsRef.current.add(id);
      }
      layoutCacheRef.current.delete(id);
      requestDraw();
    },
    [hitHeaderAtPoint, requestDraw],
  );

  // Double-click zooms the tile to fill the view for folders/archives/aggregate, or opens the file in default app for files
  const handleDoubleClick = useCallback(
    (e: React.MouseEvent<HTMLCanvasElement>) => {
      if (clickTimerRef.current !== null) {
        window.clearTimeout(clickTimerRef.current);
        clickTimerRef.current = null;
      }
      const rect = canvasRef.current?.getBoundingClientRect();
      if (!rect) return;
      const hit = hitAtPoint(e.clientX - rect.left, e.clientY - rect.top);
      if (!hit) return;

      if (hit.child.isAggregate) {
        zoomToHit(hit);
        return;
      }

      if ((hit.child.isDir || hit.child.isArchive) && !hit.child.isSymlink) {
        if (foldedNodeIdsRef.current.has(hit.child.nodeId)) {
          foldedNodeIdsRef.current.delete(hit.child.nodeId);
          layoutCacheRef.current.delete(hit.child.nodeId);
        }
        zoomToHit(hit);
      } else {
        openNodeWithDefaultApp(hit.child.nodeId);
      }
    },
    [hitAtPoint, zoomToHit],
  );

  // Clear any pending deferred "open" if the component unmounts mid-wait
  // (e.g. navigation elsewhere remounts Treemap — App keys it on nodeId).
  useEffect(() => {
    return () => {
      if (clickTimerRef.current !== null) window.clearTimeout(clickTimerRef.current);
    };
  }, []);

  return (
    <div className="treemap" ref={containerRef}>
      <canvas
        ref={canvasRef}
        className="treemap__canvas"
        style={{ cursor: dragging ? "grabbing" : "default" }}
        onMouseDown={handleMouseDown}
        onMouseUp={endDrag}
        onMouseMove={handleMouseMove}
        onMouseLeave={handleMouseLeave}
        onClick={handleClick}
        onContextMenu={handleContextMenu}
        onDoubleClick={handleDoubleClick}
      />

      <div className="treemap__zoom">
        <span>{zoomLabel < 1.01 ? "scroll to zoom · drag to pan · click to open · right-click header to fold · double-click to zoom in" : `${zoomLabel.toFixed(1)}×`}</span>
        {zoomLabel >= 1.01 && (
          <button className="treemap__zoom-reset" onClick={resetView}>
            reset
          </button>
        )}
      </div>

      {hover && !dragging && (
        <div className="treemap__tooltip" style={{ left: hover.clientX + 16, top: hover.clientY + 16 }}>
          <div className="treemap__tooltip-name">{hover.child.name}</div>
          <div className="treemap__tooltip-size">
            {hover.child.complete === false ? ">" : ""}
            {humanSize(hover.child.size)}
            {hover.child.isArchive ? " · Archive" : hover.child.isDir ? " · Folder" : " · File"}
          </div>
          {!hover.child.isAggregate && <div className="treemap__tooltip-path">{hover.path ?? "…"}</div>}
        </div>
      )}
    </div>
  );
}

function drawClosedFolderIcon(
  ctx: CanvasRenderingContext2D,
  x: number,
  y: number,
  color: string = "#a1a1aa",
): void {
  ctx.save();
  ctx.fillStyle = color;
  ctx.beginPath();
  ctx.moveTo(x, y + 1);
  ctx.lineTo(x + 4.5, y + 1);
  ctx.lineTo(x + 6, y + 2.5);
  ctx.lineTo(x + 12, y + 2.5);
  ctx.lineTo(x + 12, y + 9.5);
  ctx.lineTo(x, y + 9.5);
  ctx.closePath();
  ctx.fill();
  ctx.restore();
}

function drawOpenFolderIcon(
  ctx: CanvasRenderingContext2D,
  x: number,
  y: number,
  color: string = "#e4e4e7",
): void {
  ctx.save();
  ctx.fillStyle = color;
  // Back folder tab
  ctx.beginPath();
  ctx.moveTo(x, y + 1);
  ctx.lineTo(x + 4.5, y + 1);
  ctx.lineTo(x + 6, y + 2.5);
  ctx.lineTo(x + 12, y + 2.5);
  ctx.lineTo(x + 12, y + 5.5);
  ctx.lineTo(x, y + 5.5);
  ctx.closePath();
  ctx.fill();

  // Front open flap
  ctx.beginPath();
  ctx.moveTo(x - 1, y + 9.5);
  ctx.lineTo(x + 2, y + 4.5);
  ctx.lineTo(x + 13, y + 4.5);
  ctx.lineTo(x + 10.5, y + 9.5);
  ctx.closePath();
  ctx.fill();
  ctx.restore();
}

function drawTile(
  ctx: CanvasRenderingContext2D,
  slot: Slot,
  x: number,
  y: number,
  w: number,
  h: number,
  depth: number,
  isExpanded: boolean = false,
  isFolded: boolean = false,
  hlNodeId: number | null = null,
  hlAge: number = 9999,
  colorScheme: ColorSchemeId = "monochrome",
): void {
  const child = slot.child;
  ctx.save();

  const base = getColorForChild(child, colorScheme);
  ctx.fillStyle = base;
  ctx.fillRect(x, y, w, h);

  // Nested levels darken slightly so hierarchy reads clearly
  if (depth > 0) {
    ctx.fillStyle = "#000000";
    ctx.globalAlpha = Math.min(0.4, depth * 0.07);
    ctx.fillRect(x, y, w, h);
    ctx.globalAlpha = 1;
  }

  // Highlight pulse when tile is focused/zoomed
  if (hlNodeId !== null && hlNodeId === child.nodeId && hlAge < 1500) {
    const alpha = Math.max(0, 1 - hlAge / 1500);
    ctx.fillStyle = `rgba(255, 255, 255, ${alpha * 0.25})`;
    ctx.fillRect(x, y, w, h);
    ctx.strokeStyle = `rgba(255, 255, 255, ${alpha * 0.95})`;
    ctx.lineWidth = 2;
    ctx.strokeRect(x + 1, y + 1, Math.max(0, w - 2), Math.max(0, h - 2));
  }

  // Progressive-fill state: incomplete directories render hatched/dimmed.
  if (!child.complete && !child.isAggregate) {
    ctx.save();
    ctx.globalAlpha = 0.45;
    ctx.beginPath();
    ctx.rect(x, y, w, h);
    ctx.clip();
    ctx.strokeStyle = "#09090b";
    ctx.lineWidth = 2;
    for (let d = -h; d < w; d += 8) {
      ctx.beginPath();
      ctx.moveTo(x + d, y);
      ctx.lineTo(x + d + h, y + h);
      ctx.stroke();
    }
    ctx.restore();
  }

  ctx.strokeStyle = "#09090b";
  ctx.lineWidth = 1;
  ctx.strokeRect(x + 0.5, y + 0.5, Math.max(0, w - 1), Math.max(0, h - 1));

  // Marked tiles are drawn materially smaller than their true share (see
  // compressAreas); a corner notch says so without stealing label space.
  if (slot.capped && w > 12 && h > 12) {
    ctx.fillStyle = "#ffffff";
    ctx.globalAlpha = 0.4;
    ctx.beginPath();
    ctx.moveTo(x + w - 10, y + h);
    ctx.lineTo(x + w, y + h - 10);
    ctx.lineTo(x + w, y + h);
    ctx.closePath();
    ctx.fill();
    ctx.globalAlpha = 1;
  }

  // Layout text to fully utilize the entire square
  if (isExpanded) {
    // Header strip for expanded directory tile
    if (w > 32 && h > 14) {
      ctx.fillStyle = "#f4f4f5";
      ctx.font = "600 11px ui-sans-serif, -apple-system, BlinkMacSystemFont, 'Segoe UI', Roboto, sans-serif";
      ctx.textBaseline = "top";
      ctx.textAlign = "left";

      const sizeText = `${child.complete === false ? ">" : ""}${humanSize(child.size)}`;
      ctx.font = "500 10px ui-monospace, SFMono-Regular, Menlo, Consolas, monospace";
      const sizeW = ctx.measureText(sizeText).width;

      ctx.font = "600 11px ui-sans-serif, -apple-system, BlinkMacSystemFont, 'Segoe UI', Roboto, sans-serif";
      const nameMaxW = w - 10 - sizeW - 8;
      if (nameMaxW > 24) {
        drawOpenFolderIcon(ctx, x + 4, y + 2, "#e4e4e7");
        ctx.fillStyle = "#f4f4f5";
        ctx.fillText(clipText(ctx, child.name, nameMaxW - 15), x + 19, y + 2);
        ctx.font = "500 10px ui-monospace, SFMono-Regular, Menlo, Consolas, monospace";
        ctx.fillStyle = "#a1a1aa";
        ctx.textAlign = "right";
        ctx.fillText(sizeText, x + w - 4, y + 3);
        ctx.textAlign = "left";
      } else {
        ctx.fillText(clipText(ctx, child.name, w - 8), x + 4, y + 2);
      }
    }
  } else {
    // Leaf / Unexpanded tile: full square typography with adaptive sizing & wrapping
    if (w >= 30 && h >= 14) {
      const { fontSize, sizeFontSize, lineHeight, maxLines, isCentered } = getTileTypography(w, h);
      const sizeText = `${child.complete === false ? ">" : ""}${humanSize(child.size)}`;

      ctx.font = `600 ${fontSize}px ui-sans-serif, -apple-system, BlinkMacSystemFont, 'Segoe UI', Roboto, sans-serif`;
      const padding = isCentered ? 16 : (child.isDir && !child.isAggregate ? 22 : 8);
      const lines = wrapText(ctx, child.name, Math.max(10, w - padding), maxLines);

      if (isCentered && h >= 48) {
        const hasFolderIcon = child.isDir && !child.isAggregate;
        const iconSpace = hasFolderIcon ? 15 : 0;
        const totalHeight = lines.length * lineHeight + 4 + sizeFontSize + iconSpace;
        let startY = y + Math.max(6, (h - totalHeight) / 2);

        const centerX = x + w / 2;

        if (hasFolderIcon) {
          drawClosedFolderIcon(ctx, centerX - 6, startY, isFolded ? "#a1a1aa" : "#d4d4d8");
          startY += 15;
        }

        ctx.fillStyle = "#ffffff";
        ctx.textAlign = "center";
        ctx.textBaseline = "top";

        for (const line of lines) {
          ctx.fillText(line, centerX, startY);
          startY += lineHeight;
        }

        startY += 3;
        ctx.font = `500 ${sizeFontSize}px ui-monospace, SFMono-Regular, Menlo, Consolas, monospace`;
        ctx.fillStyle = "#a1a1aa";
        ctx.fillText(isFolded ? `${sizeText} · folded` : sizeText, centerX, startY);
        ctx.textAlign = "left";
      } else {
        ctx.textBaseline = "top";
        ctx.textAlign = "left";
        ctx.fillStyle = "#ffffff";

        let curY = y + 2;
        const hasFolderIcon = child.isDir && !child.isAggregate;
        const textOffsetX = hasFolderIcon && w > 40 ? 19 : 4;

        if (hasFolderIcon && w > 40) {
          drawClosedFolderIcon(ctx, x + 4, curY + 1, "#a1a1aa");
        }

        for (const line of lines) {
          ctx.fillText(line, x + textOffsetX, curY);
          curY += lineHeight;
        }

        if (h >= curY - y + sizeFontSize + 2 && w > 45) {
          ctx.font = `500 ${sizeFontSize}px ui-monospace, SFMono-Regular, Menlo, Consolas, monospace`;
          ctx.fillStyle = "#a1a1aa";
          ctx.fillText(isFolded ? `${sizeText} [folded]` : sizeText, x + textOffsetX, curY + 1);
        }
      }
    }
  }

  ctx.restore();
}

function getTileTypography(w: number, h: number): {
  fontSize: number;
  sizeFontSize: number;
  lineHeight: number;
  maxLines: number;
  isCentered: boolean;
} {
  const minDim = Math.min(w, h);
  const area = w * h;

  let fontSize = 12;
  let sizeFontSize = 11;
  let maxLines = 1;
  let isCentered = false;

  if (minDim >= 220 && area >= 60000) {
    fontSize = 24;
    sizeFontSize = 16;
    maxLines = 4;
    isCentered = true;
  } else if (minDim >= 150 && area >= 28000) {
    fontSize = 19;
    sizeFontSize = 14;
    maxLines = 3;
    isCentered = true;
  } else if (minDim >= 95 && area >= 12000) {
    fontSize = 15;
    sizeFontSize = 12;
    maxLines = 3;
    isCentered = true;
  } else if (minDim >= 60 && area >= 4500) {
    fontSize = 13;
    sizeFontSize = 11;
    maxLines = 2;
    isCentered = true;
  } else if (h >= 36 && w >= 55) {
    fontSize = 12;
    sizeFontSize = 11;
    maxLines = 2;
    isCentered = false;
  } else {
    fontSize = 11;
    sizeFontSize = 10;
    maxLines = 1;
    isCentered = false;
  }

  const lineHeight = Math.round(fontSize * 1.25);
  return { fontSize, sizeFontSize, lineHeight, maxLines, isCentered };
}

function wrapText(
  ctx: CanvasRenderingContext2D,
  text: string,
  maxWidth: number,
  maxLines: number,
): string[] {
  if (maxWidth <= 0 || maxLines <= 0) return [];

  if (ctx.measureText(text).width <= maxWidth) {
    return [text];
  }

  if (maxLines === 1) {
    return [clipText(ctx, text, maxWidth)];
  }

  const lines: string[] = [];
  let remaining = text;

  while (remaining.length > 0 && lines.length < maxLines) {
    if (lines.length === maxLines - 1) {
      lines.push(clipText(ctx, remaining, maxWidth));
      break;
    }

    if (ctx.measureText(remaining).width <= maxWidth) {
      lines.push(remaining);
      break;
    }

    let lo = 1;
    let hi = remaining.length;
    let fitIdx = 1;
    while (lo <= hi) {
      const mid = (lo + hi) >> 1;
      if (ctx.measureText(remaining.slice(0, mid)).width <= maxWidth) {
        fitIdx = mid;
        lo = mid + 1;
      } else {
        hi = mid - 1;
      }
    }

    let breakIdx = fitIdx;
    const lookback = Math.max(1, fitIdx - 10);
    for (let i = fitIdx; i >= lookback; i--) {
      const c = remaining[i];
      if (c === "_" || c === "-" || c === "." || c === " " || c === "/" || c === "@") {
        breakIdx = i + 1;
        break;
      }
    }

    lines.push(remaining.slice(0, breakIdx));
    remaining = remaining.slice(breakIdx);
  }

  return lines;
}

function clipText(ctx: CanvasRenderingContext2D, text: string, maxWidth: number): string {
  if (ctx.measureText(text).width <= maxWidth) return text;
  let lo = 0;
  let hi = text.length;
  while (lo < hi) {
    const mid = (lo + hi + 1) >> 1;
    if (ctx.measureText(text.slice(0, mid) + "…").width <= maxWidth) lo = mid;
    else hi = mid - 1;
  }
  return lo > 0 ? text.slice(0, lo) + "…" : "";
}
