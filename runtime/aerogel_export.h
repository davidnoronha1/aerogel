// Function export glue. Include this from exactly ONE translation unit per
// library, after defining your schema; it emits the per-function wrappers, the
// message table, and the descriptor tables the host marshals at load time.
//
//     #include "aerogel.h"
//     #include "schema.h"          // AEROGEL_MESSAGE(...) lines
//     #include "aerogel_export.h"  // reads exported.h three times
//
// exported.h declares the app's functions and lists them:
//
//     void get_tree_node(aerogel_arena *a, const get_tree_node_request *in, tree_node_children *out);
//     void start_scan(const start_scan_request *in, uint32_t token);
//
//     AEROGEL_BEGIN_EXPORT
//     AEROGEL_EXPORT      (get_tree_node, get_tree_node_request, tree_node_children)
//     AEROGEL_EXPORT_ASYNC(start_scan,    start_scan_request,    scan_result)
//     AEROGEL_END_EXPORT
//
// AEROGEL_EXPORT / AEROGEL_EXPORTA are synchronous: the function runs on the
// dispatch call and its return value IS the reply.
//
// AEROGEL_EXPORT_ASYNC / AEROGEL_EXPORTA_ASYNC are for work that outlives the
// call — anything that wants to run on its own thread rather than block the
// caller. Such a function takes a uint32_t token instead of an output pointer
// and returns nothing itself:
//
//     void start_scan(const start_scan_request *input, uint32_t token) {
//         if (bad_path) {
//             start_scan_complete(token, &(scan_result){ .ok = false, ... });
//             return;                       // synchronous failure: fine
//         }
//         my_state *s = malloc(sizeof *s);
//         s->token = token;
//         ...
//         platform_thread_start(run_scan, s);  // returns immediately
//     }
//
//     // on the background thread, once done:
//     start_scan_complete(token, &(scan_result){ .ok = true, ... });
//
// start_scan_complete() (generated per AEROGEL_EXPORT_ASYNC/AEROGEL_EXPORTA_ASYNC
// line, named fn##_complete) is what actually delivers the reply — the host
// holds the caller's promise open on that token until it's called, whether
// that happens inline (fast validation error) or minutes later from another
// thread. There is deliberately no separate "accepted" reply: exactly one
// reply is ever sent per call, sync or async alike, so the JS side needs no
// different code path — the same call()/callFn() promise just resolves late.
//
// fn##_complete only supports scalar-only (no ag_str/ag_array) output types
// today — it's a flat memcpy into the arena, not a builder. A result needing
// strings or nested messages needs its own arena built and handed to the host
// directly (not yet wired up; not needed until an async function wants one).
//
// The AerogelFnDef ABI is unchanged from the protobuf glue for synchronous
// functions — the host still just moves (bytes in) -> (bytes out) and does
// not care what the format is.
//
// Note the output struct handed to a *synchronous* function is a STACK local,
// copied into the arena once you return. It has to be: your first ag_str() can
// realloc the arena, and a pointer into it would dangle for every write after
// that. Offsets survive a realloc, so the strings and arrays you allocate stay
// valid — it is only the root struct's address that cannot be held.

#ifndef AEROGEL_EXPORT_H
#define AEROGEL_EXPORT_H

#include "aerogel.h"

struct AerogelFnDef {
    void (*funcPtr)(uint8_t *, uint32_t, uint8_t **, uint32_t *);
    const char *name;
    const char *input_type;
    const char *output_type;
};

// Async functions have a different call ABI (a token instead of an output
// pointer, no synchronous return value) so they get their own table rather
// than overloading AerogelFnDef.
struct AerogelAsyncFnDef {
    void (*funcPtr)(uint8_t *, uint32_t, uint32_t);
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

// fn##_complete is generated here (not in a later pass) because it has to be
// visible to `fn`'s own body, which calls it — possibly inline, for a
// synchronous validation failure.
#define AEROGEL_EXPORT_ASYNC(fn, in_t, out_t)                                  \
    void fn##_complete(uint32_t token, const out_t *value) {                   \
        aerogel_arena a;                                                       \
        if (!ag_arena_init(&a, sizeof(out_t) + 64)) return;                    \
        uint32_t _root = AG_RESERVE_ROOT(&a, out_t);                           \
        memcpy(a.buf + _root, value, sizeof(out_t));                           \
        if (a.failed) { free(a.buf); return; }                                 \
        if (__ag_host && __ag_host->async_result)                              \
            __ag_host->async_result(__ag_host->ctx, token, a.buf, a.len);      \
        else free(a.buf);                                                      \
    }                                                                          \
    void fn##_async_glue(uint8_t *in, uint32_t inLen, uint32_t token) {        \
        const in_t *input = (const in_t *)ag_validate_root(&in_t##__desc, in, inLen); \
        if (!input) { if (__ag_host && __ag_host->async_result) __ag_host->async_result(__ag_host->ctx, token, NULL, 0); return; } \
        fn(input, token);                                                      \
    }

#define AEROGEL_EXPORTA_ASYNC(fn, out_t)                                       \
    void fn##_complete(uint32_t token, const out_t *value) {                   \
        aerogel_arena a;                                                       \
        if (!ag_arena_init(&a, sizeof(out_t) + 64)) return;                    \
        uint32_t _root = AG_RESERVE_ROOT(&a, out_t);                           \
        memcpy(a.buf + _root, value, sizeof(out_t));                           \
        if (a.failed) { free(a.buf); return; }                                 \
        if (__ag_host && __ag_host->async_result)                              \
            __ag_host->async_result(__ag_host->ctx, token, a.buf, a.len);      \
        else free(a.buf);                                                      \
    }                                                                          \
    void fn##_async_glue(uint8_t *in, uint32_t inLen, uint32_t token) {        \
        (void)in; (void)inLen;                                                 \
        fn(token);                                                             \
    }

#include "exported.h"

#undef AEROGEL_EXPORT
#undef AEROGEL_EXPORTA
#undef AEROGEL_EXPORT_ASYNC
#undef AEROGEL_EXPORTA_ASYNC
#undef AEROGEL_BEGIN_EXPORT
#undef AEROGEL_END_EXPORT

// --- pass 2: the sync function table ---------------------------------------

#define AEROGEL_BEGIN_EXPORT static struct AerogelFnDef __aerogel_fn_defs[] = {
#define AEROGEL_EXPORT(fn, in_t, out_t) \
    { fn##_glue, #fn, #in_t, #out_t },
#define AEROGEL_EXPORTA(fn, out_t) \
    { fn##_glue, #fn, "void", #out_t },
#define AEROGEL_EXPORT_ASYNC(fn, in_t, out_t)
#define AEROGEL_EXPORTA_ASYNC(fn, out_t)
#define AEROGEL_END_EXPORT                                  \
    { NULL, NULL, NULL, NULL } };                           \
    struct AerogelFnDef *__aerogel_export_functions(void) { \
        return __aerogel_fn_defs;                           \
    }

#include "exported.h"

#undef AEROGEL_EXPORT
#undef AEROGEL_EXPORTA
#undef AEROGEL_EXPORT_ASYNC
#undef AEROGEL_EXPORTA_ASYNC
#undef AEROGEL_BEGIN_EXPORT
#undef AEROGEL_END_EXPORT

// --- pass 3: the async function table ---------------------------------------
//
// Empty on any library that declares no AEROGEL_EXPORT_ASYNC/EXPORTA_ASYNC
// lines (every current one except diskspace) — __aerogel_export_async_functions
// still exists and just returns a single sentinel, so the host's lookup is
// unconditional rather than another optional-export branch.

#define AEROGEL_BEGIN_EXPORT static struct AerogelAsyncFnDef __aerogel_async_fn_defs[] = {
#define AEROGEL_EXPORT(fn, in_t, out_t)
#define AEROGEL_EXPORTA(fn, out_t)
#define AEROGEL_EXPORT_ASYNC(fn, in_t, out_t) \
    { fn##_async_glue, #fn, #in_t, #out_t },
#define AEROGEL_EXPORTA_ASYNC(fn, out_t) \
    { fn##_async_glue, #fn, "void", #out_t },
#define AEROGEL_END_EXPORT                                              \
    { NULL, NULL, NULL, NULL } };                                       \
    struct AerogelAsyncFnDef *__aerogel_export_async_functions(void) {  \
        return __aerogel_async_fn_defs;                                 \
    }

#include "exported.h"

#undef AEROGEL_EXPORT
#undef AEROGEL_EXPORTA
#undef AEROGEL_EXPORT_ASYNC
#undef AEROGEL_EXPORTA_ASYNC
#undef AEROGEL_BEGIN_EXPORT
#undef AEROGEL_END_EXPORT

// --- message descriptor table ----------------------------------------------
//
// The host walks this at load time and forwards it to the browser, which
// compiles accessors from it. This is what replaces protoc / protobufjs-cli:
// the schema ships at runtime, derived from the very structs the C code uses.

#define F  AG_INIT_F
#define M  AG_INIT_M
#define A  AG_INIT_A
#define AS AG_INIT_AS
#define AEROGEL_MESSAGE(Name, ...) AEROGEL_MESSAGE_DEF(Name, __VA_ARGS__)
#include "schema.h"
#undef AEROGEL_MESSAGE
#undef F
#undef M
#undef A
#undef AS

#define AEROGEL_MESSAGE(Name, ...) &Name##__desc,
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
#define AEROGEL_MESSAGE(Name, ...) Name##__register();
#include "schema.h"
#undef AEROGEL_MESSAGE
    }
    return __aerogel_msg_defs;
}

#endif // AEROGEL_EXPORT_H
