import AppKit
import SwiftUI
import ArchiverCore

/// The settings the app runs with. Every change is saved at once (G-A9.3) and applied (appearance).
final class SettingsModel: ObservableObject {
    let store: SettingsStore
    let gateway: SystemGateway
    @Published var value: ArchiverCore.Settings {
        didSet {
            guard value != oldValue else { return }
            // Settings an administrator fixed (G-A9.7) go back to their value.
            let fixed = store.imposeLocked(value)
            if fixed != value { value = fixed; return }
            store.save(value)
            if value.appearance != oldValue.appearance { Self.apply(value.appearance) }
            if value.memoryLimitMB != oldValue.memoryLimitMB || value.freeSoftwareOnly != oldValue.freeSoftwareOnly { value.applyToEngines() }
            changed?(value, oldValue)
        }
    }

    /// Told after every change (the app rewrites the Finder menu).
    var changed: ((ArchiverCore.Settings, ArchiverCore.Settings) -> Void)?

    /// Settings › Files › Clear Temporary Files (set by the app): returns the bytes freed.
    var clearTemporary: () -> Int64 = { 0 }

    init(store: SettingsStore, gateway: SystemGateway) {
        self.store = store
        self.gateway = gateway
        value = store.load()
        value.applyToEngines()
    }

    /// A copy for jobs running on a worker thread.
    var snapshot: ArchiverCore.Settings {
        if Thread.isMainThread { return value }
        return DispatchQueue.main.sync { value }
    }

    static func apply(_ a: Appearance) {
        switch a {
        case .system: NSApp.appearance = nil
        case .light: NSApp.appearance = NSAppearance(named: .aqua)
        case .dark: NSApp.appearance = NSAppearance(named: .darkAqua)
        }
    }

    /// Reset All Settings… (G-A9.5): everything back to standard, after asking. Saved passwords and presets made by
    /// the user go too; the welcome isn't shown again.
    func resetAll() {
        let q = Question(title: L("Reset all settings?"),
                         text: L("Every setting goes back to its standard value, including your presets and Finder menu choices. Saved passwords stay in the Keychain."),
                         buttons: [L("Cancel"), L("Reset")], warning: true)
        guard gateway.ask(q) == 1 else { return }
        var s = ArchiverCore.Settings.defaults
        s.firstRunDone = true
        s.lastVersionSeen = value.lastVersionSeen
        value = store.applyOverrides(s)
    }

    /// Turning the download warning off asks first (G-A9.38): extracted apps and scripts would then open without
    /// macOS checking them.
    func setCopyQuarantine(_ on: Bool) {
        if on { value.copyQuarantine = true; return }
        let q = Question(title: L("Turn off download warnings for extracted files?"),
                         text: L("Files from a downloaded archive will open without macOS checking them first. Only turn this off if you know why you need to."),
                         buttons: [L("Keep On"), L("Turn Off")], warning: true)
        if gateway.ask(q) == 1 { value.copyQuarantine = false }
    }
}

struct SettingsView: View {
    @ObservedObject var model: SettingsModel
    let saved: SavedPasswordsModel

    /// The pages, in a sidebar like System Settings: ten tabs didn't fit across a window (names were cut off).
    enum Page: String, CaseIterable, Identifiable {
        case general, extracting, compressing, browsing, files, jobs, security, passwords, integration, advanced
        var id: String { rawValue }
        var title: String {
            switch self {
            case .general: return L("General")
            case .extracting: return L("Extracting")
            case .compressing: return L("Compressing")
            case .browsing: return L("Browsing")
            case .files: return L("Files")
            case .jobs: return L("Jobs")
            case .security: return L("Security")
            case .passwords: return L("Passwords")
            case .integration: return L("Integration")
            case .advanced: return L("Advanced")
            }
        }
        var symbol: String {
            switch self {
            case .general: return "gearshape"
            case .extracting: return "arrow.down.doc"
            case .compressing: return "archivebox"
            case .browsing: return "sidebar.left"
            case .files: return "doc.on.doc"
            case .jobs: return "list.bullet.rectangle"
            case .security: return "lock.shield"
            case .passwords: return "key"
            case .integration: return "puzzlepiece.extension"
            case .advanced: return "slider.horizontal.3"
            }
        }
    }
    @State private var page: Page? = .general

    var body: some View {
        NavigationSplitView {
            List(Page.allCases, selection: $page) { p in Label(p.title, systemImage: p.symbol).tag(p) }
                .navigationSplitViewColumnWidth(min: 170, ideal: 190, max: 240)
                .toolbar(removing: .sidebarToggle)
        } detail: {
            // Grouped forms scroll by themselves, wrap long hints and space their sections.
            pageView(page ?? .general).formStyle(.grouped).textFieldStyle(.roundedBorder)
        }
        .frame(minWidth: 680, idealWidth: 780, minHeight: 360, idealHeight: 560)
        .environment(\.showHints, model.value.showHints)
    }

    @ViewBuilder private func pageView(_ p: Page) -> some View {
        switch p {
        case .general: general
        case .extracting: extracting
        case .compressing: CompressingSettings(model: model)
        case .browsing: BrowsingSettings(model: model)
        case .files: FilesSettings(model: model)
        case .jobs: jobs
        case .security: security
        case .passwords: PasswordsSettings(model: model, saved: saved)
        case .integration: IntegrationSettings(model: model)
        case .advanced: AdvancedSettings(model: model)
        }
    }

    private var general: some View {
        Form {
            Picker(L("Appearance:"), selection: $model.value.appearance) {
                Text(L("Same as macOS")).tag(Appearance.system)
                Text(L("Light")).tag(Appearance.light)
                Text(L("Dark")).tag(Appearance.dark)
            }
            Toggle(L("Bring {app} to the front when a job starts from Finder"), isOn: $model.value.bringToFrontForJobs)
            Toggle(L("Quit after the last job when {app} was opened only for it"), isOn: $model.value.quitAfterJobs)
            Toggle(L("Show explanations under settings"), isOn: $model.value.showHints)
            Section(L("Dock and menu bar")) {
                Picker(L("Dock icon:"), selection: $model.value.dockIcon) {
                    ForEach(DockIconRule.allCases, id: \.self) { Text($0.label).tag($0) }
                }
                .onChange(of: model.value.dockIcon) { _, new in if new == .never { model.value.menuBarIcon = true } }
                Toggle(L("Show the menu bar icon"), isOn: $model.value.menuBarIcon)
                    .disabled(model.value.dockIcon == .never)
                Toggle(L("Show the Drop Bar"), isOn: $model.value.dropBarShown)
                Hint(L("The Drop Bar is a small floating window: drop archives on it to extract them, other items to compress them."))
            }
            Section(L("Language")) {
                LabeledContent(L("Language:")) { Text(L("Same as macOS")) }
                HStack {
                    Button(L("Language & Region Settings…")) { model.gateway.open(URL(string: "x-apple.systempreferences:com.apple.Localization-Settings.extension")!) }
                    if let src = AppIdentity.sourceURL { Button(L("Help Translate…")) { model.gateway.open(src) } }
                }
                Hint(L("To use another language for {app} only, choose it under Applications in Language & Region."))
            }
            Section(L("Updates")) {
                Toggle(L("Check for updates automatically"), isOn: $model.value.checkUpdates)
                Toggle(L("Include test versions"), isOn: $model.value.includePrereleases).disabled(!model.value.checkUpdates)
                Button(L("Check Now")) { NSApp.sendAction(#selector(AppDelegate.checkForUpdates(_:)), to: nil, from: nil) }
                Hint(L("Once a day at most, {app} asks the website whether there is a newer version. Nothing about you or your files is sent."))
            }
            Section(L("Settings")) {
                HStack {
                    Button(L("Export…")) { NSApp.sendAction(#selector(AppDelegate.exportSettings(_:)), to: nil, from: nil) }
                    Button(L("Import…")) { NSApp.sendAction(#selector(AppDelegate.importSettings(_:)), to: nil, from: nil) }
                    Button(L("Reveal Settings File")) { NSApp.sendAction(#selector(AppDelegate.revealSettingsFile(_:)), to: nil, from: nil) }
                }
                HStack {
                    Button(L("Reset All “Don't Ask Again” Answers")) { model.value.rememberedAnswers = [:]; model.value.defaultNudgeAsked = false }
                        .disabled(model.value.rememberedAnswers.isEmpty && !model.value.defaultNudgeAsked)
                        .help(L("Questions you turned off with “Don't ask again” will be asked again."))
                    Button(L("Reset All Settings…")) { model.resetAll() }
                }
                if !model.store.locked.isEmpty {
                    Label(L("Your administrator set: %@.", model.store.locked.keys.sorted().joined(separator: ", ")), systemImage: "lock")
                        .font(.caption)
                }
                Hint(L("{app} sends nothing about you or your files anywhere."))
            }
        }
    }

    /// Progress, feedback, performance and logs (G-A9.12, G-A9.45, G-A9.47, G-A10.9, G-A12.7).
    private var jobs: some View {
        Form {
            Section(L("Progress")) {
                Picker(L("Progress window:"), selection: $model.value.progressWindow) {
                    ForEach(ProgressWindowRule.allCases, id: \.self) { Text($0.label).tag($0) }
                }
                Hint(L("The window appears only for jobs that take more than half a second, and always stays open after an error."))
                Toggle(L("Show progress on the Dock icon"), isOn: $model.value.dockProgress)
            }
            Section(L("When a job ends")) {
                Toggle(L("Play a sound when a job finishes"), isOn: $model.value.soundOnFinish)
                Toggle(L("Play a sound when a job fails"), isOn: $model.value.soundOnFail)
                Picker(L("Notify in Notification Center:"), selection: $model.value.notify) {
                    ForEach(NotifyRule.allCases, id: \.self) { Text($0.label).tag($0) }
                }
                if model.value.notify != .never { NotificationsOffNote(gateway: model.gateway) }
            }
            Section(L("Problems")) {
                Picker(L("When a file to compress can't be read:"), selection: $model.value.unreadableRule) {
                    ForEach(UnreadableRule.allCases, id: \.self) { Text($0.label).tag($0) }
                }
                Toggle(L("When I stop extracting, keep what was extracted so far"), isOn: $model.value.keepPartialOnStop)
                Hint(L("Kept items go into a folder ending in “(incomplete)”. A stopped archive being created is always removed: it couldn't be opened."))
                Stepper(value: $model.value.errorLimit, in: 10...10_000, step: 10) {
                    Text(L("List up to %d errors per job; count the rest", model.value.errorLimit))
                }
            }
            Section(L("Performance")) {
                Picker(L("Balance:"), selection: $model.value.energyMode) {
                    ForEach(EnergyMode.allCases, id: \.self) { Text($0.label).tag($0) }
                }
                Stepper(value: $model.value.maxConcurrentJobs, in: 1...8) {
                    Text(L("Run up to %d jobs at once; the rest wait", model.value.maxConcurrentJobs))
                }
                Picker(L("Threads per job:"), selection: $model.value.threadsPerJob) {
                    Text(L("Automatic")).tag(0)
                    ForEach([1, 2, 4, 8, 16], id: \.self) { Text("\($0)").tag($0) }
                }
                Toggle(L("Run jobs at background priority on battery power"), isOn: $model.value.gentleOnBattery)
            }
            Section(L("Logs")) {
                Picker(L("Save logs:"), selection: $model.value.logMode) {
                    ForEach(LogFileMode.allCases, id: \.self) { Text($0.label).tag($0) }
                }
                Picker(L("Write:"), selection: $model.value.logLevel) {
                    ForEach(LogLevel.allCases, id: \.self) { Text($0.label).tag($0) }
                }
                Picker(L("Keep logs for:"), selection: $model.value.logPurge) {
                    ForEach(LogPurge.allCases, id: \.self) { Text($0.label).tag($0) }
                }
                Stepper(value: $model.value.logMaxMB, in: 1...500) {
                    Text(L("Largest log file: %d MB", model.value.logMaxMB))
                }
                Hint(L("Logs stay on this Mac. Window › View Log (⌘L) shows them."))
            }
        }
    }

    private var extracting: some View {
        Form {
            Section(L("Opening archives")) {
                Picker(L("When you open an archive:"), selection: $model.value.openAction) {
                    Text(L("Extract it right away")).tag(OpenAction.extract)
                    Text(L("Show its contents in the archive window")).tag(OpenAction.browse)
                    Text(L("Show the Extract window")).tag(OpenAction.extractWindow)
                    Text(L("Extract to a folder I choose")).tag(OpenAction.chosenFolder)
                    Text(L("Ask each time")).tag(OpenAction.ask)
                }
                Hint(L("Hold Option while opening to switch between extracting and the Extract window, that one time."))
                Picker(L("Dropped or opened items:"), selection: $model.value.dropAction) {
                    Text(L("Archives are extracted, other items compressed")).tag(DropAction.automatic)
                    Text(L("Always compress")).tag(DropAction.compress)
                    Text(L("Always extract")).tag(DropAction.extract)
                }
                TextField(L("Also treat as archives:"), text: Binding(
                    get: { model.value.extraArchiveExtensions.joined(separator: ", ") },
                    set: { model.value.extraArchiveExtensions = SettingsView.list($0) }), prompt: Text(verbatim: "apk, ipa, cbz"))
                TextField(L("Never treat as archives:"), text: Binding(
                    get: { model.value.notArchiveExtensions.joined(separator: ", ") },
                    set: { model.value.notArchiveExtensions = SettingsView.list($0) }), prompt: Text(verbatim: "docx, pages, pdf"))
                Hint(L("Files with these extensions are ZIP archives inside but documents to you: dropping or opening them never extracts them. File › Open as Archive… still looks inside."))
                Button(L("Make {app} the Default for Archives")) {
                    let ok = model.gateway.makeDefaultForArchives()
                    _ = model.gateway.ask(Question(title: ok ? L("{app} now opens archives") : L("macOS didn't allow the change"),
                                                   text: ok ? L("You can change this any time in Finder's Get Info window.") : L("Use Get Info in Finder: choose {app} under Open With, then Change All."),
                                                   buttons: [L("OK")]))
                }
            }
            Section(L("Where items go")) {
                Picker(L("Extract to:"), selection: $model.value.destinationRule) {
                    Text(L("The archive's folder")).tag(DestinationRule.nextToArchive)
                    Text(L("A folder I choose each time")).tag(DestinationRule.ask)
                    Text(L("This folder:")).tag(DestinationRule.fixedFolder)
                }
                if model.value.destinationRule == .fixedFolder {
                    FolderField(path: $model.value.fixedDestination, gateway: model.gateway)
                }
                Picker(L("Put items in a folder:"), selection: $model.value.folderRule) {
                    Text(L("When the archive holds more than one item")).tag(FolderRule.whenNeeded)
                    Text(L("Always")).tag(FolderRule.always)
                    Text(L("Never")).tag(FolderRule.never)
                }
                Toggle(L("Give the new folder the archive's date"), isOn: $model.value.folderDateFromArchive)
                VStack(alignment: .leading) {
                    Text(L("Places (quick destinations):"))
                    ForEach(model.value.places, id: \.self) { p in
                        HStack {
                            Text((p as NSString).abbreviatingWithTildeInPath).lineLimit(1).truncationMode(.middle)
                            Spacer()
                            Button(L("Remove")) { model.value.places.removeAll { $0 == p } }
                        }
                    }
                    Button(L("Add Place…")) {
                        if let u = model.gateway.chooseFolder(message: L("Choose a folder to use as a quick destination.")), !model.value.places.contains(u.path) {
                            model.value.places.append(u.path)
                        }
                    }
                }
            }
            Section(L("Existing items")) {
                Picker(L("If a file exists:"), selection: $model.value.conflictRule) {
                    ForEach(ConflictRule.allCases, id: \.self) { Text(SettingsText.conflict($0)).tag($0) }
                }
                Picker(L("If a folder exists:"), selection: $model.value.folderConflictRule) {
                    ForEach(FolderConflictRule.allCases, id: \.self) { Text(SettingsText.folderConflict($0)).tag($0) }
                }
                Picker(L("Which files:"), selection: $model.value.updateMode) {
                    ForEach(UpdateMode.allCases, id: \.self) { Text(SettingsText.update($0)).tag($0) }
                }
            }
            Section(L("Contents")) {
                Toggle(L("Restore Finder information and extended attributes"), isOn: $model.value.restoreMacMetadata)
                Toggle(L("Leave out Mac and Windows system files (.DS_Store, __MACOSX, Thumbs.db)"), isOn: $model.value.skipJunkOnExtract)
                Toggle(L("Leave out empty folders"), isOn: $model.value.skipEmptyFolders)
                TextField(L("Always leave out:"), text: Binding(
                    get: { model.value.excludeOnExtract.joined(separator: ", ") },
                    set: { model.value.excludeOnExtract = SettingsView.list($0) }), prompt: Text(verbatim: "*.log, Thumbs.db"))
                Toggle(L("When the result is a single archive, extract that too"), isOn: $model.value.keepExpanding)
                Picker(L("Unicode names:"), selection: $model.value.normalization) {
                    Text(L("Keep as stored")).tag(NameNormalization.keep)
                    Text(L("Composed (NFC)")).tag(NameNormalization.nfc)
                    Text(L("Decomposed (NFD)")).tag(NameNormalization.nfd)
                }
                Picker(L("Names in old ZIP archives:"), selection: $model.value.encodingMode) {
                    Text(L("Detect, ask when unsure")).tag(EncodingMode.askWhenUnsure)
                    Text(L("Detect, never ask")).tag(EncodingMode.auto)
                    Text(L("Always use:")).tag(EncodingMode.fixed)
                }
                if model.value.encodingMode == .fixed {
                    Picker(L("Encoding:"), selection: $model.value.fixedEncoding) {
                        ForEach(NameEncoding.candidates.dropFirst(), id: \.id) { Text($0.label).tag($0.id) }
                    }
                }
                if model.value.encodingMode == .askWhenUnsure {
                    Stepper(value: $model.value.encodingConfidence, in: 0.5...0.95, step: 0.05) {
                        Text(L("Ask when the guess is less than %d%% sure", Int((model.value.encodingConfidence * 100).rounded())))
                    }
                }
            }
            Section(L("Problems")) {
                Toggle(L("Ask what to do about each damaged item"), isOn: $model.value.askOnErrors)
                Toggle(L("Keep damaged and partly extracted files"), isOn: $model.value.keepDamaged)
            }
            Section(L("When done")) {
                Picker(L("Then:"), selection: $model.value.revealAfter) {
                    ForEach(RevealAction.allCases, id: \.self) { Text(SettingsText.reveal($0)).tag($0) }
                }
                Picker(L("The archive:"), selection: $model.value.archiveAfter) {
                    ForEach(ArchiveAfterAction.allCases, id: \.self) { Text(SettingsText.archiveAfter($0)).tag($0) }
                }
                if model.value.archiveAfter == .moveToFolder {
                    FolderField(path: $model.value.archiveMoveFolder, gateway: model.gateway)
                }
                Hint(L("Only after an extraction without errors. All parts of a split archive go together."))
            }
        }
    }

    static func list(_ s: String) -> [String] {
        s.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }

    private var security: some View {
        Form {
            Toggle(L("Mark extracted files as downloaded when the archive was downloaded"),
                   isOn: Binding(get: { model.value.copyQuarantine }, set: { model.setCopyQuarantine($0) }))
            Hint(L("macOS then checks apps and scripts from the archive before they first open."))
            Toggle(L("Create links that stay inside the destination"), isOn: $model.value.allowInsideLinks)
            Hint(L("Links pointing outside the destination are never created."))
            TextField(L("Never extract:"), text: Binding(
                get: { model.value.neverExtract.joined(separator: ", ") },
                set: { model.value.neverExtract = $0.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty } }),
                      prompt: Text(verbatim: "*.command, *.scpt"))
            Hint(L("Name patterns, separated by commas. Matching items are skipped and listed when the job ends."))
            Stepper(value: $model.value.limits.maxRatio, in: 10...10_000, step: 10) {
                Text(L("Ask before an archive expands more than %d times its size", Int(model.value.limits.maxRatio)))
            }
            Stepper(value: $model.value.limits.maxEntries, in: 1_000...10_000_000, step: 10_000) {
                Text(L("Ask before extracting more than %d items", model.value.limits.maxEntries))
            }
        }
    }
}

/// A folder path with a Choose… button.
struct FolderField: View {
    @Binding var path: String
    let gateway: SystemGateway
    var body: some View {
        HStack {
            Text(path.isEmpty ? L("No folder chosen") : (path as NSString).abbreviatingWithTildeInPath)
                .lineLimit(1).truncationMode(.middle).foregroundStyle(path.isEmpty ? .secondary : .primary)
            Spacer()
            Button(L("Choose…")) { if let u = gateway.chooseFolder(message: L("Choose a folder.")) { path = u.path } }
        }
    }
}

/// Compressing: presets, where and how new archives are named and saved, what happens after, filters
/// (G-A1.11–A1.13, G-A1.34, G-A1.36, G-A1.55, G-A1.56, G-A7.4, G-A9.24–A9.29).
struct CompressingSettings: View {
    @ObservedObject var model: SettingsModel
    @State private var selectedPreset = ""

    var body: some View {
        Form {
            Section(L("New archives")) {
                Picker(L("Quick Compress uses:"), selection: $model.value.defaultCompressPreset) {
                    ForEach(model.value.compressPresets) { Text($0.name).tag($0.name) }
                }
                Hint(L("Finder's Compress, dropping items on {app} and the Dock use this preset; File › Compress… shows every choice."))
                Picker(L("Save archives:"), selection: $model.value.createDestination) {
                    ForEach(CreateDestinationRule.allCases, id: \.self) { Text($0.label).tag($0) }
                }
                if model.value.createDestination == .fixedFolder {
                    FolderField(path: $model.value.createFixedFolder, gateway: model.gateway)
                }
                template(L("Name for one item:"), $model.value.nameTemplateOne)
                template(L("Name for several items:"), $model.value.nameTemplateMany)
                Toggle(L("Keep the item's extension (photo.jpg → photo.jpg.zip)"), isOn: $model.value.keepItemExtension)
                Toggle(L("Leave out Mac system files (.DS_Store, ._ files)"), isOn: $model.value.excludeJunk)
            }
            Section(L("When an archive is made")) {
                Picker(L("The originals:"), selection: $model.value.sourcesAfter) {
                    ForEach(SourcesAfterAction.allCases, id: \.self) { Text($0.label).tag($0) }
                }
                if model.value.sourcesAfter == .moveToFolder { FolderField(path: $model.value.sourcesMoveFolder, gateway: model.gateway) }
                Toggle(L("Test the new archive (always on when originals are moved)"), isOn: $model.value.testAfterCompress)
                Toggle(L("Write a SHA-256 checksum file next to it"), isOn: $model.value.checksumFile)
                Toggle(L("Show the new archive in Finder"), isOn: $model.value.revealAfterCompress)
            }
            Section(L("ZIP")) {
                TextField(L("Store without compressing:"), text: Binding(
                    get: { model.value.storeMasks.joined(separator: ", ") },
                    set: { model.value.storeMasks = SettingsView.list($0) }))
                Hint(L("Files that are already compressed (photos, videos, archives) gain nothing from another try."))
            }
            Section(L("Filters")) {
                ForEach($model.value.filterRules) { $rule in
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            TextField("", text: $rule.name).labelsHidden().frame(maxWidth: 200)
                            Toggle(L("Compressing"), isOn: $rule.compress)
                            Toggle(L("Extracting"), isOn: $rule.extract)
                            Spacer()
                            Button { model.value.filterRules.removeAll { $0.name == rule.name } } label: { Image(systemName: "minus.circle") }
                                .buttonStyle(.borderless).help(L("Remove this rule"))
                        }
                        TextField(L("Names:"), text: Binding(get: { rule.masks.joined(separator: ", ") }, set: { rule.masks = SettingsView.list($0) }))
                            .font(.caption)
                    }
                }
                Button(L("Add Rule")) {
                    model.value.filterRules.append(FilterRule(name: L("New rule %d", model.value.filterRules.count + 1), masks: [], compress: true, extract: false))
                }
            }
            Section(L("Presets")) {
                List(selection: $selectedPreset) {
                    ForEach(model.value.compressPresets) { p in
                        HStack {
                            Text(p.name)
                            Spacer()
                            Text(Self.describe(p)).font(.caption).foregroundStyle(.secondary)
                            if p.name == model.value.defaultCompressPreset { Image(systemName: "star.fill").foregroundStyle(.yellow).help(L("Used by Quick Compress")) }
                        }
                        .tag(p.name)
                    }
                    .onMove { model.value.compressPresets.move(fromOffsets: $0, toOffset: $1) }
                }
                .frame(minHeight: 150)
                HStack {
                    Button(L("Use for Quick Compress")) { model.value.defaultCompressPreset = selectedPreset }.disabled(selectedPreset.isEmpty)
                    Button(L("Duplicate")) { duplicate() }.disabled(selectedPreset.isEmpty)
                    Button(L("Delete")) {
                        model.value.compressPresets.removeAll { $0.name == selectedPreset }
                        if model.value.compressPresets.isEmpty { model.value.compressPresets = CompressPreset.factory }
                        selectedPreset = ""
                    }.disabled(selectedPreset.isEmpty)
                }
                HStack {
                    Button(L("Add Factory Presets")) {
                        for p in CompressPreset.factory where !model.value.compressPresets.contains(where: { $0.name == p.name }) {
                            model.value.compressPresets.append(p)
                        }
                    }
                    Button(L("Export…")) { export() }
                    Button(L("Import…")) { importPresets() }
                }
                Hint(L("To change a preset, open File › Compress…, adjust it, and use Save as Preset with the same name. Presets never hold passwords."))
            }
        }
    }

    private func template(_ label: String, _ binding: Binding<String>) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                TextField(label, text: binding)
                Menu(L("Insert")) {
                    ForEach(NameTemplate.tokens, id: \.self) { t in Button(t) { binding.wrappedValue += t } }
                }
                .fixedSize()
            }
            Hint(L("Example: %@", NameTemplate.render(binding.wrappedValue,
                                                     items: [URL(fileURLWithPath: NSHomeDirectory() + "/Pictures/Holiday/photo.jpg")],
                                                     keepItemExtension: model.value.keepItemExtension) + ".zip"))
        }
    }

    static func describe(_ p: CompressPreset) -> String {
        var parts = [p.format.displayName]
        if p.format.hasLevels { parts.append(p.level.label) }
        if p.encrypt { parts.append(L("password")) }
        if p.perItem { parts.append(L("one per item")) }
        if !p.immediate { parts.append(L("shows the window")) }
        return parts.joined(separator: ", ")
    }

    private func duplicate() {
        guard var p = model.value.compressPresets.first(where: { $0.name == selectedPreset }) else { return }
        var n = 2
        while model.value.compressPresets.contains(where: { $0.name == p.name + " \(n)" }) { n += 1 }
        p.name += " \(n)"
        model.value.compressPresets.append(p)
        selectedPreset = p.name
    }

    private func export() {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = L("Compress Presets") + ".json"
        panel.allowedContentTypes = [.json]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        try? enc.encode(model.value.compressPresets).write(to: url, options: .atomic)
    }

    private func importPresets() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.json]
        panel.prompt = L("Import")
        guard panel.runModal() == .OK, let url = panel.url, let data = try? Data(contentsOf: url) else { return }
        guard let list = try? JSONDecoder().decode([CompressPreset].self, from: data) else {
            _ = model.gateway.ask(Question(title: L("These presets couldn't be read"), text: L("The file isn't a presets file exported by {app}."), buttons: [L("OK")], warning: true))
            return
        }
        for p in list {
            if let i = model.value.compressPresets.firstIndex(where: { $0.name == p.name }) { model.value.compressPresets[i] = p }
            else { model.value.compressPresets.append(p) }
        }
    }
}

final class SettingsWindowController: NSWindowController {
    convenience init(model: SettingsModel, keeper: PasswordKeeper) {
        let saved = SavedPasswordsModel(keeper: keeper, gateway: model.gateway)
        let host = NSHostingController(rootView: SettingsView(model: model, saved: saved))
        let w = NSWindow(contentViewController: host)
        w.title = L("{app} Settings")
        w.styleMask = [.titled, .closable, .miniaturizable, .resizable]
        w.contentMinSize = NSSize(width: 680, height: 360)
        w.setContentSize(NSSize(width: 780, height: 560))
        w.isReleasedWhenClosed = false
        self.init(window: w)
        WindowPlacement.place(w)
    }
}

// MARK: About

struct AboutView: View {
    let gateway: SystemGateway
    let notices: String

    var body: some View {
        VStack(spacing: 10) {
            Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 72, height: 72)
            Text(AppIdentity.name).font(.title2).bold()
            Text(L("Version %@", AppIdentity.version)).foregroundStyle(.secondary)
            Text(AppIdentity.copyright).font(.caption)
            Text(L("Free and open source under the MIT licence. The RAR reader is used under the unRAR licence.")).font(.caption)
                .multilineTextAlignment(.center)
            HStack {
                if let u = AppIdentity.homeURL { Button(L("Website")) { gateway.open(u) } }
                if let u = AppIdentity.sourceURL { Button(L("Source Code")) { gateway.open(u) } }
            }
            Text(L("Third-party notices")).font(.headline).frame(maxWidth: .infinity, alignment: .leading)
            ScrollView {
                Text(notices).font(.system(.caption, design: .monospaced)).textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(minHeight: 120)
            .background(Color(nsColor: .textBackgroundColor))
        }
        .padding(20)
        .frame(minWidth: 440, idealWidth: 480, minHeight: 380, idealHeight: 480)
    }

    static func loadNotices() -> String {
        guard let u = Bundle.main.url(forResource: "THIRD-PARTY-NOTICES", withExtension: "md"),
              let s = try? String(contentsOf: u) else {
            return L("libarchive %@ (BSD licence), xz (public domain/0BSD), zstd (BSD), lz4 (BSD).", EngineInfo.libarchiveVersion)
        }
        return s
    }
}

/// The archive window: list, sizes and dates, panes, windows and history (G-A3.9–A3.11, G-A9.9, G-A9.10,
/// G-A9.15, G-A9.16, G-A9.21, G-A9.22, G-A11.8).
struct BrowsingSettings: View {
    @ObservedObject var model: SettingsModel
    var body: some View {
        Form {
            Section(L("List")) {
                Picker(L("New windows open:"), selection: $model.value.layout.viewMode) {
                    ForEach(ViewMode.allCases, id: \.self) { Text($0.label).tag($0) }
                }
                Toggle(L("Folders above files"), isOn: $model.value.foldersFirst)
                Toggle(L("Show hidden files"), isOn: $model.value.showHidden)
                Toggle(L("Show the inside of apps and other packages"), isOn: $model.value.expandPackages)
                Toggle(L("Show folder sizes"), isOn: $model.value.showFolderSizes)
                Toggle(L("Show a “..” row for the enclosing folder"), isOn: $model.value.showParentRow)
                Toggle(L("Alternating row colours"), isOn: $model.value.alternatingRows)
                Toggle(L("Grid lines"), isOn: $model.value.gridLines)
                Toggle(L("Open items with a single click"), isOn: $model.value.singleClickOpens)
                Picker(L("Text size:"), selection: $model.value.textSize) { ForEach(TextSize.allCases, id: \.self) { Text($0.label).tag($0) } }
                Picker(L("Sizes:"), selection: $model.value.sizeStyle) {
                    Text(L("Rounded (1.2 MB)")).tag(SizeStyle.rounded)
                    Text(L("Rounded, binary (1.2 MiB)")).tag(SizeStyle.binary)
                    Text(L("Exact bytes")).tag(SizeStyle.exact)
                }
                Picker(L("Dates:"), selection: $model.value.dateStyle) {
                    Text(L("Today, Yesterday…")).tag(DateStyle.relative)
                    Text(L("Short")).tag(DateStyle.short)
                    Text(L("Long")).tag(DateStyle.long)
                    Text(L("ISO (2026-12-30 14:05)")).tag(DateStyle.iso)
                }
            }
            Section(L("Icons and preview")) {
                Toggle(L("Thumbnails of pictures in the icon view"), isOn: $model.value.thumbnails)
                Stepper(L("Icon size: %d", Int(model.value.iconSize)), value: $model.value.iconSize, in: 32...160, step: 16)
                Stepper(L("Preview items up to %d MB on selection", model.value.previewLimitMB), value: $model.value.previewLimitMB, in: 5...1000, step: 5)
            }
            Section(L("Windows")) {
                Picker(L("When {app} opens with no archive:"), selection: $model.value.launchWindow) {
                    ForEach(LaunchWindow.allCases, id: \.self) { Text($0.label).tag($0) }
                }
                Toggle(L("Reopen the archives that were open when {app} quit"), isOn: $model.value.reopenWindows)
                Toggle(L("Quit when the last window closes"), isOn: $model.value.quitAfterLastWindow)
                Toggle(L("Open archives as tabs in one window"), isOn: $model.value.openInTabs)
                Toggle(L("Reuse the front window for the next archive"), isOn: $model.value.reuseWindow)
                Toggle(L("Keep archive windows above other apps"), isOn: $model.value.floatOnTop)
                Toggle(L("Full path in the title bar"), isOn: $model.value.fullPathInTitle)
                Toggle(L("Esc closes the archive window"), isOn: $model.value.escapeCloses)
            }
            Section(L("History")) {
                Toggle(L("Remember recently opened archives"), isOn: $model.value.keepHistory)
                HStack {
                    Button(L("Clear Recent Archives")) { model.value.recentArchives = [] }
                    Button(L("Clear Recent Folders and Names")) { model.value.recentDestinations = []; model.value.recentArchiveNames = [] }
                }
                HStack {
                    Text(L("%d favourites, %d places in the sidebar", model.value.bookmarks.count, model.value.archivePlaces.count)).foregroundStyle(.secondary)
                    Spacer()
                    Button(L("Remove All")) { model.value.bookmarks = []; model.value.archivePlaces = [] }
                }
            }
        }
    }
}

/// Opening entries: per-type actions, programs, editor and compare app (G-A4.9–A4.11, G-A9.23).
struct FilesSettings: View {
    @ObservedObject var model: SettingsModel
    @State private var cleared = ""
    @State private var newPattern = ""
    @State private var newAction: EntryAction = .preview
    var body: some View {
        Form {
            Section(L("Double-clicking an item in an archive")) {
                Hint(L("Without a rule, an item opens in its app and an archive inside an archive opens in place."))
                ForEach(model.value.openRules) { r in
                    HStack {
                        Text(r.pattern).frame(width: 160, alignment: .leading)
                        Text(r.action.label + (r.action == .openWith ? " (" + (r.app as NSString).lastPathComponent + ")" : "")).foregroundStyle(.secondary)
                        Spacer()
                        Button(L("Remove")) { model.value.openRules.removeAll { $0.id == r.id } }
                    }
                }
                HStack {
                    TextField(L("Names:"), text: $newPattern, prompt: Text("*.txt, *.md"))
                    Picker("", selection: $newAction) { ForEach(EntryAction.allCases, id: \.self) { Text($0.label).tag($0) } }.labelsHidden()
                    Button(L("Add")) {
                        var app = ""
                        if newAction == .openWith {
                            guard let u = model.gateway.chooseFiles(message: L("Choose an app."), folders: false).first else { return }
                            app = u.path
                        }
                        model.value.openRules.append(OpenRule(pattern: newPattern, action: newAction, app: app))
                        newPattern = ""
                    }.disabled(newPattern.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
            Section(L("Items that need the files next to them")) {
                TextField(L("Take the whole archive out first for:"), text: Binding(
                    get: { model.value.takeWholeArchiveFor.joined(separator: ", ") },
                    set: { model.value.takeWholeArchiveFor = SettingsView.list($0) }))
                Hint(L("For example a web page with its pictures."))
            }
            Section(L("Safety")) {
                Toggle(L("Ask before opening a program or script from an archive"), isOn: $model.value.warnBeforePrograms)
            }
            Section(L("Apps")) {
                AppField(title: L("Open items with:"), path: $model.value.editorApp, placeholder: L("The app macOS would use"), gateway: model.gateway)
                AppField(title: L("Compare with:"), path: $model.value.compareApp, placeholder: L("FileMerge (with Xcode's tools)"), gateway: model.gateway)
            }
            Section(L("Editing items in an archive")) {
                Toggle(L("Put saved items back into the archive without asking"), isOn: $model.value.autoUpdateEdits)
                Hint(L("Items opened from an archive are watched while {app} runs; saving one asks to update the archive."))
                HStack {
                    Text(L("Working folder:"))
                    Text(model.value.workFolder.isEmpty ? L("{app}'s own folder") : FileManager.default.displayName(atPath: model.value.workFolder))
                        .foregroundStyle(model.value.workFolder.isEmpty ? .secondary : .primary)
                    Spacer()
                    if !model.value.workFolder.isEmpty { Button(L("Reset")) { model.value.workFolder = "" } }
                    Button(L("Choose…")) {
                        if let u = model.gateway.chooseFolder(message: L("Choose where opened items are kept while in use.")) { model.value.workFolder = u.path }
                    }
                }
                Hint(L("Takes effect the next time {app} starts. Changed archives are always written next to the archive."))
                HStack {
                    Button(L("Clear Temporary Files")) { cleared = L("Freed %@", ByteFormat.string(model.clearTemporary())) }
                    Text(cleared).foregroundStyle(.secondary)
                }
                Hint(L("Removes copies of items opened, previewed or dragged out; items still being edited are kept. They are also removed when {app} quits."))
            }
        }
    }
}

struct AppField: View {
    let title: String
    @Binding var path: String
    let placeholder: String
    let gateway: SystemGateway
    var body: some View {
        HStack {
            Text(title)
            Text(path.isEmpty ? placeholder : FileManager.default.displayName(atPath: path)).foregroundStyle(path.isEmpty ? .secondary : .primary)
            Spacer()
            if !path.isEmpty { Button(L("Reset")) { path = "" } }
            Button(L("Choose…")) { if let u = gateway.chooseFiles(message: L("Choose an app."), folders: false).first { path = u.path } }
        }
    }
}

/// Memory for unpacking and the unRAR part (G-A9.39, G-A9.49).
struct AdvancedSettings: View {
    @ObservedObject var model: SettingsModel

    static let limits: [Int] = [0, 256, 512, 1024, 2048, 4096, 8192, 16384, 32768, 65536]

    static func label(_ mb: Int) -> String {
        if mb == 0 { return L("Automatic (%@)", ByteFormat.string(Int64(UnRAR.automaticLimit))) }
        return ByteFormat.string(Int64(mb) << 20)
    }

    var body: some View {
        Form {
            Section(L("Memory")) {
                Picker(L("Memory for unpacking:"), selection: $model.value.memoryLimitMB) {
                    ForEach(Self.limits + (Self.limits.contains(model.value.memoryLimitMB) ? [] : [model.value.memoryLimitMB]), id: \.self) {
                        Text(Self.label($0)).tag($0)
                    }
                }
                Hint(L("RAR archives made with very large dictionaries need that much memory to unpack. When one needs more than this, {app} asks before going on."))
            }
            Section(L("Automation")) {
                AfterJobPicker(title: L("After extracting, run:"), value: $model.value.runAfterExtract)
                AfterJobPicker(title: L("After compressing, run:"), value: $model.value.runAfterCompress)
                Hint(L("The script, AppleScript or Shortcut gets the finished items: the new archive, or what was extracted."))
                Toggle(L("Accept commands from other apps and web pages"), isOn: $model.value.urlCommandsAllowed)
                Hint(L("Links like %@://extract?path=… Each one asks before anything is done. Opening an archive in a window never asks.", AppIdentity.urlScheme))
                LabeledContent(L("Command-line tool:")) {
                    Button(L("Install “%@”…", AppIdentity.cliName)) { NSApp.sendAction(#selector(AppDelegate.installCommandLineTool(_:)), to: nil, from: nil) }
                }
            }
            Section(L("RAR")) {
                Toggle(L("Free software only"), isOn: $model.value.freeSoftwareOnly)
                Hint(L("Leaves the unRAR part unused: RAR archives are then opened by libarchive, which can't open encrypted RAR archives, rebuild parts from recovery volumes or use the newest RAR features."))
                LabeledContent(L("unRAR:")) { Text(Self.status(model.value.freeSoftwareOnly)) }
                Hint(L("RAR archives are opened with unRAR source code by Alexander Roshal, under the unRAR licence. {app} opens RAR archives but never creates them."))
            }
        }
    }

    static func status(_ freeOnly: Bool) -> String {
        guard let v = UnRAR.version else { return L("Not installed: RAR archives open with libarchive.") }
        return freeOnly ? L("Version %@, not used", v) : L("Version %@, in use", v)
    }
}

/// One "run when done" choice (G-A12.5): nothing, a script or program, an AppleScript, or a Shortcut by name.
struct AfterJobPicker: View {
    let title: String
    @Binding var value: AfterJobCommand?

    private var kind: Binding<String> {
        Binding(get: { value?.kind.rawValue ?? "none" }, set: { k in
            if let kind = AfterJobCommand.Kind(rawValue: k) { value = AfterJobCommand(kind: kind, target: value?.kind == kind ? value!.target : "") }
            else { value = nil }
        })
    }

    var body: some View {
        Picker(title, selection: kind) {
            Text(L("Nothing")).tag("none")
            Text(L("A script or program")).tag(AfterJobCommand.Kind.script.rawValue)
            Text(L("An AppleScript")).tag(AfterJobCommand.Kind.appleScript.rawValue)
            Text(L("A Shortcut")).tag(AfterJobCommand.Kind.shortcut.rawValue)
        }
        if let v = value {
            HStack {
                if v.kind == .shortcut {
                    TextField(L("Shortcut name"), text: Binding(get: { value?.target ?? "" }, set: { value?.target = $0 }))
                } else {
                    Text(v.target.isEmpty ? L("No file chosen") : (v.target as NSString).abbreviatingWithTildeInPath)
                        .foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                    Spacer()
                    Button(L("Choose…")) {
                        let p = NSOpenPanel()
                        p.canChooseDirectories = false
                        p.prompt = L("Choose")
                        if p.runModal() == .OK, let u = p.url { value?.target = u.path }
                    }
                }
            }
        }
    }
}

/// A grey explanation that "Show explanations under settings" can hide (G-A9.13).
struct Hint: View {
    let text: String
    @Environment(\.showHints) private var show
    init(_ text: String) { self.text = text }
    var body: some View {
        if show { Text(text).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true) }
    }
}

private struct ShowHintsKey: EnvironmentKey { static let defaultValue = true }
extension EnvironmentValues {
    var showHints: Bool {
        get { self[ShowHintsKey.self] }
        set { self[ShowHintsKey.self] = newValue }
    }
}

/// Shown under the notification setting when macOS has the app's notifications turned off: the setting alone
/// then does nothing, and macOS never asks again (desk test 4).
struct NotificationsOffNote: View {
    let gateway: SystemGateway
    @State private var blocked = false
    var body: some View {
        Group {
            if blocked {
                HStack(alignment: .firstTextBaseline) {
                    Label(L("Notifications for {app} are turned off in System Settings."), systemImage: "bell.slash")
                        .font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Button(L("Open Notification Settings…")) {
                        if let u = URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension") { gateway.open(u) }
                    }
                }
            }
        }
        .onAppear { gateway.notificationsBlocked { blocked = $0 } }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            gateway.notificationsBlocked { blocked = $0 }
        }
    }
}
