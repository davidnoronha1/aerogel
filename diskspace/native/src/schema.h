// Message schema. This file replaces app.proto — there is no protoc, no
// protobuf-c, and no generated code. The FIELDS macros expand twice inside
// aerogel.h: once to define the C struct, once to emit a descriptor whose
// offsets come from offsetof(). The host forwards those descriptors to the
// browser at handshake, so the JS side learns the layout at runtime.
//
//   F(type, name)           scalar, str, bytes, or blob
//   M(MsgType, name)        nested message, inline
//   A(ElemType, name)       array of ElemType

#ifndef DISKSPACE_FIELDS
#define DISKSPACE_FIELDS

// --- scanning ---

#define FIELDS_start_scan_request(F, M, A, AS) \
    F(str, path)

// The lone reply to start_scan — delivered once, whenever the background scan
// thread finishes (or immediately, on a synchronous validation failure). No
// live progress: scalar-only, so it can go through fn##_complete's flat
// memcpy (see aerogel_export.h) with no ag_str()/arena involved.
#define FIELDS_scan_result(F, M, A, AS) \
    F(bool, ok)                     \
    F(u32,  files_scanned)          \
    F(u32,  dirs_scanned)           \
    F(u64,  bytes_scanned)          \
    F(u32,  root_node_id)

// --- lazy tree access ---

#define FIELDS_get_tree_node_request(F, M, A, AS) \
    F(u32, node_id)

#define FIELDS_tree_node_child(F, M, A, AS) \
    F(u32,  node_id)                    \
    F(u64,  size)                       \
    F(str,  name)                       \
    F(bool, is_dir)                     \
    F(bool, is_symlink)                 \
    F(bool, complete)                   \
    F(bool, is_aggregate)              \
    F(bool, is_archive)

#define FIELDS_tree_node_children(F, M, A, AS) \
    F(bool, ok)                            \
    F(str,  error)                         \
    A(tree_node_child, children)           \
    F(u32,  total_child_count)

#define FIELDS_get_node_path_request(F, M, A, AS) \
    F(u32, node_id)

#define FIELDS_node_path_result(F, M, A, AS) \
    F(bool, ok)                          \
    F(str,  path)

// --- OS integration hooks ---

#define FIELDS_path_request(F, M, A, AS) \
    F(str, path)

#define FIELDS_op_result(F, M, A, AS) \
    F(bool, ok)                   \
    F(str,  error)

// result: 0 OK, 1 CANCELLED, 2 UNAVAILABLE, 3 ERROR
#define FIELDS_pick_folder_result(F, M, A, AS) \
    F(u32, result)                         \
    F(str, path)                           \
    F(str, error)

#endif // DISKSPACE_FIELDS

AEROGEL_MESSAGE(start_scan_request,    FIELDS_start_scan_request)
AEROGEL_MESSAGE(scan_result,           FIELDS_scan_result)
AEROGEL_MESSAGE(get_tree_node_request, FIELDS_get_tree_node_request)
AEROGEL_MESSAGE(tree_node_child,       FIELDS_tree_node_child)
AEROGEL_MESSAGE(tree_node_children,    FIELDS_tree_node_children)
AEROGEL_MESSAGE(get_node_path_request, FIELDS_get_node_path_request)
AEROGEL_MESSAGE(node_path_result,      FIELDS_node_path_result)
AEROGEL_MESSAGE(path_request,          FIELDS_path_request)
AEROGEL_MESSAGE(op_result,             FIELDS_op_result)
AEROGEL_MESSAGE(pick_folder_result,    FIELDS_pick_folder_result)
