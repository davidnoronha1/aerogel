// Function export glue. Include this from exactly ONE translation unit per
// library, after defining your schema; it emits the per-function wrappers, the
// message table, and the descriptor tables the host marshals at load time.
//
//     #include "aerogel.h"
//     #include "schema.h"          // AEROGEL_MESSAGE(...) lines
//     #include "aerogel_export.h"  // reads exported.h twice
//
// exported.h declares the app's functions and lists them:
//
//     void start_scan(aerogel_arena *a, const start_scan_request *in, scan_ack *out);
//     void scan_step (aerogel_arena *a, scan_progress *out);
//
//     AEROGEL_BEGIN_EXPORT
//     AEROGEL_EXPORT (start_scan, start_scan_request, scan_ack)
//     AEROGEL_EXPORTA(scan_step,  scan_progress)          // no input
//     AEROGEL_END_EXPORT
//
// The AerogelFnDef ABI is unchanged from the protobuf glue — the host still just
// moves (bytes in) -> (bytes out) and does not care what the format is.
//
// Note the output struct handed to your function is a STACK local, copied into
// the arena once you return. It has to be: your first ag_str() can realloc the
// arena, and a pointer into it would dangle for every write after that. Offsets
// survive a realloc, so the strings and arrays you allocate stay valid — it is
// only the root struct's address that cannot be held.

#ifndef AEROGEL_EXPORT_H
#define AEROGEL_EXPORT_H

#include "aerogel.h"

struct AerogelFnDef {
    void (*funcPtr)(uint8_t *, uint32_t, uint8_t **, uint32_t *);
    const char *name;
    const char *input_type;
    const char *output_type;
};

const aerogel_host_api *__ag_host = NULL;

// Called by the host right after dlopen, before any function runs.
void __aerogel_set_host(const aerogel_host_api *api) { __ag_host = api; }

// Frees an arena buffer (or an AG_BLOB_OWNED payload) once it has been written
// to the wire.
void __aerogel_free_ptr(void *ptr) { free(ptr); }

// --- pass 1: wrappers ------------------------------------------------------

#define AEROGEL_BEGIN_EXPORT
#define AEROGEL_END_EXPORT

#define AEROGEL_EXPORT(fn, in_t, out_t)                                        \
    void fn##_glue(uint8_t *in, uint32_t inLen, uint8_t **out, uint32_t *outLen) { \
        *out = NULL; *outLen = 0;                                              \
        const in_t *input = (const in_t *)ag_validate_root(&in_t##__desc, in, inLen); \
        if (!input) return;              /* hostile or truncated input */      \
        aerogel_arena a;                                                       \
        if (!ag_arena_init(&a, 512)) return;                                   \
        uint32_t _root = AG_RESERVE_ROOT(&a, out_t);                           \
        out_t _out; memset(&_out, 0, sizeof _out);                             \
        fn(&a, input, &_out);                                                  \
        if (a.failed) { free(a.buf); return; }                                 \
        memcpy(a.buf + _root, &_out, sizeof _out);                             \
        *out = a.buf; *outLen = a.len;                                         \
    }

#define AEROGEL_EXPORTA(fn, out_t)                                             \
    void fn##_glue(uint8_t *in, uint32_t inLen, uint8_t **out, uint32_t *outLen) { \
        (void)in; (void)inLen;                                                 \
        *out = NULL; *outLen = 0;                                              \
        aerogel_arena a;                                                       \
        if (!ag_arena_init(&a, 512)) return;                                   \
        uint32_t _root = AG_RESERVE_ROOT(&a, out_t);                           \
        out_t _out; memset(&_out, 0, sizeof _out);                             \
        fn(&a, &_out);                                                         \
        if (a.failed) { free(a.buf); return; }                                 \
        memcpy(a.buf + _root, &_out, sizeof _out);                             \
        *out = a.buf; *outLen = a.len;                                         \
    }

#include "exported.h"

#undef AEROGEL_EXPORT
#undef AEROGEL_EXPORTA
#undef AEROGEL_BEGIN_EXPORT
#undef AEROGEL_END_EXPORT

// --- pass 2: the function table -------------------------------------------

#define AEROGEL_BEGIN_EXPORT static struct AerogelFnDef __aerogel_fn_defs[] = {
#define AEROGEL_EXPORT(fn, in_t, out_t) \
    { fn##_glue, #fn, #in_t, #out_t },
#define AEROGEL_EXPORTA(fn, out_t) \
    { fn##_glue, #fn, "void", #out_t },
#define AEROGEL_END_EXPORT                                  \
    { NULL, NULL, NULL, NULL } };                           \
    struct AerogelFnDef *__aerogel_export_functions(void) { \
        return __aerogel_fn_defs;                           \
    }

#include "exported.h"

#undef AEROGEL_EXPORT
#undef AEROGEL_EXPORTA
#undef AEROGEL_BEGIN_EXPORT
#undef AEROGEL_END_EXPORT

// --- message descriptor table ----------------------------------------------
//
// The host walks this at load time and forwards it to the browser, which
// compiles accessors from it. This is what replaces protoc / protobufjs-cli:
// the schema ships at runtime, derived from the very structs the C code uses.

#define AEROGEL_MESSAGE(Name, FIELDS) AEROGEL_MESSAGE_DEF(Name, FIELDS)
#include "schema.h"
#undef AEROGEL_MESSAGE

#define AEROGEL_MESSAGE(Name, FIELDS) &Name##__desc,
static ag_msg *const __aerogel_msg_defs[] = {
#include "schema.h"
    NULL
};
#undef AEROGEL_MESSAGE

// Descriptors are filled on first request rather than at static-init time, so
// this stays portable C with no __attribute__((constructor)).
ag_msg *const *__aerogel_export_messages(void) {
    static bool registered = false;
    if (!registered) {
        registered = true;
#define AEROGEL_MESSAGE(Name, FIELDS) Name##__register();
#include "schema.h"
#undef AEROGEL_MESSAGE
    }
    return __aerogel_msg_defs;
}

#endif // AEROGEL_EXPORT_H
