// aerogel_export.h reads exported.h and schema.h twice each, emitting the glue
// wrappers, the function table (__aerogel_export_functions) and the message
// descriptor table (__aerogel_export_messages) the host marshals at load time.
// This must happen in exactly one translation unit; the function bodies live in
// scan.c and os_hooks.c.
#include "aerogel.h"
#include "aerogel_export.h"
