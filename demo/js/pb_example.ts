import { hello_input, hello_output } from "./app";

document.querySelector("#protobuf_test")!.addEventListener("click", async () => {
    const input = hello_input.create({ name: "Jeffery" });
    const buffer = hello_input.encode(input).finish();
     console.log(`HELLO1`)
    // @ts-ignore
    const resp: Uint8Array = await window["🦆"].callFn("hello", buffer);
    console.log(`HELLO2`)
    const output = hello_output.decode(resp);
    console.log("Response:", output);
});
