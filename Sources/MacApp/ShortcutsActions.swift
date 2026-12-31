import AppIntents
import Foundation


// Shortcuts actions (M10, G-A11.43, G-A1.8). This file stands alone (Foundation and AppIntents only): the build
// compiles it once more by itself to extract the actions' metadata, which SwiftPM doesn't do (scripts/build-app.sh).
// The app connects the actions to its jobs through ShortcutsBridge at launch.

/// Set by the app at launch; each call runs an ordinary job and returns when it is done.
enum ShortcutsBridge {
    nonisolated(unsafe) static var compress: ((_ files: [URL], _ format: String?, _ folder: URL?, _ name: String?, _ password: String?) async throws -> URL)?
    nonisolated(unsafe) static var extract: ((_ archives: [URL], _ folder: URL?, _ password: String?) async throws -> [URL])?
    nonisolated(unsafe) static var test: ((_ archives: [URL], _ password: String?) async throws -> [Bool])?
    nonisolated(unsafe) static var list: ((_ archive: URL, _ password: String?) throws -> [String])?
    nonisolated(unsafe) static var info: ((_ archive: URL, _ password: String?) throws -> String)?
    nonisolated(unsafe) static var open: ((_ archives: [URL]) -> Void)?
}

struct ShortcutsActionError: Error, CustomLocalizedStringResourceConvertible {
    var message: String
    var localizedStringResource: LocalizedStringResource { LocalizedStringResource(stringLiteral: message) }
}

enum ShortcutsArchiveFormat: String, AppEnum {
    case zip, sevenZip = "7z", tarGz = "tgz", tarXz = "txz", tarZst = "tzst", tarBz2 = "tbz2", tar
    static let typeDisplayRepresentation: TypeDisplayRepresentation = "Archive Format"
    static let caseDisplayRepresentations: [ShortcutsArchiveFormat: DisplayRepresentation] = [
        .zip: "ZIP", .sevenZip: "7z", .tarGz: "tar.gz", .tarXz: "tar.xz", .tarZst: "tar.zst", .tarBz2: "tar.bz2", .tar: "tar",
    ]
}

/// File URLs for what Shortcuts passes; data without a file (from another app) is written to a temporary folder.
func shortcutsURLs(_ files: [IntentFile]) throws -> [URL] {
    try files.map { f in
        if let u = f.fileURL { return u }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("shortcuts-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let u = dir.appendingPathComponent(f.filename.isEmpty ? "item" : f.filename)
        try f.data.write(to: u)
        return u
    }
}

func shortcutsBridge<T>(_ f: T?) throws -> T {
    guard let f else { throw ShortcutsActionError(message: "The app isn't ready yet. Try again in a moment.") }
    return f
}

struct CompressFilesAction: AppIntent {
    static let title: LocalizedStringResource = "Compress Files"
    static let description = IntentDescription("Compresses files and folders into a new archive, with the default preset for anything not set here.")

    @Parameter(title: "Files") var files: [IntentFile]
    @Parameter(title: "Format", default: .zip) var format: ShortcutsArchiveFormat
    @Parameter(title: "Move Archive To") var folder: IntentFile?
    @Parameter(title: "Archive Name") var name: String?
    @Parameter(title: "Password") var password: String?

    static var parameterSummary: some ParameterSummary {
        Summary("Compress \(\.$files) as \(\.$format)") {
            \.$folder
            \.$name
            \.$password
        }
    }

    func perform() async throws -> some IntentResult & ReturnsValue<IntentFile> {
        guard !files.isEmpty else { throw ShortcutsActionError(message: "There are no items to compress.") }
        let urls = try shortcutsURLs(files)
        let out = try await shortcutsBridge(ShortcutsBridge.compress)(urls, format.rawValue, folder?.fileURL, name, password)
        return .result(value: IntentFile(fileURL: out))
    }
}

struct ExtractArchiveAction: AppIntent {
    static let title: LocalizedStringResource = "Extract Archive"
    static let description = IntentDescription("Extracts archives next to themselves, or into a folder.")

    @Parameter(title: "Archives") var archives: [IntentFile]
    @Parameter(title: "Into Folder") var folder: IntentFile?
    @Parameter(title: "Password") var password: String?

    static var parameterSummary: some ParameterSummary {
        Summary("Extract \(\.$archives)") {
            \.$folder
            \.$password
        }
    }

    func perform() async throws -> some IntentResult & ReturnsValue<[IntentFile]> {
        let urls = try shortcutsURLs(archives)
        let out = try await shortcutsBridge(ShortcutsBridge.extract)(urls, folder?.fileURL, password)
        return .result(value: out.map { IntentFile(fileURL: $0) })
    }
}

struct TestArchiveAction: AppIntent {
    static let title: LocalizedStringResource = "Test Archive"
    static let description = IntentDescription("Checks archives for damage. True when an archive has no errors.")

    @Parameter(title: "Archives") var archives: [IntentFile]
    @Parameter(title: "Password") var password: String?

    func perform() async throws -> some IntentResult & ReturnsValue<[Bool]> {
        let urls = try shortcutsURLs(archives)
        return .result(value: try await shortcutsBridge(ShortcutsBridge.test)(urls, password))
    }
}

struct ListArchiveContentsAction: AppIntent {
    static let title: LocalizedStringResource = "List Archive Contents"
    static let description = IntentDescription("The paths inside an archive; folders end in a slash.")

    @Parameter(title: "Archive") var archive: IntentFile
    @Parameter(title: "Password") var password: String?

    func perform() async throws -> some IntentResult & ReturnsValue<[String]> {
        let url = try shortcutsURLs([archive])[0]
        return .result(value: try shortcutsBridge(ShortcutsBridge.list)(url, password))
    }
}

struct GetArchiveInfoAction: AppIntent {
    static let title: LocalizedStringResource = "Get Archive Info"
    static let description = IntentDescription("The format, counts, sizes, whether it is encrypted, and the comment, as text.")

    @Parameter(title: "Archive") var archive: IntentFile
    @Parameter(title: "Password") var password: String?

    func perform() async throws -> some IntentResult & ReturnsValue<String> {
        let url = try shortcutsURLs([archive])[0]
        return .result(value: try shortcutsBridge(ShortcutsBridge.info)(url, password))
    }
}

struct OpenArchiveAction: AppIntent {
    static let title: LocalizedStringResource = "Open Archive"
    static let description = IntentDescription("Opens archives in their own windows.")
    static let openAppWhenRun = true

    @Parameter(title: "Archives") var archives: [IntentFile]

    @MainActor
    func perform() async throws -> some IntentResult {
        let urls = try shortcutsURLs(archives)
        try shortcutsBridge(ShortcutsBridge.open)(urls)
        return .result()
    }
}
