// Standalone CLI harness for exercising the scan engine directly — no bridge,
// no dotnet, no browser — which is much faster to iterate on while verifying
// scan.c's logic. Build/run via `make run-native`.
//
// It drives the same arena API the glue does, so it also doubles as a check
// that messages round-trip: every result is written into a real arena and read
// back through the same {offset,length} indirection the browser uses.
#define _POSIX_C_SOURCE 200809L
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <stdatomic.h>

// The export table itself lives in exports.c; here we only want the
// prototypes, so every export macro is a no-op.
#define AEROGEL_BEGIN_EXPORT
#define AEROGEL_EXPORTA(a, b)
#define AEROGEL_EXPORT(a, b, c)
#define AEROGEL_EXPORT_ASYNC(a, b, c)
#define AEROGEL_EXPORTA_ASYNC(a, b)
#define AEROGEL_END_EXPORT
#include "exported.h"

// start_scan is async (see runtime/aerogel_export.h): normally
// AEROGEL_EXPORT_ASYNC generates start_scan_complete in exports.c's
// translation unit, which this harness doesn't build — so it supplies its
// own, just recording the result for main()'s wait loop below.
static atomic_bool g_scan_done = false;
static scan_result g_scan_result;

void start_scan_complete(uint32_t token, const scan_result *value) {
    (void)token;
    g_scan_result = *value;
    g_scan_done = true; // atomic store; synchronizes-with main()'s load below
}

// Strings in a message are {offset,length} into the message buffer, so printing
// one means bounding it with "%.*s" rather than treating it as a C string.
#define AGS(base, s) (int)(s).len, (const char *)(base) + (s).off

static void print_children(uint32_t node_id, int depth) {
    aerogel_arena a;
    ag_arena_init(&a, 4096);

    get_tree_node_request req = { .node_id = node_id };
    // Same rule as the glue: the root struct is a stack local, because ag_str()
    // inside get_tree_node can realloc the arena out from under a pointer.
    uint32_t root = AG_RESERVE_ROOT(&a, tree_node_children);
    tree_node_children r = {0};
    get_tree_node(&a, &req, &r);
    memcpy(a.buf + root, &r, sizeof r);
    const tree_node_children *resp = &r;

    if (!resp->ok) {
        printf("%*sget_tree_node(%u) failed: %.*s\n", depth * 2, "", node_id, AGS(a.buf, resp->error));
        free(a.buf);
        return;
    }

    for (uint32_t i = 0; i < resp->children.count; i++) {
        const tree_node_child *c = AG_AT(&a, resp->children.off, tree_node_child, i);
        printf("%*s%s%.*s  %llu bytes%s%s\n", depth * 2, "", c->is_dir ? "[dir] " : "[file]",
               AGS(a.buf, c->name), (unsigned long long)c->size,
               c->complete ? "" : "  (incomplete)", c->is_aggregate ? "  (aggregate)" : "");
    }
    printf("%*s(%u total children)\n", depth * 2, "", resp->total_child_count);
    free(a.buf);
}

static bool node_path(uint32_t node_id) {
    aerogel_arena a;
    ag_arena_init(&a, 512);
    get_node_path_request req = { .node_id = node_id };
    AG_RESERVE_ROOT(&a, node_path_result);
    node_path_result r = {0};
    get_node_path(&a, &req, &r);
    printf("get_node_path(%u) -> ok=%d path=%.*s\n", node_id, r.ok, AGS(a.buf, r.path));
    bool ok = r.ok;
    free(a.buf);
    return ok;
}

int main(int argc, char **argv) {
    const char *path = argc > 1 ? argv[1] : ".";

    // start_scan reads its path through ag_read_str, so it must be given a real
    // arena-encoded request rather than a bare C string.
    aerogel_arena in;
    ag_arena_init(&in, 512);
    uint32_t in_root = AG_RESERVE_ROOT(&in, start_scan_request);
    start_scan_request req_local = {0};
    req_local.path = ag_str(&in, path);
    memcpy(in.buf + in_root, &req_local, sizeof req_local);

    // start_scan spawns a background thread and replies later via
    // start_scan_complete, exactly like the real bridge — this harness just
    // polls a flag instead of holding a WebSocket token open.
    start_scan((const start_scan_request *)in.buf, /*token=*/1);

    while (!g_scan_done) {
        struct timespec ts = { 0, 5 * 1000 * 1000 }; // 5ms
        nanosleep(&ts, NULL);
    }
    free(in.buf);

    if (!g_scan_result.ok) {
        fprintf(stderr, "start_scan failed\n");
        return 1;
    }
    printf("scan finished: files=%u dirs=%u bytes=%llu root_node_id=%u\n\n",
           g_scan_result.files_scanned, g_scan_result.dirs_scanned,
           (unsigned long long)g_scan_result.bytes_scanned, g_scan_result.root_node_id);

    printf("root children:\n");
    print_children(0, 1);

    printf("\n");
    node_path(0);

    // Invalid id must fail cleanly, not crash — the AGGREGATE_NODE_ID sentinel check.
    bool bad_ok = node_path(0xFFFFFFFFu);
    printf("  (expected ok=0 above, got %d)\n", bad_ok);

    return 0;
}
