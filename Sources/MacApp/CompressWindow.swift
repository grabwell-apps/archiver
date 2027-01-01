import AppKit
import SwiftUI
import UniformTypeIdentifiers
import ArchiverCore

/// Everything the Compress window holds (G-A1.1, G-A1.2, G-A1.10, G-A1.18, G-A1.37). Starts from the last choices
/// for the last format (G-A9.27) or from a preset, never with a remembered password.
final class CompressChoices: ObservableObject {
    @Published var items: [URL] { didSet { recount() } }
    @Published var count = (files: 0, bytes: Int64(0))
    @Published var estimate = ""
    @Published var presetName = ""
    @Published var baseName = ""
    @Published var folder = ""
    @Published var format: CreateFormat = .zip { didSet { if format != oldValue { formatChanged(from: oldValue) } } }
    @Published var level: CompressionLevel = .normal
    @Published var method: CreateMethod?
    @Published var encrypt = false {
        didSet {
            if encrypt, format == .sevenZip, let m = method, !SevenZip.sdkMethods.contains(m) { method = .lzma2 }
            // G-A9.44: start with the default saved password when the setting says so.
            if encrypt, !oldValue, password.isEmpty, settings.useDefaultPassword, let d = defaultPassword() {
                password = d; confirm = d
            }
        }
    }
    @Published var encryptNames = true
    @Published var zipEncryption: ZipEncryption = .aes256
    /// One plain field instead of two hidden ones (G-A5.1); remembered, the password never is (G-A5.18).
    @Published var showPassword = false
    /// The default saved password, read when encryption is turned on (unlocks the saved passwords).
    var defaultPassword: () -> String? = { nil }
    @Published var solid = true
    @Published var password = ""
    @Published var confirm = ""
    /// Split into parts (G-A6.1): empty = one file.
    @Published var splitText = ""
    @Published var whenExists: WhenArchiveExists = .newName
    @Published var perItem = false
    @Published var doubleExtension = false
    @Published var contentsOnly = false
    @Published var testAfter = false
    @Published var checksum = false
    @Published var mail = false
    @Published var reveal = false
    @Published var sourcesAfter: SourcesAfterAction = .leave
    @Published var sourcesFolder = ""
    @Published var comment = ""
    @Published var zipx = false
    // Advanced
    @Published var threads = 0
    @Published var pathMode: PathMode = .relative
    @Published var includeMasks = ""
    @Published var excludeMasks = ""
    @Published var useNewerThan = false
    @Published var newerThan = Date().addingTimeInterval(-7 * 86_400)
    @Published var useOlderThan = false
    @Published var olderThan = Date()
    @Published var storeCreationTime = true
    @Published var storeAccessTime = false
    @Published var storeLinksAsLinks = true
    @Published var macMetadata: MacMetadataRule = .formatDefault
    @Published var excludeJunk = true
    @Published var normalizeNFC = true
    @Published var windowsSafeNames = false
    @Published var zipEncoding = ""
    @Published var storeCompressed = true
    @Published var archiveDate: ArchiveDateRule = .now

    let settings: ArchiverCore.Settings
    private var counting = 0

    init(items: [URL], settings s: ArchiverCore.Settings) {
        self.items = items
        settings = s
        sourcesFolder = s.sourcesMoveFolder
        testAfter = s.testAfterCompress
        checksum = s.checksumFile
        reveal = s.revealAfterCompress
        sourcesAfter = s.sourcesAfter
        excludeJunk = s.excludeJunk
        showPassword = s.showPasswordOnCreate
        format = s.lastCompressFormat
        restoreChoices(for: format)
        folder = Self.defaultFolder(items, s)
        baseName = Self.defaultName(items, s)
        recount()
    }

    static func defaultFolder(_ items: [URL], _ s: ArchiverCore.Settings) -> String {
        let next = items.first?.deletingLastPathComponent().path ?? (s.lastCreateFolder.isEmpty
            ? FileManager.default.urls(for: .desktopDirectory, in: .userDomainMask)[0].path : s.lastCreateFolder)
        switch s.createDestination {
        case .nextToItems, .ask: return next
        case .fixedFolder: return s.createFixedFolder.isEmpty ? next : s.createFixedFolder
        case .lastFolder: return s.lastCreateFolder.isEmpty ? next : s.lastCreateFolder
        }
    }

    static func defaultName(_ items: [URL], _ s: ArchiverCore.Settings) -> String {
        items.isEmpty ? L("Untitled") : NameTemplate.render(items.count == 1 ? s.nameTemplateOne : s.nameTemplateMany,
                                                           items: items, keepItemExtension: s.keepItemExtension)
    }

    // MARK: Format rules (G-A1.18)

    /// With a password, 7z offers only the methods it can encrypt (LZMA2, LZMA, PPMd, Store).
    var methods: [CreateMethod] {
        let all = CreateMethod.choices(for: format)
        return format == .sevenZip && encrypt ? all.filter { SevenZip.sdkMethods.contains($0) } : all
    }
    var effectiveFormat: CreateFormat {
        format.isSingleFile && !(items.count == 1 && !ArchiveNaming.isDirectory(items[0])) ? format.tarVariant : format
    }
    var fileName: String {
        NameTemplate.fileName(base: baseName.isEmpty ? L("Untitled") : baseName, format: effectiveFormat,
                              zipx: zipx && format == .zip && (method ?? .deflate).needsModernZipTool)
    }

    /// One line on what this format can't do, so nothing fails later.
    var formatNote: String? {
        if format.isSingleFile && effectiveFormat != format { return L("Several items or a folder: a %@ archive is made instead.", effectiveFormat.displayName) }
        if encrypt && !format.canEncrypt {
            return L("%@ can't hold a password. Use ZIP or 7z, which encrypt with AES-256.", format.displayName)
        }
        if format == .zip, let m = method, m.needsModernZipTool { return L("%@ ZIPs open in newer tools only (not in Finder's Archive Utility).", m.label) }
        if format == .aea { return L("Always encrypted: type a password of at least 20 characters. Opens with macOS's own tools.") }
        if format == .dmg { return L("Made by macOS itself; with a password the disk image is encrypted with AES-256.") }
        if format.usesAppleTool { return L("Made by macOS itself: levels map to its own methods; no password.") }
        return nil
    }

    private func formatChanged(from old: CreateFormat) {
        saveChoices(for: old)
        restoreChoices(for: format)
        if !format.canEncrypt { encrypt = false }
        if format.requiresPassword { encrypt = true }
    }

    /// Typing another format's extension in the name switches the format, so a 7z file is never named .zip.
    func nameEdited() {
        guard let f = CreateFormat.from(fileName: baseName) else { return }
        let lower = baseName.lowercased()
        let ext = [".tgz", ".tbz2", ".tbz", ".txz", ".tzst", ".zipx", ".cpio.gz"].first { lower.hasSuffix($0) } ?? ("." + f.fileExtension)
        baseName = String(baseName.dropLast(ext.count))
        if ext == ".zipx" { zipx = true }
        format = f
    }

    // MARK: Per-format memory (G-A9.27)

    func restoreChoices(for f: CreateFormat) {
        // This window's own choices first, then the ones remembered from last time.
        let c = pendingChoices[f.rawValue] ?? settings.lastChoicesByFormat[f.rawValue] ?? FormatChoices()
        level = c.level
        method = c.method.flatMap { CreateMethod.choices(for: f).contains($0) ? $0 : nil } ?? CreateMethod.standard(for: f)
        macMetadata = c.macMetadata
        storeCreationTime = c.storeCreationTime
        storeAccessTime = c.storeAccessTime
        storeLinksAsLinks = c.storeLinksAsLinks
        solid = c.solid
        encryptNames = c.encryptNames
        zipEncryption = c.zipEncryption
    }

    private var pendingChoices: [String: FormatChoices] = [:]
    func saveChoices(for f: CreateFormat) {
        var c = FormatChoices()
        c.level = level; c.method = method; c.macMetadata = macMetadata
        c.storeCreationTime = storeCreationTime; c.storeAccessTime = storeAccessTime; c.storeLinksAsLinks = storeLinksAsLinks
        c.solid = solid; c.encryptNames = encryptNames; c.zipEncryption = zipEncryption
        pendingChoices[f.rawValue] = c
    }
    var choicesToRemember: [String: FormatChoices] { saveChoices(for: format); return pendingChoices }

    // MARK: Presets (G-A1.36)

    func apply(_ p: CompressPreset) {
        presetName = p.name
        format = p.format
        level = p.level
        method = p.method ?? CreateMethod.standard(for: p.format)
        encrypt = p.encrypt && p.format.canEncrypt
        encryptNames = p.encryptNames
        macMetadata = p.macMetadata
        excludeJunk = p.excludeJunk
        contentsOnly = p.contentsOnly
        perItem = p.perItem
        doubleExtension = p.doubleExtension
        pathMode = p.pathMode
        windowsSafeNames = p.windowsSafeNames
        normalizeNFC = p.normalizeNFC
        testAfter = p.testAfter || settings.testAfterCompress
        sourcesAfter = p.sourcesAfter
        excludeMasks = p.excludeMasks.joined(separator: ", ")
        comment = p.comment
        zipx = p.zipx
    }

    /// G-A1.63: the comment from a text file (UTF-8, else Latin-1), within the ZIP limit of 65,535 bytes.
    func loadComment(from url: URL?) {
        guard let url, let data = try? Data(contentsOf: url, options: .mappedIfSafe) else { return }
        let text = String(data: data.prefix(65_535), encoding: .utf8) ?? String(data: data.prefix(65_535), encoding: .isoLatin1) ?? ""
        comment = text
    }

    func asPreset(named name: String) -> CompressPreset {
        var p = CompressPreset(name: name)
        p.format = format; p.level = level; p.method = method; p.encrypt = encrypt; p.macMetadata = macMetadata
        p.excludeJunk = excludeJunk; p.contentsOnly = contentsOnly; p.perItem = perItem; p.doubleExtension = doubleExtension
        p.pathMode = pathMode; p.windowsSafeNames = windowsSafeNames; p.normalizeNFC = normalizeNFC; p.testAfter = testAfter
        p.sourcesAfter = sourcesAfter; p.excludeMasks = SettingsView.list(excludeMasks); p.comment = comment; p.zipx = zipx
        p.immediate = false
        return p
    }

    // MARK: Plans

    var options: CreateOptions {
        var o = CreateOptions()
        o.format = format
        o.level = level
        o.method = method
        o.excludeJunk = excludeJunk
        o.macMetadata = macMetadata
        o.storeLinksAsLinks = storeLinksAsLinks
        o.contentsOnly = contentsOnly
        o.threads = threads
        o.password = encrypt && format.canEncrypt && !password.isEmpty ? password : nil
        o.encryptNames = encryptNames
        o.zipEncryption = zipEncryption
        o.volumeSize = format.canSplit ? (VolumeSize.parse(splitText) ?? 0) : 0
        o.solid = solid
        if let m = o.method, o.password != nil, format == .sevenZip, !SevenZip.sdkMethods.contains(m) { o.method = .lzma2 }
        o.pathMode = pathMode
        o.includeMasks = SettingsView.list(includeMasks)
        o.excludeMasks = SettingsView.list(excludeMasks) + settings.filterMasks(compress: true)
        o.newerThan = useNewerThan ? newerThan : nil
        o.olderThan = useOlderThan ? olderThan : nil
        o.storeMasks = storeCompressed ? settings.storeMasks : []
        o.storeCreationTime = storeCreationTime
        o.storeAccessTime = storeAccessTime
        o.normalizeNFC = normalizeNFC
        o.windowsSafeNames = windowsSafeNames
        o.zipNameEncoding = zipEncoding.isEmpty ? nil : zipEncoding
        o.comment = comment.isEmpty ? nil : comment
        o.archiveDate = archiveDate
        return o
    }

    func plans() -> [CompressPlan] {
        var p = CompressPlan(items: items, options: options)
        p.folder = URL(fileURLWithPath: folder, isDirectory: true)
        p.baseName = baseName.isEmpty ? nil : baseName
        p.doubleExtension = doubleExtension || settings.keepItemExtension
        p.zipx = zipx
        p.whenExists = whenExists
        p.testAfter = testAfter
        p.checksum = checksum
        p.mail = mail
        p.reveal = reveal
        p.sourcesAfter = sourcesAfter
        p.sourcesFolder = sourcesFolder
        p.spaceChecked = true
        return perItem && items.count > 1 ? p.split() : [p]
    }

    /// The name is taken in the chosen folder (checked against the final name).
    var nameTaken: Bool { !perItem && FileManager.default.fileExists(atPath: folder + "/" + fileName) }

    var problem: String? {
        if items.isEmpty { return L("Add the files and folders to compress.") }
        if folder.isEmpty { return L("Choose where to save the archive.") }
        if format.requiresPassword && (!encrypt || password.utf8.count < format.minimumPasswordBytes) {
            return L("An .aea archive needs a password of at least %d characters.", format.minimumPasswordBytes)
        }
        if format.canSplit, !splitText.trimmingCharacters(in: .whitespaces).isEmpty {
            // G-A6.3: the size must be readable and not absurdly small.
            guard let v = VolumeSize.parse(splitText) else { return L("Type a part size such as 100 MB, or choose one from the list.") }
            if v < VolumeSize.minimum { return L("Parts must be at least %@.", ByteFormat.string(VolumeSize.minimum)) }
        }
        if encrypt && format.canEncrypt {
            if password.isEmpty { return L("Type a password, or turn encryption off.") }
            if !showPassword && password != confirm { return L("The two passwords are different.") }
        }
        return nil
    }

    // MARK: Password guidance (G-A5.7 – G-A5.10)

    var strength: PasswordStrength { PasswordRules.strength(password) }
    var passwordWarnings: [String] { PasswordRules.warnings(password, format: format, zipEncryption: zipEncryption) }

    /// The state line under the switch (G-A5.7).
    var encryptionState: String {
        if !format.canEncrypt { return L("%@ can't be encrypted.", format.displayName) }
        if !encrypt || password.isEmpty { return L("Password is not set.") }
        if !showPassword && password != confirm { return L("Password is not set: the two passwords are different.") }
        return L("Password is set.")
    }

    /// Fills both fields with a new random password and shows it, so it can be copied (G-A5.9).
    func generatePassword(length: Int, lettersAndDigitsOnly: Bool) {
        let p = PasswordRules.generate(length: max(length, format.minimumPasswordBytes), lettersAndDigitsOnly: lettersAndDigitsOnly)
        password = p; confirm = p; showPassword = true
    }

    // MARK: Counting and the estimate (G-A1.2, G-A3.33)

    private func recount() {
        counting += 1
        let ticket = counting, items = self.items, junk = excludeJunk
        DispatchQueue.global(qos: .utility).async {
            var o = CreateOptions(); o.excludeJunk = junk
            let est = Creator(staging: StagingRegistry(folder: FileManager.default.temporaryDirectory), trash: { _ in })
                .estimate(items, options: o, sampleLimit: 0)
            DispatchQueue.main.async {
                guard ticket == self.counting else { return }
                self.count = (est.files, est.bytes)
                self.estimate = ""
            }
        }
    }

    func runEstimate() {
        estimate = L("Estimating…")
        let items = self.items, o = options
        DispatchQueue.global(qos: .userInitiated).async {
            let est = Creator(staging: StagingRegistry(folder: FileManager.default.temporaryDirectory), trash: { _ in }).estimate(items, options: o)
            DispatchQueue.main.async {
                self.estimate = est.estimated.map { L("About %@ (from a sample)", ByteFormat.string($0)) } ?? L("Can't be estimated")
            }
        }
    }
}

struct CompressView: View {
    @ObservedObject var c: CompressChoices
    @ObservedObject var settings: SettingsModel
    let gateway: SystemGateway
    var finish: (Bool) -> Void
    @State private var selection = Set<URL>()
    @State private var advanced = false

    var body: some View {
        VStack(spacing: 0) {
            itemsList
            Divider()
            ScrollView {
                Form { general; options; if advanced { advancedOptions } }
                    .padding(16)
            }
            .frame(minHeight: 220)
            Divider()
            buttons
        }
        .frame(minWidth: 560, idealWidth: 620, minHeight: 460, idealHeight: 640)
    }

    private var itemsList: some View {
        VStack(alignment: .leading, spacing: 6) {
            List(selection: $selection) {
                ForEach(c.items, id: \.self) { u in
                    HStack {
                        Image(nsImage: NSWorkspace.shared.icon(forFile: u.path)).resizable().frame(width: 16, height: 16)
                        Text(u.lastPathComponent).lineLimit(1).truncationMode(.middle)
                        Spacer()
                        Text((u.deletingLastPathComponent().path as NSString).abbreviatingWithTildeInPath)
                            .foregroundStyle(.secondary).lineLimit(1).truncationMode(.head).font(.caption)
                    }
                }
            }
            .frame(minHeight: 90, idealHeight: 130)
            .onDrop(of: [.fileURL], isTargeted: nil) { providers in
                for p in providers {
                    _ = p.loadObject(ofClass: URL.self) { url, _ in
                        if let url { DispatchQueue.main.async { if !c.items.contains(url) { c.items.append(url) } } }
                    }
                }
                return true
            }
            HStack {
                Button(L("Add Files…")) { add(folders: false) }
                Button(L("Add Folder…")) { add(folders: true) }
                Button(L("Remove")) { c.items.removeAll { selection.contains($0) }; selection = [] }.disabled(selection.isEmpty)
                Button(L("Clear All")) { c.items = [] }.disabled(c.items.isEmpty)
                Spacer()
                Text(L("%@, %@", fileCount(c.count.files), ByteFormat.string(c.count.bytes))).font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding([.horizontal, .top], 12).padding(.bottom, 8)
    }

    private func add(folders: Bool) {
        for u in gateway.chooseFiles(message: folders ? L("Choose folders to add.") : L("Choose files to add."), folders: folders, prompt: L("Add"))
        where !c.items.contains(u) { c.items.append(u) }
    }

    private var general: some View {
        Group {
            HStack {
                Picker(L("Preset:"), selection: Binding(get: { c.presetName }, set: { n in
                    if let p = settings.value.compressPresets.first(where: { $0.name == n }) { c.apply(p) }
                })) {
                    Text(L("Custom")).tag("")
                    ForEach(settings.value.compressPresets) { Text($0.name).tag($0.name) }
                }
                Button(L("Save as Preset…")) { savePreset() }
            }
            HStack {
                TextField(L("Archive name:"), text: $c.baseName).onSubmit { c.nameEdited() }
                Text(String(c.fileName.dropFirst(c.baseName.isEmpty ? L("Untitled").count : c.baseName.count)))
                    .foregroundStyle(.secondary)
                Menu {
                    ForEach(settings.value.recentArchiveNames, id: \.self) { n in Button(n) { c.baseName = n } }
                    if settings.value.recentArchiveNames.isEmpty { Text(L("No recent names")) }
                } label: { Image(systemName: "clock") }
                .menuStyle(.borderlessButton).fixedSize().help(L("Recent names"))
            }
            HStack {
                Text(L("Save in:"))
                Text(c.folder.isEmpty ? L("No folder chosen") : (c.folder as NSString).abbreviatingWithTildeInPath)
                    .lineLimit(1).truncationMode(.middle)
                Spacer()
                Button(L("Choose…")) { if let u = gateway.chooseFolder(message: L("Choose where to save the archive.")) { c.folder = u.path } }
            }
            if c.nameTaken {
                Picker(L("“%@” exists:", c.fileName), selection: $c.whenExists) {
                    ForEach(WhenArchiveExists.all, id: \.self) { w in
                        Text(w.label).tag(w).disabled(!c.effectiveFormat.canUpdate && { if case .update = w { return true }; return false }())
                    }
                }
            }
            Picker(L("Format:"), selection: $c.format) {
                ForEach(CreateFormat.common, id: \.self) { Text($0.displayName).tag($0) }
                Divider()
                ForEach(CreateFormat.more, id: \.self) { Text($0.displayName).tag($0) }
            }
            Text(c.format.summary).font(.caption).foregroundStyle(.secondary)
            if c.format.hasLevels {
                Picker(L("Compression:"), selection: $c.level) {
                    ForEach(CompressionLevel.allCases, id: \.self) { Text($0.label).tag($0) }
                }
                Text(c.level.hint).font(.caption).foregroundStyle(.secondary)
            }
            if !c.methods.isEmpty && c.level != .store {
                Picker(L("Method:"), selection: $c.method) {
                    ForEach(c.methods, id: \.self) { Text($0.label).tag(Optional($0)) }
                }
            }
            if c.format == .sevenZip && c.level != .store {
                Toggle(L("Solid archive (smaller; slower to change or to open one file)"), isOn: $c.solid)
            }
            Toggle(L("Encrypt with a password"), isOn: $c.encrypt)
            if c.encrypt && c.format.canEncrypt { PasswordFields(c: c, gateway: gateway) }
            Label(c.encryptionState, systemImage: c.encrypt && c.problem == nil && c.format.canEncrypt ? "lock.fill" : "lock.open")
                .font(.caption).foregroundStyle(c.encrypt && c.problem == nil && c.format.canEncrypt ? Color.green : Color.secondary)
            if let note = c.formatNote { Text(note).font(.caption).foregroundStyle(.orange) }
            if c.format.canSplit { SplitField(c: c, settings: settings) }
        }
    }

    private var options: some View {
        Section(L("Options")) {
            if c.items.count > 1 {
                Toggle(L("Make one archive per item"), isOn: $c.perItem)
                if c.perItem { Toggle(L("Keep each item's extension (photo.jpg.zip)"), isOn: $c.doubleExtension).padding(.leading, 18) }
            }
            if c.items.count == 1 && ArchiveNaming.isDirectory(c.items[0]) {
                Toggle(L("Store only the folder's contents, not the folder itself"), isOn: $c.contentsOnly)
            }
            Picker(L("Then the originals:"), selection: $c.sourcesAfter) {
                ForEach(SourcesAfterAction.allCases, id: \.self) { Text($0.label).tag($0) }
            }
            if c.sourcesAfter == .moveToFolder { FolderField(path: $c.sourcesFolder, gateway: gateway) }
            if c.sourcesAfter != .leave {
                Text(L("Only after the archive is made and tested without errors, and only files that didn't change meanwhile."))
                    .font(.caption).foregroundStyle(.secondary)
            }
            Toggle(L("Test the archive after creating it"), isOn: Binding(get: { c.testAfter || c.sourcesAfter != .leave }, set: { c.testAfter = $0 }))
                .disabled(c.sourcesAfter != .leave)
            Toggle(L("Write a SHA-256 checksum file next to it"), isOn: $c.checksum)
            Toggle(L("Show it in Finder"), isOn: $c.reveal)
            Toggle(L("Attach it to a new mail message"), isOn: $c.mail)
            if c.format == .zip {
                HStack(alignment: .top) {
                    TextField(L("Comment:"), text: $c.comment, axis: .vertical).lineLimit(1...4)
                    Button(L("Load from File…")) { c.loadComment(from: gateway.chooseFiles(message: L("Choose a text file for the comment."), folders: false).first) }
                }
            }
            HStack {
                Button(c.estimate.isEmpty ? L("Estimate Size") : L("Estimate Again")) { c.runEstimate() }.disabled(c.items.isEmpty)
                Text(c.estimate).font(.caption).foregroundStyle(.secondary)
            }
            DisclosureGroup(L("Advanced"), isExpanded: $advanced) { EmptyView() }
        }
    }

    private var advancedOptions: some View {
        Section(L("Advanced")) {
            Picker(L("Threads:"), selection: $c.threads) {
                Text(L("Automatic")).tag(0)
                ForEach([1, 2, 4, 8, 16], id: \.self) { Text("\($0)").tag($0) }
            }
            Picker(L("Paths stored:"), selection: $c.pathMode) {
                ForEach(PathMode.allCases, id: \.self) { Text($0.label).tag($0) }
            }
            TextField(L("Only files named:"), text: $c.includeMasks, prompt: Text(verbatim: "*.jpg, *.png"))
            TextField(L("Leave out:"), text: $c.excludeMasks, prompt: Text(verbatim: "*.log, node_modules"))
            Toggle(L("Leave out Mac system files (.DS_Store, ._ files)"), isOn: $c.excludeJunk)
            HStack {
                Toggle(L("Only files changed after"), isOn: $c.useNewerThan)
                DatePicker("", selection: $c.newerThan).labelsHidden().disabled(!c.useNewerThan)
            }
            HStack {
                Toggle(L("Only files changed before"), isOn: $c.useOlderThan)
                DatePicker("", selection: $c.olderThan).labelsHidden().disabled(!c.useOlderThan)
            }
            Toggle(L("Store creation dates"), isOn: $c.storeCreationTime)
            Toggle(L("Store last-opened dates"), isOn: $c.storeAccessTime)
            Toggle(L("Store symbolic links as links"), isOn: $c.storeLinksAsLinks)
            Picker(L("Mac metadata:"), selection: $c.macMetadata) {
                ForEach(MacMetadataRule.allCases, id: \.self) { Text($0.label).tag($0) }
            }
            Toggle(L("Composed names (NFC), as Windows and Linux expect"), isOn: $c.normalizeNFC)
            Toggle(L("Make names safe for Windows"), isOn: $c.windowsSafeNames)
            if c.format == .zip {
                Picker(L("ZIP name encoding:"), selection: $c.zipEncoding) {
                    Text(L("UTF-8 (recommended)")).tag("")
                    ForEach(["CP437", "CP850", "CP852", "CP866", "CP1251", "CP1252", "SHIFT_JIS", "GBK", "BIG5", "EUC-KR"], id: \.self) { Text($0).tag($0) }
                }
                Toggle(L("Store already-compressed files (JPEG, MP4, ZIP…) without trying"), isOn: $c.storeCompressed)
                Toggle(L("Use the .zipx extension for modern methods"), isOn: $c.zipx)
            }
            Picker(L("Archive's own date:"), selection: $c.archiveDate) {
                ForEach(ArchiveDateRule.allCases, id: \.self) { Text($0.label).tag($0) }
            }
        }
    }

    private var buttons: some View {
        HStack {
            HelpButton(page: .creating)
            if let p = c.problem { Text(p).font(.caption).foregroundStyle(.secondary) }
            Spacer()
            Button(L("Cancel")) { finish(false) }.keyboardShortcut(.cancelAction)
            Button(c.perItem && c.items.count > 1 ? L("Compress %d Archives", c.items.count) : L("Compress")) { finish(true) }
                .keyboardShortcut(.defaultAction).disabled(c.problem != nil)
        }
        .padding(12)
    }

    private func savePreset() {
        let a = NSAlert()
        a.messageText = L("Save these choices as a preset")
        a.informativeText = L("Passwords are never saved in presets.")
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 24))
        field.stringValue = c.presetName.isEmpty ? L("My Preset") : c.presetName
        a.accessoryView = field
        a.addButton(withTitle: L("Save"))
        a.addButton(withTitle: L("Cancel"))
        guard a.runModal() == .alertFirstButtonReturn else { return }
        let name = field.stringValue.trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty else { return }
        let p = c.asPreset(named: name)
        if let i = settings.value.compressPresets.firstIndex(where: { $0.name == name }) {
            settings.value.compressPresets[i] = p
        } else {
            settings.value.compressPresets.append(p)
        }
        c.presetName = name
    }
}

/// "Split into parts": a size with units, the user's sizes, recent ones and the built-in list (G-A6.1, G-A6.2).
struct SplitField: View {
    @ObservedObject var c: CompressChoices
    @ObservedObject var settings: SettingsModel

    var body: some View {
        HStack {
            TextField(L("Split into parts of:"), text: $c.splitText, prompt: Text(L("Don't split")))
            Menu(L("Sizes")) {
                Button(L("Don't Split")) { c.splitText = "" }
                if !settings.value.volumeSizePresets.isEmpty {
                    Divider()
                    ForEach(settings.value.volumeSizePresets, id: \.self) { s in Button(s) { c.splitText = s } }
                }
                if !settings.value.recentVolumeSizes.isEmpty {
                    Divider()
                    ForEach(settings.value.recentVolumeSizes, id: \.self) { s in Button(s) { c.splitText = s } }
                }
                Divider()
                ForEach(VolumeSize.presets, id: \.bytes) { p in Button(p.label) { c.splitText = ByteFormat.string(p.bytes) } }
                Divider()
                Button(L("Add This Size to the List")) {
                    let t = c.splitText.trimmingCharacters(in: .whitespaces)
                    if VolumeSize.parse(t) ?? 0 > 0, !settings.value.volumeSizePresets.contains(t) { settings.value.volumeSizePresets.append(t) }
                }
                .disabled((VolumeSize.parse(c.splitText) ?? 0) == 0)
            }
            .fixedSize()
        }
        if let v = VolumeSize.parse(c.splitText), v > 0, c.count.bytes > 0 {
            Text(c.format == .zip ? L("About %d parts: name.z01, name.z02 … name.zip.", VolumeSize.partCount(total: c.count.bytes, size: v))
                 : c.format == .sevenZip ? L("About %d parts: name.7z.001, name.7z.002 …", VolumeSize.partCount(total: c.count.bytes, size: v))
                 : L("About %d parts: name.001, name.002 … (join them, or open the first one here).", VolumeSize.partCount(total: c.count.bytes, size: v)))
                .font(.caption).foregroundStyle(.secondary)
        }
    }
}

/// Password, confirmation, Show, strength, warnings, the generator and the format's encryption choices.
struct PasswordFields: View {
    @ObservedObject var c: CompressChoices
    let gateway: SystemGateway
    @State private var length = 20.0
    @State private var plain = false

    var body: some View {
        if c.showPassword {
            TextField(L("Password:"), text: $c.password)
        } else {
            SecureField(L("Password:"), text: $c.password)
            SecureField(L("Confirm:"), text: $c.confirm)
        }
        HStack {
            Toggle(L("Show password"), isOn: $c.showPassword)
            Spacer()
            Menu(L("Generate")) {
                Button(L("Generate a Password")) { c.generatePassword(length: Int(length), lettersAndDigitsOnly: plain) }
                Toggle(L("Letters and Digits Only"), isOn: $plain)
                Picker(L("Length"), selection: $length) {
                    ForEach([12.0, 16, 20, 24, 32, 48, 64], id: \.self) { Text(L("%d characters", Int($0))).tag($0) }
                }
            }
            .fixedSize()
            if !c.password.isEmpty && c.showPassword {
                Button(L("Copy")) { gateway.copyText(c.password) }
            }
        }
        if !c.password.isEmpty {
            HStack(spacing: 8) {
                ProgressView(value: Double(c.strength.rawValue + 1), total: Double(PasswordStrength.allCases.count))
                    .tint(c.strength >= .good ? .green : c.strength == .weak ? .orange : .red)
                    .frame(maxWidth: 160)
                Text(c.strength.label).font(.caption)
            }
            ForEach(c.passwordWarnings, id: \.self) { Text($0).font(.caption).foregroundStyle(.orange) }
        }
        if c.format == .sevenZip {
            Toggle(L("Encrypt file names"), isOn: $c.encryptNames)
            Text(c.encryptNames ? L("AES-256. Without the password nobody can even see which files are inside.")
                                : L("AES-256. The names of the files stay readable without the password."))
                .font(.caption).foregroundStyle(.secondary)
        } else if c.format == .zip {
            Picker(L("Encryption:"), selection: $c.zipEncryption) {
                ForEach(ZipEncryption.allCases, id: \.self) { Text($0.label).tag($0) }
            }
            Text(c.zipEncryption.compatibilityNote + " " + L("Names of the files stay readable in ZIP archives."))
                .font(.caption).foregroundStyle(c.zipEncryption == .zipCrypto ? Color.orange : Color.secondary)
        } else {
            Text(L("AES-256. Names of the files are hidden too.")).font(.caption).foregroundStyle(.secondary)
        }
    }
}

final class CompressWindowController: NSWindowController, NSWindowDelegate {
    private var onFinish: (([CompressPlan]) -> Void)?
    let choices: CompressChoices

    init(items: [URL], settings: SettingsModel, gateway: SystemGateway, onFinish: @escaping ([CompressPlan]) -> Void) {
        choices = CompressChoices(items: items, settings: settings.value)
        let w = NSWindow(contentRect: .zero, styleMask: [.titled, .closable, .resizable, .miniaturizable], backing: .buffered, defer: true)
        super.init(window: w)
        self.onFinish = onFinish
        let c = choices
        let view = CompressView(c: c, settings: settings, gateway: gateway) { [weak self] go in
            guard let self else { return }
            if go {
                // Not enough space → back to this window with everything kept.
                if !Self.spaceOK(c, gateway: gateway) { return }
                if !Self.partSizeOK(c, gateway: gateway) { return }
                let split = c.splitText.trimmingCharacters(in: .whitespaces)
                if c.format.canSplit, (VolumeSize.parse(split) ?? 0) > 0 {
                    settings.value.recentVolumeSizes = Array(([split] + settings.value.recentVolumeSizes.filter { $0 != split }).prefix(9))
                }
                settings.value.lastCompressFormat = c.format
                settings.value.showPasswordOnCreate = c.showPassword
                for (k, v) in c.choicesToRemember { settings.value.lastChoicesByFormat[k] = v }
                if !c.baseName.isEmpty {
                    settings.value.recentArchiveNames = Array(([c.baseName] + settings.value.recentArchiveNames.filter { $0 != c.baseName }).prefix(10))
                }
                settings.value.lastCreateFolder = c.folder
                self.onFinish?(c.plans())
            }
            self.onFinish = nil
            self.close()
        }
        w.contentViewController = NSHostingController(rootView: view)
        w.title = items.isEmpty ? L("New Archive") : L("Compress")
        w.isReleasedWhenClosed = false
        w.delegate = self
        w.contentMinSize = NSSize(width: 560, height: 460)
        w.setContentSize(NSSize(width: 620, height: 640))
        w.setFrameAutosaveName("Compress")
        if !w.setFrameUsingName("Compress") { WindowPlacement.place(w) }
        WindowPlacement.clamp(w)
    }
    required init?(coder: NSCoder) { nil }

    /// G-A6.3: a very small part size, or one that makes very many parts, is confirmed first.
    static func partSizeOK(_ c: CompressChoices, gateway: SystemGateway) -> Bool {
        guard c.format.canSplit, let v = VolumeSize.parse(c.splitText), v > 0 else { return true }
        let parts = VolumeSize.partCount(total: c.count.bytes, size: v)
        guard v < VolumeSize.askBelow || parts > 1_000 else { return true }
        let q = Question(title: L("Split into parts of %@?", ByteFormat.string(v)),
                         text: L("The part size is %d bytes; that makes about %d parts.", Int(v), parts),
                         buttons: [L("Split"), L("Back")], warning: true)
        return gateway.ask(q) == 0
    }

    static func spaceOK(_ c: CompressChoices, gateway: SystemGateway) -> Bool {
        let free = Extractor.freeSpace(URL(fileURLWithPath: c.folder, isDirectory: true))
        guard free > 0, c.count.bytes > free else { return true }
        let q = Question(title: L("There may not be enough free space"),
                         text: L("The items to compress take %@, and only %@ is free on that disk. The archive may still fit if it compresses well.",
                                 ByteFormat.string(c.count.bytes), ByteFormat.string(free)),
                         buttons: [L("Continue Anyway"), L("Back")], warning: true)
        return gateway.ask(q) == 0
    }
}
