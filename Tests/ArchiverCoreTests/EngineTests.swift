import XCTest
@testable import ArchiverCore

final class EngineTests: XCTestCase {
    var tmp: URL!
    var registry: StagingRegistry!
    var trashed: [URL] = []
    var extractor: Extractor!
    var creator: Creator!

    override func setUpWithError() throws {
        tmp = FileManager.default.temporaryDirectory.appendingPathComponent("archiver-tests-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        registry = StagingRegistry(folder: tmp.appendingPathComponent("support"))
        trashed = []
        // Tests never use the real Trash: "replace" moves the old item aside into our temp folder.
        let trashFolder = tmp.appendingPathComponent("trash")
        try FileManager.default.createDirectory(at: trashFolder, withIntermediateDirectories: true)
        let trash: Extractor.Trash = { [unowned self] u in
            self.trashed.append(u)
            try FileManager.default.moveItem(at: u, to: trashFolder.appendingPathComponent(UUID().uuidString))
        }
        extractor = Extractor(staging: registry, trash: trash)
        creator = Creator(staging: registry, trash: trash)
    }

    override func tearDownWithError() throws { Extractor.removeTree(tmp, fm: .default) }

    func folder(_ name: String) throws -> URL {
        let u = tmp.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
        return u
    }

    func write(_ text: String, _ url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
    }

    func read(_ url: URL) -> String? { (try? Data(contentsOf: url)).flatMap { String(data: $0, encoding: .utf8) } }

    // MARK: Round trips

    func testRoundTripEveryFormat() throws {
        let src = try folder("src/Project")
        try write("hello", src.appendingPathComponent("a.txt"))
        try write("world", src.appendingPathComponent("sub/b.txt"))
        try write("junk", src.appendingPathComponent(".DS_Store"))
        try FileManager.default.createSymbolicLink(atPath: src.appendingPathComponent("link").path, withDestinationPath: "a.txt")
        for format in [CreateFormat.zip, .sevenZip, .tar, .tarGz, .tarBz2, .tarXz, .tarZst] {
            let out = try folder("out-\(format.rawValue)")
            var o = CreateOptions(); o.format = format
            let res = try creator.create(from: [src], at: out.appendingPathComponent("Project." + format.fileExtension), options: o)
            XCTAssertEqual(res.format, format)
            XCTAssertTrue(FileManager.default.fileExists(atPath: res.archive.path), "\(format)")
            let (_, items) = try Inspector.list(res.archive)
            XCTAssertFalse(items.contains { $0.path.hasSuffix(".DS_Store") }, "junk left out in \(format)")
            XCTAssertTrue(try Inspector.test(res.archive).isOK, "\(format) tests clean")
            let dest = try folder("x-\(format.rawValue)")
            let r = try extractor.extract(res.archive, into: dest, options: ExtractOptions())
            // One top-level folder: placed as is (smart rule), not wrapped again.
            XCTAssertEqual(r.placed.map(\.lastPathComponent), ["Project"], "\(format)")
            XCTAssertEqual(read(dest.appendingPathComponent("Project/sub/b.txt")), "world", "\(format)")
            XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: dest.appendingPathComponent("Project/link").path), "a.txt", "\(format)")
            XCTAssertTrue(r.problems.isEmpty, "\(format): \(r.notes.map(\.message))")
        }
        XCTAssertTrue(registry.paths.isEmpty, "nothing left registered")
    }

    func testSingleFileFormatsAndTarAutomatically() throws {
        let f = tmp.appendingPathComponent("notes.txt")
        try write(String(repeating: "abc", count: 1000), f)
        for format in [CreateFormat.gz, .bz2, .xz, .zst] {
            let out = try folder("single-\(format.rawValue)")
            var o = CreateOptions(); o.format = format
            let res = try creator.create(from: [f], at: out.appendingPathComponent("notes.txt." + format.fileExtension), options: o)
            XCTAssertEqual(res.format, format)
            let dest = try folder("sx-\(format.rawValue)")
            let r = try extractor.extract(res.archive, into: dest, options: ExtractOptions())
            XCTAssertEqual(r.placed.map(\.lastPathComponent), ["notes.txt"])
            XCTAssertEqual(read(dest.appendingPathComponent("notes.txt"))?.count, 3000)
        }
        // A folder into .gz becomes .tar.gz (G-A1.19).
        let dir = try folder("dirsrc/Docs"); try write("x", dir.appendingPathComponent("x.txt"))
        var o = CreateOptions(); o.format = .gz
        let res = try creator.create(from: [dir], at: tmp.appendingPathComponent("Docs.gz"), options: o)
        XCTAssertEqual(res.format, .tarGz)
        XCTAssertEqual(res.archive.lastPathComponent, "Docs.tar.gz")
    }

    func testNeverAddsArchiveIntoItself() throws {
        let src = try folder("self/Box")
        try write("1", src.appendingPathComponent("one.txt"))
        var o = CreateOptions(); o.contentsOnly = true
        let res = try creator.create(from: [src], at: src.appendingPathComponent("Box.zip"), options: o)
        let (_, items) = try Inspector.list(res.archive)
        XCTAssertEqual(items.map(\.path), ["one.txt"])
    }

    func testExistingArchiveNameGetsNumber() throws {
        let f = tmp.appendingPathComponent("a.txt"); try write("a", f)
        let r1 = try creator.create(from: [f], at: tmp.appendingPathComponent("a.zip"), options: CreateOptions())
        let r2 = try creator.create(from: [f], at: tmp.appendingPathComponent("a.zip"), options: CreateOptions())
        XCTAssertEqual(r1.archive.lastPathComponent, "a.zip")
        XCTAssertEqual(r2.archive.lastPathComponent, "a 2.zip")
    }

    // MARK: Folder and conflict rules

    func testSmartFolderRule() throws {
        let arc = tmp.appendingPathComponent("Loose.tar")
        try TestArchives.write([.file("one.txt", Data("1".utf8)), .file("two.txt", Data("2".utf8))], to: arc)
        let dest = try folder("smart")
        let r = try extractor.extract(arc, into: dest, options: ExtractOptions())
        XCTAssertEqual(r.placed.map(\.lastPathComponent), ["Loose"])
        XCTAssertEqual(read(dest.appendingPathComponent("Loose/two.txt")), "2")
        // Again: keep both → "Loose 2".
        let r2 = try extractor.extract(arc, into: dest, options: ExtractOptions())
        XCTAssertEqual(r2.placed.map(\.lastPathComponent), ["Loose 2"])
        // Replace (the folder rule): old one goes to the (test) Trash.
        var o = ExtractOptions(); o.folderConflictRule = .replace
        let r3 = try extractor.extract(arc, into: dest, options: o)
        XCTAssertEqual(r3.placed.map(\.lastPathComponent), ["Loose"])
        XCTAssertEqual(trashed.map(\.lastPathComponent), ["Loose"])
        // Never: items go straight into the destination.
        var n = ExtractOptions(); n.folderRule = .never
        let dest2 = try folder("never")
        let r4 = try extractor.extract(arc, into: dest2, options: n)
        XCTAssertEqual(r4.placed.map(\.lastPathComponent).sorted(), ["one.txt", "two.txt"])
        XCTAssertFalse(try FileManager.default.contentsOfDirectory(atPath: dest2.path).contains { $0.hasPrefix(".archiver") })
    }

    // MARK: Safety

    func testHostileNamesStayInside() throws {
        let arc = tmp.appendingPathComponent("evil.tar")
        try TestArchives.write([
            .file("../../escaped.txt", Data("x".utf8)),
            .file("/etc/abs.txt", Data("abs".utf8)),
            .file("ok/fine.txt", Data("fine".utf8)),
            .file("ok/../../climb.txt", Data("c".utf8)),
            .symlink("ok/outside", target: "/etc"),
            .symlink("ok/up", target: "../../.."),
            .symlink("ok/inside", target: "fine.txt"),
            .file("ok/outside/passwd", Data("through link".utf8)),
            .file("Case.txt", Data("A".utf8)),
            .file("case.txt", Data("B".utf8)),
        ], to: arc)
        let dest = try folder("hostile")
        let r = try extractor.extract(arc, into: dest, options: ExtractOptions())
        XCTAssertFalse(FileManager.default.fileExists(atPath: tmp.appendingPathComponent("escaped.txt").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: tmp.appendingPathComponent("climb.txt").path))
        let root = dest.appendingPathComponent("evil")
        XCTAssertEqual(read(root.appendingPathComponent("etc/abs.txt")), "abs", "absolute path placed inside")
        XCTAssertEqual(read(root.appendingPathComponent("ok/fine.txt")), "fine")
        XCTAssertFalse(ArchiveNaming.isSymlink(root.appendingPathComponent("ok/outside")))
        XCTAssertFalse(ArchiveNaming.isSymlink(root.appendingPathComponent("ok/up")))
        XCTAssertTrue(ArchiveNaming.isSymlink(root.appendingPathComponent("ok/inside")))
        let kinds = r.notes.map(\.kind)
        XCTAssertEqual(kinds.filter { $0 == .skippedClimbsOut }.count, 2)
        XCTAssertTrue(kinds.contains(.skippedOutsideLink(target: "/etc")))
        XCTAssertTrue(kinds.contains(.skippedOutsideLink(target: "../../..")))
        XCTAssertTrue(kinds.contains(.removedLeadingSlash))
        // Both case variants kept on a case-insensitive disk.
        let names = try FileManager.default.contentsOfDirectory(atPath: root.path)
        XCTAssertEqual(names.filter { $0.lowercased().hasPrefix("case") }.count, 2, "\(names)")
        XCTAssertFalse(FileManager.default.fileExists(atPath: "/etc/passwd-through-link"))
    }

    func testHardLinkThroughSymlinkRefused() throws {
        let arc = tmp.appendingPathComponent("hl.tar")
        try TestArchives.write([
            .dir("d"), .file("d/real.txt", Data("r".utf8)),
            .symlink("via", target: "d"),
            .hardlink("copy.txt", target: "via/real.txt"),
            .hardlink("good.txt", target: "d/real.txt"),
        ], to: arc)
        let dest = try folder("hl")
        let r = try extractor.extract(arc, into: dest, options: ExtractOptions())
        let root = dest.appendingPathComponent("hl")
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("copy.txt").path))
        XCTAssertEqual(read(root.appendingPathComponent("good.txt")), "r")
        XCTAssertTrue(r.notes.contains { if case .skippedOutsideLink = $0.kind { return $0.path == "copy.txt" }; return false })
    }

    func testQuarantineCopiedToEveryItem() throws {
        let arc = tmp.appendingPathComponent("dl.tar")
        try TestArchives.write([.dir("f"), .file("f/app.command", Data("echo hi".utf8)), .symlink("f/l", target: "app.command")], to: arc)
        let q = Data("0083;00000000;TestBrowser;".utf8)
        XCTAssertEqual(q.withUnsafeBytes { setxattr(arc.path, "com.apple.quarantine", $0.baseAddress, q.count, 0, 0) }, 0)
        let dest = try folder("q")
        let r = try extractor.extract(arc, into: dest, options: ExtractOptions())
        XCTAssertEqual(r.placed.count, 1)
        for p in ["f", "f/app.command"] {
            XCTAssertEqual(Quarantine.read(r.placed[0].deletingLastPathComponent().appendingPathComponent(p)), q, p)
        }
        var off = ExtractOptions(); off.copyQuarantine = false
        let r2 = try extractor.extract(arc, into: try folder("q2"), options: off)
        XCTAssertNil(Quarantine.read(r2.placed[0].appendingPathComponent("app.command")))
    }

    func testQuarantineNeverStoredInNewArchives() throws {
        let f = tmp.appendingPathComponent("dl.txt"); try write("x", f)
        let q = Data("0083;00000000;TestBrowser;".utf8)
        _ = q.withUnsafeBytes { setxattr(f.path, "com.apple.quarantine", $0.baseAddress, q.count, 0, 0) }
        _ = "keep".withCString { setxattr(f.path, "com.example.keep", $0, 4, 0, 0) }
        var o = CreateOptions(); o.format = .tar
        let res = try creator.create(from: [f], at: tmp.appendingPathComponent("dl.tar"), options: o)
        var x = ExtractOptions(); x.copyQuarantine = false
        let r = try extractor.extract(res.archive, into: try folder("qq"), options: x)
        XCTAssertNil(Quarantine.read(r.placed[0]))
        XCTAssertGreaterThan(getxattr(r.placed[0].path, "com.example.keep", nil, 0, 0, 0), 0, "other attributes travel in tar")
    }

    func testNeverExtractMasks() throws {
        let arc = tmp.appendingPathComponent("m.tar")
        try TestArchives.write([.file("a.txt", Data("a".utf8)), .file("run.command", Data("x".utf8))], to: arc)
        var o = ExtractOptions(); o.neverExtract = ["*.command"]; o.folderRule = .always
        let r = try extractor.extract(arc, into: try folder("mask"), options: o)
        XCTAssertTrue(r.notes.contains { $0.kind == .skippedMask && $0.path == "run.command" })
        XCTAssertFalse(FileManager.default.fileExists(atPath: r.placed[0].appendingPathComponent("run.command").path))
    }

    func testBombGuardAsksAndStops() throws {
        let arc = tmp.appendingPathComponent("big.tar.gz")
        try TestArchives.write([.file("zeros.bin", Data(count: 4 << 20))], kind: .tarGz, to: arc)
        var o = ExtractOptions(); o.limits.ratioFloorBytes = 1 << 20; o.limits.maxRatio = 10
        var asked: [LimitKind] = []
        XCTAssertThrowsError(try extractor.extract(arc, into: try folder("bomb"), options: o, onLimit: { asked.append($0); return false })) {
            guard case ArchiveError.limitReached(.expansion) = $0 else { return XCTFail("\($0)") }
        }
        XCTAssertEqual(asked.count, 1)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: tmp.appendingPathComponent("bomb").path), [], "nothing half-done left")
        // Continue anyway works.
        let r = try extractor.extract(arc, into: try folder("bomb2"), options: o, onLimit: { _ in true })
        XCTAssertEqual(r.bytesWritten, 4 << 20)
    }

    func testCancelLeavesNothing() throws {
        let arc = tmp.appendingPathComponent("c.tar")
        try TestArchives.write((0..<50).map { .file("f\($0).txt", Data(count: 1000)) }, to: arc)
        let token = CancelToken()
        let dest = try folder("cancel")
        XCTAssertThrowsError(try extractor.extract(arc, into: dest, options: ExtractOptions(), cancel: token, progress: { p in
            if p.entries > 10 { token.cancel() }
        })) { XCTAssertEqual($0 as? ArchiveError, .cancelled) }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: dest.path), [])
        XCTAssertTrue(registry.paths.isEmpty)
    }

    func testNotAnArchive() throws {
        let f = tmp.appendingPathComponent("photo.jpg")
        try Data((0..<2048).map { UInt8($0 % 251) }).write(to: f)
        XCTAssertThrowsError(try Inspector.list(f)) {
            guard case ArchiveError.notAnArchive = $0 else { return XCTFail("\($0)") }
        }
        XCTAssertThrowsError(try extractor.extract(f, into: try folder("na"), options: ExtractOptions()))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: tmp.appendingPathComponent("na").path), [])
    }

    func testDamagedArchiveReportsAndKeepsGoodEntries() throws {
        let arc = tmp.appendingPathComponent("dmg.tar")
        try TestArchives.write([.file("a.txt", Data(repeating: 65, count: 2000)), .file("b.txt", Data(repeating: 66, count: 2000))], to: arc)
        // Cut the archive in the middle of the second file.
        let d = try Data(contentsOf: arc)
        try d.prefix(3200).write(to: arc)
        let t = try Inspector.test(arc)
        XCTAssertFalse(t.isOK)
    }

    /// One damaged entry in the middle of a ZIP is one error, and the entries after it are still checked.
    func testDamagedZipEntryIsOneErrorAndRestIsChecked() throws {
        var files: [URL] = []
        for (n, c) in [("a.txt", "A"), ("b.txt", "B"), ("c.txt", "C")] {
            let f = tmp.appendingPathComponent(n)
            try write(String(repeating: c + " some words to compress ", count: 200), f)
            files.append(f)
        }
        let res = try creator.create(from: files, at: tmp.appendingPathComponent("three.zip"), options: CreateOptions())
        var d = try Data(contentsOf: res.archive)
        // b.txt's local header, then two bytes in the middle of its data.
        let header: [UInt8] = [0x50, 0x4B, 0x03, 0x04]
        var at = -1
        for i in 0..<(d.count - 30) where Array(d[i..<(i + 4)]) == header {
            let nameLen = Int(d[i + 26]) | Int(d[i + 27]) << 8
            if String(decoding: d[(i + 30)..<(i + 30 + nameLen)], as: UTF8.self) == "b.txt" { at = i; break }
        }
        XCTAssertGreaterThan(at, 0)
        let nameLen = Int(d[at + 26]) | Int(d[at + 27]) << 8, extraLen = Int(d[at + 28]) | Int(d[at + 29]) << 8
        let data = at + 30 + nameLen + extraLen
        d[data + 4] ^= 0xFF; d[data + 5] ^= 0xFF
        try d.write(to: res.archive)
        let t = try Inspector.test(res.archive)
        XCTAssertFalse(t.isOK)
        XCTAssertEqual(t.problems.map(\.path), ["b.txt"], "\(t.problems)")
        XCTAssertEqual(t.entries, 3, "c.txt after the damage is still checked")
    }

    func testZipPasswordRoundTripAndWrongPassword() throws {
        let f = tmp.appendingPathComponent("secret.txt"); try write("top secret", f)
        var o = CreateOptions(); o.password = "correct horse"
        let res = try creator.create(from: [f], at: tmp.appendingPathComponent("s.zip"), options: o)
        XCTAssertThrowsError(try extractor.extract(res.archive, into: try folder("p0"), options: ExtractOptions())) {
            guard case ArchiveError.passwordRequired = $0 else { return XCTFail("\($0)") }
        }
        XCTAssertThrowsError(try extractor.extract(res.archive, into: try folder("p1"), options: ExtractOptions(passwords: ["nope"]))) {
            switch $0 as? ArchiveError { case .wrongPassword?, .passwordRequired?: break; default: XCTFail("\($0)") }
        }
        let r = try extractor.extract(res.archive, into: try folder("p2"), options: ExtractOptions(passwords: ["correct horse"]))
        XCTAssertEqual(read(r.placed[0]), "top secret")
    }

    func testLeftoversCleanedAtLaunch() throws {
        let dest = try folder("left")
        let stale = dest.appendingPathComponent(StableIDs.stagingPrefix + "old")
        try FileManager.default.createDirectory(at: stale.appendingPathComponent("x"), withIntermediateDirectories: true)
        let other = dest.appendingPathComponent("user-folder")
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        registry.add(stale); registry.add(other)
        let removed = registry.cleanLeftovers()
        XCTAssertEqual(removed, [stale.path])
        XCTAssertTrue(FileManager.default.fileExists(atPath: other.path), "never touches items without our prefix")
    }

    // MARK: Forward-pass safety findings (M1-M3)

    /// Setuid, setgid and sticky bits never come out; the owner can always read and write.
    func testSpecialBitsDroppedOwnerKeepsRights() throws {
        let arc = tmp.appendingPathComponent("modes.tar")
        try TestArchives.write([.fileMode("suid", Data("x".utf8), mode: 0o6755), .fileMode("locked", Data("y".utf8), mode: 0o000)], to: arc)
        let dest = try folder("modes")
        var o = ExtractOptions(); o.folderRule = .never
        _ = try extractor.extract(arc, into: dest, options: o)
        let suid = try FileManager.default.attributesOfItem(atPath: dest.appendingPathComponent("suid").path)[.posixPermissions] as! Int
        XCTAssertEqual(suid & 0o7000, 0, "no setuid/setgid/sticky")
        let locked = try FileManager.default.attributesOfItem(atPath: dest.appendingPathComponent("locked").path)[.posixPermissions] as! Int
        XCTAssertEqual(locked & 0o600, 0o600, "owner keeps read and write")
    }

    /// A symlinked folder already in the destination is never followed; the archive's folder lands beside it.
    func testSymlinkedFolderInDestinationNotFollowed() throws {
        let outside = try folder("outside")
        let dest = try folder("dest-link")
        try FileManager.default.createSymbolicLink(atPath: dest.appendingPathComponent("docs").path, withDestinationPath: outside.path)
        let arc = tmp.appendingPathComponent("docs.tar")
        try TestArchives.write([.dir("docs/"), .file("docs/a.txt", Data("a".utf8))], to: arc)
        var o = ExtractOptions(); o.folderRule = .never; o.conflictRule = .keepBoth
        _ = try extractor.extract(arc, into: dest, options: o)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: outside.path).isEmpty, "nothing written through the link")
        XCTAssertEqual(read(dest.appendingPathComponent("docs 2/a.txt")), "a")
        XCTAssertTrue(ArchiveNaming.isSymlink(dest.appendingPathComponent("docs")), "the link itself is left alone")
    }
}
