import { TypedBridgeClient } from "./aerogel-types";

const client = new TypedBridgeClient();

document.querySelector("#helloBtn")!.addEventListener("click", async () => {
  window.agLog("call", 'call("hello", { name: "Jeffery" })');
  try {
    const res = await client.hello({ name: "Jeffery" });
    window.agLog("ok", `reply: ${res.reply} (result: ${res.result})`);
  } catch (e: any) {
    window.agLog("err", "error: " + e.message);
  }
});

document.querySelector("#packingBtn")!.addEventListener("click", async () => {
  window.agLog("call", 'call("test_packing", ...)');
  try {
    await client.testPacking({
      value: 100,
      name: "Packing Test payload",
      isActive: true,
      child: {
        age: 10,
        parent: {
          firstName: "Alice",
          lastName: "Smith",
        },
      },
      numbers: [10, 20, 30, 42],
    });
    window.agLog("ok", "test_packing succeeded");
  } catch (e: any) {
    window.agLog("err", "error: " + e.message);
  }
});

document.querySelector("#unpackingBtn")!.addEventListener("click", async () => {
  window.agLog("call", 'call("test_unpacking", ...)');
  try {
    const res = await client.testUnpacking({ name: "Query" });
    window.agLog("ok", "result: " + JSON.stringify(res));
  } catch (e: any) {
    window.agLog("err", "error: " + e.message);
  }
});
