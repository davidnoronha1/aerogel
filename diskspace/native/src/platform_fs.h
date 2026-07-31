#ifndef DISKSPACE_PLATFORM_FS_H
#define DISKSPACE_PLATFORM_FS_H

#include <stdint.h>
#include <stdbool.h>

// Directory-walk primitives, one implementation per platform
// (fs_scan_posix.c for Linux+macOS, fs_scan_windows.c for Windows).
// scan.c's cooperative walk loop is platform-agnostic and only talks to this API.

typedef struct platform_dir platform_dir;

typedef struct {
    char name[512];   // entry name only (not a full path), NUL-terminated
    bool is_dir;
    bool is_symlink;
    uint64_t size;     // st_size-equivalent; 0 for directories (aggregated separately)
    uint64_t dev_id;   // filesystem/volume identifier, for mount-point-crossing checks
} platform_dirent;

// Opens a directory for iteration. Returns NULL on failure (permission denied,
// not a directory, doesn't exist, ...) — platform_last_error() explains why.
platform_dir *platform_opendir(const char *path);

// Opens a subdirectory named `name` relative to an already-open `parent`
// directory (like fstatat, but for opendir) — avoids building/tracking a full
// path string on the scan's hot path (every directory descent); full paths
// are only reconstructed on demand, for get_node_path and progress display.
platform_dir *platform_opendir_at(platform_dir *parent, const char *name);

void platform_closedir(platform_dir *dir);

// Reads the next entry (skipping "." and ".." internally). Returns false at
// end-of-directory; *out is only valid when this returns true.
bool platform_readdir(platform_dir *dir, platform_dirent *out);

// Stats the scan root itself: is it a directory, and its filesystem/volume id
// (used to detect crossing onto a different filesystem during the walk).
bool platform_stat_root(const char *path, uint64_t *out_dev_id, bool *out_is_dir);

// A short, human-readable description of the last platform_* failure on this
// thread (wraps strerror(errno) on POSIX, FormatMessage on Windows). The
// returned pointer is only valid until the next platform_* call — callers
// must use it immediately (matches this codebase's synchronous, single-
// threaded call model; see native.h's request/response glue).
const char *platform_last_error(void);

#endif
