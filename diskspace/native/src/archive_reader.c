#define _POSIX_C_SOURCE 200809L

#include "archive_reader.h"
#include "scan_internal.h"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>
#include <ctype.h>
#include <sys/stat.h>

#if defined(_WIN32) || defined(_WIN64)
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
typedef HMODULE lib_handle;
#define LOAD_LIB(name) LoadLibraryA(name)
#define GET_SYM(h, name) (void*)GetProcAddress((HMODULE)h, name)
#define CLOSE_LIB(h) FreeLibrary((HMODULE)h)
#else
#include <dlfcn.h>
typedef void* lib_handle;
#define LOAD_LIB(name) dlopen(name, RTLD_LAZY)
#define GET_SYM(h, name) dlsym(h, name)
#define CLOSE_LIB(h) dlclose(h)
#endif

#define AE_IFDIR 0040000

typedef void* (*fn_archive_read_new)(void);
typedef int   (*fn_archive_read_support_filter_all)(void*);
typedef int   (*fn_archive_read_support_format_all)(void*);
typedef int   (*fn_archive_read_open_filename)(void*, const char*, size_t);
typedef int   (*fn_archive_read_next_header)(void*, void**);
typedef const char* (*fn_archive_entry_pathname)(void*);
typedef int64_t (*fn_archive_entry_size)(void*);
typedef int         (*fn_archive_entry_filetype)(void*);
typedef int64_t     (*fn_archive_read_data)(void*, void*, size_t);
typedef int         (*fn_archive_read_data_skip)(void*);
typedef int         (*fn_archive_read_free)(void*);

typedef struct {
    lib_handle handle;
    fn_archive_read_new read_new;
    fn_archive_read_support_filter_all support_filter_all;
    fn_archive_read_support_format_all support_format_all;
    fn_archive_read_open_filename open_filename;
    fn_archive_read_next_header next_header;
    fn_archive_entry_pathname entry_pathname;
    fn_archive_entry_size entry_size;
    fn_archive_entry_filetype entry_filetype;
    fn_archive_read_data read_data;
    fn_archive_read_data_skip data_skip;
    fn_archive_read_free read_free;
    bool initialized;
    bool available;
} archive_lib_state;

static archive_lib_state g_arch_lib = { 0 };

static bool ends_with_ci(const char *str, const char *suffix) {
    size_t str_len = strlen(str);
    size_t suf_len = strlen(suffix);
    if (str_len < suf_len) return false;
    const char *p = str + (str_len - suf_len);
#if defined(_WIN32) || defined(_WIN64)
    return _stricmp(p, suffix) == 0;
#else
    return strcasecmp(p, suffix) == 0;
#endif
}

bool is_archive_filename(const char *name) {
    if (!name || !*name) return false;
    return ends_with_ci(name, ".tar.zst") ||
           ends_with_ci(name, ".tzst") ||
           ends_with_ci(name, ".tar.gz") ||
           ends_with_ci(name, ".tgz") ||
           ends_with_ci(name, ".tar.bz2") ||
           ends_with_ci(name, ".tbz2") ||
           ends_with_ci(name, ".tar.xz") ||
           ends_with_ci(name, ".txz") ||
           ends_with_ci(name, ".tar") ||
           ends_with_ci(name, ".zip") ||
           ends_with_ci(name, ".rar") ||
           ends_with_ci(name, ".7z") ||
           ends_with_ci(name, ".iso") ||
           ends_with_ci(name, ".cpio") ||
           ends_with_ci(name, ".deb") ||
           ends_with_ci(name, ".ar") ||
           ends_with_ci(name, ".jar") ||
           ends_with_ci(name, ".apk") ||
           ends_with_ci(name, ".aar");
}

static void init_archive_lib(void) {
    if (g_arch_lib.initialized) return;
    g_arch_lib.initialized = true;

    static const char *candidates[] = {
#if defined(_WIN32) || defined(_WIN64)
        "archive.dll",
        "libarchive.dll",
        "libarchive-13.dll",
#elif defined(__APPLE__)
        "libarchive.dylib",
        "libarchive.2.dylib",
        "/usr/lib/libarchive.dylib",
        "/opt/homebrew/lib/libarchive.dylib",
        "/usr/local/lib/libarchive.dylib",
#else
        "libarchive.so.13",
        "libarchive.so",
        "libarchive.so.19",
        "libarchive.so.18",
        "/lib/x86_64-linux-gnu/libarchive.so.13",
        "/usr/lib/x86_64-linux-gnu/libarchive.so.13",
        "/usr/lib/libarchive.so.13",
        "/usr/lib/libarchive.so",
#endif
        NULL
    };

    lib_handle h = NULL;
    for (int i = 0; candidates[i]; i++) {
        h = LOAD_LIB(candidates[i]);
        if (h) break;
    }

    if (!h) {
        g_arch_lib.available = false;
        return;
    }

    g_arch_lib.handle = h;
    g_arch_lib.read_new           = (fn_archive_read_new)GET_SYM(h, "archive_read_new");
    g_arch_lib.support_filter_all = (fn_archive_read_support_filter_all)GET_SYM(h, "archive_read_support_filter_all");
    g_arch_lib.support_format_all = (fn_archive_read_support_format_all)GET_SYM(h, "archive_read_support_format_all");
    g_arch_lib.open_filename      = (fn_archive_read_open_filename)GET_SYM(h, "archive_read_open_filename");
    g_arch_lib.next_header        = (fn_archive_read_next_header)GET_SYM(h, "archive_read_next_header");
    g_arch_lib.entry_pathname     = (fn_archive_entry_pathname)GET_SYM(h, "archive_entry_pathname");
    g_arch_lib.entry_size         = (fn_archive_entry_size)GET_SYM(h, "archive_entry_size");
    g_arch_lib.entry_filetype     = (fn_archive_entry_filetype)GET_SYM(h, "archive_entry_filetype");
    g_arch_lib.read_data          = (fn_archive_read_data)GET_SYM(h, "archive_read_data");
    g_arch_lib.data_skip          = (fn_archive_read_data_skip)GET_SYM(h, "archive_read_data_skip");
    g_arch_lib.read_free          = (fn_archive_read_free)GET_SYM(h, "archive_read_free");

    if (g_arch_lib.read_new &&
        g_arch_lib.support_filter_all &&
        g_arch_lib.support_format_all &&
        g_arch_lib.open_filename &&
        g_arch_lib.next_header &&
        g_arch_lib.entry_pathname &&
        g_arch_lib.entry_size &&
        g_arch_lib.read_free) {
        g_arch_lib.available = true;
    } else {
        g_arch_lib.available = false;
    }
}

bool archive_reader_is_available(void) {
    init_archive_lib();
    return g_arch_lib.available;
}

static uint32_t find_or_add_dir_child(scan_state *s, uint32_t parent_id, const char *name) {
    for (uint32_t c = s->nodes[parent_id].first_child; c != INVALID_INDEX; c = s->nodes[c].next_sibling) {
        if ((s->nodes[c].flags & NODE_FLAG_IS_DIR) && strcmp(node_name(s, c), name) == 0) {
            return c;
        }
    }
    uint32_t child_id = node_add(s, parent_id, name, true, false);
    if (child_id != INVALID_INDEX) {
        s->nodes[child_id].flags |= NODE_FLAG_IS_DIR | NODE_FLAG_SCANNED | NODE_FLAG_SUBTREE_DONE;
        s->dirs_scanned++;
    }
    return child_id;
}

static uint64_t aggregate_archive_subtree_size(scan_state *s, uint32_t node_id) {
    if (node_id >= s->node_count) return 0;
    uint64_t total = 0;
    for (uint32_t c = s->nodes[node_id].first_child; c != INVALID_INDEX; c = s->nodes[c].next_sibling) {
        if (s->nodes[c].flags & NODE_FLAG_IS_DIR) {
            s->nodes[c].size = aggregate_archive_subtree_size(s, c);
            total += s->nodes[c].size;
        } else {
            total += s->nodes[c].size;
        }
    }
    s->nodes[node_id].size = total;
    return total;
}

bool scan_archive_locked(void *state_ptr, uint32_t archive_node_id, const char *archive_path) {
    scan_state *s = (scan_state *)state_ptr;
    if (!s || !archive_path || archive_node_id >= s->node_count) return false;

    init_archive_lib();
    if (!g_arch_lib.available) return false;

    void *a = g_arch_lib.read_new();
    if (!a) return false;

    g_arch_lib.support_filter_all(a);
    g_arch_lib.support_format_all(a);

    if (g_arch_lib.open_filename(a, archive_path, 10240) != 0) {
        g_arch_lib.read_free(a);
        return false;
    }

    void *entry = NULL;
    char path_buf[2048];

    while (g_arch_lib.next_header(a, &entry) == 0 && !s->oom) {
        const char *raw_path = g_arch_lib.entry_pathname(entry);
        if (!raw_path || !*raw_path) {
            if (g_arch_lib.data_skip) g_arch_lib.data_skip(a);
            continue;
        }

        int64_t raw_size = g_arch_lib.entry_size(entry);
        uint64_t entry_size = (uint64_t)(raw_size > 0 ? raw_size : 0);
        int filetype = g_arch_lib.entry_filetype ? g_arch_lib.entry_filetype(entry) : 0;
        bool is_dir = (filetype == AE_IFDIR);

        size_t len = strlen(raw_path);
        if (len >= sizeof(path_buf)) len = sizeof(path_buf) - 1;
        memcpy(path_buf, raw_path, len);
        path_buf[len] = '\0';

        // Normalize slashes
        for (size_t i = 0; i < len; i++) {
            if (path_buf[i] == '\\') path_buf[i] = '/';
        }

        // Strip leading slashes or ./
        char *p = path_buf;
        while (*p == '.' && *(p + 1) == '/') p += 2;
        while (*p == '/') p++;

        // Remove trailing slashes
        size_t plen = strlen(p);
        if (plen > 0 && p[plen - 1] == '/') {
            p[plen - 1] = '\0';
            plen--;
            is_dir = true;
        }

        if (plen == 0 || strcmp(p, ".") == 0) {
            if (g_arch_lib.data_skip) g_arch_lib.data_skip(a);
            continue;
        }

        // Tokenize and build directory tree
        uint32_t curr_parent = archive_node_id;
        char *token = p;
        char *next_slash = NULL;

        while ((next_slash = strchr(token, '/')) != NULL) {
            *next_slash = '\0';
            if (*token) {
                curr_parent = find_or_add_dir_child(s, curr_parent, token);
                if (curr_parent == INVALID_INDEX) break;
            }
            token = next_slash + 1;
        }

        if (curr_parent != INVALID_INDEX && *token) {
            if (is_dir) {
                find_or_add_dir_child(s, curr_parent, token);
            } else {
                uint32_t file_id = node_add(s, curr_parent, token, false, false);
                if (file_id != INVALID_INDEX) {
                    s->nodes[file_id].size = entry_size;
                    s->nodes[file_id].flags |= NODE_FLAG_SUBTREE_DONE;
                    s->files_scanned++;
                    s->bytes_scanned += entry_size;
                }
            }
        }

        if (g_arch_lib.data_skip) {
            g_arch_lib.data_skip(a);
        }
    }

    g_arch_lib.read_free(a);

    // Compute inner sizes
    aggregate_archive_subtree_size(s, archive_node_id);

    s->nodes[archive_node_id].flags |= NODE_FLAG_IS_DIR | NODE_FLAG_IS_ARCHIVE | NODE_FLAG_SCANNED | NODE_FLAG_SUBTREE_DONE;
    return true;
}

static void get_temp_dir(char *buf, size_t size) {
#if defined(_WIN32) || defined(_WIN64)
    const char *env = getenv("TEMP");
    if (!env || !*env) env = getenv("TMP");
    if (env && *env) {
        snprintf(buf, size, "%s", env);
        return;
    }
    snprintf(buf, size, "C:\\Temp");
#else
    const char *env = getenv("TMPDIR");
    if (env && *env) {
        snprintf(buf, size, "%s", env);
        return;
    }
    snprintf(buf, size, "/tmp");
#endif
}

bool extract_single_archive_file(
    const char *archive_path,
    const char *inner_rel_path,
    char *out_extracted_path,
    size_t out_extracted_path_size,
    const char **out_error
) {
    if (!archive_path || !inner_rel_path || !out_extracted_path || out_extracted_path_size == 0) {
        if (out_error) *out_error = "Invalid parameters";
        return false;
    }

    init_archive_lib();
    if (!g_arch_lib.available || !g_arch_lib.read_data) {
        if (out_error) *out_error = "libarchive not available for extraction";
        return false;
    }

    void *a = g_arch_lib.read_new();
    if (!a) {
        if (out_error) *out_error = "Failed to initialize archive reader";
        return false;
    }

    g_arch_lib.support_filter_all(a);
    g_arch_lib.support_format_all(a);

    if (g_arch_lib.open_filename(a, archive_path, 10240) != 0) {
        g_arch_lib.read_free(a);
        if (out_error) *out_error = "Could not open archive";
        return false;
    }

    // Clean up inner_rel_path to match archive entries
    const char *target = inner_rel_path;
    while (*target == '.' && *(target + 1) == '/') target += 2;
    while (*target == '/') target++;

    char tmp_base[1024];
    get_temp_dir(tmp_base, sizeof(tmp_base));

    char preview_dir[1024];
    snprintf(preview_dir, sizeof(preview_dir), "%s/aerogel-preview", tmp_base);
#if defined(_WIN32) || defined(_WIN64)
    CreateDirectoryA(preview_dir, NULL);
#else
    mkdir(preview_dir, 0700);
#endif

    const char *fname = strrchr(target, '/');
    fname = fname ? fname + 1 : target;

    char out_file[2048];
    snprintf(out_file, sizeof(out_file), "%s/%s", preview_dir, fname);

    void *entry = NULL;
    char path_buf[2048];
    bool found = false;

    while (g_arch_lib.next_header(a, &entry) == 0) {
        const char *raw_path = g_arch_lib.entry_pathname(entry);
        if (!raw_path || !*raw_path) {
            if (g_arch_lib.data_skip) g_arch_lib.data_skip(a);
            continue;
        }

        size_t len = strlen(raw_path);
        if (len >= sizeof(path_buf)) len = sizeof(path_buf) - 1;
        memcpy(path_buf, raw_path, len);
        path_buf[len] = '\0';

        // Normalize slashes
        for (size_t i = 0; i < len; i++) {
            if (path_buf[i] == '\\') path_buf[i] = '/';
        }

        char *p = path_buf;
        while (*p == '.' && *(p + 1) == '/') p += 2;
        while (*p == '/') p++;
        size_t plen = strlen(p);
        if (plen > 0 && p[plen - 1] == '/') p[--plen] = '\0';

        if (strcmp(p, target) == 0) {
            FILE *f = fopen(out_file, "wb");
            if (!f) {
                g_arch_lib.read_free(a);
                if (out_error) *out_error = "Could not create preview file in temp directory";
                return false;
            }

            char buf[16384];
            int64_t bytes = 0;
            while ((bytes = g_arch_lib.read_data(a, buf, sizeof(buf))) > 0) {
                fwrite(buf, 1, (size_t)bytes, f);
            }
            fclose(f);
            found = true;
            break;
        } else {
            if (g_arch_lib.data_skip) g_arch_lib.data_skip(a);
        }
    }

    g_arch_lib.read_free(a);

    if (!found) {
        if (out_error) *out_error = "File not found inside archive";
        return false;
    }

    snprintf(out_extracted_path, out_extracted_path_size, "%s", out_file);
    return true;
}

