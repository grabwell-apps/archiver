// Our bridge between the app and the LZMA SDK's 7z handler (see include/szbridge.h). Only this file is ours; the
// SDK under Vendor/lzma-sdk is used unchanged. The SDK is compiled with no extra macros, and so is this file: the
// handler's class layout depends on them.

#include <atomic>
#include <condition_variable>
#include <deque>
#include <mutex>
#include <string>
#include <thread>
#include <vector>

#include <errno.h>
#include <fcntl.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

#include "../../Vendor/lzma-sdk/CPP/Common/Common.h"
#include "../../Vendor/lzma-sdk/CPP/Common/MyCom.h"
#include "../../Vendor/lzma-sdk/CPP/Common/MyString.h"
#include "../../Vendor/lzma-sdk/CPP/Common/UTFConvert.h"
#include "../../Vendor/lzma-sdk/CPP/Windows/PropVariant.h"
#include "../../Vendor/lzma-sdk/CPP/7zip/Archive/IArchive.h"
#include "../../Vendor/lzma-sdk/CPP/7zip/IPassword.h"
#include "../../Vendor/lzma-sdk/CPP/7zip/Archive/7z/7zHandler.h"

#include "include/szbridge.h"

using NWindows::NCOM::CPropVariant;

static thread_local int g_lastErrno = 0;

// ---------------------------------------------------------------------------------------------------------------
// Small helpers

static UString toU(const char *utf8) {
    UString u;
    ConvertUTF8ToUnicode(AString(utf8 ? utf8 : ""), u);
    return u;
}

static std::string toUtf8(const wchar_t *w) {
    if (!w) return std::string();
    AString a;
    ConvertUnicodeToUTF8(UString(w), a);
    return std::string(a.Ptr());
}

static const UInt64 kUnixEpochInFileTime = 116444736000000000ULL;

static bool unixFromProp(const PROPVARIANT &p, int64_t &sec, int32_t &nsec) {
    if (p.vt != VT_FILETIME) return false;
    const UInt64 v = ((UInt64)p.filetime.dwHighDateTime << 32) | p.filetime.dwLowDateTime;
    if (v == 0) return false;
    const int64_t t = (int64_t)(v - kUnixEpochInFileTime);   // 100 ns steps since 1970
    int64_t s = t / 10000000, rem = t % 10000000;
    if (rem < 0) { rem += 10000000; s -= 1; }
    sec = s; nsec = (int32_t)(rem * 100);
    return true;
}

static void propFromUnix(CPropVariant &prop, int64_t sec, int32_t nsec) {
    const UInt64 v = (UInt64)((int64_t)kUnixEpochInFileTime + sec * 10000000 + nsec / 100);
    prop.SetAsTimeFrom_Ft64_Prec(v, k_PropVar_TimePrec_100ns);
}

static bool propBool(const PROPVARIANT &p) { return p.vt == VT_BOOL && p.boolVal != VARIANT_FALSE; }

static bool propU64(const PROPVARIANT &p, uint64_t &v) {
    switch (p.vt) {
        case VT_UI8: v = p.uhVal.QuadPart; return true;
        case VT_UI4: v = p.ulVal; return true;
        case VT_UI2: v = p.uiVal; return true;
        case VT_UI1: v = p.bVal; return true;
        default: return false;
    }
}

/// Maps a per-item result of the SDK to ours. Damage in an encrypted item almost always means a wrong password.
static int mapOpRes(Int32 opRes, bool encrypted) {
    using namespace NArchive::NExtract::NOperationResult;
    switch (opRes) {
        case kOK: return SZB_OK;
        case kUnsupportedMethod: return SZB_E_UNSUPPORTED;
        case kDataError: return encrypted ? SZB_E_WRONG_PASSWORD : SZB_E_DATA;
        case kCRCError: return encrypted ? SZB_E_WRONG_PASSWORD : SZB_E_CRC;
        case kUnavailable: case kUnexpectedEnd: return SZB_E_UNEXPECTED_END;
        case kWrongPassword: return SZB_E_WRONG_PASSWORD;
        default: return SZB_E_DATA;
    }
}

// ---------------------------------------------------------------------------------------------------------------
// Streams

/// The archive's parts read as one stream.
Z7_CLASS_IMP_COM_1(CVolInStream, IInStream)
    Z7_IFACE_COM7_IMP(ISequentialInStream)
public:
    std::vector<int> fds;
    std::vector<uint64_t> starts;
    uint64_t total = 0;
    uint64_t pos = 0;
    std::atomic<uint64_t> maxPos{0};
    int lastErrno = 0;

    ~CVolInStream() { for (int fd : fds) if (fd >= 0) close(fd); }

    bool add(const char *path) {
        const int fd = open(path, O_RDONLY | O_CLOEXEC);
        if (fd < 0) { lastErrno = errno; return false; }
        struct stat st;
        if (fstat(fd, &st) != 0) { lastErrno = errno; close(fd); return false; }
        fds.push_back(fd);
        starts.push_back(total);
        total += (uint64_t)st.st_size;
        return true;
    }

    bool readExact(uint64_t at, void *buf, size_t n) {
        uint64_t save = pos; pos = at;
        UInt32 got = 0;
        const HRESULT hr = Read(buf, (UInt32)n, &got);
        pos = save;
        return hr == S_OK && got == n;
    }
};

Z7_COM7F_IMF(CVolInStream::Read(void *data, UInt32 size, UInt32 *processedSize)) {
    if (processedSize) *processedSize = 0;
    UInt32 done = 0;
    while (size > 0 && pos < total) {
        size_t v = fds.size() - 1;
        while (v > 0 && starts[v] > pos) v--;
        const uint64_t volEnd = (v + 1 < starts.size()) ? starts[v + 1] : total;
        const uint64_t n = std::min<uint64_t>(size, volEnd - pos);
        const ssize_t r = pread(fds[v], (Byte *)data + done, (size_t)n, (off_t)(pos - starts[v]));
        if (r < 0) { if (errno == EINTR) continue; lastErrno = errno; if (processedSize) *processedSize = done; return E_FAIL; }
        if (r == 0) break;
        pos += (uint64_t)r; done += (UInt32)r; size -= (UInt32)r;
    }
    uint64_t m = maxPos.load();
    while (pos > m && !maxPos.compare_exchange_weak(m, pos)) {}
    if (processedSize) *processedSize = done;
    return S_OK;
}

Z7_COM7F_IMF(CVolInStream::Seek(Int64 offset, UInt32 seekOrigin, UInt64 *newPosition)) {
    Int64 base;
    switch (seekOrigin) {
        case STREAM_SEEK_SET: base = 0; break;
        case STREAM_SEEK_CUR: base = (Int64)pos; break;
        case STREAM_SEEK_END: base = (Int64)total; break;
        default: return STG_E_INVALIDFUNCTION;
    }
    if (base + offset < 0) return HRESULT_WIN32_ERROR_NEGATIVE_SEEK;
    pos = (uint64_t)(base + offset);
    if (newPosition) *newPosition = pos;
    return S_OK;
}

/// The new archive, written as one file or as parts of a fixed size (name.001, name.002 …). The 7z writer seeks
/// back to the start at the end, so parts stay open until it's done.
Z7_CLASS_IMP_COM_1(CVolOutStream, IOutStream)
    Z7_IFACE_COM7_IMP(ISequentialOutStream)
public:
    std::string base;
    uint64_t volSize = 0;
    std::vector<int> fds;
    uint64_t pos = 0, length = 0;
    int lastErrno = 0;

    ~CVolOutStream() { closeAll(); }

    std::string nameOf(size_t v) const {
        if (volSize == 0) return base;
        char suffix[32];
        snprintf(suffix, sizeof suffix, ".%03zu", v + 1);
        return base + suffix;
    }

    bool ensure(size_t v) {
        while (fds.size() <= v) {
            const std::string n = nameOf(fds.size());
            const int fd = open(n.c_str(), O_RDWR | O_CREAT | O_TRUNC | O_CLOEXEC, 0644);
            if (fd < 0) { lastErrno = errno; return false; }
            fds.push_back(fd);
        }
        return true;
    }

    void closeAll() {
        for (int &fd : fds) if (fd >= 0) { close(fd); fd = -1; }
    }

    void removeAll() {
        closeAll();
        for (size_t v = 0; v < fds.size(); v++) unlink(nameOf(v).c_str());
    }
};

Z7_COM7F_IMF(CVolOutStream::Write(const void *data, UInt32 size, UInt32 *processedSize)) {
    if (processedSize) *processedSize = 0;
    UInt32 done = 0;
    while (size > 0) {
        const size_t v = volSize ? (size_t)(pos / volSize) : 0;
        const uint64_t off = volSize ? pos % volSize : pos;
        if (!ensure(v)) return E_FAIL;
        const uint64_t room = volSize ? volSize - off : size;
        const size_t n = (size_t)std::min<uint64_t>(size, room);
        const ssize_t w = pwrite(fds[v], (const Byte *)data + done, n, (off_t)off);
        if (w < 0) { if (errno == EINTR) continue; lastErrno = errno; return E_FAIL; }
        pos += (uint64_t)w; done += (UInt32)w; size -= (UInt32)w;
        if (pos > length) length = pos;
        if (processedSize) *processedSize = done;
    }
    return S_OK;
}

Z7_COM7F_IMF(CVolOutStream::Seek(Int64 offset, UInt32 seekOrigin, UInt64 *newPosition)) {
    Int64 b;
    switch (seekOrigin) {
        case STREAM_SEEK_SET: b = 0; break;
        case STREAM_SEEK_CUR: b = (Int64)pos; break;
        case STREAM_SEEK_END: b = (Int64)length; break;
        default: return STG_E_INVALIDFUNCTION;
    }
    if (b + offset < 0) return HRESULT_WIN32_ERROR_NEGATIVE_SEEK;
    pos = (uint64_t)(b + offset);
    if (newPosition) *newPosition = pos;
    return S_OK;
}

Z7_COM7F_IMF(CVolOutStream::SetSize(UInt64 newSize)) {
    length = newSize;
    if (volSize == 0) {
        if (!ensure(0)) return E_FAIL;
        if (ftruncate(fds[0], (off_t)newSize) != 0) { lastErrno = errno; return E_FAIL; }
        return S_OK;
    }
    const size_t keep = newSize == 0 ? 1 : (size_t)((newSize + volSize - 1) / volSize);
    if (!ensure(keep - 1)) return E_FAIL;
    for (size_t v = 0; v < fds.size(); v++) {
        if (v < keep) {
            const uint64_t want = std::min<uint64_t>(volSize, newSize > v * volSize ? newSize - v * volSize : 0);
            if (ftruncate(fds[v], (off_t)want) != 0) { lastErrno = errno; return E_FAIL; }
        } else {
            if (fds[v] >= 0) close(fds[v]);
            unlink(nameOf(v).c_str());
        }
    }
    fds.resize(keep);
    return S_OK;
}

/// A file to add, read from disk.
Z7_CLASS_IMP_COM_1(CFdInStream, ISequentialInStream)
public:
    int fd = -1;
    int lastErrno = 0;
    ~CFdInStream() { if (fd >= 0) close(fd); }
};

Z7_COM7F_IMF(CFdInStream::Read(void *data, UInt32 size, UInt32 *processedSize)) {
    if (processedSize) *processedSize = 0;
    for (;;) {
        const ssize_t r = read(fd, data, size);
        if (r < 0) { if (errno == EINTR) continue; lastErrno = errno; return E_FAIL; }
        if (processedSize) *processedSize = (UInt32)r;
        return S_OK;
    }
}

/// Bytes to add (a symlink's target).
Z7_CLASS_IMP_COM_1(CMemInStream, ISequentialInStream)
public:
    std::vector<Byte> bytes;
    size_t pos = 0;
};

Z7_COM7F_IMF(CMemInStream::Read(void *data, UInt32 size, UInt32 *processedSize)) {
    const size_t n = std::min<size_t>(size, bytes.size() - pos);
    if (n) memcpy(data, bytes.data() + pos, n);
    pos += n;
    if (processedSize) *processedSize = (UInt32)n;
    return S_OK;
}

// ---------------------------------------------------------------------------------------------------------------
// Reader state

struct Item {
    std::string path, method;
    szb_item info;
};

struct Block {
    uint32_t index;
    bool end;
    int result;
    std::vector<Byte> data;
    size_t off;
};

/// Hands decoded data from the extraction thread to the reader, a few megabytes at a time.
struct Channel {
    std::mutex m;
    std::condition_variable hasData, hasRoom;
    std::deque<Block> q;
    size_t bytes = 0;
    static const size_t limit = 8u << 20;
    bool abort = false, done = false;
    int final = SZB_OK;
};

struct szb_reader {
    CMyComPtr<IInArchive> archive;
    NArchive::N7z::CHandler *handler = nullptr;
    CMyComPtr<IInStream> stream;
    CVolInStream *streamSpec = nullptr;
    bool hasPassword = false;
    UString password;
    std::vector<Item> items;
    szb_info info{};
    std::string infoMethod;
    int lastErrno = 0;

    Channel ch;
    std::thread th;
    bool running = false;
    uint32_t cursor = 0;
    int64_t lastFinished = -1;
    int lastResult = SZB_OK;
};

// ---------------------------------------------------------------------------------------------------------------
// Callbacks

Z7_CLASS_IMP_COM_2(COpenCallback, IArchiveOpenCallback, ICryptoGetTextPassword)
public:
    bool hasPassword = false;
    UString password;
    bool asked = false;
};

Z7_COM7F_IMF(COpenCallback::SetTotal(const UInt64 *, const UInt64 *)) { return S_OK; }
Z7_COM7F_IMF(COpenCallback::SetCompleted(const UInt64 *, const UInt64 *)) { return S_OK; }
Z7_COM7F_IMF(COpenCallback::CryptoGetTextPassword(BSTR *pw)) {
    asked = true;
    if (!hasPassword) return E_ABORT;
    return StringToBstr(password, pw);
}

/// The data stream of one item being extracted: hands each block to the channel.
Z7_CLASS_IMP_COM_1(CChannelOutStream, ISequentialOutStream)
public:
    Channel *ch = nullptr;
    uint32_t index = 0;
};

Z7_COM7F_IMF(CChannelOutStream::Write(const void *data, UInt32 size, UInt32 *processedSize)) {
    if (processedSize) *processedSize = 0;
    std::unique_lock<std::mutex> lk(ch->m);
    while (!ch->abort && ch->bytes >= Channel::limit) ch->hasRoom.wait(lk);
    if (ch->abort) return E_ABORT;
    if (size) {
        ch->q.push_back(Block{index, false, 0, std::vector<Byte>((const Byte *)data, (const Byte *)data + size), 0});
        ch->bytes += size;
        ch->hasData.notify_all();
    }
    if (processedSize) *processedSize = size;
    return S_OK;
}

/// Extraction (to the channel) and testing (results to a function).
Z7_CLASS_IMP_COM_2(CExtractCallback, IArchiveExtractCallback, ICryptoGetTextPassword)
    Z7_IFACE_COM7_IMP(IProgress)
public:
    szb_reader *r = nullptr;
    bool test = false;
    szb_test_fn report = nullptr;
    void *ctx = nullptr;
    uint32_t current = 0;
    bool passwordMissing = false;
    bool stopped = false;
};

Z7_COM7F_IMF(CExtractCallback::SetTotal(UInt64)) { return S_OK; }
Z7_COM7F_IMF(CExtractCallback::SetCompleted(const UInt64 *)) {
    if (stopped) return E_ABORT;
    if (!test) { std::lock_guard<std::mutex> lk(r->ch.m); if (r->ch.abort) return E_ABORT; }
    return S_OK;
}

Z7_COM7F_IMF(CExtractCallback::GetStream(UInt32 index, ISequentialOutStream **outStream, Int32 askExtractMode)) {
    *outStream = nullptr;
    current = index;
    if (stopped) return E_ABORT;
    if (test || askExtractMode != NArchive::NExtract::NAskMode::kExtract) return S_OK;
    CChannelOutStream *spec = new CChannelOutStream;
    CMyComPtr<ISequentialOutStream> s = spec;
    spec->ch = &r->ch;
    spec->index = index;
    *outStream = s.Detach();
    return S_OK;
}

Z7_COM7F_IMF(CExtractCallback::PrepareOperation(Int32)) { return S_OK; }

Z7_COM7F_IMF(CExtractCallback::SetOperationResult(Int32 opRes)) {
    const bool enc = current < r->items.size() && r->items[current].info.encrypted;
    const int code = mapOpRes(opRes, enc);
    if (test) {
        if (report && report(ctx, current, code, r->streamSpec->maxPos.load()) != 0) { stopped = true; return E_ABORT; }
        return S_OK;
    }
    std::lock_guard<std::mutex> lk(r->ch.m);
    if (r->ch.abort) return E_ABORT;
    r->ch.q.push_back(Block{current, true, code, {}, 0});
    r->ch.hasData.notify_all();
    return S_OK;
}

Z7_COM7F_IMF(CExtractCallback::CryptoGetTextPassword(BSTR *pw)) {
    if (!r->hasPassword) { passwordMissing = true; return E_ABORT; }
    return StringToBstr(r->password, pw);
}

static int mapHr(HRESULT hr, bool passwordMissing) {
    if (hr == S_OK) return SZB_OK;
    if (hr == E_ABORT) return passwordMissing ? SZB_E_PASSWORD_NEEDED : SZB_E_CANCELLED;
    if (hr == E_OUTOFMEMORY) return SZB_E_MEMORY;
    if (hr == E_NOTIMPL) return SZB_E_UNSUPPORTED;
    if (hr == S_FALSE) return SZB_E_DATA;
    return SZB_E_OTHER;
}

// ---------------------------------------------------------------------------------------------------------------
// Pull reading

static void stopThread(szb_reader *r) {
    if (!r->running) return;
    {
        std::lock_guard<std::mutex> lk(r->ch.m);
        r->ch.abort = true;
        r->ch.hasRoom.notify_all();
        r->ch.hasData.notify_all();
    }
    r->th.join();
    r->running = false;
    r->ch.q.clear();
    r->ch.bytes = 0;
    r->ch.abort = false;
    r->ch.done = false;
    r->ch.final = SZB_OK;
}

static void startThread(szb_reader *r, uint32_t first) {
    stopThread(r);
    r->lastFinished = -1;
    r->running = true;
    r->th = std::thread([r, first] {
        std::vector<UInt32> idx;
        for (uint32_t i = first; i < r->items.size(); i++) idx.push_back(i);
        CExtractCallback *spec = new CExtractCallback;
        CMyComPtr<IArchiveExtractCallback> cb = spec;
        spec->r = r;
        HRESULT hr;
        try { hr = r->archive->Extract(idx.data(), (UInt32)idx.size(), 0, cb); }
        catch (...) { hr = E_OUTOFMEMORY; }
        std::lock_guard<std::mutex> lk(r->ch.m);
        r->ch.done = true;
        r->ch.final = mapHr(hr, spec->passwordMissing);
        r->ch.hasData.notify_all();
    });
}

// ---------------------------------------------------------------------------------------------------------------
// C interface

extern "C" {

szb_reader *szb_open(const char *const *volumes, int count, const char *password, int *error) {
    *error = SZB_OK;
    szb_reader *r = new szb_reader;
    r->streamSpec = new CVolInStream;
    r->stream = r->streamSpec;
    for (int i = 0; i < count; i++) {
        if (!r->streamSpec->add(volumes[i])) {
            g_lastErrno = r->streamSpec->lastErrno;
            *error = SZB_E_OPEN;
            delete r;
            return nullptr;
        }
    }
    static const Byte kSig[6] = {'7', 'z', 0xBC, 0xAF, 0x27, 0x1C};
    Byte sig[6];
    if (!r->streamSpec->readExact(0, sig, 6) || memcmp(sig, kSig, 6) != 0) {
        *error = SZB_E_NOT_7Z;
        delete r;
        return nullptr;
    }
    r->hasPassword = password != nullptr;
    if (password) r->password = toU(password);

    r->handler = new NArchive::N7z::CHandler;
    r->archive = r->handler;
    COpenCallback *ocs = new COpenCallback;
    CMyComPtr<IArchiveOpenCallback> oc = ocs;
    ocs->hasPassword = r->hasPassword;
    ocs->password = r->password;
    HRESULT hr;
    try { hr = r->archive->Open(r->stream, nullptr, oc); }
    catch (...) { hr = E_OUTOFMEMORY; }
    if (hr != S_OK) {
        if (ocs->asked) *error = r->hasPassword ? SZB_E_WRONG_PASSWORD : SZB_E_PASSWORD_NEEDED;
        else if (hr == E_OUTOFMEMORY) *error = SZB_E_MEMORY;
        else if (r->streamSpec->lastErrno) { g_lastErrno = r->streamSpec->lastErrno; *error = SZB_E_OPEN; }
        else *error = count > 1 ? SZB_E_UNEXPECTED_END : SZB_E_DATA;
        delete r;
        return nullptr;
    }

    UInt32 n = 0;
    r->archive->GetNumberOfItems(&n);
    r->items.resize(n);
    bool anyEncrypted = false;
    for (UInt32 i = 0; i < n; i++) {
        Item &it = r->items[i];
        szb_item &o = it.info;
        memset(&o, 0, sizeof o);
        CPropVariant p;
        if (r->archive->GetProperty(i, kpidPath, &p) == S_OK && p.vt == VT_BSTR) it.path = toUtf8(p.bstrVal);
        p.Clear();
        if (r->archive->GetProperty(i, kpidIsDir, &p) == S_OK) o.is_dir = propBool(p);
        p.Clear();
        if (r->archive->GetProperty(i, kpidIsAnti, &p) == S_OK) o.is_anti = propBool(p);
        p.Clear();
        if (r->archive->GetProperty(i, kpidEncrypted, &p) == S_OK) o.encrypted = propBool(p);
        p.Clear();
        uint64_t v = 0;
        if (r->archive->GetProperty(i, kpidSize, &p) == S_OK && propU64(p, v)) o.size = v;
        p.Clear();
        if (r->archive->GetProperty(i, kpidPackSize, &p) == S_OK && propU64(p, v)) { o.has_pack_size = 1; o.pack_size = v; }
        p.Clear();
        if (r->archive->GetProperty(i, kpidMTime, &p) == S_OK) o.has_mtime = unixFromProp(p, o.mtime_sec, o.mtime_nsec);
        p.Clear();
        if (r->archive->GetProperty(i, kpidCTime, &p) == S_OK) o.has_ctime = unixFromProp(p, o.ctime_sec, o.ctime_nsec);
        p.Clear();
        if (r->archive->GetProperty(i, kpidATime, &p) == S_OK) o.has_atime = unixFromProp(p, o.atime_sec, o.atime_nsec);
        p.Clear();
        if (r->archive->GetProperty(i, kpidAttrib, &p) == S_OK && p.vt == VT_UI4) { o.has_attrib = 1; o.attrib = p.ulVal; }
        p.Clear();
        if (r->archive->GetProperty(i, kpidCRC, &p) == S_OK && p.vt == VT_UI4) { o.has_crc = 1; o.crc = p.ulVal; }
        p.Clear();
        if (r->archive->GetProperty(i, kpidMethod, &p) == S_OK && p.vt == VT_BSTR) it.method = toUtf8(p.bstrVal);
        if (o.encrypted) anyEncrypted = true;
    }
    for (Item &it : r->items) { it.info.path = it.path.c_str(); it.info.method = it.method.c_str(); }

    CPropVariant p;
    r->info.headers_encrypted = ocs->asked;
    r->info.any_encrypted = anyEncrypted || ocs->asked;
    if (r->archive->GetArchiveProperty(kpidSolid, &p) == S_OK) r->info.solid = propBool(p);
    p.Clear();
    uint64_t v = 0;
    if (r->archive->GetArchiveProperty(kpidNumBlocks, &p) == S_OK && propU64(p, v)) r->info.num_blocks = (uint32_t)v;
    p.Clear();
    if (r->archive->GetArchiveProperty(kpidPhySize, &p) == S_OK && propU64(p, v)) r->info.phy_size = v;
    p.Clear();
    if (r->archive->GetArchiveProperty(kpidMethod, &p) == S_OK && p.vt == VT_BSTR) r->infoMethod = toUtf8(p.bstrVal);
    r->info.method = r->infoMethod.c_str();
    r->info.num_volumes = (uint32_t)count;
    return r;
}

void szb_close(szb_reader *r) {
    if (!r) return;
    stopThread(r);
    if (r->archive) r->archive->Close();
    r->password.Wipe_and_Empty();
    delete r;
}

uint32_t szb_count(szb_reader *r) { return (uint32_t)r->items.size(); }

int szb_item_at(szb_reader *r, uint32_t index, szb_item *out) {
    if (index >= r->items.size()) return SZB_E_OTHER;
    *out = r->items[index].info;
    return SZB_OK;
}

void szb_get_info(szb_reader *r, szb_info *out) { *out = r->info; }

int szb_errno(szb_reader *r) { return r ? r->lastErrno : g_lastErrno; }

uint64_t szb_packed_position(szb_reader *r) { return r->streamSpec->maxPos.load(); }

int64_t szb_read(szb_reader *r, uint32_t index, void *buf, size_t size) {
    if (index >= r->items.size()) return -SZB_E_OTHER;
    if (r->lastFinished == (int64_t)index) return r->lastResult == SZB_OK ? 0 : -r->lastResult;
    if (!r->running || index < r->cursor) startThread(r, index);
    r->cursor = index;
    Channel &ch = r->ch;
    std::unique_lock<std::mutex> lk(ch.m);
    for (;;) {
        while (ch.q.empty() && !ch.done) ch.hasData.wait(lk);
        if (ch.q.empty()) {
            const int code = ch.final != SZB_OK ? ch.final : SZB_E_DATA;
            r->lastFinished = index; r->lastResult = code;
            return -code;
        }
        Block &b = ch.q.front();
        if (b.index < index) {
            ch.bytes -= b.data.size() - b.off;
            ch.q.pop_front();
            ch.hasRoom.notify_all();
            continue;
        }
        if (b.index > index) {   // nothing was produced for this item
            r->lastFinished = index; r->lastResult = SZB_OK;
            return 0;
        }
        if (b.end) {
            const int code = b.result;
            ch.q.pop_front();
            r->lastFinished = index; r->lastResult = code;
            return code == SZB_OK ? 0 : -code;
        }
        const size_t n = std::min(size, b.data.size() - b.off);
        memcpy(buf, b.data.data() + b.off, n);
        b.off += n;
        ch.bytes -= n;
        if (b.off == b.data.size()) ch.q.pop_front();
        ch.hasRoom.notify_all();
        return (int64_t)n;
    }
}

int szb_test(szb_reader *r, const uint32_t *indices, uint32_t count, szb_test_fn report, void *ctx) {
    stopThread(r);
    std::vector<UInt32> idx;
    if (indices) idx.assign(indices, indices + count);
    else for (uint32_t i = 0; i < r->items.size(); i++) idx.push_back(i);
    CExtractCallback *spec = new CExtractCallback;
    CMyComPtr<IArchiveExtractCallback> cb = spec;
    spec->r = r;
    spec->test = true;
    spec->report = report;
    spec->ctx = ctx;
    HRESULT hr;
    try { hr = r->archive->Extract(idx.data(), (UInt32)idx.size(), 1, cb); }
    catch (...) { hr = E_OUTOFMEMORY; }
    if (spec->stopped) return SZB_E_CANCELLED;
    return mapHr(hr, spec->passwordMissing);
}

} // extern "C"

// ---------------------------------------------------------------------------------------------------------------
// Writing

Z7_CLASS_IMP_COM_3(CUpdateCallback, IArchiveUpdateCallback, ICryptoGetTextPassword2, ICryptoGetTextPassword)
    Z7_IFACE_COM7_IMP(IProgress)
public:
    const szb_update_item *items = nullptr;
    uint32_t count = 0;
    szb_reader *base = nullptr;
    bool hasPassword = false;
    UString password;
    szb_progress_fn progress = nullptr;
    void *ctx = nullptr;
    uint64_t total = 0;
    bool cancelled = false;
    int32_t failedItem = -1;
    int failedErrno = 0;
};

Z7_COM7F_IMF(CUpdateCallback::SetTotal(UInt64 t)) { total = t; return S_OK; }

Z7_COM7F_IMF(CUpdateCallback::SetCompleted(const UInt64 *done)) {
    if (cancelled) return E_ABORT;
    if (progress && done && progress(ctx, *done, total) != 0) { cancelled = true; return E_ABORT; }
    return S_OK;
}

Z7_COM7F_IMF(CUpdateCallback::GetUpdateItemInfo(UInt32 index, Int32 *newData, Int32 *newProps, UInt32 *indexInArchive)) {
    const szb_update_item &it = items[index];
    if (newProps) *newProps = 1;
    if (it.from_index >= 0) {
        if (newData) *newData = 0;
        if (indexInArchive) *indexInArchive = (UInt32)it.from_index;
    } else {
        if (newData) *newData = 1;
        if (indexInArchive) *indexInArchive = (UInt32)(Int32)-1;
    }
    return S_OK;
}

Z7_COM7F_IMF(CUpdateCallback::GetProperty(UInt32 index, PROPID propID, PROPVARIANT *value)) {
    const szb_update_item &it = items[index];
    const bool kept = it.from_index >= 0 && base;
    CPropVariant prop;
    switch (propID) {
        case kpidIsAnti: prop = false; break;
        case kpidPath: prop = toU(it.name); break;
        case kpidIsDir:
            prop = kept ? (bool)base->items[(size_t)it.from_index].info.is_dir : (bool)it.is_dir;
            break;
        case kpidSize:
            if (!kept) prop = (UInt64)(it.data ? it.data_size : it.size);
            break;
        case kpidAttrib:
            if (it.has_attrib) prop = (UInt32)it.attrib;
            else if (kept) return base->archive->GetProperty((UInt32)it.from_index, propID, value);
            break;
        case kpidMTime:
            if (it.has_mtime) propFromUnix(prop, it.mtime_sec, it.mtime_nsec);
            else if (kept) return base->archive->GetProperty((UInt32)it.from_index, propID, value);
            break;
        case kpidCTime:
            if (it.has_ctime) propFromUnix(prop, it.ctime_sec, it.ctime_nsec);
            else if (kept) return base->archive->GetProperty((UInt32)it.from_index, propID, value);
            break;
        case kpidATime:
            if (it.has_atime) propFromUnix(prop, it.atime_sec, it.atime_nsec);
            else if (kept) return base->archive->GetProperty((UInt32)it.from_index, propID, value);
            break;
        default: break;
    }
    prop.Detach(value);
    return S_OK;
}

Z7_COM7F_IMF(CUpdateCallback::GetStream(UInt32 index, ISequentialInStream **inStream)) {
    *inStream = nullptr;
    if (cancelled) return E_ABORT;
    const szb_update_item &it = items[index];
    if (it.is_dir || it.from_index >= 0) return S_OK;
    if (it.data || !it.source_path) {
        CMemInStream *spec = new CMemInStream;
        CMyComPtr<ISequentialInStream> s = spec;
        if (it.data) spec->bytes.assign((const Byte *)it.data, (const Byte *)it.data + it.data_size);
        *inStream = s.Detach();
        return S_OK;
    }
    const int fd = open(it.source_path, O_RDONLY | O_CLOEXEC);
    if (fd < 0) { failedItem = (int32_t)index; failedErrno = errno; return E_FAIL; }
    CFdInStream *spec = new CFdInStream;
    CMyComPtr<ISequentialInStream> s = spec;
    spec->fd = fd;
    *inStream = s.Detach();
    return S_OK;
}

Z7_COM7F_IMF(CUpdateCallback::SetOperationResult(Int32)) { return S_OK; }

Z7_COM7F_IMF(CUpdateCallback::CryptoGetTextPassword2(Int32 *passwordIsDefined, BSTR *pw)) {
    *passwordIsDefined = hasPassword ? 1 : 0;
    return hasPassword ? StringToBstr(password, pw) : StringToBstr(L"", pw);
}

Z7_COM7F_IMF(CUpdateCallback::CryptoGetTextPassword(BSTR *pw)) {
    if (base && base->hasPassword) return StringToBstr(base->password, pw);
    if (hasPassword) return StringToBstr(password, pw);
    return E_ABORT;
}

extern "C" int szb_write(szb_reader *base, const char *out_path, const szb_update_item *items, uint32_t count,
                         const szb_write_options *options, const char *password,
                         szb_progress_fn progress, void *ctx, uint32_t *volumes_written, int32_t *failed_item,
                         int *error_errno) {
    if (volumes_written) *volumes_written = 0;
    if (failed_item) *failed_item = -1;
    if (error_errno) *error_errno = 0;
    if (base) stopThread(base);

    NArchive::N7z::CHandler *spec;
    CMyComPtr<IInArchive> keep;
    if (base) spec = base->handler;
    else { spec = new NArchive::N7z::CHandler; keep = spec; }
    IOutArchive *out = spec;
    ISetProperties *setProps = spec;

    // Method, level, solid, threads, encrypted names, dictionary.
    std::vector<UString> names;
    std::vector<CPropVariant> values;
    auto add = [&](const wchar_t *n, const CPropVariant &v) { names.push_back(UString(n)); values.push_back(v); };
    add(L"x", CPropVariant((UInt32)options->level));
    add(L"0", CPropVariant(toU(options->method ? options->method : "LZMA2")));
    add(L"s", CPropVariant(options->solid ? L"on" : L"off"));
    if (options->threads > 0) add(L"mt", CPropVariant((UInt32)options->threads));
    add(L"tc", CPropVariant(options->store_ctime ? L"on" : L"off"));
    add(L"ta", CPropVariant(options->store_atime ? L"on" : L"off"));
    if (password && *password) add(L"he", CPropVariant(options->encrypt_headers ? L"on" : L"off"));
    if (options->dictionary_size) {
        char d[32];
        snprintf(d, sizeof d, "%llub", (unsigned long long)options->dictionary_size);
        add(L"0d", CPropVariant(toU(d)));
    }
    std::vector<const wchar_t *> namePtrs;
    for (const UString &n : names) namePtrs.push_back(n.Ptr());
    std::vector<PROPVARIANT> raw(values.begin(), values.end());
    HRESULT hr = setProps->SetProperties(namePtrs.data(), raw.data(), (UInt32)raw.size());
    if (hr != S_OK) return SZB_E_UNSUPPORTED;

    CVolOutStream *os = new CVolOutStream;
    CMyComPtr<IOutStream> osp = os;
    os->base = out_path;
    os->volSize = options->volume_size;

    CUpdateCallback *ucs = new CUpdateCallback;
    CMyComPtr<IArchiveUpdateCallback> uc = ucs;
    ucs->items = items;
    ucs->count = count;
    ucs->base = base;
    ucs->hasPassword = password && *password;
    if (ucs->hasPassword) ucs->password = toU(password);
    ucs->progress = progress;
    ucs->ctx = ctx;

    try { hr = out->UpdateItems(osp, count, uc); }
    catch (...) { hr = E_OUTOFMEMORY; }
    ucs->password.Wipe_and_Empty();

    int code = SZB_OK;
    if (hr != S_OK) {
        if (ucs->failedItem >= 0) {
            code = SZB_E_SOURCE;
            if (failed_item) *failed_item = ucs->failedItem;
            if (error_errno) *error_errno = ucs->failedErrno;
        } else if (os->lastErrno) {
            code = SZB_E_WRITE;
            if (error_errno) *error_errno = os->lastErrno;
        } else if (ucs->cancelled || hr == E_ABORT) code = SZB_E_CANCELLED;
        else if (hr == S_FALSE && base && base->info.any_encrypted) code = SZB_E_WRONG_PASSWORD;
        else code = mapHr(hr, false);
        os->removeAll();
        return code;
    }
    const size_t parts = os->fds.size() ? os->fds.size() : 1;
    if (os->fds.empty() && os->ensure(0)) {}   // an empty archive still gets its file
    os->closeAll();
    if (volumes_written) *volumes_written = (uint32_t)parts;
    return SZB_OK;
}
