import XCTest
@testable import ArchiverCore

/// M3: pause, stop with partial results, unreadable inputs, logs.
final class JobTests: XCTestCase {
    var tmp: URL!

    override func setUpWithError() throws {
        tmp = FileManager.default.temporaryDirectory.appendingPathComponent("archiver-jobs-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws { Extractor.removeTree(tmp, fm: .default) }

    var staging: StagingRegistry { StagingRegistry(folder: tmp.appendingPathComponent("support")) }

    func testPauseHoldsTheWorkerUntilResumed() {
        let token = CancelToken()
        token.pause()
        let done = expectation(description: "worker passes the check")
        var passed = Date.distantFuture
        DispatchQueue.global().async {
            _ = token.isCancelled
            passed = Date()
            done.fulfill()
        }
        Thread.sleep(forTimeInterval: 0.2)
        let resumedAt = Date()
        token.resume()
        wait(for: [done], timeout: 2)
        XCTAssertGreaterThanOrEqual(passed, resumedAt)
    }

    func testStopWhilePausedEndsTheWait() {
        let token = CancelToken()
        token.pause()
        let done = expectation(description: "cancel wakes it")
        DispatchQueue.global().async { if token.isCancelled { done.fulfill() } }
        Thread.sleep(forTimeInterval: 0.1)
        token.cancel()
        wait(for: [done], timeout: 2)
    }

    func makeArchive() throws -> URL {
        let u = tmp.appendingPathComponent("many.tar")
        try TestArchives.write((0..<20).map { .file("f\($0).txt", Data(repeating: 65, count: 4096)) }, kind: .tar, to: u)
        return u
    }

    func testStopRemovesEverythingByDefault() throws {
        let arc = try makeArchive()
        let dest = tmp.appendingPathComponent("out", isDirectory: true)
        try FileManager.default.createDirectory(at: dest, withIntermediateDirectories: true)
        let token = CancelToken()
        var o = ExtractOptions()
        o.folderRule = .always
        XCTAssertThrowsError(try Extractor(staging: staging, trash: { _ in }).extract(arc, into: dest, options: o, cancel: token) { p in
            if p.entries >= 5 { token.cancel() }
        })
        XCTAssertEqual(Extractor.listRaw(dest), [])
    }

    func testStopCanKeepPartialResults() throws {
        let arc = try makeArchive()
        let dest = tmp.appendingPathComponent("out", isDirectory: true)
        try FileManager.default.createDirectory(at: dest, withIntermediateDirectories: true)
        let token = CancelToken()
        var o = ExtractOptions()
        o.keepPartialOnStop = true
        XCTAssertThrowsError(try Extractor(staging: staging, trash: { _ in }).extract(arc, into: dest, options: o, cancel: token) { p in
            if p.entries >= 5 { token.cancel() }
        })
        let items = Extractor.listRaw(dest)
        XCTAssertEqual(items, ["many (incomplete)"])
        let inside = Extractor.listRaw(dest.appendingPathComponent("many (incomplete)"))
        XCTAssertFalse(inside.isEmpty)
        XCTAssertLessThan(inside.count, 20)
    }

    func testPhasesAreReported() throws {
        let arc = try makeArchive()
        var phases: [JobPhase] = []
        _ = try Extractor(staging: staging, trash: { _ in }).extract(arc, into: tmp, options: ExtractOptions()) { phases.append($0.phase) }
        XCTAssertEqual(phases.first, .opening)
        XCTAssertTrue(phases.contains(.extracting))
        XCTAssertEqual(phases.last, .placing)
    }

    func testUnreadableInputsSkipRetryOrStop() throws {
        let src = tmp.appendingPathComponent("src", isDirectory: true)
        try FileManager.default.createDirectory(at: src, withIntermediateDirectories: true)
        try Data("a".utf8).write(to: src.appendingPathComponent("a.txt"))
        let locked = src.appendingPathComponent("b.txt")
        try Data("b".utf8).write(to: locked)
        chmod(locked.path, 0)
        defer { chmod(locked.path, 0o644) }
        let creator = Creator(staging: staging, trash: { _ in })
        var asked: [String] = []
        let r = try creator.create(from: [src], at: tmp.appendingPathComponent("x.zip"), options: CreateOptions(),
                                   onUnreadable: { p, _ in asked.append(p); return .skip })
        XCTAssertEqual(r.skipped.map { $0.path }, ["src/b.txt"])
        XCTAssertEqual(asked, ["src/b.txt"])
        // Retry after the file became readable: it goes in.
        var tries = 0
        let r2 = try creator.create(from: [src], at: tmp.appendingPathComponent("y.zip"), options: CreateOptions(),
                                    onUnreadable: { _, _ in tries += 1; chmod(locked.path, 0o644); return .retry })
        XCTAssertEqual(tries, 1)
        XCTAssertTrue(r2.skipped.isEmpty)
        chmod(locked.path, 0)
        XCTAssertThrowsError(try creator.create(from: [src], at: tmp.appendingPathComponent("z.zip"), options: CreateOptions(),
                                                onUnreadable: { _, _ in .stop }))
        XCTAssertFalse(FileManager.default.fileExists(atPath: tmp.appendingPathComponent("z.zip").path))
        XCTAssertFalse(Extractor.listRaw(tmp).contains { $0.hasPrefix(StableIDs.partialPrefix) })
    }

    func testJobLogLimitAndText() {
        let log = JobLog(errorLimit: 2)
        var sunk = 0
        log.sink = { _ in sunk += 1 }
        log.add(.step, "start")
        log.add(.warning, "w1")
        log.add(.error, "e1")
        log.add(.error, "e2")
        XCTAssertEqual(log.problems.map(\.text), ["w1", "e1"])
        XCTAssertEqual(log.hiddenCount, 1)
        XCTAssertEqual(sunk, 4, "every line still reaches the saved log")
        XCTAssertTrue(log.text.contains("1 more"))
    }

    func testLogStoreLevelsModesAndPurge() throws {
        var now = Date()
        let folder = tmp.appendingPathComponent("Logs")
        let store = LogStore(folder: folder, mode: .perDay, level: .warnings, purge: .week, now: { now })
        let w = store.writer(jobTitle: "Job A")
        w.write(.init(date: now, kind: .step, text: "a step"))
        w.write(.init(date: now, kind: .error, text: "an error"))
        let text = try String(contentsOf: w.file!, encoding: .utf8)
        XCTAssertTrue(text.contains("== Job A") && text.contains("an error") && !text.contains("a step"))

        store.mode = .perJob
        let w2 = store.writer(jobTitle: "Job/B")
        XCTAssertNotEqual(w2.file, w.file)
        XCTAssertFalse(w2.file!.lastPathComponent.contains("/"))
        store.mode = .off
        XCTAssertNil(store.writer(jobTitle: "C").file)

        // Old files go, checked at most once an hour.
        try FileManager.default.setAttributes([.modificationDate: now.addingTimeInterval(-10 * 86_400)], ofItemAtPath: w.file!.path)
        XCTAssertEqual(store.purgeIfDue(), 0, "already checked within the hour")
        now = now.addingTimeInterval(3601)
        XCTAssertEqual(store.purgeIfDue(), 1)
        XCTAssertEqual(store.files().count, 1)
        XCTAssertEqual(store.clear(), 1)
    }

    func testLogFileSizeLimit() throws {
        let store = LogStore(folder: tmp.appendingPathComponent("Logs"), level: .everything, maxFileBytes: 200)
        let w = store.writer(jobTitle: "big")
        for i in 0..<50 { w.write(.init(date: Date(), kind: .step, text: "line \(i) with some words")) }
        let text = try String(contentsOf: w.file!, encoding: .utf8)
        XCTAssertLessThan(text.utf8.count, 300)
        XCTAssertTrue(text.contains("size limit"))
    }
}
