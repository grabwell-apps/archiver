import Foundation
import UniformTypeIdentifiers
import CLibArchive

/// One item in the archive window: an entry, or a folder the archive implies without storing it (G-A3.1).
public final class ArchiveNode: Hashable, @unchecked Sendable {
    /// Path in the tree, cleaned the same way extraction cleans it ("" for the root): selecting this path extracts it.
    public let path: String
    public let name: String
    public internal(set) var item: ArchiveItem?
    public let isFolder: Bool
    public internal(set) weak var parent: ArchiveNode?
    public internal(set) var children: [ArchiveNode] = []
    var childIndex: [String: ArchiveNode] = [:]
    // From the ZIP directory, when there is one.
    public internal(set) var packed: Int64?
    public internal(set) var crc: UInt32?
    public internal(set) var method: String?
    public internal(set) var comment: String?
    /// Why this entry is marked (G-A3.12): a name that leaves the archive, a damaged entry…; it isn't extracted.
    public internal(set) var warning: String?
    // Folder totals (G-A3.10).
    public internal(set) var totalSize: Int64 = 0
    public internal(set) var totalPacked: Int64 = 0
    public internal(set) var packedKnown = true
    public internal(set) var fileCount = 0
    public internal(set) var folderCount = 0

    init(path: String, name: String, isFolder: Bool, parent: ArchiveNode?) {
        self.path = path; self.name = name; self.isFolder = isFolder; self.parent = parent
    }

    public static func == (a: ArchiveNode, b: ArchiveNode) -> Bool { a === b }
    public func hash(into h: inout Hasher) { h.combine(ObjectIdentifier(self)) }

    public var isRoot: Bool { parent == nil }
    public var size: Int64? { isFolder ? totalSize : item?.size }
    public var packedSize: Int64? { isFolder ? (packedKnown && fileCount > 0 ? totalPacked : nil) : packed }
    /// Packed ÷ unpacked, 0…1 (shown as a percentage).
    public var ratio: Double? {
        guard let p = packedSize, let s = size, s > 0 else { return nil }
        return Double(p) / Double(s)
    }
    public var isEncrypted: Bool { item?.isEncrypted ?? false }
    /// Dot-files are hidden; an entry with a warning never is, so a "../" name always shows.
    public var isHidden: Bool { warning == nil && name.hasPrefix(".") }
    /// An app, bundle or other package: shown as one item unless packages are expanded (G-A3.9).
    public var isPackage: Bool { isFolder && ArchiveTree.packageExtensions.contains((name as NSString).pathExtension.lowercased()) }
    public var modified: Date? { item?.modified }
    public var fileExtension: String { isFolder && !isPackage ? "" : (name as NSString).pathExtension.lowercased() }

    /// "Folder", "PNG image", "Alias"… from the system's type descriptions.
    public var kindName: String {
        if item?.kind == .symlink { return L("Symbolic link") }
        if item?.kind == .hardlink { return L("Hard link") }
        if isFolder && !isPackage { return L("Folder") }
        let ext = (name as NSString).pathExtension
        if !ext.isEmpty, let t = UTType(filenameExtension: ext), let d = t.localizedDescription { return d }
        return isFolder ? L("Package") : (ext.isEmpty ? L("Document") : L("%@ file", ext.uppercased()))
    }

    /// Every node below this one, depth first.
    public func descendants() -> [ArchiveNode] {
        var out: [ArchiveNode] = []
        var stack = children.reversed() as [ArchiveNode]
        while let n = stack.popLast() {
            out.append(n)
            stack.append(contentsOf: n.children.reversed())
        }
        return out
    }

    /// Names from the root down, for the path bar (G-A3.3).
    public var ancestry: [ArchiveNode] {
        var out: [ArchiveNode] = []
        var n: ArchiveNode? = self
        while let x = n { out.insert(x, at: 0); n = x.parent }
        return out
    }
}

/// The listing of one archive as a tree, with the facts the window shows (G-A3.1–A3.19).
public final class ArchiveTree: @unchecked Sendable {
    public let url: URL
    public let info: ArchiveInfo
    public let root: ArchiveNode
    public let zip: ZipDirectory?
    /// Structure warnings shown with the listing (G-A2.40).
    public internal(set) var warnings: [String] = []
    public internal(set) var entryCount = 0
    /// Set when listing stopped before the end (cancelled, or damaged data).
    public internal(set) var isPartial = false
    /// The archive's own comment: ZIP's, or RAR's through unRAR (G-A3.18).
    public internal(set) var archiveComment: String?
    private var index: [String: ArchiveNode] = [:]

    public static let packageExtensions: Set<String> = [
        "app", "bundle", "framework", "plugin", "kext", "appex", "xpc", "rtfd", "pages", "numbers", "key",
        "photoslibrary", "xcodeproj", "xcworkspace", "playground", "scptd", "mdimporter", "qlgenerator", "prefpane",
        "saver", "wdgt", "lpdf", "pkg", "mpkg", "component", "vst", "vst3", "aupreset", "band", "logicx", "fcpbundle",
    ]

    public init(url: URL, info: ArchiveInfo, items: [ArchiveItem], zip: ZipDirectory? = nil, warnings: [String] = []) {
        self.url = url
        self.info = info
        self.zip = zip
        archiveComment = zip?.comment
        root = ArchiveNode(path: "", name: url.lastPathComponent, isFolder: true, parent: nil)
        index[""] = root
        self.warnings = warnings
        var byName: [String: ZipDirectory.Entry] = [:], byRaw: [Data: ZipDirectory.Entry] = [:]
        if let zip {
            for e in zip.entries {
                byRaw[e.rawName] = e
                byName[e.name.precomposedStringWithCanonicalMapping] = e
            }
        }
        let windowsZip = info.formatName.uppercased().hasPrefix("ZIP")
        var unsafe = 0
        for item in items {
            entryCount += 1
            let isWin = windowsZip && item.path.contains("\\") && !item.path.contains("/")
            let node: ArchiveNode
            switch SafePath.clean(item.path, windowsNames: isWin) {
            case .ok(let p, _):
                node = insert(p, folder: item.kind == .directory)
            case .refused(let why):
                if why == .empty && item.kind == .directory { continue }
                unsafe += 1
                let shown = SafePath.displayName(item.path.isEmpty ? L("(no name)") : item.path)
                node = ArchiveNode(path: "\u{0}" + item.path, name: shown, isFolder: false, parent: root)
                root.children.append(node)
                node.warning = why == .climbsOut ? L("This name leads outside the archive; it is never extracted.")
                                                 : L("This entry has no name; it is never extracted.")
            }
            node.item = item
            if zip != nil {
                let e = item.rawNameBytes.flatMap { byRaw[$0] } ?? byName[item.path.precomposedStringWithCanonicalMapping]
                    ?? byName[item.path.precomposedStringWithCanonicalMapping + "/"]
                if let e {
                    node.packed = e.packed
                    node.crc = e.aes ? nil : e.crc
                    node.method = (e.encrypted ? (e.aes ? "AES " : "ZipCrypto ") : "") + ZipDirectory.methodName(e.method)
                    node.comment = e.comment
                }
            }
        }
        if unsafe > 0 { self.warnings.append(unsafe == 1 ? L("1 entry has a name that leads outside the archive or is empty; it is marked and never extracted.") : L("%d entries have names that lead outside the archive or are empty; they are marked and never extracted.", unsafe)) }
        if let zip {
            if zip.startOffset > 0 { self.warnings.append(L("The archive starts %@ into the file (a self-extracting program or other data is in front of it).", ByteFormat.string(zip.startOffset))) }
            if zip.trailingBytes > 0 { self.warnings.append(L("There are %@ of data after the end of the archive.", ByteFormat.string(zip.trailingBytes))) }
        }
        total(root)
    }

    @discardableResult
    private func insert(_ path: String, folder: Bool) -> ArchiveNode {
        if let n = index[path] { return n }
        let parentPath = (path as NSString).deletingLastPathComponent
        let parent = path.contains("/") ? insert(parentPath, folder: true) : root
        let n = ArchiveNode(path: path, name: (path as NSString).lastPathComponent, isFolder: folder, parent: parent)
        parent.children.append(n)
        parent.childIndex[n.name] = n
        index[path] = n
        return n
    }

    private func total(_ n: ArchiveNode) {
        n.totalSize = 0; n.totalPacked = 0; n.fileCount = 0; n.folderCount = 0; n.packedKnown = true
        for c in n.children {
            if c.isFolder {
                total(c)
                n.totalSize += c.totalSize; n.totalPacked += c.totalPacked
                n.fileCount += c.fileCount; n.folderCount += c.folderCount + 1
                if !c.packedKnown { n.packedKnown = false }
            } else {
                n.totalSize += c.item?.size ?? 0
                if let p = c.packed { n.totalPacked += p } else { n.packedKnown = false }
                n.fileCount += 1
            }
        }
    }

    public func node(at path: String) -> ArchiveNode? { index[path] }
    public var fileCount: Int { root.fileCount }
    public var folderCount: Int { root.folderCount }
    public var isEncrypted: Bool { info.hasEncryptedEntries || root.descendants().contains { $0.isEncrypted } }

    /// Distinct methods used (G-A3.16), most common first.
    public var methods: [String] {
        var counts: [String: Int] = [:]
        for n in root.descendants() where !n.isFolder { if let m = n.method { counts[m, default: 0] += 1 } }
        return counts.sorted { $0.value > $1.value }.map(\.key)
    }

    /// Children as the list shows them: hidden files and packages per the view settings (G-A3.9).
    public func children(of n: ArchiveNode, showHidden: Bool, expandPackages: Bool) -> [ArchiveNode] {
        if n.isPackage && !expandPackages && !n.isRoot { return [] }
        return n.children.filter { showHidden || !$0.isHidden }
    }

    /// Every entry below `n` in one list (flat view, G-A3.6): files, and folders that hold nothing listed.
    public func flat(under n: ArchiveNode, showHidden: Bool, expandPackages: Bool) -> [ArchiveNode] {
        var out: [ArchiveNode] = []
        func walk(_ x: ArchiveNode) {
            for c in children(of: x, showHidden: showHidden, expandPackages: expandPackages) {
                if c.isFolder && !(c.isPackage && !expandPackages) {
                    if c.children.isEmpty { out.append(c) }
                    walk(c)
                } else {
                    out.append(c)
                }
            }
        }
        walk(n)
        return out
    }

    /// Live search (G-A3.14): `*` and `?` are wildcards; plain text matches anywhere in the name, ignoring case
    /// and accents.
    public func search(_ query: String, under n: ArchiveNode, wholeArchive: Bool, showHidden: Bool) -> [ArchiveNode] {
        // "This folder" searches everything below the current folder; "Whole archive" everything.
        let pool = (wholeArchive ? root : n).descendants()
        return pool.filter { (showHidden || !$0.isHidden) && ArchiveTree.matches($0.name, query) }
    }

    public static func matches(_ name: String, _ query: String) -> Bool {
        let q = query.trimmingCharacters(in: .whitespaces)
        if q.isEmpty { return true }
        if q.contains("*") || q.contains("?") { return NameMask.matches(name, masks: [q]) }
        return name.range(of: q, options: [.caseInsensitive, .diacriticInsensitive]) != nil
    }

    /// Nodes whose names match a pattern (Select by Name, G-A3.20).
    public static func select(_ nodes: [ArchiveNode], pattern: String) -> [ArchiveNode] {
        let masks = pattern.split(whereSeparator: { $0 == ";" || $0 == "," }).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        return nodes.filter { n in masks.contains { matches(n.name, $0) } }
    }
}

// MARK: Sorting and columns

/// List columns (G-A3.7).
public enum ListColumn: String, Codable, CaseIterable, Sendable {
    case name, size, packed, ratio, kind, modified, created, accessed, permissions, owner, checksum, method, encrypted, comment, path

    public var title: String {
        switch self {
        case .name: return L("Name")
        case .size: return L("Size")
        case .packed: return L("Packed")
        case .ratio: return L("Ratio")
        case .kind: return L("Kind")
        case .modified: return L("Date Modified")
        case .created: return L("Date Created")
        case .accessed: return L("Date Last Opened")
        case .permissions: return L("Permissions")
        case .owner: return L("Owner")
        case .checksum: return L("CRC-32")
        case .method: return L("Method")
        case .encrypted: return L("Encrypted")
        case .comment: return L("Comment")
        case .path: return L("Path")
        }
    }

    public static let standard: [ListColumn] = [.name, .size, .packed, .kind, .modified]
    /// Columns whose first click sorts largest or newest first (G-A3.8).
    public var descendingFirst: Bool { [.size, .packed, .ratio, .modified, .created, .accessed].contains(self) }
}

public enum ListSort {
    /// Natural order for names ("file 2" before "file 10"); folders first when asked (G-A3.8).
    public static func sort(_ nodes: [ArchiveNode], by column: ListColumn, ascending: Bool, foldersFirst: Bool) -> [ArchiveNode] {
        func cmp(_ a: ArchiveNode, _ b: ArchiveNode) -> ComparisonResult {
            switch column {
            case .name, .path:
                let x = column == .path ? a.path : a.name, y = column == .path ? b.path : b.name
                return (x as NSString).localizedStandardCompare(y)
            case .size: return compare(a.size ?? -1, b.size ?? -1)
            case .packed: return compare(a.packedSize ?? -1, b.packedSize ?? -1)
            case .ratio: return compare(a.ratio ?? 2, b.ratio ?? 2)
            case .kind: return a.kindName.localizedStandardCompare(b.kindName)
            case .modified: return compare(a.modified ?? .distantPast, b.modified ?? .distantPast)
            case .created: return compare(a.item?.created ?? .distantPast, b.item?.created ?? .distantPast)
            case .accessed: return compare(a.item?.accessed ?? .distantPast, b.item?.accessed ?? .distantPast)
            case .permissions: return compare(a.item?.permissions ?? 0, b.item?.permissions ?? 0)
            case .owner: return (a.item?.owner ?? "").localizedStandardCompare(b.item?.owner ?? "")
            case .checksum: return compare(a.crc ?? 0, b.crc ?? 0)
            case .method: return (a.method ?? "").localizedStandardCompare(b.method ?? "")
            case .encrypted: return compare(a.isEncrypted ? 1 : 0, b.isEncrypted ? 1 : 0)
            case .comment: return (a.comment ?? "").localizedStandardCompare(b.comment ?? "")
            }
        }
        return nodes.sorted { a, b in
            if foldersFirst, a.isFolder != b.isFolder, !(a.isPackage || b.isPackage) { return a.isFolder }
            var r = cmp(a, b)
            if r == .orderedSame { r = (a.name as NSString).localizedStandardCompare(b.name) }
            return ascending ? r == .orderedAscending : r == .orderedDescending
        }
    }

    static func compare<T: Comparable>(_ a: T, _ b: T) -> ComparisonResult { a < b ? .orderedAscending : (a > b ? .orderedDescending : .orderedSame) }
}

// MARK: How values are shown (G-A3.10)

public enum SizeStyle: String, Codable, CaseIterable, Sendable { case rounded, exact, binary }
public enum DateStyle: String, Codable, CaseIterable, Sendable { case relative, short, long, iso }

public enum ListFormat {
    public static func size(_ v: Int64?, style: SizeStyle) -> String {
        guard let v else { return "—" }
        switch style {
        case .rounded, .binary:
            // "0 bytes", never "Zero KB" (desk test).
            let f = ByteCountFormatter()
            f.countStyle = style == .binary ? .binary : .file
            f.allowsNonnumericFormatting = false
            return f.string(fromByteCount: v)
        case .exact:
            let f = NumberFormatter(); f.numberStyle = .decimal
            return L("%@ bytes", f.string(from: NSNumber(value: v)) ?? "\(v)")
        }
    }

    public static func date(_ d: Date?, style: DateStyle, now: Date = Date()) -> String {
        guard let d else { return "—" }
        switch style {
        case .iso:
            let f = ISO8601DateFormatter(); f.formatOptions = [.withFullDate, .withTime, .withColonSeparatorInTime, .withSpaceBetweenDateAndTime]
            f.timeZone = .current
            return f.string(from: d)
        case .short: return DateFormatter.localizedString(from: d, dateStyle: .short, timeStyle: .short)
        case .long: return DateFormatter.localizedString(from: d, dateStyle: .long, timeStyle: .medium)
        case .relative:
            let cal = Calendar.current
            let time = DateFormatter.localizedString(from: d, dateStyle: .none, timeStyle: .short)
            if cal.isDate(d, inSameDayAs: now) { return L("Today at %@", time) }
            if let y = cal.date(byAdding: .day, value: -1, to: now), cal.isDate(d, inSameDayAs: y) { return L("Yesterday at %@", time) }
            return DateFormatter.localizedString(from: d, dateStyle: .medium, timeStyle: .short)
        }
    }

    public static func permissions(_ mode: UInt32?, folder: Bool) -> String {
        guard let mode else { return "—" }
        let chars = Array("rwxrwxrwx")
        var s = folder ? "d" : "-"
        for i in 0..<9 { s.append(mode & (1 << (8 - UInt32(i))) != 0 ? chars[i] : "-") }
        return s
    }

    public static func ratio(_ r: Double?) -> String { r.map { String(format: "%.0f %%", $0 * 100) } ?? "—" }
    public static func crc(_ c: UInt32?) -> String { c.map { String(format: "%08X", $0) } ?? "—" }

    /// The text of one cell, for export and copy.
    public static func cell(_ n: ArchiveNode, _ c: ListColumn, sizes: SizeStyle = .exact, dates: DateStyle = .iso) -> String {
        switch c {
        case .name: return n.name
        case .size: return sizes == .exact ? (n.size.map { "\($0)" } ?? "") : size(n.size, style: sizes)
        case .packed: return sizes == .exact ? (n.packedSize.map { "\($0)" } ?? "") : size(n.packedSize, style: sizes)
        case .ratio: return ratio(n.ratio)
        case .kind: return n.kindName
        case .modified: return date(n.modified, style: dates)
        case .created: return date(n.item?.created, style: dates)
        case .accessed: return date(n.item?.accessed, style: dates)
        case .permissions: return permissions(n.item?.permissions, folder: n.isFolder)
        case .owner: return [n.item?.owner, n.item?.group].compactMap { $0 }.joined(separator: ":")
        case .checksum: return n.isFolder ? "" : crc(n.crc)
        case .method: return n.method ?? ""
        case .encrypted: return n.isEncrypted ? L("Yes") : ""
        case .comment: return n.comment ?? ""
        case .path: return n.path.hasPrefix("\u{0}") ? n.name : n.path
        }
    }
}

// MARK: Export and report (G-A3.34, G-A12.10)

public enum ListingExport {
    public enum Style: String, CaseIterable, Sendable { case csvComma, csvSemicolon, tsv, text, html }

    public static func render(_ nodes: [ArchiveNode], columns: [ListColumn], style: Style, title: String = "") -> String {
        let header = columns.map(\.title)
        let rows = nodes.map { n in columns.map { ListFormat.cell(n, $0) } }
        switch style {
        case .csvComma, .csvSemicolon:
            let sep = style == .csvComma ? "," : ";"
            func q(_ s: String) -> String {
                s.contains(sep) || s.contains("\"") || s.contains("\n") ? "\"" + s.replacingOccurrences(of: "\"", with: "\"\"") + "\"" : s
            }
            return ([header] + rows).map { $0.map(q).joined(separator: sep) }.joined(separator: "\r\n") + "\r\n"
        case .tsv:
            func clean(_ s: String) -> String { s.replacingOccurrences(of: "\t", with: " ").replacingOccurrences(of: "\n", with: " ") }
            return ([header] + rows).map { $0.map(clean).joined(separator: "\t") }.joined(separator: "\n") + "\n"
        case .text:
            let all = [header] + rows
            var widths = Array(repeating: 0, count: columns.count)
            for r in all { for (i, c) in r.enumerated() { widths[i] = max(widths[i], c.count) } }
            func line(_ r: [String]) -> String {
                r.enumerated().map { i, c in i == r.count - 1 ? c : c.padding(toLength: widths[i], withPad: " ", startingAt: 0) }
                    .joined(separator: "  ").trimmingCharacters(in: .whitespaces)
            }
            var out = title.isEmpty ? "" : title + "\n\n"
            out += line(header) + "\n" + widths.map { String(repeating: "-", count: $0) }.joined(separator: "  ") + "\n"
            out += rows.map(line).joined(separator: "\n") + "\n"
            return out
        case .html:
            func esc(_ s: String) -> String {
                s.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;").replacingOccurrences(of: ">", with: "&gt;")
            }
            var out = "<!doctype html>\n<html><head><meta charset=\"utf-8\"><title>\(esc(title))</title>\n"
            out += "<style>body{font:13px -apple-system,sans-serif}table{border-collapse:collapse}td,th{padding:2px 8px;text-align:left;border-bottom:1px solid #ddd}</style></head><body>\n"
            if !title.isEmpty { out += "<h1>\(esc(title))</h1>\n" }
            out += "<table>\n<tr>" + header.map { "<th>\(esc($0))</th>" }.joined() + "</tr>\n"
            for r in rows { out += "<tr>" + r.map { "<td>\(esc($0))</td>" }.joined() + "</tr>\n" }
            return out + "</table>\n</body></html>\n"
        }
    }

    /// The report header: archive facts above the listing (G-A12.10).
    public static func reportTitle(_ t: ArchiveTree) -> String {
        L("%@ — %@, %@, %@", t.url.lastPathComponent, t.info.formatName, fileCount(t.fileCount), ByteFormat.string(t.root.totalSize))
    }
}

// MARK: Loading (G-A3.29)

public enum ArchiveListing {
    /// Reads the whole listing. `progress` gets the entry count as it grows; `partial` gets a tree of what has
    /// arrived so far, about once a second, for very large archives. Damaged data after some entries gives a partial
    /// tree with a warning rather than an error.
    public static func load(_ url: URL, passwords: [String] = [], cancel: CancelToken = CancelToken(),
                            progress: (Int) -> Void = { _ in }, partial: ((ArchiveTree) -> Void)? = nil) throws -> ArchiveTree {
        let r = try LAReader(url: url, passwords: passwords)
        var items: [ArchiveItem] = []
        var info: ArchiveInfo?
        var warnings: [String] = []
        var stoppedEarly: String?
        var lastPost = Date()
        while true {
            if cancel.isCancelled { throw ArchiveError.cancelled }
            let e: OpaquePointer?
            do {
                e = try r.next(warn: { w in if warnings.count < 20, !warnings.contains(w) { warnings.append(w) } })
            } catch let err as ArchiveError {
                if items.isEmpty { throw err }
                stoppedEarly = err.message
                break
            }
            guard let e else { break }
            if info == nil { info = r.info }
            items.append(ArchiveItem(entry: e, rawName: r.isSingleFile ? ArchiveNaming.rawContentName(of: url) : nil))
            if !r.isSingleFile { r.skipData() }
            if items.count % 500 == 0 {
                progress(items.count)
                if let partial, Date().timeIntervalSince(lastPost) > 1 {
                    lastPost = Date()
                    partial(ArchiveTree(url: url, info: info ?? r.info, items: items))
                }
            }
        }
        progress(items.count)
        let zip = Inspector.hasCheapListing(url).zip || (info?.formatName.uppercased().hasPrefix("ZIP") ?? false) ? ZipDirectory.read(url) : nil
        if let stoppedEarly { warnings.insert(L("The listing stopped early: %@", stoppedEarly), at: 0) }
        if r.indexMissing { warnings.insert(DamageText.zipIndexMissing(url.lastPathComponent), at: 0) }
        let tree = ArchiveTree(url: url, info: info ?? r.info, items: items, zip: zip, warnings: warnings)
        tree.isPartial = stoppedEarly != nil
        if let c = r.archiveComment { tree.archiveComment = c }
        return tree
    }
}
