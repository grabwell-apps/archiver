import XCTest
@testable import ArchiverCore

/// M11: update checks and the settings store's export, import, expert and locked values.
final class ShellTests: XCTestCase {
    func testVersionOrder() {
        XCTAssertEqual(UpdateCheck.compare("1.10.0", "1.9.2"), .orderedDescending)
        XCTAssertEqual(UpdateCheck.compare("v1.0", "1.0.0"), .orderedSame)
        XCTAssertEqual(UpdateCheck.compare("1.0.0", "1.0.0-beta.2"), .orderedDescending)
        XCTAssertEqual(UpdateCheck.compare("1.0.0-beta.2", "1.0.0-beta.10"), .orderedAscending)
        XCTAssertEqual(UpdateCheck.compare("0.1.0", "0.2"), .orderedAscending)
    }

    func testFeedAndNewest() {
        let json = """
        [{"tag_name":"v0.3.0","name":"","body":"Notes","html_url":"https://x.invalid/3","prerelease":false},
         {"tag_name":"v0.4.0-beta.1","html_url":"https://x.invalid/4b","prerelease":true},
         {"tag_name":"v9.0.0","html_url":"https://x.invalid/9","draft":true},
         {"name":"no tag","html_url":"https://x.invalid/n"}]
        """
        let r = UpdateCheck.parse(Data(json.utf8))
        XCTAssertEqual(r.map(\.version), ["0.3.0", "0.4.0-beta.1"], "drafts and untagged entries are left out")
        XCTAssertEqual(r.first?.name, "v0.3.0", "an empty name falls back to the tag")
        XCTAssertEqual(UpdateCheck.newest(r, current: "0.2.0", includePrereleases: false, skipped: "")?.version, "0.3.0")
        XCTAssertEqual(UpdateCheck.newest(r, current: "0.2.0", includePrereleases: true, skipped: "")?.version, "0.4.0-beta.1")
        XCTAssertNil(UpdateCheck.newest(r, current: "0.2.0", includePrereleases: false, skipped: "0.3.0"), "a skipped version")
        XCTAssertNil(UpdateCheck.newest(r, current: "0.3.0", includePrereleases: false, skipped: ""), "nothing newer")
        XCTAssertEqual(UpdateCheck.parse(Data("{\"tag_name\":\"1.0\",\"html_url\":\"https://x.invalid\"}".utf8)).count, 1, "a single release")
        XCTAssertTrue(UpdateCheck.parse(Data("not json".utf8)).isEmpty)
        let now = Date()
        XCTAssertTrue(UpdateCheck.isDue(last: 0, now: now))
        XCTAssertFalse(UpdateCheck.isDue(last: now.timeIntervalSince1970 - 3600, now: now))
    }

    func testExportImport() throws {
        var s = Settings.defaults
        s.errorLimit = 7
        s.dockIcon = .never
        let data = SettingsStore.export(s)
        let back = try XCTUnwrap(SettingsStore.importSettings(data))
        XCTAssertEqual(back.errorLimit, 7)
        XCTAssertEqual(back.dockIcon, .never)
        XCTAssertNil(SettingsStore.importSettings(Data("{\"errorLimit\":3}".utf8)), "a file without the marker isn't settings")
        // An older file without newer keys takes the defaults for them.
        let partial = try JSONSerialization.data(withJSONObject: ["_format": SettingsStore.exportFormat, "errorLimit": 4])
        let p = try XCTUnwrap(SettingsStore.importSettings(partial))
        XCTAssertEqual(p.errorLimit, 4)
        XCTAssertEqual(p.quitAfterJobs, Settings.defaults.quitAfterJobs)
    }

    func testExpertAndLocked() {
        let (d, suite) = ScratchDefaults.make("unittests")
        defer { ScratchDefaults.discard(d, suite: suite) }
        let store = SettingsStore(defaults: d)
        store.readOverrides = { names in
            XCTAssertTrue(names.contains("errorLimit"))
            return (["errorLimit": 3, "soundOnFinish": "maybe"], ["dockProgress": false])
        }
        let s = store.load()
        XCTAssertEqual(s.errorLimit, 3, "expert value")
        XCTAssertEqual(s.soundOnFinish, Settings.defaults.soundOnFinish, "wrong type ignored")
        XCTAssertFalse(s.dockProgress, "locked value")
        var changed = s
        changed.dockProgress = true
        changed.errorLimit = 50
        let fixed = store.imposeLocked(changed)
        XCTAssertFalse(fixed.dockProgress, "a locked value comes back")
        XCTAssertEqual(fixed.errorLimit, 50, "an expert value can be changed")

        // The standard reader: "expert." keys in the domain.
        d.set(12, forKey: "expert.errorLimit")
        let read = SettingsStore.systemOverrides(defaults: d, domain: suite)(["errorLimit", "dockProgress"])
        XCTAssertEqual(read.expert["errorLimit"] as? Int, 12)
        XCTAssertTrue(read.forced.isEmpty, "nothing is managed in a scratch domain")
    }
}

/// M11 part 2: the diagnostic report leaves names out unless allowed.
final class DiagnosticsTests: XCTestCase {
    func testRedact() {
        XCTAssertEqual(Diagnostics.redact("Extracting “Tax 2026.zip” done"), "Extracting “[name].zip” done")
        XCTAssertEqual(Diagnostics.redact("into /Volumes/Work/Client/Out now"), "into [name] now")
        XCTAssertEqual(Diagnostics.redact("file /tmp/a/b.tar.gz"), "file [name].gz")
        XCTAssertEqual(Diagnostics.redact(NSHomeDirectory() + "/Documents/x.7z"), "[name].7z")
        XCTAssertEqual(Diagnostics.redact("1 / 2 files"), "1 / 2 files", "a lone slash stays")
    }

    func testReport() {
        let f = Diagnostics.Facts(app: "App", version: "1.0", build: "7", macOS: "15.0.0", model: "Mac1,1", memoryGB: 8,
                                  engines: ["libarchive 3"], extensions: ["Finder menu: on"])
        var s = Settings.defaults
        s.places = ["/Volumes/Private/Place"]
        s.recentArchiveNames = ["Tax Papers"]
        let lines = (1...300).map { "line \($0) /Users/someone/Secret/f.txt" }.joined(separator: "\n")
        let r = Diagnostics.report(f, settings: s, logs: [("today.log", lines)], includeNames: false)
        XCTAssertFalse(r.contains("Private") || r.contains("Secret") || r.contains("someone") || r.contains("Tax Papers"))
        XCTAssertTrue(r.contains("line 300") && !r.contains("line 100 "), "only the end of each log")
        XCTAssertTrue(r.contains("Mac1,1, 8 GB"))
        let open = Diagnostics.report(f, settings: s, logs: [], includeNames: true)
        XCTAssertTrue(open.contains("/Volumes/Private/Place") && open.contains("Tax Papers"))
    }
}
