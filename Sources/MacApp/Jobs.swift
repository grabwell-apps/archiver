import AppKit
import ArchiverCore

/// How a job ended.
enum JobOutcome {
    case extracted(ExtractResult, archive: URL)
    case compressed(CreateResult)
    case tested(Inspector.TestResult, archive: URL)
    /// A change inside an archive (M6), with its label ("Delete", "Rename"…).
    case updated(EditResult, label: String)
    /// Tools › Repair Archive… (G-A7.6): a repaired copy, or what Test Only found.
    case repaired(RepairResult, archive: URL)
    /// Convert (G-A12.1): the new archive next to (or apart from) the source.
    case converted(ConvertResult)
    case failed(ArchiveError, item: URL)
    case cancelled
}

/// Where a change goes (M6): the archive chain from the outermost archive to the nested one being changed. Each
/// nested archive is a file in the cache, written back into the archive holding it after a change.
struct EditTarget {
    struct Level {
        var url: URL
        /// The nested archive's path in the level above ("" for the outermost).
        var entryPath: String
        var password: String?
    }
    var levels: [Level]
    var outermost: URL { levels[0].url }
    var archive: URL { levels[levels.count - 1].url }
}

/// One compress job: from the Compress window, a preset or a quick command.
struct CompressPlan {
    var items: [URL]
    /// nil: the settings' rule.
    var folder: URL?
    /// nil: the name template.
    var baseName: String?
    var options: CreateOptions
    var doubleExtension = false
    var zipx = false
    var whenExists: WhenArchiveExists = .newName
    var testAfter = false
    var checksum = false
    var mail = false
    var reveal = false
    var sourcesAfter: SourcesAfterAction = .leave
    var sourcesFolder = ""
    /// The Compress window already asked about free space ("No" goes back to the window).
    var spaceChecked = false

    init(items: [URL], options: CreateOptions) {
        self.items = items
        self.options = options
    }

    /// A preset on top of the settings.
    init(items: [URL], preset p: CompressPreset, settings s: ArchiverCore.Settings) {
        self.items = items
        options = p.options(settings: s)
        doubleExtension = p.doubleExtension
        zipx = p.zipx
        testAfter = p.testAfter || s.testAfterCompress
        checksum = s.checksumFile
        reveal = s.revealAfterCompress
        sourcesAfter = p.sourcesAfter != .leave ? p.sourcesAfter : s.sourcesAfter
        sourcesFolder = s.sourcesMoveFolder
    }

    /// One plan per item for "one archive per item" (G-A1.20).
    func split() -> [CompressPlan] {
        items.map { var p = self; p.items = [$0]; p.baseName = nil; return p }
    }
}

/// Where and how one extraction runs: from the settings, the Extract window, a quick command or a preset.
struct ExtractPlan {
    enum Destination { case byRule, folder(URL), ask }
    var destination: Destination = .byRule
    var options: ExtractOptions
    var reveal: RevealAction
    var archiveAfter: ArchiveAfterAction
    var archiveMoveFolder: String
    var password: String?

    init(settings s: ArchiverCore.Settings) {
        options = ExtractOptions(settings: s)
        reveal = s.revealAfter
        archiveAfter = s.archiveAfter
        archiveMoveFolder = s.archiveMoveFolder
    }

    /// A preset's choices on top of the settings (G-A2.15).
    mutating func apply(_ p: ExtractPreset) {
        switch p.destinationRule {
        case .nextToArchive: destination = .byRule
        case .ask: destination = .ask
        case .fixedFolder: destination = p.fixedFolder.isEmpty ? .ask : .folder(URL(fileURLWithPath: p.fixedFolder, isDirectory: true))
        }
        options.folderRule = p.folderRule
        options.conflictRule = p.conflictRule
        options.folderConflictRule = p.folderConflictRule
        options.flat = p.flat
        options.skipJunk = p.skipJunk
        options.excludeMasks = p.excludeMasks
        reveal = p.reveal
        archiveAfter = p.archiveAfter
        archiveMoveFolder = p.archiveMoveFolder
    }
}

/// Runs extract, compress and test jobs and asks the questions they raise (password, conflicts, encodings, safety
/// limits, where to put files) through the gateway. Every method here is synchronous: the app calls them on a worker
/// thread, the self-test calls them directly. Nothing here touches the Mac except through the gateway.
final class JobRunner {
    let gateway: SystemGateway
    let staging: StagingRegistry
    let settings: () -> ArchiverCore.Settings
    /// Called with every folder extracted into (the Extract window's history, "Extract to Last Folder").
    var rememberDestination: (URL) -> Void = { _ in }
    /// Saves an answer given with "Don't ask again" (G-A10.36).
    var rememberAnswer: (String, Int) -> Void = { _, _ in }

    /// Kept and saved passwords, and the prompt (M7).
    let keeper: PasswordKeeper

    init(gateway: SystemGateway, staging: StagingRegistry, settings: @escaping () -> ArchiverCore.Settings, keeper: PasswordKeeper? = nil) {
        self.gateway = gateway
        self.staging = staging
        self.settings = settings
        self.keeper = keeper ?? PasswordKeeper(gateway: gateway, store: MemorySecretStore(), settings: settings, forbidden: false)
    }

    private var extractor: Extractor { Extractor(staging: staging, trash: { [gateway] in try gateway.trash($0) }) }
    private var creator: Creator { Creator(staging: staging, trash: { [gateway] in try gateway.trash($0) }) }

    func plan() -> ExtractPlan { ExtractPlan(settings: settings()) }

    /// Applies a change to the deepest archive of the target, then writes each nested archive back into the one
    /// holding it, up to the outermost (G-A4.15–A4.24, G-A3.31).
    func update(_ target: EditTarget, edit: ArchiveEdit, label: String, cancel: CancelToken, progress: @escaping (JobProgress) -> Void) -> JobOutcome {
        do {
            let deepest = target.levels[target.levels.count - 1]
            var result = try creator.edit(edit, archive: deepest.url, password: deepest.password, cancel: cancel, progress: progress)
            for i in stride(from: target.levels.count - 1, to: 0, by: -1) {
                let child = target.levels[i], parent = target.levels[i - 1]
                let up = try creator.edit(ArchiveEdit([.replace(child.entryPath, with: child.url)]), archive: parent.url,
                                          password: parent.password, cancel: cancel, progress: progress)
                result.notes += up.notes
                result.archive = up.archive
                result.archiveBytes = up.archiveBytes
            }
            return .updated(result, label: label)
        } catch ArchiveError.cancelled {
            return .cancelled
        } catch let e as ArchiveError {
            return .failed(e, item: target.archive)
        } catch {
            return .failed(.other(error.localizedDescription), item: target.archive)
        }
    }

    /// Extracts with defaults: the settings' destination rule (G-A2.14).
    func extract(_ archive: URL, into destination: URL? = nil, cancel: CancelToken, progress: @escaping (JobProgress) -> Void) -> JobOutcome {
        var p = plan()
        if let destination { p.destination = .folder(destination) }
        return extract(archive, plan: p, cancel: cancel, progress: progress)
    }

    func extract(_ archive: URL, plan: ExtractPlan, cancel: CancelToken, progress: @escaping (JobProgress) -> Void) -> JobOutcome {
        if let gone = Self.missing(archive) { return gone }
        let s = settings()
        // 1. Where to (G-A2.14, G-A2.42, G-A10.35).
        guard var dest = resolveDestination(archive, plan.destination, settings: s) else { return .cancelled }
        guard checkDestination(&dest, archive: archive) else { return .cancelled }
        var options = plan.options
        options.createDestination = true
        // 2. Names of old ZIPs (G-A2.29).
        if options.nameEncoding == nil {
            switch chooseEncoding(archive, settings: s) {
            case .some(.some(let c)): options.nameEncoding = c
            case .some(.none): break
            case .none: return .cancelled
            }
        }
        // 3. Free space, when the archive says how much it holds (G-A2.42).
        if let need = Inspector.unpackedSize(archive, passwords: plan.password.map { [$0] } ?? []) {
            let free = Extractor.freeSpace(dest)
            if free > 0, need > free {
                let q = Question(title: L("Not enough free space"),
                                 text: L("“%@” needs %@, but only %@ is free on that disk.", archive.lastPathComponent, ByteFormat.string(need), ByteFormat.string(free)),
                                 buttons: [L("Choose Another Folder…"), L("Continue Anyway"), L("Stop")], warning: true)
                switch gateway.ask(q) {
                case 0:
                    guard let other = gateway.chooseFolder(message: L("Choose a folder on a disk with more free space.")) else { return .cancelled }
                    dest = other
                case 1: break
                default: return .cancelled
                }
            }
        }
        // 4. Extract: given, kept and saved passwords, then asking again while it is wrong (G-A5.11 – G-A5.16).
        let ask = questions(settings: s)
        do {
            let got = try withRebuild(archive) {
                try keeper.run(archive, given: plan.password.map { [$0] } ?? []) { pw -> ExtractResult in
                    var o = options
                    o.passwords = pw
                    return try extractor.extract(archive, into: dest, options: o, cancel: cancel, ask: ask, progress: progress)
                }
            }
            guard let (r, _) = got else { return .cancelled }
            rememberDestination(dest)
            if r.problems.isEmpty { after(r, archive: archive, plan: plan) }
            return .extracted(r, archive: archive)
        } catch ArchiveError.cancelled {
            return .cancelled
        } catch let e as ArchiveError {
            return .failed(e, item: archive)
        } catch {
            return .failed(.other(error.localizedDescription), item: archive)
        }
    }

    private func resolveDestination(_ archive: URL, _ d: ExtractPlan.Destination, settings s: ArchiverCore.Settings) -> URL? {
        switch d {
        case .folder(let u): return u
        case .ask: return gateway.chooseFolder(message: L("Choose where to put the contents of “%@”.", archive.lastPathComponent))
        case .byRule:
            switch s.destinationRule {
            case .nextToArchive: return archive.deletingLastPathComponent()
            case .ask: return gateway.chooseFolder(message: L("Choose where to put the contents of “%@”.", archive.lastPathComponent))
            case .fixedFolder:
                return s.fixedDestination.isEmpty ? archive.deletingLastPathComponent() : URL(fileURLWithPath: s.fixedDestination, isDirectory: true)
            }
        }
    }

    /// Missing folder: create it? Not writable: Desktop, another folder or stop. Privacy refusals go to the engine,
    /// which reports them with the way to allow access.
    private func checkDestination(_ dest: inout URL, archive: URL) -> Bool {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        if !fm.fileExists(atPath: dest.path, isDirectory: &isDir) {
            let q = Question(title: L("The folder “%@” doesn't exist", dest.lastPathComponent), text: L("Create it and extract there?"),
                             buttons: [L("Create"), L("Choose Another Folder…"), L("Stop")])
            switch gateway.ask(q) {
            case 0: return true
            case 1:
                guard let u = gateway.chooseFolder(message: L("Choose where to put the contents of “%@”.", archive.lastPathComponent)) else { return false }
                dest = u; return true
            default: return false
            }
        }
        if access(dest.path, W_OK) != 0, !PrivacyCheck.isProtected(dest.path) {
            let q = Question(title: L("“%@” can't be extracted to “%@”", archive.lastPathComponent, dest.lastPathComponent),
                             text: L("You don't have permission to write there, or the disk is read-only."),
                             buttons: [L("Extract to Desktop"), L("Choose Another Folder…"), L("Stop")], warning: true)
            switch gateway.ask(q) {
            case 0: dest = fm.urls(for: .desktopDirectory, in: .userDomainMask)[0]; return true
            case 1:
                guard let u = gateway.chooseFolder(message: L("Choose where to put the contents of “%@”.", archive.lastPathComponent)) else { return false }
                dest = u; return true
            default: return false
            }
        }
        return true
    }

    /// nil: the user stopped. .some(nil): no old names (or nothing to choose). .some(c): use c.
    private func chooseEncoding(_ archive: URL, settings s: ArchiverCore.Settings) -> NameEncoding.Candidate?? {
        guard Inspector.hasCheapListing(archive).zip, let raw = try? Inspector.rawNames(archive), !raw.isEmpty else { return .some(nil) }
        if s.encodingMode == .fixed, let c = NameEncoding.candidate(id: s.fixedEncoding) { return .some(c) }
        let g = NameEncoding.guess(raw)
        if s.encodingMode == .askWhenUnsure, g.confidence < s.encodingConfidence {
            guard let c = gateway.askEncoding(archiveName: archive.lastPathComponent, guess: g,
                                              preview: { c in (try? Inspector.names(archive, encoding: c)) ?? [] }) else { return nil }
            return .some(c)
        }
        return .some(g.best)
    }

    private func questions(settings s: ArchiverCore.Settings) -> ExtractQuestions {
        var q = ExtractQuestions()
        let gw = gateway
        q.onLimit = { kind in Self.askLimit(kind, gateway: gw) }
        q.onConflict = { c in gw.askConflict(c) }
        if s.askOnErrors {
            q.onEntryError = { path, why in
                switch gw.ask(Question(title: L("“%@” couldn't be extracted", SafePath.displayName(path)), text: why,
                                       buttons: [L("Continue"), L("Continue for All"), L("Stop")], warning: true)) {
                case 0: return .carryOn
                case 1: return .carryOnForAll
                default: return .stop
                }
            }
        }
        return q
    }

    /// After a fully successful extraction: the archive (all its parts) and showing the result (G-A2.33, G-A2.34).
    private func after(_ r: ExtractResult, archive: URL, plan: ExtractPlan) {
        var action = plan.archiveAfter
        let parts = ArchiveNaming.volumeSet(of: archive)
        if action == .ask {
            // A split set: every part is named, and only those go (G-A6.11).
            let text = parts.count > 1
                ? L("Everything in it was extracted without errors. All %d parts go: %@.", parts.count, parts.map(\.lastPathComponent).joined(separator: ", "))
                : L("Everything in it was extracted without errors.")
            switch askRemembered(Question(title: L("Move “%@” to the Trash?", archive.lastPathComponent),
                                          text: text,
                                          buttons: [L("Keep"), L("Move to Trash")]), id: "trash-after-extract") {
            case 1: action = .trash
            default: action = .leave
            }
        }
        switch action {
        case .leave, .ask: break
        case .trash: for p in parts { try? gateway.trash(p) }
        case .moveToFolder:
            if !plan.archiveMoveFolder.isEmpty {
                let folder = URL(fileURLWithPath: plan.archiveMoveFolder, isDirectory: true)
                for p in parts {
                    let target = folder.appendingPathComponent(ArchiveNaming.unique(p.lastPathComponent, in: folder))
                    try? FileManager.default.moveItem(at: p, to: target)
                }
            }
        }
        switch plan.reveal {
        case .nothing: break
        case .reveal: if !r.placed.isEmpty { gateway.reveal(r.placed) }
        case .open: if r.placed.count == 1 { gateway.openItem(r.placed[0]) } else if !r.placed.isEmpty { gateway.reveal(r.placed) }
        }
    }

    /// Compresses with the default preset, next to the items by the settings' rule: the one-step compress from
    /// Finder, a drop or a menu. It never adds into an existing archive: a taken name becomes "name 2".
    func compress(_ items: [URL], cancel: CancelToken, progress: @escaping (JobProgress) -> Void) -> JobOutcome {
        compress(plan: CompressPlan(items: items, preset: settings().defaultPreset, settings: settings()), cancel: cancel, progress: progress)
    }

    func compress(plan: CompressPlan, cancel: CancelToken, progress: @escaping (JobProgress) -> Void) -> JobOutcome {
        guard let first = plan.items.first else { return .cancelled }
        for u in plan.items { if let gone = Self.missing(u) { return gone } }
        let s = settings()
        var options = plan.options
        options.threads = Self.threads(s)
        // 1. Where (G-A1.13): by rule, falling back to a chosen folder when that one can't be written.
        guard var folder = plan.folder ?? resolveCreateFolder(first, settings: s) else { return .cancelled }
        if access(folder.path, W_OK) != 0 {
            guard let other = gateway.chooseFolder(message: L("“%@” can't be written to. Choose where to save the archive.", folder.lastPathComponent)) else { return .cancelled }
            folder = other
        }
        // 2. Name (G-A1.11, G-A1.12, G-A1.23).
        let base = plan.baseName ?? NameTemplate.render(plan.items.count == 1 ? s.nameTemplateOne : s.nameTemplateMany,
                                                        items: plan.items, keepItemExtension: s.keepItemExtension || plan.doubleExtension)
        let zipx = plan.zipx && options.format == .zip && (options.effectiveMethod?.needsModernZipTool ?? false)
        let target = folder.appendingPathComponent(NameTemplate.fileName(base: base, format: options.format, zipx: zipx))
        // 3. An existing archive of that name.
        switch plan.whenExists {
        case .newName: break
        case .replace: options.replaceExisting = true
        case .update(let m):
            if FileManager.default.fileExists(atPath: target.path) {
                if m == .sync {
                    let q = Question(title: L("Synchronize “%@”?", target.lastPathComponent),
                                     text: L("Items in the archive that are not among the items you chose will be removed from it."),
                                     buttons: [L("Synchronize"), L("Cancel")], warning: true)
                    if gateway.ask(q) != 0 { return .cancelled }
                }
                options.update = m
            }
        }
        // 4. Free space (G-A1.61): the archive is written next to its final place, so one disk to check.
        let free = Extractor.freeSpace(folder)
        let need = Self.inputSize(plan.items, cap: free + 1)
        if !plan.spaceChecked, free > 0, need > free {
            let q = Question(title: L("There may not be enough free space"),
                             text: L("The items to compress take %@, and only %@ is free on that disk. The archive may still fit if it compresses well.",
                                     ByteFormat.string(need), ByteFormat.string(free)),
                             buttons: [L("Continue Anyway"), L("Stop")], warning: true)
            if gateway.ask(q) != 0 { return .cancelled }
        }
        // 5. Create.
        let gw = gateway
        let rule = s.unreadableRule
        let onUnreadable: (String, String) -> Creator.UnreadableAnswer = { path, why in
            switch rule {
            case .skip: return .skipAll
            case .stop: return .stop
            case .ask:
                switch gw.ask(Question(title: L("“%@” can't be read", SafePath.displayName(path)), text: why,
                                       buttons: [L("Skip"), L("Skip All"), L("Retry"), L("Stop")], warning: true)) {
                case 0: return .skip
                case 1: return .skipAll
                case 2: return .retry
                default: return .stop
                }
            }
        }
        var r: CreateResult
        do {
            r = try creator.create(from: plan.items, at: target, options: options, cancel: cancel, onUnreadable: onUnreadable, progress: progress)
        } catch ArchiveError.cancelled {
            return .cancelled
        } catch let e as ArchiveError {
            return .failed(e, item: first)
        } catch {
            return .failed(.other(error.localizedDescription), item: first)
        }
        rememberCreateFolder(r.archive.deletingLastPathComponent())
        // 6. Test (G-A1.55, G-A7.2): always when originals are to be removed.
        let removing = plan.sourcesAfter != .leave
        if plan.testAfter || removing {
            progress(JobProgress(currentName: r.archive.lastPathComponent, doneBytes: 0, totalBytes: 1, entries: 0, phase: .testing))
            let t = try? Inspector.test(r.archive, passwords: options.password.map { [$0] } ?? [], cancel: cancel)
            r.testPassed = t?.isOK ?? false
            if r.testPassed == false { r.notes.append(L("The test of the new archive found errors. The originals were not touched.")) }
        }
        // 7. Checksum file (G-A7.4).
        if plan.checksum, let sum = Checksum.sha256(r.archive) {
            let file = r.archive.appendingPathExtension("sha256")
            try? (sum + "  " + r.archive.lastPathComponent + "\n").write(to: file, atomically: true, encoding: .utf8)
        }
        // 8. Originals (G-A1.56, G-A9.26): only after full success, only files unchanged since they were read.
        if removing, r.skipped.isEmpty, r.testPassed != false {
            handleSources(plan, result: &r)
        } else if removing {
            r.notes.append(L("Because of the problems listed, the originals were not touched."))
        }
        if plan.reveal { gateway.reveal([r.archive]) }
        if plan.mail { gateway.mail([r.archive]) }
        return .compressed(r)
    }

    private func resolveCreateFolder(_ first: URL, settings s: ArchiverCore.Settings) -> URL? {
        let next = first.deletingLastPathComponent()
        switch s.createDestination {
        case .nextToItems: return next
        case .ask: return gateway.chooseFolder(message: L("Choose where to save the archive."))
        case .fixedFolder: return s.createFixedFolder.isEmpty ? next : URL(fileURLWithPath: s.createFixedFolder, isDirectory: true)
        case .lastFolder: return s.lastCreateFolder.isEmpty ? next : URL(fileURLWithPath: s.lastCreateFolder, isDirectory: true)
        }
    }

    /// Called with the folder of every new archive ("the last folder used").
    var rememberCreateFolder: (URL) -> Void = { _ in }

    private func handleSources(_ plan: CompressPlan, result r: inout CreateResult) {
        let q = Question(title: plan.sourcesAfter == .trash ? L("Move the originals to the Trash?") : L("Move the originals to “%@”?", (plan.sourcesFolder as NSString).lastPathComponent),
                         text: L("“%@” was created without errors. %d items were compressed.", r.archive.lastPathComponent, plan.items.count),
                         buttons: [plan.sourcesAfter == .trash ? L("Move to Trash") : L("Move"), L("Keep Them")])
        guard askRemembered(q, id: "sources-after") == 0 else { return }
        var kept = 0
        for input in plan.items {
            let prefix = input.path + "/"
            let inside = r.sources.filter { $0.url.path == input.path || $0.url.path.hasPrefix(prefix) }
            guard inside.allSatisfy(\.isUnchanged) else { kept += 1; continue }
            switch plan.sourcesAfter {
            case .leave: break
            case .trash: try? gateway.trash(input)
            case .moveToFolder:
                let folder = URL(fileURLWithPath: plan.sourcesFolder, isDirectory: true)
                try? FileManager.default.moveItem(at: input, to: folder.appendingPathComponent(ArchiveNaming.unique(input.lastPathComponent, in: folder)))
            }
        }
        if kept > 0 { r.notes.append(L("%d originals changed while they were compressed and were left where they are.", kept)) }
    }

    /// Threads per job from the performance settings (G-A9.45, G-A12.7). 0 = the engine decides.
    static func threads(_ s: ArchiverCore.Settings) -> Int {
        if s.threadsPerJob > 0 { return s.threadsPerJob }
        let cores = ProcessInfo.processInfo.activeProcessorCount
        switch s.energyMode {
        case .faster: return cores
        case .balanced: return 0
        case .gentler: return max(1, cores / 4)
        }
    }

    /// Total size of the inputs, stopping once it passes `cap`.
    static func inputSize(_ items: [URL], cap: Int64) -> Int64 {
        var total: Int64 = 0
        let fm = FileManager.default
        for u in items {
            if !ArchiveNaming.isDirectory(u) {
                total += ((try? fm.attributesOfItem(atPath: u.path))?[.size] as? Int64) ?? 0
                continue
            }
            let e = fm.enumerator(at: u, includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey], options: [], errorHandler: { _, _ in true })
            while let f = e?.nextObject() as? URL {
                total += Int64((try? f.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0)
                if total > cap { return total }
            }
        }
        return total
    }

    func test(_ archive: URL, skipEncrypted: Bool = false, cancel: CancelToken, progress: @escaping (JobProgress) -> Void = { _ in }) -> JobOutcome {
        if let gone = Self.missing(archive) { return gone }
        do {
            if skipEncrypted {
                return .tested(try Inspector.test(archive, skipEncrypted: true, cancel: cancel, progress: progress), archive: archive)
            }
            guard let (t, _) = try withRebuild(archive, { try keeper.run(archive, { pw in try Inspector.test(archive, passwords: pw, cancel: cancel, progress: progress) }) })
            else { return .cancelled }
            return .tested(t, archive: archive)
        } catch ArchiveError.cancelled {
            return .cancelled
        } catch let e as ArchiveError {
            return .failed(e, item: archive)
        } catch {
            return .failed(.other(error.localizedDescription), item: archive)
        }
    }

    /// Converts one archive (G-A12.1). Passwords go through the keeper like any opening; each candidate is tried
    /// on its own so "keep the password" knows which one opened it.
    func convert(_ archive: URL, options: ConvertOptions, given: [String] = [], cancel: CancelToken, progress: @escaping (JobProgress) -> Void = { _ in }) -> JobOutcome {
        if let gone = Self.missing(archive) { return gone }
        let converter = Converter(staging: staging, trash: { [gateway] in try gateway.trash($0) })
        var q = ExtractQuestions()
        q.onLimit = { [gateway] kind in Self.askLimit(kind, gateway: gateway) }
        do {
            guard let (r, _) = try withRebuild(archive, {
                try keeper.run(archive, given: given) { pws -> ConvertResult in
                    if pws.isEmpty { return try converter.convert(archive, options: options, cancel: cancel, ask: q, progress: progress) }
                    var last: Error = ArchiveError.passwordRequired(name: archive.lastPathComponent)
                    for p in pws {
                        do { return try converter.convert(archive, options: options, password: p, cancel: cancel, ask: q, progress: progress) }
                        catch let e as ArchiveError where e.isPasswordProblem { last = e }
                    }
                    throw last
                }
            }) else { return .cancelled }
            return .converted(r)
        } catch ArchiveError.cancelled {
            return .cancelled
        } catch let e as ArchiveError {
            return .failed(e, item: archive)
        } catch {
            return .failed(.other(error.localizedDescription), item: archive)
        }
    }

    /// A RAR set with a missing part and `.rev` recovery volumes next to it: offers to rebuild the missing parts,
    /// then tries once more (G-A6.13).
    func withRebuild<T>(_ archive: URL, _ body: () throws -> T) throws -> T {
        do { return try body() }
        catch let e as ArchiveError where e.isMissingPart {
            guard UnRAR.isRAR(archive), !UnRAR.recoveryVolumes(for: archive).isEmpty else { throw e }
            guard UnRAR.isAvailable else {
                throw ArchiveError.unsupported(name: archive.lastPathComponent,
                                               detail: L("a part is missing. Recovery volumes (.rev) are next to it, but rebuilding parts needs the unRAR part of {app}, which is turned off in Settings › Advanced or missing."))
            }
            let q = Question(title: L("Rebuild the missing parts of “%@”?", archive.lastPathComponent),
                             text: e.message + "\n\n" + L("Recovery volumes (.rev) were found next to it. {app} can use them to rebuild the missing parts in the same folder."),
                             buttons: [L("Rebuild"), L("Cancel")])
            guard gateway.ask(q) == 0 else { throw e }
            try UnRAR.rebuild(archive)
            return try body()
        }
    }

    /// Repair… or Test Only (G-A7.6). Never asks for a password: encrypted entries are copied as they are.
    func repair(_ archive: URL, testOnly: Bool, cancel: CancelToken, progress: @escaping (JobProgress) -> Void = { _ in }) -> JobOutcome {
        if let gone = Self.missing(archive) { return gone }
        do {
            let r = testOnly ? try Repairer.scanZip(archive, cancel: cancel, progress: progress)
                             : try Repairer.repairZip(archive, staging: staging, cancel: cancel, progress: progress)
            return .repaired(r, archive: archive)
        } catch ArchiveError.cancelled {
            return .cancelled
        } catch let e as ArchiveError {
            return .failed(e, item: archive)
        } catch {
            return .failed(.other(error.localizedDescription), item: archive)
        }
    }

    /// A question with "Don't ask again": a remembered answer is used without asking (G-A10.36).
    func askRemembered(_ q: Question, id: String) -> Int {
        if let a = settings().rememberedAnswers[id], a >= 0, a < q.buttons.count { return a }
        let (a, remember) = gateway.askRemembering(q)
        if remember { rememberAnswer(id, a) }
        return a
    }

    /// The input of a job is gone by the time it starts (G-A10.26).
    static func missing(_ u: URL) -> JobOutcome? {
        FileManager.default.fileExists(atPath: u.path) ? nil
            : .failed(.other(L("“%@” is no longer there. It may have been moved, renamed or deleted.", u.lastPathComponent)), item: u)
    }

    /// The archive-bomb question (G-A2.50, G-A10.33): continue only when the user says so; Stop is the default. The
    /// memory question (G-A9.39) offers Allow first.
    static func askLimit(_ kind: LimitKind, gateway: SystemGateway) -> Bool {
        if case .memory(let name, let needed) = kind {
            return gateway.ask(Question(title: L("Allow %@ of memory?", ByteFormat.string(needed)),
                                        text: L("Unpacking “%@” needs about %@ of memory, more than the limit set in Settings › Advanced. Allowing it lasts until {app} quits.", SafePath.displayName(name), ByteFormat.string(needed)),
                                        buttons: [L("Allow"), L("Stop")], warning: true)) == 0
        }
        return gateway.ask(Question(title: L("Stop extracting?"), text: kind.message + "\n\n" + L("Stop unless you trust this archive."),
                             buttons: [L("Stop"), L("Continue")], warning: true)) == 1
    }

    // MARK: Errors outside jobs

    func presentError(_ e: ArchiveError, item: URL) {
        switch e {
        case .privacyBlocked:
            // G-A10.22: privacy refusals say what to allow and open the right page.
            if gateway.ask(Question(title: L("{app} needs your permission"), text: e.message,
                                    buttons: [L("Open System Settings"), L("Cancel")], warning: true)) == 0 {
                gateway.open(PrivacyCheck.settingsURL)
            }
        default:
            _ = gateway.ask(Question(title: L("“%@” couldn't be finished", item.lastPathComponent), text: e.message,
                                     buttons: [L("OK")], warning: true))
        }
    }
}

enum PrivacyCheck {
    static let settingsURL = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_FilesAndFolders")!
    static func isProtected(_ path: String) -> Bool {
        let home = NSHomeDirectory()
        return ["Desktop", "Documents", "Downloads"].contains { path.hasPrefix(home + "/" + $0) }
    }
}
