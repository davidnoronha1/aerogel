#ifndef DISKSPACE_PLATFORM_HOOKS_H
#define DISKSPACE_PLATFORM_HOOKS_H

#include <stdbool.h>

// OS integration hooks, one implementation per platform (os_hooks_linux.c,
// os_hooks_macos.c, os_hooks_windows.c) — dispatched from the proto-shaped
// os_hooks.c. Each is a single bounded call (not polled), unlike scan.c.
//
// *out_error, when set, must point to storage that outlives the call (a
// string literal or a static scratch buffer) — callers don't copy it, per
// this codebase's synchronous/sequential call model (see scan.c's
// g_path_scratch doc comment for the same reasoning).

bool platform_reveal_in_file_manager(const char *path, const char **out_error);
bool platform_move_to_trash(const char *path, const char **out_error);
bool platform_open_with_default_app(const char *path, const char **out_error);

typedef enum {
    PLATFORM_PICK_FOLDER_OK,
    PLATFORM_PICK_FOLDER_CANCELLED,
    PLATFORM_PICK_FOLDER_UNAVAILABLE,
    PLATFORM_PICK_FOLDER_ERROR,
} platform_pick_folder_status;

// On PLATFORM_PICK_FOLDER_OK, *out_path points to storage valid until the next
// platform_pick_folder call.
platform_pick_folder_status platform_pick_folder(const char **out_path, const char **out_error);

#endif
