import AppKit
import FinderSync
import UniformTypeIdentifiers
import UserNotifications
import ArchiverCore

/// A question shown as an alert. `buttons[0]` is the default button; the answer is the index of the button chosen.
struct Question: Equatable {
    var title: String
    var text: String
    var buttons: [String]
    var warning = false
}

/// What a web request brought back: the data, a refusal from the server (with its status), or no answer at all.
enum FetchReply: Equatable {
    case data(Data)
    case refused(status: Int)
    case unreachable
}

/// The password prompt for opening, listing, extracting or testing (G-A5.11, G-A5.12, G-A13.6).
struct PasswordQuestion: Equatable {
    var archiveName: String
    /// A password was already tried and didn't work.
    var retry = false
    /// The format tells a wrong password at once (ZIP, RAR5); otherwise a failure may also be damage (7z, RAR 3/4).
    var quick = true
    /// "Save to saved passwords" is offered (off when an administrator forbids it, G-A5.25).
    var canSave = true
    var showPassword = false
}

struct PasswordAnswer: Equatable {
    var password: String
    /// "Use for other archives": kept in memory until the job queue empties (G-A5.13).
    var applyToAll = false
    /// "Save to saved passwords" (G-A5.14).
    var save = false
    var showPassword = false
}

/// Everything the app does that reaches outside its own windows and files: opening links and System Settings,
/// showing items in Finder, the Trash, alerts and panels, relaunching. The app uses `LiveGateway`; the self-test
/// swaps in `RecordingGateway`, which only records, so a self-test never touches the Mac.
protocol SystemGateway: AnyObject {
    func open(_ url: URL)
    func reveal(_ urls: [URL])
    func trash(_ url: URL) throws
    func ask(_ q: Question) -> Int
    func askPassword(_ q: PasswordQuestion) -> PasswordAnswer?
    /// A folder to extract into when the archive's own folder can't be used.
    func chooseFolder(message: String) -> URL?
    /// Files (and folders) to use; prompt names the panel's button ("Add"), nil = the standard "Open".
    func chooseFiles(message: String, folders: Bool, prompt: String?) -> [URL]
    /// Copies the app to /Applications and starts the copy; false when that failed.
    func moveToApplications(_ app: URL) -> Bool
    /// Opens a file or folder with its default app (G-A2.33 "Open the extracted item").
    func openItem(_ url: URL)
    /// The Replace window (G-A2.24): answer and "apply to all".
    func askConflict(_ q: ConflictQuestion) -> (ConflictAnswer, Bool)
    /// The name-encoding question (G-A10.34): a menu of code pages with a live preview; nil = stop.
    func askEncoding(archiveName: String, guess: NameEncoding.Guess, preview: @escaping (NameEncoding.Candidate) -> [String]) -> NameEncoding.Candidate?
    /// Makes this app the default for archive types (G-A11.4). Returns false when macOS refused.
    func makeDefaultForArchives() -> Bool
    /// The Finder extension is switched on (true), off (false) or can't be told (nil) (G-A8.1).
    func finderExtensionEnabled() -> Bool?
    /// System Settings' page for switching extensions on and off.
    func showExtensionSettings()
    /// The app that opens a type now (G-A8.22); nil when none.
    func defaultApp(forType id: String) -> URL?
    /// Apps that can open a type.
    func apps(forType id: String) -> [URL]
    /// Makes `app` the default for each type; returns the types macOS refused.
    func setDefaultApp(_ app: URL, forTypes ids: [String]) -> [String]
    /// This app's own location.
    var appURL: URL { get }
    /// Downloads a small file (the releases feed); nil on any failure. Calls back on the main thread.
    func fetch(_ url: URL, done: @escaping (FetchReply) -> Void)
    /// Changes each time anything is copied (collect mode, G-A1.9).
    func pasteboardChangeCount() -> Int
    /// Shows or hides the Dock icon (G-A9.18).
    func showDockIcon(_ shown: Bool)
    /// Runs the after-job command (G-A12.5) without waiting for it.
    func runAfter(_ command: AfterJobCommand, items: [URL])
    /// Links the command-line tool into /usr/local/bin, asking for an administrator when that folder needs one
    /// (G-A11.31). Returns nil when done, or what went wrong.
    func installCommandLineTool(from tool: URL, as name: String) -> String?
    /// Scheduled tasks (G-A12.4): writes ~/Library/LaunchAgents/<label>.plist and loads it. Nil when done.
    func installAgent(label: String, plist: Data) -> String?
    /// Unloads and deletes a scheduled task's file.
    func removeAgent(label: String)
    /// The installed task file for a label, if any (to see whether it's current).
    func agentPlist(label: String) -> Data?
    /// Labels of installed task files that start with `prefix`.
    func agentLabels(prefix: String) -> [String]
    /// A question with "Don't ask again" (G-A10.36): the answer and whether the box was ticked.
    func askRemembering(_ q: Question) -> (Int, Bool)
    /// The finished or failed sound (G-A10.14).
    func playSound(failed: Bool)
    /// A Notification Center banner; clicking it shows `reveal` in Finder (G-A10.13).
    func notify(title: String, body: String, reveal: URL?)
    /// Whether macOS has this app's notifications turned off (System Settings › Notifications); answered on the main thread.
    func notificationsBlocked(_ done: @escaping (Bool) -> Void)
    /// The countdown before a power action, with Do It Now and Cancel (G-A13.24). True: go ahead.
    func countdown(_ action: PowerAction, seconds: Int) -> Bool
    /// Sleep, restart or shut down the Mac (G-A10.15).
    func perform(_ action: PowerAction)
    /// A new mail message with these files attached, in the default mail app (G-A1.57).
    func mail(_ files: [URL])
    /// A password for a new archive, typed twice; nil = cancelled.
    func askNewPassword(archiveName: String) -> String?
    /// Opens files with a chosen app (G-A4.9, G-A9.23).
    func openWith(_ urls: [URL], app: String)
    /// Shows two files in a compare tool (G-A4.28): the chosen app, or FileMerge when the developer tools are
    /// installed. False when there is none.
    func compare(_ a: URL, _ b: URL, app: String) -> Bool
    func copyText(_ s: String)
    /// A one-line answer (rename, new folder, select by name, go to folder); nil = cancelled (G-A13.11).
    /// One line of text; nil = cancelled. baseName selects the name without its extension, as Finder does.
    func askText(title: String, text: String, value: String, baseName: Bool) -> String?
    /// The print panel for a text, picture or PDF file (G-A4.7).
    func printFile(_ url: URL)
    /// Adding an item whose name is already in that folder of the archive (G-A1.40): Replace, Keep Both, Skip or
    /// Stop, and "apply to all".
    func askAddClash(name: String, existingSize: Int64?, existingDate: Date?, incoming: URL, isFolder: Bool) -> (ConflictAnswer, Bool)
    /// Files on the clipboard for pasting into Finder (G-A4.27).
    func copyFiles(_ urls: [URL])
    /// Files on the clipboard (copied in Finder) to paste into an archive.
    func pastedFiles() -> [URL]
    /// Text on the clipboard (Checksums: compare with a pasted value).
    func pastedText() -> String?
    /// Several lines of text with "Load from File…" (archive comments, G-A4.24, G-A12.8); nil = cancelled.
    func askLongText(title: String, text: String, value: String) -> String?
    /// Two one-line answers (Replace Text in Names: find and replace); nil = cancelled.
    func askPair(title: String, text: String, labels: (String, String), values: (String, String)) -> (String, String)?
    /// Where to save a copy (Save a Copy, G-A4.25); nil = cancelled.
    func chooseSaveLocation(name: String, message: String) -> URL?
}

extension SystemGateway {
    func chooseFiles(message: String, folders: Bool) -> [URL] { chooseFiles(message: message, folders: folders, prompt: nil) }
    func askText(title: String, text: String, value: String) -> String? { askText(title: title, text: text, value: value, baseName: false) }
    /// The plain prompt: a password, or nil when cancelled.
    func askPassword(archiveName: String, retry: Bool) -> String? {
        askPassword(PasswordQuestion(archiveName: archiveName, retry: retry, quick: true, canSave: false))?.password
    }
}

/// The real one. Alerts and panels always run on the main thread, even when a job asks from its worker thread.
final class LiveGateway: SystemGateway {
    func open(_ url: URL) { onMain { _ = NSWorkspace.shared.open(url) } }

    func reveal(_ urls: [URL]) { onMain { NSWorkspace.shared.activateFileViewerSelecting(urls) } }

    func trash(_ url: URL) throws { try FileManager.default.trashItem(at: url, resultingItemURL: nil) }

    /// Escape means Cancel (or Stop) wherever that button sits; with neither, the last button. Escape never lands
    /// on a risky button: when Cancel comes first it already answers Return (the safe default), and the other button
    /// of such a warning is shown as destructive.
    static func setEscape(_ a: NSAlert, _ q: Question) {
        let cancel = q.buttons.firstIndex { $0 == L("Cancel") || $0 == L("Stop") }
        guard q.buttons.count > 1 else { return }
        for (i, b) in a.buttons.enumerated() where i > 0 && b.keyEquivalent == "\u{1b}" { b.keyEquivalent = "" }
        switch cancel {
        case 0?: if q.warning, q.buttons.count == 2 { a.buttons[1].hasDestructiveAction = true }
        case let i?: a.buttons[i].keyEquivalent = "\u{1b}"
        case nil: a.buttons[q.buttons.count - 1].keyEquivalent = "\u{1b}"
        }
    }

    func ask(_ q: Question) -> Int {
        onMain {
            let a = NSAlert()
            a.messageText = q.title
            a.informativeText = q.text
            a.alertStyle = q.warning ? .warning : .informational
            for b in q.buttons { a.addButton(withTitle: b) }
            Self.setEscape(a, q)
            NSApp.activate(ignoringOtherApps: true)
            let r = a.runModal().rawValue - NSApplication.ModalResponse.alertFirstButtonReturn.rawValue
            return max(0, r)
        }
    }

    func askPassword(_ q: PasswordQuestion) -> PasswordAnswer? {
        onMain {
            let a = NSAlert()
            a.messageText = q.retry ? L("Wrong password. Try again?") : L("Enter the password for “%@”", q.archiveName)
            a.informativeText = q.retry ? PasswordRules.retryText(archiveName: q.archiveName, quick: q.quick)
                                        : L("This archive is protected by a password.")
            a.addButton(withTitle: L("OK"))
            a.addButton(withTitle: L("Cancel"))
            let width: CGFloat = 300
            let hidden = NSSecureTextField(frame: NSRect(x: 0, y: 0, width: width, height: 24))
            let shown = NSTextField(frame: NSRect(x: 0, y: 0, width: width, height: 24))
            let show = NSButton(checkboxWithTitle: L("Show password"), target: nil, action: nil)
            let all = NSButton(checkboxWithTitle: L("Use for other archives until the jobs finish"), target: nil, action: nil)
            let save = NSButton(checkboxWithTitle: L("Save to saved passwords"), target: nil, action: nil)
            show.state = q.showPassword ? .on : .off
            hidden.isHidden = q.showPassword
            shown.isHidden = !q.showPassword
            let toggler = PasswordShowToggle(hidden: hidden, shown: shown)
            show.target = toggler
            show.action = #selector(PasswordShowToggle.toggle(_:))
            let stack = NSStackView(views: [hidden, shown, show, all] + (q.canSave ? [save] : []))
            stack.orientation = .vertical
            stack.alignment = .leading
            stack.spacing = 6
            stack.frame = NSRect(x: 0, y: 0, width: width, height: q.canSave ? 112 : 86)
            for f in [hidden, shown] { f.widthAnchor.constraint(equalToConstant: width).isActive = true }
            a.accessoryView = stack
            a.window.initialFirstResponder = q.showPassword ? shown : hidden
            NSApp.activate(ignoringOtherApps: true)
            let ok = withExtendedLifetime(toggler) { a.runModal() == .alertFirstButtonReturn }
            guard ok else { return nil }
            return PasswordAnswer(password: show.state == .on ? shown.stringValue : hidden.stringValue,
                                  applyToAll: all.state == .on, save: q.canSave && save.state == .on,
                                  showPassword: show.state == .on)
        }
    }

    func chooseFolder(message: String) -> URL? {
        onMain {
            let p = NSOpenPanel()
            p.message = message
            p.canChooseDirectories = true
            p.canChooseFiles = false
            p.canCreateDirectories = true
            p.prompt = L("Choose")
            NSApp.activate(ignoringOtherApps: true)
            return p.runModal() == .OK ? p.url : nil
        }
    }

    func chooseFiles(message: String, folders: Bool, prompt: String?) -> [URL] {
        onMain {
            let p = NSOpenPanel()
            p.message = message
            p.prompt = prompt ?? L("Choose")
            p.canChooseDirectories = folders
            p.allowsMultipleSelection = true
            p.treatsFilePackagesAsDirectories = false
            NSApp.activate(ignoringOtherApps: true)
            return p.runModal() == .OK ? p.urls : []
        }
    }

    func moveToApplications(_ app: URL) -> Bool {
        let target = URL(fileURLWithPath: "/Applications").appendingPathComponent(app.lastPathComponent)
        let fm = FileManager.default
        do {
            if fm.fileExists(atPath: target.path) { try fm.trashItem(at: target, resultingItemURL: nil) }
            try fm.copyItem(at: app, to: target)
        } catch { return false }
        let config = NSWorkspace.OpenConfiguration()
        config.createsNewApplicationInstance = true
        NSWorkspace.shared.openApplication(at: target, configuration: config) { _, _ in
            DispatchQueue.main.async { NSApp.terminate(nil) }
        }
        return true
    }

    func openItem(_ url: URL) { onMain { _ = NSWorkspace.shared.open(url) } }

    func askConflict(_ q: ConflictQuestion) -> (ConflictAnswer, Bool) {
        onMain {
            let a = NSAlert()
            let name = q.existing.lastPathComponent
            a.messageText = q.isFolder ? L("A folder named “%@” already exists", name) : L("An item named “%@” already exists", name)
            a.informativeText = q.isFolder ? L("Merge puts the new items into the existing folder; files inside follow your file rule.")
                                           : L("Replacing moves the existing item to the Trash.")
            a.alertStyle = .warning
            let answers: [ConflictAnswer] = q.isFolder ? [.merge, .keepBoth, .replace, .skip, .stop] : [.replace, .keepBoth, .skip, .stop]
            for x in answers { a.addButton(withTitle: ConflictPrompt.title(x)) }
            a.buttons.last?.keyEquivalent = "\u{1b}"
            a.accessoryView = ConflictPrompt.comparison(existing: q.existing, incoming: q.incoming)
            a.showsSuppressionButton = true
            a.suppressionButton?.title = L("Apply to all")
            NSApp.activate(ignoringOtherApps: true)
            let i = a.runModal().rawValue - NSApplication.ModalResponse.alertFirstButtonReturn.rawValue
            let answer = answers[max(0, min(answers.count - 1, i))]
            return (answer, a.suppressionButton?.state == .on)
        }
    }

    func askEncoding(archiveName: String, guess: NameEncoding.Guess, preview: @escaping (NameEncoding.Candidate) -> [String]) -> NameEncoding.Candidate? {
        onMain {
            let a = NSAlert()
            a.messageText = L("The name encoding of “%@” couldn't be determined", archiveName)
            a.informativeText = L("Choose the encoding that makes the names below readable.")
            a.addButton(withTitle: L("Extract"))
            a.addButton(withTitle: L("Stop"))
            let view = EncodingPicker(guess: guess, preview: preview)
            a.accessoryView = view
            NSApp.activate(ignoringOtherApps: true)
            return a.runModal() == .alertFirstButtonReturn ? view.selected : nil
        }
    }

    func finderExtensionEnabled() -> Bool? {
        guard Bundle.main.bundleURL.pathExtension == "app" else { return nil }
        return onMain { FIFinderSyncController.isExtensionEnabled }
    }

    func showExtensionSettings() { onMain { FIFinderSyncController.showExtensionManagementInterface() } }

    func defaultApp(forType id: String) -> URL? {
        UTType(id).flatMap { NSWorkspace.shared.urlForApplication(toOpen: $0) }
    }

    func apps(forType id: String) -> [URL] {
        UTType(id).map { NSWorkspace.shared.urlsForApplications(toOpen: $0) } ?? []
    }

    var appURL: URL { Bundle.main.bundleURL }

    func fetch(_ url: URL, done: @escaping (FetchReply) -> Void) {
        var r = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
        r.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        r.setValue("Archiver-UpdateCheck", forHTTPHeaderField: "User-Agent")
        URLSession.shared.dataTask(with: r) { data, resp, _ in
            let reply: FetchReply
            if let h = resp as? HTTPURLResponse {
                reply = (200..<300).contains(h.statusCode) ? .data(data ?? Data()) : .refused(status: h.statusCode)
            } else { reply = .unreachable }
            DispatchQueue.main.async { done(reply) }
        }.resume()
    }

    func pasteboardChangeCount() -> Int { onMain { NSPasteboard.general.changeCount } }

    func showDockIcon(_ shown: Bool) {
        onMain {
            let want: NSApplication.ActivationPolicy = shown ? .regular : .accessory
            if NSApp.activationPolicy() != want { NSApp.setActivationPolicy(want) }
        }
    }

    func runAfter(_ command: AfterJobCommand, items: [URL]) {
        let (program, args) = command.invocation(items: items)
        let p = Process()
        p.executableURL = URL(fileURLWithPath: program)
        p.arguments = args
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        p.currentDirectoryURL = items.first?.deletingLastPathComponent()
        try? p.run()
    }

    func installAgent(label: String, plist: Data) -> String? {
        let file = ScheduleAgent.folder().appendingPathComponent(label + ".plist")
        do {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            _ = launchctl(["bootout", "gui/\(getuid())/\(label)"])
            try plist.write(to: file, options: .atomic)
        } catch { return error.localizedDescription }
        return launchctl(["bootstrap", "gui/\(getuid())", file.path]) ? nil : L("macOS didn't accept the task.")
    }

    func removeAgent(label: String) {
        _ = launchctl(["bootout", "gui/\(getuid())/\(label)"])
        try? FileManager.default.removeItem(at: ScheduleAgent.folder().appendingPathComponent(label + ".plist"))
    }

    func agentPlist(label: String) -> Data? { try? Data(contentsOf: ScheduleAgent.folder().appendingPathComponent(label + ".plist")) }

    func agentLabels(prefix: String) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: ScheduleAgent.folder().path)) ?? [])
            .filter { $0.hasPrefix(prefix) && $0.hasSuffix(".plist") }.map { String($0.dropLast(6)) }
    }

    private func launchctl(_ args: [String]) -> Bool {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        p.arguments = args
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        do { try p.run(); p.waitUntilExit(); return p.terminationStatus == 0 } catch { return false }
    }

    func installCommandLineTool(from tool: URL, as name: String) -> String? {
        let link = "/usr/local/bin/" + name
        let fm = FileManager.default
        if fm.isWritableFile(atPath: "/usr/local/bin") {
            try? fm.removeItem(atPath: link)
            do { try fm.createSymbolicLink(atPath: link, withDestinationPath: tool.path); return nil }
            catch { return error.localizedDescription }
        }
        // macOS asks for an administrator's name and password itself; nothing is passed on the command line.
        func quoted(_ s: String) -> String { "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'" }
        let shell = "mkdir -p /usr/local/bin && ln -sf \(quoted(tool.path)) \(quoted(link))"
        let script = "do shell script \"" + shell.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\" with administrator privileges"
        var err: NSDictionary?
        NSAppleScript(source: script)?.executeAndReturnError(&err)
        if let err { return (err[NSAppleScript.errorMessage] as? String) ?? L("It wasn't installed.") }
        return nil
    }

    func setDefaultApp(_ app: URL, forTypes ids: [String]) -> [String] {
        var failed: [String] = []
        let lock = NSLock()
        let group = DispatchGroup()
        for id in ids {
            guard let t = UTType(id) else { failed.append(id); continue }
            group.enter()
            NSWorkspace.shared.setDefaultApplication(at: app, toOpen: t) { err in
                if err != nil { lock.lock(); failed.append(id); lock.unlock() }
                group.leave()
            }
        }
        if group.wait(timeout: .now() + 15) == .timedOut { return ids }
        return failed
    }

    func makeDefaultForArchives() -> Bool {
        let app = Bundle.main.bundleURL
        let types = DefaultApp.types
        var ok = true
        let group = DispatchGroup()
        for t in types {
            group.enter()
            NSWorkspace.shared.setDefaultApplication(at: app, toOpen: t) { err in
                if err != nil { ok = false }
                group.leave()
            }
        }
        _ = group.wait(timeout: .now() + 10)
        return ok
    }

    func askRemembering(_ q: Question) -> (Int, Bool) {
        onMain {
            let a = NSAlert()
            a.messageText = q.title
            a.informativeText = q.text
            a.alertStyle = q.warning ? .warning : .informational
            for b in q.buttons { a.addButton(withTitle: b) }
            Self.setEscape(a, q)
            a.showsSuppressionButton = true
            a.suppressionButton?.title = L("Don't ask again")
            NSApp.activate(ignoringOtherApps: true)
            let r = a.runModal().rawValue - NSApplication.ModalResponse.alertFirstButtonReturn.rawValue
            return (max(0, r), a.suppressionButton?.state == .on)
        }
    }

    func playSound(failed: Bool) {
        onMain { _ = NSSound(named: failed ? "Basso" : "Glass")?.play() }
    }

    func notify(title: String, body: String, reveal: URL?) {
        Notifier.shared.post(title: title, body: body, reveal: reveal)
    }

    func notificationsBlocked(_ done: @escaping (Bool) -> Void) { Notifier.shared.isBlocked(done) }

    func countdown(_ action: PowerAction, seconds: Int) -> Bool {
        onMain {
            let a = NSAlert()
            a.messageText = action.label
            a.informativeText = action.countdownText(seconds)
            a.addButton(withTitle: L("Do It Now"))
            a.addButton(withTitle: L("Cancel"))
            a.buttons.last?.keyEquivalent = "\u{1b}"
            var left = seconds
            let timer = Timer(timeInterval: 1, repeats: true) { t in
                left -= 1
                a.informativeText = action.countdownText(max(0, left))
                if left <= 0 { t.invalidate(); NSApp.stopModal(withCode: .alertFirstButtonReturn) }
            }
            RunLoop.main.add(timer, forMode: .common)
            NSApp.activate(ignoringOtherApps: true)
            let r = a.runModal()
            timer.invalidate()
            return r == .alertFirstButtonReturn
        }
    }

    func perform(_ action: PowerAction) {
        switch action {
        case .nothing, .quitApp: return
        case .sleep:
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/pmset")
            p.arguments = ["sleepnow"]
            try? p.run()
        case .restart, .shutDown:
            // Asks macOS's login window to restart or shut down, as the Apple menu does: open apps may still
            // ask to save their documents (hypothesis: macOS may first ask the user to allow this).
            let code: String = action == .restart ? "rest" : "shut"
            let target = NSAppleEventDescriptor(bundleIdentifier: "com.apple.loginwindow")
            let ev = NSAppleEventDescriptor.appleEvent(withEventClass: Self.fourCC("aevt"), eventID: Self.fourCC(code),
                                                       targetDescriptor: target, returnID: AEReturnID(kAutoGenerateReturnID),
                                                       transactionID: AETransactionID(kAnyTransactionID))
            _ = try? ev.sendEvent(options: [.noReply], timeout: 10)
        }
    }

    func askNewPassword(archiveName: String) -> String? {
        onMain {
            while true {
                let a = NSAlert()
                a.messageText = L("Choose a password for “%@”", archiveName)
                a.informativeText = L("Anyone who opens the archive will need it. It can't be recovered if you forget it.")
                a.addButton(withTitle: L("OK"))
                a.addButton(withTitle: L("Cancel"))
                let stack = NSStackView(frame: NSRect(x: 0, y: 0, width: 260, height: 56))
                stack.orientation = .vertical
                let one = NSSecureTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 24))
                one.placeholderString = L("Password")
                let two = NSSecureTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 24))
                two.placeholderString = L("Confirm")
                stack.addArrangedSubview(one)
                stack.addArrangedSubview(two)
                a.accessoryView = stack
                a.window.initialFirstResponder = one
                NSApp.activate(ignoringOtherApps: true)
                guard a.runModal() == .alertFirstButtonReturn else { return nil }
                if !one.stringValue.isEmpty && one.stringValue == two.stringValue { return one.stringValue }
                NSSound.beep()
            }
        }
    }

    func openWith(_ urls: [URL], app: String) {
        onMain {
            let c = NSWorkspace.OpenConfiguration()
            NSWorkspace.shared.open(urls, withApplicationAt: URL(fileURLWithPath: app), configuration: c, completionHandler: nil)
        }
    }

    func compare(_ a: URL, _ b: URL, app: String) -> Bool {
        if !app.isEmpty { openWith([a, b], app: app); return true }
        // FileMerge through `opendiff` only when the developer tools are really installed (the stub asks to
        // install them).
        let probe = Process()
        probe.executableURL = URL(fileURLWithPath: "/usr/bin/xcode-select")
        probe.arguments = ["-p"]
        probe.standardOutput = FileHandle.nullDevice
        probe.standardError = FileHandle.nullDevice
        guard (try? probe.run()) != nil else { return false }
        probe.waitUntilExit()
        guard probe.terminationStatus == 0 else { return false }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/opendiff")
        p.arguments = [a.path, b.path]
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        return (try? p.run()) != nil
    }

    func copyText(_ s: String) {
        onMain { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(s, forType: .string) }
    }

    func askText(title: String, text: String, value: String, baseName: Bool) -> String? {
        onMain {
            let a = NSAlert()
            a.messageText = title
            a.informativeText = text
            a.addButton(withTitle: L("OK"))
            a.addButton(withTitle: L("Cancel"))
            let f = NameField(string: value)
            if baseName {
                let base = (value as NSString).deletingPathExtension
                if !base.isEmpty, base != value { f.selection = NSRange(location: 0, length: (base as NSString).length) }
            }
            f.frame = NSRect(x: 0, y: 0, width: 320, height: 24)
            f.autoresizingMask = [.width]
            a.accessoryView = f
            a.window.initialFirstResponder = f
            return a.runModal() == .alertFirstButtonReturn ? f.stringValue : nil
        }
    }

    func printFile(_ url: URL) {
        onMain { FilePrinter.print(url) }
    }

    func mail(_ files: [URL]) {
        onMain {
            if let service = NSSharingService(named: .composeEmail), service.canPerform(withItems: files) {
                service.perform(withItems: files)
            } else {
                NSWorkspace.shared.activateFileViewerSelecting(files)
            }
        }
    }

    static func fourCC(_ s: String) -> UInt32 { s.utf8.reduce(0) { ($0 << 8) | UInt32($1) } }

    /// Questions from job threads take turns: two jobs never stack their alerts.
    private static let questionLock = NSLock()

    func askAddClash(name: String, existingSize: Int64?, existingDate: Date?, incoming: URL, isFolder: Bool) -> (ConflictAnswer, Bool) {
        onMain {
            let a = NSAlert()
            a.messageText = isFolder ? L("A folder named “%@” is already in the archive", name) : L("An item named “%@” is already in the archive", name)
            a.informativeText = isFolder ? L("Replace adds the new folder's items into it; files with the same names are replaced.")
                                         : L("Replace puts the new file in its place. Edit › Undo brings the old one back.")
            a.alertStyle = .warning
            let answers: [ConflictAnswer] = [.replace, .keepBoth, .skip, .stop]
            for x in answers { a.addButton(withTitle: ConflictPrompt.title(x)) }
            a.buttons.last?.keyEquivalent = "\u{1b}"
            let df = DateFormatter(); df.dateStyle = .medium; df.timeStyle = .short
            let attrs = try? FileManager.default.attributesOfItem(atPath: incoming.path)
            let newSize = (attrs?[.size] as? NSNumber)?.int64Value
            let newDate = attrs?[.modificationDate] as? Date
            func line(_ t: String, _ size: Int64?, _ date: Date?) -> String {
                t + ": " + (isFolder ? L("folder") : size.map(ByteFormat.string) ?? "—") + " · " + (date.map(df.string(from:)) ?? "—")
            }
            let label = NSTextField(wrappingLabelWithString: line(L("In the archive"), existingSize, existingDate) + "\n" + line(L("New"), newSize, newDate))
            label.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
            label.frame = NSRect(x: 0, y: 0, width: 320, height: 34)
            a.accessoryView = label
            a.showsSuppressionButton = true
            a.suppressionButton?.title = L("Apply to all")
            NSApp.activate(ignoringOtherApps: true)
            let i = a.runModal().rawValue - NSApplication.ModalResponse.alertFirstButtonReturn.rawValue
            return (answers[max(0, min(answers.count - 1, i))], a.suppressionButton?.state == .on)
        }
    }

    func copyFiles(_ urls: [URL]) {
        onMain {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.writeObjects(urls as [NSURL])
        }
    }

    func pastedText() -> String? { onMain { NSPasteboard.general.string(forType: .string) } }

    func pastedFiles() -> [URL] {
        onMain {
            (NSPasteboard.general.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]) ?? []
        }
    }

    func askLongText(title: String, text: String, value: String) -> String? {
        onMain {
            let a = NSAlert()
            a.messageText = title
            a.informativeText = text
            a.addButton(withTitle: L("OK"))
            a.addButton(withTitle: L("Cancel"))
            a.buttons.last?.keyEquivalent = "\u{1b}"
            let editor = LongTextAccessory(value: value)
            a.accessoryView = editor
            NSApp.activate(ignoringOtherApps: true)
            a.window.initialFirstResponder = editor.textView
            return a.runModal() == .alertFirstButtonReturn ? editor.textView.string : nil
        }
    }

    func askPair(title: String, text: String, labels: (String, String), values: (String, String)) -> (String, String)? {
        onMain {
            let a = NSAlert()
            a.messageText = title
            a.informativeText = text
            a.addButton(withTitle: L("OK"))
            a.addButton(withTitle: L("Cancel"))
            a.buttons.last?.keyEquivalent = "\u{1b}"
            let f1 = NSTextField(string: values.0), f2 = NSTextField(string: values.1)
            let grid = NSGridView(views: [[NSTextField(labelWithString: labels.0), f1], [NSTextField(labelWithString: labels.1), f2]])
            grid.column(at: 1).width = 240
            grid.frame = NSRect(x: 0, y: 0, width: 330, height: 56)
            a.accessoryView = grid
            a.window.initialFirstResponder = f1
            NSApp.activate(ignoringOtherApps: true)
            return a.runModal() == .alertFirstButtonReturn ? (f1.stringValue, f2.stringValue) : nil
        }
    }

    func chooseSaveLocation(name: String, message: String) -> URL? {
        onMain {
            let p = NSSavePanel()
            p.message = message
            p.nameFieldStringValue = name
            NSApp.activate(ignoringOtherApps: true)
            return p.runModal() == .OK ? p.url : nil
        }
    }

    private func onMain<T>(_ f: () -> T) -> T {
        if Thread.isMainThread { return f() }
        Self.questionLock.lock()
        defer { Self.questionLock.unlock() }
        return DispatchQueue.main.sync(execute: f)
    }
}

/// Notification Center banners (G-A10.13). Permission is asked the first time one is posted; clicking a banner or
/// its Show in Finder button selects the result.
final class Notifier: NSObject, UNUserNotificationCenterDelegate {
    static let shared = Notifier()
    private var asked = false
    static let category = "job-done"
    static let revealAction = "reveal"

    func setUp() {
        let c = UNUserNotificationCenter.current()
        c.delegate = self
        let reveal = UNNotificationAction(identifier: Self.revealAction, title: L("Show in Finder"))
        c.setNotificationCategories([UNNotificationCategory(identifier: Self.category, actions: [reveal], intentIdentifiers: [])])
    }

    func post(title: String, body: String, reveal: URL?) {
        let c = UNUserNotificationCenter.current()
        let send = {
            let content = UNMutableNotificationContent()
            content.title = title
            content.body = body
            content.categoryIdentifier = Self.category
            if let reveal { content.userInfo = ["reveal": reveal.path] }
            c.add(UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
        }
        if asked { send(); return }
        asked = true
        c.requestAuthorization(options: [.alert]) { ok, _ in if ok { send() } }
    }

    func isBlocked(_ done: @escaping (Bool) -> Void) {
        UNUserNotificationCenter.current().getNotificationSettings { s in
            let blocked = s.authorizationStatus == .denied
            DispatchQueue.main.async { done(blocked) }
        }
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                withCompletionHandler done: @escaping (UNNotificationPresentationOptions) -> Void) {
        done([.banner])
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                withCompletionHandler done: @escaping () -> Void) {
        if let path = response.notification.request.content.userInfo["reveal"] as? String,
           FileManager.default.fileExists(atPath: path) {
            DispatchQueue.main.async { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)]) }
        }
        done()
    }
}

/// Swaps the hidden and the plain password field, keeping what was typed.
final class PasswordShowToggle: NSObject {
    let hidden: NSSecureTextField, shown: NSTextField
    init(hidden: NSSecureTextField, shown: NSTextField) { self.hidden = hidden; self.shown = shown }
    @objc func toggle(_ sender: NSButton) {
        let on = sender.state == .on
        if on { shown.stringValue = hidden.stringValue } else { hidden.stringValue = shown.stringValue }
        hidden.isHidden = on
        shown.isHidden = !on
        sender.window?.makeFirstResponder(on ? shown : hidden)
    }
}

/// The self-test's gateway: records every call, answers questions from a script, and "trashes" into a temp folder.
final class RecordingGateway: SystemGateway {
    private let lock = NSLock()
    private(set) var calls: [String] = []
    private(set) var questions: [Question] = []
    /// Answers for `ask`, used in order; when empty the default button (0) is chosen.
    var answers: [Int] = []
    /// Answers for `askPassword`, used in order; when empty the prompt is cancelled.
    var passwords: [String] = []
    var folderAnswer: URL?
    let trashFolder: URL

    init(trashFolder: URL) {
        self.trashFolder = trashFolder
        try? FileManager.default.createDirectory(at: trashFolder, withIntermediateDirectories: true)
    }

    private func record(_ s: String) { lock.lock(); calls.append(s); lock.unlock() }

    func open(_ url: URL) { record("open " + url.absoluteString) }
    func reveal(_ urls: [URL]) { record("reveal " + urls.map(\.lastPathComponent).joined(separator: ",")) }
    func trash(_ url: URL) throws {
        record("trash " + url.lastPathComponent)
        try FileManager.default.moveItem(at: url, to: trashFolder.appendingPathComponent(UUID().uuidString))
    }
    func ask(_ q: Question) -> Int {
        lock.lock(); defer { lock.unlock() }
        calls.append("ask " + q.title)
        questions.append(q)
        return answers.isEmpty ? 0 : answers.removeFirst()
    }
    /// Ticks for "Use for other archives" and "Save" on the next answers, used in order.
    var passwordTicks: [(applyToAll: Bool, save: Bool)] = []
    private(set) var passwordQuestions: [PasswordQuestion] = []
    func askPassword(_ q: PasswordQuestion) -> PasswordAnswer? {
        lock.lock(); defer { lock.unlock() }
        calls.append("password \(q.retry ? "retry" : "first")")
        passwordQuestions.append(q)
        guard !passwords.isEmpty else { return nil }
        let t = passwordTicks.isEmpty ? (false, false) : passwordTicks.removeFirst()
        return PasswordAnswer(password: passwords.removeFirst(), applyToAll: t.0, save: t.1 && q.canSave)
    }
    func chooseFolder(message: String) -> URL? { record("chooseFolder"); return folderAnswer }
    var filesAnswer: [URL] = []
    func chooseFiles(message: String, folders: Bool, prompt: String?) -> [URL] { record("chooseFiles"); return filesAnswer }
    func moveToApplications(_ app: URL) -> Bool { record("moveToApplications"); return true }
    func openItem(_ url: URL) { record("openItem " + url.lastPathComponent) }
    /// Answers for askConflict, used in order; when empty: keep both, not for all.
    var conflictAnswers: [(ConflictAnswer, Bool)] = []
    func askConflict(_ q: ConflictQuestion) -> (ConflictAnswer, Bool) {
        lock.lock(); defer { lock.unlock() }
        calls.append("conflict " + q.existing.lastPathComponent)
        return conflictAnswers.isEmpty ? (.keepBoth, false) : conflictAnswers.removeFirst()
    }
    var encodingAnswer: String?
    func askEncoding(archiveName: String, guess: NameEncoding.Guess, preview: @escaping (NameEncoding.Candidate) -> [String]) -> NameEncoding.Candidate? {
        record("encoding " + guess.best.id)
        _ = preview(guess.best)
        return encodingAnswer.flatMap(NameEncoding.candidate(id:)) ?? guess.best
    }
    func makeDefaultForArchives() -> Bool { record("makeDefault"); return true }
    var extensionEnabled: Bool? = false
    func finderExtensionEnabled() -> Bool? { extensionEnabled }
    func showExtensionSettings() { record("showExtensionSettings") }
    /// Default apps by type, kept in memory; apps that can open each type.
    var defaults: [String: URL] = [:]
    var openers: [String: [URL]] = [:]
    var refuse: Set<String> = []
    func defaultApp(forType id: String) -> URL? { lock.lock(); defer { lock.unlock() }; return defaults[id] }
    func apps(forType id: String) -> [URL] { lock.lock(); defer { lock.unlock() }; return openers[id] ?? [] }
    var appURL: URL { URL(fileURLWithPath: "/Applications/Self.app") }
    var fetchAnswers: [String: Data] = [:]
    /// Answers by URL; a URL in `fetchRefusals` gets that status, any other an unreachable website.
    var fetchRefusals: [String: Int] = [:]
    func fetch(_ url: URL, done: @escaping (FetchReply) -> Void) {
        record("fetch \(url.host ?? "")")
        let reply: FetchReply = fetchAnswers[url.absoluteString].map { .data($0) }
            ?? fetchRefusals[url.absoluteString].map { .refused(status: $0) } ?? .unreachable
        DispatchQueue.main.async { done(reply) }
    }
    var changeCount = 0
    func pasteboardChangeCount() -> Int { changeCount }
    var dockShown = true
    func showDockIcon(_ shown: Bool) { dockShown = shown }
    func runAfter(_ command: AfterJobCommand, items: [URL]) { record("runAfter \(command.kind.rawValue) \(items.map(\.lastPathComponent).joined(separator: ","))") }
    var installAnswer: String? = nil
    func installCommandLineTool(from tool: URL, as name: String) -> String? { record("installCLI \(name)"); return installAnswer }
    var agents: [String: Data] = [:]
    var agentRefusal: String?
    func installAgent(label: String, plist: Data) -> String? {
        record("installAgent " + label)
        if let agentRefusal { return agentRefusal }
        agents[label] = plist
        return nil
    }
    func removeAgent(label: String) { record("removeAgent " + label); agents[label] = nil }
    func agentPlist(label: String) -> Data? { agents[label] }
    func agentLabels(prefix: String) -> [String] { agents.keys.filter { $0.hasPrefix(prefix) }.sorted() }
    func setDefaultApp(_ app: URL, forTypes ids: [String]) -> [String] {
        lock.lock(); defer { lock.unlock() }
        calls.append("setDefaultApp \(app.lastPathComponent) \(ids.count)")
        var failed: [String] = []
        for id in ids { if refuse.contains(id) { failed.append(id) } else { defaults[id] = app } }
        return failed
    }
    /// Answers for askRemembering: (button, ticked). When empty: (0, false).
    var rememberAnswers: [(Int, Bool)] = []
    func askRemembering(_ q: Question) -> (Int, Bool) {
        lock.lock(); defer { lock.unlock() }
        calls.append("askRemembering " + q.title)
        questions.append(q)
        return rememberAnswers.isEmpty ? (0, false) : rememberAnswers.removeFirst()
    }
    func playSound(failed: Bool) { record(failed ? "sound failed" : "sound finished") }
    func notify(title: String, body: String, reveal: URL?) { record("notify " + title) }
    var blockedAnswer = false
    func notificationsBlocked(_ done: @escaping (Bool) -> Void) { record("notificationsBlocked"); done(blockedAnswer) }
    /// What countdown answers (true = go ahead).
    var countdownAnswer = true
    func countdown(_ action: PowerAction, seconds: Int) -> Bool { record("countdown \(action.rawValue) \(seconds)"); return countdownAnswer }
    func perform(_ action: PowerAction) { record("perform " + action.rawValue) }
    func mail(_ files: [URL]) { record("mail " + files.map(\.lastPathComponent).joined(separator: ",")) }
    func askNewPassword(archiveName: String) -> String? {
        lock.lock(); defer { lock.unlock() }
        calls.append("newPassword")
        return passwords.isEmpty ? nil : passwords.removeFirst()
    }
    func openWith(_ urls: [URL], app: String) { record("openWith " + (app as NSString).lastPathComponent + " " + urls.map(\.lastPathComponent).joined(separator: ",")) }
    var compareAvailable = true
    func compare(_ a: URL, _ b: URL, app: String) -> Bool { record("compare \(a.lastPathComponent) \(b.lastPathComponent)"); return compareAvailable }
    var copied = ""
    func copyText(_ s: String) { record("copy"); copied = s }
    var clipboardText: String?
    func pastedText() -> String? { record("pasteText"); return clipboardText }
    var textAnswers: [String?] = []
    /// The text each askText started with.
    var textValues: [String] = []
    func askText(title: String, text: String, value: String, baseName: Bool) -> String? {
        record("askText " + title)
        textValues.append(value)
        return textAnswers.isEmpty ? nil : textAnswers.removeFirst()
    }
    func printFile(_ url: URL) { record("print " + url.lastPathComponent) }
    /// Answers for askAddClash; when empty: keep both, not for all.
    var addClashAnswers: [(ConflictAnswer, Bool)] = []
    func askAddClash(name: String, existingSize: Int64?, existingDate: Date?, incoming: URL, isFolder: Bool) -> (ConflictAnswer, Bool) {
        lock.lock(); defer { lock.unlock() }
        calls.append("addClash " + name)
        return addClashAnswers.isEmpty ? (.keepBoth, false) : addClashAnswers.removeFirst()
    }
    var copiedFiles: [URL] = []
    func copyFiles(_ urls: [URL]) { record("copyFiles \(urls.count)"); copiedFiles = urls }
    var clipboardFiles: [URL] = []
    func pastedFiles() -> [URL] { record("paste"); return clipboardFiles }
    var longTextAnswers: [String?] = []
    func askLongText(title: String, text: String, value: String) -> String? {
        record("askLongText " + title)
        return longTextAnswers.isEmpty ? nil : longTextAnswers.removeFirst()
    }
    var pairAnswers: [(String, String)?] = []
    func askPair(title: String, text: String, labels: (String, String), values: (String, String)) -> (String, String)? {
        record("askPair " + title)
        return pairAnswers.isEmpty ? nil : pairAnswers.removeFirst()
    }
    var saveAnswer: URL?
    func chooseSaveLocation(name: String, message: String) -> URL? { record("chooseSave " + name); return saveAnswer }
}

/// Archive types the app can be made the default opener for (G-A11.4).
enum DefaultApp {
    static var types: [UTType] {
        ["public.zip-archive", "org.7-zip.7-zip-archive", "public.tar-archive", "org.gnu.gnu-zip-archive",
         "org.gnu.gnu-zip-tar-archive", "public.bzip2-archive", "org.tukaani.xz-archive", "com.rarlab.rar-archive"]
            .compactMap { UTType($0) }
    }
}

/// Pieces of the Replace window: button titles and the side-by-side comparison.
enum ConflictPrompt {
    static func title(_ a: ConflictAnswer) -> String {
        switch a {
        case .replace: return L("Replace")
        case .keepBoth: return L("Keep Both")
        case .skip: return L("Skip")
        case .merge: return L("Merge")
        case .stop: return L("Stop")
        }
    }

    /// Existing and new item side by side: icon, name, size, date; the newer one is marked.
    static func comparison(existing: URL, incoming: URL) -> NSView {
        func info(_ u: URL) -> (Int64, Date?) {
            let a = try? FileManager.default.attributesOfItem(atPath: u.path)
            return ((a?[.size] as? NSNumber)?.int64Value ?? 0, a?[.modificationDate] as? Date)
        }
        let (es, ed) = info(existing), (ns, nd) = info(incoming)
        let df = DateFormatter(); df.dateStyle = .medium; df.timeStyle = .short
        func row(_ title: String, _ u: URL, _ size: Int64, _ date: Date?, newer: Bool) -> NSView {
            let icon = NSImageView(image: NSWorkspace.shared.icon(forFile: u.path))
            icon.widthAnchor.constraint(equalToConstant: 32).isActive = true
            icon.heightAnchor.constraint(equalToConstant: 32).isActive = true
            var text = title + "\n" + ByteFormat.string(size) + " · " + (date.map(df.string(from:)) ?? "—")
            if newer { text += " · " + L("newer") }
            let label = NSTextField(wrappingLabelWithString: text)
            label.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
            let h = NSStackView(views: [icon, label]); h.alignment = .centerY
            return h
        }
        // ZIP and FAT keep times to 2 seconds: closer than that is the same time, and neither is marked.
        let gap = (nd ?? .distantPast).timeIntervalSince(ed ?? .distantPast)
        let v = NSStackView(views: [row(L("Existing"), existing, es, ed, newer: gap <= -2),
                                    row(L("New"), incoming, ns, nd, newer: gap >= 2)])
        v.orientation = .vertical; v.alignment = .leading
        v.frame = NSRect(x: 0, y: 0, width: 320, height: 84)
        return v
    }
}

/// The encoding menu with a live preview of real names (G-A10.34).
final class EncodingPicker: NSStackView {
    private let popup = NSPopUpButton()
    private let previewText = NSTextField(wrappingLabelWithString: "")
    private let preview: (NameEncoding.Candidate) -> [String]
    private(set) var selected: NameEncoding.Candidate

    init(guess: NameEncoding.Guess, preview: @escaping (NameEncoding.Candidate) -> [String]) {
        self.preview = preview
        selected = guess.best
        super.init(frame: NSRect(x: 0, y: 0, width: 380, height: 150))
        orientation = .vertical; alignment = .leading
        let ranked = guess.ranking.map(\.0)
        let all = ranked + NameEncoding.candidates.dropFirst().filter { !ranked.contains($0) }
        for c in all { popup.addItem(withTitle: c.label); popup.lastItem?.representedObject = c.id }
        popup.selectItem(withTitle: guess.best.label)
        popup.target = self; popup.action = #selector(changed)
        previewText.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        previewText.preferredMaxLayoutWidth = 380
        addArrangedSubview(popup); addArrangedSubview(previewText)
        update()
    }
    required init?(coder: NSCoder) { fatalError() }

    @objc private func changed() {
        if let id = popup.selectedItem?.representedObject as? String, let c = NameEncoding.candidate(id: id) { selected = c }
        update()
    }
    private func update() {
        let names = preview(selected).prefix(6)
        previewText.stringValue = L("Result:") + "\n" + names.map { SafePath.displayName($0) }.joined(separator: "\n")
    }
}

/// The text box of a long-text question, with "Load from File…" (G-A1.63, G-A4.24).
final class LongTextAccessory: NSView {
    let textView = NSTextView()

    init(value: String) {
        super.init(frame: NSRect(x: 0, y: 0, width: 380, height: 170))
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 28, width: 380, height: 142))
        scroll.hasVerticalScroller = true
        scroll.borderType = .bezelBorder
        textView.frame = scroll.bounds
        textView.autoresizingMask = [.width]
        textView.isRichText = false
        textView.font = .systemFont(ofSize: NSFont.systemFontSize)
        textView.string = value
        scroll.documentView = textView
        addSubview(scroll)
        let load = NSButton(title: L("Load from File…"), target: self, action: #selector(loadFile))
        load.frame = NSRect(x: 0, y: 0, width: 150, height: 24)
        addSubview(load)
    }
    required init?(coder: NSCoder) { fatalError() }

    @objc private func loadFile() {
        let p = NSOpenPanel()
        p.allowedContentTypes = [.plainText, .text]
        guard p.runModal() == .OK, let u = p.url, let data = try? Data(contentsOf: u) else { return }
        textView.string = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1) ?? ""
    }
}

/// A text field that selects only part of its text when it gets the focus (a name without its extension).
final class NameField: NSTextField {
    var selection: NSRange?
    override func becomeFirstResponder() -> Bool {
        let ok = super.becomeFirstResponder()
        if ok, let selection { currentEditor()?.selectedRange = selection }
        return ok
    }
}
