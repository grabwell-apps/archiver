import Foundation

/// How much goes into the saved logs (G-A9.47).
public enum LogLevel: String, Codable, CaseIterable, Sendable, Comparable {
    case errors, warnings, everything
    public var label: String {
        switch self {
        case .errors: return L("Errors only")
        case .warnings: return L("Errors and warnings")
        case .everything: return L("Every step")
        }
    }
    var rank: Int { switch self { case .errors: return 0; case .warnings: return 1; case .everything: return 2 } }
    public static func < (a: LogLevel, b: LogLevel) -> Bool { a.rank < b.rank }
}

/// One file per day or one per job (G-A9.47, G-A10.39); `off` writes nothing to disk (the job's own log still
/// fills while the app runs).
public enum LogFileMode: String, Codable, CaseIterable, Sendable {
    case perDay, perJob, off
    public var label: String {
        switch self {
        case .perDay: return L("One file per day")
        case .perJob: return L("One file per job")
        case .off: return L("Don't save logs")
        }
    }
}

/// How long saved logs are kept (G-A9.47, G-A13.29).
public enum LogPurge: String, Codable, CaseIterable, Sendable {
    case never, day, week, month, threeMonths
    public var label: String {
        switch self {
        case .never: return L("Forever")
        case .day: return L("1 day")
        case .week: return L("1 week")
        case .month: return L("1 month")
        case .threeMonths: return L("3 months")
        }
    }
    public var seconds: TimeInterval? {
        switch self {
        case .never: return nil
        case .day: return 86_400
        case .week: return 7 * 86_400
        case .month: return 30 * 86_400
        case .threeMonths: return 91 * 86_400
        }
    }
}

/// Everything one job said: steps, warnings and errors, in order. Safe to use from the worker and the main thread.
/// After `errorLimit` errors and warnings, later ones are only counted (G-A10.32); every step still reaches the
/// saved log file.
public final class JobLog: @unchecked Sendable {
    public enum Kind: String, Sendable { case step, warning, error }
    public struct Line: Sendable, Equatable {
        public let date: Date
        public let kind: Kind
        public let text: String
    }

    private let lock = NSLock()
    private var all: [Line] = []
    private var problemCount = 0
    public let errorLimit: Int
    /// Called with every line (the saved log file).
    public var sink: ((Line) -> Void)?

    public init(errorLimit: Int = 100) { self.errorLimit = max(1, errorLimit) }

    public func add(_ kind: Kind, _ text: String, at date: Date = Date()) {
        let line = Line(date: date, kind: kind, text: text)
        lock.lock()
        var keep = true
        if kind != .step {
            problemCount += 1
            keep = problemCount <= errorLimit
        }
        if keep { all.append(line) }
        let s = sink
        lock.unlock()
        s?(line)
    }

    public var lines: [Line] { lock.lock(); defer { lock.unlock() }; return all }
    /// Errors and warnings kept for the error list.
    public var problems: [Line] { lines.filter { $0.kind != .step } }
    public var errorCount: Int { lock.lock(); defer { lock.unlock() }; return all.filter { $0.kind == .error }.count + hiddenCount }
    /// Errors and warnings past the limit, only counted.
    public var hiddenCount: Int { lock.lock(); defer { lock.unlock() }; return max(0, problemCount - errorLimit) }

    /// The error list's summary line for the ones past the limit.
    public var hiddenNote: String? {
        let n = hiddenCount
        return n > 0 ? L("%d more errors and warnings, see the log.", n) : nil
    }

    public static let timeFormat: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "HH:mm:ss"
        return f
    }()

    public static func format(_ l: Line) -> String {
        let tag: String
        switch l.kind {
        case .step: tag = ""
        case .warning: tag = L("Warning: ")
        case .error: tag = L("Error: ")
        }
        return timeFormat.string(from: l.date) + "  " + tag + l.text
    }

    /// The whole log as text (Copy, Save).
    public var text: String {
        var out = lines.map(Self.format).joined(separator: "\n")
        if let n = hiddenNote { out += "\n" + n }
        return out
    }
}

/// The saved logs in Application Support/<app>/Logs (G-A7.13, G-A9.47, G-A10.39): one file per day or per job,
/// a size limit per file, purge by age (checked at most once an hour, G-A13.29), Clear.
public final class LogStore: @unchecked Sendable {
    public let folder: URL
    private let lock = NSLock()
    private var lastPurge = Date.distantPast
    public var mode: LogFileMode
    public var level: LogLevel
    public var purge: LogPurge
    /// Biggest size of one log file; beyond it lines are dropped and one note says so.
    public var maxFileBytes: Int64
    let now: () -> Date

    public init(folder: URL, mode: LogFileMode = .perDay, level: LogLevel = .warnings, purge: LogPurge = .month,
                maxFileBytes: Int64 = 10 << 20, now: @escaping () -> Date = Date.init) {
        self.folder = folder
        self.mode = mode
        self.level = level
        self.purge = purge
        self.maxFileBytes = maxFileBytes
        self.now = now
    }

    public static let dayFormat: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd"
        return f
    }()
    static let stampFormat: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd HH.mm.ss"
        return f
    }()

    /// Today's file (per-day mode).
    public var todayFile: URL { folder.appendingPathComponent(Self.dayFormat.string(from: now()) + ".log") }

    /// A writer for one job: the file it writes to (nil when logs are off) and the function that writes one line.
    public func writer(jobTitle: String) -> (file: URL?, write: (JobLog.Line) -> Void) {
        guard mode != .off else { return (nil, { _ in }) }
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        purgeIfDue()
        let file: URL
        switch mode {
        case .perJob:
            let safe = SafePath.cleanLeaf(jobTitle).prefix(80)
            file = folder.appendingPathComponent(Self.stampFormat.string(from: now()) + " " + safe + ".log")
        default:
            file = todayFile
        }
        append("== " + jobTitle, to: file)
        let level = self.level
        return (file, { [weak self] line in
            guard let self else { return }
            let wanted: Bool
            switch line.kind {
            case .error: wanted = true
            case .warning: wanted = level >= .warnings
            case .step: wanted = level >= .everything
            }
            if wanted { self.append(JobLog.format(line), to: file) }
        })
    }

    private var full: Set<String> = []

    func append(_ text: String, to file: URL) {
        lock.lock(); defer { lock.unlock() }
        let size = (try? FileManager.default.attributesOfItem(atPath: file.path)[.size] as? Int64) ?? 0
        var line = text + "\n"
        if size + Int64(line.utf8.count) > maxFileBytes {
            guard !full.contains(file.path) else { return }
            full.insert(file.path)
            line = L("The log file reached its size limit; later lines are left out.") + "\n"
        }
        guard let data = line.data(using: .utf8) else { return }
        if let h = try? FileHandle(forWritingTo: file) {
            h.seekToEndOfFile()
            h.write(data)
            try? h.close()
        } else {
            try? data.write(to: file)
        }
    }

    /// Saved log files, newest first.
    public func files() -> [URL] {
        let fm = FileManager.default
        let items = (try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        return items.filter { $0.pathExtension == "log" }.sorted { modified($0) > modified($1) }
    }

    private func modified(_ u: URL) -> Date {
        (try? u.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
    }

    /// Deletes files older than the purge age, at most once an hour (G-A13.29). Returns how many went.
    @discardableResult
    public func purgeIfDue(force: Bool = false) -> Int {
        lock.lock()
        let t = now()
        guard force || t.timeIntervalSince(lastPurge) >= 3600 else { lock.unlock(); return 0 }
        lastPurge = t
        lock.unlock()
        guard let age = purge.seconds else { return 0 }
        return clear(olderThan: age)
    }

    /// Clear Logs: everything (nil) or files older than `age` seconds.
    @discardableResult
    public func clear(olderThan age: TimeInterval? = nil) -> Int {
        let cutoff = now().addingTimeInterval(-(age ?? -1))
        var n = 0
        for f in files() where age == nil || modified(f) < cutoff {
            if (try? FileManager.default.removeItem(at: f)) != nil { n += 1 }
        }
        lock.lock(); full.removeAll(); lock.unlock()
        return n
    }
}
