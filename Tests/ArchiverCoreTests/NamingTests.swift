import XCTest
@testable import ArchiverCore

final class NamingTests: XCTestCase {
    func testBaseNames() {
        let cases = ["Photos.tar.gz": "Photos", "report.pdf.gz": "report.pdf", "a.zip": "a", "set.7z.001": "set",
                     "movie.part1.rar": "movie", "x.tgz": "x", "noext": "noext", "v1.2.zip": "v1.2", ".hidden.zip": ".hidden"]
        for (k, v) in cases { XCTAssertEqual(ArchiveNaming.baseName(of: URL(fileURLWithPath: "/tmp/" + k)), v, k) }
    }

    func testRawContentNames() {
        XCTAssertEqual(ArchiveNaming.rawContentName(of: URL(fileURLWithPath: "/t/notes.txt.gz")), "notes.txt")
        XCTAssertEqual(ArchiveNaming.rawContentName(of: URL(fileURLWithPath: "/t/data.tgz")), "data.tar")
    }

    func testCleanPaths() {
        XCTAssertEqual(SafePath.clean("a/./b//c"), .ok("a/b/c", changed: nil))
        XCTAssertEqual(SafePath.clean("/etc/passwd"), .ok("etc/passwd", changed: .removedLeadingSlash))
        XCTAssertEqual(SafePath.clean("C:/Windows/x"), .ok("Windows/x", changed: .removedDriveLetter))
        XCTAssertEqual(SafePath.clean("a/../../b"), .refused(.climbsOut))
        XCTAssertEqual(SafePath.clean(".."), .refused(.climbsOut))
        XCTAssertEqual(SafePath.clean("/"), .refused(.empty))
        XCTAssertEqual(SafePath.clean("dir\\file.txt", windowsNames: true), .ok("dir/file.txt", changed: nil))
        XCTAssertEqual(SafePath.clean("..\\..\\x", windowsNames: true), .refused(.climbsOut))
        let long = String(repeating: "é", count: 200) + ".txt"
        guard case .ok(let s, .shortened?) = SafePath.clean(long) else { return XCTFail() }
        XCTAssertLessThanOrEqual(s.utf8.count, 255)
        XCTAssertTrue(s.hasSuffix("….txt"))
    }

    func testLinkTargets() {
        XCTAssertTrue(SafePath.linkStaysInside(linkPath: "a/b/link", target: "../c"))
        XCTAssertTrue(SafePath.linkStaysInside(linkPath: "a/link", target: "../c"))
        XCTAssertFalse(SafePath.linkStaysInside(linkPath: "link", target: "../c"))
        XCTAssertFalse(SafePath.linkStaysInside(linkPath: "a/link", target: "/etc"))
        XCTAssertFalse(SafePath.linkStaysInside(linkPath: "a/link", target: "../../x"))
        XCTAssertFalse(SafePath.linkStaysInside(linkPath: "a/link", target: ""))
    }

    func testDisplayNameEscapesTricks() {
        XCTAssertEqual(SafePath.displayName("invoice\u{202E}fdp.app"), "invoice\\u{202E}fdp.app")
        XCTAssertEqual(SafePath.displayName("a\nb"), "a\\u{A}b")
    }

    func testUniqueNames() throws {
        let d = FileManager.default.temporaryDirectory.appendingPathComponent("uniq-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: d) }
        FileManager.default.createFile(atPath: d.appendingPathComponent("a.tar.gz").path, contents: nil)
        FileManager.default.createFile(atPath: d.appendingPathComponent("a 2.tar.gz").path, contents: nil)
        XCTAssertEqual(ArchiveNaming.unique("a.tar.gz", in: d), "a 3.tar.gz")
        XCTAssertEqual(ArchiveNaming.unique("b", in: d), "b")
    }

    func testSettingsKeepUnknownKeysAndFillMissing() throws {
        let (d, suite) = ScratchDefaults.make("unittests")
        defer { ScratchDefaults.discard(d, suite: suite) }
        d.set(try JSONSerialization.data(withJSONObject: ["copyQuarantine": false, "futureKey": 7]), forKey: StableIDs.settingsKey)
        let store = SettingsStore(defaults: d)
        var s = store.load()
        XCTAssertFalse(s.copyQuarantine)
        XCTAssertEqual(s.folderRule, .whenNeeded)
        s.excludeJunk = false
        store.save(s)
        let raw = try JSONSerialization.jsonObject(with: d.data(forKey: StableIDs.settingsKey)!) as! [String: Any]
        XCTAssertEqual(raw["futureKey"] as? Int, 7)
        XCTAssertEqual(raw["excludeJunk"] as? Bool, false)
    }

    func testJunkAndMasks() {
        XCTAssertTrue(JunkFiles.isJunk(".DS_Store"))
        XCTAssertTrue(JunkFiles.isJunk("._photo.jpg"))
        XCTAssertFalse(JunkFiles.isJunk("photo.jpg"))
        XCTAssertTrue(NameMask.matches("Run.COMMAND", masks: ["*.command"]))
        XCTAssertFalse(NameMask.matches("a.txt", masks: ["*.command", " "]))
    }
}

final class VolumeSetTests: XCTestCase {
    func testVolumeSets() throws {
        let d = FileManager.default.temporaryDirectory.appendingPathComponent("vol-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: d) }
        for n in ["a.7z.001", "a.7z.002", "b.part1.rar", "b.part2.rar", "c.zip", "c.z01", "solo.zip", "other.txt"] {
            FileManager.default.createFile(atPath: d.appendingPathComponent(n).path, contents: nil)
        }
        func names(_ n: String) -> [String] { ArchiveNaming.volumeSet(of: d.appendingPathComponent(n)).map(\.lastPathComponent) }
        XCTAssertEqual(names("a.7z.002"), ["a.7z.001", "a.7z.002"])
        XCTAssertEqual(names("b.part1.rar"), ["b.part1.rar", "b.part2.rar"])
        XCTAssertEqual(names("c.zip"), ["c.z01", "c.zip"])
        XCTAssertEqual(names("solo.zip"), ["solo.zip"])
    }
}
