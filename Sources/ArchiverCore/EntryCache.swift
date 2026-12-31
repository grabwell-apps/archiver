import Foundation
import CLibArchive

/// Entries taken out of an archive to open, preview, Quick Look, drag or browse as a nested archive (G-A3.31,
/// G-A4.1, G-A4.3, G-A4.8, G-A4.26). Each request gets its own folder in the app's cache, registered with the staging
/// list so a crash leaves nothing behind after the next launch. The download flag still travels, so macOS checks
/// programs opened from a downloaded archive as usual.
public final class EntryCache: @unchecked Sendable {
    public let folder: URL
    let staging: StagingRegistry
    let extractor: Extractor
    private let lock = NSLock()
    private var taken: [URL] = []

    public init(folder: URL, staging: StagingRegistry) {
        self.folder = folder
        self.staging = staging
        extractor = Extractor(staging: staging, trash: { _ in })
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    /// Takes `paths` (tree paths; a folder brings what is inside it) out of `archive`, or everything when `whole`.
    /// Returns the request's folder and, for each path, where it now is.
    public func take(_ paths: [String], from archive: URL, settings: Settings = .defaults, passwords: [String] = [],
                     whole: Bool = false, cancel: CancelToken = CancelToken()) throws -> (folder: URL, urls: [URL]) {
        let dir = folder.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        staging.add(dir)
        lock.lock(); taken.append(dir); lock.unlock()
        var o = ExtractOptions(settings: settings, passwords: passwords)
        o.only = whole ? nil : paths
        o.folderRule = .never
        o.conflictRule = .replace
        o.skipJunk = false
        o.excludeMasks = []
        o.keepExpanding = false
        o.keepPartialOnStop = false
        do {
            _ = try extractor.extract(archive, into: dir, options: o, cancel: cancel)
        } catch {
            discard(dir)
            throw error
        }
        let urls = paths.map { URL(fileURLWithPath: dir.path + "/" + $0) }
        guard urls.allSatisfy({ FileManager.default.fileExists(atPath: $0.path) }) || paths.isEmpty else {
            discard(dir)
            throw ArchiveError.other(L("The item couldn't be taken out of the archive."))
        }
        return (dir, urls)
    }

    public func discard(_ dir: URL) {
        Extractor.removeTree(dir, fm: .default)
        staging.remove(dir)
        lock.lock(); taken.removeAll { $0 == dir }; lock.unlock()
    }

    /// Removes everything this cache took out (when the window closes or the app quits).
    public func clear() {
        lock.lock(); let all = taken; taken = []; lock.unlock()
        for d in all { Extractor.removeTree(d, fm: .default); staging.remove(d) }
    }

    public var takenFolders: [URL] { lock.lock(); defer { lock.unlock() }; return taken }

    /// The whole cache folder, leftovers of a forced quit included (G-A13.27).
    public func clearAll() {
        clear()
        Extractor.removeTree(folder, fm: .default)
    }

    /// Bytes in a folder (for "Clear Temporary Files").
    public static func size(of url: URL) -> Int64 {
        var total: Int64 = 0
        let e = FileManager.default.enumerator(at: url, includingPropertiesForKeys: [.totalFileAllocatedSizeKey], options: [])
        while let u = e?.nextObject() as? URL {
            total += Int64((try? u.resourceValues(forKeys: [.totalFileAllocatedSizeKey]))?.totalFileAllocatedSize ?? 0)
        }
        return total
    }
}

// MARK: Find in archives (G-A3.15)

public struct FindQuery: Sendable {
    /// Name masks (`*`, `?`), or plain text matched anywhere in the name; empty matches every name.
    public var names: [String] = []
    /// Text (or hex bytes) inside entries; nil searches names only.
    public var text: String?
    public var matchCase = false
    public var hex = false
    public var encodings: [String.Encoding] = [.utf8, .utf16LittleEndian, .windowsCP1252]
    public init() {}

    /// The byte patterns the text stands for (one per encoding; hex is one pattern).
    public var needles: [Data] {
        guard let text, !text.isEmpty else { return [] }
        if hex {
            let digits = text.filter { $0.isHexDigit }
            guard digits.count % 2 == 0 else { return [] }
            var d = Data(), i = digits.startIndex
            while i < digits.endIndex {
                let j = digits.index(i, offsetBy: 2)
                d.append(UInt8(digits[i..<j], radix: 16) ?? 0)
                i = j
            }
            return d.isEmpty ? [] : [d]
        }
        var out: [Data] = []
        let variants = matchCase ? [text] : [text.lowercased()]
        for v in variants { for e in encodings { if let d = v.data(using: e), !d.isEmpty, !out.contains(d) { out.append(d) } } }
        return out
    }
}

public struct FindHit: Equatable, Sendable {
    public var archive: URL
    public var path: String
    public var size: Int64?
}

public enum ArchiveSearch {
    /// Archives in a folder (by name), for searching across them.
    public static func archives(in folder: URL, recursive: Bool = true) -> [URL] {
        let fm = FileManager.default
        let names = recursive ? (fm.enumerator(atPath: folder.path)?.allObjects as? [String] ?? [])
                              : ((try? fm.contentsOfDirectory(atPath: folder.path)) ?? [])
        return names.filter { n in
            let l = n.lowercased()
            return ArchiveNaming.archiveExtensions.contains { l.hasSuffix("." + $0) }
        }.sorted().map { URL(fileURLWithPath: folder.path + "/" + $0) }
    }

    /// Calls `found` for every entry whose name matches and (when text is given) whose data contains it.
    public static func find(_ q: FindQuery, in archives: [URL], passwords: [String] = [], cancel: CancelToken = CancelToken(),
                            progress: (String) -> Void = { _ in }, found: (FindHit) -> Void) {
        let needles = q.needles
        let fold = !q.matchCase && !q.hex
        let overlap = max(0, (needles.map(\.count).max() ?? 1) - 1)
        let chunk = 1 << 16
        let buf = UnsafeMutableRawPointer.allocate(byteCount: chunk, alignment: 16)
        defer { buf.deallocate() }
        for url in archives {
            if cancel.isCancelled { return }
            progress(url.lastPathComponent)
            guard let r = try? LAReader(url: url, passwords: passwords) else { continue }
            while let e = try? r.next() {
                if cancel.isCancelled { return }
                let item = ArchiveItem(entry: e, rawName: r.isSingleFile ? ArchiveNaming.rawContentName(of: url) : nil)
                let leaf = (item.path as NSString).lastPathComponent
                let nameOK = q.names.isEmpty || q.names.contains { ArchiveTree.matches(leaf, $0) }
                guard nameOK, item.kind == .file || r.isSingleFile else { r.skipData(); continue }
                if needles.isEmpty {
                    found(FindHit(archive: url, path: item.path, size: item.size))
                    r.skipData()
                    continue
                }
                var tail = Data()
                var hit = false
                while !hit {
                    let n = r.readData(buf, chunk)
                    if n <= 0 { break }
                    var window = tail
                    window.append(buf.assumingMemoryBound(to: UInt8.self), count: n)
                    if fold { window = Data(window.map { $0 >= 0x41 && $0 <= 0x5A ? $0 | 0x20 : $0 }) }
                    if needles.contains(where: { window.range(of: $0) != nil }) { hit = true; break }
                    tail = overlap > 0 ? window.suffix(overlap) : Data()
                }
                if hit {
                    found(FindHit(archive: url, path: item.path, size: item.size))
                    r.skipData()
                }
            }
        }
    }
}
