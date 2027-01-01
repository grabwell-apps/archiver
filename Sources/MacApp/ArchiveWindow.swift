import AppKit
import Quartz
import UniformTypeIdentifiers
import ArchiverCore

/// What an archive window needs from the app.
protocol ArchiveHost: AnyObject {
    var settings: SettingsModel { get }
    var gateway: SystemGateway { get }
    var keeper: PasswordKeeper { get }
    var entryCache: EntryCache { get }
    func extract(_ archive: URL, plan: ExtractPlan)
    func plan() -> ExtractPlan
    func showExtractWindow(_ archives: [URL])
    func test(_ archive: URL)
    func browse(_ urls: [URL])
    func openArchiveWindow(_ url: URL, folder: String?, select: String?, layout: WindowLayout?)
    func archiveWindowClosed(_ c: ArchiveWindowController)
    func showFind(archive: URL?, passwords: [String])
    var jobs: JobCenter { get }
    var editWatcher: EditWatcher { get }
    var supportFolder: URL { get }
    @discardableResult func extractJob(_ archive: URL, plan: ExtractPlan) -> Job
}

/// The archive window (G-A3.1, G-A11.1): toolbar, path bar, list in four views, folder sidebar, preview and info
/// pane, status line. Browsing only reads the archive; editing arrives in M6.
final class ArchiveWindowController: NSWindowController, NSWindowDelegate, NSToolbarDelegate, NSMenuItemValidation,
    NSSearchFieldDelegate, NSSplitViewDelegate, EntryViewOwner, SidebarOwner, QLPreviewPanelDataSource, QLPreviewPanelDelegate {

    weak var host: ArchiveHost?
    private(set) var url: URL
    private(set) var browser: ArchiveBrowser?
    private var passwords: [String] = []
    private var setTitle: String?
    private var startFolder: String?
    private var startSelect: String?
    private var startLayout: WindowLayout?

    let split = NSSplitView()
    let sidebar = SidebarController()
    let list = EntryListController()
    let columns = EntryColumnController()
    let icons = EntryIconController()
    let preview = PreviewPane()
    let pathBar = NSPathControl()
    let status = NSTextField(labelWithString: "")
    private let center = NSStackView()
    private let contentHost = NSView()
    private let loading = NSStackView()
    private let loadingLabel = NSTextField(labelWithString: "")
    private let loadingSpinner = NSProgressIndicator()
    private var loadCancel: CancelToken?
    private var searchField: NSSearchField?
    private var watcher: DispatchSourceFileSystemObject?
    private var watchFD: Int32 = -1
    private var reloadPending = false
    private var previewFolder: URL?
    private var previewTicket = 0
    private var qlURLs: [URL] = []
    private var qlFolder: URL?
    private var iconCache: [String: NSImage] = [:]
    private var viewers: [NSWindowController] = []
    /// M6: whether each level's archive can be changed, undo copies and the window's undo manager.
    var editStates: [String: Editability] = [:]
    lazy var history = EditHistory(folder: (host?.supportFolder ?? FileManager.default.temporaryDirectory)
        .appendingPathComponent("Undo/" + UUID().uuidString, isDirectory: true))
    let undo = UndoManager()
    private var watchPause = 0

    var currentSettings: ArchiverCore.Settings { host?.settings.value ?? .defaults }
    var bookmarks: [ArchiveBookmark] { currentSettings.bookmarks }
    var places: [String] { currentSettings.archivePlaces }

    init(url: URL, host: ArchiveHost, folder: String? = nil, select: String? = nil, layout: WindowLayout? = nil) {
        self.url = url
        self.host = host
        startFolder = folder
        startSelect = select
        startLayout = layout
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 980, height: 620),
                         styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: true)
        w.minSize = NSSize(width: 560, height: 360)
        w.collectionBehavior = [.fullScreenPrimary]
        w.tabbingIdentifier = "archive"
        w.isReleasedWhenClosed = false
        super.init(window: w)
        w.delegate = self
        build()
        applySettings()
        if let f = layout?.frame, !f.isEmpty { w.setFrame(from: f) } else { WindowPlacement.place(w) }
        WindowPlacement.clamp(w)
        updateTitle()
        load()
    }
    required init?(coder: NSCoder) { fatalError() }

    // MARK: Building the window

    private func build() {
        guard let w = window else { return }
        let tb = NSToolbar(identifier: "ArchiveWindow")
        tb.delegate = self
        tb.allowsUserCustomization = true
        tb.autosavesConfiguration = true
        tb.displayMode = .iconOnly
        w.toolbar = tb
        w.toolbarStyle = .unified

        list.owner = self
        columns.owner = self
        icons.owner = self
        icons.view.owner = self
        list.outline.owner = self
        sidebar.owner = self
        icons.thumbnailProvider = { [weak self] node, done in self?.thumbnail(node, done: done) }
        preview.onButton = { [weak self] in self?.showPreview(force: true) }

        pathBar.pathStyle = .standard
        pathBar.target = self
        pathBar.action = #selector(pathClicked(_:))
        pathBar.focusRingType = .none
        status.font = .systemFont(ofSize: 11)
        status.textColor = .secondaryLabelColor
        status.lineBreakMode = .byTruncatingMiddle
        let statusBar = NSStackView(views: [status])
        statusBar.edgeInsets = NSEdgeInsets(top: 3, left: 10, bottom: 4, right: 10)

        loadingSpinner.style = .spinning
        loadingSpinner.controlSize = .small
        let cancel = NSButton(title: L("Cancel"), target: self, action: #selector(cancelLoading))
        loading.orientation = .horizontal
        loading.addArrangedSubview(loadingSpinner)
        loading.addArrangedSubview(loadingLabel)
        loading.addArrangedSubview(cancel)
        loading.edgeInsets = NSEdgeInsets(top: 6, left: 10, bottom: 6, right: 10)
        loading.isHidden = true

        center.orientation = .vertical
        center.spacing = 0
        center.alignment = .leading
        for v in [loading, pathBar, contentHost, statusBar] as [NSView] {
            center.addArrangedSubview(v)
            v.widthAnchor.constraint(equalTo: center.widthAnchor).isActive = true
        }
        pathBar.heightAnchor.constraint(equalToConstant: 24).isActive = true
        contentHost.setContentHuggingPriority(.defaultLow, for: .vertical)

        split.isVertical = true
        split.dividerStyle = .thin
        split.delegate = self
        split.autosaveName = "ArchiveWindowSplit"
        split.addArrangedSubview(sidebar.scroll)
        split.addArrangedSubview(center)
        split.addArrangedSubview(preview)
        split.setHoldingPriority(.defaultLow - 1, forSubviewAt: 1)
        split.setHoldingPriority(.defaultLow + 1, forSubviewAt: 0)
        split.setHoldingPriority(.defaultLow + 1, forSubviewAt: 2)
        w.contentView = split
    }

    func splitView(_ s: NSSplitView, constrainMinCoordinate p: CGFloat, ofSubviewAt i: Int) -> CGFloat { i == 0 ? 140 : p + 300 }
    func splitView(_ s: NSSplitView, canCollapseSubview v: NSView) -> Bool { v !== center }

    private func show(mode: ViewMode) {
        contentHost.subviews.forEach { $0.removeFromSuperview() }
        let v: NSView
        switch mode {
        case .list, .outline:
            list.outlineMode = mode == .outline
            v = list.scroll
        case .columns: v = columns.view
        case .icons: v = icons.scroll
        }
        v.frame = contentHost.bounds
        v.autoresizingMask = [.width, .height]
        contentHost.addSubview(v)
    }

    /// The window's options from the settings (G-A9.10, G-A11.8).
    func applySettings() {
        let s = currentSettings
        window?.level = s.floatOnTop ? .floating : .normal
        window?.tabbingMode = s.openInTabs ? .preferred : .automatic
        list.apply(s)
        updateTitle()
        refresh()
    }

    private func updateTitle() {
        guard let w = window else { return }
        w.representedURL = url
        // A split set is named as one: "x.7z (3 parts)" (G-A3.13).
        if setTitle == nil { setTitle = ((try? VolumeSet.find(url)) ?? nil)?.title ?? "" }
        let name = setTitle?.isEmpty == false ? setTitle! : url.lastPathComponent
        w.title = currentSettings.fullPathInTitle ? url.deletingLastPathComponent().path + "/" + name : name
        if let b = browser, b.isNested || !b.folder.isRoot {
            w.subtitle = b.pathParts.dropFirst().map(\.title).joined(separator: " › ")
        } else {
            w.subtitle = ""
        }
    }

    // MARK: Loading (G-A3.29)

    func load(keepState: Bool = false) {
        loadCancel?.cancel()
        editStates.removeAll()
        let token = CancelToken()
        loadCancel = token
        loading.isHidden = false
        loadingSpinner.startAnimation(nil)
        loadingLabel.stringValue = L("Reading contents…")
        let target = url, pw = passwords
        let keeper = host?.keeper
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            do {
                func list(_ p: [String]) throws -> ArchiveTree {
                    try ArchiveListing.load(target, passwords: p, cancel: token, progress: { n in
                        DispatchQueue.main.async { self?.loadingLabel.stringValue = L("Reading contents… %d items", n) }
                    }, partial: { t in
                        DispatchQueue.main.async { if self?.browser == nil { self?.loaded(t, partial: true) } }
                    })
                }
                // Given, kept and saved passwords, then the prompt (G-A3.30, G-A5.11).
                guard let keeper, let (tree, used) = try keeper.run(target, given: pw, list) else {
                    DispatchQueue.main.async { if self?.browser == nil { self?.close() } }
                    return
                }
                DispatchQueue.main.async {
                    guard let self, !token.isCancelled else { return }
                    self.passwords = used
                    self.loaded(tree, partial: false, keepState: keepState)
                }
            } catch let e as ArchiveError {
                DispatchQueue.main.async { self?.failed(e, token: token) }
            } catch {
                DispatchQueue.main.async { self?.failed(.other(error.localizedDescription), token: token) }
            }
        }
    }

    private func loaded(_ tree: ArchiveTree, partial: Bool, keepState: Bool = false) {
        if !partial { loading.isHidden = true; loadingSpinner.stopAnimation(nil); startWatching() }
        if let b = browser {
            b.reload(tree)
        } else {
            let b = ArchiveBrowser(tree: tree, passwords: passwords, settings: currentSettings, layout: startLayout)
            b.onChange = { [weak self] in self?.refresh() }
            b.onLeaveLevel = { [weak self] folder in
                if self?.host?.editWatcher.holds(folder) != true { self?.host?.entryCache.discard(folder) }
            }
            browser = b
            show(mode: b.layout.viewMode)
            list.setColumns(b.layout)
            setPanes()
        }
        if !partial, let f = startFolder {
            startFolder = nil
            if let n = tree.node(at: f) { browser?.go(to: n, record: false) }
        }
        if !partial, let s = startSelect, let n = tree.node(at: s) {
            startSelect = nil
            if let p = n.parent { browser?.go(to: p, record: false) }
            browser?.selection = [n]
        }
        sidebar.reload()
        refresh()
        if !partial, !tree.warnings.isEmpty, browser?.layout.showInfo == false { status.toolTip = tree.warnings.joined(separator: "\n") }
    }

    private func failed(_ e: ArchiveError, token: CancelToken) {
        loading.isHidden = true
        loadingSpinner.stopAnimation(nil)
        switch e {
        case .passwordRequired, .wrongPassword:
            let retry: Bool
            if case .wrongPassword = e { retry = true } else { retry = false }
            if let p = host?.gateway.askPassword(archiveName: url.lastPathComponent, retry: retry) {
                passwords = [p]
                load()
            } else if browser == nil {
                close()
            }
        case .cancelled:
            if browser == nil { close() } else { status.stringValue = L("Reading was stopped; the list is incomplete.") }
        default:
            if browser == nil {
                _ = host?.gateway.ask(Question(title: L("“%@” can't be opened", url.lastPathComponent), text: e.message, buttons: [L("OK")], warning: true))
                close()
            } else {
                status.stringValue = e.message
            }
        }
    }

    @objc func cancelLoading() { loadCancel?.cancel() }

    // MARK: Watching the file (G-A11.10, G-A13.25)

    private func startWatching() {
        stopWatching()
        guard watchPause == 0 else { return }
        let fd = Darwin.open(url.path, O_EVTONLY)
        guard fd >= 0 else { return }
        watchFD = fd
        let src = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: [.write, .extend, .delete, .rename, .attrib], queue: .main)
        src.setEventHandler { [weak self] in self?.fileChanged(src.data) }
        src.setCancelHandler { Darwin.close(fd) }
        src.resume()
        watcher = src
    }

    private func stopWatching() { watcher?.cancel(); watcher = nil; watchFD = -1 }

    /// Our own changes don't count as "changed by another app".
    func pauseWatching() { watchPause += 1; stopWatching() }
    func resumeWatching() {
        watchPause = max(0, watchPause - 1)
        if watchPause == 0 { startWatching() }
    }

    private func fileChanged(_ events: DispatchSource.FileSystemEvent) {
        if events.contains(.rename) || events.contains(.delete) {
            // Follow a rename: the open file tells where it went.
            var buf = [CChar](repeating: 0, count: Int(MAXPATHLEN))
            if watchFD >= 0, fcntl(watchFD, F_GETPATH, &buf) != -1 {
                let now = String(cString: buf)
                if now != url.path, !now.contains("/.Trash/"), FileManager.default.fileExists(atPath: now) {
                    url = URL(fileURLWithPath: now)
                    updateTitle()
                    return
                }
            }
            // Another app saved it by replacing the file: watch the new one and read it again.
            if FileManager.default.fileExists(atPath: url.path) {
                startWatching()
                editStates.removeAll()
                load(keepState: true)
                return
            }
            status.stringValue = L("The archive was moved to the Trash or deleted.")
            stopWatching()
            return
        }
        guard !reloadPending, watchPause == 0 else { return }
        reloadPending = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
            self?.reloadPending = false
            self?.load(keepState: true)
        }
    }

    // MARK: Showing the state

    func refresh() {
        guard let b = browser else { return }
        switch b.layout.viewMode {
        case .list, .outline: list.reload()
        case .columns: columns.reload()
        case .icons: icons.reload()
        }
        let parts = b.pathParts
        pathBar.pathItems = parts.map { p in
            let i = NSPathControlItem()
            i.title = p.title
            i.image = NSImage(systemSymbolName: p.path.isEmpty ? "archivebox" : "folder", accessibilityDescription: nil)
            return i
        }
        status.stringValue = statusLine(b)
            + (b.tree.isPartial ? "  ·  " + L("incomplete listing") : "")
        if searchField?.stringValue != b.search { searchField?.stringValue = b.search }
        sidebar.follow()
        updateTitle()
        selectionChanged()
    }

    /// "n items, x · Read-only · ⚠︎ 2 warnings": the read-only reason is the tooltip (G-A4.21).
    private func statusLine(_ b: ArchiveBrowser) -> String {
        var line = b.status(sizes: currentSettings.sizeStyle)
        if b.tree.isPartial == false, case .readOnly(let why) = levelEditability {
            line += "  ·  " + L("Read-only")
            status.toolTip = why
        } else {
            status.toolTip = b.tree.warnings.isEmpty ? nil : b.tree.warnings.joined(separator: "\n")
        }
        if !b.tree.warnings.isEmpty { line += "  ·  ⚠︎ " + (b.tree.warnings.count == 1 ? L("1 warning (Info)") : L("%d warnings (Info)", b.tree.warnings.count)) }
        return line
    }

    private func setPanes() {
        guard let b = browser else { return }
        if split.subviews.count == 3 {
            sidebar.scroll.isHidden = !b.layout.showSidebar
            preview.isHidden = !(b.layout.showPreview || b.layout.showInfo)
            split.adjustSubviews()
            if b.layout.showSidebar { split.setPosition(CGFloat(b.layout.sidebarWidth), ofDividerAt: 0) }
            if !preview.isHidden { split.setPosition(split.bounds.width - CGFloat(b.layout.previewWidth), ofDividerAt: 1) }
        }
        pathBar.isHidden = !b.layout.showPathBar
        status.superview?.isHidden = !b.layout.showStatusBar
    }

    func selectionChanged() {
        guard let b = browser else { return }
        if !(b.layout.showStatusBar) { } else {
            status.stringValue = statusLine(b)
        }
        if b.layout.showPreview || b.layout.showInfo { schedulePreview() }
        if QLPreviewPanel.sharedPreviewPanelExists(), QLPreviewPanel.shared().isVisible { prepareQuickLook(reload: true) }
    }

    // MARK: Preview pane (G-A4.1)

    private func schedulePreview() {
        previewTicket += 1
        let t = previewTicket
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
            guard let self, t == self.previewTicket else { return }
            self.showPreview(force: false)
        }
    }

    private func showPreview(force: Bool) {
        guard let b = browser else { return }
        let sel = b.selection
        let info: NSAttributedString?
        if b.layout.showInfo {
            if sel.count == 1 { info = InfoText.attributed(InfoText.rows(entry: sel[0])) }
            else { info = InfoText.attributed(InfoText.rows(archive: b.tree), extra: b.tree.warnings, comment: b.tree.archiveComment) }
        } else { info = nil }
        if let old = previewFolder { host?.entryCache.discard(old); previewFolder = nil }
        guard b.layout.showPreview, sel.count == 1, !sel[0].isFolder || sel[0].isPackage, sel[0].warning == nil else {
            preview.show(nil, note: b.layout.showPreview ? (sel.isEmpty ? L("Select an item to preview it.") : (sel.count > 1 ? L("%d items selected", sel.count) : nil)) : nil, info: info)
            return
        }
        let n = sel[0]
        let limit = Int64(currentSettings.previewLimitMB) << 20
        if !force, (n.size ?? 0) > limit {
            preview.show(nil, note: L("“%@” is large.", n.name), info: info, button: L("Preview (%@)", ListFormat.size(n.size, style: .rounded)))
            return
        }
        preview.show(nil, note: L("Preparing preview…"), info: info)
        let ticket = previewTicket
        take([n], ask: false) { [weak self] got in
            guard let self, ticket == self.previewTicket else { if let g = got { self?.host?.entryCache.discard(g.folder) }; return }
            guard let got else { self.preview.show(nil, note: L("This item can't be previewed."), info: info); return }
            self.previewFolder = got.folder
            self.preview.show(got.urls[0], note: nil, info: info)
        }
    }

    /// Passwords that opened the outer archive or its items so far.
    var knownPasswords: [String] { browser?.levels.first?.passwords ?? passwords }

    // MARK: Taking entries out

    /// Takes nodes out of the current level into the cache, off the main thread. An archive whose list is open but
    /// whose items are locked (a zip) has no password yet: the kept and saved passwords are tried, then the prompt,
    /// and the one that works stays with the window. `ask: false` (preview pane, thumbnails) never prompts.
    /// Cancelling the prompt ends the request quietly: `done` isn't called.
    func take(_ nodes: [ArchiveNode], whole: Bool = false, ask: Bool = true, done: @escaping ((folder: URL, urls: [URL])?) -> Void) {
        guard let b = browser, let cache = host?.entryCache else { done(nil); return }
        let level = b.level, depth = b.levels.count - 1, s = currentSettings
        let keeper = ask ? host?.keeper : nil
        let paths = nodes.map(\.path)
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            do {
                let got = try Self.takeOut(paths, level: level, cache: cache, keeper: keeper, settings: s, whole: whole) { used in
                    DispatchQueue.main.async { self?.browser?.setPasswords(used, depth: depth) }
                }
                DispatchQueue.main.async { done(got) }
            } catch ArchiveError.cancelled {
                return
            } catch {
                DispatchQueue.main.async { done(nil) }
            }
        }
    }

    /// One take, through the password keeper when there is one. Throws `.cancelled` when the prompt is cancelled.
    private static func takeOut(_ paths: [String], level: ArchiveBrowser.Level, cache: EntryCache, keeper: PasswordKeeper?,
                                settings s: ArchiverCore.Settings, whole: Bool = false,
                                learned: ([String]) -> Void) throws -> (folder: URL, urls: [URL]) {
        guard let keeper else { return try cache.take(paths, from: level.url, settings: s, passwords: level.passwords, whole: whole) }
        guard let (got, used) = try keeper.run(level.url, given: level.passwords, {
            try cache.take(paths, from: level.url, settings: s, passwords: $0, whole: whole)
        }) else { throw ArchiveError.cancelled }
        if used != level.passwords { learned(used) }
        return got
    }

    func writePromise(_ node: ArchiveNode, to dest: URL) throws {
        guard let b = browser, let cache = host?.entryCache else { return }
        let depth = b.levels.count - 1
        let got = try Self.takeOut([node.path], level: b.level, cache: cache, keeper: host?.keeper, settings: currentSettings) { [weak self] used in
            DispatchQueue.main.async { self?.browser?.setPasswords(used, depth: depth) }
        }
        defer { cache.discard(got.folder) }
        try FileManager.default.moveItem(at: got.urls[0], to: dest)
    }

    private func thumbnail(_ node: ArchiveNode, done: @escaping (NSImage?) -> Void) {
        take([node], ask: false) { [weak self] got in
            guard let got else { done(nil); return }
            let img = NSImage(contentsOf: got.urls[0])
            self?.host?.entryCache.discard(got.folder)
            done(img)
        }
    }

    func icon(for node: ArchiveNode, size: CGFloat) -> NSImage {
        let key = node.isFolder && !node.isPackage ? "/folder" : node.fileExtension
        if let i = iconCache[key] { return i }
        let type: UTType = node.isFolder && !node.isPackage ? .folder : (UTType(filenameExtension: node.fileExtension) ?? .data)
        let i = NSWorkspace.shared.icon(for: type)
        iconCache[key] = i
        return i
    }

    // MARK: Opening (G-A4.8–A4.11, G-A3.31)

    func openSelected() {
        guard let b = browser else { return }
        let sel = b.selection
        if sel.count > 8, host?.gateway.ask(Question(title: L("Open %d items?", sel.count), text: L("Each one opens in its app."), buttons: [L("Open"), L("Cancel")])) != 0 { return }
        for n in sel.prefix(sel.count == 1 ? 1 : 50) { open(n) }
    }

    func openParent() { browser?.goUp() }

    func open(_ n: ArchiveNode) {
        guard let b = browser, n.warning == nil else {
            if let w = n.warning { _ = host?.gateway.ask(Question(title: n.name, text: w, buttons: [L("OK")], warning: true)) }
            return
        }
        switch b.decide(n, settings: currentSettings) {
        case .folder: b.go(to: n)
        case .nested: enterNested(n)
        case .extract: extract(.selected)
        case .preview: view(n)
        case .quickLook: b.selection = [n]; quickLookToggle()
        case .open(let whole, let program, let app):
            if program {
                let q = Question(title: L("“%@” is a program", n.name),
                                 text: L("Programs and scripts from archives can harm your Mac. Open it only if you trust where the archive came from."),
                                 buttons: [L("Cancel"), L("Open")], warning: true)
                guard host?.gateway.ask(q) == 1 else { return }
            }
            take([n], whole: whole) { [weak self] got in
                guard let self, let got else { self?.cantTake(n); return }
                if !whole { self.watchEdits(of: [n], got: got) }
                if let app { self.host?.gateway.openWith(got.urls, app: app) } else { self.host?.gateway.openItem(got.urls[0]) }
            }
        }
    }

    private func cantTake(_ n: ArchiveNode) {
        _ = host?.gateway.ask(Question(title: L("“%@” couldn't be opened", n.name), text: L("It couldn't be taken out of the archive."), buttons: [L("OK")], warning: true))
    }

    private func enterNested(_ n: ArchiveNode) {
        guard let b = browser, let cache = host?.entryCache else { return }
        loading.isHidden = false
        loadingSpinner.startAnimation(nil)
        loadingLabel.stringValue = L("Opening “%@”…", n.name)
        let level = b.level, depth = b.levels.count - 1, s = currentSettings, keeper = host?.keeper
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let result = Result { () -> ((folder: URL, url: URL), ArchiveTree) in
                let got = try Self.takeOut([n.path], level: level, cache: cache, keeper: keeper, settings: s) { used in
                    DispatchQueue.main.async { self?.browser?.setPasswords(used, depth: depth) }
                }
                do {
                    return ((got.folder, got.urls[0]), try ArchiveListing.load(got.urls[0], passwords: level.passwords))
                } catch {
                    cache.discard(got.folder)
                    throw error
                }
            }
            DispatchQueue.main.async {
                guard let self else { return }
                self.loading.isHidden = true
                self.loadingSpinner.stopAnimation(nil)
                switch result {
                case .success(let (got, tree)):
                    try? b.enter(n, take: { _ in got }, load: { _ in (tree, level.passwords) })
                case .failure(let e):
                    let msg = (e as? ArchiveError)?.message ?? e.localizedDescription
                    _ = self.host?.gateway.ask(Question(title: L("“%@” can't be opened", n.name), text: msg, buttons: [L("OK")], warning: true))
                }
            }
        }
    }

    /// The built-in viewer (G-A4.5, G-A4.6): pictures in the picture viewer, everything else as text or hex.
    func view(_ n: ArchiveNode) {
        guard let b = browser else { return }
        if UTType(filenameExtension: n.fileExtension)?.conforms(to: .image) == true {
            let images = b.rows.filter { !$0.isFolder && UTType(filenameExtension: $0.fileExtension)?.conforms(to: .image) == true }
            let v = ImageViewerController(nodes: images, start: images.firstIndex(of: n) ?? 0) { [weak self] node, done in
                self?.take([node]) { got in done(got?.urls.first) }
            }
            keep(v)
            return
        }
        take([n]) { [weak self] got in
            guard let self, let got else { self?.cantTake(n); return }
            self.keep(TextViewerController(url: got.urls[0], title: n.name))
        }
    }

    private func keep(_ c: NSWindowController) {
        viewers.append(c)
        NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: c.window, queue: .main) { [weak self] _ in
            self?.viewers.removeAll { $0 === c }
        }
        c.showWindow(nil)
    }

    // MARK: Quick Look (G-A4.3)

    func quickLookToggle() {
        let p = QLPreviewPanel.shared()!
        if p.isVisible { p.orderOut(nil) } else { prepareQuickLook(reload: false); p.makeKeyAndOrderFront(nil) }
    }

    private func prepareQuickLook(reload: Bool) {
        guard let b = browser else { return }
        let nodes = b.selection.filter { $0.warning == nil && (!$0.isFolder || $0.isPackage) }
        if let f = qlFolder { host?.entryCache.discard(f); qlFolder = nil }
        qlURLs = []
        guard !nodes.isEmpty else { QLPreviewPanel.shared()?.reloadData(); return }
        take(nodes) { [weak self] got in
            guard let self, let got else { return }
            self.qlFolder = got.folder
            self.qlURLs = got.urls
            QLPreviewPanel.shared()?.reloadData()
        }
    }

    override func acceptsPreviewPanelControl(_ panel: QLPreviewPanel!) -> Bool { true }
    override func beginPreviewPanelControl(_ panel: QLPreviewPanel!) { panel.dataSource = self; panel.delegate = self }
    override func endPreviewPanelControl(_ panel: QLPreviewPanel!) {
        panel.dataSource = nil; panel.delegate = nil
        if let f = qlFolder { host?.entryCache.discard(f); qlFolder = nil }
    }
    func numberOfPreviewItems(in panel: QLPreviewPanel!) -> Int { qlURLs.count }
    func previewPanel(_ panel: QLPreviewPanel!, previewItemAt index: Int) -> QLPreviewItem! { qlURLs[index] as NSURL }

    // MARK: Context menu (G-A3.22)

    func contextMenu() -> NSMenu {
        let m = NSMenu()
        func add(_ title: String, _ sel: Selector, _ key: String = "", _ mods: NSEvent.ModifierFlags = .command) {
            let i = NSMenuItem(title: title, action: sel, keyEquivalent: key)
            i.keyEquivalentModifierMask = mods
            i.target = self
            m.addItem(i)
        }
        add(L("Open"), #selector(openEntry(_:)))
        let with = NSMenuItem(title: L("Open With"), action: nil, keyEquivalent: "")
        with.submenu = openWithMenu()
        m.addItem(with)
        add(L("Quick Look"), #selector(quickLook(_:)), "y")
        add(L("View as Text"), #selector(viewAsText(_:)))
        m.addItem(.separator())
        add(L("Extract Selected…"), #selector(extractSelected(_:)), "e")
        add(L("Extract Selected Here"), #selector(extractSelectedHere(_:)))
        add(L("Extract Selected to Desktop"), #selector(extractSelectedToDesktop(_:)))
        m.addItem(.separator())
        add(L("Edit"), #selector(editEntry(_:)))
        m.addItem(.separator())
        add(L("Rename…"), #selector(renameEntry(_:)))
        add(L("Delete…"), #selector(deleteEntries(_:)), "\u{8}")
        add(L("New Folder…"), #selector(newFolder(_:)), "n", [.command, .shift])
        add(L("Add Files…"), #selector(addFiles(_:)), "a", [.command, .shift])
        add(L("Copy"), #selector(copy(_:)), "c")
        add(L("Copy To…"), #selector(copyTo(_:)))
        add(L("Move To…"), #selector(moveTo(_:)))
        m.addItem(.separator())
        add(L("Show Info"), #selector(showEntryInfo(_:)), "i")
        add(L("Copy Names"), #selector(copyNames(_:)))
        add(L("Copy Paths"), #selector(copyPaths(_:)), "c", [.command, .option])
        add(L("Compare…"), #selector(compareEntries(_:)))
        add(L("Print…"), #selector(printEntry(_:)), "p")
        return m
    }

    private func openWithMenu() -> NSMenu {
        let m = NSMenu()
        guard let n = browser?.selection.first else { return m }
        let type = UTType(filenameExtension: n.fileExtension) ?? .data
        for app in NSWorkspace.shared.urlsForApplications(toOpen: type).prefix(12) {
            let i = NSMenuItem(title: FileManager.default.displayName(atPath: app.path), action: #selector(openWithApp(_:)), keyEquivalent: "")
            i.representedObject = app.path
            i.image = NSWorkspace.shared.icon(forFile: app.path)
            i.image?.size = NSSize(width: 16, height: 16)
            i.target = self
            m.addItem(i)
        }
        m.addItem(.separator())
        let other = NSMenuItem(title: L("Other…"), action: #selector(openWithOther(_:)), keyEquivalent: "")
        other.target = self
        m.addItem(other)
        return m
    }

    @objc func openWithApp(_ sender: NSMenuItem) {
        guard let app = sender.representedObject as? String else { return }
        openForEditing(app: app)
    }

    /// Opening in a chosen app is how entries get edited: say first when the archive can't take the changes.
    private func openForEditing(app: String?) {
        guard let nodes = browser?.selection.filter({ !$0.isFolder && $0.warning == nil }), !nodes.isEmpty else { return }
        if case .readOnly(let why) = levelEditability {
            let q = Question(title: L("Changes can't be saved into “%@”", browser?.level.name ?? ""),
                             text: why + " " + L("You can still look at the items, or save them elsewhere from the other app."),
                             buttons: [L("Open Anyway"), L("Cancel")])
            guard host?.gateway.ask(q) == 0 else { return }
        }
        take(nodes) { [weak self] got in
            guard let self, let got else { return }
            self.watchEdits(of: nodes, got: got)
            if let app { self.host?.gateway.openWith(got.urls, app: app) } else { got.urls.forEach { self.host?.gateway.openItem($0) } }
        }
    }

    /// Entries opened in another app from a changeable archive are watched; saving one offers to update the
    /// archive (G-A4.12). Copies of read-only archives aren't watched.
    func watchEdits(of nodes: [ArchiveNode], got: (folder: URL, urls: [URL])) {
        guard canEdit, let b = browser, nodes.count == got.urls.count else { return }
        let target = EditTarget(levels: b.levels.map { EditTarget.Level(url: $0.url, entryPath: $0.entryPath, password: $0.passwords.first) })
        for (n, u) in zip(nodes, got.urls) where !n.isFolder {
            host?.editWatcher.watch(file: u, cacheFolder: got.folder, target: target, entryPath: n.path)
        }
    }

    /// "Edit": opens the selection in the chosen editor (Settings › Files), or the app macOS would use.
    @objc func editEntry(_ sender: Any?) {
        let editor = currentSettings.editorApp
        openForEditing(app: editor.isEmpty ? nil : editor)
    }

    @objc func openWithOther(_ sender: Any?) {
        guard let app = host?.gateway.chooseFiles(message: L("Choose an app."), folders: false).first else { return }
        let i = NSMenuItem(); i.representedObject = app.path
        openWithApp(i)
    }

    // MARK: Actions (menus and toolbar)

    @objc func openEntry(_ sender: Any?) { openSelected() }
    @objc func quickLook(_ sender: Any?) { quickLookToggle() }
    @objc func viewAsText(_ sender: Any?) { if let n = browser?.selection.first { view(n) } }
    @objc func goBack(_ sender: Any?) { browser?.goBack() }
    @objc func goForward(_ sender: Any?) { browser?.goForward() }
    @objc func goEnclosing(_ sender: Any?) { browser?.goUp() }
    @objc func goRoot(_ sender: Any?) { browser?.goRoot() }
    @objc func goToFolder(_ sender: Any?) {
        guard let b = browser, let p = host?.gateway.askText(title: L("Go to the folder:"), text: L("A path inside the archive, such as docs/images."), value: b.folder.path) else { return }
        if !b.go(toPath: p) { NSSound.beep(); status.stringValue = L("There is no folder “%@” in the archive.", p) }
    }
    @objc func pathClicked(_ sender: NSPathControl) {
        guard let b = browser, let item = sender.clickedPathItem, let i = sender.pathItems.firstIndex(of: item) else { return }
        let parts = b.pathParts
        guard parts.indices.contains(i) else { return }
        b.go(depth: parts[i].depth, path: parts[i].path)
    }

    @objc func setViewMode(_ sender: Any?) {
        guard let b = browser else { return }
        let tag = (sender as? NSMenuItem)?.tag ?? (sender as? NSSegmentedControl)?.selectedSegment ?? 0
        b.layout.viewMode = ViewMode.allCases[max(0, min(3, tag))]
        show(mode: b.layout.viewMode)
        if b.layout.viewMode == .list || b.layout.viewMode == .outline { list.setColumns(b.layout) }
        refresh()
    }
    @objc func toggleFlat(_ sender: Any?) {
        guard let b = browser else { return }
        if !b.layout.flat, b.folder.descendants().count > 20_000 {
            let q = Question(title: L("Show all %d items in one list?", b.folder.descendants().count), text: L("This may take a moment."), buttons: [L("Show"), L("Cancel")])
            guard host?.gateway.ask(q) == 0 else { return }
        }
        b.layout.flat.toggle()
        if b.layout.flat, !b.layout.columns.contains(.path) { b.layout.columns.append(.path); list.setColumns(b.layout) }
        refresh()
    }
    @objc func toggleHidden(_ sender: Any?) { browser?.showHidden.toggle(); refresh() }
    @objc func togglePackages(_ sender: Any?) { browser?.expandPackages.toggle(); sidebar.reload(); refresh() }
    @objc func toggleSidebar(_ sender: Any?) { browser?.layout.showSidebar.toggle(); setPanes() }
    @objc func togglePreviewPane(_ sender: Any?) { browser?.layout.showPreview.toggle(); setPanes(); selectionChanged() }
    @objc func toggleInfoPane(_ sender: Any?) { browser?.layout.showInfo.toggle(); setPanes(); selectionChanged() }
    @objc func togglePathBar(_ sender: Any?) { browser?.layout.showPathBar.toggle(); setPanes() }
    @objc func toggleStatusBar(_ sender: Any?) { browser?.layout.showStatusBar.toggle(); setPanes() }
    @objc func toggleFloat(_ sender: Any?) { window?.level = window?.level == .floating ? .normal : .floating }
    @objc func reloadArchive(_ sender: Any?) { load(keepState: true) }

    @objc func showArchiveInfo(_ sender: Any?) {
        guard let b = browser else { return }
        InfoWindows.show(title: b.level.name, rows: InfoText.rows(archive: b.tree), warnings: b.tree.warnings, comment: b.tree.archiveComment)
    }
    @objc func showEntryInfo(_ sender: Any?) {
        guard let b = browser else { return }
        if b.selection.isEmpty { showArchiveInfo(sender); return }
        for n in b.selection.prefix(5) { InfoWindows.show(title: n.name, rows: InfoText.rows(entry: n), warnings: n.warning.map { [$0] } ?? [], comment: n.comment) }
    }

    // Extracting from the window (G-A2.36).
    private func extract(_ scope: ArchiveBrowser.ExtractScope, to dest: ExtractPlan.Destination? = nil) {
        guard let b = browser, let host else { return }
        var p = host.plan()
        let (only, strip) = b.extractSelection(scope)
        p.options.only = only
        p.options.stripPrefix = strip
        if only != nil {
            // A selection never moves the archive afterwards, and lands without an extra folder.
            p.archiveAfter = .leave
            p.options.folderRule = (only?.count ?? 0) > 1 && strip == nil ? .whenNeeded : .never
        }
        p.options.passwords = b.level.passwords
        if let dest { p.destination = dest } else if b.isNested { p.destination = .folder(b.hereFolder) }
        host.extract(b.level.url, plan: p)
    }
    /// Copy To / Move To (G-A4.20): the selection straight into a folder, without an extra folder around it.
    func extractSelection(to dest: URL, then: ((Bool) -> Void)?) {
        guard let b = browser, let host else { return }
        var p = host.plan()
        let (only, strip) = b.extractSelection(.selected)
        p.options.only = only
        p.options.stripPrefix = strip
        p.archiveAfter = .leave
        p.options.folderRule = .never
        p.options.passwords = b.level.passwords
        p.destination = .folder(dest)
        let job = host.extractJob(b.level.url, plan: p)
        job.onFinish = { outcome in
            if case .extracted(let r, _) = outcome { then?(r.problems.isEmpty) } else { then?(false) }
        }
    }
    @objc func extractSelected(_ sender: Any?) { extract(browser?.selection.isEmpty == false ? .selected : .all, to: .ask) }
    @objc func extractSelectedHere(_ sender: Any?) { extract(browser?.selection.isEmpty == false ? .selected : .all) }
    @objc func extractSelectedToDesktop(_ sender: Any?) {
        extract(browser?.selection.isEmpty == false ? .selected : .all, to: .folder(FileManager.default.urls(for: .desktopDirectory, in: .userDomainMask)[0]))
    }
    @objc func extractShown(_ sender: Any?) { extract(.shown, to: .ask) }
    @objc func extractAllFromWindow(_ sender: Any?) { extract(.all) }
    @objc func extractWithOptions(_ sender: Any?) { if let b = browser, !b.isNested { host?.showExtractWindow([b.outermost]) } }
    @objc func testCurrent(_ sender: Any?) { if let b = browser { host?.test(b.level.url) } }

    /// Show Checksums… (G-A7.3): the selected files, the files in selected folders, or everything when nothing is
    /// selected.
    @objc func showChecksums(_ sender: Any?) {
        guard let b = browser, let host else { return }
        var paths: [String] = []
        for n in b.selection {
            if n.isFolder { paths += n.descendants().filter { !$0.isFolder }.map(\.path) } else { paths.append(n.path) }
        }
        if !b.selection.isEmpty, paths.isEmpty {
            _ = host.gateway.ask(Question(title: L("The selected folders hold no files"), text: L("Checksums are made of files."), buttons: [L("OK")]))
            return
        }
        let model = ChecksumsModel(archive: b.level.url, paths: paths, passwords: b.level.passwords, settings: host.settings, gateway: host.gateway)
        let title = paths.count == 1 ? L("Checksums of “%@”", (paths[0] as NSString).lastPathComponent)
                  : paths.isEmpty ? L("Checksums of “%@”", b.level.name) : L("Checksums of %d items in “%@”", paths.count, b.level.name)
        ChecksumsWindows.show(model, title: title)
    }

    @objc func copyNames(_ sender: Any?) { if let b = browser { host?.gateway.copyText(b.copyText(paths: false)) } }
    @objc func copyPaths(_ sender: Any?) { if let b = browser { host?.gateway.copyText(b.copyText(paths: true)) } }
    @objc override func selectAll(_ sender: Any?) { browser?.selectAll() }
    @objc func selectNone(_ sender: Any?) { browser?.selectNone() }
    @objc func invertSelection(_ sender: Any?) { browser?.invertSelection() }
    @objc func selectByName(_ sender: Any?) {
        guard let p = host?.gateway.askText(title: L("Select by Name"), text: L("Names or patterns such as *.jpg; report*, separated by semicolons."), value: "*.") else { return }
        browser?.select(pattern: p)
    }
    @objc func selectSameKind(_ sender: Any?) { browser?.selectSameKind() }

    @objc func compareEntries(_ sender: Any?) {
        guard let b = browser, let host else { return }
        let files = b.selection.filter { !$0.isFolder }
        if files.count == 2 {
            take(files) { [weak self] got in
                guard let got else { return }
                if !host.gateway.compare(got.urls[0], got.urls[1], app: self?.currentSettings.compareApp ?? "") { self?.noCompareTool() }
            }
        } else if files.count == 1, let disk = host.gateway.chooseFiles(message: L("Choose a file to compare with “%@”.", files[0].name), folders: false).first {
            take(files) { [weak self] got in
                guard let got else { return }
                if !host.gateway.compare(got.urls[0], disk, app: self?.currentSettings.compareApp ?? "") { self?.noCompareTool() }
            }
        } else {
            NSSound.beep()
        }
    }
    private func noCompareTool() {
        _ = host?.gateway.ask(Question(title: L("No compare app"), text: L("Choose a compare app in Settings › Files, or install Xcode's developer tools for FileMerge."), buttons: [L("OK")]))
    }

    @objc func printEntry(_ sender: Any?) {
        guard let n = browser?.selection.first(where: { !$0.isFolder }) else { NSSound.beep(); return }
        take([n]) { [weak self] got in if let got { self?.host?.gateway.printFile(got.urls[0]) } }
    }

    @objc func exportListing(_ sender: Any?) {
        guard let b = browser, let w = window else { return }
        let panel = NSSavePanel()
        let popup = NSPopUpButton()
        let styles: [(String, ListingExport.Style, String)] = [(L("CSV (commas)"), .csvComma, "csv"), (L("CSV (semicolons)"), .csvSemicolon, "csv"),
                                                              (L("Tab-separated"), .tsv, "tsv"), (L("Plain text"), .text, "txt"), (L("Web page (HTML)"), .html, "html")]
        for s in styles { popup.addItem(withTitle: s.0) }
        let encodings: [(String, String.Encoding)] = [(L("UTF-8"), .utf8), (L("UTF-16"), .utf16)]
        let encodingPopup = NSPopUpButton()
        for e in encodings { encodingPopup.addItem(withTitle: e.0) }
        let acc = NSStackView(views: [NSTextField(labelWithString: L("Format:")), popup,
                                      NSTextField(labelWithString: L("Text encoding:")), encodingPopup])
        acc.edgeInsets = NSEdgeInsets(top: 8, left: 8, bottom: 8, right: 8)
        panel.accessoryView = acc
        panel.nameFieldStringValue = (b.level.name as NSString).deletingPathExtension + " listing.csv"
        panel.beginSheetModal(for: w) { r in
            guard r == .OK, var dest = panel.url else { return }
            let s = styles[max(0, popup.indexOfSelectedItem)]
            if dest.pathExtension.lowercased() != s.2 { dest = dest.deletingPathExtension().appendingPathExtension(s.2) }
            let encoding = encodings[max(0, encodingPopup.indexOfSelectedItem)].1
            try? b.export(style: s.1).write(to: dest, atomically: true, encoding: encoding)
        }
    }

    /// Report of the contents (G-A12.10): to a file, the clipboard or the printer.
    @objc func makeReport(_ sender: Any?) {
        guard let b = browser else { return }
        let q = Question(title: L("Report of “%@”", b.level.name), text: L("The shown columns of the listed items, in the current order."),
                         buttons: [L("Save…"), L("Copy"), L("Print…"), L("Cancel")])
        switch host?.gateway.ask(q) {
        case 0: exportListing(sender)
        case 1: host?.gateway.copyText(b.export(style: .text))
        case 2:
            let v = NSTextView(frame: NSRect(x: 0, y: 0, width: 540, height: 700))
            v.string = b.export(style: .text)
            v.font = .userFixedPitchFont(ofSize: 9)
            NSPrintOperation(view: v).run()
        default: break
        }
    }

    // The archive file itself (G-A3.28).
    @objc func showArchiveInFinder(_ sender: Any?) { if let b = browser { host?.gateway.reveal([b.outermost]) } }
    @objc func moveArchiveToTrash(_ sender: Any?) {
        guard let b = browser else { return }
        do { stopWatching(); try host?.gateway.trash(b.outermost); close() } catch { startWatching(); NSSound.beep() }
    }
    @objc func renameArchive(_ sender: Any?) {
        guard let b = browser, let name = host?.gateway.askText(title: L("Rename Archive"), text: L("A new name for “%@”:", b.outermost.lastPathComponent), value: b.outermost.lastPathComponent),
              !name.isEmpty, name != b.outermost.lastPathComponent else { return }
        let dest = b.outermost.deletingLastPathComponent().appendingPathComponent(SafePath.cleanLeaf(name))
        guard !FileManager.default.fileExists(atPath: dest.path) else {
            _ = host?.gateway.ask(Question(title: L("“%@” already exists", dest.lastPathComponent), text: L("Choose another name."), buttons: [L("OK")], warning: true))
            return
        }
        do {
            try FileManager.default.moveItem(at: b.outermost, to: dest)
            url = dest
            startFolder = b.isNested ? nil : b.folder.path
            browser = nil
            load()
        } catch { NSSound.beep() }
    }

    // Bookmarks, places, find (G-A3.26, G-A3.27, G-A3.15).
    @objc func addBookmark(_ sender: Any?) {
        guard let b = browser, let host else { return }
        let bm = b.bookmark()
        guard let name = host.gateway.askText(title: L("Add to Favourites"), text: L("A name for this place:"), value: bm.name), !name.isEmpty else { return }
        var x = bm; x.name = name
        host.settings.value.bookmarks.append(x)
        sidebar.reload()
    }
    func openBookmark(_ bm: ArchiveBookmark) {
        if bm.archive == browser?.outermost.path, let n = browser?.tree.node(at: bm.folder) { browser?.go(to: n); return }
        host?.openArchiveWindow(URL(fileURLWithPath: bm.archive), folder: bm.folder, select: nil, layout: nil)
    }
    func openArchive(_ u: URL) { host?.browse([u]) }
    @objc func addPlace(_ sender: Any?) {
        guard let host, let f = host.gateway.chooseFolder(message: L("Choose a folder whose archives the sidebar lists.")) else { return }
        if !host.settings.value.archivePlaces.contains(f.path) { host.settings.value.archivePlaces.append(f.path) }
        sidebar.reload()
    }
    @objc func showFindWindow(_ sender: Any?) { host?.showFind(archive: browser?.isNested == true ? nil : browser?.outermost, passwords: passwords) }
    @objc func focusSearch(_ sender: Any?) { window?.makeFirstResponder(searchField) }

    // Saved layouts (G-A11.9).
    @objc func saveLayout(_ sender: Any?) {
        guard let b = browser, let host, let name = host.gateway.askText(title: L("Save Layout"), text: L("A name for this window layout:"), value: ""), !name.isEmpty else { return }
        var l = b.layout
        l.frame = window?.frameDescriptor ?? ""
        host.settings.value.savedLayouts[name] = l
    }
    @objc func loadLayout(_ sender: NSMenuItem) {
        guard let b = browser, let name = sender.representedObject as? String, let l = currentSettings.savedLayouts[name] else { return }
        b.layout = l
        if !l.frame.isEmpty { window?.setFrame(from: l.frame) }
        show(mode: l.viewMode)
        list.setColumns(l)
        setPanes()
        refresh()
    }
    @objc func clearLayouts(_ sender: Any?) { host?.settings.value.savedLayouts = [:] }
    @objc func useAsDefaultLayout(_ sender: Any?) { if let b = browser { host?.settings.value.layout = b.layout } }

    override func cancelOperation(_ sender: Any?) {
        if let b = browser, !b.search.isEmpty { b.search = ""; return }
        if currentSettings.escapeCloses { close() }
    }

    // Search (G-A3.14).
    func controlTextDidChange(_ n: Notification) {
        guard let f = n.object as? NSSearchField else { return }
        browser?.search = f.stringValue
    }
    @objc func searchScopeChanged(_ sender: NSMenuItem) { browser?.searchWholeArchive = sender.tag == 1 }

    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        guard let b = browser else { return false }
        let hasSel = !b.selection.isEmpty
        switch item.action {
        case #selector(goBack(_:)): return b.canGoBack
        case #selector(goForward(_:)): return b.canGoForward
        case #selector(goEnclosing(_:)): return b.canGoUp
        case #selector(goRoot(_:)): return !b.folder.isRoot
        case #selector(openEntry(_:)), #selector(copyNames(_:)), #selector(copyPaths(_:)), #selector(selectSameKind(_:)), #selector(showEntryInfo(_:)):
            return hasSel
        case #selector(viewAsText(_:)), #selector(printEntry(_:)): return b.selection.contains { !$0.isFolder }
        case #selector(compareEntries(_:)): let f = b.selection.filter { !$0.isFolder }.count; return f == 1 || f == 2
        case #selector(setViewMode(_:)): item.state = item.tag == ViewMode.allCases.firstIndex(of: b.layout.viewMode) ? .on : .off
        case #selector(toggleFlat(_:)): item.state = b.layout.flat ? .on : .off
        case #selector(toggleHidden(_:)): item.state = b.showHidden ? .on : .off
        case #selector(togglePackages(_:)): item.state = b.expandPackages ? .on : .off
        case #selector(toggleSidebar(_:)): item.title = b.layout.showSidebar ? L("Hide Sidebar") : L("Show Sidebar")
        case #selector(togglePreviewPane(_:)): item.title = b.layout.showPreview ? L("Hide Preview") : L("Show Preview")
        case #selector(toggleInfoPane(_:)): item.title = b.layout.showInfo ? L("Hide Info Pane") : L("Show Info Pane")
        case #selector(togglePathBar(_:)): item.title = b.layout.showPathBar ? L("Hide Path Bar") : L("Show Path Bar")
        case #selector(toggleStatusBar(_:)): item.title = b.layout.showStatusBar ? L("Hide Status Bar") : L("Show Status Bar")
        case #selector(toggleFloat(_:)): item.state = window?.level == .floating ? .on : .off
        case #selector(renameArchive(_:)), #selector(moveArchiveToTrash(_:)), #selector(extractWithOptions(_:)): return !b.isNested || item.action == #selector(moveArchiveToTrash(_:))
        // Editing (M6): only where the archive can be changed.
        case #selector(addFiles(_:)), #selector(newFolder(_:)), #selector(newTextFile(_:)), #selector(deleteMacFiles(_:)), #selector(deleteMatching(_:)):
            return canEdit
        case #selector(paste(_:)): return canEdit
        case #selector(deleteEntries(_:)), #selector(moveTo(_:)): return canEdit && hasSel
        case #selector(renameEntry(_:)), #selector(replaceTextInNames(_:)): return canEdit && b.selection.contains { $0.warning == nil }
        case #selector(editComment(_:)): return canEdit && levelEditability.format == .zip
        case #selector(setArchivePassword(_:)):
            if case .writable(_, true) = levelEditability { item.title = L("Change Password…") } else { item.title = L("Set Password…") }
            return canEdit && [.zip, .sevenZip].contains(levelEditability.format)
        case #selector(removeArchivePassword(_:)):
            if case .writable(_, true) = levelEditability { return true }
            return false
        case #selector(copy(_:)), #selector(copyTo(_:)): return hasSel
        case #selector(editEntry(_:)): return b.selection.contains { !$0.isFolder }
        default: break
        }
        return true
    }

    // MARK: Toolbar (G-A3.1, G-A11.2, G-A9.19)

    private enum TB {
        static let nav = NSToolbarItem.Identifier("nav")
        static let extract = NSToolbarItem.Identifier("extract")
        static let test = NSToolbarItem.Identifier("test")
        static let info = NSToolbarItem.Identifier("info")
        static let quickLook = NSToolbarItem.Identifier("quicklook")
        static let view = NSToolbarItem.Identifier("view")
        static let sidebar = NSToolbarItem.Identifier("sidebarToggle")
        static let preview = NSToolbarItem.Identifier("previewToggle")
        static let share = NSToolbarItem.Identifier("share")
        static let search = NSToolbarItem.Identifier("search")
        static let find = NSToolbarItem.Identifier("find")
        static let up = NSToolbarItem.Identifier("up")
        static let add = NSToolbarItem.Identifier("add")
        static let delete = NSToolbarItem.Identifier("delete")
    }

    func toolbarDefaultItemIdentifiers(_ t: NSToolbar) -> [NSToolbarItem.Identifier] {
        [TB.sidebar, TB.nav, .flexibleSpace, TB.add, TB.extract, TB.delete, TB.test, TB.quickLook, TB.info, TB.view, TB.share, TB.search]
    }
    func toolbarAllowedItemIdentifiers(_ t: NSToolbar) -> [NSToolbarItem.Identifier] {
        [TB.nav, TB.up, TB.add, TB.delete, TB.extract, TB.test, TB.info, TB.quickLook, TB.view, TB.sidebar, TB.preview, TB.share, TB.search, TB.find, .space, .flexibleSpace]
    }

    func toolbar(_ t: NSToolbar, itemForItemIdentifier id: NSToolbarItem.Identifier, willBeInsertedIntoToolbar flag: Bool) -> NSToolbarItem? {
        func button(_ label: String, _ symbol: String, _ sel: Selector) -> NSToolbarItem {
            let i = NSToolbarItem(itemIdentifier: id)
            i.label = label
            i.paletteLabel = label
            i.toolTip = label
            i.image = NSImage(systemSymbolName: symbol, accessibilityDescription: label)
            i.target = self
            i.action = sel
            return i
        }
        switch id {
        case TB.nav:
            let g = NSToolbarItemGroup(itemIdentifier: id, images: [NSImage(systemSymbolName: "chevron.left", accessibilityDescription: L("Back"))!,
                                                                    NSImage(systemSymbolName: "chevron.right", accessibilityDescription: L("Forward"))!],
                                       selectionMode: .momentary, labels: [L("Back"), L("Forward")], target: self, action: #selector(navClicked(_:)))
            g.label = L("Back/Forward")
            g.paletteLabel = L("Back/Forward")
            return g
        case TB.up: return button(L("Enclosing Folder"), "arrow.up", #selector(goEnclosing(_:)))
        case TB.extract:
            let m = NSMenuToolbarItem(itemIdentifier: id)
            m.label = L("Extract"); m.paletteLabel = L("Extract")
            m.image = NSImage(systemSymbolName: "arrow.down.doc", accessibilityDescription: L("Extract"))
            m.target = self; m.action = #selector(extractSelectedHere(_:))
            m.toolTip = L("Extract the selection (or everything) next to the archive")
            let menu = NSMenu()
            for (t, s) in [(L("Extract Here"), #selector(extractSelectedHere(_:))), (L("Extract To…"), #selector(extractSelected(_:))),
                           (L("Extract to Desktop"), #selector(extractSelectedToDesktop(_:))), (L("Extract Shown Items…"), #selector(extractShown(_:))),
                           (L("Extract All"), #selector(extractAllFromWindow(_:))), (L("Extract with Options…"), #selector(extractWithOptions(_:)))] {
                let i = NSMenuItem(title: t, action: s, keyEquivalent: ""); i.target = self; menu.addItem(i)
            }
            m.menu = menu
            m.showsIndicator = true
            return m
        case TB.test: return button(L("Test"), "checkmark.seal", #selector(testCurrent(_:)))
        case TB.add: return button(L("Add"), "plus", #selector(addFiles(_:)))
        case TB.delete: return button(L("Delete"), "trash", #selector(deleteEntries(_:)))
        case TB.info: return button(L("Info"), "info.circle", #selector(showEntryInfo(_:)))
        case TB.quickLook: return button(L("Quick Look"), "eye", #selector(quickLook(_:)))
        case TB.sidebar: return button(L("Sidebar"), "sidebar.left", #selector(toggleSidebar(_:)))
        case TB.preview: return button(L("Preview"), "sidebar.right", #selector(togglePreviewPane(_:)))
        case TB.find: return button(L("Find"), "doc.text.magnifyingglass", #selector(showFindWindow(_:)))
        case TB.view:
            let images = ["list.bullet", "list.bullet.indent", "rectangle.split.3x1", "square.grid.2x2"].map { NSImage(systemSymbolName: $0, accessibilityDescription: nil)! }
            let g = NSToolbarItemGroup(itemIdentifier: id, images: images, selectionMode: .selectOne,
                                       labels: ViewMode.allCases.map(\.label), target: self, action: #selector(viewGroupClicked(_:)))
            g.label = L("View"); g.paletteLabel = L("View")
            g.selectedIndex = ViewMode.allCases.firstIndex(of: browser?.layout.viewMode ?? currentSettings.layout.viewMode) ?? 0
            return g
        case TB.share:
            let s = NSSharingServicePickerToolbarItem(itemIdentifier: id)
            s.label = L("Share"); s.paletteLabel = L("Share")
            s.delegate = self
            return s
        case TB.search:
            let s = NSSearchToolbarItem(itemIdentifier: id)
            s.searchField.delegate = self
            s.searchField.placeholderString = L("Search")
            let menu = NSMenu()
            for (i, t) in [L("This Folder"), L("Whole Archive")].enumerated() {
                let m = NSMenuItem(title: t, action: #selector(searchScopeChanged(_:)), keyEquivalent: ""); m.tag = i; m.target = self; menu.addItem(m)
            }
            s.searchField.searchMenuTemplate = menu
            searchField = s.searchField
            return s
        default: return nil
        }
    }

    @objc func navClicked(_ sender: NSToolbarItemGroup) { sender.selectedIndex == 0 ? browser?.goBack() : browser?.goForward() }
    @objc func viewGroupClicked(_ sender: NSToolbarItemGroup) {
        let i = NSMenuItem(); i.tag = sender.selectedIndex
        setViewMode(i)
    }

    // MARK: Window

    func windowWillClose(_ n: Notification) {
        stopWatching()
        history.clear()
        undo.removeAllActions()
        loadCancel?.cancel()
        if let f = previewFolder { host?.entryCache.discard(f) }
        if let f = qlFolder { host?.entryCache.discard(f) }
        if let b = browser { while b.isNested { b.goUp() } }
        host?.archiveWindowClosed(self)
    }

    func windowDidResize(_ n: Notification) { rememberPanes() }

    private func rememberPanes() {
        guard let b = browser, split.subviews.count == 3 else { return }
        if !sidebar.scroll.isHidden { b.layout.sidebarWidth = Double(sidebar.scroll.frame.width) }
        if !preview.isHidden { b.layout.previewWidth = Double(preview.frame.width) }
    }
    func splitViewDidResizeSubviews(_ n: Notification) { rememberPanes() }

    /// Where the window is, to reopen it at the next launch (G-A9.16).
    func saved() -> SavedWindow? {
        guard var s = browser?.saved() else { return nil }
        s.layout.frame = window?.frameDescriptor ?? ""
        return s
    }
}

extension ArchiveWindowController: NSSharingServicePickerToolbarItemDelegate {
    func items(for item: NSSharingServicePickerToolbarItem) -> [Any] { browser.map { [$0.outermost] } ?? [] }
}
