import Foundation

/// What a conversion does with the source's password (G-A12.1).
public enum ConvertPasswordRule: Codable, Equatable, Sendable {
    /// The new archive gets the password the source opened with (none if the source had none).
    case keep
    /// The new archive has no password.
    case remove
    /// The new archive gets this password. Never saved: it lives only in the running job.
    case new(String)

    public var label: String {
        switch self {
        case .keep: return L("Keep the archive's password")
        case .remove: return L("No password")
        case .new: return L("A new password")
        }
    }
}

/// One conversion's options: the target is a full set of create options, as a preset gives (G-A12.1).
public struct ConvertOptions: Sendable {
    public var target: CreateOptions
    public var password: ConvertPasswordRule = .keep
    /// nil: next to each source archive.
    public var outputFolder: URL?
    /// Move the source (every part of a set) to the Trash after a conversion that tested good.
    public var trashSource = false
    /// Test the new archive before calling the conversion done; always on when the source goes to the Trash.
    public var testAfter = true
    /// Give the new archive the source's modification date.
    public var keepDate = true
    /// Extraction settings for the source (limits, name encoding, junk); folder and conflict rules are fixed here.
    public var extract: ExtractOptions

    public init(target: CreateOptions, settings: Settings = .defaults) {
        self.target = target
        extract = ExtractOptions(settings: settings)
    }
}

public struct ConvertResult: Sendable {
    public var source: URL
    public var output: URL
    public var entries: Int
    public var sourceBytes: Int64
    public var outputBytes: Int64
    public var trashedSource = false
    public var notes: [String] = []
}

/// Converts archives by unpacking into a hidden folder beside the output and packing again (G-A12.1, G-A12.2).
/// Nothing is replaced: the new archive gets a free name, and the source goes to the Trash only on request and only
/// after the new archive tested good.
public final class Converter {
    let fm = FileManager.default
    let staging: StagingRegistry
    let trash: Extractor.Trash

    public init(staging: StagingRegistry, trash: @escaping Extractor.Trash) {
        self.staging = staging
        self.trash = trash
    }

    /// The name the new archive gets before a free name is picked: "Photos.7z" from "Photos.tar.gz".
    public static func outputName(for source: URL, format: CreateFormat) -> String {
        ArchiveNaming.baseName(of: source) + "." + format.fileExtension
    }

    public func convert(_ source: URL, options: ConvertOptions, password: String? = nil, cancel: CancelToken = CancelToken(),
                        ask: ExtractQuestions = ExtractQuestions(), progress: (JobProgress) -> Void = { _ in }) throws -> ConvertResult {
        let folder = options.outputFolder ?? source.deletingLastPathComponent()
        let work = folder.appendingPathComponent(StableIDs.stagingPrefix + "convert-" + UUID().uuidString, isDirectory: true)
        do { try fm.createDirectory(at: work, withIntermediateDirectories: true) }
        catch { throw ArchiveError.fromErrno(EACCES, path: folder.path, writing: true) }
        staging.add(work)
        defer { Extractor.removeTree(work, fm: fm); staging.remove(work) }

        // 1. Unpack everything into the hidden folder, exactly as stored.
        var x = options.extract
        x.folderRule = .never
        x.conflictRule = .keepBoth
        x.updateMode = .all
        x.keepExpanding = false
        x.flat = false
        x.only = nil
        x.stripPrefix = nil
        x.folderName = nil
        x.keepPartialOnStop = false
        x.createDestination = false
        x.passwords = password.map { [$0] } ?? []
        let unpacked = try Extractor(staging: staging, trash: trash)
            .extract(source, into: work, options: x, cancel: cancel, ask: ask) { p in
                var p = p; p.phase = .extracting; progress(p)
            }
        let items = ((try? fm.contentsOfDirectory(at: work, includingPropertiesForKeys: nil)) ?? [])
            .filter { !$0.lastPathComponent.hasPrefix(StableIDs.stagingPrefix) }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
        guard !items.isEmpty else { throw ArchiveError.other(L("“%@” holds nothing to convert.", source.lastPathComponent)) }
        if cancel.isCancelled { throw ArchiveError.cancelled }

        // 2. Pack again with the target options.
        var o = options.target
        switch options.password {
        case .keep: o.password = Self.wasEncrypted(source, info: unpacked.info, password: password) ? password : nil
        case .remove: o.password = nil
        case .new(let p): o.password = p.isEmpty ? nil : p
        }
        o.pathMode = .relative
        o.contentsOnly = false
        o.replaceExisting = false
        o.update = nil
        o.includeMasks = []
        o.excludeMasks = []
        o.newerThan = nil
        o.olderThan = nil
        let name = Self.outputName(for: source, format: o.format)
        let target = folder.appendingPathComponent(ArchiveNaming.unique(name, in: folder, extraTaken: [source.lastPathComponent]))
        let made = try Creator(staging: staging, trash: trash).create(from: items, at: target, options: o, cancel: cancel) { p in
            var p = p; p.phase = .compressing; progress(p)
        }
        var result = ConvertResult(source: source, output: made.archive, entries: made.entries,
                                   sourceBytes: VolumeSet.totalSize(of: source), outputBytes: made.archiveBytes,
                                   notes: made.notes + unpacked.problems.map(\.message))

        // 3. Check it, keep the date, and only then let the source go.
        if options.testAfter || options.trashSource {
            progress(JobProgress(currentName: made.archive.lastPathComponent, doneBytes: 0, totalBytes: made.archiveBytes, entries: 0, phase: .testing))
            let t = try Inspector.test(made.archive, passwords: o.password.map { [$0] } ?? [], cancel: cancel)
            guard t.isOK else {
                throw ArchiveError.other(L("The new archive “%@” didn't pass its test, so “%@” was left as it is.",
                                           made.archive.lastPathComponent, source.lastPathComponent))
            }
        }
        if options.keepDate, let d = (try? fm.attributesOfItem(atPath: source.path))?[.modificationDate] as? Date {
            try? fm.setAttributes([.modificationDate: d], ofItemAtPath: made.archive.path)
        }
        if options.trashSource {
            for part in VolumeSet.allParts(of: source) { try trash(part) }
            result.trashedSource = true
        }
        return result
    }

    /// Whether the source needed its password: a password that opened a plain archive isn't carried over.
    static func wasEncrypted(_ url: URL, info: ArchiveInfo?, password: String?) -> Bool {
        guard let password, !password.isEmpty else { return false }
        if info?.hasEncryptedEntries == true { return true }
        return (try? ArchiveListing.load(url, passwords: [])) == nil   // names hidden: the listing needs it
    }
}
