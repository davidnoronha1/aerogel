#include "aerogel.h"
#include "platform_hooks.h"
#include "archive_reader.h"
#include <sys/stat.h>
#include <string.h>
#include <stdio.h>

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
    char path[4096];
    if (!read_path(input, path, sizeof path)) {
        output->ok = false;
        output->error = ag_str(a, "Path is empty");
        return;
    }

    struct stat st;
    if (stat(path, &st) != 0) {
        char test_prefix[4096];
        size_t len = strlen(path);
        if (len >= sizeof(test_prefix)) len = sizeof(test_prefix) - 1;
        memcpy(test_prefix, path, len);
        test_prefix[len] = '\0';

        char *last_slash = strrchr(test_prefix, '/');
        while (last_slash != NULL) {
            *last_slash = '\0';
            if (stat(test_prefix, &st) == 0) {
                const char *error = NULL;
                output->ok = platform_reveal_in_file_manager(test_prefix, &error);
                output->error = output->ok ? ag_str(a, "") : ag_str(a, error ? error : "Unknown error");
                return;
            }
            last_slash = strrchr(test_prefix, '/');
        }
    }

    path_op(a, input, output, platform_reveal_in_file_manager);
}

void move_to_trash(aerogel_arena *a, const path_request *input, op_result *output) {
    path_op(a, input, output, platform_move_to_trash);
}

void open_with_default_app(aerogel_arena *a, const path_request *input, op_result *output) {
    char path[4096];
    if (!read_path(input, path, sizeof path)) {
        output->ok = false;
        output->error = ag_str(a, "Path is empty");
        return;
    }

    const char *error = NULL;

    // Check if the path exists directly on disk
    struct stat st;
    if (stat(path, &st) == 0 && !S_ISDIR(st.st_mode)) {
        output->ok = platform_open_with_default_app(path, &error);
        output->error = output->ok ? ag_str(a, "") : ag_str(a, error ? error : "Unknown error");
        return;
    }

    // If path does not exist on disk directly, check if it's inside an archive
    char test_prefix[4096];
    size_t len = strlen(path);
    if (len >= sizeof(test_prefix)) len = sizeof(test_prefix) - 1;
    memcpy(test_prefix, path, len);
    test_prefix[len] = '\0';

    bool found_archive = false;
    char extracted_preview_path[4096] = {0};

    char *last_slash = strrchr(test_prefix, '/');
    while (last_slash != NULL) {
        *last_slash = '\0';
        if (stat(test_prefix, &st) == 0 && !S_ISDIR(st.st_mode)) {
            const char *inner_rel = path + strlen(test_prefix) + 1;
            if (extract_single_archive_file(test_prefix, inner_rel, extracted_preview_path, sizeof(extracted_preview_path), &error)) {
                found_archive = true;
                break;
            }
        }
        last_slash = strrchr(test_prefix, '/');
    }

    if (found_archive) {
        output->ok = platform_open_with_default_app(extracted_preview_path, &error);
        output->error = output->ok ? ag_str(a, "") : ag_str(a, error ? error : "Unknown error");
        return;
    }

    // Fallback: try opening path directly
    output->ok = platform_open_with_default_app(path, &error);
    output->error = output->ok ? ag_str(a, "") : ag_str(a, error ? error : "Unknown error");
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
