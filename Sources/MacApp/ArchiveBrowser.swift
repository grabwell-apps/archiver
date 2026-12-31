import Foundation
import ArchiverCore

/// The archive window's state and rules, without any views: where you are, history, what is listed, selection, and
/// what opening an entry does (G-A3.1–A3.22, G-A3.31, G-A4.8–A4.11). The window renders it; the self-test drives it.
final class ArchiveBrowser {
    /// One level: the archive itself, or an archive inside it opened in place (G-A3.31).
    struct Level {
        var url: URL
        var name: String
        var tree: ArchiveTree
        /// The cache folder holding a nested archive's file (nil for the outermost archive).
        var cacheFolder: URL?
        var passwords: [String]
        /// The folder of the outer level where this archive sits.
        var parentFolder: String
        /// Its own path in the outer level ("" for the outermost archive): where changes are written back.
        var entryPath = ""
    }

    private(set) var levels: [Level]
    private(set) var folder: ArchiveNode
    private var backStack: [(depth: Int, path: String)] = []
    private var forwardStack: [(depth: Int, path: String)] = []
    var layout: WindowLayout
    var showHidden: Bool
    var expandPackages: Bool
    var foldersFirst: Bool
    var search = "" { didSet { changed() } }
    var searchWholeArchive = false { didSet { changed() } }
    var selection: [ArchiveNode] = []
    /// Called after anything that changes what is shown.
    var onChange: () -> Void = {}

    init(tree: ArchiveTree, passwords: [String], settings s: ArchiverCore.Settings, layout: WindowLayout? = nil) {
        levels = [Level(url: tree.url, name: tree.url.lastPathComponent, tree: tree, cacheFolder: nil, passwords: passwords, parentFolder: "")]
        folder = tree.root
        self.layout = layout ?? s.layout
        showHidden = s.showHidden
        expandPackages = s.expandPackages
        foldersFirst = s.foldersFirst
    }

    var tree: ArchiveTree { levels[levels.count - 1].tree }
    var level: Level { levels[levels.count - 1] }
    var outermost: URL { levels[0].url }
    var isNested: Bool { levels.count > 1 }

    private func changed() { onChange() }

    // MARK: What is listed

    /// The rows of the list: search results, the flat list, or the folder's children, sorted (G-A3.6, G-A3.8, G-A3.14).
    var rows: [ArchiveNode] {
        let base: [ArchiveNode]
        if !search.trimmingCharacters(in: .whitespaces).isEmpty {
            base = tree.search(search, under: folder, wholeArchive: searchWholeArchive, showHidden: showHidden)
        } else if layout.flat {
            base = tree.flat(under: folder, showHidden: showHidden, expandPackages: expandPackages)
        } else {
            base = tree.children(of: folder, showHidden: showHidden, expandPackages: expandPackages)
        }
        return ListSort.sort(base, by: layout.sortColumn, ascending: layout.sortAscending, foldersFirst: foldersFirst)
    }

    func children(of n: ArchiveNode) -> [ArchiveNode] {
        ListSort.sort(tree.children(of: n, showHidden: showHidden, expandPackages: expandPackages),
                      by: layout.sortColumn, ascending: layout.sortAscending, foldersFirst: foldersFirst)
    }

    /// Folders for the sidebar tree (G-A3.4).
    func subfolders(of n: ArchiveNode) -> [ArchiveNode] {
        tree.children(of: n, showHidden: showHidden, expandPackages: expandPackages)
            .filter { $0.isFolder && (expandPackages || !$0.isPackage) }
            .sorted { ($0.name as NSString).localizedStandardCompare($1.name) == .orderedAscending }
    }

    /// Clicking a column header: the same column reverses; a new one starts largest or newest first where that
    /// makes sense (G-A3.8).
    func sort(by c: ListColumn) {
        if layout.sortColumn == c { layout.sortAscending.toggle() } else { layout.sortColumn = c; layout.sortAscending = !c.descendingFirst }
        changed()
    }

    // MARK: Moving around (G-A3.2, G-A3.3)

    func go(to node: ArchiveNode, record: Bool = true) {
        guard node.isFolder else { return }
        if record, node !== folder {
            backStack.append((levels.count, folder.path))
            forwardStack.removeAll()
        }
        folder = node
        search = ""
        selection = []
        changed()
    }

    var canGoBack: Bool { !backStack.isEmpty }
    var canGoForward: Bool { !forwardStack.isEmpty }
    var canGoUp: Bool { !folder.isRoot || isNested }

    func goBack() { step(from: &backStack, to: &forwardStack) }
    func goForward() { step(from: &forwardStack, to: &backStack) }

    private func step(from: inout [(depth: Int, path: String)], to: inout [(depth: Int, path: String)]) {
        guard let target = from.popLast() else { return }
        to.append((levels.count, folder.path))
        while levels.count > target.depth { dropLevel() }
        folder = tree.node(at: target.path) ?? tree.root
        search = ""
        selection = []
        changed()
    }

    /// ⌘↑: the enclosing folder; at a nested archive's top, back to the folder holding it.
    func goUp() {
        if let p = folder.parent {
            let came = folder
            go(to: p)
            selection = [came]
        } else if isNested {
            backStack.append((levels.count, folder.path))
            forwardStack.removeAll()
            let came = level.name
            let parentPath = level.parentFolder
            dropLevel()
            folder = tree.node(at: parentPath) ?? tree.root
            selection = folder.children.filter { $0.name == came }
            changed()
        }
    }

    func goRoot() { go(to: tree.root) }

    /// ⇧⌘G: a typed path inside the archive; false when there is no such folder.
    @discardableResult
    func go(toPath raw: String) -> Bool {
        let p = raw.trimmingCharacters(in: CharacterSet(charactersIn: "/ "))
        if p.isEmpty { goRoot(); return true }
        guard let n = tree.node(at: p) else { return false }
        if n.isFolder { go(to: n) } else if let parent = n.parent { go(to: parent); selection = [n]; changed() }
        return true
    }

    /// The path bar: every level and folder, outermost first (G-A3.3).
    var pathParts: [(title: String, depth: Int, path: String)] {
        var out: [(String, Int, String)] = []
        for (i, l) in levels.enumerated() {
            let current = i == levels.count - 1
            let node = current ? folder : (levels[i + 1].parentFolder.isEmpty ? l.tree.root : l.tree.node(at: levels[i + 1].parentFolder) ?? l.tree.root)
            for n in node.ancestry { out.append((n.isRoot ? l.name : n.name, i + 1, n.path)) }
        }
        return out
    }

    func go(depth: Int, path: String) {
        guard depth >= 1, depth <= levels.count else { return }
        backStack.append((levels.count, folder.path))
        forwardStack.removeAll()
        while levels.count > depth { dropLevel() }
        folder = tree.node(at: path) ?? tree.root
        search = ""
        selection = []
        changed()
    }

    // MARK: Nested archives (G-A3.31)

    func isArchive(_ n: ArchiveNode) -> Bool {
        guard !n.isFolder, n.warning == nil else { return false }
        let l = n.name.lowercased()
        return ArchiveNaming.archiveExtensions.contains { l.hasSuffix("." + $0) }
    }

    /// Opens an archive entry as a new level. `take` takes the entry out (the cache) and `load` lists it.
    func enter(_ n: ArchiveNode, take: (ArchiveNode) throws -> (folder: URL, url: URL), load: (URL) throws -> (ArchiveTree, [String])) throws {
        let got = try take(n)
        let (inner, passwords) = try load(got.url)
        backStack.append((levels.count, folder.path))
        forwardStack.removeAll()
        levels.append(Level(url: got.url, name: n.name, tree: inner, cacheFolder: got.folder, passwords: passwords, parentFolder: folder.path,
                            entryPath: n.path))
        folder = inner.root
        search = ""
        selection = []
        changed()
    }

    /// Nested levels' cache folders, to remove when they're left or the window closes.
    var onLeaveLevel: (URL) -> Void = { _ in }

    private func dropLevel() {
        guard levels.count > 1 else { return }
        let l = levels.removeLast()
        if let c = l.cacheFolder { onLeaveLevel(c) }
        // History entries deeper than where we are can't be returned to.
        backStack.removeAll { $0.depth > levels.count }
        forwardStack.removeAll { $0.depth > levels.count }
    }

    /// New trees for every level after a change was written (M6): the same folder (or the nearest one left) and the
    /// selection by path, or `select` when given.
    func refresh(trees: [ArchiveTree], select: [String]? = nil) {
        guard trees.count == levels.count else { return }
        let path = folder.path
        let names = select.map(Set.init) ?? Set(selection.map(\.path))
        for i in levels.indices { levels[i].tree = trees[i] }
        var p = path
        while tree.node(at: p) == nil && !p.isEmpty { p = (p as NSString).deletingLastPathComponent }
        folder = tree.node(at: p) ?? tree.root
        selection = names.compactMap { tree.node(at: $0) }
        changed()
    }

    /// Passwords that opened a level (asked again when a change needs one).
    func setPasswords(_ p: [String], depth: Int) {
        guard levels.indices.contains(depth) else { return }
        levels[depth].passwords = p
    }

    /// Replaces the outermost tree after a reload (G-A11.10): back to the same folder when it still exists.
    func reload(_ t: ArchiveTree) {
        while levels.count > 1 { dropLevel() }
        let path = folder.path
        levels[0].tree = t
        folder = t.node(at: path) ?? t.root
        let names = Set(selection.map(\.path))
        selection = rows.filter { names.contains($0.path) }
        backStack.removeAll(); forwardStack.removeAll()
        changed()
    }

    // MARK: Selection (G-A3.20, G-A3.21)

    func selectAll() { selection = rows; changed() }
    func selectNone() { selection = []; changed() }
    func invertSelection() { let s = Set(selection); selection = rows.filter { !s.contains($0) }; changed() }
    func select(pattern: String) { selection = ArchiveTree.select(rows, pattern: pattern); changed() }
    func selectSameKind() {
        let kinds = Set(selection.map(\.kindName))
        selection = rows.filter { kinds.contains($0.kindName) }
        changed()
    }

    func copyText(paths: Bool) -> String {
        selection.map { paths ? ListFormat.cell($0, .path) : $0.name }.joined(separator: "\n")
    }

    /// "12 items, 4.2 MB" or "3 of 12 selected, 1 MB"; a padlock when encrypted (G-A3.19).
    func status(sizes: SizeStyle) -> String {
        let shown = rows
        let lock = tree.isEncrypted ? "🔒 " : ""
        func total(_ ns: [ArchiveNode]) -> Int64 { ns.reduce(0) { $0 + ($1.size ?? 0) } }
        if selection.isEmpty {
            return lock + L("%@, %@", itemCount(shown.count), ListFormat.size(total(shown), style: sizes))
        }
        return lock + L("%d of %d selected, %@", selection.count, shown.count, ListFormat.size(total(selection), style: sizes))
    }

    // MARK: Extracting from the window (G-A2.36)

    enum ExtractScope { case selected, shown, all }

    /// Paths to extract and the folder to strip, so selected items land without the folders above them.
    func extractSelection(_ scope: ExtractScope) -> (only: [String]?, strip: String?) {
        switch scope {
        case .all: return (nil, nil)
        case .shown:
            let s = rows.filter { $0.warning == nil }.map(\.path)
            return (s, search.isEmpty && !layout.flat && !folder.isRoot ? folder.path : nil)
        case .selected:
            let s = selection.filter { $0.warning == nil }
            let commonParent = Set(s.map { $0.parent?.path ?? "" })
            return (s.map(\.path), commonParent.count == 1 && !(commonParent.first ?? "").isEmpty ? commonParent.first : nil)
        }
    }

    /// "Extract here" for a nested level goes next to the outermost archive, never into the cache.
    var hereFolder: URL { outermost.deletingLastPathComponent() }

    // MARK: Opening entries (G-A4.8–A4.11)

    enum Decision: Equatable {
        case folder, nested, extract, preview, quickLook
        /// Take it out (the whole archive when its type needs its neighbours), then open it; `program` asks first.
        case open(whole: Bool, program: Bool, app: String?)
    }

    func decide(_ n: ArchiveNode, settings s: ArchiverCore.Settings) -> Decision {
        if n.isFolder && !(n.isPackage && !expandPackages) { return .folder }
        let rule = OpenRule.action(for: n.name, rules: s.openRules)
        if rule == nil, isArchive(n) { return .nested }
        let program = s.warnBeforePrograms && ProgramCheck.isProgram(n.name, permissions: n.item?.permissions)
        let whole = NameMask.matches(n.name, masks: s.takeWholeArchiveFor)
        switch rule?.action {
        case .preview: return .preview
        case .quickLook: return .quickLook
        case .extract: return .extract
        case .openWith: return .open(whole: whole, program: program, app: rule?.app.isEmpty == false ? rule?.app : nil)
        case .open, nil: return .open(whole: whole, program: program, app: s.editorApp.isEmpty ? nil : s.editorApp)
        }
    }

    // MARK: Export (G-A3.34)

    func export(style: ListingExport.Style) -> String {
        var cols = layout.columns
        if (layout.flat || !search.isEmpty), !cols.contains(.path) { cols.append(.path) }
        return ListingExport.render(rows, columns: cols, style: style, title: ListingExport.reportTitle(tree))
    }

    // MARK: Bookmarks (G-A3.26)

    func bookmark(named name: String? = nil) -> ArchiveBookmark {
        ArchiveBookmark(name: name ?? (folder.isRoot ? outermost.lastPathComponent : outermost.lastPathComponent + " › " + folder.name),
                        archive: outermost.path, folder: isNested ? "" : folder.path)
    }

    /// Where the window is, to reopen it later (G-A9.16).
    func saved() -> SavedWindow { SavedWindow(archive: outermost.path, folder: isNested ? "" : folder.path, layout: layout) }
}
