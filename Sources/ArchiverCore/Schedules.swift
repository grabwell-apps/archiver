import Foundation

/// When a scheduled task runs (G-A12.4).
public enum ScheduleWhen: Codable, Equatable, Sendable {
    case once(Date)
    case hourly(minute: Int)
    case daily(hour: Int, minute: Int)
    /// weekday: 1 = Sunday … 7 = Saturday (as Calendar counts).
    case weekly(weekday: Int, hour: Int, minute: Int)
    case monthly(day: Int, hour: Int, minute: Int)
    case atLogin

    public enum Kind: String, CaseIterable, Sendable { case once, hourly, daily, weekly, monthly, atLogin }
    public var kind: Kind {
        switch self {
        case .once: return .once
        case .hourly: return .hourly
        case .daily: return .daily
        case .weekly: return .weekly
        case .monthly: return .monthly
        case .atLogin: return .atLogin
        }
    }

    public static func label(_ k: Kind) -> String {
        switch k {
        case .once: return L("Once")
        case .hourly: return L("Every hour")
        case .daily: return L("Every day")
        case .weekly: return L("Every week")
        case .monthly: return L("Every month")
        case .atLogin: return L("At login")
        }
    }

    /// "Every day at 18:30", for the list.
    public var summary: String {
        func t(_ h: Int, _ m: Int) -> String { String(format: "%02d:%02d", h, m) }
        switch self {
        case .once(let d):
            let f = DateFormatter(); f.dateStyle = .medium; f.timeStyle = .short
            return L("Once, %@", f.string(from: d))
        case .hourly(let m): return L("Every hour at :%02d", m)
        case .daily(let h, let m): return L("Every day at %@", t(h, m))
        case .weekly(let w, let h, let m):
            let names = Calendar.current.weekdaySymbols
            return L("Every %@ at %@", names[max(0, min(6, w - 1))], t(h, m))
        case .monthly(let d, let h, let m): return L("Every month on day %d at %@", d, t(h, m))
        case .atLogin: return L("At login")
        }
    }

    /// The times macOS starts the task (launchd's calendar keys), or nil for "at login".
    public var calendarInterval: [String: Int]? {
        switch self {
        case .once(let d):
            let c = Calendar.current.dateComponents([.month, .day, .hour, .minute], from: d)
            return ["Month": c.month ?? 1, "Day": c.day ?? 1, "Hour": c.hour ?? 0, "Minute": c.minute ?? 0]
        case .hourly(let m): return ["Minute": m]
        case .daily(let h, let m): return ["Hour": h, "Minute": m]
        case .weekly(let w, let h, let m): return ["Weekday": max(1, min(7, w)) - 1, "Hour": h, "Minute": m]   // launchd: 0 = Sunday … 6 = Saturday
        case .monthly(let d, let h, let m): return ["Day": d, "Hour": h, "Minute": m]
        case .atLogin: return nil
        }
    }
}

/// A saved compress job that runs on its own. Passwords are never stored in a task.
public struct ScheduleTask: Codable, Equatable, Identifiable, Sendable {
    public var id: String = UUID().uuidString
    public var name: String = ""
    /// Files and folders to compress (absolute paths).
    public var items: [String] = []
    /// Folder the archives go into.
    public var destination: String = ""
    /// Archive name before the date: "Documents" gives "Documents 2026-12-30 18-30.zip".
    public var archiveName: String = ""
    public var format: CreateFormat = .zip
    public var level: CompressionLevel = .normal
    public var excludeJunk = true
    /// Archives from earlier runs kept; older ones go to the Trash. 0 keeps all.
    public var keepLast = 0
    public var when: ScheduleWhen = .daily(hour: 18, minute: 0)
    public var enabled = true
    public var lastRun: Double?
    public var lastResult: String?
    public var lastOK: Bool?

    public init() {}

    /// What stops the task from being saved, or nil.
    public var problem: String? {
        if name.trimmingCharacters(in: .whitespaces).isEmpty { return L("Name the task.") }
        if items.isEmpty { return L("Add the items to compress.") }
        if destination.isEmpty { return L("Choose where the archives go.") }
        if !destination.hasPrefix("/") || items.contains(where: { !$0.hasPrefix("/") }) { return L("Use full paths.") }
        if format == .aea { return L("%@ always needs a password, and tasks can't keep passwords.", format.displayName) }
        if case .once(let d) = when, d < Date() { return L("Choose a time in the future.") }
        return nil
    }

    /// The launchd label for this task.
    public func label(bundleID: String = AppIdentity.bundleID) -> String { bundleID + ".task." + id }
}

/// The saved tasks: one JSON file in the app's support folder, read by the app and by the command-line tool.
public final class ScheduleStore: @unchecked Sendable {
    public let file: URL
    private let lock = NSLock()
    public init(folder: URL) { file = folder.appendingPathComponent("schedules.json") }

    public func load() -> [ScheduleTask] {
        lock.lock(); defer { lock.unlock() }
        guard let d = try? Data(contentsOf: file) else { return [] }
        return (try? JSONDecoder().decode([ScheduleTask].self, from: d)) ?? []
    }

    public func save(_ tasks: [ScheduleTask]) throws {
        lock.lock(); defer { lock.unlock() }
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        try enc.encode(tasks).write(to: file, options: .atomic)
    }

    /// Changes one task in place (after a run).
    public func update(_ id: String, _ change: (inout ScheduleTask) -> Void) {
        var all = load()
        guard let i = all.firstIndex(where: { $0.id == id }) else { return }
        change(&all[i])
        try? save(all)
    }
}

/// The macOS task (a LaunchAgent) that starts a schedule: it runs `<tool> run-task <id>` at the chosen times.
public enum ScheduleAgent {
    public static func plist(for task: ScheduleTask, tool: String, bundleID: String = AppIdentity.bundleID) -> Data {
        var p: [String: Any] = [
            "Label": task.label(bundleID: bundleID),
            "ProgramArguments": [tool, "run-task", task.id],
            "ProcessType": "Background",
            "LowPriorityIO": true,
            "Nice": 10,
        ]
        if let c = task.when.calendarInterval { p["StartCalendarInterval"] = c } else { p["RunAtLoad"] = true }
        return (try? PropertyListSerialization.data(fromPropertyList: p, format: .xml, options: 0)) ?? Data()
    }

    public static func folder() -> URL {
        URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/LaunchAgents", isDirectory: true)
    }
}

/// One run of a task: a new dated archive, then older ones beyond "keep the last" go to the Trash.
public enum ScheduledRun {
    public struct Outcome: Sendable {
        public var archive: URL
        public var removed: [URL]
        public var skipped: [String]
    }

    static let stamp: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd HH-mm"
        return f
    }()

    public static func archiveName(_ t: ScheduleTask, at date: Date) -> String {
        let base = t.archiveName.trimmingCharacters(in: .whitespaces).isEmpty ? t.name : t.archiveName
        return SafePath.cleanLeaf(base) + " " + stamp.string(from: date) + "." + t.format.fileExtension
    }

    public static func run(_ t: ScheduleTask, staging: StagingRegistry, trash: @escaping (URL) throws -> Void,
                           now: Date = Date(), cancel: CancelToken = CancelToken()) throws -> Outcome {
        let fm = FileManager.default
        let inputs = t.items.map { URL(fileURLWithPath: $0) }.filter { fm.fileExists(atPath: $0.path) || ArchiveNaming.isSymlink($0) }
        let missing = t.items.filter { p in !inputs.contains { $0.path == p } }
        guard !inputs.isEmpty else { throw ArchiveError.other(L("None of the task's items exist any more.")) }
        let dest = URL(fileURLWithPath: t.destination, isDirectory: true)
        try fm.createDirectory(at: dest, withIntermediateDirectories: true)
        var c = CreateOptions()
        c.format = t.format
        c.level = t.level
        c.excludeJunk = t.excludeJunk
        let name = ArchiveNaming.unique(archiveName(t, at: now), in: dest)
        var skipped = missing
        let r = try Creator(staging: staging, trash: trash).create(from: inputs, at: dest.appendingPathComponent(name), options: c,
                                                                    cancel: cancel, onUnreadable: { p, _ in skipped.append(p); return .skip })
        return Outcome(archive: r.archive, removed: try prune(t, in: dest, keeping: r.archive, trash: trash), skipped: skipped)
    }

    /// Earlier archives of this task, oldest first (named "<name> yyyy-MM-dd HH-mm[ n].<ext>").
    public static func earlier(_ t: ScheduleTask, in dest: URL) -> [URL] {
        let base = SafePath.cleanLeaf(t.archiveName.trimmingCharacters(in: .whitespaces).isEmpty ? t.name : t.archiveName)
        let ext = "." + t.format.fileExtension
        let pattern = "^" + NSRegularExpression.escapedPattern(for: base) + #" \d{4}-\d{2}-\d{2} \d{2}-\d{2}( \d+)?"# +
            NSRegularExpression.escapedPattern(for: ext) + "$"
        guard let re = try? NSRegularExpression(pattern: pattern),
              let names = try? FileManager.default.contentsOfDirectory(atPath: dest.path) else { return [] }
        func made(_ u: URL) -> Date { (try? u.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast }
        return names.filter { re.firstMatch(in: $0, range: NSRange(location: 0, length: ($0 as NSString).length)) != nil }
            .map { dest.appendingPathComponent($0) }
            .sorted { (made($0), $0.lastPathComponent) < (made($1), $1.lastPathComponent) }
    }

    static func prune(_ t: ScheduleTask, in dest: URL, keeping newest: URL, trash: (URL) throws -> Void) throws -> [URL] {
        guard t.keepLast > 0 else { return [] }
        var all = earlier(t, in: dest)
        if !all.contains(where: { $0.lastPathComponent == newest.lastPathComponent }) { all.append(newest) }
        let extra = all.count - t.keepLast
        guard extra > 0 else { return [] }
        let old = all.prefix(extra).filter { $0.lastPathComponent != newest.lastPathComponent }
        for u in old { try trash(u) }
        return Array(old)
    }
}
