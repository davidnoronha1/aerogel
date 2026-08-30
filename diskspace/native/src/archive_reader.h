#ifndef DISKSPACE_ARCHIVE_READER_H
#define DISKSPACE_ARCHIVE_READER_H

#include <stdint.h>
#include <stdbool.h>
#include <stddef.h>

#define ARCHIVE_NODE_FLAG_IS_DIR       (1u << 0)
#define ARCHIVE_NODE_FLAG_IS_SYMLINK   (1u << 1)
#define ARCHIVE_NODE_FLAG_SUBTREE_DONE (1u << 2)
#define ARCHIVE_NODE_FLAG_SCANNED      (1u << 3)
#define ARCHIVE_NODE_FLAG_IS_ARCHIVE   (1u << 4)

bool is_archive_filename(const char *name);

bool archive_reader_is_available(void);

// Scans an archive file in-memory using libarchive (streaming headers without extracting).
// Adds virtual subdirectories and files to scan_state under archive_node_id.
bool scan_archive_locked(void *s, uint32_t archive_node_id, const char *archive_path);

// Extracts a single file entry from an archive to a temporary preview file for default app opening.
bool extract_single_archive_file(
    const char *archive_path,
    const char *inner_rel_path,
    char *out_extracted_path,
    size_t out_extracted_path_size,
    const char **out_error
);

#endif
