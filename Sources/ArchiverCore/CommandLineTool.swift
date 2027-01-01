import Foundation
import ArchiverShared

/// Result codes of the command-line tool (G-A7.11). The help text lists them.
public enum ToolExit: Int32, Sendable {
    case ok = 0
    /// Done, with warnings: names that matched nothing, files that couldn't be read, entries with problems.
    case warning = 1
    case fatal = 2
    case usage = 7
    case memory = 8
    case stopped = 255
}

/// The command-line tool (G-A11.31 and the shell rows of M10). It works without the app running and reads only
/// built-in defaults, its own options file and its environment variable, never the app's settings, so a script
/// behaves the same on every Mac (the command line reads no settings).
public final class CommandLineTool {
    /// Everything the tool touches outside itself, so tests can drive it.
    public struct IO {
        public var out: (String) -> Void
        public var err: (String) -> Void
        public var outData: (Data) -> Void
        public var readStdin: () -> Data
        /// Asks for a password on the terminal (nil when there is none).
        public var readPassword: (String) -> String?
        public var interactive: Bool
        public var progressTTY: Bool
        /// Opens files in the app (the "open" command); returns false when the app can't be found.
        public var openInApp: ([URL]) -> Bool
        /// Hands a job to the app with its own windows (-gui, G-A11.32).
        public var handOff: (FinderHandoff) -> Bool
        public var currentFolder: URL
        public var trash: Extractor.Trash
        public init(out: @escaping (String) -> Void, err: @escaping (String) -> Void, outData: @escaping (Data) -> Void,
                    readStdin: @escaping () -> Data, readPassword: @escaping (String) -> String?, interactive: Bool,
                    progressTTY: Bool, openInApp: @escaping ([URL]) -> Bool, handOff: @escaping (FinderHandoff) -> Bool,
                    currentFolder: URL, trash: @escaping Extractor.Trash) {
            self.out = out; self.err = err; self.outData = outData; self.readStdin = readStdin
            self.readPassword = readPassword; self.interactive = interactive; self.progressTTY = progressTTY
            self.openInApp = openInApp; self.handOff = handOff; self.currentFolder = currentFolder; self.trash = trash
        }
    }

    public let name: String
    let io: IO
    let staging: StagingRegistry
    let environment: [String: String]
    let defaultsFile: URL?
    public let cancel = CancelToken()
    /// Set by the tool's main: the scheduled tasks and the app's logs, for `run-task` (G-A12.4).
    public var schedules: ScheduleStore?
    public var logs: LogStore?
    /// Removes a run-once task's macOS task file after it ran.
    public var removeAgent: (ScheduleTask) -> Void = { _ in }

    public init(name: String, io: IO, staging: StagingRegistry, environment: [String: String], defaultsFile: URL?) {
        self.name = name
        self.io = io
        self.staging = staging
        self.environment = environment
        self.defaultsFile = defaultsFile
    }

    /// The environment variable that presets options: "ARCHIVER_OPTIONS" for a tool called "archiver" (G-A9.51).
    public static func environmentKey(for name: String) -> String {
        String(name.uppercased().map { $0.isLetter || $0.isNumber ? $0 : "_" }) + "_OPTIONS"
    }

    // MARK: Options

    struct Options {
        var output: String?
        var password: String??      // nil: not given; .some(nil): ask; .some(p): given
        var format: CreateFormat?
        var level: Int?
        var method: CreateMethod?
        var solid: Bool?
        var encryptNames: Bool?
        var zipEncryption: ZipEncryption?
        var threads: Int?
        var volume: Int64?
        var include: [String] = []
        var exclude: [String] = []
        var pathMode: PathMode = .relative
        var overwrite: Character = "r"
        var folder: FolderRule = .never
        var update: CreateUpdateMode = .addReplace
        var deleteSources = false
        var yes = false
        var quiet = false
        var detail = 0
        var noProgress = false
        var technical = false
        var bare = false
        var utc = false
        var toStdout = false
        var fromStdin: String??     // nil: no; .some(nil): stdin with a made-up name
        var testAfter = false
        var commentFile: String?
        var each = false
        var gui = false
        var skipEncrypted = false
        var ignoreDefaults = false
        var low = false
        var keepBroken = false
        var followLinks = false
        var convertPassword = "keep"
        var log: String?
        var newer: Date?
        var older: Date?
    }

    struct UsageError: Error { var message: String }

    static let flags: Set<String> = ["-r", "-r-", "-sdel", "-y", "-q", "-bd", "-slt", "-ba", "-utc", "-so", "-spf", "-np",
                                     "-test", "-each", "-gui", "-skip-encrypted", "-ignore-defaults", "-low", "-keep-broken", "-L"]
    /// Options with a value, longest first so "-mhe" isn't read as "-m he".
    static let valued = ["-newer", "-older", "-mhe", "-mem", "-mmt", "-log", "-cp", "-mx", "-ms", "-ao", "-bb", "-m", "-o", "-t", "-v", "-x", "-i", "-f", "-u", "-z"]

    func parse(_ args: [String], into o: inout Options, names: inout [String]) throws {
        var i = 0
        var onlyNames = false
        func value(_ opt: String, _ arg: String) throws -> String {
            let rest = String(arg.dropFirst(opt.count))
            if !rest.isEmpty { return rest.hasPrefix("=") ? String(rest.dropFirst()) : rest }
            i += 1
            guard i < args.count else { throw UsageError(message: L("%@ needs a value.", opt)) }
            return args[i]
        }
        func onOff(_ s: String, _ opt: String) throws -> Bool {
            switch s.lowercased() { case "on", "+", "1", "yes": return true; case "off", "-", "0", "no": return false
            default: throw UsageError(message: L("%@ takes on or off.", opt)) }
        }
        while i < args.count {
            let a = args[i]
            defer { i += 1 }
            if onlyNames || !a.hasPrefix("-") || a == "-" { names.append(a); continue }
            if a == "--" { onlyNames = true; continue }
            if a.hasPrefix("-p") && !Self.flags.contains(a) {
                o.password = .some(a.count > 2 ? String(a.dropFirst(2)) : nil); continue
            }
            if a.hasPrefix("-si") { o.fromStdin = .some(a.count > 3 ? String(a.dropFirst(3)) : nil); continue }
            if Self.flags.contains(a) {
                switch a {
                case "-r", "-r-": break   // folders are always taken whole; masks apply in every folder (Decided)
                case "-sdel": o.deleteSources = true
                case "-y": o.yes = true
                case "-q": o.quiet = true
                case "-bd": o.noProgress = true
                case "-slt": o.technical = true
                case "-ba": o.bare = true
                case "-utc": o.utc = true
                case "-so": o.toStdout = true
                case "-spf": o.pathMode = .full
                case "-np": o.pathMode = .none
                case "-test": o.testAfter = true
                case "-each": o.each = true
                case "-gui": o.gui = true
                case "-skip-encrypted": o.skipEncrypted = true
                case "-ignore-defaults": o.ignoreDefaults = true
                case "-low": o.low = true
                case "-keep-broken": o.keepBroken = true
                case "-L": o.followLinks = true
                default: break
                }
                continue
            }
            guard let opt = Self.valued.first(where: { a.hasPrefix($0) }) else {
                throw UsageError(message: L("Unknown option %@. See “%@ help”.", a, name))
            }
            let v = try value(opt, a)
            switch opt {
            case "-o": o.output = v
            case "-t":
                guard let f = Self.format(v) else { throw UsageError(message: L("Unknown format “%@”. Formats: %@.", v, Self.formatNames)) }
                o.format = f
            case "-mx":
                guard let n = Int(v), (0...9).contains(n) else { throw UsageError(message: L("-mx takes a level from 0 to 9.")) }
                o.level = n
            case "-m":
                guard let m = CreateMethod(rawValue: v.lowercased()) else {
                    throw UsageError(message: L("Unknown method “%@”. Methods: %@.", v, CreateMethod.allCases.map(\.rawValue).joined(separator: ", ")))
                }
                o.method = m
            case "-ms": o.solid = try onOff(v, opt)
            case "-mhe": o.encryptNames = try onOff(v, opt)
            case "-mem":
                switch v.lowercased() {
                case "aes", "aes256": o.zipEncryption = .aes256
                case "zipcrypto", "legacy": o.zipEncryption = .zipCrypto
                default: throw UsageError(message: L("-mem takes aes256 or zipcrypto."))
                }
            case "-mmt":
                guard let n = Int(v), n >= 0 else { throw UsageError(message: L("-mmt takes a number of threads (0: automatic).")) }
                o.threads = n
            case "-v":
                guard let n = VolumeSize.parse(v), n > 0 else { throw UsageError(message: L("-v takes a size such as 100m or 4g.")) }
                o.volume = n
            case "-x": o.exclude += try masks(v)
            case "-i": o.include += try masks(v)
            case "-ao":
                guard let c = v.lowercased().first, "asru".contains(c), v.count == 1 else {
                    throw UsageError(message: L("-ao takes a (replace), s (skip), r (keep both) or u (replace if newer)."))
                }
                o.overwrite = c
            case "-f":
                switch v.lowercased() {
                case "never": o.folder = .never
                case "smart": o.folder = .whenNeeded
                case "always": o.folder = .always
                default: throw UsageError(message: L("-f takes never, smart or always."))
                }
            case "-u":
                switch v.lowercased() {
                case "add": o.update = .addReplace
                case "update": o.update = .update
                case "freshen": o.update = .freshen
                case "skip": o.update = .skipExisting
                case "sync": o.update = .sync
                default: throw UsageError(message: L("-u takes add, update, freshen, skip or sync."))
                }
            case "-bb":
                guard let n = Int(v), (0...3).contains(n) else { throw UsageError(message: L("-bb takes a level from 0 to 3.")) }
                o.detail = n
            case "-z": o.commentFile = v
            case "-cp":
                guard ["keep", "none", "ask"].contains(v.lowercased()) else { throw UsageError(message: L("-cp takes keep, none or ask.")) }
                o.convertPassword = v.lowercased()
            case "-log": o.log = v
            case "-newer", "-older":
                let f = DateFormatter()
                f.locale = Locale(identifier: "en_US_POSIX")
                f.dateFormat = v.count > 10 ? "yyyy-MM-dd HH:mm" : "yyyy-MM-dd"
                guard let d = f.date(from: v) else { throw UsageError(message: L("%@ takes a date such as 2026-12-31 or “2026-12-31 18:00”.", opt)) }
                if opt == "-newer" { o.newer = d } else { o.older = d }
            default: break
            }
        }
    }

    /// "-x*.tmp" or "-x@list.txt" (one mask per line).
    func masks(_ v: String) throws -> [String] {
        guard v.hasPrefix("@") else { return [v] }
        return try listFile(String(v.dropFirst()))
    }

    func listFile(_ path: String) throws -> [String] {
        let url = resolve(path)
        guard let text = try? String(contentsOf: url, encoding: .utf8) else {
            throw UsageError(message: L("Can't read the list file “%@”.", path))
        }
        return text.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty && !$0.hasPrefix("#") }
    }

    func resolve(_ path: String) -> URL {
        let p = (path as NSString).expandingTildeInPath
        return p.hasPrefix("/") ? URL(fileURLWithPath: p).standardizedFileURL
            : URL(fileURLWithPath: io.currentFolder.path + "/" + p).standardizedFileURL
    }

    public static let formatNames = "zip, 7z, tar, tgz, tbz2, txz, tzst, gz, bz2, xz, zst, aar, iso"
    public static func format(_ s: String) -> CreateFormat? {
        switch s.lowercased() {
        case "zip": return .zip
        case "7z": return .sevenZip
        case "tar": return .tar
        case "tgz", "tar.gz", "targz": return .tarGz
        case "tbz", "tbz2", "tar.bz2": return .tarBz2
        case "txz", "tar.xz": return .tarXz
        case "tzst", "tar.zst": return .tarZst
        case "gz", "gzip": return .gz
        case "bz2", "bzip2": return .bz2
        case "xz": return .xz
        case "zst", "zstd": return .zst
        case "aar": return .aar
        case "iso": return .iso
        default: return nil
        }
    }

    /// Options from the environment variable and the options file, unless -ignore-defaults is given (G-A9.51).
    func presetArguments(_ args: [String]) -> [String] {
        if args.contains("-ignore-defaults") { return [] }
        var out: [String] = []
        if let f = defaultsFile, let text = try? String(contentsOf: f, encoding: .utf8) {
            for line in text.split(whereSeparator: \.isNewline) where !line.trimmingCharacters(in: .whitespaces).hasPrefix("#") {
                out += line.split(whereSeparator: \.isWhitespace).map(String.init)
            }
        }
        if let env = environment[Self.environmentKey(for: name)] { out += env.split(whereSeparator: \.isWhitespace).map(String.init) }
        return out.filter { $0.hasPrefix("-") }
    }

    // MARK: Running

    var options = Options()
    var warnings = 0
    var logLines: [String] = []

    func say(_ s: String) { if !options.quiet { io.out(s) }; logLines.append(s) }
    func warn(_ s: String) { warnings += 1; io.err(L("Warning: %@", s)); logLines.append("Warning: " + s) }
    func fail(_ s: String) { io.err(L("Error: %@", s)); logLines.append("Error: " + s) }

    /// `run-task <id>`: one run of a scheduled task, started by macOS at the task's time. The result goes into the
    /// app's log and the task's "last run" line in the Schedules window.
    func runTask(_ names: [String]) throws -> ToolExit {
        guard let id = names.first, let store = schedules else { throw UsageError(message: L("Name the task to run.")) }
        guard let task = store.load().first(where: { $0.id == id }) else { fail(L("There is no scheduled task “%@”.", id)); return .fatal }
        guard task.enabled else { say(L("The task “%@” is turned off.", task.name)); return .ok }
        let log = logs?.writer(jobTitle: L("Scheduled task “%@”", task.name))
        func line(_ k: JobLog.Kind, _ t: String) { log?.write(JobLog.Line(date: Date(), kind: k, text: t)) }
        let started = Date()
        do {
            let o = try ScheduledRun.run(task, staging: staging, trash: io.trash, now: started, cancel: cancel)
            for p in o.skipped { warn(L("“%@” was left out: it's missing or can't be read.", p)); line(.warning, L("“%@” was left out: it's missing or can't be read.", p)) }
            var summary = L("Made “%@”.", o.archive.lastPathComponent)
            if !o.removed.isEmpty { summary += " " + L("%d older archives moved to the Trash.", o.removed.count) }
            if !o.skipped.isEmpty { summary += " " + L("%@ left out.", itemCount(o.skipped.count)) }
            line(.step, summary)
            say(summary)
            store.update(id) { t in
                t.lastRun = started.timeIntervalSince1970; t.lastOK = o.skipped.isEmpty; t.lastResult = summary
                if case .once = t.when { t.enabled = false }
            }
            if case .once = task.when { removeAgent(task) }
            return o.skipped.isEmpty ? .ok : .warning
        } catch {
            let msg = (error as? ArchiveError)?.message ?? error.localizedDescription
            line(.error, msg)
            store.update(id) { t in t.lastRun = started.timeIntervalSince1970; t.lastOK = false; t.lastResult = msg }
            fail(msg)
            return (error as? ArchiveError)?.isCancelled == true ? .stopped : .fatal
        }
    }

    public func run(_ args: [String]) -> Int32 {
        guard let command = args.first else { io.err(usageLine); return ToolExit.usage.rawValue }
        var names: [String] = []
        do {
            var o = Options()
            try parse(presetArguments(Array(args.dropFirst())), into: &o, names: &names)
            names = []
            try parse(Array(args.dropFirst()), into: &o, names: &names)
            options = o
        } catch let e as UsageError {
            io.err(e.message); return ToolExit.usage.rawValue
        } catch { io.err("\(error)"); return ToolExit.usage.rawValue }
        if options.low { setpriority(PRIO_PROCESS, 0, 10) }
        let code: ToolExit
        do {
            switch command.lowercased() {
            case "h", "help", "-h", "--help", "-?": io.out(helpText); return ToolExit.ok.rawValue
            case "version", "--version": io.out("\(name) \(AppIdentity.version)"); return ToolExit.ok.rawValue
            case "l", "list": code = try list(names)
            case "x", "extract": code = try extract(names, flat: false)
            case "e": code = try extract(names, flat: true)
            case "t", "test": code = try test(names)
            case "a", "add": code = try add(names)
            case "d", "delete": code = try edit(names, rename: false)
            case "rn", "rename": code = try edit(names, rename: true)
            case "i", "info": code = try info(names)
            case "c", "convert": code = try convert(names)
            case "p", "print": code = try printEntry(names)
            case "open": code = try open(names)
            case "run-task": code = try runTask(names)   // used by scheduled tasks; not in the help
            default:
                io.err(L("Unknown command “%@”. See “%@ help”.", command, name)); return ToolExit.usage.rawValue
            }
        } catch let e as UsageError {
            io.err(e.message); code = .usage
        } catch let e as ArchiveError {
            switch e {
            case .cancelled: fail(L("Stopped.")); code = .stopped
            case .limitReached(.memory): fail(e.message); code = .memory
            default: fail(e.message); code = .fatal
            }
        } catch {
            fail("\(error)"); code = .fatal
        }
        if let log = options.log {
            try? (logLines.joined(separator: "\n") + "\n").write(to: resolve(log), atomically: true, encoding: .utf8)
        }
        return (code == .ok && warnings > 0 ? ToolExit.warning : code).rawValue
    }

    func summary() -> ToolExit {
        if warnings == 0 { say(L("Everything is OK")); return .ok }
        say(L("Done, with warnings: %d", warnings)); return .warning
    }

    // MARK: Passwords

    var askedPassword: String?

    func password(for archive: URL) -> String? {
        switch options.password {
        case .some(.some(let p)): return p
        case .some(.none):
            if let a = askedPassword { return a }
            askedPassword = io.readPassword(L("Password for “%@”: ", archive.lastPathComponent))
            return askedPassword
        case .none: return nil
        }
    }

    /// Runs `body` with the password given, and asks once on a terminal when the archive turns out to need one.
    func withPassword<T>(_ archive: URL, _ body: (String?) throws -> T) throws -> T {
        do { return try body(password(for: archive)) } catch let e as ArchiveError {
            switch e {
            case .passwordRequired, .wrongPassword:
                guard options.password == nil, io.interactive, !options.yes,
                      let p = io.readPassword(L("Password for “%@”: ", archive.lastPathComponent)) else {
                    if case .passwordRequired = e, options.password == nil {
                        throw ArchiveError.other(L("“%@” needs a password: add -p to be asked for it.", archive.lastPathComponent))
                    }
                    throw e
                }
                options.password = .some(p)
                return try body(p)
            default: throw e
            }
        }
    }

    // MARK: Progress

    var lastProgress = Date.distantPast
    var lastName = ""

    func progress(_ p: JobProgress) {
        if options.detail >= 1, !p.currentName.isEmpty, p.currentName != lastName {
            lastName = p.currentName
            say("- " + p.currentName)
        }
        guard io.progressTTY, !options.noProgress, !options.quiet, Date().timeIntervalSince(lastProgress) > 0.2 else { return }
        lastProgress = Date()
        let pct = p.totalBytes > 0 ? Int(Double(p.doneBytes) / Double(p.totalBytes) * 100) : 0
        io.err("\r\u{1B}[K\(min(pct, 100))% \(p.currentName.suffix(60))")
    }

    func endProgress() { if io.progressTTY, !options.noProgress, !options.quiet, lastProgress != .distantPast { io.err("\r\u{1B}[K") } }

    // MARK: Matching names inside an archive

    /// Every node of the tree, folders included, in listing order.
    public static func nodes(_ tree: ArchiveTree) -> [ArchiveNode] {
        var out: [ArchiveNode] = []
        func walk(_ n: ArchiveNode) {
            for c in n.children.sorted(by: { $0.path < $1.path }) { out.append(c); walk(c) }
        }
        walk(tree.root)
        return out
    }

    /// The paths in the tree that `pattern` names: an exact path, or a mask matched against the full path or the
    /// name. Patterns that match nothing are returned apart (they are not a success).
    static func match(_ patterns: [String], in tree: ArchiveTree) -> (paths: [String], unmatched: [String]) {
        let all = nodes(tree)
        var paths: [String] = [], unmatched: [String] = []
        for raw in patterns {
            let p = raw.hasSuffix("/") ? String(raw.dropLast()) : raw
            if tree.node(at: p) != nil { paths.append(p); continue }
            let hits = all.filter { NameMask.matches($0.path, masks: [p]) || (!p.contains("/") && NameMask.matches($0.name, masks: [p])) }
            if hits.isEmpty { unmatched.append(raw) } else { paths += hits.map(\.path) }
        }
        // A folder brings its contents: leave out paths already inside a chosen folder.
        let set = Set(paths)
        let kept = paths.filter { p in !set.contains { p.hasPrefix($0 + "/") } }
        var seen = Set<String>()
        return (kept.filter { seen.insert($0).inserted }, unmatched)
    }

    func archives(_ names: [String], min: Int = 1) throws -> [URL] {
        guard names.count >= min else { throw UsageError(message: L("Name an archive. See “%@ help”.", name)) }
        return names.map(resolve)
    }

    // MARK: list (G-A3.32)

    func list(_ names: [String]) throws -> ToolExit {
        let urls = try archives(names)
        // With -each, every name is an archive; otherwise the first one is, and the rest filter its entries.
        let targets = options.each ? urls : [urls[0]]
        let filters = options.each ? [] : Array(names.dropFirst())
        let dateFormat = DateFormatter()
        dateFormat.locale = Locale(identifier: "en_US_POSIX")
        dateFormat.dateFormat = "yyyy-MM-dd HH:mm:ss"
        if options.utc { dateFormat.timeZone = TimeZone(identifier: "UTC") }
        for archive in targets {
            let tree = try withPassword(archive) { try ArchiveListing.load(archive, passwords: $0.map { [$0] } ?? []) }
            var shown = Self.nodes(tree)
            if !filters.isEmpty {
                let m = Self.match(filters, in: tree)
                for u in m.unmatched { warn(L("No entries match “%@”.", u)) }
                shown = shown.filter { n in m.paths.contains { n.path == $0 || n.path.hasPrefix($0 + "/") } }
            }
            if options.bare {
                for n in shown { io.out(n.path + (n.isFolder ? "/" : "")) }
                continue
            }
            if options.technical {
                io.out("Path = \(archive.path)")
                io.out("Type = \(tree.info.formatName)" + (tree.info.filters.isEmpty ? "" : " (" + tree.info.filters.joined(separator: ", ") + ")"))
                if let c = tree.archiveComment, !c.isEmpty { io.out("Comment = \(c)") }
                for n in shown {
                    io.out("")
                    io.out("Path = \(n.path)")
                    io.out("Folder = \(n.isFolder ? "+" : "-")")
                    if !n.isFolder { io.out("Size = \(n.item?.size.map(String.init) ?? "")") }
                    if let p = n.packed { io.out("Packed Size = \(p)") }
                    if let d = n.item?.modified { io.out("Modified = \(dateFormat.string(from: d))") }
                    if let perm = n.item?.permissions { io.out("Permissions = \(String(perm & 0o7777, radix: 8))") }
                    io.out("Encrypted = \(n.item?.isEncrypted == true ? "+" : "-")")
                    if let c = n.crc { io.out("CRC = \(String(format: "%08X", c))") }
                    if let m = n.method { io.out("Method = \(m)") }
                    if let l = n.item?.linkTarget { io.out("Link = \(l)") }
                    if let c = n.comment, !c.isEmpty { io.out("Comment = \(c)") }
                }
                continue
            }
            if targets.count > 1 { say(""); say(archive.lastPathComponent + ":") }
            say("Modified             Size        Packed      Name")
            say(String(repeating: "-", count: 19) + "  " + String(repeating: "-", count: 10) + "  " + String(repeating: "-", count: 10) + "  ----")
            var files = 0, folders = 0
            var size: Int64 = 0, packed: Int64 = 0
            for n in shown {
                let d = n.item?.modified.map { dateFormat.string(from: $0) } ?? String(repeating: " ", count: 19)
                let s = n.isFolder ? "" : (n.item?.size.map(String.init) ?? "")
                let pk = n.packed.map(String.init) ?? ""
                io.out(d + "  " + s.leftPad(10) + "  " + pk.leftPad(10) + "  " + n.path + (n.isFolder ? "/" : ""))
                if n.isFolder { folders += 1 } else { files += 1; size += n.item?.size ?? 0; packed += n.packed ?? 0 }
            }
            say(L("%@, %@, %@ bytes", fileCount(files), folderCount(folders), String(size)))
        }
        return warnings > 0 ? .warning : .ok
    }

    // MARK: extract (G-A2.44, G-A12.13)

    func extractOptions(flat: Bool) -> ExtractOptions {
        var x = ExtractOptions(settings: .defaults)
        x.folderRule = options.folder
        x.flat = flat
        switch options.overwrite {
        case "a": x.conflictRule = .replace; x.folderConflictRule = .merge
        case "s": x.conflictRule = .skip; x.folderConflictRule = .merge
        case "u": x.conflictRule = .replace; x.updateMode = .newer; x.folderConflictRule = .merge
        default: x.conflictRule = .keepBoth; x.folderConflictRule = options.folder == .never ? .merge : .keepBoth
        }
        x.excludeMasks += options.exclude
        x.skipEncrypted = options.skipEncrypted
        x.keepDamaged = options.keepBroken
        x.copyQuarantine = true
        x.keepExpanding = false
        return x
    }

    func outputFolder(for archive: URL) -> URL {
        guard let o = options.output else { return io.currentFolder }
        return resolve(o.replacingOccurrences(of: "*", with: ArchiveNaming.baseName(of: archive)))
    }

    func questions() -> ExtractQuestions {
        var q = ExtractQuestions()
        q.onLimit = { [unowned self] kind in
            if options.yes { return true }
            warn(L("%@ Add -y to allow it.", ArchiveError.limitReached(kind).message))
            return false
        }
        return q
    }

    func extract(_ names: [String], flat: Bool) throws -> ToolExit {
        let urls = try archives(names)
        let targets = options.each ? urls : [urls[0]]
        let patterns = options.each ? [] : Array(names.dropFirst()) + options.include
        if options.toStdout { return try printEntry(names) }
        if options.gui {
            let action: FinderAction = options.output == nil ? .extractSmart : .extractInto
            let target = options.output == nil ? "" : outputFolder(for: targets[0]).path
            return io.handOff(FinderHandoff(action: action, target: target, paths: targets.map(\.path))) ? .ok : guiFailed()
        }
        let extractor = Extractor(staging: staging, trash: io.trash)
        for archive in targets {
            let dest = outputFolder(for: archive)
            var x = extractOptions(flat: flat)
            if !patterns.isEmpty {
                let tree = try withPassword(archive) { try ArchiveListing.load(archive, passwords: $0.map { [$0] } ?? []) }
                let m = Self.match(patterns, in: tree)
                for u in m.unmatched { warn(L("No entries match “%@”.", u)) }
                if m.paths.isEmpty { continue }
                x.only = m.paths
            }
            say(L("Extracting “%@” into %@", archive.lastPathComponent, dest.path))
            let r = try withPassword(archive) { pw -> ExtractResult in
                var x = x
                x.passwords = pw.map { [$0] } ?? []
                return try extractor.extract(archive, into: dest, options: x, cancel: cancel, ask: questions(), progress: progress)
            }
            endProgress()
            for n in r.problems { warn(n.message) }
            if options.detail >= 2 { for c in r.conflicts { say("  \(c.action.rawValue): \(c.path)") } }
            say(L("%@, %@ bytes", itemCount(r.entries), String(r.bytesWritten)))
            if options.deleteSources && r.problems.isEmpty { for part in VolumeSet.allParts(of: archive) { try io.trash(part) } }
        }
        return summary()
    }

    func guiFailed() -> ToolExit {
        fail(L("The app couldn't be reached. Is it in Applications?"))
        return .fatal
    }

    // MARK: test (G-A7.1)

    func test(_ names: [String]) throws -> ToolExit {
        let urls = try archives(names)
        if options.gui { return io.handOff(FinderHandoff(action: .test, target: "", paths: urls.map(\.path))) ? .ok : guiFailed() }
        var failed = 0
        for archive in urls {
            say(L("Testing “%@”", archive.lastPathComponent))
            do {
                let t = try withPassword(archive) { pw in
                    try Inspector.test(archive, passwords: pw.map { [$0] } ?? [], skipEncrypted: options.skipEncrypted, cancel: cancel, progress: progress)
                }
                endProgress()
                for p in t.problems { io.err("  \(p.path): \(p.message)") }
                if t.skippedEncrypted > 0 { warn(L("%d password-protected entries were left out.", t.skippedEncrypted)) }
                if t.unverifiable > 0, options.detail >= 1 { say(t.unverifiable == 1 ? L("  1 entry carries no checksum and can't be verified.") : L("  %d entries carry no checksum and can't be verified.", t.unverifiable)) }
                if !t.isOK { failed += 1; fail(t.problems.count == 1 ? L("“%@” has 1 damaged entry.", archive.lastPathComponent) : L("“%@” has %d damaged entries.", archive.lastPathComponent, t.problems.count)) }
                else { say(t.entries == 1 ? L("  1 entry OK") : L("  %d entries OK", t.entries)) }
            } catch let e as ArchiveError where urls.count > 1 && !e.isCancelled {
                failed += 1; fail(archive.lastPathComponent + ": " + e.message)
            }
        }
        if failed > 0 { return .fatal }
        return summary()
    }

    // MARK: add (G-A11.31, G-A11.34 – G-A11.39, G-A1.47)

    func createOptions(for format: CreateFormat) -> CreateOptions {
        var c = CreateOptions()
        c.format = format
        if let l = options.level { c.level = CompressionLevel.allCases.last { $0.rawValue <= l } ?? .normal }
        c.method = options.method
        if let s = options.solid { c.solid = s }
        if let e = options.encryptNames { c.encryptNames = e }
        if let z = options.zipEncryption { c.zipEncryption = z }
        if let t = options.threads { c.threads = t }
        if let v = options.volume { c.volumeSize = v }
        c.includeMasks = options.include
        c.excludeMasks = options.exclude
        c.pathMode = options.pathMode
        c.storeLinksAsLinks = !options.followLinks
        c.newerThan = options.newer
        c.olderThan = options.older
        return c
    }

    func add(_ names: [String]) throws -> ToolExit {
        var names = names
        var target: URL?
        if !options.toStdout {
            guard !names.isEmpty else { throw UsageError(message: L("Name the archive to write. See “%@ help”.", name)) }
            target = resolve(names.removeFirst())
        }
        var inputs: [URL] = []
        for n in names { if n.hasPrefix("@") { inputs += try listFile(String(n.dropFirst())).map(resolve) } else { inputs.append(resolve(n)) } }
        let work = FileManager.default.temporaryDirectory.appendingPathComponent(StableIDs.stagingPrefix + "cli-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: work) }
        if let stdinName = options.fromStdin {
            try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
            let file = work.appendingPathComponent(stdinName ?? "stdin")
            try io.readStdin().write(to: file)
            inputs = [file]
        }
        guard !inputs.isEmpty else { throw UsageError(message: L("Name the files to add.")) }
        let missing = inputs.filter { !FileManager.default.fileExists(atPath: $0.path) && !ArchiveNaming.isSymlink($0) }
        for m in missing { warn(L("“%@” doesn't exist.", m.path)) }
        inputs.removeAll { missing.contains($0) }
        if inputs.isEmpty { fail(L("There are no items to compress.")); return .fatal }
        guard let format = options.format ?? target.flatMap({ CreateFormat.from(fileName: $0.lastPathComponent) }) else {
            throw UsageError(message: L("Can't tell the format from “%@”: add -t (%@).", target?.lastPathComponent ?? "", Self.formatNames))
        }
        if options.gui {
            return io.handOff(FinderHandoff(action: .compressDialog, target: target?.deletingLastPathComponent().path ?? "", paths: inputs.map(\.path))) ? .ok : guiFailed()
        }
        var c = createOptions(for: format)
        if let t = target, FileManager.default.fileExists(atPath: t.path) { c.update = options.update }
        if options.password != nil {
            guard format.canEncrypt else { throw UsageError(message: L("%@ can't have a password: use zip or 7z.", format.displayName)) }
            c.password = password(for: target ?? inputs[0])
            if c.password == nil { throw ArchiveError.other(L("No password was given.")) }
        }
        let out = target ?? work.appendingPathComponent("out." + format.fileExtension)
        if target == nil { try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true) }
        let r = try Creator(staging: staging, trash: io.trash).create(from: inputs, at: out, options: c, cancel: cancel,
                                                                        onUnreadable: { [unowned self] path, why in warn(path + ": " + why); return .skip },
                                                                        progress: progress)
        endProgress()
        for n in r.notes { say(n) }
        if let f = options.commentFile {
            guard r.format == .zip else { throw UsageError(message: L("Only ZIP archives keep a comment from -z.")) }
            let text = (try? String(contentsOf: resolve(f), encoding: .utf8)) ?? ""
            try ZipComment.set(text, in: r.archive)
        }
        if options.testAfter {
            let t = try Inspector.test(r.archive, passwords: c.password.map { [$0] } ?? [], cancel: cancel)
            if !t.isOK { fail(L("The new archive didn't pass its test.")); return .fatal }
        }
        if options.toStdout {
            guard let h = try? FileHandle(forReadingFrom: r.archive) else { return .fatal }
            while let d = try? h.read(upToCount: 1 << 20), !d.isEmpty { io.outData(d) }
            return warnings > 0 ? .warning : .ok
        }
        say(r.entries == 1 ? L("Wrote “%@”: 1 entry, %@ bytes", r.archive.lastPathComponent, String(r.archiveBytes)) : L("Wrote “%@”: %d entries, %@ bytes", r.archive.lastPathComponent, r.entries, String(r.archiveBytes)))
        if options.deleteSources && r.skipped.isEmpty { for i in inputs { try io.trash(i) } }
        return summary()
    }

    // MARK: delete and rename (G-A11.31)

    func edit(_ names: [String], rename: Bool) throws -> ToolExit {
        guard names.count >= 2 else { throw UsageError(message: rename ? L("Give the archive, then old and new names in pairs.") : L("Give the archive, then the entries to delete.")) }
        let archive = resolve(names[0])
        let rest = Array(names.dropFirst())
        let tree = try withPassword(archive) { try ArchiveListing.load(archive, passwords: $0.map { [$0] } ?? []) }
        var changes: [EditChange] = []
        if rename {
            guard rest.count % 2 == 0 else { throw UsageError(message: L("Give old and new names in pairs.")) }
            for i in stride(from: 0, to: rest.count, by: 2) {
                guard tree.node(at: rest[i]) != nil else { warn(L("No entries match “%@”.", rest[i])); continue }
                changes.append(.rename(rest[i], to: rest[i + 1]))
            }
        } else {
            let m = Self.match(rest, in: tree)
            for u in m.unmatched { warn(L("No entries match “%@”.", u)) }
            changes = m.paths.map { .delete($0) }
        }
        guard !changes.isEmpty else { fail(L("Nothing to change.")); return .warning }
        let r = try withPassword(archive) { pw in
            try Creator(staging: staging, trash: io.trash).edit(ArchiveEdit(changes), archive: archive, password: pw, cancel: cancel, progress: progress)
        }
        endProgress()
        _ = r
        say(changes.count == 1 ? (rename ? L("Renamed 1 entry") : L("Deleted 1 entry")) : (rename ? L("Renamed %d entries", changes.count) : L("Deleted %d entries", changes.count)))
        return summary()
    }

    // MARK: info

    func info(_ names: [String]) throws -> ToolExit {
        for archive in try archives(names) {
            let tree = try withPassword(archive) { try ArchiveListing.load(archive, passwords: $0.map { [$0] } ?? []) }
            let all = Self.nodes(tree)
            let files = all.filter { !$0.isFolder }
            io.out("Path = \(archive.path)")
            io.out("Type = \(tree.info.formatName)")
            if !tree.info.filters.isEmpty { io.out("Compression = \(tree.info.filters.joined(separator: ", "))") }
            io.out("Archive Size = \(VolumeSet.totalSize(of: archive))")
            let parts = VolumeSet.allParts(of: archive)
            if parts.count > 1 { io.out("Parts = \(parts.count)") }
            io.out("Files = \(files.count)")
            io.out("Folders = \(all.count - files.count)")
            io.out("Size = \(files.reduce(Int64(0)) { $0 + ($1.item?.size ?? 0) })")
            io.out("Encrypted = \(tree.info.hasEncryptedEntries || files.contains { $0.item?.isEncrypted == true } ? "+" : "-")")
            if let c = tree.archiveComment, !c.isEmpty { io.out("Comment = \(c)") }
            for w in tree.warnings { warn(w) }
            if names.count > 1 { io.out("") }
        }
        return warnings > 0 ? .warning : .ok
    }

    // MARK: convert (G-A12.1)

    func convert(_ names: [String]) throws -> ToolExit {
        let urls = try archives(names)
        guard let format = options.format else { throw UsageError(message: L("Choose the new format with -t (%@).", Self.formatNames)) }
        if options.gui { return io.handOff(FinderHandoff(action: .convert, argument: format.rawValue, target: "", paths: urls.map(\.path))) ? .ok : guiFailed() }
        var o = ConvertOptions(target: createOptions(for: format))
        o.outputFolder = options.output.map(resolve)
        o.trashSource = options.deleteSources
        switch options.convertPassword {
        case "none": o.password = .remove
        case "ask":
            guard let p = io.readPassword(L("New password: ")), !p.isEmpty else { throw ArchiveError.other(L("No password was given.")) }
            guard io.readPassword(L("Again: ")) == p else { throw ArchiveError.other(L("The passwords don't match.")) }
            o.password = .new(p)
        default: o.password = .keep
        }
        let converter = Converter(staging: staging, trash: io.trash)
        var failed = 0
        for archive in urls {
            do {
                let r = try withPassword(archive) { pw in
                    try converter.convert(archive, options: o, password: pw, cancel: cancel, ask: questions(), progress: progress)
                }
                endProgress()
                for n in r.notes { say("  " + n) }
                say(L("“%@” → “%@” (%@ → %@ bytes)", archive.lastPathComponent, r.output.lastPathComponent, String(r.sourceBytes), String(r.outputBytes)))
            } catch let e as ArchiveError where urls.count > 1 && !e.isCancelled {
                failed += 1; fail(archive.lastPathComponent + ": " + e.message)
            }
        }
        return failed > 0 ? .fatal : summary()
    }

    // MARK: print (G-A2.44 "print an entry to stdout")

    func printEntry(_ names: [String]) throws -> ToolExit {
        let urls = try archives(names)
        let archive = urls[0]
        let wanted = Array(names.dropFirst())
        return try withPassword(archive) { pw -> ToolExit in
            let r = try LAReader(url: archive, passwords: pw.map { [$0] } ?? [])
            let buf = UnsafeMutableRawPointer.allocate(byteCount: 1 << 16, alignment: 16)
            defer { buf.deallocate() }
            var printed = 0
            while let e = try r.next() {
                let item = ArchiveItem(entry: e, rawName: r.isSingleFile ? ArchiveNaming.rawContentName(of: archive) : nil)
                let take = r.isSingleFile || wanted.contains { item.path == $0 || NameMask.matches(item.path, masks: [$0]) }
                guard take, item.kind == .file else { r.skipData(); continue }
                while true {
                    let n = r.readData(buf, 1 << 16)
                    if n < 0 { throw ArchiveError.damaged(name: archive.lastPathComponent, detail: item.path) }
                    if n == 0 { break }
                    io.outData(Data(bytes: buf, count: n))
                }
                printed += 1
                if r.isSingleFile { break }
            }
            if printed == 0 {
                if wanted.isEmpty { throw UsageError(message: L("Name the entry to print.")) }
                for w in wanted { warn(L("No entries match “%@”.", w)) }
                return .warning
            }
            return .ok
        }
    }

    // MARK: open

    func open(_ names: [String]) throws -> ToolExit {
        let urls = try archives(names)
        return io.openInApp(urls) ? .ok : guiFailed()
    }

    // MARK: Help (G-A10.40)

    var usageLine: String { L("Usage: %@ <command> [options] <archive> [names…]   (“%@ help” for more)", name, name) }

    public var helpText: String {
        """
        \(usageLine)

        Commands
          l, list      list the contents (names after the archive filter the list)
          x, extract   extract with folders            e   extract into one folder, without folders
          t, test      test archives                   i, info   facts about archives
          a, add       compress files into an archive (adds to it when it exists)
          d, delete    delete entries                  rn, rename   rename: old new [old new …]
          c, convert   convert archives to the format given with -t
          p, print     write an entry to standard output
          open         open archives in the app        help, version

        Options
          -o FOLDER    output folder; * stands for the archive's name (default: the current folder)
          -p[PASSWORD] password; -p alone asks for it (safer: a password typed on the command line can be seen
                       by other programs on this Mac)
          -t FORMAT    \(Self.formatNames)
          -mx N        level 0 (store) to 9 (ultra)      -m METHOD  \(CreateMethod.allCases.map(\.rawValue).joined(separator: ", "))
          -ms on|off   7z solid                          -mhe on|off  7z: encrypt names too (default on)
          -mem aes256|zipcrypto  ZIP encryption (default aes256)
          -mmt N       threads (0: automatic)            -v SIZE   split into parts (100m, 4g …)
          -x MASK      leave out (-x@FILE: masks from a file)   -i MASK  only these
          -spf         store full paths                  -np       store no paths
          @FILE        names to add, one per line
          -newer DATE  only files changed after it    -older DATE  only files changed before it
          -u MODE      adding to an existing archive: add (default), update, freshen, skip, sync
          -ao MODE     when a file exists on extracting: r keep both (default), a replace (old file to the
                       Trash), s skip, u replace if newer
          -f MODE      folder for the contents: never (default), smart, always
          -each        every name is an archive (extract or list many at once)
          -sdel        move the sources to the Trash when done without problems
          -test        test the new archive          -z FILE   ZIP comment from a file
          -cp MODE     convert: keep (default), none or ask for a new password
          -skip-encrypted  leave out password-protected entries     -keep-broken  keep damaged files
          -L           store the files links point to   -y   allow what would otherwise stop (safety limits)
          -so          write to standard output      -si[NAME]  read the file to compress from standard input
          -q quiet     -bb N  detail 0 to 3          -bd  no progress    -slt  technical list
          -ba          bare names                    -utc  times in UTC  -log FILE  write a log
          -low         low priority                  -gui  run in the app with its windows
          -ignore-defaults  leave out \(Self.environmentKey(for: name)) and the options file

        Defaults
          Options in \(Self.environmentKey(for: name)) and in ~/.config/\(name)/options come before the ones typed.
          The app's settings are not used.

        Result codes
          0 no error   1 warnings (names that matched nothing, files left out, damaged entries kept)
          2 error      7 bad command line   8 not enough memory (allowed with -y)   255 stopped
        """
    }
}

extension String {
    func leftPad(_ n: Int) -> String { count >= n ? self : String(repeating: " ", count: n - count) + self }
}

extension ArchiveError {
    var isCancelled: Bool { if case .cancelled = self { return true }; return false }
    /// A password is missing or didn't work: worth asking.
    public var isPasswordProblem: Bool {
        switch self {
        case .passwordRequired, .wrongPassword: return true
        default: return false
        }
    }
}
