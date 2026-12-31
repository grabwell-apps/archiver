import Foundation

/// The rules every entry name passes before anything is written (G-A2.46, G-A2.47, G-A2.53). Pure functions: the
/// extractor uses them for every engine, and the self-test feeds them hostile names.
public enum SafePath {
    /// What happened to a name on its way to disk.
    public enum Outcome: Equatable, Sendable {
        /// Use this relative path (components joined with "/"). `changed` notes a repair the user is told about.
        case ok(String, changed: Repair?)
        /// Never written; the reason goes into the result list.
        case refused(Refusal)
    }

    public enum Repair: Equatable, Sendable {
        case removedLeadingSlash
        case removedDriveLetter
        case shortened
    }

    public enum Refusal: Equatable, Sendable {
        /// ".." would climb out of the destination.
        case climbsOut
        /// Nothing left after cleaning (e.g. "/", ".", "").
        case empty
    }

    /// Cleans one entry path. Backslashes count as separators only for archives made on Windows (`windowsNames`).
    public static func clean(_ raw: String, windowsNames: Bool = false) -> Outcome {
        var path = raw
        var repair: Repair?
        if windowsNames { path = path.replacingOccurrences(of: "\\", with: "/") }
        // "C:/…" or "C:" at the start: a Windows drive letter, meaningless here.
        if path.count >= 2, path.first!.isLetter, path[path.index(after: path.startIndex)] == ":",
           path.count == 2 || path[path.index(path.startIndex, offsetBy: 2)] == "/" {
            path = String(path.dropFirst(2)); repair = .removedDriveLetter
        }
        if path.hasPrefix("/") { repair = repair ?? .removedLeadingSlash }
        var parts: [String] = []
        for comp in path.split(separator: "/", omittingEmptySubsequences: true) {
            let c = String(comp)
            if c == "." { continue }
            if c == ".." { return .refused(.climbsOut) }
            var fixed = c.replacingOccurrences(of: "\0", with: "")
            if fixed.utf8.count > 255 { fixed = shorten(fixed); repair = .shortened }
            parts.append(fixed)
        }
        if parts.isEmpty { return .refused(.empty) }
        return .ok(parts.joined(separator: "/"), changed: repair)
    }

    /// Keeps the extension and as much of the name as fits in 255 bytes of UTF-8, marking the cut with "…".
    /// A single file or folder name the user typed or we made up: no "/", no NUL, not "." or "..", not empty,
    /// at most 255 bytes.
    public static func cleanLeaf(_ name: String) -> String {
        var n = name.replacingOccurrences(of: "/", with: ":").replacingOccurrences(of: "\0", with: "")
        n = n.trimmingCharacters(in: .whitespacesAndNewlines)
        if n.isEmpty || n == "." || n == ".." { n = L("Extracted") }
        return n.utf8.count > 255 ? shorten(n) : n
    }

    static func shorten(_ name: String) -> String {
        let ns = name as NSString
        let ext = ns.pathExtension.utf8.count <= 20 ? ns.pathExtension : ""
        let tail = ext.isEmpty ? "…" : "…." + ext
        var stem = ext.isEmpty ? name : ns.deletingPathExtension
        while (stem + tail).utf8.count > 255 && !stem.isEmpty { stem.removeLast() }
        return stem + tail
    }

    /// Whether a symbolic link stored at `linkPath` (relative, already cleaned) with this target stays inside the
    /// destination. Absolute targets never do. Judged on the words alone; the extractor also checks the real result
    /// on disk afterwards.
    public static func linkStaysInside(linkPath: String, target: String) -> Bool {
        if target.isEmpty || target.hasPrefix("/") || target.hasPrefix("~") { return false }
        var stack = linkPath.split(separator: "/").dropLast().map(String.init)
        for comp in target.split(separator: "/", omittingEmptySubsequences: true) {
            if comp == "." { continue }
            if comp == ".." {
                if stack.isEmpty { return false }
                stack.removeLast()
            } else { stack.append(String(comp)) }
        }
        return true
    }

    /// Characters that can hide or disguise text (control characters, right-to-left overrides) shown escaped in lists
    /// and messages, so a name can't fake its extension (G-A2.53).
    public static func displayName(_ name: String) -> String {
        var out = ""
        for scalar in name.unicodeScalars {
            switch scalar.value {
            case 0x00...0x1F, 0x7F, 0x202A...0x202E, 0x2066...0x2069, 0x200E, 0x200F:
                out += String(format: "\\u{%X}", scalar.value)
            default:
                out.unicodeScalars.append(scalar)
            }
        }
        return out
    }
}

extension URL {
    /// The real path with every link resolved, "/private" kept (Foundation's `resolvingSymlinksInPath` drops it,
    /// which turns /private/var back into the link /var).
    var realPath: String {
        guard let p = realpath(path, nil) else { return path }
        defer { free(p) }
        return String(cString: p)
    }
}
