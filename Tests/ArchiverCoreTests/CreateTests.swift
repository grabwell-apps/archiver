import XCTest
@testable import ArchiverCore

/// M4: methods, extra formats, updating, paths, filters, names, Mac metadata, comment, dates, estimate.
final class CreateTests: XCTestCase {
    var tmp: URL!
    var creator: Creator!
    var extractor: Extractor!

    override func setUpWithError() throws {
        tmp = FileManager.default.temporaryDirectory.appendingPathComponent("archiver-create-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        let reg = StagingRegistry(folder: tmp.appendingPathComponent("support"))
        creator = Creator(staging: reg, trash: { _ in })
        extractor = Extractor(staging: reg, trash: { _ in })
    }
    override func tearDownWithError() throws { Extractor.removeTree(tmp, fm: .default) }

    func folder(_ n: String) throws -> URL {
        let u = tmp.appendingPathComponent(n, isDirectory: true)
        try FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
        return u
    }
    func write(_ s: String, _ u: URL, date: Date? = nil) throws {
        try FileManager.default.createDirectory(at: u.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(s.utf8).write(to: u)
        if let date { try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: u.path) }
    }
    func read(_ u: URL) -> String? { (try? Data(contentsOf: u)).flatMap { String(data: $0, encoding: .utf8) } }
    func names(_ u: URL) throws -> [String] { try Inspector.list(u).1.map(\.path).sorted() }

    func sample() throws -> URL {
        let src = try folder("src/Box")
        try write(String(repeating: "hello archive ", count: 200), src.appendingPathComponent("a.txt"))
        try write("world", src.appendingPathComponent("sub/b.txt"))
        return src
    }

    func testEveryZipAnd7zMethodRoundTrips() throws {
        let src = try sample()
        for (format, methods) in [(CreateFormat.zip, CreateMethod.choices(for: .zip)), (.sevenZip, CreateMethod.choices(for: .sevenZip))] {
            for m in methods {
                var o = CreateOptions(); o.format = format; o.method = m
                let out = try folder("m-\(format.rawValue)-\(m.rawValue)")
                let r = try creator.create(from: [src], at: out.appendingPathComponent("Box." + format.fileExtension), options: o)
                XCTAssertTrue(try Inspector.test(r.archive).isOK, "\(format) \(m)")
                let x = try folder("mx-\(format.rawValue)-\(m.rawValue)")
                _ = try extractor.extract(r.archive, into: x, options: ExtractOptions())
                XCTAssertEqual(read(x.appendingPathComponent("Box/sub/b.txt")), "world", "\(format) \(m)")
            }
        }
    }

    func testExtraLibarchiveFormats() throws {
        let src = try sample()
        for f in [CreateFormat.cpgz, .iso, .tarLz4, .tarLz] {
            var o = CreateOptions(); o.format = f
            let r = try creator.create(from: [src], at: tmp.appendingPathComponent("Box." + f.fileExtension), options: o)
            let x = try folder("ex-\(f.rawValue)")
            _ = try extractor.extract(r.archive, into: x, options: ExtractOptions())
            XCTAssertEqual(read(x.appendingPathComponent("Box/sub/b.txt")), "world", "\(f)")
        }
    }

    func testAppleArchiveAndDiskImage() throws {
        let src = try sample()
        var o = CreateOptions(); o.format = .aar
        let r = try creator.create(from: [src], at: tmp.appendingPathComponent("Box.aar"), options: o)
        let x = try folder("aar-x")
        try Creator.run("/usr/bin/aa", ["extract", "-i", r.archive.path, "-d", x.path], cancel: CancelToken())
        XCTAssertEqual(read(x.appendingPathComponent("Box/sub/b.txt")), "world")
        // A disk image is only checked, never mounted (tests don't touch the Mac).
        o.format = .dmg
        let d = try creator.create(from: [src], at: tmp.appendingPathComponent("Box.dmg"), options: o)
        XCTAssertEqual(d.archive.lastPathComponent, "Box.dmg")
        XCTAssertNoThrow(try Creator.run("/usr/bin/hdiutil", ["imageinfo", d.archive.path], cancel: CancelToken()))
        XCTAssertFalse(try FileManager.default.contentsOfDirectory(atPath: tmp.path).contains { $0.hasPrefix(".archiver-") })
    }

    func testUpdateModes() throws {
        let src = try folder("up")
        let old = Date().addingTimeInterval(-3600)
        try write("a-old", src.appendingPathComponent("a.txt"), date: old)
        try write("b", src.appendingPathComponent("b.txt"), date: old)
        let target = tmp.appendingPathComponent("up.zip")
        let a = src.appendingPathComponent("a.txt"), b = src.appendingPathComponent("b.txt"), c = src.appendingPathComponent("c.txt")
        func make() throws {
            try? FileManager.default.removeItem(at: target)
            _ = try creator.create(from: [a, b], at: target, options: CreateOptions())
            try write("a-new", a)
            try write("c", c)
        }
        func content(_ name: String) throws -> String? {
            let x = tmp.appendingPathComponent("ux-" + UUID().uuidString)
            var o = ExtractOptions(); o.folderRule = .never
            _ = try extractor.extract(target, into: x, options: o)
            return read(x.appendingPathComponent(name))
        }
        var o = CreateOptions()
        try make(); o.update = .addReplace
        var r = try creator.create(from: [a, c], at: target, options: o)
        XCTAssertTrue(r.updated)
        XCTAssertEqual(r.archive, target)
        XCTAssertEqual(try names(target), ["a.txt", "b.txt", "c.txt"])
        XCTAssertEqual(try content("a.txt"), "a-new")

        try write("a-old", a, date: old)
        try make(); o.update = .skipExisting
        _ = try creator.create(from: [a, c], at: target, options: o)
        XCTAssertEqual(try content("a.txt"), "a-old")
        XCTAssertEqual(try names(target), ["a.txt", "b.txt", "c.txt"])

        try write("a-old", a, date: old)
        try make(); o.update = .freshen
        _ = try creator.create(from: [a, c], at: target, options: o)
        XCTAssertEqual(try names(target), ["a.txt", "b.txt"], "freshen adds nothing new")
        XCTAssertEqual(try content("a.txt"), "a-new")

        try write("a-old", a, date: old)
        try make(); o.update = .sync
        r = try creator.create(from: [a], at: target, options: o)
        XCTAssertEqual(try names(target), ["a.txt"], "sync removes what isn't chosen")
        XCTAssertTrue(r.notes.contains { $0.contains("no longer") })

        // Without an update mode, a taken name gets a number (one-step compress).
        let fresh = try creator.create(from: [a], at: target, options: CreateOptions())
        XCTAssertEqual(fresh.archive.lastPathComponent, "up 2.zip")
    }

    func testPathModesFiltersAndNames() throws {
        let src = try folder("p/Top")
        let recent = Date(), old = Date().addingTimeInterval(-30 * 86_400)
        try write("1", src.appendingPathComponent("x/same.txt"), date: recent)
        try write("2", src.appendingPathComponent("y/same.txt"), date: old)
        try write("3", src.appendingPathComponent("node_modules/dep.js"), date: recent)
        try write("4", src.appendingPathComponent("pic.jpg"), date: recent)
        var o = CreateOptions(); o.pathMode = .none
        var r = try creator.create(from: [src], at: tmp.appendingPathComponent("flat.zip"), options: o)
        XCTAssertEqual(try names(r.archive), ["dep.js", "pic.jpg", "same 2.txt", "same.txt"])
        XCTAssertFalse(r.notes.isEmpty)

        o = CreateOptions(); o.excludeMasks = ["node_modules"]; o.includeMasks = ["*.txt"]
        r = try creator.create(from: [src], at: tmp.appendingPathComponent("filtered.zip"), options: o)
        XCTAssertEqual(try names(r.archive).filter { !$0.hasSuffix("/") }, ["Top/x/same.txt", "Top/y/same.txt"])

        o = CreateOptions(); o.newerThan = Date().addingTimeInterval(-86_400); o.excludeMasks = ["node_modules"]
        r = try creator.create(from: [src], at: tmp.appendingPathComponent("recent.zip"), options: o)
        XCTAssertEqual(try names(r.archive).filter { !$0.hasSuffix("/") }, ["Top/pic.jpg", "Top/x/same.txt"])

        o = CreateOptions(); o.pathMode = .full
        r = try creator.create(from: [src.appendingPathComponent("pic.jpg")], at: tmp.appendingPathComponent("full.zip"), options: o)
        XCTAssertEqual(try names(r.archive), [String(src.appendingPathComponent("pic.jpg").path.dropFirst())])
    }

    func testComposedAndWindowsSafeNames() throws {
        let src = try folder("n")
        let nfd = "Cafe\u{301}.txt"
        try write("c", URL(fileURLWithPath: src.path + "/" + nfd))
        try write("w", URL(fileURLWithPath: src.path + "/a:b?.txt"))
        var o = CreateOptions(); o.contentsOnly = true; o.windowsSafeNames = true
        let r = try creator.create(from: [src], at: tmp.appendingPathComponent("names.zip"), options: o)
        let listed = try names(r.archive)
        XCTAssertTrue(listed.contains("Caf\u{e9}.txt"), "\(listed)")
        XCTAssertTrue(listed.contains("a_b_.txt"))
        // A ZIP from Finder's Compress (ditto) flags its names as UTF-8: they list in full, never as "".
        let finder = tmp.appendingPathComponent("finder.zip")
        try Creator.run("/usr/bin/ditto", ["-c", "-k", "--sequesterRsrc", src.path, finder.path], cancel: CancelToken())
        let fromFinder = try names(finder)
        XCTAssertTrue(fromFinder.contains { $0.precomposedStringWithCanonicalMapping == "Caf\u{e9}.txt" }, "\(fromFinder)")
        XCTAssertEqual(WindowsNames.safe("CON.txt"), "_CON.txt")
        XCTAssertEqual(WindowsNames.safe("name. "), "name")
    }

    func testStoreAlreadyCompressedFiles() throws {
        let src = try folder("s")
        let zeros = String(repeating: "0", count: 200_000)
        try write(zeros, src.appendingPathComponent("big.jpg"))
        try write(zeros, src.appendingPathComponent("big.txt"))
        var o = CreateOptions(); o.contentsOnly = true
        let r = try creator.create(from: [src], at: tmp.appendingPathComponent("store.zip"), options: o)
        XCTAssertGreaterThan(r.archiveBytes, 200_000, "the .jpg was stored")
        XCTAssertLessThan(r.archiveBytes, 210_000, "the .txt was compressed")
        o.storeMasks = []
        let r2 = try creator.create(from: [src], at: tmp.appendingPathComponent("nostore.zip"), options: o)
        XCTAssertLessThan(r2.archiveBytes, 10_000)
    }

    func testZipCommentAndPassword() throws {
        let src = try sample()
        var o = CreateOptions(); o.comment = "Hello, archive ✓"; o.password = "pw"
        let r = try creator.create(from: [src], at: tmp.appendingPathComponent("c.zip"), options: o)
        XCTAssertEqual(ZipComment.read(r.archive), "Hello, archive ✓")
        XCTAssertTrue(try Inspector.test(r.archive, passwords: ["pw"]).isOK)
    }

    func testMacMetadataTarAndZip() throws {
        let src = try folder("md")
        let f = src.appendingPathComponent("tagged.txt")
        try write("t", f)
        XCTAssertEqual(setxattr(f.path, "com.example.note", "hi", 2, 0, 0), 0)
        XCTAssertEqual(setxattr(f.path, "com.apple.quarantine", "0081;00000000;Test;", 19, 0, 0), 0)
        // tar: in by default, as "._" companions.
        var o = CreateOptions(); o.format = .tarGz; o.contentsOnly = true
        let t = try creator.create(from: [src], at: tmp.appendingPathComponent("md.tar.gz"), options: o)
        var eo = ExtractOptions(); eo.folderRule = .never
        let tx = try folder("md-tx")
        _ = try extractor.extract(t.archive, into: tx, options: eo)
        let out = tx.appendingPathComponent("tagged.txt").path
        XCTAssertEqual(getxattr(out, "com.example.note", nil, 0, 0, 0), 2, "extended attribute restored from tar")
        XCTAssertLessThan(getxattr(out, "com.apple.quarantine", nil, 0, 0, 0), 0, "the download flag never travels")
        // ZIP: out by default; included on request as __MACOSX/._name.
        o.format = .zip
        let z0 = try creator.create(from: [src], at: tmp.appendingPathComponent("md0.zip"), options: o)
        XCTAssertFalse(try names(z0.archive).contains { $0.hasPrefix("__MACOSX") })
        o.macMetadata = .include
        let z = try creator.create(from: [src], at: tmp.appendingPathComponent("md.zip"), options: o)
        let zx = try folder("md-zx")
        _ = try extractor.extract(z.archive, into: zx, options: eo)
        XCTAssertEqual(getxattr(zx.appendingPathComponent("tagged.txt").path, "com.example.note", nil, 0, 0, 0), 2, "restored from __MACOSX")
        XCTAssertFalse(FileManager.default.fileExists(atPath: zx.appendingPathComponent("__MACOSX").path))
        // 7z can't keep it, and says so.
        o.format = .sevenZip
        let s = try creator.create(from: [src], at: tmp.appendingPathComponent("md.7z"), options: o)
        XCTAssertTrue(s.notes.contains { $0.contains("can't keep Mac metadata") })
    }

    func testArchiveDateAndSources() throws {
        let src = try folder("d")
        let newest = Date(timeIntervalSince1970: 1_700_000_000)
        try write("1", src.appendingPathComponent("1.txt"), date: newest.addingTimeInterval(-100))
        try write("2", src.appendingPathComponent("2.txt"), date: newest)
        var o = CreateOptions(); o.archiveDate = .latestFile
        let r = try creator.create(from: [src], at: tmp.appendingPathComponent("d.zip"), options: o)
        let m = try r.archive.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
        XCTAssertEqual(m.map { Int($0.timeIntervalSince1970) }, 1_700_000_000)
        XCTAssertEqual(r.sources.count, 2)
        XCTAssertTrue(r.sources.allSatisfy(\.isUnchanged))
        try write("changed", src.appendingPathComponent("2.txt"))
        XCTAssertFalse(r.sources.first { $0.url.lastPathComponent == "2.txt" }!.isUnchanged)
    }

    func testEstimate() throws {
        let src = try folder("e")
        try write(String(repeating: "abcdefgh", count: 100_000), src.appendingPathComponent("text.txt"))
        let est = creator.estimate([src], options: CreateOptions())
        XCTAssertEqual(est.files, 1)
        XCTAssertEqual(est.bytes, 800_000)
        XCTAssertLessThan(est.estimated ?? .max, 80_000)
    }

    func testNameTemplatesAndFormatFromName() {
        let photo = URL(fileURLWithPath: "/Users/u/Pictures/Holiday/photo.jpg")
        XCTAssertEqual(NameTemplate.render("{name}", items: [photo]), "photo")
        XCTAssertEqual(NameTemplate.render("{name}", items: [photo], keepItemExtension: true), "photo.jpg")
        XCTAssertEqual(NameTemplate.render("{parent}", items: [photo, photo]), "Holiday")
        let d = DateComponents(calendar: Calendar(identifier: .gregorian), year: 2026, month: 12, day: 30, hour: 9, minute: 5).date!
        XCTAssertEqual(NameTemplate.render("{name} {date}", items: [photo], date: d), "photo 2026-12-30")
        XCTAssertEqual(NameTemplate.render("a/b", items: [photo]), "a:b", "never a path: stored as \":\", which Finder shows as \"/\"")
        XCTAssertEqual(NameTemplate.fileName(base: "x", format: .zip, zipx: true), "x.zipx")
        XCTAssertEqual(CreateFormat.from(fileName: "x.tar.gz"), .tarGz)
        XCTAssertEqual(CreateFormat.from(fileName: "x.tgz"), .tarGz)
        XCTAssertEqual(CreateFormat.from(fileName: "x.7z"), .sevenZip)
        XCTAssertNil(CreateFormat.from(fileName: "x.docx"))
    }

    func testChecksumAndPresetDecoding() throws {
        let f = tmp.appendingPathComponent("abc.txt")
        try write("abc", f)
        XCTAssertEqual(Checksum.sha256(f), "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
        let old = Data(#"[{"name":"Mine","format":"7z"}]"#.utf8)
        let list = try JSONDecoder().decode([CompressPreset].self, from: old)
        XCTAssertEqual(list.first?.format, .sevenZip)
        XCTAssertEqual(list.first?.level, .normal, "missing keys take defaults")
        let round = try JSONDecoder().decode([CompressPreset].self, from: JSONEncoder().encode(CompressPreset.factory))
        XCTAssertEqual(round, CompressPreset.factory)
    }
}
