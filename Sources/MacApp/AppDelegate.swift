import AppKit
import SwiftUI
import UniformTypeIdentifiers
import ArchiverCore

/// The app: menus, the start window, opening files (double-click, Dock drop, Open…), launch checks and jobs.
final class AppDelegate: NSObject, NSApplicationDelegate {
    let gateway: SystemGateway
    let settings: SettingsModel
    let staging: StagingRegistry
    let runner: JobRunner
    let support: URL
    let jobs: JobCenter
    let logs: LogStore
    /// Kept and saved passwords (M7).
    let keeper: PasswordKeeper
    private var lockTimer: Timer?
    private var jobsWindow: JobsWindowController?
    private var transcriptWindow: NSWindow?
    private var transcriptModel: TranscriptModel?
    private let dockTile = DockTile()
    private var quitWhenDone = false
    var didFinishLaunching = false
    /// Opened by double-clicking an archive, a Dock drop or a Service, not by the user starting the app (G-A11.29).
    var launchedForJobs = false
    var startWindow: NSWindow?
    private var settingsWindow: SettingsWindowController?
    private var aboutWindow: NSWindow?
    private var crashMarker: CrashMarker
    let dynamicMenus = DynamicMenus()
    /// Archive windows (M5) and the cache their entries are taken out to.
    var archiveWindows: [ArchiveWindowController] = []
    /// G-A9.40: the app's own cache folder, or a hidden folder in the chosen working folder (read at launch).
    lazy var entryCache: EntryCache = {
        let chosen = settings.value.workFolder
        let folder = !chosen.isEmpty && FileManager.default.isWritableFile(atPath: chosen)
            ? URL(fileURLWithPath: chosen).appendingPathComponent(".archiver-cache", isDirectory: true)
            : support.appendingPathComponent("Cache", isDirectory: true)
        return EntryCache(folder: folder, staging: staging)
    }()
    /// Entries opened from archives and watched for saving (M6).
    lazy var editWatcher: EditWatcher = {
        let w = EditWatcher(gateway: gateway, settings: { [settings] in settings.snapshot })
        w.writeBack = { [weak self] item, done in self?.writeBack(item, done: done) ?? done(false) }
        return w
    }()
    var supportFolder: URL { support }
    var findWindow: NSWindowController?
    /// Items collected from several Finder selections for one new archive (G-A8.14).
    let collection = Collection()
    var collectionWindow: NSWindowController?
    var convertWindows: [NSWindowController] = []
    // M11: menu bar icon, Drop Bar, collect mode, the welcome holding the first archive.
    var statusItem: NSStatusItem?
    lazy var statusMenuDelegate: StatusMenuDelegate = { let d = StatusMenuDelegate(); d.app = self; return d }()
    var dropBar: NSPanel?
    var collectTimer: Timer?
    var lastChangeCount = 0
    var welcomeHeld: [URL]?
    var welcomeEnabled = !SelfTest.isRunning
    var welcome: NSWindow?
    let helpModel = HelpModel()
    lazy var schedules = SchedulesModel(store: ScheduleStore(folder: support), gateway: gateway, staging: staging, tool: bundledTool)
    var schedulesWindow: NSWindow?
    var assistantWindow: NSWindow?
    var helpWindow: NSWindow?
    lazy var services = ServicesProvider(app: self)

    init(gateway: SystemGateway, defaults: UserDefaults, support: URL) {
        self.gateway = gateway
        self.support = support
        let store = SettingsStore(defaults: defaults)
        // Expert keys and administrator locks come from the app's own domain only (never in tests).
        if defaults === UserDefaults.standard, let id = Bundle.main.bundleIdentifier {
            store.readOverrides = SettingsStore.systemOverrides(defaults: defaults, domain: id)
        }
        settings = SettingsModel(store: store, gateway: gateway)
        staging = StagingRegistry(folder: support)
        crashMarker = CrashMarker(folder: support)
        let model = settings
        // The Keychain only for the real app; the self-test's scratch settings get a store in memory.
        let live = defaults === UserDefaults.standard
        keeper = PasswordKeeper(gateway: gateway, store: live ? KeychainSecretStore() : MemorySecretStore(),
                                settings: { model.snapshot }, forbidden: live && PasswordKeeper.policyForbidsSaving)
        runner = JobRunner(gateway: gateway, staging: staging, settings: { model.snapshot }, keeper: keeper)
        logs = LogStore(folder: support.appendingPathComponent("Logs", isDirectory: true))
        jobs = JobCenter(runner: runner, gateway: gateway, logs: logs, settings: { model.snapshot })
        super.init()
        dynamicMenus.app = self
        settings.clearTemporary = { [weak self] in self?.clearTemporaryFiles() ?? 0 }
        runner.rememberCreateFolder = { url in
            DispatchQueue.main.async { model.value.lastCreateFolder = url.path }
        }
        runner.rememberAnswer = { id, answer in
            DispatchQueue.main.async { model.value.rememberedAnswers[id] = answer }
        }
        jobs.window = { [weak self] show in self?.showJobsWindow(show) }
        jobs.dock = { [weak self] st in self?.dockTile.show(st) }
        jobs.onIdle = { [weak self] in self?.jobsIdle() }
        keeper.rememberShowOnOpen = { show in DispatchQueue.main.async { model.value.showPasswordOnOpen = show } }
        runner.rememberDestination = { url in
            DispatchQueue.main.async {
                var recent = model.value.recentDestinations.filter { $0 != url.path }
                recent.insert(url.path, at: 0)
                model.value.recentDestinations = Array(recent.prefix(8))
                model.value.lastExtractFolder = url.path
            }
        }
    }

    // MARK: Launch and quit

    func applicationWillFinishLaunching(_ notification: Notification) {
        NSApp.mainMenu = MainMenu.build(target: self)
        SettingsModel.apply(settings.value.appearance)
        installURLHandler()
        connectShortcuts()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        didFinishLaunching = true
        // Leftovers of jobs that never finished (a crash, a forced quit) are removed in the background.
        let staging = self.staging
        let logs = self.logs
        DispatchQueue.global(qos: .utility).async {
            _ = staging.cleanLeftovers()
            logs.purge = self.settings.snapshot.logPurge
            logs.purgeIfDue(force: true)
        }
        if NSClassFromString("XCTestCase") == nil, Bundle.main.bundleIdentifier != nil { Notifier.shared.setUp() }
        if settings.store.lastLoadFailed {
            _ = gateway.ask(Question(title: L("Settings couldn't be read"),
                                     text: L("{app} is using its standard settings. Your earlier settings are kept and are not overwritten until you change something."),
                                     buttons: [L("OK")], warning: true))
        }
        if crashMarker.begin(), let url = CrashMarker.reportURL() {
            offerCrashReport(url)
        }
        checkWhereAppRuns()
        startPasswordLocks()
        startFinderMenu()
        applyShellSettings(settings.value, nil)
        watchWindowsForDock()
        HelpButton.open = { [weak self] in self?.showHelp($0) }
        schedules.syncAll()
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in self?.checkForUpdatesIfDue() }
        NSApp.servicesProvider = services
        NSUpdateDynamicServices()
        // Copies left by a forced quit (opened entries, undo copies) are removed (G-A13.27).
        entryCache.clearAll()
        try? FileManager.default.removeItem(at: support.appendingPathComponent("Undo", isDirectory: true))
        if !launchedForJobs {
            if !reopenWindows(), settings.value.launchWindow == .startWindow { showStartWindow() }
            if !settings.value.firstRunDone { showWelcome() }
        }
        if !launchedForJobs { showWhatsNewIfUpdated() } else { settings.value.lastVersionSeen = AppIdentity.version }
    }

    func applicationWillTerminate(_ notification: Notification) {
        keeper.lockSaved()
        keeper.forgetSession()
        rememberOpenWindows()
        editWatcher.stop()
        entryCache.clearAll()
        DiskImages.detachAll()
        try? FileManager.default.removeItem(at: support.appendingPathComponent("Undo", isDirectory: true))
        crashMarker.end()
    }

    /// Clicking the Dock icon: the progress window while jobs run (G-A10.11), else the start window.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        if jobs.isBusy || !jobs.jobs.isEmpty { jobs.showWindow(); return true }
        if !hasVisibleWindows { launchedForJobs = false; showStartWindow() }
        return true
    }

    func applicationDidBecomeActive(_ notification: Notification) { jobs.appBecameActive() }

    /// Quitting while jobs run (G-A10.16).
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        // Opened entries saved but not yet in their archives (G-A4.13).
        let pending = quitWhenDone ? [] : editWatcher.pending()
        if !pending.isEmpty {
            let title = pending.count == 1 ? L("“%@” was changed but isn't in its archive yet", pending[0].name)
                                           : L("%d opened items were changed but aren't in their archives yet", pending.count)
            switch gateway.ask(Question(title: title, text: L("Update the archives before quitting?"),
                                        buttons: [L("Update and Quit"), L("Quit Without Updating"), L("Cancel")])) {
            case 0:
                quitWhenDone = true
                editWatcher.writeAll(pending) { _ in }
                return .terminateCancel
            case 1: editWatcher.dismiss(pending)
            default: return .terminateCancel
            }
        }
        guard jobs.isBusy, !quitWhenDone else { return .terminateNow }
        switch jobs.askQuit() {
        case .stopAndQuit:
            jobs.stopAll()
            return .terminateNow
        case .quitWhenDone:
            quitWhenDone = true
            jobs.showWindow()
            return .terminateCancel
        case .dontQuit:
            return .terminateCancel
        }
    }

    /// G-A9.9: quit when the last window closes, when chosen (never while jobs run).
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        settings.value.quitAfterLastWindow && !jobs.isBusy
    }

    /// G-A10.41: nothing is sent by itself; after an unexpected end the user may open a prefilled issue.
    private func offerCrashReport(_ url: URL) {
        let q = Question(title: L("{app} quit unexpectedly last time"),
                         text: L("You can report it on GitHub. The report opens in your browser; nothing is sent until you submit it there, and you can add the crash log from Console if you like."),
                         buttons: [L("Not Now"), L("Report the Problem…")])
        if gateway.ask(q) == 1 { gateway.open(url) }
    }

    /// G-A10.23 / G-A11.26: running from the disk image or Downloads keeps the Finder and Quick Look extensions
    /// from loading, so offer to move the app to Applications.
    private func checkWhereAppRuns() {
        let path = Bundle.main.bundlePath
        guard path.hasSuffix(".app"), LaunchChecks.runsFromTemporaryPlace(path) else { return }
        let q = Question(title: L("Move {app} to Applications?"),
                         text: L("{app} is running from a disk image or the Downloads folder. Its Finder menu and previews only work once it is in Applications."),
                         buttons: [L("Move to Applications"), L("Not Now")])
        guard gateway.ask(q) == 0 else { return }
        if !gateway.moveToApplications(Bundle.main.bundleURL) {
            _ = gateway.ask(Question(title: L("{app} couldn't be moved"),
                                     text: L("Drag {app} into the Applications folder in Finder, then open it from there."),
                                     buttons: [L("OK")], warning: true))
        }
    }

    // MARK: Opening files

    private var pendingOpen: [URL] = []
    private var pendingFlip = false

    /// Double-click, Dock drop, Open With. Inputs arriving within 0.4 s become one job (G-A13.31); ⌥ held flips
    /// between extracting and showing the Extract window for that one time (G-A2.2, G-A8.24).
    func application(_ sender: NSApplication, open urls: [URL]) {
        if !didFinishLaunching { launchedForJobs = true }
        if settings.value.bringToFrontForJobs { NSApp.activate(ignoringOtherApps: true) }
        if NSEvent.modifierFlags.contains(.option) { pendingFlip = true }
        let first = pendingOpen.isEmpty
        pendingOpen += urls
        if first {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [self] in
                let batch = pendingOpen, flip = pendingFlip
                pendingOpen = []; pendingFlip = false
                handle(batch, flip: flip)
            }
        }
    }

    /// Routes items by the drop setting (G-A9.11): archives are extracted (or opened per the open setting),
    /// everything else is compressed into one ZIP next to it (as Archive Utility does).
    func handle(_ urls: [URL], flip: Bool = false) {
        if holdUntilWelcome(urls) { return }
        let s = settings.value
        var route = Routing.split(urls, extraExtensions: s.extraArchiveExtensions, notArchive: s.notArchiveExtensions)
        switch s.dropAction {
        case .automatic: break
        case .compress: route = ([], urls)
        case .extract: route = (urls.filter { !ArchiveNaming.isDirectory($0) }, urls.filter { ArchiveNaming.isDirectory($0) })
        }
        if !route.archives.isEmpty { open(route.archives, flip: flip) }
        if !route.others.isEmpty { compress(route.others) }
    }

    /// What opening archives does (G-A2.2). The archive window ("browse") arrives in M5; until then it extracts.
    func open(_ archives: [URL], flip: Bool) {
        if let first = archives.first { nudgeDefault(for: first) }
        switch Self.effectiveOpenAction(settings.value.openAction, flip: flip) {
        case .browse: browse(archives)
        case .extract: extractAll(archives)
        case .extractWindow: showExtractWindow(archives)
        case .chosenFolder:
            guard let d = gateway.chooseFolder(message: L("Choose where to put the extracted items.")) else { return }
            for a in archives { extract(a, into: d) }
        case .ask:
            switch gateway.ask(Question(title: archives.count == 1 ? L("Extract “%@”?", archives[0].lastPathComponent) : L("Extract %d archives?", archives.count),
                                        text: L("Choose how to extract."), buttons: [L("Extract Here"), L("Extract…"), L("Cancel")])) {
            case 0: extractAll(archives)
            case 1: showExtractWindow(archives)
            default: break
            }
        }
    }

    /// Several archives with the "ask where" rule: one question for the whole batch (G-A2.20).
    func extractAll(_ archives: [URL]) {
        if archives.count > 1, settings.value.destinationRule == .ask {
            guard let d = gateway.chooseFolder(message: L("Choose where to put the contents of %d archives.", archives.count)) else { return }
            for a in archives { extract(a, into: d) }
        } else {
            for a in archives { extract(a) }
        }
    }

    static func effectiveOpenAction(_ action: OpenAction, flip: Bool) -> OpenAction {
        guard flip else { return action }
        return (action == .extract || action == .browse) ? .extractWindow : .extract
    }

    func extract(_ archive: URL, into dest: URL? = nil) {
        var p = runner.plan()
        if let dest { p.destination = .folder(dest) }
        extract(archive, plan: p)
    }

    func extract(_ archive: URL, plan: ExtractPlan) { extractJob(archive, plan: plan) }

    @discardableResult
    func extractJob(_ archive: URL, plan: ExtractPlan) -> Job {
        if !archive.path.hasPrefix(entryCache.folder.path) { settings.value.noteRecent(archive) }
        var plan = plan
        // An archive open in a window already has its password: don't ask again.
        if plan.password == nil, let w = archiveWindows.first(where: { $0.url.standardizedFileURL == archive.standardizedFileURL }) {
            plan.password = w.knownPasswords.first
        }
        return jobs.add(.extract, title: L("Extracting “%@”", archive.lastPathComponent), item: archive) { runner, job in
            runner.extract(archive, plan: plan, cancel: job.cancel, progress: job.post)
        }
    }

    /// A saved entry goes back into its archive (G-A4.12): through the archive's window when one is open (so the
    /// change can be undone and the list updates), else as a job of its own.
    func writeBack(_ item: EditWatcher.Item, done: @escaping (Bool) -> Void) {
        let edit = ArchiveEdit([.replace(item.entryPath, with: item.file)])
        let label = L("Update “%@”", item.name)
        if let w = archiveWindows.first(where: { $0.url.standardizedFileURL == item.target.outermost.standardizedFileURL && $0.window?.isVisible == true }) {
            w.apply(edit, label: label, target: item.target, then: done)
            return
        }
        let job = jobs.add(.update, title: L("Updating “%@”", item.target.archive.lastPathComponent), item: item.target.outermost) { runner, job in
            runner.update(item.target, edit: edit, label: label, cancel: job.cancel, progress: job.post)
        }
        job.onFinish = { outcome in if case .updated = outcome { done(true) } else { done(false) } }
    }

    /// Archive › Comment Archives… (G-A12.8): one comment for many ZIP archives, or none.
    @objc func commentArchives(_ sender: Any?) {
        let urls = gateway.chooseFiles(message: L("Choose the ZIP archives to comment."), folders: false)
        guard !urls.isEmpty,
              let text = gateway.askLongText(title: L("Comment for %d archives", urls.count),
                                             text: L("This replaces each archive's comment. Leave it empty to remove the comments."), value: "") else { return }
        let r = ZipComment.applyToMany(text, urls)
        var lines = r.skipped.map { "\($0.url.lastPathComponent): \($0.reason)" }
        if lines.count > 12 { lines = Array(lines.prefix(12)) + ["…"] }
        _ = gateway.ask(Question(title: text.isEmpty ? L("Removed the comment of %d archives", r.done.count) : L("Commented %d archives", r.done.count),
                                 text: r.skipped.isEmpty ? "" : L("Not changed:") + "\n" + lines.joined(separator: "\n"),
                                 buttons: [L("OK")], warning: !r.skipped.isEmpty))
        for w in archiveWindows where r.done.contains(where: { $0.standardizedFileURL == w.url.standardizedFileURL }) { w.load(keepState: true) }
    }

    // MARK: Split and join any file (G-A6.12)

    /// Split File…: any file into name.001, name.002 … next to it.
    @objc func splitFile(_ sender: Any?) {
        guard let file = gateway.chooseFiles(message: L("Choose the file to split into parts."), folders: false).first else { return }
        let name = file.lastPathComponent
        guard let text = gateway.askText(title: L("Split “%@”", name), text: L("Size of each part, for example 100 MB or 4.7 GB:"),
                                         value: settings.value.recentVolumeSizes.first ?? "100 MB") else { return }
        guard let size = VolumeSize.parse(text), size >= VolumeSize.minimum else {
            _ = gateway.ask(Question(title: L("That part size can't be used"), text: L("Type a size such as 100 MB, at least %@.", ByteFormat.string(VolumeSize.minimum)), buttons: [L("OK")], warning: true))
            return
        }
        let total = VolumeSet.totalSize(of: file)
        let n = VolumeSize.partCount(total: total, size: size)
        guard gateway.ask(Question(title: L("Split “%@” into %d parts?", name, n),
                                   text: L("The parts are named %@, %@ … and go next to the file, which stays as it is.",
                                           VolumeSet.numberedName(name, 1, width: 3), VolumeSet.numberedName(name, 2, width: 3)),
                                   buttons: [L("Split"), L("Cancel")])) == 0 else { return }
        let dir = file.deletingLastPathComponent()
        var stem = name
        var k = 2
        let (base, ext) = ArchiveNaming.split(name)
        while FileManager.default.fileExists(atPath: dir.path + "/" + VolumeSet.numberedName(stem, 1, width: 3)) {
            stem = ext.isEmpty ? "\(base) \(k)" : "\(base) \(k).\(ext)"; k += 1
        }
        let s = stem
        jobs.add(.update, title: L("Splitting “%@”", name), item: file) { _, job in
            do {
                let parts = try Splitter.split(file, size: size, into: dir, stem: s, cancel: job.cancel) { done in
                    job.post(JobProgress(currentName: name, doneBytes: done, totalBytes: total, entries: 0, phase: .compressing))
                }
                var r = EditResult(archive: parts[0])
                r.archiveBytes = parts.reduce(0) { $0 + Creator.fileSize($1) }
                r.summary = L("Split “%@” into %d parts", name, parts.count)
                r.notes = [L("Made %d parts: %@ … %@.", parts.count, parts[0].lastPathComponent, parts[parts.count - 1].lastPathComponent)]
                return .updated(r, label: L("Split"))
            } catch ArchiveError.cancelled { return .cancelled }
            catch let e as ArchiveError { return .failed(e, item: file) }
            catch { return .failed(.other(error.localizedDescription), item: file) }
        }
    }

    /// Join Parts…: name.001, name.002 … back into name.
    @objc func joinParts(_ sender: Any?) {
        guard let any = gateway.chooseFiles(message: L("Choose one of the parts (name.001, name.002 …)."), folders: false, prompt: L("Join")).first else { return }
        let set: VolumeSet
        do {
            guard let s = try VolumeSet.find(any), s.kind == .numbered else {
                _ = gateway.ask(Question(title: L("“%@” isn't a numbered part", any.lastPathComponent),
                                         text: L("Only parts named name.001, name.002 … are joined. Split ZIP and RAR sets open as they are: open their first part."),
                                         buttons: [L("OK")]))
                return
            }
            set = s
        } catch let e as ArchiveError {
            _ = gateway.ask(Question(title: L("The parts can't be joined"), text: e.message, buttons: [L("OK")], warning: true))
            return
        } catch { return }
        let dir = set.first.deletingLastPathComponent()
        let target = dir.appendingPathComponent(ArchiveNaming.unique(set.displayName, in: dir))
        let total = VolumeSet.totalSize(of: set.first)
        jobs.add(.update, title: L("Joining “%@”", set.displayName), item: set.first) { _, job in
            do {
                try Splitter.join(set.parts, into: target, cancel: job.cancel) { done in
                    job.post(JobProgress(currentName: target.lastPathComponent, doneBytes: done, totalBytes: total, entries: 0, phase: .extracting))
                }
                var r = EditResult(archive: target)
                r.archiveBytes = Creator.fileSize(target)
                r.summary = L("Made “%@”, %@", target.lastPathComponent, ByteFormat.string(r.archiveBytes))
                r.notes = [L("Joined %d parts into “%@”.", set.parts.count, target.lastPathComponent)]
                return .updated(r, label: L("Join"))
            } catch ArchiveError.cancelled { return .cancelled }
            catch let e as ArchiveError { return .failed(e, item: set.first) }
            catch { return .failed(.other(error.localizedDescription), item: set.first) }
        }
    }

    // MARK: Repair (G-A7.6) and the benchmark (G-A7.5)

    /// Tools › Repair Archive…: the front window's ZIP, otherwise a chooser; Repair or Test Only.
    @objc func repairArchive(_ sender: Any?) {
        var url: URL
        if let f = frontArchiveWindow?.url, Repairer.looksLikeZip(f) { url = f } else {
            guard let u = gateway.chooseFiles(message: L("Choose the damaged ZIP archive to repair."), folders: false).first else { return }
            url = u
        }
        let name = url.lastPathComponent
        if let set = try? VolumeSet.find(url), set.parts.count > 1 {
            _ = gateway.ask(Question(title: L("“%@” is split into parts", set.displayName),
                                     text: L("Repair works on a ZIP in one file. Open the set and extract what can be read; damaged items are listed."),
                                     buttons: [L("OK")]))
            return
        }
        guard Repairer.looksLikeZip(url) else {
            _ = gateway.ask(Question(title: L("“%@” isn't a ZIP archive", name),
                                     text: L("Only ZIP archives can be repaired. For other formats, extract what can be read: damaged items are listed and the rest comes out."),
                                     buttons: [L("OK")]))
            return
        }
        let folder = url.deletingLastPathComponent()
        let copy = ArchiveNaming.unique(L("%@ (repaired)", ArchiveNaming.baseName(of: url)) + ".zip", in: folder)
        let a = gateway.ask(Question(title: L("Repair “%@”?", name),
                                     text: L("Every item that checks out is copied into “%@” next to it. The damaged archive stays as it is.\n\nTest Only says what a repair would keep, without writing anything.", copy),
                                     buttons: [L("Repair"), L("Test Only"), L("Cancel")]))
        guard a == 0 || a == 1 else { return }
        let testOnly = a == 1
        jobs.add(testOnly ? .test : .update, title: testOnly ? L("Checking “%@” for repair", name) : L("Repairing “%@”", name), item: url) { runner, job in
            runner.repair(url, testOnly: testOnly, cancel: job.cancel, progress: job.post)
        }
    }

    private var benchmarkWindow: NSWindowController?

    @objc func showBenchmark(_ sender: Any?) {
        if let w = benchmarkWindow { w.showWindow(nil); return }
        let model = BenchmarkModel(settings: settings, gateway: gateway)
        let w = NSWindow(contentViewController: NSHostingController(rootView: BenchmarkView(m: model)))
        w.title = L("Benchmark")
        w.styleMask.insert(.resizable)
        w.contentMinSize = NSSize(width: 520, height: 420)
        w.isReleasedWhenClosed = false
        let c = NSWindowController(window: w)
        benchmarkWindow = c
        NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: w, queue: .main) { [weak self] _ in
            model.stop()
            self?.benchmarkWindow = nil
        }
        WindowPlacement.place(w)
        c.showWindow(nil)
    }

    /// Settings › Files › Clear Temporary Files (G-A9.41): copies of opened entries; watched ones stay.
    func clearTemporaryFiles() -> Int64 {
        let folder = entryCache.folder
        var freed: Int64 = 0
        for name in (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? [] {
            let u = folder.appendingPathComponent(name)
            if editWatcher.holds(u) || archiveWindows.contains(where: { w in w.browser?.levels.contains { $0.cacheFolder == u } == true }) { continue }
            freed += EntryCache.size(of: u)
            entryCache.discard(u)
        }
        return freed
    }

    func compress(_ items: [URL]) {
        guard let first = items.first else { return }
        let title = items.count == 1 ? L("Compressing “%@”", first.lastPathComponent) : L("Compressing %d items", items.count)
        jobs.add(.compress, title: title, item: first) { runner, job in runner.compress(items, cancel: job.cancel, progress: job.post) }
    }

    func test(_ archive: URL) {
        jobs.add(.test, title: L("Testing “%@”", archive.lastPathComponent), item: archive) { runner, job in
            runner.test(archive, cancel: job.cancel, progress: job.post)
        }
    }

    private var extractWindows: [ExtractWindowController] = []

    func showExtractWindow(_ archives: [URL]) {
        guard !archives.isEmpty else { return }
        var c: ExtractWindowController!
        c = ExtractWindowController(archives: archives, settings: settings, runner: runner, gateway: gateway) { [weak self] plans in
            guard let self else { return }
            for (a, p) in zip(archives, plans) { self.extract(a, plan: p) }
            self.extractWindows.removeAll { $0 === c }
        }
        extractWindows.append(c)
        c.showWindow(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    private func showJobsWindow(_ show: Bool) {
        if show {
            if jobsWindow == nil { jobsWindow = JobsWindowController(center: jobs) }
            jobsWindow?.present()
        } else {
            jobsWindow?.window?.orderOut(nil)
        }
    }

    @objc func showJobs(_ sender: Any?) { jobs.showWindow() }

    /// All jobs are done: quit if asked to, or if the app was opened only for them, about a second later so the
    /// sound can finish (G-A11.29, G-A13.22).
    /// Saved passwords lock after the idle minutes, on sleep and on quit (G-A13.30).
    private func startPasswordLocks() {
        let keeper = self.keeper, model = settings
        lockTimer = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { _ in keeper.lockIfIdle() }
        lockTimer?.tolerance = 10
        let nc = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.willSleepNotification, NSWorkspace.screensDidSleepNotification] {
            nc.addObserver(forName: name, object: nil, queue: .main) { _ in
                if model.value.lockPasswordsOnSleep { keeper.lockSaved() }
            }
        }
    }

    private func jobsIdle() {
        // G-A5.13: passwords kept with "Use for other archives" last until the queue empties.
        keeper.forgetSession()
        if quitWhenDone, !SelfTest.isRunning { NSApp.terminate(nil); return }
        guard launchedForJobs, settings.value.quitAfterJobs else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
            guard !self.jobs.isBusy, self.launchedForJobs, !SelfTest.isRunning,
                  !NSApp.windows.contains(where: { $0.isVisible && !($0 is NSPanel) }) else { return }
            NSApp.terminate(nil)
        }
    }

    /// The saved logs (⌘L, G-A7.13, G-A10.39).
    @objc func showTranscript(_ sender: Any?) {
        if transcriptWindow == nil {
            let m = TranscriptModel(store: logs)
            transcriptModel = m
            transcriptWindow = JobsWindowController.textWindow(title: L("Logs"), view: TranscriptView(model: m), size: NSSize(width: 680, height: 460))
            transcriptWindow?.setFrameAutosaveName("Logs")
        }
        transcriptModel?.reload()
        transcriptWindow?.makeKeyAndOrderFront(nil)
    }

    // MARK: Windows

    func showStartWindow() {
        if startWindow == nil {
            let host = NSHostingController(rootView: HomeView(settings: settings,
                open: { [weak self] in self?.openDocument(nil) },
                newArchive: { [weak self] in self?.newArchive(nil) },
                openRecent: { [weak self] u in self?.browse([u]) },
                dropped: { [weak self] urls in self?.handle(urls) }))
            let w = NSWindow(contentViewController: host)
            w.title = AppIdentity.name
            w.styleMask = [.titled, .closable, .miniaturizable, .resizable]
            w.contentMinSize = NSSize(width: 420, height: 300)
            w.setContentSize(NSSize(width: 480, height: 340))
            w.isReleasedWhenClosed = false
            w.setFrameAutosaveName("Start")
            if !w.setFrameUsingName("Start") { WindowPlacement.place(w) }
            WindowPlacement.clamp(w)
            startWindow = w
        }
        startWindow?.makeKeyAndOrderFront(nil)
    }

    @objc func showSettings(_ sender: Any?) {
        if settingsWindow == nil { settingsWindow = SettingsWindowController(model: settings, keeper: keeper) }
        settingsWindow?.showWindow(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    @objc func showAbout(_ sender: Any?) {
        if aboutWindow == nil {
            let host = NSHostingController(rootView: AboutView(gateway: gateway, notices: AboutView.loadNotices()))
            let w = NSWindow(contentViewController: host)
            w.title = L("About {app}")
            w.styleMask = [.titled, .closable, .resizable]
            w.isReleasedWhenClosed = false
            w.contentMinSize = NSSize(width: 440, height: 380)
            WindowPlacement.place(w)
            aboutWindow = w
        }
        aboutWindow?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    // MARK: Menu commands

    private func pickArchives() -> [URL] { gateway.chooseFiles(message: L("Choose archives to extract."), folders: false) }
    /// The Archive menu's extract commands work on the archive in the front window; with none open they ask
    /// which archives (desk test: Extract Here asked for a file while an archive was open).
    private func archivesToExtract() -> [URL] {
        if let f = frontArchiveWindow { return [f.url] }
        return pickArchives()
    }

    /// File › Open Archive… shows archives in the archive window (G-A2.1).
    @objc func openDocument(_ sender: Any?) { browse(gateway.chooseFiles(message: L("Choose archives to open."), folders: false)) }
    /// File › Open as Archive… (G-A2.11): any file, by what is inside it, whatever its name says (a .docx, .apk,
    /// .pages or an installer).
    @objc func openAsArchive(_ sender: Any?) {
        browse(gateway.chooseFiles(message: L("Choose a file to look inside. Files such as .docx, .pages, .apk or installers often hold an archive."), folders: false))
    }

    /// Compress…: choose items, then the Compress window (G-A1.1).
    @objc func compressItems(_ sender: Any?) {
        let urls = gateway.chooseFiles(message: L("Choose files and folders to compress."), folders: true, prompt: L("Compress"))
        if !urls.isEmpty { showCompressWindow(urls) }
    }

    /// New Archive: an empty Compress window to drag items into (G-A1.3).
    @objc func newArchive(_ sender: Any?) { showCompressWindow([]) }

    /// Compress with Preset ▸: straight to work with that preset, no window (G-A1.5); presets that aren't
    /// "immediate" open the window with the preset applied.
    @objc func compressWithPreset(_ sender: NSMenuItem) {
        guard let name = sender.representedObject as? String,
              let preset = settings.value.compressPresets.first(where: { $0.name == name }) else { return }
        let urls = gateway.chooseFiles(message: L("Choose files and folders to compress with “%@”.", name), folders: true, prompt: L("Compress"))
        guard !urls.isEmpty else { return }
        compress(urls, preset: preset)
    }

    func compress(_ items: [URL], preset: CompressPreset) {
        guard preset.immediate else {
            showCompressWindow(items, preset: preset)
            return
        }
        var plan = CompressPlan(items: items, preset: preset, settings: settings.value)
        if preset.encrypt {
            guard preset.format.canEncrypt, let pw = gateway.askNewPassword(archiveName: items.count == 1 ? items[0].lastPathComponent : L("%d items", items.count)) else { return }
            plan.options.password = pw
        }
        let plans = preset.perItem && items.count > 1 ? plan.split() : [plan]
        for p in plans { compress(plan: p) }
    }

    func compress(plan: CompressPlan) {
        guard let first = plan.items.first else { return }
        let title = plan.items.count == 1 ? L("Compressing “%@”", first.lastPathComponent) : L("Compressing %d items", plan.items.count)
        jobs.add(.compress, title: title, item: first) { runner, job in runner.compress(plan: plan, cancel: job.cancel, progress: job.post) }
    }

    private var compressWindows: [CompressWindowController] = []

    func showCompressWindow(_ items: [URL], preset: CompressPreset? = nil) {
        var c: CompressWindowController!
        c = CompressWindowController(items: items, settings: settings, gateway: gateway) { [weak self] plans in
            guard let self else { return }
            for p in plans { self.compress(plan: p) }
            self.compressWindows.removeAll { $0 === c }
        }
        let keeper = self.keeper
        c.choices.defaultPassword = { keeper.defaultPassword() }
        if let preset { c.choices.apply(preset) }
        compressWindows.append(c)
        c.showWindow(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    /// Extract… ⌥⌘E: the Extract window (G-A2.13).
    @objc func extractWithWindow(_ sender: Any?) { showExtractWindow(archivesToExtract()) }

    /// File › Extract Archive…: pick and extract with the defaults (G-A2.16). Always asks, even with an archive open.
    @objc func extractWithDefaults(_ sender: Any?) { for a in pickArchives() { extract(a) } }

    // Quick extract commands with no window (G-A2.16).
    @objc func extractHere(_ sender: Any?) {
        for a in archivesToExtract() { extract(a, into: a.deletingLastPathComponent()) }
    }
    @objc func extractToNamedFolder(_ sender: Any?) {
        for a in archivesToExtract() {
            var p = runner.plan()
            p.destination = .folder(a.deletingLastPathComponent())
            p.options.folderRule = .always
            extract(a, plan: p)
        }
    }
    @objc func extractToDesktop(_ sender: Any?) { extractTo(.desktopDirectory) }
    @objc func extractToDocuments(_ sender: Any?) { extractTo(.documentDirectory) }
    @objc func extractToDownloads(_ sender: Any?) { extractTo(.downloadsDirectory) }
    private func extractTo(_ d: FileManager.SearchPathDirectory) {
        let folder = FileManager.default.urls(for: d, in: .userDomainMask)[0]
        for a in archivesToExtract() { extract(a, into: folder) }
    }
    @objc func extractToLastFolder(_ sender: Any?) {
        let last = settings.value.lastExtractFolder
        guard !last.isEmpty else { extractWithWindow(sender); return }
        for a in archivesToExtract() { extract(a, into: URL(fileURLWithPath: last, isDirectory: true)) }
    }
    @objc func extractToPlace(_ sender: NSMenuItem) {
        guard let path = sender.representedObject as? String else { return }
        for a in archivesToExtract() { extract(a, into: URL(fileURLWithPath: path, isDirectory: true)) }
    }
    @objc func extractWithPreset(_ sender: NSMenuItem) {
        guard let name = sender.representedObject as? String, let preset = settings.value.presets.first(where: { $0.name == name }) else { return }
        for a in archivesToExtract() {
            var p = runner.plan()
            p.apply(preset)
            extract(a, plan: p)
        }
    }

    @objc func testArchive(_ sender: Any?) {
        for u in gateway.chooseFiles(message: L("Choose archives to test."), folders: false) { test(u) }
    }

    /// G-A11.4: first-run welcome.
    func showWelcome() {
        guard welcome == nil else { welcome?.makeKeyAndOrderFront(nil); return }
        if SelfTest.isRunning { return }
        let host = NSHostingController(rootView: WelcomeView(settings: settings, gateway: gateway) { [weak self] in
            self?.finishWelcome()
        })
        let w = NSWindow(contentViewController: host)
        w.title = L("Welcome to {app}")
        w.styleMask = [.titled, .closable]
        w.isReleasedWhenClosed = false
        WindowPlacement.place(w)
        welcome = w
        w.makeKeyAndOrderFront(nil)
    }

    @objc func openWebsite(_ sender: Any?) { if let u = AppIdentity.homeURL { gateway.open(u) } }

    @objc func reportBug(_ sender: Any?) { if let u = CrashMarker.reportURL(crash: false) { gateway.open(u) } }

}

/// Which dropped or opened items are archives (extracted) and which are not (compressed).
enum Routing {
    static func split(_ urls: [URL], extraExtensions: [String] = [], notArchive: [String] = []) -> (archives: [URL], others: [URL]) {
        var a: [URL] = [], o: [URL] = []
        func clean(_ l: [String]) -> Set<String> { Set(l.map { $0.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: ". ")) }) }
        let extra = clean(extraExtensions)
        let never = clean(notArchive).subtracting(extra)
        for u in urls {
            if never.contains(u.pathExtension.lowercased()) { o.append(u); continue }
            if Inspector.isArchive(u) || (!ArchiveNaming.isDirectory(u) && extra.contains(u.pathExtension.lowercased())) { a.append(u) }
            else { o.append(u) }
        }
        return (a, o)
    }
}

/// G-A11.4: what opening an archive does, the default app, and what comes later.
struct WelcomeView: View {
    @ObservedObject var settings: SettingsModel
    let gateway: SystemGateway
    let done: () -> Void
    @State private var page = 0
    @State private var madeDefault: Bool?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            if page == 0 {
                Text(L("What should happen when you open an archive?")).font(.headline)
                Picker("", selection: $settings.value.openAction) {
                    Text(L("Extract it right away, next to the archive")).tag(OpenAction.extract)
                    Text(L("Show its contents in the archive window")).tag(OpenAction.browse)
                    Text(L("Show the Extract window first")).tag(OpenAction.extractWindow)
                }
                .pickerStyle(.radioGroup).labelsHidden()
                Text(L("Hold Option while opening to do the other one, just that time.")).font(.caption).foregroundStyle(.secondary)
            } else {
                Text(L("Open archives with {app}?")).font(.headline)
                Text(L("Double-clicking ZIP, 7z, tar, gz, xz and RAR files will open them in {app}. You can change this any time in Settings › Integration, or in Finder's Get Info window."))
                    .fixedSize(horizontal: false, vertical: true)
                HStack {
                    Button(L("Make {app} the Default")) { madeDefault = gateway.makeDefaultForArchives() }
                    if let m = madeDefault { Text(m ? L("Done.") : L("macOS didn't allow it.")).foregroundStyle(.secondary) }
                }
            }
            Spacer(minLength: 0)
            HStack {
                if page > 0 { Button(L("Back")) { page -= 1 } }
                Spacer()
                if page == 0 { Button(L("Next")) { page = 1 }.keyboardShortcut(.defaultAction) }
                else { Button(L("Done")) { done() }.keyboardShortcut(.defaultAction) }
            }
        }
        .padding(20)
        .frame(width: 440, height: 250)
    }
}

enum LaunchChecks {
    /// A disk image, App Translocation (a quarantined app opened in place) or the Downloads folder.
    static func runsFromTemporaryPlace(_ path: String, home: String = NSHomeDirectory()) -> Bool {
        path.hasPrefix("/Volumes/") || path.contains("/AppTranslocation/") || path.hasPrefix(home + "/Downloads/")
    }
}

/// A file that exists while the app runs; finding it at launch means the last run ended unexpectedly (G-A10.41).
struct CrashMarker {
    let file: URL
    init(folder: URL) { file = folder.appendingPathComponent("running") }

    /// Writes the marker; returns true when one was already there.
    func begin() -> Bool {
        let fm = FileManager.default
        let was = fm.fileExists(atPath: file.path)
        try? fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? Data().write(to: file)
        return was
    }

    func end() { try? FileManager.default.removeItem(at: file) }

    /// A new GitHub issue with the version filled in; nil when the build has no source repository.
    static func reportURL(crash: Bool = true) -> URL? {
        guard let src = AppIdentity.sourceURL else { return nil }
        let os = ProcessInfo.processInfo.operatingSystemVersionString
        let title = crash ? L("Crash report") : ""
        let body = L("Version %@, macOS %@", AppIdentity.version, os) + "\n\n" + L("What were you doing when it happened?") + "\n"
        var c = URLComponents(url: src.appendingPathComponent("issues/new"), resolvingAgainstBaseURL: false)
        c?.queryItems = [URLQueryItem(name: "title", value: title), URLQueryItem(name: "body", value: body)]
        return c?.url
    }
}
