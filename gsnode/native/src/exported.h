#include "app.pb-c.h"

void get_gs_info(GsInfo *output);
void get_gs_elements(GsElementsInfo *elements_info);

AEROGEL_BEGIN_EXPORT
AEROGEL_EXPORTA(get_gs_info, gs_info, GsInfo)
AEROGEL_EXPORTA(get_gs_elements, gs_elements_info, GsElementsInfo)
AEROGEL_END_EXPORT
