import Foundation

/// Formats we write (G-A1.15). Default: ZIP, because it opens everywhere.
public enum CreateFormat: String, Codable, CaseIterable, Sendable {
    case zip, sevenZip = "7z", tar, tarGz = "tar.gz", tarBz2 = "tar.bz2", tarXz = "tar.xz", tarZst = "tar.zst"
    /// Single-file compression: one file in, one compressed file out. Several items or a folder are tarred first
    /// automatically (G-A1.19).
    case gz, bz2, xz, zst
    /// Extra formats (G-A1.16): through libarchive (cpio.gz, ISO 9660, tar.lz4, tar.lz) and through Apple's own
    /// tools (Apple Archive, disk image).
    case cpgz, iso, tarLz4 = "tar.lz4", tarLz = "tar.lz", aar, dmg
    /// Apple Encrypted Archive: an Apple Archive that is always protected by a password (G-A5.6).
    case aea

    public var fileExtension: String { rawValue }

    /// The main list in the Compress window; the others are under "More formats".
    public static let common: [CreateFormat] = [.zip, .sevenZip, .tarGz, .tarXz, .tarZst, .tarBz2, .tar]
    public static let more: [CreateFormat] = [.gz, .bz2, .xz, .zst, .tarLz4, .tarLz, .cpgz, .iso, .aar, .aea, .dmg]

    public var displayName: String {
        switch self {
        case .zip: return "ZIP"
        case .sevenZip: return "7z"
        case .tar: return "tar"
        case .tarGz: return "tar.gz"
        case .tarBz2: return "tar.bz2"
        case .tarXz: return "tar.xz"
        case .tarZst: return "tar.zst"
        case .gz: return "gzip (.gz)"
        case .bz2: return "bzip2 (.bz2)"
        case .xz: return "xz (.xz)"
        case .zst: return "Zstandard (.zst)"
        case .cpgz: return "cpio.gz (.cpgz)"
        case .iso: return L("ISO image (.iso)")
        case .tarLz4: return "tar.lz4"
        case .tarLz: return "tar.lz (lzip)"
        case .aar: return L("Apple Archive (.aar)")
        case .dmg: return L("Disk image (.dmg)")
        case .aea: return L("Apple Encrypted Archive (.aea)")
        }
    }

    /// One line shown next to the format (G-A1.15).
    public var summary: String {
        switch self {
        case .zip: return L("Opens on every computer and phone.")
        case .sevenZip: return L("Smaller files; needs a 7z-capable app to open.")
        case .tar: return L("Keeps Unix permissions and links; no compression.")
        case .tarGz: return L("Common on Linux and macOS; fast.")
        case .tarBz2: return L("Older Unix format; smaller than gzip, slower.")
        case .tarXz: return L("Small files; slower to make.")
        case .tarZst: return L("Fast and small; needs a recent tool to open.")
        case .gz, .bz2, .xz, .zst: return L("Compresses a single file.")
        case .cpgz: return L("Old macOS format that Archive Utility opens.")
        case .iso: return L("A CD or DVD image; opens in Finder.")
        case .tarLz4: return L("Very fast, larger files.")
        case .tarLz: return L("Small files with a format made for long-term storage.")
        case .aar: return L("Apple's own format; opens on Macs with macOS 11 or later.")
        case .dmg: return L("A compressed disk image that opens in Finder; can be encrypted.")
        case .aea: return L("An encrypted Apple Archive; opens with macOS's own tools (macOS 12 or later).")
        }
    }

    /// Single-file formats can't hold a folder or several files on their own.
    public var isSingleFile: Bool { [.gz, .bz2, .xz, .zst].contains(self) }

    /// The tar variant used when a single-file format is given several items or a folder.
    public var tarVariant: CreateFormat {
        switch self {
        case .gz: return .tarGz
        case .bz2: return .tarBz2
        case .xz: return .tarXz
        case .zst: return .tarZst
        default: return self
        }
    }

    public var isTar: Bool { [.tar, .tarGz, .tarBz2, .tarXz, .tarZst, .tarLz4, .tarLz].contains(self) }

    /// Whether the format can keep extended attributes and other Mac metadata (tar: "._" companions that
    /// macOS reads back; ZIP: the __MACOSX folder Archive Utility writes).
    public var keepsMacMetadata: Bool { isTar || self == .zip }

    /// Made by Apple's tools rather than libarchive: no methods; passwords only for .aea and .dmg.
    public var usesAppleTool: Bool { self == .aar || self == .dmg || self == .aea }

    /// Formats whose existing archives can be updated (items added or replaced) (G-A1.38).
    public var canUpdate: Bool { self == .zip || self == .sevenZip || [.tar, .tarGz, .tarBz2, .tarXz, .tarZst].contains(self) }

    /// Which compression levels mean anything for the format.
    public var hasLevels: Bool { ![.tar, .iso, .cpgz, .dmg].contains(self) }

    /// Formats that can be protected by a password: ZIP and 7z (AES), encrypted disk images and .aea (G-A5.6).
    public var canEncrypt: Bool { [.zip, .sevenZip, .dmg, .aea].contains(self) }

    /// .aea exists only encrypted.
    public var requiresPassword: Bool { self == .aea }

    /// Formats that can be written in parts (G-A6.1): 7z and ZIP as their own sets, the others cut into .001 parts.
    /// Disk images and Apple archives are made by macOS and aren't split.
    public var canSplit: Bool { !usesAppleTool }

    /// The shortest password the format accepts, in UTF-8 bytes: macOS refuses .aea passwords under 20 (seen on
    /// macOS 27); the others take any length.
    public var minimumPasswordBytes: Int { self == .aea ? 20 : 1 }

    /// The format named by a file name's extension, longest match first ("x.tar.gz" → tar.gz, "x.tgz" → tar.gz).
    public static func from(fileName: String) -> CreateFormat? {
        let n = fileName.lowercased()
        let aliases: [(String, CreateFormat)] = [(".tgz", .tarGz), (".tbz2", .tarBz2), (".tbz", .tarBz2), (".txz", .tarXz),
                                                (".tzst", .tarZst), (".zipx", .zip), (".cpio.gz", .cpgz)]
        for (ext, f) in aliases where n.hasSuffix(ext) { return f }
        return allCases.sorted { $0.rawValue.count > $1.rawValue.count }.first { n.hasSuffix("." + $0.rawValue) }
    }
}

/// Naming rules shared by extracting and creating.
public enum ArchiveNaming {
    /// Extensions that are part of an archive's name, longest first so "tar.gz" wins over "gz".
    public static let archiveExtensions: [String] = [
        "tar.gz", "tar.bz2", "tar.xz", "tar.zst", "tar.lz4", "tar.lzma", "tar.z", "tar.lz",
        "zip", "zipx", "7z", "rar", "tar", "tgz", "tbz", "tbz2", "txz", "tzst", "tlz", "gz", "bz2", "xz", "zst", "lz4",
        "lzma", "z", "cpio", "xar", "iso", "cab", "lzh", "lha", "ar", "pax", "cpgz", "aar", "yaa", "aea", "warc", "jar",
    ]

    /// "Photos.tar.gz" → "Photos"; "report.pdf.gz" → "report.pdf"; volume suffixes ".001", ".part1.rar" too
    /// (G-A2.18).
    public static func baseName(of archive: URL) -> String {
        var name = archive.lastPathComponent
        // Volume suffixes: name.7z.001, name.part01.rar, name.z01 are handled by their first part's name.
        if let r = name.range(of: #"\.(\d{3})$"#, options: .regularExpression) { name.removeSubrange(r) }
        if let r = name.range(of: #"\.part\d+(?=\.rar$)"#, options: [.regularExpression, .caseInsensitive]) { name.removeSubrange(r) }
        let lower = name.lowercased()
        for ext in archiveExtensions where lower.hasSuffix("." + ext) && lower.count > ext.count + 1 {
            return String(name.dropLast(ext.count + 1))
        }
        return (name as NSString).deletingPathExtension.isEmpty ? name : (name as NSString).deletingPathExtension
    }

    /// Every file of a split set, starting from any part (name.7z.001…, name.part1.rar…, name.zip + name.z01…,
    /// name.rar + name.r00…); just the archive itself when it isn't split. Used to move all parts together (G-A2.34).
    public static func volumeSet(of archive: URL, fm: FileManager = .default) -> [URL] {
        let folder = archive.deletingLastPathComponent()
        let name = archive.lastPathComponent
        let files = (try? fm.contentsOfDirectory(atPath: folder.path)) ?? []
        func matching(_ pattern: String) -> [URL] {
            files.filter { $0.range(of: pattern, options: [.regularExpression, .caseInsensitive]) != nil }.sorted()
                .map { folder.appendingPathComponent($0) }
        }
        func esc(_ s: String) -> String { NSRegularExpression.escapedPattern(for: s) }
        if let r = name.range(of: #"\.\d{3}$"#, options: .regularExpression) {
            return matching("^" + esc(String(name[..<r.lowerBound])) + #"\.\d{3}$"#)
        }
        if let r = name.range(of: #"\.part\d+\.rar$"#, options: [.regularExpression, .caseInsensitive]) {
            return matching("^" + esc(String(name[..<r.lowerBound])) + #"\.part\d+\.rar$"#)
        }
        let lower = name.lowercased()
        let stem = (name as NSString).deletingPathExtension
        if lower.hasSuffix(".zip") || lower.range(of: #"\.z\d{2}$"#, options: .regularExpression) != nil {
            let parts = matching("^" + esc(stem) + #"\.(zip|z\d{2})$"#)
            if parts.count > 1 { return parts }
        }
        if lower.hasSuffix(".rar") || lower.range(of: #"\.r\d{2}$"#, options: .regularExpression) != nil {
            let parts = matching("^" + esc(stem) + #"\.(rar|r\d{2})$"#)
            if parts.count > 1 { return parts }
        }
        return [archive]
    }

    /// The name a single-file compressed archive's content gets: "notes.txt.gz" → "notes.txt", "data.tgz" → "data.tar".
    public static func rawContentName(of archive: URL) -> String {
        let name = archive.lastPathComponent
        let lower = name.lowercased()
        for (short, long) in [("tgz", "tar"), ("tbz", "tar"), ("tbz2", "tar"), ("txz", "tar"), ("tzst", "tar"), ("tlz", "tar")]
            where lower.hasSuffix("." + short) {
            return String(name.dropLast(short.count)) + long
        }
        let base = (name as NSString).deletingPathExtension
        return base.isEmpty ? name + ".out" : base
    }

    /// A name that doesn't exist yet in `folder`: "name", "name 2", "name 3"… keeping the extension (as Finder does,
    /// G-A2.22). `extraTaken` lists names already promised in this run.
    public static func unique(_ name: String, in folder: URL, extraTaken: Set<String> = [], fm: FileManager = .default) -> String {
        func taken(_ n: String) -> Bool {
            extraTaken.contains(n.lowercased()) || fm.fileExists(atPath: folder.appendingPathComponent(n).path)
                || (try? folder.appendingPathComponent(n).checkResourceIsReachable()) == true
                || isSymlink(folder.appendingPathComponent(n))
        }
        if !taken(name) { return name }
        let (stem, ext) = split(name)
        var i = 2
        while true {
            let candidate = ext.isEmpty ? "\(stem) \(i)" : "\(stem) \(i).\(ext)"
            if !taken(candidate) { return candidate }
            i += 1
        }
    }

    /// "Photos.tar.gz" → ("Photos", "tar.gz"); "notes.txt" → ("notes", "txt"); "folder" → ("folder", "").
    public static func split(_ name: String) -> (String, String) {
        let lower = name.lowercased()
        for ext in archiveExtensions where ext.contains(".") && lower.hasSuffix("." + ext) {
            return (String(name.dropLast(ext.count + 1)), String(name.suffix(ext.count)))
        }
        let ns = name as NSString
        let ext = ns.pathExtension
        if ext.isEmpty || ns.deletingPathExtension.isEmpty { return (name, "") }
        return (ns.deletingPathExtension, ext)
    }

    public static func isSymlink(_ url: URL) -> Bool {
        var st = stat()
        return lstat(url.path, &st) == 0 && (st.st_mode & S_IFMT) == S_IFLNK
    }

    /// Default name for a new archive (G-A1.11): one item → its name plus the extension (a file's own extension is
    /// kept: "notes.txt" → "notes.txt.zip" stays readable); several items → "Archive", or the parent folder's name.
    public static func defaultArchiveName(for items: [URL], format: CreateFormat) -> String {
        let ext = (format.isSingleFile && !(items.count == 1 && !isDirectory(items[0]))) ? format.tarVariant.fileExtension : format.fileExtension
        if items.count == 1 {
            let name = items[0].lastPathComponent
            return name + "." + ext
        }
        return L("Archive") + "." + ext
    }

    public static func isDirectory(_ url: URL) -> Bool {
        var isDir: ObjCBool = false
        return FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) && isDir.boolValue
    }
}

/// Mac and Windows clutter left out of new archives by default (G-A1.53).
public enum JunkFiles {
    public static let names: Set<String> = [".DS_Store", "__MACOSX", ".Spotlight-V100", ".Trashes", ".fseventsd",
                                            ".TemporaryItems", ".DocumentRevisions-V100", "Icon\r", "Thumbs.db", "desktop.ini"]
    public static func isJunk(_ name: String) -> Bool {
        names.contains(name) || name.hasPrefix("._")
    }
}

/// Shell-style name masks ("*.app", "*.command", "setup?.sh") matched case-insensitively against the item's name.
public enum NameMask {
    public static func matches(_ name: String, masks: [String]) -> Bool {
        masks.contains { mask in
            let m = mask.trimmingCharacters(in: .whitespaces)
            return !m.isEmpty && fnmatch(m.lowercased(), name.lowercased(), 0) == 0
        }
    }
}
