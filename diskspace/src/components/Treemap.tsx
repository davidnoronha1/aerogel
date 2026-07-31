import { useCallback, useEffect, useRef, useState } from "react";
import { compressAreas, squarify } from "../hooks/useTreemapLayout";
import { getNodePath, getTreeNode, AGGREGATE_NODE_ID, type TreeNodeChild } from "../services/diskscan";
import { humanSize } from "../lib/format";
import { isHiddenName } from "../lib/entries";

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
const EXPAND_MIN_W = 90;
const EXPAND_MIN_H = 60;
const HEADER_H = 15;
const MAX_DEPTH = 12;

// A tile smaller than this on screen is not drawn at all. Because a tile's pixel
// size scales with zoom, this is what makes the view declutter at low zoom and
// progressively reveal small entries as you zoom in — the hidden ones simply show
// their parent's fill, so no gaps appear.
const MIN_TILE_PX = 11;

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

function easeOutCubic(t: number): number {
  return 1 - Math.pow(1 - t, 3);
}

const COLORS = ["#3b82f6", "#8b5cf6", "#ec4899", "#f59e0b", "#10b981", "#06b6d4", "#ef4444", "#84cc16"];
function colorForName(name: string): string {
  let h = 0;
  for (let i = 0; i < name.length; i++) h = (h * 31 + name.charCodeAt(i)) >>> 0;
  return COLORS[h % COLORS.length];
}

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
function layoutSlots(children: TreeNodeChild[], aspect: number, hideHidden: boolean): Slot[] {
  const a = Number.isFinite(aspect) && aspect > 0 ? aspect : 1;
  // Filtering before compressAreas matters: the remaining tiles are re-normalised
  // over what is actually shown, so hiding a dominant .cache lets its siblings
  // expand to fill the space instead of leaving a hole.
  const visible = hideHidden ? children.filter((c) => c.isAggregate || !isHiddenName(c.name)) : children;
  const items = compressAreas(
    visible.filter((c) => c.size > 0).map((c) => ({ id: c.isAggregate ? AGGREGATE_NODE_ID : c.nodeId, value: c.size })),
    AREA_GAMMA,
  );
  const byId = new Map(visible.map((c) => [c.isAggregate ? AGGREGATE_NODE_ID : c.nodeId, c] as [number, TreeNodeChild]));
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

export default function Treemap({ nodeChildren, rootNodeId, hideHidden, onDrillDown, onHoverChange }: TreemapProps) {
  const canvasRef = useRef<HTMLCanvasElement>(null);
  const containerRef = useRef<HTMLDivElement>(null);
  const sizeRef = useRef({ w: 0, h: 0 });
  const rafRef = useRef<number | null>(null);

  // Viewport: screen = tree * scale + translate, with the root filling the
  // canvas at scale 1.
  const viewRef = useRef({ scale: 1, tx: 0, ty: 0 });
  const animRef = useRef<{ from: typeof viewRef.current; to: typeof viewRef.current; start: number } | null>(null);

  // Children fetched on demand as tiles grow large enough to expand, plus their
  // memoised unit-square layouts. Both survive zooming; only navigation clears them.
  const childrenCacheRef = useRef<Map<number, TreeNodeChild[]>>(new Map());
  const layoutCacheRef = useRef<Map<number, { bucket: number; hidden: boolean; slots: Slot[] }>>(new Map());
  const pendingRef = useRef<Set<number>>(new Set());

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
      if (cached && cached.bucket === bucket && cached.hidden === hideHidden) return cached.slots;
      const children = childrenCacheRef.current.get(nodeId);
      if (!children) return null;
      const slots = layoutSlots(children, aspect, hideHidden);
      layoutCacheRef.current.set(nodeId, { bucket, hidden: hideHidden, slots });
      return slots;
    },
    [hideHidden],
  );

  /** Walks the visible tree. `visit` gets screen-space rects, parents first. */
  const walk = useCallback(
    (visit: (slot: Slot, x: number, y: number, w: number, h: number, depth: number) => void, load: boolean) => {
      const { w: cw, h: ch } = sizeRef.current;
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

          visit(s, x, y, w, h, depth);

          const expandable = s.child.isDir && !s.child.isAggregate && !s.child.isSymlink;
          if (expandable && w >= EXPAND_MIN_W && h >= EXPAND_MIN_H) {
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

    // Advance any in-flight zoom-to-fit animation before drawing this frame.
    const anim = animRef.current;
    if (anim) {
      const t = Math.min(1, (performance.now() - anim.start) / 300);
      const e = easeOutCubic(t);
      viewRef.current = {
        scale: anim.from.scale + (anim.to.scale - anim.from.scale) * e,
        tx: anim.from.tx + (anim.to.tx - anim.from.tx) * e,
        ty: anim.from.ty + (anim.to.ty - anim.from.ty) * e,
      };
      if (t >= 1) animRef.current = null;
    }

    ctx.setTransform(dpr, 0, 0, dpr, 0, 0);
    ctx.clearRect(0, 0, w, h);
    walk((s, x, y, tw, th, depth) => drawTile(ctx, s, x, y, tw, th, depth), true);

    if (animRef.current) requestDraw();
  }, [walk, requestDraw]);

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

  // Toggling the filter changes every layout, and slotsFor rebuilds them on the
  // next pass — but only a frame actually being drawn will pick that up, and no
  // pointer or zoom event has happened to schedule one.
  useEffect(() => {
    requestDraw();
  }, [hideHidden, requestDraw]);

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

  // --- interaction ---------------------------------------------------------

  const applyZoom = useCallback(
    (factor: number, px: number, py: number) => {
      const v = viewRef.current;
      const next = Math.min(MAX_SCALE, Math.max(MIN_SCALE, v.scale * factor));
      const k = next / v.scale;
      if (k === 1) return;
      const { w, h } = sizeRef.current;
      // Keep the point under the cursor pinned while the scale changes.
      viewRef.current = clampView({ scale: next, tx: px - (px - v.tx) * k, ty: py - (py - v.ty) * k }, w, h);
      animRef.current = null;
      setZoomLabel(next);
      requestDraw();
    },
    [requestDraw],
  );

  useEffect(() => {
    const el = containerRef.current;
    if (!el) return;
    // Registered natively (not via React's onWheel) so it can be non-passive and
    // preventDefault the page scroll.
    const onWheel = (e: WheelEvent) => {
      e.preventDefault();
      const r = el.getBoundingClientRect();
      applyZoom(Math.exp(-e.deltaY * 0.0018), e.clientX - r.left, e.clientY - r.top);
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

  // Click zooms the tile to fill the view — the ZUI gesture. Drilling (which
  // re-roots the breadcrumb) stays on double-click.
  const handleClick = useCallback(
    (e: React.MouseEvent<HTMLCanvasElement>) => {
      const rect = canvasRef.current?.getBoundingClientRect();
      if (!rect) return;
      const px = e.clientX - rect.left;
      const py = e.clientY - rect.top;
      const hit = hitAtPoint(px, py);
      if (!hit) return;

      const { w, h } = sizeRef.current;
      const v = viewRef.current;
      const margin = 0.92;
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
      setZoomLabel(nextScale);
      requestDraw();
    },
    [hitAtPoint, requestDraw],
  );

  const handleDoubleClick = useCallback(
    (e: React.MouseEvent<HTMLCanvasElement>) => {
      const rect = canvasRef.current?.getBoundingClientRect();
      if (!rect) return;
      const hit = hitAtPoint(e.clientX - rect.left, e.clientY - rect.top);
      // Symlinked dirs are sized-as-leaf and never scanned into (native/src/scan.c),
      // so drilling into one would show a confusingly empty folder.
      if (!hit || hit.child.isAggregate || !hit.child.isDir || hit.child.isSymlink) return;
      onDrillDown(hit.child.nodeId, hit.child.name);
    },
    [hitAtPoint, onDrillDown],
  );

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
        onDoubleClick={handleDoubleClick}
      />

      <div className="treemap__zoom">
        <span>{zoomLabel < 1.01 ? "scroll to zoom · drag to pan · double-click to open" : `${zoomLabel.toFixed(1)}×`}</span>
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
          </div>
          {!hover.child.isAggregate && <div className="treemap__tooltip-path">{hover.path ?? "…"}</div>}
        </div>
      )}
    </div>
  );
}

function drawTile(
  ctx: CanvasRenderingContext2D,
  slot: Slot,
  x: number,
  y: number,
  w: number,
  h: number,
  depth: number,
): void {
  const child = slot.child;
  ctx.save();

  const base = child.isAggregate ? "#334155" : colorForName(child.name);
  ctx.fillStyle = base;
  ctx.fillRect(x, y, w, h);

  // Nested levels darken slightly so depth reads at a glance.
  if (depth > 0) {
    ctx.fillStyle = "#020617";
    ctx.globalAlpha = Math.min(0.35, depth * 0.09);
    ctx.fillRect(x, y, w, h);
    ctx.globalAlpha = 1;
  }

  // Progressive-fill state: incomplete directories render hatched/dimmed.
  if (!child.complete && !child.isAggregate) {
    ctx.save();
    ctx.globalAlpha = 0.55;
    ctx.beginPath();
    ctx.rect(x, y, w, h);
    ctx.clip();
    ctx.strokeStyle = "#020617";
    ctx.lineWidth = 2;
    for (let d = -h; d < w; d += 8) {
      ctx.beginPath();
      ctx.moveTo(x + d, y);
      ctx.lineTo(x + d + h, y + h);
      ctx.stroke();
    }
    ctx.restore();
  }

  ctx.strokeStyle = "#020617";
  ctx.lineWidth = 1;
  ctx.strokeRect(x + 0.5, y + 0.5, Math.max(0, w - 1), Math.max(0, h - 1));

  // Marked tiles are drawn materially smaller than their true share (see
  // compressAreas); a corner notch says so without stealing label space.
  if (slot.capped && w > 12 && h > 12) {
    ctx.fillStyle = "#f8fafc";
    ctx.globalAlpha = 0.5;
    ctx.beginPath();
    ctx.moveTo(x + w - 10, y + h);
    ctx.lineTo(x + w, y + h - 10);
    ctx.lineTo(x + w, y + h);
    ctx.closePath();
    ctx.fill();
    ctx.globalAlpha = 1;
  }

  if (w > 40 && h > 14) {
    ctx.fillStyle = "#f8fafc";
    ctx.font = "12px system-ui, sans-serif";
    ctx.textBaseline = "top";

    // Size sits on the same line as the name, right-aligned, so a folder reads as
    // "node_modules            1.2 GB" the way WizTree presents it. It only drops
    // to a second line when the tile is too narrow to hold both.
    const sizeText = `${child.complete === false ? ">" : ""}${humanSize(child.size)}`;
    const sizeW = ctx.measureText(sizeText).width;
    const inline = w - 8 - sizeW - 10 > 28;

    if (inline) {
      ctx.fillText(clipText(ctx, child.name, w - 8 - sizeW - 10), x + 4, y + 2);
      ctx.globalAlpha = 0.8;
      ctx.textAlign = "right";
      ctx.fillText(sizeText, x + w - 4, y + 2);
      ctx.textAlign = "left";
      ctx.globalAlpha = 1;
    } else {
      ctx.fillText(clipText(ctx, child.name, w - 8), x + 4, y + 2);
      if (h > 32) {
        ctx.globalAlpha = 0.85;
        ctx.fillText(sizeText, x + 4, y + 18);
      }
    }
  }

  ctx.restore();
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
