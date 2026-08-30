#ifndef DISKSPACE_SCAN_INTERNAL_H
#define DISKSPACE_SCAN_INTERNAL_H

#include <stdint.h>
#include <stdbool.h>
#include <stdlib.h>
#include <string.h>
#include "platform_thread.h"

#define MAX_CHILDREN 80
#define NAME_ARENA_INITIAL 65536
#define NODES_INITIAL_CAP 4096
#define MAX_PATH_DEPTH 256

#define NODE_FLAG_IS_DIR       (1u << 0)
#define NODE_FLAG_IS_SYMLINK   (1u << 1)
#define NODE_FLAG_SUBTREE_DONE (1u << 2)
#define NODE_FLAG_SCANNED      (1u << 3)
#define NODE_FLAG_IS_ARCHIVE   (1u << 4)

#define AGGREGATE_BIT          (1u << 31)
#define AGGREGATE_NODE_ID      0xFFFFFFFFu
#define INVALID_INDEX          0xFFFFFFFFu

typedef struct {
    uint32_t parent;
    uint32_t first_child;
    uint32_t next_sibling;
    uint32_t name_offset; // NUL-terminated entry in name_arena
    uint64_t size;
    uint8_t flags;
} scan_node;

typedef struct scan_state {
    scan_node *nodes;
    uint32_t node_count, node_cap;

    char *name_arena;
    uint32_t name_len, name_cap;

    uint32_t files_scanned, dirs_scanned;
    uint64_t bytes_scanned;

    uint64_t root_dev;
    char *root_path;

    platform_mutex lock;
    uint32_t token;

    bool oom;
} scan_state;

static inline bool arena_add(scan_state *s, const char *name, uint32_t *out_offset) {
    size_t len = strlen(name);
    uint32_t needed = s->name_len + (uint32_t)len + 1;
    if (needed > s->name_cap) {
        uint32_t new_cap = s->name_cap ? s->name_cap * 2 : NAME_ARENA_INITIAL;
        while (new_cap < needed) new_cap *= 2;
        char *grown = realloc(s->name_arena, new_cap);
        if (!grown) {
            s->oom = true;
            return false;
        }
        s->name_arena = grown;
        s->name_cap = new_cap;
    }
    uint32_t offset = s->name_len;
    memcpy(s->name_arena + offset, name, len + 1);
    s->name_len += (uint32_t)(len + 1);
    *out_offset = offset;
    return true;
}

static inline const char *node_name(scan_state *s, uint32_t node_id) {
    return s->name_arena + s->nodes[node_id].name_offset;
}

static inline uint32_t node_add(scan_state *s, uint32_t parent, const char *name, bool is_dir, bool is_symlink) {
    if (s->oom) return INVALID_INDEX;

    if (s->node_count >= s->node_cap) {
        uint32_t new_cap = s->node_cap ? s->node_cap * 2 : NODES_INITIAL_CAP;
        scan_node *grown = realloc(s->nodes, new_cap * sizeof(scan_node));
        if (!grown) {
            s->oom = true;
            return INVALID_INDEX;
        }
        s->nodes = grown;
        s->node_cap = new_cap;
    }

    uint32_t name_offset;
    if (!arena_add(s, name, &name_offset)) return INVALID_INDEX;

    uint32_t id = s->node_count++;
    scan_node *n = &s->nodes[id];
    n->parent = parent;
    n->first_child = INVALID_INDEX;
    n->next_sibling = INVALID_INDEX;
    n->name_offset = name_offset;
    n->size = 0;
    n->flags = 0;
    if (is_dir) n->flags |= NODE_FLAG_IS_DIR;
    if (is_symlink) n->flags |= NODE_FLAG_IS_SYMLINK;

    if (id != 0) {
        scan_node *p = &s->nodes[parent];
        n = &s->nodes[id];
        n->next_sibling = p->first_child;
        p->first_child = id;
    }
    return id;
}

#endif
