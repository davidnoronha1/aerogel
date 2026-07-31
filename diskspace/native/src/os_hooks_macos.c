// macOS OS-integration hooks. Written against public, always-present macOS
// binaries (`open`, `osascript`) but not compiled or run anywhere in this
// session (no macOS machine available) — see the plan's named verification
// gap. Build/run on real macOS hardware before relying on this.
#define _POSIX_C_SOURCE 200809L

#include "platform_hooks.h"

#include <spawn.h>
#include <sys/wait.h>
#include <unistd.h>
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

extern char **environ;

static char g_error_scratch[512];
static char g_pick_folder_scratch[4096];

// ---------------------------------------------------------------------------
// Process spawning — argv arrays only, never a shell (same rationale as
// os_hooks_linux.c: a path containing spaces/quotes/`;` must never be
// reinterpreted as shell syntax).
// ---------------------------------------------------------------------------

static bool spawn_and_wait(char *const argv[], int *out_exit_code) {
    pid_t pid;
    posix_spawn_file_actions_t actions;
    posix_spawn_file_actions_init(&actions);
    posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0);
    posix_spawn_file_actions_addopen(&actions, 1, "/dev/null", O_WRONLY, 0);
    posix_spawn_file_actions_addopen(&actions, 2, "/dev/null", O_WRONLY, 0);

    int rc = posix_spawnp(&pid, argv[0], &actions, NULL, argv, environ);
    posix_spawn_file_actions_destroy(&actions);
    if (rc != 0) return false;

    int status;
    if (waitpid(pid, &status, 0) < 0) return false;
    *out_exit_code = WIFEXITED(status) ? WEXITSTATUS(status) : -1;
    return true;
}

static bool spawn_and_capture(char *const argv[], char *out_buf, size_t out_buf_size, int *out_exit_code) {
    int pipefd[2];
    if (pipe(pipefd) != 0) return false;

    pid_t pid;
    posix_spawn_file_actions_t actions;
    posix_spawn_file_actions_init(&actions);
    posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0);
    posix_spawn_file_actions_adddup2(&actions, pipefd[1], 1);
    posix_spawn_file_actions_addclose(&actions, pipefd[0]);
    posix_spawn_file_actions_addclose(&actions, pipefd[1]);
    posix_spawn_file_actions_addopen(&actions, 2, "/dev/null", O_WRONLY, 0);

    int rc = posix_spawnp(&pid, argv[0], &actions, NULL, argv, environ);
    posix_spawn_file_actions_destroy(&actions);
    close(pipefd[1]);
    if (rc != 0) {
        close(pipefd[0]);
        return false;
    }

    size_t total = 0;
    ssize_t n;
    while (total + 1 < out_buf_size && (n = read(pipefd[0], out_buf + total, out_buf_size - 1 - total)) > 0) {
        total += (size_t)n;
    }
    out_buf[total] = '\0';
    close(pipefd[0]);

    while (total > 0 && (out_buf[total - 1] == '\n' || out_buf[total - 1] == '\r')) {
        out_buf[--total] = '\0';
    }

    int status;
    if (waitpid(pid, &status, 0) < 0) return false;
    *out_exit_code = WIFEXITED(status) ? WEXITSTATUS(status) : -1;
    return true;
}

// Escapes a POSIX path for embedding inside an AppleScript double-quoted
// string literal (`\` -> `\\`, `"` -> `\"`). This is AppleScript syntax
// escaping, not shell escaping — argv is never passed through a shell here,
// but the path still has to survive being embedded in the script *text* we
// hand to osascript.
static void applescript_escape(const char *in, char *out, size_t out_size) {
    size_t o = 0;
    for (size_t i = 0; in[i] != '\0' && o + 2 < out_size; i++) {
        if (in[i] == '\\' || in[i] == '"') out[o++] = '\\';
        out[o++] = in[i];
    }
    out[o] = '\0';
}

// ---------------------------------------------------------------------------
// reveal / open-with
// ---------------------------------------------------------------------------

bool platform_reveal_in_file_manager(const char *path, const char **out_error) {
    char *argv[] = { "open", "-R", (char *)path, NULL };
    int exit_code;
    if (!spawn_and_wait(argv, &exit_code)) {
        *out_error = "open(1) not found";
        return false;
    }
    if (exit_code != 0) {
        *out_error = "open -R exited with an error";
        return false;
    }
    return true;
}

bool platform_open_with_default_app(const char *path, const char **out_error) {
    char *argv[] = { "open", (char *)path, NULL };
    int exit_code;
    if (!spawn_and_wait(argv, &exit_code)) {
        *out_error = "open(1) not found";
        return false;
    }
    if (exit_code != 0) {
        *out_error = "open exited with an error";
        return false;
    }
    return true;
}

// ---------------------------------------------------------------------------
// move_to_trash — via Finder over AppleScript. The clean public C API for
// this (Carbon's FSMoveObjectToTrashSync) is deprecated; osascript is always
// present on macOS and this is the commonly-used workaround.
// ---------------------------------------------------------------------------

bool platform_move_to_trash(const char *path, const char **out_error) {
    char escaped[8192];
    applescript_escape(path, escaped, sizeof(escaped));

    char script[8300];
    snprintf(script, sizeof(script), "tell application \"Finder\" to delete POSIX file \"%s\"", escaped);

    char *argv[] = { "osascript", "-e", script, NULL };
    int exit_code;
    char capture[256];
    if (!spawn_and_capture(argv, capture, sizeof(capture), &exit_code)) {
        *out_error = "osascript not found";
        return false;
    }
    if (exit_code != 0) {
        snprintf(g_error_scratch, sizeof(g_error_scratch), "Finder could not trash this item (osascript exit %d)",
                  exit_code);
        *out_error = g_error_scratch;
        return false;
    }
    return true;
}

// ---------------------------------------------------------------------------
// pick_folder — a real native folder-choose dialog via AppleScript, no extra
// dependency (unlike Linux, macOS has exactly one always-available mechanism
// for this, so there's no fallback chain here).
// ---------------------------------------------------------------------------

platform_pick_folder_status platform_pick_folder(const char **out_path, const char **out_error) {
    char *argv[] = { "osascript", "-e", "POSIX path of (choose folder)", NULL };
    int exit_code;
    if (!spawn_and_capture(argv, g_pick_folder_scratch, sizeof(g_pick_folder_scratch), &exit_code)) {
        *out_error = "osascript not found";
        return PLATFORM_PICK_FOLDER_ERROR;
    }
    if (exit_code == 0 && g_pick_folder_scratch[0] != '\0') {
        *out_path = g_pick_folder_scratch;
        return PLATFORM_PICK_FOLDER_OK;
    }
    // `choose folder` throws (non-zero exit, "User canceled." on stderr,
    // which we've discarded) when the user dismisses the dialog — there's no
    // separate signal to distinguish that from a genuine failure, so treat
    // any non-zero exit as a cancel rather than surfacing a scary error for
    // the common case.
    return PLATFORM_PICK_FOLDER_CANCELLED;
}
