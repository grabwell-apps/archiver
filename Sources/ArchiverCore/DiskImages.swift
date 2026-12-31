import CLibArchive
import Foundation

/// Disk images (.dmg) opened like archives (G-A2.6): macOS mounts them read-only, hidden from Finder and the
/// desktop, at a random point in a temporary folder; their files are read from there. A mount is shared by every
/// reader of the same image and detached half a minute after the last one lets go, so browsing and previews don't
/// mount it again each time, and at quit. Encrypted images take the password on standard input, never as an
/// argument.
public enum DiskImages {
    struct Mount {
        var points: [URL]
        var devices: [String]
        var users: Int
        var generation = 0
    }

    /// How long an unused mount stays.
    nonisolated(unsafe) static var linger: TimeInterval = 30

    private static let lock = NSLock()
    nonisolated(unsafe) private static var mounts: [String: Mount] = [:]
    nonisolated(unsafe) private static var _mountingAllowed = true

    /// Off in the self-test: nothing gets mounted there.
    public static var mountingAllowed: Bool {
        get { lock.lock(); defer { lock.unlock() }; return _mountingAllowed }
        set { lock.lock(); _mountingAllowed = newValue; lock.unlock() }
    }

    public static func isDiskImage(_ url: URL) -> Bool {
        ["dmg", "sparseimage"].contains(url.pathExtension.lowercased()) && !url.hasDirectoryPath
    }

    /// Whether the image needs a password (`hdiutil isencrypted`, which doesn't mount it).
    public static func isEncrypted(_ url: URL) -> Bool {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil")
        p.arguments = ["isencrypted", url.path]
        let out = Pipe()
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return false }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return String(data: data, encoding: .utf8)?.contains("encrypted: YES") == true
    }

    /// Mounts the image (or shares an existing mount) and returns its volumes. Pair every call with `release`.
    static func acquire(_ url: URL, passwords: [String]) throws -> [URL] {
        let key = url.standardizedFileURL.path
        lock.lock()
        if var m = mounts[key] {
            m.users += 1
            m.generation += 1
            mounts[key] = m
            lock.unlock()
            return m.points
        }
        lock.unlock()
        guard mountingAllowed else {
            throw ArchiveError.unsupported(name: url.lastPathComponent, detail: L("disk images aren't opened here."))
        }
        let m = try attach(url, passwords: passwords)
        lock.lock()
        defer { lock.unlock() }
        if var other = mounts[key] {   // mounted at the same time by someone else: keep theirs
            other.users += 1
            mounts[key] = other
            detach(m)
            return other.points
        }
        mounts[key] = m
        return m.points
    }

    static func release(_ url: URL) {
        let key = url.standardizedFileURL.path
        lock.lock()
        guard var m = mounts[key] else { lock.unlock(); return }
        m.users -= 1
        m.generation += 1
        let generation = m.generation
        mounts[key] = m
        lock.unlock()
        guard m.users == 0 else { return }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + linger) {
            lock.lock()
            guard let now = mounts[key], now.users == 0, now.generation == generation else { lock.unlock(); return }
            mounts[key] = nil
            lock.unlock()
            detach(now)
        }
    }

    /// Images mounted now (for tests).
    public static var mountedCount: Int { lock.lock(); defer { lock.unlock() }; return mounts.count }

    /// Detaches everything (when the app quits).
    public static func detachAll() {
        lock.lock()
        let all = mounts.values
        mounts = [:]
        lock.unlock()
        for m in all { detach(m) }
    }

    private static func attach(_ url: URL, passwords: [String]) throws -> Mount {
        let name = url.lastPathComponent
        let encrypted = isEncrypted(url)
        if encrypted && passwords.isEmpty { throw ArchiveError.passwordRequired(name: name) }
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("disk-images", isDirectory: true)
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        var lastText = ""
        for pw in encrypted ? passwords.map(Optional.some) : [nil] {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil")
            p.arguments = ["attach", "-readonly", "-nobrowse", "-noautoopen", "-noverify", "-plist", "-mountrandom", base.path]
                + (pw != nil ? ["-stdinpass"] : []) + [url.path]
            let out = Pipe(), err = Pipe(), input = Pipe()
            p.standardOutput = out
            p.standardError = err
            p.standardInput = input
            try p.run()
            if let pw { input.fileHandleForWriting.write(Data(pw.utf8)) }
            try? input.fileHandleForWriting.close()
            let data = out.fileHandleForReading.readDataToEndOfFile()
            let errData = err.fileHandleForReading.readDataToEndOfFile()
            p.waitUntilExit()
            lastText = String(data: errData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard p.terminationStatus == 0 else { continue }
            guard let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
                  let entities = plist["system-entities"] as? [[String: Any]] else { break }
            let points = entities.compactMap { $0["mount-point"] as? String }.map { URL(fileURLWithPath: $0, isDirectory: true) }
            let devices = entities.compactMap { $0["dev-entry"] as? String }
            let m = Mount(points: points, devices: devices, users: 1)
            if points.isEmpty {
                detach(m)
                throw ArchiveError.unsupported(name: name, detail: L("it holds no file system macOS can read."))
            }
            return m
        }
        if encrypted { throw ArchiveError.wrongPassword(name: name) }
        throw ArchiveError.damaged(name: name, detail: lastText.isEmpty ? L("macOS couldn't open the disk image.") : lastText)
    }

    private static func detach(_ m: Mount) {
        // The whole image goes with its first device (the disk, not a partition).
        guard let dev = m.devices.min(by: { $0.count < $1.count }) ?? m.points.first?.path else { return }
        for force in [false, true] {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil")
            p.arguments = ["detach", dev, "-quiet"] + (force ? ["-force"] : [])
            p.standardOutput = FileHandle.nullDevice
            p.standardError = FileHandle.nullDevice
            guard (try? p.run()) != nil else { return }
            p.waitUntilExit()
            if p.terminationStatus == 0 { return }
        }
    }
}

/// A mounted disk image's files, in name order, as archive entries.
final class DIReader: EntryStream {
    let url: URL
    let isEncrypted: Bool
    private var items: [(rel: String, url: URL)] = []
    private var index = -1
    private var handle: FileHandle?
    private var remaining: Int64 = 0
    private(set) var lastError: ArchiveError?
    private(set) var dataDone: Int64 = 0

    /// Folders macOS keeps on every volume, never part of what the image holds.
    static let systemFolders: Set<String> = [".fseventsd", ".Trashes", ".Spotlight-V100", ".TemporaryItems", ".DocumentRevisions-V100", ".HFS+ Private Directory Data\r", ".journal", ".journal_info_block"]

    init(url: URL, passwords: [String]) throws {
        self.url = url
        let points = try DiskImages.acquire(url, passwords: passwords)
        isEncrypted = !passwords.isEmpty && DiskImages.isEncrypted(url)
        let fm = FileManager.default
        for point in points {
            // Several volumes: each becomes a folder named after it.
            let prefix = points.count > 1 ? point.lastPathComponent + "/" : ""
            if !prefix.isEmpty { items.append((String(prefix.dropLast()), point)) }
            guard let e = fm.enumerator(at: point, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey], options: [],
                                        errorHandler: { _, _ in true }) else { continue }
            for case let u as URL in e {
                var rel = String(u.path.dropFirst(point.path.count))
                while rel.hasPrefix("/") { rel.removeFirst() }
                if rel.isEmpty { continue }
                if Self.systemFolders.contains(rel.split(separator: "/").first.map(String.init) ?? "") {
                    if (try? u.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true { e.skipDescendants() }
                    continue
                }
                items.append((prefix + rel, u))
            }
        }
        items.sort { $0.rel.localizedStandardCompare($1.rel) == .orderedAscending }
    }

    deinit {
        try? handle?.close()
        DiskImages.release(url)
    }

    var formatName: String { "Disk Image" }
    var isAuthenticated: Bool { false }

    func next() throws -> Bool {
        try? handle?.close()
        handle = nil
        dataDone += remaining
        remaining = 0
        index += 1
        return index < items.count
    }

    func skip() {}

    func fill(_ e: OpaquePointer) {
        archive_entry_clear(e)
        let it = items[index]
        var st = stat()
        guard lstat(it.url.path, &st) == 0 else {
            archive_entry_set_pathname_utf8(e, it.rel)
            archive_entry_set_filetype(e, UInt32(EntryMode.file))
            archive_entry_set_size(e, 0)
            return
        }
        switch st.st_mode & S_IFMT {
        case S_IFDIR:
            archive_entry_set_filetype(e, UInt32(EntryMode.directory))
            archive_entry_set_pathname_utf8(e, it.rel + "/")
            archive_entry_set_size(e, 0)
        case S_IFLNK:
            archive_entry_set_filetype(e, UInt32(EntryMode.symlink))
            archive_entry_set_pathname_utf8(e, it.rel)
            archive_entry_set_symlink_utf8(e, (try? FileManager.default.destinationOfSymbolicLink(atPath: it.url.path)) ?? "")
            archive_entry_set_size(e, 0)
        default:
            archive_entry_set_filetype(e, UInt32(EntryMode.file))
            archive_entry_set_pathname_utf8(e, it.rel)
            archive_entry_set_size(e, la_int64_t(st.st_size))
            remaining = Int64(st.st_size)
        }
        archive_entry_set_perm(e, st.st_mode & 0o7777)
        archive_entry_set_mtime(e, st.st_mtimespec.tv_sec, st.st_mtimespec.tv_nsec)
        archive_entry_set_birthtime(e, st.st_birthtimespec.tv_sec, st.st_birthtimespec.tv_nsec)
        archive_entry_set_atime(e, st.st_atimespec.tv_sec, st.st_atimespec.tv_nsec)
    }

    func read(_ buf: UnsafeMutableRawPointer, _ size: Int) -> Int {
        guard remaining > 0, index < items.count else { return 0 }
        let it = items[index]
        if handle == nil {
            do { handle = try FileHandle(forReadingFrom: it.url) } catch {
                lastError = .cannotRead(path: it.rel, reason: error.localizedDescription)
                return Int(ARCHIVE_FATAL)
            }
        }
        do {
            guard let d = try handle!.read(upToCount: min(size, Int(min(remaining, Int64(Int.max))))), !d.isEmpty else {
                lastError = .damaged(name: url.lastPathComponent, detail: L("“%@” couldn't be read from the disk image.", it.rel))
                return Int(ARCHIVE_FATAL)
            }
            d.copyBytes(to: buf.assumingMemoryBound(to: UInt8.self), count: d.count)
            remaining -= Int64(d.count)
            dataDone += Int64(d.count)
            return d.count
        } catch {
            lastError = .damaged(name: url.lastPathComponent, detail: L("“%@” couldn't be read from the disk image: %@", it.rel, error.localizedDescription))
            return Int(ARCHIVE_FATAL)
        }
    }
}
