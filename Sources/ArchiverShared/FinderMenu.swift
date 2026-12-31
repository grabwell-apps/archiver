import Foundation

// Shared by the app and its Finder extension (M9). Plain Swift with no engine code, so the extension Finder loads
// stays small. The app writes a `FinderMenuSpec` (already worded, filtered and ordered by the user's settings) to its
// data folder; the extension only decides which items fit the selection, draws them and hands the choice back.

/// What a Finder menu item does (G-A8.4 – G-A8.14). The raw values are stored in settings: never rename them.
public enum FinderAction: String, Codable, CaseIterable, Sendable {
    case extractHere, extractSmart, extractToFolder, extractTo, extractWithPreset
    case compressZip, compress7z, compressTarGz, compressTarXz, compressTarZst, compressDialog, compressWithPreset
    case compressPassword, encryptDefault, compressEmail
    case test, open, openAs, convert, checksums
    case collectStart, collectAdd, collectCompress
    /// From the command-line tool (-gui -o): extract into the folder in `target`. Never in the Finder menu.
    case extractInto
}

/// Which selections an item is offered for (G-A8.11).
public enum FinderRule: String, Codable, Sendable {
    /// Every selected item is an archive (only the first part of a split set counts).
    case allArchives
    /// Exactly one archive.
    case oneArchive
    /// Exactly one file that isn't an archive.
    case oneOtherFile
    /// Anything selected.
    case anything
    /// Anything selected, while a collection is open.
    case anythingWhileCollecting
    /// A collection is open (offered even with nothing selected).
    case whileCollecting
}

public struct FinderMenuItem: Codable, Equatable, Sendable {
    public var action: FinderAction
    /// The title for one selected item; "{name}" is its name without the archive extension, "{item}" its full name.
    public var title: String
    /// The title for several; "{count}" is how many. Nil: `title` for any number.
    public var titleMany: String?
    /// SF Symbol name; empty for none.
    public var symbol: String
    public var rule: FinderRule
    /// For presets: the preset's name, handed back with the action.
    public var argument: String?
    /// A submenu (presets): its items, each with its own action.
    public var children: [FinderMenuItem]?

    public init(action: FinderAction, title: String, titleMany: String? = nil, symbol: String = "", rule: FinderRule,
                argument: String? = nil, children: [FinderMenuItem]? = nil) {
        self.action = action
        self.title = title
        self.titleMany = titleMany
        self.symbol = symbol
        self.rule = rule
        self.argument = argument
        self.children = children
    }
}

public enum FinderPlacement: String, Codable, CaseIterable, Sendable {
    /// Everything inside one submenu named after the app.
    case submenu
    /// The items marked "direct" in the right-click menu itself, the rest in the submenu.
    case mixed
    /// Every item directly in the right-click menu.
    case direct
}

/// The whole menu as the app describes it.
public struct FinderMenuSpec: Codable, Equatable, Sendable {
    public var version = 1
    /// The submenu's title (the app's name) and its icon (empty for none).
    public var mainTitle: String
    public var mainSymbol: String
    public var placement: FinderPlacement
    /// Items shown directly in `.mixed` placement.
    public var directActions: [FinderAction]
    public var items: [FinderMenuItem]
    /// Extensions that make a file an archive, without the dot, longest first ("tar.gz" before "gz").
    public var archiveExtensions: [String]
    /// Files that are ZIP inside but documents to the user (never offered extract items).
    public var notArchiveExtensions: [String]
    /// One-action mode (G-A8.13): the menu holds only this item, chosen by the kind of selection.
    public var oneActionForArchives: FinderAction?
    public var oneActionForOthers: FinderAction?
    /// Where the menu shows (G-A8.13).
    public var onExternalDrives: Bool
    /// Folder paths the menu is limited to; empty is everywhere.
    public var onlyIn: [String]
    /// Items in the open collection (G-A8.14); 0 when none is open.
    public var collecting: Int
    /// The toolbar button (G-A8.15).
    public var toolbarButton: Bool
    public var toolbarTitle: String

    public init(mainTitle: String, mainSymbol: String = "archivebox", placement: FinderPlacement = .submenu, directActions: [FinderAction] = [],
                items: [FinderMenuItem], archiveExtensions: [String], notArchiveExtensions: [String] = [],
                oneActionForArchives: FinderAction? = nil, oneActionForOthers: FinderAction? = nil, onExternalDrives: Bool = true,
                onlyIn: [String] = [], collecting: Int = 0, toolbarButton: Bool = true, toolbarTitle: String = "") {
        self.mainTitle = mainTitle
        self.mainSymbol = mainSymbol
        self.placement = placement
        self.directActions = directActions
        self.items = items
        self.archiveExtensions = archiveExtensions
        self.notArchiveExtensions = notArchiveExtensions
        self.oneActionForArchives = oneActionForArchives
        self.oneActionForOthers = oneActionForOthers
        self.onExternalDrives = onExternalDrives
        self.onlyIn = onlyIn
        self.collecting = collecting
        self.toolbarButton = toolbarButton
        self.toolbarTitle = toolbarTitle
    }

    public static func read(_ data: Data) -> FinderMenuSpec? { try? JSONDecoder().decode(FinderMenuSpec.self, from: data) }
    public func encoded() -> Data { (try? sortedEncoder.encode(self)) ?? Data() }

    // MARK: Selection

    /// Whether `path` counts as an archive for the menu: by name only (Finder waits for the menu), and only the first
    /// part of a split set.
    public func isArchive(_ path: String, isFolder: Bool) -> Bool {
        if isFolder { return false }
        let name = (path as NSString).lastPathComponent.lowercased()
        let ext = (name as NSString).pathExtension
        if notArchiveExtensions.contains(ext) { return false }
        if let r = name.range(of: #"\.part0*([0-9]+)\.rar$"#, options: .regularExpression) {
            return Int(name[r].filter(\.isNumber)) == 1
        }
        if name.range(of: #"\.[0-9]{3}$"#, options: .regularExpression) != nil { return name.hasSuffix(".001") }
        return archiveExtensions.contains { name.hasSuffix("." + $0) && name.count > $0.count + 1 }
    }

    public struct Selection: Sendable {
        public var paths: [String]
        public var folders: Set<String>
        public init(paths: [String], folders: Set<String>) { self.paths = paths; self.folders = folders }
    }

    func fits(_ rule: FinderRule, _ sel: Selection) -> Bool {
        let n = sel.paths.count
        let archives = sel.paths.filter { isArchive($0, isFolder: sel.folders.contains($0)) }.count
        switch rule {
        case .allArchives: return n > 0 && archives == n
        case .oneArchive: return n == 1 && archives == 1
        case .oneOtherFile: return n == 1 && archives == 0 && !sel.folders.contains(sel.paths[0])
        case .anything: return n > 0
        case .anythingWhileCollecting: return n > 0 && collecting > 0
        case .whileCollecting: return collecting > 0
        }
    }

    /// Whether the menu shows at all for something in `folder` (G-A8.13).
    public func shows(in folder: String, isExternal: Bool) -> Bool {
        if isExternal && !onExternalDrives { return false }
        if onlyIn.isEmpty { return true }
        return onlyIn.contains { folder == $0 || folder.hasPrefix($0.hasSuffix("/") ? $0 : $0 + "/") }
    }

    /// A name without its archive extension: "Photos.tar.gz" → "Photos".
    public func baseName(_ path: String) -> String {
        let name = (path as NSString).lastPathComponent
        let lower = name.lowercased()
        if let ext = archiveExtensions.first(where: { lower.hasSuffix("." + $0) && lower.count > $0.count + 1 }) {
            return String(name.dropLast(ext.count + 1))
        }
        return name
    }

    /// The title with the selection filled in.
    public func title(of item: FinderMenuItem, for sel: Selection) -> String {
        let n = sel.paths.count
        var t = n > 1 ? (item.titleMany ?? item.title) : item.title
        t = t.replacingOccurrences(of: "{count}", with: String(n))
        if let first = sel.paths.first {
            t = t.replacingOccurrences(of: "{item}", with: (first as NSString).lastPathComponent)
            t = t.replacingOccurrences(of: "{name}", with: baseName(first))
        }
        return t.replacingOccurrences(of: "{collecting}", with: String(collecting))
    }

    /// What to draw for a selection: the items that fit, in order, titles filled in, with submenus left only when
    /// something in them fits.
    public func entries(for sel: Selection) -> (direct: [FinderMenuItem], inSubmenu: [FinderMenuItem]) {
        func filter(_ list: [FinderMenuItem]) -> [FinderMenuItem] {
            list.compactMap { original in
                guard fits(original.rule, sel) else { return nil }
                var item = original
                item.title = title(of: original, for: sel)
                item.titleMany = nil
                guard let kids = item.children else { return item }
                let k = filter(kids)
                if k.isEmpty { return nil }
                var copy = item
                copy.children = k
                return copy
            }
        }
        let fitting = filter(items)
        // One-action mode: just the default action for this kind of selection.
        let allArchives = fits(.allArchives, sel)
        if let one = allArchives ? oneActionForArchives : oneActionForOthers,
           let item = fitting.first(where: { $0.action == one }) {
            return ([item], [])
        }
        switch placement {
        case .submenu: return ([], fitting)
        case .direct: return (fitting, [])
        case .mixed: return (fitting.filter { directActions.contains($0.action) }, fitting.filter { !directActions.contains($0.action) })
        }
    }
}

/// A chosen item handed from the extension to the app: written as a small file in the app's data folder, then the
/// app is asked to act on it through its link (`scheme://finder?list=<name>`).
public struct FinderHandoff: Codable, Equatable, Sendable {
    public var action: FinderAction
    public var argument: String?
    public var target: String
    public var paths: [String]

    public init(action: FinderAction, argument: String? = nil, target: String, paths: [String]) {
        self.action = action
        self.argument = argument
        self.target = target
        self.paths = paths
    }

    public static func read(_ data: Data) -> FinderHandoff? { try? JSONDecoder().decode(FinderHandoff.self, from: data) }
    public func encoded() -> Data { (try? sortedEncoder.encode(self)) ?? Data() }

    /// Hand-off names are UUIDs: anything else in a link is refused.
    public static func isValidName(_ s: String) -> Bool { UUID(uuidString: s) != nil }
}

/// Where the app and the extension meet: the app's data folder in the user's real home (an extension's own home is
/// its sandbox container).
public enum SharedFolders {
    public static func realHome() -> String {
        getpwuid(getuid()).flatMap { $0.pointee.pw_dir.map { String(cString: $0) } } ?? NSHomeDirectory()
    }
    public static func finder(bundleID: String) -> URL {
        URL(fileURLWithPath: realHome() + "/Library/Application Support/" + bundleID + "/Finder", isDirectory: true)
    }
    public static let menuFile = "menu.json"
    public static let handoffFolder = "Handoff"
}

/// Options the Quick Look extension and the Spotlight importer read (G-A8.29, G-A8.31), written by the app next to the menu.
public struct ExtensionOptions: Codable, Equatable, Sendable {
    public var version = 1
    /// Quick Look list (G-A8.29).
    public var showHidden = false
    public var foldersFirst = true
    public var packagesAsFolders = false
    public var fontSize = 13
    public var showModified = true
    public var showPacked = true
    public var showRatio = true
    public var showKind = true
    /// Comic archives show their pages (G-A8.30).
    public var comicPages = true
    /// Spotlight finds files by the names inside archives (G-A8.31), up to this many names per archive.
    public var spotlightNames = true
    public var spotlightLimit = 50_000
    /// The unRAR part may be used (Settings › Advanced › Free software only off).
    public var useUnRAR = true

    public init() {}

    public static let fileName = "extensions.json"
    public static func read(_ data: Data) -> ExtensionOptions? { try? JSONDecoder().decode(ExtensionOptions.self, from: data) }
    public func encoded() -> Data { (try? sortedEncoder.encode(self)) ?? Data() }

    /// The options as the app last wrote them, or the defaults.
    public static func load(bundleID: String) -> ExtensionOptions {
        (try? Data(contentsOf: SharedFolders.finder(bundleID: bundleID).appendingPathComponent(fileName))).flatMap(read) ?? ExtensionOptions()
    }
}

/// Same value, same bytes: the app rewrites a file only when its contents changed.
let sortedEncoder: JSONEncoder = {
    let e = JSONEncoder()
    e.outputFormatting = [.sortedKeys]
    return e
}()
