import AppKit
import SwiftUI
import ArchiverCore

/// The Extract window's choices (G-A2.13). One window for all selected archives.
final class ExtractChoices: ObservableObject {
    let archives: [URL]
    @Published var destination: String
    @Published var createFolder: Bool
    @Published var folderName: String
    @Published var folderRule: FolderRule
    @Published var conflictRule: ConflictRule
    @Published var folderConflictRule: FolderConflictRule
    @Published var updateMode: UpdateMode
    @Published var flat: Bool
    @Published var skipJunk: Bool
    @Published var exclude: String
    @Published var reveal: RevealAction
    @Published var archiveAfter: ArchiveAfterAction
    @Published var password = ""
    @Published var showPassword = false
    /// Leave out password-protected files without asking (G-A5.22).
    @Published var skipEncrypted = false

    init(archives: [URL], settings s: ArchiverCore.Settings) {
        self.archives = archives
        let next = archives.first?.deletingLastPathComponent().path ?? NSHomeDirectory()
        switch s.destinationRule {
        case .fixedFolder where !s.fixedDestination.isEmpty: destination = s.fixedDestination
        default: destination = s.lastExtractFolder.isEmpty || s.destinationRule == .nextToArchive ? next : s.lastExtractFolder
        }
        createFolder = s.folderRule != .never
        folderName = archives.count == 1 ? ArchiveNaming.baseName(of: archives[0]) : ""
        folderRule = s.folderRule == .never ? .whenNeeded : s.folderRule
        conflictRule = s.conflictRule
        folderConflictRule = s.folderConflictRule
        updateMode = s.updateMode
        flat = false
        skipJunk = s.skipJunkOnExtract
        exclude = s.excludeOnExtract.joined(separator: ", ")
        reveal = s.revealAfter
        archiveAfter = s.archiveAfter
        showPassword = s.showPasswordOnOpen
    }

    var masks: [String] { exclude.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty } }

    /// The plan for one archive of the window.
    func plan(for archive: URL, base: ExtractPlan) -> ExtractPlan {
        var p = base
        p.destination = .folder(URL(fileURLWithPath: (destination as NSString).expandingTildeInPath, isDirectory: true))
        p.options.folderRule = createFolder ? folderRule : .never
        p.options.folderName = (archives.count == 1 && createFolder && !folderName.isEmpty) ? folderName : nil
        p.options.conflictRule = conflictRule
        p.options.folderConflictRule = folderConflictRule
        p.options.updateMode = updateMode
        p.options.flat = flat
        p.options.skipJunk = skipJunk
        p.options.excludeMasks = masks
        p.reveal = reveal
        p.archiveAfter = archiveAfter
        p.password = password.isEmpty || skipEncrypted ? nil : password
        p.options.skipEncrypted = skipEncrypted
        return p
    }

    func apply(_ preset: ExtractPreset, archive: URL?) {
        switch preset.destinationRule {
        case .nextToArchive: if let a = archive { destination = a.deletingLastPathComponent().path }
        case .fixedFolder: if !preset.fixedFolder.isEmpty { destination = preset.fixedFolder }
        case .ask: break
        }
        createFolder = preset.folderRule != .never
        if preset.folderRule != .never { folderRule = preset.folderRule }
        conflictRule = preset.conflictRule
        folderConflictRule = preset.folderConflictRule
        flat = preset.flat
        skipJunk = preset.skipJunk
        exclude = preset.excludeMasks.joined(separator: ", ")
        reveal = preset.reveal
        archiveAfter = preset.archiveAfter
    }

    func asPreset(named name: String) -> ExtractPreset {
        var p = ExtractPreset(name: name)
        p.destinationRule = .fixedFolder
        p.fixedFolder = destination
        p.folderRule = createFolder ? folderRule : .never
        p.conflictRule = conflictRule
        p.folderConflictRule = folderConflictRule
        p.flat = flat
        p.skipJunk = skipJunk
        p.excludeMasks = masks
        p.reveal = reveal
        p.archiveAfter = archiveAfter
        return p
    }
}

struct ExtractView: View {
    @ObservedObject var choices: ExtractChoices
    @ObservedObject var settings: SettingsModel
    let gateway: SystemGateway
    let onDone: (Bool) -> Void

    private var shortcuts: [(String, String)] {
        let fm = FileManager.default
        var out: [(String, String)] = []
        if let a = choices.archives.first { out.append((L("The Archive's Folder"), a.deletingLastPathComponent().path)) }
        for (t, d) in [(L("Desktop"), FileManager.SearchPathDirectory.desktopDirectory), (L("Documents"), .documentDirectory), (L("Downloads"), .downloadsDirectory)] {
            out.append((t, fm.urls(for: d, in: .userDomainMask)[0].path))
        }
        return out
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(choices.archives.count == 1 ? L("Extract “%@”", choices.archives[0].lastPathComponent)
                                             : L("Extract %d archives", choices.archives.count)).font(.headline)
            // Destination with history, shortcuts, places, Choose… and New Folder.
            HStack {
                TextField(L("Destination"), text: $choices.destination)
                    .textFieldStyle(.roundedBorder)
                Menu(L("Places")) {
                    ForEach(shortcuts, id: \.1) { t, p in Button(t) { choices.destination = p } }
                    if !settings.value.places.isEmpty {
                        Divider()
                        ForEach(settings.value.places, id: \.self) { p in Button((p as NSString).lastPathComponent) { choices.destination = p } }
                    }
                    if !settings.value.recentDestinations.isEmpty {
                        Divider()
                        Text(L("Recent"))
                        ForEach(settings.value.recentDestinations, id: \.self) { p in Button((p as NSString).abbreviatingWithTildeInPath) { choices.destination = p } }
                    }
                }
                .fixedSize()
                Button(L("Choose…")) {
                    if let u = gateway.chooseFolder(message: L("Choose where to put the extracted items.")) { choices.destination = u.path }
                }
            }
            ScrollView { Form {
                Toggle(L("Create a folder for the items"), isOn: $choices.createFolder)
                if choices.createFolder {
                    Picker(L("When:"), selection: $choices.folderRule) {
                        Text(L("Only when the archive holds more than one item")).tag(FolderRule.whenNeeded)
                        Text(L("Always")).tag(FolderRule.always)
                    }
                    if choices.archives.count == 1 {
                        TextField(L("Folder name:"), text: $choices.folderName)
                    }
                }
                Picker(L("Paths:"), selection: $choices.flat) {
                    Text(L("Keep the archive's folders")).tag(false)
                    Text(L("All files in one folder")).tag(true)
                }
                Picker(L("If a file exists:"), selection: $choices.conflictRule) {
                    ForEach(ConflictRule.allCases, id: \.self) { Text(SettingsText.conflict($0)).tag($0) }
                }
                Picker(L("If a folder exists:"), selection: $choices.folderConflictRule) {
                    ForEach(FolderConflictRule.allCases, id: \.self) { Text(SettingsText.folderConflict($0)).tag($0) }
                }
                Picker(L("Which files:"), selection: $choices.updateMode) {
                    ForEach(UpdateMode.allCases, id: \.self) { Text(SettingsText.update($0)).tag($0) }
                }
                Toggle(L("Leave out Mac and Windows system files"), isOn: $choices.skipJunk)
                TextField(L("Leave out:"), text: $choices.exclude, prompt: Text(verbatim: "*.log, Thumbs.db"))
                Picker(L("When done:"), selection: $choices.reveal) {
                    ForEach(RevealAction.allCases, id: \.self) { Text(SettingsText.reveal($0)).tag($0) }
                }
                Picker(L("The archive:"), selection: $choices.archiveAfter) {
                    ForEach(ArchiveAfterAction.allCases.filter { $0 != .moveToFolder || !settings.value.archiveMoveFolder.isEmpty }, id: \.self) {
                        Text(SettingsText.archiveAfter($0)).tag($0)
                    }
                }
                HStack {
                    if choices.showPassword { TextField(L("Password:"), text: $choices.password) }
                    else { SecureField(L("Password:"), text: $choices.password) }
                    Toggle(L("Show"), isOn: $choices.showPassword).fixedSize()
                }
                .disabled(choices.skipEncrypted)
                Toggle(L("Skip files protected by a password (don't ask)"), isOn: $choices.skipEncrypted)
            }.padding(.trailing, 8) }
            .frame(minHeight: 220, idealHeight: 430)
            HStack {
                Menu(L("Presets")) {
                    ForEach(settings.value.presets) { p in Button(p.name) { choices.apply(p, archive: choices.archives.first) } }
                    Divider()
                    Button(L("Save as Preset…")) { savePreset() }
                }
                .fixedSize()
                Button(L("Save as Default")) { saveDefault() }
                HelpButton(page: .extracting)
                Spacer()
                Button(L("Cancel")) { onDone(false) }.keyboardShortcut(.cancelAction)
                Button(L("Extract")) { onDone(true) }.keyboardShortcut(.defaultAction)
                    .disabled(choices.destination.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
        .padding(20)
        .frame(minWidth: 520, idealWidth: 560, maxWidth: .infinity)
    }

    private func savePreset() {
        let a = NSAlert()
        a.messageText = L("Save these choices as a preset")
        a.addButton(withTitle: L("Save")); a.addButton(withTitle: L("Cancel"))
        let f = NSTextField(frame: NSRect(x: 0, y: 0, width: 240, height: 24))
        f.placeholderString = L("Preset name")
        a.accessoryView = f
        guard a.runModal() == .alertFirstButtonReturn, !f.stringValue.isEmpty else { return }
        settings.value.presets.removeAll { $0.name == f.stringValue }
        settings.value.presets.append(choices.asPreset(named: f.stringValue))
    }

    /// "Save as Default": the window's rules become the settings (G-A2.13).
    private func saveDefault() {
        var s = settings.value
        s.folderRule = choices.createFolder ? choices.folderRule : .never
        s.conflictRule = choices.conflictRule
        s.folderConflictRule = choices.folderConflictRule
        s.updateMode = choices.updateMode
        s.skipJunkOnExtract = choices.skipJunk
        s.excludeOnExtract = choices.masks
        s.revealAfter = choices.reveal
        s.archiveAfter = choices.archiveAfter
        settings.value = s
    }
}

/// Words for the rules, shared by the Extract window and Settings.
enum SettingsText {
    static func conflict(_ r: ConflictRule) -> String {
        switch r {
        case .keepBoth: return L("Keep both (rename the new one)")
        case .renameExisting: return L("Keep both (rename the existing one)")
        case .replace: return L("Replace (old one to the Trash)")
        case .keepNewer: return L("Keep the newer one")
        case .skip: return L("Skip")
        case .ask: return L("Ask")
        }
    }
    static func folderConflict(_ r: FolderConflictRule) -> String {
        switch r {
        case .keepBoth: return L("Keep both (rename the new one)")
        case .merge: return L("Merge")
        case .replace: return L("Replace (old one to the Trash)")
        case .skip: return L("Skip")
        case .ask: return L("Ask")
        }
    }
    static func update(_ m: UpdateMode) -> String {
        switch m {
        case .all: return L("All files")
        case .newer: return L("Only replace older files, add new ones")
        case .freshen: return L("Only refresh files that already exist")
        }
    }
    static func reveal(_ r: RevealAction) -> String {
        switch r {
        case .nothing: return L("Do nothing")
        case .reveal: return L("Show in Finder")
        case .open: return L("Open the extracted item")
        }
    }
    static func archiveAfter(_ a: ArchiveAfterAction) -> String {
        switch a {
        case .leave: return L("Leave it")
        case .trash: return L("Move it to the Trash")
        case .moveToFolder: return L("Move it to the chosen folder")
        case .ask: return L("Ask")
        }
    }
}

/// Shows the Extract window for some archives and calls back with the chosen plans.
final class ExtractWindowController: NSWindowController, NSWindowDelegate {
    private var onFinish: (([ExtractPlan]) -> Void)?

    convenience init(archives: [URL], settings: SettingsModel, runner: JobRunner, gateway: SystemGateway,
                     onFinish: @escaping ([ExtractPlan]) -> Void) {
        let choices = ExtractChoices(archives: archives, settings: settings.value)
        let w = NSWindow(contentRect: .zero, styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: true)
        self.init(window: w)
        self.onFinish = onFinish
        let view = ExtractView(choices: choices, settings: settings, gateway: gateway) { [weak self] go in
            guard let self else { return }
            if go {
                let base = runner.plan()
                settings.value.lastExtractFolder = choices.destination
                settings.value.showPasswordOnOpen = choices.showPassword
                self.onFinish?(archives.map { choices.plan(for: $0, base: base) })
            }
            self.onFinish = nil
            self.close()
        }
        let host = NSHostingController(rootView: view)
        w.contentViewController = host
        w.title = L("Extract")
        w.isReleasedWhenClosed = false
        w.delegate = self
        let fit = host.view.fittingSize
        w.contentMinSize = NSSize(width: 520, height: min(fit.height, 560))
        w.setContentSize(NSSize(width: max(560, fit.width), height: fit.height))
        w.setFrameAutosaveName("Extract")
        if !w.setFrameUsingName("Extract") { WindowPlacement.place(w) }
        WindowPlacement.clamp(w)
    }
}
