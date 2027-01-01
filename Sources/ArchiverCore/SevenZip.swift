import Foundation
import CLibArchive
import CSevenZip

// 7z through the LZMA SDK (Sources/CSevenZip): password-protected archives (with encrypted names), archives split
// into .7z.001 parts, and changes made in place without recompressing what stays. libarchive keeps reading plain
// 7z archives and writes 7z with the methods the SDK doesn't have (BZip2, Deflate, Zstandard).

public enum SevenZip {
    static let signature: [UInt8] = [0x37, 0x7A, 0xBC, 0xAF, 0x27, 0x1C]

    /// Methods the SDK writes.
    public static let sdkMethods: Set<CreateMethod> = [.lzma2, .lzma, .ppmd, .store]

    /// The SDK writes this 7z: its method is one the SDK has, or it needs a password or parts.
    public static func usesSDK(_ options: CreateOptions) -> Bool {
        guard options.format == .sevenZip else { return false }
        return options.password != nil || options.volumeSize > 0 || sdkMethods.contains(options.effectiveMethod ?? .lzma2)
    }

    static func methodName(_ m: CreateMethod) -> String {
        switch m {
        case .lzma: return "LZMA"
        case .ppmd: return "PPMd"
        case .store: return "Copy"
        default: return "LZMA2"
        }
    }

    /// The part number when `url` is named like a part of a split 7z ("name.7z.001").
    public static func partNumber(_ url: URL) -> Int? {
        let n = url.lastPathComponent
        guard let r = n.range(of: #"\.7z\.[0-9]{3,}$"#, options: [.regularExpression, .caseInsensitive]),
              let last = n[r].split(separator: ".").last else { return nil }
        return Int(last)
    }

    /// Name of part `number` of the set "stem.001, stem.002 …".
    static func partURL(_ stem: String, in dir: URL, number: Int) -> URL {
        dir.appendingPathComponent(stem + "." + String(format: "%03d", number))
    }

    /// Every part of the split 7z that `url` belongs to, in order; `[url]` for a plain archive. Throws when the
    /// first part, or a part before the one opened, is missing.
    public static func parts(of url: URL) throws -> [URL] {
        guard let number = partNumber(url) else { return [url] }
        let name = url.lastPathComponent
        let stem = String(name[..<name.index(name.endIndex, offsetBy: -(name.split(separator: ".").last!.count + 1))])
        let dir = url.deletingLastPathComponent()
        var out: [URL] = []
        var i = 1
        while FileManager.default.fileExists(atPath: partURL(stem, in: dir, number: i).path) {
            out.append(partURL(stem, in: dir, number: i))
            i += 1
        }
        if out.isEmpty {
            throw ArchiveError.damaged(name: name, detail: L("its first part (“%@”) is missing.", partURL(stem, in: dir, number: 1).lastPathComponent))
        }
        if number >= i {
            throw ArchiveError.damaged(name: name, detail: L("part “%@” is missing.", partURL(stem, in: dir, number: i).lastPathComponent))
        }
        return out
    }

    static func hasSignature(_ url: URL) -> Bool {
        guard let h = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? h.close() }
        return [UInt8]((try? h.read(upToCount: 6)) ?? Data()) == signature
    }

    /// Whether the SDK has to read this file: a split 7z, or a 7z with encrypted names or data (libarchive reads
    /// neither). Other 7z archives stay with libarchive, which knows more compression methods.
    static func needsSDK(_ url: URL) -> Bool {
        if partNumber(url) != nil { return true }
        guard hasSignature(url) else { return false }
        let (h, err) = SZReader.open([url], password: nil)
        guard let h else { return err == SZB_E_PASSWORD_NEEDED }
        defer { szb_close(h) }
        var info = szb_info()
        szb_get_info(h, &info)
        return info.any_encrypted != 0
    }

    /// The message for an SDK result. A 7z has no quick password check, so damage in an encrypted file is reported
    /// as "wrong password, or damaged".
    static func error(_ code: Int32, name: String, path: String, errno: Int32, writing: Bool = false) -> ArchiveError {
        switch code {
        case SZB_E_OPEN: return .fromErrno(errno == 0 ? EIO : errno, path: path, writing: false)
        case SZB_E_WRITE:
            if errno == ENOSPC { return .noSpace(needed: 0, available: Extractor.freeSpace(URL(fileURLWithPath: path).deletingLastPathComponent())) }
            return .fromErrno(errno == 0 ? EIO : errno, path: path, writing: true)
        case SZB_E_NOT_7Z: return .notAnArchive(name: name)
        case SZB_E_PASSWORD_NEEDED: return .passwordRequired(name: name)
        case SZB_E_WRONG_PASSWORD: return .wrongPassword(name: name)
        case SZB_E_DATA: return .damaged(name: name, detail: L("the data is damaged."))
        case SZB_E_CRC: return .damaged(name: name, detail: L("a checksum doesn't match (CRC error)."))
        case SZB_E_UNSUPPORTED: return .unsupported(name: name, detail: L("it uses a compression method {app} doesn't have."))
        case SZB_E_UNEXPECTED_END: return .damaged(name: name, detail: L("it ends early: a part may be missing or incomplete."))
        case SZB_E_CANCELLED: return .cancelled
        case SZB_E_MEMORY: return .other(L("Not enough memory to read “%@”.", name))
        default: return .damaged(name: name, detail: L("unknown error"))
        }
    }
}

// MARK: Reading

/// An open 7z (all its parts) through the SDK.
final class SZReader {
    let r: OpaquePointer
    let url: URL
    let parts: [URL]
    /// The password that opened it (nil when none was needed or given).
    let password: String?
    let info: szb_info

    var name: String { url.lastPathComponent }
    var count: UInt32 { szb_count(r) }

    /// Opens `url` (any part of a split set). With several candidate passwords, the one that works is kept: for
    /// encrypted names, the one that opens it; for encrypted data, the one that decodes the first encrypted file.
    init(url: URL, passwords: [String]) throws {
        self.url = url
        let parts = try SevenZip.parts(of: url)
        self.parts = parts
        let name = url.lastPathComponent
        func fail(_ code: Int32) -> ArchiveError {
            SevenZip.error(code, name: name, path: url.path, errno: szb_errno(nil))
        }
        var (h, err) = Self.open(parts, password: nil)
        var chosen: String?
        if h == nil {
            guard err == SZB_E_PASSWORD_NEEDED else { throw fail(err) }
            guard !passwords.isEmpty else { throw ArchiveError.passwordRequired(name: name) }
            for p in passwords {
                (h, err) = Self.open(parts, password: p)
                if h != nil { chosen = p; break }
                if err != SZB_E_WRONG_PASSWORD { throw fail(err) }
            }
            guard h != nil else { throw ArchiveError.wrongPassword(name: name) }
        } else if let opened = h, !passwords.isEmpty {
            var i = szb_info()
            szb_get_info(opened, &i)
            if i.any_encrypted != 0 {
                szb_close(opened)
                h = nil
                if passwords.count == 1 {
                    (h, err) = Self.open(parts, password: passwords[0])
                    chosen = passwords[0]
                } else {
                    for p in passwords {
                        let (t, e) = Self.open(parts, password: p)
                        guard let t else { throw fail(e) }
                        if Self.firstEncryptedFile(t).map({ Self.test(t, $0) == SZB_OK }) ?? true { h = t; chosen = p; break }
                        szb_close(t)
                    }
                    guard h != nil else { throw ArchiveError.wrongPassword(name: name) }
                }
                guard h != nil else { throw fail(err) }
            }
        }
        r = h!
        password = chosen
        var i = szb_info()
        szb_get_info(r, &i)
        info = i
    }

    deinit { szb_close(r) }

    static func open(_ parts: [URL], password: String?) -> (OpaquePointer?, Int32) {
        var err: Int32 = 0
        let paths = parts.map { strdup($0.path) }
        defer { paths.forEach { free($0) } }
        var c: [UnsafePointer<CChar>?] = paths.map { UnsafePointer($0) }
        let h: OpaquePointer? = c.withUnsafeMutableBufferPointer { buf in
            if let password { return password.withCString { szb_open(buf.baseAddress, Int32(parts.count), $0, &err) } }
            return szb_open(buf.baseAddress, Int32(parts.count), nil, &err)
        }
        return (h, err)
    }

    func item(_ i: UInt32) -> szb_item {
        var it = szb_item()
        szb_item_at(r, i, &it)
        return it
    }

    func error(_ code: Int32) -> ArchiveError {
        SevenZip.error(code, name: name, path: url.path, errno: szb_errno(r))
    }

    static func firstEncryptedFile(_ h: OpaquePointer) -> UInt32? {
        var it = szb_item()
        for i in 0..<szb_count(h) {
            szb_item_at(h, i, &it)
            if it.encrypted != 0 && it.is_dir == 0 && it.size > 0 { return i }
        }
        return nil
    }

    /// Decodes one item without keeping it; its result.
    static func test(_ h: OpaquePointer, _ index: UInt32) -> Int32 {
        var result: Int32 = SZB_E_OTHER
        var idx = index
        let r = withUnsafeMutablePointer(to: &result) { res in
            szb_test(h, &idx, 1, { ctx, _, code, _ in
                ctx!.storeBytes(of: code, as: Int32.self)
                return 0
            }, res)
        }
        return r == SZB_OK ? result : r
    }

    /// Whether the password decodes the archive's encrypted files (7z has no quick check). Throws the matching
    /// error when it doesn't.
    func verifyPassword() throws {
        guard let i = Self.firstEncryptedFile(r) else { return }
        let code = Self.test(r, i)
        if code != SZB_OK { throw error(code == SZB_E_DATA || code == SZB_E_CRC ? SZB_E_WRONG_PASSWORD : code) }
    }

    static func unixMode(_ it: szb_item) -> UInt32? {
        it.has_attrib != 0 && it.attrib & 0x8000 != 0 ? (it.attrib >> 16) & 0xFFFF : nil
    }

    static func isSymlink(_ it: szb_item) -> Bool {
        it.is_dir == 0 && unixMode(it).map { $0 & EntryMode.typeMask == EntryMode.symlink } == true
    }

    /// Fills a libarchive entry from a 7z item, so everything above the reader sees one kind of entry.
    static func fill(_ e: OpaquePointer, from it: szb_item, linkTarget: Data?) {
        var path = String(cString: it.path)
        let mode = unixMode(it)
        let readOnly = it.has_attrib != 0 && it.attrib & 0x1 != 0
        if it.is_dir != 0 {
            if !path.hasSuffix("/") { path += "/" }
            archive_entry_set_filetype(e, UInt32(EntryMode.directory))
            archive_entry_set_perm(e, mode_t(mode.map { $0 & 0o7777 } ?? 0o755))
            archive_entry_set_size(e, 0)
        } else if let linkTarget {
            archive_entry_set_filetype(e, UInt32(EntryMode.symlink))
            archive_entry_set_perm(e, mode_t(mode.map { $0 & 0o7777 } ?? 0o755))
            archive_entry_set_symlink_utf8(e, String(decoding: linkTarget, as: UTF8.self))
            archive_entry_set_size(e, la_int64_t(linkTarget.count))
        } else {
            archive_entry_set_filetype(e, UInt32(EntryMode.file))
            archive_entry_set_perm(e, mode_t(mode.map { $0 & 0o7777 } ?? (readOnly ? 0o444 : 0o644)))
            archive_entry_set_size(e, la_int64_t(it.size))
        }
        archive_entry_set_pathname_utf8(e, path)
        if it.has_mtime != 0 { archive_entry_set_mtime(e, time_t(it.mtime_sec), Int(it.mtime_nsec)) }
        if it.has_ctime != 0 { archive_entry_set_birthtime(e, time_t(it.ctime_sec), Int(it.ctime_nsec)) }
        if it.has_atime != 0 { archive_entry_set_atime(e, time_t(it.atime_sec), Int(it.atime_nsec)) }
        archive_entry_set_is_data_encrypted(e, it.encrypted != 0 ? 1 : 0)
    }
}

// MARK: Writing

/// One item of a 7z being written: copied from the archive being changed, or new.
struct SZUpdateItem {
    var name: String
    var fromIndex: Int64 = -1
    var source: String?
    var data: Data?
    var isDir = false
    var size: Int64 = 0
    var modified: timespec?
    var created: timespec?
    var accessed: timespec?
    var attrib: UInt32?
}

struct SZWriteOptions {
    var method: CreateMethod = .lzma2
    var level = 5
    var solid = true
    var threads = 0
    var encryptNames = true
    var volumeSize: Int64 = 0
    var password: String?
    var storeCreationTime = true
    var storeAccessTime = false

    init() {}

    init(_ o: CreateOptions) {
        method = SevenZip.sdkMethods.contains(o.effectiveMethod ?? .lzma2) ? (o.effectiveMethod ?? .lzma2) : .lzma2
        level = o.level.sevenZipLevel
        solid = o.solid
        threads = o.threads
        encryptNames = o.encryptNames
        volumeSize = o.volumeSize
        password = (o.password ?? "").isEmpty ? nil : o.password
        storeCreationTime = o.storeCreationTime
        storeAccessTime = o.storeAccessTime
    }
}

enum SZWriter {
    private final class Box {
        let cancel: CancelToken
        let progress: (Int64, Int64) -> Void
        init(cancel: CancelToken, progress: @escaping (Int64, Int64) -> Void) { self.cancel = cancel; self.progress = progress }
    }

    /// Writes `items` to `out` (out.001, .002 … with a part size). Returns the number of parts.
    static func write(base: SZReader?, to out: URL, items: [SZUpdateItem], options: SZWriteOptions,
                      cancel: CancelToken, progress: (Int64, Int64) -> Void) throws -> Int {
        var strings: [UnsafeMutablePointer<CChar>] = []
        var blobs: [UnsafeMutableRawPointer] = []
        defer { strings.forEach { free($0) }; blobs.forEach { $0.deallocate() } }
        func keep(_ s: String) -> UnsafePointer<CChar> { let p = strdup(s)!; strings.append(p); return UnsafePointer(p) }
        var c: [szb_update_item] = items.map { it in
            var u = szb_update_item()
            u.name = keep(it.name)
            u.from_index = it.fromIndex
            if let s = it.source { u.source_path = keep(s) }
            if let d = it.data {
                let p = UnsafeMutableRawPointer.allocate(byteCount: max(d.count, 1), alignment: 8)
                d.withUnsafeBytes { if d.count > 0 { p.copyMemory(from: $0.baseAddress!, byteCount: d.count) } }
                blobs.append(p)
                u.data = UnsafeRawPointer(p)
                u.data_size = d.count
            }
            u.is_dir = it.isDir ? 1 : 0
            u.size = UInt64(max(0, it.size))
            if let t = it.modified { u.has_mtime = 1; u.mtime_sec = Int64(t.tv_sec); u.mtime_nsec = Int32(t.tv_nsec) }
            if let t = it.created { u.has_ctime = 1; u.ctime_sec = Int64(t.tv_sec); u.ctime_nsec = Int32(t.tv_nsec) }
            if let t = it.accessed { u.has_atime = 1; u.atime_sec = Int64(t.tv_sec); u.atime_nsec = Int32(t.tv_nsec) }
            if let a = it.attrib { u.has_attrib = 1; u.attrib = a }
            return u
        }
        var o = szb_write_options()
        let method = strdup(SevenZip.methodName(options.method))!
        defer { free(method) }
        o.method = UnsafePointer(method)
        o.level = Int32(options.method == .store ? 0 : options.level)
        o.solid = options.solid ? 1 : 0
        o.threads = Int32(options.threads)
        o.encrypt_headers = options.encryptNames ? 1 : 0
        o.volume_size = UInt64(max(0, options.volumeSize))
        o.store_ctime = options.storeCreationTime ? 1 : 0
        o.store_atime = options.storeAccessTime ? 1 : 0

        var parts: UInt32 = 0
        var failed: Int32 = -1
        var errNo: Int32 = 0
        let code: Int32 = withoutActuallyEscaping(progress) { prog in
            let box = Box(cancel: cancel, progress: prog)
            let ctx = Unmanaged.passUnretained(box).toOpaque()
            let fn: szb_progress_fn = { ctx, done, total in
                let b = Unmanaged<Box>.fromOpaque(ctx!).takeUnretainedValue()
                if b.cancel.isCancelled { return 1 }
                b.progress(Int64(done), Int64(total))
                return 0
            }
            return c.withUnsafeMutableBufferPointer { buf in
                let first = buf.baseAddress, n = UInt32(buf.count)
                func run(_ pw: UnsafePointer<CChar>?) -> Int32 {
                    szb_write(base?.r, out.path, first, n, &o, pw, fn, ctx, &parts, &failed, &errNo)
                }
                if let p = options.password { return p.withCString { run($0) } }
                return run(nil)
            }
        }
        if code == SZB_OK { return Int(parts) }
        if code == SZB_E_SOURCE, failed >= 0, Int(failed) < items.count {
            let path = items[Int(failed)].source ?? items[Int(failed)].name
            throw ArchiveError.fromErrno(errNo == 0 ? EIO : errNo, path: path, writing: false)
        }
        if cancel.isCancelled { throw ArchiveError.cancelled }
        let name = base?.name ?? out.lastPathComponent
        throw SevenZip.error(code, name: name, path: out.path, errno: errNo, writing: true)
    }

    /// A file or folder on disk as a new 7z item. nil with a reason when a file can't be read.
    static func diskItem(_ item: Creator.Item, options: CreateOptions) -> (SZUpdateItem?, String?) {
        var st = stat()
        let found = options.storeLinksAsLinks ? lstat(item.url.path, &st) : stat(item.url.path, &st)
        guard found == 0 else { return (nil, String(cString: strerror(errno))) }
        var u = SZUpdateItem(name: item.name)
        let type = UInt32(st.st_mode) & EntryMode.typeMask
        u.isDir = type == EntryMode.directory || item.isDir
        u.modified = st.st_mtimespec
        if options.storeCreationTime { u.created = st.st_birthtimespec }
        if options.storeAccessTime { u.accessed = st.st_atimespec }
        var attrib: UInt32 = 0x8000 | (UInt32(st.st_mode) << 16)
        if u.isDir { attrib |= 0x10 }
        if st.st_mode & S_IWUSR == 0 { attrib |= 0x1 }
        u.attrib = attrib
        if u.isDir { return (u, nil) }
        if type == EntryMode.symlink {
            var buf = [CChar](repeating: 0, count: Int(PATH_MAX) + 1)
            let n = readlink(item.url.path, &buf, buf.count - 1)
            guard n >= 0 else { return (nil, String(cString: strerror(errno))) }
            u.data = Data(bytes: buf, count: n)
            u.size = Int64(n)
            return (u, nil)
        }
        guard type == EntryMode.file else { return (nil, L("it isn't a regular file.")) }
        let fd = open(item.url.path, O_RDONLY)
        guard fd >= 0 else { return (nil, String(cString: strerror(errno))) }
        close(fd)
        u.source = item.url.path
        u.size = Int64(st.st_size)
        return (u, nil)
    }
}

// MARK: Creating and changing 7z archives

extension Creator {
    /// Writes a 7z through the SDK (create, or update an existing one in place). Returns the number of entries
    /// and parts written.
    func writeSevenZip(_ items: inout [Item], to partial: URL, target: URL, updating: Bool, options: CreateOptions,
                       cancel: CancelToken, onUnreadable: (String, String) -> UnreadableAnswer,
                       progress: (JobProgress) -> Void, skipped: inout [(String, String)], sources: inout [SourceStamp],
                       notes: inout [String]) throws -> (entries: Int, parts: Int) {
        var opts = SZWriteOptions(options)
        if let m = options.effectiveMethod, !SevenZip.sdkMethods.contains(m) {
            notes.append(L("%@ can't be used with a password or parts in 7z; LZMA2 was used.", m.label))
        }
        if options.macMetadata == .include {
            notes.append(L("%@ can't keep Mac metadata (Finder info, tags, extended attributes); it was left out.", CreateFormat.sevenZip.displayName))
        }
        var list: [SZUpdateItem] = []
        var base: SZReader?
        if updating {
            let b = try SZReader(url: target, passwords: options.password.map { [$0] } ?? [])
            let protected = b.info.any_encrypted != 0
            // One archive, one password: never mix.
            if protected && opts.password == nil { throw ArchiveError.passwordRequired(name: target.lastPathComponent) }
            if !protected && opts.password != nil {
                throw ArchiveError.other(L("“%@” has no password, so new files can't be added with one: the archive would hold protected and unprotected files. Use Archive › Set Password… first, or make a new archive.", target.lastPathComponent))
            }
            if protected { try b.verifyPassword() }
            opts.encryptNames = b.info.headers_encrypted != 0
            base = b
            var byName: [String: Int] = [:]
            for (i, it) in items.enumerated() { byName[it.name] = i }
            var drop = Set<Int>()
            var oldNames = Set<String>()
            var kept = 0, removed = 0
            for i in 0..<b.count {
                let it = b.item(i)
                if it.is_anti != 0 { continue }
                let name = String(cString: it.path)
                oldNames.insert(name)
                let oldDate = it.has_mtime != 0 ? Date(timeIntervalSince1970: TimeInterval(it.mtime_sec)) : nil
                if Self.keepsOld(name: name, oldDate: oldDate, byName: byName, newItems: items, mode: options.update ?? .addReplace,
                                 drop: &drop, removed: &removed) {
                    list.append(SZUpdateItem(name: name, fromIndex: Int64(i)))
                    kept += 1
                }
            }
            if options.update == .freshen {
                for (i, it) in items.enumerated() where !oldNames.contains(it.name) { drop.insert(i) }
            }
            items = items.enumerated().filter { !drop.contains($0.offset) }.map(\.element)
            if kept > 0 { notes.append(kept == 1 ? L("Kept 1 item that was already in the archive.") : L("Kept %d items that were already in the archive.", kept)) }
            if removed > 0 { notes.append(removed == 1 ? L("Removed 1 item that is no longer on disk.") : L("Removed %d items that are no longer on disk.", removed)) }
        }
        var skipAll = false
        for item in items {
            if cancel.isCancelled { throw ArchiveError.cancelled }
            while true {
                let (u, why) = SZWriter.diskItem(item, options: options)
                if let u {
                    list.append(u)
                    if u.source != nil { sources.append(SourceStamp(url: item.url, size: item.size, modified: item.modified)) }
                    break
                }
                let reason = why ?? L("unknown error")
                let answer = skipAll ? .skip : onUnreadable(item.rel, reason)
                if answer == .retry { continue }
                if answer == .stop { throw ArchiveError.cancelled }
                if answer == .skipAll { skipAll = true }
                skipped.append((item.rel, reason))
                break
            }
        }
        let entries = list.count
        let name = target.lastPathComponent
        let parts = try SZWriter.write(base: base, to: partial, items: list, options: opts, cancel: cancel) { done, total in
            progress(JobProgress(currentName: name, doneBytes: done, totalBytes: total, entries: entries, phase: .compressing))
        }
        return (entries, parts)
    }

    /// Whether an entry of the archive being updated stays, by the update mode (G-A1.38). New items the mode leaves
    /// out go into `drop`.
    static func keepsOld(name: String, oldDate: Date?, byName: [String: Int], newItems: [Item], mode: CreateUpdateMode,
                         drop: inout Set<Int>, removed: inout Int) -> Bool {
        if let i = byName[name] {
            let new = newItems[i]
            let newer = (new.modified ?? .distantPast).timeIntervalSince(oldDate ?? .distantPast) > 2
            switch mode {
            case .addReplace: return false
            case .update, .freshen, .sync:
                if new.isDir || newer { return false }
                drop.insert(i)
                return true
            case .skipExisting:
                drop.insert(i)
                return true
            }
        }
        if mode == .sync { removed += 1; return false }
        return true
    }

    /// Changes a 7z in place through the SDK: what stays is copied without recompressing, encryption and encrypted
    /// names stay. nil when the SDK can't (a solid block that must be rebuilt uses a method it doesn't have) and the
    /// archive isn't encrypted: the caller then rewrites it with libarchive.
    func editSevenZip(archive url: URL, password: String?, map: ArchiveEditor.PathMap, adds: [Item], replaced: Set<String>,
                      addedDirs: Set<String>, newFolders: [String], newFiles: [String], skipped: inout [(String, String)],
                      cancel: CancelToken, progress: (JobProgress) -> Void) throws -> EditResult? {
        let base = try SZReader(url: url, passwords: password.map { [$0] } ?? [])
        let protected = base.info.any_encrypted != 0
        if protected { try base.verifyPassword() }
        var opts = SZWriteOptions()
        opts.password = protected ? base.password : nil
        opts.encryptNames = base.info.headers_encrypted != 0
        var addedDirs = addedDirs
        let addedFiles = Set(adds.filter { !$0.isDir }.map(\.name))
        var list: [SZUpdateItem] = []
        var kept = Set<String>()
        for i in 0..<base.count {
            let it = base.item(i)
            if it.is_anti != 0 { continue }
            let stored = String(cString: it.path)
            let item = ArchiveItem(path: stored, kind: it.is_dir != 0 ? .directory : .file, size: nil, modified: nil,
                                   permissions: nil, linkTarget: nil, isEncrypted: false, rawNameBytes: nil)
            guard let key = ArchiveEditor.key(of: item, windowsZip: false), let dest = map.map(key),
                  !replaced.contains(key), !addedFiles.contains(dest) else { continue }
            if it.is_dir != 0 { addedDirs.remove(dest) }
            list.append(SZUpdateItem(name: dest == key || dest.hasPrefix("\u{0}") ? stored : dest, fromIndex: Int64(i)))
            kept.insert(dest)
        }
        var options = CreateOptions()
        options.format = .sevenZip
        for item in adds where !item.isDir || addedDirs.contains(item.name) {
            if cancel.isCancelled { throw ArchiveError.cancelled }
            let (u, why) = SZWriter.diskItem(item, options: options)
            if let u { list.append(u) } else { skipped.append((item.rel, why ?? L("unknown error"))) }
        }
        var now = timespec()
        clock_gettime(CLOCK_REALTIME, &now)
        for (path, isDir) in newFolders.map({ ($0, true) }) + newFiles.map({ ($0, false) }) where !kept.contains(path) {
            var u = SZUpdateItem(name: path.precomposedStringWithCanonicalMapping)
            u.isDir = isDir
            u.modified = now
            u.attrib = 0x8000 | ((isDir ? UInt32(EntryMode.directory) | 0o755 : UInt32(EntryMode.file) | 0o644) << 16) | (isDir ? 0x10 : 0)
            u.data = isDir ? nil : Data()
            list.append(u)
        }

        let folder = url.deletingLastPathComponent()
        let partial = folder.appendingPathComponent(StableIDs.partialPrefix + UUID().uuidString)
        staging.add(partial)
        var ok = false
        defer {
            if !ok { Extractor.removeTree(partial, fm: fm) }
            staging.remove(partial)
        }
        let total = Self.fileSize(url) + adds.reduce(Int64(0)) { $0 + $1.size }
        let entries = list.count
        do {
            _ = try SZWriter.write(base: base, to: partial, items: list, options: opts, cancel: cancel) { done, all in
                progress(JobProgress(currentName: url.lastPathComponent, doneBytes: done, totalBytes: max(all, total), entries: entries, phase: .compressing))
            }
        } catch ArchiveError.unsupported(let n, let d) {
            if !protected { return nil }
            throw ArchiveError.unsupported(name: n, detail: d)
        }
        if cancel.isCancelled { throw ArchiveError.cancelled }
        progress(JobProgress(currentName: url.lastPathComponent, doneBytes: total, totalBytes: total, entries: entries, phase: .finishing))
        _ = copyfile(url.path, partial.path, nil, copyfile_flags_t(COPYFILE_XATTR | COPYFILE_SECURITY))
        if rename(partial.path, url.path) != 0 { throw ArchiveError.fromErrno(errno, path: url.path, writing: true) }
        ok = true
        var result = EditResult(archive: url)
        result.entries = entries
        result.archiveBytes = Self.fileSize(url)
        result.skipped = skipped.map { (path: $0.0, reason: $0.1) }
        return result
    }

    /// Writes every entry of a 7z again with new protection: a new password, none, or names hidden or shown
    /// (G-A5.20). The entries are unpacked into a hidden folder next to the archive first, so this needs free
    /// space for them.
    func rebuildSevenZip(archive url: URL, password: String?, protection: Protection, cancel: CancelToken,
                         progress: (JobProgress) -> Void) throws -> EditResult {
        let base = try SZReader(url: url, passwords: password.map { [$0] } ?? [])
        if base.info.any_encrypted != 0 { try base.verifyPassword() }
        let folder = url.deletingLastPathComponent()
        let stage = folder.appendingPathComponent(StableIDs.stagingPrefix + UUID().uuidString, isDirectory: true)
        let partial = folder.appendingPathComponent(StableIDs.partialPrefix + UUID().uuidString)
        staging.add(stage); staging.add(partial)
        var ok = false
        defer {
            Extractor.removeTree(stage, fm: fm)
            if !ok { Extractor.removeTree(partial, fm: fm) }
            staging.remove(stage); staging.remove(partial)
        }
        guard mkdir(stage.path, 0o700) == 0 else { throw ArchiveError.fromErrno(errno, path: stage.path, writing: true) }
        let total = Self.fileSize(url)
        var list: [SZUpdateItem] = []
        let cap = 1 << 20
        let buf = UnsafeMutableRawPointer.allocate(byteCount: cap, alignment: 16)
        defer { buf.deallocate() }
        func time(_ has: Int32, _ sec: Int64, _ nsec: Int32) -> timespec? {
            has != 0 ? timespec(tv_sec: Int(sec), tv_nsec: Int(nsec)) : nil
        }
        for i in 0..<base.count {
            if cancel.isCancelled { throw ArchiveError.cancelled }
            let it = base.item(i)
            if it.is_anti != 0 { continue }
            var u = SZUpdateItem(name: String(cString: it.path))
            u.isDir = it.is_dir != 0
            u.modified = time(it.has_mtime, it.mtime_sec, it.mtime_nsec)
            u.created = time(it.has_ctime, it.ctime_sec, it.ctime_nsec)
            u.accessed = time(it.has_atime, it.atime_sec, it.atime_nsec)
            u.attrib = it.has_attrib != 0 ? it.attrib : nil
            if !u.isDir {
                let file = stage.appendingPathComponent(String(i))
                let fd = Darwin.open(file.path, O_WRONLY | O_CREAT | O_EXCL, 0o600)
                guard fd >= 0 else { throw ArchiveError.fromErrno(errno, path: file.path, writing: true) }
                defer { close(fd) }
                var size: Int64 = 0
                while true {
                    let n = szb_read(base.r, i, buf, cap)
                    if n < 0 { throw base.error(Int32(-n)) }
                    if n == 0 { break }
                    if write(fd, buf, Int(n)) != Int(n) {
                        if errno == ENOSPC { throw ArchiveError.noSpace(needed: total, available: Extractor.freeSpace(folder)) }
                        throw ArchiveError.fromErrno(errno, path: file.path, writing: true)
                    }
                    size += n
                    progress(JobProgress(currentName: u.name, doneBytes: Int64(szb_packed_position(base.r)) / 2, totalBytes: total, entries: list.count, phase: .compressing))
                }
                u.source = file.path
                u.size = size
            }
            list.append(u)
        }
        var opts = SZWriteOptions()
        opts.password = protection.password
        opts.encryptNames = protection.encryptNames
        let entries = list.count
        _ = try SZWriter.write(base: nil, to: partial, items: list, options: opts, cancel: cancel) { done, all in
            progress(JobProgress(currentName: url.lastPathComponent, doneBytes: total / 2 + (all > 0 ? total * done / all / 2 : 0),
                                 totalBytes: total, entries: entries, phase: .compressing))
        }
        if cancel.isCancelled { throw ArchiveError.cancelled }
        _ = copyfile(url.path, partial.path, nil, copyfile_flags_t(COPYFILE_XATTR | COPYFILE_SECURITY))
        if rename(partial.path, url.path) != 0 { throw ArchiveError.fromErrno(errno, path: url.path, writing: true) }
        ok = true
        var result = EditResult(archive: url)
        result.entries = entries
        result.archiveBytes = Self.fileSize(url)
        let was = base.info.any_encrypted != 0 || base.info.headers_encrypted != 0
        result.notes.append(protection.password == nil ? L("The password was removed.") : (was ? L("The password was changed.") : L("The password was set.")))
        return result
    }
}
