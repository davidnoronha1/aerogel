// Standalone CLI harness for exercising the scan engine directly (plain C
// structs, no protobuf wire format, no dotnet/browser/CDP bridge) — much
// faster to iterate on while verifying scan.c's logic. Mirrors gsnode's
// native/src/_dbg.c pattern. Build/run via `make run-native`.
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define AEROGEL_BEGIN_EXPORT
#define AEROGEL_EXPORTA(a, b, c)
#define AEROGEL_EXPORT(a, b, c, d)
#define AEROGEL_END_EXPORT
#include "exported.h"

static void print_progress(const ScanProgress *p) {
    printf("  progress: done=%d files=%u dirs=%u bytes=%llu current=%s\n", p->done, p->files_scanned,
           p->dirs_scanned, (unsigned long long)p->bytes_scanned, p->current_path);
}

static void print_children(uint32_t node_id, int depth) {
    GetTreeNodeRequest req = GET_TREE_NODE_REQUEST__INIT;
    req.node_id = node_id;
    TreeNodeChildren resp = TREE_NODE_CHILDREN__INIT;
    get_tree_node(&req, &resp);

    if (!resp.ok) {
        printf("%*sget_tree_node(%u) failed: %s\n", depth * 2, "", node_id, resp.error);
        return;
    }

    for (size_t i = 0; i < resp.n_children; i++) {
        TreeNodeChild *c = resp.children[i];
        printf("%*s%s%s  %llu bytes%s%s\n", depth * 2, "", c->is_dir ? "[dir] " : "[file]", c->name,
               (unsigned long long)c->size, c->complete ? "" : "  (incomplete)", c->is_aggregate ? "  (aggregate)" : "");
    }
    printf("%*s(%u total children)\n", depth * 2, "", resp.total_child_count);
}

int main(int argc, char **argv) {
    const char *path = argc > 1 ? argv[1] : ".";

    StartScanRequest start_req = START_SCAN_REQUEST__INIT;
    start_req.path = (char *)path;
    ScanAck ack = SCAN_ACK__INIT;
    start_scan(&start_req, &ack);
    if (!ack.ok) {
        fprintf(stderr, "start_scan failed: %s\n", ack.error);
        return 1;
    }
    printf("scan started, root_node_id=%u\n", ack.root_node_id);

    int steps = 0;
    for (;;) {
        ScanProgress progress = SCAN_PROGRESS__INIT;
        scan_step(&progress);
        steps++;
        if (steps <= 5 || progress.done) print_progress(&progress);
        if (progress.done) break;
    }
    printf("scan finished in %d scan_step() calls\n\n", steps);

    printf("root children:\n");
    print_children(0, 1);

    // get_node_path sanity check on the root and, if present, its first child.
    GetNodePathRequest path_req = GET_NODE_PATH_REQUEST__INIT;
    path_req.node_id = 0;
    NodePathResult path_res = NODE_PATH_RESULT__INIT;
    get_node_path(&path_req, &path_res);
    printf("\nget_node_path(0) -> ok=%d path=%s\n", path_res.ok, path_res.path);

    // Invalid id should fail cleanly, not crash — this is the AGGREGATE_NODE_ID
    // sentinel check.
    GetNodePathRequest bad_req = GET_NODE_PATH_REQUEST__INIT;
    bad_req.node_id = 0xFFFFFFFFu;
    NodePathResult bad_res = NODE_PATH_RESULT__INIT;
    get_node_path(&bad_req, &bad_res);
    printf("get_node_path(AGGREGATE_NODE_ID) -> ok=%d (expect 0)\n", bad_res.ok);

    return 0;
}
