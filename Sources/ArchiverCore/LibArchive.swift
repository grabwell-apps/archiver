import Foundation
import CLibArchive
import CSevenZip

// Thin Swift layer over libarchive's reading API. Everything above this file speaks Swift types only.

/// File-type bits of an entry's mode (libarchive's AE_IF* macros carry casts Swift can't import).
enum EntryMode {
    static let typeMask: UInt32 = 0o170000
    static let file: UInt32 = 0o100000
    static let directory: UInt32 = 0o040000
    static let symlink: UInt32 = 0o120000
}

/// One item listed in an archive.
public struct ArchiveItem: Equatable, Sendable {
    public enum Kind: String, Sendable { case file, directory, symlink, hardlink, other }
    /// Path inside the archive as stored (UTF-8 when the archive says so, otherwise as decoded by the engine).
    public var path: String
    public var kind: Kind
    /// Unpacked size, when the archive records it.
    public var size: Int64?
    public var modified: Date?
    public var permissions: UInt32?
    public var linkTarget: String?
    public var isEncrypted: Bool
    /// The stored bytes of a name that isn't UTF-8 (old ZIPs): `path` is then decoded with the chosen code page.
    public var rawNameBytes: Data? = nil
    /// Creation and last-opened times and the owner, when the archive records them (G-A3.7, G-A3.17).
    public var created: Date? = nil
    public var accessed: Date? = nil
    public var owner: String? = nil
    public var group: String? = nil
    /// Bytes of Mac metadata (Finder info, tags, extended attributes) stored with the entry: libarchive folds a
    /// ZIP's `__MACOSX/._name` and a tar's `._name` into the file they belong to.
    public var macMetadataSize = 0
}

/// Facts about the archive itself (G-A3.16).
public struct ArchiveInfo: Equatable, Sendable {
    /// libarchive's format name, e.g. "ZIP 2.0 (deflation)", "7-Zip", "GNU tar format", "RAR5".
    public var formatName: String
    /// Compression wrapped around the format, outermost first, e.g. ["gzip"]. Empty for none.
    public var filters: [String]
    /// A single compressed file (e.g. notes.txt.gz) rather than a container.
    public var isSingleFile: Bool
    public var hasEncryptedEntries: Bool
}

/// A read handle on an archive. libarchive reads everything it knows; 7z archives it can't read (password-protected,
/// or split into .7z.001 parts) are read through the LZMA SDK instead, behind the same interface: entries come back
/// as libarchive entries either way.
final class LAReader {
    private let la: OpaquePointer?
    let sz: SZReader?
    /// RAR through the unRAR library, when it is there and allowed (D2).
    let ur: URReader?
    /// Apple Archive and Apple Encrypted Archive through macOS (G-A2.7), or a disk image's files (G-A2.6).
    let aa: EntryStream?
    private var urEntry: OpaquePointer?
    private var urOffset: Int64 = 0
    let url: URL
    /// A split set read as one file (numbered parts or a spanned ZIP); kept alive while libarchive reads it.
    private var virtual: VirtualFile?
    /// The set `url` belongs to, when it is one (G-A3.13).
    private(set) var volumes: VolumeSet?
    /// The part being read, 0-based (G-A6.9).
    var currentPart: Int { virtual?.currentPart ?? 0 }
    private(set) var headerCount = 0
    private var rawFormat = false
    // SDK mode: the current entry and its data.
    private var szEntry: OpaquePointer?
    private var szIndex: UInt32 = 0
    private var szNext: UInt32 = 0
    private var szOffset: Int64 = 0
    private var szBuffer: UnsafeMutableRawPointer?
    private var szError: ArchiveError?
    private var szLink: Data?

    /// A ZIP read entry by entry from its start because its index at the end is missing, or on request
    /// (Repair).
    var indexMissing: Bool {
        guard sz == nil, ur == nil, aa == nil, virtual == nil, volumes == nil, (format & ARCHIVE_FORMAT_BASE_MASK) == ARCHIVE_FORMAT_ZIP else { return false }
        guard let (t, _, _) = ZipEnd.tail(url) else { return false }
        return ZipEnd.find(t) == nil
    }

    /// Read from the start without an index: there is nothing that marks the last entry, so the data simply runs
    /// out after it. That ends the listing instead of failing it; what stopped it is kept here.
    private let zipFromStart: Bool
    private lazy var readsFromStart: Bool = zipFromStart || indexMissing
    private(set) var endedWithoutIndex: String?

    init(url: URL, passwords: [String] = [], zipFromStart: Bool = false) throws {
        LibArchiveLocale.ensure()
        self.url = url
        self.zipFromStart = zipFromStart
        if let kind = AAReader.kind(of: url) {
            aa = try AAReader(url: url, kind: kind, passwords: passwords)
            sz = nil
            ur = nil
            la = nil
            return
        }
        if DiskImages.isDiskImage(url) {
            aa = try DIReader(url: url, passwords: passwords)
            sz = nil
            ur = nil
            la = nil
            return
        }
        aa = nil
        if SevenZip.needsSDK(url) {
            sz = try SZReader(url: url, passwords: passwords)
            ur = nil
            la = nil
            return
        }
        sz = nil
        if UnRAR.isAvailable, let (first, set) = try Self.rarStart(url) {
            volumes = set
            ur = try URReader(url: first, passwords: passwords, partCount: set?.parts.count ?? 1)
            la = nil
            return
        }
        ur = nil
        guard let a = archive_read_new() else { throw ArchiveError.other(L("Out of memory.")) }
        la = a
        archive_read_support_filter_all(a)
        if zipFromStart {
            archive_read_support_format_zip_streamable(a)
            for p in passwords { archive_read_add_passphrase(a, p) }
            if archive_read_open_filename(a, url.path, 1 << 16) != ARCHIVE_OK { throw errorFor(code: ARCHIVE_FATAL, firstHeader: true) }
            return
        }
        archive_read_support_format_all(a)
        // Single compressed files (.gz, .xz…) are read as "raw": one entry holding the data.
        archive_read_support_format_raw(a)
        for p in passwords { archive_read_add_passphrase(a, p) }
        let r: Int32
        if let set = try VolumeSet.find(url), set.parts.count > 1 || set.kind == .zipSpanned {
            volumes = set
            switch set.kind {
            case .numbered:
                let v = try VirtualFile.concatenated(set)
                virtual = v
                r = v.attach(a)
            case .zipSpanned:
                let v = try VirtualFile.spannedZip(set)
                virtual = v
                r = v.attach(a)
            case .rar:
                // libarchive's RAR readers follow the parts themselves.
                var paths = set.parts.map { strdup($0.path) } + [nil]
                defer { for p in paths { free(p) } }
                r = paths.withUnsafeMutableBufferPointer { buf in
                    buf.baseAddress!.withMemoryRebound(to: UnsafePointer<CChar>?.self, capacity: buf.count) {
                        archive_read_open_filenames(a, $0, 1 << 16)
                    }
                }
            }
        } else {
            r = archive_read_open_filename(a, url.path, 1 << 16)
        }
        if r != ARCHIVE_OK {
            throw errorFor(code: r, firstHeader: true)   // deinit frees the handle
        }
    }

    /// A RAR archive (or any part of a RAR set) to read through unRAR: its first part, and the set.
    static func rarStart(_ url: URL) throws -> (URL, VolumeSet?)? {
        guard PasswordVault.isRAR(url) || UnRAR.isRAR(url) else { return nil }
        let set = try VolumeSet.find(url)
        let first = set?.first ?? url
        guard UnRAR.isRAR(first) else { return nil }
        return (first, set)
    }

    /// The archive's own comment, where the format has one and it was read here (RAR, G-A3.18).
    var archiveComment: String? { ur?.comment }

    deinit {
        if let urEntry { archive_entry_free(urEntry) }
        if let la { archive_read_free(la) }
        if let szEntry { archive_entry_free(szEntry) }
        szBuffer?.deallocate()
    }

    var name: String { url.lastPathComponent }

    var errorString: String {
        if sz != nil { return szError?.message ?? L("unknown error") }
        if let ur { return ur.lastError?.message ?? L("unknown error") }
        if let aa { return aa.lastError?.message ?? L("unknown error") }
        return la.flatMap { archive_error_string($0) }.map { String(cString: $0) } ?? L("unknown error")
    }

    /// Moves to the next entry. Returns nil at the end. Warnings are passed to `warn` and reading goes on.
    func next(warn: (String) -> Void = { _ in }) throws -> OpaquePointer? {
        if let sz { return try nextSZ(sz) }
        if let ur {
            guard try ur.next() != nil else { return nil }
            if urEntry == nil { urEntry = archive_entry_new() }
            guard let e = urEntry else { throw ArchiveError.other(L("Out of memory.")) }
            ur.fill(e)
            urOffset = 0
            headerCount += 1
            return e
        }
        if let aa {
            guard try aa.next() else { return nil }
            if urEntry == nil { urEntry = archive_entry_new() }
            guard let e = urEntry else { throw ArchiveError.other(L("Out of memory.")) }
            aa.fill(e)
            urOffset = 0
            headerCount += 1
            return e
        }
        guard let a = la else { return nil }
        var entry: OpaquePointer?
        while true {
            let r = archive_read_next_header(a, &entry)
            switch r {
            case ARCHIVE_OK: break
            case ARCHIVE_EOF: return nil
            case ARCHIVE_WARN: warn(errorString)
            case ARCHIVE_RETRY: continue
            default:
                if headerCount > 0, readsFromStart { endedWithoutIndex = errorString; return nil }
                throw errorFor(code: r, firstHeader: headerCount == 0)
            }
            headerCount += 1
            if headerCount == 1 { try checkFirstHeader() }
            return entry
        }
    }

    private func nextSZ(_ sz: SZReader) throws -> OpaquePointer? {
        // Anti-items only mark deletions in update archives; they are never listed (G-A2.55).
        while szNext < sz.count, sz.item(szNext).is_anti != 0 { szNext += 1 }
        guard szNext < sz.count else { return nil }
        szIndex = szNext
        szNext += 1
        szOffset = 0
        szError = nil
        if szEntry == nil { szEntry = archive_entry_new() }
        guard let e = szEntry else { throw ArchiveError.other(L("Out of memory.")) }
        archive_entry_clear(e)
        let it = sz.item(szIndex)
        szLink = nil
        if SZReader.isSymlink(it) {
            // A link's target is its data. In an archive whose data is encrypted it can only be read with the
            // password; without one the link is listed with no target.
            var target = Data()
            var b = [UInt8](repeating: 0, count: 4096)
            while target.count < 65536 {
                let n = szb_read(sz.r, szIndex, &b, b.count)
                if n < 0 {
                    if it.encrypted != 0 && (n == -Int64(SZB_E_PASSWORD_NEEDED) || n == -Int64(SZB_E_WRONG_PASSWORD)) { target = Data(); break }
                    throw sz.error(Int32(-n))
                }
                if n == 0 { break }
                target.append(contentsOf: b[0..<Int(n)])
            }
            szLink = target
        }
        SZReader.fill(e, from: it, linkTarget: szLink)
        headerCount += 1
        return e
    }

    /// "raw" with no compression filter means the file isn't an archive at all (libarchive accepts anything as raw).
    private func checkFirstHeader() throws {
        guard let a = la else { return }
        if archive_format(a) == ARCHIVE_FORMAT_RAW {
            rawFormat = true
            if archive_filter_count(a) <= 1 || archive_filter_code(a, 0) == ARCHIVE_FILTER_NONE {
                throw ArchiveError.notAnArchive(name: name)
            }
        }
    }

    var isSingleFile: Bool { rawFormat }

    /// libarchive's format code (ARCHIVE_FORMAT_7ZIP for archives read through the SDK).
    var format: Int32 {
        if let ur { return ur.maxVersion >= 50 || ur.maxVersion == 0 ? ARCHIVE_FORMAT_RAR_V5 : ARCHIVE_FORMAT_RAR }
        if aa != nil { return ARCHIVE_FORMAT_EMPTY }   // no libarchive code for Apple Archive
        return la.map { archive_format($0) } ?? ARCHIVE_FORMAT_7ZIP
    }

    /// Compression filters wrapped around the format, outermost first (without the final "none").
    var filterCodes: [Int32] {
        guard let a = la else { return [] }
        let n = archive_filter_count(a)
        return n > 1 ? (0..<(n - 1)).map { archive_filter_code(a, $0) } : []
    }

    var hasEncryptedEntries: Bool {
        if let sz { return sz.info.any_encrypted != 0 }
        if let ur { return ur.anyEncrypted }
        if let aa { return aa.isEncrypted }
        return la.map { archive_read_has_encrypted_entries($0) > 0 } ?? false
    }

    var info: ArchiveInfo {
        if let sz {
            return ArchiveInfo(formatName: "7-Zip", filters: [], isSingleFile: false, hasEncryptedEntries: sz.info.any_encrypted != 0)
        }
        if let ur {
            return ArchiveInfo(formatName: format == ARCHIVE_FORMAT_RAR_V5 ? "RAR5" : "RAR", filters: [], isSingleFile: false,
                               hasEncryptedEntries: ur.anyEncrypted)
        }
        if let aa {
            return ArchiveInfo(formatName: aa.formatName, filters: [], isSingleFile: false, hasEncryptedEntries: aa.isEncrypted)
        }
        guard let a = la else { return ArchiveInfo(formatName: "?", filters: [], isSingleFile: false, hasEncryptedEntries: false) }
        var filters: [String] = []
        let n = archive_filter_count(a)
        if n > 1 {
            for i in 0..<(n - 1) {
                if let c = archive_filter_name(a, i) { filters.append(String(cString: c)) }
            }
        }
        let fname = archive_format_name(a).map { String(cString: $0) } ?? "?"
        return ArchiveInfo(formatName: rawFormat ? (filters.first ?? fname) : fname, filters: filters,
                           isSingleFile: rawFormat, hasEncryptedEntries: archive_read_has_encrypted_entries(a) > 0)
    }

    /// Compressed bytes read so far (for progress against the file's size).
    /// "name — part 2 of 5" while a split set is read (G-A6.9).
    func withPart(_ name: String) -> String {
        if let v = virtual, v.partCount > 1 { return L("%@ — part %d of %d", name, v.currentPart + 1, v.partCount) }
        if let sz, sz.info.num_volumes > 1 { return L("%@ — %d parts", name, Int(sz.info.num_volumes)) }
        if let ur, ur.partCount > 1 { return L("%@ — part %d of %d", name, min(ur.currentPart + 1, ur.partCount), ur.partCount) }
        return name
    }

    var compressedPosition: Int64 {
        if let sz { return Int64(szb_packed_position(sz.r)) }
        if let ur { return ur.packedDone }
        if let aa { return aa.dataDone }
        return la.map { archive_filter_bytes($0, -1) } ?? 0
    }

    // MARK: Entry data

    /// The memory the current entry needs to unpack, when that's over the limit (RAR through unRAR only).
    var memoryOverLimit: Int64? { ur?.memoryOverLimit }
    func allowMemory(_ bytes: Int64) { ur?.allowMemory(bytes) }

    /// Skips the current entry's data.
    func skipData() {
        if let ur { ur.skip(); return }
        if let aa { aa.skip(); return }
        if let la { archive_read_data_skip(la) }
    }

    /// Reads the current entry's data: bytes read, 0 at its end, < 0 on failure (then `errorFor` tells why).
    func readData(_ buf: UnsafeMutableRawPointer, _ size: Int) -> Int {
        if let ur {
            let n = ur.read(buf, size)
            if n > 0 { urOffset += Int64(n) }
            return n
        }
        if let aa {
            let n = aa.read(buf, size)
            if n > 0 { urOffset += Int64(n) }
            return n
        }
        if let sz {
            if let link = szLink {   // a symlink's data is its target, already read
                let rest = link.count - Int(szOffset)
                guard rest > 0 else { return 0 }
                let n = min(rest, size)
                link.withUnsafeBytes { buf.copyMemory(from: $0.baseAddress! + Int(szOffset), byteCount: n) }
                szOffset += Int64(n)
                return n
            }
            let n = szb_read(sz.r, szIndex, buf, size)
            if n < 0 { szError = sz.error(Int32(-n)); return Int(ARCHIVE_FATAL) }
            szOffset += n
            return Int(n)
        }
        guard let la else { return 0 }
        return archive_read_data(la, buf, size)
    }

    /// Reads the next block of the current entry, like archive_read_data_block.
    func readBlock(_ buffer: inout UnsafeRawPointer?, _ size: inout Int, _ offset: inout Int64) -> Int32 {
        if sz != nil || ur != nil || aa != nil {
            let cap = 1 << 20
            if szBuffer == nil { szBuffer = UnsafeMutableRawPointer.allocate(byteCount: cap, alignment: 16) }
            let at = sz == nil ? urOffset : szOffset
            let n = readData(szBuffer!, cap)
            if n < 0 { return ARCHIVE_FATAL }
            if n == 0 { return ARCHIVE_EOF }
            buffer = UnsafeRawPointer(szBuffer!)
            size = n
            offset = at
            return ARCHIVE_OK
        }
        guard let la else { return ARCHIVE_EOF }
        return archive_read_data_block(la, &buffer, &size, &offset)
    }

    /// Turns a failure into the message family the user sees.
    func errorFor(code: Int32, firstHeader: Bool) -> ArchiveError {
        if sz != nil { return szError ?? .damaged(name: name, detail: L("unknown error")) }
        if let ur { return ur.lastError ?? .damaged(name: name, detail: L("unknown error")) }
        if let aa { return aa.lastError ?? .damaged(name: name, detail: L("unknown error")) }
        let text = errorString
        let lower = text.lowercased()
        let errno = la.map { archive_errno($0) } ?? 0
        if lower.contains("passphrase") || lower.contains("password") {
            return lower.contains("incorrect") || lower.contains("wrong") ? .wrongPassword(name: name) : .passwordRequired(name: name)
        }
        if lower.contains("encrypt") {
            return .unsupported(name: name, detail: L("its encryption isn't supported."))
        }
        if errno == ENOMEM { return .other(L("Not enough memory to read “%@”.", name)) }
        if errno == EACCES || errno == EPERM { return ArchiveError.fromErrno(errno, path: url.path, writing: false) }
        if errno == ENOENT { return .cannotRead(path: url.path, reason: L("it no longer exists.")) }
        if firstHeader && (lower.contains("unrecognized archive format") || lower.contains("no formats")) {
            return .notAnArchive(name: name)
        }
        if lower.contains("unsupported") || lower.contains("not supported") {
            return .unsupported(name: name, detail: text)
        }
        return firstHeader && headerCount == 0 && lower.contains("truncated") == false && lower.contains("damaged") == false
            ? .notAnArchive(name: name) : .damaged(name: name, detail: DamageText.plain(text))
    }
}

/// Reading an entry's fields.
extension ArchiveItem {
    /// `encoding` decodes names stored without UTF-8 (nil: the best guess for that one name).
    init(entry e: OpaquePointer, rawName: String?, encoding: NameEncoding.Candidate? = nil) {
        let mode = UInt32(archive_entry_mode(e))
        var raw: Data?
        func text(_ utf8: UnsafePointer<CChar>?, _ mbs: UnsafePointer<CChar>?) -> String? {
            // The stored bytes first: when they aren't UTF-8 (an old ZIP), libarchive's UTF-8 form is a lossy guess,
            // so the bytes are kept for choosing a code page.
            guard let mbs else { return utf8.map { String(cString: $0) } }
            let bytes = Data(bytes: mbs, count: strlen(mbs))
            if let s = String(data: bytes, encoding: .utf8) { return s }
            if bytes.isEmpty, let utf8 { return String(cString: utf8) }
            raw = raw ?? bytes
            let c = encoding ?? NameEncoding.guess([bytes]).best
            return NameEncoding.decode(bytes, with: c) ?? String(decoding: bytes, as: UTF8.self)
        }
        let path = rawName ?? text(archive_entry_pathname_utf8(e), archive_entry_pathname(e)) ?? ""
        let nameBytes = raw
        var kind: Kind
        switch mode & EntryMode.typeMask {
        case EntryMode.file: kind = .file
        case EntryMode.directory: kind = .directory
        case EntryMode.symlink: kind = .symlink
        default: kind = .other
        }
        var target: String?
        if let h = text(archive_entry_hardlink_utf8(e), archive_entry_hardlink(e)) { kind = .hardlink; target = h }
        else if kind == .symlink { target = text(archive_entry_symlink_utf8(e), archive_entry_symlink(e)) }
        self.init(path: path, kind: kind,
                  size: archive_entry_size_is_set(e) != 0 ? archive_entry_size(e) : nil,
                  modified: archive_entry_mtime_is_set(e) != 0
                      ? Date(timeIntervalSince1970: TimeInterval(archive_entry_mtime(e)) + TimeInterval(archive_entry_mtime_nsec(e)) / 1e9) : nil,
                  permissions: mode & 0o7777, linkTarget: target,
                  isEncrypted: archive_entry_is_encrypted(e) != 0, rawNameBytes: nameBytes)
        if archive_entry_birthtime_is_set(e) != 0 {
            created = Date(timeIntervalSince1970: TimeInterval(archive_entry_birthtime(e)) + TimeInterval(archive_entry_birthtime_nsec(e)) / 1e9)
        }
        if archive_entry_atime_is_set(e) != 0 {
            accessed = Date(timeIntervalSince1970: TimeInterval(archive_entry_atime(e)) + TimeInterval(archive_entry_atime_nsec(e)) / 1e9)
        }
        owner = archive_entry_uname_utf8(e).map { String(cString: $0) }.flatMap { $0.isEmpty ? nil : $0 }
        group = archive_entry_gname_utf8(e).map { String(cString: $0) }.flatMap { $0.isEmpty ? nil : $0 }
        var md = 0
        if archive_entry_mac_metadata(e, &md) != nil { macMetadataSize = md }
    }
}

/// libarchive's last error text for a handle, or a neutral one.
func laError(_ a: OpaquePointer, fallback: Int32 = EIO) -> String {
    if let c = archive_error_string(a) { return String(cString: c) }
    return String(cString: strerror(fallback))
}

/// libarchive converts entry names through the process's character locale. An app starts in the C locale, where a
/// ZIP name flagged as UTF-8 can't be converted and reads as empty; a UTF-8 character locale keeps every name.
/// Names stored in other encodings still reach `ArchiveItem` as raw bytes and are decoded there.
enum LibArchiveLocale {
    private static let once: Void = { _ = setlocale(LC_CTYPE, "UTF-8") }()
    static func ensure() { _ = once }
}
