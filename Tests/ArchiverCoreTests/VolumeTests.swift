import XCTest
@testable import ArchiverCore

/// M8: split sets. Spanned ZIP and numbered parts written and read back from any part, the set checked by macOS's
/// own zip/unzip, missing parts named, RAR volume marks, and joining parts.
final class VolumeTests: XCTestCase {
    var tmp: URL!
    var creator: Creator!
    var extractor: Extractor!
    var staging: StagingRegistry!

    override func setUpWithError() throws {
        tmp = FileManager.default.temporaryDirectory.appendingPathComponent("archiver-vol-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        staging = StagingRegistry(folder: tmp.appendingPathComponent("support"))
        creator = Creator(staging: staging, trash: { _ in })
        extractor = Extractor(staging: staging, trash: { _ in })
    }
    override func tearDownWithError() throws { Extractor.removeTree(tmp, fm: .default) }

    /// Bytes that don't compress, so the set really has several parts.
    func noise(_ n: Int, seed: UInt64) -> Data {
        var x = seed &* 6364136223846793005 &+ 1442695040888963407
        var d = Data(count: n)
        d.withUnsafeMutableBytes { b in for i in 0..<n { x = x &* 6364136223846793005 &+ 1442695040888963407; b[i] = UInt8(truncatingIfNeeded: x >> 33) } }
        return d
    }

    func source() throws -> URL {
        let src = tmp.appendingPathComponent("src/Set", isDirectory: true)
        if FileManager.default.fileExists(atPath: src.path) { return src }
        try FileManager.default.createDirectory(at: src.appendingPathComponent("deep"), withIntermediateDirectories: true)
        try noise(300_000, seed: 1).write(to: src.appendingPathComponent("big.bin"))
        for i in 0..<20 { try noise(3_000 + i * 50, seed: UInt64(i + 2)).write(to: src.appendingPathComponent("deep/f\(i).bin")) }
        try Data("hello".utf8).write(to: src.appendingPathComponent("note.txt"))
        return src
    }

    func make(_ name: String, _ format: CreateFormat, volume: Int64) throws -> URL {
        var o = CreateOptions(); o.format = format; o.volumeSize = volume; o.level = .store
        return try creator.create(from: [try source()], at: tmp.appendingPathComponent(name), options: o).archive
    }

    func run(_ tool: String, _ args: [String], in dir: URL) -> (Int32, String) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: tool)
        p.arguments = args
        p.currentDirectoryURL = dir
        let out = Pipe(); p.standardOutput = out; p.standardError = out
        try? p.run(); p.waitUntilExit()
        return (p.terminationStatus, String(data: out.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? "")
    }

    func checkExtract(_ u: URL) throws {
        let x = tmp.appendingPathComponent("x-" + UUID().uuidString, isDirectory: true)
        _ = try extractor.extract(u, into: x, options: ExtractOptions())
        XCTAssertEqual(try Data(contentsOf: x.appendingPathComponent("Set/big.bin")), noise(300_000, seed: 1))
        XCTAssertEqual(try Data(contentsOf: x.appendingPathComponent("Set/deep/f19.bin")), noise(3_000 + 19 * 50, seed: 21))
    }

    func testSpannedZip() throws {
        let last = try make("span.zip", .zip, volume: 64 * 1024)
        XCTAssertEqual(last.lastPathComponent, "span.zip")
        let set = try XCTUnwrap(try VolumeSet.find(last))
        XCTAssertEqual(set.kind, .zipSpanned)
        XCTAssertGreaterThanOrEqual(set.parts.count, 6)
        XCTAssertEqual(set.parts.first?.lastPathComponent, "span.z01")
        XCTAssertEqual(set.title, "span.zip (\(set.parts.count) parts)")
        for p in set.parts { XCTAssertLessThanOrEqual(try Data(contentsOf: p).count, 64 * 1024, p.lastPathComponent) }
        XCTAssertEqual([UInt8](try Data(contentsOf: set.parts[0]).prefix(4)), [0x50, 0x4B, 7, 8])
        // From the first part and from the last, the whole set lists, tests and extracts.
        for opened in [set.parts[0], set.parts[2], last] {
            XCTAssertEqual(try Inspector.list(opened).1.filter { $0.kind != .directory }.count, 22, opened.lastPathComponent)
        }
        XCTAssertTrue(try Inspector.test(set.parts[1]).isOK)
        try checkExtract(set.parts[0])
        // Laid out as Info-ZIP lays out its own sets: marker, disk numbers, directory on the last disk.
        let tail = [UInt8](try Data(contentsOf: last).suffix(22))
        XCTAssertEqual(Int(le16(tail, 4)), set.parts.count - 1)
        // And a set made by macOS's own zip (Info-ZIP) is read by ours. (Its `zip -s 0` can't join sets with a
        // file across several parts, its own included, so it can't be the check the other way round.)
        let x = tmp.appendingPathComponent("for-zip", isDirectory: true)
        _ = try extractor.extract(try make("plain.zip", .zip, volume: 0), into: x, options: ExtractOptions())
        let (zs, zo) = run("/usr/bin/zip", ["-q", "-0", "-s", "64k", "-r", "../theirs.zip", "Set"], in: x)
        XCTAssertEqual(zs, 0, zo)
        let theirs = try XCTUnwrap(try VolumeSet.find(tmp.appendingPathComponent("theirs.z02")))
        XCTAssertEqual(theirs.parts.count, set.parts.count)
        XCTAssertTrue(try Inspector.test(theirs.parts[0]).isOK)
        try checkExtract(theirs.parts[3])
        // A ZIP that fits in one part is a plain ZIP.
        let one = try make("one.zip", .zip, volume: 100 << 20)
        XCTAssertNil(try VolumeSet.find(one))
        XCTAssertEqual(run("/usr/bin/unzip", ["-tq", one.lastPathComponent], in: tmp).0, 0)
    }

    func testNumberedParts() throws {
        let first = try make("cut.tar.gz", .tarGz, volume: 100_000)
        XCTAssertEqual(first.lastPathComponent, "cut.tar.gz.001")
        let set = try XCTUnwrap(try VolumeSet.find(first.deletingLastPathComponent().appendingPathComponent("cut.tar.gz.003")))
        XCTAssertEqual(set.kind, .numbered)
        XCTAssertEqual(set.displayName, "cut.tar.gz")
        XCTAssertEqual(set.parts.count, 4)
        XCTAssertEqual(try Inspector.list(set.parts[2]).1.filter { $0.kind != .directory }.count, 22)
        try checkExtract(set.parts[3])
        // Joining gives the archive back.
        let joined = tmp.appendingPathComponent("joined.tar.gz")
        try Splitter.join(set.parts, into: joined)
        XCTAssertEqual(try Inspector.list(joined).1.filter { $0.kind != .directory }.count, 22)
        // A second set with the same name never replaces the first.
        let again = try make("cut.tar.gz", .tarGz, volume: 100_000)
        XCTAssertEqual(again.lastPathComponent, "cut 2.tar.gz.001")
    }

    func testMissingParts() throws {
        let last = try make("gap.zip", .zip, volume: 64 * 1024)
        try FileManager.default.removeItem(at: tmp.appendingPathComponent("gap.z03"))
        XCTAssertThrowsError(try Inspector.list(last)) {
            XCTAssertEqual($0 as? ArchiveError, .missingPart(name: "gap.zip", part: "gap.z03", first: false))
        }
        let first = try make("hole.tar", .tar, volume: 100_000)
        try FileManager.default.removeItem(at: first)
        XCTAssertThrowsError(try Inspector.list(tmp.appendingPathComponent("hole.tar.002"))) {
            XCTAssertEqual($0 as? ArchiveError, .missingPart(name: "hole.tar", part: "hole.tar.001", first: true))
        }
        try Data("x".utf8).write(to: tmp.appendingPathComponent("hole.tar.001"))
        try FileManager.default.removeItem(at: tmp.appendingPathComponent("hole.tar.002"))
        XCTAssertThrowsError(try VolumeSet.find(tmp.appendingPathComponent("hole.tar.001"))) {
            XCTAssertEqual($0 as? ArchiveError, .missingPart(name: "hole.tar", part: "hole.tar.002", first: false))
        }
        // Names that only look like parts.
        try Data("x".utf8).write(to: tmp.appendingPathComponent("report.2024"))
        XCTAssertNil(try VolumeSet.find(tmp.appendingPathComponent("report.2024")))
    }

    func testRARVolumeMarks() throws {
        let rar5 = Data([0x52, 0x61, 0x72, 0x21, 0x1A, 0x07, 0x01, 0x00, 0, 0, 0, 0, 3, 1, 0, 1] + [UInt8](repeating: 0, count: 16))
        let rar5Single = Data([0x52, 0x61, 0x72, 0x21, 0x1A, 0x07, 0x01, 0x00, 0, 0, 0, 0, 3, 1, 0, 0] + [UInt8](repeating: 0, count: 16))
        let rar4 = Data([0x52, 0x61, 0x72, 0x21, 0x1A, 0x07, 0x00, 0, 0, 0x73, 0x01, 0x00] + [UInt8](repeating: 0, count: 16))
        try rar5.write(to: tmp.appendingPathComponent("new.part1.rar"))
        try rar5.write(to: tmp.appendingPathComponent("new.part2.rar"))
        try rar5Single.write(to: tmp.appendingPathComponent("solo.part1.rar"))
        try rar4.write(to: tmp.appendingPathComponent("old.rar"))
        try rar4.write(to: tmp.appendingPathComponent("old.r00"))
        try rar4.write(to: tmp.appendingPathComponent("old.r01"))
        XCTAssertTrue(RARMark.isVolume(tmp.appendingPathComponent("new.part1.rar")))
        XCTAssertFalse(RARMark.isVolume(tmp.appendingPathComponent("solo.part1.rar")))
        XCTAssertEqual(try VolumeSet.find(tmp.appendingPathComponent("new.part2.rar"))?.parts.map(\.lastPathComponent), ["new.part1.rar", "new.part2.rar"])
        XCTAssertNil(try VolumeSet.find(tmp.appendingPathComponent("solo.part1.rar")))
        XCTAssertEqual(try VolumeSet.find(tmp.appendingPathComponent("old.r01"))?.parts.map(\.lastPathComponent), ["old.rar", "old.r00", "old.r01"])
        XCTAssertEqual(VolumeSet.allParts(of: tmp.appendingPathComponent("old.rar")).count, 3)
        XCTAssertEqual(VolumeSet.oldRARName("a", 100), "a.s00")
        XCTAssertThrowsError(try VolumeSet.find(tmp.appendingPathComponent("lost.r00"))) {
            XCTAssertEqual($0 as? ArchiveError, .missingPart(name: "lost.rar", part: "lost.rar", first: true))
        }
    }

    func testPartSizes() {
        XCTAssertEqual(VolumeSize.parse(""), 0)
        XCTAssertEqual(VolumeSize.parse("700M"), 700_000_000)
        XCTAssertEqual(VolumeSize.parse("700 MB"), 700_000_000)
        XCTAssertEqual(VolumeSize.parse("4.7 GB"), 4_700_000_000)
        XCTAssertEqual(VolumeSize.parse("1,5 gb"), 1_500_000_000)
        XCTAssertEqual(VolumeSize.parse("100k"), 100_000)
        XCTAssertEqual(VolumeSize.parse("2 GiB"), 2 << 30)
        XCTAssertEqual(VolumeSize.parse("123456"), 123_456)
        XCTAssertEqual(VolumeSize.parse("64 b"), 64)
        XCTAssertNil(VolumeSize.parse("big"))
        XCTAssertNil(VolumeSize.parse("10 XB"))
        XCTAssertNil(VolumeSize.parse("i"))
        XCTAssertEqual(VolumeSize.partCount(total: 250, size: 100), 3)
    }
}
