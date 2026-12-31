import XCTest
@testable import ArchiverCore

/// M9: the Finder menu the app describes and the extension draws, the hand-off back, Quick Look pages, comic pages,
/// Spotlight names and the archive types written into Info.plist.
final class IntegrationTests: XCTestCase {
    var tmp: URL!

    override func setUpWithError() throws {
        tmp = FileManager.default.temporaryDirectory.appendingPathComponent("archiver-integration-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws { Extractor.removeTree(tmp, fm: .default) }

    func sel(_ paths: [String], folders: [String] = []) -> FinderMenuSpec.Selection { .init(paths: paths, folders: Set(folders)) }

    func testMenuFollowsSelection() {
        let spec = FinderMenuBuilder.spec(Settings())
        // An archive: extract, test, open, checksums, and compressing it again.
        var (direct, sub) = spec.entries(for: sel(["/x/Photos.tar.gz"]))
        XCTAssertTrue(direct.isEmpty)
        let titles = sub.map(\.title)
        XCTAssertTrue(titles.contains("Extract Here"))
        XCTAssertTrue(titles.contains("Extract to “Photos”"))
        XCTAssertTrue(titles.contains("Test “Photos.tar.gz”"))
        XCTAssertTrue(titles.contains("Compress “Photos.tar.gz”"))
        XCTAssertFalse(titles.contains("Open as Archive"))
        XCTAssertFalse(titles.contains("Extract Here Without a Folder"), "hidden by default")
        // A folder and a file: compress only.
        (direct, sub) = spec.entries(for: sel(["/x/A", "/x/b.txt"], folders: ["/x/A"]))
        XCTAssertFalse(sub.contains { $0.action == .extractSmart || $0.action == .test })
        XCTAssertTrue(sub.contains { $0.title == "Compress 2 Items" })
        // A .docx: a document, but Open as Archive looks inside.
        (_, sub) = spec.entries(for: sel(["/x/Letter.docx"]))
        XCTAssertTrue(sub.contains { $0.action == .openAs })
        XCTAssertFalse(sub.contains { $0.action == .extractSmart })
        // Split sets: only the first part counts.
        XCTAssertTrue(spec.isArchive("/x/a.part1.rar", isFolder: false))
        XCTAssertFalse(spec.isArchive("/x/a.part2.rar", isFolder: false))
        XCTAssertTrue(spec.isArchive("/x/a.7z.001", isFolder: false))
        XCTAssertFalse(spec.isArchive("/x/a.7z.002", isFolder: false))
        XCTAssertTrue(spec.isArchive("/x/Setup.dmg", isFolder: false))
        XCTAssertFalse(spec.isArchive("/x/Box.zip", isFolder: true))
    }

    func testMenuSettings() {
        var s = Settings()
        s.finderPlacement = .mixed
        s.finderIcons = false
        s.finderHidden = [.compressEmail]
        s.compressPresets = [CompressPreset(name: "Backup")]
        var spec = FinderMenuBuilder.spec(s)
        var (direct, sub) = spec.entries(for: sel(["/x/a.zip"]))
        XCTAssertEqual(direct.map(\.action), [.extractSmart, .compressZip])
        XCTAssertFalse(sub.contains { $0.action == .compressEmail })
        XCTAssertTrue((direct + sub).allSatisfy { $0.symbol.isEmpty })
        XCTAssertEqual(sub.first { $0.action == .compressWithPreset }?.children?.map(\.argument), ["Backup"])
        // One action: just the default for this kind of selection.
        s.finderOneAction = true
        spec = FinderMenuBuilder.spec(s)
        (direct, sub) = spec.entries(for: sel(["/x/a.zip"]))
        XCTAssertEqual(direct.map(\.action), [.extractSmart])
        (direct, _) = spec.entries(for: sel(["/x/b.txt"]))
        XCTAssertEqual(direct.map(\.action), [.compressZip])
        // Where it shows.
        s.finderOnExternalDrives = false
        s.finderOnlyIn = ["/Shared/me/Work"]
        spec = FinderMenuBuilder.spec(s)
        XCTAssertTrue(spec.shows(in: "/Shared/me/Work/sub", isExternal: false))
        XCTAssertFalse(spec.shows(in: "/Shared/me/Workshop", isExternal: false))
        XCTAssertFalse(spec.shows(in: "/Shared/me/Work", isExternal: true))
        // Collecting: Add and Compress replace Start.
        spec = FinderMenuBuilder.spec(Settings(), collecting: 3)
        XCTAssertEqual(spec.entries(for: sel([])).inSubmenu.map(\.title), ["Compress the Collection (3 Items)…"])
        XCTAssertTrue(spec.entries(for: sel(["/x/c.txt"])).inSubmenu.contains { $0.title == "Add to the Collection (3)" })
    }

    func testMenuFileAndHandoff() throws {
        let folder = tmp.appendingPathComponent("Finder", isDirectory: true)
        let spec = FinderMenuBuilder.spec(Settings())
        XCTAssertTrue(FinderMenuBuilder.write(spec, to: folder))
        XCTAssertFalse(FinderMenuBuilder.write(spec, to: folder), "unchanged: not rewritten")
        XCTAssertEqual(FinderMenuSpec.read(try Data(contentsOf: folder.appendingPathComponent("menu.json"))), spec)

        let dir = folder.appendingPathComponent("Handoff", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let name = UUID().uuidString
        let h = FinderHandoff(action: .extractTo, target: "/x", paths: ["/x/a.zip"])
        try h.encoded().write(to: dir.appendingPathComponent(name + ".json"))
        XCTAssertNil(FinderMenuBuilder.takeHandoff("../menu", from: folder), "only UUID names")
        XCTAssertEqual(FinderMenuBuilder.takeHandoff(name, from: folder), h)
        XCTAssertNil(FinderMenuBuilder.takeHandoff(name, from: folder), "taken once")

        var s = Settings()
        s.freeSoftwareOnly = true
        s.extensionOptions.fontSize = 20
        let o = FinderMenuBuilder.options(s)
        XCTAssertFalse(o.useUnRAR)
        XCTAssertTrue(FinderMenuBuilder.writeOptions(o, to: folder))
        XCTAssertEqual(ExtensionOptions.read(try Data(contentsOf: folder.appendingPathComponent("extensions.json")))?.fontSize, 20)
    }

    func testQuickLookPage() throws {
        let zip = tmp.appendingPathComponent("Box.zip")
        try TestArchives.write([.dir("Docs/"), .file("Docs/a <b>.txt", Data(repeating: 65, count: 5_000)), .file(".hidden", Data("h".utf8)),
                                .file("z.txt", Data("zed".utf8))], kind: .zip, to: zip)
        let r = try QuickListing.load(zip)
        XCTAssertEqual(r.stop, .complete)
        let html = QuickLookPage.html(r)
        XCTAssertTrue(html.contains("a &lt;b&gt;.txt"), "names are escaped")
        XCTAssertFalse(html.contains(".hidden"))
        XCTAssertTrue(html.contains("Packed"))
        XCTAssertLessThan(html.range(of: "Docs")!.lowerBound, html.range(of: "z.txt")!.lowerBound, "folders first")
        var o = ExtensionOptions()
        o.showHidden = true; o.showPacked = false
        let html2 = QuickLookPage.html(r, options: o)
        XCTAssertTrue(html2.contains(".hidden"))
        XCTAssertFalse(html2.contains(">Packed<"))
        // Caps.
        let capped = try QuickListing.load(zip, maxEntries: 2)
        XCTAssertEqual(capped.stop, .tooMany(shown: 2))
        XCTAssertTrue(QuickLookPage.html(capped).contains("Only the first 2 items"))
        // Errors.
        let notArchive = tmp.appendingPathComponent("plain.zip")
        try Data("plain".utf8).write(to: notArchive)
        XCTAssertThrowsError(try QuickListing.load(notArchive)) { e in
            let page = QuickLookPage.error(e as! ArchiveError, name: "plain.zip")
            XCTAssertTrue(page.contains("plain.zip") && page.contains("class=\"note\""), page)
        }
        let locked = tmp.appendingPathComponent("Locked.7z")
        try TestArchives.write([.file("secret.txt", Data("s".utf8))], kind: .sevenZip, to: locked, password: "pw")
        if let e = (try? QuickListing.load(locked)) == nil ? ArchiveError.passwordRequired(name: "Locked.7z") : nil {
            XCTAssertTrue(QuickLookPage.error(e, name: "Locked.7z").contains("hidden by a password"))
        }
        let empty = tmp.appendingPathComponent("Empty.tar")
        try TestArchives.write([], kind: .tar, to: empty)
        if let er = try? QuickListing.load(empty) { XCTAssertTrue(QuickLookPage.html(er).contains("empty")) }
    }

    func testComicPagesAndSpotlight() throws {
        let png = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A] + [UInt8](repeating: 0, count: 64))
        let cbz = tmp.appendingPathComponent("Issue.cbz")
        try TestArchives.write([.file("p10.png", png), .file("p2.png", png), .file("notes.txt", Data("n".utf8)), .file("__MACOSX/._p2.png", png)],
                               kind: .zip, to: cbz)
        XCTAssertTrue(ComicPages.isComic(cbz))
        let pages = ComicPages.pages(cbz)
        XCTAssertEqual(pages.map(\.0), ["p2.png", "p10.png"])
        let r = try QuickListing.load(cbz)
        XCTAssertTrue(QuickLookPage.html(r, pages: pages).contains("data:image/png;base64,"))

        let (names, _) = SpotlightText.names(cbz, limit: 10)
        XCTAssertTrue(names.contains("p10.png") && names.contains("notes.txt"))
        XCTAssertEqual(SpotlightText.names(cbz, limit: 2).names.count, 2)
    }

    func testPlistTypes() throws {
        let types = ArchiveTypes.all(bundleID: "app.test")
        XCTAssertEqual(Set(types.map(\.id)).count, types.count, "no duplicates")
        XCTAssertTrue(types.contains { $0.id == "app.test.cbz" && $0.ours })
        let fragment = ArchiveTypes.plistFragment(bundleID: "app.test", appName: "Test & App")
        let doc = "<?xml version=\"1.0\" encoding=\"UTF-8\"?><plist version=\"1.0\"><dict>\(fragment)</dict></plist>"
        let plist = try XCTUnwrap(try PropertyListSerialization.propertyList(from: Data(doc.utf8), format: nil) as? [String: Any])
        XCTAssertEqual((plist["CFBundleDocumentTypes"] as? [Any])?.count, types.count + 2)
        XCTAssertEqual((plist["UTExportedTypeDeclarations"] as? [Any])?.count, types.filter(\.ours).count)
        let services = try XCTUnwrap(plist["NSServices"] as? [[String: Any]])
        XCTAssertEqual(services.map { $0["NSMessage"] as? String }, ["serviceCompress", "serviceExtractHere", "serviceExtractTo", "serviceOpen"])
        XCTAssertEqual(services.first?["NSPortName"] as? String, "Test & App")
    }
}
