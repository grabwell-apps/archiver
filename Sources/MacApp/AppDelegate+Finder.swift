import AppKit
import SwiftUI
import ArchiverCore

/// The Finder menu (M9): the app keeps the menu file the extension draws up to date, and carries out what was chosen
/// there. Every route follows the same settings as the app itself (G-A9.2).
extension AppDelegate {
    var finderFolder: URL { support.appendingPathComponent("Finder", isDirectory: true) }

    func startFinderMenu() {
        writeFinderMenu()
        settings.changed = { [weak self] new, old in
            self?.writeFinderMenu()
            self?.applyShellSettings(new, old)
        }
        collection.changed = { [weak self] in self?.writeFinderMenu() }
    }

    /// The menu and the Quick Look and Spotlight options, rewritten only when they changed.
    func writeFinderMenu() {
        let s = settings.value
        FinderMenuBuilder.write(FinderMenuBuilder.spec(s, collecting: collection.items.count), to: finderFolder)
        FinderMenuBuilder.writeOptions(FinderMenuBuilder.options(s), to: finderFolder)
    }

    // MARK: The app's link

    func installURLHandler() {
        NSAppleEventManager.shared().setEventHandler(self, andSelector: #selector(handleGetURL(_:reply:)),
                                                     forEventClass: AEEventClass(kInternetEventClass), andEventID: AEEventID(kAEGetURL))
    }

    @objc func handleGetURL(_ event: NSAppleEventDescriptor, reply: NSAppleEventDescriptor) {
        guard let s = event.paramDescriptor(forKeyword: keyDirectObject)?.stringValue, let url = URL(string: s) else { return }
        if !didFinishLaunching { launchedForJobs = true }
        _ = handleURL(url)
    }

    /// `scheme://finder?list=<uuid>`: a choice from the Finder menu or the command-line tool (a hand-off file the
    /// app reads and deletes). Other commands come from other apps and web pages, and ask first (G-A11.44,
    /// G-A10.37): `open`, `extract` (`to=` a folder), `test`, `compress` (`format=`), `convert` (`format=`) and
    /// `collect`, each with one or more `path=`.
    @discardableResult
    func handleURL(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == AppIdentity.urlScheme.lowercased(), let host = url.host?.lowercased() else { return false }
        let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        if host == "finder" {
            guard let name = query.first(where: { $0.name == "list" })?.value,
                  let h = FinderMenuBuilder.takeHandoff(name, from: finderFolder) else { return false }
            if settings.value.bringToFrontForJobs { NSApp.activate(ignoringOtherApps: true) }
            perform(h)
            return true
        }
        guard let h = Self.command(host, query) else { return false }
        if h.action != .open {
            guard settings.value.urlCommandsAllowed else { return false }
            let what = Self.describe(h)
            let q = Question(title: L("Allow another app to use {app}?"),
                             text: L("Another app or a web page asked {app} to %@.", what) + "\n\n" + h.paths.joined(separator: "\n")
                                + "\n\n" + L("Allow it only if you started this yourself."),
                             buttons: [L("Allow"), L("Don't Allow")], warning: true)
            guard gateway.ask(q) == 0 else { return false }
        }
        if settings.value.bringToFrontForJobs { NSApp.activate(ignoringOtherApps: true) }
        perform(h)
        return true
    }

    /// A URL command as a hand-off; nil when it isn't one or names no existing item.
    static func command(_ host: String, _ query: [URLQueryItem]) -> FinderHandoff? {
        let paths = query.filter { $0.name == "path" }.compactMap(\.value)
            .filter { $0.hasPrefix("/") && FileManager.default.fileExists(atPath: $0) }
        guard !paths.isEmpty else { return nil }
        let value = { (k: String) in query.first { $0.name == k }?.value }
        switch host {
        case "open": return FinderHandoff(action: .open, target: "", paths: paths)
        case "test": return FinderHandoff(action: .test, target: "", paths: paths)
        case "extract":
            if let to = value("to"), to.hasPrefix("/") { return FinderHandoff(action: .extractInto, target: to, paths: paths) }
            return FinderHandoff(action: .extractSmart, target: "", paths: paths)
        case "compress":
            let action: FinderAction
            switch value("format")?.lowercased() {
            case "zip": action = .compressZip
            case "7z": action = .compress7z
            case "tgz", "tar.gz": action = .compressTarGz
            case "txz", "tar.xz": action = .compressTarXz
            case "tzst", "tar.zst": action = .compressTarZst
            default: action = .compressDialog
            }
            return FinderHandoff(action: action, target: "", paths: paths)
        case "convert": return FinderHandoff(action: .convert, argument: value("format"), target: "", paths: paths)
        case "collect": return FinderHandoff(action: .collectAdd, target: "", paths: paths)
        default: return nil
        }
    }

    static func describe(_ h: FinderHandoff) -> String {
        let n = h.paths.count == 1 ? "“" + (h.paths[0] as NSString).lastPathComponent + "”" : L("%d items", h.paths.count)
        switch h.action {
        case .extractInto: return L("extract %@ into “%@”", n, h.target)
        case .extractSmart: return L("extract %@ next to it", n)
        case .test: return L("test %@", n)
        case .convert: return L("convert %@", n)
        case .collectAdd: return L("add %@ to the collection", n)
        default: return L("compress %@", n)
        }
    }

    // MARK: Carrying out a choice

    func perform(_ h: FinderHandoff) {
        let fm = FileManager.default
        let items = h.paths.map { URL(fileURLWithPath: $0) }.filter { fm.fileExists(atPath: $0.path) }
        let s = settings.value
        let archives = items.filter { !ArchiveNaming.isDirectory($0) }
        func quick(_ format: CreateFormat) {
            guard !items.isEmpty else { return }
            var plan = CompressPlan(items: items, preset: s.defaultPreset, settings: s)
            if plan.options.format != format { plan.options.format = format; plan.options.method = nil }
            compress(plan: plan)
        }
        switch h.action {
        case .extractSmart, .extractHere, .extractToFolder:
            for a in archives {
                var p = runner.plan()
                p.destination = .folder(a.deletingLastPathComponent())
                p.options.folderRule = h.action == .extractHere ? .never : h.action == .extractToFolder ? .always : .whenNeeded
                extract(a, plan: p)
            }
        case .extractInto:
            guard h.target.hasPrefix("/") else { return }
            for a in archives { extract(a, into: URL(fileURLWithPath: h.target)) }
        case .extractTo:
            guard !archives.isEmpty, let d = gateway.chooseFolder(message: archives.count == 1
                ? L("Choose where to put the contents of “%@”.", archives[0].lastPathComponent)
                : L("Choose where to put the contents of %d archives.", archives.count)) else { return }
            for a in archives { extract(a, into: d) }
        case .extractWithPreset:
            guard let preset = s.presets.first(where: { $0.name == h.argument }) else { return }
            for a in archives {
                var p = runner.plan()
                p.destination = .folder(a.deletingLastPathComponent())
                p.apply(preset)
                extract(a, plan: p)
            }
        case .compressZip: quick(.zip)
        case .compress7z: quick(.sevenZip)
        case .compressTarGz: quick(.tarGz)
        case .compressTarXz: quick(.tarXz)
        case .compressTarZst: quick(.tarZst)
        case .compressDialog: showCompressWindow(items)
        case .compressWithPreset:
            guard let preset = s.compressPresets.first(where: { $0.name == h.argument }), !items.isEmpty else { return }
            compress(items, preset: preset)
        case .compressPassword, .encryptDefault:
            guard !items.isEmpty else { return }
            var plan = CompressPlan(items: items, preset: s.defaultPreset, settings: s)
            if !plan.options.format.canEncrypt { plan.options.format = .zip; plan.options.method = nil }
            let name = items.count == 1 ? items[0].lastPathComponent : L("%d items", items.count)
            let pw: String?
            if h.action == .encryptDefault, let d = keeper.defaultPassword() { pw = d }
            else { pw = gateway.askNewPassword(archiveName: name) }
            guard let pw else { return }
            plan.options.password = pw
            compress(plan: plan)
        case .compressEmail:
            guard !items.isEmpty else { return }
            var plan = CompressPlan(items: items, preset: s.defaultPreset, settings: s)
            plan.mail = true
            compress(plan: plan)
        case .test: for a in archives { test(a) }
        case .open, .openAs: browse(archives)
        case .checksums:
            guard let u = archives.first else { return }
            let model = ChecksumsModel(archive: u, paths: [], passwords: [], settings: settings, gateway: gateway)
            ChecksumsWindows.show(model, title: L("Checksums of “%@”", u.lastPathComponent))
        case .convert: showConvertWindow(archives, format: h.argument.flatMap(CreateFormat.init(rawValue:)))
        case .collectStart:
            collection.start(items)
            showCollection()
        case .collectAdd:
            if collection.items.isEmpty { collection.start(items) } else { collection.add(items) }
            showCollection()
        case .collectCompress:
            showCollection()
        }
    }

    // MARK: Collection (G-A8.14)

    @objc func showCollectionWindow(_ sender: Any?) { showCollection() }

    func showCollection() {
        if SelfTest.isRunning { return }   // the self-test shows no window
        if collectionWindow == nil {
            let view = CollectionView(collection: collection, compress: { [weak self] in self?.compressCollection() },
                                      add: { [weak self] in
                                          guard let self else { return }
                                          self.collection.add(self.gateway.chooseFiles(message: L("Choose items to add to the collection."), folders: true))
                                      })
            let w = NSWindow(contentViewController: NSHostingController(rootView: view))
            w.title = L("Collection")
            w.setContentSize(NSSize(width: 420, height: 320))
            w.contentMinSize = NSSize(width: 320, height: 200)
            w.isReleasedWhenClosed = false
            w.setFrameAutosaveName("Collection")
            collectionWindow = NSWindowController(window: w)
        }
        collectionWindow?.showWindow(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    func compressCollection() {
        let items = collection.items.filter { FileManager.default.fileExists(atPath: $0.path) }
        guard !items.isEmpty else { return }
        showCompressWindow(items)
        collection.clear()
        collectionWindow?.close()
    }
}

/// Items gathered from several places for one archive. Kept for the session only.
final class Collection: ObservableObject {
    @Published private(set) var items: [URL] = []
    /// Collect mode (G-A1.9): files copied anywhere join the collection.
    @Published var collectMode = false
    var changed: (() -> Void)?

    func start(_ urls: [URL]) { items = []; add(urls) }

    func add(_ urls: [URL]) {
        let known = Set(items.map(\.standardizedFileURL))
        let new = urls.filter { !known.contains($0.standardizedFileURL) }
        guard !new.isEmpty else { return }
        items += new
        changed?()
    }

    func remove(_ urls: Set<URL>) {
        items.removeAll { urls.contains($0) }
        changed?()
    }

    func clear() {
        guard !items.isEmpty else { return }
        items = []
        changed?()
    }
}

struct CollectionView: View {
    @ObservedObject var collection: Collection
    let compress: () -> Void
    let add: () -> Void
    @State private var selection = Set<URL>()

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(collection.items.isEmpty ? L("Nothing collected yet. In Finder, right-click items and choose “Start Collecting Items for an Archive” or “Add to the Collection”.")
                                          : L("%@ from %@", itemCount(collection.items.count), folderCount(Set(collection.items.map { $0.deletingLastPathComponent() }).count)))
                .font(.callout).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            List(collection.items, id: \.self, selection: $selection) { u in
                HStack {
                    Image(nsImage: NSWorkspace.shared.icon(forFile: u.path)).resizable().frame(width: 16, height: 16)
                    Text(u.lastPathComponent)
                    Spacer()
                    Text(u.deletingLastPathComponent().path).foregroundStyle(.secondary).lineLimit(1).truncationMode(.head)
                }
            }
            .onDeleteCommand { collection.remove(selection); selection = [] }
            HStack {
                Button(L("Add…"), action: add)
                Button(L("Remove")) { collection.remove(selection); selection = [] }.disabled(selection.isEmpty)
                Button(L("Clear")) { collection.clear() }.disabled(collection.items.isEmpty)
                Spacer()
                Button(L("Compress…"), action: compress).keyboardShortcut(.defaultAction).disabled(collection.items.isEmpty)
            }
        }
        .padding(16)
        .frame(minWidth: 320, minHeight: 200)
    }
}

// MARK: Services (G-A8.20)

/// The Services in Info.plist (made from ArchiveTypes): files in, the same work as the Finder menu.
final class ServicesProvider: NSObject {
    weak var app: AppDelegate?
    init(app: AppDelegate) { self.app = app }

    private func run(_ action: FinderAction, _ pboard: NSPasteboard) {
        let urls = (pboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]) ?? []
        guard !urls.isEmpty, let app else { return }
        if !app.didFinishLaunching { app.launchedForJobs = true }
        app.perform(FinderHandoff(action: action, target: urls[0].deletingLastPathComponent().path, paths: urls.map(\.path)))
    }

    @objc func serviceCompress(_ pboard: NSPasteboard, userData: String?, error: AutoreleasingUnsafeMutablePointer<NSString>) { run(.compressZip, pboard) }
    @objc func serviceExtractHere(_ pboard: NSPasteboard, userData: String?, error: AutoreleasingUnsafeMutablePointer<NSString>) { run(.extractSmart, pboard) }
    @objc func serviceExtractTo(_ pboard: NSPasteboard, userData: String?, error: AutoreleasingUnsafeMutablePointer<NSString>) { run(.extractTo, pboard) }
    @objc func serviceOpen(_ pboard: NSPasteboard, userData: String?, error: AutoreleasingUnsafeMutablePointer<NSString>) { run(.open, pboard) }
}

extension AppDelegate {
    /// G-A8.23: after a few archives opened here, one question for that archive's type, never repeated.
    func nudgeDefault(for archive: URL) {
        var s = settings.value
        guard s.firstRunDone, !s.defaultNudgeAsked else { return }
        s.archivesOpened += 1
        settings.value.archivesOpened = s.archivesOpened
        guard s.archivesOpened >= 3 else { return }
        let lower = archive.lastPathComponent.lowercased()
        guard let type = ArchiveTypes.all().filter({ t in t.extensions.contains { lower.hasSuffix("." + $0) } })
                .max(by: { a, b in (a.extensions.map(\.count).max() ?? 0) < (b.extensions.map(\.count).max() ?? 0) }) else { return }
        let model = DefaultTypesModel(settings: settings, gateway: gateway)
        guard let row = model.rows.first(where: { $0.id == type.id }), !model.isOurs(row) else { return }
        settings.value.defaultNudgeAsked = true
        let ext = type.extensions[0]
        let q = Question(title: L("Open .%@ files with {app} from now on?", ext),
                         text: L("Double-clicking a .%@ file would then open it here. You can change this for every archive type in Settings › Integration.", ext),
                         buttons: [L("Use {app}"), L("No")])
        guard gateway.ask(q) == 0 else { return }
        model.set([type.id], ours: true)
        if let m = model.message { _ = gateway.ask(Question(title: L("macOS didn't allow the change"), text: m, buttons: [L("OK")])) }
    }
}
