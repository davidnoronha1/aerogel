// Function exports. Each takes the output arena first, so it can allocate
// strings and arrays into the message it is filling.
#include "aerogel.h"

void start_scan(aerogel_arena *a, const start_scan_request *input, scan_ack *output);
void scan_step(aerogel_arena *a, scan_progress *output);
void get_tree_node(aerogel_arena *a, const get_tree_node_request *input, tree_node_children *output);
void get_node_path(aerogel_arena *a, const get_node_path_request *input, node_path_result *output);
void reveal_in_file_manager(aerogel_arena *a, const path_request *input, op_result *output);
void move_to_trash(aerogel_arena *a, const path_request *input, op_result *output);
void open_with_default_app(aerogel_arena *a, const path_request *input, op_result *output);
void pick_folder(aerogel_arena *a, pick_folder_result *output);

AEROGEL_BEGIN_EXPORT
AEROGEL_EXPORT (start_scan,             start_scan_request,    scan_ack)
AEROGEL_EXPORTA(scan_step,                                     scan_progress)
AEROGEL_EXPORT (get_tree_node,          get_tree_node_request, tree_node_children)
AEROGEL_EXPORT (get_node_path,          get_node_path_request, node_path_result)
AEROGEL_EXPORT (reveal_in_file_manager, path_request,          op_result)
AEROGEL_EXPORT (move_to_trash,          path_request,          op_result)
AEROGEL_EXPORT (open_with_default_app,  path_request,          op_result)
AEROGEL_EXPORTA(pick_folder,                                   pick_folder_result)
AEROGEL_END_EXPORT
