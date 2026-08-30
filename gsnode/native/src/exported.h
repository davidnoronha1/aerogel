#include "app.pb-c.h"

void get_gs_info(GsInfo *output);
void get_gs_elements(GsElementsInfo *elements_info);
void run_pipeline(GsRunPipelineRequest *request, uint32_t token);
void stop_pipeline(GsInfo *output);
void get_logs(GsPipelineOutput *output);

AEROGEL_BEGIN_EXPORT
AEROGEL_EXPORTA(get_gs_info, gs_info, GsInfo)
AEROGEL_EXPORTA(get_gs_elements, gs_elements_info, GsElementsInfo)
AEROGEL_EXPORT_ASYNC(run_pipeline, gs_run_pipeline_request, gs_pipeline_output, GsPipelineOutput)
AEROGEL_EXPORTA(stop_pipeline, gs_info, GsInfo)
AEROGEL_EXPORTA(get_logs, gs_pipeline_output, GsPipelineOutput)
AEROGEL_END_EXPORT
