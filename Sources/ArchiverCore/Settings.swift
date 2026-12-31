import ArchiverShared
import Foundation

/// What to do with folders when extracting (G-A2.17).
public enum FolderRule: String, Codable, CaseIterable, Sendable {
    /// Never create an enclosing folder.
    case never
    /// Only when the archive holds more than one item at its top (the smart rule; default).
    case whenNeeded
    /// Always put the items in a folder named after the archive.
    case always
}

/// When the Dock icon shows (G-A9.18).
public enum DockIconRule: String, Codable, CaseIterable, Sendable {
    case always, whileWindowOpen, never
    public var label: String {
        switch self {
        case .always: return L("Always")
        case .whileWindowOpen: return L("Only while a window is open")
        case .never: return L("Never (use the menu bar icon)")
        }
    }
}

/// Something run when a job is done (G-A12.5): a script or program, an AppleScript, or a Shortcut. It gets the
/// finished items (the archive, or what was extracted) as its arguments or input. Never a password.
public struct AfterJobCommand: Codable, Equatable, Sendable {
    public enum Kind: String, Codable, CaseIterable, Sendable { case script, appleScript, shortcut }
    public var kind: Kind
    /// The file to run, or the Shortcut's name.
    public var target: String
    public init(kind: Kind, target: String) { self.kind = kind; self.target = target }

    /// The program and arguments that run it for these items.
    public func invocation(items: [URL]) -> (program: String, arguments: [String]) {
        switch kind {
        case .script: return (target, items.map(\.path))
        case .appleScript: return ("/usr/bin/osascript", [target] + items.map(\.path))
        case .shortcut: return ("/usr/bin/shortcuts", ["run", target] + items.flatMap { ["--input-path", $0.path] })
        }
    }
}

/// What to do when a file of the same name already exists (G-A2.22).
public enum ConflictRule: String, Codable, CaseIterable, Sendable {
    /// Keep both: the new item gets "name 2" (default, as Finder does).
    case keepBoth
    /// Replace the existing item (it goes to the Trash, never deleted outright).
    case replace
    /// Leave the existing item and skip the new one.
    case skip
    /// Ask each time (the Replace window).
    case ask
    /// Keep both: the existing item is renamed "name 2" and the new one takes the name.
    case renameExisting
    /// Keep whichever is newer.
    case keepNewer
}

/// What to do when a folder of the same name already exists (G-A2.22).
public enum FolderConflictRule: String, Codable, CaseIterable, Sendable {
    /// Keep both: the new folder gets "name 2" (default, as Finder and Archive Utility do).
    case keepBoth
    /// Put the new items into the existing folder; files inside follow the file rule.
    case merge
    /// The existing folder goes to the Trash.
    case replace
    case skip
    case ask
}

/// Which files are written when some already exist (G-A2.23).
public enum UpdateMode: String, Codable, CaseIterable, Sendable {
    /// Every file (conflicts follow the rules).
    case all
    /// Existing files are only replaced by newer ones; new files are added.
    case newer
    /// Only files that already exist and are older are refreshed; nothing new is added ("freshen").
    case freshen
}

/// Unicode form of extracted names (G-A2.30).
public enum NameNormalization: String, Codable, CaseIterable, Sendable { case keep, nfc, nfd }

/// What opening an archive from Finder does (G-A2.2, G-A8.24): extract, or browse it in the archive window.
public enum OpenAction: String, Codable, CaseIterable, Sendable {
    case extract, extractWindow, chosenFolder, ask, browse
}

/// Where extracted items go by default (G-A2.14, G-A9.33).
public enum DestinationRule: String, Codable, CaseIterable, Sendable { case nextToArchive, ask, fixedFolder }

/// Dropped or opened items (G-A9.11).
public enum DropAction: String, Codable, CaseIterable, Sendable { case automatic, compress, extract }

/// After a fully successful extraction (G-A2.33).
public enum RevealAction: String, Codable, CaseIterable, Sendable { case nothing, reveal, open }

/// What happens to the archive after a fully successful extraction (G-A2.34).
public enum ArchiveAfterAction: String, Codable, CaseIterable, Sendable { case leave, trash, moveToFolder, ask }

/// How names of old ZIPs are decoded (G-A9.35).
public enum EncodingMode: String, Codable, CaseIterable, Sendable { case auto, askWhenUnsure, fixed }

/// A named set of extract options (G-A2.15).
public struct ExtractPreset: Codable, Equatable, Sendable, Identifiable {
    public var id: String { name }
    public var name: String
    public var destinationRule: DestinationRule = .nextToArchive
    public var fixedFolder: String = ""
    public var folderRule: FolderRule = .whenNeeded
    public var conflictRule: ConflictRule = .keepBoth
    public var folderConflictRule: FolderConflictRule = .keepBoth
    public var flat = false
    public var skipJunk = false
    public var excludeMasks: [String] = []
    public var reveal: RevealAction = .nothing
    public var archiveAfter: ArchiveAfterAction = .leave
    public var archiveMoveFolder: String = ""
    public init(name: String) { self.name = name }

    /// Factory presets: "Extract & Trash", "Extract with Cleaning", "Install App".
    public static var factory: [ExtractPreset] {
        var trash = ExtractPreset(name: L("Extract & Trash")); trash.archiveAfter = .trash
        var clean = ExtractPreset(name: L("Extract with Cleaning")); clean.skipJunk = true
        var app = ExtractPreset(name: L("Install App"))
        app.destinationRule = .fixedFolder
        app.fixedFolder = (NSHomeDirectory() as NSString).appendingPathComponent("Applications")
        app.folderRule = .never; app.reveal = .reveal
        return [trash, clean, app]
    }
}

/// Safety limits (G-A2.49, G-A2.50). The values are our own choice.
public struct SafetyLimits: Codable, Equatable, Sendable {
    /// Expansion ratio that triggers the archive-bomb question, once output is past `ratioFloorBytes`.
    public var maxRatio: Double = 100
    public var ratioFloorBytes: Int64 = 1 << 30
    /// Entries in one archive before asking.
    public var maxEntries: Int = 100_000
    /// Archives inside archives ("keep expanding").
    public var maxNesting: Int = 3
    public init() {}
}

/// Light, dark or follow macOS (G-A9.17).
public enum Appearance: String, Codable, CaseIterable, Sendable { case system, light, dark }

/// All settings, stored as one JSON value. Missing fields take their defaults, so older settings keep working.
public struct Settings: Codable, Equatable, Sendable {
    // Extracting
    public var folderRule: FolderRule = .whenNeeded
    public var conflictRule: ConflictRule = .keepBoth
    /// Copy the download quarantine flag from the archive to every extracted item (G-A2.48). On by default; turning
    /// it off asks first.
    public var copyQuarantine: Bool = true
    /// Create symbolic links that stay inside the destination (links pointing outside are never created).
    public var allowInsideLinks: Bool = true
    /// Restore extended attributes, Finder info and resource forks stored in the archive.
    public var restoreMacMetadata: Bool = true
    /// Name masks never extracted (G-A2.51). Empty by default.
    public var neverExtract: [String] = []
    public var limits = SafetyLimits()
    public var folderConflictRule: FolderConflictRule = .keepBoth
    public var updateMode: UpdateMode = .all
    public var normalization: NameNormalization = .keep
    /// Leave out `.DS_Store`, `__MACOSX`, `Thumbs.db` and similar when extracting (G-A2.28).
    public var skipJunkOnExtract = false
    public var skipEmptyFolders = false
    public var excludeOnExtract: [String] = []
    /// The created folder gets the archive's date instead of now (G-A2.19).
    public var folderDateFromArchive = false
    /// Keep damaged and partly extracted files (G-A2.38).
    public var keepDamaged = false
    /// Ask on each damaged entry instead of carrying on and listing them at the end.
    public var askOnErrors = false
    /// Expand an archive that turns out to hold just one archive (G-A2.32).
    public var keepExpanding = false
    public var openAction: OpenAction = .extract
    public var destinationRule: DestinationRule = .nextToArchive
    public var fixedDestination: String = ""
    public var dropAction: DropAction = .automatic
    public var revealAfter: RevealAction = .nothing
    public var archiveAfter: ArchiveAfterAction = .leave
    public var archiveMoveFolder: String = ""
    public var encodingMode: EncodingMode = .askWhenUnsure
    public var fixedEncoding: String = "cp437"
    /// Ask about the name encoding when the guess is less sure than this (0…1).
    public var encodingConfidence: Double = 0.7
    /// More extensions to treat as archives (G-A9.36), without the dot.
    public var extraArchiveExtensions: [String] = []
    /// Files that are ZIPs inside but documents to the user: dropped or opened, they are compressed or opened in
    /// their own app, never extracted; File › Open as Archive… still opens them (G-A2.11).
    /// The Dock icon (G-A9.18): always, only while a window is open, or never (the menu bar icon is then on).
    public var dockIcon: DockIconRule = .always
    /// The menu bar icon (G-A8.27) and the Drop Bar (G-A8.26, reopened at launch when it was open).
    public var menuBarIcon = false
    public var dropBarShown = false
    /// The grey explanations under settings and in windows (G-A9.13).
    public var showHints = true
    /// Update checks (G-A9.14, G-A11.23, G-A13.28): at most once a day at launch, plus Check Now.
    public var checkUpdates = true
    public var includePrereleases = false
    public var skippedVersion = ""
    public var lastUpdateCheck: Double = 0
    /// The version whose What's New was shown (G-A11.19).
    public var lastVersionSeen = ""
    /// Run something when an extraction or a new archive is done (G-A12.5).
    public var runAfterExtract: AfterJobCommand?
    public var runAfterCompress: AfterJobCommand?
    /// Commands from other apps and web pages through the app's link (G-A10.37). Each still asks first.
    public var urlCommandsAllowed = true
    public var notArchiveExtensions: [String] = ["docx", "xlsx", "pptx", "pages", "numbers", "key", "epub", "pdf"]
    /// Favourite folders for extracting and moving (G-A9.37).
    public var places: [String] = []
    public var recentDestinations: [String] = []
    public var presets: [ExtractPreset] = ExtractPreset.factory
    public var firstRunDone = false
    /// The Extract window's last choices (G-A9.34).
    public var lastExtractFolder: String = ""

    // Creating
    /// Leave out `.DS_Store`, `._*`, `__MACOSX` and similar (G-A1.53).
    public var excludeJunk: Bool = true
    /// Presets and the one quick Compress uses (G-A1.36, G-A9.24, G-A9.28).
    public var compressPresets: [CompressPreset] = CompressPreset.factory
    public var defaultCompressPreset: String = CompressPreset.standardName
    public var createDestination: CreateDestinationRule = .nextToItems
    public var createFixedFolder: String = ""
    public var lastCreateFolder: String = ""
    /// Name templates (G-A1.11, G-A1.12): one item, several items.
    public var nameTemplateOne: String = "{name}"
    public var nameTemplateMany: String = "{parent}"
    /// "abc.jpg" → "abc.jpg.zip" instead of "abc.zip".
    public var keepItemExtension: Bool = false
    public var recentArchiveNames: [String] = []
    public var sourcesAfter: SourcesAfterAction = .leave
    public var sourcesMoveFolder: String = ""
    public var revealAfterCompress: Bool = false
    /// Read the new archive back and check it; always on when originals are removed (G-A1.55, G-A7.2).
    public var testAfterCompress: Bool = false
    /// Write "name.zip.sha256" next to a new archive (G-A7.4).
    public var checksumFile: Bool = false
    /// ZIP: stored without compression (G-A1.34).
    public var storeMasks: [String] = CreateOptions.alreadyCompressed
    public var filterRules: [FilterRule] = FilterRule.factory
    /// The Compress window's last format and its choices per format (G-A9.27).
    public var lastCompressFormat: CreateFormat = .zip
    public var lastChoicesByFormat: [String: FormatChoices] = [:]

    // App
    public var appearance: Appearance = .system
    /// Bring the app to the front when a job starts from Finder, a Service or the Dock (G-A11.28).
    public var bringToFrontForJobs: Bool = true
    /// Quit by itself after the last job when the app was opened only for jobs (G-A11.29).
    public var quitAfterJobs: Bool = true

    // Jobs: progress, feedback and performance (M3)
    /// Jobs that run at once; the others wait as queued rows (G-A9.45, G-A10.4).
    public var maxConcurrentJobs: Int = 2
    /// Threads for formats that can use several; 0 = automatic (G-A9.45).
    public var threadsPerJob: Int = 0
    public var energyMode: EnergyMode = .balanced
    /// Lowest priority while the Mac runs on battery (G-A9.45).
    public var gentleOnBattery: Bool = true
    public var soundOnFinish: Bool = true
    public var soundOnFail: Bool = true
    public var notify: NotifyRule = .whenInBackground
    public var dockProgress: Bool = true
    public var progressWindow: ProgressWindowRule = .stayAfterTests
    /// On Stop, keep what was done so far instead of removing it (G-A9.42).
    public var keepPartialOnStop: Bool = false
    /// An input file that can't be read: leave it out and list it at the end, ask, or stop the job (G-A1.46, G-A10.30).
    public var unreadableRule: UnreadableRule = .skip
    /// Errors and warnings listed per job; later ones are only counted (G-A10.32).
    public var errorLimit: Int = 100
    public var logMode: LogFileMode = .perDay
    public var logLevel: LogLevel = .warnings
    public var logPurge: LogPurge = .month
    public var logMaxMB: Int = 10
    /// Answers remembered by "Don't ask again" (G-A10.36), by notice id. Reset in Settings.
    public var rememberedAnswers: [String: Int] = [:]

    // Archive window (M5)
    /// The layout a new archive window starts with; each window then keeps its own (G-A9.16).
    public var layout = WindowLayout()
    public var showHidden = false
    public var expandPackages = false
    public var foldersFirst = true
    public var showFolderSizes = true
    public var sizeStyle: SizeStyle = .rounded
    public var dateStyle: DateStyle = .relative
    public var alternatingRows = true
    public var gridLines = false
    public var singleClickOpens = false
    public var showParentRow = false
    public var textSize: TextSize = .medium
    public var iconSize: Double = 64
    public var thumbnails = true
    /// Entries larger than this aren't previewed on selection (a button previews them).
    public var previewLimitMB: Int = 50
    public var launchWindow: LaunchWindow = .startWindow
    public var quitAfterLastWindow = false
    public var reopenWindows = true
    public var openInTabs = false
    public var reuseWindow = false
    public var floatOnTop = false
    public var fullPathInTitle = false
    public var escapeCloses = true
    public var openWindows: [SavedWindow] = []
    public var savedLayouts: [String: WindowLayout] = [:]
    /// History (G-A3.25, G-A9.15).
    public var keepHistory = true
    public var recentArchives: [String] = []
    public var bookmarks: [ArchiveBookmark] = []
    /// Folders whose archives the sidebar lists (G-A3.27).
    public var archivePlaces: [String] = []
    /// What double-clicking an entry does (G-A4.9); none means "open in its app".
    public var openRules: [OpenRule] = []
    /// Types that need their neighbours: opening one takes the whole archive out first (G-A4.10).
    public var takeWholeArchiveFor: [String] = ["*.html", "*.htm", "*.xhtml"]
    public var warnBeforePrograms = true
    /// Editor and compare tool (G-A9.23, G-A4.28); empty = the app macOS would use / FileMerge when installed.
    public var editorApp: String = ""
    public var compareApp: String = ""

    // M6: editing inside archives.
    /// An opened entry that is saved goes back into the archive without asking (G-A4.12; off: ask each time).
    public var autoUpdateEdits = false
    /// Where opened, previewed and edited entries are kept while in use (G-A9.40); empty = the app's own cache
    /// folder. Changed archives are always written next to the archive, so the change lands in one step.
    public var workFolder: String = ""

    // M7: passwords. Only choices live here; passwords themselves are kept in the Keychain (G-A5.26).
    /// When saved passwords are tried on an archive before asking (G-A5.16).
    public var trySavedPasswords: TrySavedPasswords = .always
    /// Saved passwords lock again after this many idle minutes; 0 = only on sleep and quit (G-A13.30).
    public var passwordAutoLockMinutes: Int = 5
    public var lockPasswordsOnSleep = true
    /// New encrypted archives start with the default saved password filled in (G-A9.44).
    public var useDefaultPassword = false
    /// Show password, remembered separately for creating and opening (G-A5.18).
    public var showPasswordOnCreate = false
    public var showPasswordOnOpen = false

    // M8: split sets.
    /// Part sizes typed recently, newest first, at most 9 (G-A6.2).
    public var recentVolumeSizes: [String] = []
    /// The user's own part sizes, shown above the built-in ones (G-A6.2).
    public var volumeSizePresets: [String] = []
    /// M8: the checksum kinds last chosen in the Checksums window (G-A7.3), and the benchmark's settings (G-A7.5).
    public var checksumKinds: [ChecksumKind] = [.sha256]
    public var checksumUppercase = false
    public var benchmark = BenchSettings()
    /// M8: Settings › Advanced. The memory RAR unpacking may use, in MB; 0 is automatic (G-A9.39). "Free software
    /// only" leaves the unRAR part unused, so RAR goes to libarchive (G-A9.49).
    public var memoryLimitMB: Int = 0
    public var freeSoftwareOnly = false

    // M9: Finder (Settings › Integration, G-A8.1 – G-A8.15, G-A9.50).
    /// Items left out of the Finder menu (G-A8.10). The rest show in a fixed order.
    public var finderHidden: [FinderAction] = FinderMenuBuilder.hiddenByDefault
    public var finderPlacement: FinderPlacement = .submenu
    /// Shown directly in the right-click menu when the placement is "mixed".
    public var finderDirect: [FinderAction] = [.extractSmart, .compressZip]
    /// Icons next to the items and on the main item (G-A8.3).
    public var finderIcons = true
    public var finderMainIcon = true
    /// "Compress with Preset ›" and "Extract with Preset ›" (G-A8.12).
    public var finderPresets = true
    /// One-action mode: the menu holds only the default action (G-A8.13).
    public var finderOneAction = false
    public var finderOneActionArchives: FinderAction = .extractSmart
    public var finderOneActionOthers: FinderAction = .compressZip
    public var finderOnExternalDrives = true
    /// Folders the menu is limited to; empty is everywhere.
    public var finderOnlyIn: [String] = []
    public var finderToolbar = true
    /// Quick Look and Spotlight (G-A8.29 – G-A8.31).
    public var extensionOptions = ExtensionOptions()
    /// The app each archive type had before it was given to this app, so unticking gives it back (G-A8.22).
    public var previousDefaultApps: [String: String] = [:]
    /// The one-time "Open .7z files with {app} from now on?" (G-A8.23): asked, and archives opened so far.
    public var defaultNudgeAsked = false
    public var archivesOpened = 0

    public init() {}

    /// Hands the engine settings to the engines (at launch and on every change).
    public func applyToEngines() {
        UnRAR.allowed = !freeSoftwareOnly
        UnRAR.dictionaryLimit = UInt64(max(0, memoryLimitMB)) << 20
    }

    public static let defaults = Settings()
}

public enum UnreadableRule: String, Codable, CaseIterable, Sendable {
    case skip, ask, stop
    public var label: String {
        switch self {
        case .skip: return L("Leave it out and list it at the end")
        case .ask: return L("Ask: Retry, Skip, Skip All or Stop")
        case .stop: return L("Stop the job")
        }
    }
}

/// Faster or gentler (G-A12.7): threads and priority of jobs.
public enum EnergyMode: String, Codable, CaseIterable, Sendable {
    case faster, balanced, gentler
    public var label: String {
        switch self {
        case .faster: return L("Faster (all cores, normal priority)")
        case .balanced: return L("Balanced")
        case .gentler: return L("Gentler (fewer cores, background priority)")
        }
    }
}

public enum NotifyRule: String, Codable, CaseIterable, Sendable {
    case never, whenInBackground, always
    public var label: String {
        switch self {
        case .never: return L("Never")
        case .whenInBackground: return L("When {app} isn't in front")
        case .always: return L("Always")
        }
    }
}

/// When the progress window closes by itself (G-A10.9).
public enum ProgressWindowRule: String, Codable, CaseIterable, Sendable {
    case closeOnSuccess, stayAfterTests, stayOpen
    public var label: String {
        switch self {
        case .closeOnSuccess: return L("Close when all jobs succeed")
        case .stayAfterTests: return L("Close on success, but stay open after tests")
        case .stayOpen: return L("Always stay open")
        }
    }
}

/// What happens when all jobs finish (G-A1.58, G-A10.15). Chosen in the progress window for this session only.
public enum PowerAction: String, Codable, CaseIterable, Sendable {
    case nothing, quitApp, sleep, restart, shutDown
    public var label: String {
        switch self {
        case .nothing: return L("Do Nothing")
        case .quitApp: return L("Quit {app}")
        case .sleep: return L("Sleep")
        case .restart: return L("Restart")
        case .shutDown: return L("Shut Down")
        }
    }
    /// "The Mac will sleep in 30 seconds."
    public func countdownText(_ seconds: Int) -> String {
        switch self {
        case .nothing: return ""
        case .quitApp: return L("{app} will quit in %d seconds.", seconds)
        case .sleep: return L("The Mac will sleep in %d seconds.", seconds)
        case .restart: return L("The Mac will restart in %d seconds.", seconds)
        case .shutDown: return L("The Mac will shut down in %d seconds.", seconds)
        }
    }
}

/// Reads and writes `Settings` in one preferences domain. Unknown keys written by a newer version are kept.
public final class SettingsStore {
    public let defaults: UserDefaults
    public init(defaults: UserDefaults) { self.defaults = defaults }

    /// Whether the stored value could be read; false means defaults are in use and the stored copy is kept aside.
    public private(set) var lastLoadFailed = false

    public func load() -> Settings {
        lastLoadFailed = false
        guard let data = defaults.data(forKey: StableIDs.settingsKey) else { return applyOverrides(.defaults, refresh: true) }
        guard let stored = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let base = try? JSONSerialization.jsonObject(with: JSONEncoder().encode(Settings.defaults)) as? [String: Any]
        else { lastLoadFailed = true; return .defaults }
        let merged = Self.merge(base, over: stored)
        guard let mdata = try? JSONSerialization.data(withJSONObject: merged),
              let s = try? JSONDecoder().decode(Settings.self, from: mdata) else { lastLoadFailed = true; return .defaults }
        return applyOverrides(s, refresh: true)
    }

    public func save(_ s: Settings) {
        guard let new = try? JSONSerialization.jsonObject(with: JSONEncoder().encode(s)) as? [String: Any] else { return }
        var out = new
        if let data = defaults.data(forKey: StableIDs.settingsKey),
           let stored = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            out = Self.merge(stored, over: new)   // keep keys a newer version wrote
        }
        if let data = try? JSONSerialization.data(withJSONObject: out, options: [.sortedKeys]) {
            defaults.set(data, forKey: StableIDs.settingsKey)
        }
    }

    // MARK: Expert and locked settings (G-A9.6, G-A9.7)

    /// Settings fixed by an administrator (a configuration profile), by name. Their controls can't change them.
    public private(set) var locked: [String: Any] = [:]
    /// Expert settings typed in Terminal: `defaults write <bundle id> expert.<name> <value>`. Applied at launch.
    public private(set) var expert: [String: Any] = [:]

    /// Reads expert and forced values for the given setting names. The default reads this preferences domain's
    /// "expert." keys and the values macOS reports as forced (managed preferences).
    public var readOverrides: (_ names: [String]) -> (expert: [String: Any], forced: [String: Any]) = { _ in ([:], [:]) }

    /// The standard reader for the app's own domain.
    public static func systemOverrides(defaults: UserDefaults, domain: String) -> (_ names: [String]) -> (expert: [String: Any], forced: [String: Any]) {
        { names in
            var e: [String: Any] = [:], f: [String: Any] = [:]
            for n in names {
                if let v = defaults.object(forKey: "expert." + n) { e[n] = v }
                if CFPreferencesAppValueIsForced(n as CFString, domain as CFString),
                   let v = CFPreferencesCopyAppValue(n as CFString, domain as CFString) { f[n] = v }
            }
            return (e, f)
        }
    }

    /// Lays expert values, then forced values, over `s`. Values of the wrong type are ignored.
    public func applyOverrides(_ s: Settings, refresh: Bool = false) -> Settings {
        guard var dict = try? JSONSerialization.jsonObject(with: JSONEncoder().encode(s)) as? [String: Any] else { return s }
        if refresh {
            let names = Array(dict.keys)
            let o = readOverrides(names)
            expert = o.expert
            locked = o.forced
        }
        if expert.isEmpty && locked.isEmpty { return s }
        func lay(_ values: [String: Any]) {
            for (k, v) in values {
                var trial = dict
                trial[k] = v
                if let d = try? JSONSerialization.data(withJSONObject: trial), (try? JSONDecoder().decode(Settings.self, from: d)) != nil { dict = trial }
            }
        }
        lay(expert)
        lay(locked)
        guard let d = try? JSONSerialization.data(withJSONObject: dict), let out = try? JSONDecoder().decode(Settings.self, from: d) else { return s }
        return out
    }

    /// Settings with the locked values put back (after a change in the window).
    public func imposeLocked(_ s: Settings) -> Settings {
        guard !locked.isEmpty else { return s }
        let e = expert
        expert = [:]
        defer { expert = e }
        return applyOverrides(s)
    }

    // MARK: Export and import (G-A9.4)

    public static let exportFormat = "archiver-settings"

    /// The settings as a JSON file. Passwords are never in settings, so none are in the file.
    public static func export(_ s: Settings) -> Data {
        var dict = (try? JSONSerialization.jsonObject(with: JSONEncoder().encode(s)) as? [String: Any]) ?? [:]
        dict["_format"] = exportFormat
        dict["_version"] = AppIdentity.version
        return (try? JSONSerialization.data(withJSONObject: dict, options: [.sortedKeys, .prettyPrinted, .withoutEscapingSlashes])) ?? Data()
    }

    /// Reads an exported file over the standard settings; nil when it isn't one.
    public static func importSettings(_ data: Data) -> Settings? {
        guard var stored = try? JSONSerialization.jsonObject(with: data) as? [String: Any], stored["_format"] as? String == exportFormat,
              let base = try? JSONSerialization.jsonObject(with: JSONEncoder().encode(Settings.defaults)) as? [String: Any] else { return nil }
        stored["_format"] = nil
        stored["_version"] = nil
        let merged = merge(base, over: stored)
        guard let d = try? JSONSerialization.data(withJSONObject: merged) else { return nil }
        return try? JSONDecoder().decode(Settings.self, from: d)
    }

    /// `top` wins; dictionaries merge at every depth; keys only in `base` stay.
    static func merge(_ base: [String: Any], over top: [String: Any]) -> [String: Any] {
        var out = base
        for (k, v) in top {
            if let b = out[k] as? [String: Any], let t = v as? [String: Any] { out[k] = merge(b, over: t) } else { out[k] = v }
        }
        return out
    }
}

/// Throw-away settings for tests and the self-test, kept in memory only: nothing reaches cfprefsd, so no scratch
/// file ever appears in ~/Library/Preferences.
public enum ScratchDefaults {
    public static func make(_ prefix: String) -> (UserDefaults, String) {
        (MemoryDefaults(), prefix)
    }
    public static func discard(_ d: UserDefaults, suite: String) {
        (d as? MemoryDefaults)?.clear()
    }
}

/// A UserDefaults that keeps values in a dictionary. Only the calls SettingsStore makes are needed.
public final class MemoryDefaults: UserDefaults, @unchecked Sendable {
    private var values: [String: Any] = [:]
    private let lock = NSLock()
    public init() { super.init(suiteName: nil)! }
    public override func object(forKey key: String) -> Any? { lock.lock(); defer { lock.unlock() }; return values[key] }
    public override func data(forKey key: String) -> Data? { object(forKey: key) as? Data }
    public override func set(_ value: Any?, forKey key: String) { lock.lock(); values[key] = value; lock.unlock() }
    public override func removeObject(forKey key: String) { lock.lock(); values[key] = nil; lock.unlock() }
    public override func dictionaryRepresentation() -> [String: Any] { lock.lock(); defer { lock.unlock() }; return values }
    func clear() { lock.lock(); values = [:]; lock.unlock() }
}
