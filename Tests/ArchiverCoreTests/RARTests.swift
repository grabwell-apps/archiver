import XCTest
@testable import ArchiverCore

/// M8 part 3: RAR through the unRAR library (D2), with libarchive's own sample RAR files. RAR 4 and 5, split sets
/// opened from any part, a missing part, passwords on data and on names, and "Free software only".
final class RARTests: XCTestCase {
    var tmp: URL!
    var extractor: Extractor!
    var staging: StagingRegistry!

    override func setUpWithError() throws {
        tmp = FileManager.default.temporaryDirectory.appendingPathComponent("archiver-rar-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        staging = StagingRegistry(folder: tmp.appendingPathComponent("support"))
        extractor = Extractor(staging: staging, trash: { _ in })
        let src = try XCTUnwrap(Bundle.module.url(forResource: "Fixtures", withExtension: nil)).appendingPathComponent("rar")
        for n in try FileManager.default.contentsOfDirectory(atPath: src.path) where n.hasSuffix(".rar") {
            try FileManager.default.copyItem(at: src.appendingPathComponent(n), to: tmp.appendingPathComponent(n.replacingOccurrences(of: "test_read_format_", with: "")))
        }
        UnRAR.allowed = true
    }
    override func tearDownWithError() throws {
        UnRAR.allowed = true
        UnRAR.dictionaryLimit = 0
        UnRAR.sessionAllowance = 0
        Extractor.removeTree(tmp, fm: .default)
    }

    func u(_ n: String) -> URL { tmp.appendingPathComponent(n) }

    func extract(_ n: String, passwords: [String] = [], only: [String]? = nil) throws -> (URL, ExtractResult) {
        let x = tmp.appendingPathComponent("x-" + UUID().uuidString, isDirectory: true)
        var o = ExtractOptions(passwords: passwords)
        o.only = only
        o.folderRule = .never
        let r = try extractor.extract(u(n), into: x, options: o)
        return (x, r)
    }

    func testLibraryIsThere() {
        XCTAssertTrue(UnRAR.isInstalled)
        XCTAssertEqual(UnRAR.version, "7.30")
        XCTAssertTrue(UnRAR.isRAR(u("rar.rar")))
        XCTAssertTrue(UnRAR.isRAR(u("rar5_compressed.rar")))
        XCTAssertFalse(UnRAR.isRAR(u("rar5_multiarchive.part01.rar").deletingLastPathComponent()))
    }

    func testRAR4() throws {
        let (info, items) = try Inspector.list(u("rar.rar"))
        XCTAssertEqual(info.formatName, "RAR")
        let t = try XCTUnwrap(items.first { $0.path == "test.txt" })
        XCTAssertEqual(t.size, 20)
        XCTAssertEqual(items.first { $0.path == "testlink" }?.kind, .symlink)
        XCTAssertTrue(try Inspector.test(u("rar.rar")).isOK)
        let (x, _) = try extract("rar.rar")
        XCTAssertEqual(try String(contentsOf: x.appendingPathComponent("test.txt"), encoding: .utf8), "test text document\r\n")
    }

    func testRAR5() throws {
        let (info, items) = try Inspector.list(u("rar5_compressed.rar"))
        XCTAssertEqual(info.formatName, "RAR5")
        XCTAssertEqual(items.map(\.path), ["test.bin"])
        let (x, _) = try extract("rar5_compressed.rar")
        let d = try Data(contentsOf: x.appendingPathComponent("test.bin"))
        XCTAssertEqual(d.count, 1200)
        // libarchive's generator: word k (1-based) is k*k - 3k + 1, at least 0, little-endian.
        d.withUnsafeBytes { b in
            for i in 0..<(1200 / 4) {
                let k = Int32(i + 1)
                XCTAssertEqual(Int32(littleEndian: b.loadUnaligned(fromByteOffset: i * 4, as: Int32.self)), max(0, k * k - 3 * k + 1))
            }
        }
        let links = try Inspector.list(u("rar5_symlink.rar")).1
        XCTAssertTrue(links.contains { $0.kind == .symlink })
    }

    func testSplitSetsFromAnyPart() throws {
        for part in ["rar5_multiarchive.part01.rar", "rar5_multiarchive.part05.rar"] {
            let items = try Inspector.list(u(part)).1
            XCTAssertEqual(items.map { ($0.path as NSString).lastPathComponent }, ["bsdcat_test", "bsdtar_test"], part)
        }
        let t = try Inspector.test(u("rar5_multiarchive.part03.rar"))
        XCTAssertTrue(t.isOK, "\(t.problems)")
        XCTAssertEqual(t.entries, 2)
        XCTAssertTrue(try Inspector.test(u("rar_multivolume.part0002.rar")).isOK)
        XCTAssertEqual(VolumeSet.totalSize(of: u("rar5_multiarchive.part02.rar")), 15360 * 7 + 9208)

        // A missing part is named.
        try FileManager.default.removeItem(at: u("rar5_multiarchive.part05.rar"))
        do {
            let t = try Inspector.test(u("rar5_multiarchive.part01.rar"))
            XCTAssertFalse(t.isOK)
            XCTAssertTrue(t.problems.contains { $0.message.contains("part05") }, "\(t.problems)")
        } catch let e as ArchiveError {
            guard case .missingPart(_, let part, _) = e else { return XCTFail("\(e)") }
            XCTAssertTrue(part.contains("part05"))
        }
    }

    func testPasswords() throws {
        // RAR 4, names visible: a.txt and c.txt open, b.txt needs "password", d.txt "password2".
        let names = try Inspector.list(u("rar4_encrypted.rar")).1.map(\.path).sorted()
        XCTAssertEqual(names, ["a.txt", "b.txt", "c.txt", "d.txt"])
        XCTAssertThrowsError(try extract("rar4_encrypted.rar", only: ["b.txt"])) { e in
            guard case ArchiveError.passwordRequired = e else { return XCTFail("\(e)") }
        }
        let (x, _) = try extract("rar4_encrypted.rar", passwords: ["password"], only: ["b.txt"])
        XCTAssertEqual(try String(contentsOf: x.appendingPathComponent("b.txt"), encoding: .utf8), "This is from b.txt")
        XCTAssertEqual(try Inspector.checkPassword(u("rar4_encrypted.rar"), password: "password"), .correct)

        // RAR 5 with hidden names: nothing lists without the password, a wrong one is told apart.
        XCTAssertThrowsError(try Inspector.list(u("rar5_encrypted_filenames.rar"))) { e in
            guard case ArchiveError.passwordRequired = e else { return XCTFail("\(e)") }
        }
        XCTAssertThrowsError(try Inspector.list(u("rar5_encrypted_filenames.rar"), passwords: ["nope"])) { e in
            guard case ArchiveError.wrongPassword = e else { return XCTFail("\(e)") }
        }
        let listed = try Inspector.list(u("rar5_encrypted_filenames.rar"), passwords: ["password"]).1.map(\.path).sorted()
        XCTAssertEqual(listed, ["a.txt", "b.txt", "c.txt", "d.txt"])
        let (y, _) = try extract("rar5_encrypted_filenames.rar", passwords: ["password"])
        XCTAssertEqual(try String(contentsOf: y.appendingPathComponent("c.txt"), encoding: .utf8), "This is from c.txt")
        XCTAssertTrue(try Inspector.test(u("rar5_encrypted_filenames.rar"), passwords: ["password"]).isOK)

        // RAR 5 data: a wrong password is told apart from damage.
        XCTAssertThrowsError(try extract("rar5_encrypted.rar", passwords: ["nope"], only: ["b.txt"])) { e in
            guard case ArchiveError.wrongPassword = e else { return XCTFail("\(e)") }
        }
    }

    func testFreeSoftwareOnlyFallsBackToLibarchive() throws {
        UnRAR.allowed = false
        XCTAssertFalse(UnRAR.isAvailable)
        // libarchive still opens plain RAR…
        XCTAssertEqual(try Inspector.list(u("rar.rar")).1.first { $0.path == "test.txt" }?.size, 20)
        // …but not hidden names.
        XCTAssertThrowsError(try Inspector.list(u("rar5_encrypted_filenames.rar"), passwords: ["password"]))
        UnRAR.allowed = true
        XCTAssertNoThrow(try Inspector.list(u("rar5_encrypted_filenames.rar"), passwords: ["password"]))
    }

    /// G-A9.39: an entry whose dictionary is over the limit asks first; Stop stops, Allow raises the limit for the
    /// session. Places that can't ask say where the limit is set.
    func testMemoryLimitAsks() throws {
        UnRAR.dictionaryLimit = 1   // 1 byte: every compressed entry is over it
        XCTAssertEqual(UnRAR.effectiveLimit, 1)
        var asked: [LimitKind] = []
        let x = tmp.appendingPathComponent("m1", isDirectory: true)
        XCTAssertThrowsError(try extractor.extract(u("rar5_compressed.rar"), into: x, options: ExtractOptions(),
                                                   onLimit: { asked.append($0); return false })) { e in
            guard case ArchiveError.limitReached(.memory(let name, let needed)) = e else { return XCTFail("\(e)") }
            XCTAssertEqual(name, "test.bin")
            XCTAssertGreaterThan(needed, 1)
            XCTAssertTrue((e as! ArchiveError).message.contains("Settings › Advanced"))
        }
        XCTAssertEqual(asked.count, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: x.appendingPathComponent("test.bin").path))

        // Testing can't ask: it says why.
        let t = try Inspector.test(u("rar5_compressed.rar"))
        XCTAssertFalse(t.isOK)

        let y = tmp.appendingPathComponent("m2", isDirectory: true)
        _ = try extractor.extract(u("rar5_compressed.rar"), into: y, options: ExtractOptions(), onLimit: { _ in true })
        XCTAssertTrue(FileManager.default.fileExists(atPath: y.appendingPathComponent("rar5_compressed/test.bin").path)
                      || FileManager.default.fileExists(atPath: y.appendingPathComponent("test.bin").path))
        XCTAssertGreaterThan(UnRAR.sessionAllowance, 1)
        // Allowed for the rest of the session: no second question.
        XCTAssertTrue(try Inspector.test(u("rar5_compressed.rar")).isOK)

        // Automatic: half the memory, at most 4 GB.
        UnRAR.dictionaryLimit = 0; UnRAR.sessionAllowance = 0
        XCTAssertEqual(UnRAR.effectiveLimit, min(4 << 30, ProcessInfo.processInfo.physicalMemory / 2))
        var s = Settings(); s.memoryLimitMB = 512; s.freeSoftwareOnly = true
        s.applyToEngines()
        XCTAssertEqual(UnRAR.dictionaryLimit, 512 << 20)
        XCTAssertFalse(UnRAR.isAvailable)
        Settings().applyToEngines()
        XCTAssertTrue(UnRAR.isAvailable)
        XCTAssertEqual(UnRAR.dictionaryLimit, 0)
    }

    /// G-A6.13: recovery volumes are found by the set's name.
    func testRecoveryVolumesAreFound() throws {
        for n in ["rar5_multiarchive.part1.rev", "rar5_multiarchive.part2.rev", "other.rev"] {
            FileManager.default.createFile(atPath: u(n).path, contents: Data())
        }
        XCTAssertEqual(UnRAR.recoveryVolumes(for: u("rar5_multiarchive.part03.rar")).map(\.lastPathComponent),
                       ["rar5_multiarchive.part1.rev", "rar5_multiarchive.part2.rev"])
        XCTAssertTrue(UnRAR.recoveryVolumes(for: u("rar.rar")).isEmpty)
    }
}
