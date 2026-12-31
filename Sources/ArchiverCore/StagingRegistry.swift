import Foundation

/// Remembers the staging folders and partial archive files of running jobs, so that what a crash leaves behind is
/// removed at the next launch (G-A2.45, G-A1.41, G-A4.14). One small JSON list in the app's support folder.
public final class StagingRegistry: @unchecked Sendable {
    let file: URL
    private let lock = NSLock()

    public init(folder: URL) {
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        file = folder.appendingPathComponent("in-progress.json")
    }

    public func add(_ url: URL) { update { $0.insert(url.path) } }
    public func remove(_ url: URL) { update { $0.remove(url.path) } }

    public var paths: [String] { lock.lock(); defer { lock.unlock() }; return Array(read()).sorted() }

    /// Removes leftovers from earlier runs. Only items whose names carry our own staging or partial prefix are
    /// touched, whatever the list says. Returns what was removed.
    @discardableResult
    public func cleanLeftovers() -> [String] {
        lock.lock(); defer { lock.unlock() }
        var removed: [String] = []
        for p in read() {
            let name = (p as NSString).lastPathComponent
            guard name.hasPrefix(StableIDs.stagingPrefix) || name.hasPrefix(StableIDs.partialPrefix) else { continue }
            if FileManager.default.fileExists(atPath: p) || ArchiveNaming.isSymlink(URL(fileURLWithPath: p)) {
                Extractor.removeTree(URL(fileURLWithPath: p), fm: .default)
                removed.append(p)
            }
        }
        write([])
        return removed
    }

    private func update(_ f: (inout Set<String>) -> Void) {
        lock.lock(); defer { lock.unlock() }
        var s = read(); f(&s); write(s)
    }
    private func read() -> Set<String> {
        guard let d = try? Data(contentsOf: file), let a = try? JSONDecoder().decode([String].self, from: d) else { return [] }
        return Set(a)
    }
    private func write(_ s: Set<String>) {
        if let d = try? JSONEncoder().encode(Array(s).sorted()) { try? d.write(to: file, options: .atomic) }
    }
}
