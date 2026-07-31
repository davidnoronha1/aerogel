// Squarified treemap layout (Bruls, Huizing, van Wijk 2000).
// Pure function: a list of {id, value} items + a target rect -> laid-out rects.
// Operates on a single node's children only (already capped/sorted server-side),
// never the whole tree.

export interface LayoutInput {
  id: number;
  value: number;
}

export interface LayoutRect {
  id: number;
  x: number;
  y: number;
  w: number;
  h: number;
}

interface ScaledItem extends LayoutInput {
  area: number;
}

export function squarify(items: LayoutInput[], x: number, y: number, w: number, h: number): LayoutRect[] {
  const filtered = items.filter((i) => i.value > 0);
  if (filtered.length === 0 || w <= 0 || h <= 0) return [];

  const total = filtered.reduce((s, i) => s + i.value, 0);
  if (total <= 0) return [];

  const scale = (w * h) / total;
  const scaled: ScaledItem[] = filtered.map((i) => ({ ...i, area: i.value * scale }));

  const out: LayoutRect[] = [];
  layoutRemaining(scaled, x, y, w, h, out);
  return out;
}

function layoutRemaining(items: ScaledItem[], x: number, y: number, w: number, h: number, out: LayoutRect[]): void {
  let remaining = items;
  let rx = x;
  let ry = y;
  let rw = w;
  let rh = h;

  while (remaining.length > 0) {
    if (rw <= 0 || rh <= 0) {
      // No room left (rounding/degenerate case) — drop the rest rather than emit
      // zero/negative-size rects.
      break;
    }

    const shortSide = Math.min(rw, rh);
    let row: ScaledItem[] = [remaining[0]];
    let rowSum = remaining[0].area;

    // Greedily grow the row while doing so improves (or doesn't worsen) the
    // worst aspect ratio in the row — the core squarified-treemap heuristic.
    for (let i = 1; i < remaining.length; i++) {
      const next = remaining[i];
      const candidateRow = [...row, next];
      const candidateSum = rowSum + next.area;
      const currentWorst = worstRatioForRow(row, rowSum, shortSide);
      const candidateWorst = worstRatioForRow(candidateRow, candidateSum, shortSide);
      if (candidateWorst <= currentWorst) {
        row = candidateRow;
        rowSum = candidateSum;
      } else {
        break;
      }
    }

    const rowLength = rowSum / shortSide;
    if (rw >= rh) {
      let cy = ry;
      for (const item of row) {
        const itemH = item.area / rowLength;
        out.push({ id: item.id, x: rx, y: cy, w: rowLength, h: itemH });
        cy += itemH;
      }
      rx += rowLength;
      rw -= rowLength;
    } else {
      let cx = rx;
      for (const item of row) {
        const itemW = item.area / rowLength;
        out.push({ id: item.id, x: cx, y: ry, w: itemW, h: rowLength });
        cx += itemW;
      }
      ry += rowLength;
      rh -= rowLength;
    }

    remaining = remaining.slice(row.length);
  }
}

function worstRatioForRow(row: ScaledItem[], rowSum: number, shortSide: number): number {
  const rowLength = rowSum / shortSide;
  let worst = 1;
  for (const item of row) {
    const itemLength = item.area / rowLength;
    const ratio = Math.max(rowLength / itemLength, itemLength / rowLength);
    if (ratio > worst) worst = ratio;
  }
  return worst;
}

// ---------------------------------------------------------------------------
// Area compression
// ---------------------------------------------------------------------------
//
// A folder is often dominated by one entry (node_modules at 94%), which squashes
// every sibling into an unreadable sliver. The obvious fix — clamp the biggest
// tile to some maximum share — is wrong, and badly so: clamping frees area that
// has to go *somewhere*, and with few siblings it lands on whatever is left. A
// folder holding an 88.5 MB binary and a 24 B stub gave the stub 40% of the
// canvas, because it was the only other child. A cap is not monotonic in size.
//
// Instead, compress the dynamic range: displayed area is proportional to
// size^gamma. That is strictly monotonic (bigger is always bigger, and equal
// sizes are always equal), so size never stops mattering, while a big gamma
// gap still shrinks dramatically:
//
//   88.5 MB vs 24 B   true ratio 3.7e6 : 1   at gamma 0.7  ->  ~4e4 : 1  (invisible)
//   94% vs 199 others                        at gamma 0.7  ->  ~50% vs 50%
//
// Sizes are normalised before the power so the result is scale-invariant: the
// same folder lays out identically whether measured in bytes or megabytes.

export interface CompressedItem extends LayoutInput {
  /** True when this tile is drawn materially smaller than its true share, so the
   *  renderer can mark it — the only case a viewer is likely to misread. */
  shrunk: boolean;
}

export function compressAreas(items: LayoutInput[], gamma: number): CompressedItem[] {
  const plain = () => items.map((i) => ({ ...i, shrunk: false }));
  if (items.length <= 1 || !(gamma > 0) || gamma >= 1) return plain();

  const values = items.map((i) => (i.value > 0 ? i.value : 0));
  const total = values.reduce((a, b) => a + b, 0);
  if (total <= 0) return plain();

  const weights = values.map((v) => Math.pow(v / total, gamma));
  const wsum = weights.reduce((a, b) => a + b, 0);
  if (!(wsum > 0)) return plain();

  return items.map((it, i) => {
    const trueFrac = values[i] / total;
    const shown = weights[i] / wsum;
    return { ...it, value: shown, shrunk: trueFrac > 0.05 && shown < trueFrac * 0.75 };
  });
}
