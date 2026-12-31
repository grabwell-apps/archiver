import CoreServices
import CSpotlightImporter
import XCTest
@testable import ArchiverCore
@testable import SpotlightImporter

/// The Spotlight importer plug-in (G-A8.31), driven the way Spotlight drives it: the factory, QueryInterface for the
/// importer interface, then the import call. Nothing is registered with Spotlight.
final class ImporterTests: XCTestCase {
    let importerType = CFUUIDCreateFromString(nil, "8B08C4BF-415B-11D8-B3F9-0003936726FC" as CFString)!
    let importerInterface = CFUUIDCreateFromString(nil, "6EBC27C4-899C-11D8-84AE-0003936726FC" as CFString)!
    var tmp: URL!

    override func setUpWithError() throws {
        tmp = FileManager.default.temporaryDirectory.appendingPathComponent("archiver-mdi-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws { Extractor.removeTree(tmp, fm: .default) }

    /// Imports `file` through the plug-in interface; returns what it said and the attributes it set.
    func importThroughPlugIn(_ file: URL, type: String) throws -> (Bool, NSMutableDictionary) {
        let instance = try XCTUnwrap(GrabwellArchiverImporterFactory(kCFAllocatorDefault, importerType), "the factory makes an importer")
        let iface = instance.assumingMemoryBound(to: UnsafeMutablePointer<MDImporterInterfaceStruct>.self).pointee
        var asked: LPVOID?
        XCTAssertEqual(iface.pointee.QueryInterface(instance, CFUUIDGetUUIDBytes(importerInterface), &asked), S_OK)
        XCTAssertEqual(asked, instance)
        var other: LPVOID?
        XCTAssertNotEqual(iface.pointee.QueryInterface(instance, CFUUIDGetUUIDBytes(CFUUIDCreate(nil)), &other), S_OK, "unknown interfaces are refused")
        let attributes = NSMutableDictionary()
        let ok = iface.pointee.ImporterImportData(instance, attributes as CFMutableDictionary, type as CFString, file.path as CFString)
        XCTAssertEqual(iface.pointee.Release(instance), 1)
        XCTAssertEqual(iface.pointee.Release(instance), 0)
        return (ok.boolValue, attributes)
    }

    func testOtherTypesAreRefusedByTheFactory() {
        XCTAssertNil(GrabwellArchiverImporterFactory(kCFAllocatorDefault, CFUUIDCreate(nil)))
    }

    func testNamesInsideA7zAreIndexed() throws {
        let a = tmp.appendingPathComponent("Box.7z")
        try TestArchives.write([.file("ledger/quokka-2026.txt", Data("q".utf8)), .file("readme.md", Data("r".utf8))], kind: .sevenZip, to: a)
        let (ok, attributes) = try importThroughPlugIn(a, type: "org.7-zip.7-zip-archive")
        XCTAssertTrue(ok)
        let text = try XCTUnwrap(attributes["kMDItemTextContent"] as? String)
        XCTAssertTrue(text.contains("quokka-2026.txt") && text.contains("readme.md"), text)
    }

    func testNotAnArchiveSetsNothing() throws {
        let f = tmp.appendingPathComponent("fake.7z")
        try Data("not an archive".utf8).write(to: f)
        let (ok, attributes) = try importThroughPlugIn(f, type: "org.7-zip.7-zip-archive")
        XCTAssertFalse(ok)
        XCTAssertNil(attributes["kMDItemTextContent"])
    }
}
