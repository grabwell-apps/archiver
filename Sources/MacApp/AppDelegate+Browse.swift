import AppKit
import SwiftUI
import ArchiverCore

/// The archive window's side of the app (M5): opening windows, tabs, reuse, recent archives, reopening at launch,
/// the Find window and the Dock menu.
extension AppDelegate: ArchiveHost {
    func plan() -> ExtractPlan { runner.plan() }

    /// Opens archives in archive windows (G-A2.1). An archive already open comes to the front.
    func browse(_ urls: [URL]) {
        for u in urls where !ArchiveNaming.isDirectory(u) { openArchiveWindow(u, folder: nil, select: nil, layout: nil) }
    }

    func openArchiveWindow(_ url: URL, folder: String?, select: String?, layout: WindowLayout?) {
        settings.value.noteRecent(url)
        if let open = archiveWindows.first(where: { $0.url.standardizedFileURL == url.standardizedFileURL }) {
            open.showWindow(nil)
            if let folder, let b = open.browser, let n = b.tree.node(at: folder) { b.go(to: n) }
            return
        }
        // G-A9.10: reuse the front archive window for the next archive.
        let reuse = settings.value.reuseWindow ? archiveWindows.first(where: { $0.window?.isKeyWindow == true }) ?? archiveWindows.last : nil
        let frame = reuse?.window?.frameDescriptor
        let c = ArchiveWindowController(url: url, host: self, folder: folder, select: select, layout: layout ?? reuse?.browser?.layout)
        if let frame { c.window?.setFrame(from: frame) }
        archiveWindows.append(c)
        if let tabsWith = archiveWindows.dropLast().last?.window, settings.value.openInTabs, reuse == nil, let w = c.window {
            tabsWith.addTabbedWindow(w, ordered: .above)
        }
        c.showWindow(nil)
        reuse?.close()
        startWindow?.orderOut(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    func archiveWindowClosed(_ c: ArchiveWindowController) {
        DispatchQueue.main.async { [self] in
            archiveWindows.removeAll { $0 === c }
        }
    }

    /// Windows open at quit, to reopen at the next launch (G-A9.16).
    func rememberOpenWindows() {
        guard settings.value.reopenWindows else { settings.value.openWindows = []; return }
        settings.value.openWindows = archiveWindows.compactMap { $0.saved() }
    }

    /// Reopens last session's windows; false when there were none.
    func reopenWindows() -> Bool {
        let saved = settings.value.reopenWindows ? settings.value.openWindows : []
        settings.value.openWindows = []
        var any = false
        for s in saved where FileManager.default.fileExists(atPath: s.archive) {
            openArchiveWindow(URL(fileURLWithPath: s.archive), folder: s.folder.isEmpty ? nil : s.folder, select: nil, layout: s.layout)
            any = true
        }
        return any
    }

    /// The archive window of the key window, if any.
    var frontArchiveWindow: ArchiveWindowController? {
        archiveWindows.first { $0.window?.isKeyWindow == true } ?? archiveWindows.first { $0.window?.isMainWindow == true }
    }

    // MARK: Find in archives (G-A3.15)

    func showFind(archive: URL?, passwords: [String]) {
        let model = FindModel(archive: archive, folder: nil)
        model.passwords = passwords
        let view = FindView(m: model, reveal: { [weak self] hit in
            let parent = (hit.path as NSString).deletingLastPathComponent
            self?.openArchiveWindow(hit.archive, folder: parent.isEmpty ? nil : parent, select: hit.path, layout: nil)
        }, chooseFolder: { [weak self] in
            self?.gateway.chooseFolder(message: L("Choose a folder to search the archives in."))?.path
        })
        let w = NSWindow(contentViewController: NSHostingController(rootView: view))
        w.title = L("Find in Archives")
        w.styleMask.insert(.resizable)
        w.setContentSize(NSSize(width: 640, height: 520))
        w.isReleasedWhenClosed = false
        findWindow?.close()
        findWindow = NSWindowController(window: w)
        WindowPlacement.place(w)
        findWindow?.showWindow(nil)
    }

    @objc func showFindWindowFromMenu(_ sender: Any?) {
        if let f = frontArchiveWindow { f.showFindWindow(sender) } else { showFind(archive: nil, passwords: []) }
    }

    // MARK: Open Recent and the Dock menu (G-A3.25)

    @objc func openRecent(_ sender: NSMenuItem) {
        guard let p = sender.representedObject as? String else { return }
        guard FileManager.default.fileExists(atPath: p) else {
            settings.value.recentArchives.removeAll { $0 == p }
            _ = gateway.ask(Question(title: L("“%@” is no longer there", (p as NSString).lastPathComponent), text: L("It was removed from the list."), buttons: [L("OK")]))
            return
        }
        browse([URL(fileURLWithPath: p)])
    }

    @objc func clearRecent(_ sender: Any?) { settings.value.recentArchives = [] }

    /// Favourites menu (G-A11.16): ⌃1…⌃9 for the first nine.
    @objc func openFavourite(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String, let b = settings.value.bookmarks.first(where: { $0.id.uuidString == id }) else { return }
        guard FileManager.default.fileExists(atPath: b.archive) else {
            _ = gateway.ask(Question(title: L("“%@” is no longer there", (b.archive as NSString).lastPathComponent), text: b.archive, buttons: [L("OK")]))
            return
        }
        if let f = frontArchiveWindow, f.url.path == b.archive { f.openBookmark(b); return }
        openArchiveWindow(URL(fileURLWithPath: b.archive), folder: b.folder.isEmpty ? nil : b.folder, select: nil, layout: nil)
    }

    func applicationDockMenu(_ sender: NSApplication) -> NSMenu? {
        let m = NSMenu()
        for p in settings.value.recentArchives.prefix(10) {
            let i = NSMenuItem(title: (p as NSString).lastPathComponent, action: #selector(openRecent(_:)), keyEquivalent: "")
            i.representedObject = p
            i.target = self
            m.addItem(i)
        }
        return m
    }

    /// Test from the menu: the front archive window's archive, otherwise a chooser.
    @objc func testFrontOrChoose(_ sender: Any?) {
        if let f = frontArchiveWindow { f.testCurrent(sender) } else { testArchive(sender) }
    }

    /// Show Checksums… with no archive window in front: choose an archive, all its files are listed.
    @objc func checksumsFrontOrChoose(_ sender: Any?) {
        if let f = frontArchiveWindow { f.showChecksums(sender); return }
        guard let u = gateway.chooseFiles(message: L("Choose an archive to show the checksums of its files."), folders: false).first else { return }
        let model = ChecksumsModel(archive: u, paths: [], passwords: [], settings: settings, gateway: gateway)
        ChecksumsWindows.show(model, title: L("Checksums of “%@”", u.lastPathComponent))
    }
}
