import Foundation

/// Where new archives go (G-A1.13, G-A9.25).
public enum CreateDestinationRule: String, Codable, CaseIterable, Sendable {
    case nextToItems, ask, fixedFolder, lastFolder
    public var label: String {
        switch self {
        case .nextToItems: return L("Next to the items")
        case .ask: return L("A folder I choose each time")
        case .fixedFolder: return L("This folder:")
        case .lastFolder: return L("The last folder used")
        }
    }
}

/// What happens to the originals after a fully successful compression (G-A1.56, G-A9.26).
public enum SourcesAfterAction: String, Codable, CaseIterable, Sendable {
    case leave, trash, moveToFolder
    public var label: String {
        switch self {
        case .leave: return L("Leave them")
        case .trash: return L("Move them to the Trash")
        case .moveToFolder: return L("Move them to a folder")
        }
    }
}

/// When the archive's name is taken (a one-step compress never adds into an existing archive).
public enum WhenArchiveExists: Codable, Equatable, Sendable, Hashable {
    case newName, replace, update(CreateUpdateMode)
    public var label: String {
        switch self {
        case .newName: return L("Make a new archive (“name 2”)")
        case .replace: return L("Replace it")
        case .update(let m): return m.label
        }
    }
    public static var all: [WhenArchiveExists] { [.newName, .replace] + CreateUpdateMode.allCases.map { .update($0) } }
}

/// A named set of create options (G-A1.36, G-A9.28). A preset never stores a password: "Encrypt" asks for one
/// each time (saved passwords arrive with the Keychain, M7/M11).
public struct CompressPreset: Codable, Equatable, Identifiable, Sendable {
    public var id: String { name }
    public var name: String
    public var format: CreateFormat = .zip
    public var level: CompressionLevel = .normal
    public var method: CreateMethod?
    public var encrypt = false
    /// 7z with a password: hide the names too.
    public var encryptNames = true
    public var macMetadata: MacMetadataRule = .formatDefault
    public var excludeJunk = true
    public var contentsOnly = false
    public var perItem = false
    public var doubleExtension = false
    public var pathMode: PathMode = .relative
    public var windowsSafeNames = false
    public var normalizeNFC = true
    public var testAfter = false
    public var sourcesAfter: SourcesAfterAction = .leave
    public var excludeMasks: [String] = []
    public var comment = ""
    public var zipx = false
    /// Start compressing at once from the Preset menu, without the Compress window (G-A1.5).
    public var immediate = true

    public init(name: String) { self.name = name }

    enum CodingKeys: String, CodingKey {
        case name, format, level, method, encrypt, encryptNames, macMetadata, excludeJunk, contentsOnly, perItem, doubleExtension, pathMode,
             windowsSafeNames, normalizeNFC, testAfter, sourcesAfter, excludeMasks, comment, zipx, immediate
    }

    /// Missing keys (an older or newer version wrote the preset) take the defaults.
    public init(from d: Decoder) throws {
        let c = try d.container(keyedBy: CodingKeys.self)
        let base = CompressPreset(name: try c.decodeIfPresent(String.self, forKey: .name) ?? L("Preset"))
        self = base
        format = (try? c.decodeIfPresent(CreateFormat.self, forKey: .format)) ?? base.format
        level = (try? c.decodeIfPresent(CompressionLevel.self, forKey: .level)) ?? base.level
        method = try? c.decodeIfPresent(CreateMethod.self, forKey: .method)
        encrypt = (try? c.decodeIfPresent(Bool.self, forKey: .encrypt)) ?? base.encrypt
        encryptNames = (try? c.decodeIfPresent(Bool.self, forKey: .encryptNames)) ?? base.encryptNames
        macMetadata = (try? c.decodeIfPresent(MacMetadataRule.self, forKey: .macMetadata)) ?? base.macMetadata
        excludeJunk = (try? c.decodeIfPresent(Bool.self, forKey: .excludeJunk)) ?? base.excludeJunk
        contentsOnly = (try? c.decodeIfPresent(Bool.self, forKey: .contentsOnly)) ?? base.contentsOnly
        perItem = (try? c.decodeIfPresent(Bool.self, forKey: .perItem)) ?? base.perItem
        doubleExtension = (try? c.decodeIfPresent(Bool.self, forKey: .doubleExtension)) ?? base.doubleExtension
        pathMode = (try? c.decodeIfPresent(PathMode.self, forKey: .pathMode)) ?? base.pathMode
        windowsSafeNames = (try? c.decodeIfPresent(Bool.self, forKey: .windowsSafeNames)) ?? base.windowsSafeNames
        normalizeNFC = (try? c.decodeIfPresent(Bool.self, forKey: .normalizeNFC)) ?? base.normalizeNFC
        testAfter = (try? c.decodeIfPresent(Bool.self, forKey: .testAfter)) ?? base.testAfter
        sourcesAfter = (try? c.decodeIfPresent(SourcesAfterAction.self, forKey: .sourcesAfter)) ?? base.sourcesAfter
        excludeMasks = (try? c.decodeIfPresent([String].self, forKey: .excludeMasks)) ?? base.excludeMasks
        comment = (try? c.decodeIfPresent(String.self, forKey: .comment)) ?? base.comment
        zipx = (try? c.decodeIfPresent(Bool.self, forKey: .zipx)) ?? base.zipx
        immediate = (try? c.decodeIfPresent(Bool.self, forKey: .immediate)) ?? base.immediate
    }

    public static let standardName = "Standard ZIP"

    /// Factory presets (G-A1.36). Splitting presets ("Keep under 25 MB for mail", "Split for DVD") arrive with
    /// split volumes (M8).
    public static var factory: [CompressPreset] {
        var standard = CompressPreset(name: standardName)
        standard.immediate = true
        var fast = CompressPreset(name: "Fast ZIP (opens everywhere)")
        fast.level = .fastest
        var small = CompressPreset(name: "Small 7z")
        small.format = .sevenZip; small.level = .ultra
        var zst = CompressPreset(name: "tar.zst fastest")
        zst.format = .tarZst; zst.level = .fastest
        var xz = CompressPreset(name: "tar.xz small")
        xz.format = .tarXz; xz.level = .maximum
        var clean = CompressPreset(name: "Clean and Zip (no Mac files)")
        clean.macMetadata = .leaveOut; clean.windowsSafeNames = true
        var each = CompressPreset(name: "Zip each item")
        each.perItem = true
        var enc = CompressPreset(name: "Encrypted ZIP (AES-256)")
        enc.encrypt = true
        var enc7z = CompressPreset(name: "Encrypted 7z (names hidden)")
        enc7z.format = .sevenZip; enc7z.encrypt = true; enc7z.encryptNames = true
        var backup = CompressPreset(name: "Mac backup (tar.gz with Mac metadata)")
        backup.format = .tarGz; backup.macMetadata = .include; backup.excludeJunk = false; backup.testAfter = true
        return [standard, fast, small, zst, xz, clean, each, enc, enc7z, backup]
    }

    /// The preset's create options (the password is added by whoever asked for it).
    public func options(settings s: Settings) -> CreateOptions {
        var o = CreateOptions()
        o.format = format
        o.level = level
        o.method = method
        o.macMetadata = macMetadata
        o.excludeJunk = excludeJunk
        o.contentsOnly = contentsOnly
        o.pathMode = pathMode
        o.windowsSafeNames = windowsSafeNames
        o.normalizeNFC = normalizeNFC
        o.excludeMasks = excludeMasks + s.filterMasks(compress: true)
        o.storeMasks = s.storeMasks
        o.comment = comment.isEmpty ? nil : comment
        o.encryptNames = encryptNames
        return o
    }
}

/// The Compress window's last choices for one format (G-A9.27). Never the password.
public struct FormatChoices: Codable, Equatable, Sendable {
    public var level: CompressionLevel = .normal
    public var method: CreateMethod?
    public var macMetadata: MacMetadataRule = .formatDefault
    public var storeCreationTime = true
    public var storeAccessTime = false
    public var storeLinksAsLinks = true
    /// 7z: one solid block.
    public var solid = true
    /// 7z with a password: hide the names too.
    public var encryptNames = true
    /// ZIP with a password: how it is encrypted (G-A5.2).
    public var zipEncryption: ZipEncryption = .aes256
    public init() {}

    enum CodingKeys: String, CodingKey { case level, method, macMetadata, storeCreationTime, storeAccessTime, storeLinksAsLinks, solid, encryptNames, zipEncryption }
    public init(from d: Decoder) throws {
        let c = try d.container(keyedBy: CodingKeys.self)
        level = (try? c.decodeIfPresent(CompressionLevel.self, forKey: .level)) ?? .normal
        method = try? c.decodeIfPresent(CreateMethod.self, forKey: .method)
        macMetadata = (try? c.decodeIfPresent(MacMetadataRule.self, forKey: .macMetadata)) ?? .formatDefault
        storeCreationTime = (try? c.decodeIfPresent(Bool.self, forKey: .storeCreationTime)) ?? true
        storeAccessTime = (try? c.decodeIfPresent(Bool.self, forKey: .storeAccessTime)) ?? false
        storeLinksAsLinks = (try? c.decodeIfPresent(Bool.self, forKey: .storeLinksAsLinks)) ?? true
        solid = (try? c.decodeIfPresent(Bool.self, forKey: .solid)) ?? true
        encryptNames = (try? c.decodeIfPresent(Bool.self, forKey: .encryptNames)) ?? true
        zipEncryption = (try? c.decodeIfPresent(ZipEncryption.self, forKey: .zipEncryption)) ?? .aes256
    }
}

/// A named rule that leaves files out when compressing and/or extracting (G-A9.29).
public struct FilterRule: Codable, Equatable, Identifiable, Sendable {
    public var id: String { name }
    public var name: String
    public var masks: [String]
    public var compress: Bool
    public var extract: Bool

    public init(name: String, masks: [String], compress: Bool, extract: Bool) {
        self.name = name; self.masks = masks; self.compress = compress; self.extract = extract
    }

    enum CodingKeys: String, CodingKey { case name, masks, compress, extract }
    public init(from d: Decoder) throws {
        let c = try d.container(keyedBy: CodingKeys.self)
        name = (try? c.decodeIfPresent(String.self, forKey: .name)) ?? L("Rule")
        masks = (try? c.decodeIfPresent([String].self, forKey: .masks)) ?? []
        compress = (try? c.decodeIfPresent(Bool.self, forKey: .compress)) ?? false
        extract = (try? c.decodeIfPresent(Bool.self, forKey: .extract)) ?? false
    }

    public static var factory: [FilterRule] {
        [FilterRule(name: "Version control folders", masks: [".git", ".svn", ".hg"], compress: false, extract: false),
         FilterRule(name: "Build folders", masks: ["node_modules", ".build", "DerivedData", "__pycache__", "*.o"], compress: false, extract: false),
         FilterRule(name: "Temporary files", masks: ["*.tmp", "*~", "*.swp", ".~lock.*"], compress: false, extract: false),
         FilterRule(name: "Log files", masks: ["*.log"], compress: false, extract: false)]
    }
}

public extension Settings {
    /// Masks of the filter rules that are on for compressing or extracting.
    func filterMasks(compress: Bool) -> [String] {
        filterRules.filter { compress ? $0.compress : $0.extract }.flatMap(\.masks)
    }

    var defaultPreset: CompressPreset {
        compressPresets.first { $0.name == defaultCompressPreset } ?? compressPresets.first ?? CompressPreset(name: CompressPreset.standardName)
    }
}
