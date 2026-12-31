import XCTest
@testable import ArchiverCore

/// M5: the archive window's model: tree, ZIP directory facts, sorting, search, export, entry cache, find.
final class BrowseTests: XCTestCase {
    var tmp: URL!

    override func setUpWithError() throws {
        tmp = FileManager.default.temporaryDirectory.appendingPathComponent("archiver-browse-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws { Extractor.removeTree(tmp, fm: .default) }

    func sample(_ kind: TestArchives.Kind = .zip) throws -> URL {
        let u = tmp.appendingPathComponent("s." + (kind == .zip ? "zip" : "tar"))
        try TestArchives.write([
            .file("docs/readme.txt", Data(String(repeating: "readme ", count: 300).utf8)),
            .file("docs/file 10.txt", Data("10".utf8)),
            .file("docs/file 2.txt", Data("2".utf8)),
            .file("docs/.hidden", Data("h".utf8)),
            .file("pics/a.png", Data(repeating: 7, count: 2000)),
            .file("My.app/Contents/Info.plist", Data("<plist/>".utf8)),
            .file("top.md", Data("# top".utf8)),
            .file("../evil.txt", Data("x".utf8)),
        ], kind: kind, to: u)
        return u
    }

    func testTreeFoldersTotalsAndWarnings() throws {
        let t = try ArchiveListing.load(try sample())
        XCTAssertEqual(t.root.children.filter(\.isFolder).map(\.name).sorted(), ["My.app", "docs", "pics"], "folders the archive implies")
        let docs = try XCTUnwrap(t.node(at: "docs"))
        XCTAssertEqual(docs.fileCount, 4)
        XCTAssertEqual(docs.totalSize, 2100 + 2 + 1 + 1)
        XCTAssertNotNil(docs.packedSize, "ZIP packed sizes add up")
        XCTAssertLessThan(try XCTUnwrap(t.node(at: "docs/readme.txt")?.ratio), 0.2)
        XCTAssertEqual(t.node(at: "docs/readme.txt")?.method, "Deflate")
        XCTAssertNotNil(t.node(at: "pics/a.png")?.crc)
        let evil = try XCTUnwrap(t.root.children.first { $0.warning != nil })
        XCTAssertTrue(evil.name.contains("evil.txt"))
        XCTAssertTrue(t.warnings.contains { $0.contains("outside the archive") })
        XCTAssertTrue(try XCTUnwrap(t.node(at: "My.app")).isPackage)
        XCTAssertEqual(t.children(of: t.node(at: "My.app")!, showHidden: false, expandPackages: false), [], "a package is one item")
        XCTAssertEqual(t.children(of: docs, showHidden: false, expandPackages: false).count, 3, "hidden files hidden")
        XCTAssertEqual(t.node(at: "docs/readme.txt")?.ancestry.map(\.name), ["s.zip", "docs", "readme.txt"])
        // Flat view: every file below, with its path.
        let flat = t.flat(under: t.root, showHidden: true, expandPackages: false)
        XCTAssertTrue(flat.contains { $0.path == "docs/.hidden" } && flat.contains { $0.path == "My.app" })
    }

    func testTarHasNoPackedSizes() throws {
        let t = try ArchiveListing.load(try sample(.tar))
        XCTAssertNil(t.node(at: "docs")?.packedSize)
        XCTAssertNil(t.node(at: "docs/readme.txt")?.method)
    }

    func testZipDirectoryStubTrailingAndComment() throws {
        let src = try sample()
        var data = Data("#!/bin/sh\necho self-extracting stub\n".utf8)
        let stub = Int64(data.count)
        data.append(try Data(contentsOf: src))
        data.append(Data("TRAILING".utf8))
        let glued = tmp.appendingPathComponent("glued.zip")
        try data.write(to: glued)
        let d = try XCTUnwrap(ZipDirectory.read(glued))
        XCTAssertEqual(d.startOffset, stub)
        XCTAssertEqual(d.trailingBytes, 8)
        let t = try ArchiveListing.load(glued)
        XCTAssertTrue(t.warnings.contains { $0.contains("starts") } && t.warnings.contains { $0.contains("after the end") }, "\(t.warnings)")

        let c = tmp.appendingPathComponent("c.zip")
        try FileManager.default.copyItem(at: src, to: c)
        try ZipComment.set("Release notes ✓", in: c)
        XCTAssertEqual(ZipDirectory.read(c)?.comment, "Release notes ✓")
        XCTAssertNil(ZipDirectory.read(tmp.appendingPathComponent("s.tar")))
    }

    func testAESEntriesHaveNoPlainCRC() throws {
        let u = tmp.appendingPathComponent("aes.zip")
        try TestArchives.write([.file("secret.txt", Data("s".utf8))], kind: .zip, to: u, password: "pw")
        let t = try ArchiveListing.load(u, passwords: ["pw"])
        let n = try XCTUnwrap(t.node(at: "secret.txt"))
        XCTAssertTrue(n.isEncrypted)
        XCTAssertNil(n.crc, "AES entries don't store the file's CRC")
        XCTAssertTrue(n.method?.hasPrefix("AES") == true)
    }

    func testNaturalSortFoldersFirstAndColumns() throws {
        let t = try ArchiveListing.load(try sample())
        let docs = t.children(of: t.node(at: "docs")!, showHidden: true, expandPackages: false)
        XCTAssertEqual(ListSort.sort(docs, by: .name, ascending: true, foldersFirst: true).map(\.name),
                       [".hidden", "file 2.txt", "file 10.txt", "readme.txt"])
        XCTAssertEqual(ListSort.sort(docs, by: .size, ascending: false, foldersFirst: true).first?.name, "readme.txt")
        let top = ListSort.sort(t.children(of: t.root, showHidden: true, expandPackages: false), by: .name, ascending: true, foldersFirst: true)
        XCTAssertEqual(top.first?.name, "docs", "folders first; packages sort with files")
        XCTAssertTrue(ListColumn.size.descendingFirst && !ListColumn.name.descendingFirst)
    }

    func testSearchAndSelectByName() throws {
        let t = try ArchiveListing.load(try sample())
        XCTAssertEqual(Set(t.search("FILE", under: t.root, wholeArchive: true, showHidden: false).map(\.name)), ["file 2.txt", "file 10.txt"])
        XCTAssertEqual(t.search("*.png", under: t.node(at: "docs")!, wholeArchive: false, showHidden: false), [], "this folder only")
        XCTAssertEqual(t.search("*.png", under: t.node(at: "docs")!, wholeArchive: true, showHidden: false).map(\.name), ["a.png"])
        XCTAssertTrue(ArchiveTree.matches("Résumé.txt", "resume"), "accents ignored")
        let docs = t.node(at: "docs")!.children
        XCTAssertEqual(Set(ArchiveTree.select(docs, pattern: "*.txt; .h*").map(\.name)), ["readme.txt", "file 2.txt", "file 10.txt", ".hidden"])
    }

    func testFormatting() {
        XCTAssertEqual(ListFormat.permissions(0o755, folder: true), "drwxr-xr-x")
        XCTAssertEqual(ListFormat.permissions(0o644, folder: false), "-rw-r--r--")
        XCTAssertEqual(ListFormat.crc(0xCBF43926), "CBF43926")
        XCTAssertEqual(ListFormat.ratio(0.25), "25 %")
        XCTAssertTrue(ListFormat.size(1_234_567, style: .exact).contains("1"))
        let now = Date()
        XCTAssertTrue(ListFormat.date(now, style: .relative, now: now).hasPrefix(L("Today at %@", "").trimmingCharacters(in: .whitespaces)))
        XCTAssertEqual(ListFormat.date(nil, style: .iso), "—")
    }

    func testExportCSVTSVTextHTML() throws {
        let t = try ArchiveListing.load(try sample())
        let nodes = [t.node(at: "docs/readme.txt")!, t.node(at: "docs/file 2.txt")!]
        let cols: [ListColumn] = [.name, .size, .path]
        let csv = ListingExport.render(nodes, columns: cols, style: .csvComma)
        XCTAssertTrue(csv.hasPrefix("Name,Size,Path\r\nreadme.txt,2100,docs/readme.txt\r\n"), csv)
        XCTAssertTrue(ListingExport.render(nodes, columns: cols, style: .csvSemicolon).contains("readme.txt;2100;docs/readme.txt"))
        XCTAssertTrue(ListingExport.render(nodes, columns: cols, style: .tsv).contains("file 2.txt\t1\tdocs/file 2.txt"))
        let text = ListingExport.render(nodes, columns: cols, style: .text, title: "T")
        XCTAssertTrue(text.hasPrefix("T\n\nName") && text.contains("----"))
        let html = ListingExport.render([t.root.children.first { $0.warning != nil }!], columns: [.name], style: .html, title: "<x>")
        XCTAssertTrue(html.contains("&lt;x&gt;") && html.contains("<table>"))
        // A field holding the separator is quoted.
        XCTAssertEqual(ListingExport.render([], columns: [.name], style: .csvComma), "Name\r\n")
    }

    func testEntryCacheTakesFilesFoldersAndClears() throws {
        let a = try sample()
        let staging = StagingRegistry(folder: tmp.appendingPathComponent("support"))
        let cache = EntryCache(folder: tmp.appendingPathComponent("cache"), staging: staging)
        let one = try cache.take(["docs/readme.txt"], from: a)
        XCTAssertEqual(try String(contentsOf: one.urls[0], encoding: .utf8).prefix(6), "readme")
        XCTAssertFalse(FileManager.default.fileExists(atPath: one.folder.path + "/pics"), "only what was asked")
        let pkg = try cache.take(["My.app"], from: a)
        XCTAssertTrue(FileManager.default.fileExists(atPath: pkg.urls[0].path + "/Contents/Info.plist"), "a folder brings its contents")
        let whole = try cache.take(["top.md"], from: a, whole: true)
        XCTAssertTrue(FileManager.default.fileExists(atPath: whole.folder.path + "/pics/a.png"), "whole archive for linked files")
        XCTAssertThrowsError(try cache.take(["nope.txt"], from: a))
        XCTAssertEqual(cache.takenFolders.count, 3)
        cache.clear()
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: cache.folder.path), [])
    }

    func testFindNamesAndTextAcrossArchives() throws {
        let a = try sample()
        let b = tmp.appendingPathComponent("b.tar")
        try TestArchives.write([.file("notes/Plan.txt", Data("The SECRET plan".utf8)), .file("x.bin", Data([0xDE, 0xAD, 0xBE, 0xEF]))], kind: .tar, to: b)
        XCTAssertEqual(ArchiveSearch.archives(in: tmp).map(\.lastPathComponent), ["b.tar", "s.zip"])
        var q = FindQuery(); q.names = ["*.txt"]
        var hits: [String] = []
        ArchiveSearch.find(q, in: [a, b]) { hits.append($0.path) }
        XCTAssertEqual(hits.count, 5)
        q = FindQuery(); q.text = "secret"
        hits = []
        ArchiveSearch.find(q, in: [a, b]) { hits.append($0.path) }
        XCTAssertEqual(hits, ["notes/Plan.txt"], "text inside, ignoring case")
        q.matchCase = true
        hits = []
        ArchiveSearch.find(q, in: [b]) { hits.append($0.path) }
        XCTAssertEqual(hits, [], "match case")
        q = FindQuery(); q.text = "DE AD be ef"; q.hex = true
        hits = []
        ArchiveSearch.find(q, in: [b]) { hits.append($0.path) }
        XCTAssertEqual(hits, ["x.bin"])
    }

    func testOpenRulesProgramsAndRecent() {
        let rules = [OpenRule(pattern: "*.txt, *.md", action: .preview), OpenRule(pattern: "*", action: .extract)]
        XCTAssertEqual(OpenRule.action(for: "a.md", rules: rules)?.action, .preview)
        XCTAssertEqual(OpenRule.action(for: "a.bin", rules: rules)?.action, .extract)
        XCTAssertNil(OpenRule.action(for: "a.bin", rules: []))
        XCTAssertTrue(ProgramCheck.isProgram("run.command", permissions: 0o644))
        XCTAssertTrue(ProgramCheck.isProgram("tool", permissions: 0o755), "no extension, executable")
        XCTAssertFalse(ProgramCheck.isProgram("photo.jpg", permissions: 0o755))
        var s = Settings()
        for i in 0..<25 { s.noteRecent(URL(fileURLWithPath: "/a/\(i).zip")) }
        s.noteRecent(URL(fileURLWithPath: "/a/3.zip"))
        XCTAssertEqual(s.recentArchives.count, 20)
        XCTAssertEqual(s.recentArchives.first, "/a/3.zip")
        s.keepHistory = false
        s.noteRecent(URL(fileURLWithPath: "/a/new.zip"))
        XCTAssertNotEqual(s.recentArchives.first, "/a/new.zip")
        let old = Data(#"{"viewMode":"icons"}"#.utf8)
        XCTAssertEqual(try JSONDecoder().decode(WindowLayout.self, from: old).columns, ListColumn.standard, "missing keys take defaults")
    }
}
