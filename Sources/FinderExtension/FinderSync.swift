import AppKit
import ArchiverShared
import FinderSync

/// The Finder right-click items and toolbar button (G-A8.1 – G-A8.15). The extension only draws the menu the app
/// describes in its data folder (`Finder/menu.json`) and, when an item is chosen, writes the chosen paths to a
/// hand-off file and asks the app to act on it through its link. All the work happens in the app; nothing here
/// touches the files themselves.
@objc(FinderSyncExtension)
final class FinderSyncExtension: FIFinderSync {
    /// The items of the menu last shown, by tag (Finder copies menu items and keeps only the tag and title).
    private static var shown: [FinderMenuItem] = []
    private static var target = ""

    private let info = Bundle.main.infoDictionary ?? [:]
    private var appID: String { info["ArchiverAppBundleID"] as? String ?? "" }
    private var scheme: String { info["ArchiverURLScheme"] as? String ?? "" }
    private var folder: URL { SharedFolders.finder(bundleID: appID) }

    override init() {
        super.init()
        watchVolumes()
        let nc = NSWorkspace.shared.notificationCenter
        nc.addObserver(self, selector: #selector(volumesChanged), name: NSWorkspace.didMountNotification, object: nil)
        nc.addObserver(self, selector: #selector(volumesChanged), name: NSWorkspace.didUnmountNotification, object: nil)
    }

    @objc private func volumesChanged() { watchVolumes() }

    /// Every folder: the start disk and every mounted volume.
    private func watchVolumes() {
        var urls: Set<URL> = [URL(fileURLWithPath: "/")]
        for v in FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: nil, options: [.skipHiddenVolumes]) ?? [] { urls.insert(v) }
        FIFinderSyncController.default().directoryURLs = urls
    }

    private func spec() -> FinderMenuSpec? {
        (try? Data(contentsOf: folder.appendingPathComponent(SharedFolders.menuFile))).flatMap(FinderMenuSpec.read)
    }

    // MARK: Toolbar button (G-A8.15)

    override var toolbarItemName: String { spec()?.toolbarTitle ?? "Archive" }
    override var toolbarItemToolTip: String { spec()?.mainTitle ?? "" }
    override var toolbarItemImage: NSImage {
        NSImage(systemSymbolName: "archivebox", accessibilityDescription: nil) ?? NSImage()
    }

    // MARK: Menu

    override func menu(for menuKind: FIMenuKind) -> NSMenu? {
        let menu = NSMenu(title: "")
        guard let spec = spec() else { return menu }
        if menuKind == .toolbarItemMenu && !spec.toolbarButton { return menu }
        let c = FIFinderSyncController.default()
        let urls: [URL]
        switch menuKind {
        case .contextualMenuForItems, .toolbarItemMenu: urls = c.selectedItemURLs() ?? []
        case .contextualMenuForContainer: urls = []
        default: return menu
        }
        let target = c.targetedURL() ?? urls.first?.deletingLastPathComponent()
        FinderSyncExtension.target = target?.path ?? ""
        let external = (try? target?.resourceValues(forKeys: [.volumeIsInternalKey]))?.volumeIsInternal == false
        guard menuKind == .toolbarItemMenu || spec.shows(in: target?.path ?? "/", isExternal: external) else { return menu }
        let folders = Set(urls.filter(\.hasDirectoryPath).map(\.path))
        let sel = FinderMenuSpec.Selection(paths: urls.map(\.path), folders: folders)
        let (direct, inSubmenu) = spec.entries(for: sel)
        FinderSyncExtension.shown = []
        // The toolbar menu is the submenu itself.
        if menuKind == .toolbarItemMenu {
            for item in direct + inSubmenu { add(item, to: menu) }
            return menu
        }
        for item in direct { add(item, to: menu) }
        if !inSubmenu.isEmpty {
            let main = NSMenuItem(title: spec.mainTitle, action: nil, keyEquivalent: "")
            if !spec.mainSymbol.isEmpty { main.image = NSImage(systemSymbolName: spec.mainSymbol, accessibilityDescription: nil) }
            let sub = NSMenu(title: spec.mainTitle)
            for item in inSubmenu { add(item, to: sub) }
            main.submenu = sub
            menu.addItem(main)
        }
        return menu
    }

    private func add(_ item: FinderMenuItem, to menu: NSMenu) {
        let m = NSMenuItem(title: item.title, action: item.children == nil ? #selector(choose(_:)) : nil, keyEquivalent: "")
        if !item.symbol.isEmpty { m.image = NSImage(systemSymbolName: item.symbol, accessibilityDescription: nil) }
        if let kids = item.children {
            let sub = NSMenu(title: item.title)
            for k in kids { add(k, to: sub) }
            m.submenu = sub
        } else {
            m.tag = FinderSyncExtension.shown.count
            FinderSyncExtension.shown.append(item)
        }
        menu.addItem(m)
    }

    @objc private func choose(_ sender: NSMenuItem) {
        guard sender.tag >= 0, sender.tag < FinderSyncExtension.shown.count, !scheme.isEmpty else { return }
        let item = FinderSyncExtension.shown[sender.tag]
        let c = FIFinderSyncController.default()
        let paths = (c.selectedItemURLs() ?? []).map(\.path)
        let target = c.targetedURL()?.path ?? FinderSyncExtension.target
        let name = UUID().uuidString
        let dir = folder.appendingPathComponent(SharedFolders.handoffFolder)
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try FinderHandoff(action: item.action, argument: item.argument, target: target, paths: paths).encoded()
                .write(to: dir.appendingPathComponent(name + ".json"), options: .atomic)
        } catch { return }
        if let url = URL(string: "\(scheme)://finder?list=\(name)") { NSWorkspace.shared.open(url) }
    }
}
