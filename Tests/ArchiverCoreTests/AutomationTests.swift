import XCTest
import ArchiverShared
@testable import ArchiverCore

/// M10: converting archives and the command-line tool (parsing, commands, result codes, defaults).
final class AutomationTests: XCTestCase {
    var tmp: URL!
    var staging: StagingRegistry!
    var out: [String] = []
    var err: [String] = []
    var data = Data()
    var trashed: [URL] = []
    var handOffs: [FinderHandoff] = []
    var passwordAnswers: [String] = []

    override func setUpWithError() throws {
        tmp = FileManager.default.temporaryDirectory.appendingPathComponent("archiver-automation-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        staging = StagingRegistry(folder: tmp.appendingPathComponent(".support"))
    }
    override func tearDownWithError() throws { Extractor.removeTree(tmp, fm: .default) }

    func tool(env: [String: String] = [:], defaults: URL? = nil, interactive: Bool = false, stdin: Data = Data()) -> CommandLineTool {
        out = []; err = []; data = Data()
        let io = CommandLineTool.IO(
            out: { [unowned self] in out.append($0) }, err: { [unowned self] in err.append($0) },
            outData: { [unowned self] in data.append($0) }, readStdin: { stdin },
            readPassword: { [unowned self] _ in passwordAnswers.isEmpty ? nil : passwordAnswers.removeFirst() },
            interactive: interactive, progressTTY: false, openInApp: { _ in true },
            handOff: { [unowned self] in handOffs.append($0); return true },
            currentFolder: tmp, trash: { [unowned self] u in trashed.append(u); try FileManager.default.removeItem(at: u) })
        return CommandLineTool(name: "arc", io: io, staging: staging, environment: env, defaultsFile: defaults)
    }

    func files(_ names: [String: String], in folder: String) throws {
        for (n, text) in names {
            let u = tmp.appendingPathComponent(folder + "/" + n)
            try FileManager.default.createDirectory(at: u.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(text.utf8).write(to: u)
        }
    }

    func exists(_ p: String) -> Bool { FileManager.default.fileExists(atPath: tmp.path + "/" + p) }

    // MARK: Converting (G-A12.1)

    func testConvertTarGzGivesFilesNotTheInnerTar() throws {
        let src = tmp.appendingPathComponent("Photos.tar.gz")
        try TestArchives.write([.file("a.txt", Data("a".utf8)), .file("d/b.txt", Data("b".utf8))], kind: .tarGz, to: src)
        let c = Converter(staging: staging, trash: { _ in })
        var o = ConvertOptions(target: CreateOptions())
        o.target.format = .sevenZip
        let r = try c.convert(src, options: o)
        XCTAssertEqual(r.output.lastPathComponent, "Photos.7z")
        let tree = try ArchiveListing.load(r.output)
        XCTAssertNotNil(tree.node(at: "a.txt"), "The files, never Photos.tar")
        XCTAssertNotNil(tree.node(at: "d/b.txt"))
        XCTAssertNil(tree.node(at: "Photos.tar"))
        XCTAssertTrue(FileManager.default.fileExists(atPath: src.path), "the source stays")
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: tmp.path).allSatisfy { !$0.hasPrefix(StableIDs.stagingPrefix) })
        // Converting to the same name never replaces: a second run gets "Photos 2.7z".
        XCTAssertEqual(try c.convert(src, options: o).output.lastPathComponent, "Photos 2.7z")
    }

    func testConvertPasswords() throws {
        let src = tmp.appendingPathComponent("Secret.zip")
        try TestArchives.write([.file("s.txt", Data("s".utf8))], kind: .zip, to: src, password: "old-pass")
        let c = Converter(staging: staging, trash: { _ in })
        var o = ConvertOptions(target: CreateOptions())
        o.target.format = .sevenZip
        o.outputFolder = tmp.appendingPathComponent("out")
        try FileManager.default.createDirectory(at: o.outputFolder!, withIntermediateDirectories: true)
        XCTAssertThrowsError(try c.convert(src, options: o)) { XCTAssertTrue(($0 as? ArchiveError)?.isPasswordProblem == true) }
        // Keep: the new archive needs the same password.
        let kept = try c.convert(src, options: o, password: "old-pass").output
        XCTAssertThrowsError(try Inspector.test(kept))
        XCTAssertTrue(try Inspector.test(kept, passwords: ["old-pass"]).isOK)
        // Remove, and new.
        o.password = .remove
        XCTAssertTrue(try Inspector.test(try c.convert(src, options: o, password: "old-pass").output).isOK)
        o.password = .new("new-pass")
        let changed = try c.convert(src, options: o, password: "old-pass").output
        XCTAssertTrue(try Inspector.test(changed, passwords: ["new-pass"]).isOK)
        // A password that opened a plain archive isn't carried over.
        let plain = tmp.appendingPathComponent("Plain.zip")
        try TestArchives.write([.file("p.txt", Data("p".utf8))], kind: .zip, to: plain)
        o.password = .keep
        XCTAssertTrue(try Inspector.test(try c.convert(plain, options: o, password: "stray").output).isOK)
    }

    func testConvertTrashesSourceOnlyAfterAGoodTest() throws {
        let src = tmp.appendingPathComponent("Old.tar")
        try TestArchives.write([.file("x", Data("x".utf8))], kind: .tar, to: src)
        var trashedHere: [URL] = []
        let c = Converter(staging: staging, trash: { trashedHere.append($0) })
        var o = ConvertOptions(target: CreateOptions())
        o.target.format = .zip
        o.trashSource = true
        let r = try c.convert(src, options: o)
        XCTAssertTrue(r.trashedSource)
        XCTAssertEqual(trashedHere.map(\.lastPathComponent), ["Old.tar"])
        // Not an archive: a clear error, nothing made.
        let txt = tmp.appendingPathComponent("notes.txt")
        try Data("plain text".utf8).write(to: txt)
        XCTAssertThrowsError(try c.convert(txt, options: o))
        XCTAssertFalse(exists("notes.zip"))
    }

    // MARK: The command-line tool

    func testParsingAndUsageErrors() {
        XCTAssertEqual(tool().run([]), ToolExit.usage.rawValue)
        XCTAssertEqual(tool().run(["frobnicate"]), ToolExit.usage.rawValue)
        XCTAssertTrue(err.first?.contains("Unknown command") == true, "errors go to stderr")
        XCTAssertEqual(tool().run(["x", "-qq", "a.zip"]), ToolExit.usage.rawValue)
        XCTAssertEqual(tool().run(["a", "-mx12", "a.zip", "b"]), ToolExit.usage.rawValue)
        XCTAssertEqual(tool().run(["a", "-t", "rar", "a.rar", "b"]), ToolExit.usage.rawValue, "RAR is never written")
        XCTAssertEqual(tool().run(["a", "-newer", "yesterday", "a.zip", "b"]), ToolExit.usage.rawValue)
        XCTAssertEqual(tool().run(["help"]), 0)
        let help = out.joined(separator: "\n")
        XCTAssertTrue(help.contains("r keep both (default)"), "The help states the conflict default")
        XCTAssertTrue(help.contains("ARC_OPTIONS"))
        XCTAssertEqual(CommandLineTool.environmentKey(for: "my-arc"), "MY_ARC_OPTIONS")
    }

    func testAddListExtractTest() throws {
        try files(["a.txt": "alpha", "sub/b.txt": "beta", "c.log": "log"], in: "src")
        XCTAssertEqual(tool().run(["a", "-x*.log", "out.zip", "src"]), 0)
        XCTAssertTrue(out.contains("Everything is OK"))
        XCTAssertEqual(tool().run(["l", "-ba", "out.zip"]), 0)
        XCTAssertEqual(out, ["src/", "src/a.txt", "src/sub/", "src/sub/b.txt"])
        XCTAssertEqual(tool().run(["l", "-slt", "out.zip", "src/a.txt"]), 0)
        XCTAssertTrue(out.contains("Path = src/a.txt") && out.contains("Size = 5"))
        // Extract a selection with * standing for the archive's name; a name that matches nothing is a warning.
        XCTAssertEqual(tool().run(["x", "-o", "to-*", "out.zip", "src/sub", "missing.txt"]), ToolExit.warning.rawValue)
        XCTAssertTrue(exists("to-out/src/sub/b.txt"))
        XCTAssertFalse(exists("to-out/src/a.txt"))
        XCTAssertTrue(err.contains { $0.contains("missing.txt") })
        // Only names that match nothing: exit 1 and nothing written.
        XCTAssertEqual(tool().run(["x", "-o", "none", "out.zip", "nope"]), ToolExit.warning.rawValue)
        XCTAssertFalse(exists("none"))
        // Flat, and the conflict default keeps both.
        XCTAssertEqual(tool().run(["e", "-o", "flat", "out.zip"]), 0)
        XCTAssertTrue(exists("flat/a.txt") && exists("flat/b.txt"))
        XCTAssertEqual(tool().run(["e", "-o", "flat", "out.zip"]), 0)
        XCTAssertTrue(exists("flat/a 2.txt"))
        XCTAssertEqual(tool().run(["e", "-ao", "s", "-o", "flat", "out.zip"]), 0)
        XCTAssertFalse(exists("flat/a 3.txt"))
        XCTAssertEqual(tool().run(["t", "out.zip"]), 0)
        XCTAssertEqual(tool().run(["t", "nothing.zip"]), ToolExit.fatal.rawValue)
        XCTAssertEqual(tool().run(["i", "out.zip"]), 0)
        XCTAssertTrue(out.contains("Files = 2"))
    }

    func testPasswordsAndEdits() throws {
        try files(["s.txt": "secret", "t.txt": "two"], in: "p")
        XCTAssertEqual(tool().run(["a", "-pPW-1234", "-t", "7z", "box.7z", "p"]), 0)
        XCTAssertEqual(tool().run(["l", "box.7z"]), ToolExit.fatal.rawValue, "names are hidden by default")
        XCTAssertTrue(err.contains { $0.contains("-p") }, "the error says how to give the password")
        XCTAssertEqual(tool().run(["t", "-pPW-1234", "box.7z"]), 0)
        // -p alone asks; on a terminal a missing password is asked for once.
        passwordAnswers = ["PW-1234"]
        XCTAssertEqual(tool().run(["t", "-p", "box.7z"]), 0)
        passwordAnswers = ["PW-1234"]
        XCTAssertEqual(tool(interactive: true).run(["t", "box.7z"]), 0)
        XCTAssertEqual(tool().run(["rn", "-pPW-1234", "box.7z", "p/t.txt", "p/two.txt"]), 0)
        XCTAssertEqual(tool().run(["d", "-pPW-1234", "box.7z", "p/s.txt"]), 0)
        XCTAssertEqual(tool().run(["l", "-ba", "-pPW-1234", "box.7z"]), 0)
        XCTAssertEqual(out, ["p/", "p/two.txt"])
        XCTAssertEqual(tool().run(["a", "-p", "-t", "tgz", "x.tgz", "p"]), ToolExit.usage.rawValue, "tar.gz can't have a password")
    }

    func testPrintStdinStdoutConvertDefaultsAndGui() throws {
        try files(["a.txt": "alpha"], in: "s")
        XCTAssertEqual(tool().run(["a", "s.zip", "s"]), 0)
        XCTAssertEqual(tool().run(["p", "s.zip", "s/a.txt"]), 0)
        XCTAssertEqual(String(decoding: data, as: UTF8.self), "alpha")
        // Standard input to standard output (G-A1.47).
        XCTAssertEqual(tool(stdin: Data("piped".utf8)).run(["a", "-so", "-t", "gz", "-sinote.txt"]), 0)
        let gz = tmp.appendingPathComponent("piped.gz")
        try data.write(to: gz)
        XCTAssertEqual(tool().run(["p", "piped.gz"]), 0)
        XCTAssertEqual(String(decoding: data, as: UTF8.self), "piped")
        // Convert with -each style naming and moving the source away.
        XCTAssertEqual(tool().run(["c", "-t", "7z", "-sdel", "s.zip"]), 0)
        XCTAssertTrue(exists("s.7z"))
        XCTAssertEqual(trashed.map(\.lastPathComponent), ["s.zip"])
        // Options from the environment and the options file come first; typed options win; -ignore-defaults.
        let opts = tmp.appendingPathComponent("options")
        try Data("# defaults\n-mx0\n".utf8).write(to: opts)
        XCTAssertEqual(tool(env: ["ARC_OPTIONS": "-q"], defaults: opts).run(["a", "stored.zip", "s"]), 0)
        XCTAssertTrue(out.isEmpty, "-q from the environment")
        XCTAssertEqual(tool(env: ["ARC_OPTIONS": "-q"], defaults: opts).run(["a", "-ignore-defaults", "plain.zip", "s"]), 0)
        XCTAssertFalse(out.isEmpty)
        // -gui hands the job to the app through the same hand-off as the Finder menu (G-A11.32).
        XCTAssertEqual(tool().run(["x", "-gui", "-o", "dest", "s.7z"]), 0)
        XCTAssertEqual(handOffs.last?.action, .extractInto)
        XCTAssertEqual(handOffs.last?.target, tmp.appendingPathComponent("dest").standardizedFileURL.path)
        XCTAssertEqual(tool().run(["c", "-gui", "-t", "zip", "s.7z"]), 0)
        XCTAssertEqual(handOffs.last?.action, .convert)
        XCTAssertEqual(handOffs.last?.argument, "zip")
    }
}

/// M11 part 3: scheduled archiving (G-A12.4).
final class ScheduleTests: XCTestCase {
    var tmp: URL!
    var staging: StagingRegistry!
    var trashed: [URL] = []

    override func setUpWithError() throws {
        tmp = FileManager.default.temporaryDirectory.appendingPathComponent("archiver-schedules-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: tmp.appendingPathComponent("src/sub"), withIntermediateDirectories: true)
        try Data("a".utf8).write(to: tmp.appendingPathComponent("src/a.txt"))
        try Data("b".utf8).write(to: tmp.appendingPathComponent("src/sub/b.txt"))
        staging = StagingRegistry(folder: tmp.appendingPathComponent(".support"))
    }
    override func tearDownWithError() throws { Extractor.removeTree(tmp, fm: .default) }

    func task() -> ScheduleTask {
        var t = ScheduleTask()
        t.name = "Docs"
        t.items = [tmp.appendingPathComponent("src").path]
        t.destination = tmp.appendingPathComponent("out").path
        return t
    }

    func trash(_ u: URL) throws { trashed.append(u); try FileManager.default.removeItem(at: u) }

    func testWhen() {
        XCTAssertEqual(ScheduleWhen.daily(hour: 18, minute: 30).calendarInterval, ["Hour": 18, "Minute": 30])
        XCTAssertEqual(ScheduleWhen.weekly(weekday: 1, hour: 9, minute: 0).calendarInterval?["Weekday"], 0, "Sunday is 0 for macOS")
        XCTAssertEqual(ScheduleWhen.weekly(weekday: 7, hour: 9, minute: 0).calendarInterval?["Weekday"], 6, "Saturday is 6")
        XCTAssertEqual(ScheduleWhen.monthly(day: 3, hour: 1, minute: 2).calendarInterval, ["Day": 3, "Hour": 1, "Minute": 2])
        XCTAssertEqual(ScheduleWhen.hourly(minute: 15).calendarInterval, ["Minute": 15])
        XCTAssertNil(ScheduleWhen.atLogin.calendarInterval)
        XCTAssertEqual(ScheduleWhen.daily(hour: 7, minute: 5).summary, "Every day at 07:05")
    }

    func testProblems() {
        var t = task()
        XCTAssertNil(t.problem)
        t.format = .aea
        XCTAssertNotNil(t.problem, "a format that needs a password")
        t = task(); t.items = []
        XCTAssertEqual(t.problem, L("Add the items to compress."))
        t = task(); t.destination = "relative/out"
        XCTAssertEqual(t.problem, L("Use full paths."))
        t = task(); t.when = .once(Date().addingTimeInterval(-60))
        XCTAssertEqual(t.problem, L("Choose a time in the future."))
    }

    func testAgentPlist() throws {
        var t = task()
        t.when = .weekly(weekday: 2, hour: 8, minute: 15)
        let p = try XCTUnwrap(PropertyListSerialization.propertyList(from: ScheduleAgent.plist(for: t, tool: "/A.app/Contents/MacOS/arc", bundleID: "x.y"), format: nil) as? [String: Any])
        XCTAssertEqual(p["Label"] as? String, "x.y.task." + t.id)
        XCTAssertEqual(p["ProgramArguments"] as? [String], ["/A.app/Contents/MacOS/arc", "run-task", t.id])
        XCTAssertEqual(p["StartCalendarInterval"] as? [String: Int], ["Weekday": 1, "Hour": 8, "Minute": 15], "Monday")
        XCTAssertNil(p["RunAtLoad"])
        t.when = .atLogin
        let q = try XCTUnwrap(PropertyListSerialization.propertyList(from: ScheduleAgent.plist(for: t, tool: "/t"), format: nil) as? [String: Any])
        XCTAssertEqual(q["RunAtLoad"] as? Bool, true)
        XCTAssertNil(q["StartCalendarInterval"])
        XCTAssertFalse(String(decoding: ScheduleAgent.plist(for: t, tool: "/t"), as: UTF8.self).lowercased().contains("password"))
    }

    func testRunsKeepTheLast() throws {
        var t = task()
        t.keepLast = 2
        let day = Date(timeIntervalSince1970: 1_800_000_000)
        var made: [String] = []
        for i in 0..<3 {
            let o = try ScheduledRun.run(t, staging: staging, trash: trash, now: day.addingTimeInterval(Double(i) * 3600))
            made.append(o.archive.lastPathComponent)
        }
        XCTAssertEqual(made[0], ScheduledRun.archiveName(t, at: day))
        XCTAssertTrue(made[0].hasPrefix("Docs ") && made[0].hasSuffix(".zip"))
        XCTAssertEqual(trashed.map(\.lastPathComponent), [made[0]], "the oldest went to the Trash")
        XCTAssertEqual(ScheduledRun.earlier(t, in: URL(fileURLWithPath: t.destination)).map(\.lastPathComponent), Array(made.dropFirst()))
        // Same minute again: a numbered name, still counted as this task's.
        let again = try ScheduledRun.run(t, staging: staging, trash: trash, now: day.addingTimeInterval(7200))
        XCTAssertTrue(again.archive.lastPathComponent.hasSuffix(" 2.zip"))
        // Other files in the folder are never touched.
        try Data("x".utf8).write(to: URL(fileURLWithPath: t.destination).appendingPathComponent("Docs notes.zip"))
        _ = try ScheduledRun.run(t, staging: staging, trash: trash, now: day.addingTimeInterval(10800))
        XCTAssertFalse(trashed.contains { $0.lastPathComponent == "Docs notes.zip" })
    }

    func testMissingItems() throws {
        var t = task()
        t.items.append(tmp.appendingPathComponent("gone").path)
        let o = try ScheduledRun.run(t, staging: staging, trash: trash)
        XCTAssertEqual(o.skipped, [tmp.appendingPathComponent("gone").path])
        t.items = [tmp.appendingPathComponent("gone").path]
        XCTAssertThrowsError(try ScheduledRun.run(t, staging: staging, trash: trash))
    }

    func testRunTaskCommand() throws {
        let store = ScheduleStore(folder: tmp)
        var t = task()
        t.when = .once(Date().addingTimeInterval(3600))
        try store.save([t])
        var out: [String] = [], err: [String] = []
        var removed: [String] = []
        let io = CommandLineTool.IO(
            out: { out.append($0) }, err: { err.append($0) }, outData: { _ in }, readStdin: { Data() }, readPassword: { _ in nil },
            interactive: false, progressTTY: false, openInApp: { _ in true }, handOff: { _ in true },
            currentFolder: tmp, trash: { try FileManager.default.removeItem(at: $0) })
        let tool = CommandLineTool(name: "arc", io: io, staging: staging, environment: [:], defaultsFile: nil)
        tool.schedules = store
        tool.logs = LogStore(folder: tmp.appendingPathComponent("Logs"), level: .everything)
        tool.removeAgent = { removed.append($0.id) }
        XCTAssertEqual(tool.run(["run-task", t.id]), 0, err.joined())
        let after = try XCTUnwrap(store.load().first)
        XCTAssertEqual(after.lastOK, true)
        XCTAssertNotNil(after.lastRun)
        XCTAssertFalse(after.enabled, "a run-once task turns itself off")
        XCTAssertEqual(removed, [t.id], "and removes its macOS task")
        XCTAssertTrue(out.last?.hasPrefix("Made “Docs ") == true)
        let log = try String(contentsOf: try XCTUnwrap(tool.logs?.files().first), encoding: .utf8)
        XCTAssertTrue(log.contains("Scheduled task “Docs”") && log.contains("Made “Docs "))
        XCTAssertEqual(tool.run(["run-task", t.id]), 0, "turned off: nothing to do")
        XCTAssertEqual(tool.run(["run-task", "nope"]), 2)
        XCTAssertEqual(tool.run(["run-task"]), 7)
    }

    /// The AppleScript dictionary: Cocoa scripting can't send a value back as "any" (a true/false stopped the app),
    /// and a command whose direct parameter is a single file took the file for its target (desk test 4).
    func testScriptingDictionaryAvoidsCocoaTraps() throws {
        let sdef = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Packaging/Scripting.sdef.in")
        let text = try String(contentsOf: sdef, encoding: .utf8)
        XCTAssertFalse(text.contains("type=\"any\""), "no result or parameter of type any")
        XCTAssertFalse(text.contains("<direct-parameter type=\"file\""), "file direct parameters are lists")
        let doc = try XMLDocument(contentsOf: sdef)
        XCTAssertEqual(try doc.nodes(forXPath: "//command").count, 8)
    }
}
