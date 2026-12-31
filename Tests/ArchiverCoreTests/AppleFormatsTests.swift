import XCTest
@testable import ArchiverCore

/// M8: Apple Archive (.aar, .yaa), Apple Encrypted Archive (.aea) and disk images (.dmg) opened like any archive
/// (G-A2.6, G-A2.7). Disk images are only mounted when ARCHIVER_MOUNT_TESTS=1: a normal test run never mounts.
final class AppleFormatsTests: XCTestCase {
    var tmp: URL!
    var src: URL!

    override func setUpWithError() throws {
        tmp = FileManager.default.temporaryDirectory.appendingPathComponent("archiver-apple-" + UUID().uuidString)
        src = tmp.appendingPathComponent("Box", isDirectory: true)
        try FileManager.default.createDirectory(at: src.appendingPathComponent("sub"), withIntermediateDirectories: true)
        try Data("hello\n".utf8).write(to: src.appendingPathComponent("a.txt"))
        try Data((0..<300_000).map { UInt8(truncatingIfNeeded: $0 &* 7 &+ $0 >> 9) }).write(to: src.appendingPathComponent("sub/b.bin"))
        try FileManager.default.createSymbolicLink(atPath: src.appendingPathComponent("link").path, withDestinationPath: "a.txt")
    }
    override func tearDownWithError() throws {
        Extractor.removeTree(tmp, fm: .default)
    }

    func aa(_ name: String, _ extra: [String] = []) throws -> URL {
        let out = tmp.appendingPathComponent(name)
        try Creator.run("/usr/bin/aa", ["archive", "-d", src.path, "-o", out.path] + extra, cancel: CancelToken())
        return out
    }

    func checkExtracted(_ archive: URL, passwords: [String] = []) throws {
        let x = tmp.appendingPathComponent("x-" + UUID().uuidString, isDirectory: true)
        var o = ExtractOptions(passwords: passwords)
        o.folderRule = .never
        _ = try Extractor(staging: StagingRegistry(folder: tmp.appendingPathComponent("support")), trash: { _ in })
            .extract(archive, into: x, options: o)
        XCTAssertEqual(try Data(contentsOf: x.appendingPathComponent("sub/b.bin")), try Data(contentsOf: src.appendingPathComponent("sub/b.bin")))
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: x.appendingPathComponent("link").path), "a.txt")
    }

    func testAppleArchive() throws {
        for (name, extra) in [("t.aar", []), ("raw.aar", ["-a", "raw"]), ("t.yaa", ["-a", "lzma"])] {
            let u = try aa(name, extra)
            XCTAssertTrue(Inspector.isArchive(u))
            let (info, items) = try Inspector.list(u)
            XCTAssertEqual(info.formatName, "Apple Archive")
            XCTAssertEqual(Set(items.map(\.path)), ["a.txt", "link", "sub/", "sub/b.bin"], name)
            XCTAssertEqual(items.first { $0.path == "sub/b.bin" }?.size, 300_000)
            XCTAssertEqual(items.first { $0.path == "link" }?.kind, .symlink)
            let t = try Inspector.test(u)
            XCTAssertTrue(t.isOK)
            XCTAssertGreaterThan(t.unverifiable, 0, "plain Apple Archives carry no checksums")
            try checkExtracted(u)
        }
        // Cut short: damaged, not a crash.
        let whole = try Data(contentsOf: tmp.appendingPathComponent("raw.aar"))
        let cut = tmp.appendingPathComponent("cut.aar")
        try whole.prefix(whole.count / 2).write(to: cut)
        XCTAssertFalse((try? Inspector.test(cut))?.isOK ?? false)
    }

    func testAppleEncryptedArchive() throws {
        let plain = try aa("p.aar")
        let e = tmp.appendingPathComponent("Box.aea")
        let pw = "twenty-characters-ok"
        try AppleEncrypted.encrypt(plain, to: e, password: pw)
        XCTAssertThrowsError(try Inspector.list(e)) { XCTAssertEqual($0 as? ArchiveError, .passwordRequired(name: "Box.aea")) }
        XCTAssertThrowsError(try Inspector.list(e, passwords: ["wrong-but-long-enough-pw"])) {
            XCTAssertEqual($0 as? ArchiveError, .wrongPassword(name: "Box.aea"))
        }
        let (info, items) = try Inspector.list(e, passwords: ["wrong-but-long-enough-pw", pw])
        XCTAssertEqual(info.formatName, "Apple Encrypted Archive")
        XCTAssertTrue(info.hasEncryptedEntries)
        XCTAssertEqual(items.count, 4)
        let t = try Inspector.test(e, passwords: [pw])
        XCTAssertTrue(t.isOK)
        XCTAssertEqual(t.unverifiable, 0, ".aea checks what it decrypts")
        try checkExtracted(e, passwords: [pw])
        XCTAssertEqual(ArchiveNaming.baseName(of: e), "Box")
    }

    func testDiskImagesByNameOnly() throws {
        let d = tmp.appendingPathComponent("Setup.dmg")
        try Data("not really".utf8).write(to: d)
        XCTAssertTrue(DiskImages.isDiskImage(d))
        XCTAssertTrue(Inspector.isArchive(d))   // by name: nothing is mounted to tell
        XCTAssertEqual(DiskImages.mountedCount, 0)
        DiskImages.mountingAllowed = false
        defer { DiskImages.mountingAllowed = true }
        XCTAssertThrowsError(try Inspector.list(d)) { e in
            guard case ArchiveError.unsupported = e else { return XCTFail("\(e)") }
        }
    }

    /// Mounts real images: run with ARCHIVER_MOUNT_TESTS=1 only.
    func testDiskImageMounted() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["ARCHIVER_MOUNT_TESTS"] == "1", "mounts disk images")
        DiskImages.linger = 0.2
        let d = tmp.appendingPathComponent("Box.dmg")
        try Creator.run("/usr/bin/hdiutil", ["create", "-quiet", "-fs", "HFS+", "-format", "UDZO", "-volname", "Box", "-srcfolder", src.path, d.path], cancel: CancelToken())
        let (info, items) = try Inspector.list(d)
        XCTAssertEqual(info.formatName, "Disk Image")
        XCTAssertTrue(items.contains { $0.path == "sub/b.bin" && $0.size == 300_000 })
        XCTAssertFalse(items.contains { $0.path.hasPrefix(".fseventsd") })
        XCTAssertTrue(try Inspector.test(d).isOK)
        try checkExtracted(d)

        let enc = tmp.appendingPathComponent("Locked.dmg")
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil")
        p.arguments = ["create", "-quiet", "-fs", "HFS+", "-format", "UDZO", "-encryption", "AES-128", "-stdinpass", "-srcfolder", src.path, enc.path]
        let input = Pipe(); p.standardInput = input
        try p.run(); input.fileHandleForWriting.write(Data("disk-pw".utf8)); try input.fileHandleForWriting.close(); p.waitUntilExit()
        XCTAssertThrowsError(try Inspector.list(enc)) { XCTAssertEqual($0 as? ArchiveError, .passwordRequired(name: "Locked.dmg")) }
        XCTAssertThrowsError(try Inspector.list(enc, passwords: ["nope"])) { XCTAssertEqual($0 as? ArchiveError, .wrongPassword(name: "Locked.dmg")) }
        XCTAssertEqual(try Inspector.list(enc, passwords: ["disk-pw"]).1.count, items.count)
        Thread.sleep(forTimeInterval: 1.5)
        XCTAssertEqual(DiskImages.mountedCount, 0, "unused mounts are detached")
        DiskImages.linger = 30
    }
}
