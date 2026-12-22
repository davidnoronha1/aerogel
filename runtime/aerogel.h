// Aerogel native runtime: flat-arena messages, no codegen step.
//
// A message is one contiguous buffer. Every reference inside it is a u32 byte
// offset from the start of that buffer — never a pointer, because a pointer is
// 4 bytes on one side and 8 on the other, and JavaScript cannot write one at
// all.
//
//     0x00  root struct, fixed size
//     ....  tail: strings, bytes, array bodies, nested structs
//
// Offsets are relative to the message, not to the bridge frame that carries it,
// so the 8-byte frame header stays entirely the transport's business. On the JS
// side that costs nothing: the views are built with `new DataView(frame, 8)`, so
// message-relative offsets index correctly with no arithmetic. Offset 0 is the
// null/empty sentinel, which is unambiguous because the root struct occupies it
// and no tail allocation can ever land there.
//
// The layout is never described twice. The FIELDS macro expands once to define
// the C struct and once to emit a descriptor whose offsets come from offsetof(),
// so the compiler is the authority and JavaScript never models C padding rules.
// The host ships that descriptor to the browser at handshake and the JS side
// compiles accessors from it at runtime.
//
// Usage — in your app's schema.h:
//
//     #ifndef APP_FIELDS
//     #define APP_FIELDS
//     //   F(type,name) scalar  M(Msg,name) nested  A(Msg,name) msg array  AS(t,name) scalar array
//     #define FIELDS_scan_result(F, M, A, AS)  <line continuations here>
//         F(bool, ok)
//         F(u32,  files_scanned)
//         F(u32,  root_node_id)
//     #endif
//
//     AEROGEL_MESSAGE(scan_result, FIELDS_scan_result)
//
// aerogel.h includes schema.h twice (declarations, then definitions), the same
// double-include idiom exported.h already uses.

#ifndef AEROGEL_H
#define AEROGEL_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

// ---------------------------------------------------------------------------
// wire types
// ---------------------------------------------------------------------------

// Strings and byte blocks are {offset, length} into the same buffer. Strings are
// UTF-8 and NOT null-terminated on the wire.
typedef struct { uint32_t off; uint32_t len; } aerogel_str;
typedef aerogel_str aerogel_bytes;

// Arrays are {offset, count}; elements are contiguous and self-aligned.
typedef struct { uint32_t off; uint32_t count; } aerogel_array;

// A blob is a handle to bytes the host parks outside the message — see ag_blob().
typedef struct { uint64_t id; } aerogel_blob;

typedef int32_t  aerogel_i32;
typedef uint32_t aerogel_u32;
typedef int64_t  aerogel_i64;
typedef uint64_t aerogel_u64;
typedef float    aerogel_f32;
typedef double   aerogel_f64;
typedef bool     aerogel_bool;

enum ag_type {
    AG_BOOL = 1, AG_I32, AG_U32, AG_I64, AG_U64, AG_F32, AG_F64,
    AG_STR, AG_BYTES, AG_BLOB, AG_MSG, AG_ARRAY
};

typedef struct ag_msg ag_msg;

typedef struct {
    const char *name;
    uint8_t     type;       // enum ag_type
    uint8_t     elem_type;  // for AG_ARRAY: the element's ag_type
    uint32_t    offset;     // byte offset within the owning struct
    ag_msg     *msg;        // for AG_MSG, and AG_ARRAY of AG_MSG
} ag_field;

struct ag_msg {
    const char *name;
    uint32_t    size;
    uint32_t    align;
    uint32_t    n_fields;
    ag_field   *fields;
};

// ---------------------------------------------------------------------------
// message declaration macros
// ---------------------------------------------------------------------------
//
// A FIELDS macro takes four callbacks:
//
//   F(type, name)        scalar / str / bytes / blob
//   M(MsgType, name)     nested message, stored inline
//   A(MsgType, name)     array of messages
//   AS(scalar, name)     array of scalars
//
// Offsets are computed in a generated registration function rather than with
// offsetof(), because the field callbacks receive only (type, name) and have no
// way to name the struct they belong to. Taking &_self.field inside a function
// that *does* know the type gets the same answer from the same compiler.

#define AG_DECL_F(t, n)     aerogel_##t n;
#define AG_DECL_M(t, n)     t n;
#define AG_DECL_A(t, n)     aerogel_array n;
#define AG_DECL_AS(t, n)    aerogel_array n;

#define AG_TYPEID_bool  AG_BOOL
#define AG_TYPEID_i32   AG_I32
#define AG_TYPEID_u32   AG_U32
#define AG_TYPEID_i64   AG_I64
#define AG_TYPEID_u64   AG_U64
#define AG_TYPEID_f32   AG_F32
#define AG_TYPEID_f64   AG_F64
#define AG_TYPEID_str   AG_STR
#define AG_TYPEID_bytes AG_BYTES
#define AG_TYPEID_blob  AG_BLOB

// Pass 1 — struct definition plus the descriptor's forward declaration.
#define AEROGEL_MESSAGE_DECL(Name, FIELDS)                                          \
    typedef struct Name {                                                           \
        FIELDS(AG_DECL_F, AG_DECL_M, AG_DECL_A, AG_DECL_AS)                          \
    } Name;                                                                         \
    extern ag_msg Name##__desc;                                                     \
    void Name##__register(void);

// Field count as a compile-time constant, so the descriptor array is exactly sized.
#define AG_ONE(a, b) 1,
#define AG_NFIELDS(FIELDS) \
    (sizeof((int[]){ FIELDS(AG_ONE, AG_ONE, AG_ONE, AG_ONE) 0 }) / sizeof(int) - 1)

#define AG_SET_COMMON(n) \
    _f->name = #n; _f->offset = (uint32_t)((char *)&_self.n - (char *)&_self)

#define AG_INIT_F(t, n)  { ag_field *_f = &_fields[_i++]; AG_SET_COMMON(n); \
                           _f->type = AG_TYPEID_##t; _f->elem_type = 0; _f->msg = NULL; }
#define AG_INIT_M(t, n)  { ag_field *_f = &_fields[_i++]; AG_SET_COMMON(n); \
                           _f->type = AG_MSG; _f->elem_type = 0; _f->msg = &t##__desc; }
#define AG_INIT_A(t, n)  { ag_field *_f = &_fields[_i++]; AG_SET_COMMON(n); \
                           _f->type = AG_ARRAY; _f->elem_type = AG_MSG; _f->msg = &t##__desc; }
#define AG_INIT_AS(t, n) { ag_field *_f = &_fields[_i++]; AG_SET_COMMON(n); \
                           _f->type = AG_ARRAY; _f->elem_type = AG_TYPEID_##t; _f->msg = NULL; }

// Pass 2 — the descriptor itself. Emitted in exactly one translation unit.
#define AEROGEL_MESSAGE_DEF(Name, FIELDS)                                           \
    static ag_field Name##__fields[AG_NFIELDS(FIELDS)];                             \
    ag_msg Name##__desc;                                                            \
    void Name##__register(void) {                                                   \
        Name _self;                                                                 \
        ag_field *_fields = Name##__fields;                                         \
        unsigned _i = 0;                                                            \
        FIELDS(AG_INIT_F, AG_INIT_M, AG_INIT_A, AG_INIT_AS)                          \
        Name##__desc.name     = #Name;                                              \
        Name##__desc.size     = (uint32_t)sizeof(Name);                             \
        Name##__desc.align    = (uint32_t)_Alignof(Name);                           \
        Name##__desc.n_fields = _i;                                                 \
        Name##__desc.fields   = Name##__fields;                                     \
        (void)_self;                                                                \
    }

// ---------------------------------------------------------------------------
// arena writer
// ---------------------------------------------------------------------------

typedef struct {
    uint8_t *buf;
    uint32_t cap;
    uint32_t len;
    bool     failed;   // sticky: any allocation failure poisons the whole arena
} aerogel_arena;

static inline bool ag_arena_init(aerogel_arena *a, uint32_t hint) {
    uint32_t cap = hint < 256 ? 256 : hint;
    a->buf = (uint8_t *)malloc(cap);
    a->cap = cap;
    a->len = 0;
    a->failed = (a->buf == NULL);
    return !a->failed;
}

static inline bool ag_grow(aerogel_arena *a, uint32_t need) {
    if (a->failed) return false;
    uint32_t cap = a->cap;
    while (cap < need) {
        if (cap > 0x7FFFFFFFu) { a->failed = true; return false; }
        cap *= 2;
    }
    uint8_t *nb = (uint8_t *)realloc(a->buf, cap);
    if (!nb) { a->failed = true; return false; }
    a->buf = nb;
    a->cap = cap;
    return true;
}

// Returns a byte offset, never a pointer.
//
// IMPORTANT: allocating can realloc() the arena, which invalidates every raw
// pointer you are holding into it. Always re-derive with AG_PTR/AG_AT *after*
// the last allocation, or write into a local and assign afterwards. This is the
// one sharp edge of the format; everything else is memcpy-free bookkeeping.
static inline uint32_t ag_alloc(aerogel_arena *a, uint32_t size, uint32_t align) {
    if (a->failed) return 0;
    uint32_t off = (a->len + (align - 1)) & ~(align - 1);
    uint64_t end = (uint64_t)off + size;
    if (end > 0xFFFFFFFFull) { a->failed = true; return 0; }
    if (end > a->cap && !ag_grow(a, (uint32_t)end)) return 0;
    memset(a->buf + a->len, 0, off - a->len);   // zero any alignment padding
    memset(a->buf + off, 0, size);
    a->len = (uint32_t)end;
    return off;
}

#define AG_PTR(a, off, T)      ((T *)((a)->buf + (off)))
#define AG_AT(a, off, T, i)    ((T *)((a)->buf + (off)) + (i))

// The root always lands at offset 0 (nothing is allocated before it), which is
// also what makes offset 0 usable as the null sentinel for everything else.
//
// AG_RESERVE_ROOT returns an offset, not a pointer, precisely because the arena
// moves: aerogel_export.h fills a stack-local struct and copies it in afterwards.
// AG_ROOT is only safe when nothing else will be allocated afterwards.
#define AG_RESERVE_ROOT(a, T)  ag_alloc((a), (uint32_t)sizeof(T), (uint32_t)_Alignof(T))
#define AG_ROOT(a, T)          ((T *)((a)->buf + AG_RESERVE_ROOT((a), T)))

static inline aerogel_str ag_bytes_n(aerogel_arena *a, const void *p, uint32_t n) {
    aerogel_str s = { 0, 0 };
    if (!p || n == 0) return s;
    uint32_t off = ag_alloc(a, n, 1);
    if (!off) return s;
    memcpy(a->buf + off, p, n);
    s.off = off;
    s.len = n;
    return s;
}

static inline aerogel_str ag_str(aerogel_arena *a, const char *cstr) {
    return cstr ? ag_bytes_n(a, cstr, (uint32_t)strlen(cstr)) : (aerogel_str){ 0, 0 };
}

// Reserves n contiguous elements and fills in `out`. Returns the offset so the
// caller can AG_AT() into it after any further allocations.
static inline uint32_t ag_array_alloc(aerogel_arena *a, uint32_t elem_size,
                                      uint32_t elem_align, uint32_t n,
                                      aerogel_array *out) {
    out->off = 0;
    out->count = 0;
    if (n == 0) return 0;
    uint64_t total = (uint64_t)elem_size * n;
    if (total > 0xFFFFFFFFull) { a->failed = true; return 0; }
    uint32_t off = ag_alloc(a, (uint32_t)total, elem_align);
    if (!off) return 0;
    out->off = off;
    out->count = n;
    return off;
}

#define AG_ARRAY(a, T, n, out) ag_array_alloc((a), (uint32_t)sizeof(T), (uint32_t)_Alignof(T), (n), (out))

// ---------------------------------------------------------------------------
// blobs — bulk bytes that must NOT ride inside the message
// ---------------------------------------------------------------------------
//
// For a 1 MB image, putting the pixels in the arena would inflate the response
// frame and land the bytes in the JS heap, where they are useless to <img> until
// copied again. Instead the host parks (ptr, len, mime) and the message carries
// only a u64 handle; JS resolves it to a URL and the browser streams the bytes
// straight off the native pointer.
//
//     out->thumbnail = ag_blob(png, png_len, "image/png", AG_BLOB_OWNED);
//
// AG_BLOB_OWNED hands the buffer to the host, which frees it with
// __aerogel_free_ptr once served. AG_BLOB_BORROWED is for static or
// library-owned memory that must outlive the request and must not be freed.

#define AG_BLOB_BORROWED 0
#define AG_BLOB_OWNED    1

#define AG_FILE_READ  1
#define AG_FILE_WRITE 2
#define AG_FILE_TOKEN_LEN 32

typedef struct {
    uint64_t (*publish_blob)(void *data, uint32_t len, const char *mime, int owned);
    // Fires a named message straight to the browser, outside of any request/reply
    // — the generic escape hatch for host-initiated push (a log line, a device-
    // attached event). See ag_send() below and window["🦆"].onMessage() in the
    // JS shim. Independent of async_result below: this is topic-based pub/sub,
    // not tied to any particular call.
    void (*send_message)(const char *topic, const void *data, uint32_t len);
    // Delivers the deferred reply for an AEROGEL_EXPORT_ASYNC / AEROGEL_EXPORTA_ASYNC
    // function, keyed by the token that function was invoked with — see
    // aerogel_export.h's fn##_complete() and docs/BRIDGE.md. `data`/`len` describe
    // an arena buffer the host takes ownership of (freed the same way any other
    // call result is); NULL/0 signals an error reply with no payload.
    void (*async_result)(uint32_t token, const void *data, uint32_t len);
    // Optional file-capability hooks (appended for ABI backwards compatibility).
    // `grant_file` writes a 32-char lowercase hex token into `out_token` (must hold
    // at least `out_cap` >= 32 bytes; not NUL-terminated unless out_cap >= 33).
    // Returns 0 on success, non-zero on error.
    int (*grant_file)(const char *path, int flags, char *out_token, uint32_t out_cap);
    int (*revoke_file)(const char *token);
} aerogel_host_api;

extern const aerogel_host_api *__ag_host;

static inline aerogel_blob ag_blob(void *data, uint32_t len, const char *mime, int owned) {
    aerogel_blob b = { 0 };
    if (__ag_host && __ag_host->publish_blob && data && len)
        b.id = __ag_host->publish_blob(data, len, mime ? mime : "application/octet-stream", owned);
    return b;
}

static inline int ag_file_grant(const char *path, int flags, char *out_token, uint32_t out_cap) {
    if (__ag_host && __ag_host->grant_file && path && out_token && out_cap >= AG_FILE_TOKEN_LEN)
        return __ag_host->grant_file(path, flags, out_token, out_cap);
    return -1;
}

static inline int ag_file_revoke(const char *token) {
    if (__ag_host && __ag_host->revoke_file && token)
        return __ag_host->revoke_file(token);
    return -1;
}

// Basic message passing, JS-bound direction. Unlike a call's response this is
// fire-and-forget and unordered relative to in-flight calls — for structured
// request/reply, use an AEROGEL_EXPORT function instead. `data`/`len` may be
// NULL/0 for a bare topic ping.
static inline void ag_send(const char *topic, const void *data, uint32_t len) {
    if (__ag_host && __ag_host->send_message && topic)
        __ag_host->send_message(topic, data, len);
}

// Basic message passing, native-bound direction. Optional: a library defines
// this only if it wants to receive JS -> native messages sent via
// window["🦆"].send(topic, bytes). Absent by default — the host checks for the
// export before calling it, so libraries that don't need this pay nothing.
void __aerogel_on_message(const char *topic, const uint8_t *data, uint32_t len);

// ---------------------------------------------------------------------------
// validation
// ---------------------------------------------------------------------------
//
// Input buffers come from the page and are therefore hostile. Casting them to a
// struct without checking every offset is an out-of-bounds read reachable from
// JavaScript — this is the bounds-checking that protobuf-c's __unpack used to do
// for free, and it has to be replaced, not dropped.

static inline uint32_t ag_scalar_size(uint8_t t) {
    switch (t) {
        case AG_BOOL:  return 1;
        case AG_I32: case AG_U32: case AG_F32: return 4;
        case AG_I64: case AG_U64: case AG_F64: case AG_BLOB: return 8;
        case AG_STR: case AG_BYTES: case AG_ARRAY: return 8;
        default: return 0;
    }
}

static inline uint32_t ag_scalar_align(uint8_t t) {
    switch (t) {
        case AG_BOOL:  return 1;
        case AG_I32: case AG_U32: case AG_F32: case AG_STR: case AG_BYTES: case AG_ARRAY: return 4;
        case AG_I64: case AG_U64: case AG_F64: case AG_BLOB: return 8;
        default: return 1;
    }
}

static bool ag_validate_at(const ag_msg *m, const uint8_t *buf, uint32_t len,
                           uint32_t off, int depth);

static inline bool ag_validate_span(uint32_t len, uint32_t off, uint64_t size) {
    if (size == 0) return true;   // empty spans carry offset 0
    if (off == 0) return false;   // offset 0 is the root struct, never tail data
    return (uint64_t)off + size <= len;
}

static bool ag_validate_at(const ag_msg *m, const uint8_t *buf, uint32_t len,
                           uint32_t off, int depth) {
    if (depth > 16) return false;                       // guards a cyclic schema
    if ((uint64_t)off + m->size > len) return false;
    if (off % m->align) return false;

    for (uint32_t i = 0; i < m->n_fields; i++) {
        const ag_field *f = &m->fields[i];
        const uint8_t *p = buf + off + f->offset;

        if (f->type == AG_STR || f->type == AG_BYTES) {
            aerogel_str s;
            memcpy(&s, p, sizeof s);
            if (!ag_validate_span(len, s.off, s.len)) return false;
        } else if (f->type == AG_MSG) {
            if (!f->msg || !ag_validate_at(f->msg, buf, len, off + f->offset, depth + 1)) return false;
        } else if (f->type == AG_ARRAY) {
            aerogel_array arr;
            memcpy(&arr, p, sizeof arr);
            if (arr.count == 0) continue;
            uint32_t esz, ealign;
            if (f->elem_type == AG_MSG || (f->elem_type == 0 && f->msg)) {
                if (!f->msg) return false;
                esz = f->msg->size;
                ealign = f->msg->align;
            } else {
                esz = ag_scalar_size(f->elem_type);
                ealign = ag_scalar_align(f->elem_type);
                if (!esz) return false;
            }
            if (!ag_validate_span(len, arr.off, (uint64_t)esz * arr.count)) return false;
            if (arr.off % ealign) return false;
            if (f->msg && (f->elem_type == AG_MSG || f->elem_type == 0)) {
                for (uint32_t k = 0; k < arr.count; k++)
                    if (!ag_validate_at(f->msg, buf, len, arr.off + k * esz, depth + 1)) return false;
            }
        }
    }
    return true;
}

// Validates a whole received buffer and returns the root, or NULL if malformed.
static inline const void *ag_validate_root(const ag_msg *m, const uint8_t *buf, uint32_t len) {
    if (!buf || len < m->size) return NULL;
    if (!ag_validate_at(m, buf, len, 0, 0)) return NULL;
    return buf;
}

// Reading a string out of a validated buffer. Not null-terminated on the wire,
// so this copies into caller-provided storage.
static inline bool ag_read_str(const uint8_t *buf, aerogel_str s, char *dst, size_t dst_size) {
    if (s.len == 0) { if (dst_size) dst[0] = '\0'; return true; }
    if (s.len + 1u > dst_size) return false;
    memcpy(dst, buf + s.off, s.len);
    dst[s.len] = '\0';
    return true;
}

// Every translation unit gets the struct definitions; the descriptors themselves
// are emitted once, by aerogel_export.h.
#define AEROGEL_MESSAGE(Name, FIELDS) AEROGEL_MESSAGE_DECL(Name, FIELDS)
#include "schema.h"
#undef AEROGEL_MESSAGE

#endif // AEROGEL_H
