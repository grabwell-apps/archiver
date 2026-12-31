import AppleArchive
import CLibArchive
import Foundation
import System

/// Entries read by something other than libarchive, the SDK or unRAR, handed to LAReader as libarchive entries.
protocol EntryStream: AnyObject {
    var formatName: String { get }
    var isEncrypted: Bool { get }
    /// Every entry's data is checked as it is read.
    var isAuthenticated: Bool { get }
    var lastError: ArchiveError? { get }
    /// Bytes of entry data passed so far (for progress).
    var dataDone: Int64 { get }
    /// The next entry, false at the end.
    func next() throws -> Bool
    func fill(_ e: OpaquePointer)
    /// Bytes read, 0 at the entry's end, ARCHIVE_FATAL with `lastError` set.
    func read(_ buf: UnsafeMutableRawPointer, _ size: Int) -> Int
    func skip()
}

/// Apple Archive (.aar, .yaa) and Apple Encrypted Archive (.aea) read entry by entry through macOS's own AppleArchive
/// library, behind LAReader's interface (G-A2.7). Passwords for .aea stay in memory.
final class AAReader: EntryStream {
    enum Kind { case plain, encrypted }

    let url: URL
    let kind: Kind
    private let file: ArchiveByteStream
    private let decrypted: ArchiveByteStream?
    private let decompressed: ArchiveByteStream
    private let stream: ArchiveStream
    private var header: ArchiveHeader?
    private var remaining: Int64 = 0
    private(set) var lastError: ArchiveError?
    private(set) var dataDone: Int64 = 0
    private var path = ""

    private static let datKey = ArchiveHeader.FieldKey("DAT")

    /// An Apple Archive by its first bytes: plain ("AA01", "YAA1"), compressed ("pbz…", only with an Apple Archive
    /// extension: .pkg payloads use it for cpio too) or encrypted ("AEA1").
    static func kind(of url: URL) -> Kind? {
        guard let h = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? h.close() }
        guard let d = try? h.read(upToCount: 4), d.count == 4, let magic = String(data: d, encoding: .ascii) else { return nil }
        let ext = url.pathExtension.lowercased()
        switch magic {
        case "AEA1": return .encrypted
        case "AA01", "YAA1": return .plain
        default: return magic.hasPrefix("pbz") && ["aar", "yaa"].contains(ext) ? .plain : nil
        }
    }

    init(url: URL, kind: Kind, passwords: [String]) throws {
        self.url = url
        self.kind = kind
        let name = url.lastPathComponent
        func open() throws -> ArchiveByteStream {
            guard let f = ArchiveByteStream.fileStream(path: FilePath(url.path), mode: .readOnly, options: [],
                                                       permissions: FilePermissions(rawValue: 0o644)) else {
                throw ArchiveError.fromErrno(errno, path: url.path, writing: false)
            }
            return f
        }
        var source: ArchiveByteStream
        switch kind {
        case .plain:
            file = try open()
            decrypted = nil
            source = file
        case .encrypted:
            guard !passwords.isEmpty else { throw ArchiveError.passwordRequired(name: name) }
            var found: (ArchiveByteStream, ArchiveByteStream)?
            for pw in passwords {
                let f = try open()
                guard let ctx = ArchiveEncryptionContext(from: f) else {
                    try? f.close()
                    throw ArchiveError.damaged(name: name, detail: L("It isn't a readable Apple Encrypted Archive."))
                }
                if (try? ctx.setPassword(pw)) != nil, let dec = ArchiveByteStream.decryptionStream(readingFrom: f, encryptionContext: ctx) {
                    found = (f, dec)
                    break
                }
                try? f.close()
            }
            guard let (f, dec) = found else { throw ArchiveError.wrongPassword(name: name) }
            file = f
            decrypted = dec
            source = dec
        }
        guard let dc = ArchiveByteStream.decompressionStream(readingFrom: source), let s = ArchiveStream.decodeStream(readingFrom: dc) else {
            try? decrypted?.close()
            try? file.close()
            throw ArchiveError.notAnArchive(name: name)
        }
        decompressed = dc
        stream = s
    }

    deinit {
        try? stream.close()
        try? decompressed.close()
        try? decrypted?.close()
        try? file.close()
    }

    var formatName: String { kind == .encrypted ? "Apple Encrypted Archive" : "Apple Archive" }
    /// .aea checks every block it decrypts, so damage and tampering are caught; plain .aar has no checksums.
    var isAuthenticated: Bool { kind == .encrypted }
    var isEncrypted: Bool { kind == .encrypted }

    private func string(_ k: String) -> String? {
        if case .string(_, let v)? = header?.field(forKey: ArchiveHeader.FieldKey(k)) { return v }
        return nil
    }
    private func uint(_ k: String) -> UInt64? {
        if case .uint(_, let v)? = header?.field(forKey: ArchiveHeader.FieldKey(k)) { return v }
        return nil
    }
    private func time(_ k: String) -> timespec? {
        if case .timespec(_, let v)? = header?.field(forKey: ArchiveHeader.FieldKey(k)) { return v }
        return nil
    }

    private func damaged() -> ArchiveError {
        .damaged(name: url.lastPathComponent, detail: L("it ends too early or is damaged."))
    }

    /// The next entry, false at the end. The archive's own root folder (an empty path) is left out.
    func next() throws -> Bool {
        dataDone += remaining
        remaining = 0
        while true {
            do {
                guard let h = try stream.readHeader() else { header = nil; return false }
                header = h
            } catch {
                lastError = damaged()
                throw lastError!
            }
            path = string("PAT") ?? ""
            if path.isEmpty || path == "." { continue }
            if case .blob(_, let size, _)? = header?.field(forKey: Self.datKey) { remaining = Int64(size) }
            return true
        }
    }

    func skip() { /* the decoder skips data that wasn't read */ }

    /// Bytes read, 0 at the end, ARCHIVE_FATAL with `lastError` set.
    func read(_ buf: UnsafeMutableRawPointer, _ size: Int) -> Int {
        guard remaining > 0 else { return 0 }
        let n = Int(min(Int64(size), remaining))
        do {
            try stream.readBlob(key: Self.datKey, into: UnsafeMutableRawBufferPointer(start: buf, count: n))
        } catch {
            lastError = kind == .encrypted
                ? .damaged(name: url.lastPathComponent, detail: L("its data is damaged or was changed (it doesn't match its signature)."))
                : damaged()
            return Int(ARCHIVE_FATAL)
        }
        remaining -= Int64(n)
        dataDone += Int64(n)
        return n
    }

    /// The entry as a libarchive entry.
    func fill(_ e: OpaquePointer) {
        archive_entry_clear(e)
        let type = uint("TYP").map { UInt8(truncatingIfNeeded: $0) } ?? UInt8(ascii: "F")
        let mode = uint("MOD").map { mode_t($0 & 0o7777) }
        var p = path
        switch type {
        case UInt8(ascii: "D"):
            if !p.hasSuffix("/") { p += "/" }
            archive_entry_set_filetype(e, UInt32(EntryMode.directory))
            archive_entry_set_perm(e, mode ?? 0o755)
            archive_entry_set_size(e, 0)
        case UInt8(ascii: "L"):
            archive_entry_set_filetype(e, UInt32(EntryMode.symlink))
            archive_entry_set_perm(e, mode ?? 0o755)
            archive_entry_set_symlink_utf8(e, string("LNK") ?? "")
            archive_entry_set_size(e, 0)
        case UInt8(ascii: "H"):
            archive_entry_set_filetype(e, UInt32(EntryMode.file))
            archive_entry_set_perm(e, mode ?? 0o644)
            archive_entry_set_hardlink_utf8(e, string("LNK") ?? "")
            archive_entry_set_size(e, 0)
        default:
            archive_entry_set_filetype(e, UInt32(EntryMode.file))
            archive_entry_set_perm(e, mode ?? 0o644)
            archive_entry_set_size(e, la_int64_t(remaining))
        }
        archive_entry_set_pathname_utf8(e, p)
        if let t = time("MTM") { archive_entry_set_mtime(e, t.tv_sec, t.tv_nsec) }
        if let t = time("BTM") { archive_entry_set_birthtime(e, t.tv_sec, t.tv_nsec) }
        if let u = uint("UID") { archive_entry_set_uid(e, la_int64_t(u)) }
        if let g = uint("GID") { archive_entry_set_gid(e, la_int64_t(g)) }
        archive_entry_set_is_data_encrypted(e, kind == .encrypted ? 1 : 0)
    }
}
