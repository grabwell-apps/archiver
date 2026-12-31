import Foundation
import ArchiverCore
import ArchiverShared

// The command-line tool. All the work is in ArchiverCore's CommandLineTool; this file connects it to the terminal.

/// The real path of this program, through any link (an install link in /usr/local/bin points into the app).
func executablePath() -> URL {
    var size: UInt32 = 0
    _ = _NSGetExecutablePath(nil, &size)
    var buf = [CChar](repeating: 0, count: Int(size) + 1)
    _ = _NSGetExecutablePath(&buf, &size)
    var real = [CChar](repeating: 0, count: Int(PATH_MAX) + 1)
    let raw = buf.withUnsafeBufferPointer { String(cString: $0.baseAddress!) }
    guard realpath(raw, &real) != nil else { return URL(fileURLWithPath: raw) }
    return URL(fileURLWithPath: real.withUnsafeBufferPointer { String(cString: $0.baseAddress!) })
}

/// The app this tool belongs to: …/Name.app/Contents/MacOS/tool.
let exe = executablePath()
let appURL: URL? = {
    let app = exe.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    return app.pathExtension == "app" ? app : nil
}()
if let appURL, let b = Bundle(url: appURL) { AppIdentity.bundle = b }

let name = (CommandLine.arguments.first.map { ($0 as NSString).lastPathComponent }).flatMap { $0.isEmpty ? nil : $0 } ?? "archiver"
let stderrHandle = FileHandle.standardError

func runOpen(_ args: [String]) -> Bool {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/open")
    p.arguments = args
    do { try p.run(); p.waitUntilExit(); return p.terminationStatus == 0 } catch { return false }
}

let io = CommandLineTool.IO(
    out: { print($0) },
    err: { s in
        let line = s.hasPrefix("\r") ? s : s + "\n"
        stderrHandle.write(Data(line.utf8))
    },
    outData: { FileHandle.standardOutput.write($0) },
    readStdin: { FileHandle.standardInput.readDataToEndOfFile() },
    readPassword: { prompt in
        var buf = [CChar](repeating: 0, count: 1024)
        guard let r = readpassphrase(prompt, &buf, buf.count, RPP_REQUIRE_TTY) else { return nil }
        let s = String(cString: r)
        buf.withUnsafeMutableBufferPointer { _ = memset_s($0.baseAddress, $0.count, 0, $0.count) }
        return s
    },
    interactive: isatty(STDIN_FILENO) == 1,
    progressTTY: isatty(STDERR_FILENO) == 1,
    openInApp: { urls in
        guard let appURL else { return false }
        return runOpen(["-a", appURL.path] + urls.map(\.path))
    },
    handOff: { h in
        // The same route as the Finder extension: a hand-off file named by a UUID, then the app's link.
        guard appURL != nil else { return false }
        let id = UUID().uuidString
        let folder = SharedFolders.finder(bundleID: AppIdentity.bundleID).appendingPathComponent(SharedFolders.handoffFolder, isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try h.encoded().write(to: folder.appendingPathComponent(id + ".json"), options: .atomic)
        } catch { return false }
        return runOpen(["\(AppIdentity.urlScheme)://finder?list=\(id)"])
    },
    currentFolder: URL(fileURLWithPath: FileManager.default.currentDirectoryPath),
    trash: { url in try FileManager.default.trashItem(at: url, resultingItemURL: nil) }
)

let staging = StagingRegistry(folder: StableIDs.supportFolder().appendingPathComponent("cli", isDirectory: true))
let home = FileManager.default.homeDirectoryForCurrentUser
let tool = CommandLineTool(name: name, io: io, staging: staging, environment: ProcessInfo.processInfo.environment,
                           defaultsFile: home.appendingPathComponent(".config/\(name)/options"))
tool.schedules = ScheduleStore(folder: StableIDs.supportFolder())
tool.logs = LogStore(folder: StableIDs.supportFolder().appendingPathComponent("Logs", isDirectory: true), level: .everything)
tool.removeAgent = { task in
    try? FileManager.default.removeItem(at: ScheduleAgent.folder().appendingPathComponent(task.label() + ".plist"))
}

// Ctrl-C stops the job cleanly: partial files are removed and the result code is 255.
signal(SIGINT, SIG_IGN)
let sigint = DispatchSource.makeSignalSource(signal: SIGINT, queue: .global())
sigint.setEventHandler { tool.cancel.cancel() }
sigint.resume()

exit(tool.run(Array(CommandLine.arguments.dropFirst())))
