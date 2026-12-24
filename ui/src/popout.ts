/** The host forwards these measurements to its registered top-edge widget. */
export type PopoutSurface = {
  height: number;
  keyboard: 0 | 1;
} & ({ x: number; y: number; w: number; h: number } | { x?: never; y?: never; w?: never; h?: never });

export interface PopoutOptions {
  /** Override the widget height for a custom transport. */
  barHeight?: number;
  /** Distance between the strip and the panel. */
  gap?: number;
  /** Reserve this much room on hover, before the panel has been drawn. */
  maxHeight: number;
  /** Request on-demand keyboard focus while expanded. Defaults to true. */
  keyboard?: boolean;
  /** Optional custom transport. Aerogel's authenticated bridge is the default. */
  send?: (surface: PopoutSurface) => void | Promise<unknown>;
}

type Bounds = Pick<DOMRect, "left" | "width" | "height"> & { top?: number };

interface PopoutBridge {
  ready: Promise<unknown>;
  popoutHeight?: number;
  setPopout(surface: PopoutSurface): Promise<void>;
}

/**
 * One popout at a time below a bar. Call prepare on hover for first-click focus,
 * show once the panel mounts, hide when it closes and dispose on teardown.
 * show accepts the final bounds directly for panels with an animated transform.
 */
export function createPopout({ barHeight, gap = 0, maxHeight, keyboard = true, send }: PopoutOptions) {
  if (![gap, maxHeight].every(Number.isSafeInteger) || gap < 0 || maxHeight <= 0) {
    throw new RangeError("Expected a positive integer maxHeight and a non-negative gap");
  }
  if (barHeight !== undefined && (!Number.isSafeInteger(barHeight) || barHeight <= 0)) {
    throw new RangeError("Expected a positive integer barHeight");
  }

  const bridge = (globalThis as typeof globalThis & { aerogel?: PopoutBridge }).aerogel;
  if ((!send || !barHeight) && !bridge) throw new Error("Popouts require the Aerogel bridge or a custom send and barHeight");
  const transmit = send ?? ((surface: PopoutSurface) => bridge!.setPopout(surface));
  let strip = barHeight ?? 0;
  function setLayout() {
    if (typeof document === "undefined") return;
    document.documentElement.style.setProperty("--aerogel-bar-height", strip + "px");
    document.documentElement.style.setProperty("--aerogel-popout-gap", gap + "px");
  }
  // The page can mount before the authenticated manifest arrives. Only the
  // most recent intent matters at that point, especially if already hidden.
  let queued: (() => void) | undefined;
  if (strip) {
    setLayout();
  } else {
    void bridge!.ready.then(() => {
      if (!bridge!.popoutHeight) throw new Error("Enable popouts on the desktop widget");
      strip = bridge!.popoutHeight;
      setLayout();
      queued?.();
      queued = undefined;
    }).catch(error => console.error("Could not initialize popout", error));
  }

  let last = "";
  let pending: Promise<unknown> | undefined;
  let observer: ResizeObserver | undefined;
  let panel: Element | undefined;
  let disposed = false;

  // A slow open request must never arrive after a later close.
  function update(surface: PopoutSurface) {
    const key = JSON.stringify(surface);
    if (disposed || key === last) return;
    last = key;
    const result = pending ? pending.then(() => transmit(surface)) : transmit(surface);
    if (result && typeof result.then === "function") {
      pending = result.catch((error) => {
        if (last === key) last = "";
        console.error("Could not update popout", error);
      });
    }
  }

  function expand(box?: Bounds) {
    if (!strip) {
      queued = () => expand(box);
      return;
    }
    const fullHeight = strip + gap + maxHeight;
    const expanded = { height: fullHeight, keyboard: (keyboard ? 1 : 0) as 0 | 1 };
    if (!box || box.width <= 0 || box.height <= 0) return update(expanded);
    // Include the gap so crossing from the trigger into the panel keeps it open.
    const x = Math.max(0, Math.floor(box.left));
    const w = Math.ceil(box.left + box.width) - x;
    const h = Math.min(fullHeight, Math.ceil((box.top ?? strip + gap) + box.height)) - strip;
    if (w > 0 && h > 0) update({ ...expanded, x, y: strip, w, h });
    else update(expanded);
  }

  function measure() {
    if (panel) expand(panel.getBoundingClientRect());
  }

  function detach() {
    if (!panel) return;
    observer?.disconnect();
    window.removeEventListener("resize", measure);
    panel = undefined;
  }

  function hide() {
    detach();
    if (!strip) queued = hide;
    else update({ height: strip, keyboard: 0 });
  }

  return {
    prepare() {
      detach();
      expand();
    },
    show(target: Element | Bounds) {
      if (disposed) return;
      if ("getBoundingClientRect" in target) {
        if (target !== panel) {
          detach();
          panel = target;
          observer ??= new ResizeObserver(measure);
          observer.observe(panel, { box: "border-box" });
          window.addEventListener("resize", measure);
        }
        measure();
      } else {
        detach();
        expand(target);
      }
    },
    hide,
    dispose() {
      hide();
      disposed = true;
    },
  };
}
