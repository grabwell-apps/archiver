import AppKit
import ArchiverCore

/// Entries of a changeable archive opened in other apps. When one is saved, the change can go back into the archive
/// it came from, even after its window moved elsewhere or closed (G-A4.12, G-A4.13, G-A13.26).
/// The copies are checked every 2 seconds while anything is watched; only the watched files are written back,
/// never an editor's lock, backup or side files.
final class EditWatcher {
    struct Item: Identifiable {
        let id = UUID()
        let file: URL
        /// The cache folder holding the copy (kept until the app quits while watched).
        let cacheFolder: URL
        let target: EditTarget
        let entryPath: String
        /// The copy as it was taken out or last written into the archive.
        var written: EditHistory.Stamp?
        /// The state last answered with "Not Now".
        var asked: EditHistory.Stamp?

        var name: String { file.lastPathComponent }
        var current: EditHistory.Stamp? { EditHistory.Stamp(file) }
        var isChanged: Bool { let c = current; return c != nil && c != written }
        /// "inner.zip in outer.zip" for nested archives.
        var archiveName: String {
            target.levels.reversed().map(\.url.lastPathComponent).joined(separator: L(" in "))
        }
    }

    private(set) var items: [Item] = []
    let gateway: SystemGateway
    let settings: () -> ArchiverCore.Settings
    /// Writes an item back and calls back with the result (set by the app: a job, or the archive window's change).
    var writeBack: (Item, @escaping (Bool) -> Void) -> Void = { _, done in done(false) }
    /// The self-test checks by hand instead of on a timer.
    var useTimer = true
    static let interval: TimeInterval = 2
    private var timer: Timer?
    private var asking = false
    private var writing = Set<UUID>()

    init(gateway: SystemGateway, settings: @escaping () -> ArchiverCore.Settings) {
        self.gateway = gateway
        self.settings = settings
    }

    func watch(file: URL, cacheFolder: URL, target: EditTarget, entryPath: String) {
        items.removeAll { $0.file == file }
        items.append(Item(file: file, cacheFolder: cacheFolder, target: target, entryPath: entryPath, written: EditHistory.Stamp(file)))
        if useTimer, timer == nil {
            timer = Timer.scheduledTimer(withTimeInterval: Self.interval, repeats: true) { [weak self] _ in self?.check() }
        }
    }

    /// Asks about (or writes back) every copy saved since it was last written.
    func check() {
        guard !asking else { return }
        for item in items where item.isChanged && !writing.contains(item.id) {
            let now = item.current
            if settings().autoUpdateEdits { write(item); continue }
            if item.asked != nil && item.asked == now { continue }
            asking = true
            let answer = gateway.ask(Question(title: L("“%@” was changed", item.name),
                                              text: L("Update it in “%@”? The archive is written again with the new version.", item.archiveName),
                                              buttons: [L("Update"), L("Not Now"), L("Stop Watching")]))
            asking = false
            switch answer {
            case 0: write(item)
            case 2: remove([item])
            default: if let i = index(item) { items[i].asked = now }
            }
        }
        if items.isEmpty { timer?.invalidate(); timer = nil }
    }

    private func index(_ item: Item) -> Int? { items.firstIndex { $0.id == item.id } }

    private func write(_ item: Item, done: ((Bool) -> Void)? = nil) {
        writing.insert(item.id)
        let stamp = item.current
        writeBack(item) { [weak self] ok in
            guard let self else { return }
            self.writing.remove(item.id)
            if ok, let i = self.index(item) { self.items[i].written = stamp; self.items[i].asked = nil }
            done?(ok)
        }
    }

    /// Writes several back one after another (closing a window, quitting).
    func writeAll(_ list: [Item], done: @escaping (Bool) -> Void) {
        guard let first = list.first else { done(true); return }
        write(first) { [weak self] ok in
            guard ok, let self else { done(false); return }
            self.writeAll(Array(list.dropFirst()), done: done)
        }
    }

    /// Copies saved but not yet written back, for one archive or all.
    func pending(for outermost: URL? = nil) -> [Item] {
        items.filter { (outermost == nil || $0.target.outermost == outermost) && $0.isChanged && !writing.contains($0.id) }
    }

    /// "Don't Update": the changes stay in the copies only, and nothing asks about them again.
    func dismiss(_ list: [Item]) {
        for item in list { if let i = index(item) { items[i].written = items[i].current } }
    }

    func remove(_ list: [Item]) {
        let ids = Set(list.map(\.id))
        items.removeAll { ids.contains($0.id) }
    }

    /// Whether a cache folder is still needed: a watched copy, or a nested archive a watched copy writes back through.
    func holds(_ folder: URL) -> Bool {
        let prefix = folder.standardizedFileURL.path + "/"
        return items.contains { item in
            item.cacheFolder.standardizedFileURL.path + "/" == prefix
                || item.target.levels.contains { $0.url.standardizedFileURL.path.hasPrefix(prefix) }
        }
    }

    func stop() {
        timer?.invalidate(); timer = nil
        items.removeAll()
    }
}
