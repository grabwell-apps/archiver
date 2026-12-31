import XCTest
@testable import ArchiverCore

/// M7: 7z through the LZMA SDK: encryption with and without encrypted names, wrong and missing passwords, several
/// candidate passwords, plain 7z still read by libarchive, split sets, in-place changes that keep the encryption,
/// update mode, and that one archive never gets two kinds of protection.
final class SevenZipTests: XCTestCase {
    var tmp: URL!
    var creator: Creator!
    var extractor: Extractor!
    var staging: StagingRegistry!

    override func setUpWithError() throws {
        tmp = FileManager.default.temporaryDirectory.appendingPathComponent("archiver-7z-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        staging = StagingRegistry(folder: tmp.appendingPathComponent("support"))
        creator = Creator(staging: staging, trash: { _ in })
        extractor = Extractor(staging: staging, trash: { _ in })
    }
    override func tearDownWithError() throws { Extractor.removeTree(tmp, fm: .default) }

    func folder(_ n: String) throws -> URL {
        let u = tmp.appendingPathComponent(n, isDirectory: true)
        try FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
        return u
    }
    func write(_ s: String, _ u: URL) throws {
        try FileManager.default.createDirectory(at: u.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(s.utf8).write(to: u)
    }
    func read(_ u: URL) -> String? { (try? Data(contentsOf: u)).flatMap { String(data: $0, encoding: .utf8) } }
    func names(_ u: URL, _ pw: [String] = []) throws -> [String] {
        try Inspector.list(u, passwords: pw).1.map { $0.path.hasSuffix("/") ? String($0.path.dropLast()) : $0.path }.sorted()
    }
    func text(_ u: URL, _ path: String, _ pw: [String] = []) throws -> String? {
        let cache = EntryCache(folder: tmp.appendingPathComponent("cache-" + UUID().uuidString), staging: staging)
        return try cache.take([path], from: u, passwords: pw).urls.first.flatMap(read)
    }

    func sample() throws -> URL {
        let src = tmp.appendingPathComponent("src/Box", isDirectory: true)
        if FileManager.default.fileExists(atPath: src.path) { return src }
        try FileManager.default.createDirectory(at: src, withIntermediateDirectories: true)
        try write(String(repeating: "hello archive ", count: 300), src.appendingPathComponent("a.txt"))
        try write("world", src.appendingPathComponent("sub/b.txt"))
        try FileManager.default.createDirectory(at: src.appendingPathComponent("empty"), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(atPath: src.appendingPathComponent("link").path, withDestinationPath: "a.txt")
        return src
    }

    func make(_ name: String, password: String? = nil, names encrypt: Bool = true, method: CreateMethod? = nil,
              solid: Bool = true, volume: Int64 = 0, from src: URL? = nil) throws -> URL {
        var o = CreateOptions()
        o.format = .sevenZip
        o.password = password
        o.encryptNames = encrypt
        o.method = method
        o.solid = solid
        o.volumeSize = volume
        return try creator.create(from: [src ?? sample()], at: tmp.appendingPathComponent(name), options: o).archive
    }

    func testPlainSdk7zIsReadByLibarchive() throws {
        let a = try make("plain.7z")
        XCTAssertFalse(SevenZip.needsSDK(a))
        XCTAssertEqual(try names(a), ["Box", "Box/a.txt", "Box/empty", "Box/link", "Box/sub", "Box/sub/b.txt"])
        let x = try folder("x-plain")
        _ = try extractor.extract(a, into: x, options: ExtractOptions())
        XCTAssertEqual(read(x.appendingPathComponent("Box/sub/b.txt")), "world")
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: x.appendingPathComponent("Box/link").path), "a.txt")
        XCTAssertTrue(try Inspector.test(a).isOK)
    }

    func testEncryptedNames() throws {
        let a = try make("secret.7z", password: "pässwörd")
        XCTAssertTrue(SevenZip.needsSDK(a))
        XCTAssertThrowsError(try names(a)) { XCTAssertEqual($0 as? ArchiveError, .passwordRequired(name: "secret.7z")) }
        XCTAssertThrowsError(try names(a, ["nope"])) { XCTAssertEqual($0 as? ArchiveError, .wrongPassword(name: "secret.7z")) }
        XCTAssertEqual(try names(a, ["nope", "pässwörd"]).count, 6)
        let (info, items) = try Inspector.list(a, passwords: ["pässwörd"])
        XCTAssertTrue(info.hasEncryptedEntries)
        XCTAssertTrue(items.first { $0.path == "Box/a.txt" }!.isEncrypted)
        XCTAssertEqual(items.first { $0.path == "Box/link" }?.kind, .symlink)
        XCTAssertEqual(try text(a, "Box/sub/b.txt", ["pässwörd"]), "world")
        let x = try folder("x-secret")
        _ = try extractor.extract(a, into: x, options: ExtractOptions(passwords: ["pässwörd"]))
        XCTAssertEqual(read(x.appendingPathComponent("Box/a.txt")), String(repeating: "hello archive ", count: 300))
        XCTAssertTrue(try Inspector.test(a, passwords: ["pässwörd"]).isOK)
    }

    func testEncryptedDataVisibleNames() throws {
        let a = try make("data.7z", password: "pw", names: false)
        XCTAssertEqual(try names(a).count, 6)   // names can be listed without the password
        XCTAssertTrue(try Inspector.list(a).1.first { $0.path == "Box/a.txt" }!.isEncrypted)
        XCTAssertThrowsError(try text(a, "Box/a.txt")) { XCTAssertEqual($0 as? ArchiveError, .passwordRequired(name: "data.7z")) }
        XCTAssertThrowsError(try text(a, "Box/a.txt", ["bad"])) { XCTAssertEqual($0 as? ArchiveError, .wrongPassword(name: "data.7z")) }
        // Several candidates: the one that decodes is chosen.
        XCTAssertEqual(try text(a, "Box/sub/b.txt", ["bad", "worse", "pw"]), "world")
        XCTAssertThrowsError(try Inspector.test(a, passwords: ["bad"]))
    }

    func testEveryEncryptedMethodAndNonSolid() throws {
        for m in [CreateMethod.lzma2, .lzma, .ppmd, .store] {
            let a = try make("m-\(m.rawValue).7z", password: "x", method: m, solid: false)
            XCTAssertEqual(try text(a, "Box/a.txt", ["x"]), String(repeating: "hello archive ", count: 300), "\(m)")
        }
        // A method the SDK doesn't have falls back to LZMA2 with a note when there is a password.
        var o = CreateOptions(); o.format = .sevenZip; o.method = .bzip2; o.password = "x"
        let r = try creator.create(from: [try sample()], at: tmp.appendingPathComponent("bz.7z"), options: o)
        XCTAssertTrue(r.notes.contains { $0.contains("LZMA2") })
        XCTAssertEqual(try text(r.archive, "Box/sub/b.txt", ["x"]), "world")
    }

    func testSplitSet() throws {
        let src = try folder("big/Data")
        var bytes = [UInt8](repeating: 0, count: 300_000)
        for i in bytes.indices { bytes[i] = UInt8.random(in: 0...255) }
        try Data(bytes).write(to: src.appendingPathComponent("noise.bin"))
        let first = try make("set.7z", password: "s", volume: 100_000, from: src)
        XCTAssertEqual(first.lastPathComponent, "set.7z.001")
        let parts = try SevenZip.parts(of: tmp.appendingPathComponent("set.7z.002"))
        XCTAssertGreaterThanOrEqual(parts.count, 3)
        XCTAssertEqual(try names(parts[1], ["s"]), ["Data", "Data/noise.bin"])
        let x = try folder("x-set")
        _ = try extractor.extract(first, into: x, options: ExtractOptions(passwords: ["s"]))
        XCTAssertEqual(try Data(contentsOf: x.appendingPathComponent("Data/noise.bin")), Data(bytes))
        // A missing middle part is named.
        try FileManager.default.removeItem(at: parts[1])
        XCTAssertThrowsError(try names(parts[2], ["s"])) {
            guard case .damaged(_, let d)? = $0 as? ArchiveError else { return XCTFail("\($0)") }
            XCTAssertTrue(d.contains("set.7z.002"), d)
        }
        XCTAssertThrowsError(try names(first, ["s"]))
        // A new set with the same name never replaces the old one.
        let again = try make("set.7z", volume: 100_000, from: src)
        XCTAssertEqual(again.lastPathComponent, "set 2.7z.001")
    }

    func testEditingAnEncrypted7zKeepsItEncrypted() throws {
        let a = try make("e.7z", password: "pw")
        XCTAssertEqual(ArchiveEditor.editability(of: a), .writable(.sevenZip, encrypted: true))
        let add = tmp.appendingPathComponent("disk/new.txt")
        try write("fresh", add)
        let edit = ArchiveEdit([.delete("Box/sub/b.txt"), .rename("Box/a.txt", to: "Box/A2.txt"),
                                         .add(add, as: "Box/new.txt"), .newFolder("Box/made")])
        XCTAssertThrowsError(try creator.edit(edit, archive: a))   // needs the password
        XCTAssertThrowsError(try creator.edit(edit, archive: a, password: "wrong"))
        _ = try creator.edit(edit, archive: a, password: "pw")
        XCTAssertThrowsError(try names(a))   // names still encrypted
        XCTAssertEqual(try names(a, ["pw"]), ["Box", "Box/A2.txt", "Box/empty", "Box/link", "Box/made", "Box/new.txt", "Box/sub"])
        XCTAssertEqual(try text(a, "Box/new.txt", ["pw"]), "fresh")
        XCTAssertEqual(try text(a, "Box/A2.txt", ["pw"]), String(repeating: "hello archive ", count: 300))
        XCTAssertTrue(try Inspector.list(a, passwords: ["pw"]).1.first { $0.path == "Box/new.txt" }!.isEncrypted)
        XCTAssertFalse(try FileManager.default.contentsOfDirectory(atPath: tmp.path).contains { $0.hasPrefix(StableIDs.partialPrefix) })
    }

    func testEditingPlain7z() throws {
        // Made by the SDK (solid LZMA2): deleting from a solid block rebuilds it.
        let a = try make("p.7z")
        _ = try creator.edit(ArchiveEdit([.delete("Box/a.txt")]), archive: a)
        XCTAssertEqual(try names(a), ["Box", "Box/empty", "Box/link", "Box/sub", "Box/sub/b.txt"])
        XCTAssertEqual(try text(a, "Box/sub/b.txt"), "world")
        // Made by libarchive with BZip2: the SDK can't rebuild that block, so the archive is rewritten instead.
        let b = try make("bz.7z", method: .bzip2)
        _ = try creator.edit(ArchiveEdit([.delete("Box/a.txt")]), archive: b)
        XCTAssertEqual(try text(b, "Box/sub/b.txt"), "world")
        XCTAssertFalse(try names(b).contains("Box/a.txt"))
    }

    func testUpdateModeNeverMixesPasswords() throws {
        let src = try sample()
        let a = try make("u.7z", password: "pw", from: src)
        try write("later", src.appendingPathComponent("c.txt"))
        var o = CreateOptions(); o.format = .sevenZip; o.update = .addReplace
        XCTAssertThrowsError(try creator.create(from: [src], at: a, options: o)) {
            XCTAssertEqual($0 as? ArchiveError, .passwordRequired(name: "u.7z"))
        }
        o.password = "other"
        XCTAssertThrowsError(try creator.create(from: [src], at: a, options: o))
        o.password = "pw"
        let r = try creator.create(from: [src], at: a, options: o)
        XCTAssertTrue(r.updated)
        XCTAssertEqual(try text(a, "Box/c.txt", ["pw"]), "later")
        XCTAssertThrowsError(try names(a))   // names stay encrypted
        // A password can't be added to an unprotected archive by updating it.
        let plain = try make("plain-u.7z", from: src)
        XCTAssertThrowsError(try creator.create(from: [src], at: plain, options: o)) {
            guard case .other(let m)? = $0 as? ArchiveError else { return XCTFail("\($0)") }
            XCTAssertTrue(m.contains("Set Password"), m)
        }
    }
}
