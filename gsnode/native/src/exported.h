#include "app.pb-c.h"

void get_gs_info(GsInfo *output);
void get_gs_elements(GsElementsInfo *elements_info);
void run_pipeline(GsRunPipelineRequest *request, GsPipelineOutput *output);
void stop_pipeline(GsInfo *output);

AEROGEL_BEGIN_EXPORT
AEROGEL_EXPORTA(get_gs_info, gs_info, GsInfo)
AEROGEL_EXPORTA(get_gs_elements, gs_elements_info, GsElementsInfo)
AEROGEL_EXPORT(run_pipeline, gs_run_pipeline_request, gs_pipeline_output, GsPipelineOutput)
AEROGEL_EXPORTA(stop_pipeline, gs_info, GsInfo)
AEROGEL_END_EXPORT
