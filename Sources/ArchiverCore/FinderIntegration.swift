@_exported import ArchiverShared
import Foundation

/// Turns the settings into the menu the Finder extension draws (G-A8.1 – G-A8.15), and writes it where the
/// extension reads it. Every title is worded here, so the extension needs no strings of its own.
public enum FinderMenuBuilder {
    public static let hiddenByDefault: [FinderAction] = [.extractHere, .compressTarXz, .compressTarZst, .encryptDefault, .convert, .collectStart]

    /// Every item the Settings checklist offers, in menu order (G-A8.10).
    public static var offered: [FinderAction] {
        FinderAction.allCases.filter { ![.collectAdd, .collectCompress, .extractInto].contains($0) }
    }

    /// The label in Settings' checklist.
    public static func label(_ a: FinderAction) -> String {
        switch a {
        case .extractHere: return L("Extract Here Without a Folder")
        case .extractSmart: return L("Extract Here")
        case .extractToFolder: return L("Extract to a Folder Named After the Archive")
        case .extractTo: return L("Extract To…")
        case .extractWithPreset: return L("Extract with Preset ›")
        case .compressZip: return L("Compress (ZIP)")
        case .compress7z: return L("Compress to 7z")
        case .compressTarGz: return L("Compress to tar.gz")
        case .compressTarXz: return L("Compress to tar.xz")
        case .compressTarZst: return L("Compress to tar.zst")
        case .compressDialog: return L("Compress…")
        case .compressWithPreset: return L("Compress with Preset ›")
        case .compressPassword: return L("Compress with Password…")
        case .encryptDefault: return L("Compress with the Default Password")
        case .compressEmail: return L("Compress and Email")
        case .test: return L("Test")
        case .open: return L("Open in {app}")
        case .openAs: return L("Open as Archive")
        case .convert: return L("Convert…")
        case .checksums: return L("Show Checksums")
        case .collectStart, .collectAdd, .collectCompress: return L("Collect Items into a New Archive")
        case .extractInto: return L("Extract Into a Folder")
        }
    }

    static func item(_ a: FinderAction, icons: Bool) -> FinderMenuItem? {
        func m(_ title: String, _ many: String? = nil, _ symbol: String, _ rule: FinderRule) -> FinderMenuItem {
            FinderMenuItem(action: a, title: title, titleMany: many, symbol: icons ? symbol : "", rule: rule)
        }
        switch a {
        case .extractSmart: return m(L("Extract Here"), nil, "archivebox", .allArchives)
        case .extractHere: return m(L("Extract Here Without a Folder"), nil, "tray.and.arrow.down", .allArchives)
        case .extractToFolder: return m(L("Extract to “{name}”"), L("Extract Each to Its Own Folder"), "folder", .allArchives)
        case .extractTo: return m(L("Extract To…"), nil, "folder.badge.questionmark", .allArchives)
        case .compressZip: return m(L("Compress “{item}”"), L("Compress {count} Items"), "doc.zipper", .anything)
        case .compress7z: return m(L("Compress to “{item}.7z”"), L("Compress {count} Items to 7z"), "doc.zipper", .anything)
        case .compressTarGz: return m(L("Compress to “{item}.tar.gz”"), L("Compress {count} Items to tar.gz"), "doc.zipper", .anything)
        case .compressTarXz: return m(L("Compress to “{item}.tar.xz”"), L("Compress {count} Items to tar.xz"), "doc.zipper", .anything)
        case .compressTarZst: return m(L("Compress to “{item}.tar.zst”"), L("Compress {count} Items to tar.zst"), "doc.zipper", .anything)
        case .compressDialog: return m(L("Compress…"), nil, "slider.horizontal.3", .anything)
        case .compressPassword: return m(L("Compress with Password…"), nil, "lock", .anything)
        case .encryptDefault: return m(L("Compress with the Default Password"), nil, "lock.fill", .anything)
        case .compressEmail: return m(L("Compress and Email"), nil, "envelope", .anything)
        case .test: return m(L("Test “{item}”"), L("Test {count} Archives"), "checkmark.seal", .allArchives)
        case .open: return m(L("Open in {app}"), nil, "macwindow", .oneArchive)
        case .openAs: return m(L("Open as Archive"), nil, "eye", .oneOtherFile)
        case .checksums: return m(L("Show Checksums"), nil, "number", .oneArchive)
        case .collectStart: return m(L("Start Collecting Items for an Archive"), nil, "tray.and.arrow.down.fill", .anything)
        case .collectAdd: return m(L("Add to the Collection ({collecting})"), nil, "plus.rectangle.on.folder", .anythingWhileCollecting)
        case .collectCompress: return m(L("Compress the Collection ({collecting} Items)…"), nil, "tray.full", .whileCollecting)
        case .convert: return m(L("Convert “{item}”…"), L("Convert {count} Archives…"), "arrow.triangle.2.circlepath", .allArchives)
        case .extractWithPreset, .compressWithPreset, .extractInto: return nil
        }
    }

    /// The menu for the current settings. `collecting`: items in the open collection.
    public static func spec(_ s: Settings, collecting: Int = 0) -> FinderMenuSpec {
        let hidden = Set(s.finderHidden)
        var items: [FinderMenuItem] = []
        for a in offered where !hidden.contains(a) {
            switch a {
            case .extractWithPreset:
                guard s.finderPresets, !s.presets.isEmpty else { continue }
                let kids = s.presets.map { FinderMenuItem(action: .extractWithPreset, title: $0.name, rule: .allArchives, argument: $0.name) }
                items.append(FinderMenuItem(action: a, title: L("Extract with Preset"), symbol: s.finderIcons ? "list.bullet" : "", rule: .allArchives, children: kids))
            case .compressWithPreset:
                guard s.finderPresets, !s.compressPresets.isEmpty else { continue }
                let kids = s.compressPresets.map { FinderMenuItem(action: .compressWithPreset, title: $0.name, rule: .anything, argument: $0.name) }
                items.append(FinderMenuItem(action: a, title: L("Compress with Preset"), symbol: s.finderIcons ? "list.bullet" : "", rule: .anything, children: kids))
            case .collectStart:
                if collecting > 0 {
                    for c in [FinderAction.collectAdd, .collectCompress] { if let i = item(c, icons: s.finderIcons) { items.append(i) } }
                } else if let i = item(a, icons: s.finderIcons) { items.append(i) }
            default:
                if let i = item(a, icons: s.finderIcons) { items.append(i) }
            }
        }
        // Collecting shows even when "start" is hidden: a collection begun elsewhere (the Drop Bar) can be added to.
        if collecting > 0, hidden.contains(.collectStart) {
            for c in [FinderAction.collectAdd, .collectCompress] { if let i = item(c, icons: s.finderIcons) { items.append(i) } }
        }
        let names = (ArchiveNaming.archiveExtensions + s.extraArchiveExtensions.map { $0.lowercased() } + ["dmg"])
            .sorted { $0.count > $1.count }
        return FinderMenuSpec(mainTitle: AppIdentity.name, mainSymbol: s.finderMainIcon ? "archivebox" : "", placement: s.finderPlacement,
                              directActions: s.finderDirect, items: items, archiveExtensions: names,
                              notArchiveExtensions: s.notArchiveExtensions.map { $0.lowercased() },
                              oneActionForArchives: s.finderOneAction ? s.finderOneActionArchives : nil,
                              oneActionForOthers: s.finderOneAction ? s.finderOneActionOthers : nil,
                              onExternalDrives: s.finderOnExternalDrives, onlyIn: s.finderOnlyIn, collecting: collecting,
                              toolbarButton: s.finderToolbar, toolbarTitle: AppIdentity.name)
    }

    /// Writes the menu for the extension (atomically), only when it changed.
    @discardableResult
    public static func write(_ spec: FinderMenuSpec, to folder: URL) -> Bool {
        let file = folder.appendingPathComponent(SharedFolders.menuFile)
        let data = spec.encoded()
        if (try? Data(contentsOf: file)) == data { return false }
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return (try? data.write(to: file, options: .atomic)) != nil
    }

    /// The options for the Quick Look extension and the Spotlight importer.
    public static func options(_ s: Settings) -> ExtensionOptions {
        var o = s.extensionOptions
        o.useUnRAR = !s.freeSoftwareOnly
        return o
    }

    @discardableResult
    public static func writeOptions(_ o: ExtensionOptions, to folder: URL) -> Bool {
        let file = folder.appendingPathComponent(ExtensionOptions.fileName)
        let data = o.encoded()
        if (try? Data(contentsOf: file)) == data { return false }
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return (try? data.write(to: file, options: .atomic)) != nil
    }

    /// Reads and removes a hand-off the extension left (`scheme://finder?list=<name>`). Old ones (over an hour) are
    /// cleared on the way.
    public static func takeHandoff(_ name: String, from folder: URL) -> FinderHandoff? {
        guard FinderHandoff.isValidName(name) else { return nil }
        let dir = folder.appendingPathComponent(SharedFolders.handoffFolder)
        let file = dir.appendingPathComponent(name + ".json")
        defer {
            try? FileManager.default.removeItem(at: file)
            let old = Date().addingTimeInterval(-3600)
            for f in (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.contentModificationDateKey])) ?? [] {
                if let d = try? f.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate, d < old { try? FileManager.default.removeItem(at: f) }
            }
        }
        return (try? Data(contentsOf: file)).flatMap(FinderHandoff.read)
    }
}

/// The archive types the app opens (G-A8.22, G-A8.32, G-A8.33): their type identifiers, names and extensions. The
/// build turns this table into Info.plist entries (`MacApp --print-plist-types`), so the app, its document types and
/// the Settings list never disagree.
public struct ArchiveTypeInfo: Sendable, Equatable {
    /// The identifier; types macOS doesn't declare get one under the app's bundle id ("{bundle}.cbz").
    public var id: String
    public var name: String
    public var extensions: [String]
    /// Declared by us (macOS has none).
    public var ours: Bool
    /// Among the essentials (Settings' "Essentials Only").
    public var essential: Bool
}

public enum ArchiveTypes {
    public static func all(bundleID: String = AppIdentity.bundleID) -> [ArchiveTypeInfo] {
        func t(_ id: String, _ name: String, _ ext: [String], essential: Bool = false) -> ArchiveTypeInfo {
            ArchiveTypeInfo(id: id, name: name, extensions: ext, ours: false, essential: essential)
        }
        func o(_ suffix: String, _ name: String, _ ext: [String]) -> ArchiveTypeInfo {
            ArchiveTypeInfo(id: bundleID + "." + suffix, name: name, extensions: ext, ours: true, essential: false)
        }
        return [
            t("public.zip-archive", L("ZIP archive"), ["zip"], essential: true),
            t("com.winzip.zipx-archive", L("ZIPX archive"), ["zipx"]),
            t("org.7-zip.7-zip-archive", L("7-Zip archive"), ["7z"], essential: true),
            t("com.rarlab.rar-archive", L("RAR archive"), ["rar"], essential: true),
            t("public.tar-archive", L("tar archive"), ["tar"], essential: true),
            t("org.gnu.gnu-zip-tar-archive", L("gzip-compressed tar archive"), ["tgz", "tar.gz"], essential: true),
            t("org.gnu.gnu-zip-archive", L("gzip-compressed file"), ["gz"], essential: true),
            t("public.tar-bzip2-archive", L("bzip2-compressed tar archive"), ["tbz", "tbz2", "tar.bz2"]),
            t("public.bzip2-archive", L("bzip2-compressed file"), ["bz2"]),
            t("org.tukaani.tar-xz-archive", L("xz-compressed tar archive"), ["txz", "tar.xz"], essential: true),
            t("org.tukaani.xz-archive", L("xz-compressed file"), ["xz"]),
            t("com.facebook.zstandard-tar-archive", L("Zstandard-compressed tar archive"), ["tzst", "tar.zst"]),
            t("com.facebook.zstandard-archive", L("Zstandard-compressed file"), ["zst"]),
            t("public.lz4-archive", L("LZ4-compressed file"), ["lz4"]),
            t("org.tukaani.lzma-archive", L("LZMA-compressed file"), ["lzma"]),
            t("public.lzip-archive", L("lzip-compressed file"), ["lz"]),
            t("public.z-archive", L("compress (.Z) file"), ["z"]),
            t("public.cpio-archive", L("cpio archive"), ["cpio", "pax"]),
            t("com.apple.bom-compressed-cpio", L("compressed cpio archive"), ["cpgz"]),
            t("com.apple.xar-archive", L("XAR archive"), ["xar"]),
            t("public.iso-image", L("ISO disk image"), ["iso"]),
            t("com.microsoft.cab", L("Cabinet archive"), ["cab"]),
            t("public.archive.lha", L("LHA archive"), ["lzh", "lha"]),
            t("com.sun.java-archive", L("Java archive"), ["jar"]),
            t("com.apple.archive", L("Apple Archive"), ["aar", "yaa"]),
            t("com.apple.encrypted-archive", L("Apple Encrypted Archive"), ["aea"]),
            o("ar-archive", L("ar archive"), ["ar"]),
            o("warc-archive", L("Web archive (WARC)"), ["warc"]),
            o("cbz", L("Comic book archive (ZIP)"), ["cbz"]),
            o("cbr", L("Comic book archive (RAR)"), ["cbr"]),
            o("cb7", L("Comic book archive (7z)"), ["cb7"]),
            o("split-part", L("First part of a split archive"), ["001"]),
        ]
    }

    /// Info.plist entries for the table: document types (Alternate rank, icons made by macOS from the app icon),
    /// the types we declare, and the Services (G-A8.20).
    public static func plistFragment(bundleID: String, appName: String) -> String {
        func x(_ s: String) -> String {
            s.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;").replacingOccurrences(of: ">", with: "&gt;")
        }
        let types = all(bundleID: bundleID)
        var out = "<key>CFBundleDocumentTypes</key><array>"
        for t in types {
            out += "<dict><key>CFBundleTypeName</key><string>\(x(t.name))</string><key>CFBundleTypeRole</key><string>Viewer</string>"
            out += "<key>LSHandlerRank</key><string>Alternate</string><key>CFBundleTypeIconSystemGenerated</key><integer>1</integer>"
            out += "<key>LSItemContentTypes</key><array><string>\(x(t.id))</string></array></dict>"
        }
        out += "<dict><key>CFBundleTypeName</key><string>Disk image</string><key>CFBundleTypeRole</key><string>Viewer</string>"
        out += "<key>LSHandlerRank</key><string>None</string><key>LSItemContentTypes</key><array><string>com.apple.disk-image-udif</string></array></dict>"
        out += "<dict><key>CFBundleTypeName</key><string>File or folder to compress</string><key>CFBundleTypeRole</key><string>Viewer</string>"
        out += "<key>LSHandlerRank</key><string>None</string><key>LSItemContentTypes</key><array><string>public.item</string><string>public.folder</string></array></dict>"
        out += "</array><key>UTExportedTypeDeclarations</key><array>"
        for t in types where t.ours {
            out += "<dict><key>UTTypeIdentifier</key><string>\(x(t.id))</string><key>UTTypeDescription</key><string>\(x(t.name))</string>"
            out += "<key>UTTypeConformsTo</key><array><string>public.data</string><string>public.archive</string></array>"
            out += "<key>UTTypeTagSpecification</key><dict><key>public.filename-extension</key><array>"
            for e in t.extensions { out += "<string>\(x(e))</string>" }
            out += "</array></dict></dict>"
        }
        out += "</array>"
        // Services (G-A8.20): files in, the work done by the app.
        let archiveIDs = types.map(\.id)
        func service(_ title: String, _ message: String, _ fileTypes: [String], key: String?) -> String {
            var s = "<dict><key>NSMenuItem</key><dict><key>default</key><string>\(x(title))</string></dict>"
            s += "<key>NSMessage</key><string>\(message)</string><key>NSPortName</key><string>\(x(appName))</string>"
            s += "<key>NSRequiredContext</key><dict/>"
            s += "<key>NSSendFileTypes</key><array>" + fileTypes.map { "<string>\(x($0))</string>" }.joined() + "</array>"
            if let key { s += "<key>NSKeyEquivalent</key><dict><key>default</key><string>\(key)</string></dict>" }
            return s + "</dict>"
        }
        out += "<key>NSServices</key><array>"
        out += service(L("Compress with %@", appName), "serviceCompress", ["public.item", "public.folder"], key: nil)
        out += service(L("Extract Here with %@", appName), "serviceExtractHere", archiveIDs, key: nil)
        out += service(L("Extract To… with %@", appName), "serviceExtractTo", archiveIDs, key: nil)
        out += service(L("Open in %@", appName), "serviceOpen", archiveIDs, key: nil)
        out += "</array>"
        return out
    }
}
