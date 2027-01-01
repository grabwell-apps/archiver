import Foundation

/// Everything that can stop a job, with the plain message the user sees (G-A10.18–A10.22, G-A2.39).
public enum ArchiveError: Error, Equatable, Sendable {
    /// The file isn't an archive we can read (or isn't an archive at all).
    case notAnArchive(name: String)
    /// A format or method we recognise but can't handle (e.g. encrypted RAR without the RAR library).
    case unsupported(name: String, detail: String)
    /// The archive asks for a password and none was given.
    case passwordRequired(name: String)
    /// The given password didn't open the archive.
    case wrongPassword(name: String)
    /// Damaged headers or data, unexpected end of archive.
    case damaged(name: String, detail: String)
    /// The user stopped the job.
    case cancelled
    /// Not enough free space at the destination.
    case noSpace(needed: Int64, available: Int64)
    /// A file or folder couldn't be read.
    case cannotRead(path: String, reason: String)
    /// A file, folder or link couldn't be written.
    case cannotWrite(path: String, reason: String)
    /// macOS privacy settings blocked access to a protected folder (Desktop, Documents, Downloads, removable volumes…).
    case privacyBlocked(path: String)
    /// A safety limit was reached and the user chose to stop (archive bomb, memory).
    case limitReached(LimitKind)
    /// A part of a split set isn't next to the others (G-A6.7). `first`: the part that starts the set.
    case missingPart(name: String, part: String, first: Bool)
    /// Something else, with the engine's own text.
    case other(String)

    public var message: String {
        switch self {
        case .notAnArchive(let n):
            return L("“%@” can't be opened: it isn't an archive, or its format isn't supported.", n)
        case .unsupported(let n, let d):
            return L("“%@” can't be opened: %@", n, d)
        case .passwordRequired(let n):
            return L("“%@” is protected by a password.", n)
        case .wrongPassword(let n):
            return L("The password for “%@” is wrong.", n)
        case .damaged(let n, let d):
            return L("“%@” is damaged: %@", n, d)
        case .cancelled:
            return L("Stopped.")
        case .noSpace(let need, let have):
            return L("Not enough free space: needs %@, %@ available.", ByteFormat.string(need), ByteFormat.string(have))
        case .cannotRead(let p, let r):
            return L("Couldn't read “%@”: %@", (p as NSString).lastPathComponent, r)
        case .cannotWrite(let p, let r):
            return L("Couldn't write “%@”: %@", (p as NSString).lastPathComponent, r)
        case .privacyBlocked(let p):
            return L("{app} isn't allowed to use “%@”. Allow it in System Settings › Privacy & Security › Files and Folders.", (p as NSString).lastPathComponent)
        case .limitReached(let k):
            return k.message
        case .missingPart(let n, let part, let first):
            return first ? L("The first part of “%@” (“%@”) can't be found. Put all the parts in the same folder.", n, part)
                         : L("Part “%@” of “%@” is missing. Files that begin or continue in it can't be extracted; put all the parts in the same folder.", part, n)
        case .other(let s):
            return s
        }
    }
}

/// Safety limits (G-A2.49, G-A2.50, G-A10.33).
public enum LimitKind: Equatable, Sendable {
    /// Output grew past a multiple of the archive's size.
    case expansion(archiveBytes: Int64, writtenBytes: Int64)
    /// The archive holds more entries than the limit.
    case entryCount(Int)
    /// Archives inside archives, deeper than the limit.
    case nesting(Int)
    /// A RAR entry needs a bigger unpacking dictionary than the memory limit (G-A9.39).
    case memory(name: String, needed: Int64)

    public var message: String {
        switch self {
        case .expansion(let a, let w):
            return L("This archive (%@) has already expanded to %@, which is unusually large. It may be an archive bomb.", ByteFormat.string(a), ByteFormat.string(w))
        case .entryCount(let n):
            return L("This archive holds more than %d items, which is unusually many. It may be an archive bomb.", n)
        case .nesting(let n):
            return L("Archives are nested more than %d levels deep.", n)
        case .memory(let name, let needed):
            return L("Unpacking “%@” needs about %@ of memory, more than the limit set in Settings › Advanced.", SafePath.displayName(name), ByteFormat.string(needed))
        }
    }
}

public enum ByteFormat {
    public static func string(_ n: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: n, countStyle: .file)
    }
}

extension ArchiveError {
    /// Maps a POSIX error from writing or reading a path to the right case.
    static func fromErrno(_ code: Int32, path: String, writing: Bool) -> ArchiveError {
        if code == EPERM || code == EACCES, PrivacyFolders.isProtected(path) { return .privacyBlocked(path: path) }
        if code == ENOSPC { return .noSpace(needed: 0, available: 0) }
        let reason = String(cString: strerror(code))
        return writing ? .cannotWrite(path: path, reason: reason) : .cannotRead(path: path, reason: reason)
    }
}

/// Folders macOS guards with its privacy permissions (Files and Folders). A refusal there is a permission question,
/// not a broken disk.
enum PrivacyFolders {
    static func isProtected(_ path: String) -> Bool {
        let home = NSHomeDirectory()
        let guarded = ["Desktop", "Documents", "Downloads", "Library/Mobile Documents"].map { home + "/" + $0 }
        return guarded.contains { path == $0 || path.hasPrefix($0 + "/") } || path.hasPrefix("/Volumes/")
    }
}

/// The damage messages family (G-A7.10): the engines' own words turned into a few plain ones.
public enum DamageText {
    public static func plain(_ engine: String) -> String {
        let l = engine.lowercased()
        if l.contains("crc") || l.contains("checksum") || l.contains("hmac") || l.contains("mac mismatch") {
            return L("its data is damaged (checksum error).")
        }
        if l.contains("decompression failed") || l.contains("inflate") || l.contains("invalid compressed data") {
            return L("its data is damaged (it can't be decompressed).")
        }
        if l.contains("truncated") || l.contains("premature") || l.contains("unexpected end") || l.contains("eof") {
            return L("it ends too early (unexpected end of archive). It may be incomplete: download it again, or get all its parts.")
        }
        if l.contains("damaged") || l.contains("corrupt") || l.contains("invalid") || l.contains("bad ") || l.contains("malformed") {
            return L("its headers are damaged (%@).", engine)
        }
        return engine
    }

    /// A ZIP whose index at the end is missing.
    public static func zipIndexMissing(_ name: String) -> String {
        L("“%@” is damaged: its index at the end is missing, so it was read from the start. Items after a damaged spot may be missing; Tools › Repair Archive… makes a sound copy.", name)
    }
}

/// What to try with a damaged or incomplete archive (G-A7.9), shown under the error in the job's list and log.
/// Archive Utility's guide (free space, ask the sender again) plus the steps this app offers.
extension ArchiveError {
    public var isMissingPart: Bool { if case .missingPart = self { return true }; return false }
}

public enum DamageHelp {
    public enum Cause: Sendable { case damaged, truncated, missingPart, testFailed }

    /// A compressed tar is one stream: like a solid archive, damage loses what follows it.
    public static func isOneStream(_ url: URL) -> Bool {
        let n = url.lastPathComponent.lowercased()
        return [".tar.gz", ".tgz", ".tar.bz2", ".tbz", ".tbz2", ".tar.xz", ".txz", ".tar.zst", ".tzst", ".tar.lz4", ".tar.lzma", ".tar.z"]
            .contains { n.hasSuffix($0) }
    }

    public static func steps(archive: URL, cause: Cause, solid: Bool? = nil) -> [String] {
        let solid = solid ?? isOneStream(archive)
        let isZip = ["zip", "z01"].contains(archive.pathExtension.lowercased()) || Repairer.looksLikeZip(archive)
        var out: [String] = []
        switch cause {
        case .missingPart:
            out.append(L("Put every part of the set in the same folder, named as they were sent, then open the first part again."))
        case .truncated:
            out.append(L("Check that the disk it was saved to wasn't full, then download or copy it again."))
        case .damaged, .testFailed:
            out.append(L("Download it again, or ask the sender to make the archive again and resend it."))
        }
        if cause != .testFailed { out.append(L("Test the archive (Archive › Test Archive…) to see which items are damaged.")) }
        out.append(L("Extract what can be read: the items that read back sound are still extracted."))
        if isZip, cause != .missingPart { out.append(L("Tools › Repair Archive… writes a copy holding every item that reads back sound.")) }
        if solid { out.append(L("This archive is solid: everything after a damaged spot is usually lost too.")) }
        return out
    }

    public static func cause(of e: ArchiveError) -> Cause? {
        switch e {
        case .missingPart: return .missingPart
        case .damaged(_, let detail):
            let l = detail.lowercased()
            return l.contains("ends too early") || l.contains("truncated") ? .truncated : .damaged
        default: return nil
        }
    }
}
