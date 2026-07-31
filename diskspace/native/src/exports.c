// native.h's AEROGEL_EXPORT/AEROGEL_EXPORTA macros (via the double-#include
// "exported.h" trick) generate the per-function glue wrappers plus the
// __aerogel_fn_defs[] table and __aerogel_export_functions() accessor that
// NativeCapablility.cs looks up by symbol name. This must happen in exactly
// one translation unit — the actual function bodies (start_scan, scan_step,
// ...) live in scan.c and os_hooks.c and are merely declared here via
// exported.h, so the linker resolves them across object files as usual.
#include "native.h"
