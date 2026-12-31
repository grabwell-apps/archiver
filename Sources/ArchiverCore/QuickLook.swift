import CLibArchive
import Foundation

/// What the Quick Look extension and the Spotlight importer show (G-A4.4, G-A8.28 – G-A8.31, G-A13.34), kept here so it can be
/// tested without Finder. Listing never unpacks data; only comic pages are read, within a byte budget.
public enum QuickListing {
    public enum Stop: Equatable, Sendable {
        case complete
        /// More entries than are shown.
        case tooMany(shown: Int)
        /// Listing took longer than the time budget.
        case timedOut(shown: Int)
        /// Damage after some entries.
        case damaged(String)
    }

    public struct Result: @unchecked Sendable {
        public var tree: ArchiveTree
        public var stop: Stop
    }

    /// Lists up to `maxEntries` entries within `seconds`; whatever arrived by then is the result.
    public static func load(_ url: URL, passwords: [String] = [], maxEntries: Int = 10_000, seconds: Double = 2) throws -> Result {
        let deadline = Date().addingTimeInterval(seconds)
        let r = try LAReader(url: url, passwords: passwords)
        var items: [ArchiveItem] = []
        var info: ArchiveInfo?
        var stop = Stop.complete
        while true {
            let e: OpaquePointer?
            do { e = try r.next() } catch let err as ArchiveError {
                if items.isEmpty { throw err }
                stop = .damaged(err.message)
                break
            }
            guard let e else { break }
            if info == nil { info = r.info }
            items.append(ArchiveItem(entry: e, rawName: r.isSingleFile ? ArchiveNaming.rawContentName(of: url) : nil))
            if items.count >= maxEntries { stop = .tooMany(shown: items.count); break }
            if Date() > deadline { stop = .timedOut(shown: items.count); break }
            if !r.isSingleFile { r.skipData() }
        }
        let i = info ?? r.info
        let zip = i.formatName.uppercased().hasPrefix("ZIP") ? ZipDirectory.read(url) : nil
        let tree = ArchiveTree(url: url, info: i, items: items, zip: zip)
        if let c = r.archiveComment { tree.archiveComment = c }
        return Result(tree: tree, stop: stop)
    }
}

/// The Quick Look page: a summary, the list, and a plain message for anything that can't be listed.
public enum QuickLookPage {
    static func esc(_ s: String) -> String {
        var o = ""
        o.reserveCapacity(s.count)
        for ch in s {
            switch ch {
            case "&": o += "&amp;"
            case "<": o += "&lt;"
            case ">": o += "&gt;"
            case "\"": o += "&quot;"
            case "'": o += "&#39;"
            default: o.append(ch)
            }
        }
        return o
    }

    static func style(_ o: ExtensionOptions) -> String {
        """
        :root { color-scheme: light dark; --fg: #1d1d1f; --dim: #6e6e73; --line: #e5e5ea; --bg: #ffffff; --warn: #b25000; }
        @media (prefers-color-scheme: dark) { :root { --fg: #f5f5f7; --dim: #a1a1a6; --line: #38383a; --bg: #1e1e1e; --warn: #ff9f0a; } }
        body { font: \(max(9, min(36, o.fontSize)))px -apple-system, sans-serif; color: var(--fg); background: var(--bg); margin: 16px; }
        h1 { font-size: 1.25em; margin: 0 0 4px; word-break: break-all; }
        .sum { color: var(--dim); margin: 0 0 12px; }
        .note { color: var(--warn); margin: 0 0 12px; }
        table { border-collapse: collapse; width: 100%; }
        th { text-align: left; color: var(--dim); font-weight: 500; border-bottom: 1px solid var(--line); padding: 4px 8px; }
        td { padding: 3px 8px; border-bottom: 1px solid var(--line); white-space: nowrap; }
        td.name { white-space: normal; word-break: break-all; }
        td.num, th.num { text-align: right; font-variant-numeric: tabular-nums; }
        .folder { font-weight: 600; }
        .pages { display: flex; flex-wrap: wrap; gap: 12px; }
        .pages img { max-height: 320px; max-width: 45%; box-shadow: 0 1px 4px rgba(0,0,0,.3); }
        """
    }

    static func page(title: String, body: String, options: ExtensionOptions) -> String {
        "<!doctype html><html><head><meta charset=\"utf-8\"><style>\(style(options))</style></head><body><h1>\(esc(title))</h1>\(body)</body></html>"
    }

    /// A page for an archive that couldn't be listed.
    public static func error(_ e: ArchiveError, name: String, options: ExtensionOptions = ExtensionOptions()) -> String {
        let text: String
        switch e {
        case .passwordRequired, .wrongPassword: text = L("The names in this archive are hidden by a password. Open it in {app} to see them.")
        case .notAnArchive: text = L("This file isn't an archive {app} can read.")
        case .unsupported(_, let d): text = L("This archive can't be shown: %@", d)
        default: text = e.message
        }
        return page(title: name, body: "<p class=\"note\">\(esc(text))</p>", options: options)
    }

    /// The list, folders first or mixed, nested by indentation, hidden items left out unless asked for.
    public static func html(_ r: QuickListing.Result, options o: ExtensionOptions = ExtensionOptions(), pages: [(String, Data)] = []) -> String {
        let t = r.tree
        let root = t.root
        let files = root.fileCount, folders = root.folderCount
        let df = DateFormatter()
        df.dateStyle = .medium
        df.timeStyle = .short
        var sum = itemCount(files + folders) + " · " + L("%@ uncompressed", ByteFormat.string(root.totalSize))
        if let p = root.packedSize, root.totalSize > 0 {
            sum += " · " + L("%d%% saved", max(0, Int((1 - Double(p) / Double(root.totalSize)) * 100)))
        }
        sum += " · " + t.info.formatName
        if t.info.hasEncryptedEntries || root.descendants().contains(where: \.isEncrypted) { sum += " · " + L("protected by a password") }
        var body = "<p class=\"sum\">\(esc(sum))</p>"
        switch r.stop {
        case .complete: break
        case .tooMany(let n): body += "<p class=\"note\">\(esc(L("Only the first %d items are shown. Open the archive in {app} to see everything.", n)))</p>"
        case .timedOut(let n): body += "<p class=\"note\">\(esc(L("Listing took too long; the first %d items are shown. Open the archive in {app} to see everything.", n)))</p>"
        case .damaged(let m): body += "<p class=\"note\">\(esc(L("The listing stopped early: %@", m)))</p>"
        }
        if let c = t.archiveComment, !c.isEmpty { body += "<p class=\"sum\">\(esc(c))</p>" }
        if !pages.isEmpty {
            body += "<div class=\"pages\">"
            for (name, data) in pages {
                let ext = (name as NSString).pathExtension.lowercased()
                let mime = ext == "png" ? "image/png" : ext == "gif" ? "image/gif" : ext == "webp" ? "image/webp" : "image/jpeg"
                body += "<img alt=\"\(esc(name))\" src=\"data:\(mime);base64,\(data.base64EncodedString())\">"
            }
            body += "</div>"
            return page(title: t.url.lastPathComponent, body: body, options: o)
        }
        if files + folders == 0 {
            body += "<p class=\"note\">\(esc(L("This archive is empty.")))</p>"
            return page(title: t.url.lastPathComponent, body: body, options: o)
        }
        body += "<table><tr><th>\(esc(L("Name")))</th>"
        if o.showModified { body += "<th>\(esc(L("Modified")))</th>" }
        body += "<th class=\"num\">\(esc(L("Size")))</th>"
        if o.showPacked { body += "<th class=\"num\">\(esc(L("Packed")))</th>" }
        if o.showRatio { body += "<th class=\"num\">\(esc(L("Ratio")))</th>" }
        if o.showKind { body += "<th>\(esc(L("Kind")))</th>" }
        body += "</tr>"
        func rows(_ n: ArchiveNode, depth: Int) {
            var kids = n.children.filter { o.showHidden || !$0.isHidden }
            kids.sort { a, b in
                if o.foldersFirst, a.isFolder != b.isFolder { return a.isFolder }
                return a.name.localizedStandardCompare(b.name) == .orderedAscending
            }
            for k in kids {
                let pad = depth * 16
                body += "<tr><td class=\"name\(k.isFolder ? " folder" : "")\" style=\"padding-left:\(8 + pad)px\">\(esc(k.name))\(k.isEncrypted ? " 🔒" : "")</td>"
                if o.showModified { body += "<td>\(k.modified.map { esc(df.string(from: $0)) } ?? "")</td>" }
                body += "<td class=\"num\">\(k.size.map { esc(ByteFormat.string($0)) } ?? "")</td>"
                if o.showPacked { body += "<td class=\"num\">\(k.packedSize.map { esc(ByteFormat.string($0)) } ?? "")</td>" }
                if o.showRatio { body += "<td class=\"num\">\(k.ratio.map { "\(Int(($0 * 100).rounded()))%" } ?? "")</td>" }
                if o.showKind { body += "<td>\(esc(k.kindName))</td>" }
                body += "</tr>"
                if k.isFolder && (o.packagesAsFolders || !k.isPackage) { rows(k, depth: depth + 1) }
            }
        }
        rows(root, depth: 0)
        body += "</table>"
        return page(title: t.url.lastPathComponent, body: body, options: o)
    }
}

/// Pages of comic archives (G-A8.30): the first images in name order, within a size budget.
public enum ComicPages {
    public static let extensions: Set<String> = ["cbz", "cbr", "cb7", "cbt"]
    static let images: Set<String> = ["jpg", "jpeg", "png", "gif", "webp"]

    public static func isComic(_ url: URL) -> Bool { extensions.contains(url.pathExtension.lowercased()) }

    /// Up to `count` pages, each at most `maxPage` bytes, `maxTotal` in all. Entries are read in archive order, so
    /// pages stored out of order may be missed; what is found is sorted by name.
    public static func pages(_ url: URL, count: Int = 8, maxPage: Int64 = 8 << 20, maxTotal: Int64 = 40 << 20, seconds: Double = 3) -> [(String, Data)] {
        guard let r = try? LAReader(url: url) else { return [] }
        let deadline = Date().addingTimeInterval(seconds)
        var found: [(String, Data)] = []
        var total: Int64 = 0
        var seen = 0
        let buf = UnsafeMutableRawPointer.allocate(byteCount: 1 << 16, alignment: 16)
        defer { buf.deallocate() }
        while found.count < count, Date() < deadline, seen < 5_000, let e = try? r.next() {
            seen += 1
            let item = ArchiveItem(entry: e, rawName: nil)
            let ext = (item.path as NSString).pathExtension.lowercased()
            let name = (item.path as NSString).lastPathComponent
            guard item.kind == .file, images.contains(ext), !name.hasPrefix("."), !item.path.contains("__MACOSX"),
                  let size = item.size, size > 0, size <= maxPage, total + size <= maxTotal else { r.skipData(); continue }
            var d = Data()
            d.reserveCapacity(Int(size))
            while true {
                let n = r.readData(buf, 1 << 16)
                if n <= 0 { break }
                d.append(buf.assumingMemoryBound(to: UInt8.self), count: n)
                if Int64(d.count) > maxPage { break }
            }
            if Int64(d.count) == size {
                found.append((item.path, d))
                total += size
            }
        }
        return found.sorted { $0.0.localizedStandardCompare($1.0) == .orderedAscending }
    }
}

/// What Spotlight learns about an archive (G-A8.31): the names inside and its comment.
public enum SpotlightText {
    public static func names(_ url: URL, limit: Int = 50_000, seconds: Double = 10) -> (names: [String], comment: String?) {
        guard let r = try? QuickListing.load(url, maxEntries: limit, seconds: seconds) else { return ([], nil) }
        var out: [String] = []
        for n in r.tree.root.descendants() where !n.isHidden {
            out.append(n.name)
        }
        return (out, r.tree.archiveComment)
    }
}
