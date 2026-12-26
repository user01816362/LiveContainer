#ifndef SIDESIGN_CLIBARCHIVE_H
#define SIDESIGN_CLIBARCHIVE_H

#include <stddef.h>
#include <sys/types.h>

#define ARCHIVE_EOF 1
#define ARCHIVE_OK 0
#define AE_IFLNK 0120000
#define AE_IFDIR 0040000

struct archive;
struct archive_entry;

struct archive *archive_read_new(void);
int archive_read_support_format_zip(struct archive *);
int archive_read_support_filter_all(struct archive *);
int archive_read_open_filename(struct archive *, const char *filename, size_t block_size);
int archive_read_next_header(struct archive *, struct archive_entry **);
long long archive_read_data(struct archive *, void *, size_t);
int archive_read_free(struct archive *);
const char *archive_entry_pathname(struct archive_entry *);
mode_t archive_entry_filetype(struct archive_entry *);

#endif
