import Foundation
import CLibArchive

/// Options for one extraction. Defaults come from `Settings`.
public struct ExtractOptions: Sendable {
    public var folderRule: FolderRule
    public var conflictRule: ConflictRule
    public var folderConflictRule: FolderConflictRule
    public var updateMode: UpdateMode
    public var copyQuarantine: Bool
    public var allowInsideLinks: Bool
    public var restoreMacMetadata: Bool
    public var neverExtract: [String]
    public var limits: SafetyLimits
    /// Passwords to try, in order.
    public var passwords: [String]
    /// Create the destination folder if it doesn't exist.
    public var createDestination: Bool = true
    /// All files into one folder, without the archive's folders (G-A2.25).
    public var flat = false
    /// Code page for names stored without UTF-8 (nil: guess per name).
    public var nameEncoding: NameEncoding.Candidate?
    public var normalization: NameNormalization
    public var skipJunk: Bool
    public var excludeMasks: [String]
    public var skipEmptyFolders: Bool
    public var folderDateFromArchive: Bool
    public var keepDamaged: Bool
    public var keepExpanding: Bool
    /// Name of the folder created for the items (default: the archive's name without its extensions).
    public var folderName: String?
    /// Extract only these paths (and what is inside them); nil = everything (G-A2.13 "selected entries").
    public var only: [String]?
    /// Drop this leading folder from every path (extracting a selection from inside a folder of the archive).
    public var stripPrefix: String?
    /// On Stop, keep what was extracted so far in a folder "name (incomplete)" instead of removing it (G-A9.42).
    public var keepPartialOnStop = false
    /// Read a ZIP entry by entry from its start, ignoring its index (Repair, G-A7.6).
    public var zipFromStart = false
    /// Leave out password-protected entries without asking (G-A5.22).
    public var skipEncrypted = false

    public init(settings: Settings = .defaults, passwords: [String] = []) {
        folderRule = settings.folderRule
        conflictRule = settings.conflictRule
        folderConflictRule = settings.folderConflictRule
        updateMode = settings.updateMode
        copyQuarantine = settings.copyQuarantine
        allowInsideLinks = settings.allowInsideLinks
        restoreMacMetadata = settings.restoreMacMetadata
        neverExtract = settings.neverExtract
        limits = settings.limits
        normalization = settings.normalization
        skipJunk = settings.skipJunkOnExtract
        excludeMasks = settings.excludeOnExtract + settings.filterMasks(compress: false)
        skipEmptyFolders = settings.skipEmptyFolders
        folderDateFromArchive = settings.folderDateFromArchive
        keepDamaged = settings.keepDamaged
        keepExpanding = settings.keepExpanding
        keepPartialOnStop = settings.keepPartialOnStop
        self.passwords = passwords
    }
}

/// Something the user is told about after an extraction that still succeeded.
public struct ExtractNote: Equatable, Sendable {
    public enum Kind: Equatable, Sendable {
        case skippedClimbsOut, skippedEmptyName, skippedOutsideLink(target: String), skippedLink(target: String)
        case skippedMask, skippedEncrypted, renamed(to: String), shortened, removedLeadingSlash, entryFailed(String)
        /// Keep Both, as chosen or set: the new item got another name, or the existing one did.
        case keptBoth(to: String), existingRenamed(to: String)
        case quarantineFailed, skippedExisting, keptDamaged(String), nestedFailed(String)
        /// The archive's index was missing and it was read from the start.
        case readFromStart
    }
    public var path: String
    public var kind: Kind

    public var message: String {
        let n = SafePath.displayName(path)
        switch kind {
        case .skippedClimbsOut: return L("Skipped “%@”: its path leads outside the destination.", n)
        case .skippedEmptyName: return L("Skipped an item with an empty name.")
        case .skippedOutsideLink(let t): return L("Skipped link “%@” → “%@”: it points outside the destination.", n, SafePath.displayName(t))
        case .skippedLink(let t): return L("Skipped link “%@” → “%@”: links are turned off.", n, SafePath.displayName(t))
        case .skippedMask: return L("Skipped “%@”: this type is never extracted (Settings › Security).", n)
        case .skippedEncrypted: return L("Skipped “%@”: it is protected by a password.", n)
        case .readFromStart: return DamageText.zipIndexMissing(n)
        case .renamed(let to): return L("“%@” was saved as “%@” because the name was taken.", n, SafePath.displayName(to))
        case .keptBoth(let to): return L("Kept both: “%@” was saved as “%@”.", n, SafePath.displayName(to))
        case .existingRenamed(let to): return L("Kept both: the existing “%@” was renamed “%@”.", n, SafePath.displayName(to))
        case .shortened: return L("“%@” was shortened: names can be at most 255 bytes long.", n)
        case .removedLeadingSlash: return L("“%@” was stored with a full path; it was placed inside the destination.", n)
        case .entryFailed(let why): return L("“%@” couldn't be extracted: %@", n, why)
        case .quarantineFailed: return L("The download warning couldn't be applied to “%@”.", n)
        case .skippedExisting: return L("“%@” already exists and was left as it was.", n)
        case .keptDamaged(let why): return L("“%@” is damaged (%@); what could be read was kept.", n, why)
        case .nestedFailed(let why): return L("“%@” was extracted, but the archive inside it couldn't be: %@", n, why)
        }
    }

    /// Whether this note means some data is missing from the result (vs. a harmless repair).
    public var isProblem: Bool {
        switch kind {
        case .renamed, .shortened, .removedLeadingSlash, .skippedExisting, .keptBoth, .existingRenamed: return false
        default: return true
        }
    }
}

/// What was done about one name clash (the details list of G-A2.24).
public struct ConflictRecord: Equatable, Sendable {
    public enum Action: String, Sendable { case replaced, skipped, keptBoth, renamedExisting, merged, notNewer }
    public var path: String
    public var action: Action
    /// One line for the job's log.
    public var message: String {
        let n = SafePath.displayName(path)
        switch action {
        case .replaced: return L("Replaced “%@”", n)
        case .skipped: return L("Kept the existing “%@”", n)
        case .keptBoth: return L("Kept both: the new “%@” got another name", n)
        case .renamedExisting: return L("Renamed the existing “%@”", n)
        case .merged: return L("Merged the folder “%@”", n)
        case .notNewer: return L("Skipped “%@”: the existing one isn't older", n)
        }
    }
}

public struct ExtractResult: Sendable {
    /// What landed in the destination: one item, or the folder that holds everything.
    public var placed: [URL]
    public var notes: [ExtractNote]
    public var conflicts: [ConflictRecord] = []
    public var entries: Int
    public var bytesWritten: Int64
    public var info: ArchiveInfo?
    public var problems: [ExtractNote] { notes.filter(\.isProblem) }
}

/// What a job is doing right now (G-A10.2).
public enum JobPhase: String, Sendable {
    case waiting, opening, scanning, extracting, compressing, testing, placing, finishing
    public var label: String {
        switch self {
        case .waiting: return L("Waiting for other jobs…")
        case .opening: return L("Opening…")
        case .scanning: return L("Scanning…")
        case .extracting: return L("Extracting")
        case .compressing: return L("Compressing")
        case .testing: return L("Testing")
        case .placing: return L("Moving into place…")
        case .finishing: return L("Finishing…")
        }
    }
}

/// Progress of a running job.
public struct JobProgress: Sendable {
    public var currentName: String
    public var doneBytes: Int64
    public var totalBytes: Int64
    public var entries: Int
    public var phase: JobPhase
    public var fraction: Double { totalBytes > 0 ? min(1, Double(doneBytes) / Double(totalBytes)) : 0 }
    public init(currentName: String, doneBytes: Int64, totalBytes: Int64, entries: Int, phase: JobPhase = .extracting) {
        self.currentName = currentName; self.doneBytes = doneBytes; self.totalBytes = totalBytes; self.entries = entries
        self.phase = phase
    }
}

/// Stop and pause for a running job. The worker checks `isCancelled` between blocks; while the job is paused that
/// check waits, so a pause takes effect within one block (G-A10.5, G-A13.21).
public final class CancelToken: @unchecked Sendable {
    private let cond = NSCondition()
    private var flag = false
    private var paused = false
    public init() {}
    public func cancel() { cond.lock(); flag = true; cond.broadcast(); cond.unlock() }
    public func pause() { cond.lock(); paused = true; cond.unlock() }
    public func resume() { cond.lock(); paused = false; cond.broadcast(); cond.unlock() }
    public var isPaused: Bool { cond.lock(); defer { cond.unlock() }; return paused }
    public var isCancelled: Bool {
        cond.lock(); defer { cond.unlock() }
        while paused && !flag { cond.wait() }
        return flag
    }
}

/// A name clash the user is asked about (the Replace window, G-A2.24).
public struct ConflictQuestion: Sendable {
    public var existing: URL
    /// The new item, still in the staging folder (its size and date can be shown).
    public var incoming: URL
    public var isFolder: Bool
}

public enum ConflictAnswer: Sendable { case replace, skip, keepBoth, merge, stop }

public enum EntryErrorAnswer: Sendable { case carryOn, carryOnForAll, stop }

/// The questions an extraction may ask. Defaults never ask: limits stop, clashes keep both, errors are listed.
public struct ExtractQuestions {
    public var onLimit: (LimitKind) -> Bool = { _ in false }
    /// Answer plus "apply to all".
    public var onConflict: (ConflictQuestion) -> (ConflictAnswer, Bool) = { _ in (.keepBoth, true) }
    public var onEntryError: (String, String) -> EntryErrorAnswer = { _, _ in .carryOnForAll }
    public init() {}
}

/// Extracts archives safely: everything goes into a hidden staging folder inside the destination first, every name
/// is checked, links that leave the destination are never created, the download quarantine flag is copied, and only
/// a complete result is moved into place (G-A2.45–A2.54).
public final class Extractor {
    public typealias Trash = (URL) throws -> Void
    /// Asked when a safety limit is reached; return true to continue anyway.
    public typealias LimitQuestion = (LimitKind) -> Bool

    let fm = FileManager.default
    let trash: Trash
    let staging: StagingRegistry

    public init(staging: StagingRegistry, trash: @escaping Trash) {
        self.staging = staging
        self.trash = trash
    }

    public func extract(_ archive: URL, into destination: URL, options: ExtractOptions,
                        cancel: CancelToken = CancelToken(),
                        onLimit: @escaping LimitQuestion = { _ in false },
                        progress: (JobProgress) -> Void = { _ in }) throws -> ExtractResult {
        var q = ExtractQuestions()
        q.onLimit = onLimit
        return try extract(archive, into: destination, options: options, cancel: cancel, ask: q, progress: progress)
    }

    public func extract(_ archive: URL, into destination: URL, options: ExtractOptions, cancel: CancelToken = CancelToken(),
                        ask: ExtractQuestions, depth: Int = 0, progress: (JobProgress) -> Void = { _ in }) throws -> ExtractResult {
        let archiveSize = VolumeSet.totalSize(of: archive)
        try prepareDestination(destination, create: options.createDestination)
        let stage = destination.appendingPathComponent(StableIDs.stagingPrefix + UUID().uuidString, isDirectory: true)
        do { try fm.createDirectory(at: stage, withIntermediateDirectories: false) }
        catch { throw ArchiveError.fromErrno(Int32((error as NSError?)?.underlyingErrors.first.map { ($0 as NSError).code } ?? Int(EACCES)), path: destination.path, writing: true) }
        staging.add(stage)
        defer {
            if fm.fileExists(atPath: stage.path) { Self.removeTree(stage, fm: fm) }
            staging.remove(stage)
        }

        var notes: [ExtractNote] = []
        progress(JobProgress(currentName: archive.lastPathComponent, doneBytes: 0, totalBytes: archiveSize, entries: 0, phase: .opening))
        let unpacked: (Int, Int64, ArchiveInfo?)
        do {
            unpacked = try unpack(archive, archiveSize: archiveSize, into: stage, options: options,
                                  cancel: cancel, ask: ask, progress: progress, notes: &notes)
        } catch ArchiveError.cancelled where options.keepPartialOnStop {
            keepPartial(stage, archive: archive, destination: destination)
            throw ArchiveError.cancelled
        }
        let (entries, written, info) = unpacked
        progress(JobProgress(currentName: archive.lastPathComponent, doneBytes: archiveSize, totalBytes: archiveSize, entries: entries, phase: .placing))
        if options.skipEmptyFolders { Self.removeEmptyFolders(stage, fm: fm) }
        if options.copyQuarantine, let q = Quarantine.read(archive) {
            for failed in Quarantine.apply(q, under: stage) {
                notes.append(ExtractNote(path: relative(failed, to: stage), kind: .quarantineFailed))
            }
        }
        if cancel.isCancelled { throw ArchiveError.cancelled }
        var placer = Placer(extractor: self, options: options, ask: ask)
        var placed = try placer.place(stage: stage, archive: archive, destination: destination, notes: &notes)
        var conflicts = placer.records

        // Keep expanding (G-A2.32): one archive came out, so open that too (it is our own output, removed after).
        if options.keepExpanding, depth < options.limits.maxNesting, placed.count == 1,
           !ArchiveNaming.isDirectory(placed[0]), !DiskImages.isDiskImage(placed[0]), Inspector.isArchive(placed[0]) {
            let inner = placed[0]
            var o = options
            o.folderName = nil
            o.copyQuarantine = false   // already copied onto the inner archive
            do {
                let r = try extract(inner, into: inner.deletingLastPathComponent(), options: o, cancel: cancel, ask: ask,
                                    depth: depth + 1, progress: progress)
                try? fm.removeItem(at: inner)
                placed = r.placed
                notes += r.notes
                conflicts += r.conflicts
            } catch ArchiveError.cancelled {
                throw ArchiveError.cancelled
            } catch let e as ArchiveError {
                notes.append(.init(path: inner.lastPathComponent, kind: .nestedFailed(e.message)))
            }
        }
        return ExtractResult(placed: placed, notes: notes, conflicts: conflicts, entries: entries, bytesWritten: written, info: info)
    }

    /// What a stopped job had extracted goes into "name (incomplete)" (only when the user chose to keep it).
    private func keepPartial(_ stage: URL, archive: URL, destination: URL) {
        let items = Self.listRaw(stage)
        guard !items.isEmpty else { return }
        let name = ArchiveNaming.unique(ArchiveNaming.baseName(of: archive) + " " + L("(incomplete)"), in: destination)
        guard mkdir(destination.path + "/" + name, 0o755) == 0 else { return }
        let folder = destination.appendingPathComponent(name, isDirectory: true)
        for n in items { _ = try? move(stage.appendingPathComponent(n), into: folder, name: n) }
    }

    // MARK: Unpacking into the staging folder

    private func unpack(_ archive: URL, archiveSize: Int64, into stage: URL, options: ExtractOptions, cancel: CancelToken,
                        ask: ExtractQuestions, progress: (JobProgress) -> Void,
                        notes: inout [ExtractNote]) throws -> (Int, Int64, ArchiveInfo?) {
        let reader = try LAReader(url: archive, passwords: options.passwords, zipFromStart: options.zipFromStart)
        defer { if !options.zipFromStart, reader.indexMissing { notes.append(ExtractNote(path: archive.lastPathComponent, kind: .readFromStart)) } }
        guard let disk = archive_write_disk_new() else { throw ArchiveError.other(L("Out of memory.")) }
        defer { archive_write_free(disk) }
        // No ARCHIVE_EXTRACT_PERM: the user's umask applies and setuid, setgid and sticky bits are never set.
        // The owner always keeps read and write (folders: and open), below.
        var flags = ARCHIVE_EXTRACT_TIME | ARCHIVE_EXTRACT_SECURE_SYMLINKS
            | ARCHIVE_EXTRACT_SECURE_NODOTDOT | ARCHIVE_EXTRACT_UNLINK
            | ARCHIVE_EXTRACT_SPARSE
        if options.restoreMacMetadata { flags |= ARCHIVE_EXTRACT_XATTR | ARCHIVE_EXTRACT_MAC_METADATA }
        archive_write_disk_set_options(disk, flags)

        var entries = 0, written: Int64 = 0
        var askedRatio = false, askedCount = false
        var errorsForAll = false
        var seenLower: [String: String] = [:]          // lower-cased path → path actually used (case-insensitive disks)
        var info: ArchiveInfo?
        // Full paths go to libarchive (its "no absolute paths" check is ours, in SafePath), from the staging folder's real
        // path: its symlink check looks at every folder on the way, and /var or /tmp are links on macOS.
        let stagePath = stage.realPath
        var buffer: UnsafeRawPointer?
        var size = 0
        var offset: Int64 = 0

        while let e = try reader.next(warn: { _ in }) {
            if cancel.isCancelled { throw ArchiveError.cancelled }
            if info == nil { info = reader.info }
            entries += 1
            if entries > options.limits.maxEntries && !askedCount {
                askedCount = true
                if !ask.onLimit(.entryCount(options.limits.maxEntries)) { throw ArchiveError.limitReached(.entryCount(options.limits.maxEntries)) }
            }
            let rawName = reader.isSingleFile ? ArchiveNaming.rawContentName(of: archive) : nil
            let item = ArchiveItem(entry: e, rawName: rawName, encoding: options.nameEncoding)
            let isWindowsZip = info?.formatName.uppercased().hasPrefix("ZIP") == true && item.path.contains("\\") && !item.path.contains("/")

            // 1. The name.
            var rel: String
            switch SafePath.clean(item.path, windowsNames: isWindowsZip) {
            case .refused(.climbsOut): notes.append(.init(path: item.path, kind: .skippedClimbsOut)); continue
            case .refused(.empty): if item.kind != .directory { notes.append(.init(path: item.path, kind: .skippedEmptyName)) }; continue
            case .ok(let p, let change):
                rel = p
                if change == .shortened { notes.append(.init(path: item.path, kind: .shortened)) }
                if change == .removedLeadingSlash || change == .removedDriveLetter { notes.append(.init(path: item.path, kind: .removedLeadingSlash)) }
            }
            // Selection and the folder it was chosen in.
            if let only = options.only, !only.contains(where: { rel == $0 || rel.hasPrefix($0 + "/") }) { continue }
            if let strip = options.stripPrefix, !strip.isEmpty {
                guard rel.hasPrefix(strip + "/") else { continue }
                rel = String(rel.dropFirst(strip.count + 1))
            }
            switch options.normalization {
            case .keep: break
            case .nfc: rel = rel.precomposedStringWithCanonicalMapping
            case .nfd: rel = rel.decomposedStringWithCanonicalMapping
            }
            // 2. Filters (G-A2.28, G-A2.51).
            let comps = rel.split(separator: "/").map(String.init)
            let leaf = comps.last ?? rel
            if options.skipJunk, comps.contains(where: JunkFiles.isJunk) { continue }
            if !options.excludeMasks.isEmpty, comps.contains(where: { NameMask.matches($0, masks: options.excludeMasks) }) { continue }
            if item.kind != .directory, NameMask.matches(leaf, masks: options.neverExtract) {
                notes.append(.init(path: rel, kind: .skippedMask)); continue
            }
            if options.skipEncrypted, item.isEncrypted, item.kind != .directory {
                notes.append(.init(path: rel, kind: .skippedEncrypted)); continue
            }
            if options.flat {
                if item.kind == .directory { continue }
                rel = leaf
            }
            // 3. Two names that differ only by case (or, flat, the same name twice) would overwrite each other.
            let key = rel.lowercased()
            if let used = seenLower[key], item.kind != .directory, used != rel || options.flat {
                let parent = (rel as NSString).deletingLastPathComponent
                let folder = parent.isEmpty ? stage : stage.appendingPathComponent(parent)
                let newLeaf = ArchiveNaming.unique((rel as NSString).lastPathComponent, in: folder,
                                                   extraTaken: Set(seenLower.keys.map { ($0 as NSString).lastPathComponent }))
                let renamed = parent.isEmpty ? newLeaf : parent + "/" + newLeaf
                notes.append(.init(path: rel, kind: .renamed(to: renamed)))
                rel = renamed
            }
            seenLower[rel.lowercased()] = rel
            // 4. Links.
            if item.kind == .symlink, let t = item.linkTarget {
                if options.flat || !SafePath.linkStaysInside(linkPath: rel, target: t) { notes.append(.init(path: rel, kind: .skippedOutsideLink(target: t))); continue }
                if !options.allowInsideLinks { notes.append(.init(path: rel, kind: .skippedLink(target: t))); continue }
            }
            if item.kind == .hardlink, let t = item.linkTarget {
                guard !options.flat, case .ok(let target, _) = SafePath.clean(t, windowsNames: isWindowsZip),
                      Self.isInsideWithoutLinks(target, root: stage) else {
                    notes.append(.init(path: rel, kind: .skippedOutsideLink(target: t))); continue
                }
                archive_entry_copy_hardlink(e, stagePath + "/" + target)
            }
            // Paths go in as plain bytes (the app runs in the C locale): handed over as UTF-8, libarchive would turn
            // names into decomposed form on the Mac, and "keep as stored" or NFC wouldn't hold (G-A2.30).
            archive_entry_copy_pathname(e, stagePath + "/" + rel)
            if item.kind == .symlink, let t = item.linkTarget { archive_entry_copy_symlink(e, t) }
            if reader.isSingleFile { archive_entry_set_perm(e, 0o644) }
            else {
                let perm = archive_entry_perm(e) & 0o777
                archive_entry_set_perm(e, perm | (item.kind == .directory ? 0o700 : 0o600))
            }

            // 5. Write it, after asking when unpacking needs more memory than the limit (G-A9.39).
            if let needed = reader.memoryOverLimit {
                if ask.onLimit(.memory(name: item.path, needed: needed)) { reader.allowMemory(needed) }
                else { throw ArchiveError.limitReached(.memory(name: item.path, needed: needed)) }
            }
            let h = archive_write_header(disk, e)
            if h < ARCHIVE_WARN {
                notes.append(.init(path: rel, kind: .entryFailed(laError(disk, fallback: EIO))))
                continue
            }
            var failure: String?
            if archive_entry_size_is_set(e) == 0 || archive_entry_size(e) > 0 || reader.isSingleFile {
                while true {
                    let r = reader.readBlock(&buffer, &size, &offset)
                    if r == ARCHIVE_EOF { break }
                    if r < ARCHIVE_WARN {
                        let err = reader.errorFor(code: r, firstHeader: false)
                        if case .wrongPassword = err { throw err }
                        if case .passwordRequired = err { throw err }
                        if case .unsupported = err, item.isEncrypted { throw err }
                        failure = DamageText.plain(reader.errorString)
                        break
                    }
                    if cancel.isCancelled { throw ArchiveError.cancelled }
                    if archive_write_data_block(disk, buffer, size, offset) < ARCHIVE_WARN {
                        let code = archive_errno(disk)
                        if code == ENOSPC { throw ArchiveError.noSpace(needed: Int64(size), available: Self.freeSpace(stage)) }
                        throw ArchiveError.fromErrno(code == 0 ? EIO : code, path: stage.appendingPathComponent(rel).path, writing: true)
                    }
                    written += Int64(size)
                    if !askedRatio, written > options.limits.ratioFloorBytes, archiveSize > 0,
                       Double(written) / Double(archiveSize) > options.limits.maxRatio {
                        askedRatio = true
                        if !ask.onLimit(.expansion(archiveBytes: archiveSize, writtenBytes: written)) {
                            throw ArchiveError.limitReached(.expansion(archiveBytes: archiveSize, writtenBytes: written))
                        }
                    }
                    progress(JobProgress(currentName: reader.withPart(rel), doneBytes: reader.compressedPosition, totalBytes: archiveSize, entries: entries))
                }
            }
            if archive_write_finish_entry(disk) < ARCHIVE_WARN, failure == nil { failure = laError(disk, fallback: EIO) }
            if let failure {
                // G-A2.38: a damaged entry is removed unless the user keeps damaged files; the question is optional.
                if options.keepDamaged { notes.append(.init(path: rel, kind: .keptDamaged(failure))) }
                else {
                    unlink(stagePath + "/" + rel)
                    notes.append(.init(path: rel, kind: .entryFailed(failure)))
                }
                if !errorsForAll {
                    switch ask.onEntryError(rel, failure) {
                    case .carryOn: break
                    case .carryOnForAll: errorsForAll = true
                    case .stop: throw ArchiveError.cancelled
                    }
                }
            }
            progress(JobProgress(currentName: reader.withPart(rel), doneBytes: reader.compressedPosition, totalBytes: archiveSize, entries: entries))
        }
        archive_write_close(disk)   // applies deferred folder times and permissions
        if entries == 0, info == nil { info = reader.headerCount > 0 ? reader.info : nil }
        // Belt and braces: any link on disk whose real target leaves the staging folder is removed.
        for bad in Self.linksLeaving(stage) {
            let r = relative(bad, to: stage)
            try? fm.removeItem(at: bad)
            notes.append(.init(path: r, kind: .skippedOutsideLink(target: (try? fm.destinationOfSymbolicLink(atPath: bad.path)) ?? "?")))
        }
        return (entries, written, info)
    }

    // MARK: Destination

    /// Renames `from` to `name` inside `folder`. The new name is joined as a plain string: a URL built with
    /// appendingPathComponent hands its path over in decomposed Unicode, which would change names on disk (G-A2.30).
    @discardableResult
    func move(_ from: URL, into folder: URL, name: String) throws -> URL {
        let to = folder.path + "/" + name
        if rename(from.path, to) != 0 {
            throw ArchiveError.fromErrno(errno, path: to, writing: true)
        }
        return folder.appendingPathComponent(name)
    }

    private func prepareDestination(_ dest: URL, create: Bool) throws {
        var isDir: ObjCBool = false
        if fm.fileExists(atPath: dest.path, isDirectory: &isDir) {
            if !isDir.boolValue { throw ArchiveError.cannotWrite(path: dest.path, reason: L("it isn't a folder.")) }
        } else if create {
            do { try fm.createDirectory(at: dest, withIntermediateDirectories: true) }
            catch { throw ArchiveError.cannotWrite(path: dest.path, reason: error.localizedDescription) }
        } else {
            throw ArchiveError.cannotWrite(path: dest.path, reason: L("the folder doesn't exist."))
        }
        if access(dest.path, W_OK) != 0 { throw ArchiveError.fromErrno(errno, path: dest.path, writing: true) }
    }

    // MARK: Helpers

    func relative(_ url: URL, to root: URL) -> String {
        let p = url.path, r = root.path + "/"
        return p.hasPrefix(r) ? String(p.dropFirst(r.count)) : url.lastPathComponent
    }

    /// True when `rel` names a place inside `root` that is reached without passing through a symbolic link
    /// (hard links must not point through links, G-A2.47).
    static func isInsideWithoutLinks(_ rel: String, root: URL) -> Bool {
        var cur = root
        for comp in rel.split(separator: "/") {
            cur.appendPathComponent(String(comp))
            if ArchiveNaming.isSymlink(cur) { return false }
        }
        return true
    }

    /// Symbolic links under `root` whose real target is outside `root`. Broken links that stay inside are fine.
    static func linksLeaving(_ root: URL) -> [URL] {
        let rootPath = root.realPath
        var out: [URL] = []
        guard let en = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.isSymbolicLinkKey], options: []) else { return [] }
        for case let u as URL in en where ArchiveNaming.isSymlink(u) {
            let real = u.realPath
            if real != rootPath && !real.hasPrefix(rootPath + "/") { out.append(u) }
        }
        return out
    }

    /// A folder's entries exactly as stored. FileManager may hand back names in another Unicode form, and renaming
    /// with those would change the names on disk (G-A2.30).
    static func listRaw(_ dir: URL) -> [String] {
        guard let dp = opendir(dir.path) else { return [] }
        defer { closedir(dp) }
        var out: [String] = []
        while let ent = readdir(dp) {
            let name = withUnsafeBytes(of: ent.pointee.d_name) { String(decoding: $0.prefix(Int(ent.pointee.d_namlen)), as: UTF8.self) }
            if name != "." && name != ".." { out.append(name) }
        }
        return out.sorted()
    }

    /// Removes folders that hold nothing (deepest first); the root stays.
    static func removeEmptyFolders(_ root: URL, fm: FileManager) {
        guard let en = fm.enumerator(atPath: root.path) else { return }
        var dirs: [String] = []
        for case let p as String in en {
            let full = root.appendingPathComponent(p)
            if ArchiveNaming.isDirectory(full) { dirs.append(full.path) }
        }
        for d in dirs.sorted(by: { $0.count > $1.count }) where ((try? fm.contentsOfDirectory(atPath: d)) ?? ["x"]).isEmpty {
            rmdir(d)
        }
    }

    public static func freeSpace(_ url: URL) -> Int64 {
        Int64((try? url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]).volumeAvailableCapacityForImportantUsage) ?? 0)
    }

    /// Removes a folder even when the archive stored read-only folders inside it.
    public static func removeTree(_ url: URL, fm: FileManager) {
        if (try? fm.removeItem(at: url)) != nil { return }
        if let en = fm.enumerator(atPath: url.path) {
            chmod(url.path, 0o755)
            for case let p as String in en {
                let full = url.appendingPathComponent(p).path
                if !ArchiveNaming.isSymlink(URL(fileURLWithPath: full)) { chmod(full, 0o755) }
            }
        }
        try? fm.removeItem(at: url)
    }
}

/// Moves the staged result into the destination with the folder rule, the clash rules and the update mode
/// (G-A2.17, G-A2.22–A2.24). Folders that already exist can be merged item by item; nothing is ever followed through a
/// symbolic link in the destination.
struct Placer {
    let extractor: Extractor
    let options: ExtractOptions
    let ask: ExtractQuestions
    var records: [ConflictRecord] = []
    private var fileAnswerForAll: ConflictAnswer?
    private var folderAnswerForAll: ConflictAnswer?
    private var fm: FileManager { extractor.fm }

    init(extractor: Extractor, options: ExtractOptions, ask: ExtractQuestions) {
        self.extractor = extractor; self.options = options; self.ask = ask
    }

    mutating func place(stage: URL, archive: URL, destination: URL, notes: inout [ExtractNote]) throws -> [URL] {
        let top = Extractor.listRaw(stage)
        if top.isEmpty { return [] }
        let wrap: Bool
        switch options.folderRule {
        case .always: wrap = true
        case .never: wrap = false
        case .whenNeeded: wrap = top.count > 1
        }
        if wrap {
            // The staging folder itself becomes the new folder: give it the name first, then place it as one folder.
            let name = SafePath.cleanLeaf(options.folderName ?? ArchiveNaming.baseName(of: archive))
            let holder = stage.appendingPathComponent(StableIDs.stagingPrefix + "wrap", isDirectory: true)
            try fm.createDirectory(at: holder, withIntermediateDirectories: false)
            guard mkdir(holder.path + "/" + name, 0o755) == 0 else { throw ArchiveError.fromErrno(errno, path: holder.path, writing: true) }
            let folder = holder.appendingPathComponent(name, isDirectory: true)
            for n in top { try extractor.move(stage.appendingPathComponent(n), into: folder, name: n) }
            let date = options.folderDateFromArchive
                ? ((try? archive.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? Date()) : Date()
            try? fm.setAttributes([.modificationDate: date], ofItemAtPath: folder.path)
            return try placeItem(folder, name: name, into: destination, rel: name, notes: &notes).map { [$0] } ?? []
        }
        var placed: [URL] = []
        for name in top {
            if let u = try placeItem(stage.appendingPathComponent(name), name: name, into: destination, rel: name, notes: &notes) { placed.append(u) }
        }
        return placed
    }

    /// Places `src` into `folder` under its own name. Returns where it ended up, or nil when skipped.
    private mutating func placeItem(_ src: URL, name: String, into folder: URL, rel: String, notes: inout [ExtractNote]) throws -> URL? {
        let dst = folder.appendingPathComponent(name)
        let exists = fm.fileExists(atPath: dst.path) || ArchiveNaming.isSymlink(dst)
        let srcIsDir = ArchiveNaming.isDirectory(src) && !ArchiveNaming.isSymlink(src)
        guard exists else {
            if options.updateMode == .freshen { return nil }      // freshen adds nothing new
            return try extractor.move(src, into: folder, name: name)
        }
        let dstIsDir = ArchiveNaming.isDirectory(dst) && !ArchiveNaming.isSymlink(dst)
        if srcIsDir && dstIsDir {
            var answer: ConflictAnswer
            switch options.folderConflictRule {
            case .merge: answer = .merge
            case .replace: answer = .replace
            case .skip: answer = .skip
            case .keepBoth: answer = .keepBoth
            case .ask:
                if let a = folderAnswerForAll { answer = a } else {
                    let (a, all) = ask.onConflict(ConflictQuestion(existing: dst, incoming: src, isFolder: true))
                    answer = a
                    if all { folderAnswerForAll = a }
                }
            }
            if options.updateMode != .all, answer == .keepBoth { answer = .merge }   // update modes work file by file
            switch answer {
            case .merge:
                records.append(.init(path: rel, action: .merged))
                for child in Extractor.listRaw(src) {
                    _ = try placeItem(src.appendingPathComponent(child), name: child, into: dst, rel: rel + "/" + child, notes: &notes)
                }
                return dst
            case .replace:
                try trashExisting(dst)
                try extractor.move(src, into: folder, name: name)
                records.append(.init(path: rel, action: .replaced))
                return dst
            case .skip:
                records.append(.init(path: rel, action: .skipped))
                notes.append(.init(path: rel, kind: .skippedExisting))
                return nil
            case .keepBoth:
                return try keepBoth(src, name: name, in: folder, rel: rel, notes: &notes)
            case .stop:
                throw ArchiveError.cancelled
            }
        }
        // Files (or a file against a folder).
        let newer = modified(src) > modified(dst)
        switch options.updateMode {
        case .all: break
        case .newer, .freshen:
            if !newer || srcIsDir != dstIsDir { records.append(.init(path: rel, action: .notNewer)); return nil }
            try trashExisting(dst)
            try extractor.move(src, into: folder, name: name)
            records.append(.init(path: rel, action: .replaced))
            return dst
        }
        var answer: ConflictAnswer
        var renameExisting = false
        switch options.conflictRule {
        case .keepBoth: answer = .keepBoth
        case .replace: answer = .replace
        case .skip: answer = .skip
        case .renameExisting: answer = .keepBoth; renameExisting = true
        case .keepNewer: answer = newer ? .replace : .skip
        case .ask:
            if let a = fileAnswerForAll { answer = a } else {
                let (a, all) = ask.onConflict(ConflictQuestion(existing: dst, incoming: src, isFolder: false))
                answer = a
                if all { fileAnswerForAll = a }
            }
        }
        switch answer {
        case .replace, .merge:
            try trashExisting(dst)
            try extractor.move(src, into: folder, name: name)
            records.append(.init(path: rel, action: .replaced))
            return dst
        case .skip:
            records.append(.init(path: rel, action: .skipped))
            notes.append(.init(path: rel, kind: .skippedExisting))
            return nil
        case .keepBoth:
            if renameExisting {
                let other = ArchiveNaming.unique(name, in: folder)
                try extractor.move(dst, into: folder, name: other)
                try extractor.move(src, into: folder, name: name)
                records.append(.init(path: rel, action: .renamedExisting))
                notes.append(.init(path: rel, kind: .existingRenamed(to: other)))
                return dst
            }
            return try keepBoth(src, name: name, in: folder, rel: rel, notes: &notes)
        case .stop:
            throw ArchiveError.cancelled
        }
    }

    private mutating func keepBoth(_ src: URL, name: String, in folder: URL, rel: String, notes: inout [ExtractNote]) throws -> URL {
        let newName = ArchiveNaming.unique(name, in: folder)
        let target = try extractor.move(src, into: folder, name: newName)
        records.append(.init(path: rel, action: .keptBoth))
        notes.append(.init(path: rel, kind: .keptBoth(to: newName)))
        return target
    }

    private func trashExisting(_ u: URL) throws {
        do { try extractor.trash(u) } catch { throw ArchiveError.cannotWrite(path: u.path, reason: error.localizedDescription) }
    }

    private func modified(_ u: URL) -> Date {
        (try? fm.attributesOfItem(atPath: u.path)[.modificationDate] as? Date) ?? .distantPast
    }
}

/// The download quarantine flag (`com.apple.quarantine`), copied from an archive to what it holds (G-A2.48).
public enum Quarantine {
    static let name = "com.apple.quarantine"

    public static func read(_ url: URL) -> Data? {
        let len = getxattr(url.path, name, nil, 0, 0, 0)
        guard len > 0 else { return nil }
        var data = Data(count: len)
        let r = data.withUnsafeMutableBytes { getxattr(url.path, name, $0.baseAddress, len, 0, 0) }
        return r > 0 ? data : nil
    }

    /// Sets the flag on every item under `root` (links included, never followed). Returns the items where it failed.
    @discardableResult
    public static func apply(_ value: Data, under root: URL) -> [URL] {
        var failed: [URL] = []
        func set(_ u: URL) {
            let r = value.withUnsafeBytes { setxattr(u.path, name, $0.baseAddress, value.count, 0, XATTR_NOFOLLOW) }
            if r != 0 { failed.append(u) }
        }
        guard let en = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil, options: []) else { return [] }
        for case let u as URL in en { set(u) }
        return failed
    }
}
