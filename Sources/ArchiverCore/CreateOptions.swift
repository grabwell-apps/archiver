import Foundation
import CryptoKit

/// Compression levels in plain words (G-A1.24), mapped to each format's own scale.
public enum CompressionLevel: Int, Codable, CaseIterable, Sendable {
    case store = 0, fastest = 1, fast = 3, normal = 5, maximum = 7, ultra = 9

    public var label: String {
        switch self {
        case .store: return L("None (store)")
        case .fastest: return L("Fastest")
        case .fast: return L("Fast")
        case .normal: return L("Normal")
        case .maximum: return L("Maximum")
        case .ultra: return L("Ultra (slowest)")
        }
    }

    /// The hint under the level (G-A1.24).
    public var hint: String {
        switch self {
        case .store: return L("No compression: fastest, largest.")
        case .fastest, .fast: return L("Faster, a little larger.")
        case .normal: return L("A good balance (the default).")
        case .maximum, .ultra: return L("Smaller, slower, uses more memory.")
        }
    }

    var zipLevel: Int { [0: 0, 1: 1, 3: 3, 5: 6, 7: 9, 9: 9][rawValue]! }
    var gzipLevel: Int { max(1, [0: 1, 1: 1, 3: 3, 5: 6, 7: 9, 9: 9][rawValue]!) }
    var xzLevel: Int { [0: 0, 1: 1, 3: 3, 5: 6, 7: 7, 9: 9][rawValue]! }
    var zstdLevel: Int { [0: 1, 1: 1, 3: 2, 5: 3, 7: 12, 9: 19][rawValue]! }
    var lz4Level: Int { [0: 1, 1: 1, 3: 2, 5: 3, 7: 7, 9: 9][rawValue]! }
    var sevenZipLevel: Int { rawValue }
}

/// Compression method per format (G-A1.25). Deflate64 can only be read, not written.
public enum CreateMethod: String, Codable, CaseIterable, Sendable {
    case deflate, store, bzip2, lzma, lzma2, xz, zstd, ppmd

    public var label: String {
        switch self {
        case .deflate: return "Deflate"
        case .store: return L("Store (no compression)")
        case .bzip2: return "BZip2"
        case .lzma: return "LZMA"
        case .lzma2: return "LZMA2"
        case .xz: return "xz"
        case .zstd: return "Zstandard"
        case .ppmd: return L("PPMd (text)")
        }
    }

    public static func choices(for f: CreateFormat) -> [CreateMethod] {
        switch f {
        case .zip: return [.deflate, .zstd, .lzma, .xz, .bzip2, .store]
        case .sevenZip: return [.lzma2, .lzma, .ppmd, .bzip2, .deflate, .zstd, .store]
        default: return []
        }
    }

    public static func standard(for f: CreateFormat) -> CreateMethod? {
        switch f {
        case .zip: return .deflate
        case .sevenZip: return .lzma2
        default: return nil
        }
    }

    /// ZIPs made with anything but Deflate or Store open only in newer tools (G-A1.23).
    public var needsModernZipTool: Bool { ![.deflate, .store].contains(self) }
}

/// Paths stored in the archive (G-A1.42).
public enum PathMode: String, Codable, CaseIterable, Sendable {
    case relative, full, none
    public var label: String {
        switch self {
        case .relative: return L("Relative to the selected items")
        case .full: return L("Full path from the disk's top level")
        case .none: return L("No folders (all files at the top level)")
        }
    }
}

/// Mac metadata (extended attributes, Finder info, tags, resource forks) (G-A1.52).
public enum MacMetadataRule: String, Codable, CaseIterable, Sendable {
    case formatDefault, include, leaveOut
    public var label: String {
        switch self {
        case .formatDefault: return L("tar: include; ZIP: leave out (no __MACOSX folder)")
        case .include: return L("Include")
        case .leaveOut: return L("Leave out")
        }
    }
    public func applies(to f: CreateFormat) -> Bool {
        switch self {
        case .include: return f.keepsMacMetadata
        case .leaveOut: return false
        case .formatDefault: return f.isTar
        }
    }
}

/// Adding to an archive that exists (G-A1.38).
public enum CreateUpdateMode: String, Codable, CaseIterable, Sendable {
    case addReplace, update, freshen, skipExisting, sync
    public var label: String {
        switch self {
        case .addReplace: return L("Add and replace items")
        case .update: return L("Add, and replace only with newer items")
        case .freshen: return L("Only replace items already inside, if newer")
        case .skipExisting: return L("Add, but keep items already inside")
        case .sync: return L("Synchronize (also removes items gone from disk)")
        }
    }
}

/// The new archive file's own date (G-A1.50).
public enum ArchiveDateRule: String, Codable, CaseIterable, Sendable {
    case now, latestFile, original
    public var label: String {
        switch self {
        case .now: return L("Now")
        case .latestFile: return L("The newest file's date")
        case .original: return L("The original archive's date (when updating)")
        }
    }
}

public struct CreateOptions: Sendable {
    public var format: CreateFormat = .zip
    public var level: CompressionLevel = .normal
    /// nil: the format's standard method.
    public var method: CreateMethod?
    /// Leave out `.DS_Store`, `._*`, `__MACOSX` and similar (G-A1.53).
    public var excludeJunk = true
    public var macMetadata: MacMetadataRule = .formatDefault
    /// Store symbolic links as links (default) rather than the files they point to (G-A1.48).
    public var storeLinksAsLinks = true
    /// When the only item is a folder: store its contents without the folder itself (G-A1.45).
    public var contentsOnly = false
    /// Replace an existing archive of the same name instead of picking "name 2".
    public var replaceExisting = false
    /// Add into an existing archive of the same name instead of picking "name 2" (G-A1.38). Formats that can't be
    /// updated get a new name.
    public var update: CreateUpdateMode?
    /// Threads for formats that can use several (xz, zstd, 7z); 0 = automatic.
    public var threads = 0
    /// Encrypt with this password (ZIP: AES-256).
    public var password: String?
    /// ZIP with a password: how it is encrypted (G-A5.2).
    public var zipEncryption: ZipEncryption = .aes256
    /// 7z with a password: the names are encrypted too, so the listing needs the password (G-A5.3).
    public var encryptNames = true
    /// 7z: one solid block (smaller) or each file on its own (faster to change and to open one file).
    public var solid = true
    /// Split into parts of this many bytes (0 = one file); 7z writes name.7z.001, .002 … (G-A6.1).
    public var volumeSize: Int64 = 0
    public var pathMode: PathMode = .relative
    /// Only files matching one of these masks (empty: all). Exclusions win (G-A1.43).
    public var includeMasks: [String] = []
    public var excludeMasks: [String] = []
    /// Only files modified after / before this date (G-A1.44).
    public var newerThan: Date?
    public var olderThan: Date?
    /// ZIP: files matching these are stored without trying to compress them (G-A1.34).
    public var storeMasks: [String] = CreateOptions.alreadyCompressed
    /// Store creation dates (default) and last-opened dates (off) where the format can (G-A1.49).
    public var storeCreationTime = true
    public var storeAccessTime = false
    /// Names in composed form, as Windows and Linux expect (G-A9.30).
    public var normalizeNFC = true
    /// Replace characters Windows can't use in names (G-A12.6).
    public var windowsSafeNames = false
    /// ZIP names in a legacy code page instead of UTF-8 (G-A1.54), e.g. "CP437". nil: UTF-8 with the flag.
    public var zipNameEncoding: String?
    /// ZIP archive comment (G-A1.63).
    public var comment: String?
    public var archiveDate: ArchiveDateRule = .now

    public init() {}

    public static let alreadyCompressed = ["*.jpg", "*.jpeg", "*.png", "*.gif", "*.heic", "*.webp", "*.mp3", "*.m4a", "*.aac",
                                           "*.mp4", "*.m4v", "*.mov", "*.mkv", "*.zip", "*.7z", "*.rar", "*.gz", "*.bz2",
                                           "*.xz", "*.zst", "*.dmg", "*.pkg", "*.docx", "*.xlsx", "*.pptx", "*.pdf"]

    public var effectiveMethod: CreateMethod? { level == .store && CreateMethod.standard(for: format) != nil ? .store : (method ?? CreateMethod.standard(for: format)) }
}

/// A file as it was when it went into the archive: originals are moved to the Trash only if unchanged (G-A1.56).
public struct SourceStamp: Sendable, Equatable {
    public var url: URL
    public var size: Int64
    public var modified: Date?

    public var isUnchanged: Bool {
        // stat, not URL resource values: a URL keeps the values it read first.
        var st = stat()
        guard stat(url.path, &st) == 0, Int64(st.st_size) == size, let modified else { return false }
        let now = TimeInterval(st.st_mtimespec.tv_sec) + TimeInterval(st.st_mtimespec.tv_nsec) / 1e9
        return abs(now - modified.timeIntervalSince1970) < 0.000_01
    }
}

public struct CreateResult: Sendable {
    public var archive: URL
    /// The format really written (a single-file format given a folder becomes its tar variant, G-A1.19).
    public var format: CreateFormat
    public var entries: Int
    public var sourceBytes: Int64
    public var archiveBytes: Int64
    /// Items that couldn't be read and were left out (G-A1.46).
    public var skipped: [(path: String, reason: String)]
    /// Plain-language notes: renamed for flat mode, metadata a format can't keep, entries kept from the old archive.
    public var notes: [String] = []
    /// The files that went in, with their size and date at that moment.
    public var sources: [SourceStamp] = []
    /// The archive existed and was updated rather than made new.
    public var updated = false
    /// The test after creating: nil when it didn't run.
    public var testPassed: Bool?
}

/// SHA-256 of a file, streamed (G-A7.4).
public enum Checksum {
    public static func sha256(_ url: URL) -> String? {
        guard let h = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? h.close() }
        var hasher = SHA256()
        while let d = try? h.read(upToCount: 1 << 20), !d.isEmpty { hasher.update(data: d) }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
}

/// Name rules for new archives (G-A1.11, G-A1.12).
public enum NameTemplate {
    /// Tokens: {name} {ext} {parent} {date} {time} {year} {month} {day} {hour} {minute} {counter} {user}.
    public static let tokens = ["{name}", "{ext}", "{parent}", "{date}", "{time}", "{year}", "{month}", "{day}",
                                "{hour}", "{minute}", "{counter}", "{user}"]

    /// The archive's base name (without the format extension) for these items.
    public static func render(_ template: String, items: [URL], keepItemExtension: Bool = false, date: Date = Date(),
                              counter: Int = 1, user: String = NSUserName()) -> String {
        guard let first = items.first else { return L("Archive") }
        let parent = first.deletingLastPathComponent().lastPathComponent
        let one = items.count == 1
        let raw = first.lastPathComponent
        let isDir = ArchiveNaming.isDirectory(first)
        let ext = isDir ? "" : (raw as NSString).pathExtension
        let stem = (one && !isDir && !keepItemExtension && !ext.isEmpty) ? (raw as NSString).deletingPathExtension : raw
        let name = one ? stem : (parent.isEmpty || parent == "/" ? L("Archive") : parent)
        let c = Calendar(identifier: .gregorian).dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
        func two(_ v: Int?) -> String { String(format: "%02d", v ?? 0) }
        let values: [String: String] = [
            "{name}": name, "{ext}": ext, "{parent}": parent,
            "{date}": "\(c.year ?? 0)-\(two(c.month))-\(two(c.day))",
            "{time}": "\(two(c.hour)).\(two(c.minute)).\(two(c.second))",
            "{year}": "\(c.year ?? 0)", "{month}": two(c.month), "{day}": two(c.day),
            "{hour}": two(c.hour), "{minute}": two(c.minute), "{counter}": "\(counter)", "{user}": user,
        ]
        var out = template.isEmpty ? "{name}" : template
        for (k, v) in values { out = out.replacingOccurrences(of: k, with: v) }
        out = SafePath.cleanLeaf(out.trimmingCharacters(in: .whitespaces))
        return out.isEmpty ? name : out
    }

    /// "abc" + format → "abc.zip"; zipx for ZIPs with modern methods when asked (G-A1.23).
    public static func fileName(base: String, format: CreateFormat, zipx: Bool = false) -> String {
        base + "." + (format == .zip && zipx ? "zipx" : format.fileExtension)
    }
}

/// Stored names made safe for Windows (G-A12.6): characters Windows forbids become "_", trailing dots and spaces go.
public enum WindowsNames {
    static let forbidden = Set("<>:\"\\|?*")
    static let reserved: Set<String> = Set(["CON", "PRN", "AUX", "NUL"] + (1...9).flatMap { ["COM\($0)", "LPT\($0)"] })

    public static func safe(_ component: String) -> String {
        var s = String(component.map { forbidden.contains($0) || ($0.asciiValue ?? 32) < 32 ? "_" : $0 })
        while let last = s.last, last == "." || last == " " { s.removeLast() }
        if s.isEmpty { s = "_" }
        let stem = s.split(separator: ".", maxSplits: 1).first.map(String.init)?.uppercased() ?? ""
        if reserved.contains(stem) { s = "_" + s }
        return s
    }

    public static func safePath(_ path: String) -> String {
        path.split(separator: "/", omittingEmptySubsequences: true).map { safe(String($0)) }.joined(separator: "/")
    }
}
