import XCTest
@testable import ArchiverCore
final class VersionTests: XCTestCase {
    func testLibarchiveHasCompressionLibraries() {
        let v = EngineInfo.libarchiveVersion
        XCTAssertTrue(v.contains("libarchive 3.8.12"), v)
        for lib in ["zlib", "liblzma", "bz2lib", "libzstd", "liblz4"] { XCTAssertTrue(v.contains(lib), "\(lib) missing: \(v)") }
    }
}
