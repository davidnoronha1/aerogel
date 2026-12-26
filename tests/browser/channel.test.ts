// `aerogel.Channel` in shim.js, against a fake bridge. Run with `bun test`.
import { expect, test } from "bun:test";

let socket: any;
const sent: any[] = [];
class FakeSocket {
  constructor() { socket = this; }
  onopen: any;
  send(text: string) { sent.push(JSON.parse(text)); }
}
const page: any = globalThis;
page.window = page;
page.location = { href: "http://localhost:1/", origin: "http://localhost:1" };
page.WebSocket = FakeSocket;
page.AEROGEL = { compileSchema: () => ({}) };
const source = await Bun.file(new URL("../../src-zig/browser/shim.js", import.meta.url)).text();
new Function(`${source.trim().replace(/;$/, "")}({ token: "t", url: "ws://x", origin: "http://localhost:1" })`)();

const receive = (message: object) => socket.onmessage({ data: JSON.stringify(message) });
const manifest = (channels: object) => {
  socket.onopen();
  expect(sent[0]).toEqual({ id: 1, method: "aerogel.hello", params: { token: "t" } });
  const functions = [{ name: "lamp.set", inputType: "json" }];
  receive({ id: 1, result: { functions, messages: [], listens: false, channels } });
};
const publish = (changed: object) => receive({ method: "aerogel.channels", params: changed });
const settle = () => new Promise((done) => setTimeout(done, 1));

test("a channel gets the latest value, then every later one, until closed", async () => {
  const seen: any[] = [];
  const early = new page.aerogel.Channel("lamp.level");
  early.onmessage = (event: MessageEvent) => seen.push(["early", event.data]);
  await settle();
  expect(seen).toEqual([]);
  manifest({ "lamp.level": 10, "lamp.name": null });
  await settle();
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

test("a call is answered by id, and an event reaches onMessage", async () => {
  const good = page.aerogel.call("lamp.set", { on: true });
  const bad = page.aerogel.call("lamp.set");
  await settle();
  const [a, b] = sent.slice(-2);
  expect(a).toEqual({ id: a.id, method: "lamp.set", params: { on: true } });
  expect(b.params).toEqual({});
  const refused = expect(bad).rejects.toThrow("TooBright");
  receive({ id: b.id, error: { code: "TooBright", message: "TooBright" } });
  receive({ id: a.id, result: { level: 3 } });
  expect(await good).toEqual({ level: 3 });
  await refused;
  await expect(page.aerogel.callRaw("lamp.set")).rejects.toThrow("use call()");

  const seen: any[] = [];
  page.aerogel.onMessage("launch", (args: any) => seen.push(args));
  receive({ method: "launch", params: { argv: ["x"] } });
  expect(seen).toEqual([{ argv: ["x"] }]);
  expect(page.aerogel.launchArgs).toEqual({ argv: ["x"] });

  // Bytes come in binary frames.
  const frame = new Uint8Array([0, 0, 0, 0, 0, 0, 1, 0, 3, 0, 108, 111, 103, 1, 2]);
  page.aerogel.onMessage("log", (bytes: Uint8Array) => seen.push([...bytes]));
  await socket.onmessage({ data: frame.buffer });
  expect(seen[1]).toEqual([1, 2]);
});
