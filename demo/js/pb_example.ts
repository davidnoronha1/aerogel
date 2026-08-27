import { hello_input, hello_output } from "./app";

declare global {
    interface Window {
        agLog: (kind: string, label: string, detail?: string) => void;
    }
}

document.querySelector("#protobuf_test")!.addEventListener("click", async () => {
    window.agLog("call", 'callFn("hello", ...)');
    try {
        const input = hello_input.create({ name: "Jeffery" });
        const buffer = hello_input.encode(input).finish();
        // @ts-ignore
        const resp: Uint8Array = await window["🦆"].callFn("hello", buffer);
        const decoded = hello_output.decode(resp);
        window.agLog("ok", "result:", JSON.stringify(decoded));
    } catch (e) {
        window.agLog("err", "error:", (e as Error).message);
    }
});
