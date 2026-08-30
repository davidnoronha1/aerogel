#ifndef NATIVE_H
#define NATIVE_H

#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <stdbool.h>
#include <string.h>

struct AerogelFnDef {
    void (*funcPtr)(uint8_t*, uint32_t, uint8_t**, uint32_t*);
    const char *name;
    const char *input_type;
    const char *output_type;
};

struct AerogelAsyncFnDef {
    void (*funcPtr)(uint8_t*, uint32_t, uint32_t);
    const char *name;
    const char *input_type;
    const char *output_type;
};

typedef struct {
    uint64_t (*publish_blob)(void *ptr, uint32_t len, const char *mime, int mode);
    void (*send_message)(const char *name, const void *ptr, uint32_t len);
    void (*async_result)(uint32_t token, const void *ptr, uint32_t len);
} aerogel_host_api;

const aerogel_host_api *__ag_host = NULL;

void __aerogel_set_host(const aerogel_host_api *api) {
    __ag_host = api;
}

static inline void __aerogel_free_ptr_impl(void *ptr) { free(ptr); }
void __aerogel_free_ptr(void *ptr) { __aerogel_free_ptr_impl(ptr); }

// --- pass 1: wrappers ------------------------------------------------------
#define AEROGEL_BEGIN_EXPORT
#define AEROGEL_END_EXPORT

#define AEROGEL_EXPORTA(fn, outputSymbol, outputType) \
    void fn##_glue(uint8_t *inputData, uint32_t inputDataSize, uint8_t **outputData, uint32_t* outputDataSize) { \
        (void)inputData; (void)inputDataSize; \
        outputType outputIntermediate; \
        outputSymbol##__init(&outputIntermediate); \
        fn(&outputIntermediate); \
        *outputDataSize = outputSymbol##__get_packed_size(&outputIntermediate); \
        *outputData = malloc(*outputDataSize); \
        outputSymbol##__pack(&outputIntermediate, *outputData); \
    }

#define AEROGEL_EXPORT(fn, inputSymbol, outputSymbol, outputType) \
    void fn##_glue(uint8_t *inputData, uint32_t inputDataSize, uint8_t **outputData, uint32_t* outputDataSize) { \
        __auto_type inputIntermediate = inputSymbol##__unpack(NULL, inputDataSize, inputData); \
        if (!inputIntermediate) { \
            fprintf(stderr, "[GLUE] Error decoding input for %s\n", #fn); \
            *outputDataSize = 0; \
            return; \
        } \
        outputType outputIntermediate; \
        outputSymbol##__init(&outputIntermediate); \
        fn(inputIntermediate, &outputIntermediate); \
        *outputDataSize = outputSymbol##__get_packed_size(&outputIntermediate); \
        *outputData = malloc(*outputDataSize); \
        outputSymbol##__pack(&outputIntermediate, *outputData); \
        inputSymbol##__free_unpacked(inputIntermediate, NULL); \
    }

#define AEROGEL_EXPORT_ASYNC(fn, inputSymbol, outputSymbol, outputType) \
    void fn##_complete(uint32_t token, outputType *output) { \
        if (!__ag_host || !__ag_host->async_result) return; \
        if (!output) { \
            __ag_host->async_result(token, NULL, 0); \
            return; \
        } \
        uint32_t size = outputSymbol##__get_packed_size(output); \
        uint8_t *buf = malloc(size); \
        outputSymbol##__pack(output, buf); \
        __ag_host->async_result(token, buf, size); \
    } \
    void fn##_async_glue(uint8_t *inputData, uint32_t inputDataSize, uint32_t token) { \
        __auto_type inputIntermediate = inputSymbol##__unpack(NULL, inputDataSize, inputData); \
        if (!inputIntermediate) { \
            fprintf(stderr, "[GLUE] Error decoding async input for %s\n", #fn); \
            if (__ag_host && __ag_host->async_result) __ag_host->async_result(token, NULL, 0); \
            return; \
        } \
        fn(inputIntermediate, token); \
        inputSymbol##__free_unpacked(inputIntermediate, NULL); \
    }

#define AEROGEL_EXPORTA_ASYNC(fn, outputSymbol, outputType) \
    void fn##_complete(uint32_t token, outputType *output) { \
        if (!__ag_host || !__ag_host->async_result) return; \
        if (!output) { \
            __ag_host->async_result(token, NULL, 0); \
            return; \
        } \
        uint32_t size = outputSymbol##__get_packed_size(output); \
        uint8_t *buf = malloc(size); \
        outputSymbol##__pack(output, buf); \
        __ag_host->async_result(token, buf, size); \
    } \
    void fn##_async_glue(uint8_t *inputData, uint32_t inputDataSize, uint32_t token) { \
        (void)inputData; (void)inputDataSize; \
        fn(token); \
    }

#include "exported.h"

#undef AEROGEL_EXPORT
#undef AEROGEL_EXPORTA
#undef AEROGEL_EXPORT_ASYNC
#undef AEROGEL_EXPORTA_ASYNC
#undef AEROGEL_BEGIN_EXPORT
#undef AEROGEL_END_EXPORT

// --- pass 2: sync function table -------------------------------------------
#define AEROGEL_BEGIN_EXPORT static struct AerogelFnDef __aerogel_fn_defs[] = {
#define AEROGEL_EXPORT(fn, inputSymbol, outputSymbol, _outputType) \
    { .funcPtr = fn##_glue, .name = #fn, .input_type = #inputSymbol, .output_type = #outputSymbol },
#define AEROGEL_EXPORTA(fn, outputSymbol, _outputType) \
    { .funcPtr = fn##_glue, .name = #fn, .input_type = "void", .output_type = #outputSymbol },
#define AEROGEL_EXPORT_ASYNC(fn, inputSymbol, outputSymbol, _outputType)
#define AEROGEL_EXPORTA_ASYNC(fn, outputSymbol, _outputType)
#define AEROGEL_END_EXPORT \
    { .funcPtr = NULL, .name = NULL, .input_type = NULL, .output_type = NULL } \
}; \
struct AerogelFnDef *__aerogel_export_functions(void) { \
    return __aerogel_fn_defs; \
}

#include "exported.h"

#undef AEROGEL_EXPORT
#undef AEROGEL_EXPORTA
#undef AEROGEL_EXPORT_ASYNC
#undef AEROGEL_EXPORTA_ASYNC
#undef AEROGEL_BEGIN_EXPORT
#undef AEROGEL_END_EXPORT

// --- pass 3: async function table ------------------------------------------
#define AEROGEL_BEGIN_EXPORT static struct AerogelAsyncFnDef __aerogel_async_fn_defs[] = {
#define AEROGEL_EXPORT(fn, inputSymbol, outputSymbol, _outputType)
#define AEROGEL_EXPORTA(fn, outputSymbol, _outputType)
#define AEROGEL_EXPORT_ASYNC(fn, inputSymbol, outputSymbol, _outputType) \
    { .funcPtr = fn##_async_glue, .name = #fn, .input_type = #inputSymbol, .output_type = #outputSymbol },
#define AEROGEL_EXPORTA_ASYNC(fn, outputSymbol, _outputType) \
    { .funcPtr = fn##_async_glue, .name = #fn, .input_type = "void", .output_type = #outputSymbol },
#define AEROGEL_END_EXPORT \
    { .funcPtr = NULL, .name = NULL, .input_type = NULL, .output_type = NULL } \
}; \
struct AerogelAsyncFnDef *__aerogel_export_async_functions(void) { \
    return __aerogel_async_fn_defs; \
}

#include "exported.h"

#undef AEROGEL_EXPORT
#undef AEROGEL_EXPORTA
#undef AEROGEL_EXPORT_ASYNC
#undef AEROGEL_EXPORTA_ASYNC
#undef AEROGEL_BEGIN_EXPORT
#undef AEROGEL_END_EXPORT

#endif // NATIVE_H
