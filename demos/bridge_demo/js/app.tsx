import { render } from "preact";
import { useLayoutEffect, useRef, useState } from "preact/hooks";
import { TypedBridgeClient } from "./aerogel-types";

const client = new TypedBridgeClient();

/** Each button logs `call`, runs, then logs the text it resolves to. */
const TESTS = [
  {
    label: "Hello Test",
    call: 'call("hello", { name: "Jeffery" })',
    run: async () => {
      const res = await client.hello({ name: "Jeffery" });
      return `reply: ${res.reply} (result: ${res.result})`;
    },
  },
  {
    label: "Packing Test",
    call: 'call("test_packing", ...)',
    run: async () => {
      await client.testPacking({
        value: 100,
        name: "Packing Test payload",
        isActive: true,
        child: { age: 10, parent: { firstName: "Alice", lastName: "Smith" } },
        numbers: [10, 20, 30, 42],
      });
      return "test_packing succeeded";
    },
  },
  {
    label: "Unpacking Test",
    call: 'call("test_unpacking", ...)',
    run: async () => "result: " + JSON.stringify(await client.testUnpacking({ name: "Query" })),
  },
  {
    label: "Test Bridge (send)",
    call: 'send("hello", ...)',
    run: async () => {
      await (window as any)["🦆"].send("hello", new TextEncoder().encode("hello from the page"));
      return "sent ok";
    },
  },
];

interface Line {
  time: string;
  kind: "call" | "ok" | "err";
  text: string;
}

function App() {
  const [lines, setLines] = useState<Line[]>([]);
  const output = useRef<HTMLDivElement>(null);

  useLayoutEffect(() => {
    output.current!.scrollTop = output.current!.scrollHeight;
  }, [lines]);

  const log = (kind: Line["kind"], text: string) =>
    setLines((prev) => [...prev, { time: new Date().toLocaleTimeString(), kind, text }]);

  const run = async (test: (typeof TESTS)[number]) => {
    log("call", test.call);
    try {
      log("ok", await test.run());
    } catch (e: any) {
      log("err", "error: " + e.message);
    }
  };

  return (
    <>
      <h2>🌬️ Aerogel Bridge Demo (Pure Zig)</h2>
      <div class="btn-row">
        {TESTS.map((test) => (
          <button key={test.label} onClick={() => run(test)}>
            {test.label}
          </button>
        ))}
        <button id="clearOutput" onClick={() => setLines([])}>
          Clear
        </button>
      </div>
      <div id="output" ref={output}>
        {lines.map((line, i) => (
          <div key={i}>
            <span class="ts">[{line.time}]</span> <span class={line.kind}>{line.text}</span>
          </div>
        ))}
      </div>
    </>
  );
}

render(<App />, document.body);
