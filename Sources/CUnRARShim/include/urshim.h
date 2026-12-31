// Our own small interface to the optional unRAR library (libunrar.dylib, built from Vendor/unrar with the glue in
// Vendor/unrar/grabwell). This header is ours (MIT) and holds no unRAR code: ArchiverCore only declares these
// functions and finds them at run time with dlsym, so the app works, without full RAR support, when the library is
// missing or turned off ("Free software only").
#ifndef URSHIM_H
#define URSHIM_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct ur_archive ur_archive;

enum {
    UR_OK = 0,
    UR_END = 1,
    UR_E_MEMORY = -1,
    UR_E_DATA = -2,             // checksum error in an entry's data
    UR_E_ARCHIVE = -3,          // damaged headers
    UR_E_FORMAT = -4,           // not a RAR archive
    UR_E_OPEN = -5,             // can't open (or a part is missing)
    UR_E_READ = -6,
    UR_E_PASSWORD_MISSING = -7,
    UR_E_PASSWORD_BAD = -8,
    UR_E_LARGE_DICT = -9,       // dictionary over the allowed memory
    UR_E_STOPPED = -10,         // a callback asked to stop
    UR_E_REFERENCE = -11,       // a file copy refers to an entry that isn't there
    UR_E_OTHER = -12,
};

// Archive flags.
enum {
    UR_VOLUME = 1 << 0, UR_COMMENT = 1 << 1, UR_LOCKED = 1 << 2, UR_SOLID = 1 << 3, UR_NEW_NUMBERING = 1 << 4,
    UR_SIGNED = 1 << 5, UR_RECOVERY = 1 << 6, UR_ENCRYPTED_HEADERS = 1 << 7, UR_FIRST_VOLUME = 1 << 8,
};

// Link kinds of an entry.
enum { UR_LINK_NONE = 0, UR_LINK_UNIX = 1, UR_LINK_WINDOWS = 2, UR_LINK_JUNCTION = 3, UR_LINK_HARD = 4, UR_LINK_COPY = 5 };

typedef struct {
    const char *name;           // UTF-8, valid until the next ur_next
    const char *link;           // UTF-8 link target, or NULL
    int64_t size;
    int64_t packed;
    int64_t mtime_ns;           // nanoseconds since 1970; INT64_MIN when not stored
    int64_t ctime_ns;
    int64_t atime_ns;
    uint32_t crc;
    uint32_t attributes;        // Unix mode when made on Unix, DOS attributes otherwise
    uint32_t host_os;           // 0 MS-DOS, 1 OS/2, 2 Windows, 3 Unix, 4 Mac OS, 5 BeOS
    uint32_t version;           // RAR version needed (e.g. 29, 50, 70)
    uint32_t method;            // 0x30 store … 0x35 best
    uint32_t dictionary_kb;
    uint32_t link_kind;
    int32_t is_directory;
    int32_t is_encrypted;
    int32_t split_before;
    int32_t split_after;
    int32_t solid;
} ur_entry;

// Data of the entry being tested; return < 0 to stop.
typedef int (*ur_data_fn)(void *context, const void *data, size_t size);
// The next part of a split set: `missing` is 1 when it can't be found. Return < 0 to stop, >= 0 to go on.
typedef int (*ur_volume_fn)(void *context, const char *name, int missing);

typedef struct {
    ur_data_fn data;
    ur_volume_fn volume;
    void *context;
} ur_callbacks;

// Opens `path` (UTF-8) for reading entry by entry. `password` may be NULL. Dictionaries larger than
// `dictionary_limit` bytes are refused (UR_E_LARGE_DICT); 0 means unRAR's own default. The comment, when there is
// one, is written as UTF-8 into `comment` (up to `comment_size` bytes). NULL on failure, with `*error` set.
ur_archive *ur_open(const char *path, const char *password, uint64_t dictionary_limit, ur_callbacks callbacks,
                    int *error, uint32_t *flags, char *comment, size_t comment_size);
// The next entry's header: UR_OK, UR_END or an error.
int ur_next(ur_archive *archive, ur_entry *entry);
// Tests (1: data goes to the data callback) or skips (0) the current entry: UR_OK or an error.
int ur_process(ur_archive *archive, int test);
// Changes the dictionary limit of an open archive (after the user allowed more memory).
void ur_set_dictionary_limit(ur_archive *archive, uint64_t limit);
void ur_close(ur_archive *archive);

// Rebuilds missing or damaged parts of a split set from its recovery volumes (.rev). `name` is any part or .rev
// file. UR_OK when the set is complete afterwards.
int ur_rebuild(const char *name);

// "7.30", the unRAR version built in.
const char *ur_version(void);

#ifdef __cplusplus
}
#endif

#endif
