import { gs_elements_info, type gs_element_info, gs_run_pipeline_request, gs_pipeline_output, gs_info } from "../proto/types";

async function getDuck(): Promise<any> {
  for (let i = 0; i < 50; i++) {
    const d = (window as any)['🦆'];
    if (d) {
      if (d.ready) await d.ready;
      return d;
    }
    await new Promise((r) => setTimeout(r, 100));
  }
  throw new Error("Aerogel native bridge (window['🦆']) is not available. Please launch via aerogel.");
}

export async function getGStreamerElements(): Promise<gs_element_info[]> {
  try {
    const duck = await getDuck();
    const response = await duck.callFn('get_gs_elements');
    const elements = gs_elements_info.decode(response);
    // @ts-ignore
    return elements.elements || [];
  } catch (err) {
    console.error("Failed to load GStreamer elements:", err);
    return [];
  }
}

export async function runPipeline(pipelineString: string): Promise<{ output: string; exitCode: number; error: string }> {
  const duck = await getDuck();
  const request = gs_run_pipeline_request.create({ pipeline: pipelineString });
  const requestData = gs_run_pipeline_request.encode(request).finish();

  const response = await duck.callFn('run_pipeline', requestData);
  const result = gs_pipeline_output.decode(response);

  return {
    output: result.output || "",
    exitCode: result.exitCode || 0,
    error: result.error || ""
  };
}

export async function stopPipeline(): Promise<void> {
  const duck = await getDuck();
  const response = await duck.callFn('stop_pipeline');
  gs_info.decode(response);
}

export async function onPipelineLog(callback: (logText: string) => void): Promise<() => void> {
  const duck = await getDuck();
  const decoder = new TextDecoder();
  console.log("[gsnode] subscribed to pipeline_log");
  const unsub = duck.onMessage("pipeline_log", (data: Uint8Array) => {
    const text = decoder.decode(data);
    console.log("[gsnode] pipeline_log chunk len", data.length, "text:", text.slice(0, 300).replaceAll("\x1b", "\\x1b"));
    callback(text);
  });
  console.log("[gsnode] onPipelineLog handler registered, total handlers:", (duck as any)._messageHandlers?.get("pipeline_log")?.size ?? 0);
  return unsub;
}

export async function getLogs(): Promise<string> {
  const duck = await getDuck();
  const response = await duck.callFn('get_logs');
  const result = gs_pipeline_output.decode(response);
  return result.output || "";
}
