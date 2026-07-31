#include <stdint.h>

// --- Might have to change this 
#include <stdio.h>
#include <stdlib.h>
#include <stdbool.h>
#include <string.h>
// ----

struct AerogelFnDef {
    void (*funcPtr)(uint8_t*, uint32_t, uint8_t**, uint32_t*);
    const char *name;
    const char *input_type;
    const char *output_type;
};

typedef  struct  __attribute__((packed)) aerogel_string_t {
    char header;
    char *data;
    uint32_t size;
    
} aerogel_string;

#define _as(x) (aerogel_string){ .data = (char*)x, .size = strlen(x), .header = 's' }

#define aerogel_array(Type) struct __attribute__((packed)) { \
    char header; \
    Type *data; \
    uint32_t size; \
}

typedef struct __attribute__((packed)) { \
    char header; \
    void *data; \
    uint32_t size; \
} aerogel_any_array;

#define packed_struct struct __attribute__((packed))

typedef struct {
    char header;
    int32_t value;
} aerogel_integer;
#define _ai(x) (aerogel_integer){ .value = (x), .header = 'i' }

typedef struct {
    char header;
    bool value;
} aerogel_boolean;
#define _ab(x) (aerogel_boolean){ .value = (x), .header = 'b' }

typedef struct {
    char header;
    double value;
} aerogel_float;
#define _af(x) (aerogel_float){ .value = (x), .header = 'f' }

// Frees a buffer the glue malloc'd for a function's packed output (see the
// AEROGEL_EXPORT macros below). The host calls this immediately after writing the
// bytes to the wire, so results no longer accumulate for the life of the process.
// Never call it on the scan arena or other library-owned storage.
static inline void __aerogel_free_ptr_impl(void *ptr) { free(ptr); }
void __aerogel_free_ptr(void *ptr) { __aerogel_free_ptr_impl(ptr); }

#define AEROGEL_MESSAGE_HANDLER void __aerogel_message_handler(uint8_t *inputData, uint32_t inputDataSize, uint8_t **outputData, uint32_t *outputDataSize) 

#define AEROGEL_BEGIN_EXPORT
#define AEROGEL_END_EXPORT
#define AEROGEL_EXPORTA(fn, outputSymbol, outputType) \
    void fn##_glue(uint8_t *inputData, uint32_t inputDataSize, uint8_t **outputData, uint32_t* outputDataSize) { \
        outputType outputIntermediate; \
        outputSymbol##__init(&outputIntermediate); \
        fn(&outputIntermediate); \
        *outputDataSize = outputSymbol##__get_packed_size(&outputIntermediate); \
        *outputData = malloc(*outputDataSize); \
        outputSymbol##__pack(&outputIntermediate, *outputData); \
    } \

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
    } \
    /*End Of Wrappers */ 

#include "exported.h"

#undef AEROGEL_EXPORT
#undef AEROGEL_BEGIN_EXPORT
#undef AEROGEL_END_EXPORT

// Begin exporting the functions themselves
#define AEROGEL_BEGIN_EXPORT static struct AerogelFnDef __aerogel_fn_defs[] = {
#define AEROGEL_EXPORT(fn, inputSymbol, outputSymbol, _outputType) \
    { .funcPtr = fn##_glue, .name = #fn, .input_type = #inputSymbol, .output_type = #outputSymbol },
#define AEROGEL_EXPORTA(fn, outputSymbol, _outputType) \
    { .funcPtr = fn##_glue, .name = #fn, .input_type = "void", .output_type = #outputSymbol },
#define AEROGEL_END_EXPORT \
    { .funcPtr = NULL, .name = NULL, .input_type = NULL, .output_type = NULL } \
}; \
struct AerogelFnDef *__aerogel_export_functions(void) { \
    printf("[native] Exporting %d functions from native library:\n", (int)(sizeof(__aerogel_fn_defs) / sizeof(__aerogel_fn_defs[0]) - 1)); \
    return __aerogel_fn_defs; \
}

#define AEROGEL_FBYTEFN(fnName, inputType) \
    void fnName(const inputType *input, uint32_t inputSize, uint8_t **outData, uint32_t *outSize) 

#define AEROGEL_FFN(fnName, inputType, outputType) \
    void fnName(const inputType *input, uint32_t inputSize, outputType **output, uint32_t *outputSize)

#include "exported.h"
