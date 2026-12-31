import Foundation

/// Help › Save Diagnostic Report… (G-A11.30): what the app knows about itself and this Mac, the settings, and the
/// end of the recent logs, as text the user reads before sending. File and folder names are left out unless the user
/// allows them. Passwords are never in settings or logs, so never in the report.
public enum Diagnostics {
    public struct Facts: Sendable {
        public var app: String, version: String, build: String, macOS: String, model: String, memoryGB: Int
        public var engines: [String], extensions: [String]
        public init(app: String, version: String, build: String, macOS: String, model: String, memoryGB: Int,
                    engines: [String], extensions: [String]) {
            self.app = app; self.version = version; self.build = build; self.macOS = macOS; self.model = model
            self.memoryGB = memoryGB; self.engines = engines; self.extensions = extensions
        }
    }

    /// This Mac's model and memory, and the macOS version.
    public static func machine() -> (macOS: String, model: String, memoryGB: Int) {
        var size = 0
        sysctlbyname("hw.model", nil, &size, nil, 0)
        var buf = [CChar](repeating: 0, count: max(size, 1))
        sysctlbyname("hw.model", &buf, &size, nil, 0)
        let v = ProcessInfo.processInfo.operatingSystemVersion
        return ("\(v.majorVersion).\(v.minorVersion).\(v.patchVersion)", String(cString: buf),
                Int((Double(ProcessInfo.processInfo.physicalMemory) / 1_073_741_824).rounded()))
    }

    /// Lines kept from the end of each log file.
    public static let logTail = 200

    public static func report(_ f: Facts, settings: Settings, logs: [(name: String, text: String)], includeNames: Bool,
                              now: Date = Date()) -> String {
        let stamp = ISO8601DateFormatter().string(from: now)
        var out = ["\(f.app) diagnostic report, \(stamp)", "",
                   "Version: \(f.version) (\(f.build))", "macOS: \(f.macOS)", "Mac: \(f.model), \(f.memoryGB) GB",
                   "File names: " + (includeNames ? "included" : "left out"), ""]
        out.append("Engines:")
        out += f.engines.map { "  " + $0 }
        out.append("Extensions:")
        out += f.extensions.map { "  " + $0 }
        out += ["", "Settings:"]
        var shown = settings
        // Names typed for new archives are plain names, not paths: redact() can't tell them from other text
        // (desk test: "src" stayed in a report with names left out).
        if !includeNames { shown.recentArchiveNames = shown.recentArchiveNames.map { _ in "[name]" } }
        var text = String(data: SettingsStore.export(shown), encoding: .utf8) ?? ""
        if !includeNames { text = redact(text) }
        out.append(text)
        for log in logs {
            let lines = log.text.split(separator: "\n", omittingEmptySubsequences: false).suffix(logTail)
            let body = lines.joined(separator: "\n")
            out += ["", "Log \(includeNames ? log.name : redact(log.name)) (last \(lines.count) lines):", includeNames ? body : redact(body)]
        }
        return out.joined(separator: "\n") + "\n"
    }

    /// Paths and quoted names become "[name].ext" (the type stays: it often matters); the home folder never shows.
    public static func redact(_ s: String) -> String {
        var t = s
        let home = NSHomeDirectory()
        if !home.isEmpty { t = t.replacingOccurrences(of: home, with: "~") }
        func keepExt(_ m: String) -> String {
            let ext = (m as NSString).pathExtension
            return "[name]" + (ext.isEmpty || ext.count > 8 ? "" : "." + ext)
        }
        // Quoted names, as the app writes them in messages (“…”) and JSON strings that are paths.
        t = replace(t, #"“[^”]*”"#) { "“" + keepExt(String($0.dropFirst().dropLast())) + "”" }
        t = replace(t, #"(~|/)(/?[^/\s"“”,]+)+/?"#) { m in
            m.hasPrefix("/") && m.count == 1 ? m : keepExt(m)
        }
        return t
    }

    static func replace(_ s: String, _ pattern: String, _ f: (String) -> String) -> String {
        guard let re = try? NSRegularExpression(pattern: pattern) else { return s }
        let ns = s as NSString
        var out = "", last = 0
        for m in re.matches(in: s, range: NSRange(location: 0, length: ns.length)) {
            out += ns.substring(with: NSRange(location: last, length: m.range.location - last))
            out += f(ns.substring(with: m.range))
            last = m.range.location + m.range.length
        }
        return out + ns.substring(from: last)
    }
}
