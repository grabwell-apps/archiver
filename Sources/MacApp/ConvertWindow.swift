import AppKit
import SwiftUI
import ArchiverCore

/// Convert (G-A12.1, G-A12.2): a list of archives, a target (a preset or a format and level), what happens to the
/// password, where the new archives go, and whether the sources go to the Trash. View-free so the self-test drives it.
final class ConvertModel: ObservableObject {
    enum PasswordChoice: String, CaseIterable { case keep, remove, new }
    enum Output: String, CaseIterable { case beside, folder }

    @Published var archives: [URL]
    /// "" = the format and level below; otherwise a compress preset's name.
    @Published var presetName = ""
    @Published var format: CreateFormat = .sevenZip
    @Published var level: CompressionLevel = .normal
    @Published var password: PasswordChoice = .keep
    @Published var newPassword = ""
    @Published var confirmPassword = ""
    @Published var output: Output = .beside
    @Published var folder: URL?
    @Published var trashSources = false
    @Published var testAfter = true

    let settings: SettingsModel
    let gateway: SystemGateway

    init(archives: [URL], format: CreateFormat? = nil, settings: SettingsModel, gateway: SystemGateway) {
        self.archives = archives
        self.settings = settings
        self.gateway = gateway
        if let format { self.format = format }
    }

    /// Formats a conversion can write: those that hold several files (single-file formats become their tar).
    static let formats: [CreateFormat] = [.zip, .sevenZip, .tarGz, .tarXz, .tarZst, .tarBz2, .tar, .tarLz4, .aar, .aea]

    var presets: [CompressPreset] { settings.value.compressPresets }

    var effectiveFormat: CreateFormat { presets.first { $0.name == presetName }?.format ?? format }

    /// Counts per type for the list's footer ("3 ZIP, 1 RAR").
    var counts: String {
        var c: [String: Int] = [:]
        for a in archives { c[ArchiveNaming.split(a.lastPathComponent).1.uppercased(), default: 0] += 1 }
        return c.sorted { $0.key < $1.key }.map { "\($0.value) \($0.key.isEmpty ? "?" : $0.key)" }.joined(separator: ", ")
    }

    /// Why Convert can't run yet, or nil.
    var problem: String? {
        if archives.isEmpty { return L("Add the archives to convert.") }
        if output == .folder && folder == nil { return L("Choose the folder for the new archives.") }
        let f = effectiveFormat
        if password == .new {
            if !f.canEncrypt { return L("%@ can't have a password: choose ZIP or 7z.", f.displayName) }
            if newPassword.isEmpty { return L("Type the new password.") }
            if newPassword != confirmPassword { return L("The passwords don't match.") }
        }
        if f == .aea && password == .remove { return L("Apple Encrypted Archives always have a password.") }
        return nil
    }

    func options() -> ConvertOptions {
        let s = settings.value
        let target: CreateOptions
        if let p = presets.first(where: { $0.name == presetName }) {
            var o = p.options(settings: s)
            o.password = nil
            target = o
        } else {
            var o = s.defaultPreset.options(settings: s)
            o.format = format
            o.level = level
            o.method = nil
            o.password = nil
            target = o
        }
        var c = ConvertOptions(target: target, settings: s)
        c.password = password == .keep ? .keep : password == .remove ? .remove : .new(newPassword)
        c.outputFolder = output == .folder ? folder : nil
        c.trashSource = trashSources
        c.testAfter = testAfter || trashSources
        return c
    }

    func add() {
        let new = gateway.chooseFiles(message: L("Choose archives to convert."), folders: false)
            .filter { u in !archives.contains(u) }
        archives += new
    }

    func chooseFolder() {
        if let f = gateway.chooseFolder(message: L("Choose where to put the new archives.")) { folder = f; output = .folder }
    }
}

struct ConvertView: View {
    @ObservedObject var m: ConvertModel
    let convert: () -> Void
    let cancel: () -> Void
    @State private var selection = Set<URL>()

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            List(m.archives, id: \.self, selection: $selection) { u in
                HStack {
                    Image(nsImage: NSWorkspace.shared.icon(forFile: u.path)).resizable().frame(width: 16, height: 16)
                    Text(u.lastPathComponent)
                    Spacer()
                    Text(ByteFormat.string(VolumeSet.totalSize(of: u))).foregroundStyle(.secondary)
                }
            }
            .frame(minHeight: 120)
            .onDeleteCommand { m.archives.removeAll { selection.contains($0) }; selection = [] }
            HStack {
                Button(L("Add…")) { m.add() }
                Button(L("Remove")) { m.archives.removeAll { selection.contains($0) }; selection = [] }.disabled(selection.isEmpty)
                Spacer()
                Text(m.counts).font(.caption).foregroundStyle(.secondary)
            }
            Form {
                Picker(L("Convert to:"), selection: $m.presetName) {
                    Text(L("A format")).tag("")
                    ForEach(m.presets) { p in Text(p.name).tag(p.name) }
                }
                if m.presetName.isEmpty {
                    Picker(L("Format:"), selection: $m.format) {
                        ForEach(ConvertModel.formats, id: \.self) { f in Text(f.displayName).tag(f) }
                    }
                    Picker(L("Level:"), selection: $m.level) {
                        ForEach(CompressionLevel.allCases, id: \.self) { l in Text(l.label).tag(l) }
                    }
                }
                Picker(L("Password:"), selection: $m.password) {
                    Text(L("Keep the archive's password")).tag(ConvertModel.PasswordChoice.keep)
                    Text(L("No password")).tag(ConvertModel.PasswordChoice.remove)
                    Text(L("A new password")).tag(ConvertModel.PasswordChoice.new)
                }
                if m.password == .new {
                    SecureField(L("New password:"), text: $m.newPassword)
                    SecureField(L("Again:"), text: $m.confirmPassword)
                }
                Picker(L("Put new archives:"), selection: $m.output) {
                    Text(L("Next to each archive")).tag(ConvertModel.Output.beside)
                    Text(m.folder.map { L("In “%@”", $0.lastPathComponent) } ?? L("In a folder…")).tag(ConvertModel.Output.folder)
                }
                .onChange(of: m.output) { _, new in if new == .folder && m.folder == nil { m.chooseFolder() } }
                Toggle(L("Test each new archive"), isOn: $m.testAfter).disabled(m.trashSources)
                Toggle(L("Move the original archives to the Trash when converted"), isOn: $m.trashSources)
                Text(L("New archives never replace anything: a name already taken gets a number. Originals go to the Trash only after their new archive tested good."))
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                HelpButton(page: .convert)
                if let p = m.problem { Text(p).font(.caption).foregroundStyle(.secondary) }
                Spacer()
                Button(L("Cancel"), action: cancel).keyboardShortcut(.cancelAction)
                Button(L("Convert"), action: convert).keyboardShortcut(.defaultAction).disabled(m.problem != nil)
            }
        }
        .padding(16)
        .frame(minWidth: 480, minHeight: 460)
    }
}

extension AppDelegate {
    /// Tools › Convert Archives…: the front archive window's archive, or an empty list to fill.
    @objc func convertArchives(_ sender: Any?) {
        if let f = frontArchiveWindow { showConvertWindow([f.url]) } else { showConvertWindow([]) }
    }

    func showConvertWindow(_ archives: [URL], format: CreateFormat? = nil) {
        let model = ConvertModel(archives: archives, format: format, settings: settings, gateway: gateway)
        var controller: NSWindowController?
        let view = ConvertView(m: model, convert: { [weak self] in
            self?.convert(model.archives, options: model.options())
            controller?.close()
        }, cancel: { controller?.close() })
        let w = NSWindow(contentViewController: NSHostingController(rootView: view))
        w.title = L("Convert Archives")
        w.styleMask.insert(.resizable)
        w.isReleasedWhenClosed = false
        controller = NSWindowController(window: w)
        convertWindows.append(controller!)
        w.center()
        controller?.showWindow(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    /// One job per archive, so each has its own progress, result and Stop.
    func convert(_ archives: [URL], options: ConvertOptions) {
        for a in archives {
            // An archive open in a window already has its password: don't ask again (desk test).
            let known = archiveWindows.first { $0.url.standardizedFileURL == a.standardizedFileURL }?.knownPasswords ?? []
            jobs.add(.compress, title: L("Converting “%@”", a.lastPathComponent), item: a) { runner, job in
                runner.convert(a, options: options, given: known, cancel: job.cancel, progress: job.post)
            }
        }
    }
}

extension AppDelegate {
    /// App menu › Install Command-Line Tool… (G-A11.31): a link in /usr/local/bin to the tool inside the app.
    @objc func installCommandLineTool(_ sender: Any?) {
        let name = AppIdentity.cliName
        let tool = gateway.appURL.appendingPathComponent("Contents/MacOS/" + name)
        let q = Question(title: L("Install the “%@” command?", name),
                         text: L("This puts a link to the tool inside {app} in /usr/local/bin, so Terminal and scripts can run “%@”. macOS may ask for an administrator's password. Moving {app} later breaks the link: install it again then.", name),
                         buttons: [L("Install"), L("Cancel")])
        guard gateway.ask(q) == 0 else { return }
        if let problem = gateway.installCommandLineTool(from: tool, as: name) {
            _ = gateway.ask(Question(title: L("The command wasn't installed"), text: problem, buttons: [L("OK")], warning: true))
        } else {
            _ = gateway.ask(Question(title: L("“%@” is installed", name), text: L("Type “%@ help” in Terminal to see what it can do.", name), buttons: [L("OK")]))
        }
    }
}
