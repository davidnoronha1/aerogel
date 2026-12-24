import { expect, test } from "bun:test";
import { createPopout } from "../src/popout";

const bar = { barHeight: 34, gap: 6, maxHeight: 520 };
const box = { left: 15, top: 40, width: 360, height: 130 };

test("hover, measured panel and dismissal send distinct surface changes in order", () => {
  const sent = [];
  const panel = createPopout({ ...bar, send: s => { sent.push(s); } });
  panel.prepare();
  panel.show(box);
  panel.show(box);
  panel.hide();
  panel.dispose();
  panel.show(box);
  expect(sent).toEqual([
    { height: 560, keyboard: 1 },
    { height: 560, keyboard: 1, x: 15, y: 34, w: 360, h: 136 },
    { height: 34, keyboard: 0 },
  ]);
});

test("clip fractional bounds at the surface edges and allow mouse-only panels", () => {
  let surface;
  const panel = createPopout({ ...bar, keyboard: false, send: s => { surface = s; } });
  panel.show({ ...box, left: -12.5, height: 800 });
  expect(surface).toEqual({ height: 560, keyboard: 0, x: 0, y: 34, w: 348, h: 526 });
});

test("disposing waits for an outstanding expansion before shrinking", async () => {
  const heights = [];
  const open = Promise.withResolvers();
  const closed = Promise.withResolvers();
  const panel = createPopout({ ...bar, send({ height }) {
    heights.push(height);
    if (height === 560) return open.promise;
    closed.resolve();
  } });
  panel.show(box);
  panel.dispose();
  expect(heights).toEqual([560]);
  open.resolve();
  await closed.promise;
  expect(heights).toEqual([560, 34]);
});

test("element measurements follow resize events until disposal", () => {
  let resize, connected;
  const originalWindow = globalThis.window;
  const originalObserver = globalThis.ResizeObserver;
  globalThis.window = new EventTarget();
  globalThis.ResizeObserver = class {
    constructor(callback) { resize = callback; }
    observe(target) { connected = target; }
    disconnect() { connected = undefined; }
  };
  try {
    const sent = [];
    const panel = createPopout({ ...bar, send: s => { sent.push(s); } });
    const bounds = { ...box };
    const element = { getBoundingClientRect: () => bounds };
    panel.show(element);
    expect(connected).toBe(element);
    bounds.height = 200;
    resize();
    bounds.left = 50;
    window.dispatchEvent(new Event("resize"));
    panel.dispose();
    expect(connected).toBeUndefined();
    resize();
    window.dispatchEvent(new Event("resize"));
    expect(sent.map(s => [s.x, s.h])).toEqual([[15, 136], [15, 206], [50, 206], [undefined, undefined]]);
  } finally {
    globalThis.window = originalWindow;
    globalThis.ResizeObserver = originalObserver;
  }
});

test("the bridge supplies the strip height and receives only the latest pre-handshake state", async () => {
  const original = globalThis.aerogel;
  const doc = globalThis.document;
  const props = {};
  const sent = [];
  const ready = Promise.withResolvers();
  globalThis.document = { documentElement: { style: { setProperty(k, v) { props[k] = v; } } } };
  globalThis.aerogel = {
    ready: ready.promise,
    async setPopout(surface) { sent.push(surface); },
  };
  try {
    const panel = createPopout({ gap: 5, maxHeight: 200 });
    panel.prepare();
    panel.show({ left: 15, width: 100, height: 80 });
    expect(sent).toEqual([]);
    globalThis.aerogel.popoutHeight = 42;
    ready.resolve();
    await ready.promise;
    expect(sent).toEqual([{ height: 247, keyboard: 1, x: 15, y: 42, w: 100, h: 85 }]);
    expect(props["--aerogel-bar-height"]).toBe("42px");
    expect(props["--aerogel-popout-gap"]).toBe("5px");
    panel.dispose();
    await Bun.sleep(0);
    expect(sent.at(-1)).toEqual({ height: 42, keyboard: 0 });
  } finally {
    globalThis.aerogel = original;
    globalThis.document = doc;
  }
});
