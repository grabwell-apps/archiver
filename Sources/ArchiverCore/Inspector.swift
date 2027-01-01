import Foundation
import CLibArchive

/// Listing and testing archives (G-A3.16, G-A7.1).
public enum Inspector {
    /// Whether `url` is an archive we can read: known archive extension, or (for any other name) content the engine
    /// recognises (G-A2.10). Folders are never archives. Used to route Dock drops and "Open" (extract vs compress).
    public static func isArchive(_ url: URL) -> Bool {
        if ArchiveNaming.isDirectory(url) { return false }
        let lower = url.lastPathComponent.lowercased()
        if ArchiveNaming.archiveExtensions.contains(where: { lower.hasSuffix("." + $0) }) { return true }
        // Disk images open when asked (G-A2.6), by name only: looking inside would mount them.
        if DiskImages.isDiskImage(url) { return true }
        if lower.range(of: #"\.(7z|zip)\.001$"#, options: .regularExpression) != nil { return true }
        guard let r = try? LAReader(url: url, passwords: []) else { return false }
        return (try? r.next()) != nil
    }

    /// Lists every entry without unpacking data.
    public static func list(_ url: URL, passwords: [String] = [], cancel: CancelToken = CancelToken()) throws -> (ArchiveInfo, [ArchiveItem]) {
        let r = try LAReader(url: url, passwords: passwords)
        var items: [ArchiveItem] = []
        var info: ArchiveInfo?
        while let e = try r.next() {
            if cancel.isCancelled { throw ArchiveError.cancelled }
            if info == nil { info = r.info }
            items.append(ArchiveItem(entry: e, rawName: r.isSingleFile ? ArchiveNaming.rawContentName(of: url) : nil))
            if !r.isSingleFile { r.skipData() }
        }
        return (info ?? r.info, items)
    }

    /// ZIP or 7z by their first bytes: formats with a directory of names and sizes, so listing them is cheap.
    public static func hasCheapListing(_ url: URL) -> (zip: Bool, sevenZip: Bool) {
        guard let h = try? FileHandle(forReadingFrom: url) else { return (false, false) }
        defer { try? h.close() }
        let b = [UInt8]((try? h.read(upToCount: 6)) ?? Data())
        let zip = b.count >= 4 && b[0] == 0x50 && b[1] == 0x4B && (b[2] == 3 || b[2] == 5 || b[2] == 7)
        let sz = b.count >= 6 && b == [0x37, 0x7A, 0xBC, 0xAF, 0x27, 0x1C]
        return (zip, sz)
    }

    /// Total unpacked size from the archive's directory (ZIP, 7z); nil when unknown or too costly to find.
    public static func unpackedSize(_ url: URL, passwords: [String] = []) -> Int64? {
        let c = hasCheapListing(url)
        guard c.zip || c.sevenZip, let (_, items) = try? list(url, passwords: passwords) else { return nil }
        return items.reduce(0) { $0 + ($1.size ?? 0) }
    }

    /// The raw bytes of every name that isn't UTF-8, for choosing a code page (G-A2.29). Cheap for ZIP (central
    /// directory); stops after `limit` names.
    public static func rawNames(_ url: URL, passwords: [String] = [], limit: Int = 2_000) throws -> [Data] {
        let r = try LAReader(url: url, passwords: passwords)
        var out: [Data] = []
        while let e = try r.next(), out.count < limit {
            let item = ArchiveItem(entry: e, rawName: nil)
            if let b = item.rawNameBytes { out.append(b) }
            if !r.isSingleFile { r.skipData() }
        }
        return out
    }

    /// Listing with names decoded in a chosen code page (for the encoding preview).
    public static func names(_ url: URL, encoding: NameEncoding.Candidate, limit: Int = 50) throws -> [String] {
        let r = try LAReader(url: url, passwords: [])
        var out: [String] = []
        while let e = try r.next(), out.count < limit {
            let item = ArchiveItem(entry: e, rawName: nil, encoding: encoding)
            if item.rawNameBytes != nil { out.append(item.path) }
            if !r.isSingleFile { r.skipData() }
        }
        return out
    }

    public struct TestResult: Sendable {
        public var info: ArchiveInfo?
        public var entries: Int
        public var bytes: Int64
        public var problems: [(path: String, message: String)]
        /// Password-protected entries left out on request.
        public var skippedEncrypted = 0
        /// Entries that were read but carry no checksum (tar, cpio, ISO…): readable, but "can't be verified".
        /// Not a failure.
        public var unverifiable = 0
        /// The outer compressed stream (.gz, .xz…) was read to its end and its own check passed.
        public var streamChecked = false
        public var isOK: Bool { problems.isEmpty }
    }

    public enum PasswordCheck: Equatable, Sendable { case correct, wrong, notNeeded }

    /// Whether `password` opens the archive (G-A5.19): it must list it and decode its first encrypted file.
    public static func checkPassword(_ url: URL, password: String) throws -> PasswordCheck {
        let r: LAReader
        do { r = try LAReader(url: url, passwords: [password]) }
        catch ArchiveError.wrongPassword { return .wrong }
        if let sz = r.sz {
            if sz.info.any_encrypted == 0 { return .notNeeded }
            do { try sz.verifyPassword(); return .correct } catch ArchiveError.wrongPassword { return .wrong }
        }
        let chunk = 1 << 16
        let buf = UnsafeMutableRawPointer.allocate(byteCount: chunk, alignment: 16)
        defer { buf.deallocate() }
        while let e = try r.next() {
            let item = ArchiveItem(entry: e, rawName: nil)
            guard item.isEncrypted, item.kind == .file else { r.skipData(); continue }
            while true {
                let n = r.readData(buf, chunk)
                if n == 0 { return .correct }
                if n < 0 {
                    switch r.errorFor(code: Int32(n), firstHeader: false) {
                    case .wrongPassword, .passwordRequired: return .wrong
                    case let other: throw other
                    }
                }
            }
        }
        return .notNeeded
    }

    /// Reads every entry's data and checks it, without writing anything (G-A7.1). With `skipEncrypted`,
    /// password-protected entries are left out and counted (G-A5.22).
    public static func test(_ url: URL, passwords: [String] = [], skipEncrypted: Bool = false, zipFromStart: Bool = false,
                            cancel: CancelToken = CancelToken(), progress: (JobProgress) -> Void = { _ in }) throws -> TestResult {
        let r = try LAReader(url: url, passwords: passwords, zipFromStart: zipFromStart)
        let total = VolumeSet.totalSize(of: url)
        var problems: [(String, String)] = []
        var entries = 0, bytes: Int64 = 0, skippedEncrypted = 0
        var info: ArchiveInfo?
        var seen = Set<String>()
        let chunk = 1 << 16
        let buf = UnsafeMutableRawPointer.allocate(byteCount: chunk, alignment: 16)
        defer { buf.deallocate() }
        while true {
            let e: OpaquePointer?
            do { e = try r.next() } catch let err as ArchiveError {
                if entries == 0 { throw err }
                // A ZIP reader that stops after a damaged entry leaves the rest unchecked: our own scan (the one
                // Repair uses) checks each remaining entry instead, so one damaged item is one error.
                if Repairer.looksLikeZip(url), let scan = try? Repairer.scanZip(url, cancel: cancel) {
                    for l in scan.lost where !seen.contains(l.path) { seen.insert(l.path); entries += 1; problems.append((l.path, l.reason)) }
                    for n in scan.keptNames where !seen.contains(n) { seen.insert(n); entries += 1 }
                } else {
                    problems.append((L("(archive)"), err.message))
                }
                break
            }
            guard let e else { break }
            if info == nil { info = r.info }
            let item = ArchiveItem(entry: e, rawName: r.isSingleFile ? ArchiveNaming.rawContentName(of: url) : nil)
            if skipEncrypted && item.isEncrypted { skippedEncrypted += 1; r.skipData(); continue }
            entries += 1
            seen.insert(item.path); seen.insert(item.path + "/")
            while true {
                if cancel.isCancelled { throw ArchiveError.cancelled }
                let n = r.readData(buf, chunk)
                if n == 0 { break }
                if n < 0 {
                    let err = r.errorFor(code: Int32(n), firstHeader: false)
                    if case .wrongPassword = err { throw err }
                    if case .passwordRequired = err { throw err }
                    problems.append((item.path, DamageText.plain(r.errorString))); break
                }
                bytes += Int64(n)
                progress(JobProgress(currentName: r.withPart(item.path), doneBytes: r.compressedPosition, totalBytes: total, entries: entries, phase: .testing))
            }
        }
        var result = TestResult(info: info, entries: entries, bytes: bytes, problems: problems.map { (path: $0.0, message: $0.1) })
        result.skippedEncrypted = skippedEncrypted
        if r.sz == nil, r.aa?.isAuthenticated != true, !hasChecksums(format: r.format) { result.unverifiable = entries }
        if r.indexMissing { result.problems.insert((path: L("(archive)"), message: DamageText.zipIndexMissing(url.lastPathComponent)), at: 0) }
        // A compressed tar's outer stream (.tar.gz …) is read to its end too, where its own check sits;
        // the tar reader may stop at the end marker before reaching it.
        if result.problems.isEmpty, r.sz == nil, !r.isSingleFile, !r.filterCodes.filter({ $0 != ARCHIVE_FILTER_NONE }).isEmpty {
            if let why = outerStreamProblem(url, cancel: cancel) {
                result.problems.append((path: L("(compressed stream)"), message: why))
            } else {
                result.streamChecked = true
            }
        }
        return result
    }

    /// Formats whose entries carry a checksum of their data.
    static func hasChecksums(format: Int32) -> Bool {
        switch format & ARCHIVE_FORMAT_BASE_MASK {
        case ARCHIVE_FORMAT_ZIP, ARCHIVE_FORMAT_7ZIP, ARCHIVE_FORMAT_RAR, ARCHIVE_FORMAT_RAR_V5, ARCHIVE_FORMAT_LHA, ARCHIVE_FORMAT_CAB,
             ARCHIVE_FORMAT_XAR, ARCHIVE_FORMAT_RAW:
            return true   // RAW: a single compressed file, checked by its filter
        default:
            return false  // tar, cpio, ISO, ar, mtree, warc
        }
    }

    /// Reads the decompressed stream of `url` to its end; the filter checks its trailer. nil when sound.
    static func outerStreamProblem(_ url: URL, cancel: CancelToken) -> String? {
        guard let a = archive_read_new() else { return nil }
        defer { archive_read_free(a) }
        archive_read_support_filter_all(a)
        archive_read_support_format_raw(a)
        guard archive_read_open_filename(a, url.path, 1 << 16) == ARCHIVE_OK else {
            return archive_error_string(a).map { String(cString: $0) } ?? L("The compressed stream can't be read.")
        }
        var e: OpaquePointer?
        guard archive_read_next_header(a, &e) == ARCHIVE_OK else { return nil }
        let chunk = 1 << 18
        let buf = UnsafeMutableRawPointer.allocate(byteCount: chunk, alignment: 16)
        defer { buf.deallocate() }
        while true {
            if cancel.isCancelled { return nil }
            let n = archive_read_data(a, buf, chunk)
            if n == 0 { return nil }
            if n < 0 { return archive_error_string(a).map { String(cString: $0) } ?? L("The compressed stream is damaged.") }
        }
    }
}
