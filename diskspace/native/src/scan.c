// Cooperative, resumable directory scanner. No threads: scan_step() does a
// time-boxed slice of work and returns, driven by repeated polling from JS
// (see src/hooks/useScan.ts) — matching the aerogel bridge's request/response-
// only design (there is no native-initiated push, see src/WorkSystem.cs).
// _POSIX_C_SOURCE for strdup and clock_gettime/CLOCK_MONOTONIC, hidden by
// default under -std=c11 (as opposed to gnu11).
#define _POSIX_C_SOURCE 200809L

#include <stdlib.h>
#include <string.h>
#include <stdint.h>
#include <stdio.h>
#include <time.h>

#include "aerogel.h"
#include "platform_fs.h"

// ---------------------------------------------------------------------------
// Tunables
// ---------------------------------------------------------------------------

#define MAX_CHILDREN 200          // per get_tree_node response; rest become one aggregate row
#define TIME_CHECK_INTERVAL 512   // check the clock every N entries, not every entry
#define TIME_BUDGET_MS 35         // target wall time per scan_step() call
#define HARD_ENTRY_CAP 200000     // absolute backstop regardless of elapsed time
#define NAME_ARENA_INITIAL 65536
#define NODES_INITIAL_CAP 4096
#define STACK_INITIAL_CAP 64
#define MAX_PATH_DEPTH 256        // get_node_path gives up cleanly beyond this

#define NODE_FLAG_IS_DIR       (1u << 0)
#define NODE_FLAG_IS_SYMLINK   (1u << 1)
#define NODE_FLAG_SUBTREE_DONE (1u << 2)

#define AGGREGATE_NODE_ID 0xFFFFFFFFu
#define INVALID_INDEX 0xFFFFFFFFu

// ---------------------------------------------------------------------------
// State
// ---------------------------------------------------------------------------

typedef struct {
    uint32_t parent;
    uint32_t first_child;
    uint32_t next_sibling;
    uint32_t name_offset; // NUL-terminated entry in name_arena
    uint64_t size;
    uint8_t flags;
} scan_node;

typedef struct {
    platform_dir *dir;
    uint32_t node_id;
    uint64_t accumulated;
} scan_frame;

typedef struct {
    scan_node *nodes;
    uint32_t node_count, node_cap;

    char *name_arena;
    uint32_t name_len, name_cap;

    scan_frame *stack;
    uint32_t stack_len, stack_cap;

    uint32_t files_scanned, dirs_scanned;
    uint64_t bytes_scanned;

    uint64_t root_dev;
    char *root_path;
    bool done;
} scan_state;

static scan_state *g_scan = NULL;

// Shared by get_node_path and scan_step's current_path — both are "reconstruct
// a path from the node graph" and calls are always synchronous/sequential (see
// native.h's glue), so a single reused buffer is safe. See platform_fs.h's
// platform_last_error() doc comment for the same reasoning applied there.
static char g_path_scratch[4096];

// Reused every get_tree_node call — bounds memory and avoids per-call
// malloc/free bookkeeping for the repeated-field array. protobuf-c generates

// ---------------------------------------------------------------------------
// Arena helpers
// ---------------------------------------------------------------------------

static uint32_t arena_add(scan_state *s, const char *name) {
    size_t len = strlen(name);
    uint32_t needed = s->name_len + (uint32_t)len + 1;
    if (needed > s->name_cap) {
        uint32_t new_cap = s->name_cap ? s->name_cap : NAME_ARENA_INITIAL;
        while (new_cap < needed) new_cap *= 2;
        s->name_arena = realloc(s->name_arena, new_cap);
        s->name_cap = new_cap;
    }
    uint32_t offset = s->name_len;
    memcpy(s->name_arena + offset, name, len + 1);
    s->name_len += (uint32_t)(len + 1);
    return offset;
}

static const char *node_name(scan_state *s, uint32_t node_id) {
    return s->name_arena + s->nodes[node_id].name_offset;
}

// Appends a new node under `parent`. NOTE: this may realloc s->nodes — callers
// must never hold a `scan_node*` across this call, only node ids (indices),
// re-fetching `&s->nodes[id]` fresh whenever a field needs to change.
static uint32_t node_add(scan_state *s, uint32_t parent, const char *name, bool is_dir, bool is_symlink) {
    if (s->node_count >= s->node_cap) {
        uint32_t new_cap = s->node_cap ? s->node_cap * 2 : NODES_INITIAL_CAP;
        s->nodes = realloc(s->nodes, new_cap * sizeof(scan_node));
        s->node_cap = new_cap;
    }
    uint32_t id = s->node_count++;
    scan_node *n = &s->nodes[id];
    n->parent = parent;
    n->first_child = INVALID_INDEX;
    n->next_sibling = INVALID_INDEX;
    n->name_offset = arena_add(s, name);
    n->size = 0;
    n->flags = 0;
    if (is_dir) n->flags |= NODE_FLAG_IS_DIR;
    if (is_symlink) n->flags |= NODE_FLAG_IS_SYMLINK;

    if (id != 0) { // id 0 (root) has no parent to link into
        scan_node *p = &s->nodes[parent];
        n = &s->nodes[id]; // re-fetch: the line above didn't realloc, but be explicit
        n->next_sibling = p->first_child;
        p->first_child = id;
    }
    return id;
}

// ---------------------------------------------------------------------------
// Stack helpers
// ---------------------------------------------------------------------------

static void stack_push(scan_state *s, platform_dir *dir, uint32_t node_id) {
    if (s->stack_len >= s->stack_cap) {
        uint32_t new_cap = s->stack_cap ? s->stack_cap * 2 : STACK_INITIAL_CAP;
        s->stack = realloc(s->stack, new_cap * sizeof(scan_frame));
        s->stack_cap = new_cap;
    }
    scan_frame *f = &s->stack[s->stack_len++];
    f->dir = dir;
    f->node_id = node_id;
    f->accumulated = 0;
}

// ---------------------------------------------------------------------------
// Teardown
// ---------------------------------------------------------------------------

static void scan_state_free(scan_state *s) {
    if (!s) return;
    for (uint32_t i = 0; i < s->stack_len; i++) {
        platform_closedir(s->stack[i].dir);
    }
    free(s->stack);
    free(s->nodes);
    free(s->name_arena);
    free(s->root_path);
    free(s);
}

// ---------------------------------------------------------------------------
// Path reconstruction (get_node_path + scan_step's current_path)
// ---------------------------------------------------------------------------

// Writes the full filesystem path for `node_id` into g_path_scratch. Returns
// false (nothing written) if node_id is invalid or the path is too deep.
static bool resolve_path(scan_state *s, uint32_t node_id, const char **out) {
    if (node_id == AGGREGATE_NODE_ID || node_id >= s->node_count) return false;

    if (node_id == 0) {
        *out = s->root_path; // stable for the scan's lifetime — no copy needed
        return true;
    }

    const char *segments[MAX_PATH_DEPTH];
    int depth = 0;
    uint32_t id = node_id;
    while (id != 0) {
        if (depth >= MAX_PATH_DEPTH) return false;
        segments[depth++] = node_name(s, id);
        id = s->nodes[id].parent;
    }

    size_t pos = 0;
    size_t root_len = strlen(s->root_path);
    if (root_len >= sizeof(g_path_scratch)) return false;
    memcpy(g_path_scratch, s->root_path, root_len);
    pos = root_len;

    for (int i = depth - 1; i >= 0; i--) {
        const char *seg = segments[i];
        size_t seg_len = strlen(seg);
        // +1 for '/' separator, +1 for NUL
        if (pos + 1 + seg_len + 1 > sizeof(g_path_scratch)) return false;
        g_path_scratch[pos++] = '/';
        memcpy(g_path_scratch + pos, seg, seg_len);
        pos += seg_len;
    }
    g_path_scratch[pos] = '\0';
    *out = g_path_scratch;
    return true;
}

// ---------------------------------------------------------------------------
// RPC: start_scan
// ---------------------------------------------------------------------------

void start_scan(aerogel_arena *a, const start_scan_request *input, scan_ack *output) {
    // Wire strings are not null-terminated; copy out before use.
    char path_buf[4096];
    if (!ag_read_str((const uint8_t *)input, input->path, path_buf, sizeof path_buf) || !path_buf[0]) {
        output->ok = false;
        output->error = ag_str(a, "Path is empty");
        return;
    }
    const char *path = path_buf;

    uint64_t root_dev;
    bool is_dir;
    if (!platform_stat_root(path, &root_dev, &is_dir)) {
        output->ok = false;
        output->error = ag_str(a, platform_last_error());
        return;
    }
    if (!is_dir) {
        output->ok = false;
        output->error = ag_str(a, "Not a directory");
        return;
    }

    platform_dir *root_dir = platform_opendir(path);
    if (!root_dir) {
        output->ok = false;
        output->error = ag_str(a, platform_last_error());
        return;
    }

    // Starting a new scan cancels and replaces any in-progress one — the
    // demo intentionally supports only one active scan at a time.
    scan_state_free(g_scan);

    scan_state *s = calloc(1, sizeof(scan_state));
    s->root_dev = root_dev;
    s->root_path = strdup(path);

    uint32_t root_id = node_add(s, 0, path, true, false);
    (void)root_id; // always 0

    stack_push(s, root_dir, 0);
    g_scan = s;

    output->ok = true;
    output->error = ag_str(a, "");
    output->root_node_id = 0;
}

// ---------------------------------------------------------------------------
// RPC: scan_step
// ---------------------------------------------------------------------------

static double now_ms(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (double)ts.tv_sec * 1000.0 + (double)ts.tv_nsec / 1e6;
}

void scan_step(aerogel_arena *a, scan_progress *output) {
    scan_state *s = g_scan;
    if (!s || s->done) {
        output->done = true;
        output->files_scanned = s ? s->files_scanned : 0;
        output->dirs_scanned = s ? s->dirs_scanned : 0;
        output->bytes_scanned = s ? s->bytes_scanned : 0;
        output->current_path = ag_str(a, "");
        return;
    }

    double start = now_ms();
    uint32_t processed = 0;

    while (s->stack_len > 0) {
        scan_frame *frame = &s->stack[s->stack_len - 1];

        platform_dirent entry;
        if (!platform_readdir(frame->dir, &entry)) {
            // Directory exhausted: close it, fold its total into the parent
            // frame (if any), mark the node's subtree complete, pop.
            platform_closedir(frame->dir);
            uint32_t node_id = frame->node_id;
            uint64_t total = frame->accumulated;

            s->nodes[node_id].size = total;
            s->nodes[node_id].flags |= NODE_FLAG_SUBTREE_DONE;
            s->stack_len--;

            if (s->stack_len > 0) {
                s->stack[s->stack_len - 1].accumulated += total;
            }
            continue;
        }

        if (entry.is_dir) {
            uint32_t child_id = node_add(s, frame->node_id, entry.name, true, false);
            s->dirs_scanned++;

            bool crosses_fs = entry.dev_id != s->root_dev;
            // Opened relative to the parent's already-open fd (fd-relative, like
            // fstatat above) — no full-path string needed on this hot path; full
            // paths are only reconstructed on demand (get_node_path, progress
            // display), which is far less frequent than directory descents.
            platform_dir *child_dir = crosses_fs ? NULL : platform_opendir_at(frame->dir, entry.name);

            if (child_dir) {
                stack_push(s, child_dir, child_id);
                // stack_push may have realloc'd s->stack — `frame` above is now
                // stale, but we don't touch it again this iteration.
                processed++;
                continue;
            }

            // Couldn't recurse (mount-point boundary, permission denied) — treat
            // as a completed leaf instead of aborting the whole scan.
            s->nodes[child_id].size = 0;
            s->nodes[child_id].flags |= NODE_FLAG_SUBTREE_DONE;
        } else {
            // Symlinks land here too (platform_readdir reports lstat semantics,
            // so a symlink never has is_dir set) — sized as themselves, never
            // recursed, exactly matching the plan's symlink policy.
            uint32_t file_id = node_add(s, frame->node_id, entry.name, false, entry.is_symlink);
            s->nodes[file_id].size = entry.size;
            s->nodes[file_id].flags |= NODE_FLAG_SUBTREE_DONE;

            // `frame` is still valid here: only s->nodes reallocated above,
            // not s->stack.
            frame->accumulated += entry.size;
            s->bytes_scanned += entry.size;
            s->files_scanned++;
        }

        processed++;
        if (processed % TIME_CHECK_INTERVAL == 0 && (now_ms() - start) >= TIME_BUDGET_MS) break;
        if (processed >= HARD_ENTRY_CAP) break;
    }

    s->done = (s->stack_len == 0);

    output->done = s->done;
    output->files_scanned = s->files_scanned;
    output->dirs_scanned = s->dirs_scanned;
    output->bytes_scanned = s->bytes_scanned;

    if (!s->done && s->stack_len > 0) {
        const char *cur;
        output->current_path = ag_str(a, resolve_path(s, s->stack[s->stack_len - 1].node_id, &cur) ? cur : "");
    } else {
        output->current_path = ag_str(a, "");
    }
}

// ---------------------------------------------------------------------------
// RPC: get_tree_node
// ---------------------------------------------------------------------------

void get_tree_node(aerogel_arena *a, const get_tree_node_request *input, tree_node_children *output) {
    scan_state *s = g_scan;
    uint32_t node_id = input ? input->node_id : 0;

    if (!s || node_id >= s->node_count || node_id == AGGREGATE_NODE_ID) {
        output->ok = false;
        output->error = ag_str(a, "Invalid node id");
        output->total_child_count = 0;
        return;
    }
    if (!(s->nodes[node_id].flags & NODE_FLAG_IS_DIR)) {
        output->ok = false;
        output->error = ag_str(a, "Node is not a directory");
        output->total_child_count = 0;
        return;
    }

    // Collect all children into scratch first so we can sort before capping —
    // otherwise a cheap-but-large early entry could crowd out an expensive one.
    // Bounded by MAX_CHILDREN + 1 scratch slots, so collect into a temporary
    // pointer list over the *existing* nodes array (no copy) up to a generous
    // cap, then sort and slice.
    static uint32_t all_ids[4096];
    uint32_t all_count = 0;
    uint64_t total_size_of_rest = 0;
    uint32_t total_count = 0;

    for (uint32_t child = s->nodes[node_id].first_child; child != INVALID_INDEX; child = s->nodes[child].next_sibling) {
        total_count++;
        if (all_count < 4096) {
            all_ids[all_count++] = child;
        } else {
            total_size_of_rest += s->nodes[child].size; // extremely wide dir; still counted in the aggregate
        }
    }

    // Sort by size desc (simple insertion-free approach: qsort over indices via a
    // small comparator adapter using the nodes array directly).
    for (uint32_t i = 1; i < all_count; i++) {
        uint32_t key = all_ids[i];
        uint64_t key_size = s->nodes[key].size;
        int j = (int)i - 1;
        while (j >= 0 && s->nodes[all_ids[j]].size < key_size) {
            all_ids[j + 1] = all_ids[j];
            j--;
        }
        all_ids[j + 1] = key;
    }

    uint32_t emit_count = all_count < MAX_CHILDREN ? all_count : MAX_CHILDREN;

    for (uint32_t i = emit_count; i < all_count; i++) {
        total_size_of_rest += s->nodes[all_ids[i]].size;
    }

    bool has_aggregate = total_count > emit_count;
    uint32_t out_count = emit_count + (has_aggregate ? 1 : 0);

    // No scratch array and no pointer table: the children land directly in the
    // arena, contiguously, which is what lets the JS side view them in place.
    uint32_t children_off = AG_ARRAY(a, tree_node_child, out_count, &output->children);
    if (a->failed) return;

    for (uint32_t i = 0; i < emit_count; i++) {
        uint32_t id = all_ids[i];
        // ag_str may realloc the arena, so take the name first and only then
        // re-derive the element pointer. Holding `c` across ag_str would leave a
        // dangling pointer — the one sharp edge of the arena format.
        aerogel_str name = ag_str(a, node_name(s, id));
        tree_node_child *c = AG_AT(a, children_off, tree_node_child, i);
        c->node_id      = id;
        c->name         = name;
        c->size         = s->nodes[id].size;
        c->is_dir       = (s->nodes[id].flags & NODE_FLAG_IS_DIR) != 0;
        c->is_symlink   = (s->nodes[id].flags & NODE_FLAG_IS_SYMLINK) != 0;
        c->complete     = (s->nodes[id].flags & NODE_FLAG_SUBTREE_DONE) != 0;
        c->is_aggregate = false;
    }

    if (has_aggregate) {
        char agg_label[64];
        snprintf(agg_label, sizeof(agg_label), "%u smaller items", total_count - emit_count);
        aerogel_str name = ag_str(a, agg_label);
        tree_node_child *agg = AG_AT(a, children_off, tree_node_child, emit_count);
        agg->node_id      = AGGREGATE_NODE_ID;
        agg->name         = name;
        agg->size         = total_size_of_rest;
        agg->is_dir       = false;
        agg->is_symlink   = false;
        agg->complete     = true;
        agg->is_aggregate = true;
    }

    output->ok = true;
    output->error = ag_str(a, "");
    output->total_child_count = total_count;
}

// ---------------------------------------------------------------------------
// RPC: get_node_path
// ---------------------------------------------------------------------------

void get_node_path(aerogel_arena *a, const get_node_path_request *input, node_path_result *output) {
    scan_state *s = g_scan;
    uint32_t node_id = input ? input->node_id : AGGREGATE_NODE_ID;

    const char *path;
    if (!s || !resolve_path(s, node_id, &path)) {
        output->ok = false;
        output->path = ag_str(a, "");
        return;
    }
    output->ok = true;
    output->path = ag_str(a, path);
}

// ---------------------------------------------------------------------------
// Cleanup export
// ---------------------------------------------------------------------------

// __aerogel_free_ptr lives in runtime/aerogel_export.h, emitted once per library.
