import AppKit
import ArchiverShared

/// Share › "Compress with …" from any app (G-A1.7): the shared files go to the app's Compress window through the
/// same hand-off as the Finder menu. Nothing here touches the files.
@objc(ShareViewController)
final class ShareViewController: NSViewController {
    override func loadView() { view = NSView(frame: NSRect(x: 0, y: 0, width: 1, height: 1)) }

    override func viewDidLoad() {
        super.viewDidLoad()
        let providers = (extensionContext?.inputItems as? [NSExtensionItem] ?? []).flatMap { $0.attachments ?? [] }
        let group = DispatchGroup()
        let lock = NSLock()
        var paths: [String] = []
        for p in providers where p.hasItemConformingToTypeIdentifier("public.file-url") {
            group.enter()
            p.loadItem(forTypeIdentifier: "public.file-url", options: nil) { item, _ in
                let url = (item as? URL) ?? (item as? Data).flatMap { URL(dataRepresentation: $0, relativeTo: nil) }
                if let url, url.isFileURL { lock.lock(); paths.append(url.path); lock.unlock() }
                group.leave()
            }
        }
        group.notify(queue: .main) { [weak self] in
            self?.handOff(paths)
            self?.extensionContext?.completeRequest(returningItems: nil)
        }
    }

    private func handOff(_ paths: [String]) {
        let info = Bundle.main.infoDictionary ?? [:]
        guard !paths.isEmpty, let appID = info["ArchiverAppBundleID"] as? String, let scheme = info["ArchiverURLScheme"] as? String else { return }
        let name = UUID().uuidString
        let dir = SharedFolders.finder(bundleID: appID).appendingPathComponent(SharedFolders.handoffFolder)
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let target = (paths[0] as NSString).deletingLastPathComponent
            try FinderHandoff(action: .compressDialog, target: target, paths: paths).encoded()
                .write(to: dir.appendingPathComponent(name + ".json"), options: .atomic)
        } catch { return }
        if let url = URL(string: "\(scheme)://finder?list=\(name)") { NSWorkspace.shared.open(url) }
    }
}
