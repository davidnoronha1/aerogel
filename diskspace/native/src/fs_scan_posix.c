// Shared Linux + macOS directory-walk primitives — both are POSIX.1-2008 here,
// no divergence needed between them (unlike the OS-integration hooks, which do
// diverge — see os_hooks_linux.c / os_hooks_macos.c).
#define _POSIX_C_SOURCE 200809L

#include "platform_fs.h"

#include <dirent.h>
#include <sys/stat.h>
#include <fcntl.h>
#include <unistd.h>
#include <string.h>
#include <errno.h>
#include <stdlib.h>

struct platform_dir {
    DIR *dir;
};

const char *platform_last_error(void) {
    return strerror(errno);
}

platform_dir *platform_opendir(const char *path) {
    DIR *d = opendir(path);
    if (!d) return NULL;
    platform_dir *pd = malloc(sizeof(platform_dir));
    if (!pd) {
        closedir(d);
        return NULL;
    }
    pd->dir = d;
    return pd;
}

platform_dir *platform_opendir_at(platform_dir *parent, const char *name) {
    if (!parent) return NULL;
    int fd = openat(dirfd(parent->dir), name, O_RDONLY | O_DIRECTORY | O_CLOEXEC);
    if (fd < 0) return NULL;
    DIR *d = fdopendir(fd);
    if (!d) {
        close(fd);
        return NULL;
    }
    platform_dir *pd = malloc(sizeof(platform_dir));
    if (!pd) {
        closedir(d); // also closes fd
        return NULL;
    }
    pd->dir = d;
    return pd;
}

void platform_closedir(platform_dir *dir) {
    if (!dir) return;
    closedir(dir->dir);
    free(dir);
}

bool platform_readdir(platform_dir *dir, platform_dirent *out) {
    if (!dir) return false;

    struct dirent *entry;
    while ((entry = readdir(dir->dir)) != NULL) {
        if (strcmp(entry->d_name, ".") == 0 || strcmp(entry->d_name, "..") == 0) continue;

        // fstatat relative to the open directory's fd: one syscall, no path-string
        // building, and immune to the directory being renamed/moved mid-scan.
        // AT_SYMLINK_NOFOLLOW == lstat semantics: a symlink reports as itself
        // (S_ISDIR false, S_ISLNK true) rather than resolving through it — this is
        // what makes symlinks fall through to the "leaf" branch in scan.c's walk
        // with no special-case code needed there.
        struct stat st;
        if (fstatat(dirfd(dir->dir), entry->d_name, &st, AT_SYMLINK_NOFOLLOW) != 0) {
            continue; // entry vanished mid-scan, permission denied, etc. — skip it
        }

        size_t name_len = strlen(entry->d_name);
        if (name_len >= sizeof(out->name)) name_len = sizeof(out->name) - 1;
        memcpy(out->name, entry->d_name, name_len);
        out->name[name_len] = '\0';

        out->is_symlink = S_ISLNK(st.st_mode);
        out->is_dir = S_ISDIR(st.st_mode);
        out->size = (uint64_t)st.st_size;
        out->dev_id = (uint64_t)st.st_dev;
        return true;
    }
    return false;
}

bool platform_stat_root(const char *path, uint64_t *out_dev_id, bool *out_is_dir) {
    struct stat st;
    if (stat(path, &st) != 0) return false;
    *out_dev_id = (uint64_t)st.st_dev;
    *out_is_dir = S_ISDIR(st.st_mode);
    return true;
}
