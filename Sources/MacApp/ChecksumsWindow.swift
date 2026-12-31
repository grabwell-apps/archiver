import AppKit
import ArchiverCore
import SwiftUI

/// Show Checksums… (G-A7.3, G-A13.12): the checksums of the selected entries (or all of them), one combined value for
/// several, the archive file's own on request, and a pasted value compared with all of them. Resizable; the list
/// stretches.
final class ChecksumsModel: ObservableObject {
    let archive: URL
    let paths: [String]
    let passwords: [String]
    let settings: SettingsModel
    let gateway: SystemGateway

    @Published var kinds: [ChecksumKind] { didSet { if kinds != oldValue { settings.value.checksumKinds = kinds; compute() } } }
    @Published var uppercase: Bool { didSet { settings.value.checksumUppercase = uppercase } }
    @Published var report = ChecksumReport(lines: [], combined: [:])
    @Published var fileLine: ChecksumLine?
    @Published var working = false
    @Published var fraction: Double?
    @Published var failure: String?
    @Published var compareText = ""
    @Published var selected: String?
    private var cancel = CancelToken()
    private var generation = 0

    init(archive: URL, paths: [String], passwords: [String], settings: SettingsModel, gateway: SystemGateway) {
        self.archive = archive
        self.paths = paths
        self.passwords = passwords
        self.settings = settings
        self.gateway = gateway
        kinds = settings.value.checksumKinds.isEmpty ? [.sha256] : settings.value.checksumKinds
        uppercase = settings.value.checksumUppercase
    }

    var allKinds: Bool { kinds.count == ChecksumKind.allCases.count }

    func show(_ v: String) -> String { uppercase ? v.uppercased() : v }

    /// Runs off the main thread; `done` (tests) is called on the main thread when it ends.
    func compute(done: (() -> Void)? = nil) {
        cancel.cancel()
        let token = CancelToken()
        cancel = token
        generation += 1
        let gen = generation
        working = true; failure = nil; fraction = nil
        let (url, paths, kinds, pw) = (archive, paths, kinds, passwords)
        let hadFile = fileLine != nil
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            var rep: ChecksumReport?
            var file: ChecksumLine?
            var why: String?
            do {
                rep = try Checksums.report(url, paths: paths, kinds: kinds, passwords: pw, cancel: token) { p in
                    guard p.totalBytes > 0 else { return }
                    let f = Double(p.doneBytes) / Double(p.totalBytes)
                    DispatchQueue.main.async { if self?.generation == gen { self?.fraction = f } }
                }
                if hadFile { file = try Checksums.file(url, kinds: kinds, cancel: token) }
            } catch ArchiveError.cancelled {
                return
            } catch let e as ArchiveError { why = e.message } catch { why = error.localizedDescription }
            DispatchQueue.main.async {
                guard let self, self.generation == gen else { return }
                if let rep { self.report = rep }
                if hadFile { self.fileLine = file }
                self.failure = why
                self.working = false
                done?()
            }
        }
    }

    func stop() { cancel.cancel(); working = false }

    func computeFile(done: (() -> Void)? = nil) {
        let (url, kinds) = (archive, kinds)
        working = true
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let line = try? Checksums.file(url, kinds: kinds)
            DispatchQueue.main.async { self?.fileLine = line; self?.working = false; done?() }
        }
    }

    /// The paste-compare line (G-A7.3): a green check with what matched, or a red cross.
    var comparison: (ok: Bool, text: String)? {
        let typed = compareText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !typed.isEmpty else { return nil }
        if let m = report.match(typed) {
            if m.combined { return (true, L("The checksum matches all %d items together (%@).", report.lines.count, m.kind.label)) }
            return (true, L("The checksum matches “%@” (%@).", SafePath.displayName(m.line?.path ?? ""), m.kind.label))
        }
        if let f = fileLine, let k = ChecksumKind.matching(hexLength: Checksums.normalised(typed).count).first(where: { f.values[$0] == Checksums.normalised(typed) }) {
            return (true, L("The checksum matches the archive file (%@).", k.label))
        }
        if Checksums.normalised(typed).isEmpty { return (false, L("That isn't a checksum: use the hexadecimal digits only.")) }
        let open = ChecksumKind.matching(hexLength: Checksums.normalised(typed).count).filter { !kinds.contains($0) }
        if !open.isEmpty, kinds.count < ChecksumKind.allCases.count {
            return (false, L("No match among the checksums shown. It could be %@: choose it above.", open.map(\.label).joined(separator: L(" or "))))
        }
        return (false, L("No item has this checksum."))
    }

    func pasteToCompare() { compareText = gateway.pastedText() ?? "" }

    private var selectedLine: ChecksumLine? { report.lines.first { $0.path == selected } ?? (report.lines.count == 1 ? report.lines.first : nil) }

    func copyValue() {
        guard let l = selectedLine else { return }
        gateway.copyText(kinds.compactMap { k in l.values[k].map { kinds.count == 1 ? show($0) : "\(k.label): \(show($0))" } }.joined(separator: "\n"))
    }
    func copyPath() { if let l = selectedLine { gateway.copyText(l.path) } }

    /// Copy All: one block per kind, in the form checksum tools read back.
    var allText: String {
        kinds.map { k in
            (kinds.count > 1 ? "# \(k.label)\n" : "") + Checksums.text(report.lines, kind: k, uppercase: uppercase)
        }.joined(separator: "\n")
    }
    func copyAll() { gateway.copyText(allText) }

    func save() {
        let k = kinds.first ?? .sha256
        let base = ArchiveNaming.baseName(of: archive)
        guard let dest = gateway.chooseSaveLocation(name: base + "." + (kinds.count == 1 ? k.fileExtension : "txt"),
                                                    message: L("Save the checksums of “%@”.", archive.lastPathComponent)) else { return }
        do { try allText.write(to: dest, atomically: true, encoding: .utf8) } catch {
            _ = gateway.ask(Question(title: L("The checksums couldn't be saved"), text: error.localizedDescription, buttons: [L("OK")], warning: true))
        }
    }

    func reveal() { gateway.reveal([archive]) }
}

struct ChecksumsView: View {
    @ObservedObject var m: ChecksumsModel

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Menu(m.allKinds ? L("All Checksums") : m.kinds.map(\.label).joined(separator: ", ")) {
                    ForEach(ChecksumKind.allCases, id: \.self) { k in
                        Button { toggle(k) } label: {
                            if m.kinds.contains(k) { Label(k.label, systemImage: "checkmark") } else { Text(k.label) }
                        }
                    }
                    Divider()
                    Button(L("All")) { m.kinds = ChecksumKind.allCases }
                    Button(L("Only SHA-256")) { m.kinds = [.sha256] }
                }
                .frame(maxWidth: 260)
                Toggle(L("Uppercase"), isOn: $m.uppercase)
                Spacer()
                if m.working {
                    if let f = m.fraction { ProgressView(value: f).frame(width: 120) } else { ProgressView().controlSize(.small) }
                    Button(L("Stop")) { m.stop() }
                }
            }
            if let f = m.failure { Text(f).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true) }
            List(selection: $m.selected) {
                ForEach(m.report.lines, id: \.path) { l in
                    VStack(alignment: .leading, spacing: 2) {
                        HStack {
                            Text(SafePath.displayName(l.path)).bold().lineLimit(1).truncationMode(.middle)
                            Spacer()
                            Text(ByteFormat.string(l.size)).foregroundStyle(.secondary)
                        }
                        values(l.values)
                    }
                    .tag(l.path)
                }
                if m.report.lines.count > 1 {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(L("All %d items together", m.report.lines.count)).bold()
                        values(m.report.combined)
                    }
                }
                if let f = m.fileLine {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(L("The archive file, %@", ByteFormat.string(f.size))).bold()
                        values(f.values)
                    }
                }
            }
            .frame(minHeight: 160)
            HStack {
                TextField(L("Paste a checksum to compare"), text: $m.compareText)
                    .font(.system(.body, design: .monospaced))
                Button(L("Paste")) { m.pasteToCompare() }
            }
            if let c = m.comparison {
                Label(c.text, systemImage: c.ok ? "checkmark.circle.fill" : "xmark.circle.fill")
                    .foregroundStyle(c.ok ? .green : .red)
            }
            HStack {
                Button(L("Copy Value")) { m.copyValue() }.disabled(m.report.lines.isEmpty)
                Button(L("Copy Path")) { m.copyPath() }.disabled(m.report.lines.isEmpty)
                Button(L("Copy All")) { m.copyAll() }.disabled(m.report.lines.isEmpty)
                Button(L("Save…")) { m.save() }.disabled(m.report.lines.isEmpty)
                Spacer()
                Button(L("Archive File")) { m.computeFile() }.disabled(m.fileLine != nil || m.working)
                    .help(L("The checksum of the archive file itself, to compare with the one its sender published."))
                Button(L("Show in Finder")) { m.reveal() }
            }
        }
        .padding(16)
        .frame(minWidth: 560, minHeight: 360)
    }

    private func toggle(_ k: ChecksumKind) {
        var ks = m.kinds
        if let i = ks.firstIndex(of: k) { if ks.count > 1 { ks.remove(at: i) } } else { ks.append(k) }
        m.kinds = ChecksumKind.allCases.filter(ks.contains)
    }

    private func values(_ v: [ChecksumKind: String]) -> some View {
        ForEach(m.kinds, id: \.self) { k in
            if let s = v[k] {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    if m.kinds.count > 1 { Text(k.label).foregroundStyle(.secondary).frame(width: 70, alignment: .leading) }
                    Text(m.show(s)).font(.system(.caption, design: .monospaced)).textSelection(.enabled).lineLimit(2)
                }
            }
        }
    }
}

enum ChecksumsWindows {
    private static var open: [NSWindowController] = []

    static func show(_ model: ChecksumsModel, title: String) {
        let w = NSWindow(contentViewController: NSHostingController(rootView: ChecksumsView(m: model)))
        w.title = title
        w.styleMask.insert(.resizable)
        w.setContentSize(NSSize(width: 680, height: 480))
        w.contentMinSize = NSSize(width: 560, height: 360)
        w.isReleasedWhenClosed = false
        let c = NSWindowController(window: w)
        open.append(c)
        NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: w, queue: .main) { _ in
            model.stop()
            open.removeAll { $0 === c }
        }
        WindowPlacement.place(w)
        c.showWindow(nil)
        model.compute()
    }
}
