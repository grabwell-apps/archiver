import AppKit
import SwiftUI
import PDFKit
import UniformTypeIdentifiers
import ArchiverCore

// MARK: Printing (G-A4.7)

enum FilePrinter {
    static func print(_ url: URL) {
        let type = UTType(filenameExtension: url.pathExtension)
        if type?.conforms(to: .pdf) == true, let doc = PDFDocument(url: url) {
            doc.printOperation(for: NSPrintInfo.shared, scalingMode: .pageScaleToFit, autoRotate: true)?.run()
        } else if type?.conforms(to: .image) == true, let img = NSImage(contentsOf: url) {
            let v = NSImageView(frame: NSRect(origin: .zero, size: img.size))
            v.image = img
            NSPrintOperation(view: v).run()
        } else {
            let text = TextDecoding.decode((try? Data(contentsOf: url, options: .mappedIfSafe)) ?? Data(), as: nil).text
            let v = NSTextView(frame: NSRect(x: 0, y: 0, width: 468, height: 648))
            v.string = text
            v.font = .userFixedPitchFont(ofSize: 10)
            NSPrintOperation(view: v).run()
        }
    }
}

// MARK: Text decoding for the viewer (G-A4.6)

enum TextDecoding {
    static let choices: [(String, String.Encoding?)] = [
        (L("Automatic"), nil), ("UTF-8", .utf8), ("UTF-16", .utf16), ("Western (Mac OS Roman)", .macOSRoman),
        ("Western (Windows Latin 1)", .windowsCP1252), ("Western (ISO Latin 1)", .isoLatin1),
        ("Central European (Windows)", .windowsCP1250), ("Cyrillic (Windows)", .windowsCP1251),
        ("Japanese (Shift JIS)", .shiftJIS), ("Japanese (EUC)", .japaneseEUC),
    ]

    /// Text in the chosen encoding, or the best guess: a byte-order mark, then UTF-8, then Windows Latin 1.
    static func decode(_ d: Data, as e: String.Encoding?) -> (text: String, encoding: String.Encoding) {
        if let e, let s = String(data: d, encoding: e) { return (s, e) }
        if d.starts(with: [0xFF, 0xFE]) || d.starts(with: [0xFE, 0xFF]), let s = String(data: d, encoding: .utf16) { return (s, .utf16) }
        if let s = String(data: d, encoding: .utf8) { return (s, .utf8) }
        return (String(data: d, encoding: .windowsCP1252) ?? String(decoding: d, as: UTF8.self), .windowsCP1252)
    }

    /// "00000000  48 65 6C 6C …  Hell…" lines.
    static func hex(_ d: Data, limit: Int = 4 << 20) -> String {
        var out = ""
        let bytes = [UInt8](d.prefix(limit))
        out.reserveCapacity(bytes.count * 4)
        var i = 0
        while i < bytes.count {
            let row = bytes[i..<min(i + 16, bytes.count)]
            out += String(format: "%08X  ", i)
            for (k, b) in row.enumerated() { out += String(format: "%02X ", b); if k == 7 { out += " " } }
            if row.count < 16 { out += String(repeating: "   ", count: 16 - row.count) + (row.count <= 8 ? " " : "") }
            out += " " + String(row.map { $0 >= 0x20 && $0 < 0x7F ? Character(UnicodeScalar($0)) : "." }) + "\n"
            i += 16
        }
        if d.count > limit { out += L("… the first %@ are shown.", ByteFormat.string(Int64(limit))) + "\n" }
        return out
    }
}

/// Text and hex view of an entry: encoding, word wrap, tab width, find, print (G-A4.6).
final class TextViewerController: NSWindowController {
    let data: Data
    let fileURL: URL
    let textView = NSTextView()
    private let encodingPopup = NSPopUpButton()
    private let modePicker = NSSegmentedControl(labels: [L("Text"), L("Hex")], trackingMode: .selectOne, target: nil, action: nil)
    private let wrapBox = NSButton(checkboxWithTitle: L("Wrap lines"), target: nil, action: nil)
    private let tabPopup = NSPopUpButton()

    init(url: URL, title: String) {
        fileURL = url
        data = (try? Data(contentsOf: url, options: .mappedIfSafe)) ?? Data()
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 760, height: 560), styleMask: [.titled, .closable, .resizable, .miniaturizable], backing: .buffered, defer: true)
        w.title = title
        w.minSize = NSSize(width: 420, height: 260)
        super.init(window: w)
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = true
        textView.isEditable = false
        textView.usesFindBar = true
        textView.isIncrementalSearchingEnabled = true
        textView.font = .userFixedPitchFont(ofSize: 12)
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = true
        textView.autoresizingMask = [.width]
        scroll.documentView = textView
        for (t, _) in TextDecoding.choices { encodingPopup.addItem(withTitle: t) }
        encodingPopup.target = self; encodingPopup.action = #selector(refresh)
        modePicker.selectedSegment = 0
        modePicker.target = self; modePicker.action = #selector(refresh)
        wrapBox.state = .on
        wrapBox.target = self; wrapBox.action = #selector(refresh)
        for n in [2, 4, 8] { tabPopup.addItem(withTitle: L("Tab width %d", n)); tabPopup.lastItem?.tag = n }
        tabPopup.selectItem(withTag: 4)
        tabPopup.target = self; tabPopup.action = #selector(refresh)
        let bar = NSStackView(views: [modePicker, encodingPopup, wrapBox, tabPopup])
        bar.edgeInsets = NSEdgeInsets(top: 6, left: 8, bottom: 6, right: 8)
        let stack = NSStackView(views: [bar, scroll])
        stack.orientation = .vertical
        stack.spacing = 0
        bar.setHuggingPriority(.required, for: .vertical)
        w.contentView = stack
        refresh()
        w.center()
    }
    required init?(coder: NSCoder) { fatalError() }

    @objc func refresh() {
        let hex = modePicker.selectedSegment == 1
        encodingPopup.isEnabled = !hex
        let text: String
        if hex {
            text = TextDecoding.hex(data)
        } else {
            let choice = TextDecoding.choices[max(0, encodingPopup.indexOfSelectedItem)].1
            text = TextDecoding.decode(data.prefix(32 << 20), as: choice).text
        }
        textView.string = text
        let wrap = wrapBox.state == .on && !hex
        textView.textContainer?.widthTracksTextView = wrap
        textView.textContainer?.containerSize = NSSize(width: wrap ? (textView.enclosingScrollView?.contentSize.width ?? 600) : CGFloat.greatestFiniteMagnitude,
                                                       height: CGFloat.greatestFiniteMagnitude)
        let p = NSMutableParagraphStyle()
        let space = ("    " as NSString).size(withAttributes: [.font: textView.font as Any]).width / 4
        p.defaultTabInterval = space * CGFloat(tabPopup.selectedTag())
        p.tabStops = []
        textView.defaultParagraphStyle = p
        textView.textStorage?.addAttribute(.paragraphStyle, value: p, range: NSRange(location: 0, length: textView.string.utf16.count))
    }

    @objc func printDocument(_ sender: Any?) { textView.printView(sender) }
}

/// Pictures from the archive: fit or zoom, arrows to step, Space for a slideshow, full screen (G-A4.5, G-A13.15).
final class ImageViewerController: NSWindowController, NSWindowDelegate {
    private let imageView = NSImageView()
    private let scroll = NSScrollView()
    private var nodes: [ArchiveNode]
    private var index: Int
    private let load: (ArchiveNode, @escaping (URL?) -> Void) -> Void
    private var timer: Timer?
    private var zoom: CGFloat = 0   // 0 = fit
    var interval: TimeInterval = 3

    init(nodes: [ArchiveNode], start: Int, load: @escaping (ArchiveNode, @escaping (URL?) -> Void) -> Void) {
        self.nodes = nodes; index = start; self.load = load
        let w = KeyWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 640), styleMask: [.titled, .closable, .resizable, .miniaturizable], backing: .buffered, defer: true)
        w.collectionBehavior = [.fullScreenPrimary]
        w.minSize = NSSize(width: 320, height: 240)
        super.init(window: w)
        w.delegate = self
        imageView.imageScaling = .scaleProportionallyUpOrDown
        scroll.documentView = imageView
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = true
        scroll.backgroundColor = .black
        w.contentView = scroll
        w.onKey = { [weak self] e in self?.key(e) ?? false }
        show()
        w.center()
    }
    required init?(coder: NSCoder) { fatalError() }

    private func show() {
        guard nodes.indices.contains(index) else { return }
        let n = nodes[index]
        window?.title = "\(n.name) — \(index + 1) / \(nodes.count)"
        load(n) { [weak self] url in
            guard let self, let url, let img = NSImage(contentsOf: url) else { return }
            self.imageView.image = img
            self.layout()
        }
    }

    private func layout() {
        guard let img = imageView.image else { return }
        if zoom == 0 {
            imageView.frame = NSRect(origin: .zero, size: scroll.contentSize)
            imageView.autoresizingMask = [.width, .height]
        } else {
            imageView.autoresizingMask = []
            imageView.frame = NSRect(origin: .zero, size: NSSize(width: img.size.width * zoom, height: img.size.height * zoom))
        }
    }

    func windowDidResize(_ n: Notification) { layout() }
    func windowWillClose(_ n: Notification) { timer?.invalidate() }

    func key(_ e: NSEvent) -> Bool {
        switch e.keyCode {
        case 123, 126: step(-1); return true            // left, up
        case 124, 125: step(1); return true             // right, down
        case 53: if window?.styleMask.contains(.fullScreen) == true { window?.toggleFullScreen(nil) } else { close() }; return true
        default: break
        }
        switch e.charactersIgnoringModifiers {
        case " ": toggleSlideshow(); return true
        case "+", "=": zoom = (zoom == 0 ? 1 : zoom) * 1.25; layout(); return true
        case "-": zoom = (zoom == 0 ? 1 : zoom) / 1.25; layout(); return true
        case "0": zoom = 0; layout(); return true
        case "1": zoom = 1; layout(); return true
        case "f": window?.toggleFullScreen(nil); return true
        default: return false
        }
    }

    private func step(_ d: Int) {
        guard !nodes.isEmpty else { return }
        index = (index + d + nodes.count) % nodes.count
        show()
    }

    private func toggleSlideshow() {
        if let t = timer { t.invalidate(); timer = nil; return }
        timer = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { [weak self] _ in self?.step(1) }
    }
}

final class KeyWindow: NSWindow {
    var onKey: (NSEvent) -> Bool = { _ in false }
    override func keyDown(with e: NSEvent) { if !onKey(e) { super.keyDown(with: e) } }
}

// MARK: Info (G-A3.16–A3.18, G-A2.40)

enum InfoText {
    static func rows(archive t: ArchiveTree) -> [(String, String)] {
        let size = (try? t.url.resourceValues(forKeys: [.fileSizeKey]).fileSize).map { Int64($0) } ?? 0
        var r: [(String, String)] = [
            (L("Name"), t.url.lastPathComponent),
            (L("Where"), t.url.deletingLastPathComponent().path),
            (L("Format"), t.info.formatName + (t.info.filters.isEmpty ? "" : " + " + t.info.filters.joined(separator: " + "))),
            (L("Size on disk"), ListFormat.size(size, style: .exact)),
            (L("Unpacked size"), ListFormat.size(t.root.totalSize, style: .exact)),
            (L("Ratio"), size > 0 && t.root.totalSize > 0 ? String(format: "%.0f %%", Double(size) / Double(t.root.totalSize) * 100) : "—"),
            (L("Files"), "\(t.fileCount)"),
            (L("Folders"), "\(t.folderCount)"),
            (L("Encrypted"), t.isEncrypted ? L("Yes") : L("No")),
        ]
        if !t.methods.isEmpty { r.append((L("Methods"), t.methods.joined(separator: ", "))) }
        if let z = t.zip {
            r.append((L("ZIP64"), z.isZip64 ? L("Yes") : L("No")))
            if z.startOffset > 0 { r.append((L("Starts at"), ListFormat.size(z.startOffset, style: .exact))) }
        }
        if t.isPartial { r.append((L("Listing"), L("Incomplete"))) }
        return r
    }

    static func rows(entry n: ArchiveNode) -> [(String, String)] {
        var r: [(String, String)] = [(L("Name"), n.name), (L("Path"), ListFormat.cell(n, .path)), (L("Kind"), n.kindName)]
        if n.isFolder {
            r += [(L("Size"), ListFormat.size(n.totalSize, style: .exact)), (L("Packed"), ListFormat.size(n.packedSize, style: .exact)),
                  (L("Contains"), L("%@, %@", fileCount(n.fileCount), folderCount(n.folderCount)))]
        } else {
            r += [(L("Size"), ListFormat.size(n.size, style: .exact)), (L("Packed"), ListFormat.size(n.packedSize, style: .exact)),
                  (L("Ratio"), ListFormat.ratio(n.ratio))]
        }
        r += [(L("Modified"), ListFormat.date(n.modified, style: .long))]
        if let c = n.item?.created { r.append((L("Created"), ListFormat.date(c, style: .long))) }
        if let a = n.item?.accessed { r.append((L("Last opened"), ListFormat.date(a, style: .long))) }
        if let p = n.item?.permissions { r.append((L("Permissions"), ListFormat.permissions(p, folder: n.isFolder) + String(format: " (%o)", p))) }
        if n.item?.owner != nil || n.item?.group != nil { r.append((L("Owner"), ListFormat.cell(n, .owner))) }
        if let m = n.method { r.append((L("Method"), m)) }
        if !n.isFolder { r.append((L("CRC-32"), n.isEncrypted && n.crc == nil ? L("(encrypted)") : ListFormat.crc(n.crc))) }
        r.append((L("Encrypted"), n.isEncrypted ? L("Yes") : L("No")))
        if let t = n.item?.linkTarget { r.append((L("Link to"), t)) }
        if let c = n.comment, !c.isEmpty { r.append((L("Comment"), c)) }
        if let w = n.warning { r.append((L("Warning"), w)) }
        return r
    }

    static func attributed(_ rows: [(String, String)], extra: [String] = [], comment: String? = nil) -> NSAttributedString {
        let out = NSMutableAttributedString()
        let label: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 11, weight: .semibold), .foregroundColor: NSColor.secondaryLabelColor]
        let value: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 12), .foregroundColor: NSColor.labelColor]
        for (k, v) in rows {
            out.append(NSAttributedString(string: k + "\n", attributes: label))
            out.append(NSAttributedString(string: v + "\n\n", attributes: value))
        }
        for w in extra { out.append(NSAttributedString(string: "⚠︎ " + w + "\n\n", attributes: [.font: NSFont.systemFont(ofSize: 12), .foregroundColor: NSColor.systemOrange])) }
        if let comment, !comment.isEmpty {
            out.append(NSAttributedString(string: L("Comment") + "\n", attributes: label))
            out.append(NSAttributedString(string: comment + "\n", attributes: value))
        }
        return out
    }
}

/// A resizable info window: a two-column list that stretches (G-A13.10).
struct InfoView: View {
    let title: String
    let rows: [(String, String)]
    let warnings: [String]
    let comment: String?
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).font(.headline).lineLimit(2)
            List {
                ForEach(Array(rows.enumerated()), id: \.offset) { _, r in
                    HStack(alignment: .top) {
                        Text(r.0).foregroundStyle(.secondary).frame(width: 120, alignment: .trailing)
                        Text(r.1).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                ForEach(warnings, id: \.self) { w in Label(w, systemImage: "exclamationmark.triangle").foregroundStyle(.orange) }
            }
            if let comment, !comment.isEmpty {
                Text(L("Comment")).font(.subheadline).foregroundStyle(.secondary)
                ScrollView { Text(comment).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading) }.frame(minHeight: 60, maxHeight: 160)
            }
        }
        .padding(14)
        .frame(minWidth: 380, minHeight: 300)
    }
}

enum InfoWindows {
    static var open: [NSWindowController] = []
    static func show(title: String, rows: [(String, String)], warnings: [String] = [], comment: String? = nil) {
        let host = NSHostingController(rootView: InfoView(title: title, rows: rows, warnings: warnings, comment: comment))
        let w = NSWindow(contentViewController: host)
        w.title = title
        w.styleMask.insert(.resizable)
        w.setContentSize(NSSize(width: 460, height: 520))
        let c = NSWindowController(window: w)
        open.append(c)
        NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: w, queue: .main) { _ in open.removeAll { $0 === c } }
        c.showWindow(nil)
    }
}

// MARK: Find in archives (G-A3.15)

final class FindModel: ObservableObject {
    @Published var names = ""
    @Published var text = ""
    @Published var matchCase = false
    @Published var hex = false
    @Published var scopeFolder: String
    @Published var archive: String
    @Published var useFolder = false
    @Published var results: [FindHit] = []
    @Published var busy = false
    @Published var status = ""
    private var cancel: CancelToken?
    var passwords: [String] = []

    init(archive: URL?, folder: URL?) {
        self.archive = archive?.path ?? ""
        scopeFolder = (folder ?? archive?.deletingLastPathComponent())?.path ?? NSHomeDirectory()
        useFolder = archive == nil
    }

    var query: FindQuery {
        var q = FindQuery()
        q.names = names.split(whereSeparator: { $0 == ";" || $0 == "," }).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        q.text = text.isEmpty ? nil : text
        q.matchCase = matchCase
        q.hex = hex
        return q
    }

    func start() {
        stop()
        results = []
        busy = true
        let token = CancelToken()
        cancel = token
        let q = query
        let targets = useFolder ? ArchiveSearch.archives(in: URL(fileURLWithPath: scopeFolder, isDirectory: true)) : [URL(fileURLWithPath: archive)]
        let pw = passwords
        DispatchQueue.global(qos: .userInitiated).async {
            ArchiveSearch.find(q, in: targets, passwords: pw, cancel: token, progress: { name in
                DispatchQueue.main.async { self.status = L("Searching “%@”…", name) }
            }, found: { hit in
                DispatchQueue.main.async { self.results.append(hit) }
            })
            DispatchQueue.main.async {
                self.busy = false
                self.status = token.isCancelled ? L("Stopped.") : L("%d found in %d archives.", self.results.count, targets.count)
            }
        }
    }

    func stop() { cancel?.cancel(); cancel = nil }
}

struct FindRow: Identifiable {
    let id: Int
    let hit: FindHit
}

struct FindView: View {
    @ObservedObject var m: FindModel
    var reveal: (FindHit) -> Void
    var chooseFolder: () -> String?
    @State private var selected: Int?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Form {
                TextField(L("Names:"), text: $m.names, prompt: Text(L("*.txt; report*")))
                TextField(L("Containing:"), text: $m.text, prompt: Text(L("Text inside the files (optional)")))
                HStack {
                    Toggle(L("Match case"), isOn: $m.matchCase).disabled(m.hex)
                    Toggle(L("Hex bytes"), isOn: $m.hex)
                }
                Picker(L("Search in:"), selection: $m.useFolder) {
                    Text(m.archive.isEmpty ? L("This archive") : (m.archive as NSString).lastPathComponent).tag(false).disabled(m.archive.isEmpty)
                    Text(L("Every archive in a folder")).tag(true)
                }
                if m.useFolder {
                    HStack {
                        Text(m.scopeFolder).lineLimit(1).truncationMode(.middle).foregroundStyle(.secondary)
                        Button(L("Choose…")) { if let f = chooseFolder() { m.scopeFolder = f } }
                    }
                }
            }
            HStack {
                Button(m.busy ? L("Stop") : L("Find")) { m.busy ? m.stop() : m.start() }.keyboardShortcut(.defaultAction)
                Text(m.status).font(.caption).foregroundStyle(.secondary)
            }
            Table(m.results.enumerated().map { FindRow(id: $0.offset, hit: $0.element) }, selection: $selected) {
                TableColumn(L("Archive")) { r in Text(r.hit.archive.lastPathComponent) }
                TableColumn(L("Path")) { r in Text(r.hit.path).lineLimit(1).truncationMode(.middle) }
                TableColumn(L("Size")) { r in Text(ListFormat.size(r.hit.size, style: .rounded)) }.width(80)
            }
            .contextMenu(forSelectionType: Int.self) { _ in } primaryAction: { ids in
                if let i = ids.first, m.results.indices.contains(i) { reveal(m.results[i]) }
            }
            Text(L("Double-click a result to show it in its archive.")).font(.caption).foregroundStyle(.secondary)
        }
        .padding(14)
        .frame(minWidth: 520, minHeight: 420)
    }
}

// MARK: Start window (G-A11.3)

/// The start window (G-A11.3): open, new, a drop area and recent archives.
struct HomeView: View {
    @ObservedObject var settings: SettingsModel
    var open: () -> Void
    var newArchive: () -> Void
    var openRecent: (URL) -> Void
    var dropped: ([URL]) -> Void
    @State private var targeted = false

    var body: some View {
        VStack(spacing: 16) {
            HStack(spacing: 14) {
                Button { open() } label: { Label(L("Open Archive…"), systemImage: "archivebox").frame(minWidth: 160, minHeight: 34) }
                Button { newArchive() } label: { Label(L("New Archive…"), systemImage: "plus.square.on.square").frame(minWidth: 160, minHeight: 34) }
            }
            .controlSize(.large)
            RoundedRectangle(cornerRadius: 10)
                .strokeBorder(style: StrokeStyle(lineWidth: 2, dash: [6]))
                .foregroundStyle(targeted ? Color.accentColor : Color.secondary.opacity(0.5))
                .overlay(Text(L("Drop an archive to open it, or files to compress them")).foregroundStyle(.secondary).padding())
                .frame(height: 110)
                .onDrop(of: [.fileURL], isTargeted: $targeted) { providers in
                    var urls: [URL] = []
                    let g = DispatchGroup()
                    for p in providers {
                        g.enter()
                        _ = p.loadObject(ofClass: URL.self) { u, _ in DispatchQueue.main.async { if let u { urls.append(u) }; g.leave() } }
                    }
                    g.notify(queue: .main) { dropped(urls) }
                    return true
                }
            if !settings.value.recentArchives.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    Text(L("Recent")).font(.headline)
                    ForEach(settings.value.recentArchives.prefix(8), id: \.self) { p in
                        Button { openRecent(URL(fileURLWithPath: p)) } label: {
                            HStack {
                                Image(nsImage: NSWorkspace.shared.icon(forFile: p)).resizable().frame(width: 16, height: 16)
                                Text((p as NSString).lastPathComponent)
                                Text((p as NSString).deletingLastPathComponent).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                            }
                        }
                        .buttonStyle(.link)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(24)
        .frame(width: 520)
    }
}
