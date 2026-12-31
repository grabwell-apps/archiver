import AppKit
import SwiftUI
import ArchiverCore

/// M11's app-wide pieces: settings export and import, update checks, the Dock and menu bar icons, the Drop Bar and
/// collect mode. Each follows the settings live.
extension AppDelegate {
    /// Called after every settings change (and once at launch).
    func applyShellSettings(_ new: ArchiverCore.Settings, _ old: ArchiverCore.Settings?) {
        if old == nil || new.menuBarIcon != old?.menuBarIcon || new.dockIcon != old?.dockIcon { updateMenuBarIcon() }
        if old == nil || new.dockIcon != old?.dockIcon { updateDockIcon() }
        if old == nil || new.dropBarShown != old?.dropBarShown { new.dropBarShown ? showDropBar() : hideDropBar() }
    }

    // MARK: Export, import, reveal (G-A9.4)

    @objc func exportSettings(_ sender: Any?) {
        guard let url = gateway.chooseSaveLocation(name: L("%@ Settings.json", AppIdentity.name),
                                                   message: L("Save the settings to a file you can import on another Mac.")) else { return }
        do { try SettingsStore.export(settings.value).write(to: url, options: .atomic) }
        catch { _ = gateway.ask(Question(title: L("The settings weren't saved"), text: error.localizedDescription, buttons: [L("OK")], warning: true)) }
    }

    @objc func importSettings(_ sender: Any?) {
        guard let url = gateway.chooseFiles(message: L("Choose a settings file exported from {app}."), folders: false).first else { return }
        guard let data = try? Data(contentsOf: url), var s = SettingsStore.importSettings(data) else {
            _ = gateway.ask(Question(title: L("That isn't a settings file"), text: L("Choose a file made with Export… in Settings › General."), buttons: [L("OK")], warning: true))
            return
        }
        let q = Question(title: L("Replace your settings with “%@”?", url.lastPathComponent),
                         text: L("Every setting is replaced by the one in the file. Saved passwords aren't in settings files and stay as they are."),
                         buttons: [L("Cancel"), L("Replace")])
        guard gateway.ask(q) == 1 else { return }
        s.firstRunDone = true
        s.lastVersionSeen = settings.value.lastVersionSeen
        settings.value = settings.store.applyOverrides(s)
    }

    @objc func revealSettingsFile(_ sender: Any?) {
        let lib = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask)[0]
        gateway.reveal([lib.appendingPathComponent("Preferences/\(AppIdentity.bundleID).plist")])
    }

    // MARK: Updates (G-A9.14, G-A11.23, G-A13.28)

    /// At launch: once a day, quietly unless something newer is out.
    func checkForUpdatesIfDue() {
        let s = settings.value
        guard s.checkUpdates, UpdateCheck.feedURL != nil, UpdateCheck.isDue(last: s.lastUpdateCheck) else { return }
        runUpdateCheck(manual: false)
    }

    @objc func checkForUpdates(_ sender: Any?) { runUpdateCheck(manual: true) }

    func runUpdateCheck(manual: Bool, done: (() -> Void)? = nil) {
        guard let feed = UpdateCheck.feedURL else {
            if manual { _ = gateway.ask(Question(title: L("Update checks are off in this copy"), text: L("This copy of {app} has no update address."), buttons: [L("OK")])) }
            done?(); return
        }
        gateway.fetch(feed) { [weak self] reply in
            guard let self else { return }
            defer { done?() }
            let data: Data
            switch reply {
            case .data(let d): data = d
            case .refused(let status):
                // The server answered but has no release list there (desk test: a 404 was blamed on the connection).
                if manual { _ = self.gateway.ask(Question(title: L("Couldn't check for updates"), text: L("The update address didn't give a list of versions (the server answered %d). Try again later, or look on the website.", status), buttons: [L("OK")], warning: true)) }
                return
            case .unreachable:
                if manual { _ = self.gateway.ask(Question(title: L("Couldn't check for updates"), text: L("The website couldn't be reached. Check the internet connection and try again."), buttons: [L("OK")], warning: true)) }
                return
            }
            self.settings.value.lastUpdateCheck = Date().timeIntervalSince1970
            let s = self.settings.value
            let found = UpdateCheck.newest(UpdateCheck.parse(data), current: AppIdentity.version, includePrereleases: s.includePrereleases,
                                           skipped: manual ? "" : s.skippedVersion)
            if let found { self.offerUpdate(found) }
            else if manual {
                _ = self.gateway.ask(Question(title: L("{app} is up to date"), text: L("Version %@ is the newest.", AppIdentity.version), buttons: [L("OK")]))
            }
        }
    }

    /// The update window: release notes, then Download / Skip This Version / Remind Me Later.
    func offerUpdate(_ r: ReleaseInfo) {
        let q = Question(title: L("%@ %@ is available", AppIdentity.name, r.version),
                         text: L("You have version %@.", AppIdentity.version) + (r.notes.isEmpty ? "" : "\n\n" + String(r.notes.prefix(1500))),
                         buttons: [L("Download"), L("Skip This Version"), L("Remind Me Later")])
        switch gateway.ask(q) {
        case 0: gateway.open(r.page)
        case 1: settings.value.skippedVersion = r.version
        default: break
        }
    }

    // MARK: Dock icon (G-A9.18)

    func updateDockIcon() {
        switch settings.value.dockIcon {
        case .always: gateway.showDockIcon(true)
        case .never: gateway.showDockIcon(false)
        case .whileWindowOpen: gateway.showDockIcon(NSApp.windows.contains { $0.isVisible && !($0 is NSPanel) && $0.level == .normal && $0.styleMask.contains(.titled) })
        }
    }

    func watchWindowsForDock() {
        for name in [NSWindow.didBecomeKeyNotification, NSWindow.willCloseNotification] {
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                guard let self, self.settings.value.dockIcon == .whileWindowOpen else { return }
                DispatchQueue.main.async { self.updateDockIcon() }
            }
        }
    }

    // MARK: Menu bar icon (G-A8.27)

    func updateMenuBarIcon() {
        let want = settings.value.menuBarIcon || settings.value.dockIcon == .never
        if want, statusItem == nil, !SelfTest.isRunning {
            let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
            item.button?.image = NSImage(systemSymbolName: "archivebox", accessibilityDescription: AppIdentity.name)
            item.button?.toolTip = L("%@: drop items here", AppIdentity.name)
            if let b = item.button {
                let drop = DropView(frame: b.bounds) { [weak self] urls in self?.handle(urls) }
                drop.autoresizingMask = [.width, .height]
                b.addSubview(drop)
            }
            item.menu = statusMenu()
            statusItem = item
        } else if !want, let item = statusItem {
            NSStatusBar.system.removeStatusItem(item)
            statusItem = nil
        }
    }

    func statusMenu() -> NSMenu {
        let m = NSMenu()
        m.delegate = statusMenuDelegate
        return m
    }

    /// The menu's items, rebuilt each time it opens so recent jobs are current.
    func fillStatusMenu(_ m: NSMenu) {
        m.removeAllItems()
        func add(_ title: String, _ action: Selector) { m.addItem(withTitle: title, action: action, keyEquivalent: "").target = self }
        add(L("Compress…"), #selector(compressFromMenuBar(_:)))
        add(L("Extract…"), #selector(extractWithWindow(_:)))
        add(L("Drop Bar"), #selector(toggleDropBar(_:)))  // ticked while shown (validateMenuItem)
        add(L("Collect Copied Items"), #selector(toggleCollectMode(_:)))  // ticked while collecting
        m.addItem(.separator())
        let recent = jobs.jobs.suffix(5).reversed()
        if recent.isEmpty { m.addItem(withTitle: L("No recent jobs"), action: nil, keyEquivalent: "").isEnabled = false }
        for j in recent { add(j.title + (j.state.isFinished ? " – " + j.summary : ""), #selector(showJobs(_:))) }
        m.addItem(.separator())
        add(L("Open %@", AppIdentity.name), #selector(bringAppForward(_:)))
        add(L("Settings…"), #selector(showSettings(_:)))
        m.addItem(withTitle: L("Quit %@", AppIdentity.name), action: #selector(NSApplication.terminate(_:)), keyEquivalent: "")
    }

    @objc func compressFromMenuBar(_ sender: Any?) {
        let items = gateway.chooseFiles(message: L("Choose items to compress."), folders: true)
        if !items.isEmpty { showCompressWindow(items) }
    }

    @objc func bringAppForward(_ sender: Any?) {
        NSApp.activate(ignoringOtherApps: true)
        if !NSApp.windows.contains(where: { $0.isVisible && $0.level == .normal }) { showStartWindow() }
    }

    // MARK: Drop Bar (G-A8.26)

    @objc func toggleDropBar(_ sender: Any?) { settings.value.dropBarShown.toggle() }

    func showDropBar() {
        guard dropBar == nil, !SelfTest.isRunning else { return }
        let view = DropBarView { [weak self] kind, urls in self?.dropBarDrop(kind, urls) }
        let p = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 360, height: 92), styleMask: [.titled, .closable, .utilityWindow, .nonactivatingPanel], backing: .buffered, defer: false)
        p.title = L("Drop Bar")
        p.contentView = NSHostingView(rootView: view)
        p.isFloatingPanel = true
        p.level = .floating
        p.hidesOnDeactivate = false
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        p.isReleasedWhenClosed = false
        p.setFrameAutosaveName("DropBar")
        if !p.setFrameUsingName("DropBar") { p.center() }
        NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: p, queue: .main) { [weak self] _ in
            self?.dropBar = nil
            if self?.settings.value.dropBarShown == true { self?.settings.value.dropBarShown = false }
        }
        dropBar = p
        p.orderFront(nil)
    }

    func hideDropBar() {
        let p = dropBar
        dropBar = nil
        p?.close()
    }

    /// What a drop on one of the Drop Bar's areas does.
    func dropBarDrop(_ kind: DropBarView.Area, _ urls: [URL]) {
        guard !urls.isEmpty else { return }
        let s = settings.value
        let archives = Routing.split(urls, extraExtensions: s.extraArchiveExtensions, notArchive: s.notArchiveExtensions).archives
        switch kind {
        case .extract: for a in archives { extract(a) }
        case .compress: compress(plan: CompressPlan(items: urls, preset: s.defaultPreset, settings: s))
        case .compressWindow: showCompressWindow(urls)
        case .test: for a in archives { test(a) }
        case .collect:
            if collection.items.isEmpty { collection.start(urls) } else { collection.add(urls) }
            showCollection()
        }
    }

    // MARK: Collect mode (G-A1.9)

    @objc func toggleCollectMode(_ sender: Any?) {
        collection.collectMode.toggle()
        if collection.collectMode {
            lastChangeCount = gateway.pasteboardChangeCount()
            collectTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in self?.pollPasteboard() }
            showCollection()
        } else {
            collectTimer?.invalidate()
            collectTimer = nil
        }
        writeFinderMenu()
    }

    /// Anything copied while collect mode is on joins the collection (only files: text and pictures are ignored).
    func pollPasteboard() {
        let count = gateway.pasteboardChangeCount()
        guard count != lastChangeCount else { return }
        lastChangeCount = count
        let files = gateway.pastedFiles().filter { FileManager.default.fileExists(atPath: $0.path) }
        guard !files.isEmpty else { return }
        if collection.items.isEmpty { collection.start(files) } else { collection.add(files) }
    }

    // MARK: First launch caused by an archive

    /// The welcome's answer applies to the archive that started the app: it waits for the welcome.
    func holdUntilWelcome(_ urls: [URL]) -> Bool {
        guard !settings.value.firstRunDone, welcomeEnabled else { return false }
        if welcomeHeld == nil {
            welcomeHeld = urls
            showWelcome()
        } else {
            welcomeHeld? += urls
        }
        return true
    }

    /// The welcome was answered: the held archives go ahead with that answer.
    func finishWelcome() {
        settings.value.firstRunDone = true
        welcome?.close()
        welcome = nil
        let held = welcomeHeld ?? []
        welcomeHeld = nil
        if !held.isEmpty { handle(held) }
    }
}

/// Accepts dropped files on the menu bar icon.
final class DropView: NSView {
    let dropped: ([URL]) -> Void
    init(frame: NSRect, dropped: @escaping ([URL]) -> Void) {
        self.dropped = dropped
        super.init(frame: frame)
        registerForDraggedTypes([.fileURL])
    }
    required init?(coder: NSCoder) { fatalError() }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }   // clicks go to the button underneath
    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation { .copy }
    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        let urls = sender.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
        guard !urls.isEmpty else { return false }
        dropped(urls)
        return true
    }
}

/// Rebuilds the menu bar icon's menu as it opens.
final class StatusMenuDelegate: NSObject, NSMenuDelegate {
    weak var app: AppDelegate?
    func menuNeedsUpdate(_ menu: NSMenu) { app?.fillStatusMenu(menu) }
}

/// The Drop Bar's areas (G-A8.26).
struct DropBarView: View {
    enum Area: CaseIterable { case extract, compress, compressWindow, test, collect }
    let drop: (Area, [URL]) -> Void
    @State private var target: Area?

    static func label(_ a: Area) -> (String, String) {
        switch a {
        case .extract: return (L("Extract"), "arrow.down.doc")
        case .compress: return (L("Compress"), "archivebox")
        case .compressWindow: return (L("Compress…"), "slider.horizontal.3")
        case .test: return (L("Test"), "checkmark.seal")
        case .collect: return (L("Collect"), "tray.and.arrow.down")
        }
    }

    var body: some View {
        HStack(spacing: 6) {
            ForEach(Area.allCases, id: \.self) { a in
                let (title, symbol) = Self.label(a)
                VStack(spacing: 4) {
                    Image(systemName: symbol).font(.title2)
                    Text(title).font(.caption)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(RoundedRectangle(cornerRadius: 8).fill(target == a ? Color.accentColor.opacity(0.25) : Color.secondary.opacity(0.08)))
                .onDrop(of: [.fileURL], isTargeted: Binding(get: { target == a }, set: { target = $0 ? a : (target == a ? nil : target) })) { providers in
                    load(providers) { drop(a, $0) }
                    return true
                }
                .help(Self.help(a))
            }
        }
        .padding(8)
        .frame(minWidth: 320, minHeight: 64)
    }

    static func help(_ a: Area) -> String {
        switch a {
        case .extract: return L("Drop archives here to extract them next to themselves.")
        case .compress: return L("Drop items here to compress them with the default preset.")
        case .compressWindow: return L("Drop items here to choose how to compress them.")
        case .test: return L("Drop archives here to test them.")
        case .collect: return L("Drop items here to collect them for a new archive.")
        }
    }

    func load(_ providers: [NSItemProvider], done: @escaping ([URL]) -> Void) {
        var urls: [URL] = []
        let group = DispatchGroup()
        let lock = NSLock()
        for p in providers {
            group.enter()
            _ = p.loadObject(ofClass: URL.self) { u, _ in
                if let u { lock.lock(); urls.append(u); lock.unlock() }
                group.leave()
            }
        }
        group.notify(queue: .main) { done(urls) }
    }
}

extension AppDelegate: NSMenuItemValidation {
    /// Ticks for the Drop Bar and collect mode; everything else stays enabled as usual.
    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        switch item.action {
        case #selector(toggleDropBar(_:)): item.state = settings.value.dropBarShown ? .on : .off
        case #selector(toggleCollectMode(_:)): item.state = collection.collectMode ? .on : .off
        default: break
        }
        return true
    }
}
