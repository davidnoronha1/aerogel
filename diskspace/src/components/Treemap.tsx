import { useCallback, useEffect, useRef, useState } from "react";
import { squarify, type LayoutRect } from "../hooks/useTreemapLayout";
import { getNodePath, AGGREGATE_NODE_ID, type TreeNodeChild } from "../services/diskscan";
import { humanSize } from "../lib/format";

const TRANSITION_MS = 250;
const HOVER_DEBOUNCE_MS = 150;

function easeOutCubic(t: number): number {
  return 1 - Math.pow(1 - t, 3);
}

const COLORS = ["#3b82f6", "#8b5cf6", "#ec4899", "#f59e0b", "#10b981", "#06b6d4", "#ef4444", "#84cc16"];
function colorForName(name: string): string {
  let h = 0;
  for (let i = 0; i < name.length; i++) h = (h * 31 + name.charCodeAt(i)) >>> 0;
  return COLORS[h % COLORS.length];
}

interface DisplayRect {
  id: number;
  fromX: number;
  fromY: number;
  fromW: number;
  fromH: number;
  toX: number;
  toY: number;
  toW: number;
  toH: number;
  startTime: number;
  isNew: boolean;
  child: TreeNodeChild;
}

interface HoverInfo {
  child: TreeNodeChild;
  clientX: number;
  clientY: number;
  path: string | null;
}

export interface TreemapProps {
  nodeChildren: TreeNodeChild[];
  onDrillDown: (nodeId: number, name: string) => void;
  onHoverChange?: (child: TreeNodeChild | null) => void;
}

export default function Treemap({ nodeChildren, onDrillDown, onHoverChange }: TreemapProps) {
  const canvasRef = useRef<HTMLCanvasElement>(null);
  const containerRef = useRef<HTMLDivElement>(null);
  const rectsRef = useRef<DisplayRect[]>([]);
  const rafRef = useRef<number | null>(null);
  const sizeRef = useRef({ w: 0, h: 0 });
  const [hover, setHover] = useState<HoverInfo | null>(null);
  const hoverTimerRef = useRef<number | null>(null);
  const hoverPathCacheRef = useRef<Map<number, string>>(new Map());

  const draw = useCallback(() => {
    const canvas = canvasRef.current;
    const container = containerRef.current;
    if (!canvas || !container) return;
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
    ctx.setTransform(dpr, 0, 0, dpr, 0, 0);
    ctx.clearRect(0, 0, w, h);

    const now = performance.now();
    for (const r of rectsRef.current) {
      const g = currentGeometry(r, now);
      const opacity = r.isNew ? Math.min(1, (now - r.startTime) / TRANSITION_MS) : 1;
      drawRect(ctx, g, r.child, opacity);
    }
  }, []);

  const startAnimationLoop = useCallback(() => {
    if (rafRef.current !== null) return;
    const step = () => {
      draw();
      const now = performance.now();
      const stillAnimating = rectsRef.current.some((r) => now - r.startTime < TRANSITION_MS);
      if (stillAnimating) {
        rafRef.current = requestAnimationFrame(step);
      } else {
        rafRef.current = null;
      }
    };
    rafRef.current = requestAnimationFrame(step);
  }, [draw]);

  const retarget = useCallback(() => {
    const { w, h } = sizeRef.current;
    if (w <= 0 || h <= 0) return;

    const items = nodeChildren
      .filter((c) => c.size > 0)
      .map((c) => ({ id: c.isAggregate ? AGGREGATE_NODE_ID : c.nodeId, value: c.size }));
    const layout = squarify(items, 0, 0, w, h);
    const now = performance.now();
    const prevById = new Map(rectsRef.current.map((r) => [r.id, r]));
    const childById = new Map(
      nodeChildren.map((c) => [c.isAggregate ? AGGREGATE_NODE_ID : c.nodeId, c] as [number, TreeNodeChild]),
    );

    const next: DisplayRect[] = layout.map((r: LayoutRect) => {
      const prev = prevById.get(r.id);
      const from = prev ? currentGeometry(prev, now) : { x: r.x, y: r.y, w: r.w, h: r.h };
      return {
        id: r.id,
        fromX: from.x,
        fromY: from.y,
        fromW: from.w,
        fromH: from.h,
        toX: r.x,
        toY: r.y,
        toW: r.w,
        toH: r.h,
        startTime: now,
        isNew: !prev,
        child: childById.get(r.id)!,
      };
    });
    rectsRef.current = next;
    startAnimationLoop();
  }, [nodeChildren, startAnimationLoop]);

  useEffect(() => {
    retarget();
  }, [retarget]);

  // Latest-callback ref so the ResizeObserver (set up once, on mount) always calls
  // the current `retarget` — which closes over the current `nodeChildren` — instead
  // of a stale one frozen at mount time.
  const retargetRef = useRef(retarget);
  useEffect(() => {
    retargetRef.current = retarget;
  }, [retarget]);

  // Track container size via ResizeObserver (not React state, to avoid re-render churn —
  // the canvas draw loop reads sizeRef directly every frame).
  useEffect(() => {
    const el = containerRef.current;
    if (!el) return;
    const ro = new ResizeObserver((entries) => {
      const { width, height } = entries[0].contentRect;
      sizeRef.current = { w: width, h: height };
      retargetRef.current();
    });
    ro.observe(el);
    return () => ro.disconnect();
  }, []);

  const rectAtPoint = useCallback((px: number, py: number): DisplayRect | null => {
    // Hit-test against target geometry (the settled layout), not the mid-animation
    // frame — a simple, stable point-in-rect scan over at most ~200 entries.
    for (const r of rectsRef.current) {
      if (px >= r.toX && px <= r.toX + r.toW && py >= r.toY && py <= r.toY + r.toH) {
        return r;
      }
    }
    return null;
  }, []);

  const lastHoverIdRef = useRef<number | null>(null);

  const handleMouseMove = useCallback(
    (e: React.MouseEvent<HTMLCanvasElement>) => {
      const rect = canvasRef.current?.getBoundingClientRect();
      if (!rect) return;
      const px = e.clientX - rect.left;
      const py = e.clientY - rect.top;
      const hit = rectAtPoint(px, py);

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

      setHover((prevHover) => {
        if (prevHover && prevHover.child.nodeId === hit.child.nodeId && prevHover.child.isAggregate === hit.child.isAggregate) {
          return { ...prevHover, clientX: e.clientX, clientY: e.clientY };
        }
        return { child: hit.child, clientX: e.clientX, clientY: e.clientY, path: null };
      });

      if (hoverTimerRef.current !== null) window.clearTimeout(hoverTimerRef.current);
      if (hit.child.isAggregate) return; // non-interactive: tooltip shows name/size only, no path lookup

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
    [rectAtPoint, onHoverChange],
  );

  const handleMouseLeave = useCallback(() => {
    setHover(null);
    lastHoverIdRef.current = null;
    onHoverChange?.(null);
    if (hoverTimerRef.current !== null) window.clearTimeout(hoverTimerRef.current);
  }, [onHoverChange]);

  const handleClick = useCallback(
    (e: React.MouseEvent<HTMLCanvasElement>) => {
      const rect = canvasRef.current?.getBoundingClientRect();
      if (!rect) return;
      const hit = rectAtPoint(e.clientX - rect.left, e.clientY - rect.top);
      // Symlinked dirs are sized-as-leaf and never scanned into (see native/src/scan.c),
      // so drilling into one would just show a confusingly empty folder — skip it.
      if (!hit || hit.child.isAggregate || !hit.child.isDir || hit.child.isSymlink) return;
      onDrillDown(hit.child.nodeId, hit.child.name);
    },
    [rectAtPoint, onDrillDown],
  );

  return (
    <div className="treemap" ref={containerRef}>
      <canvas
        ref={canvasRef}
        className="treemap__canvas"
        onMouseMove={handleMouseMove}
        onMouseLeave={handleMouseLeave}
        onClick={handleClick}
      />
      {hover && (
        <div
          className="treemap__tooltip"
          style={{ left: hover.clientX + 16, top: hover.clientY + 16 }}
        >
          <div className="treemap__tooltip-name">
            {hover.child.isAggregate ? `${hover.child.name}` : hover.child.name}
          </div>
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

function currentGeometry(r: DisplayRect, now: number): { x: number; y: number; w: number; h: number } {
  const t = Math.min(1, (now - r.startTime) / TRANSITION_MS);
  const e = easeOutCubic(t);
  return {
    x: r.fromX + (r.toX - r.fromX) * e,
    y: r.fromY + (r.toY - r.fromY) * e,
    w: r.fromW + (r.toW - r.fromW) * e,
    h: r.fromH + (r.toH - r.fromH) * e,
  };
}

function drawRect(
  ctx: CanvasRenderingContext2D,
  g: { x: number; y: number; w: number; h: number },
  child: TreeNodeChild,
  opacity: number,
): void {
  if (g.w < 0.5 || g.h < 0.5) return;

  ctx.save();
  ctx.globalAlpha = opacity;

  const baseColor = child.isAggregate ? "#334155" : colorForName(child.name);
  ctx.fillStyle = baseColor;
  ctx.fillRect(g.x, g.y, g.w, g.h);

  // Progressive-fill state: incomplete directories render hatched/dimmed.
  if (!child.complete && !child.isAggregate) {
    ctx.save();
    ctx.globalAlpha = opacity * 0.55;
    ctx.fillStyle = "#020617";
    ctx.beginPath();
    ctx.rect(g.x, g.y, g.w, g.h);
    ctx.clip();
    const step = 8;
    ctx.strokeStyle = "#020617";
    ctx.lineWidth = 2;
    for (let d = -g.h; d < g.w; d += step) {
      ctx.beginPath();
      ctx.moveTo(g.x + d, g.y);
      ctx.lineTo(g.x + d + g.h, g.y + g.h);
      ctx.stroke();
    }
    ctx.restore();
  }

  ctx.strokeStyle = "#020617";
  ctx.lineWidth = 1;
  ctx.strokeRect(g.x + 0.5, g.y + 0.5, Math.max(0, g.w - 1), Math.max(0, g.h - 1));

  if (g.w > 40 && g.h > 18) {
    ctx.fillStyle = "#f8fafc";
    ctx.font = "12px system-ui, sans-serif";
    ctx.textBaseline = "top";
    const label = child.isAggregate ? child.name : child.name;
    const clipped = clipText(ctx, label, g.w - 8);
    ctx.fillText(clipped, g.x + 4, g.y + 4);
    if (g.h > 34) {
      ctx.globalAlpha = opacity * 0.85;
      ctx.fillText(`${child.complete === false ? ">" : ""}${humanSize(child.size)}`, g.x + 4, g.y + 20);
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
    const candidate = text.slice(0, mid) + "…";
    if (ctx.measureText(candidate).width <= maxWidth) lo = mid;
    else hi = mid - 1;
  }
  return lo > 0 ? text.slice(0, lo) + "…" : "";
}
