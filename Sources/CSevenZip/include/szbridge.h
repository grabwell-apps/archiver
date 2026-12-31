// Our small C interface over the LZMA SDK's 7z handler (Vendor/lzma-sdk, public domain).
// It covers what libarchive can't do with 7z: encryption (7zAES, with encrypted names), reading archives split
// into .7z.001 parts, writing split archives and changing an archive in place without recompressing it.
#ifndef SZBRIDGE_H
#define SZBRIDGE_H

#include <stdint.h>
#include <stddef.h>

#ifdef __cplusplus
extern "C" {
#endif

/* Results (macros, so Swift sees them as Int32). */
#define SZB_OK 0
#define SZB_E_OPEN 1   /* a part can't be opened or read: see szb_errno */
#define SZB_E_NOT_7Z 2
#define SZB_E_PASSWORD_NEEDED 3
#define SZB_E_WRONG_PASSWORD 4
#define SZB_E_DATA 5   /* damaged data */
#define SZB_E_CRC 6   /* checksum mismatch */
#define SZB_E_UNSUPPORTED 7   /* a compression method this build doesn't have */
#define SZB_E_UNEXPECTED_END 8   /* the archive ends early (a part is missing or cut short) */
#define SZB_E_CANCELLED 9
#define SZB_E_MEMORY 10
#define SZB_E_WRITE 11   /* the new archive can't be written: see szb_errno */
#define SZB_E_SOURCE 12   /* a file to add can't be read: see szb_errno and failed_item */
#define SZB_E_OTHER 13

typedef struct szb_reader szb_reader;

typedef struct {
    const char *path;           /* UTF-8, '/' separators; valid while the reader is open */
    int is_dir;
    int is_anti;
    int encrypted;
    uint64_t size;
    int has_pack_size; uint64_t pack_size;
    int has_mtime; int64_t mtime_sec; int32_t mtime_nsec;
    int has_ctime; int64_t ctime_sec; int32_t ctime_nsec;
    int has_atime; int64_t atime_sec; int32_t atime_nsec;
    int has_attrib; uint32_t attrib;   /* Windows attributes; 0x8000 set = Unix mode in the high 16 bits */
    int has_crc; uint32_t crc;
    const char *method;         /* e.g. "LZMA2:24 7zAES", may be "" */
} szb_item;

typedef struct {
    int headers_encrypted;      /* names are encrypted too (a password was needed to list it) */
    int any_encrypted;
    int solid;
    uint32_t num_blocks;
    uint64_t phy_size;
    uint32_t num_volumes;
    const char *method;         /* archive's methods, e.g. "LZMA2:24 BCJ 7zAES" */
} szb_info;

/// Opens a 7z archive made of `count` parts, in order (one part for a plain .7z). `password` may be NULL.
/// Returns NULL and sets *error when it can't be opened.
szb_reader *szb_open(const char *const *volumes, int count, const char *password, int *error);
void szb_close(szb_reader *r);
uint32_t szb_count(szb_reader *r);
int szb_item_at(szb_reader *r, uint32_t index, szb_item *out);
void szb_get_info(szb_reader *r, szb_info *out);
/// errno of the last open or write failure.
int szb_errno(szb_reader *r);

/// Reads item `index`'s data in archive order, like reading a stream: > 0 bytes copied, 0 at its end, < 0 = -error.
/// Items before `index` that haven't been read are decoded and dropped (a solid block must be decoded in order).
int64_t szb_read(szb_reader *r, uint32_t index, void *buf, size_t size);
/// Bytes of the archive read so far by the decoder (for progress).
uint64_t szb_packed_position(szb_reader *r);
/// Decodes the given items (all items when indices is NULL) without keeping the data and reports each result.
typedef int (*szb_test_fn)(void *ctx, uint32_t index, int result, uint64_t packed_done);   /* nonzero = stop */
int szb_test(szb_reader *r, const uint32_t *indices, uint32_t count, szb_test_fn report, void *ctx);

typedef struct {
    const char *name;           /* UTF-8 path inside the archive */
    int64_t from_index;         /* >= 0: an item of the base archive, data copied as is; -1: new item */
    const char *source_path;    /* new item's data from this file (NULL: no data) */
    const void *data;           /* or from these bytes (a symlink's target) */
    size_t data_size;
    int is_dir;
    uint64_t size;
    int has_mtime; int64_t mtime_sec; int32_t mtime_nsec;
    int has_ctime; int64_t ctime_sec; int32_t ctime_nsec;
    int has_atime; int64_t atime_sec; int32_t atime_nsec;
    int has_attrib; uint32_t attrib;
} szb_update_item;

typedef struct {
    const char *method;         /* "LZMA2", "LZMA", "PPMd" or "Copy" */
    int level;                  /* 0-9 */
    int solid;
    int threads;                /* 0 = automatic */
    int encrypt_headers;
    uint64_t volume_size;       /* 0 = one file; otherwise out_path.001, .002 … */
    uint64_t dictionary_size;   /* 0 = the level's default */
    int store_ctime;            /* keep creation times */
    int store_atime;            /* keep last-opened times */
} szb_write_options;

typedef int (*szb_progress_fn)(void *ctx, uint64_t done, uint64_t total);   /* nonzero = stop */

/// Writes a new 7z archive at out_path from `items`. With `base`, items with from_index >= 0 are copied from it
/// without recompressing (the base's password decodes solid blocks that have to be rebuilt; it must equal
/// `password`). Returns SZB_OK and the number of parts written in *volumes_written.
int szb_write(szb_reader *base, const char *out_path, const szb_update_item *items, uint32_t count,
              const szb_write_options *options, const char *password,
              szb_progress_fn progress, void *ctx, uint32_t *volumes_written, int32_t *failed_item, int *error_errno);

#ifdef __cplusplus
}
#endif

#endif
