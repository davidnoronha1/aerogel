#define _POSIX_C_SOURCE 200809L

#include "platform_hooks.h"

#include <spawn.h>
#include <sys/wait.h>
#include <sys/stat.h>
#include <sys/types.h>
#include <unistd.h>
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <errno.h>
#include <time.h>

extern char **environ;

static char g_error_scratch[512];

// ---------------------------------------------------------------------------
// Process spawning — argv arrays only, never a shell, so a filename containing
// spaces/quotes/`;`/etc. can never be misinterpreted as shell syntax.
// ---------------------------------------------------------------------------

// Spawns argv[0] and waits for it to exit. Returns false if the executable
// itself couldn't be found/started (distinct from "ran but exited non-zero").
static bool spawn_and_wait(char *const argv[], int *out_exit_code) {
    pid_t pid;
    posix_spawn_file_actions_t actions;
    posix_spawn_file_actions_init(&actions);
    // Detach from the launcher's stdio — these are fire-and-forget GUI tools.
    posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0);
    posix_spawn_file_actions_addopen(&actions, 1, "/dev/null", O_WRONLY, 0);
    posix_spawn_file_actions_addopen(&actions, 2, "/dev/null", O_WRONLY, 0);

    int rc = posix_spawnp(&pid, argv[0], &actions, NULL, argv, environ);
    posix_spawn_file_actions_destroy(&actions);
    if (rc != 0) return false; // e.g. ENOENT — tool not installed

    int status;
    if (waitpid(pid, &status, 0) < 0) return false;
    *out_exit_code = WIFEXITED(status) ? WEXITSTATUS(status) : -1;
    return true;
}

// Spawns argv[0], captures its stdout into out_buf (trimmed of a trailing
// newline), and reports its exit code. Returns false if the executable
// couldn't be found/started.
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

// ---------------------------------------------------------------------------
// Path helpers
// ---------------------------------------------------------------------------

static void parent_dir_of(const char *path, char *out, size_t out_size) {
    size_t len = strlen(path);
    while (len > 1 && path[len - 1] == '/') len--; // trim trailing slashes
    size_t i = len;
    while (i > 0 && path[i - 1] != '/') i--;
    if (i == 0) {
        snprintf(out, out_size, "/");
        return;
    }
    while (i > 1 && path[i - 1] == '/') i--; // trim slashes before the basename
    size_t copy_len = i < out_size - 1 ? i : out_size - 1;
    memcpy(out, path, copy_len);
    out[copy_len] = '\0';
}

static const char *basename_of(const char *path) {
    const char *slash = strrchr(path, '/');
    return slash ? slash + 1 : path;
}

// ---------------------------------------------------------------------------
// reveal / open-with
// ---------------------------------------------------------------------------

bool platform_reveal_in_file_manager(const char *path, const char **out_error) {
    char parent[4096];
    parent_dir_of(path, parent, sizeof(parent));
    char *argv[] = { "xdg-open", parent, NULL };
    int exit_code;
    if (!spawn_and_wait(argv, &exit_code)) {
        *out_error = "xdg-open not found (no supported file manager launcher on this system)";
        return false;
    }
    if (exit_code != 0) {
        *out_error = "xdg-open exited with an error";
        return false;
    }
    return true;
}

bool platform_open_with_default_app(const char *path, const char **out_error) {
    char *argv[] = { "xdg-open", (char *)path, NULL };
    int exit_code;
    if (!spawn_and_wait(argv, &exit_code)) {
        *out_error = "xdg-open not found";
        return false;
    }
    if (exit_code != 0) {
        *out_error = "xdg-open exited with an error";
        return false;
    }
    return true;
}

// ---------------------------------------------------------------------------
// move_to_trash — freedesktop.org Trash spec, implemented directly (no
// external tool): https://specifications.freedesktop.org/trash-spec/latest/
// ---------------------------------------------------------------------------

static bool ensure_dir(const char *path) {
    if (mkdir(path, 0700) == 0) return true;
    return errno == EEXIST;
}

static bool mkdir_p_trash_dirs(const char *xdg_data_home, char *out_files_dir, char *out_info_dir, size_t buf_size) {
    char trash_dir[4096];
    snprintf(trash_dir, sizeof(trash_dir), "%s/Trash", xdg_data_home);
    snprintf(out_files_dir, buf_size, "%s/files", trash_dir);
    snprintf(out_info_dir, buf_size, "%s/info", trash_dir);

    if (!ensure_dir(xdg_data_home)) return false; // best-effort; usually already exists
    if (!ensure_dir(trash_dir)) return false;
    if (!ensure_dir(out_files_dir)) return false;
    if (!ensure_dir(out_info_dir)) return false;
    return true;
}

// Percent-encodes everything outside a conservative "unreserved" set, per the
// trash spec's requirement that Path= be a valid (partial) URI.
static void percent_encode(const char *in, char *out, size_t out_size) {
    static const char *hex = "0123456789ABCDEF";
    size_t o = 0;
    for (size_t i = 0; in[i] != '\0' && o + 4 < out_size; i++) {
        unsigned char c = (unsigned char)in[i];
        bool unreserved = (c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z') || (c >= '0' && c <= '9') ||
                           c == '-' || c == '_' || c == '.' || c == '~' || c == '/';
        if (unreserved) {
            out[o++] = (char)c;
        } else {
            out[o++] = '%';
            out[o++] = hex[(c >> 4) & 0xF];
            out[o++] = hex[c & 0xF];
        }
    }
    out[o] = '\0';
}

bool platform_move_to_trash(const char *path, const char **out_error) {
    const char *xdg_data_home_env = getenv("XDG_DATA_HOME");
    char xdg_data_home[4096];
    if (xdg_data_home_env && *xdg_data_home_env) {
        snprintf(xdg_data_home, sizeof(xdg_data_home), "%s", xdg_data_home_env);
    } else {
        const char *home = getenv("HOME");
        if (!home || !*home) {
            *out_error = "Cannot determine home directory ($HOME unset)";
            return false;
        }
        snprintf(xdg_data_home, sizeof(xdg_data_home), "%s/.local/share", home);
    }

    char files_dir[4608], info_dir[4608];
    if (!mkdir_p_trash_dirs(xdg_data_home, files_dir, info_dir, sizeof(files_dir))) {
        *out_error = "Could not create Trash directories";
        return false;
    }

    const char *base = basename_of(path);
    char target_name[512];
    char dest_path[5200];
    char info_path[5300];
    snprintf(target_name, sizeof(target_name), "%s", base);

    // Resolve collisions per spec: filename, then filename.2, filename.3, ...
    for (int attempt = 1; attempt <= 1000; attempt++) {
        snprintf(dest_path, sizeof(dest_path), "%s/%s", files_dir, target_name);
        struct stat st;
        if (lstat(dest_path, &st) != 0 && errno == ENOENT) break;
        snprintf(target_name, sizeof(target_name), "%s.%d", base, attempt + 1);
    }
    snprintf(info_path, sizeof(info_path), "%s/%s.trashinfo", info_dir, target_name);

    char encoded_path[8192];
    percent_encode(path, encoded_path, sizeof(encoded_path));

    time_t t = time(NULL);
    struct tm tm_local;
    localtime_r(&t, &tm_local);
    char date_buf[32];
    strftime(date_buf, sizeof(date_buf), "%Y-%m-%dT%H:%M:%S", &tm_local);

    FILE *info_file = fopen(info_path, "wx"); // fail if it somehow already exists — collision resolved above
    if (!info_file) {
        snprintf(g_error_scratch, sizeof(g_error_scratch), "Could not write trash metadata: %s", strerror(errno));
        *out_error = g_error_scratch;
        return false;
    }
    fprintf(info_file, "[Trash Info]\nPath=%s\nDeletionDate=%s\n", encoded_path, date_buf);
    fclose(info_file);

    if (rename(path, dest_path) != 0) {
        remove(info_path);
        if (errno == EXDEV) {
            *out_error = "Cannot trash across filesystems (v1 limitation) — rename() returned EXDEV";
        } else {
            snprintf(g_error_scratch, sizeof(g_error_scratch), "Could not move to Trash: %s", strerror(errno));
            *out_error = g_error_scratch;
        }
        return false;
    }

    return true;
}

// ---------------------------------------------------------------------------
// pick_folder — best-effort: zenity, then kdialog, else UNAVAILABLE.
// ---------------------------------------------------------------------------

static char g_pick_folder_scratch[4096];

platform_pick_folder_status platform_pick_folder(const char **out_path, const char **out_error) {
    char *zenity_argv[] = { "zenity", "--file-selection", "--directory", "--title=Choose a folder to scan", NULL };
    int exit_code;
    if (spawn_and_capture(zenity_argv, g_pick_folder_scratch, sizeof(g_pick_folder_scratch), &exit_code)) {
        if (exit_code == 0 && g_pick_folder_scratch[0] != '\0') {
            *out_path = g_pick_folder_scratch;
            return PLATFORM_PICK_FOLDER_OK;
        }
        if (exit_code == 1) return PLATFORM_PICK_FOLDER_CANCELLED; // zenity's Cancel exit code
        *out_error = "zenity exited with an unexpected error";
        return PLATFORM_PICK_FOLDER_ERROR;
    }

    const char *home = getenv("HOME");
    char kdialog_argv_buf[4096];
    snprintf(kdialog_argv_buf, sizeof(kdialog_argv_buf), "%s", home ? home : "/");
    char *kdialog_argv[] = { "kdialog", "--getexistingdirectory", kdialog_argv_buf, NULL };
    if (spawn_and_capture(kdialog_argv, g_pick_folder_scratch, sizeof(g_pick_folder_scratch), &exit_code)) {
        if (exit_code == 0 && g_pick_folder_scratch[0] != '\0') {
            *out_path = g_pick_folder_scratch;
            return PLATFORM_PICK_FOLDER_OK;
        }
        if (exit_code != 0) return PLATFORM_PICK_FOLDER_CANCELLED; // kdialog's Cancel behavior
        *out_error = "kdialog exited with an unexpected error";
        return PLATFORM_PICK_FOLDER_ERROR;
    }

    return PLATFORM_PICK_FOLDER_UNAVAILABLE;
}
