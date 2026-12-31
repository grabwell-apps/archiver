import AppKit
import SwiftUI
import ArchiverCore

/// Analyse Before Compressing (G-A12.9): for each chosen item, its size, file count and how well it is likely to
/// compress with the default preset, from a sample. Read-only: nothing is written.
final class AnalyseModel: ObservableObject {
    struct Row: Identifiable {
        var id: URL { url }
        var url: URL
        var files = 0
        var bytes: Int64 = 0
        var estimated: Int64?
        var ratio: Double? { estimated.map { bytes > 0 ? Double($0) / Double(bytes) : 1 } }
        var verdict: String {
            guard let r = ratio else { return L("Can't tell") }
            switch r {
            case ..<0.35: return L("Compresses very well")
            case ..<0.7: return L("Compresses well")
            case ..<0.95: return L("Compresses a little")
            default: return L("Already compressed: store it")
            }
        }
    }

    @Published var rows: [Row] = []
    @Published var running = false
    let options: CreateOptions
    let staging: StagingRegistry

    init(items: [URL], options: CreateOptions, staging: StagingRegistry) {
        self.options = options
        self.staging = staging
        rows = items.map { Row(url: $0) }
    }

    /// Fills the rows; `wait` runs it on the calling thread (self-test).
    func start(wait: Bool = false) {
        running = true
        let items = rows.map(\.url)
        let work = { [options, staging] () -> [Row] in
            let c = Creator(staging: staging, trash: { _ in })
            return items.map { u in
                let e = c.estimate([u], options: options, sampleLimit: 2 << 20)
                return Row(url: u, files: e.files, bytes: e.bytes, estimated: e.estimated)
            }
        }
        if wait { rows = work(); running = false; return }
        DispatchQueue.global(qos: .userInitiated).async {
            let r = work()
            DispatchQueue.main.async { self.rows = r; self.running = false }
        }
    }

    var total: (bytes: Int64, estimated: Int64?) {
        let b = rows.reduce(Int64(0)) { $0 + $1.bytes }
        let e = rows.allSatisfy { $0.estimated != nil } ? rows.reduce(Int64(0)) { $0 + ($1.estimated ?? 0) } : nil
        return (b, e)
    }
}

struct AnalyseView: View {
    @ObservedObject var m: AnalyseModel
    let compress: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Table(m.rows) {
                TableColumn(L("Item")) { r in Text(r.url.lastPathComponent) }
                TableColumn(L("Files")) { r in Text("\(r.files)") }.width(60)
                TableColumn(L("Size")) { r in Text(ByteFormat.string(r.bytes)) }.width(90)
                TableColumn(L("Expected")) { r in Text(r.estimated.map(ByteFormat.string) ?? "–") }.width(90)
                TableColumn(L("Compression")) { r in Text(r.verdict) }
            }
            HStack {
                if m.running { ProgressView().controlSize(.small); Text(L("Sampling…")).foregroundStyle(.secondary) }
                else {
                    let t = m.total
                    Text(L("%@ in all; expected about %@ as %@ (from a sample).", ByteFormat.string(t.bytes),
                           t.estimated.map(ByteFormat.string) ?? "–", m.options.format.displayName))
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Button(L("Compress…"), action: compress).keyboardShortcut(.defaultAction).disabled(m.rows.isEmpty)
            }
        }
        .padding(16)
        .frame(minWidth: 560, minHeight: 280)
    }
}

extension AppDelegate {
    @objc func analyseItems(_ sender: Any?) {
        let items = gateway.chooseFiles(message: L("Choose items to analyse."), folders: true)
        guard !items.isEmpty else { return }
        showAnalyse(items)
    }

    func showAnalyse(_ items: [URL]) {
        let s = settings.value
        let model = AnalyseModel(items: items, options: s.defaultPreset.options(settings: s), staging: staging)
        var controller: NSWindowController?
        let view = AnalyseView(m: model) { [weak self] in
            self?.showCompressWindow(items)
            controller?.close()
        }
        let w = NSWindow(contentViewController: NSHostingController(rootView: view))
        w.title = L("Analyse")
        w.styleMask.insert(.resizable)
        w.isReleasedWhenClosed = false
        controller = NSWindowController(window: w)
        convertWindows.append(controller!)
        w.center()
        controller?.showWindow(nil)
        model.start()
    }
}
