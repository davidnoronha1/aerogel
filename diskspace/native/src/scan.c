#define _POSIX_C_SOURCE 200809L

#include <stdlib.h>
#include <string.h>
#include <stdint.h>
#include <stdio.h>
#include <stdbool.h>

#include "aerogel.h"
#include "platform_fs.h"
#include "platform_thread.h"
#include "scan_internal.h"
#include "archive_reader.h"

void start_scan_complete(uint32_t token, const scan_result *value);

static scan_state *g_scan = NULL;
static char g_path_scratch[4096];

// ---------------------------------------------------------------------------
// Teardown
// ---------------------------------------------------------------------------

static void scan_state_free(scan_state *s) {
    if (!s) return;
    platform_mutex_destroy(&s->lock);
    free(s->nodes);
    free(s->name_arena);
    free(s->root_path);
    free(s);
}

// ---------------------------------------------------------------------------
// Path reconstruction (caller holds s->lock)
// ---------------------------------------------------------------------------

static bool resolve_path(scan_state *s, uint32_t node_id, const char **out) {
    if (node_id == AGGREGATE_NODE_ID || node_id >= s->node_count) return false;

    if (node_id == 0) {
        *out = s->root_path;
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

    bool has_trailing_slash = (root_len > 0 && s->root_path[root_len - 1] == '/');

    for (int i = depth - 1; i >= 0; i--) {
        const char *seg = segments[i];
        size_t seg_len = strlen(seg);
        if (!has_trailing_slash || pos > root_len) {
            if (pos + 1 > sizeof(g_path_scratch)) return false;
            g_path_scratch[pos++] = '/';
        }
        if (pos + seg_len + 1 > sizeof(g_path_scratch)) return false;
        memcpy(g_path_scratch + pos, seg, seg_len);
        pos += seg_len;
    }
    g_path_scratch[pos] = '\0';
    *out = g_path_scratch;
    return true;
}

// ---------------------------------------------------------------------------
// Fast On-Demand Subtree Scanning (caller holds s->lock)
// ---------------------------------------------------------------------------

// A directory's own subdirectories tracked for fair recursion in one call;
// beyond this many, the excess is simply left unscanned (JIT-scanned
// individually later, same as any other lazily-discovered folder) rather
// than growing this unboundedly on the stack.
#define MAX_FAIR_CHILDREN 1024

// Recursion depth guard, matching the old stack-based walker's 64-frame cap:
// a filesystem cycle (bind mount) or pathological nesting shouldn't be able
// to blow the stack. Symlinked dirs never reach here (they're sized as
// leaves, never opened — see node_add call sites), so this guards against
// depth, not cycles through symlinks.
#define MAX_FAIR_DEPTH 64

// Scans `dir_node_id`'s own immediate entries in full — never partially, so
// a directory's own listing can never hide a sibling entry the way a
// shared-budget depth-first walk would (see the historical bug this
// replaced: whichever subdirectory readdir() returned first, e.g. ~/.local,
// could consume an entire shared budget before the scan ever got back to
// ~/Documents or ~/Downloads, and since the directory handle is closed once
// the budget runs out, those unread siblings were gone for good, not just
// deferred). Once this directory's own listing is read, each subdirectory
// found gets a fair, pre-allocated share of whatever budget is left in
// `*budget` to recurse into — `*budget` is shared by reference across the
// whole call tree so the overall scan stays bounded, but no single branch
// can starve its siblings out of the listing entirely the way DFS did.
static void scan_dir_fair_locked(scan_state *s, uint32_t dir_node_id, uint32_t *budget, bool shallow, uint32_t depth) {
    if (dir_node_id >= s->node_count) return;
    if (s->nodes[dir_node_id].flags & NODE_FLAG_SCANNED) return;
    if (s->nodes[dir_node_id].flags & NODE_FLAG_IS_ARCHIVE) return; // Archives are JIT-scanned in get_tree_node

    const char *dir_path = NULL;
    if (!resolve_path(s, dir_node_id, &dir_path) || !dir_path) {
        s->nodes[dir_node_id].flags |= NODE_FLAG_SCANNED | NODE_FLAG_SUBTREE_DONE;
        return;
    }

    char path_copy[4096];
    size_t len = strlen(dir_path);
    if (len >= sizeof(path_copy)) len = sizeof(path_copy) - 1;
    memcpy(path_copy, dir_path, len);
    path_copy[len] = '\0';

    platform_dir *d = platform_opendir(path_copy);
    if (!d) {
        s->nodes[dir_node_id].flags |= NODE_FLAG_SCANNED | NODE_FLAG_SUBTREE_DONE;
        return;
    }

    s->nodes[dir_node_id].flags |= NODE_FLAG_SCANNED;

    uint32_t child_dir_ids[MAX_FAIR_CHILDREN];
    uint32_t child_dir_count = 0;
    uint64_t own_total = 0;
    bool truncated = false;

    platform_dirent entry;
    while (platform_readdir(d, &entry)) {
        if (*budget == 0) { truncated = true; break; }
        (*budget)--;

        if (entry.is_dir) {
            uint32_t child_id = node_add(s, dir_node_id, entry.name, true, false);
            if (child_id == INVALID_INDEX) { truncated = true; break; }
            s->dirs_scanned++;

            bool cross_boundary = entry.dev_id != s->root_dev || depth >= MAX_FAIR_DEPTH;
            bool can_recurse = !shallow && !cross_boundary;

            if (can_recurse && child_dir_count < MAX_FAIR_CHILDREN) {
                child_dir_ids[child_dir_count++] = child_id;
            } else {
                s->nodes[child_id].size = 0;
                if (cross_boundary && !shallow) {
                    // Deliberately not auto-recursed (different filesystem,
                    // or past the depth guard) — treat as a known-empty leaf
                    // rather than re-attempting forever.
                    s->nodes[child_id].flags |= NODE_FLAG_SCANNED | NODE_FLAG_SUBTREE_DONE;
                }
                // else: shallow mode, or simply too many sibling directories
                // to track in this one call — left unscanned on purpose,
                // JIT-scanned the next time it's specifically requested.
            }
        } else {
            bool is_arch = is_archive_filename(entry.name);
            uint32_t file_id = node_add(s, dir_node_id, entry.name, is_arch, entry.is_symlink);
            if (file_id == INVALID_INDEX) { truncated = true; break; }
            s->nodes[file_id].size = entry.size;
            if (is_arch) {
                s->nodes[file_id].flags |= NODE_FLAG_IS_ARCHIVE;
            } else {
                s->nodes[file_id].flags |= NODE_FLAG_SUBTREE_DONE;
            }

            own_total += entry.size;
            s->bytes_scanned += entry.size;
            s->files_scanned++;
        }
    }
    platform_closedir(d);

    // Recurse into discovered subdirectories, each pre-allocated a fair
    // share of what's left. No rollover of an unused share between
    // siblings — that keeps this simple while still guaranteeing no sibling
    // is skipped outright the way DFS-until-budget-runs-out was.
    if (child_dir_count > 0 && *budget > 0) {
        uint32_t share = *budget / child_dir_count;
        if (share == 0) share = 1;
        for (uint32_t i = 0; i < child_dir_count && *budget > 0; i++) {
            uint32_t granted = share < *budget ? share : *budget;
            uint32_t remaining = granted;
            scan_dir_fair_locked(s, child_dir_ids[i], &remaining, shallow, depth + 1);
            *budget -= (granted - remaining);
            own_total += s->nodes[child_dir_ids[i]].size;
        }
    } else {
        for (uint32_t i = 0; i < child_dir_count; i++) {
            own_total += s->nodes[child_dir_ids[i]].size; // size 0, left unscanned
        }
    }

    s->nodes[dir_node_id].size = own_total;
    if (!truncated) s->nodes[dir_node_id].flags |= NODE_FLAG_SUBTREE_DONE;
}

static void scan_subtree_fast_locked(scan_state *s, uint32_t root_node_id, uint32_t max_entries, bool shallow) {
    uint32_t budget = max_entries;
    scan_dir_fair_locked(s, root_node_id, &budget, shallow, 0);

    // Bubble up size to ancestors if this node was deeper than root
    uint64_t final_size = s->nodes[root_node_id].size;
    if (root_node_id != 0) {
        uint32_t parent = s->nodes[root_node_id].parent;
        while (parent != INVALID_INDEX && parent < s->node_count) {
            s->nodes[parent].size += final_size;
            if (parent == 0) break;
            parent = s->nodes[parent].parent;
        }
    }
}

// ---------------------------------------------------------------------------
// RPC: start_scan (fast initial scan of root)
// ---------------------------------------------------------------------------

void start_scan(const start_scan_request *input, uint32_t token) {
    char path_buf[4096];
    if (!ag_read_str((const uint8_t *)input, input->path, path_buf, sizeof path_buf) || !path_buf[0]) {
        start_scan_complete(token, &(scan_result){ .ok = false });
        return;
    }
    const char *path = path_buf;

    uint64_t root_dev;
    bool is_dir;
    if (!platform_stat_root(path, &root_dev, &is_dir)) {
        start_scan_complete(token, &(scan_result){ .ok = false });
        return;
    }

    bool is_root_archive = !is_dir && is_archive_filename(path);
    if (!is_dir && !is_root_archive) {
        start_scan_complete(token, &(scan_result){ .ok = false });
        return;
    }

    if (g_scan) {
        scan_state_free(g_scan);
        g_scan = NULL;
    }

    scan_state *s = calloc(1, sizeof(scan_state));
    if (!s) {
        start_scan_complete(token, &(scan_result){ .ok = false });
        return;
    }
    s->root_dev = root_dev;
    s->root_path = strdup(path);
    s->token = token;
    if (!s->root_path) {
        scan_state_free(s);
        start_scan_complete(token, &(scan_result){ .ok = false });
        return;
    }
    platform_mutex_init(&s->lock);

    uint32_t root_id = node_add(s, 0, path, true, false);
    if (root_id == INVALID_INDEX) {
        scan_state_free(s);
        start_scan_complete(token, &(scan_result){ .ok = false });
        return;
    }

    if (is_root_archive) {
        s->nodes[0].flags |= NODE_FLAG_IS_ARCHIVE;
        scan_archive_locked(s, 0, path);
    } else {
        scan_subtree_fast_locked(s, 0, 10000, true);

        uint32_t top_level_dirs = 0;
        for (uint32_t c = s->nodes[0].first_child; c != INVALID_INDEX; c = s->nodes[c].next_sibling) {
            if ((s->nodes[c].flags & NODE_FLAG_IS_DIR) && !(s->nodes[c].flags & NODE_FLAG_IS_ARCHIVE)) top_level_dirs++;
        }
        if (top_level_dirs > 0) {
            uint32_t per_dir_budget = 10000 / top_level_dirs;
            if (per_dir_budget < 200) per_dir_budget = 200;
            for (uint32_t c = s->nodes[0].first_child; c != INVALID_INDEX; c = s->nodes[c].next_sibling) {
                if (!(s->nodes[c].flags & NODE_FLAG_IS_DIR) || (s->nodes[c].flags & NODE_FLAG_IS_ARCHIVE)) continue;
                scan_subtree_fast_locked(s, c, per_dir_budget, false);
            }
        }
    }

    g_scan = s;

    scan_result result = { 0 };
    result.ok = true;
    result.files_scanned = s->files_scanned;
    result.dirs_scanned = s->dirs_scanned;
    result.bytes_scanned = s->bytes_scanned;
    result.root_node_id = 0;

    start_scan_complete(token, &result);
}

// ---------------------------------------------------------------------------
// RPC: get_tree_node (fast on-demand scan of requested folder if not yet scanned)
// ---------------------------------------------------------------------------

void get_tree_node(aerogel_arena *a, const get_tree_node_request *input, tree_node_children *output) {
    scan_state *s = g_scan;

    if (!s) {
        output->ok = false;
        output->error = ag_str(a, "Invalid node id");
        output->total_child_count = 0;
        return;
    }

    uint32_t req_id = input ? input->node_id : INVALID_INDEX;
    bool is_aggregate_request = (req_id & AGGREGATE_BIT) != 0;
    uint32_t node_id = is_aggregate_request ? (req_id & ~AGGREGATE_BIT) : req_id;

    platform_mutex_lock(&s->lock);

    if (node_id >= s->node_count || node_id == AGGREGATE_NODE_ID) {
        output->ok = false;
        output->error = ag_str(a, "Invalid node id");
        output->total_child_count = 0;
        platform_mutex_unlock(&s->lock);
        return;
    }
    if (!(s->nodes[node_id].flags & NODE_FLAG_IS_DIR)) {
        output->ok = false;
        output->error = ag_str(a, "Node is not a directory");
        output->total_child_count = 0;
        platform_mutex_unlock(&s->lock);
        return;
    }

    // If not yet scanned, scan this folder quickly on-demand
    if (!(s->nodes[node_id].flags & NODE_FLAG_SCANNED)) {
        if (s->nodes[node_id].flags & NODE_FLAG_IS_ARCHIVE) {
            const char *arch_path = NULL;
            if (resolve_path(s, node_id, &arch_path) && arch_path) {
                scan_archive_locked(s, node_id, arch_path);
            } else {
                s->nodes[node_id].flags |= NODE_FLAG_SCANNED | NODE_FLAG_SUBTREE_DONE;
            }
        } else {
            scan_subtree_fast_locked(s, node_id, 10000, false);
        }
    }

    static uint32_t all_ids[8192];
    uint32_t all_count = 0;
    uint64_t total_size_of_rest = 0;
    uint32_t total_count = 0;

    for (uint32_t child = s->nodes[node_id].first_child; child != INVALID_INDEX; child = s->nodes[child].next_sibling) {
        total_count++;
        if (all_count < 8192) {
            all_ids[all_count++] = child;
        } else {
            total_size_of_rest += s->nodes[child].size;
        }
    }

    // Sort by size desc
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

    if (is_aggregate_request) {
        // Return the smaller items starting after MAX_CHILDREN
        uint32_t start_idx = all_count > MAX_CHILDREN ? MAX_CHILDREN : all_count;
        uint32_t remaining = all_count - start_idx;
        uint32_t emit_count = remaining < 2048 ? remaining : 2048;

        uint32_t children_off = AG_ARRAY(a, tree_node_child, emit_count, &output->children);
        if (a->failed) { platform_mutex_unlock(&s->lock); return; }

        for (uint32_t i = 0; i < emit_count; i++) {
            uint32_t id = all_ids[start_idx + i];
            aerogel_str name = ag_str(a, node_name(s, id));
            tree_node_child *c = AG_AT(a, children_off, tree_node_child, i);
            c->node_id      = id;
            c->name         = name;
            c->size         = s->nodes[id].size;
            c->is_dir       = (s->nodes[id].flags & NODE_FLAG_IS_DIR) != 0;
            c->is_symlink   = (s->nodes[id].flags & NODE_FLAG_IS_SYMLINK) != 0;
            c->complete     = (s->nodes[id].flags & NODE_FLAG_SUBTREE_DONE) != 0;
            c->is_aggregate = false;
            c->is_archive   = (s->nodes[id].flags & NODE_FLAG_IS_ARCHIVE) != 0;
        }

        output->ok = true;
        output->error = ag_str(a, "");
        output->total_child_count = remaining;
        platform_mutex_unlock(&s->lock);
        return;
    }

    uint32_t emit_count = all_count < MAX_CHILDREN ? all_count : MAX_CHILDREN;

    for (uint32_t i = emit_count; i < all_count; i++) {
        total_size_of_rest += s->nodes[all_ids[i]].size;
    }

    bool has_aggregate = total_count > emit_count;
    uint32_t out_count = emit_count + (has_aggregate ? 1 : 0);

    uint32_t children_off = AG_ARRAY(a, tree_node_child, out_count, &output->children);
    if (a->failed) { platform_mutex_unlock(&s->lock); return; }

    for (uint32_t i = 0; i < emit_count; i++) {
        uint32_t id = all_ids[i];
        aerogel_str name = ag_str(a, node_name(s, id));
        tree_node_child *c = AG_AT(a, children_off, tree_node_child, i);
        c->node_id      = id;
        c->name         = name;
        c->size         = s->nodes[id].size;
        c->is_dir       = (s->nodes[id].flags & NODE_FLAG_IS_DIR) != 0;
        c->is_symlink   = (s->nodes[id].flags & NODE_FLAG_IS_SYMLINK) != 0;
        c->complete     = (s->nodes[id].flags & NODE_FLAG_SUBTREE_DONE) != 0;
        c->is_aggregate = false;
        c->is_archive   = (s->nodes[id].flags & NODE_FLAG_IS_ARCHIVE) != 0;
    }

    if (has_aggregate) {
        char agg_label[64];
        snprintf(agg_label, sizeof(agg_label), "%u smaller items", total_count - emit_count);
        aerogel_str name = ag_str(a, agg_label);
        tree_node_child *agg = AG_AT(a, children_off, tree_node_child, emit_count);
        agg->node_id      = AGGREGATE_BIT | node_id;
        agg->name         = name;
        agg->size         = total_size_of_rest;
        agg->is_dir       = true;
        agg->is_symlink   = false;
        agg->complete     = true;
        agg->is_aggregate = true;
        agg->is_archive   = false;
    }

    output->ok = true;
    output->error = ag_str(a, "");
    output->total_child_count = total_count;

    platform_mutex_unlock(&s->lock);
}

// ---------------------------------------------------------------------------
// RPC: get_node_path
// ---------------------------------------------------------------------------

void get_node_path(aerogel_arena *a, const get_node_path_request *input, node_path_result *output) {
    scan_state *s = g_scan;
    uint32_t raw_id = input ? input->node_id : AGGREGATE_NODE_ID;
    uint32_t node_id = (raw_id & AGGREGATE_BIT) ? (raw_id & ~AGGREGATE_BIT) : raw_id;

    if (!s) {
        output->ok = false;
        output->path = ag_str(a, "");
        return;
    }

    platform_mutex_lock(&s->lock);
    const char *path;
    if (!resolve_path(s, node_id, &path)) {
        output->ok = false;
        output->path = ag_str(a, "");
    } else {
        output->ok = true;
        output->path = ag_str(a, path);
    }
    platform_mutex_unlock(&s->lock);
}

// ---------------------------------------------------------------------------
// Cleanup export
// ---------------------------------------------------------------------------

// __aerogel_free_ptr lives in runtime/aerogel_export.h, emitted once per library.
