import { gs_elements_info, type gs_element_info, gs_run_pipeline_request, gs_pipeline_output, gs_info } from "../proto/types";

export async function getGStreamerElements(): Promise<gs_element_info[]> {
  const response = await (window as any)['🦆'].callFn('get_gs_elements')
  const elements = gs_elements_info.decode(response);
  // @ts-ignore
  return elements.elements;
}

export async function runPipeline(pipelineString: string): Promise<{ output: string; exitCode: number; error: string }> {
  const request = gs_run_pipeline_request.create({ pipeline: pipelineString });
  const requestData = gs_run_pipeline_request.encode(request).finish();

  // @ts-ignore
  const response = await window['🦆'].callFn('run_pipeline', requestData);
  const result = gs_pipeline_output.decode(response);

  return {
    output: result.output || "",
    exitCode: result.exitCode || 0,
    error: result.error || ""
  };
}

export async function stopPipeline(): Promise<void> {
  // @ts-ignore
  const response = await window['🦆'].callFn('stop_pipeline');
  gs_info.decode(response);
}
