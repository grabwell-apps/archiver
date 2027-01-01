import AppKit
import ArchiverCore

/// What AppleScript and Shortcuts can ask for (G-A11.42, G-A11.43, G-A12.12, G-A1.8). Each action runs as an
/// ordinary job, with its progress in the Jobs window, and calls back with the result. Passwords given by a script
/// live only in the job; they are never saved or logged.
struct AutomationFailure: Error, LocalizedError {
    var message: String
    var errorDescription: String? { message }
}

extension AppDelegate {
    typealias Done<T> = (Result<T, AutomationFailure>) -> Void

    private func failure(_ outcome: JobOutcome) -> AutomationFailure {
        switch outcome {
        case .failed(let e, _): return AutomationFailure(message: e.message)
        case .cancelled: return AutomationFailure(message: L("The job was stopped."))
        default: return AutomationFailure(message: L("The job didn't finish."))
        }
    }

    /// Runs one job per item and reports once all are done, in the items' order.
    private func each<T>(_ items: [URL], _ start: (URL) -> Job, _ value: @escaping (JobOutcome) -> T?, done: @escaping Done<[T]>) {
        guard !items.isEmpty else { done(.failure(AutomationFailure(message: L("There are no items.")))); return }
        var results = [T?](repeating: nil, count: items.count)
        var firstError: AutomationFailure?
        var left = items.count
        for (i, item) in items.enumerated() {
            let job = start(item)
            job.onFinish = { [weak self] outcome in
                if let v = value(outcome) { results[i] = v } else if firstError == nil { firstError = self?.failure(outcome) }
                left -= 1
                if left == 0 { done(firstError.map { .failure($0) } ?? .success(results.compactMap { $0 })) }
            }
        }
    }

    static func existing(_ urls: [URL]) throws -> [URL] {
        let missing = urls.filter { !FileManager.default.fileExists(atPath: $0.path) }
        if let m = missing.first { throw AutomationFailure(message: L("“%@” doesn't exist.", m.path)) }
        return urls
    }

    // MARK: Compress (G-A1.8: "There are no items to compress" / "Could not compress")

    func automationCompress(_ items: [URL], folder: URL?, name: String?, format: String?, level: Int?, password: String?,
                            done: @escaping Done<URL>) {
        guard !items.isEmpty else { done(.failure(AutomationFailure(message: L("There are no items to compress.")))); return }
        do { _ = try Self.existing(items) } catch let e as AutomationFailure { done(.failure(e)); return } catch {}
        let s = settings.value
        var plan = CompressPlan(items: items, preset: s.defaultPreset, settings: s)
        if let format {
            guard let f = CommandLineTool.format(format) else {
                done(.failure(AutomationFailure(message: L("Unknown format “%@”. Formats: %@.", format, CommandLineTool.formatNames)))); return
            }
            plan.options.format = f
            plan.options.method = nil
        }
        if let level { plan.options.level = CompressionLevel.allCases.last { $0.rawValue <= level } ?? .normal }
        if let password, !password.isEmpty {
            guard plan.options.format.canEncrypt else {
                done(.failure(AutomationFailure(message: L("%@ can't have a password: use zip or 7z.", plan.options.format.displayName)))); return
            }
            plan.options.password = password
        }
        plan.folder = folder
        plan.baseName = name.flatMap { $0.isEmpty ? nil : $0 }
        plan.reveal = false
        plan.mail = false
        let title = items.count == 1 ? L("Compressing “%@”", items[0].lastPathComponent) : L("Compressing %d items", items.count)
        let job = jobs.add(.compress, title: title, item: items[0]) { runner, job in runner.compress(plan: plan, cancel: job.cancel, progress: job.post) }
        job.onFinish = { [weak self] outcome in
            if case .compressed(let r) = outcome { done(.success(r.archive)) }
            else { done(.failure(AutomationFailure(message: L("Could not compress: %@", self?.failure(outcome).message ?? "")))) }
        }
    }

    // MARK: Extract (G-A12.12 unarchive)

    func automationExtract(_ archives: [URL], to folder: URL?, password: String?, done: @escaping Done<[URL]>) {
        do { _ = try Self.existing(archives) } catch let e as AutomationFailure { done(.failure(e)); return } catch {}
        each(archives, { a in
            var p = runner.plan()
            if let folder { p.destination = .folder(folder) } else if case .ask = p.destination { p.destination = .byRule }
            if let password, !password.isEmpty { p.options.passwords = [password] }
            p.reveal = .nothing
            return extractJob(a, plan: p)
        }, { outcome -> [URL]? in
            if case .extracted(let r, _) = outcome { return r.placed }
            return nil
        }, done: { r in done(r.map { $0.flatMap { $0 } }) })
    }

    // MARK: Test

    func automationTest(_ archives: [URL], password: String?, done: @escaping Done<[Bool]>) {
        do { _ = try Self.existing(archives) } catch let e as AutomationFailure { done(.failure(e)); return } catch {}
        each(archives, { a in
            jobs.add(.test, title: L("Testing “%@”", a.lastPathComponent), item: a) { runner, job in
                if let password, !password.isEmpty {
                    do { return .tested(try Inspector.test(a, passwords: [password], cancel: job.cancel, progress: job.post), archive: a) }
                    catch let e as ArchiveError { return .failed(e, item: a) } catch { return .failed(.other("\(error)"), item: a) }
                }
                return runner.test(a, cancel: job.cancel, progress: job.post)
            }
        }, { outcome -> Bool? in
            switch outcome {
            case .tested(let t, _): return t.isOK
            case .failed(let e, _) where DamageHelp.cause(of: e) != nil: return false
            default: return nil
            }
        }, done: done)
    }

    // MARK: List and info (quick: no job)

    func automationList(_ archive: URL, password: String?) throws -> [String] {
        _ = try Self.existing([archive])
        do {
            let tree = try ArchiveListing.load(archive, passwords: password.map { [$0] } ?? [])
            return CommandLineTool.nodes(tree).map { $0.path + ($0.isFolder ? "/" : "") }
        } catch let e as ArchiveError { throw AutomationFailure(message: e.message) }
    }

    struct ArchiveFacts {
        var format: String
        var files: Int
        var folders: Int
        var size: Int64
        var archiveSize: Int64
        var encrypted: Bool
        var comment: String
    }

    func automationInfo(_ archive: URL, password: String?) throws -> ArchiveFacts {
        _ = try Self.existing([archive])
        do {
            let tree = try ArchiveListing.load(archive, passwords: password.map { [$0] } ?? [])
            let all = CommandLineTool.nodes(tree)
            let files = all.filter { !$0.isFolder }
            return ArchiveFacts(format: tree.info.formatName + (tree.info.filters.isEmpty ? "" : " (" + tree.info.filters.joined(separator: ", ") + ")"),
                                files: files.count, folders: all.count - files.count,
                                size: files.reduce(Int64(0)) { $0 + ($1.item?.size ?? 0) }, archiveSize: VolumeSet.totalSize(of: archive),
                                encrypted: tree.info.hasEncryptedEntries || files.contains { $0.item?.isEncrypted == true },
                                comment: tree.archiveComment ?? "")
        } catch let e as ArchiveError { throw AutomationFailure(message: e.message) }
    }

    // MARK: Changes inside an archive (add, remove, new folder)

    func automationEdit(_ archive: URL, changes: [EditChange], password: String?, label: String, done: @escaping Done<URL>) {
        do { _ = try Self.existing([archive]) } catch let e as AutomationFailure { done(.failure(e)); return } catch {}
        guard !changes.isEmpty else { done(.failure(AutomationFailure(message: L("Nothing to change.")))); return }
        let target = EditTarget(levels: [.init(url: archive, entryPath: "", password: password)])
        let edit = ArchiveEdit(changes)
        if let w = archiveWindows.first(where: { $0.url.standardizedFileURL == archive.standardizedFileURL && $0.window?.isVisible == true }) {
            w.apply(edit, label: label, target: target) { ok in
                done(ok ? .success(archive) : .failure(AutomationFailure(message: L("“%@” wasn't changed.", archive.lastPathComponent))))
            }
            return
        }
        let job = jobs.add(.update, title: L("Updating “%@”", archive.lastPathComponent), item: archive) { runner, job in
            runner.update(target, edit: edit, label: label, cancel: job.cancel, progress: job.post)
        }
        job.onFinish = { [weak self] outcome in
            if case .updated = outcome { done(.success(archive)) } else if let self { done(.failure(self.failure(outcome))) }
        }
    }

    // MARK: Convert

    func automationConvert(_ archives: [URL], format: String, keepPassword: Bool, password: String?, done: @escaping Done<[URL]>) {
        do { _ = try Self.existing(archives) } catch let e as AutomationFailure { done(.failure(e)); return } catch {}
        guard let f = CommandLineTool.format(format) else {
            done(.failure(AutomationFailure(message: L("Unknown format “%@”. Formats: %@.", format, CommandLineTool.formatNames)))); return
        }
        let s = settings.value
        var target = s.defaultPreset.options(settings: s)
        target.format = f
        target.method = nil
        target.password = nil
        var o = ConvertOptions(target: target, settings: s)
        o.password = keepPassword ? .keep : .remove
        each(archives, { a in
            jobs.add(.compress, title: L("Converting “%@”", a.lastPathComponent), item: a) { runner, job in
                if let password, !password.isEmpty {
                    do {
                        return .converted(try Converter(staging: runner.staging, trash: { [gateway = self.gateway] in try gateway.trash($0) })
                            .convert(a, options: o, password: password, cancel: job.cancel, progress: job.post))
                    } catch let e as ArchiveError { return .failed(e, item: a) } catch { return .failed(.other("\(error)"), item: a) }
                }
                return runner.convert(a, options: o, cancel: job.cancel, progress: job.post)
            }
        }, { outcome -> URL? in
            if case .converted(let r) = outcome { return r.output }
            return nil
        }, done: done)
    }
}

// MARK: AppleScript commands (the dictionary is Packaging/Scripting.sdef)

/// Base: runs an automation action and suspends the Apple event until its job is done, unless "queued" is true.
class ArchiverScriptCommand: NSScriptCommand {
    var app: AppDelegate? { NSApp.delegate as? AppDelegate }

    var files: [URL] {
        let d = evaluatedArguments?[""] ?? directParameter
        if let u = d as? URL { return [u] }
        if let list = d as? [Any] { return list.compactMap { ($0 as? URL) ?? ($0 as? String).map { URL(fileURLWithPath: $0) } } }
        if let s = d as? String { return [URL(fileURLWithPath: s)] }
        return []
    }
    func arg<T>(_ key: String) -> T? { evaluatedArguments?[key] as? T }
    var queued: Bool { arg("queued") ?? false }

    func fail(_ message: String) -> Any? {
        scriptErrorNumber = errOSAGeneralError
        scriptErrorString = message
        return nil
    }

    /// Starts `body`, which calls back once; returns at once when queued.
    func run<T>(_ body: (@escaping AppDelegate.Done<T>) -> Void, value: @escaping (T) -> Any?) -> Any? {
        if queued { body { _ in }; return nil }
        suspendExecution()
        body { [weak self] r in
            guard let self else { return }
            switch r {
            case .success(let v): self.resumeExecution(withResult: value(v))
            case .failure(let e):
                self.scriptErrorNumber = errOSAGeneralError
                self.scriptErrorString = e.message
                self.resumeExecution(withResult: nil)
            }
        }
        return nil
    }
}

@objc(ArchiverCompressCommand)
final class CompressScriptCommand: ArchiverScriptCommand {
    override func performDefaultImplementation() -> Any? {
        guard let app else { return nil }
        let folder: URL? = arg("folder")
        return run({ app.automationCompress(files, folder: folder, name: arg("name"), format: arg("format"), level: arg("level"), password: arg("password"), done: $0) },
                   value: { $0 })
    }
}

@objc(ArchiverExtractCommand)
final class ExtractScriptCommand: ArchiverScriptCommand {
    override func performDefaultImplementation() -> Any? {
        guard let app else { return nil }
        var folder: URL? = arg("folder")
        // "destination": same as archive (default), desktop, or the user's default rule.
        if folder == nil, let d: String = arg("destination") {
            switch d.lowercased() {
            case "desktop": folder = FileManager.default.urls(for: .desktopDirectory, in: .userDomainMask).first
            case "archive", "same as archive": folder = files.first?.deletingLastPathComponent()
            default: break
            }
        }
        return run({ app.automationExtract(files, to: folder, password: arg("password"), done: $0) }, value: { $0 })
    }
}

@objc(ArchiverTestCommand)
final class TestScriptCommand: ArchiverScriptCommand {
    override func performDefaultImplementation() -> Any? {
        guard let app else { return nil }
        let many = files.count > 1
        return run({ app.automationTest(files, password: arg("password"), done: $0) }, value: { many ? ($0.map { NSNumber(value: $0) } as Any) : (NSNumber(value: $0.first ?? false) as Any) })
    }
}

@objc(ArchiverListCommand)
final class ListScriptCommand: ArchiverScriptCommand {
    override func performDefaultImplementation() -> Any? {
        guard let app, let f = files.first else { return fail(L("Name an archive.")) }
        do { return try app.automationList(f, password: arg("password")) } catch let e as AutomationFailure { return fail(e.message) } catch { return fail("\(error)") }
    }
}

@objc(ArchiverAddCommand)
final class AddScriptCommand: ArchiverScriptCommand {
    override func performDefaultImplementation() -> Any? {
        guard let app, let archive: URL = arg("archive") else { return fail(L("Say which archive to add to.")) }
        let inside: String = (arg("inside") ?? "").trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let changes = files.map { EditChange.add($0, as: inside.isEmpty ? $0.lastPathComponent : inside + "/" + $0.lastPathComponent) }
        return run({ app.automationEdit(archive, changes: changes, password: arg("password"), label: L("Add"), done: $0) }, value: { $0 })
    }
}

@objc(ArchiverRemoveCommand)
final class RemoveScriptCommand: ArchiverScriptCommand {
    override func performDefaultImplementation() -> Any? {
        guard let app, let archive: URL = arg("archive") else { return fail(L("Say which archive to remove from.")) }
        let names: [String] = (directParameter as? [String]) ?? (directParameter as? String).map { [$0] } ?? []
        return run({ app.automationEdit(archive, changes: names.map { .delete($0) }, password: arg("password"), label: L("Delete"), done: $0) }, value: { $0 })
    }
}

@objc(ArchiverNewFolderCommand)
final class NewFolderScriptCommand: ArchiverScriptCommand {
    override func performDefaultImplementation() -> Any? {
        guard let app, let archive: URL = arg("archive"), let name = directParameter as? String, !name.isEmpty else { return fail(L("Give the folder's name and the archive.")) }
        return run({ app.automationEdit(archive, changes: [.newFolder(name)], password: arg("password"), label: L("New Folder"), done: $0) }, value: { $0 })
    }
}

@objc(ArchiverConvertCommand)
final class ConvertScriptCommand: ArchiverScriptCommand {
    override func performDefaultImplementation() -> Any? {
        guard let app, let format: String = arg("format") else { return fail(L("Say which format to convert to.")) }
        let keep: Bool = arg("keepPassword") ?? true
        return run({ app.automationConvert(files, format: format, keepPassword: keep, password: arg("password"), done: $0) }, value: { $0 })
    }
}

// MARK: Shortcuts (the actions are in ShortcutsActions.swift)

extension AppDelegate {
    /// Connects the Shortcuts actions to the automation actions above.
    func connectShortcuts() {
        func wait<T>(_ body: @escaping (@escaping Done<T>) -> Void) async throws -> T {
            try await withCheckedThrowingContinuation { c in
                DispatchQueue.main.async { body { r in c.resume(with: r.mapError { ShortcutsActionError(message: $0.message) as Error }) } }
            }
        }
        func onMain<T>(_ body: @escaping () throws -> T) throws -> T {
            if Thread.isMainThread { return try body() }
            return try DispatchQueue.main.sync { try body() }
        }
        ShortcutsBridge.compress = { [weak self] files, format, folder, name, password in
            guard let self else { throw ShortcutsActionError(message: L("The app is quitting.")) }
            return try await wait { self.automationCompress(files, folder: folder, name: name, format: format, level: nil, password: password, done: $0) }
        }
        ShortcutsBridge.extract = { [weak self] archives, folder, password in
            guard let self else { throw ShortcutsActionError(message: L("The app is quitting.")) }
            return try await wait { self.automationExtract(archives, to: folder, password: password, done: $0) }
        }
        ShortcutsBridge.test = { [weak self] archives, password in
            guard let self else { throw ShortcutsActionError(message: L("The app is quitting.")) }
            return try await wait { self.automationTest(archives, password: password, done: $0) }
        }
        ShortcutsBridge.list = { [weak self] archive, password in
            guard let self else { return [] }
            do { return try onMain { try self.automationList(archive, password: password) } }
            catch let e as AutomationFailure { throw ShortcutsActionError(message: e.message) }
        }
        ShortcutsBridge.info = { [weak self] archive, password in
            guard let self else { return "" }
            do {
                let f = try onMain { try self.automationInfo(archive, password: password) }
                var lines = [L("Format: %@", f.format), L("Files: %d", f.files), L("Folders: %d", f.folders),
                             L("Size: %@", ByteFormat.string(f.size)), L("Archive size: %@", ByteFormat.string(f.archiveSize)),
                             L("Encrypted: %@", f.encrypted ? L("yes") : L("no"))]
                if !f.comment.isEmpty { lines.append(L("Comment: %@", f.comment)) }
                return lines.joined(separator: "\n")
            } catch let e as AutomationFailure { throw ShortcutsActionError(message: e.message) }
        }
        ShortcutsBridge.open = { [weak self] archives in DispatchQueue.main.async { self?.browse(archives) } }
    }
}
