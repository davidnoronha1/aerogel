// Thin dispatch from the exported functions to the per-platform implementations
// in platform_hooks.h. Each hook is a single bounded call triggered by a user
// click (reveal/trash/open/pick-folder) — not polled, unlike scan.c's
// cooperative walk.
#include "aerogel.h"
#include "platform_hooks.h"

// Wire strings are {offset, length} into the message and are not
// null-terminated, so each hook copies the path out before handing it to the
// platform layer.
static bool read_path(const path_request *input, char *buf, size_t n) {
    return input && ag_read_str((const uint8_t *)input, input->path, buf, n) && buf[0];
}

static void path_op(aerogel_arena *a, const path_request *input, op_result *output,
                    bool (*fn)(const char *, const char **)) {
    char path[4096];
    if (!read_path(input, path, sizeof path)) {
        output->ok = false;
        output->error = ag_str(a, "Path is empty");
        return;
    }

    const char *error = NULL;
    output->ok = fn(path, &error);
    output->error = output->ok ? ag_str(a, "") : ag_str(a, error ? error : "Unknown error");
}

void reveal_in_file_manager(aerogel_arena *a, const path_request *input, op_result *output) {
    path_op(a, input, output, platform_reveal_in_file_manager);
}

void move_to_trash(aerogel_arena *a, const path_request *input, op_result *output) {
    path_op(a, input, output, platform_move_to_trash);
}

void open_with_default_app(aerogel_arena *a, const path_request *input, op_result *output) {
    path_op(a, input, output, platform_open_with_default_app);
}

// Mirrors the status values documented in schema.h.
enum { PICK_OK = 0, PICK_CANCELLED = 1, PICK_UNAVAILABLE = 2, PICK_ERROR = 3 };

void pick_folder(aerogel_arena *a, pick_folder_result *output) {
    const char *path = NULL;
    const char *error = NULL;
    platform_pick_folder_status status = platform_pick_folder(&path, &error);

    output->path = ag_str(a, "");
    output->error = ag_str(a, "");

    switch (status) {
        case PLATFORM_PICK_FOLDER_OK:
            output->result = PICK_OK;
            output->path = ag_str(a, path);
            break;
        case PLATFORM_PICK_FOLDER_CANCELLED:
            output->result = PICK_CANCELLED;
            break;
        case PLATFORM_PICK_FOLDER_UNAVAILABLE:
            output->result = PICK_UNAVAILABLE;
            break;
        case PLATFORM_PICK_FOLDER_ERROR:
        default:
            output->result = PICK_ERROR;
            output->error = ag_str(a, error ? error : "Unknown error");
            break;
    }
}
