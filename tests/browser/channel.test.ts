// `aerogel.Channel` in shim.js, against a fake bridge. Run with `bun test`.
import { expect, test } from "bun:test";

let socket: any;
class FakeSocket {
  constructor() { socket = this; }
  send() {}
}
const page: any = globalThis;
page.window = page;
page.location = { href: "http://localhost:1/", origin: "http://localhost:1" };
page.WebSocket = FakeSocket;
page.AEROGEL = { compileSchema: () => ({}) };
const source = await Bun.file(new URL("../../src-zig/browser/shim.js", import.meta.url)).text();
new Function(`${source.trim().replace(/;$/, "")}({ token: "t", url: "ws://x", origin: "http://localhost:1" })`)();

const manifest = (channels: object) => socket.onmessage({ data: JSON.stringify({ functions: [], messages: [], listens: {}, channels }) });
function publish(changed: object) {
  const name = new TextEncoder().encode("_aerogel/channels");
  const body = new TextEncoder().encode(JSON.stringify(changed));
  const frame = new Uint8Array(10 + name.length + body.length);
  const view = new DataView(frame.buffer);
  view.setUint16(4, 5, true);
  view.setUint16(8, name.length, true);
  frame.set(name, 10);
  frame.set(body, 10 + name.length);
  socket.onmessage({ data: frame.buffer });
}
const settle = () => new Promise((done) => setTimeout(done, 1));

test("a channel gets the latest value, then every later one, until closed", async () => {
  const seen: any[] = [];
  const early = new page.aerogel.Channel("lamp.level");
  early.onmessage = (event: MessageEvent) => seen.push(["early", event.data]);
  await settle();
  expect(seen).toEqual([]);
  manifest({ "lamp.level": 10, "lamp.name": null });
  expect(seen).toEqual([["early", 10]]);

  const late = new page.aerogel.Channel("lamp.level");
  late.addEventListener("message", (event: MessageEvent) => seen.push(["late", event.data]));
  await settle();
  expect(seen.splice(0)).toEqual([["early", 10], ["late", 10]]);

  early.onmessage = (event: MessageEvent) => seen.push(["replaced", event.data]);
  publish({ "lamp.level": 20 });
  await settle();
  expect(seen.splice(0)).toEqual([["replaced", 20], ["late", 20]]);

  early.close();
  publish({ "lamp.level": 30, "other": 1 });
  new page.aerogel.Channel("lamp.level").close();
  await settle();
  expect(seen).toEqual([["late", 30]]);
});
