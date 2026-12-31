import Foundation

// Settings types for the archive window (M5).

/// View modes (G-A3.5): ⌘1–⌘4.
public enum ViewMode: String, Codable, CaseIterable, Sendable {
    case list, outline, columns, icons
    public var label: String {
        switch self {
        case .list: return L("as List")
        case .outline: return L("as Outline")
        case .columns: return L("as Columns")
        case .icons: return L("as Icons")
        }
    }
}

public enum TextSize: String, Codable, CaseIterable, Sendable {
    case small, medium, large
    public var points: Double { self == .small ? 11 : (self == .medium ? 13 : 15) }
    public var label: String { self == .small ? L("Small") : (self == .medium ? L("Medium") : L("Large")) }
}

/// What appears when the app opens with no archive (G-A9.9, G-A11.3).
public enum LaunchWindow: String, Codable, CaseIterable, Sendable {
    case startWindow, nothing
    public var label: String { self == .startWindow ? L("The start window") : L("Nothing") }
}

/// Everything the window remembers about its layout (G-A9.16, G-A11.9).
public struct WindowLayout: Codable, Equatable, Sendable {
    public var viewMode: ViewMode = .list
    public var showSidebar = true
    public var showPreview = false
    public var showInfo = false
    public var showPathBar = true
    public var showStatusBar = true
    public var flat = false
    public var columns: [ListColumn] = ListColumn.standard
    public var columnWidths: [String: Double] = [:]
    public var sortColumn: ListColumn = .name
    public var sortAscending = true
    public var sidebarWidth: Double = 200
    public var previewWidth: Double = 300
    public var frame: String = ""
    public init() {}

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = WindowLayout()
        viewMode = (try? c.decodeIfPresent(ViewMode.self, forKey: .viewMode)) ?? d.viewMode
        showSidebar = (try? c.decodeIfPresent(Bool.self, forKey: .showSidebar)) ?? d.showSidebar
        showPreview = (try? c.decodeIfPresent(Bool.self, forKey: .showPreview)) ?? d.showPreview
        showInfo = (try? c.decodeIfPresent(Bool.self, forKey: .showInfo)) ?? d.showInfo
        showPathBar = (try? c.decodeIfPresent(Bool.self, forKey: .showPathBar)) ?? d.showPathBar
        showStatusBar = (try? c.decodeIfPresent(Bool.self, forKey: .showStatusBar)) ?? d.showStatusBar
        flat = (try? c.decodeIfPresent(Bool.self, forKey: .flat)) ?? d.flat
        columns = (try? c.decodeIfPresent([ListColumn].self, forKey: .columns)) ?? d.columns
        columnWidths = (try? c.decodeIfPresent([String: Double].self, forKey: .columnWidths)) ?? d.columnWidths
        sortColumn = (try? c.decodeIfPresent(ListColumn.self, forKey: .sortColumn)) ?? d.sortColumn
        sortAscending = (try? c.decodeIfPresent(Bool.self, forKey: .sortAscending)) ?? d.sortAscending
        sidebarWidth = (try? c.decodeIfPresent(Double.self, forKey: .sidebarWidth)) ?? d.sidebarWidth
        previewWidth = (try? c.decodeIfPresent(Double.self, forKey: .previewWidth)) ?? d.previewWidth
        frame = (try? c.decodeIfPresent(String.self, forKey: .frame)) ?? d.frame
    }
}

/// An archive window to reopen at launch (G-A9.16).
public struct SavedWindow: Codable, Equatable, Sendable {
    public var archive: String
    public var folder: String
    public var layout: WindowLayout
    public init(archive: String, folder: String, layout: WindowLayout) { self.archive = archive; self.folder = folder; self.layout = layout }
}

/// A place inside an archive (G-A3.26, G-A11.16).
public struct ArchiveBookmark: Codable, Equatable, Sendable, Identifiable {
    public var id = UUID()
    public var name: String
    public var archive: String
    public var folder: String
    public init(name: String, archive: String, folder: String) { self.name = name; self.archive = archive; self.folder = folder }
}

/// What double-clicking an entry does, by name pattern (G-A4.9).
public enum EntryAction: String, Codable, CaseIterable, Sendable {
    case open, preview, quickLook, extract, openWith
    public var label: String {
        switch self {
        case .open: return L("Open in its app")
        case .preview: return L("Show in the viewer")
        case .quickLook: return L("Quick Look")
        case .extract: return L("Extract it")
        case .openWith: return L("Open with a chosen app")
        }
    }
}

public struct OpenRule: Codable, Equatable, Sendable, Identifiable {
    public var id = UUID()
    /// Name masks, comma-separated ("*.txt, *.md").
    public var pattern: String
    public var action: EntryAction
    /// For `.openWith`: the app's path.
    public var app: String = ""
    public init(pattern: String, action: EntryAction, app: String = "") { self.pattern = pattern; self.action = action; self.app = app }

    public func matches(_ name: String) -> Bool {
        let masks = pattern.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        return NameMask.matches(name, masks: masks)
    }

    /// The first rule for a name, or nil for the default (open in its app).
    public static func action(for name: String, rules: [OpenRule]) -> OpenRule? { rules.first { $0.matches(name) } }
}

/// Programs and scripts: opening one from an archive asks first (G-A4.11).
public enum ProgramCheck {
    public static let extensions: Set<String> = [
        "app", "command", "sh", "zsh", "bash", "csh", "ksh", "tool", "scpt", "scptd", "applescript", "workflow",
        "action", "pkg", "mpkg", "terminal", "jar", "py", "pl", "rb", "js", "jxa", "osax", "kext", "prefpane",
        "saver", "qlgenerator", "mdimporter", "plugin", "bundle", "dylib", "so", "exe", "bat", "cmd", "msi", "inetloc",
        "webloc", "fileloc", "url", "desktop", "shortcut", "dmg", "iso",
    ]

    /// Whether opening `name` runs code (or hands the system something that can).
    public static func isProgram(_ name: String, permissions: UInt32?) -> Bool {
        if extensions.contains((name as NSString).pathExtension.lowercased()) { return true }
        if let p = permissions, p & 0o111 != 0, (name as NSString).pathExtension.isEmpty { return true }
        return false
    }
}

public extension Settings {
    /// Adds an archive to Open Recent (G-A3.25), newest first, at most 20; nothing when history is off.
    mutating func noteRecent(_ url: URL) {
        guard keepHistory else { return }
        recentArchives.removeAll { $0 == url.path }
        recentArchives.insert(url.path, at: 0)
        if recentArchives.count > 20 { recentArchives.removeLast(recentArchives.count - 20) }
    }
}
