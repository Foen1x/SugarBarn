// The macOS SDK provides libarchive's linker stub and omits its C headers.
// This subset uses the public libarchive 3 ABI from archive.h and archive_entry.h.
#include <stdint.h>
#include <sys/stat.h>
#include <unistd.h>

struct archive;
struct archive_entry;

enum {
    ARCHIVE_EOF = 1,
    ARCHIVE_OK = 0,
    ARCHIVE_EXTRACT_TIME = 0x0004,
    ARCHIVE_EXTRACT_UNLINK = 0x0010,
    ARCHIVE_EXTRACT_SECURE_SYMLINKS = 0x0100,
    ARCHIVE_EXTRACT_SECURE_NODOTDOT = 0x0200,
    ARCHIVE_EXTRACT_SAFE_WRITES = 0x40000,
};

const char *archive_error_string(struct archive *);
struct archive *archive_read_new(void);
int archive_read_support_filter_all(struct archive *);
int archive_read_support_format_zip(struct archive *);
int archive_read_support_format_tar(struct archive *);
int archive_read_support_format_7zip(struct archive *);
int archive_read_add_passphrase(struct archive *, const char *);
int archive_read_open_fd(struct archive *, int, size_t);
int archive_read_open_memory(struct archive *, const void *, size_t);
int archive_read_next_header(struct archive *, struct archive_entry **);
ssize_t archive_read_data(struct archive *, void *, size_t);
int archive_read_data_block(struct archive *, const void **, size_t *, int64_t *);
int archive_read_free(struct archive *);

struct archive *archive_write_new(void);
int archive_write_set_format_zip(struct archive *);
int archive_write_set_format_pax_restricted(struct archive *);
int archive_write_set_format_7zip(struct archive *);
int archive_write_set_format_option(struct archive *, const char *, const char *, const char *);
int archive_write_set_passphrase(struct archive *, const char *);
int archive_write_open_fd(struct archive *, int);
struct archive *archive_write_disk_new(void);
int archive_write_disk_set_options(struct archive *, int);
int archive_write_header(struct archive *, struct archive_entry *);
ssize_t archive_write_data(struct archive *, const void *, size_t);
ssize_t archive_write_data_block(struct archive *, const void *, size_t, int64_t);
int archive_write_finish_entry(struct archive *);
int archive_write_close(struct archive *);
int archive_write_free(struct archive *);

struct archive_entry *archive_entry_new(void);
const char *archive_entry_pathname(struct archive_entry *);
const char *archive_entry_hardlink(struct archive_entry *);
int64_t archive_entry_size(struct archive_entry *);
mode_t archive_entry_filetype(struct archive_entry *);
mode_t archive_entry_perm(struct archive_entry *);
void archive_entry_set_pathname(struct archive_entry *, const char *);
void archive_entry_set_symlink(struct archive_entry *, const char *);
void archive_entry_set_hardlink(struct archive_entry *, const char *);
void archive_entry_copy_stat(struct archive_entry *, const struct stat *);
void archive_entry_set_size(struct archive_entry *, int64_t);
void archive_entry_set_perm(struct archive_entry *, mode_t);
void archive_entry_free(struct archive_entry *);
