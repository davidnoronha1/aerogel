#include "app.pb-c.h"

void hello(const HelloInput *input, HelloOutput *output);

AEROGEL_BEGIN_EXPORT
AEROGEL_EXPORT(hello, hello_input, hello_output, HelloOutput)
AEROGEL_END_EXPORT
