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
