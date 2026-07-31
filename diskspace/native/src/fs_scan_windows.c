// Windows directory-walk primitives. Written against the Win32 API but not
// compiled or run anywhere in this session (no Windows toolchain available) —
// see the plan's named verification gap. Build/run on real Windows hardware
// before relying on this.
//
// Known limitation: paths are held in MAX_PATH (260 char) wide buffers, not
// the `\\?\`-prefixed long-path form — very deep trees or long names may fail
// to open rather than silently truncating. Not handled here; flagged, not
// worked around, to keep this file's scope matched to what's actually been
// exercised (nothing, yet).
#include "platform_fs.h"

#include <windows.h>
#include <wchar.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

struct platform_dir {
    HANDLE handle;
    WIN32_FIND_DATAW pending;
    bool has_pending;
    wchar_t path[MAX_PATH]; // this directory's own path, no trailing backslash
};

static char g_err_buf[256];

const char *platform_last_error(void) {
    DWORD err = GetLastError();
    DWORD n = FormatMessageA(FORMAT_MESSAGE_FROM_SYSTEM | FORMAT_MESSAGE_IGNORE_INSERTS, NULL, err,
                              MAKELANGID(LANG_NEUTRAL, SUBLANG_DEFAULT), g_err_buf, sizeof(g_err_buf), NULL);
    if (n == 0) snprintf(g_err_buf, sizeof(g_err_buf), "Windows error %lu", (unsigned long)err);
    return g_err_buf;
}

static bool utf8_to_wide(const char *utf8, wchar_t *out, int out_count) {
    return MultiByteToWideChar(CP_UTF8, 0, utf8, -1, out, out_count) > 0;
}

static bool wide_to_utf8(const wchar_t *wide, char *out, int out_count) {
    return WideCharToMultiByte(CP_UTF8, 0, wide, -1, out, out_count, NULL, NULL) > 0;
}

static platform_dir *start_find(const wchar_t *dir_path) {
    wchar_t pattern[MAX_PATH + 2];
    if (swprintf(pattern, MAX_PATH + 2, L"%ls\\*", dir_path) < 0) return NULL;

    WIN32_FIND_DATAW data;
    HANDLE h = FindFirstFileW(pattern, &data);
    if (h == INVALID_HANDLE_VALUE) return NULL;

    platform_dir *pd = malloc(sizeof(platform_dir));
    if (!pd) {
        FindClose(h);
        return NULL;
    }
    pd->handle = h;
    pd->pending = data;
    pd->has_pending = true;
    wcsncpy(pd->path, dir_path, MAX_PATH - 1);
    pd->path[MAX_PATH - 1] = L'\0';
    return pd;
}

platform_dir *platform_opendir(const char *path) {
    wchar_t wpath[MAX_PATH];
    if (!utf8_to_wide(path, wpath, MAX_PATH)) return NULL;
    return start_find(wpath);
}

// Unlike the POSIX implementation (fd-relative openat, no path tracking
// needed), Win32's FindFirstFileW takes a path string every time — so each
// platform_dir here does hold its own full path, built by concatenation.
platform_dir *platform_opendir_at(platform_dir *parent, const char *name) {
    if (!parent) return NULL;
    wchar_t wname[MAX_PATH];
    if (!utf8_to_wide(name, wname, MAX_PATH)) return NULL;
    wchar_t child_path[MAX_PATH];
    if (swprintf(child_path, MAX_PATH, L"%ls\\%ls", parent->path, wname) < 0) return NULL;
    return start_find(child_path);
}

void platform_closedir(platform_dir *dir) {
    if (!dir) return;
    FindClose(dir->handle);
    free(dir);
}

static bool should_skip(const wchar_t *name) {
    return wcscmp(name, L".") == 0 || wcscmp(name, L"..") == 0;
}

bool platform_readdir(platform_dir *dir, platform_dirent *out) {
    if (!dir) return false;

    for (;;) {
        WIN32_FIND_DATAW data;
        if (dir->has_pending) {
            data = dir->pending;
            dir->has_pending = false;
        } else if (!FindNextFileW(dir->handle, &data)) {
            return false;
        }

        if (should_skip(data.cFileName)) continue;
        if (!wide_to_utf8(data.cFileName, out->name, (int)sizeof(out->name))) continue;

        // Reparse points (symlinks, directory junctions, volume mount points)
        // all share FILE_ATTRIBUTE_REPARSE_POINT — treating every one of them
        // as a non-directory leaf (never recursed) covers both "don't follow
        // symlinks" and "don't wander onto another volume via a junction" with
        // one check, matching the POSIX side's lstat-based behavior where a
        // symlink-to-dir also reports as non-a-directory.
        bool is_reparse = (data.dwFileAttributes & FILE_ATTRIBUTE_REPARSE_POINT) != 0;
        out->is_symlink = is_reparse;
        out->is_dir = ((data.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY) != 0) && !is_reparse;
        out->size = is_reparse ? 0 : (((uint64_t)data.nFileSizeHigh << 32) | (uint64_t)data.nFileSizeLow);

        // See platform_stat_root's comment: the reparse-point check above is
        // what actually prevents crossing onto another volume, so dev_id is
        // intentionally a constant here rather than a real per-entry volume
        // id — it must always compare equal to platform_stat_root's value.
        out->dev_id = 0;
        return true;
    }
}

bool platform_stat_root(const char *path, uint64_t *out_dev_id, bool *out_is_dir) {
    wchar_t wpath[MAX_PATH];
    if (!utf8_to_wide(path, wpath, MAX_PATH)) return false;

    DWORD attrs = GetFileAttributesW(wpath);
    if (attrs == INVALID_FILE_ATTRIBUTES) return false;

    *out_is_dir = (attrs & FILE_ATTRIBUTE_DIRECTORY) != 0;
    // Deliberately not a real volume-serial-number lookup — see the dev_id
    // comment in platform_readdir. Kept as a named field (rather than dropped)
    // so scan.c's mount-point-crossing check stays platform-agnostic code.
    *out_dev_id = 0;
    return true;
}
