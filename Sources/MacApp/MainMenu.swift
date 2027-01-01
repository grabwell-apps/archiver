import AppKit
import ArchiverCore

/// The menu bar (G-A11.11–A11.17). Archive-window commands go through the responder chain, so they work on the
/// front archive window and are dimmed without one.
enum MainMenu {
    static func build(target: AppDelegate) -> NSMenu {
        let bar = NSMenu()
        let name = AppIdentity.name

        func item(_ title: String, _ action: Selector?, _ key: String = "", _ mods: NSEvent.ModifierFlags = .command, to t: AnyObject? = nil) -> NSMenuItem {
            let i = NSMenuItem(title: title, action: action, keyEquivalent: key)
            i.keyEquivalentModifierMask = mods
            i.target = t
            return i
        }
        func submenu(_ title: String, _ items: [NSMenuItem]) -> NSMenu {
            let m = NSMenu(title: title)
            items.forEach(m.addItem)
            let top = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            top.submenu = m
            bar.addItem(top)
            return m
        }

        // App menu.
        let services = NSMenu(title: L("Services"))
        let servicesItem = item(L("Services"), nil)
        servicesItem.submenu = services
        NSApp?.servicesMenu = services
        _ = submenu(name, [
            item(L("About %@", name), #selector(AppDelegate.showAbout(_:)), to: target),
            .separator(),
            item(L("Check for Updates…"), #selector(AppDelegate.checkForUpdates(_:)), to: target),
            .separator(),
            item(L("Settings…"), #selector(AppDelegate.showSettings(_:)), ",", to: target),
            item(L("Install Command-Line Tool…"), #selector(AppDelegate.installCommandLineTool(_:)), to: target),
            .separator(),
            servicesItem,
            .separator(),
            item(L("Hide %@", name), #selector(NSApplication.hide(_:)), "h"),
            item(L("Hide Others"), #selector(NSApplication.hideOtherApplications(_:)), "h", [.command, .option]),
            item(L("Show All"), #selector(NSApplication.unhideAllApplications(_:))),
            .separator(),
            item(L("Quit %@", name), #selector(NSApplication.terminate(_:)), "q"),
        ])

        let compressPresets = NSMenu(title: L("Compress with Preset"))
        compressPresets.delegate = target.dynamicMenus
        target.dynamicMenus.compressPresetsMenu = compressPresets
        let compressPresetsItem = item(L("Compress with Preset"), nil); compressPresetsItem.submenu = compressPresets
        let recent = NSMenu(title: L("Open Recent"))
        recent.delegate = target.dynamicMenus
        target.dynamicMenus.recentMenu = recent
        let recentItem = item(L("Open Recent"), nil); recentItem.submenu = recent
        let W = ArchiveWindowController.self
        _ = submenu(L("File"), [
            item(L("New Archive…"), #selector(AppDelegate.newArchive(_:)), "n", to: target),
            item(L("Open Archive…"), #selector(AppDelegate.openDocument(_:)), "o", to: target),
            item(L("Open as Archive…"), #selector(AppDelegate.openAsArchive(_:)), "o", [.command, .control], to: target),
            recentItem,
            item(L("Extract Archive…"), #selector(AppDelegate.extractWithDefaults(_:)), "o", [.command, .shift], to: target),
            item(L("Compress…"), #selector(AppDelegate.compressItems(_:)), "n", [.command, .option], to: target),
            compressPresetsItem,
            item(L("Assistant…"), #selector(AppDelegate.showAssistant(_:)), to: target),
            .separator(),
            item(L("Close Window"), #selector(NSWindow.performClose(_:)), "w"),
            item(L("Save a Copy…"), #selector(W.saveCopy(_:)), "s", [.command, .shift]),
            .separator(),
            item(L("Show Archive in Finder"), #selector(W.showArchiveInFinder(_:)), "r", [.command, .option]),
            item(L("Rename Archive…"), #selector(W.renameArchive(_:))),
            item(L("Move Archive to Trash"), #selector(W.moveArchiveToTrash(_:)), "\u{8}", [.command, .option]),
            .separator(),
            item(L("Export Listing…"), #selector(W.exportListing(_:))),
            item(L("Report…"), #selector(W.makeReport(_:))),
            item(L("Print…"), #selector(W.printEntry(_:)), "p"),
        ])

        _ = submenu(L("Edit"), [
            item(L("Undo"), Selector(("undo:")), "z"),
            item(L("Redo"), Selector(("redo:")), "z", [.command, .shift]),
            .separator(),
            item(L("Cut"), #selector(NSText.cut(_:)), "x"),
            item(L("Copy"), #selector(NSText.copy(_:)), "c"),
            item(L("Paste"), #selector(NSText.paste(_:)), "v"),
            item(L("Select All"), #selector(NSText.selectAll(_:)), "a"),
            item(L("Select None"), #selector(W.selectNone(_:)), "a", [.command, .option]),
            item(L("Invert Selection"), #selector(W.invertSelection(_:)), "i", [.command, .shift]),
            item(L("Select by Name…"), #selector(W.selectByName(_:))),
            item(L("Select Same Kind"), #selector(W.selectSameKind(_:))),
            .separator(),
            item(L("Copy Names"), #selector(W.copyNames(_:))),
            item(L("Copy Paths"), #selector(W.copyPaths(_:)), "c", [.command, .option]),
            .separator(),
            item(L("Find"), #selector(W.focusSearch(_:)), "f"),
            item(L("Find in Archives…"), #selector(AppDelegate.showFindWindowFromMenu(_:)), "f", [.command, .shift], to: target),
        ])

        let layouts = NSMenu(title: L("Layouts"))
        layouts.delegate = target.dynamicMenus
        target.dynamicMenus.layoutsMenu = layouts
        let layoutsItem = item(L("Layouts"), nil); layoutsItem.submenu = layouts
        var modes: [NSMenuItem] = []
        for (i, m) in ViewMode.allCases.enumerated() {
            let it = item(m.label, #selector(W.setViewMode(_:)), "\(i + 1)")
            it.tag = i
            modes.append(it)
        }
        _ = submenu(L("View"), modes + [
            .separator(),
            item(L("Flat List"), #selector(W.toggleFlat(_:))),
            item(L("Show Hidden Files"), #selector(W.toggleHidden(_:)), "h", [.command, .control]),
            item(L("Expand Packages"), #selector(W.togglePackages(_:)), "p", [.command, .control]),
            .separator(),
            item(L("Show Sidebar"), #selector(W.toggleSidebar(_:)), "s", [.command, .control]),
            item(L("Show Preview"), #selector(W.togglePreviewPane(_:)), "p", [.command, .option]),
            item(L("Show Info Pane"), #selector(W.toggleInfoPane(_:)), "i", [.command, .control]),
            item(L("Show Path Bar"), #selector(W.togglePathBar(_:))),
            item(L("Show Status Bar"), #selector(W.toggleStatusBar(_:)), "/"),
            .separator(),
            item(L("Reload"), #selector(W.reloadArchive(_:)), "r"),
            item(L("Float on Top"), #selector(W.toggleFloat(_:))),
            layoutsItem,
            .separator(),
            item(L("Customize Toolbar…"), #selector(NSWindow.runToolbarCustomizationPalette(_:))),
            item(L("Enter Full Screen"), #selector(NSWindow.toggleFullScreen(_:)), "f", [.command, .control]),
        ])

        let favourites = NSMenu(title: L("Favourites"))
        favourites.delegate = target.dynamicMenus
        target.dynamicMenus.favouritesMenu = favourites
        let favouritesItem = item(L("Favourites"), nil); favouritesItem.submenu = favourites
        let up = String(Character(UnicodeScalar(NSUpArrowFunctionKey)!)), down = String(Character(UnicodeScalar(NSDownArrowFunctionKey)!))
        _ = submenu(L("Go"), [
            item(L("Back"), #selector(W.goBack(_:)), "["),
            item(L("Forward"), #selector(W.goForward(_:)), "]"),
            item(L("Enclosing Folder"), #selector(W.goEnclosing(_:)), up),
            item(L("Open"), #selector(W.openEntry(_:)), down),
            item(L("Top of Archive"), #selector(W.goRoot(_:)), up, [.command, .shift]),
            item(L("Go to Folder…"), #selector(W.goToFolder(_:)), "g", [.command, .shift]),
            .separator(),
            favouritesItem,
            item(L("Add to Favourites…"), #selector(W.addBookmark(_:)), "b"),
            item(L("Add Place to Sidebar…"), #selector(W.addPlace(_:))),
        ])

        let places = NSMenu(title: L("Extract to Place"))
        places.delegate = target.dynamicMenus
        target.dynamicMenus.placesMenu = places
        let placesItem = item(L("Extract to Place"), nil); placesItem.submenu = places
        let presets = NSMenu(title: L("Extract with Preset"))
        presets.delegate = target.dynamicMenus
        target.dynamicMenus.presetsMenu = presets
        let presetsItem = item(L("Extract with Preset"), nil); presetsItem.submenu = presets
        // The fixed destinations share one submenu, so the Archive menu fits on a laptop screen (desk test 4).
        let fixed = NSMenu(title: L("Extract To"))
        for i in [
            item(L("Folder Named After Archive"), #selector(AppDelegate.extractToNamedFolder(_:)), to: target),
            item(L("Desktop"), #selector(AppDelegate.extractToDesktop(_:)), to: target),
            item(L("Documents"), #selector(AppDelegate.extractToDocuments(_:)), to: target),
            item(L("Downloads"), #selector(AppDelegate.extractToDownloads(_:)), to: target),
            item(L("Last Folder"), #selector(AppDelegate.extractToLastFolder(_:)), to: target),
        ] { fixed.addItem(i) }
        let fixedItem = item(L("Extract To"), nil); fixedItem.submenu = fixed
        _ = submenu(L("Archive"), [
            item(L("Extract Selected…"), #selector(W.extractSelected(_:)), "e"),
            item(L("Extract Selected Here"), #selector(W.extractSelectedHere(_:))),
            item(L("Extract Shown Items…"), #selector(W.extractShown(_:))),
            item(L("Quick Look"), #selector(W.quickLook(_:)), "y"),
            item(L("View as Text"), #selector(W.viewAsText(_:))),
            item(L("Compare…"), #selector(W.compareEntries(_:))),
            item(L("Show Info"), #selector(W.showEntryInfo(_:)), "i"),
            item(L("Archive Info"), #selector(W.showArchiveInfo(_:)), "i", [.command, .option]),
            item(L("Test"), #selector(AppDelegate.testFrontOrChoose(_:)), "t", to: target),
            item(L("Show Checksums…"), #selector(AppDelegate.checksumsFrontOrChoose(_:)), "k", [.command, .option], to: target),
            .separator(),
            // M6: changing the archive.
            item(L("Add Files…"), #selector(W.addFiles(_:)), "a", [.command, .shift]),
            item(L("New Folder…"), #selector(W.newFolder(_:)), "n", [.command, .shift]),
            item(L("New Text File…"), #selector(W.newTextFile(_:))),
            item(L("Rename…"), #selector(W.renameEntry(_:))),
            item(L("Replace Text in Names…"), #selector(W.replaceTextInNames(_:))),
            item(L("Delete…"), #selector(W.deleteEntries(_:)), "\u{8}"),
            item(L("Delete Mac Files…"), #selector(W.deleteMacFiles(_:))),
            item(L("Delete Matching Items…"), #selector(W.deleteMatching(_:))),
            item(L("Edit"), #selector(W.editEntry(_:))),
            item(L("Copy To…"), #selector(W.copyTo(_:))),
            item(L("Move To…"), #selector(W.moveTo(_:))),
            item(L("Edit Comment…"), #selector(W.editComment(_:))),
            item(L("Comment Archives…"), #selector(AppDelegate.commentArchives(_:)), to: target),
            // M7: passwords (G-A5.19, G-A5.20).
            item(L("Set Password…"), #selector(W.setArchivePassword(_:))),
            item(L("Remove Password…"), #selector(W.removeArchivePassword(_:))),
            item(L("Check Password…"), #selector(W.checkArchivePassword(_:))),
            .separator(),
            item(L("Extract…"), #selector(AppDelegate.extractWithWindow(_:)), "e", [.command, .option], to: target),
            item(L("Extract Here"), #selector(AppDelegate.extractHere(_:)), to: target),
            fixedItem,
            placesItem,
            presetsItem,
            .separator(),
            item(L("Test Archive…"), #selector(AppDelegate.testArchive(_:)), "t", [.command, .shift], to: target),
        ])

        // G-A11.15: the tools.
        _ = submenu(L("Tools"), [
            item(L("Convert Archives…"), #selector(AppDelegate.convertArchives(_:)), "k", [.command, .shift], to: target),
            item(L("Analyse Before Compressing…"), #selector(AppDelegate.analyseItems(_:)), to: target),
            item(L("Scheduled Archiving…"), #selector(AppDelegate.showSchedules(_:)), to: target),
            .separator(),
            item(L("Repair Archive…"), #selector(AppDelegate.repairArchive(_:)), to: target),
            item(L("Benchmark…"), #selector(AppDelegate.showBenchmark(_:)), to: target),
            .separator(),
            item(L("Split File…"), #selector(AppDelegate.splitFile(_:)), to: target),
            item(L("Join Parts…"), #selector(AppDelegate.joinParts(_:)), to: target),
            .separator(),
            item(L("Find in Archives…"), #selector(AppDelegate.showFindWindowFromMenu(_:)), to: target),
        ])

        let window = submenu(L("Window"), [
            item(L("Minimize"), #selector(NSWindow.performMiniaturize(_:)), "m"),
            item(L("Zoom"), #selector(NSWindow.performZoom(_:))),
            .separator(),
            item(L("Jobs"), #selector(AppDelegate.showJobs(_:)), "0", [.command, .option], to: target),
            item(L("Drop Bar"), #selector(AppDelegate.toggleDropBar(_:)), to: target),
            item(L("Collection"), #selector(AppDelegate.showCollectionWindow(_:)), to: target),
            item(L("Collect Copied Items"), #selector(AppDelegate.toggleCollectMode(_:)), to: target),
            item(L("View Log"), #selector(AppDelegate.showTranscript(_:)), "l", to: target),
            .separator(),
            item(L("Bring All to Front"), #selector(NSApplication.arrangeInFront(_:))),
        ])
        NSApp?.windowsMenu = window

        let website = item(L("%@ Website", name), #selector(AppDelegate.openWebsite(_:)), to: target)
        let report = item(L("Report a Problem…"), #selector(AppDelegate.reportBug(_:)), to: target)
        let help = submenu(L("Help"), [
            item(L("%@ Help", name), #selector(AppDelegate.showHelpIndex(_:)), "?", to: target),
            item(L("Command-Line Tool"), #selector(AppDelegate.showCommandLineHelp(_:)), to: target),
            item(L("Troubleshooting"), #selector(AppDelegate.showTroubleshootingHelp(_:)), to: target),
            item(L("Release Notes"), #selector(AppDelegate.showReleaseNotes(_:)), to: target),
            .separator(),
            item(L("Save Diagnostic Report…"), #selector(AppDelegate.saveDiagnosticReport(_:)), to: target),
            item(L("Open Logs Folder"), #selector(AppDelegate.openLogsFolder(_:)), to: target),
            .separator(),
            website, report,
            item(L("Uninstalling %@…", name), #selector(AppDelegate.showUninstallHelp(_:)), to: target),
        ])
        website.isHidden = AppIdentity.homeURL == nil
        report.isHidden = AppIdentity.sourceURL == nil
        NSApp?.helpMenu = help
        return bar
    }
}

/// Menus whose items come from the settings (places and presets), rebuilt each time they open.
final class DynamicMenus: NSObject, NSMenuDelegate {
    weak var app: AppDelegate?
    weak var placesMenu: NSMenu?
    weak var presetsMenu: NSMenu?
    weak var compressPresetsMenu: NSMenu?
    weak var recentMenu: NSMenu?
    weak var layoutsMenu: NSMenu?
    weak var favouritesMenu: NSMenu?

    func menuNeedsUpdate(_ menu: NSMenu) {
        guard let app else { return }
        menu.removeAllItems()
        if menu === placesMenu {
            for p in app.settings.value.places {
                let i = NSMenuItem(title: (p as NSString).lastPathComponent, action: #selector(AppDelegate.extractToPlace(_:)), keyEquivalent: "")
                i.representedObject = p; i.target = app
                menu.addItem(i)
            }
            if menu.items.isEmpty {
                let i = NSMenuItem(title: L("Add places in Settings › Extracting"), action: nil, keyEquivalent: ""); i.isEnabled = false
                menu.addItem(i)
            }
        } else if menu === compressPresetsMenu {
            for p in app.settings.value.compressPresets {
                let i = NSMenuItem(title: p.name + (p.immediate ? "" : "…"), action: #selector(AppDelegate.compressWithPreset(_:)), keyEquivalent: "")
                i.representedObject = p.name; i.target = app
                menu.addItem(i)
            }
        } else if menu === recentMenu {
            for p in app.settings.value.recentArchives {
                let i = NSMenuItem(title: (p as NSString).lastPathComponent, action: #selector(AppDelegate.openRecent(_:)), keyEquivalent: "")
                i.representedObject = p; i.target = app
                i.toolTip = p
                let icon = NSWorkspace.shared.icon(forFile: p); icon.size = NSSize(width: 16, height: 16); i.image = icon
                menu.addItem(i)
            }
            if !menu.items.isEmpty { menu.addItem(.separator()) }
            let clear = NSMenuItem(title: L("Clear Menu"), action: #selector(AppDelegate.clearRecent(_:)), keyEquivalent: "")
            clear.target = app
            clear.isEnabled = !app.settings.value.recentArchives.isEmpty
            menu.addItem(clear)
        } else if menu === layoutsMenu {
            for name in app.settings.value.savedLayouts.keys.sorted() {
                let i = NSMenuItem(title: name, action: #selector(ArchiveWindowController.loadLayout(_:)), keyEquivalent: "")
                i.representedObject = name
                menu.addItem(i)
            }
            if !menu.items.isEmpty { menu.addItem(.separator()) }
            menu.addItem(NSMenuItem(title: L("Save Layout…"), action: #selector(ArchiveWindowController.saveLayout(_:)), keyEquivalent: ""))
            menu.addItem(NSMenuItem(title: L("Use as Default for New Windows"), action: #selector(ArchiveWindowController.useAsDefaultLayout(_:)), keyEquivalent: ""))
            menu.addItem(NSMenuItem(title: L("Clear Saved Layouts"), action: #selector(ArchiveWindowController.clearLayouts(_:)), keyEquivalent: ""))
        } else if menu === favouritesMenu {
            for (n, b) in app.settings.value.bookmarks.enumerated() {
                let i = NSMenuItem(title: b.name, action: #selector(AppDelegate.openFavourite(_:)), keyEquivalent: n < 9 ? "\(n + 1)" : "")
                i.keyEquivalentModifierMask = [.control]
                i.representedObject = b.id.uuidString; i.target = app
                i.toolTip = b.archive + (b.folder.isEmpty ? "" : " › " + b.folder)
                menu.addItem(i)
            }
            if menu.items.isEmpty {
                let i = NSMenuItem(title: L("No favourites yet (⌘B adds one)"), action: nil, keyEquivalent: ""); i.isEnabled = false
                menu.addItem(i)
            }
        } else if menu === presetsMenu {
            for p in app.settings.value.presets {
                let i = NSMenuItem(title: p.name, action: #selector(AppDelegate.extractWithPreset(_:)), keyEquivalent: "")
                i.representedObject = p.name; i.target = app
                menu.addItem(i)
            }
        }
    }
}
