import AppKit
import Quartz
import WebKit
import UniformTypeIdentifiers
import ArchiverCore

/// The ".." row at the top of the list (G-A9.21), when that option is on.
final class ParentRow: NSObject {}

/// What the views need from their window.
protocol EntryViewOwner: AnyObject {
    var browser: ArchiveBrowser? { get }
    var currentSettings: ArchiverCore.Settings { get }
    func selectionChanged()
    func openSelected()
    func openParent()
    func quickLookToggle()
    func contextMenu() -> NSMenu
    func icon(for node: ArchiveNode, size: CGFloat) -> NSImage
    /// Writes a dragged entry where Finder (or another app) asked (G-A4.26).
    func writePromise(_ node: ArchiveNode, to url: URL) throws
    // M6: editing from the list.
    var canEdit: Bool { get }
    /// Tells drags inside this window (moves) from drags out of other archive windows (copies).
    var dragToken: String { get }
    func renameSelected()
    func deleteSelected()
    func dropped(files: [URL], into folder: String)
    func dropped(promises: [NSFilePromiseReceiver], into folder: String)
    func move(_ paths: [String], into folder: String)
}

/// A dragged entry: a file promise for Finder and other apps, plus the entry's path for drops inside the archive
/// window (a move) and between archive windows (G-A4.20, G-A3.24).
final class EntryPromise: NSFilePromiseProvider {
    static let entryType = NSPasteboard.PasteboardType("app.grabwell.archiver.entry")
    var token = ""

    override func writableTypes(for pasteboard: NSPasteboard) -> [NSPasteboard.PasteboardType] {
        [Self.entryType] + super.writableTypes(for: pasteboard)
    }
    override func writingOptions(forType type: NSPasteboard.PasteboardType, pasteboard: NSPasteboard) -> NSPasteboard.WritingOptions {
        type == Self.entryType ? [] : super.writingOptions(forType: type, pasteboard: pasteboard)
    }
    override func pasteboardPropertyList(forType type: NSPasteboard.PasteboardType) -> Any? {
        if type == Self.entryType { return token + "\n" + ((userInfo as? ArchiveNode)?.path ?? "") }
        return super.pasteboardPropertyList(forType: type)
    }
}

/// What a drop onto the list does: entries of this window move, Finder files and other windows' entries are added.
enum EntryDrop {
    static let types: [NSPasteboard.PasteboardType] = [EntryPromise.entryType, .fileURL]
        + NSFilePromiseReceiver.readableDraggedTypes.map { NSPasteboard.PasteboardType($0) }

    /// The dragged paths when every item comes from this window's current level.
    static func ownPaths(_ info: NSDraggingInfo, token: String) -> [String]? {
        let strings = (info.draggingPasteboard.pasteboardItems ?? []).compactMap { $0.string(forType: EntryPromise.entryType) }
        guard !strings.isEmpty else { return nil }
        let mine = strings.compactMap { s -> String? in
            let parts = s.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false)
            return parts.count == 2 && parts[0] == token ? String(parts[1]) : nil
        }
        return mine.count == strings.count ? mine : nil
    }

    static func operation(_ info: NSDraggingInfo, owner: EntryViewOwner?) -> NSDragOperation {
        guard let owner, owner.canEdit else { return [] }
        return ownPaths(info, token: owner.dragToken) != nil ? .move : .copy
    }

    static func accept(_ info: NSDraggingInfo, folder: String, owner: EntryViewOwner?) -> Bool {
        guard let owner, owner.canEdit else { return false }
        if let paths = ownPaths(info, token: owner.dragToken) { owner.move(paths, into: folder); return true }
        let pb = info.draggingPasteboard
        if let urls = pb.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL], !urls.isEmpty {
            owner.dropped(files: urls, into: folder)
            return true
        }
        if let receivers = pb.readObjects(forClasses: [NSFilePromiseReceiver.self], options: nil) as? [NSFilePromiseReceiver], !receivers.isEmpty {
            owner.dropped(promises: receivers, into: folder)
            return true
        }
        return false
    }
}

// MARK: List and outline (G-A3.5, G-A3.7–A3.12, G-A9.21)

final class EntryOutlineView: NSOutlineView {
    weak var owner: EntryViewOwner?
    override func keyDown(with e: NSEvent) {
        if e.charactersIgnoringModifiers == " " { owner?.quickLookToggle(); return }
        // Return renames where the archive can be changed (as in Finder), else opens; Enter opens (G-A4.18).
        if e.keyCode == 36 { if owner?.canEdit == true { owner?.renameSelected() } else { owner?.openSelected() }; return }
        if e.keyCode == 76 { owner?.openSelected(); return }
        if (e.keyCode == 51 || e.keyCode == 117) && !e.modifierFlags.contains(.command) { owner?.deleteSelected(); return }
        super.keyDown(with: e)
    }
    override func menu(for event: NSEvent) -> NSMenu? {
        let row = self.row(at: convert(event.locationInWindow, from: nil))
        if row >= 0, !selectedRowIndexes.contains(row) { selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false) }
        return owner?.contextMenu()
    }
}

final class EntryListController: NSObject, NSOutlineViewDataSource, NSOutlineViewDelegate, NSFilePromiseProviderDelegate, NSMenuDelegate {
    let outline = EntryOutlineView()
    let scroll = NSScrollView()
    weak var owner: EntryViewOwner?
    private(set) var rows: [ArchiveNode] = []
    private let parentRow = ParentRow()
    private var showsParent = false
    var outlineMode = false
    private var applyingSort = false
    let promiseQueue: OperationQueue = { let q = OperationQueue(); q.qualityOfService = .userInitiated; return q }()

    override init() {
        super.init()
        outline.dataSource = self
        outline.delegate = self
        outline.headerView = NSTableHeaderView()
        outline.allowsMultipleSelection = true
        outline.allowsColumnReordering = true
        outline.allowsColumnResizing = true
        outline.columnAutoresizingStyle = .noColumnAutoresizing
        outline.usesAlternatingRowBackgroundColors = true
        outline.style = .inset
        outline.target = self
        outline.doubleAction = #selector(doubleClicked)
        outline.action = #selector(clicked)
        outline.setDraggingSourceOperationMask(.copy, forLocal: false)
        outline.setDraggingSourceOperationMask([.copy, .move], forLocal: true)
        outline.registerForDraggedTypes(EntryDrop.types)
        outline.headerView?.menu = NSMenu()
        outline.headerView?.menu?.delegate = self
        scroll.documentView = outline
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = true
        scroll.autohidesScrollers = true
        NotificationCenter.default.addObserver(self, selector: #selector(columnsChanged), name: NSTableView.columnDidResizeNotification, object: outline)
        NotificationCenter.default.addObserver(self, selector: #selector(columnsChanged), name: NSTableView.columnDidMoveNotification, object: outline)
    }

    /// Builds the columns from the window's layout.
    func setColumns(_ layout: WindowLayout) {
        for c in outline.tableColumns { outline.removeTableColumn(c) }
        var cols = layout.columns
        if !cols.contains(.name) { cols.insert(.name, at: 0) }
        for c in cols {
            let tc = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(c.rawValue))
            tc.title = c.title
            tc.width = CGFloat(layout.columnWidths[c.rawValue] ?? Self.defaultWidth(c))
            tc.minWidth = 40
            tc.sortDescriptorPrototype = NSSortDescriptor(key: c.rawValue, ascending: !c.descendingFirst)
            if [.size, .packed, .ratio].contains(c) { tc.headerCell.alignment = .right }
            outline.addTableColumn(tc)
            if c == .name { outline.outlineTableColumn = tc }
        }
        applyingSort = true
        outline.sortDescriptors = [NSSortDescriptor(key: layout.sortColumn.rawValue, ascending: layout.sortAscending)]
        applyingSort = false
    }

    static func defaultWidth(_ c: ListColumn) -> Double {
        switch c {
        case .name: return 260
        case .path, .comment: return 220
        case .modified, .created, .accessed: return 150
        case .kind, .method: return 110
        case .permissions: return 90
        default: return 76
        }
    }

    func apply(_ s: ArchiverCore.Settings) {
        outline.usesAlternatingRowBackgroundColors = s.alternatingRows
        outline.gridStyleMask = s.gridLines ? [.solidHorizontalGridLineMask, .solidVerticalGridLineMask] : []
        outline.rowHeight = CGFloat(s.textSize.points + 7)
    }

    func reload() {
        guard let b = owner?.browser else { rows = []; outline.reloadData(); return }
        rows = b.rows
        showsParent = (owner?.currentSettings.showParentRow ?? false) && b.canGoUp && b.search.isEmpty
        let keep = Set(b.selection)
        outline.reloadData()
        var idx = IndexSet()
        for n in keep { let r = outline.row(forItem: n); if r >= 0 { idx.insert(r) } }
        outline.selectRowIndexes(idx, byExtendingSelection: false)
        if let first = idx.first { outline.scrollRowToVisible(first) }
    }

    var selectedNodes: [ArchiveNode] { outline.selectedRowIndexes.compactMap { outline.item(atRow: $0) as? ArchiveNode } }

    @objc func doubleClicked() {
        if outline.clickedRow >= 0, outline.item(atRow: outline.clickedRow) is ParentRow { owner?.openParent(); return }
        if outline.clickedRow >= 0 { owner?.openSelected() }
    }

    @objc func clicked() {
        guard owner?.currentSettings.singleClickOpens == true, outline.clickedRow >= 0, outline.clickedColumn >= 0 else { return }
        if outline.item(atRow: outline.clickedRow) is ParentRow { owner?.openParent() } else { owner?.openSelected() }
    }

    @objc func columnsChanged() {
        guard let b = owner?.browser else { return }
        var widths: [String: Double] = [:]
        for c in outline.tableColumns { widths[c.identifier.rawValue] = Double(c.width) }
        b.layout.columnWidths = widths
        b.layout.columns = outline.tableColumns.compactMap { ListColumn(rawValue: $0.identifier.rawValue) }
    }

    // Data source
    func outlineView(_ o: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int {
        guard let b = owner?.browser else { return 0 }
        if item == nil { return rows.count + (showsParent ? 1 : 0) }
        guard outlineMode, let n = item as? ArchiveNode else { return 0 }
        return b.children(of: n).count
    }

    func outlineView(_ o: NSOutlineView, child index: Int, ofItem item: Any?) -> Any {
        if item == nil {
            if showsParent { return index == 0 ? parentRow : rows[index - 1] }
            return rows[index]
        }
        return owner!.browser!.children(of: item as! ArchiveNode)[index]
    }

    func outlineView(_ o: NSOutlineView, isItemExpandable item: Any) -> Bool {
        guard outlineMode, let n = item as? ArchiveNode, let b = owner?.browser else { return false }
        return n.isFolder && !b.children(of: n).isEmpty
    }

    func outlineView(_ o: NSOutlineView, viewFor tableColumn: NSTableColumn?, item: Any) -> NSView? {
        guard let tableColumn, let col = ListColumn(rawValue: tableColumn.identifier.rawValue), let owner else { return nil }
        let s = owner.currentSettings
        let font = NSFont.systemFont(ofSize: CGFloat(s.textSize.points))
        let id = NSUserInterfaceItemIdentifier("cell." + col.rawValue)
        let cell = (o.makeView(withIdentifier: id, owner: self) as? NSTableCellView) ?? {
            let c = NSTableCellView()
            c.identifier = id
            let t = NSTextField(labelWithString: "")
            t.lineBreakMode = .byTruncatingMiddle
            t.translatesAutoresizingMaskIntoConstraints = false
            c.addSubview(t)
            c.textField = t
            if col == .name {
                let iv = NSImageView()
                iv.translatesAutoresizingMaskIntoConstraints = false
                c.addSubview(iv)
                c.imageView = iv
                NSLayoutConstraint.activate([
                    iv.leadingAnchor.constraint(equalTo: c.leadingAnchor, constant: 2),
                    iv.centerYAnchor.constraint(equalTo: c.centerYAnchor),
                    iv.widthAnchor.constraint(equalToConstant: 16), iv.heightAnchor.constraint(equalToConstant: 16),
                    t.leadingAnchor.constraint(equalTo: iv.trailingAnchor, constant: 5),
                ])
            } else {
                t.leadingAnchor.constraint(equalTo: c.leadingAnchor, constant: 2).isActive = true
            }
            NSLayoutConstraint.activate([t.trailingAnchor.constraint(equalTo: c.trailingAnchor, constant: -2),
                                         t.centerYAnchor.constraint(equalTo: c.centerYAnchor)])
            return c
        }()
        cell.textField?.font = font
        cell.textField?.alignment = [.size, .packed, .ratio].contains(col) ? .right : .natural
        cell.textField?.textColor = .labelColor
        if item is ParentRow {
            cell.textField?.stringValue = col == .name ? ".." : ""
            cell.imageView?.image = NSImage(systemSymbolName: "arrow.turn.left.up", accessibilityDescription: L("Enclosing folder"))
            return cell
        }
        guard let n = item as? ArchiveNode else { return cell }
        var text: String
        switch col {
        case .size: text = n.isFolder && !s.showFolderSizes ? "—" : ListFormat.size(n.size, style: s.sizeStyle)
        case .packed: text = n.isFolder && !s.showFolderSizes ? "—" : ListFormat.size(n.packedSize, style: s.sizeStyle)
        case .modified: text = ListFormat.date(n.modified, style: s.dateStyle)
        case .created: text = ListFormat.date(n.item?.created, style: s.dateStyle)
        case .accessed: text = ListFormat.date(n.item?.accessed, style: s.dateStyle)
        case .checksum: text = n.isFolder ? "" : (n.isEncrypted && n.crc == nil ? L("(encrypted)") : ListFormat.crc(n.crc))
        default: text = ListFormat.cell(n, col)
        }
        if col == .name {
            // Marks (G-A3.12, G-A5.21): encrypted, and entries that are never extracted.
            if n.isEncrypted { text += "  🔒" }
            if n.warning != nil { text += "  ⚠︎"; cell.textField?.textColor = .systemOrange }
            cell.imageView?.image = owner.icon(for: n, size: 16)
        }
        cell.textField?.stringValue = text
        return cell
    }

    func outlineView(_ o: NSOutlineView, toolTipFor cell: NSCell, rect: NSRectPointer, tableColumn: NSTableColumn?, item: Any, mouseLocation: NSPoint) -> String {
        guard let n = item as? ArchiveNode else { return "" }
        return n.warning ?? ListFormat.cell(n, .path)
    }

    func outlineViewSelectionDidChange(_ n: Notification) {
        owner?.browser?.selection = selectedNodes
        owner?.selectionChanged()
    }

    func outlineView(_ o: NSOutlineView, sortDescriptorsDidChange old: [NSSortDescriptor]) {
        guard !applyingSort, let d = o.sortDescriptors.first, let key = d.key, let c = ListColumn(rawValue: key), let b = owner?.browser else { return }
        if b.layout.sortColumn != c {
            b.layout.sortColumn = c
            b.layout.sortAscending = !c.descendingFirst
            applyingSort = true
            o.sortDescriptors = [NSSortDescriptor(key: key, ascending: b.layout.sortAscending)]
            applyingSort = false
        } else {
            b.layout.sortAscending = d.ascending
        }
        reload()
    }

    // Header menu: which columns are shown (G-A3.7).
    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let shown = Set(outline.tableColumns.map(\.identifier.rawValue))
        for c in ListColumn.allCases where c != .name {
            let item = NSMenuItem(title: c.title, action: #selector(toggleColumn(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = c.rawValue
            item.state = shown.contains(c.rawValue) ? .on : .off
            menu.addItem(item)
        }
    }

    @objc func toggleColumn(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String, let c = ListColumn(rawValue: raw), let b = owner?.browser else { return }
        columnsChanged()
        if b.layout.columns.contains(c) { b.layout.columns.removeAll { $0 == c } } else { b.layout.columns.append(c) }
        setColumns(b.layout)
        reload()
    }

    // Drag out (G-A4.26): file promises, written when the drop happens.
    func outlineView(_ o: NSOutlineView, pasteboardWriterForItem item: Any) -> NSPasteboardWriting? {
        guard let n = item as? ArchiveNode, n.warning == nil else { return nil }
        return Self.promise(for: n, delegate: self, token: owner?.dragToken ?? "")
    }

    static func promise(for n: ArchiveNode, delegate: NSFilePromiseProviderDelegate, token: String) -> NSFilePromiseProvider {
        let type = n.isFolder && !n.isPackage ? UTType.folder : (UTType(filenameExtension: (n.name as NSString).pathExtension) ?? .data)
        let p = EntryPromise(fileType: type.identifier, delegate: delegate)
        p.userInfo = n
        p.token = token
        return p
    }

    // Drops (M6): into the folder under the pointer, or the folder shown.
    func outlineView(_ o: NSOutlineView, validateDrop info: NSDraggingInfo, proposedItem item: Any?, proposedChildIndex index: Int) -> NSDragOperation {
        let op = EntryDrop.operation(info, owner: owner)
        guard !op.isEmpty else { return [] }
        if let n = item as? ArchiveNode, n.isFolder, !n.isPackage, index == NSOutlineViewDropOnItemIndex { return op }
        o.setDropItem(nil, dropChildIndex: NSOutlineViewDropOnItemIndex)
        return op
    }

    func outlineView(_ o: NSOutlineView, acceptDrop info: NSDraggingInfo, item: Any?, childIndex index: Int) -> Bool {
        let folder = (item as? ArchiveNode).flatMap { $0.isFolder ? $0.path : nil } ?? owner?.browser?.folder.path ?? ""
        return EntryDrop.accept(info, folder: folder, owner: owner)
    }

    func filePromiseProvider(_ p: NSFilePromiseProvider, fileNameForType fileType: String) -> String {
        (p.userInfo as? ArchiveNode)?.name ?? "item"
    }

    func filePromiseProvider(_ p: NSFilePromiseProvider, writePromiseTo url: URL, completionHandler: @escaping (Error?) -> Void) {
        guard let n = p.userInfo as? ArchiveNode, let owner else { completionHandler(nil); return }
        do { try owner.writePromise(n, to: url); completionHandler(nil) } catch { completionHandler(error) }
    }

    func operationQueue(for p: NSFilePromiseProvider) -> OperationQueue { promiseQueue }
}

// MARK: Columns view (G-A3.5)

final class EntryColumnController: NSObject, NSBrowserDelegate {
    let view = NSBrowser()
    weak var owner: EntryViewOwner?

    override init() {
        super.init()
        view.delegate = self
        view.allowsMultipleSelection = true
        view.hasHorizontalScroller = true
        view.separatesColumns = true
        view.isTitled = false
        view.target = self
        view.action = #selector(clicked)
        view.doubleAction = #selector(doubleClicked)
        view.columnResizingType = .userColumnResizing
    }

    func reload() {
        view.loadColumnZero()
        // Show the current folder's column.
        guard let b = owner?.browser, !b.folder.isRoot else { return }
        var path = IndexPath()
        var node = b.tree.root
        for step in b.folder.ancestry.dropFirst() {
            guard let i = b.children(of: node).firstIndex(of: step) else { break }
            path.append(i)
            node = step
        }
        view.selectionIndexPath = path
    }

    func rootItem(for browser: NSBrowser) -> Any? { owner?.browser?.tree.root }
    func browser(_ browser: NSBrowser, numberOfChildrenOfItem item: Any?) -> Int {
        guard let n = item as? ArchiveNode, let b = owner?.browser else { return 0 }
        return b.children(of: n).count
    }
    func browser(_ browser: NSBrowser, child index: Int, ofItem item: Any?) -> Any { owner!.browser!.children(of: item as! ArchiveNode)[index] }
    func browser(_ browser: NSBrowser, isLeafItem item: Any?) -> Bool {
        guard let n = item as? ArchiveNode, let b = owner?.browser else { return true }
        return !(n.isFolder && !(n.isPackage && !b.expandPackages))
    }
    func browser(_ browser: NSBrowser, objectValueForItem item: Any?) -> Any? {
        guard let n = item as? ArchiveNode else { return nil }
        return n.name + (n.isEncrypted ? "  🔒" : "") + (n.warning != nil ? "  ⚠︎" : "")
    }

    var selectedNodes: [ArchiveNode] {
        view.selectionIndexPaths.compactMap { view.item(at: $0) as? ArchiveNode }
    }

    @objc func clicked() {
        guard let b = owner?.browser else { return }
        let sel = selectedNodes
        if sel.count == 1, sel[0].isFolder, !(sel[0].isPackage && !b.expandPackages) {
            b.go(to: sel[0], record: false)
        } else if let parent = sel.first?.parent, parent !== b.folder {
            b.go(to: parent, record: false)
        }
        b.selection = sel
        owner?.selectionChanged()
    }
    @objc func doubleClicked() { owner?.openSelected() }
}

// MARK: Icons view (G-A3.5)

final class IconCollectionView: NSCollectionView {
    weak var owner: EntryViewOwner?
    override func mouseDown(with e: NSEvent) {
        super.mouseDown(with: e)
        if e.clickCount == 2, !selectionIndexPaths.isEmpty { owner?.openSelected() }
    }
    override func keyDown(with e: NSEvent) {
        if e.charactersIgnoringModifiers == " " { owner?.quickLookToggle(); return }
        if e.keyCode == 36 { if owner?.canEdit == true { owner?.renameSelected() } else { owner?.openSelected() }; return }
        if e.keyCode == 76 { owner?.openSelected(); return }
        if (e.keyCode == 51 || e.keyCode == 117) && !e.modifierFlags.contains(.command) { owner?.deleteSelected(); return }
        super.keyDown(with: e)
    }
    override func menu(for event: NSEvent) -> NSMenu? { owner?.contextMenu() }
}

final class IconItem: NSCollectionViewItem {
    override func loadView() {
        view = NSView()
        let iv = NSImageView()
        iv.imageScaling = .scaleProportionallyUpOrDown
        let t = NSTextField(wrappingLabelWithString: "")
        t.alignment = .center
        t.maximumNumberOfLines = 2
        t.lineBreakMode = .byTruncatingMiddle
        for v in [iv, t] as [NSView] { v.translatesAutoresizingMaskIntoConstraints = false; view.addSubview(v) }
        NSLayoutConstraint.activate([
            iv.topAnchor.constraint(equalTo: view.topAnchor, constant: 4),
            iv.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            iv.widthAnchor.constraint(equalTo: view.widthAnchor, constant: -16),
            iv.bottomAnchor.constraint(equalTo: t.topAnchor, constant: -2),
            t.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 2),
            t.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -2),
            t.bottomAnchor.constraint(equalTo: view.bottomAnchor, constant: -2),
            t.heightAnchor.constraint(equalToConstant: 30),
        ])
        imageView = iv
        textField = t
        view.wantsLayer = true
        view.layer?.cornerRadius = 6
    }
    override var isSelected: Bool {
        didSet { view.layer?.backgroundColor = isSelected ? NSColor.selectedContentBackgroundColor.withAlphaComponent(0.35).cgColor : nil }
    }
}

final class EntryIconController: NSObject, NSCollectionViewDataSource, NSCollectionViewDelegate, NSFilePromiseProviderDelegate {
    let view = IconCollectionView()
    let scroll = NSScrollView()
    weak var owner: EntryViewOwner?
    private(set) var rows: [ArchiveNode] = []
    /// Thumbnails of pictures, filled in as they are made (G-A3.5).
    var thumbnails: [ArchiveNode: NSImage] = [:]
    var thumbnailProvider: ((ArchiveNode, @escaping (NSImage?) -> Void) -> Void)?
    let promiseQueue = OperationQueue()

    override init() {
        super.init()
        let layout = NSCollectionViewFlowLayout()
        layout.minimumInteritemSpacing = 8
        layout.minimumLineSpacing = 8
        layout.sectionInset = NSEdgeInsets(top: 10, left: 10, bottom: 10, right: 10)
        view.collectionViewLayout = layout
        view.dataSource = self
        view.delegate = self
        view.isSelectable = true
        view.allowsMultipleSelection = true
        view.register(IconItem.self, forItemWithIdentifier: NSUserInterfaceItemIdentifier("icon"))
        view.setDraggingSourceOperationMask(.copy, forLocal: false)
        view.setDraggingSourceOperationMask([.copy, .move], forLocal: true)
        view.registerForDraggedTypes(EntryDrop.types)
        scroll.documentView = view
        scroll.hasVerticalScroller = true
    }

    func reload() {
        guard let b = owner?.browser, let s = owner?.currentSettings else { return }
        rows = b.rows
        let side = CGFloat(s.iconSize)
        (view.collectionViewLayout as? NSCollectionViewFlowLayout)?.itemSize = NSSize(width: side + 40, height: side + 44)
        view.reloadData()
        let keep = Set(b.selection)
        view.selectionIndexPaths = Set(rows.enumerated().filter { keep.contains($0.element) }.map { IndexPath(item: $0.offset, section: 0) })
    }

    var selectedNodes: [ArchiveNode] { view.selectionIndexPaths.sorted().map { rows[$0.item] } }

    func collectionView(_ c: NSCollectionView, numberOfItemsInSection s: Int) -> Int { rows.count }
    func collectionView(_ c: NSCollectionView, itemForRepresentedObjectAt p: IndexPath) -> NSCollectionViewItem {
        let item = c.makeItem(withIdentifier: NSUserInterfaceItemIdentifier("icon"), for: p)
        let n = rows[p.item]
        item.textField?.stringValue = n.name + (n.isEncrypted ? " 🔒" : "")
        item.textField?.toolTip = n.warning ?? n.path
        if let t = thumbnails[n] {
            item.imageView?.image = t
        } else {
            item.imageView?.image = owner?.icon(for: n, size: CGFloat(owner?.currentSettings.iconSize ?? 64))
            if owner?.currentSettings.thumbnails == true, UTType(filenameExtension: n.fileExtension)?.conforms(to: .image) == true,
               (n.size ?? .max) < 10 << 20, let provider = thumbnailProvider {
                provider(n) { [weak self] img in
                    guard let self, let img else { return }
                    self.thumbnails[n] = img
                    if let i = self.rows.firstIndex(of: n) { self.view.reloadItems(at: [IndexPath(item: i, section: 0)]) }
                }
            }
        }
        return item
    }

    func collectionView(_ c: NSCollectionView, didSelectItemsAt p: Set<IndexPath>) { sync() }
    func collectionView(_ c: NSCollectionView, didDeselectItemsAt p: Set<IndexPath>) { sync() }
    private func sync() { owner?.browser?.selection = selectedNodes; owner?.selectionChanged() }

    func collectionView(_ c: NSCollectionView, canDragItemsAt p: Set<IndexPath>, with e: NSEvent) -> Bool { true }
    func collectionView(_ c: NSCollectionView, pasteboardWriterForItemAt p: IndexPath) -> NSPasteboardWriting? {
        let n = rows[p.item]
        return n.warning == nil ? EntryListController.promise(for: n, delegate: self, token: owner?.dragToken ?? "") : nil
    }

    func collectionView(_ c: NSCollectionView, validateDrop info: NSDraggingInfo, proposedIndexPath p: AutoreleasingUnsafeMutablePointer<NSIndexPath>,
                        dropOperation op: UnsafeMutablePointer<NSCollectionView.DropOperation>) -> NSDragOperation {
        let result = EntryDrop.operation(info, owner: owner)
        let i = p.pointee.item
        if op.pointee == .on, !(rows.indices.contains(i) && rows[i].isFolder && !rows[i].isPackage) { op.pointee = .before }
        return result
    }

    func collectionView(_ c: NSCollectionView, acceptDrop info: NSDraggingInfo, indexPath: IndexPath, dropOperation: NSCollectionView.DropOperation) -> Bool {
        let i = indexPath.item
        let onFolder = dropOperation == .on && rows.indices.contains(i) && rows[i].isFolder
        return EntryDrop.accept(info, folder: onFolder ? rows[i].path : owner?.browser?.folder.path ?? "", owner: owner)
    }
    func filePromiseProvider(_ p: NSFilePromiseProvider, fileNameForType t: String) -> String { (p.userInfo as? ArchiveNode)?.name ?? "item" }
    func filePromiseProvider(_ p: NSFilePromiseProvider, writePromiseTo url: URL, completionHandler: @escaping (Error?) -> Void) {
        guard let n = p.userInfo as? ArchiveNode, let owner else { completionHandler(nil); return }
        do { try owner.writePromise(n, to: url); completionHandler(nil) } catch { completionHandler(error) }
    }
    func operationQueue(for p: NSFilePromiseProvider) -> OperationQueue { promiseQueue }
}

// MARK: Sidebar: folders, favourites, places (G-A3.4, G-A3.26, G-A3.27)

final class SidebarGroup: NSObject {
    let title: String
    init(_ t: String) { title = t }
}

/// An archive listed under a Place.
final class PlaceArchive: NSObject {
    let url: URL
    init(_ u: URL) { url = u }
}

final class PlaceFolder: NSObject {
    let url: URL
    lazy var archives: [PlaceArchive] = ArchiveSearch.archives(in: url, recursive: false).map(PlaceArchive.init)
    init(_ u: URL) { url = u }
}

final class BookmarkItem: NSObject {
    let bookmark: ArchiveBookmark
    init(_ b: ArchiveBookmark) { bookmark = b }
}

protocol SidebarOwner: EntryViewOwner {
    func openBookmark(_ b: ArchiveBookmark)
    func openArchive(_ url: URL)
    var bookmarks: [ArchiveBookmark] { get }
    var places: [String] { get }
}

final class SidebarController: NSObject, NSOutlineViewDataSource, NSOutlineViewDelegate {
    let outline = NSOutlineView()
    let scroll = NSScrollView()
    weak var owner: SidebarOwner?
    let folders = SidebarGroup(L("Folders"))
    let favourites = SidebarGroup(L("Favourites"))
    let placesGroup = SidebarGroup(L("Places"))
    private var bookmarkItems: [BookmarkItem] = []
    private var placeItems: [PlaceFolder] = []
    private var following = false

    override init() {
        super.init()
        let c = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("name"))
        outline.addTableColumn(c)
        outline.outlineTableColumn = c
        outline.headerView = nil
        outline.style = .sourceList
        outline.floatsGroupRows = false
        outline.dataSource = self
        outline.delegate = self
        scroll.documentView = outline
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = false
    }

    func reload() {
        bookmarkItems = (owner?.bookmarks ?? []).map(BookmarkItem.init)
        placeItems = (owner?.places ?? []).map { PlaceFolder(URL(fileURLWithPath: $0, isDirectory: true)) }
        outline.reloadData()
        outline.expandItem(folders)
        outline.expandItem(favourites)
        outline.expandItem(placesGroup)
        if let root = owner?.browser?.tree.root { outline.expandItem(root) }
        follow()
    }

    /// Selects the list's current folder, opening the folders above it (G-A3.4 "follows the list").
    func follow() {
        guard let b = owner?.browser else { return }
        following = true
        defer { following = false }
        for n in b.folder.ancestry.dropLast() { outline.expandItem(n) }
        let r = outline.row(forItem: b.folder)
        if r >= 0 { outline.selectRowIndexes(IndexSet(integer: r), byExtendingSelection: false); outline.scrollRowToVisible(r) }
        else { outline.deselectAll(nil) }
    }

    private var groups: [SidebarGroup] {
        var g = [folders]
        if !bookmarkItems.isEmpty { g.append(favourites) }
        if !placeItems.isEmpty { g.append(placesGroup) }
        return g
    }

    func outlineView(_ o: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int {
        switch item {
        case nil: return groups.count
        case let g as SidebarGroup:
            if g === folders { return owner?.browser == nil ? 0 : 1 }
            return g === favourites ? bookmarkItems.count : placeItems.count
        case let n as ArchiveNode: return owner?.browser?.subfolders(of: n).count ?? 0
        case let p as PlaceFolder: return p.archives.count
        default: return 0
        }
    }

    func outlineView(_ o: NSOutlineView, child i: Int, ofItem item: Any?) -> Any {
        switch item {
        case nil: return groups[i]
        case let g as SidebarGroup:
            if g === folders { return owner!.browser!.tree.root }
            return g === favourites ? bookmarkItems[i] : placeItems[i]
        case let n as ArchiveNode: return owner!.browser!.subfolders(of: n)[i]
        case let p as PlaceFolder: return p.archives[i]
        default: return NSNull()
        }
    }

    func outlineView(_ o: NSOutlineView, isItemExpandable item: Any) -> Bool {
        switch item {
        case is SidebarGroup: return true
        case let n as ArchiveNode: return !(owner?.browser?.subfolders(of: n).isEmpty ?? true)
        case is PlaceFolder: return true
        default: return false
        }
    }

    func outlineView(_ o: NSOutlineView, isGroupItem item: Any) -> Bool { item is SidebarGroup }
    func outlineView(_ o: NSOutlineView, shouldSelectItem item: Any) -> Bool { !(item is SidebarGroup) && !(item is PlaceFolder) }

    func outlineView(_ o: NSOutlineView, viewFor c: NSTableColumn?, item: Any) -> NSView? {
        let cell = NSTableCellView()
        let t = NSTextField(labelWithString: "")
        t.lineBreakMode = .byTruncatingMiddle
        let iv = NSImageView()
        for v in [iv, t] as [NSView] { v.translatesAutoresizingMaskIntoConstraints = false; cell.addSubview(v) }
        NSLayoutConstraint.activate([
            iv.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 2), iv.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
            iv.widthAnchor.constraint(equalToConstant: 16), iv.heightAnchor.constraint(equalToConstant: 16),
            t.leadingAnchor.constraint(equalTo: iv.trailingAnchor, constant: 5), t.trailingAnchor.constraint(equalTo: cell.trailingAnchor),
            t.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
        ])
        cell.textField = t
        cell.imageView = iv
        switch item {
        case let g as SidebarGroup:
            t.stringValue = g.title.uppercased(); t.font = .systemFont(ofSize: 11, weight: .semibold); t.textColor = .secondaryLabelColor
            iv.isHidden = true
        case let n as ArchiveNode:
            t.stringValue = n.isRoot ? (owner?.browser?.level.name ?? n.name) : n.name
            iv.image = NSImage(systemSymbolName: n.isRoot ? "archivebox" : "folder", accessibilityDescription: nil)
        case let b as BookmarkItem:
            t.stringValue = b.bookmark.name
            iv.image = NSImage(systemSymbolName: "bookmark", accessibilityDescription: nil)
        case let p as PlaceFolder:
            t.stringValue = p.url.lastPathComponent
            iv.image = NSImage(systemSymbolName: "folder.badge.gearshape", accessibilityDescription: nil)
        case let a as PlaceArchive:
            t.stringValue = a.url.lastPathComponent
            iv.image = NSWorkspace.shared.icon(forFile: a.url.path)
        default: break
        }
        return cell
    }

    func outlineViewSelectionDidChange(_ n: Notification) {
        guard !following, let item = outline.item(atRow: outline.selectedRow) else { return }
        switch item {
        case let n as ArchiveNode: owner?.browser?.go(to: n)
        case let b as BookmarkItem: owner?.openBookmark(b.bookmark)
        case let a as PlaceArchive: owner?.openArchive(a.url)
        default: break
        }
    }
}

// MARK: Preview pane (G-A4.1, G-A4.2)

/// Shows the selected entry beside the list without putting it anywhere visible. HTML is shown passively: no
/// scripts, nothing loaded from the network or from other files (G-A4.2).
final class PreviewPane: NSView {
    let ql = QLPreviewView(frame: .zero, style: .compact)!
    let web: WKWebView
    let info = NSTextView()
    private let infoScroll = NSScrollView()
    private let message = NSTextField(wrappingLabelWithString: "")
    let button = NSButton(title: "", target: nil, action: nil)
    private let stack = NSStackView()
    var onButton: () -> Void = {}

    override init(frame: NSRect) {
        let config = WKWebViewConfiguration()
        config.defaultWebpagePreferences.allowsContentJavaScript = false
        config.websiteDataStore = .nonPersistent()
        web = WKWebView(frame: .zero, configuration: config)
        super.init(frame: frame)
        PassiveWeb.block(web)
        info.isEditable = false
        info.drawsBackground = false
        info.textContainerInset = NSSize(width: 6, height: 6)
        infoScroll.documentView = info
        infoScroll.hasVerticalScroller = true
        infoScroll.drawsBackground = false
        info.autoresizingMask = [.width]
        message.alignment = .center
        message.textColor = .secondaryLabelColor
        button.bezelStyle = .rounded
        button.target = self
        button.action = #selector(pressed)
        stack.orientation = .vertical
        stack.distribution = .fill
        stack.translatesAutoresizingMaskIntoConstraints = false
        for v in [ql, web, message, button, infoScroll] as [NSView] { stack.addArrangedSubview(v) }
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor), stack.trailingAnchor.constraint(equalTo: trailingAnchor),
            stack.topAnchor.constraint(equalTo: topAnchor), stack.bottomAnchor.constraint(equalTo: bottomAnchor),
            infoScroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 120),
        ])
        show(nil, note: L("Select an item to preview it."), info: nil)
    }
    required init?(coder: NSCoder) { fatalError() }

    @objc private func pressed() { onButton() }

    /// `url` is the taken-out entry (nil: show only the note and info).
    func show(_ url: URL?, note: String?, info text: NSAttributedString?, button title: String? = nil) {
        ql.isHidden = true; web.isHidden = true
        if let url {
            let ext = url.pathExtension.lowercased()
            if ["html", "htm", "xhtml", "svg", "webarchive"].contains(ext) {
                web.isHidden = false
                PassiveWeb.load(url, in: web)
            } else {
                ql.isHidden = false
                ql.previewItem = url as NSURL
            }
        } else {
            ql.previewItem = nil
        }
        message.stringValue = note ?? ""
        message.isHidden = note == nil
        button.title = title ?? ""
        button.isHidden = title == nil
        infoScroll.isHidden = text == nil
        info.textStorage?.setAttributedString(text ?? NSAttributedString())
    }
}

enum PassiveWeb {
    /// Blocks every load except the page itself.
    static func block(_ web: WKWebView) {
        let rules = #"[{"trigger":{"url-filter":".*","resource-type":["image","style-sheet","script","font","raw","svg-document","media","popup","fetch","websocket","other"]},"action":{"type":"block"}}]"#
        WKContentRuleListStore.default()?.compileContentRuleList(forIdentifier: "archiver.passive", encodedContentRuleList: rules) { list, _ in
            if let list { web.configuration.userContentController.add(list) }
        }
    }

    /// The page's text only, with no base address, so relative references inside the archive aren't followed.
    static func load(_ url: URL, in web: WKWebView) {
        guard let data = try? Data(contentsOf: url, options: .mappedIfSafe) else { return }
        if url.pathExtension.lowercased() == "svg" {
            web.load(data, mimeType: "image/svg+xml", characterEncodingName: "utf-8", baseURL: URL(string: "about:blank")!)
            return
        }
        let html = String(data: data.prefix(20 << 20), encoding: .utf8) ?? String(data: data.prefix(20 << 20), encoding: .isoLatin1) ?? ""
        web.loadHTMLString(html, baseURL: nil)
    }
}
