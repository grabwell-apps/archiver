import AppKit
import ArchiverCore
import IOKit.ps

/// One extract, compress or test job: a row in the progress window (G-A10.1).
final class Job: ObservableObject, Identifiable {
    enum Kind { case extract, compress, test, update }
    enum State: Equatable {
        case waiting, running, paused, succeeded, warnings, failed, stopped
        var isFinished: Bool { [.succeeded, .warnings, .failed, .stopped].contains(self) }
        var isActive: Bool { [.running, .paused].contains(self) }
    }

    let id = UUID()
    let kind: Kind
    let title: String
    /// The archive (extract, test) or the first input (compress).
    let item: URL
    let log: JobLog
    var logFile: URL?
    let cancel = CancelToken()
    fileprivate let work: (Job) -> JobOutcome

    @Published fileprivate(set) var state: State = .waiting
    @Published fileprivate(set) var phase: JobPhase = .waiting
    @Published fileprivate(set) var currentName = ""
    @Published fileprivate(set) var doneBytes: Int64 = 0
    @Published fileprivate(set) var totalBytes: Int64 = 0
    @Published fileprivate(set) var entries = 0
    @Published fileprivate(set) var startedAt: Date?
    @Published fileprivate(set) var endedAt: Date?
    /// Background priority for this job (G-A10.6).
    @Published fileprivate(set) var background = false
    /// End state in plain words, and what to do about it (G-A10.17).
    @Published fileprivate(set) var summary = ""
    @Published fileprivate(set) var hint = ""
    /// The job failed because macOS privacy settings blocked a folder: the row offers System Settings.
    @Published fileprivate(set) var needsPermission = false
    /// What "Show in Finder" selects.
    @Published fileprivate(set) var results: [URL] = []
    @Published fileprivate(set) var archiveTrashed = false
    fileprivate(set) var outcome: JobOutcome?
    /// Called on the main thread when the job ends (the archive window reloads after a change).
    var onFinish: ((JobOutcome) -> Void)?

    private var pausedAt: Date?
    private var pausedTotal: TimeInterval = 0
    private let lock = NSLock()
    private var lastPost = Date.distantPast
    private var wantBackground = false
    private var appliedBackground = false

    init(kind: Kind, title: String, item: URL, errorLimit: Int, work: @escaping (Job) -> JobOutcome) {
        self.kind = kind
        self.title = title
        self.item = item
        self.log = JobLog(errorLimit: errorLimit)
        self.work = work
    }

    var fraction: Double { totalBytes > 0 ? min(1, Double(doneBytes) / Double(totalBytes)) : 0 }

    /// Running time without pauses.
    func elapsed(at now: Date = Date()) -> TimeInterval {
        guard let s = startedAt else { return 0 }
        let end = endedAt ?? now
        let paused = pausedTotal + (pausedAt.map { end.timeIntervalSince($0) } ?? 0)
        return max(0, end.timeIntervalSince(s) - paused)
    }

    /// Bytes per second so far.
    func speed(at now: Date = Date()) -> Double {
        let t = elapsed(at: now)
        return t > 0.5 ? Double(doneBytes) / t : 0
    }

    /// Seconds left, when it can be told.
    func remaining(at now: Date = Date()) -> TimeInterval? {
        let v = speed(at: now)
        guard v > 0, totalBytes > doneBytes, state == .running else { return nil }
        return Double(totalBytes - doneBytes) / v
    }

    /// From the worker: at most ten updates a second reach the window (G-A13.19). Also where a priority change
    /// takes effect, since a thread can only change its own priority.
    func post(_ p: JobProgress) {
        lock.lock()
        let bg = wantBackground
        var change = false
        if bg != appliedBackground { appliedBackground = bg; change = true }
        let now = Date()
        let due = now.timeIntervalSince(lastPost) >= 0.1 || p.phase != phase
        if due { lastPost = now }
        lock.unlock()
        if change { setpriority(PRIO_DARWIN_THREAD, 0, bg ? PRIO_DARWIN_BG : 0) }
        guard due else { return }
        DispatchQueue.main.async {
            self.phase = p.phase
            self.currentName = SafePath.displayName((p.currentName as NSString).lastPathComponent)
            self.doneBytes = p.doneBytes
            self.totalBytes = p.totalBytes
            self.entries = p.entries
        }
    }

    fileprivate func setBackground(_ on: Bool) {
        lock.lock(); wantBackground = on; lock.unlock()
        background = on
    }

    fileprivate func applyStartPriority() {
        lock.lock(); let bg = wantBackground; appliedBackground = bg; lock.unlock()
        if bg { setpriority(PRIO_DARWIN_THREAD, 0, PRIO_DARWIN_BG) }
    }

    fileprivate func markPaused(_ on: Bool) {
        if on {
            pausedAt = Date()
            state = .paused
        } else {
            if let p = pausedAt { pausedTotal += Date().timeIntervalSince(p) }
            pausedAt = nil
            state = .running
        }
    }
}

/// What the Dock icon shows (G-A10.12).
struct DockState: Equatable {
    var fraction: Double?
    var badge: String
    var failed: Bool
}

/// The queue of jobs and everything around it: how many run at once, the progress window, sounds, notifications,
/// the Dock icon, logs and what happens when all jobs are done. Lives on the main thread; jobs run on worker threads.
final class JobCenter: ObservableObject {
    @Published private(set) var jobs: [Job] = []
    /// For this session only: what happens when all jobs finish (G-A1.58, G-A10.8, G-A10.15).
    @Published var whenDone: PowerAction = .nothing
    /// A job failed since the user last looked (cleared when the app comes to the front or the rows are cleared).
    @Published private(set) var failureMark = false

    let runner: JobRunner
    let gateway: SystemGateway
    let settings: () -> ArchiverCore.Settings
    let logs: LogStore
    /// Shows or hides the progress window; the self-test leaves it out.
    var window: (Bool) -> Void = { _ in }
    var dock: (DockState) -> Void = { _ in }
    var isAppActive: () -> Bool = { NSApp?.isActive ?? false }
    var onBattery: () -> Bool = { PowerSource.onBattery }
    /// Called when all jobs are done (the app may quit if it was opened only for them).
    var onIdle: () -> Void = {}
    var quitApp: () -> Void = { NSApp.terminate(nil) }
    /// How long before the window appears (G-A13.20) and the countdown before power actions (G-A13.24).
    var windowDelay: TimeInterval = 0.5
    var countdownSeconds = 30
    /// Stopping a job that has run this long asks first (G-A10.7, G-A13.23).
    var confirmStopAfter: TimeInterval = 60
    private(set) var windowShown = false
    private var lastDock: DockState?
    private var lastDockTime = Date.distantPast

    init(runner: JobRunner, gateway: SystemGateway, logs: LogStore, settings: @escaping () -> ArchiverCore.Settings) {
        self.runner = runner
        self.gateway = gateway
        self.logs = logs
        self.settings = settings
    }

    var running: [Job] { jobs.filter { $0.state.isActive } }
    var waiting: [Job] { jobs.filter { $0.state == .waiting } }
    var isBusy: Bool { jobs.contains { !$0.state.isFinished } }
    /// Jobs added since the queue was last idle: "All jobs complete" only when this run had more than one.
    private var runCount = 0

    /// Total progress of the rows still shown, smooth across archives (G-A10.3).
    var overallFraction: Double {
        let shown = jobs.filter { $0.state != .stopped }
        let total = shown.reduce(Int64(0)) { $0 + max($1.totalBytes, 1) }
        let done = shown.reduce(Int64(0)) { acc, j in acc + (j.state.isFinished ? max(j.totalBytes, 1) : j.doneBytes) }
        return total > 0 ? min(1, Double(done) / Double(total)) : 0
    }

    // MARK: Adding and starting

    /// Queues a job; it starts when fewer than the allowed number run (G-A1.60, G-A2.20, G-A9.45, G-A10.4).
    @discardableResult
    func add(_ kind: Job.Kind, title: String, item: URL, work: @escaping (JobRunner, Job) -> JobOutcome) -> Job {
        let s = settings()
        let runner = self.runner
        let job = Job(kind: kind, title: title, item: item, errorLimit: s.errorLimit) { job in work(runner, job) }
        logs.mode = s.logMode
        logs.level = s.logLevel
        logs.purge = s.logPurge
        logs.maxFileBytes = Int64(max(1, s.logMaxMB)) << 20
        let w = logs.writer(jobTitle: title)
        job.logFile = w.file
        job.log.sink = w.write
        job.setBackground(s.energyMode == .gentler || (s.gentleOnBattery && onBattery()))
        if !isBusy { runCount = 0 }
        runCount += 1
        jobs.append(job)
        startWaiting()
        scheduleWindow()
        updateDock(force: true)
        return job
    }

    private func startWaiting() {
        let limit = max(1, settings().maxConcurrentJobs)
        while running.count < limit, let next = waiting.first {
            start(next)
        }
    }

    private func start(_ job: Job) {
        job.state = .running
        job.startedAt = Date()
        job.phase = .opening
        job.log.add(.step, Self.startLine(job))
        DispatchQueue.global(qos: .userInitiated).async {
            job.applyStartPriority()
            let outcome = job.work(job)
            DispatchQueue.main.async { self.finish(job, outcome) }
        }
    }

    static func startLine(_ job: Job) -> String {
        switch job.kind {
        case .extract: return L("Extracting “%@” (%@)", job.item.lastPathComponent, job.item.path)
        case .compress: return L("Compressing “%@” (%@)", job.item.lastPathComponent, job.item.path)
        case .test: return L("Testing “%@” (%@)", job.item.lastPathComponent, job.item.path)
        case .update: return L("Updating “%@” (%@)", job.item.lastPathComponent, job.item.path)
        }
    }

    private func finish(_ job: Job, _ outcome: JobOutcome) {
        job.outcome = outcome
        job.endedAt = Date()
        let r = JobSummary.make(outcome, keptPartial: settings().keepPartialOnStop && job.kind == .extract && job.doneBytes > 0)
        for l in r.lines { job.log.add(l.0, l.1) }
        job.summary = r.summary
        job.hint = r.hint
        job.results = r.results
        job.needsPermission = r.needsPermission
        job.state = r.state
        job.phase = .finishing
        if job.totalBytes == 0 { job.totalBytes = 1 }
        job.doneBytes = job.totalBytes
        if r.state == .failed || r.state == .warnings { failureMark = true }
        feedback(job)
        if r.state == .succeeded || r.state == .warnings, !r.results.isEmpty {
            let s = settings()
            let command: AfterJobCommand?
            switch (job.kind, outcome) {
            case (.extract, _): command = s.runAfterExtract
            case (.compress, .compressed): command = s.runAfterCompress
            default: command = nil
            }
            if let command, !command.target.isEmpty { gateway.runAfter(command, items: r.results) }
        }
        job.onFinish?(outcome)
        job.onFinish = nil
        startWaiting()
        updateDock(force: true)
        if !isBusy { allDone() }
        else if (r.state == .failed || r.state == .warnings) { showWindow() }
    }

    // MARK: Row actions

    func pause(_ job: Job) {
        guard job.state == .running else { return }
        job.cancel.pause()
        job.markPaused(true)
        job.log.add(.step, L("Paused"))
    }

    func resume(_ job: Job) {
        guard job.state == .paused else { return }
        job.markPaused(false)
        job.cancel.resume()
        job.log.add(.step, L("Resumed"))
    }

    func setBackground(_ job: Job, _ on: Bool) {
        job.setBackground(on)
        job.log.add(.step, on ? L("Running in the background (low priority)") : L("Running at normal priority"))
    }

    /// Stop, asking first only when the job has run for a while (G-A10.7, G-A13.23). Returns whether it stopped.
    @discardableResult
    func stop(_ job: Job) -> Bool {
        switch job.state {
        case .waiting:
            job.state = .stopped
            job.summary = L("Removed from the queue.")
            updateDock(force: true)
            if !isBusy { allDone() }
            return true
        case .running, .paused:
            if job.elapsed() >= confirmStopAfter {
                let q = Question(title: L("Stop “%@”?", job.title),
                                 text: L("This job has been running for %@.", Self.duration(job.elapsed())),
                                 buttons: [L("Stop"), L("Keep Going")], warning: true)
                guard runner.askRemembered(q, id: "confirm-stop") == 0 else { return false }
            }
            job.log.add(.step, L("Stopped by the user"))
            job.cancel.cancel()
            return true
        default:
            return false
        }
    }

    func stopAll() { for j in jobs where !j.state.isFinished { j.cancel.cancel(); if j.state == .waiting { _ = stop(j) } } }

    /// Removes finished rows (G-A10.4).
    func clearFinished() {
        jobs.removeAll { $0.state.isFinished }
        failureMark = false
        updateDock(force: true)
    }

    func reveal(_ job: Job) {
        let urls = job.results.filter { FileManager.default.fileExists(atPath: $0.path) }
        if !urls.isEmpty { gateway.reveal(urls) }
    }

    /// "Move Archive to Trash" on a finished extraction row: every part of a split archive.
    func trashArchive(_ job: Job) {
        guard job.kind == .extract, job.state.isFinished, !job.archiveTrashed else { return }
        for p in ArchiveNaming.volumeSet(of: job.item) { try? gateway.trash(p) }
        job.archiveTrashed = true
        job.log.add(.step, L("Moved “%@” to the Trash", job.item.lastPathComponent))
    }

    func appBecameActive() {
        if failureMark, !isBusy { failureMark = false; updateDock(force: true) }
    }

    // MARK: Window, Dock, feedback

    private func scheduleWindow() {
        guard !windowShown else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + windowDelay) { [weak self] in
            guard let self, self.isBusy, !self.windowShown else { return }
            self.showWindow()
        }
    }

    func showWindow() {
        windowShown = true
        window(true)
    }

    func hideWindow() {
        windowShown = false
        window(false)
    }

    /// Whether the window stays open after the last job (G-A10.9).
    var windowShouldStay: Bool {
        let rule = settings().progressWindow
        if rule == .stayOpen { return true }
        if jobs.contains(where: { $0.state == .failed || $0.state == .warnings }) { return true }
        if rule == .stayAfterTests, jobs.contains(where: { $0.kind == .test && $0.state == .succeeded }) { return true }
        return false
    }

    private func allDone() {
        if windowShouldStay {
            if !windowShown, jobs.contains(where: { $0.state != .stopped }) { showWindow() }
        } else {
            clearFinished()
            if windowShown { hideWindow() }
        }
        let action = whenDone
        whenDone = .nothing
        if action != .nothing {
            if gateway.countdown(action, seconds: countdownSeconds) {
                if action == .quitApp { quitApp() } else { gateway.perform(action) }
            }
        }
        onIdle()
    }

    func updateDock(force: Bool = false) {
        guard settings().dockProgress else { dock(DockState(fraction: nil, badge: "", failed: false)); return }
        let left = jobs.filter { !$0.state.isFinished }.count
        let st = DockState(fraction: isBusy ? overallFraction : nil, badge: left > 0 ? "\(left)" : "", failed: failureMark)
        let now = Date()
        // At most about 20 updates a second (G-A13.19).
        guard force || (st != lastDock && now.timeIntervalSince(lastDockTime) >= 0.05) else { return }
        lastDock = st
        lastDockTime = now
        dock(st)
    }

    /// Sound and notification for a finished job (G-A9.12, G-A10.13, G-A10.14).
    private func feedback(_ job: Job) {
        let s = settings()
        let bad = job.state == .failed || job.state == .warnings
        guard job.state != .stopped else { return }
        // A change inside an archive shows in its window: no sound or banner unless it went wrong.
        if job.kind == .update && !bad { return }
        if bad ? s.soundOnFail : s.soundOnFinish { gateway.playSound(failed: bad) }
        let wanted: Bool
        switch s.notify {
        case .never: wanted = false
        case .always: wanted = true
        case .whenInBackground: wanted = !isAppActive()
        }
        guard wanted else { return }
        let title: String
        switch (job.kind, bad) {
        case (_, true) where job.state == .failed: title = L("Failed: %@", job.title)
        case (.extract, _): title = L("Extraction complete")
        case (.compress, _): title = L("Archive created")
        case (.test, _): title = L("Test complete")
        case (.update, _): title = L("Archive updated")
        }
        let last = !isBusy && runCount > 1
        gateway.notify(title: last && !bad ? L("All jobs complete") : title, body: job.summary, reveal: job.results.first)
    }

    // MARK: Quitting

    enum QuitAnswer { case stopAndQuit, quitWhenDone, dontQuit }

    /// Quitting while jobs run (G-A10.16).
    func askQuit() -> QuitAnswer {
        let n = jobs.filter { !$0.state.isFinished }.count
        let q = Question(title: L("%d jobs are still running", n),
                         text: L("Stop them and quit, or quit when they finish?"),
                         buttons: [L("Quit When Done"), L("Stop Jobs and Quit"), L("Don't Quit")], warning: true)
        switch gateway.ask(q) {
        case 0: return .quitWhenDone
        case 1: return .stopAndQuit
        default: return .dontQuit
        }
    }

    static func duration(_ t: TimeInterval) -> String {
        let f = DateComponentsFormatter()
        f.allowedUnits = t >= 3600 ? [.hour, .minute] : [.minute, .second]
        f.unitsStyle = .full
        f.maximumUnitCount = 2
        return f.string(from: max(1, t.rounded())) ?? ""
    }
}

/// How a finished job reads in its row, its log and its notification (G-A10.17, G-A10.25).
struct JobSummary {
    var state: Job.State
    var summary: String
    var hint = ""
    var results: [URL] = []
    var needsPermission = false
    var lines: [(JobLog.Kind, String)] = []

    /// G-A7.9: the steps to try, as lines under the error.
    mutating func addDamageHelp(_ archive: URL, _ cause: DamageHelp.Cause) {
        lines.append((.step, L("What to try:")))
        for step in DamageHelp.steps(archive: archive, cause: cause) { lines.append((.step, "• " + step)) }
    }

    static func make(_ outcome: JobOutcome, keptPartial: Bool = false) -> JobSummary {
        switch outcome {
        case .extracted(let r, _):
            var s = JobSummary(state: .succeeded, summary: "", results: r.placed)
            for p in r.placed { s.lines.append((.step, L("Created %@", p.path))) }
            for c in r.conflicts { s.lines.append((.step, c.message)) }
            // What the user chose (skip, keep both) is listed as a step; only the rest warns.
            let chosen: (ExtractNote) -> Bool = {
                switch $0.kind { case .skippedExisting, .keptBoth, .existingRenamed: return true; default: return false }
            }
            for n in r.notes where chosen(n) { if case .skippedExisting = n.kind { continue }; s.lines.append((.step, n.message)) }
            let shown = r.notes.filter { !chosen($0) }
            for n in shown { s.lines.append((r.problems.contains(n) ? .error : .warning, n.message)) }
            if !r.problems.isEmpty {
                s.state = .warnings
                s.summary = L("Extracted, but %d items were left out", r.problems.count)
                s.hint = L("Damaged entries, unsafe names or links, or a disk error. See the list for each item.")
            } else if !shown.isEmpty {
                s.state = .warnings
                s.summary = L("Extracted, with some names changed")
                s.hint = L("Some names couldn't be used as they were (too long, or the same name twice, as macOS doesn't tell upper and lower case apart), so they were changed. See the list.")
            } else {
                s.summary = L("Extracted %@, %@", itemCount(r.entries), ByteFormat.string(r.bytesWritten))
            }
            return s
        case .compressed(let r):
            var s = JobSummary(state: .succeeded, summary: "", results: [r.archive])
            for k in r.skipped { s.lines.append((.warning, L("Left out “%@”: %@", SafePath.displayName(k.path), k.reason))) }
            for n in r.notes { s.lines.append((.step, n)) }
            s.lines.append((.step, L("Created %@ (%@)", r.archive.path, ByteFormat.string(r.archiveBytes))))
            if r.testPassed == true { s.lines.append((.step, L("Tested the new archive: no errors."))) }
            let name = r.archive.lastPathComponent
            if r.testPassed == false {
                s.state = .warnings
                s.summary = L("Created “%@”, but its test found errors", name)
                s.hint = L("The disk may be failing or full. The originals were not touched.")
                s.lines.append((.error, s.summary))
            } else if !r.skipped.isEmpty {
                s.state = .warnings
                s.summary = L("Compressed, but %d items were left out", r.skipped.count)
                s.hint = L("Those files couldn't be read: they may be in use, missing, or blocked by privacy settings.")
            } else {
                s.summary = r.updated ? L("Updated “%@”, %@", name, ByteFormat.string(r.archiveBytes))
                                      : L("Created “%@”, %@", name, ByteFormat.string(r.archiveBytes))
                if let note = r.notes.first { s.hint = note }
            }
            return s
        case .updated(let r, let label):
            var s = JobSummary(state: .succeeded, summary: "", results: [r.archive])
            for k in r.skipped { s.lines.append((.warning, L("Left out “%@”: %@", SafePath.displayName(k.path), k.reason))) }
            for n in r.notes { s.lines.append((.step, n)) }
            s.lines.append((.step, r.summary.map { label + ": " + $0 } ?? L("%@: updated %@ (%@)", label, r.archive.path, ByteFormat.string(r.archiveBytes))))
            if !r.skipped.isEmpty {
                s.state = .warnings
                s.summary = L("Updated “%@”, but %d items were left out", r.archive.lastPathComponent, r.skipped.count)
                s.hint = L("Those files couldn't be read: they may be in use, missing, or blocked by privacy settings.")
            } else {
                s.summary = r.summary ?? L("Updated “%@”, %@", r.archive.lastPathComponent, ByteFormat.string(r.archiveBytes))
                if let note = r.notes.first { s.hint = note }
            }
            return s
        case .tested(let t, let archive):
            var s = JobSummary(state: t.isOK ? .succeeded : .failed, summary: "", results: [archive])
            for p in t.problems { s.lines.append((.error, SafePath.displayName(p.path) + ": " + p.message)) }
            if t.isOK {
                s.summary = t.unverifiable > 0
                    ? L("Readable: %@, %@. This format stores no checksums, so the contents can't be verified.", itemCount(t.entries), ByteFormat.string(t.bytes))
                    : L("No errors found: %@, %@", itemCount(t.entries), ByteFormat.string(t.bytes))
                s.lines.append((.step, s.summary))
                if t.streamChecked { s.lines.append((.step, L("The compressed stream around it was checked to its end."))) }
                if t.skippedEncrypted > 0 { s.lines.append((.warning, t.skippedEncrypted == 1 ? L("1 item protected by a password was skipped.") : L("%d items protected by a password were skipped.", t.skippedEncrypted))) }
            } else {
                s.summary = t.problems.count == 1 ? L("“%@” has 1 error", archive.lastPathComponent) : L("“%@” has %d errors", archive.lastPathComponent, t.problems.count)
                s.hint = L("The archive is damaged or incomplete. Download it again, or extract what can be read.")
                s.addDamageHelp(archive, .testFailed)
            }
            return s
        case .repaired(let r, let archive):
            var s = JobSummary(state: r.lost.isEmpty ? .succeeded : .warnings, summary: r.summary, results: [r.output ?? archive])
            if r.indexMissing { s.lines.append((.warning, L("The index at the end of “%@” is missing or damaged; it was scanned from the start.", archive.lastPathComponent))) }
            for l in r.lost { s.lines.append((.error, L("Lost “%@”: %@", SafePath.displayName(l.path), l.reason))) }
            if r.unchecked > 0 { s.lines.append((.warning, r.unchecked == 1 ? L("1 item protected by a password (or packed with a method {app} can't check) was kept as it is: it is checked when opened.") : L("%d items protected by a password (or packed with a method {app} can't check) were kept as they are: they are checked when opened.", r.unchecked))) }
            if let out = r.output {
                s.lines.append((.step, L("Created %@", out.path)))
                s.hint = r.lost.isEmpty ? L("Nothing was lost. The damaged archive was not changed.")
                                        : L("The repaired copy holds every item that checked out. The damaged archive was not changed.")
            } else {
                s.hint = r.lost.isEmpty && !r.indexMissing ? L("No damage found: the archive doesn't need repairing.")
                                                          : L("Choose Repair to write a copy holding every item that checks out.")
            }
            s.lines.append((.step, r.summary))
            return s
        case .converted(let r):
            var s = JobSummary(state: .succeeded, summary: "", results: [r.output])
            for n in r.notes { s.lines.append((.warning, n)) }
            s.lines.append((.step, L("Created %@ (%@, was %@)", r.output.path, ByteFormat.string(r.outputBytes), ByteFormat.string(r.sourceBytes))))
            if r.trashedSource { s.lines.append((.step, L("Moved “%@” to the Trash.", r.source.lastPathComponent))) }
            s.summary = L("Converted “%@” to “%@”", r.source.lastPathComponent, r.output.lastPathComponent)
            if !r.notes.isEmpty { s.state = .warnings; s.hint = r.notes[0] }
            return s
        case .failed(let e, let item):
            var s = JobSummary(state: .failed, summary: e.message, results: [item])
            s.lines.append((.error, e.message))
            switch e {
            case .privacyBlocked:
                s.needsPermission = true
                s.hint = L("Allow {app} to use that folder in System Settings, then try again.")
            case .noSpace: s.hint = L("Free some space on that disk, or choose another destination.")
            case .wrongPassword, .passwordRequired: s.hint = L("Try again with the right password.")
            case .damaged, .missingPart:
                s.hint = e.isMissingPart ? L("Get every part of the set into one folder, then try again.")
                                         : L("The archive is damaged or incomplete. Download it again if you can.")
                if let c = DamageHelp.cause(of: e) { s.addDamageHelp(item, c) }
            case .cannotRead: s.hint = L("The file may be in use, missing, or on a disk that was ejected.")
            case .cannotWrite: s.hint = L("Check that the disk isn't full or read-only and that you may write there.")
            case .notAnArchive, .unsupported: s.hint = L("The file may have the wrong extension, or use a format {app} can't read.")
            default: break
            }
            return s
        case .cancelled:
            var s = JobSummary(state: .stopped, summary: L("Stopped"))
            s.hint = keptPartial ? L("What was extracted so far is in a folder ending in “(incomplete)”.")
                                 : L("Nothing half-finished was left behind.")
            return s
        }
    }
}

/// Whether the Mac runs on battery (G-A9.45 "lowest priority on battery").
enum PowerSource {
    static var onBattery: Bool {
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let type = IOPSGetProvidingPowerSourceType(info)?.takeUnretainedValue() else { return false }
        return (type as String) == kIOPMBatteryPowerKey
    }
}
