import XCTest
@testable import ArchiverCore

/// M2: clash rules, update modes, path mode, filters, names and keep-expanding.
final class ExtractRulesTests: XCTestCase {
    var tmp: URL!
    var extractor: Extractor!
    var trashed: [String] = []

    override func setUpWithError() throws {
        tmp = FileManager.default.temporaryDirectory.appendingPathComponent("archiver-rules-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        let trashFolder = tmp.appendingPathComponent("trash")
        try FileManager.default.createDirectory(at: trashFolder, withIntermediateDirectories: true)
        trashed = []
        extractor = Extractor(staging: StagingRegistry(folder: tmp.appendingPathComponent("support"))) { [unowned self] u in
            self.trashed.append(u.lastPathComponent)
            try FileManager.default.moveItem(at: u, to: trashFolder.appendingPathComponent(UUID().uuidString))
        }
    }
    override func tearDownWithError() throws { Extractor.removeTree(tmp, fm: .default) }

    func dir(_ n: String) throws -> URL {
        let u = tmp.appendingPathComponent(n, isDirectory: true)
        try FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
        return u
    }
    func put(_ text: String, _ u: URL, date: Date? = nil) throws {
        try FileManager.default.createDirectory(at: u.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: u)
        if let date { try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: u.path) }
    }
    func read(_ u: URL) -> String? { (try? Data(contentsOf: u)).flatMap { String(data: $0, encoding: .utf8) } }
    func arc(_ name: String, _ entries: [TestArchives.Entry], kind: TestArchives.Kind = .tar) throws -> URL {
        let u = tmp.appendingPathComponent(name); try TestArchives.write(entries, kind: kind, to: u); return u
    }
    func opts(_ f: (inout ExtractOptions) -> Void) -> ExtractOptions { var o = ExtractOptions(); o.folderRule = .never; f(&o); return o }

    func testMergeFoldersWithFileRules() throws {
        let dest = try dir("merge")
        try put("old a", dest.appendingPathComponent("docs/a.txt"))
        try put("mine", dest.appendingPathComponent("docs/keep.txt"))
        let a = try arc("docs.tar", [.dir("docs/"), .file("docs/a.txt", Data("new a".utf8)), .file("docs/b.txt", Data("b".utf8))])
        let r = try extractor.extract(a, into: dest, options: opts { $0.folderConflictRule = .merge; $0.conflictRule = .replace })
        XCTAssertEqual(read(dest.appendingPathComponent("docs/a.txt")), "new a")
        XCTAssertEqual(read(dest.appendingPathComponent("docs/b.txt")), "b")
        XCTAssertEqual(read(dest.appendingPathComponent("docs/keep.txt")), "mine", "merge never removes other files")
        XCTAssertEqual(trashed, ["a.txt"])
        XCTAssertTrue(r.conflicts.contains { $0.path == "docs" && $0.action == .merged })
        XCTAssertTrue(r.conflicts.contains { $0.path == "docs/a.txt" && $0.action == .replaced })
    }

    func testRenameExistingAndSkip() throws {
        let dest = try dir("rename")
        try put("old", dest.appendingPathComponent("x.txt"))
        let a = try arc("x.tar", [.file("x.txt", Data("new".utf8))])
        _ = try extractor.extract(a, into: dest, options: opts { $0.conflictRule = .renameExisting })
        XCTAssertEqual(read(dest.appendingPathComponent("x.txt")), "new")
        XCTAssertEqual(read(dest.appendingPathComponent("x 2.txt")), "old")
        let r = try extractor.extract(a, into: dest, options: opts { $0.conflictRule = .skip })
        XCTAssertTrue(r.placed.isEmpty)
        XCTAssertEqual(r.conflicts.first?.action, .skipped)
    }

    func testAskWithApplyToAll() throws {
        let dest = try dir("ask")
        for n in ["1", "2", "3"] { try put("old", dest.appendingPathComponent("f\(n).txt")) }
        let a = try arc("f.tar", ["1", "2", "3"].map { .file("f\($0).txt", Data("new".utf8)) })
        var q = ExtractQuestions(); var asked = 0
        q.onConflict = { _ in asked += 1; return (.replace, true) }
        _ = try extractor.extract(a, into: dest, options: opts { $0.conflictRule = .ask }, ask: q)
        XCTAssertEqual(asked, 1, "apply to all asks once")
        XCTAssertEqual(read(dest.appendingPathComponent("f3.txt")), "new")
        q.onConflict = { _ in (.stop, false) }
        XCTAssertThrowsError(try extractor.extract(a, into: dest, options: opts { $0.conflictRule = .ask }, ask: q))
        XCTAssertFalse(try FileManager.default.contentsOfDirectory(atPath: dest.path).contains { $0.hasPrefix(".archiver") })
    }

    func testUpdateModes() throws {
        let dest = try dir("update")
        let past = Date(timeIntervalSince1970: 1_600_000_000), future = Date(timeIntervalSince1970: 1_800_000_000)
        try put("older", dest.appendingPathComponent("old.txt"), date: past)      // archive entries: 1_700_000_000
        try put("newer", dest.appendingPathComponent("new.txt"), date: future)
        let a = try arc("u.tar", [.file("old.txt", Data("A".utf8)), .file("new.txt", Data("B".utf8)), .file("added.txt", Data("C".utf8))])
        _ = try extractor.extract(a, into: dest, options: opts { $0.updateMode = .freshen })
        XCTAssertEqual(read(dest.appendingPathComponent("old.txt")), "A", "freshen refreshes older files")
        XCTAssertEqual(read(dest.appendingPathComponent("new.txt")), "newer", "never replaces a newer file")
        XCTAssertNil(read(dest.appendingPathComponent("added.txt")), "freshen adds nothing")
        _ = try extractor.extract(a, into: dest, options: opts { $0.updateMode = .newer })
        XCTAssertEqual(read(dest.appendingPathComponent("added.txt")), "C", "update adds new files")
        XCTAssertEqual(read(dest.appendingPathComponent("new.txt")), "newer")
    }

    func testFlatModeAndFilters() throws {
        let a = try arc("deep.tar", [.dir("a/"), .file("a/x.txt", Data("1".utf8)), .file("b/x.txt", Data("2".utf8)),
                                     .file("a/.DS_Store", Data()), .file("__MACOSX/._x.txt", Data()), .file("a/skip.log", Data("l".utf8)),
                                     .dir("empty/")])
        let flat = try dir("flat")
        let r = try extractor.extract(a, into: flat, options: opts { $0.flat = true; $0.skipJunk = true; $0.excludeMasks = ["*.log"] })
        let names = try FileManager.default.contentsOfDirectory(atPath: flat.path).sorted()
        XCTAssertEqual(names, ["x 2.txt", "x.txt"], "flat, junk and masks: \(names)")
        XCTAssertTrue(r.notes.contains { if case .renamed = $0.kind { return true }; return false })
        let tidy = try dir("tidy")
        _ = try extractor.extract(a, into: tidy, options: opts { $0.skipEmptyFolders = true })
        XCTAssertFalse(FileManager.default.fileExists(atPath: tidy.appendingPathComponent("empty").path))
    }

    func testSelectionStripPrefixAndFolderName() throws {
        let a = try arc("sel.tar", [.file("top/sub/a.txt", Data("a".utf8)), .file("top/sub/b.txt", Data("b".utf8)), .file("top/c.txt", Data("c".utf8))])
        let d = try dir("sel")
        _ = try extractor.extract(a, into: d, options: opts { $0.only = ["top/sub/a.txt"]; $0.stripPrefix = "top/sub" })
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: d.path), ["a.txt"])
        let d2 = try dir("named")
        let r = try extractor.extract(a, into: d2, options: opts { $0.folderRule = .always; $0.folderName = "My Files" })
        XCTAssertEqual(r.placed.map(\.lastPathComponent), ["My Files"])
    }

    func testNormalisation() throws {
        let nfd = "Cafe\u{301}.txt"
        let a = try arc("n.tar", [.file(nfd, Data("x".utf8))])
        let d = try dir("nfc")
        _ = try extractor.extract(a, into: d, options: opts { $0.normalization = .nfc })
        XCTAssertEqual(rawNames(d), [Array("Caf\u{e9}.txt".utf8)], "NFC on disk")
        let k = try dir("keep")
        _ = try extractor.extract(a, into: k, options: opts { $0.normalization = .keep })
        XCTAssertEqual(rawNames(k), [Array(nfd.utf8)], "kept as stored")
    }

    /// Names exactly as the file system stores them (Foundation may change their Unicode form).
    func rawNames(_ u: URL) -> [[UInt8]] {
        guard let dp = opendir(u.path) else { return [] }
        defer { closedir(dp) }
        var out: [[UInt8]] = []
        while let ent = readdir(dp) {
            let name = withUnsafeBytes(of: ent.pointee.d_name) { Array($0.prefix(Int(ent.pointee.d_namlen))) }
            if name != Array(".".utf8) && name != Array("..".utf8) { out.append(name) }
        }
        return out
    }

    func testKeepExpanding() throws {
        let inner = try arc("inner.tar.gz", [.file("deep.txt", Data("deep".utf8))], kind: .tarGz)
        let outer = tmp.appendingPathComponent("outer.zip")
        try TestArchives.write([.file("inner.tar.gz", try Data(contentsOf: inner))], kind: .zip, to: outer)
        let d = try dir("expand")
        let r = try extractor.extract(outer, into: d, options: opts { $0.keepExpanding = true })
        XCTAssertEqual(read(d.appendingPathComponent("deep.txt")), "deep")
        XCTAssertFalse(FileManager.default.fileExists(atPath: d.appendingPathComponent("inner.tar.gz").path), "inner archive removed")
        XCTAssertEqual(r.placed.map(\.lastPathComponent), ["deep.txt"])
    }

    func testOldZipNamesDecoded() throws {
        // "日本.txt" in Shift JIS, stored without the UTF-8 flag.
        let sjis = Data([0x93, 0xFA, 0x96, 0x7B, 0x2E, 0x74, 0x78, 0x74])
        let g = NameEncoding.guess([sjis], languages: ["en"])
        XCTAssertEqual(g.best.id, "shiftjis")
        let cyr = "Отчёт".data(using: String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.dosRussian.rawValue))))!
        XCTAssertEqual(NameEncoding.guess([cyr], languages: ["ru"]).best.id, "cp866")
        let a = tmp.appendingPathComponent("old.zip")
        try TestArchives.write([.rawName(sjis, Data("x".utf8))], kind: .zip, to: a)
        XCTAssertEqual(try Inspector.rawNames(a), [sjis])
        let d = try dir("sjis")
        let r = try extractor.extract(a, into: d, options: opts { $0.nameEncoding = NameEncoding.candidate(id: "shiftjis") })
        XCTAssertEqual(r.placed.first?.lastPathComponent, "日本.txt")
    }

    func testDamagedEntryRemovedUnlessKept() throws {
        let good = try arc("ok.tar.gz", [.file("a.txt", Data(repeating: 65, count: 200_000)), .file("b.txt", Data("b".utf8))], kind: .tarGz)
        var bytes = try Data(contentsOf: good)
        bytes = bytes.prefix(bytes.count / 2)            // cut off: the end is missing
        let cut = tmp.appendingPathComponent("cut.tar.gz"); try bytes.write(to: cut)
        let d = try dir("cut")
        let r = try? extractor.extract(cut, into: d, options: opts { _ in })
        if let r { XCTAssertFalse(r.problems.isEmpty) }
        XCTAssertFalse(try FileManager.default.contentsOfDirectory(atPath: d.path).contains { $0.hasPrefix(".archiver") })
    }
}
