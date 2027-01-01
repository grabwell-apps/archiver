import XCTest
@testable import ArchiverCore

/// M6: changing archives in place: which can be changed, delete/rename/move/add/new, comments, encryption, undo,
/// names, cleaning, and that a failure leaves the original untouched.
final class EditTests: XCTestCase {
    var tmp: URL!
    var creator: Creator!
    var staging: StagingRegistry!

    override func setUpWithError() throws {
        tmp = FileManager.default.temporaryDirectory.appendingPathComponent("archiver-edit-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        staging = StagingRegistry(folder: tmp.appendingPathComponent("support"))
        creator = Creator(staging: staging, trash: { _ in })
    }
    override func tearDownWithError() throws { Extractor.removeTree(tmp, fm: .default) }

    func file(_ name: String, _ text: String) throws -> URL {
        let u = tmp.appendingPathComponent("disk/" + name)
        try FileManager.default.createDirectory(at: u.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: u)
        return u
    }

    func sample(_ kind: TestArchives.Kind, name: String? = nil) throws -> URL {
        let ext: String
        switch kind { case .zip: ext = "zip"; case .tar: ext = "tar"; case .tarGz: ext = "tar.gz"; case .sevenZip: ext = "7z" }
        let u = tmp.appendingPathComponent(name ?? "s." + ext)
        try TestArchives.write([
            .dir("docs/"),
            .file("docs/a.txt", Data("alpha".utf8)),
            .file("docs/b.txt", Data("bravo".utf8)),
            .file("docs/sub/c.txt", Data("charlie".utf8)),
            .file("top.txt", Data("top".utf8)),
            .file("__MACOSX/docs/._a.txt", Data("meta".utf8)),
        ], kind: kind, to: u)
        return u
    }

    func names(_ u: URL, password: String? = nil) throws -> Set<String> {
        Set(try Inspector.list(u, passwords: password.map { [$0] } ?? []).1.map { $0.path.hasSuffix("/") ? String($0.path.dropLast()) : $0.path })
    }

    func text(_ u: URL, _ path: String, password: String? = nil) throws -> String? {
        let cache = EntryCache(folder: tmp.appendingPathComponent("cache-" + UUID().uuidString), staging: staging)
        let got = try cache.take([path], from: u, passwords: password.map { [$0] } ?? [])
        return got.urls.first.flatMap { try? String(contentsOf: $0, encoding: .utf8) }
    }

    func testWhichArchivesCanBeChanged() throws {
        XCTAssertEqual(ArchiveEditor.editability(of: try sample(.zip)), .writable(.zip, encrypted: false))
        XCTAssertEqual(ArchiveEditor.editability(of: try sample(.tarGz)), .writable(.tarGz, encrypted: false))
        XCTAssertEqual(ArchiveEditor.editability(of: try sample(.tar)), .writable(.tar, encrypted: false))
        XCTAssertEqual(ArchiveEditor.editability(of: try sample(.sevenZip)), .writable(.sevenZip, encrypted: false))
        let split = try sample(.zip, name: "s.zip.001")
        XCTAssertEqual(ArchiveEditor.editability(of: split).reason, "Split archives can't be changed.")
        // A single compressed file.
        var o = CreateOptions(); o.format = .gz
        let gz = try creator.create(from: [try file("one.txt", "1")], at: tmp.appendingPathComponent("one.txt.gz"), options: o).archive
        XCTAssertFalse(ArchiveEditor.editability(of: gz).isWritable)
        // No permission, and Finder's Locked.
        let ro = try sample(.zip, name: "ro.zip")
        chmod(ro.path, 0o444)
        XCTAssertTrue(ArchiveEditor.editability(of: ro).reason?.contains("permission") == true)
        chmod(ro.path, 0o644)
        chflags(ro.path, UInt32(UF_IMMUTABLE))
        XCTAssertTrue(ArchiveEditor.editability(of: ro).reason?.contains("locked") == true)
        chflags(ro.path, 0)
        // A password-protected ZIP can be changed, with its password.
        var p = CreateOptions(); p.password = "pw"
        let enc = try creator.create(from: [try file("s.txt", "secret")], at: tmp.appendingPathComponent("enc.zip"), options: p).archive
        XCTAssertEqual(ArchiveEditor.editability(of: enc), .writable(.zip, encrypted: true))
    }

    func testDeleteRenameMoveAddAndNewInEveryWritableFormat() throws {
        let newFile = try file("new.txt", "fresh")
        let folder = tmp.appendingPathComponent("disk/Folder")
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("inner"), withIntermediateDirectories: true)
        try Data("deep".utf8).write(to: folder.appendingPathComponent("inner/d.txt"))
        try Data().write(to: folder.appendingPathComponent(".DS_Store"))
        let edited = try file("edited/top.txt", "TOP 2")
        for kind in [TestArchives.Kind.zip, .tarGz, .sevenZip] {
            let u = try sample(kind)
            chmod(u.path, 0o600)
            let edit = ArchiveEdit([
                .delete("docs/b.txt"),
                .rename("docs/a.txt", to: "docs/alpha.txt"),
                .rename("docs/sub", to: "moved/sub"),
                .add(newFile, as: "docs/new.txt"),
                .add(folder, as: "Folder"),
                .newFolder("empty"),
                .newFile("blank.txt"),
                .replace("top.txt", with: edited),
            ])
            let r = try creator.edit(edit, archive: u)
            let n = try names(u)
            XCTAssertTrue(n.isSuperset(of: ["docs/alpha.txt", "moved/sub/c.txt", "docs/new.txt", "Folder/inner/d.txt", "empty", "blank.txt", "top.txt"]), "\(kind): \(n)")
            XCTAssertFalse(n.contains("docs/b.txt") || n.contains("docs/a.txt") || n.contains("docs/sub/c.txt"), "\(kind)")
            XCTAssertFalse(n.contains("Folder/.DS_Store"), "junk isn't added")
            if kind == .sevenZip {
                // libarchive folds AppleDouble entries into the file's metadata for ZIP and tar; 7z keeps them as names.
                XCTAssertTrue(n.contains("__MACOSX/docs/._alpha.txt") && !n.contains("__MACOSX/docs/._a.txt"), "the Mac companion follows its file: \(n.sorted())")
            }
            XCTAssertEqual(try text(u, "top.txt"), "TOP 2", "\(kind)")
            XCTAssertEqual(try text(u, "moved/sub/c.txt"), "charlie", "\(kind)")
            XCTAssertEqual(try text(u, "docs/new.txt"), "fresh", "\(kind)")
            XCTAssertEqual(r.entries, n.count, "\(kind)")
            var st = stat(); stat(u.path, &st)
            XCTAssertEqual(st.st_mode & 0o777, 0o600, "the archive keeps its permissions")
            XCTAssertTrue(try Inspector.test(u).isOK)
        }
        let left = try FileManager.default.contentsOfDirectory(atPath: tmp.path).filter { $0.hasPrefix(StableIDs.partialPrefix) }
        XCTAssertEqual(left, [], "no partial files left")
    }

    func testCommentIsKeptChangedAndRemoved() throws {
        var o = CreateOptions(); o.comment = "first"
        let u = try creator.create(from: [try file("x.txt", "x")], at: tmp.appendingPathComponent("c.zip"), options: o).archive
        _ = try creator.edit(ArchiveEdit([.newFolder("n")]), archive: u)
        XCTAssertEqual(ZipComment.read(u), "first", "a change keeps the comment")
        _ = try creator.edit(ArchiveEdit(comment: "second ✓"), archive: u)
        XCTAssertEqual(ZipComment.read(u), "second ✓")
        XCTAssertTrue(try Inspector.test(u).isOK)
        _ = try creator.edit(ArchiveEdit(comment: ""), archive: u)
        XCTAssertEqual(ZipComment.read(u), "")
        _ = try creator.edit(ArchiveEdit([.delete("n")], comment: "third"), archive: u)
        XCTAssertEqual(ZipComment.read(u), "third")
        XCTAssertEqual(try names(u), ["x.txt"])
    }

    func testEncryptedZipNeedsItsPasswordAndStaysEncrypted() throws {
        var o = CreateOptions(); o.password = "pw"
        let u = try creator.create(from: [try file("s.txt", "secret")], at: tmp.appendingPathComponent("e.zip"), options: o).archive
        XCTAssertThrowsError(try creator.edit(ArchiveEdit([.newFile("n.txt")]), archive: u)) { e in
            guard case ArchiveError.passwordRequired = e else { return XCTFail("\(e)") }
        }
        _ = try creator.edit(ArchiveEdit([.add(try file("more.txt", "more"), as: "more.txt")]), archive: u, password: "pw")
        let items = try Inspector.list(u).1
        XCTAssertTrue(items.filter { $0.kind == .file && $0.size ?? 0 > 0 }.allSatisfy(\.isEncrypted), "every file is encrypted")
        XCTAssertEqual(try text(u, "more.txt", password: "pw"), "more")
        XCTAssertTrue(try Inspector.test(u, passwords: ["pw"]).isOK)
    }

    func testStoredZipStaysStored() throws {
        var o = CreateOptions(); o.level = .store
        let u = try creator.create(from: [try file("a.txt", String(repeating: "a", count: 5000))], at: tmp.appendingPathComponent("st.zip"), options: o).archive
        _ = try creator.edit(ArchiveEdit([.add(try file("b.txt", String(repeating: "b", count: 5000)), as: "b.txt")]), archive: u)
        let methods = ZipDirectory.read(u)?.entries.filter { $0.size > 0 }.map(\.method)
        XCTAssertEqual(methods, [0, 0])
    }

    func testRefusedNamesCanBeDeleted() throws {
        let u = tmp.appendingPathComponent("evil.zip")
        try TestArchives.write([.file("ok.txt", Data("ok".utf8)), .file("../evil.txt", Data("x".utf8))], kind: .zip, to: u)
        let tree = try ArchiveListing.load(u)
        let evil = try XCTUnwrap(tree.root.children.first { $0.warning != nil })
        _ = try creator.edit(ArchiveEdit([.delete(evil.path)]), archive: u)
        XCTAssertEqual(try names(u), ["ok.txt"])
    }

    func testStopLeavesTheOriginalUntouched() throws {
        let u = try sample(.zip)
        let before = try Data(contentsOf: u)
        let stop = CancelToken(); stop.cancel()
        XCTAssertThrowsError(try creator.edit(ArchiveEdit([.delete("top.txt")]), archive: u, cancel: stop))
        XCTAssertEqual(try Data(contentsOf: u), before)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: tmp.path).filter { $0.hasPrefix(StableIDs.partialPrefix) }, [])
        // A read-only archive refuses with the reason.
        let rar = tmp.appendingPathComponent("v.part2.rar")
        try before.write(to: rar)
        XCTAssertThrowsError(try creator.edit(ArchiveEdit([.delete("top.txt")]), archive: rar)) { e in
            XCTAssertEqual((e as? ArchiveError)?.message.contains("Split"), true, "\(e)")
        }
    }

    func testUndoAndRedo() throws {
        let u = try sample(.zip)
        let history = EditHistory(folder: tmp.appendingPathComponent("undo"))
        let snap = history.snapshot(u)
        XCTAssertNotNil(snap)
        _ = try creator.edit(ArchiveEdit([.delete("top.txt")]), archive: u)
        history.record("Delete", archive: u, copy: snap)
        XCTAssertTrue(history.canUndo)
        XCTAssertEqual(try history.undo(), "Delete")
        XCTAssertTrue(try names(u).contains("top.txt"))
        XCTAssertTrue(history.canRedo && !history.canUndo)
        try history.redo()
        XCTAssertFalse(try names(u).contains("top.txt"))
        // Another app changes the archive: the step can't be undone.
        _ = try creator.edit(ArchiveEdit([.newFolder("x")]), archive: u)
        XCTAssertFalse(history.canUndo)
        XCTAssertThrowsError(try history.undo())
        history.clear()
        XCTAssertFalse(FileManager.default.fileExists(atPath: history.folder.path))
    }

    /// Several steps: each undo restores a new file, which must not count as a change by another app.
    func testUndoAndRedoSeveralSteps() throws {
        let u = try sample(.zip)
        let history = EditHistory(folder: tmp.appendingPathComponent("undo2"))
        func change(_ label: String, _ edit: ArchiveEdit) throws {
            let snap = history.snapshot(u)
            _ = try creator.edit(edit, archive: u)
            history.record(label, archive: u, copy: snap)
        }
        try change("New Folder", ArchiveEdit([.newFolder("a")]))
        try change("New Folder", ArchiveEdit([.newFolder("b")]))
        try change("Delete", ArchiveEdit([.delete("top.txt")]))
        func has(_ n: String) throws -> Bool { try names(u).contains { $0 == n || $0 == n + "/" } }
        try history.undo()
        XCTAssertTrue(try has("top.txt"))
        XCTAssertTrue(history.canUndo, "the second step is still current after the first undo")
        try history.undo()
        XCTAssertFalse(try has("b"))
        try history.undo()
        XCTAssertFalse(try has("a"))
        XCTAssertFalse(history.canUndo)
        try history.redo(); try history.redo()
        XCTAssertTrue(try has("a") && has("b") && has("top.txt"))
        try history.redo()
        XCTAssertFalse(try has("top.txt"))
        XCTAssertFalse(history.canRedo)
        try history.undo()
        XCTAssertTrue(try has("top.txt"))
        // A change by another app still stops undo.
        _ = try creator.edit(ArchiveEdit([.newFolder("x")]), archive: u)
        XCTAssertFalse(history.canUndo)
        XCTAssertThrowsError(try history.undo())
        history.clear()
    }

    func testNameChecks() {
        XCTAssertNotNil(EntryName.problem("", siblings: []))
        XCTAssertNotNil(EntryName.problem("a/b", siblings: []))
        XCTAssertNotNil(EntryName.problem("a:b", siblings: []))
        XCTAssertNotNil(EntryName.problem("..", siblings: []))
        XCTAssertNotNil(EntryName.problem("Read.TXT", siblings: ["read.txt"]), "clashes ignore case")
        XCTAssertNil(EntryName.problem("fine.txt", siblings: ["other.txt"]))
        XCTAssertNotNil(EntryName.windowsWarning("what?.txt"))
        XCTAssertNotNil(EntryName.windowsWarning("con.txt"))
        XCTAssertNotNil(EntryName.windowsWarning("dot."))
        XCTAssertNil(EntryName.windowsWarning("plain name.txt"))
        XCTAssertEqual(EntryName.unique("untitled folder", among: ["untitled folder"]), "untitled folder 2")
        XCTAssertEqual(EntryName.unique("a.txt", among: ["a.txt", "a 2.txt"]), "a 3.txt")
        XCTAssertEqual(EntryName.unique("b.txt", among: ["a.txt"]), "b.txt")
    }

    func testBatchRenameChecksEveryName() throws {
        let u = tmp.appendingPathComponent("r.zip")
        try TestArchives.write([.file("d/x-1.txt", Data()), .file("d/x-2.txt", Data()), .file("d/y-1.txt", Data())], kind: .zip, to: u)
        let tree = try ArchiveListing.load(u)
        let d = try XCTUnwrap(tree.node(at: "d"))
        let xs = d.children.filter { $0.name.hasPrefix("x") }
        if case .success(let pairs) = EntryName.batchRename(xs, find: "x-", replace: "z-") {
            XCTAssertEqual(Set(pairs.map(\.to)), ["d/z-1.txt", "d/z-2.txt"])
        } else { XCTFail("plain rename") }
        if case .failure(let e) = EntryName.batchRename(xs, find: "x-", replace: "y-") {
            XCTAssertTrue(e.message.contains("y-1.txt"), e.message)
        } else { XCTFail("clash with an item left in the folder") }
        if case .failure = EntryName.batchRename(xs, find: "-1", replace: "-2") {} else { XCTFail("clash with another item that keeps its name") }
        if case .failure = EntryName.batchRename(xs, find: "x-1", replace: "x-2") {} else { XCTFail("clash between new names") }
    }

    func testCleaning() throws {
        let u = tmp.appendingPathComponent("j.zip")
        try TestArchives.write([
            .file("__MACOSX/a/._f", Data("m".utf8)), .file("a/f", Data("f".utf8)), .file("a/.DS_Store", Data("d".utf8)),
            .file("a/._g", Data("g".utf8)), .file("logs/run.log", Data("lll".utf8)), .file("logs/keep.txt", Data("k".utf8)),
        ], kind: .zip, to: u)
        let tree = try ArchiveListing.load(u)
        XCTAssertEqual(Set(ArchiveClean.junk(in: tree).map(\.path)), ["a/.DS_Store", "a/._g"], "__MACOSX is folded into the files")
        XCTAssertEqual(ArchiveClean.matching(["*.log"], in: tree).map(\.path), ["logs/run.log"])
        XCTAssertTrue(ArchiveClean.describe(ArchiveClean.junk(in: tree)).hasPrefix("2 files, 0 folders"))
        _ = try creator.edit(ArchiveEdit(ArchiveClean.junk(in: tree).map { .delete($0.path) }, dropMacMetadata: true), archive: u)
        XCTAssertEqual(try names(u), ["a/f", "logs/run.log", "logs/keep.txt"])
        XCTAssertEqual(ArchiveClean.macMetadataCount(in: try ArchiveListing.load(u)), 0)
    }

    func testMacMetadataSurvivesAChange() throws {
        let f = try file("tagged.txt", "t")
        XCTAssertEqual(setxattr(f.path, "com.example.note", "hello", 5, 0, 0), 0)
        for format in [CreateFormat.zip, .tarGz] {
            var o = CreateOptions(); o.format = format; o.macMetadata = .include
            let u = try creator.create(from: [f], at: tmp.appendingPathComponent("md." + format.fileExtension), options: o).archive
            XCTAssertGreaterThan(ArchiveClean.macMetadataCount(in: try ArchiveListing.load(u)), 0, "\(format) stores it")
            _ = try creator.edit(ArchiveEdit([.rename("tagged.txt", to: "renamed.txt")]), archive: u)
            let tree = try ArchiveListing.load(u)
            XCTAssertGreaterThan(tree.node(at: "renamed.txt")?.item?.macMetadataSize ?? 0, 0, "\(format) keeps it under the new name")
            XCTAssertNil(tree.node(at: "__MACOSX"), "\(format)")
            _ = try creator.edit(ArchiveEdit(dropMacMetadata: true), archive: u)
            XCTAssertEqual(ArchiveClean.macMetadataCount(in: try ArchiveListing.load(u)), 0, "\(format) Delete Mac Files")
        }
    }
}
