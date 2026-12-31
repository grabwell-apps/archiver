import AppKit
import SwiftUI
import ArchiverCore

/// Default apps for archive types (G-A8.22): a tick shows whether this app opens the type now (asked live, not a
/// stored setting). Ticking remembers the app that had it; unticking gives the type back to that app, else to
/// another app that opens it. Refusals are named.
final class DefaultTypesModel: ObservableObject {
    struct Row: Identifiable {
        let type: ArchiveTypeInfo
        var current: URL?
        var id: String { type.id }
    }

    let settings: SettingsModel
    let gateway: SystemGateway
    @Published var rows: [Row] = []
    @Published var message: String?

    init(settings: SettingsModel, gateway: SystemGateway) {
        self.settings = settings
        self.gateway = gateway
        refresh()
    }

    func refresh() {
        rows = ArchiveTypes.all().map { Row(type: $0, current: gateway.defaultApp(forType: $0.id)) }
    }

    func isOurs(_ r: Row) -> Bool { r.current.map { Self.same($0, gateway.appURL) } ?? false }

    static func same(_ a: URL, _ b: URL) -> Bool { a.standardizedFileURL.resolvingSymlinksInPath() == b.standardizedFileURL.resolvingSymlinksInPath() }

    func appName(_ r: Row) -> String {
        guard let u = r.current else { return L("none") }
        return isOurs(r) ? AppIdentity.name : FileManager.default.displayName(atPath: u.path).replacingOccurrences(of: ".app", with: "")
    }

    /// Ticks or unticks a set of types, then says which macOS refused.
    func set(_ ids: [String], ours: Bool) {
        var failed: [String] = []
        if ours {
            let take = rows.filter { ids.contains($0.id) && !isOurs($0) }
            for r in take { if let prev = r.current { settings.value.previousDefaultApps[r.id] = prev.path } }
            failed = gateway.setDefaultApp(gateway.appURL, forTypes: take.map(\.id))
        } else {
            for r in rows where ids.contains(r.id) && isOurs(r) {
                let fm = FileManager.default
                let before = settings.value.previousDefaultApps[r.id].map { URL(fileURLWithPath: $0) }.flatMap { fm.fileExists(atPath: $0.path) ? $0 : nil }
                let other = before ?? gateway.apps(forType: r.id).first { !Self.same($0, gateway.appURL) }
                guard let other else { continue }   // nothing else opens it: it stays
                failed += gateway.setDefaultApp(other, forTypes: [r.id])
                settings.value.previousDefaultApps[r.id] = nil
            }
        }
        refresh()
        let names = rows.filter { failed.contains($0.id) }.map(\.type.name)
        message = names.isEmpty ? nil : L("macOS didn't allow the change for: %@. Use Get Info in Finder: choose the app under Open With, then Change All.", names.joined(separator: ", "))
    }

    func selectAll() { set(rows.map(\.id), ours: true) }
    func essentialsOnly() {
        set(rows.filter(\.type.essential).map(\.id), ours: true)
        set(rows.filter { !$0.type.essential }.map(\.id), ours: false)
    }
    func deselectAll() { set(rows.map(\.id), ours: false) }
}

/// Settings › Integration (G-A9.50): the Finder menu, Services, Quick Look, Spotlight and default apps.
struct IntegrationSettings: View {
    @ObservedObject var model: SettingsModel
    @StateObject var types: DefaultTypesModel
    @State private var extensionOn: Bool?

    init(model: SettingsModel) {
        self.model = model
        _types = StateObject(wrappedValue: DefaultTypesModel(settings: model, gateway: model.gateway))
    }

    private func hidden(_ a: FinderAction) -> Binding<Bool> {
        Binding(get: { !model.value.finderHidden.contains(a) },
                set: { on in
                    model.value.finderHidden.removeAll { $0 == a }
                    if !on { model.value.finderHidden.append(a) }
                })
    }

    private var o: Binding<ExtensionOptions> { $model.value.extensionOptions }

    var body: some View {
        Form {
            Section(L("Finder menu")) {
                HStack {
                    Text(extensionOn == true ? L("The Finder menu is on.") : extensionOn == false ? L("The Finder menu is off.") : L("The Finder menu works when {app} runs from its app bundle."))
                    Spacer()
                    Button(L("Extension Settings…")) { model.gateway.showExtensionSettings() }
                }
                Picker(L("Items:"), selection: $model.value.finderPlacement) {
                    Text(L("In one submenu named {app}")).tag(FinderPlacement.submenu)
                    Text(L("Extract Here and Compress directly, the rest in the submenu")).tag(FinderPlacement.mixed)
                    Text(L("All directly in the menu")).tag(FinderPlacement.direct)
                }
                Toggle(L("Icons next to the items"), isOn: $model.value.finderIcons)
                Toggle(L("Icon on the {app} submenu"), isOn: $model.value.finderMainIcon)
                Toggle(L("Presets in the menu"), isOn: $model.value.finderPresets)
                Toggle(L("One action only: archives are extracted, other items compressed"), isOn: $model.value.finderOneAction)
                if model.value.finderOneAction {
                    Picker(L("For archives:"), selection: $model.value.finderOneActionArchives) {
                        ForEach([FinderAction.extractSmart, .extractToFolder, .extractTo, .open, .test], id: \.self) { Text(FinderMenuBuilder.label($0)).tag($0) }
                    }
                    Picker(L("For other items:"), selection: $model.value.finderOneActionOthers) {
                        ForEach([FinderAction.compressZip, .compress7z, .compressDialog, .compressPassword], id: \.self) { Text(FinderMenuBuilder.label($0)).tag($0) }
                    }
                }
                Toggle(L("Show on external drives"), isOn: $model.value.finderOnExternalDrives)
                Toggle(L("Button in the Finder toolbar (customise the toolbar to add it)"), isOn: $model.value.finderToolbar)
                VStack(alignment: .leading, spacing: 4) {
                    Text(model.value.finderOnlyIn.isEmpty ? L("Shown in every folder.") : L("Shown only in these folders:"))
                    ForEach(model.value.finderOnlyIn, id: \.self) { f in
                        HStack {
                            Text(f).lineLimit(1).truncationMode(.middle)
                            Spacer()
                            Button(L("Remove")) { model.value.finderOnlyIn.removeAll { $0 == f } }
                        }
                    }
                    Button(L("Limit to a Folder…")) {
                        if let u = model.gateway.chooseFolder(message: L("Choose a folder where the Finder menu shows.")), !model.value.finderOnlyIn.contains(u.path) {
                            model.value.finderOnlyIn.append(u.path)
                        }
                    }
                }
                DisclosureGroup(L("Items to show")) {
                    ForEach(FinderMenuBuilder.offered, id: \.self) { a in Toggle(FinderMenuBuilder.label(a), isOn: hidden(a)) }
                }
            }
            Section(L("Services")) {
                Hint(L("In any app's Services menu, and in Finder under right-click › Quick Actions or Services: Compress with {app}, Extract Here, Extract To… and Open in {app}. Switch them on or off, or give them shortcuts, in System Settings › Keyboard › Keyboard Shortcuts › Services."))
                Button(L("Open Keyboard Shortcuts…")) {
                    if let u = URL(string: "x-apple.systempreferences:com.apple.Keyboard-Settings.extension") { model.gateway.open(u) }
                }
            }
            Section(L("Quick Look")) {
                Hint(L("Press Space on an archive in Finder to see what is inside."))
                Toggle(L("Show hidden items"), isOn: o.showHidden)
                Toggle(L("Folders before files"), isOn: o.foldersFirst)
                Toggle(L("Show the contents of packages (apps, bundles)"), isOn: o.packagesAsFolders)
                Stepper(value: o.fontSize, in: 9...36) { Text(L("Text size: %d pt", model.value.extensionOptions.fontSize)) }
                Toggle(L("Modified column"), isOn: o.showModified)
                Toggle(L("Packed column"), isOn: o.showPacked)
                Toggle(L("Ratio column"), isOn: o.showRatio)
                Toggle(L("Kind column"), isOn: o.showKind)
                Toggle(L("Show the pages of comic archives (cbz, cbr, cb7)"), isOn: o.comicPages)
            }
            Section(L("Spotlight")) {
                Toggle(L("Find archives by the names of the files inside them"), isOn: o.spotlightNames)
                Picker(L("Names per archive, at most:"), selection: o.spotlightLimit) {
                    ForEach([1_000, 10_000, 50_000, 200_000], id: \.self) { Text(verbatim: NumberFormatter.localizedString(from: NSNumber(value: $0), number: .decimal)).tag($0) }
                }
                .disabled(!model.value.extensionOptions.spotlightNames)
                Hint(L("Takes effect as Spotlight looks at each archive again, for example after it changes."))
            }
            Section(L("Open archives with {app}")) {
                ForEach(types.rows) { r in
                    Toggle(isOn: Binding(get: { types.isOurs(r) }, set: { types.set([r.id], ours: $0) })) {
                        HStack {
                            Text(r.type.name)
                            Text(r.type.extensions.map { "." + $0 }.joined(separator: " ")).foregroundStyle(.secondary)
                            Spacer()
                            Text(types.appName(r)).foregroundStyle(.secondary)
                        }
                    }
                }
                HStack {
                    Button(L("Select All")) { types.selectAll() }
                    Button(L("Essentials Only")) { types.essentialsOnly() }
                    Button(L("Give All Back")) { types.deselectAll() }
                        .help(L("Gives every type back to the app that opened it before {app}. Do this before deleting {app}."))
                }
                if let m = types.message { Text(m).font(.caption).foregroundStyle(.orange) }
                Hint(L("Unticking gives the type back to the app that had it before. You can also use Get Info in Finder: choose an app under Open With, then Change All."))
            }
            Section(L("If something doesn't show")) {
                DisclosureGroup(L("The Finder menu is missing")) {
                    Text(L("Turn on the Finder extension with Extension Settings… above (System Settings › General › Login Items & Extensions › Finder). {app} must be in Applications and opened once from there: macOS doesn't load extensions of apps run from Downloads or a disk image. In iCloud Drive folders, use the toolbar button instead."))
                        .font(.caption)
                }
                DisclosureGroup(L("Services are missing")) {
                    Text(L("Services appear after {app} has been opened once from Applications. Some must be ticked in System Settings › Keyboard › Keyboard Shortcuts › Services; logging out and in again makes macOS look for new ones."))
                        .font(.caption)
                }
                DisclosureGroup(L("Archives still open in another app")) {
                    Text(L("Tick the types above. If macOS refuses, select an archive in Finder, choose File › Get Info, pick {app} under Open With and click Change All."))
                        .font(.caption)
                }
                DisclosureGroup(L("The browser opens downloaded archives by itself")) {
                    Text(L("Safari opens “safe” files after downloading, which unpacks ZIP archives with Archive Utility. Turn this off in Safari › Settings › General › Open “safe” files after downloading."))
                        .font(.caption)
                }
            }
        }
        .onAppear {
            extensionOn = model.gateway.finderExtensionEnabled()
            types.refresh()
        }
        // Coming back from System Settings or Finder's Get Info: read both again (desk test: "off" stayed after
        // the Finder menu was turned on).
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            extensionOn = model.gateway.finderExtensionEnabled()
            types.refresh()
        }
    }
}
