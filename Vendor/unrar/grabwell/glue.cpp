// Grabwell Archiver: glue between the unRAR library and the app's own interface (Sources/CUnRARShim/include/urshim.h).
// It is built into libunrar.dylib together with the unchanged unRAR sources in Vendor/unrar, and is distributed
// under the unRAR licence with them. The unRAR licence requires this paragraph in the source comments:
//
//   UnRAR source code may be used in any software to handle RAR archives without limitations free of charge, but
//   cannot be used to develop RAR (WinRAR) compatible archiver and to re-create RAR compression algorithm, which is
//   proprietary. Distribution of modified UnRAR source code in separate form or as a part of other software is
//   permitted, provided that full text of this paragraph, starting from "UnRAR source code" words, is included in
//   license, or in documentation if license is not available, and in source code comments of resulting package.
//
// The glue only reads RAR archives: listing, testing (data handed to the app), and rebuilding missing parts of a
// split set from its recovery volumes.

#include "../rar.hpp"
#include "urshim.h"

#include <climits>

struct ur_archive {
    HANDLE handle = nullptr;
    ur_callbacks callbacks{};
    std::wstring password;
    uint64_t dictionaryLimit = 0;
    RARHeaderDataEx header{};
    std::vector<wchar_t> nameBuffer = std::vector<wchar_t>(32768);
    std::vector<wchar_t> linkBuffer = std::vector<wchar_t>(32768);
    std::string name, link;
    bool stopped = false;
};

static std::string toUTF8(const wchar_t *w) {
    std::string out;
    for (; w != nullptr && *w != 0; w++) {
        uint32_t c = (uint32_t)*w;
        if (c > 0x10FFFF || (c >= 0xD800 && c <= 0xDFFF)) c = 0xFFFD;
        if (c < 0x80) out += (char)c;
        else if (c < 0x800) { out += (char)(0xC0 | (c >> 6)); out += (char)(0x80 | (c & 0x3F)); }
        else if (c < 0x10000) { out += (char)(0xE0 | (c >> 12)); out += (char)(0x80 | ((c >> 6) & 0x3F)); out += (char)(0x80 | (c & 0x3F)); }
        else { out += (char)(0xF0 | (c >> 18)); out += (char)(0x80 | ((c >> 12) & 0x3F)); out += (char)(0x80 | ((c >> 6) & 0x3F)); out += (char)(0x80 | (c & 0x3F)); }
    }
    return out;
}

static std::wstring fromUTF8(const char *s) {
    std::wstring out;
    const unsigned char *p = (const unsigned char *)s;
    while (p != nullptr && *p != 0) {
        uint32_t c = *p++;
        int more = c >= 0xF0 ? 3 : c >= 0xE0 ? 2 : c >= 0xC0 ? 1 : 0;
        if (more) c &= (0x3F >> more);
        for (int i = 0; i < more && (*p & 0xC0) == 0x80; i++) c = (c << 6) | (*p++ & 0x3F);
        out += (wchar_t)c;
    }
    return out;
}

static int mapError(int e) {
    switch (e) {
    case ERAR_SUCCESS: return UR_OK;
    case ERAR_END_ARCHIVE: return UR_END;
    case ERAR_NO_MEMORY: return UR_E_MEMORY;
    case ERAR_BAD_DATA: return UR_E_DATA;
    case ERAR_BAD_ARCHIVE: return UR_E_ARCHIVE;
    case ERAR_UNKNOWN_FORMAT: return UR_E_FORMAT;
    case ERAR_EOPEN: return UR_E_OPEN;
    case ERAR_EREAD: return UR_E_READ;
    case ERAR_MISSING_PASSWORD: return UR_E_PASSWORD_MISSING;
    case ERAR_BAD_PASSWORD: return UR_E_PASSWORD_BAD;
    case ERAR_LARGE_DICT: return UR_E_LARGE_DICT;
    case ERAR_EREFERENCE: return UR_E_REFERENCE;
    default: return UR_E_OTHER;
    }
}

static int CALLBACK callback(UINT msg, LPARAM user, LPARAM p1, LPARAM p2) {
    ur_archive *a = (ur_archive *)user;
    if (a == nullptr) return -1;
    switch (msg) {
    case UCM_CHANGEVOLUMEW: {
        int missing = p2 == RAR_VOL_ASK ? 1 : 0;
        int r = a->callbacks.volume ? a->callbacks.volume(a->callbacks.context, toUTF8((const wchar_t *)p1).c_str(), missing) : (missing ? -1 : 0);
        if (r < 0) { a->stopped = !missing; return -1; }
        return missing ? -1 : 1;   // a missing part is never looked for elsewhere
    }
    case UCM_PROCESSDATA:
        if (a->callbacks.data && a->callbacks.data(a->callbacks.context, (const void *)p1, (size_t)p2) < 0) { a->stopped = true; return -1; }
        return 1;
    case UCM_NEEDPASSWORDW: {
        if (a->password.empty() || p2 <= 1) return -1;
        wchar_t *buf = (wchar_t *)p1;
        size_t n = std::min((size_t)p2 - 1, a->password.size());
        wmemcpy(buf, a->password.data(), n);
        buf[n] = 0;
        return 1;
    }
    case UCM_LARGEDICT:
        // p1: the archive's dictionary in KB; allowed when it fits the limit the app set.
        return a->dictionaryLimit != 0 && (uint64_t)p1 * 1024 <= a->dictionaryLimit ? 1 : 0;
    case UCM_CHANGEVOLUME:
        // The narrow-character copy of the volume message comes after the wide one: a notice is let through, and a
        // missing part was already refused by the wide one.
        return p2 == RAR_VOL_NOTIFY ? 1 : -1;
    case UCM_NEEDPASSWORD:
        return -1;   // the wide version above answers
    }
    return 0;
}

static int64_t fileTime(unsigned int low, unsigned int high) {
    uint64_t t = ((uint64_t)high << 32) | low;
    if (t == 0) return INT64_MIN;
    return ((int64_t)t - 116444736000000000LL) * 100;   // 100 ns since 1601 → ns since 1970
}

extern "C" ur_archive *ur_open(const char *path, const char *password, uint64_t dictionary_limit, ur_callbacks callbacks,
                               int *error, uint32_t *flags, char *comment, size_t comment_size) {
    ur_archive *a = new (std::nothrow) ur_archive();
    if (a == nullptr) { if (error) *error = UR_E_MEMORY; return nullptr; }
    a->callbacks = callbacks;
    a->dictionaryLimit = dictionary_limit;
    if (password != nullptr) a->password = fromUTF8(password);
    std::wstring name = fromUTF8(path);
    std::vector<wchar_t> cmt(comment_size > 0 ? 65536 : 1);
    RAROpenArchiveDataEx r{};
    r.ArcNameW = name.data();
    r.OpenMode = RAR_OM_EXTRACT;
    r.Callback = callback;
    r.UserData = (LPARAM)a;
    r.CmtBufW = comment_size > 0 ? cmt.data() : nullptr;
    r.CmtBufSize = comment_size > 0 ? (unsigned int)cmt.size() : 0;
    a->handle = RAROpenArchiveEx(&r);
    if (a->handle == nullptr) {
        if (error) *error = mapError(r.OpenResult == 0 ? ERAR_EOPEN : (int)r.OpenResult);
        delete a;
        return nullptr;
    }
    uint32_t f = 0;
    if (r.Flags & ROADF_VOLUME) f |= UR_VOLUME;
    if (r.Flags & ROADF_COMMENT) f |= UR_COMMENT;
    if (r.Flags & ROADF_LOCK) f |= UR_LOCKED;
    if (r.Flags & ROADF_SOLID) f |= UR_SOLID;
    if (r.Flags & ROADF_NEWNUMBERING) f |= UR_NEW_NUMBERING;
    if (r.Flags & ROADF_SIGNED) f |= UR_SIGNED;
    if (r.Flags & ROADF_RECOVERY) f |= UR_RECOVERY;
    if (r.Flags & ROADF_ENCHEADERS) f |= UR_ENCRYPTED_HEADERS;
    if (r.Flags & ROADF_FIRSTVOLUME) f |= UR_FIRST_VOLUME;
    if (flags) *flags = f;
    if (comment != nullptr && comment_size > 0) {
        comment[0] = 0;
        if (r.CmtState == 1 || r.CmtState == ERAR_SMALL_BUF) {
            std::string c = toUTF8(cmt.data());
            size_t n = std::min(c.size(), comment_size - 1);
            memcpy(comment, c.data(), n);
            comment[n] = 0;
        }
    }
    if (error) *error = UR_OK;
    return a;
}

extern "C" int ur_next(ur_archive *a, ur_entry *e) {
    if (a == nullptr || e == nullptr) return UR_E_OTHER;
    RARHeaderDataEx &h = a->header;
    memset(&h, 0, sizeof(h));
    a->nameBuffer[0] = 0;
    a->linkBuffer[0] = 0;
    h.FileNameEx = a->nameBuffer.data();
    h.FileNameExSize = (unsigned int)a->nameBuffer.size();
    h.RedirName = a->linkBuffer.data();
    h.RedirNameSize = (unsigned int)a->linkBuffer.size();
    int r = RARReadHeaderEx(a->handle, &h);
    if (r != ERAR_SUCCESS) return mapError(r);
    a->name = toUTF8(a->nameBuffer[0] != 0 ? a->nameBuffer.data() : h.FileNameW);
    a->link = h.RedirType != 0 ? toUTF8(a->linkBuffer.data()) : std::string();
    memset(e, 0, sizeof(*e));
    e->name = a->name.c_str();
    e->link = h.RedirType != 0 ? a->link.c_str() : nullptr;
    e->size = (int64_t)(((uint64_t)h.UnpSizeHigh << 32) | h.UnpSize);
    e->packed = (int64_t)(((uint64_t)h.PackSizeHigh << 32) | h.PackSize);
    e->mtime_ns = fileTime(h.MtimeLow, h.MtimeHigh);
    e->ctime_ns = fileTime(h.CtimeLow, h.CtimeHigh);
    e->atime_ns = fileTime(h.AtimeLow, h.AtimeHigh);
    e->crc = h.FileCRC;
    e->attributes = h.FileAttr;
    e->host_os = h.HostOS;
    e->version = h.UnpVer;
    e->method = h.Method;
    e->dictionary_kb = h.DictSize;
    e->link_kind = h.RedirType;
    e->is_directory = (h.Flags & RHDF_DIRECTORY) != 0;
    e->is_encrypted = (h.Flags & RHDF_ENCRYPTED) != 0;
    e->split_before = (h.Flags & RHDF_SPLITBEFORE) != 0;
    e->split_after = (h.Flags & RHDF_SPLITAFTER) != 0;
    e->solid = (h.Flags & RHDF_SOLID) != 0;
    return UR_OK;
}

extern "C" int ur_process(ur_archive *a, int test) {
    if (a == nullptr) return UR_E_OTHER;
    a->stopped = false;
    int r = RARProcessFileW(a->handle, test ? RAR_TEST : RAR_SKIP, nullptr, nullptr);
    if (a->stopped) return UR_E_STOPPED;
    return mapError(r);
}

extern "C" void ur_set_dictionary_limit(ur_archive *a, uint64_t limit) {
    if (a != nullptr) a->dictionaryLimit = limit;
}

extern "C" void ur_close(ur_archive *a) {
    if (a == nullptr) return;
    if (a->handle != nullptr) RARCloseArchive(a->handle);
    delete a;
}

extern "C" int ur_rebuild(const char *name) {
    try {
        CommandData cmd;
        cmd.Overwrite = OVERWRITE_ALL;
        std::wstring n = fromUTF8(name);
        return RecVolumesRestore(&cmd, n, false) ? UR_OK : UR_E_DATA;
    } catch (std::bad_alloc &) {
        return UR_E_MEMORY;
    } catch (...) {
        return UR_E_OTHER;
    }
}

extern "C" const char *ur_version(void) {
    static char v[16];
    snprintf(v, sizeof(v), "%d.%02d", RARVER_MAJOR, RARVER_MINOR);
    return v;
}
