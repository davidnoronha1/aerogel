// Thin dispatch from the proto-shaped exported functions to the per-platform
// implementations in platform_hooks.h. Each hook is a single bounded call
// triggered by a user click (reveal/trash/open/pick-folder) — not polled,
// unlike scan.c's cooperative walk.
#include "app.pb-c.h"
#include "platform_hooks.h"

static void set_op_result(OpResult *output, bool ok, const char *error) {
    output->ok = ok;
    output->error = ok ? "" : (char *)(error ? error : "Unknown error");
}

void reveal_in_file_manager(const PathRequest *input, OpResult *output) {
    const char *error = NULL;
    bool ok = input && input->path && *input->path && platform_reveal_in_file_manager(input->path, &error);
    set_op_result(output, ok, ok ? NULL : (input && input->path && *input->path ? error : "Path is empty"));
}

void move_to_trash(const PathRequest *input, OpResult *output) {
    const char *error = NULL;
    bool ok = input && input->path && *input->path && platform_move_to_trash(input->path, &error);
    set_op_result(output, ok, ok ? NULL : (input && input->path && *input->path ? error : "Path is empty"));
}

void open_with_default_app(const PathRequest *input, OpResult *output) {
    const char *error = NULL;
    bool ok = input && input->path && *input->path && platform_open_with_default_app(input->path, &error);
    set_op_result(output, ok, ok ? NULL : (input && input->path && *input->path ? error : "Path is empty"));
}

void pick_folder(PickFolderResult *output) {
    const char *path = NULL;
    const char *error = NULL;
    platform_pick_folder_status status = platform_pick_folder(&path, &error);

    output->path = "";
    output->error = "";

    switch (status) {
        case PLATFORM_PICK_FOLDER_OK:
            output->result = PICK_FOLDER_RESULT__STATUS__OK;
            output->path = (char *)path;
            break;
        case PLATFORM_PICK_FOLDER_CANCELLED:
            output->result = PICK_FOLDER_RESULT__STATUS__CANCELLED;
            break;
        case PLATFORM_PICK_FOLDER_UNAVAILABLE:
            output->result = PICK_FOLDER_RESULT__STATUS__UNAVAILABLE;
            break;
        case PLATFORM_PICK_FOLDER_ERROR:
        default:
            output->result = PICK_FOLDER_RESULT__STATUS__ERROR;
            output->error = (char *)(error ? error : "Unknown error");
            break;
    }
}
