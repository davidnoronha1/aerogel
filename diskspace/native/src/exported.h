#include "app.pb-c.h"

void start_scan(const StartScanRequest *input, ScanAck *output);
void scan_step(ScanProgress *output);
void get_tree_node(const GetTreeNodeRequest *input, TreeNodeChildren *output);
void get_node_path(const GetNodePathRequest *input, NodePathResult *output);
void reveal_in_file_manager(const PathRequest *input, OpResult *output);
void move_to_trash(const PathRequest *input, OpResult *output);
void open_with_default_app(const PathRequest *input, OpResult *output);
void pick_folder(PickFolderResult *output);

AEROGEL_BEGIN_EXPORT
AEROGEL_EXPORT(start_scan, start_scan_request, scan_ack, ScanAck)
AEROGEL_EXPORTA(scan_step, scan_progress, ScanProgress)
AEROGEL_EXPORT(get_tree_node, get_tree_node_request, tree_node_children, TreeNodeChildren)
AEROGEL_EXPORT(get_node_path, get_node_path_request, node_path_result, NodePathResult)
AEROGEL_EXPORT(reveal_in_file_manager, path_request, op_result, OpResult)
AEROGEL_EXPORT(move_to_trash, path_request, op_result, OpResult)
AEROGEL_EXPORT(open_with_default_app, path_request, op_result, OpResult)
AEROGEL_EXPORTA(pick_folder, pick_folder_result, PickFolderResult)
AEROGEL_END_EXPORT
