import Foundation

/// Every user-facing string goes through here so it can be translated later (Localizable.strings in the app bundle).
/// "{app}" in a string stands for the app's name (APP_NAME in app.env), so no message spells the name out.
public func L(_ s: String) -> String {
    let t = NSLocalizedString(s, bundle: .main, comment: "")
    return t.contains("{app}") ? t.replacingOccurrences(of: "{app}", with: AppIdentity.name) : t
}

/// `L()` with values filled in: "%@" and "%d" placeholders, as in `String(format:)`.
public func L(_ s: String, _ args: CVarArg...) -> String {
    String(format: L(s), arguments: args)
}

/// Names and identifiers the build wrote into Info.plist from app.env. Code never spells the product name out.
public enum AppIdentity {
    /// The app bundle. The command-line tool sets it to the app it lives in when started through a link.
    nonisolated(unsafe) public static var bundle: Bundle = .main
    public static var info: [String: Any] { bundle.infoDictionary ?? [:] }
    /// The name people see. Falls back to a neutral word when running outside the app bundle (tests, `swift run`).
    public static var name: String {
        info["ArchiverAppName"] as? String ?? info["CFBundleDisplayName"] as? String ?? "Archiver"
    }
    public static var bundleID: String { bundle.bundleIdentifier ?? StableIDs.fallbackBundleID }
    public static var version: String { info["CFBundleShortVersionString"] as? String ?? "0.0.0" }
    public static var homeURL: URL? { (info["ArchiverHomeURL"] as? String).flatMap { $0.isEmpty ? nil : URL(string: $0) } }
    public static var sourceURL: URL? { (info["ArchiverSourceURL"] as? String).flatMap { $0.isEmpty ? nil : URL(string: $0) } }
    public static var urlScheme: String { info["ArchiverURLScheme"] as? String ?? "archiver" }
    /// The command-line tool's name inside Contents/MacOS (and of its link in /usr/local/bin).
    public static var cliName: String { info["ArchiverCLIName"] as? String ?? urlScheme }
    public static var copyright: String { info["NSHumanReadableCopyright"] as? String ?? "" }
}

/// Identifiers that locate user data. They never change, even if the app is renamed (renaming edits app.env only).
public enum StableIDs {
    /// Used only outside the app bundle (unit tests, `swift run`), where Info.plist has no bundle id.
    public static let fallbackBundleID = "app.grabwell.archiver"
    /// Hidden folder an extraction writes into before moving the result into place (inside the destination folder).
    public static let stagingPrefix = ".archiver-extract-"
    /// Hidden temporary file a new or changed archive is written to before it replaces the real name.
    public static let partialPrefix = ".archiver-partial-"
    /// Settings key holding all settings as one JSON value.
    public static let settingsKey = "settings.v1"
    /// Folder name under ~/Library/Application Support (the bundle id, so it survives a rename).
    public static func supportFolder(bundleID: String = AppIdentity.bundleID) -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent(bundleID, isDirectory: true)
    }
}

/// "1 item" / "3 items" (desk test: the status bar said "1 items").
public func itemCount(_ n: Int) -> String { n == 1 ? L("1 item") : L("%d items", n) }
/// "1 file" / "3 files".
public func fileCount(_ n: Int) -> String { n == 1 ? L("1 file") : L("%d files", n) }
/// "1 folder" / "3 folders".
public func folderCount(_ n: Int) -> String { n == 1 ? L("1 folder") : L("%d folders", n) }
