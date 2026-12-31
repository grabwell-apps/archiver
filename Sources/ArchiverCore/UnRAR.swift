import CLibArchive
import CUnRARShim
import Foundation

/// The optional unRAR library (D2, G-A2.5): every RAR version, passwords, big dictionaries, comments, `.rev`
/// rebuilding. It lives in its own `libunrar.dylib` under the unRAR licence and is found at run time; without it
/// (or with "Free software only", G-A9.49) RAR archives go to libarchive, which opens RAR without passwords.
public enum UnRAR {
    struct API {
        let open: @convention(c) (UnsafePointer<CChar>?, UnsafePointer<CChar>?, UInt64, ur_callbacks, UnsafeMutablePointer<Int32>?,
                                  UnsafeMutablePointer<UInt32>?, UnsafeMutablePointer<CChar>?, Int) -> OpaquePointer?
        let next: @convention(c) (OpaquePointer?, UnsafeMutablePointer<ur_entry>?) -> Int32
        let process: @convention(c) (OpaquePointer?, Int32) -> Int32
        let close: @convention(c) (OpaquePointer?) -> Void
        let rebuild: @convention(c) (UnsafePointer<CChar>?) -> Int32
        let version: @convention(c) () -> UnsafePointer<CChar>?
        let setLimit: SetLimitFn?
    }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var _allowed = true
    nonisolated(unsafe) private static var _dictionaryLimit: UInt64 = 0
    nonisolated(unsafe) private static var _allowance: UInt64 = 0

    /// Off when "Free software only" is on (G-A9.49).
    public static var allowed: Bool {
        get { lock.lock(); defer { lock.unlock() }; return _allowed }
        set { lock.lock(); _allowed = newValue; lock.unlock() }
    }
    /// The largest RAR dictionary to unpack, in bytes, from Settings › Advanced (G-A9.39); 0 is automatic.
    public static var dictionaryLimit: UInt64 {
        get { lock.lock(); defer { lock.unlock() }; return _dictionaryLimit }
        set { lock.lock(); _dictionaryLimit = newValue; lock.unlock() }
    }
    /// More memory the user allowed for this session, after being asked (bytes).
    public static var sessionAllowance: UInt64 {
        get { lock.lock(); defer { lock.unlock() }; return _allowance }
        set { lock.lock(); _allowance = newValue; lock.unlock() }
    }
    /// Automatic: half the Mac's memory, at most 4 GB (unRAR's own default).
    public static var automaticLimit: UInt64 { min(4 << 30, ProcessInfo.processInfo.physicalMemory / 2) }
    /// The limit in force: the setting (or automatic), raised by what was allowed this session.
    public static var effectiveLimit: UInt64 {
        let set = dictionaryLimit == 0 ? automaticLimit : dictionaryLimit
        return max(set, sessionAllowance)
    }

    static let loaded: API? = load()

    /// The library is there and allowed.
    public static var isAvailable: Bool { allowed && loaded != nil }
    /// The library is there at all (Settings says whether it's in use).
    public static var isInstalled: Bool { loaded != nil }
    public static var version: String? { loaded.flatMap { $0.version() }.map { String(cString: $0) } }

    /// Where the library is looked for: already linked in (tests), the app's Frameworks folder, next to the program,
    /// and up to four folders above this code (the build folder while developing).
    static func candidates() -> [String] {
        var out: [String] = []
        if let f = Bundle.main.privateFrameworksPath { out.append(f + "/libunrar.dylib") }
        // An app extension (Quick Look): the app's Frameworks folder, two levels up from the .appex.
        if Bundle.main.bundleURL.pathExtension == "appex" {
            out.append(Bundle.main.bundleURL.deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Frameworks/libunrar.dylib").path)
        }
        if let x = Bundle.main.executableURL?.deletingLastPathComponent() { out.append(x.appendingPathComponent("libunrar.dylib").path) }
        var info = Dl_info()
        if dladdr(#dsohandle, &info) != 0, let p = info.dli_fname {
            var dir = URL(fileURLWithPath: String(cString: p)).deletingLastPathComponent()
            for _ in 0..<5 { out.append(dir.appendingPathComponent("libunrar.dylib").path); dir.deleteLastPathComponent() }
            // Code inside the app but run by another program (the Spotlight importer in Contents/Library/Spotlight):
            // the enclosing app's Frameworks folder.
            let path = String(cString: p)
            if let r = path.range(of: ".app/Contents/") {
                out.append(String(path[..<r.upperBound]) + "Frameworks/libunrar.dylib")
            }
        }
        return out
    }

    private static func load() -> API? {
        func api(_ h: UnsafeMutableRawPointer?) -> API? {
            func sym<T>(_ n: String, _: T.Type) -> T? { dlsym(h, n).map { unsafeBitCast($0, to: T.self) } }
            guard let o = sym("ur_open", API.OpenFn.self), let n = sym("ur_next", API.NextFn.self),
                  let p = sym("ur_process", API.ProcessFn.self), let c = sym("ur_close", API.CloseFn.self),
                  let r = sym("ur_rebuild", API.RebuildFn.self), let v = sym("ur_version", API.VersionFn.self) else { return nil }
            return API(open: o, next: n, process: p, close: c, rebuild: r, version: v, setLimit: sym("ur_set_dictionary_limit", API.SetLimitFn.self))
        }
        // Linked into this program already (the tests): RTLD_SELF, then RTLD_DEFAULT.
        if let a = api(UnsafeMutableRawPointer(bitPattern: -3)) ?? api(UnsafeMutableRawPointer(bitPattern: -2)) { return a }
        for path in candidates() where FileManager.default.fileExists(atPath: path) {
            if let h = dlopen(path, RTLD_NOW | RTLD_LOCAL), let a = api(h) { return a }
        }
        return nil
    }

    /// A RAR archive by its signature: RAR 1.5–4 or RAR 5+, at the start.
    public static func isRAR(_ url: URL) -> Bool {
        guard let h = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? h.close() }
        guard let d = try? h.read(upToCount: 8), d.count >= 7 else { return false }
        let b = [UInt8](d)
        return b[0] == 0x52 && b[1] == 0x61 && b[2] == 0x72 && b[3] == 0x21 && b[4] == 0x1A && b[5] == 0x07 && (b[6] == 0 || (b[6] == 1 && b.count == 8 && b[7] == 0))
    }

    /// Rebuilds missing or damaged parts of a split RAR set from its `.rev` recovery volumes (G-A6.13).
    public static func rebuild(_ any: URL) throws {
        guard let api = isAvailable ? loaded : nil else {
            throw ArchiveError.unsupported(name: any.lastPathComponent, detail: L("rebuilding parts needs the unRAR part of {app}, which is turned off or missing."))
        }
        let r = any.path.withCString { api.rebuild($0) }
        if r == UR_E_MEMORY { throw ArchiveError.other(L("Not enough memory to rebuild the parts.")) }
        if r != UR_OK {
            throw ArchiveError.damaged(name: any.lastPathComponent, detail: L("the recovery volumes aren't enough to rebuild the missing parts."))
        }
    }

    /// Recovery volumes next to a RAR set: `name.part1.rev`, `name.rev`, `name.r01.rev`… (G-A6.13).
    public static func recoveryVolumes(for any: URL) -> [URL] {
        let dir = any.deletingLastPathComponent()
        var stem = any.deletingPathExtension().lastPathComponent
        if let r = stem.range(of: #"\.part[0-9]+$"#, options: [.regularExpression, .caseInsensitive]) { stem.removeSubrange(r) }
        let names = (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []
        let start = stem.lowercased() + "."
        return names.filter { let l = $0.lowercased(); return l.hasSuffix(".rev") && l.hasPrefix(start) }.sorted().map { dir.appendingPathComponent($0) }
    }
}

extension UnRAR.API {
    typealias OpenFn = @convention(c) (UnsafePointer<CChar>?, UnsafePointer<CChar>?, UInt64, ur_callbacks, UnsafeMutablePointer<Int32>?,
                                       UnsafeMutablePointer<UInt32>?, UnsafeMutablePointer<CChar>?, Int) -> OpaquePointer?
    typealias NextFn = @convention(c) (OpaquePointer?, UnsafeMutablePointer<ur_entry>?) -> Int32
    typealias ProcessFn = @convention(c) (OpaquePointer?, Int32) -> Int32
    typealias CloseFn = @convention(c) (OpaquePointer?) -> Void
    typealias RebuildFn = @convention(c) (UnsafePointer<CChar>?) -> Int32
    typealias VersionFn = @convention(c) () -> UnsafePointer<CChar>?
    typealias SetLimitFn = @convention(c) (OpaquePointer?, UInt64) -> Void
}

/// Data handed over from unRAR's worker to the reader: unRAR pushes chunks through a callback while it tests an
/// entry; the reader pulls them. A few chunks at most wait, so memory stays small.
final class DataPipe: @unchecked Sendable {
    private let cond = NSCondition()
    private var chunks: [Data] = []
    private var offset = 0
    private var finished = false
    private var result: Int32 = 0
    private var discard = false

    /// From the worker. Returns < 0 never: a reader that gave up just stops taking.
    func produce(_ p: UnsafeRawPointer, _ n: Int) {
        cond.lock()
        while chunks.count >= 4 && !discard { cond.wait() }
        if !discard { chunks.append(Data(bytes: p, count: n)) }
        cond.broadcast()
        cond.unlock()
    }

    func finish(_ r: Int32) {
        cond.lock(); finished = true; result = r; cond.broadcast(); cond.unlock()
    }

    /// Bytes copied, 0 at the end, or the worker's error (< 0).
    func consume(_ buf: UnsafeMutableRawPointer, _ size: Int) -> (Int, Int32) {
        cond.lock()
        defer { cond.unlock() }
        while chunks.isEmpty && !finished { cond.wait() }
        if let first = chunks.first {
            let n = min(size, first.count - offset)
            first.withUnsafeBytes { buf.copyMemory(from: $0.baseAddress! + offset, byteCount: n) }
            offset += n
            if offset == first.count { chunks.removeFirst(); offset = 0; cond.broadcast() }
            return (n, 0)
        }
        return (0, result)
    }

    /// The reader stops early: the rest is thrown away and the worker ends.
    func abandon() {
        cond.lock()
        discard = true
        chunks.removeAll()
        cond.broadcast()
        while !finished { cond.wait() }
        cond.unlock()
    }

    var isFinished: Bool { cond.lock(); defer { cond.unlock() }; return finished }
}

/// What unRAR's callbacks reach.
final class URContext {
    var pipe: DataPipe?
    var missing: String?
    var part = 0
}

/// A RAR archive read through unRAR, entry by entry, behind LAReader's interface.
final class URReader {
    let api: UnRAR.API
    let handle: OpaquePointer
    let url: URL
    let flags: UInt32
    let comment: String?
    private let context: URContext
    private let contextRef: Unmanaged<URContext>
    private let passwords: [String]
    private(set) var entry = ur_entry()
    private(set) var entryName = ""
    private var pipe: DataPipe?
    private var handled = true   // the current entry's data was tested or skipped
    private(set) var packedDone: Int64 = 0
    private(set) var lastError: ArchiveError?
    private(set) var maxVersion: UInt32 = 0
    private(set) var anyEncryptedEntry = false
    var anyEncrypted: Bool { get { anyEncryptedEntry || flags & UInt32(UR_ENCRYPTED_HEADERS) != 0 } set { anyEncryptedEntry = newValue } }
    let partCount: Int

    init(url: URL, passwords: [String], partCount: Int) throws {
        guard let api = UnRAR.loaded else { throw ArchiveError.other("unRAR") }
        self.api = api
        self.url = url
        self.partCount = partCount
        self.passwords = passwords
        let ctx = URContext()
        context = ctx
        contextRef = Unmanaged.passRetained(ctx)
        var callbacks = ur_callbacks()
        callbacks.context = Unmanaged.passUnretained(ctx).toOpaque()
        callbacks.data = { ctx, p, n in
            guard let ctx, let p else { return 0 }
            Unmanaged<URContext>.fromOpaque(ctx).takeUnretainedValue().pipe?.produce(p, n)
            return 0
        }
        callbacks.volume = { ctx, name, missing in
            guard let ctx else { return -1 }
            let c = Unmanaged<URContext>.fromOpaque(ctx).takeUnretainedValue()
            if missing != 0 { c.missing = name.map { URL(fileURLWithPath: String(cString: $0)).lastPathComponent } ?? "?"; return -1 }
            c.part += 1
            return 0
        }
        var candidates: [String?] = passwords.isEmpty ? [nil] : passwords.map { $0 }
        var lastCode = Int32(UR_E_OPEN)
        var opened: OpaquePointer?
        var flags: UInt32 = 0
        var comment = [CChar](repeating: 0, count: 65536)
        while !candidates.isEmpty {
            let pw = candidates.removeFirst()
            var err: Int32 = 0
            ctx.missing = nil
            let h = url.path.withCString { path in
                withOptionalCString(pw) { api.open(path, $0, UnRAR.effectiveLimit, callbacks, &err, &flags, &comment, comment.count) }
            }
            if let h { opened = h; break }
            lastCode = err
            if err != UR_E_PASSWORD_BAD { break }
        }
        guard let opened else {
            contextRef.release()
            throw Self.error(lastCode, name: url.lastPathComponent, path: url.path, missing: ctx.missing, encrypted: true, hadPassword: !passwords.isEmpty)
        }
        handle = opened
        self.flags = flags
        let c = String(cString: comment).trimmingCharacters(in: .whitespacesAndNewlines)
        self.comment = c.isEmpty ? nil : c
    }

    deinit {
        if let pipe, !pipe.isFinished { pipe.abandon() }
        api.close(handle)
        contextRef.release()
    }

    /// The next entry, or nil at the end.
    func next() throws -> ur_entry? {
        finishCurrent()
        if let e = lastError { throw e }
        var e = ur_entry()
        while true {
            let r = api.next(handle, &e)
            if r == UR_END { return nil }
            if r != UR_OK {
                throw Self.error(r, name: url.lastPathComponent, path: url.path, missing: context.missing, encrypted: flags & UInt32(UR_ENCRYPTED_HEADERS) != 0,
                                 hadPassword: !passwords.isEmpty)
            }
            // After skipping an entry split across parts, its continuation in the next part comes back as a header
            // of its own (unRAR hides those only when listing): skip it too.
            guard e.split_before != 0 else { break }
            let s = api.process(handle, 0)
            if s != UR_OK, s != UR_E_DATA {
                throw Self.error(s, name: url.lastPathComponent, path: url.path, missing: context.missing, encrypted: e.is_encrypted != 0,
                                 hadPassword: !passwords.isEmpty)
            }
        }
        entry = e
        entryName = e.name.map { String(cString: $0) } ?? ""
        maxVersion = max(maxVersion, e.version)
        if e.is_encrypted != 0 { anyEncrypted = true }
        handled = false
        return e
    }

    /// Finishes the current entry before the next header: skips it, or lets an abandoned test end.
    private func finishCurrent() {
        if let pipe { if !pipe.isFinished { pipe.abandon() }; self.pipe = nil; handled = true }
        if !handled {
            handled = true
            let r = api.process(handle, 0)
            if r != UR_OK, r != UR_E_DATA {   // a damaged entry being skipped is no reason to stop listing
                lastError = Self.error(r, name: url.lastPathComponent, path: url.path, missing: context.missing, encrypted: entry.is_encrypted != 0,
                                       hadPassword: !passwords.isEmpty)
            }
        }
        packedDone += entry.packed
        entry.packed = 0
    }

    func skip() { finishCurrent() }

    /// The memory the current entry needs to unpack, when that's over the limit (G-A9.39).
    var memoryOverLimit: Int64? {
        guard !handled, entry.is_directory == 0, entry.link_kind == 0, entry.size > 0 else { return nil }
        let needed = UInt64(entry.dictionary_kb) * 1024
        return needed > UnRAR.effectiveLimit ? Int64(needed) : nil
    }

    /// The user allowed `bytes` for this session.
    func allowMemory(_ bytes: Int64) {
        UnRAR.sessionAllowance = max(UnRAR.sessionAllowance, UInt64(bytes))
        api.setLimit?(handle, UnRAR.effectiveLimit)
    }

    /// Reads the current entry's data: bytes, 0 at its end, ARCHIVE_FATAL with `lastError` set.
    func read(_ buf: UnsafeMutableRawPointer, _ size: Int) -> Int {
        if entry.is_directory != 0 || entry.link_kind != 0 { return 0 }
        if pipe == nil {
            guard !handled else { return 0 }
            if let needed = memoryOverLimit {
                lastError = .limitReached(.memory(name: entryName, needed: needed))
                return Int(ARCHIVE_FATAL)
            }
            handled = true
            let p = DataPipe()
            pipe = p
            context.pipe = p
            let (api, h) = (api, handle)
            let t = Thread { p.finish(api.process(h, 1)) }
            t.qualityOfService = Thread.current.qualityOfService
            t.stackSize = 8 << 20
            t.start()
        }
        let (n, r) = pipe!.consume(buf, size)
        if n > 0 { return n }
        if r != UR_OK {
            lastError = Self.error(r, name: url.lastPathComponent, path: url.path, missing: context.missing, encrypted: entry.is_encrypted != 0,
                                   hadPassword: !passwords.isEmpty)
            return Int(ARCHIVE_FATAL)
        }
        return 0
    }

    var currentPart: Int { context.part }

    /// The entry as a libarchive entry, so everything above reads it the same way.
    func fill(_ e: OpaquePointer) {
        var path = entryName
        let it = entry
        let unixMode: UInt32? = it.host_os == 3 ? it.attributes : nil
        let readOnly = it.host_os != 3 && it.attributes & 0x1 != 0
        archive_entry_clear(e)
        let link = it.link.map { String(cString: $0) }
        if it.is_directory != 0 {
            if !path.hasSuffix("/") { path += "/" }
            archive_entry_set_filetype(e, UInt32(EntryMode.directory))
            archive_entry_set_perm(e, mode_t(unixMode.map { $0 & 0o7777 } ?? 0o755))
            archive_entry_set_size(e, 0)
        } else if let link, it.link_kind == UInt32(UR_LINK_HARD) || it.link_kind == UInt32(UR_LINK_COPY) {
            archive_entry_set_filetype(e, UInt32(EntryMode.file))
            archive_entry_set_perm(e, mode_t(unixMode.map { $0 & 0o7777 } ?? 0o644))
            archive_entry_set_hardlink_utf8(e, link)
            archive_entry_set_size(e, 0)
        } else if let link, it.link_kind != 0 {
            archive_entry_set_filetype(e, UInt32(EntryMode.symlink))
            archive_entry_set_perm(e, mode_t(unixMode.map { $0 & 0o7777 } ?? 0o755))
            archive_entry_set_symlink_utf8(e, link)
            archive_entry_set_size(e, 0)
        } else {
            archive_entry_set_filetype(e, UInt32(EntryMode.file))
            archive_entry_set_perm(e, mode_t(unixMode.map { $0 & 0o7777 } ?? (readOnly ? 0o444 : 0o644)))
            archive_entry_set_size(e, la_int64_t(it.size))
        }
        archive_entry_set_pathname_utf8(e, path)
        func setTime(_ ns: Int64, _ f: (OpaquePointer, time_t, Int) -> Void) {
            guard ns != Int64.min else { return }
            let s = ns >= 0 ? ns / 1_000_000_000 : (ns - 999_999_999) / 1_000_000_000
            f(e, time_t(s), Int(ns - s * 1_000_000_000))
        }
        setTime(it.mtime_ns) { archive_entry_set_mtime($0, $1, $2) }
        setTime(it.ctime_ns) { archive_entry_set_birthtime($0, $1, $2) }
        setTime(it.atime_ns) { archive_entry_set_atime($0, $1, $2) }
        archive_entry_set_is_data_encrypted(e, it.is_encrypted != 0 ? 1 : 0)
    }

    static func error(_ code: Int32, name: String, path: String, missing: String?, encrypted: Bool, hadPassword: Bool) -> ArchiveError {
        if let missing { return .missingPart(name: name, part: missing, first: false) }
        switch Int(code) {
        case UR_E_PASSWORD_MISSING: return .passwordRequired(name: name)
        case UR_E_PASSWORD_BAD: return .wrongPassword(name: name)
        case UR_E_DATA:
            // RAR 4 can't tell a wrong password from damage: its checksum fails either way.
            if encrypted && hadPassword { return .wrongPassword(name: name) }
            return .damaged(name: name, detail: L("its data is damaged (checksum error)."))
        case UR_E_ARCHIVE: return .damaged(name: name, detail: L("its headers are damaged (%@).", "RAR"))
        case UR_E_FORMAT: return .notAnArchive(name: name)
        case UR_E_OPEN:
            if !FileManager.default.fileExists(atPath: path) { return .cannotRead(path: path, reason: L("it no longer exists.")) }
            return .cannotRead(path: path, reason: L("it couldn't be opened."))
        case UR_E_READ: return .damaged(name: name, detail: L("it ends too early (unexpected end of archive). It may be incomplete: download it again, or get all its parts."))
        case UR_E_MEMORY: return .other(L("Not enough memory to read “%@”.", name))
        case UR_E_LARGE_DICT:
            return .unsupported(name: name, detail: L("it needs more memory to unpack than the limit set in Settings › Advanced."))
        case UR_E_REFERENCE: return .damaged(name: name, detail: L("a file in it refers to another that isn't there."))
        default: return .damaged(name: name, detail: L("unRAR error %d", Int(code)))
        }
    }
}

private func withOptionalCString<R>(_ s: String?, _ body: (UnsafePointer<CChar>?) -> R) -> R {
    guard let s else { return body(nil) }
    return s.withCString { body($0) }
}
