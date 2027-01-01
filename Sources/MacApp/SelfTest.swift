import AppKit
import ArchiverCore

/// The app's off-screen self-test. It drives the same JobRunner, settings model and menu builder the app uses, with
/// the recording gateway, a scratch settings domain and temporary folders: it shows no window, asks for nothing,
/// never uses the real Trash and leaves no saved settings behind.
enum SelfTest {
    static var passed = 0
    /// True while the self-test runs: nothing may appear on screen (menu bar icon, Drop Bar, welcome).
    static var isRunning = false
    static var failed: [String] = []

    static func check(_ ok: Bool, _ what: String) {
        if ok { passed += 1; if ProcessInfo.processInfo.environment["ST_TRACE"] != nil { print("ok: " + what); fflush(stdout) } } else { failed.append(what); print("FAIL: " + what) }
    }

    static func run() -> Bool {
        DiskImages.mountingAllowed = false   // the self-test never mounts anything
        isRunning = true
        let fm = FileManager.default
        let tmp = fm.temporaryDirectory.appendingPathComponent("archiver-selftest-" + UUID().uuidString, isDirectory: true)
        try? fm.createDirectory(at: tmp, withIntermediateDirectories: true)
        let (defaults, domain) = ScratchDefaults.make("selftest")
        defer {
            ScratchDefaults.discard(defaults, suite: domain)
            Extractor.removeTree(tmp, fm: fm)
        }
        let gw = RecordingGateway(trashFolder: tmp.appendingPathComponent("trash"))
        let support = tmp.appendingPathComponent("support", isDirectory: true)
        let model = SettingsModel(store: SettingsStore(defaults: defaults), gateway: gw)
        let staging = StagingRegistry(folder: support)
        let runner = JobRunner(gateway: gw, staging: staging, settings: { model.value })
        func folder(_ n: String) -> URL {
            let u = tmp.appendingPathComponent(n, isDirectory: true)
            try? fm.createDirectory(at: u, withIntermediateDirectories: true)
            return u
        }
        func sample(_ name: String, _ entries: [TestArchives.Entry], kind: TestArchives.Kind = .tar, password: String? = nil) -> URL {
            let u = tmp.appendingPathComponent(name)
            try? TestArchives.write(entries, kind: kind, to: u, password: password)
            return u
        }
        let never = CancelToken()

        // 1. Settings: saved at once, unknown keys from a newer version kept, defaults for missing keys.
        model.value.folderRule = .always
        check(SettingsStore(defaults: defaults).load().folderRule == .always, "settings saved on change")
        if let d = defaults.data(forKey: StableIDs.settingsKey),
           var obj = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any] {
            obj["fromTheFuture"] = 1
            obj.removeValue(forKey: "quitAfterJobs")
            defaults.set(try? JSONSerialization.data(withJSONObject: obj), forKey: StableIDs.settingsKey)
        }
        let reread = SettingsModel(store: SettingsStore(defaults: defaults), gateway: gw)
        check(reread.value.quitAfterJobs == true && reread.value.folderRule == .always, "missing keys take defaults")
        reread.value.conflictRule = .skip
        let raw = defaults.data(forKey: StableIDs.settingsKey).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
        check(raw?["fromTheFuture"] != nil, "unknown keys are kept")
        model.value = ArchiverCore.Settings()
        defaults.removeObject(forKey: StableIDs.settingsKey)
        model.value = SettingsStore(defaults: defaults).load()

        // 2. Turning the download warning off asks first; "Keep On" leaves it on.
        gw.answers = [0]
        model.setCopyQuarantine(false)
        check(model.value.copyQuarantine, "quarantine stays on when the user keeps it")
        gw.answers = [1]
        model.setCopyQuarantine(false)
        check(!model.value.copyQuarantine, "quarantine off after confirming")
        model.setCopyQuarantine(true)

        // 3. Hostile archive: traversal, absolute path, outside link, setuid; everything safe still comes out.
        let hostile = sample("hostile.tar", [
            .file("../escape.txt", Data("x".utf8)), .file("/etc/abs.txt", Data("a".utf8)),
            .symlink("out", target: "/etc/passwd"), .symlink("up", target: "../../x"),
            .fileMode("tool", Data("t".utf8), mode: 0o4755), .file("ok.txt", Data("ok".utf8)),
        ])
        let d3 = folder("d3")
        gw.answers = [0]
        if case .extracted(let r, _) = runner.extract(hostile, into: d3, cancel: never, progress: { _ in }) {
            let all = (try? fm.subpathsOfDirectory(atPath: d3.path)) ?? []
            check(!fm.fileExists(atPath: tmp.appendingPathComponent("escape.txt").path), "no file outside the destination")
            check(!all.contains { $0.hasSuffix("out") || $0.hasSuffix("up") }, "outside links not created")
            check(all.contains { $0.hasSuffix("ok.txt") } && all.contains { $0.hasSuffix("abs.txt") }, "safe items extracted")
            check(r.problems.count >= 3, "skips are listed (\(r.problems.count))")
            let tool = all.first { $0.hasSuffix("tool") }.map { d3.appendingPathComponent($0).path } ?? ""
            let perm = ((try? fm.attributesOfItem(atPath: tool))?[.posixPermissions] as? Int) ?? 0o7777
            check(perm & 0o7000 == 0, "setuid never restored")
            let sum = JobSummary.make(.extracted(r, archive: hostile))
            check(sum.summary.contains("left out") && sum.state == .warnings, "result names what was left out")
        } else { check(false, "hostile archive extracts") }

        // 4. Archive bomb guard: the question comes up, Stop is the default, nothing is left behind.
        model.value.limits.ratioFloorBytes = 1
        model.value.limits.maxRatio = 2
        let bomb = sample("bomb.tar.gz", [.file("zeros", Data(count: 4 << 20))], kind: .tarGz)
        let d4 = folder("d4")
        gw.answers = [0]
        let bombOutcome = runner.extract(bomb, into: d4, cancel: never, progress: { _ in })
        if case .failed(.limitReached, _) = bombOutcome { check(true, "") } else { check(false, "bomb stops on Stop") }
        check(((try? fm.contentsOfDirectory(atPath: d4.path)) ?? ["x"]).isEmpty, "stopped bomb leaves nothing")
        check(gw.questions.last?.buttons.first == L("Stop"), "Stop is the default button")
        model.value.limits = SafetyLimits()

        // 5. Password: asked, a wrong one asks again, the right one opens it; cancelling ends quietly.
        let locked = sample("locked.zip", [.file("secret.txt", Data("s".utf8))], kind: .zip, password: "right")
        gw.passwords = ["wrong", "right"]
        let pwOutcome = runner.extract(locked, into: folder("d5"), cancel: never, progress: { _ in })
        if case .extracted = pwOutcome { check(true, "") } else { check(false, "password retry opens the archive") }
        check(gw.calls.contains("password retry"), "wrong password asks again")
        gw.passwords = []
        if case .cancelled = runner.extract(locked, into: folder("d5b"), cancel: never, progress: { _ in }) { check(true, "") }
        else { check(false, "cancelled password prompt ends quietly") }

        // 6. Replace sends the old item to the (recorded) Trash, never deleting it.
        model.value.conflictRule = .replace
        model.value.folderRule = .never
        let d6 = folder("d6")
        try? Data("old".utf8).write(to: d6.appendingPathComponent("ok.txt"))
        _ = runner.extract(sample("one.tar", [.file("ok.txt", Data("new".utf8))]), into: d6, cancel: never, progress: { _ in })
        check(gw.calls.contains("trash ok.txt"), "replace uses the Trash")
        check((try? String(contentsOf: d6.appendingPathComponent("ok.txt"))) == "new", "replaced item has new content")
        model.value = ArchiverCore.Settings()

        // 7. Quarantine: copied to extracted items, never stored in new archives.
        let q = "0081;00000000;SelfTest;"
        let qa = sample("downloaded.tar", [.dir("f/"), .file("f/a.txt", Data("a".utf8))])
        _ = qa.withUnsafeFileSystemRepresentation { p in setxattr(p, "com.apple.quarantine", q, q.utf8.count, 0, 0) }
        let d7 = folder("d7")
        _ = runner.extract(qa, into: d7, cancel: never, progress: { _ in })
        let got = d7.appendingPathComponent("f/a.txt").withUnsafeFileSystemRepresentation { getxattr($0, "com.apple.quarantine", nil, 0, 0, 0) }
        check(got > 0, "quarantine copied to extracted file")
        if case .compressed(let c) = runner.compress([d7.appendingPathComponent("f")], cancel: never, progress: { _ in }) {
            let d7b = folder("d7b")
            _ = runner.extract(c.archive, into: d7b, cancel: never, progress: { _ in })
            let back = d7b.appendingPathComponent("f/a.txt")
            check(fm.fileExists(atPath: back.path), "compressed folder extracts again")
            check(back.withUnsafeFileSystemRepresentation { getxattr($0, "com.apple.quarantine", nil, 0, 0, 0) } < 0, "quarantine not stored in a new archive")
            check(c.archive.lastPathComponent == "f.zip", "compress names the archive after the item")
        } else { check(false, "compress works") }

        // 8. Errors: privacy refusals offer System Settings; others just explain.
        gw.answers = [0]
        runner.presentError(.privacyBlocked(path: NSHomeDirectory() + "/Documents"), item: qa)
        check(gw.calls.last == "open " + PrivacyCheck.settingsURL.absoluteString, "privacy error opens System Settings")
        let notArc = tmp.appendingPathComponent("plain.bin")
        try? Data(repeating: 7, count: 300).write(to: notArc)
        if case .failed(.notAnArchive, _) = runner.test(notArc, cancel: never) { check(true, "") } else { check(false, "not an archive is reported") }

        // 9. Test command: a clean archive reports no errors.
        if case .tested(let t, _) = runner.test(sample("clean.7z", [.file("a", Data("a".utf8))], kind: .sevenZip), cancel: never) {
            check(t.isOK && t.entries == 1, "test finds a clean 7z clean")
        } else { check(false, "test runs") }

        // 10. Leftovers of an interrupted job are cleaned at launch; other hidden folders are not touched.
        let d10 = folder("d10")
        let left = d10.appendingPathComponent(StableIDs.stagingPrefix + "old", isDirectory: true)
        let mine = d10.appendingPathComponent(".user-folder", isDirectory: true)
        try? fm.createDirectory(at: left, withIntermediateDirectories: true)
        try? fm.createDirectory(at: mine, withIntermediateDirectories: true)
        staging.add(left); staging.add(mine)
        _ = staging.cleanLeftovers()
        check(!fm.fileExists(atPath: left.path) && fm.fileExists(atPath: mine.path), "leftover clean-up removes only our folders")

        // 11. Routing: archives (by name or content) are extracted; other items are compressed.
        let renamed = tmp.appendingPathComponent("photo.dat")
        try? fm.copyItem(at: sample("r.zip", [.file("x", Data("x".utf8))], kind: .zip), to: renamed)
        let route = Routing.split([hostile, renamed, d7, tmp.appendingPathComponent("plain.bin")])
        check(route.archives.count == 2 && route.others.count == 2, "routing by name and content")

        // 12. Launch checks: disk image, Translocation and Downloads are temporary places.
        check(LaunchChecks.runsFromTemporaryPlace("/Volumes/X/A.app"), "dmg detected")
        check(LaunchChecks.runsFromTemporaryPlace("/private/var/folders/x/AppTranslocation/y/d/A.app"), "translocation detected")
        check(LaunchChecks.runsFromTemporaryPlace("/Users/someone/Downloads/A.app", home: "/Users/someone"), "Downloads detected")
        check(!LaunchChecks.runsFromTemporaryPlace("/Applications/A.app"), "Applications is fine")
        let marker = CrashMarker(folder: folder("marker"))
        check(!marker.begin() && marker.begin(), "crash marker notices an unexpected end")
        marker.end()
        check(!marker.begin(), "crash marker cleared by a normal quit")

        // 13. Menus: the standard items and shortcuts are there.
        let menuTarget = AppDelegate(gateway: gw, defaults: defaults, support: support)
        let menu = MainMenu.build(target: menuTarget)
        let titles = menu.items.map(\.title)
        check(titles.count == 9 && titles.contains(L("Tools")) && titles.contains(L("File")) && titles.contains(L("View")) && titles.contains(L("Go")) && titles.contains(L("Archive")) && titles.contains(L("Help")), "menu bar has its menus")
        let appMenu = menu.items.first?.submenu
        check(appMenu?.items.contains { $0.keyEquivalent == "," } == true, "Settings… is ⌘,")
        check(appMenu?.items.contains { $0.keyEquivalent == "q" } == true, "Quit is ⌘Q")
        check(appMenu?.items.first?.target === menuTarget, "menu commands reach the app")

        // 14. M2: the Extract window's plan, presets and "Save as Default" choices.
        model.value = ArchiverCore.Settings()
        let choices = ExtractChoices(archives: [hostile], settings: model.value)
        check(choices.folderName == "hostile" && choices.destination == tmp.path, "Extract window starts next to the archive")
        choices.flat = true; choices.conflictRule = .replace; choices.exclude = "*.log, *.tmp"; choices.folderName = "Mine"
        let plan = choices.plan(for: hostile, base: runner.plan())
        check(plan.options.flat && plan.options.conflictRule == .replace && plan.options.excludeMasks == ["*.log", "*.tmp"]
              && plan.options.folderName == "Mine", "window choices reach the job")
        choices.apply(ExtractPreset.factory[1], archive: hostile)
        check(choices.skipJunk && !choices.flat, "preset applies its choices")
        var trashPlan = runner.plan(); trashPlan.apply(ExtractPreset.factory[0])
        check(trashPlan.archiveAfter == .trash, "Extract & Trash preset")

        // 15. M2: the Replace window with "Apply to all"; Stop leaves nothing behind.
        model.value.conflictRule = .ask
        model.value.folderRule = .never
        let d15 = folder("d15")
        for n in ["a", "b"] { try? Data("old".utf8).write(to: d15.appendingPathComponent(n)) }
        let two = sample("two.tar", [.file("a", Data("new".utf8)), .file("b", Data("new".utf8))])
        gw.conflictAnswers = [(.replace, true)]
        _ = runner.extract(two, into: d15, cancel: never, progress: { _ in })
        check(gw.calls.filter { $0.hasPrefix("conflict ") }.count == 1, "apply to all asks once")
        check((try? String(contentsOf: d15.appendingPathComponent("b"))) == "new", "apply to all replaces the rest")
        gw.conflictAnswers = [(.stop, false)]
        if case .cancelled = runner.extract(two, into: d15, cancel: never, progress: { _ in }) { check(true, "") } else { check(false, "Stop in the Replace window stops") }
        check(!((try? fm.contentsOfDirectory(atPath: d15.path)) ?? []).contains { $0.hasPrefix(".archiver") }, "Stop leaves no staging folder")
        model.value = ArchiverCore.Settings()

        // 16. M2: names of an old ZIP: unsure guess asks with a preview; the chosen code page is used.
        let cyr = "Отчёт.txt".data(using: NameEncoding.candidate(id: "cp866")!.encoding)!
        let oldZip = tmp.appendingPathComponent("old.zip")
        try? TestArchives.write([.rawName(cyr, Data("x".utf8))], kind: .zip, to: oldZip)
        model.value.encodingConfidence = 0.99
        gw.encodingAnswer = "cp866"
        let d16 = folder("d16")
        _ = runner.extract(oldZip, into: d16, cancel: never, progress: { _ in })
        check(gw.calls.contains { $0.hasPrefix("encoding ") }, "unsure name encoding asks")
        check(fm.fileExists(atPath: d16.appendingPathComponent("Отчёт.txt").path), "chosen code page decodes the names")
        model.value.encodingMode = .fixed; model.value.fixedEncoding = "cp866"
        let before = gw.calls.count
        _ = runner.extract(oldZip, into: folder("d16b"), cancel: never, progress: { _ in })
        check(!gw.calls.dropFirst(before).contains { $0.hasPrefix("encoding ") }, "a fixed encoding never asks")
        model.value = ArchiverCore.Settings()

        // 17. M2: destination checks: a missing folder is created on "Create"; a read-only one offers another folder.
        let missing = tmp.appendingPathComponent("not-yet")
        gw.answers = [0]
        _ = runner.extract(two, into: missing, cancel: never, progress: { _ in })
        check(fm.fileExists(atPath: missing.appendingPathComponent("two").path), "missing folder created on request")
        let ro = folder("readonly"); chmod(ro.path, 0o555)
        let other = folder("other")
        gw.answers = [1]; gw.folderAnswer = other
        _ = runner.extract(two, into: ro, cancel: never, progress: { _ in })
        check(fm.fileExists(atPath: other.appendingPathComponent("two").path), "read-only folder: another folder chosen")
        chmod(ro.path, 0o755)

        // 18. M2: after a clean extraction the archive and all its parts go to the (recorded) Trash; Show in Finder.
        let vol1 = tmp.appendingPathComponent("set.tar.001")
        try? fm.copyItem(at: two, to: vol1)
        try? Data().write(to: tmp.appendingPathComponent("set.tar.002"))
        var after = runner.plan()
        after.archiveAfter = .trash; after.reveal = .reveal; after.destination = .folder(folder("d18"))
        _ = runner.extract(vol1, plan: after, cancel: never, progress: { _ in })
        check(gw.calls.contains("trash set.tar.001") && gw.calls.contains("trash set.tar.002"), "all parts trashed together")
        check(gw.calls.contains { $0.hasPrefix("reveal ") }, "result shown in Finder")
        let failedBefore = gw.calls.count
        var afterBad = runner.plan(); afterBad.archiveAfter = .trash; afterBad.destination = .folder(folder("d18b"))
        _ = runner.extract(hostile, plan: afterBad, cancel: never, progress: { _ in })
        check(!gw.calls.dropFirst(failedBefore).contains("trash hostile.tar"), "archive kept when items were left out")

        // 19. M2: routing with extra extensions, ⌥ flip, and the open action.
        let book = tmp.appendingPathComponent("book.mybook"); try? Data(count: 10).write(to: book)
        check(Routing.split([book], extraExtensions: ["mybook"]).archives == [book], "extra archive extensions")
        check(AppDelegate.effectiveOpenAction(.extract, flip: true) == .extractWindow
              && AppDelegate.effectiveOpenAction(.extractWindow, flip: true) == .extract, "Option flips the open action")

        // 21. M3: the job queue. One job at a time: the second waits; pause and resume; the window appears only
        // for jobs that last; success closes it; sounds; notifications only when the app isn't in front.
        func spin(_ cond: () -> Bool, _ timeout: TimeInterval = 15) -> Bool {
            let end = Date().addingTimeInterval(timeout)
            while !cond() && Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
            return cond()
        }
        runner.rememberAnswer = { id, a in model.value.rememberedAnswers[id] = a }
        let logFolder = support.appendingPathComponent("Logs", isDirectory: true)
        let logStore = LogStore(folder: logFolder)
        let center = JobCenter(runner: runner, gateway: gw, logs: logStore, settings: { model.value })
        var windowEvents: [Bool] = []
        var docks: [DockState] = []
        var active = true
        var quitCalls = 0
        center.window = { windowEvents.append($0) }
        center.dock = { docks.append($0) }
        center.isAppActive = { active }
        center.onBattery = { false }
        center.quitApp = { quitCalls += 1 }
        center.windowDelay = 0.05
        model.value.maxConcurrentJobs = 1
        model.value.progressWindow = .closeOnSuccess
        model.value.notify = .whenInBackground
        let good = sample("good.zip", [.file("a.txt", Data("aaa".utf8))], kind: .zip)
        let gate1 = DispatchSemaphore(value: 0), gate2 = DispatchSemaphore(value: 0)
        let j1 = center.add(.test, title: "one", item: good) { r, job in gate1.wait(); return r.test(good, cancel: job.cancel, progress: job.post) }
        let j2 = center.add(.test, title: "two", item: good) { r, job in
            _ = job.cancel.isCancelled  // waits here while paused
            gate2.wait(); return r.test(good, cancel: job.cancel, progress: job.post)
        }
        check(j1.state == .running && j2.state == .waiting, "second job waits for the first (one at a time)")
        check(docks.last?.badge == "2", "Dock badge counts the jobs left")
        check(spin { windowEvents.contains(true) }, "the window appears for a job that lasts")
        gate1.signal()
        check(spin { j2.state == .running }, "the waiting job starts when the first ends")
        center.pause(j2)
        check(j2.state == .paused && j2.cancel.isPaused, "pause marks the row and holds the job")
        center.resume(j2)
        check(j2.state == .running && !j2.cancel.isPaused, "resume")
        center.setBackground(j2, true)
        check(j2.background && j2.log.lines.contains { $0.text.contains("background") }, "background priority from the row")
        active = false
        gate2.signal()
        check(spin { !center.isBusy }, "both jobs finish")
        check(j1.state == .succeeded && j1.summary.contains("No errors"), "test result in the row")
        check(gw.calls.filter { $0 == "sound finished" }.count == 2, "a sound for each finished job")
        check(gw.calls.filter { $0.hasPrefix("notify") }.count == 1, "a notification only when the app isn't in front")
        check(gw.calls.contains("notify " + L("All jobs complete")), "last notification says all jobs are complete")
        check(windowEvents.last == false && center.jobs.isEmpty, "success closes the window and clears the rows")
        active = true

        // 22. A failed job: the window stays open, the Dock gets a red mark, the failed sound plays, the log has it.
        let notArchive = tmp.appendingPathComponent("plain.zip")
        try? Data("not an archive at all".utf8).write(to: notArchive)
        let jf = center.add(.test, title: "bad", item: notArchive) { r, job in r.test(notArchive, cancel: job.cancel, progress: job.post) }
        check(spin { jf.state.isFinished }, "failed job ends")
        check(jf.state == .failed && !jf.hint.isEmpty, "failure says what to try")
        // A lone job after earlier finished rows is not "all jobs".
        active = false
        let lone = center.add(.test, title: "lone", item: good) { r, job in r.test(good, cancel: job.cancel, progress: job.post) }
        check(spin { lone.state.isFinished }, "lone job ends")
        check(gw.calls.last(where: { $0.hasPrefix("notify") }) == "notify " + L("Test complete"), "one job alone says Test complete, not All jobs complete")
        active = true
        check(windowEvents.last == true && center.windowShouldStay, "the window stays open after an error")
        check(docks.last?.failed == true && center.failureMark, "Dock shows a failure mark")
        check(gw.calls.contains("sound failed"), "the failed sound")
        let dayLog = (try? String(contentsOf: logStore.todayFile, encoding: .utf8)) ?? ""
        check(dayLog.contains("== bad") && dayLog.contains(L("Error: ")), "errors are written to today's log file")
        check(!dayLog.contains(L("Resumed")), "steps stay out of the saved log at the default level")
        center.appBecameActive()
        check(!center.failureMark, "the failure mark clears when the user looks")
        center.clearFinished()
        check(center.jobs.isEmpty, "Clear removes finished rows")

        // 23. Stop: no question for a short job; a long one asks, with Don't ask again remembered.
        let gate3 = DispatchSemaphore(value: 0)
        let js = center.add(.test, title: "stop me", item: good) { _, job in
            while !job.cancel.isCancelled { _ = gate3.wait(timeout: .now() + 0.02) }
            return .cancelled
        }
        let jq = center.add(.test, title: "queued", item: good) { r, job in r.test(good, cancel: job.cancel) }
        check(center.stop(jq) && jq.state == .stopped && jq.summary.contains("queue"), "a waiting job is removed from the queue")
        center.confirmStopAfter = 0
        gw.rememberAnswers = [(1, false)]
        check(!center.stop(js) && js.state == .running, "Keep Going keeps a long job running")
        gw.rememberAnswers = [(0, true)]
        check(center.stop(js), "Stop stops it")
        check(spin { js.state == .stopped } && js.hint.contains("Nothing half-finished"), "stopped row says nothing was left behind")
        check(model.value.rememberedAnswers["confirm-stop"] == 0, "Don't ask again is remembered")
        let asked = gw.calls.filter { $0.hasPrefix("askRemembering") }.count
        let js2 = center.add(.test, title: "stop again", item: good) { _, job in
            while !job.cancel.isCancelled { usleep(20_000) }
            return .cancelled
        }
        center.stop(js2)
        check(spin { js2.state == .stopped } && gw.calls.filter { $0.hasPrefix("askRemembering") }.count == asked, "a remembered answer isn't asked again")
        center.confirmStopAfter = 60
        center.clearFinished()

        // 24. When all jobs finish: countdown, then the action; Cancel in the countdown does nothing.
        center.whenDone = .sleep
        let jp = center.add(.test, title: "then sleep", item: good) { r, job in r.test(good, cancel: job.cancel) }
        check(spin { jp.state.isFinished }, "job before the power action")
        check(gw.calls.contains("countdown sleep 30") && gw.calls.contains("perform sleep"), "countdown, then sleep")
        check(center.whenDone == .nothing, "the power action is for one run only")
        gw.countdownAnswer = false
        center.whenDone = .shutDown
        let jp2 = center.add(.test, title: "then shut down", item: good) { r, job in r.test(good, cancel: job.cancel) }
        check(spin { jp2.state.isFinished } && !gw.calls.contains("perform shutDown"), "Cancel in the countdown stops the action")
        gw.countdownAnswer = true
        center.whenDone = .quitApp
        let jp3 = center.add(.test, title: "then quit", item: good) { r, job in r.test(good, cancel: job.cancel) }
        check(spin { jp3.state.isFinished } && quitCalls == 1, "Quit when done")
        center.clearFinished()

        // 25. Quitting while jobs run asks (Quit When Done is the default).
        gw.answers = [0]
        check(center.askQuit() == .quitWhenDone, "quit question while jobs run")
        gw.answers = [1]
        check(center.askQuit() == .stopAndQuit, "Stop Jobs and Quit")

        // 26. Unreadable inputs: left out and listed (default), or the job stops, or the user is asked.
        let unread = folder("unread")
        try? Data("x".utf8).write(to: unread.appendingPathComponent("fine.txt"))
        let lockedFile = unread.appendingPathComponent("locked.txt")
        try? Data("secret".utf8).write(to: lockedFile)
        chmod(lockedFile.path, 0)
        model.value.unreadableRule = .skip
        if case .compressed(let r) = runner.compress([unread], cancel: never, progress: { _ in }) {
            check(r.skipped.count == 1 && JobSummary.make(.compressed(r)).state == .warnings, "unreadable file left out and listed")
            try? fm.removeItem(at: r.archive)
        } else { check(false, "compress with an unreadable file") }
        model.value.unreadableRule = .stop
        if case .cancelled = runner.compress([unread], cancel: never, progress: { _ in }) { check(true, "") } else { check(false, "stop on unreadable") }
        model.value.unreadableRule = .ask
        gw.answers = [3]
        if case .cancelled = runner.compress([unread], cancel: never, progress: { _ in }) {
            check(gw.questions.last?.buttons.contains(L("Retry")) == true, "Retry, Skip, Skip All or Stop")
        } else { check(false, "ask on unreadable") }
        check(!((try? fm.contentsOfDirectory(atPath: tmp.path)) ?? []).contains { $0.hasPrefix(StableIDs.partialPrefix) }, "no partial archive after stopping")
        chmod(lockedFile.path, 0o644)
        model.value.unreadableRule = .skip

        // 27. Inputs that are gone by the time the job starts.
        if case .failed(let e, _) = runner.test(tmp.appendingPathComponent("gone.zip"), cancel: never) {
            check(e.message.contains("no longer there"), "missing input is named")
        } else { check(false, "missing input fails") }

        // 28. "Move to Trash?" after extracting, with Don't ask again.
        model.value.archiveAfter = .ask
        let t1 = sample("t1.zip", [.file("t1.txt", Data("1".utf8))], kind: .zip)
        gw.rememberAnswers = [(1, true)]
        _ = runner.extract(t1, into: folder("t1out"), cancel: never, progress: { _ in })
        check(!fm.fileExists(atPath: t1.path) && model.value.rememberedAnswers["trash-after-extract"] == 1, "trash answer remembered")
        let t2 = sample("t2.zip", [.file("t2.txt", Data("2".utf8))], kind: .zip)
        let askedBefore = gw.calls.filter { $0.hasPrefix("askRemembering") }.count
        _ = runner.extract(t2, into: folder("t2out"), cancel: never, progress: { _ in })
        check(!fm.fileExists(atPath: t2.path) && gw.calls.filter { $0.hasPrefix("askRemembering") }.count == askedBefore, "remembered: no question")
        model.value.rememberedAnswers = [:]
        model.value.archiveAfter = .leave

        // 29. Error limit, performance settings, summaries.
        let lim = JobLog(errorLimit: 3)
        for i in 0..<5 { lim.add(.error, "e\(i)") }
        check(lim.problems.count == 3 && lim.hiddenNote?.contains("2") == true, "after the limit errors are only counted")
        var perf = ArchiverCore.Settings()
        perf.energyMode = .gentler
        check(JobRunner.threads(perf) == max(1, ProcessInfo.processInfo.activeProcessorCount / 4), "gentler uses fewer threads")
        perf.threadsPerJob = 3
        check(JobRunner.threads(perf) == 3, "threads per job setting wins")
        check(JobSummary.make(.cancelled, keptPartial: true).hint.contains("incomplete"), "stopped with partial results says where")
        check(JobSummary.make(.failed(.privacyBlocked(path: "/x"), item: good)).needsPermission, "privacy failure offers System Settings")

        // 30. M4: a compress plan. Tested, checksum file, originals to the (recorded) Trash only after asking,
        // then reveal and mail (recorded).
        let c30 = folder("c30")
        let project = c30.appendingPathComponent("Project", isDirectory: true)
        try? fm.createDirectory(at: project, withIntermediateDirectories: true)
        try? Data(String(repeating: "plan ", count: 500).utf8).write(to: project.appendingPathComponent("a.txt"))
        var plan30 = CompressPlan(items: [project], options: CreateOptions())
        plan30.testAfter = true; plan30.checksum = true; plan30.reveal = true; plan30.mail = true; plan30.sourcesAfter = .trash
        gw.rememberAnswers = [(0, false)]
        if case .compressed(let r) = runner.compress(plan: plan30, cancel: never, progress: { _ in }) {
            check(r.archive.lastPathComponent == "Project.zip" && r.testPassed == true, "named by the template and tested")
            let sum = (try? String(contentsOf: r.archive.appendingPathExtension("sha256"), encoding: .utf8)) ?? ""
            check(sum.hasPrefix(Checksum.sha256(r.archive) ?? "?") && sum.contains("Project.zip"), "checksum file next to the archive")
            check(gw.calls.contains("askRemembering " + L("Move the originals to the Trash?")), "asks before moving originals")
            check(!fm.fileExists(atPath: project.path) && gw.calls.contains("trash Project"), "originals to the Trash after a clean test")
            check(gw.calls.contains("reveal Project.zip") && gw.calls.contains("mail Project.zip"), "reveal and mail afterwards")
        } else { check(false, "compress with a plan") }

        // 31. Originals stay when anything went wrong (an unreadable file was left out).
        let c31 = folder("c31")
        try? Data("ok".utf8).write(to: c31.appendingPathComponent("fine.txt"))
        let locked31 = c31.appendingPathComponent("locked.txt")
        try? Data("x".utf8).write(to: locked31)
        chmod(locked31.path, 0)
        var plan31 = CompressPlan(items: [c31], options: CreateOptions())
        plan31.sourcesAfter = .trash
        if case .compressed(let r) = runner.compress(plan: plan31, cancel: never, progress: { _ in }) {
            check(fm.fileExists(atPath: c31.path) && r.notes.contains { $0.contains(L("were not touched")) }, "originals kept after problems")
        } else { check(false, "compress with problems") }
        chmod(locked31.path, 0o644)

        // 32. One-step compress never adds into an existing archive; "zipx" naming; one archive per item.
        let notes = c30.appendingPathComponent("notes.txt")
        try? Data("n".utf8).write(to: notes)
        var quickNames: [String] = []
        for _ in 0..<2 {
            if case .compressed(let r) = runner.compress([notes], cancel: never, progress: { _ in }) { quickNames.append(r.archive.lastPathComponent) }
        }
        check(quickNames == ["notes.zip", "notes 2.zip"], "a taken name becomes “name 2”")
        var zx = CompressPlan(items: [notes], options: CreateOptions())
        zx.options.method = .zstd; zx.zipx = true
        if case .compressed(let r) = runner.compress(plan: zx, cancel: never, progress: { _ in }) {
            check(r.archive.pathExtension == "zipx", "modern-method ZIP named .zipx when asked")
        } else { check(false, "zipx") }
        let perItemPlans = CompressPlan(items: [notes, project], options: CreateOptions()).split()
        check(perItemPlans.count == 2 && perItemPlans.allSatisfy { $0.items.count == 1 && $0.baseName == nil }, "one archive per item")

        // 33. Synchronize asks first; Cancel leaves the archive alone; Synchronize updates it.
        var sync = CompressPlan(items: [notes], options: CreateOptions())
        sync.whenExists = .update(.sync)
        gw.answers = [1]
        if case .cancelled = runner.compress(plan: sync, cancel: never, progress: { _ in }) {
            check(gw.questions.last?.title == L("Synchronize “%@”?", "notes.zip"), "synchronize asks first")
        } else { check(false, "synchronize cancelled") }
        gw.answers = [0]
        if case .compressed(let r) = runner.compress(plan: sync, cancel: never, progress: { _ in }) {
            check(r.updated && r.archive.lastPathComponent == "notes.zip", "synchronize updates the archive in place")
        } else { check(false, "synchronize") }

        // 34. The Compress window's choices: format rules, name extension, passwords, presets, per-format memory.
        let ch = CompressChoices(items: [notes], settings: model.value)
        check(ch.baseName == "notes" && ch.format == .zip, "window starts with the template name and last format")
        ch.level = .maximum
        ch.format = .sevenZip
        check(ch.method == CreateMethod.standard(for: .sevenZip), "a format change picks that format's method")
        ch.format = .zip
        check(ch.level == .maximum, "each format keeps its own choices")
        ch.baseName = "backup.7z"
        ch.nameEdited()
        check(ch.format == .sevenZip && ch.baseName == "backup" && ch.fileName == "backup.7z", "typing .7z switches the format")
        ch.method = .bzip2
        ch.encrypt = true
        check(ch.formatNote == nil && ch.method == .lzma2 && !ch.methods.contains(.bzip2), "7z password: only methods it can encrypt (M7)")
        ch.password = "s"; ch.confirm = "s"
        check(ch.options.password == "s" && ch.options.encryptNames, "7z password with encrypted names goes into the options")
        ch.encryptNames = false; ch.solid = false
        check(!ch.options.encryptNames && !ch.options.solid, "names visible and non-solid on request")
        ch.format = .zip
        check(ch.encrypt && ch.formatNote == nil, "switching to ZIP keeps the password choice")
        ch.format = .sevenZip
        check(!ch.encryptNames && !ch.solid, "7z keeps its own encryption choices")
        ch.format = .zip
        ch.format = .tarGz
        check(!ch.encrypt, "a format change drops what it can't do")
        ch.format = .zip
        ch.encrypt = true; ch.password = "a"; ch.confirm = "b"
        check(ch.problem == L("The two passwords are different."), "passwords must match")
        ch.confirm = "a"
        check(ch.problem == nil && ch.options.password == "a", "matching password goes into the options")
        let savedPreset = ch.asPreset(named: "Mine")
        let ch2 = CompressChoices(items: [notes], settings: model.value)
        ch2.apply(savedPreset)
        check(ch2.format == .zip && ch2.level == .maximum && ch2.encrypt && ch2.presetName == "Mine", "a saved preset brings back the choices")
        ch2.baseName = "notes"
        ch2.encrypt = false
        check(ch2.nameTaken, "an existing name is noticed (final name, with extension)")
        ch2.items = [notes, project]
        ch2.perItem = true
        check(ch2.plans().count == 2 && !ch2.nameTaken, "one archive per item from the window")
        let commentFile = c30.appendingPathComponent("comment.txt")
        try? Data("From a file ✓".utf8).write(to: commentFile)
        ch2.loadComment(from: commentFile)
        check(ch2.comment == "From a file ✓", "comment loaded from a text file")
        check(!((try? fm.contentsOfDirectory(atPath: c30.path)) ?? []).contains { $0.hasPrefix(StableIDs.partialPrefix) }, "no partial archives left")

        // 35. M5: the archive window's model. Folders, history, path bar, search, flat list, sorting, selection.
        let innerZip = sample("inner.zip", [.file("deep/note.txt", Data("deep".utf8))], kind: .zip)
        let outer = sample("browse.zip", [
            .file("docs/a.txt", Data("aaaa".utf8)), .file("docs/b.txt", Data("b".utf8)), .file("docs/sub/c.md", Data("c".utf8)),
            .file("pics/p.png", Data(repeating: 1, count: 3000)), .fileMode("run.command", Data("echo".utf8), mode: 0o755),
            .file("site/page.html", Data("<p>x</p>".utf8)), .file("nested/inner.zip", (try? Data(contentsOf: innerZip)) ?? Data()),
            .file("../escape.txt", Data("e".utf8)),
        ], kind: .zip)
        if let tree = try? ArchiveListing.load(outer) {
            let b = ArchiveBrowser(tree: tree, passwords: [], settings: model.value)
            var changes = 0
            b.onChange = { changes += 1 }
            check(b.rows.prefix(4).map(\.name) == ["docs", "nested", "pics", "site"], "folders first, natural order")
            check(b.rows.contains { $0.warning != nil }, "an entry that leaves the archive is listed with a mark")
            b.go(to: tree.node(at: "docs")!)
            check(b.rows.map(\.name) == ["sub", "a.txt", "b.txt"] && changes > 0, "into a folder")
            b.go(to: tree.node(at: "docs/sub")!)
            check(b.pathParts.map(\.title) == ["browse.zip", "docs", "sub"], "path bar parts")
            b.goBack()
            check(b.folder.path == "docs" && b.canGoForward, "back")
            b.goForward()
            check(b.folder.path == "docs/sub", "forward")
            b.goUp()
            check(b.folder.path == "docs" && b.selection.map(\.name) == ["sub"], "enclosing folder selects where we came from")
            check(b.go(toPath: "/pics/") && b.folder.path == "pics" && !b.go(toPath: "nope"), "go to a typed folder")
            b.goRoot()
            b.search = "*.txt"
            check(Set(b.rows.filter { $0.warning == nil }.map(\.name)) == ["a.txt", "b.txt"] && b.rows.contains { $0.warning != nil }, "search finds names in subfolders, and the marked entry too")
            b.search = ""
            b.layout.flat = true
            check(b.rows.contains { $0.path == "docs/sub/c.md" } && !b.rows.contains { $0.isFolder && !$0.children.isEmpty }, "flat list")
            b.layout.flat = false
            b.go(to: tree.node(at: "docs")!)
            b.sort(by: .size)
            check(b.rows.filter { !$0.isFolder }.first?.name == "a.txt" && !b.layout.sortAscending, "size sorts largest first")
            b.sort(by: .size)
            check(b.layout.sortAscending, "a second click reverses")
            b.sort(by: .name)
            b.selectAll()
            check(b.selection.count == 3, "select all")
            b.select(pattern: "*.txt")
            check(b.selection.map(\.name) == ["a.txt", "b.txt"], "select by name")
            b.invertSelection()
            check(b.selection.map(\.name) == ["sub"], "invert selection")
            b.select(pattern: "a.txt")
            b.selectSameKind()
            check(b.selection.count == 2, "select same kind")
            check(b.copyText(paths: true) == "docs/a.txt\ndocs/b.txt", "copy paths")
            check(b.status(sizes: .exact).contains("2 of 3"), "status line counts the selection")
            let ex = b.extractSelection(.selected)
            check(ex.only == ["docs/a.txt", "docs/b.txt"] && ex.strip == "docs", "extract selected lands without the folder above")
            check(b.extractSelection(.all).only == nil, "extract all")
            let csv = b.export(style: .csvComma)
            check(csv.hasPrefix("Name,") && csv.contains("a.txt"), "export the listing")

            // What double-clicking does (G-A4.8–A4.11).
            b.goRoot()
            var s = model.value
            check(b.decide(tree.node(at: "docs")!, settings: s) == .folder, "a folder opens in place")
            check(b.decide(tree.node(at: "nested/inner.zip")!, settings: s) == .nested, "an archive opens as a nested level")
            check(b.decide(tree.node(at: "run.command")!, settings: s) == .open(whole: false, program: true, app: nil), "a program asks first")
            check(b.decide(tree.node(at: "site/page.html")!, settings: s) == .open(whole: true, program: false, app: nil), "a web page takes its neighbours along")
            s.openRules = [OpenRule(pattern: "*.txt", action: .preview), OpenRule(pattern: "*.png", action: .openWith, app: "/Applications/Preview.app")]
            check(b.decide(tree.node(at: "docs/a.txt")!, settings: s) == .preview, "a rule picks the viewer")
            check(b.decide(tree.node(at: "pics/p.png")!, settings: s) == .open(whole: false, program: false, app: "/Applications/Preview.app"), "a rule picks the app")
            s.warnBeforePrograms = false
            check(b.decide(tree.node(at: "run.command")!, settings: s) == .open(whole: false, program: false, app: nil), "program warning can be turned off")

            // A nested archive: taken out to the cache, opened as a level, removed again when left (G-A3.31).
            let cache = EntryCache(folder: tmp.appendingPathComponent("cache"), staging: staging)
            var left: [URL] = []
            b.onLeaveLevel = { left.append($0); cache.discard($0) }
            b.go(to: tree.node(at: "nested")!)
            try? b.enter(tree.node(at: "nested/inner.zip")!, take: { n in
                let got = try cache.take([n.path], from: outer)
                return (got.folder, got.urls[0])
            }, load: { u in (try ArchiveListing.load(u), []) })
            check(b.isNested && b.pathParts.map(\.title) == ["browse.zip", "nested", "inner.zip"], "nested level in the path bar")
            check(b.rows.map(\.name) == ["deep"] && b.hereFolder == outer.deletingLastPathComponent(), "inner listing; extract here goes next to the outer archive")
            b.goUp()
            check(!b.isNested && b.folder.path == "nested" && b.selection.map(\.name) == ["inner.zip"], "leaving the nested level")
            check(left.count == 1 && cache.takenFolders.isEmpty, "the nested archive's copy is removed when it is left")
            b.goBack()
            check(!b.isNested, "history never returns into a level that was left")

            // Reload keeps the folder; bookmarks and reopening remember where we were.
            b.go(to: tree.node(at: "docs")!)
            if let again = try? ArchiveListing.load(outer) { b.reload(again) }
            check(b.folder.path == "docs" && b.tree !== tree, "reload keeps the folder")
            check(b.bookmark().folder == "docs" && b.saved().archive == outer.path, "bookmark and saved window")
            var hist = model.value
            hist.noteRecent(outer)
            check(hist.recentArchives.first == outer.path, "recent archives")
        } else { check(false, "list the browse sample") }

        // 36. M6: changing an archive from its window (never shown): add with a name clash, delete, undo and redo,
        // rename, new folder, move, comment, paste and copy, write-back of an edited entry, a nested archive written
        // through, read-only archives, Save a Copy, renaming several, deleting by pattern.
        do {
            let host = AppDelegate(gateway: gw, defaults: defaults, support: folder("support6"))
            host.jobs.window = { _ in }
            host.jobs.dock = { _ in }
            host.jobs.windowDelay = 0.05
            host.editWatcher.useTimer = false
            func waitFor(_ what: String, _ cond: () -> Bool) { check(spin(cond, 20), what) }
            func text(_ archive: URL, _ path: String, password: String? = nil) -> String? {
                let c = EntryCache(folder: tmp.appendingPathComponent("peek-" + UUID().uuidString), staging: staging)
                defer { c.clear() }
                guard let got = try? c.take([path], from: archive, passwords: password.map { [$0] } ?? []) else { return nil }
                return try? String(contentsOf: got.urls[0], encoding: .utf8)
            }
            func disk(_ name: String, _ body: String) -> URL {
                let u = folder("disk6").appendingPathComponent(name)
                try? Data(body.utf8).write(to: u)
                return u
            }
            let inner = sample("inner6.zip", [.file("deep.txt", Data("deep".utf8))], kind: .zip)
            let ed = sample("edit6.zip", [
                .file("docs/a.txt", Data("alpha".utf8)), .file("docs/b.txt", Data("bravo".utf8)), .file("top.txt", Data("top".utf8)),
                .file("nested/inner.zip", (try? Data(contentsOf: inner)) ?? Data()),
            ], kind: .zip)
            let w = ArchiveWindowController(url: ed, host: host)
            host.archiveWindows.append(w)
            waitFor("the window reads the archive") { w.browser?.tree.isPartial == false }
            if let b = w.browser {
                check(w.canEdit && w.levelEditability == .writable(.zip, encrypted: false), "a ZIP can be changed")
                check(w.validateMenuItem(NSMenuItem(title: "", action: #selector(ArchiveWindowController.addFiles(_:)), keyEquivalent: "")), "Add is enabled")

                // Adding: a name already there asks; Keep Both stores "top 2.txt".
                gw.answers = []; gw.addClashAnswers = [(.keepBoth, false)]
                w.add([disk("top.txt", "new top"), disk("fresh.txt", "fresh")], into: "")
                waitFor("added with Keep Both") { b.tree.node(at: "top 2.txt") != nil && b.tree.node(at: "fresh.txt") != nil }
                check(gw.calls.contains("addClash top.txt") && text(ed, "top.txt") == "top" && text(ed, "top 2.txt") == "new top", "the clash asked; both kept")
                check(b.selection.map(\.name).sorted() == ["fresh.txt", "top 2.txt"], "the added items are selected")

                // Deleting asks with the item's name, and can be undone and redone.
                b.go(to: b.tree.node(at: "docs")!)
                b.selection = [b.tree.node(at: "docs/b.txt")!]
                gw.answers = [0]
                w.deleteEntries(nil)
                waitFor("deleted") { b.tree.node(at: "docs/b.txt") == nil }
                check(gw.questions.last?.title == "Delete “b.txt” from the archive?", "delete asks with the name")
                check(w.undo.canUndo && w.undo.undoActionName == "Delete", "Undo Delete is offered")
                w.undo.undo()
                waitFor("undo brings it back") { w.browser?.tree.node(at: "docs/b.txt") != nil }
                check(w.undo.canRedo, "Redo is offered")
                w.undo.redo()
                waitFor("redo deletes again") { w.browser?.tree.node(at: "docs/b.txt") == nil && w.browser?.tree.isPartial == false }
            }
            if let b = w.browser {
                // Renaming: a clash is refused before anything is written; a good name is written and selected.
                b.go(to: b.tree.node(at: "docs") ?? b.tree.root)
                b.selection = [b.tree.root.children.first { $0.name == "docs" }!.children.first { $0.name == "a.txt" }!]
                gw.textAnswers = ["alpha.txt"]
                w.renameEntry(nil)
                waitFor("renamed") { w.browser?.tree.node(at: "docs/alpha.txt") != nil }
                check(w.browser?.selection.map(\.path) == ["docs/alpha.txt"], "the renamed item is selected")
                b.selection = [b.tree.node(at: "docs/alpha.txt")!]
                gw.textAnswers = ["bad/name"]; gw.answers = [0]
                let jobsBefore = host.jobs.jobs.count
                w.renameEntry(nil)
                check(gw.questions.last?.title == "“bad/name” can't be used" && host.jobs.jobs.count == jobsBefore, "a name with / is refused")
                check(gw.textValues.suffix(2) == ["alpha.txt", "bad/name"], "after a refused name, Rename asks again with what was typed")

                // New folder in the current folder, then moving an item into it.
                gw.textAnswers = ["Inbox"]
                w.newFolder(nil)
                waitFor("new folder") { w.browser?.tree.node(at: "docs/Inbox") != nil }
                w.move(["top.txt"], into: "docs/Inbox")
                waitFor("moved") { w.browser?.tree.node(at: "docs/Inbox/top.txt") != nil && w.browser?.tree.node(at: "top.txt") == nil }
                w.move(["docs"], into: "docs/Inbox")
                check(gw.questions.last?.title == "“docs” can't go into itself", "a folder can't go into itself")

                // Comment, paste and copy.
                gw.longTextAnswers = ["Hello ✓"]
                w.editComment(nil)
                waitFor("comment written") { ZipComment.read(ed) == "Hello ✓" }
                gw.clipboardFiles = [disk("pasted.txt", "pasted")]
                w.paste(nil)
                waitFor("pasted into the current folder") { w.browser?.tree.node(at: "docs/pasted.txt") != nil }
                b.selection = [b.tree.node(at: "docs/alpha.txt")!]
                w.copy(nil)
                waitFor("copied for Finder") { gw.copiedFiles.count == 1 }
                check((try? String(contentsOf: gw.copiedFiles[0], encoding: .utf8)) == "alpha", "the copy holds the entry")
                check(ZipComment.read(ed) == "Hello ✓", "changes keep the comment")
            }
            if let b = w.browser {
                // Write-back: an entry opened for editing is watched; "Not Now" asks once per change; closing asks.
                b.selection = [b.tree.node(at: "docs/alpha.txt")!]
                w.editEntry(nil)
                waitFor("the opened entry is watched") { host.editWatcher.items.count == 1 }
                let copy = host.editWatcher.items[0].file
                try? Data("ALPHA 2".utf8).write(to: copy)
                gw.answers = [1]
                host.editWatcher.check()
                host.editWatcher.check()
                check(gw.calls.filter { $0 == "ask “alpha.txt” was changed" }.count == 1, "Not Now asks once for that change")
                check(host.editWatcher.pending(for: ed).count == 1, "the change is pending")
                gw.answers = [2]
                check(w.windowShouldClose(w.window!) == false, "closing with a pending change asks; Cancel keeps the window")
                gw.answers = [0]
                try? Data("ALPHA 22".utf8).write(to: copy)
                host.editWatcher.check()
                waitFor("Update writes the copy back") { text(ed, "docs/alpha.txt") == "ALPHA 22" && host.editWatcher.pending().isEmpty }
                host.settings.value.autoUpdateEdits = true
                let asked = gw.questions.count
                try? Data("ALPHA 333".utf8).write(to: copy)
                host.editWatcher.check()
                waitFor("written back without asking when chosen") { text(ed, "docs/alpha.txt") == "ALPHA 333" }
                check(gw.questions.count == asked, "no question with automatic updates")
                host.settings.value.autoUpdateEdits = false
                check(host.editWatcher.holds(host.editWatcher.items[0].cacheFolder), "the edited copy's folder is kept")
            }
            if let b = w.browser {
                // A nested archive: the change is written into it and through to the outer archive.
                waitFor("listing settled") { w.browser?.tree.node(at: "nested/inner.zip") != nil && !host.jobs.isBusy }
                b.goRoot()
                w.open(b.tree.node(at: "nested/inner.zip")!)
                waitFor("the nested archive opens in place") { w.browser?.isNested == true }
                check(w.canEdit, "a nested ZIP in a ZIP can be changed")
                w.add([disk("deep2.txt", "deeper")], into: "")
                waitFor("added inside the nested archive") { w.browser?.tree.node(at: "deep2.txt") != nil }
                let c = EntryCache(folder: tmp.appendingPathComponent("peek-nested"), staging: staging)
                if let got = try? c.take(["nested/inner.zip"], from: ed) {
                    check(text(got.urls[0], "deep2.txt") == "deeper", "the outer archive holds the changed nested archive")
                } else { check(false, "take the nested archive back out") }
                c.clear()
                check(!w.undo.canUndo || w.undo.undoActionName == "Add", "nested changes undo on the outer archive")
                b.goUp()

                // Renaming several, deleting by pattern, cleaning, Save a Copy.
                b.go(to: b.tree.node(at: "docs")!)
                b.selection = ["docs/alpha.txt", "docs/pasted.txt"].compactMap { b.tree.node(at: $0) }
                gw.pairAnswers = [(".txt", ".md")]
                w.replaceTextInNames(nil)
                waitFor("renamed several") { w.browser?.tree.node(at: "docs/alpha.md") != nil && w.browser?.tree.node(at: "docs/pasted.md") != nil }
                gw.textAnswers = ["*.md"]; gw.answers = [0]
                w.deleteMatching(nil)
                waitFor("deleted by pattern") { w.browser?.tree.node(at: "docs/alpha.md") == nil && w.browser?.tree.node(at: "docs/pasted.md") == nil }
                gw.answers = [0]
                w.deleteMacFiles(nil)
                check(gw.questions.last?.title == "No Mac files found", "nothing to clean says so")
                let copyURL = tmp.appendingPathComponent("saved copy.zip")
                gw.saveAnswer = copyURL
                w.saveCopy(nil)
                check((try? Inspector.list(copyURL).1.count) == (try? Inspector.list(ed).1.count), "Save a Copy")
            }
            let historyFolder = w.history.folder
            w.close()
            check(!fm.fileExists(atPath: historyFolder.path), "undo copies go when the window closes")

            // A read-only archive: the reason, no job, and a warning before opening an entry in another app.
            let ro = tmp.appendingPathComponent("parts.zip.001")
            try? fm.copyItem(at: inner, to: ro)
            let w2 = ArchiveWindowController(url: ro, host: host)
            waitFor("the read-only archive loads") { w2.browser?.tree.isPartial == false }
            if let b2 = w2.browser {
                check(!w2.canEdit && w2.levelEditability.reason == "Split archives can't be changed.", "split archives are read-only")
                check(!w2.validateMenuItem(NSMenuItem(title: "", action: #selector(ArchiveWindowController.deleteEntries(_:)), keyEquivalent: "")), "Delete is disabled")
                b2.selection = [b2.tree.node(at: "deep.txt")!]
                let jobsBefore = host.jobs.jobs.count
                gw.answers = [0]
                w2.deleteEntries(nil)
                check(gw.questions.last?.title == "“parts.zip.001” can't be changed" && host.jobs.jobs.count == jobsBefore, "a change explains why not")
                gw.answers = [1]
                let item = NSMenuItem(); item.representedObject = "/System/Applications/TextEdit.app"
                w2.openWithApp(item)
                check(gw.questions.last?.title.hasPrefix("Changes can't be saved") == true && !gw.calls.contains { $0.hasPrefix("openWith TextEdit.app deep.txt") },
                      "opening in another app warns first; Cancel opens nothing")
            }
            w2.close()
            host.editWatcher.stop()
            host.entryCache.clearAll()
        }

        // 37. M7: a 7z with encrypted names from its window: asks the password once, adds a file, the names stay
        // hidden and the new file is encrypted.
        do {
            let host = AppDelegate(gateway: gw, defaults: defaults, support: folder("support7"))
            host.jobs.window = { _ in }
            host.jobs.dock = { _ in }
            host.jobs.windowDelay = 0.05
            host.editWatcher.useTimer = false
            let src7 = folder("src7/Box")
            try? Data("one".utf8).write(to: src7.appendingPathComponent("one.txt"))
            var o7 = CreateOptions(); o7.format = .sevenZip; o7.password = "sesame"
            let made = try? Creator(staging: staging, trash: { _ in }).create(from: [src7], at: tmp.appendingPathComponent("hidden7.7z"), options: o7)
            if let a7 = made?.archive {
                check((try? Inspector.list(a7)) == nil, "names of the new 7z need the password")
                gw.passwords = ["sesame"]
                let w = ArchiveWindowController(url: a7, host: host)
                host.archiveWindows.append(w)
                check(spin({ w.browser?.tree.isPartial == false && w.browser?.tree.node(at: "Box/one.txt") != nil }, 20), "the window opens it with the password")
                check(w.canEdit && w.levelEditability == .writable(.sevenZip, encrypted: true), "an encrypted 7z can be changed")
                let add = folder("disk7").appendingPathComponent("two.txt")
                try? Data("two".utf8).write(to: add)
                gw.addClashAnswers = []
                w.add([add], into: "Box")
                check(spin({ w.browser?.tree.node(at: "Box/two.txt") != nil }, 20), "a file is added")
                check((try? Inspector.list(a7)) == nil, "the names are still hidden")
                let listed = try? Inspector.list(a7, passwords: ["sesame"]).1
                check(listed?.first { $0.path == "Box/two.txt" }?.isEncrypted == true, "the added file is encrypted with the archive's password")
                w.close()
            } else {
                check(false, "an encrypted 7z can be made")
            }
            host.editWatcher.stop()
            host.entryCache.clearAll()
        }

        // 38. M7: passwords. The prompt's wording, "Use for other archives" until the queue empties, saved
        // passwords (in memory here, never the Keychain), a kept password that fails, skipping encrypted files, the
        // administrator's policy, and the Compress window's password choices.
        do {
            let pwSrc: [TestArchives.Entry] = [.file("in/a.txt", Data("alpha".utf8)), .file("in/b.txt", Data("beta".utf8))]
            func zip(_ n: String, _ pw: String) -> URL { sample(n, pwSrc, kind: .zip, password: pw) }
            let keeper = runner.keeper
            func extracted(_ a: URL) -> Bool {
                if case .extracted = runner.extract(a, into: folder("pw-x-" + UUID().uuidString), cancel: never, progress: { _ in }) { return true }
                return false
            }
            func prompts() -> [String] { gw.calls.filter { $0.hasPrefix("password") } }
            var before = prompts().count
            gw.passwords = ["bad", "open-1"]
            check(extracted(zip("pw1.zip", "open-1")), "a wrong password, then the right one, extracts")
            check(Array(prompts().dropFirst(before)) == ["password first", "password retry"], "asked, then asked again after a wrong one")
            check(gw.passwordQuestions.last?.quick == true, "a ZIP says the password is wrong, not that it may be damaged")

            before = prompts().count
            gw.passwords = ["shared"]; gw.passwordTicks = [(applyToAll: true, save: false)]
            check(extracted(zip("pw2.zip", "shared")), "extracted with Use for other archives ticked")
            check(extracted(zip("pw3.zip", "shared")), "the next archive with that password opens without asking")
            check(prompts().count == before + 1, "only one prompt for both")
            // The kept password fails on another archive: ask, as a first prompt.
            before = prompts().count
            gw.passwords = ["other"]
            check(extracted(zip("pw4.zip", "other")), "a kept password that fails falls back to asking")
            check(Array(prompts().dropFirst(before)) == ["password first"], "the failed kept password isn't reported as the user's mistake")
            keeper.forgetSession()
            check(keeper.keptForOpening.isEmpty, "kept passwords are dropped when the queue empties")

            before = prompts().count
            gw.passwords = ["saved-one"]; gw.passwordTicks = [(applyToAll: false, save: true)]
            check(extracted(zip("pw5.zip", "saved-one")), "extracted with Save ticked")
            check(keeper.withVault { $0.items.map(\.password) } == ["saved-one"], "the password is saved (memory store in the self-test)")
            check(extracted(zip("pw6.zip", "saved-one")), "a saved password opens the next archive")
            check(prompts().count == before + 1, "without asking")
            model.value.trySavedPasswords = .never
            gw.passwords = []
            check(!extracted(zip("pw7.zip", "saved-one")), "with Never, saved passwords aren't tried (the prompt was cancelled)")
            model.value.trySavedPasswords = .always
            keeper.lockSaved()
            check(keeper.withVault { $0.isLocked && $0.items.isEmpty }, "locking drops the list from memory")
            keeper.lockIfIdle()
            check(extracted(zip("pw8.zip", "saved-one")), "a locked list unlocks when needed")
            keeper.withVault { _ = $0.unlock(now: Date().addingTimeInterval(-3600)) }
            model.value.passwordAutoLockMinutes = 5
            keeper.withVault { v in _ = v.candidates(for: tmp.appendingPathComponent("x.zip"), rule: .always, now: Date().addingTimeInterval(-600)) }
            keeper.lockIfIdle()
            check(keeper.withVault { $0.isLocked }, "saved passwords lock after the idle minutes")
            try? keeper.withVault { v in _ = v.unlock(); try v.eraseAll() }

            // 7z: a wrong password may also be damage.
            var o = CreateOptions(); o.format = .sevenZip; o.password = "seven"
            let srcPw = folder("pw-src/Box")
            try? Data("x".utf8).write(to: srcPw.appendingPathComponent("x.txt"))
            if let s7 = try? Creator(staging: staging, trash: { _ in }).create(from: [srcPw], at: tmp.appendingPathComponent("pw.7z"), options: o).archive {
                gw.passwords = ["nope", "seven"]
                check(extracted(s7), "a 7z extracts after a retry")
                check(gw.passwordQuestions.last?.retry == true && gw.passwordQuestions.last?.quick == false,
                      "a 7z retry says the password didn't work or the archive is damaged")
            } else { check(false, "an encrypted 7z for the prompt test") }

            // Skip encrypted files when testing (G-A5.22): no prompt.
            before = prompts().count
            if case .tested(let t, _) = runner.test(zip("pw9.zip", "skip"), skipEncrypted: true, cancel: never) {
                check(t.skippedEncrypted == 2 && prompts().count == before, "testing can skip encrypted files without asking")
            } else { check(false, "testing can skip encrypted files without asking") }

            // G-A5.25: forbidden by an administrator: no Save box, nothing saved.
            let strict = PasswordKeeper(gateway: gw, store: MemorySecretStore(), settings: { model.value }, forbidden: true)
            gw.passwords = ["p"]; gw.passwordTicks = [(applyToAll: false, save: true)]
            let z10 = zip("pw10.zip", "p")
            let got = try? strict.run(z10) { pw in try Inspector.test(z10, passwords: pw) }
            check(got != nil && gw.passwordQuestions.last?.canSave == false, "the policy hides Save to saved passwords")
            check(strict.withVault { $0.items.isEmpty && !$0.unlock() }, "and nothing can be saved or unlocked")

            // Compress window choices (G-A5.1 – G-A5.10).
            let cc = CompressChoices(items: [srcPw], settings: model.value)
            cc.format = .zip; cc.encrypt = true; cc.zipEncryption = .aes128; cc.password = "abc"; cc.confirm = ""
            check(cc.problem != nil && cc.encryptionState.contains("different"), "two hidden fields must match")
            cc.showPassword = true
            check(cc.problem == nil && cc.options.zipEncryption == .aes128 && cc.options.password == "abc", "one shown field is enough; ZIP AES-128 is passed on")
            check(cc.passwordWarnings.contains { $0.contains("8") } && cc.strength == .veryWeak, "a short password is warned about")
            cc.generatePassword(length: 24, lettersAndDigitsOnly: true)
            check(cc.password.count == 24 && cc.password == cc.confirm && cc.strength == .strong, "the generator fills both fields")
            cc.format = .aea; cc.password = "short"
            check(cc.encrypt && cc.problem?.contains("20") == true, ".aea is always encrypted and needs 20 characters")
            cc.format = .tarGz
            check(cc.encryptionState.contains("can't be encrypted"), "a format without encryption says so")
            model.value.useDefaultPassword = true
            keeper.withVault { v in _ = v.unlock(); try? v.add(SavedPassword(label: "d", password: "default-pw", isDefault: true)) }
            let cd = CompressChoices(items: [srcPw], settings: model.value)
            cd.defaultPassword = { keeper.defaultPassword() }
            cd.format = .zip; cd.encrypt = true
            check(cd.password == "default-pw" && cd.confirm == "default-pw", "the default saved password is filled in")
            model.value.useDefaultPassword = false
            try? keeper.withVault { try $0.eraseAll() }
        }

        // 39. M8 volumes: the Compress window's part size, a split ZIP made by a job, extracted from its first part,
        // and every part moved to the Trash afterwards (G-A6.1 – G-A6.3, G-A6.6, G-A6.11).
        do {
            let src = folder("vol-src/Pack")
            var x: UInt64 = 7
            var noise = Data(count: 200_000)
            noise.withUnsafeMutableBytes { b in for i in 0..<b.count { x = x &* 6364136223846793005 &+ 1442695040888963407; b[i] = UInt8(truncatingIfNeeded: x >> 33) } }
            try? noise.write(to: src.appendingPathComponent("noise.bin"))
            let vc = CompressChoices(items: [src], settings: model.value)
            vc.format = .zip
            vc.splitText = "lots"
            check(vc.problem?.contains("part size") == true, "an unreadable part size is refused")
            vc.splitText = "50 KB"
            check(vc.problem == nil && vc.options.volumeSize == 50_000, "50 KB parts are passed on")
            gw.answers = [1]
            check(!CompressWindowController.partSizeOK(vc, gateway: gw), "a very small part size is confirmed first (Back stays)")
            vc.format = .dmg
            check(vc.options.volumeSize == 0, "disk images aren't split")
            var plan = CompressPlan(items: [src], options: { var o = CreateOptions(); o.format = .zip; o.level = .store; o.volumeSize = 50_000; return o }())
            plan.folder = folder("vol-out")
            if case .compressed(let r) = runner.compress(plan: plan, cancel: never, progress: { _ in }) {
                let set = try? VolumeSet.find(r.archive)
                check(r.archive.lastPathComponent == "Pack.zip" && (set?.parts.count ?? 0) >= 4, "a split ZIP is made as Pack.z01 … Pack.zip")
                var ep = runner.plan()
                ep.destination = .folder(folder("vol-x"))
                ep.archiveAfter = .trash
                let first = r.archive.deletingLastPathComponent().appendingPathComponent("Pack.z01")
                let trashedBefore = gw.calls.filter { $0.hasPrefix("trash ") }.count
                if case .extracted = runner.extract(first, plan: ep, cancel: never, progress: { _ in }) {
                    check((try? Data(contentsOf: folder("vol-x").appendingPathComponent("Pack/noise.bin"))) == noise, "extracted from its first part")
                    check(gw.calls.filter { $0.hasPrefix("trash ") }.count - trashedBefore == set?.parts.count, "every part goes to the Trash")
                } else { check(false, "a split ZIP extracts from its first part") }
            } else { check(false, "a split ZIP is made") }
        }

        // 40. M8 integrity: checksums window, Repair as a job, damage help, the benchmark (G-A7.3, G-A7.5, G-A7.6,
        // G-A7.9, G-A11.15).
        do {
            let tools = menu.items.first { $0.title == L("Tools") }?.submenu
            check(tools?.items.contains { $0.action == #selector(AppDelegate.repairArchive(_:)) } == true
                  && tools?.items.contains { $0.action == #selector(AppDelegate.showBenchmark(_:)) } == true, "Tools menu: Repair Archive… and Benchmark…")
            let archiveMenu = menu.items.first { $0.title == L("Archive") }?.submenu
            check(archiveMenu?.items.contains { $0.action == #selector(AppDelegate.checksumsFrontOrChoose(_:)) } == true, "Archive › Show Checksums…")

            let sums = sample("sums.zip", [.file("one.txt", Data("abc".utf8)), .file("two.txt", Data("123456789".utf8))], kind: .zip)
            model.value.checksumKinds = [.sha256, .crc32]
            let cm = ChecksumsModel(archive: sums, paths: [], passwords: [], settings: model, gateway: gw)
            if let rep = try? Checksums.report(sums, kinds: cm.kinds) { cm.report = rep }
            check(cm.report.lines.count == 2 && cm.report.combined[.sha256] != nil, "checksums of every entry plus a combined value")
            gw.clipboardText = "BA7816BF8F01CFEA414140DE5DAE2223B00361A396177A9CB410FF61F20015AD"
            cm.pasteToCompare()
            check(cm.comparison?.ok == true && cm.comparison?.text.contains("one.txt") == true, "a pasted checksum is matched to its entry")
            cm.compareText = "0123456789abcdef0123456789abcdef"
            check(cm.comparison?.ok == false && cm.comparison?.text.contains("MD5") == true, "a value of another kind says which kind to choose")
            cm.uppercase = true
            cm.copyAll()
            check(gw.copied.contains("# SHA-256") && gw.copied.contains("BA7816BF") && gw.copied.contains("one.txt 352441C2"), "Copy All in checksum-file form")
            check(model.value.checksumUppercase, "uppercase is remembered")
            let saved = tmp.appendingPathComponent("sums.txt")
            gw.saveAnswer = saved
            cm.save()
            check((try? String(contentsOf: saved, encoding: .utf8))?.contains("two.txt") == true, "checksums saved to a file")
            gw.saveAnswer = nil

            // Repair: Test Only, then a repaired copy; a damaged archive's error comes with what to try.
            let hurt = sample("hurt.zip", [.file("a.txt", Data("abc".utf8)), .file("b.txt", Data(repeating: 7, count: 5_000))], kind: .zip)
            if var d = try? Data(contentsOf: hurt), let cd = d.range(of: Data([0x50, 0x4B, 0x01, 0x02]))?.lowerBound {
                d = d.prefix(cd)
                try? d.write(to: hurt)
            }
            if case .repaired(let r, _) = runner.repair(hurt, testOnly: true, cancel: never) {
                check(r.output == nil && r.recovered == 2 && r.indexMissing, "Test Only finds every entry and writes nothing")
                check(JobSummary.make(.repaired(r, archive: hurt)).summary == L("%d of %d entries can be recovered", 2, 2), "Test Only says what a repair would keep")
            } else { check(false, "Test Only runs") }
            if case .repaired(let r, _) = runner.repair(hurt, testOnly: false, cancel: never), let out = r.output {
                check(out.lastPathComponent == "hurt (repaired).zip" && ((try? Inspector.test(out))?.isOK ?? false), "Repair writes a sound copy next to it")
                check(JobSummary.make(.repaired(r, archive: hurt)).summary == L("Recovered %d of %d entries", 2, 2), "Recovered n of m entries")
            } else { check(false, "Repair runs") }
            let notZip = tmp.appendingPathComponent("plain.zip")
            try? Data("plain text".utf8).write(to: notZip)
            if case .failed(.notAnArchive, _) = runner.repair(notZip, testOnly: true, cancel: never) {} else { check(false, "a file that isn't a ZIP is refused") }
            let help = JobSummary.make(.failed(.damaged(name: "x.zip", detail: DamageText.plain("CRC error")), item: hurt))
            check(help.lines.contains { $0.1 == L("What to try:") } && help.lines.contains { $0.1.contains("Repair") }, "damage errors list what to try")
            let parts = JobSummary.make(.failed(.missingPart(name: "x.7z", part: "x.7z.002", first: false), item: hurt))
            check(parts.lines.contains { $0.1.contains("every part") } && !parts.lines.contains { $0.1.contains("Repair") }, "a missing part says to gather the parts")

            // Benchmark: the warning can cancel; a short run gives readings; Stop; Copy Results.
            model.value.benchmark = BenchSettings()
            let bm = BenchmarkModel(settings: model, gateway: gw)
            bm.setMethod(.zstd)
            check(model.value.benchmark.method == .zstd && model.value.benchmark.level == BenchMethod.zstd.defaultLevel, "benchmark choices are remembered")
            bm.bench.threads = 1; bm.bench.level = 1; bm.bench.dataSize = 100_000
            gw.answers = [1]
            bm.start()
            check(!bm.running && gw.calls.last?.hasPrefix("ask") == true, "the benchmark warns before it starts, and Cancel keeps it stopped")
            bm.start(confirmed: true)
            let until = Date().addingTimeInterval(5)
            repeat { Thread.sleep(forTimeInterval: 0.1); bm.tick() } while bm.result.rounds < 2 && Date() < until
            bm.stop()
            check(!bm.running && bm.result.rounds >= 2 && bm.result.compress > 0 && bm.result.ratio > 1, "benchmark readings")
            bm.copyResults()
            check(gw.copied.contains("Zstandard") && gw.copied.contains("Compressing"), "Copy Results")
        }

        // 41. M8 part 3: Settings › Advanced (memory limit, Free software only), the memory question, Apple Archive
        // and disk images opened like archives, "never treat as archives" and Open as Archive (G-A9.39, G-A9.49,
        // G-A2.6, G-A2.7, G-A2.11).
        do {
            model.value.memoryLimitMB = 512
            check(UnRAR.dictionaryLimit == 512 << 20 && UnRAR.effectiveLimit >= 512 << 20, "the memory limit reaches unRAR")
            model.value.freeSoftwareOnly = true
            check(!UnRAR.allowed && !UnRAR.isAvailable, "Free software only leaves unRAR unused")
            check(AdvancedSettings.status(true).contains(UnRAR.version ?? "Not installed"), "Settings › Advanced says unRAR's version and state")
            model.value.freeSoftwareOnly = false
            model.value.memoryLimitMB = 0
            check(UnRAR.allowed && UnRAR.dictionaryLimit == 0, "settings back to automatic")
            check(AdvancedSettings.label(0).contains(ByteFormat.string(Int64(UnRAR.automaticLimit))), "the automatic limit says how much it is")

            gw.answers = [0]
            check(JobRunner.askLimit(.memory(name: "big.bin", needed: 8 << 30), gateway: gw), "the memory question: Allow goes on")
            check(gw.calls.last == "ask " + L("Allow %@ of memory?", ByteFormat.string(8 << 30)), "the memory question says how much")
            gw.answers = [1]
            check(!JobRunner.askLimit(.memory(name: "big.bin", needed: 8 << 30), gateway: gw), "the memory question: Stop stops")
            gw.answers = [1]
            check(JobRunner.askLimit(.entryCount(10), gateway: gw), "the archive-bomb question keeps Stop first")

            // Apple Archive, extracted like any archive.
            let boxDir = folder("aar-src")
            try? Data("apple".utf8).write(to: boxDir.appendingPathComponent("a.txt"))
            let aar = tmp.appendingPathComponent("Apple.aar")
            let aaTool = Process()
            aaTool.executableURL = URL(fileURLWithPath: "/usr/bin/aa")
            aaTool.arguments = ["archive", "-d", boxDir.path, "-o", aar.path]
            aaTool.standardError = FileHandle.nullDevice
            try? aaTool.run(); aaTool.waitUntilExit()
            let aarOut = folder("aar-out")
            if case .extracted(let r, _) = runner.extract(aar, into: aarOut, cancel: never, progress: { _ in }) {
                let got = r.placed.first.flatMap { p -> String? in
                    let f = ArchiveNaming.isDirectory(p) ? p.appendingPathComponent("a.txt") : p
                    return try? String(contentsOf: f, encoding: .utf8)
                }
                check(got == "apple", "an Apple Archive extracts")
            } else { check(false, "an Apple Archive extracts") }
            check((try? Inspector.list(aar))?.0.formatName == "Apple Archive", "Apple Archive is named in the listing")

            // Disk images: opened by name, never mounted here.
            let dmg = tmp.appendingPathComponent("Setup.dmg")
            try? Data("x".utf8).write(to: dmg)
            check(Inspector.isArchive(dmg), "a disk image counts as an archive by its name")
            if case .failed(.unsupported, _) = runner.extract(dmg, into: folder("dmg-out"), cancel: never, progress: { _ in }) {
                check(true, "")
            } else { check(false, "the self-test refuses to mount a disk image") }

            // Documents that are ZIPs inside are compressed, not extracted; the list can be changed.
            let docx = sample("Letter.docx", [.file("word/document.xml", Data("<w/>".utf8))], kind: .zip)
            check(Routing.split([docx], notArchive: model.value.notArchiveExtensions).others == [docx], "a .docx dropped on the app is compressed, not extracted")
            check(Routing.split([docx], extraExtensions: ["docx"], notArchive: model.value.notArchiveExtensions).archives == [docx], "\u{201C}Also treat as archives\u{201D} wins over the never list")
            let fileMenu = menu.items.first { $0.title == L("File") }?.submenu
            check(fileMenu?.items.contains { $0.action == #selector(AppDelegate.openAsArchive(_:)) } == true, "File › Open as Archive…")
            check((try? ArchiveListing.load(aar)).map { $0.archiveComment == nil } == true, "no comment when the archive has none")
        }

        // 42. M9: the Finder menu file, hand-offs through the app's link, Services, the collection, default apps per
        // type with give-back, the one-time nudge, Settings › Integration (G-A8.1 – G-A8.23, G-A9.50).
        do {
            let host = AppDelegate(gateway: gw, defaults: defaults, support: folder("support9"))
            host.jobs.window = { _ in }
            host.jobs.dock = { _ in }
            host.jobs.windowDelay = 0.05
            host.settings.value = ArchiverCore.Settings()
            host.startFinderMenu()
            let menuFile = host.finderFolder.appendingPathComponent("menu.json")
            let spec = (try? Data(contentsOf: menuFile)).flatMap(FinderMenuSpec.read)
            check(spec?.items.contains { $0.action == .extractSmart } == true, "the Finder menu file is written at launch")
            host.settings.value.finderHidden.append(.test)
            check((try? Data(contentsOf: menuFile)).flatMap(FinderMenuSpec.read)?.items.contains { $0.action == .test } == false, "a settings change rewrites the menu")
            check(FileManager.default.fileExists(atPath: host.finderFolder.appendingPathComponent("extensions.json").path), "Quick Look and Spotlight options are written")

            // A choice from Finder: the hand-off file, then the link.
            let work = folder("finder-work")
            let box = sample("finder-work/Box.zip", [.file("one.txt", Data("1".utf8)), .file("two.txt", Data("2".utf8))], kind: .zip)
            func handOff(_ action: FinderAction, _ paths: [URL], argument: String? = nil) -> Bool {
                let name = UUID().uuidString
                let dir = host.finderFolder.appendingPathComponent("Handoff", isDirectory: true)
                try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                try? FinderHandoff(action: action, argument: argument, target: work.path, paths: paths.map(\.path)).encoded()
                    .write(to: dir.appendingPathComponent(name + ".json"))
                return host.handleURL(URL(string: "\(AppIdentity.urlScheme)://finder?list=\(name)")!)
            }
            check(handOff(.extractSmart, [box]), "the app takes a hand-off from the Finder menu")
            check(spin({ FileManager.default.fileExists(atPath: work.appendingPathComponent("Box/one.txt").path) }), "Finder › Extract Here makes a folder for several items")
            check(!host.handleURL(URL(string: "\(AppIdentity.urlScheme)://finder?list=../../etc")!), "a link with a strange name does nothing")
            let loose = work.appendingPathComponent("loose.txt")
            try? Data("loose".utf8).write(to: loose)
            check(handOff(.compress7z, [loose]), "Finder › Compress to 7z")
            check(spin({ FileManager.default.fileExists(atPath: work.appendingPathComponent("loose.7z").path) }), "a one-click 7z lands next to the item")
            gw.folderAnswer = folder("finder-to")
            check(handOff(.extractTo, [box]), "Finder › Extract To…")
            check(spin({ FileManager.default.fileExists(atPath: folder("finder-to").appendingPathComponent("Box/two.txt").path) }), "Extract To… asks where and extracts there")
            gw.folderAnswer = nil

            // Services: files on the pasteboard, the same work.
            let pb = NSPasteboard(name: NSPasteboard.Name("archiver-selftest-" + UUID().uuidString))
            pb.clearContents()
            pb.writeObjects([loose as NSURL])
            var err: NSString = ""
            host.services.serviceCompress(pb, userData: nil, error: &err)
            check(spin({ FileManager.default.fileExists(atPath: work.appendingPathComponent("loose.zip").path) }), "Services › Compress with the app")
            pb.releaseGlobally()

            // Collecting from several places (G-A8.14).
            let other = folder("finder-other")
            let far = other.appendingPathComponent("far.txt")
            try? Data("far".utf8).write(to: far)
            host.collection.start([loose])
            host.collection.add([far, loose])
            check(host.collection.items.count == 2, "a collection keeps each item once")
            check((try? Data(contentsOf: menuFile)).flatMap(FinderMenuSpec.read)?.collecting == 2, "the Finder menu offers Add and Compress while collecting")
            host.collection.clear()

            // Default apps per type: tick, give back to the app that had it, refusals named.
            let other7z = folder("apps/Other.app")   // a real folder: an app that has since been deleted is never given types back
            gw.defaults = ["org.7-zip.7-zip-archive": other7z]
            gw.openers = ["com.rarlab.rar-archive": [other7z, gw.appURL]]
            let types = DefaultTypesModel(settings: host.settings, gateway: gw)
            types.set(["org.7-zip.7-zip-archive"], ours: true)
            check(gw.defaults["org.7-zip.7-zip-archive"] == gw.appURL && host.settings.value.previousDefaultApps["org.7-zip.7-zip-archive"] == other7z.path, "ticking a type remembers who had it")
            types.set(["org.7-zip.7-zip-archive"], ours: false)
            check(gw.defaults["org.7-zip.7-zip-archive"] == other7z, "unticking gives the type back")
            gw.defaults["com.rarlab.rar-archive"] = gw.appURL
            types.refresh()
            types.set(["com.rarlab.rar-archive"], ours: false)
            check(gw.defaults["com.rarlab.rar-archive"] == other7z, "with nobody to give it back to, another app that opens it gets it")
            gw.refuse = ["public.zip-archive"]
            types.set(["public.zip-archive"], ours: true)
            check(types.message?.contains("ZIP archive") == true, "a refusal says which types")
            gw.refuse = []
            types.essentialsOnly()
            check(types.rows.filter { types.isOurs($0) }.allSatisfy(\.type.essential) && types.rows.contains { types.isOurs($0) }, "Essentials Only")

            // The nudge: once, after a few archives, never again.
            host.settings.value.firstRunDone = true
            host.settings.value.defaultNudgeAsked = false
            host.settings.value.archivesOpened = 0
            gw.defaults = [:]
            let seven = tmp.appendingPathComponent("n.7z")
            for _ in 0..<2 { host.nudgeDefault(for: seven) }
            check(!gw.calls.contains { $0.contains(L("Open .%@ files with {app} from now on?", "7z")) }, "no nudge for the first archives")
            gw.answers = [1]
            host.nudgeDefault(for: seven)
            check(gw.calls.last == "ask " + L("Open .%@ files with {app} from now on?", "7z"), "the nudge asks about that archive's type")
            let asked = gw.calls.count
            host.nudgeDefault(for: seven)
            check(gw.calls.count == asked && host.settings.value.defaultNudgeAsked, "after No it never asks again")

            // Settings › Integration and the menu item checklist.
            check(FinderMenuBuilder.offered.allSatisfy { !FinderMenuBuilder.label($0).isEmpty }, "every Finder item has a label")
            gw.extensionEnabled = false
            check(gw.finderExtensionEnabled() == false, "the extension's state is asked through the gateway")
            host.settings.value.finderHidden = FinderMenuBuilder.hiddenByDefault
            host.settings.value.firstRunDone = false
        }

        // 43. M10: commands from other apps ask first, Convert, Analyse, the automation actions behind AppleScript and
        // Shortcuts, run-when-done, installing the command-line tool (G-A10.37, G-A11.42–A11.44, G-A12.1–A12.9).
        do {
            let host = AppDelegate(gateway: gw, defaults: defaults, support: folder("support10"))
            host.jobs.window = { _ in }
            host.jobs.dock = { _ in }
            host.jobs.windowDelay = 0.05
            host.settings.value = ArchiverCore.Settings()
            let work = folder("m10")
            let box = sample("m10/Box.zip", [.file("one.txt", Data("1".utf8)), .file("two.txt", Data("2".utf8))], kind: .zip)
            let scheme = AppIdentity.urlScheme
            func link(_ s: String) -> URL { URL(string: scheme + "://" + s)! }
            let path = box.path.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed)!

            // A command from another app asks; "Don't Allow" does nothing; "Allow" runs it.
            gw.answers = [1]
            check(!host.handleURL(link("extract?path=\(path)")), "Don't Allow refuses a command from another app")
            check(gw.calls.last == "ask " + L("Allow another app to use {app}?"), "a command from another app asks first")
            check(!FileManager.default.fileExists(atPath: work.path + "/Box"), "nothing was extracted")
            gw.answers = [0]
            check(host.handleURL(link("extract?path=\(path)")), "Allow runs it")
            check(spin({ FileManager.default.fileExists(atPath: work.path + "/Box/one.txt") }), "the command extracted the archive")
            let asked = gw.calls.filter { $0.hasPrefix("ask ") }.count
            // Opening (no question) isn't run here: it would show a window. The link is read the same way.
            let openCmd = AppDelegate.command("open", [URLQueryItem(name: "path", value: box.path)])
            check(openCmd?.action == .open && openCmd?.paths == [box.path], "open?path= reads as Open (it never asks)")
            let into = AppDelegate.command("extract", [URLQueryItem(name: "path", value: box.path), URLQueryItem(name: "to", value: "/tmp/x")])
            check(into?.action == .extractInto && into?.target == "/tmp/x", "extract?to= extracts into that folder")
            check(AppDelegate.command("compress", [URLQueryItem(name: "path", value: box.path), URLQueryItem(name: "format", value: "7z")])?.action == .compress7z, "compress?format=7z")
            check(!host.handleURL(link("extract?path=relative/x.zip")) && !host.handleURL(link("erase?path=\(path)")), "unknown commands and relative paths are refused")
            host.settings.value.urlCommandsAllowed = false
            check(!host.handleURL(link("test?path=\(path)")) && gw.calls.filter { $0.hasPrefix("ask ") }.count == asked, "turned off: refused without asking")
            host.settings.value.urlCommandsAllowed = true

            // Convert: the window's model, then the job.
            let model = ConvertModel(archives: [], settings: host.settings, gateway: gw)
            check(model.problem == L("Add the archives to convert."), "Convert needs archives")
            model.archives = [box]
            model.format = .tarGz
            model.password = .new
            check(model.problem?.contains("tar.gz") == true, "a new password needs a format that can have one")
            model.password = .keep
            check(model.problem == nil && model.counts == "1 ZIP", "ready; counts per type")
            host.convert(model.archives, options: model.options())
            check(spin({ FileManager.default.fileExists(atPath: work.path + "/Box.tar.gz") }), "Convert writes Box.tar.gz next to Box.zip")
            check(FileManager.default.fileExists(atPath: box.path), "the original stays")

            // Analyse before compressing.
            let analyse = AnalyseModel(items: [work.appendingPathComponent("Box")], options: CreateOptions(), staging: host.staging)
            analyse.start(wait: true)
            check(analyse.rows.first?.files == 2 && analyse.rows.first?.bytes == 2, "Analyse counts files and bytes")

            // The automation actions (AppleScript and Shortcuts both use them).
            var made: URL?
            host.settings.value.runAfterCompress = AfterJobCommand(kind: .script, target: "/usr/bin/true")
            host.automationCompress([work.appendingPathComponent("Box")], folder: folder("m10-out"), name: "Scripted", format: "7z", level: 9, password: nil) {
                if case .success(let u) = $0 { made = u }
            }
            check(spin({ made != nil }) && made?.lastPathComponent == "Scripted.7z", "compress: named, in a folder, as 7z")
            check(spin({ gw.calls.contains("runAfter script Scripted.7z") }), "the after-compress script gets the new archive")
            host.settings.value.runAfterCompress = nil
            var noItems: String?
            host.automationCompress([], folder: nil, name: nil, format: nil, level: nil, password: nil) { if case .failure(let e) = $0 { noItems = e.message } }
            check(noItems == L("There are no items to compress."), "no items: the Shortcuts message (G-A1.8)")
            var extracted: [URL]?
            host.automationExtract([made ?? box], to: folder("m10-x"), password: nil) { if case .success(let u) = $0 { extracted = u } }
            check(spin({ extracted != nil }) && extracted?.first?.lastPathComponent == "Box", "extract returns what was placed")
            var tested: [Bool]?
            host.automationTest([box, made ?? box], password: nil) { if case .success(let t) = $0 { tested = t } }
            check(spin({ tested != nil }) && tested == [true, true], "test returns one answer per archive")
            check((try? host.automationList(box, password: nil)) == ["one.txt", "two.txt"], "list contents")
            check((try? host.automationInfo(box, password: nil))?.files == 2, "archive info")
            var edited = false
            let extra = work.appendingPathComponent("three.txt")
            try? Data("3".utf8).write(to: extra)
            host.automationEdit(box, changes: [.add(extra, as: "three.txt"), .delete("one.txt")], password: nil, label: "Script") { if case .success = $0 { edited = true } }
            check(spin({ edited }) && (try? host.automationList(box, password: nil)) == ["three.txt", "two.txt"], "add and remove entries")
            var converted: [URL]?
            host.automationConvert([box], format: "tzst", keepPassword: true, password: nil) { if case .success(let u) = $0 { converted = u } }
            check(spin({ converted != nil }) && converted?.first?.lastPathComponent == "Box.tar.zst", "convert returns the new archives")
            var badFormat: String?
            host.automationConvert([box], format: "rar", keepPassword: true, password: nil) { if case .failure(let e) = $0 { badFormat = e.message } }
            check(badFormat?.contains("rar") == true, "RAR is never a target")

            // Shortcuts reach the same actions through the bridge.
            host.connectShortcuts()
            check((try? ShortcutsBridge.list?(box, nil)) == ["three.txt", "two.txt"], "the Shortcuts bridge lists an archive")
            check((try? ShortcutsBridge.info?(box, nil))?.contains(L("Files: %d", 2)) == true, "the Shortcuts bridge describes it")

            // Installing the command-line tool asks, then links it (recorded only).
            gw.answers = [0]
            host.installCommandLineTool(nil)
            check(gw.calls.contains("installCLI " + AppIdentity.cliName), "Install Command-Line Tool links the tool")
            check(FinderMenuBuilder.offered.contains(.convert) && !FinderMenuBuilder.offered.contains(.extractInto), "Convert is in the Finder checklist now")
        }

        // 44. M11 part 1: settings export and import, expert and locked settings, Reset All, update checks, the Dock
        // icon rule, the Drop Bar, collect mode and the welcome holding the archive that started the app (G-A1.9,
        // G-A8.26, G-A9.4–A9.7, G-A9.14, G-A9.18, G-A11.23).
        do {
            let host = AppDelegate(gateway: gw, defaults: defaults, support: folder("support11"))
            host.jobs.window = { _ in }
            host.jobs.dock = { _ in }
            host.jobs.windowDelay = 0.05
            host.startFinderMenu()
            var base = ArchiverCore.Settings()
            base.firstRunDone = true
            base.defaultNudgeAsked = true
            host.settings.value = base
            let work = folder("m11")

            // Export, then import on "another Mac": Replace asks, the welcome isn't shown again.
            host.settings.value.errorLimit = 9
            host.settings.value.folderRule = .always
            let file = work.appendingPathComponent("Exported.json")
            gw.saveAnswer = file
            host.exportSettings(nil)
            let text = (try? String(contentsOf: file, encoding: .utf8)) ?? ""
            check(text.contains("\"_format\" : \"archiver-settings\""), "Export writes a settings file")
            check(!text.lowercased().contains("password\" : \""), "no password in the file")
            host.settings.value = base
            gw.filesAnswer = [file]
            gw.answers = [0]
            host.importSettings(nil)
            check(host.settings.value.errorLimit != 9, "Cancel leaves the settings alone")
            gw.answers = [1]
            host.importSettings(nil)
            check(host.settings.value.errorLimit == 9 && host.settings.value.folderRule == .always && host.settings.value.firstRunDone, "Replace takes the file's settings")
            let junk = work.appendingPathComponent("junk.json")
            try? Data("{\"a\":1}".utf8).write(to: junk)
            gw.filesAnswer = [junk]
            gw.answers = [0]
            host.importSettings(nil)
            check(gw.calls.last == "ask " + L("That isn't a settings file"), "a file that isn't one is refused")
            gw.filesAnswer = []

            // Expert values apply at launch; locked values come back after any change.
            let store = SettingsStore(defaults: defaults)
            store.readOverrides = { _ in (["errorLimit": 1], ["quitAfterJobs": false]) }
            let locked = SettingsModel(store: store, gateway: gw)
            check(locked.value.errorLimit == 1, "an expert value is applied")
            check(locked.value.quitAfterJobs == false && store.locked["quitAfterJobs"] != nil, "a locked value is applied")
            locked.value.quitAfterJobs = true
            check(locked.value.quitAfterJobs == false, "a locked setting can't be changed")
            locked.value.errorLimit = 5
            check(locked.value.errorLimit == 5, "an expert value can still be changed in the window")
            store.readOverrides = { _ in ([:], ["errorLimit": "loud"]) }
            check(store.load().errorLimit == 5, "a forced value of the wrong type is ignored")

            // Reset All: asks; keeps the welcome answered.
            gw.answers = [0]
            host.settings.resetAll()
            check(host.settings.value.errorLimit == 9, "Cancel keeps the settings")
            gw.answers = [1]
            host.settings.resetAll()
            check(host.settings.value.errorLimit == ArchiverCore.Settings.defaults.errorLimit && host.settings.value.firstRunDone, "Reset All, without the welcome again")
            host.settings.value = base

            // Update checks: newer release offered; Skip This Version is remembered; manual checks say "up to date".
            let feed = URL(string: "https://updates.invalid/releases")!
            UpdateCheck.feedOverride = feed
            defer { UpdateCheck.feedOverride = nil }
            let next = UpdateCheck.compare(AppIdentity.version, "0") == .orderedDescending ? "99.0.0" : "1.0.0"
            let json = "[{\"tag_name\":\"v\(next)\",\"name\":\"\",\"body\":\"Faster.\",\"html_url\":\"https://updates.invalid/r/\(next)\",\"draft\":false,\"prerelease\":false},"
                + "{\"tag_name\":\"v999.0.0-beta.1\",\"html_url\":\"https://updates.invalid/r/b\",\"prerelease\":true},"
                + "{\"tag_name\":\"v1000.0.0\",\"html_url\":\"https://updates.invalid/r/d\",\"draft\":true}]"
            gw.fetchAnswers[feed.absoluteString] = Data(json.utf8)
            var done = false
            gw.answers = [1]
            host.runUpdateCheck(manual: false) { done = true }
            check(spin({ done }) && gw.calls.last == "ask " + L("%@ %@ is available", AppIdentity.name, next), "a newer release is offered (not the beta or the draft)")
            check(host.settings.value.skippedVersion == next && host.settings.value.lastUpdateCheck > 0, "Skip This Version is remembered")
            let before = gw.calls.count
            done = false
            host.runUpdateCheck(manual: false) { done = true }
            check(spin({ done }) && !gw.calls.dropFirst(before).contains { $0.hasPrefix("ask ") }, "the skipped version isn't offered again")
            host.settings.value.lastUpdateCheck = Date().timeIntervalSince1970
            let quiet = gw.calls.count
            host.checkForUpdatesIfDue()
            check(gw.calls.count == quiet, "at most one automatic check a day")
            done = false
            gw.answers = [0]
            host.runUpdateCheck(manual: true) { done = true }
            check(spin({ done }) && gw.calls.last == "open https://updates.invalid/r/\(next)", "a manual check offers it again; Download opens the page")
            gw.fetchAnswers = [:]
            done = false
            gw.answers = [0]
            host.runUpdateCheck(manual: true) { done = true }
            check(spin({ done }) && gw.calls.last == "ask " + L("Couldn't check for updates"), "no answer from the website: said only when asked")
            check(gw.questions.last?.text.contains(L("internet connection")) == true, "an unreachable website points at the connection")
            gw.fetchRefusals[feed.absoluteString] = 404
            done = false
            gw.answers = [0]
            host.runUpdateCheck(manual: true) { done = true }
            check(spin({ done }) && gw.questions.last?.text.contains("404") == true && gw.questions.last?.text.contains(L("internet connection")) == false,
                  "a server that answers without a list isn't blamed on the connection")
            gw.fetchRefusals = [:]

            // The Dock icon rule; hiding it brings the menu bar icon (never on screen in the self-test).
            host.settings.value.dockIcon = .never
            check(gw.dockShown == false, "Dock icon: never")
            host.settings.value.dockIcon = .always
            check(gw.dockShown == true, "Dock icon: always")

            // The Drop Bar's areas.
            let loose = work.appendingPathComponent("Loose.txt")
            try? Data("loose".utf8).write(to: loose)
            let zip = sample("m11/Drop.zip", [.file("in.txt", Data("i".utf8))], kind: .zip)
            host.dropBarDrop(.extract, [zip, loose])
            check(spin({ FileManager.default.fileExists(atPath: work.path + "/Drop/in.txt") || FileManager.default.fileExists(atPath: work.path + "/in.txt") }), "Drop Bar: Extract extracts the archives dropped")
            host.dropBarDrop(.collect, [loose])
            check(host.collection.items == [loose], "Drop Bar: Collect starts a collection")
            host.collection.clear()

            // Collect mode: files copied while it's on join the collection; text doesn't.
            gw.changeCount = 10
            host.toggleCollectMode(nil)
            check(host.collection.collectMode, "collect mode on")
            host.pollPasteboard()
            check(host.collection.items.isEmpty, "nothing new copied: nothing collected")
            gw.changeCount = 11
            gw.clipboardFiles = []
            host.pollPasteboard()
            check(host.collection.items.isEmpty, "copied text isn't collected")
            gw.changeCount = 12
            gw.clipboardFiles = [loose, zip]
            host.pollPasteboard()
            check(host.collection.items.count == 2, "copied files are collected")
            host.toggleCollectMode(nil)
            check(!host.collection.collectMode && host.collectTimer == nil, "collect mode off")
            host.collection.clear()
            gw.clipboardFiles = []

            // The first archive opened waits for the welcome, then follows its answer.
            let first = sample("m11/First.zip", [.file("f.txt", Data("f".utf8))], kind: .zip)
            host.welcomeEnabled = true
            host.settings.value.firstRunDone = false
            host.settings.value.openAction = .extract
            host.handle([first])
            check(host.welcomeHeld == [first] && !FileManager.default.fileExists(atPath: work.path + "/First"), "the archive waits for the welcome")
            host.finishWelcome()
            check(host.settings.value.firstRunDone && host.welcomeHeld == nil, "the welcome is answered once")
            check(spin({ FileManager.default.fileExists(atPath: work.path + "/First/f.txt") || FileManager.default.fileExists(atPath: work.path + "/f.txt") }), "then the archive is extracted")
            host.welcomeEnabled = false
        }

        // 45. M11 part 2: help pages and buttons, What's New, diagnostic reports and the logs folder (G-A11.18,
        // G-A11.19, G-A11.27, G-A11.30, G-A11.45, G-A9.6).
        do {
            let host = AppDelegate(gateway: gw, defaults: defaults, support: folder("support11b"))
            var base = ArchiverCore.Settings()
            base.firstRunDone = true
            host.settings.value = base

            // Every page has a title and text, with every name filled in.
            let names = ["{app}", "{cli}", "{scheme}", "{bundle}", "{env}"]
            check(HelpPage.allCases.allSatisfy { !$0.title.isEmpty && $0.text.count > 80 }, "every help page has text")
            check(HelpPage.allCases.allSatisfy { p in !names.contains { p.text.contains($0) || HelpPage.fill(p.title).contains($0) } }, "no unfilled names in help")
            check(HelpPage.expert.text.contains("`errorLimit` -int") && HelpPage.expert.text.contains("`quitAfterJobs` -bool true"), "the expert page lists every setting with its type")
            check(HelpPage.uninstall.text.contains("Give All Back") && HelpPage.uninstall.text.contains(AppIdentity.bundleID), "uninstall help: Give All Back and where settings live")
            check(HelpPage.launchers.text.contains("Hazel") && HelpPage.launchers.text.contains(AppIdentity.cliName + " x"), "launcher help uses the tool's name")
            let blocks = HelpBlock.parse("## Head\nText **bold**.\n- one\n2. two\n    cmd a\n    cmd b\nEnd")
            check(blocks == [.heading("Head"), .paragraph("Text **bold**."), .bullet("one"), .number("2", "two"), .code("cmd a\ncmd b"), .paragraph("End")], "help text is read into blocks")

            // Opening a page and searching (no window in the self-test).
            host.showHelp(.convert)
            check(host.helpModel.page == .convert && host.helpWindow == nil, "a help button opens its page")
            host.helpModel.search = "Hazel"
            check(host.helpModel.pages.contains(.launchers) && !host.helpModel.pages.contains(.passwords), "help search")
            host.showUninstallHelp(nil)
            check(host.helpModel.page == .uninstall && host.helpModel.search.isEmpty, "Help › Uninstalling opens its page")

            // What's New: after an update only.
            host.settings.value.lastVersionSeen = ""
            host.helpModel.page = .start
            host.showWhatsNewIfUpdated()
            check(host.settings.value.lastVersionSeen == AppIdentity.version && host.helpModel.page == .start, "first launch: only the version is noted")
            check(ReleaseNotes.shouldShow(lastSeen: "0.1.0", current: "0.2.0") && !ReleaseNotes.shouldShow(lastSeen: "0.2.0", current: "0.2.0")
                  && !ReleaseNotes.shouldShow(lastSeen: "", current: "0.2.0"), "What's New after an update, once")
            check(HelpPage.releaseNotes.text.contains(L("Version %@", ReleaseNotes.versions[0].version)), "release notes list each version")

            // Diagnostic report: names left out unless allowed.
            try? FileManager.default.createDirectory(at: host.logs.folder, withIntermediateDirectories: true)
            try? Data("12.00.00  Extracting “Secret Plans.zip” into /Volumes/Work/Clients/Acme/Out\n".utf8)
                .write(to: host.logs.folder.appendingPathComponent("2026-12-30.log"))
            host.settings.value.places = ["/Volumes/Work/Clients/Acme"]
            let hidden = host.diagnosticReport(includeNames: false)
            check(!hidden.contains("Secret") && !hidden.contains("Acme") && hidden.contains("“[name].zip”"), "names are left out of the report")
            check(hidden.contains("Version: ") && hidden.contains("libarchive") && hidden.contains("\"_format\""), "the report has versions, engines and settings")
            check(host.diagnosticReport(includeNames: true).contains("Secret Plans.zip"), "names are included when allowed")
            let reportFile = tmp.appendingPathComponent("report.txt")
            gw.saveAnswer = reportFile
            gw.answers = [2]
            host.saveDiagnosticReport(nil)
            check(!FileManager.default.fileExists(atPath: reportFile.path), "Cancel saves nothing")
            gw.answers = [0]
            host.saveDiagnosticReport(nil)
            check(((try? String(contentsOf: reportFile, encoding: .utf8)) ?? "").contains("File names: left out") && gw.calls.last == "reveal report.txt", "the report is saved and shown")
            host.openLogsFolder(nil)
            check(gw.calls.last == "reveal Logs", "Open Logs Folder")
            host.settings.value.places = []
        }

        // 46. M11 part 3: scheduled archiving (G-A12.4): saving installs the macOS task (recorded only), turning
        // off and removing take it away, launch keeps them current, Run Now.
        do {
            let host = AppDelegate(gateway: gw, defaults: defaults, support: folder("support11c"))
            let model = host.schedules
            model.tool = URL(fileURLWithPath: "/Applications/Test.app/Contents/MacOS/" + AppIdentity.cliName)
            gw.agents = [:]
            let src = folder("m11s/src")
            try? Data("s".utf8).write(to: src.appendingPathComponent("s.txt"))
            var t = model.newTask()
            t.name = "Nightly"
            t.items = [src.path]
            t.destination = folder("m11s/out").path
            t.keepLast = 1
            let label = t.label()
            check(model.save(t) && gw.agents[label] != nil, "saving a task installs its macOS task")
            check(model.message == L("Schedule created: “%@” runs %@.", "Nightly", t.when.summary.lowercasedFirst), "Schedule created…")
            let plist = (gw.agents[label]).flatMap { try? PropertyListSerialization.propertyList(from: $0, format: nil) as? [String: Any] }
            check((plist?["ProgramArguments"] as? [String])?.last == t.id, "the macOS task runs this task")
            check(FileManager.default.fileExists(atPath: host.support.appendingPathComponent("schedules.json").path), "tasks are saved in the support folder")
            let installs = gw.calls.filter { $0.hasPrefix("installAgent") }.count
            model.syncAll()
            check(gw.calls.filter { $0.hasPrefix("installAgent") }.count == installs, "an up-to-date task isn't installed again")
            gw.agents["\(model.prefix)orphan"] = Data()
            model.syncAll()
            check(gw.agents["\(model.prefix)orphan"] == nil && gw.agents[label] != nil, "a macOS task without its task is removed at launch")
            model.setEnabled(t.id, false)
            check(gw.agents[label] == nil && model.tasks.first?.enabled == false, "turning a task off removes its macOS task")
            model.setEnabled(t.id, true)
            check(gw.agents[label] != nil, "turning it on again installs it")
            var bad = t
            bad.items = []
            check(!model.save(bad) && model.message == L("Add the items to compress."), "a task without items isn't saved")
            gw.agentRefusal = "nope"
            var changed = t
            changed.when = .weekly(weekday: 3, hour: 7, minute: 0)
            check(model.save(changed) && model.message?.contains("nope") == true, "macOS refusing the schedule is said")
            gw.agentRefusal = nil
            model.tool = nil
            check(model.syncAgent(changed) == L("{app} must run from its app bundle to schedule tasks."), "no app bundle: no schedule")
            model.tool = URL(fileURLWithPath: "/Applications/Test.app/Contents/MacOS/" + AppIdentity.cliName)

            // Run Now makes a dated archive and notes the result; keep the last 1.
            var ran = false
            model.runNow(t.id) { ran = true }
            check(spin({ ran }) && model.tasks.first?.lastOK == true && model.message?.hasPrefix(L("Made “%@”.", "").prefix(5)) == true, "Run Now makes an archive")
            let made = ScheduledRun.earlier(changed, in: URL(fileURLWithPath: t.destination))
            check(made.count == 1 && made[0].lastPathComponent.hasPrefix("Nightly "), "the archive is named with the date")
            Thread.sleep(forTimeInterval: 1.1)
            ran = false
            model.runNow(t.id) { ran = true }
            check(spin({ ran }) && ScheduledRun.earlier(changed, in: URL(fileURLWithPath: t.destination)).count == 1, "keep the last 1: the older one goes to the Trash")

            // Remove asks; Remove All clears tasks and macOS tasks.
            gw.answers = [0]
            model.remove(t.id)
            check(model.tasks.count == 1, "Cancel keeps the task")
            var second = t
            second.id = UUID().uuidString
            second.name = "Weekly"
            model.save(second)
            gw.answers = [1]
            model.remove(t.id)
            check(model.tasks.map(\.name) == ["Weekly"] && gw.agents[label] == nil, "Remove takes the task and its macOS task")
            gw.answers = [1]
            model.removeAll()
            check(model.tasks.isEmpty && gw.agentLabels(prefix: model.prefix).isEmpty, "Remove All")
            host.showSchedules(nil)
            check(host.schedulesWindow == nil, "no window in the self-test")
        }

        // 47. M11 part 3: the assistant (G-A11.5): one question per step, then the usual jobs.
        do {
            let host = AppDelegate(gateway: gw, defaults: defaults, support: folder("support11d"))
            host.jobs.window = { _ in }
            host.jobs.dock = { _ in }
            host.jobs.windowDelay = 0.05
            var base = ArchiverCore.Settings()
            base.firstRunDone = true
            host.settings.value = base
            let work = folder("m11a")
            let loose = work.appendingPathComponent("Notes.txt")
            try? Data("notes".utf8).write(to: loose)
            let zip = sample("m11a/Old.zip", [.file("old.txt", Data("o".utf8))], kind: .zip)

            let m = AssistantModel()
            check(m.step == .task && m.problem == nil, "the assistant starts with the question")
            m.start(.extract)
            check(m.step == .items && m.problem == L("Add at least one archive."), "unpack: archives first")
            m.next()
            check(m.step == .items, "no going on without archives")
            m.accept([loose, zip])
            check(m.items == [zip], "only archives are taken for unpacking")
            m.next(); m.next()
            check(m.step == .summary && m.summary.count == 2, "a summary before anything happens")
            m.perform(host)
            check(spin({ FileManager.default.fileExists(atPath: work.path + "/old.txt") || FileManager.default.fileExists(atPath: work.path + "/Old/old.txt") }), "Unpack extracts next to the archive")

            m.back(); m.back(); m.back()
            m.start(.create)
            check(m.items.isEmpty, "changing the task starts afresh")
            m.accept([loose])
            check(m.archiveName == "Notes", "the archive is named after a single item")
            m.next()
            m.format = .tarGz
            m.password = "pw"
            check(m.problem?.contains("tar.gz") == true, "a password needs ZIP or 7z")
            m.format = .zip
            m.next()
            check(m.step == .summary && m.summary.contains(L("With a password (keep it safe: it can't be recovered)")), "the summary mentions the password")
            m.perform(host)
            check(spin({ FileManager.default.fileExists(atPath: work.path + "/Notes.zip") }) && m.password.isEmpty, "Make Archive makes Notes.zip and forgets the password")
            check((try? Inspector.list(work.appendingPathComponent("Notes.zip"), passwords: ["pw"]))?.1.contains { $0.isEncrypted } == true, "made with the password")

            m.back(); m.back(); m.back()
            m.start(.add)
            m.accept([loose])
            m.next()
            check(m.problem == L("Choose the archive to add to."), "add: the archive is asked for")
            m.archive = zip
            m.next()
            m.perform(host)
            check(spin({ ((try? host.automationList(zip, password: nil)) ?? []).contains("Notes.txt") }), "Add Files adds to the archive")
            host.showAssistant(nil)
            check(host.assistantWindow == nil, "no window in the self-test")
        }

        // 48. Desk-test fixes (31 Dec): an item locked inside a ZIP whose list is open asks for the password and the
        // window keeps it; extracting an archive open in a window reuses that password; "1 item"; "0 bytes"; the schedules list drops a selection whose task is gone.
        do {
            let host = AppDelegate(gateway: gw, defaults: defaults, support: folder("support12"))
            host.jobs.window = { _ in }
            host.jobs.dock = { _ in }
            host.jobs.windowDelay = 0.05
            host.editWatcher.useTimer = false
            var base = ArchiverCore.Settings()
            base.firstRunDone = true
            host.settings.value = base
            _ = folder("desk")
            let lz = sample("desk/Locked.zip", [.file("Notes.txt", Data("notes".utf8)), .file("Two.txt", Data("two".utf8))], kind: .zip, password: "secret")
            let w = ArchiveWindowController(url: lz, host: host)
            host.archiveWindows.append(w)
            check(spin({ w.browser?.tree.isPartial == false }), "a ZIP with locked items lists without a password")
            if let b = w.browser, let n = b.tree.node(at: "Notes.txt") {
                check(b.status(sizes: .rounded).contains(L("%d items", 2)), "the status counts items")
                let before = gw.calls.count
                gw.passwords = ["wrong", "secret"]
                w.open(n)
                check(spin({ gw.calls.contains("openItem Notes.txt") }), "opening a locked item asks for the password, then opens it")
                let asked = gw.calls[before...].filter { $0.hasPrefix("password") }
                check(asked == ["password first", "password retry"], "a wrong password asks again")
                check(spin({ w.knownPasswords == ["secret"] }, 2), "the window keeps the password that worked")
                let quiet = gw.calls.count
                let out = folder("desk-x")
                host.extract(lz, into: out)
                check(spin({ FileManager.default.fileExists(atPath: out.path + "/Locked/Notes.txt") || FileManager.default.fileExists(atPath: out.path + "/Notes.txt") }),
                      "extracting the open archive works")
                check(!gw.calls[quiet...].contains { $0.hasPrefix("password") }, "and uses the window's password without asking")
                let convOut = folder("desk-conv")
                var target = CreateOptions()
                target.format = .sevenZip
                var co = ConvertOptions(target: target)
                co.outputFolder = convOut
                host.convert([lz], options: co)
                check(spin({ FileManager.default.fileExists(atPath: convOut.path + "/Locked.7z") }), "converting the open archive works")
                check(!gw.calls[quiet...].contains { $0.hasPrefix("password") }, "and converting uses the window's password too")
                gw.passwords = []
            } else { check(false, "list the locked sample") }
            check(itemCount(1) == L("1 item") && itemCount(3) == L("%d items", 3), "one item, several items")
            check(fileCount(1) == L("1 file") && folderCount(1) == L("1 folder") && folderCount(2) == L("%d folders", 2), "one file, one folder")
            // Jobs window (desk test 2): it grows for new rows keeping its top edge, stops at the screen, stays on it.
            let screen = NSRect(x: 0, y: 25, width: 1440, height: 850)
            let grown = JobsWindowController.frame(NSRect(x: 100, y: 500, width: 560, height: 200), height: 320, in: screen)
            check(grown.height == 320 && grown.maxY == 700 && grown.minY == 380, "Jobs window grows downwards from its top edge")
            let tall = JobsWindowController.frame(NSRect(x: 100, y: 500, width: 560, height: 200), height: 5000, in: screen)
            check(tall.height == 850 && tall.minY == 25 && tall.maxY == 875, "Jobs window stops at the screen's height, then the list scrolls")
            let low = JobsWindowController.frame(NSRect(x: 100, y: 40, width: 560, height: 200), height: 400, in: screen)
            check(low.minY == 25 && low.height == 400, "Jobs window near the bottom moves up to stay on the screen")
            check(ListFormat.size(0, style: .rounded).hasPrefix("0") && ListFormat.size(0, style: .binary).hasPrefix("0"), "an empty size is a number, not “Zero KB”")
            let sched = SchedulesModel(store: ScheduleStore(folder: folder("sched12")), gateway: gw, staging: staging, tool: nil)
            sched.selection = "gone"
            sched.reload()
            check(sched.selection == nil, "a selection whose task is gone is cleared")
        }

        // 20. Nothing reached the Mac: only recorded calls, and the scratch settings domain is the only one used.
        check(DiskImages.mountedCount == 0, "no disk image was mounted")
        check(!gw.calls.contains { $0.hasPrefix("moveToApplications") }, "no app moved")
        check(logStore.folder.path.hasPrefix(tmp.path), "logs only in the scratch folder")

        print("Self-test: \(passed) passed, \(failed.count) failed")
        return failed.isEmpty
    }
}
