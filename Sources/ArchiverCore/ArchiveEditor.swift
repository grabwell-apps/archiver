import Foundation
import CLibArchive

// Changing an archive in place (M6): add, delete, rename, move, new folders, write-back of edited entries, the ZIP
// comment. The archive is written again into a hidden partial file next to it, with the changes applied, and the
// partial replaces it in one rename, so a failure or Stop leaves the original untouched (G-A4.15–A4.25).

/// One change. Paths are the archive window's paths (cleaned, "/"-separated, no trailing slash); a folder's change
/// covers everything in it.
public enum EditChange: Equatable, Sendable {
    case delete(String)
    /// Renames or moves an entry or folder.
    case rename(String, to: String)
    /// A file or folder from disk, stored under this path (a folder brings its contents). An entry already at that
    /// path is replaced.
    case add(URL, as: String)
    case newFolder(String)
    case newFile(String)
    /// Write-back of an edited copy (G-A4.12): the entry's data comes from this file.
    case replace(String, with: URL)
}

public struct ArchiveEdit: Sendable {
    public var changes: [EditChange]
    /// ZIP archive comment: nil leaves it as it is, "" removes it.
    public var comment: String?
    /// Leave out the Mac metadata stored with entries (Delete Mac Files, G-A4.17).
    public var dropMacMetadata = false
    /// Set, change or remove the password (G-A5.20): every entry is written again with the new protection.
    public var protection: Protection?
    public init(_ changes: [EditChange] = [], comment: String? = nil, dropMacMetadata: Bool = false, protection: Protection? = nil) {
        self.changes = changes
        self.comment = comment
        self.dropMacMetadata = dropMacMetadata
        self.protection = protection
    }
    public var isEmpty: Bool { changes.isEmpty && comment == nil && !dropMacMetadata && protection == nil }
}

/// The protection an archive gets from Set Password: nil password removes it.
public struct Protection: Equatable, Sendable {
    public var password: String?
    public var encryptNames: Bool
    public var zipEncryption: ZipEncryption
    public init(password: String?, encryptNames: Bool = true, zipEncryption: ZipEncryption = .aes256) {
        self.password = (password ?? "").isEmpty ? nil : password
        self.encryptNames = encryptNames
        self.zipEncryption = zipEncryption
    }
}

public struct EditResult {
    public var archive: URL
    public var entries = 0
    public var archiveBytes: Int64 = 0
    public var notes: [String] = []
    public var skipped: [(path: String, reason: String)] = []
    /// The job's one-line result when "Updated “name”" doesn't fit (Split File…, Join Parts…).
    public var summary: String?
    public init(archive: URL) { self.archive = archive }
}

/// Whether an archive can be changed, and why not (G-A4.21, G-A4.29, G-A6.10).
public enum Editability: Equatable, Sendable {
    case writable(CreateFormat, encrypted: Bool)
    case readOnly(String)

    public var isWritable: Bool { if case .writable = self { return true }; return false }
    public var reason: String? { if case .readOnly(let r) = self { return r }; return nil }
    public var format: CreateFormat? { if case .writable(let f, _) = self { return f }; return nil }
}

public enum ArchiveEditor {
    /// Split volumes by name: .001, .z01, .r00, .part2.rar and the like.
    public static func isSplitVolume(_ url: URL) -> Bool {
        let n = url.lastPathComponent.lowercased()
        if n.range(of: #"\.(\d{3}|z\d{2}|r\d{2}|part\d+\.rar)$"#, options: .regularExpression) != nil { return true }
        if n.hasSuffix(".zip") {
            let sibling = url.deletingPathExtension().appendingPathExtension("z01")
            return FileManager.default.fileExists(atPath: sibling.path)
        }
        return false
    }

    public static func editability(of url: URL) -> Editability {
        let name = url.lastPathComponent
        if isSplitVolume(url) { return .readOnly(L("Split archives can't be changed.")) }
        var st = stat()
        guard stat(url.path, &st) == 0 else { return .readOnly(L("“%@” can't be read.", name)) }
        if st.st_flags & UInt32(UF_IMMUTABLE) != 0 { return .readOnly(L("“%@” is locked (Finder's Get Info › Locked).", name)) }
        if access(url.path, W_OK) != 0 { return .readOnly(L("You don't have permission to change “%@”.", name)) }
        if access(url.deletingLastPathComponent().path, W_OK) != 0 {
            return .readOnly(L("The folder holding “%@” can't be written, so it can't be changed safely.", name))
        }
        let reader: LAReader
        do {
            reader = try LAReader(url: url)
            guard try reader.next() != nil else { return .readOnly(L("“%@” is empty; make a new archive instead.", name)) }
        } catch let e as ArchiveError {
            if case .passwordRequired = e {
                // A 7z whose names are encrypted can be changed once its password is given (G-A3.30).
                if Inspector.hasCheapListing(url).sevenZip { return .writable(.sevenZip, encrypted: true) }
                return .readOnly(L("Archives whose names are hidden by a password can't be changed."))
            }
            return .readOnly(e.message)
        } catch {
            return .readOnly(error.localizedDescription)
        }
        switch reader.format & ARCHIVE_FORMAT_BASE_MASK {
        case ARCHIVE_FORMAT_ZIP:
            guard let dir = ZipDirectory.read(url) else { return .readOnly(L("The ZIP directory of “%@” can't be read.", name)) }
            if dir.startOffset > 0 { return .readOnly(L("Self-extracting archives can't be changed.")) }
            return .writable(.zip, encrypted: dir.entries.contains { $0.encrypted })
        case ARCHIVE_FORMAT_7ZIP:
            var encrypted = reader.hasEncryptedEntries
            while !encrypted, let e = try? reader.next() { encrypted = archive_entry_is_encrypted(e) != 0 }
            return .writable(.sevenZip, encrypted: encrypted)
        case ARCHIVE_FORMAT_TAR:
            let filters = reader.filterCodes
            guard filters.count <= 1 else { return .readOnly(L("“%@” is compressed twice; it can't be changed.", name)) }
            let code = filters.first ?? ARCHIVE_FILTER_NONE
            switch code {
            case ARCHIVE_FILTER_NONE: return .writable(.tar, encrypted: false)
            case ARCHIVE_FILTER_GZIP: return .writable(.tarGz, encrypted: false)
            case ARCHIVE_FILTER_BZIP2: return .writable(.tarBz2, encrypted: false)
            case ARCHIVE_FILTER_XZ: return .writable(.tarXz, encrypted: false)
            case ARCHIVE_FILTER_ZSTD: return .writable(.tarZst, encrypted: false)
            case ARCHIVE_FILTER_LZ4: return .writable(.tarLz4, encrypted: false)
            case ARCHIVE_FILTER_LZIP: return .writable(.tarLz, encrypted: false)
            default: return .readOnly(L("“%@” uses a compression {app} can open but not write.", name))
            }
        case ARCHIVE_FORMAT_RAR, ARCHIVE_FORMAT_RAR_V5:
            return .readOnly(L("RAR archives can't be changed: making RAR files needs a licence from RAR's owner."))
        case ARCHIVE_FORMAT_RAW:
            return .readOnly(L("A single compressed file holds one file; extract it, change it and compress it again."))
        default:
            return .readOnly(L("%@ archives can be opened but not changed.", reader.info.formatName))
        }
    }

    /// The ZIP method most of the archive's files use, so a stored archive stays stored after a change.
    static func zipMethod(of url: URL) -> CreateMethod? {
        guard let dir = ZipDirectory.read(url) else { return nil }
        var counts: [UInt16: Int] = [:]
        for e in dir.entries where e.size > 0 && !e.name.hasSuffix("/") { counts[e.method, default: 0] += 1 }
        switch counts.max(by: { $0.value < $1.value })?.key {
        case 0: return .store
        case 12: return .bzip2
        case 14: return .lzma
        case 93: return .zstd
        case 95: return .xz
        default: return .deflate
        }
    }

    /// Where each existing entry goes: nil when deleted. Changes apply in order; a ZIP's `__MACOSX/…/._name`
    /// companion follows its file.
    struct PathMap {
        let changes: [EditChange]

        func map(_ path: String) -> String? {
            if path.hasPrefix("\u{0}") {
                return changes.contains(.delete(path)) ? nil : path
            }
            if let base = Self.companionBase(path) {
                guard plain(path) != nil, let m = plain(base) else { return nil }
                let dir = (m as NSString).deletingLastPathComponent
                return "__MACOSX/" + (dir.isEmpty ? "" : dir + "/") + "._" + (m as NSString).lastPathComponent
            }
            return plain(path)
        }

        private func plain(_ path: String) -> String? {
            var p = path
            for c in changes {
                switch c {
                case .delete(let d):
                    if p == d || p.hasPrefix(d + "/") { return nil }
                case .rename(let from, let to):
                    if p == from { p = to } else if p.hasPrefix(from + "/") { p = to + p.dropFirst(from.count) }
                default: break
                }
            }
            return p
        }

        static func companionBase(_ path: String) -> String? {
            guard path.hasPrefix("__MACOSX/") else { return nil }
            let rest = String(path.dropFirst("__MACOSX/".count))
            let leaf = (rest as NSString).lastPathComponent
            guard leaf.hasPrefix("._"), leaf.count > 2 else { return nil }
            let dir = (rest as NSString).deletingLastPathComponent
            return (dir.isEmpty ? "" : dir + "/") + leaf.dropFirst(2)
        }
    }

    /// The key an entry has in the archive window (`ArchiveTree`): its cleaned path, or "\0" + the raw name for a
    /// name that is refused.
    static func key(of item: ArchiveItem, windowsZip: Bool) -> String? {
        let isWin = windowsZip && item.path.contains("\\") && !item.path.contains("/")
        switch SafePath.clean(item.path, windowsNames: isWin) {
        case .ok(let p, _): return p
        case .refused(let why): return why == .empty && item.kind == .directory ? nil : "\u{0}" + item.path
        }
    }
}

extension Creator {
    /// Applies the changes and replaces the archive (G-A4.15–A4.20, G-A4.24). `password` is needed when the ZIP
    /// has encrypted entries; then every entry of the new archive is encrypted with it (AES-256).
    public func edit(_ edit: ArchiveEdit, archive url: URL, password: String? = nil, cancel: CancelToken = CancelToken(),
                     progress: (JobProgress) -> Void = { _ in }) throws -> EditResult {
        let state = ArchiveEditor.editability(of: url)
        guard case .writable(let format, let encrypted) = state else { throw ArchiveError.other(state.reason ?? "") }
        if encrypted && (password ?? "").isEmpty { throw ArchiveError.passwordRequired(name: url.lastPathComponent) }
        var result = EditResult(archive: url)
        if edit.changes.isEmpty && !edit.dropMacMetadata && edit.protection == nil {
            if let c = edit.comment, format == .zip { try ZipComment.replace(c, in: url) }
            result.archiveBytes = Self.fileSize(url)
            return result
        }
        if let p = edit.protection {
            guard format.canEncrypt || p.password == nil else {
                throw ArchiveError.other(L("%@ archives can't hold a password. Make a ZIP or 7z archive instead.", format.displayName))
            }
            if format == .sevenZip {
                guard edit.changes.isEmpty else { throw ArchiveError.other(L("Change the password on its own, not with other changes.")) }
                return try rebuildSevenZip(archive: url, password: password, protection: p, cancel: cancel, progress: progress)
            }
        }

        var options = CreateOptions()
        options.format = format
        options.method = format == .zip ? ArchiveEditor.zipMethod(of: url) : nil
        if let p = edit.protection {
            options.password = p.password
            options.zipEncryption = p.zipEncryption
            result.notes.append(p.password == nil ? L("The password was removed.") : (encrypted ? L("The password was changed.") : L("The password was set.")))
        } else {
            options.password = encrypted ? password : nil
            if encrypted, ZipDirectory.read(url)?.entries.contains(where: { $0.encrypted && !$0.aes }) == true {
                result.notes.append(L("Entries that used the old ZIP encryption now use AES-256."))
            }
        }
        let map = ArchiveEditor.PathMap(changes: edit.changes)

        // New data: added files and folders, and edited copies written back.
        var adds: [Item] = []
        var skipped: [(String, String)] = []
        var replaced = Set<String>()
        for change in edit.changes {
            switch change {
            case .add(let src, let dest), .replace(let dest, let src):
                if case .replace = change { replaced.insert(dest) }
                var found = collect([src], options: options, exclude: [], skipped: &skipped)
                for i in found.indices {
                    let rel = found[i].rel
                    let rest = rel.firstIndex(of: "/").map { String(rel[$0...]) } ?? ""
                    found[i].name = (dest + rest).precomposedStringWithCanonicalMapping
                }
                adds.removeAll { a in found.contains { $0.name == a.name } }
                adds += found
            default: break
            }
        }
        let addedFiles = Set(adds.filter { !$0.isDir }.map(\.name))
        var addedDirs = Set(adds.filter(\.isDir).map(\.name))
        var newFolders: [String] = [], newFiles: [String] = []
        for change in edit.changes {
            if case .newFolder(let p) = change { newFolders.append(p) }
            if case .newFile(let p) = change { newFiles.append(p) }
        }
        if format == .sevenZip,
           var r = try editSevenZip(archive: url, password: password, map: map, adds: adds, replaced: replaced,
                                    addedDirs: addedDirs, newFolders: newFolders, newFiles: newFiles, skipped: &skipped,
                                    cancel: cancel, progress: progress) {
            r.notes = result.notes + r.notes
            return r
        }
        let total = Self.fileSize(url) + adds.reduce(Int64(0)) { $0 + $1.size }

        let folder = url.deletingLastPathComponent()
        let partial = folder.appendingPathComponent(StableIDs.partialPrefix + UUID().uuidString)
        staging.add(partial)
        var ok = false
        defer {
            if !ok { Extractor.removeTree(partial, fm: fm) }
            staging.remove(partial)
        }
        let oldComment = format == .zip ? ZipComment.read(url) : nil
        let w = try open(partial, format: format, options: options, name: ArchiveNaming.baseName(of: url))
        defer { archive_write_free(w) }
        var write = Writer(w: w, format: format, options: options, target: url, folder: folder, total: total)

        // 1. The entries that stay, under their new names.
        progress(JobProgress(currentName: url.lastPathComponent, doneBytes: 0, totalBytes: total, entries: 0, phase: .compressing))
        let reader = try LAReader(url: url, passwords: password.map { [$0] } ?? [])
        let windowsZip = format == .zip
        let buf = UnsafeMutableRawPointer.allocate(byteCount: 1 << 20, alignment: 16)
        defer { buf.deallocate() }
        var kept = Set<String>()
        var droppedLinks = 0
        while let e = try reader.next() {
            if cancel.isCancelled { throw ArchiveError.cancelled }
            let item = ArchiveItem(entry: e, rawName: nil)
            guard let key = ArchiveEditor.key(of: item, windowsZip: windowsZip), let dest = map.map(key),
                  !replaced.contains(key), !addedFiles.contains(dest) else {
                reader.skipData(); continue
            }
            if item.kind == .directory { addedDirs.remove(dest) }
            guard let out = archive_entry_clone(e) else { throw ArchiveError.other(L("Out of memory.")) }
            defer { archive_entry_free(out) }
            if dest != key || item.rawNameBytes != nil {
                let stored = dest.hasPrefix("\u{0}") ? item.path : dest
                archive_entry_set_pathname_utf8(out, stored + (item.kind == .directory && !stored.hasSuffix("/") ? "/" : ""))
            }
            if item.kind == .hardlink, let t = item.linkTarget {
                let tk = ArchiveEditor.key(of: ArchiveItem(path: t, kind: .file, size: nil, modified: nil, permissions: 0,
                                                           linkTarget: nil, isEncrypted: false, rawNameBytes: nil), windowsZip: false)
                guard let tk, let mapped = map.map(tk), !replaced.contains(tk) else {
                    droppedLinks += 1; reader.skipData(); continue
                }
                if mapped != tk { archive_entry_set_hardlink_utf8(out, mapped) }
            }
            // Mac metadata: tar writes it back by itself; ZIP gets its `__MACOSX` companion under the new name.
            var macBlob: Data?
            var mdSize = 0
            if let md = archive_entry_mac_metadata(out, &mdSize), mdSize > 0 {
                if edit.dropMacMetadata { archive_entry_copy_mac_metadata(out, nil, 0) }
                else if format == .zip || format == .sevenZip { macBlob = Data(bytes: md, count: mdSize); archive_entry_copy_mac_metadata(out, nil, 0) }
            }
            if item.kind == .file { write.pickZipMethod(for: dest) }
            if archive_write_header(w, out) < ARCHIVE_WARN { throw write.writeError() }
            while true {
                let n = reader.readData(buf, 1 << 20)
                if n == 0 { break }
                if n < 0 { throw reader.errorFor(code: Int32(n), firstHeader: false) }
                if archive_write_data(w, buf, n) < 0 { throw write.writeError() }
            }
            if let macBlob, format == .zip { try write.writeAppleDouble(macBlob, for: dest) }
            write.entries += 1
            kept.insert(dest)
            write.done = reader.compressedPosition
            progress(JobProgress(currentName: (dest as NSString).lastPathComponent, doneBytes: write.done, totalBytes: total,
                                 entries: write.entries, phase: .compressing))
        }
        if droppedLinks > 0 { result.notes.append(L("%d hard links were left out because the file they pointed to was removed.", droppedLinks)) }
        write.done = Self.fileSize(url)

        // 2. New and edited files.
        var sources: [SourceStamp] = []
        var notes: [String] = []
        try write.add(adds.filter { !$0.isDir || addedDirs.contains($0.name) }, cancel: cancel, onUnreadable: { _, _ in .skipAll },
                      progress: progress, skipped: &skipped, sources: &sources, notes: &notes)
        result.notes += notes

        // 3. New empty folders and files.
        for (path, isDir) in newFolders.map({ ($0, true) }) + newFiles.map({ ($0, false) }) where !kept.contains(path) {
            guard let e = archive_entry_new() else { continue }
            defer { archive_entry_free(e) }
            archive_entry_set_pathname_utf8(e, path.precomposedStringWithCanonicalMapping + (isDir ? "/" : ""))
            archive_entry_set_filetype(e, UInt32(isDir ? EntryMode.directory : EntryMode.file))
            archive_entry_set_perm(e, isDir ? 0o755 : 0o644)
            archive_entry_set_size(e, 0)
            archive_entry_set_mtime(e, time(nil), 0)
            if archive_write_header(w, e) < ARCHIVE_WARN { throw write.writeError() }
            write.entries += 1
        }

        if archive_write_close(w) != ARCHIVE_OK {
            if archive_errno(w) == ENOSPC { throw ArchiveError.noSpace(needed: total, available: Extractor.freeSpace(folder)) }
            throw ArchiveError.cannotWrite(path: url.path, reason: laError(w, fallback: EIO))
        }
        if format == .zip, let c = edit.comment ?? oldComment, !c.isEmpty { try ZipComment.set(c, in: partial) }
        if cancel.isCancelled { throw ArchiveError.cancelled }

        // 4. Into place, keeping the archive's permissions, tags and other attributes.
        progress(JobProgress(currentName: url.lastPathComponent, doneBytes: total, totalBytes: total, entries: write.entries, phase: .finishing))
        _ = copyfile(url.path, partial.path, nil, copyfile_flags_t(COPYFILE_XATTR | COPYFILE_SECURITY))
        if rename(partial.path, url.path) != 0 { throw ArchiveError.fromErrno(errno, path: url.path, writing: true) }
        ok = true
        result.entries = write.entries
        result.archiveBytes = Self.fileSize(url)
        result.skipped = skipped.map { (path: $0.0, reason: $0.1) }
        return result
    }

    public static func fileSize(_ url: URL) -> Int64 {
        var st = stat()
        return stat(url.path, &st) == 0 ? Int64(st.st_size) : 0
    }
}

// MARK: Names inside an archive (G-A4.18, G-A10.27, G-A10.28)

public enum EntryName {
    /// Why a name can't be used, or nil. `siblings` are the other names in the same folder (any case).
    public static func problem(_ name: String, siblings: [String]) -> String? {
        let n = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if n.isEmpty { return L("A name can't be empty.") }
        if n.contains("/") || n.contains(":") { return L("A name can't contain “/” or “:”.") }
        if n == "." || n == ".." { return L("“.” and “..” can't be used as names.") }
        if n.utf8.count > 255 { return L("The name is too long.") }
        let lower = n.lowercased()
        if siblings.contains(where: { $0.lowercased() == lower }) { return L("“%@” is already used in this folder. Choose another name.", n) }
        return nil
    }

    /// A warning (not a refusal) when Windows can't use the name.
    public static func windowsWarning(_ name: String) -> String? {
        let bad = CharacterSet(charactersIn: "\\*?\"<>|")
        let reserved = Set(["con", "prn", "aux", "nul"]).union((1...9).flatMap { ["com\($0)", "lpt\($0)"] })
        let stem = ((name as NSString).deletingPathExtension).lowercased()
        if name.rangeOfCharacter(from: bad) != nil || name.hasSuffix(" ") || name.hasSuffix(".") || reserved.contains(stem) {
            return L("“%@” won't work on Windows, which can't use \\ * ? \" < > | in names, names ending in a space or dot, or names such as CON and NUL.", name)
        }
        return nil
    }

    /// A free name like Finder's: "untitled folder", "untitled folder 2"…
    public static func unique(_ name: String, among names: [String]) -> String {
        let taken = Set(names.map { $0.lowercased() })
        guard taken.contains(name.lowercased()) else { return name }
        let ext = (name as NSString).pathExtension
        let stem = ext.isEmpty || name.hasPrefix(".") && !name.dropFirst().contains(".") ? name : (name as NSString).deletingPathExtension
        let suffix = stem == name ? "" : "." + ext
        var k = 2
        while taken.contains((stem + " \(k)" + suffix).lowercased()) { k += 1 }
        return stem + " \(k)" + suffix
    }

    /// Renaming several items by replacing text in their names: every final name is checked against the
    /// folder and against the other new names, so nothing is replaced silently. Items whose name doesn't change are
    /// left out.
    public static func batchRename(_ nodes: [ArchiveNode], find: String, replace: String) -> Result<[(from: String, to: String)], RenameError> {
        guard !find.isEmpty else { return .failure(RenameError(message: L("Type the text to replace."))) }
        var out: [(String, String)] = []
        var newNames: [String: Set<String>] = [:]
        let moving = Set(nodes.map(\.path))
        for n in nodes {
            let newName = n.name.replacingOccurrences(of: find, with: replace)
            guard newName != n.name else { continue }
            let parentPath = n.parent?.path ?? ""
            let siblings = (n.parent?.children ?? []).filter { !moving.contains($0.path) }.map(\.name)
            if let p = problem(newName, siblings: siblings) { return .failure(RenameError(message: p)) }
            if newNames[parentPath, default: []].contains(newName.lowercased()) {
                return .failure(RenameError(message: L("Two items would both be named “%@”.", newName)))
            }
            newNames[parentPath, default: []].insert(newName.lowercased())
            out.append((n.path, parentPath.isEmpty ? newName : parentPath + "/" + newName))
        }
        // An item keeping its name may still clash with another's new name.
        for n in nodes where n.name.replacingOccurrences(of: find, with: replace) == n.name {
            if newNames[n.parent?.path ?? ""]?.contains(n.name.lowercased()) == true {
                return .failure(RenameError(message: L("Two items would both be named “%@”.", n.name)))
            }
        }
        return .success(out.map { (from: $0.0, to: $0.1) })
    }

    public struct RenameError: Error, Equatable { public let message: String }
}

// MARK: Cleaning (G-A4.17)

public enum ArchiveClean {
    /// Mac and Windows clutter: `__MACOSX`, `.DS_Store`, AppleDouble `._` files, Thumbs.db and the like. Folders are
    /// listed once, without their contents.
    public static func junk(in tree: ArchiveTree) -> [ArchiveNode] {
        var out: [ArchiveNode] = []
        func walk(_ n: ArchiveNode) {
            for c in n.children {
                if JunkFiles.isJunk(c.name) { out.append(c) } else if c.isFolder { walk(c) }
            }
        }
        walk(tree.root)
        return out
    }

    /// Entries carrying Mac metadata (folded in from `__MACOSX` or `._` entries, so not listed by themselves).
    public static func macMetadataCount(in tree: ArchiveTree) -> Int {
        tree.root.descendants().filter { ($0.item?.macMetadataSize ?? 0) > 0 }.count
    }

    /// Files whose name matches one of the masks ("*.log", "*.tmp").
    public static func matching(_ masks: [String], in tree: ArchiveTree) -> [ArchiveNode] {
        tree.root.descendants().filter { !$0.isFolder && NameMask.matches($0.name, masks: masks) }
    }

    /// "n files, m folders, x" for a confirmation.
    public static func describe(_ nodes: [ArchiveNode]) -> String {
        let files = nodes.reduce(0) { $0 + ($1.isFolder ? $1.fileCount : 1) }
        let folders = nodes.reduce(0) { $0 + ($1.isFolder ? $1.folderCount + 1 : 0) }
        let bytes = nodes.reduce(Int64(0)) { $0 + ($1.isFolder ? $1.totalSize : ($1.item?.size ?? 0)) }
        return L("%@, %@, %@", fileCount(files), folderCount(folders), ByteFormat.string(bytes))
    }
}

// MARK: Undo (G-A4.22)

/// Undo and redo for changes written to an archive: before each change, a copy of the archive is kept (an APFS
/// clone costs no space until the archive changes). A step is undone only while the archive is still exactly as the
/// change left it.
public final class EditHistory {
    public struct Stamp: Equatable {
        let inode: UInt64, size: Int64, mtime: Int64
        public init?(_ url: URL) {
            var st = stat()
            guard stat(url.path, &st) == 0 else { return nil }
            inode = st.st_ino
            size = Int64(st.st_size)
            mtime = Int64(st.st_mtimespec.tv_sec) * 1_000_000_000 + Int64(st.st_mtimespec.tv_nsec)
        }
    }

    public struct Step {
        public let archive: URL
        public let label: String
        let copy: URL
        /// The archive when the copy was taken: the state the copy holds.
        let before: Stamp?
        /// The archive as this step left it; the step can be undone (or redone) only while it is still so.
        var after: Stamp?
    }

    public let folder: URL
    public private(set) var undoSteps: [Step] = []
    public private(set) var redoSteps: [Step] = []
    public static let maxSteps = 20
    /// Above this, a plain copy (on disks without clones) is too slow and big: that change can't be undone.
    public static let copyLimit: Int64 = 1 << 30

    /// The archive's stamp when each kept copy was taken, until the copy becomes part of a step.
    private var taken: [URL: Stamp] = [:]

    public init(folder: URL) { self.folder = folder }

    /// Keeps a copy of the archive as it is now. Returns nil when no copy can be made (the change can't be undone).
    public func snapshot(_ archive: URL) -> URL? {
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let copy = folder.appendingPathComponent(UUID().uuidString + "." + archive.pathExtension)
        let stamp = Stamp(archive)
        if clonefile(archive.path, copy.path, 0) != 0 {
            guard Creator.fileSize(archive) <= Self.copyLimit,
                  copyfile(archive.path, copy.path, nil, copyfile_flags_t(COPYFILE_DATA | COPYFILE_XATTR | COPYFILE_SECURITY)) == 0 else {
                unlink(copy.path)
                return nil
            }
        }
        taken[copy] = stamp
        return copy
    }

    /// Records a change that was written; `copy` is the snapshot taken before it.
    public func record(_ label: String, archive: URL, copy: URL?) {
        for s in redoSteps { unlink(s.copy.path) }
        redoSteps.removeAll()
        guard let copy else {
            // A change that can't be undone also ends the steps before it.
            for s in undoSteps { unlink(s.copy.path) }
            undoSteps.removeAll()
            return
        }
        undoSteps.append(Step(archive: archive, label: label, copy: copy, before: taken.removeValue(forKey: copy), after: Stamp(archive)))
        while undoSteps.count > Self.maxSteps { unlink(undoSteps.removeFirst().copy.path) }
    }

    public func discard(_ copy: URL?) { if let copy { taken[copy] = nil; unlink(copy.path) } }

    public var canUndo: Bool { undoSteps.last.map(isCurrent) ?? false }
    public var canRedo: Bool { redoSteps.last.map(isCurrent) ?? false }

    private func isCurrent(_ s: Step) -> Bool { s.after == nil || Stamp(s.archive) == s.after }

    /// Puts the archive back as it was before the last change. Returns that change's label.
    @discardableResult
    public func undo() throws -> String { try swap(from: &undoSteps, to: &redoSteps) }

    @discardableResult
    public func redo() throws -> String { try swap(from: &redoSteps, to: &undoSteps) }

    private func swap(from: inout [Step], to: inout [Step]) throws -> String {
        guard let s = from.last else { throw ArchiveError.other(L("There is nothing to undo.")) }
        guard isCurrent(s) else {
            throw ArchiveError.other(L("“%@” was changed by another app, so the change can't be undone.", s.archive.lastPathComponent))
        }
        let now = snapshot(s.archive)
        let nowStamp = now.flatMap { taken.removeValue(forKey: $0) }
        if rename(s.copy.path, s.archive.path) != 0 {
            discard(now)
            throw ArchiveError.fromErrno(errno, path: s.archive.path, writing: true)
        }
        from.removeLast()
        let restored = Stamp(s.archive)
        // The archive now holds the copy: the state the step below left, if nothing changed it in between. The
        // restored file is a new file, so that step is told its new stamp; otherwise a second undo would take it
        // for a change by another app.
        if let i = from.indices.last, let b = s.before, from[i].after == b { from[i].after = restored }
        if let now { to.append(Step(archive: s.archive, label: s.label, copy: now, before: nowStamp, after: restored)) }
        return s.label
    }

    /// Removes every kept copy (the window closes).
    public func clear() {
        for s in undoSteps + redoSteps { unlink(s.copy.path) }
        undoSteps.removeAll(); redoSteps.removeAll(); taken.removeAll()
        try? FileManager.default.removeItem(at: folder)
    }
}
