import Foundation
import CLibArchive

/// Writes new archives safely: into a hidden partial file next to the target, renamed into place only when complete
/// (G-A1.41); the archive never includes itself (G-A1.14). Updating an existing archive writes a new one with the
/// kept entries and the new items, then replaces the old one in a single rename.
public final class Creator {
    let fm = FileManager.default
    let staging: StagingRegistry
    let trash: Extractor.Trash

    public init(staging: StagingRegistry, trash: @escaping Extractor.Trash) {
        self.staging = staging
        self.trash = trash
    }

    /// One thing to store: `name` is the path inside the archive.
    struct Item {
        let url: URL
        let rel: String
        var name: String
        let size: Int64
        let modified: Date?
        let isDir: Bool
    }

    /// What to do about a file that can't be read (G-A1.46, G-A10.30). Default: skip it and list it at the end.
    public enum UnreadableAnswer: Sendable { case retry, skip, skipAll, stop }

    // MARK: Creating

    public func create(from inputs: [URL], at requested: URL, options: CreateOptions,
                       cancel: CancelToken = CancelToken(),
                       onUnreadable: (String, String) -> UnreadableAnswer = { _, _ in .skipAll },
                       progress: (JobProgress) -> Void = { _ in }) throws -> CreateResult {
        precondition(!inputs.isEmpty)
        // 1. Effective format and final name.
        var format = options.format
        if format.isSingleFile && !(inputs.count == 1 && !ArchiveNaming.isDirectory(inputs[0])) { format = format.tarVariant }
        var target = requested
        if format != options.format, requested.lastPathComponent.lowercased().hasSuffix("." + options.format.fileExtension) {
            let stem = String(requested.lastPathComponent.dropLast(options.format.fileExtension.count + 1))
            target = requested.deletingLastPathComponent().appendingPathComponent(stem + "." + format.fileExtension)
        }
        let folder = target.deletingLastPathComponent()
        var updating = false
        if fm.fileExists(atPath: target.path) {
            if options.update != nil && format.canUpdate {
                updating = true
            } else if !options.replaceExisting {
                target = folder.appendingPathComponent(ArchiveNaming.unique(target.lastPathComponent, in: folder))
            }
        }
        let originalDate = updating ? (try? target.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate : nil
        let partial = folder.appendingPathComponent(StableIDs.partialPrefix + UUID().uuidString + (format == .dmg ? ".dmg" : format == .aea ? ".aea" : ""))

        // 2. What goes in.
        progress(JobProgress(currentName: target.lastPathComponent, doneBytes: 0, totalBytes: 0, entries: 0, phase: .scanning))
        var skipped: [(String, String)] = []
        var notes: [String] = []
        var items = collect(inputs, options: options, exclude: [target.standardizedFileURL.path, partial.path], skipped: &skipped)
        items = Self.filter(items, options: options)
        Self.name(&items, options: options, singleFile: format.isSingleFile ? ArchiveNaming.rawContentName(of: target) : nil, notes: &notes)
        let total = items.reduce(Int64(0)) { $0 + $1.size }

        staging.add(partial)
        var ok = false
        defer {
            if !ok { Extractor.removeTree(partial, fm: fm) }
            staging.remove(partial)
        }
        var entries = 0
        var sources: [SourceStamp] = []
        var volumeParts = 0
        if format == .sevenZip && SevenZip.usesSDK(options) {
            if options.volumeSize > 0 && updating {
                throw ArchiveError.other(L("A split archive can't be updated; make a new one instead."))
            }
            let r = try writeSevenZip(&items, to: partial, target: target, updating: updating, options: options, cancel: cancel,
                                      onUnreadable: onUnreadable, progress: progress, skipped: &skipped, sources: &sources,
                                      notes: &notes)
            entries = r.entries
            if options.volumeSize > 0 { volumeParts = r.parts }
        } else if format.usesAppleTool {
            try writeWithAppleTool(items, format: format, to: partial, volumeName: ArchiveNaming.baseName(of: target),
                                   options: options, cancel: cancel, skipped: &skipped, progress: progress)
            entries = items.count
            sources = items.filter { !$0.isDir }.map { SourceStamp(url: $0.url, size: $0.size, modified: $0.modified) }
        } else {
            let w = try open(partial, format: format, options: options, name: ArchiveNaming.baseName(of: target))
            defer { archive_write_free(w) }
            var write = Writer(w: w, format: format, options: options, target: target, folder: folder, total: total)
            if updating {
                try write.copyKept(from: target, newItems: &items, mode: options.update ?? .addReplace, cancel: cancel,
                                   progress: progress, notes: &notes)
                write.total += write.done
            }
            try write.add(items, cancel: cancel, onUnreadable: onUnreadable, progress: progress, skipped: &skipped,
                          sources: &sources, notes: &notes)
            entries = write.entries
            if archive_write_close(w) != ARCHIVE_OK {
                let code = archive_errno(w)
                if code == ENOSPC { throw ArchiveError.noSpace(needed: total, available: Extractor.freeSpace(folder)) }
                throw ArchiveError.cannotWrite(path: target.path, reason: laError(w, fallback: EIO))
            }
            if format == .zip, let c = options.comment, !c.isEmpty { try ZipComment.set(c, in: partial) }
        }
        // Split into parts (G-A6.1, G-A6.4): a ZIP becomes name.z01 … name.zip, other formats name.001 ….
        var zipParts: [URL] = []
        if options.volumeSize > 0 && format.canSplit && !(format == .sevenZip && SevenZip.usesSDK(options)) {
            if updating { throw ArchiveError.other(L("A split archive can't be updated; make a new one instead.")) }
            progress(JobProgress(currentName: target.lastPathComponent, doneBytes: total, totalBytes: total, entries: entries, phase: .finishing))
            if format == .zip {
                zipParts = try Splitter.spanZip(partial, size: options.volumeSize, into: folder, stem: partial.lastPathComponent, cancel: cancel)
                for u in zipParts { staging.add(u) }
            } else {
                let parts = try Splitter.split(partial, size: options.volumeSize, into: folder, stem: partial.lastPathComponent, cancel: cancel)
                for u in parts { staging.add(u) }
                unlink(partial.path)
                volumeParts = parts.count
            }
        }
        defer { for u in zipParts { staging.remove(u); if !ok { unlink(u.path) } } }

        // 3. Into place: a new name never replaces anything; an update or a chosen replace is one atomic rename.
        progress(JobProgress(currentName: target.lastPathComponent, doneBytes: total, totalBytes: total, entries: entries, phase: .finishing))
        if zipParts.count > 1 || (zipParts.count == 1 && options.volumeSize > 0 && format == .zip) {
            try placeZipParts(zipParts, to: &target, replace: options.replaceExisting)
        } else if volumeParts > 0 {
            // A split set: name.7z.001, .002 … (G-A6.1). A new set never replaces parts already there.
            try placeParts(volumeParts, from: partial, to: &target, replace: options.replaceExisting)
            for i in 1...volumeParts { staging.remove(SevenZip.partURL(partial.lastPathComponent, in: folder, number: i)) }
        } else if updating || (options.replaceExisting && fm.fileExists(atPath: target.path)) {
            if rename(partial.path, target.path) != 0 { throw ArchiveError.fromErrno(errno, path: target.path, writing: true) }
        } else if renamex_np(partial.path, target.path, UInt32(RENAME_EXCL)) != 0 {
            // Someone created the name meanwhile: take the next free one.
            let alt = folder.appendingPathComponent(ArchiveNaming.unique(target.lastPathComponent, in: folder))
            if rename(partial.path, alt.path) != 0 { throw ArchiveError.fromErrno(errno, path: alt.path, writing: true) }
            target = alt
        }
        ok = true
        // The archive file's own date (G-A1.50).
        var date: Date?
        switch options.archiveDate {
        case .now: break
        case .latestFile: date = (items.filter { !$0.isDir }.compactMap(\.modified).max() ?? items.compactMap(\.modified).max())
        case .original: date = originalDate
        }
        if let date { try? fm.setAttributes([.modificationDate: date], ofItemAtPath: target.path) }
        let size = (try? target.resourceValues(forKeys: [.fileSizeKey]).fileSize).map { Int64($0) } ?? 0
        var result = CreateResult(archive: target, format: format, entries: entries, sourceBytes: total, archiveBytes: size,
                                  skipped: skipped.map { (path: $0.0, reason: $0.1) })
        result.notes = notes
        result.sources = sources
        result.updated = updating
        return result
    }

    /// Moves the parts of a new split archive into place as target.001, .002 …; `target` becomes the first part.
    func placeParts(_ count: Int, from partial: URL, to target: inout URL, replace: Bool) throws {
        let folder = target.deletingLastPathComponent()
        var stem = target.lastPathComponent
        let exists = { (s: String) in (1...count).contains { self.fm.fileExists(atPath: SevenZip.partURL(s, in: folder, number: $0).path) }
            || self.fm.fileExists(atPath: SevenZip.partURL(s, in: folder, number: count + 1).path) }
        if !replace && exists(stem) {
            var n = 2
            let (base, ext) = ArchiveNaming.split(stem)
            func named(_ n: Int) -> String { ext.isEmpty ? "\(base) \(n)" : "\(base) \(n).\(ext)" }
            while exists(named(n)) { n += 1 }
            stem = named(n)
        }
        let pfolder = partial.deletingLastPathComponent(), pstem = partial.lastPathComponent
        for i in 1...count {
            let from = SevenZip.partURL(pstem, in: pfolder, number: i), to = SevenZip.partURL(stem, in: folder, number: i)
            if rename(from.path, to.path) != 0 { throw ArchiveError.fromErrno(errno, path: to.path, writing: true) }
        }
        // Later parts of an older, longer set with the same name would join the new set when it's opened.
        var extra = count + 1
        while replace, fm.fileExists(atPath: SevenZip.partURL(stem, in: folder, number: extra).path) {
            try? trash(SevenZip.partURL(stem, in: folder, number: extra))
            extra += 1
        }
        target = SevenZip.partURL(stem, in: folder, number: 1)
    }

    /// Moves a new spanned ZIP into place as name.z01 … name.zip; `target` becomes the `.zip`. A new set never
    /// replaces parts already there unless replacing was chosen; then later parts of an older, longer set go too.
    func placeZipParts(_ parts: [URL], to target: inout URL, replace: Bool) throws {
        let folder = target.deletingLastPathComponent()
        var stem = (target.lastPathComponent as NSString).deletingPathExtension
        let n = parts.count
        func names(_ s: String) -> [String] { (1..<max(1, n)).map { s + String(format: ".z%02d", $0) } + [s + ".zip"] }
        let taken = { (s: String) in names(s).contains { self.fm.fileExists(atPath: folder.path + "/" + $0) } }
        if !replace && taken(stem) {
            var k = 2
            while taken("\(stem) \(k)") { k += 1 }
            stem = "\(stem) \(k)"
        }
        for (u, name) in zip(parts, names(stem)) {
            if rename(u.path, folder.path + "/" + name) != 0 { throw ArchiveError.fromErrno(errno, path: folder.path + "/" + name, writing: true) }
        }
        var extra = n
        while replace, fm.fileExists(atPath: folder.path + "/" + stem + String(format: ".z%02d", extra)) {
            try? trash(URL(fileURLWithPath: folder.path + "/" + stem + String(format: ".z%02d", extra)))
            extra += 1
        }
        target = URL(fileURLWithPath: folder.path + "/" + stem + ".zip")
    }

    // MARK: libarchive writer

    func open(_ partial: URL, format: CreateFormat, options: CreateOptions, name: String) throws -> OpaquePointer {
        LibArchiveLocale.ensure()
        guard let w = archive_write_new() else { throw ArchiveError.other(L("Out of memory.")) }
        do {
            try configure(w, format: format, options: options, name: name)
            if archive_write_open_filename(w, partial.path) != ARCHIVE_OK {
                throw ArchiveError.fromErrno(archive_errno(w) == 0 ? EACCES : archive_errno(w), path: partial.deletingLastPathComponent().path, writing: true)
            }
        } catch {
            archive_write_free(w)
            throw error
        }
        return w
    }

    static func zipMethodName(_ m: CreateMethod) -> String {
        switch m {
        case .store: return "store"
        case .bzip2: return "bzip2"
        case .lzma, .lzma2: return "lzma"
        case .xz: return "xz"
        case .zstd: return "zstd"
        case .deflate, .ppmd: return "deflate"
        }
    }

    /// Changes the ZIP method between entries (format options are only accepted before the archive opens).
    static func setZipCompression(_ w: OpaquePointer, _ m: CreateMethod) -> Int32 {
        switch m {
        case .store: return archive_write_zip_set_compression_store(w)
        case .bzip2: return archive_write_zip_set_compression_bzip2(w)
        case .lzma, .lzma2: return archive_write_zip_set_compression_lzma(w)
        case .xz: return archive_write_zip_set_compression_xz(w)
        case .zstd: return archive_write_zip_set_compression_zstd(w)
        case .deflate, .ppmd: return archive_write_zip_set_compression_deflate(w)
        }
    }

    static func sevenZipMethodName(_ m: CreateMethod) -> String {
        switch m {
        case .store: return "copy"
        case .lzma: return "lzma1"
        case .lzma2, .xz: return "lzma2"
        case .ppmd: return "ppmd"
        case .bzip2: return "bzip2"
        case .deflate: return "deflate"
        case .zstd: return "zstd"
        }
    }

    private func configure(_ w: OpaquePointer, format: CreateFormat, options: CreateOptions, name: String) throws {
        let lv = options.level
        let threads = options.threads > 0 ? options.threads : max(1, ProcessInfo.processInfo.activeProcessorCount - 1)
        let method = options.effectiveMethod
        var opts: [String] = []
        switch format {
        case .zip:
            archive_write_set_format_zip(w)
            let m = method ?? .deflate
            opts.append("zip:compression=" + Self.zipMethodName(m))
            if m != .store { opts.append("zip:compression-level=\(lv.zipLevel)") }
            opts.append("zip:hdrcharset=" + (options.zipNameEncoding ?? "UTF-8"))
            if options.password != nil { opts.append("zip:encryption=" + options.zipEncryption.libarchiveName) }
        case .sevenZip:
            archive_write_set_format_7zip(w)
            let m = method ?? .lzma2
            opts.append("7zip:compression=" + Self.sevenZipMethodName(m))
            if m != .store { opts.append("7zip:compression-level=\(lv.sevenZipLevel)") }
            opts.append("7zip:threads=\(threads)")
        case .tar, .tarGz, .tarBz2, .tarXz, .tarZst, .tarLz4, .tarLz:
            archive_write_set_format_pax_restricted(w)
        case .gz, .bz2, .xz, .zst:
            archive_write_set_format_raw(w)
        case .cpgz:
            archive_write_set_format_cpio(w)
        case .iso:
            archive_write_set_format_iso9660(w)
            let vol = String(name.uppercased().map { $0.isASCII && ($0.isLetter || $0.isNumber) ? $0 : "_" }.prefix(32))
            opts.append("iso9660:volume-id=" + (vol.isEmpty ? "ARCHIVE" : vol))
        case .aar, .dmg, .aea:
            throw ArchiveError.other(L("This format is made by Apple's tools."))
        }
        switch format {
        case .tarGz, .gz, .cpgz: archive_write_add_filter_gzip(w); opts.append("gzip:compression-level=\(lv.gzipLevel)")
        case .tarBz2, .bz2: archive_write_add_filter_bzip2(w); opts.append("bzip2:compression-level=\(lv.gzipLevel)")
        case .tarXz, .xz: archive_write_add_filter_xz(w); opts += ["xz:compression-level=\(lv.xzLevel)", "xz:threads=\(threads)"]
        case .tarZst, .zst: archive_write_add_filter_zstd(w); opts += ["zstd:compression-level=\(lv.zstdLevel)", "zstd:threads=\(threads)"]
        case .tarLz4: archive_write_add_filter_lz4(w); opts.append("lz4:compression-level=\(lv.lz4Level)")
        case .tarLz: archive_write_add_filter_lzip(w); opts.append("lzip:compression-level=\(lv.xzLevel)")
        default: break
        }
        if !opts.isEmpty, archive_write_set_options(w, opts.joined(separator: ",")) < ARCHIVE_WARN {
            throw ArchiveError.other(laError(w, fallback: EINVAL))
        }
        if let p = options.password, format == .zip { archive_write_set_passphrase(w, p) }
        archive_write_set_bytes_in_last_block(w, 1)
    }

    /// The writing loop: kept entries of an archive being updated, then the new items.
    struct Writer {
        let w: OpaquePointer
        let format: CreateFormat
        let options: CreateOptions
        let target: URL
        let folder: URL
        var total: Int64
        var done: Int64 = 0
        var entries = 0
        private var zipStoring = false
        private let scratch = FileManager.default.temporaryDirectory.appendingPathComponent("archiver-md-" + UUID().uuidString, isDirectory: true)

        init(w: OpaquePointer, format: CreateFormat, options: CreateOptions, target: URL, folder: URL, total: Int64) {
            self.w = w; self.format = format; self.options = options; self.target = target; self.folder = folder; self.total = total
            zipStoring = options.effectiveMethod == .store
        }

        func writeError() -> ArchiveError {
            let code = archive_errno(w)
            if code == ENOSPC { return .noSpace(needed: total - done, available: Extractor.freeSpace(folder)) }
            return .cannotWrite(path: target.path, reason: laError(w, fallback: EIO))
        }

        /// Copies the entries of the archive being updated that stay (G-A1.38), and drops new items the mode says
        /// to leave out.
        mutating func copyKept(from old: URL, newItems: inout [Creator.Item], mode: CreateUpdateMode, cancel: CancelToken,
                               progress: (JobProgress) -> Void, notes: inout [String]) throws {
            let reader = try LAReader(url: old, passwords: options.password.map { [$0] } ?? [])
            let oldSize = (try? old.resourceValues(forKeys: [.fileSizeKey]).fileSize).map { Int64($0) } ?? 0
            var byName: [String: Int] = [:]
            for (i, it) in newItems.enumerated() { byName[it.name] = i }
            var drop = Set<Int>()
            var oldNames = Set<String>()
            var kept = 0, removed = 0
            let buf = UnsafeMutableRawPointer.allocate(byteCount: 1 << 20, alignment: 16)
            defer { buf.deallocate() }
            while let e = try reader.next() {
                if cancel.isCancelled { throw ArchiveError.cancelled }
                let raw = archive_entry_pathname_utf8(e).map { String(cString: $0) } ?? archive_entry_pathname(e).map { String(cString: $0) } ?? ""
                let name = raw.hasSuffix("/") ? String(raw.dropLast()) : raw
                oldNames.insert(name)
                let oldDate = archive_entry_mtime_is_set(e) != 0 ? Date(timeIntervalSince1970: TimeInterval(archive_entry_mtime(e))) : nil
                let keepOld = Creator.keepsOld(name: name, oldDate: oldDate, byName: byName, newItems: newItems, mode: mode,
                                               drop: &drop, removed: &removed)
                guard keepOld else { reader.skipData(); continue }
                if archive_write_header(w, e) < ARCHIVE_WARN { throw writeError() }
                while true {
                    let n = reader.readData(buf, 1 << 20)
                    if n == 0 { break }
                    if n < 0 { throw reader.errorFor(code: Int32(n), firstHeader: false) }
                    if archive_write_data(w, buf, n) < 0 { throw writeError() }
                }
                done = reader.compressedPosition
                progress(JobProgress(currentName: name, doneBytes: done, totalBytes: total + oldSize, entries: entries, phase: .compressing))
                kept += 1
                entries += 1
            }
            if mode == .freshen {
                for (i, it) in newItems.enumerated() where !oldNames.contains(it.name) { drop.insert(i) }
            }
            newItems = newItems.enumerated().filter { !drop.contains($0.offset) }.map(\.element)
            if kept > 0 { notes.append(kept == 1 ? L("Kept 1 item that was already in the archive.") : L("Kept %d items that were already in the archive.", kept)) }
            if removed > 0 { notes.append(removed == 1 ? L("Removed 1 item that is no longer on disk.") : L("Removed %d items that are no longer on disk.", removed)) }
            done = oldSize
        }

        mutating func add(_ items: [Creator.Item], cancel: CancelToken, onUnreadable: (String, String) -> UnreadableAnswer,
                          progress: (JobProgress) -> Void, skipped: inout [(String, String)], sources: inout [SourceStamp],
                          notes: inout [String]) throws {
            guard let disk = archive_read_disk_new() else { throw ArchiveError.other(L("Out of memory.")) }
            defer { archive_read_free(disk); rmdir(scratch.path) }   // its files are removed one by one as they're read
            // Extended attributes travel as Mac metadata ("._" entries) below, never as pax headers: one way only.
            archive_read_disk_set_behavior(disk, Int32(ARCHIVE_READDISK_NO_ACL | ARCHIVE_READDISK_NO_FFLAGS | ARCHIVE_READDISK_NO_XATTR))
            archive_read_disk_set_symlink_physical(disk)
            if !options.storeLinksAsLinks { archive_read_disk_set_symlink_logical(disk) }
            let metadata = options.macMetadata.applies(to: format)
            if options.macMetadata == .include && !format.keepsMacMetadata {
                notes.append(L("%@ can't keep Mac metadata (Finder info, tags, extended attributes); it was left out.", format.displayName))
            }

            let resolver = format.isTar ? archive_entry_linkresolver_new() : nil
            if let resolver { archive_entry_linkresolver_set_strategy(resolver, archive_format(w)) }
            defer { if let resolver { archive_entry_linkresolver_free(resolver) } }

            var skipAllUnreadable = false
            let chunk = 1 << 20
            let buf = UnsafeMutableRawPointer.allocate(byteCount: chunk, alignment: 16)
            defer { buf.deallocate() }
            for item in items {
                if cancel.isCancelled { throw ArchiveError.cancelled }
                // Open a regular file before anything else, so an unreadable file is skipped (or retried, or stops
                // the job) rather than stored empty (G-A1.46, G-A10.30).
                var st = stat()
                let found = options.storeLinksAsLinks ? lstat(item.url.path, &st) : stat(item.url.path, &st)
                let regular = found == 0 && (st.st_mode & S_IFMT) == S_IFREG
                var fd: Int32 = -1
                if regular {
                    while true {
                        fd = Darwin.open(item.url.path, O_RDONLY)
                        if fd >= 0 { break }
                        let why = String(cString: strerror(errno))
                        let answer = skipAllUnreadable ? .skip : onUnreadable(item.rel, why)
                        switch answer {
                        case .retry: continue
                        case .skip: break
                        case .skipAll: skipAllUnreadable = true
                        case .stop: throw ArchiveError.cancelled
                        }
                        skipped.append((item.rel, why))
                        break
                    }
                    if fd < 0 { continue }
                }
                defer { if fd >= 0 { close(fd) } }
                guard let e = archive_entry_new() else { continue }
                defer { archive_entry_free(e) }
                archive_entry_copy_sourcepath(e, item.url.path)
                if archive_read_disk_entry_from_file(disk, e, fd, nil) != ARCHIVE_OK {
                    skipped.append((item.rel, laError(disk, fallback: EIO))); continue
                }
                if fd >= 0 { lseek(fd, 0, SEEK_SET) }
                archive_entry_set_pathname_utf8(e, item.name)
                archive_entry_set_uname(e, nil); archive_entry_set_gname(e, nil)
                // Times (G-A1.49): modification always; creation and last-opened when chosen; never the status time.
                archive_entry_unset_ctime(e)
                if !options.storeCreationTime { archive_entry_unset_birthtime(e) }
                if !options.storeAccessTime { archive_entry_unset_atime(e) }
                var appleDouble: Data?
                if metadata, let blob = MacMetadata.appleDouble(for: item.url.path, scratch: scratch) {
                    if format.isTar {
                        blob.withUnsafeBytes { archive_entry_copy_mac_metadata(e, $0.baseAddress, blob.count) }
                    } else {
                        appleDouble = blob
                    }
                }
                var out: OpaquePointer? = e, spare: OpaquePointer?
                if let resolver { archive_entry_linkify(resolver, &out, &spare) }
                guard let entry = out else { continue }
                // Only a plain file carries data; a hard link stored as a link doesn't.
                let isFile = (UInt32(archive_entry_mode(entry)) & EntryMode.typeMask) == EntryMode.file && archive_entry_hardlink(entry) == nil
                if !isFile, fd >= 0 { close(fd); fd = -1 }
                if isFile { pickZipMethod(for: item.name) }
                if archive_write_header(w, entry) < ARCHIVE_WARN { throw writeError() }
                if fd >= 0 {
                    while true {
                        if cancel.isCancelled { throw ArchiveError.cancelled }
                        let n = read(fd, buf, chunk)
                        if n < 0 { throw ArchiveError.fromErrno(errno, path: item.url.path, writing: false) }
                        if n == 0 { break }
                        if archive_write_data(w, buf, n) < 0 { throw writeError() }
                        done += Int64(n)
                        progress(JobProgress(currentName: item.rel, doneBytes: done, totalBytes: total, entries: entries, phase: .compressing))
                    }
                    sources.append(SourceStamp(url: item.url, size: item.size, modified: item.modified))
                }
                entries += 1
                if let spare { _ = archive_write_header(w, spare) }
                if let ad = appleDouble { try writeAppleDouble(ad, for: item.name) }
            }
        }

        /// ZIP: already-compressed files are stored as they are (G-A1.34). Called before each file's header.
        mutating func pickZipMethod(for name: String) {
            guard format == .zip, let m = options.effectiveMethod, m != .store else { return }
            let store = NameMask.matches((name as NSString).lastPathComponent, masks: options.storeMasks)
            if store != zipStoring {
                _ = Creator.setZipCompression(w, store ? .store : m)
                zipStoring = store
            }
        }

        /// ZIP keeps Mac metadata in "__MACOSX/<folder>/._<name>", as Finder's Compress does (G-A1.52).
        func writeAppleDouble(_ blob: Data, for name: String) throws {
            guard let e = archive_entry_new() else { return }
            defer { archive_entry_free(e) }
            let dir = (name as NSString).deletingLastPathComponent
            let leaf = (name as NSString).lastPathComponent
            archive_entry_set_pathname_utf8(e, "__MACOSX/" + (dir.isEmpty ? "" : dir + "/") + "._" + leaf)
            archive_entry_set_filetype(e, UInt32(EntryMode.file))
            archive_entry_set_perm(e, 0o644)
            archive_entry_set_size(e, la_int64_t(blob.count))
            archive_entry_set_mtime(e, time(nil), 0)
            if archive_write_header(w, e) < ARCHIVE_WARN { throw writeError() }
            let n = blob.withUnsafeBytes { archive_write_data(w, $0.baseAddress, blob.count) }
            if n < 0 { throw writeError() }
        }
    }

    // MARK: Choosing what goes in

    /// Walks the inputs: folders recursively, junk and excluded names left out (exclusions prune whole folders), the
    /// archive itself and its partial file never included.
    func collect(_ inputs: [URL], options: CreateOptions, exclude: Set<String>, skipped: inout [(String, String)]) -> [Item] {
        var items: [Item] = []
        func walk(_ url: URL, rel: String) {
            let name = url.lastPathComponent
            if options.excludeJunk && JunkFiles.isJunk(name) { return }
            if exclude.contains(url.standardizedFileURL.path) || name.hasPrefix(StableIDs.partialPrefix)
                || name.hasPrefix(StableIDs.stagingPrefix) { return }
            if !rel.isEmpty, NameMask.matches(name, masks: options.excludeMasks) || NameMask.matches(rel, masks: options.excludeMasks.filter { $0.contains("/") }) { return }
            var st = stat()
            if lstat(url.path, &st) != 0 { skipped.append((rel, String(cString: strerror(errno)))); return }
            let isDir = (st.st_mode & S_IFMT) == S_IFDIR
            let isLinkToDir = (st.st_mode & S_IFMT) == S_IFLNK && !options.storeLinksAsLinks && ArchiveNaming.isDirectory(url)
            let size = (st.st_mode & S_IFMT) == S_IFREG ? Int64(st.st_size) : 0
            let modified = Date(timeIntervalSince1970: TimeInterval(st.st_mtimespec.tv_sec) + TimeInterval(st.st_mtimespec.tv_nsec) / 1e9)
            if !rel.isEmpty { items.append(Item(url: url, rel: rel, name: rel, size: size, modified: modified, isDir: isDir || isLinkToDir)) }
            guard isDir || isLinkToDir else { return }
            do {
                for child in try fm.contentsOfDirectory(atPath: url.path).sorted() {
                    walk(URL(fileURLWithPath: url.path + "/" + child), rel: rel.isEmpty ? child : rel + "/" + child)
                }
            } catch {
                skipped.append((rel.isEmpty ? name : rel, (error as NSError).localizedFailureReason ?? error.localizedDescription))
            }
        }
        if options.contentsOnly, inputs.count == 1, ArchiveNaming.isDirectory(inputs[0]) {
            walk(inputs[0], rel: "")
        } else {
            for u in inputs { walk(u, rel: u.lastPathComponent) }
        }
        return items
    }

    /// Include masks and the time filter pick files; folders stay only around picked files (G-A1.43, G-A1.44).
    static func filter(_ items: [Item], options: CreateOptions) -> [Item] {
        let picking = !options.includeMasks.isEmpty || options.newerThan != nil || options.olderThan != nil
        guard picking else { return items }
        func picked(_ i: Item) -> Bool {
            if !options.includeMasks.isEmpty, !NameMask.matches((i.rel as NSString).lastPathComponent, masks: options.includeMasks) { return false }
            if let d = options.newerThan, (i.modified ?? .distantPast) < d { return false }
            if let d = options.olderThan, (i.modified ?? .distantFuture) > d { return false }
            return true
        }
        let files = items.filter { !$0.isDir && picked($0) }
        var folders = Set<String>()
        for f in files {
            var p = (f.rel as NSString).deletingLastPathComponent
            while !p.isEmpty { folders.insert(p); p = (p as NSString).deletingLastPathComponent }
        }
        return items.filter { $0.isDir ? folders.contains($0.rel) : picked($0) }
    }

    /// Names stored in the archive: path mode, composed Unicode, Windows-safe names; flat mode renames clashes
    /// (G-A1.42, G-A9.30, G-A12.6).
    static func name(_ items: inout [Item], options: CreateOptions, singleFile: String?, notes: inout [String]) {
        if let singleFile {
            for i in items.indices { items[i].name = singleFile }
            return
        }
        if options.pathMode == .none { items.removeAll { $0.isDir } }
        var used = Set<String>()
        var renamed = 0
        for i in items.indices {
            var n: String
            switch options.pathMode {
            case .relative: n = items[i].rel
            case .full: n = String(items[i].url.path.drop { $0 == "/" })
            case .none: n = items[i].url.lastPathComponent
            }
            if options.normalizeNFC { n = n.precomposedStringWithCanonicalMapping }
            if options.windowsSafeNames { n = WindowsNames.safePath(n) }
            if options.pathMode == .none || options.windowsSafeNames {
                var candidate = n, k = 2
                let stem = (n as NSString).deletingPathExtension, ext = (n as NSString).pathExtension
                while used.contains(candidate.lowercased()) {
                    candidate = stem + " \(k)" + (ext.isEmpty ? "" : "." + ext); k += 1
                }
                if candidate != n { renamed += 1 }
                n = candidate
            }
            used.insert(n.lowercased())
            items[i].name = n
        }
        if renamed > 0 { notes.append(renamed == 1 ? L("1 item had the same name as another and was stored as “name 2”.") : L("%d items had the same name and were stored as “name 2”, “name 3”…", renamed)) }
    }

    // MARK: Apple Archive and disk images

    /// .aar through `aa` and .dmg through `hdiutil`, from a staging folder of clones (cheap on APFS) so the same
    /// filters apply; the download flag is removed from the clones.
    private func writeWithAppleTool(_ items: [Item], format: CreateFormat, to partial: URL, volumeName: String, options: CreateOptions,
                                    cancel: CancelToken, skipped: inout [(String, String)], progress: (JobProgress) -> Void) throws {
        let stage = partial.deletingLastPathComponent().appendingPathComponent(StableIDs.stagingPrefix + UUID().uuidString, isDirectory: true)
        staging.add(stage)
        defer { Extractor.removeTree(stage, fm: fm); staging.remove(stage) }
        guard mkdir(stage.path, 0o755) == 0 else { throw ArchiveError.fromErrno(errno, path: stage.path, writing: true) }
        let keepMetadata = options.macMetadata != .leaveOut
        for item in items {
            if cancel.isCancelled { throw ArchiveError.cancelled }
            let dst = stage.path + "/" + item.name
            let parent = (dst as NSString).deletingLastPathComponent
            try? fm.createDirectory(atPath: parent, withIntermediateDirectories: true)
            if item.isDir {
                if mkdir(dst, 0o755) != 0 && errno != EEXIST { skipped.append((item.rel, String(cString: strerror(errno)))) }
                continue
            }
            if copyfile(item.url.path, dst, nil, copyfile_flags_t(COPYFILE_CLONE | COPYFILE_NOFOLLOW)) != 0 {
                skipped.append((item.rel, String(cString: strerror(errno))))
                continue
            }
            removexattr(dst, Quarantine.name, XATTR_NOFOLLOW)
            if !keepMetadata { MacMetadata.strip(dst) }
        }
        progress(JobProgress(currentName: partial.lastPathComponent, doneBytes: 0, totalBytes: 0, entries: items.count, phase: .compressing))
        // Passwords reach the tools on their standard input, never as arguments (G-A5.26).
        let password = (options.password ?? "").isEmpty ? nil : options.password
        if format == .aea && (password?.utf8.count ?? 0) < format.minimumPasswordBytes {
            throw ArchiveError.other(L("An .aea archive needs a password of at least %d characters.", format.minimumPasswordBytes))
        }
        switch format {
        case .aar, .aea:
            let algorithm = options.level == .store ? "raw" : (options.level.rawValue >= CompressionLevel.maximum.rawValue ? "lzma" : "lzfse")
            let plain = format == .aar ? partial : stage.appendingPathComponent("archive.aar")
            let source = format == .aar ? stage : stage.appendingPathComponent("items", isDirectory: true)
            if format == .aea {
                // The items go one level down, so the plain archive beside them isn't part of itself.
                guard mkdir(source.path, 0o755) == 0 else { throw ArchiveError.fromErrno(errno, path: source.path, writing: true) }
                for name in (try? fm.contentsOfDirectory(atPath: stage.path)) ?? [] where name != "items" {
                    _ = rename(stage.appendingPathComponent(name).path, source.appendingPathComponent(name).path)
                }
            }
            try Self.run("/usr/bin/aa", ["archive", "-d", source.path, "-o", plain.path, "-a", algorithm], cancel: cancel)
            if format == .aea, let password {
                if cancel.isCancelled { throw ArchiveError.cancelled }
                try AppleEncrypted.encrypt(plain, to: partial, password: password)
            }
        default:
            let kind = options.level == .store ? "UDRO" : (options.level.rawValue >= CompressionLevel.maximum.rawValue ? "ULMO" : "UDZO")
            var args = ["create", "-quiet", "-srcfolder", stage.path, "-volname", volumeName, "-format", kind, "-ov"]
            if password != nil { args += ["-encryption", "AES-256", "-stdinpass"] }
            try Self.run("/usr/bin/hdiutil", args + [partial.path], cancel: cancel,
                         input: password.map { Data($0.utf8) + Data([0]) })
        }
    }

    static func run(_ tool: String, _ args: [String], cancel: CancelToken, input: Data? = nil) throws {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: tool)
        p.arguments = args
        let err = Pipe()
        p.standardError = err
        p.standardOutput = FileHandle.nullDevice
        let inPipe = input.map { _ in Pipe() }
        if let inPipe { p.standardInput = inPipe }
        try p.run()
        if let inPipe, let input {
            inPipe.fileHandleForWriting.write(input)
            try? inPipe.fileHandleForWriting.close()
        }
        while p.isRunning {
            if cancel.isCancelled { p.terminate(); p.waitUntilExit(); throw ArchiveError.cancelled }
            usleep(50_000)
        }
        if p.terminationStatus != 0 {
            let text = String(data: err.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            throw ArchiveError.other(text.isEmpty ? L("%@ failed (status %d).", (tool as NSString).lastPathComponent, p.terminationStatus) : text)
        }
    }

    // MARK: Estimate (G-A3.33)

    public struct Estimate: Sendable {
        public var files: Int
        public var folders: Int
        public var bytes: Int64
        /// Expected archive size, from compressing a sample; nil when it can't be told.
        public var estimated: Int64?
    }

    /// Counts the items and compresses a sample (up to 8 MB, a slice of each file) with the chosen method.
    public func estimate(_ inputs: [URL], options: CreateOptions, sampleLimit: Int = 8 << 20) -> Estimate {
        var skipped: [(String, String)] = []
        let items = Self.filter(collect(inputs, options: options, exclude: [], skipped: &skipped), options: options)
        let files = items.filter { !$0.isDir }
        let total = files.reduce(Int64(0)) { $0 + $1.size }
        var est = Estimate(files: files.count, folders: items.count - files.count, bytes: total, estimated: nil)
        if options.level == .store || options.effectiveMethod == .store || total == 0 { est.estimated = total; return est }
        let stored = options.format == .zip ? files.filter { NameMask.matches($0.url.lastPathComponent, masks: options.storeMasks) } : []
        let storedSet = Set(stored.map(\.url))
        let storedBytes = stored.reduce(Int64(0)) { $0 + $1.size }
        let packable = files.filter { !storedSet.contains($0.url) }
        let perFile = max(64 << 10, sampleLimit / max(1, packable.count))
        var sample = Data()
        var sampledFrom: Int64 = 0
        for f in packable where sample.count < sampleLimit {
            guard let h = try? FileHandle(forReadingFrom: f.url) else { continue }
            let d = (try? h.read(upToCount: min(perFile, sampleLimit - sample.count))) ?? Data()
            try? h.close()
            sample.append(d)
            sampledFrom += Int64(d.count)
        }
        guard sampledFrom > 0, let packed = Self.compressedSize(sample, options: options) else { est.estimated = total; return est }
        let ratio = Double(packed) / Double(sampledFrom)
        est.estimated = storedBytes + Int64(Double(total - storedBytes) * min(1.05, ratio))
        return est
    }

    /// Size of `data` compressed with the stream filter closest to the chosen method.
    static func compressedSize(_ data: Data, options: CreateOptions) -> Int64? {
        guard let w = archive_write_new() else { return nil }
        defer { archive_write_free(w) }
        archive_write_set_format_raw(w)
        let lv = options.level
        let m = options.effectiveMethod
        switch (options.format, m) {
        case (_, .some(.zstd)), (.tarZst, _), (.zst, _):
            archive_write_add_filter_zstd(w); archive_write_set_options(w, "zstd:compression-level=\(lv.zstdLevel)")
        case (_, .some(.bzip2)), (.tarBz2, _), (.bz2, _):
            archive_write_add_filter_bzip2(w)
        case (_, .some(.lzma)), (_, .some(.lzma2)), (_, .some(.xz)), (_, .some(.ppmd)), (.tarXz, _), (.xz, _), (.tarLz, _):
            archive_write_add_filter_xz(w); archive_write_set_options(w, "xz:compression-level=\(lv.xzLevel)")
        case (.tarLz4, _):
            archive_write_add_filter_lz4(w)
        default:
            archive_write_add_filter_gzip(w); archive_write_set_options(w, "gzip:compression-level=\(lv.gzipLevel)")
        }
        archive_write_set_bytes_in_last_block(w, 1)
        let cap = data.count + data.count / 8 + (1 << 16)
        let out = UnsafeMutableRawPointer.allocate(byteCount: cap, alignment: 16)
        defer { out.deallocate() }
        var used = 0
        guard archive_write_open_memory(w, out, cap, &used) == ARCHIVE_OK, let e = archive_entry_new() else { return nil }
        defer { archive_entry_free(e) }
        archive_entry_set_pathname(e, "sample")
        archive_entry_set_filetype(e, UInt32(EntryMode.file))
        archive_entry_set_size(e, la_int64_t(data.count))
        guard archive_write_header(w, e) == ARCHIVE_OK else { return nil }
        _ = data.withUnsafeBytes { archive_write_data(w, $0.baseAddress, data.count) }
        guard archive_write_close(w) == ARCHIVE_OK else { return nil }
        return Int64(used)
    }
}

/// Mac metadata of one item as an AppleDouble blob, built by macOS's own `copyfile` from the item's extended
/// attributes, without the download flag (G-A1.52).
enum MacMetadata {
    static func names(_ path: String) -> [String] {
        let n = listxattr(path, nil, 0, XATTR_NOFOLLOW)
        guard n > 0 else { return [] }
        var buf = [CChar](repeating: 0, count: n)
        guard listxattr(path, &buf, n, XATTR_NOFOLLOW) == n else { return [] }
        return buf.split(separator: 0).map { String(cString: Array($0) + [0]) }
    }

    static func appleDouble(for path: String, scratch: URL) -> Data? {
        let keep = names(path).filter { $0 != Quarantine.name }
        guard !keep.isEmpty else { return nil }
        try? FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        let tmp = scratch.appendingPathComponent(UUID().uuidString).path
        let ad = tmp + ".ad"
        defer { unlink(tmp); unlink(ad) }
        let fd = Darwin.open(tmp, O_CREAT | O_WRONLY, 0o600)
        guard fd >= 0 else { return nil }
        close(fd)
        for name in keep {
            let len = getxattr(path, name, nil, 0, 0, XATTR_NOFOLLOW)
            guard len >= 0 else { continue }
            var data = [UInt8](repeating: 0, count: max(1, len))
            let got = getxattr(path, name, &data, len, 0, XATTR_NOFOLLOW)
            guard got >= 0 else { continue }
            setxattr(tmp, name, data, got, 0, 0)
        }
        guard copyfile(tmp, ad, nil, copyfile_flags_t(COPYFILE_PACK | COPYFILE_XATTR | COPYFILE_NOFOLLOW)) == 0 else { return nil }
        return FileManager.default.contents(atPath: ad)
    }

    /// Removes every extended attribute (a staged copy that should carry no Mac metadata).
    static func strip(_ path: String) {
        for n in names(path) { removexattr(path, n, XATTR_NOFOLLOW) }
    }
}

/// The ZIP archive comment (G-A1.63): written into the end record after libarchive closes the archive.
public enum ZipComment {
    public static func set(_ comment: String, in url: URL) throws {
        var bytes = Array(comment.utf8.prefix(65_535))
        while !bytes.isEmpty, String(bytes: bytes, encoding: .utf8) == nil { bytes.removeLast() }
        let h = try FileHandle(forUpdating: url)
        defer { try? h.close() }
        let end = try h.seekToEnd()
        guard end >= 22 else { throw ArchiveError.other(L("The ZIP end record is missing.")) }
        try h.seek(toOffset: end - 22)
        let tail = [UInt8](try h.read(upToCount: 22) ?? Data())
        guard tail.count == 22, tail[0] == 0x50, tail[1] == 0x4b, tail[2] == 0x05, tail[3] == 0x06,
              tail[20] == 0, tail[21] == 0 else { throw ArchiveError.other(L("The ZIP end record is missing.")) }
        try h.seek(toOffset: end - 2)
        h.write(Data([UInt8(bytes.count & 0xff), UInt8(bytes.count >> 8)]))
        h.write(Data(bytes))
    }

    /// Sets, changes or removes ("") the comment of an existing ZIP (G-A4.24, G-A12.8), in a copy that replaces the
    /// archive in one rename, so a failure leaves the original as it was.
    public static func replace(_ comment: String, in url: URL) throws {
        guard let end = endRecordOffset(url) else { throw ArchiveError.other(L("The ZIP end record is missing.")) }
        let folder = url.deletingLastPathComponent()
        let partial = folder.appendingPathComponent(StableIDs.partialPrefix + UUID().uuidString)
        if clonefile(url.path, partial.path, 0) != 0,
           copyfile(url.path, partial.path, nil, copyfile_flags_t(COPYFILE_ALL)) != 0 {
            throw ArchiveError.fromErrno(errno, path: folder.path, writing: true)
        }
        var ok = false
        defer { if !ok { unlink(partial.path) } }
        guard truncate(partial.path, off_t(end + 22)) == 0 else { throw ArchiveError.fromErrno(errno, path: url.path, writing: true) }
        let h = try FileHandle(forUpdating: partial)
        try h.seek(toOffset: UInt64(end + 20))
        h.write(Data([0, 0]))
        try h.close()
        if !comment.isEmpty { try set(comment, in: partial) }
        guard rename(partial.path, url.path) == 0 else { throw ArchiveError.fromErrno(errno, path: url.path, writing: true) }
        ok = true
    }

    /// The same comment for many archives at once (G-A12.8); "" removes it. Archives that aren't ZIP (or can't be
    /// changed) are listed with the reason.
    public static func applyToMany(_ comment: String, _ urls: [URL]) -> (done: [URL], skipped: [(url: URL, reason: String)]) {
        var done: [URL] = [], skipped: [(URL, String)] = []
        if comment.utf8.count > 65_535 { return ([], urls.map { ($0, L("Comments can be up to 64 KB.")) }) }
        for u in urls {
            switch ArchiveEditor.editability(of: u) {
            case .writable(.zip, _):
                do { try replace(comment, in: u); done.append(u) } catch { skipped.append((u, (error as? ArchiveError)?.message ?? error.localizedDescription)) }
            case .writable: skipped.append((u, L("Only ZIP archives have a comment.")))
            case .readOnly(let why): skipped.append((u, why))
            }
        }
        return (done, skipped.map { (url: $0.0, reason: $0.1) })
    }

    /// Where the end record starts, when the comment runs to the end of the file.
    static func endRecordOffset(_ url: URL) -> Int64? {
        guard let h = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? h.close() }
        guard let end = try? h.seekToEnd(), end >= 22 else { return nil }
        let span = min(end, 65_535 + 22)
        try? h.seek(toOffset: end - span)
        guard let d = try? h.read(upToCount: Int(span)) else { return nil }
        let b = [UInt8](d)
        var i = b.count - 22
        while i >= 0 {
            if b[i] == 0x50, b[i + 1] == 0x4b, b[i + 2] == 0x05, b[i + 3] == 0x06 {
                let n = Int(b[i + 20]) | Int(b[i + 21]) << 8
                if i + 22 + n == b.count { return Int64(end - span) + Int64(i) }
            }
            i -= 1
        }
        return nil
    }

    /// Reads the comment back (tests, the archive window).
    public static func read(_ url: URL) -> String? {
        guard let h = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? h.close() }
        guard let end = try? h.seekToEnd(), end >= 22 else { return nil }
        let span = min(end, 65_535 + 22)
        try? h.seek(toOffset: end - span)
        guard let d = try? h.read(upToCount: Int(span)) else { return nil }
        let b = [UInt8](d)
        var i = b.count - 22
        while i >= 0 {
            if b[i] == 0x50, b[i + 1] == 0x4b, b[i + 2] == 0x05, b[i + 3] == 0x06 {
                let n = Int(b[i + 20]) | Int(b[i + 21]) << 8
                guard i + 22 + n <= b.count else { return nil }
                return String(bytes: b[(i + 22)..<(i + 22 + n)], encoding: .utf8)
            }
            i -= 1
        }
        return nil
    }
}
