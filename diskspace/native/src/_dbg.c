// Standalone CLI harness for exercising the scan engine directly — no bridge,
// no dotnet, no browser — which is much faster to iterate on while verifying
// scan.c's logic. Build/run via `make run-native`.
//
// It drives the same arena API the glue does, so it also doubles as a check
// that messages round-trip: every result is written into a real arena and read
// back through the same {offset,length} indirection the browser uses.
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

// The export table itself lives in exports.c; here we only want the prototypes.
#define AEROGEL_BEGIN_EXPORT
#define AEROGEL_EXPORTA(a, b)
#define AEROGEL_EXPORT(a, b, c)
#define AEROGEL_END_EXPORT
#include "exported.h"

// Strings in a message are {offset,length} into the message buffer, so printing
// one means bounding it with "%.*s" rather than treating it as a C string.
#define AGS(base, s) (int)(s).len, (const char *)(base) + (s).off

static void print_progress(const uint8_t *base, const scan_progress *p) {
    printf("  progress: done=%d files=%u dirs=%u bytes=%llu current=%.*s\n",
           p->done, p->files_scanned, p->dirs_scanned,
           (unsigned long long)p->bytes_scanned, AGS(base, p->current_path));
}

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

    aerogel_arena a;
    ag_arena_init(&a, 512);
    AG_RESERVE_ROOT(&a, scan_ack);
    scan_ack ack = {0};
    start_scan(&a, (const start_scan_request *)in.buf, &ack);
    if (!ack.ok) {
        fprintf(stderr, "start_scan failed: %.*s\n", AGS(a.buf, ack.error));
        return 1;
    }
    printf("scan started, root_node_id=%u\n", ack.root_node_id);
    free(in.buf);
    free(a.buf);

    int steps = 0;
    for (;;) {
        aerogel_arena p;
        ag_arena_init(&p, 512);
        AG_RESERVE_ROOT(&p, scan_progress);
        scan_progress progress = {0};
        scan_step(&p, &progress);
        steps++;
        if (steps <= 5 || progress.done) print_progress(p.buf, &progress);
        bool done = progress.done;
        free(p.buf);
        if (done) break;
    }
    printf("scan finished in %d scan_step() calls\n\n", steps);

    printf("root children:\n");
    print_children(0, 1);

    printf("\n");
    node_path(0);

    // Invalid id must fail cleanly, not crash — the AGGREGATE_NODE_ID sentinel check.
    bool bad_ok = node_path(0xFFFFFFFFu);
    printf("  (expected ok=0 above, got %d)\n", bad_ok);

    return 0;
}
