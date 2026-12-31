import XCTest
@testable import ArchiverCore

/// M7: password rules and generator, the saved-passwords list and its lock, session passwords, ZIP encryption
/// methods, skipping encrypted files, Check Password, Set Password (ZIP and 7z), encrypted disk images and .aea.
final class PasswordTests: XCTestCase {
    var tmp: URL!
    var creator: Creator!
    var extractor: Extractor!
    var staging: StagingRegistry!

    override func setUpWithError() throws {
        tmp = FileManager.default.temporaryDirectory.appendingPathComponent("archiver-pw-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        staging = StagingRegistry(folder: tmp.appendingPathComponent("support"))
        creator = Creator(staging: staging, trash: { _ in })
        extractor = Extractor(staging: staging, trash: { _ in })
    }
    override func tearDownWithError() throws { Extractor.removeTree(tmp, fm: .default) }

    func source() throws -> URL {
        let src = tmp.appendingPathComponent("src/Box", isDirectory: true)
        if FileManager.default.fileExists(atPath: src.path) { return src }
        try FileManager.default.createDirectory(at: src.appendingPathComponent("sub"), withIntermediateDirectories: true)
        try Data(String(repeating: "secret text ", count: 100).utf8).write(to: src.appendingPathComponent("a.txt"))
        try Data("bee".utf8).write(to: src.appendingPathComponent("sub/b.txt"))
        return src
    }
    func make(_ name: String, _ format: CreateFormat, password: String? = nil, zip: ZipEncryption = .aes256, names: Bool = true) throws -> URL {
        var o = CreateOptions(); o.format = format; o.password = password; o.zipEncryption = zip; o.encryptNames = names
        return try creator.create(from: [try source()], at: tmp.appendingPathComponent(name), options: o).archive
    }
    func text(_ u: URL, _ path: String, _ pw: [String] = []) throws -> String? {
        let cache = EntryCache(folder: tmp.appendingPathComponent("cache-" + UUID().uuidString), staging: staging)
        return try cache.take([path], from: u, passwords: pw).urls.first.flatMap { try? String(contentsOf: $0, encoding: .utf8) }
    }

    func testStrengthWarningsAndGenerator() {
        XCTAssertEqual(PasswordRules.strength(""), .veryWeak)
        XCTAssertEqual(PasswordRules.strength("password"), .veryWeak)
        XCTAssertEqual(PasswordRules.strength("aaaaaaaaaaaa"), .veryWeak)
        XCTAssertEqual(PasswordRules.strength("sunset"), .weak)
        XCTAssertEqual(PasswordRules.strength("Sunset42!"), .good)
        XCTAssertEqual(PasswordRules.strength("correct horse battery"), .strong)
        XCTAssertTrue(PasswordRules.warnings("abc", format: .zip).contains { $0.contains("8 characters") })
        XCTAssertTrue(PasswordRules.warnings("pässwörd-long", format: .zip, zipEncryption: .zipCrypto).contains { $0.contains("ZipCrypto") })
        XCTAssertTrue(PasswordRules.warnings(" spaced out ", format: .sevenZip).contains { $0.contains("space") })
        XCTAssertTrue(PasswordRules.warnings("pässwörd-long", format: .sevenZip).isEmpty)
        let g = PasswordRules.generate(length: 24)
        XCTAssertEqual(g.count, 24)
        XCTAssertNotEqual(g, PasswordRules.generate(length: 24))
        let plain = PasswordRules.generate(length: 64, lettersAndDigitsOnly: true)
        XCTAssertTrue(plain.allSatisfy { $0.isLetter || $0.isNumber })
        XCTAssertFalse(plain.contains { "0O1lI".contains($0) })
        XCTAssertEqual(PasswordRules.generate(length: 1).count, 4)
        XCTAssertEqual(PasswordRules.generate(length: 500).count, 64)
    }

    func testWrongPasswordWordingByFormat() throws {
        XCTAssertTrue(PasswordRules.canCheckQuickly(tmp.appendingPathComponent("x.zip")))
        XCTAssertFalse(PasswordRules.canCheckQuickly(tmp.appendingPathComponent("x.7z")))
        XCTAssertFalse(PasswordRules.canCheckQuickly(tmp.appendingPathComponent("x.7z.002")))
        XCTAssertTrue(PasswordRules.retryText(archiveName: "x.7z", quick: false).contains("damaged"))
        XCTAssertFalse(PasswordRules.retryText(archiveName: "x.zip", quick: true).contains("damaged"))
    }

    func testVaultLocksAndOrders() throws {
        let store = MemorySecretStore([SavedPassword(label: "work", password: "w0rk")])
        let v = PasswordVault(store: store)
        let zip = URL(fileURLWithPath: "/x.zip"), rar = URL(fileURLWithPath: "/x.rar")
        XCTAssertTrue(v.isLocked)
        XCTAssertEqual(v.candidates(for: zip, rule: .always), [])
        XCTAssertThrowsError(try v.add(SavedPassword(label: "", password: "nope")))
        let t0 = Date()
        XCTAssertTrue(v.unlock(now: t0))
        XCTAssertEqual(store.loads, 1)
        try v.add(SavedPassword(label: "home", password: "h0me", isDefault: true), now: t0)
        try v.add(SavedPassword(label: "again", password: "w0rk"), now: t0)   // same password: relabelled, not doubled
        XCTAssertEqual(v.items.map(\.label), ["again", "home"])
        XCTAssertEqual(v.defaultPassword, "h0me")
        try v.move(from: 1, to: 0, now: t0)
        XCTAssertEqual(store.list.map(\.password), ["h0me", "w0rk"])
        XCTAssertEqual(v.candidates(for: zip, rule: .always, now: t0), ["h0me", "w0rk"])
        XCTAssertEqual(v.candidates(for: rar, rule: .exceptRAR, now: t0), [])
        XCTAssertEqual(v.candidates(for: zip, rule: .never, now: t0), [])
        try v.remove(v.items[0].id, now: t0)
        XCTAssertNil(v.defaultPassword)
        v.autoLockAfter = 300
        XCTAssertFalse(v.lockIfIdle(now: t0.addingTimeInterval(299)))
        XCTAssertTrue(v.lockIfIdle(now: t0.addingTimeInterval(301)))
        XCTAssertTrue(v.isLocked && v.items.isEmpty)
        // An administrator's policy: nothing is unlocked or saved.
        let locked = PasswordVault(store: store)
        locked.forbidden = true
        XCTAssertFalse(locked.unlock())
    }

    func testSessionPasswordsKeepOpeningAndCreatingApart() {
        let s = SessionPasswords()
        s.keepForOpening("one"); s.keepForOpening("two"); s.keepForOpening("one")
        XCTAssertEqual(s.forOpening, ["one", "two"])
        s.demote("one")
        XCTAssertEqual(s.forOpening, ["two", "one"])
        XCTAssertNil(s.forCreating)
        s.forget()
        XCTAssertTrue(s.forOpening.isEmpty)
    }

    func testZipEncryptionMethods() throws {
        for m in ZipEncryption.allCases {
            let z = try make("m-\(m.rawValue).zip", .zip, password: "pw", zip: m)
            let entry = ZipDirectory.read(z)?.entries.first { $0.name == "Box/a.txt" }
            XCTAssertEqual(entry?.encrypted, true, "\(m)")
            XCTAssertEqual(entry?.aes, m != .zipCrypto, "\(m)")
            XCTAssertEqual(try text(z, "Box/sub/b.txt", ["pw"]), "bee", "\(m)")
        }
    }

    func testSkipEncryptedAndCheckPassword() throws {
        let z = try make("s.zip", .zip, password: "pw")
        var o = ExtractOptions(); o.skipEncrypted = true
        let x = tmp.appendingPathComponent("x", isDirectory: true)
        let r = try extractor.extract(z, into: x, options: o)
        XCTAssertTrue(r.notes.contains { $0.kind == .skippedEncrypted && $0.path.hasSuffix("a.txt") })
        XCTAssertFalse(FileManager.default.fileExists(atPath: x.appendingPathComponent("Box/a.txt").path))
        let t = try Inspector.test(z, skipEncrypted: true)
        XCTAssertTrue(t.isOK)
        XCTAssertEqual(t.skippedEncrypted, 2)

        XCTAssertEqual(try Inspector.checkPassword(z, password: "pw"), .correct)
        XCTAssertEqual(try Inspector.checkPassword(z, password: "bad"), .wrong)
        let s7 = try make("c.7z", .sevenZip, password: "pw")
        XCTAssertEqual(try Inspector.checkPassword(s7, password: "pw"), .correct)
        XCTAssertEqual(try Inspector.checkPassword(s7, password: "bad"), .wrong)
        let d7 = try make("d.7z", .sevenZip, password: "pw", names: false)
        XCTAssertEqual(try Inspector.checkPassword(d7, password: "bad"), .wrong)
        let plain = try make("p.zip", .zip)
        XCTAssertEqual(try Inspector.checkPassword(plain, password: "any"), .notNeeded)
    }

    func testSetChangeAndRemovePasswordZip() throws {
        let z = try make("z.zip", .zip)
        _ = try creator.edit(ArchiveEdit(protection: Protection(password: "new", zipEncryption: .aes128)), archive: z)
        XCTAssertEqual(ZipDirectory.read(z)?.entries.filter { !$0.name.hasSuffix("/") }.allSatisfy { $0.encrypted && $0.aes }, true)
        XCTAssertEqual(try text(z, "Box/a.txt", ["new"]), String(repeating: "secret text ", count: 100))
        _ = try creator.edit(ArchiveEdit(protection: Protection(password: "newer")), archive: z, password: "new")
        XCTAssertEqual(try Inspector.checkPassword(z, password: "newer"), .correct)
        XCTAssertEqual(try Inspector.checkPassword(z, password: "new"), .wrong)
        _ = try creator.edit(ArchiveEdit(protection: Protection(password: nil)), archive: z, password: "newer")
        XCTAssertEqual(ZipDirectory.read(z)?.entries.contains { $0.encrypted }, false)
        XCTAssertEqual(try text(z, "Box/sub/b.txt"), "bee")
        // tar can't hold one.
        let t = try make("t.tar.gz", .tarGz)
        XCTAssertThrowsError(try creator.edit(ArchiveEdit(protection: Protection(password: "x")), archive: t))
    }

    func testSetChangeAndRemovePassword7z() throws {
        let a = try make("s.7z", .sevenZip)
        let r = try creator.edit(ArchiveEdit(protection: Protection(password: "one")), archive: a)
        XCTAssertTrue(r.notes.contains("The password was set."), "\(r.notes)")
        XCTAssertThrowsError(try Inspector.list(a))   // names hidden
        XCTAssertEqual(try text(a, "Box/a.txt", ["one"]), String(repeating: "secret text ", count: 100))
        _ = try creator.edit(ArchiveEdit(protection: Protection(password: "two", encryptNames: false)), archive: a, password: "one")
        XCTAssertEqual(try Inspector.list(a).1.count, 4)   // names visible now
        XCTAssertEqual(try Inspector.checkPassword(a, password: "two"), .correct)
        XCTAssertThrowsError(try creator.edit(ArchiveEdit(protection: Protection(password: nil)), archive: a, password: "wrong"))
        _ = try creator.edit(ArchiveEdit(protection: Protection(password: nil)), archive: a, password: "two")
        XCTAssertFalse(SevenZip.needsSDK(a))
        XCTAssertEqual(try text(a, "Box/sub/b.txt"), "bee")
        XCTAssertFalse(try FileManager.default.contentsOfDirectory(atPath: tmp.path).contains {
            $0.hasPrefix(StableIDs.partialPrefix) || $0.hasPrefix(StableIDs.stagingPrefix)
        })
    }

    func testEncryptedDiskImageAndAEA() throws {
        let d = try make("Box.dmg", .dmg, password: "disk-pw")
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil")
        p.arguments = ["isencrypted", d.path]
        let out = Pipe(); p.standardOutput = out; p.standardError = Pipe()
        try p.run(); p.waitUntilExit()
        let said = String(data: out.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        XCTAssertTrue(said.contains("encrypted: YES"), said)

        XCTAssertThrowsError(try make("Box.aea", .aea))   // needs a password
        XCTAssertThrowsError(try make("Short.aea", .aea, password: "only-19-characters!"))
        let pw = "twenty-characters-ok"
        XCTAssertTrue(PasswordRules.warnings("short", format: .aea).contains { $0.contains("20") })
        let e = try make("Box2.aea", .aea, password: pw)
        XCTAssertEqual(e.pathExtension, "aea")
        let plain = tmp.appendingPathComponent("back.aar")
        XCTAssertThrowsError(try AppleEncrypted.decrypt(e, to: plain, password: "wrong-but-long-enough-pw")) {
            XCTAssertEqual($0 as? ArchiveError, .wrongPassword(name: "Box2.aea"))
        }
        try AppleEncrypted.decrypt(e, to: plain, password: pw)
        let x = tmp.appendingPathComponent("aea-x", isDirectory: true)
        try FileManager.default.createDirectory(at: x, withIntermediateDirectories: true)
        try Creator.run("/usr/bin/aa", ["extract", "-i", plain.path, "-d", x.path], cancel: CancelToken())
        XCTAssertEqual(try String(contentsOf: x.appendingPathComponent("Box/sub/b.txt"), encoding: .utf8), "bee")
    }
}
