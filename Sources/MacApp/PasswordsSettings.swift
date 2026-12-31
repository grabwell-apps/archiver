import SwiftUI
import ArchiverCore

/// The saved-passwords list as the Settings page shows it. Unlocking asks for Touch ID or the login password, so
/// it runs off the main thread; the list is only held while unlocked (G-A5.14, G-A5.15).
final class SavedPasswordsModel: ObservableObject {
    let keeper: PasswordKeeper
    let gateway: SystemGateway
    @Published private(set) var items: [SavedPassword] = []
    @Published private(set) var isLocked = true
    @Published private(set) var busy = false
    @Published var message = ""

    init(keeper: PasswordKeeper, gateway: SystemGateway) {
        self.keeper = keeper
        self.gateway = gateway
        refresh()
    }

    var forbidden: Bool { keeper.vault.forbidden }
    var hasSaved: Bool { keeper.withVault { $0.mightHaveSaved } }

    func refresh() {
        let (list, locked) = keeper.withVault { ($0.items, $0.isLocked) }
        items = list
        isLocked = locked
    }

    func unlock() {
        busy = true
        message = ""
        let keeper = self.keeper
        DispatchQueue.global(qos: .userInitiated).async {
            let ok = keeper.withVault { $0.unlock() }
            DispatchQueue.main.async {
                self.busy = false
                if !ok { self.message = L("The saved passwords stay locked.") }
                self.refresh()
            }
        }
    }

    func lock() { keeper.lockSaved(); refresh() }

    private func change(_ f: (PasswordVault) throws -> Void) {
        do { try keeper.withVault(f); message = "" } catch let e as ArchiveError { message = e.message } catch { message = error.localizedDescription }
        refresh()
    }

    func add(label: String, password: String) { change { try $0.add(SavedPassword(label: label, password: password)) } }
    func makeDefault(_ p: SavedPassword) { var q = p; q.isDefault = !p.isDefault; change { try $0.update(q) } }
    func askRename(_ p: SavedPassword) {
        guard let label = gateway.askText(title: L("Rename Saved Password"), text: L("A label to know it by:"), value: p.label),
              label != p.label else { return }
        var q = p; q.label = label
        change { try $0.update(q) }
    }
    func remove(_ p: SavedPassword) { change { try $0.remove(p.id) } }
    func move(_ p: SavedPassword, by delta: Int) {
        guard let i = items.firstIndex(of: p) else { return }
        change { try $0.move(from: i, to: i + delta) }
    }

    /// Reset (G-A5.15): erases every saved password after asking; works while locked.
    func eraseAll() {
        let q = Question(title: L("Erase all saved passwords?"),
                         text: L("They are removed from the Keychain. Archives they protect still need them, so keep a copy if you need one."),
                         buttons: [L("Erase All"), L("Cancel")], warning: true)
        guard gateway.ask(q) == 0 else { return }
        change { try $0.eraseAll() }
    }
}

struct PasswordsSettings: View {
    @ObservedObject var model: SettingsModel
    @ObservedObject var saved: SavedPasswordsModel
    @State private var newLabel = ""
    @State private var newPassword = ""
    @State private var showLengths = false

    var body: some View {
        Form {
            Section(L("Opening archives")) {
                Picker(L("Try saved passwords:"), selection: $model.value.trySavedPasswords) {
                    ForEach(TrySavedPasswords.allCases, id: \.self) { Text($0.label).tag($0) }
                }
                .disabled(saved.forbidden)
                Hint(L("Passwords typed with “Use for other archives” are kept in memory only, until the jobs finish."))
            }
            Section(L("Locking")) {
                Stepper(value: $model.value.passwordAutoLockMinutes, in: 0...240, step: 5) {
                    Text(model.value.passwordAutoLockMinutes == 0 ? L("Lock saved passwords only on sleep and quit")
                                                                 : L("Lock saved passwords after %d idle minutes", model.value.passwordAutoLockMinutes))
                }
                Toggle(L("Lock when the Mac sleeps or the screen locks"), isOn: $model.value.lockPasswordsOnSleep)
                Hint(L("Unlocking asks for Touch ID or your login password. Saved passwords are always locked when {app} quits."))
            }
            Section(L("New archives")) {
                Toggle(L("Fill in the default saved password when encrypting"), isOn: $model.value.useDefaultPassword)
                    .disabled(saved.forbidden)
            }
            Section(L("Saved passwords")) { list }
        }
    }

    @ViewBuilder private var list: some View {
        if saved.forbidden {
            Text(L("Your administrator has turned off saved passwords on this Mac.")).foregroundStyle(.secondary)
        } else if saved.isLocked {
            HStack {
                Label(saved.hasSaved ? L("Locked") : L("No saved passwords yet"), systemImage: "lock.fill")
                Spacer()
                Button(saved.hasSaved ? L("Unlock…") : L("Start…")) { saved.unlock() }.disabled(saved.busy)
                if saved.hasSaved { Button(L("Erase All…")) { saved.eraseAll() } }
            }
        } else {
            ForEach(saved.items) { p in
                HStack {
                    Text(p.label.isEmpty ? L("(no label)") : p.label).frame(maxWidth: 200, alignment: .leading).lineLimit(1)
                    Text(showLengths ? String(repeating: "•", count: p.password.count) : "••••••••")
                        .foregroundStyle(.secondary).lineLimit(1)
                    Spacer()
                    Button(p.isDefault ? L("Default") : L("Make Default")) { saved.makeDefault(p) }
                        .buttonStyle(.borderless).foregroundStyle(p.isDefault ? Color.accentColor : Color.secondary)
                    Button { saved.move(p, by: -1) } label: { Image(systemName: "chevron.up") }
                        .buttonStyle(.borderless).disabled(saved.items.first == p).help(L("Tried earlier"))
                    Button { saved.move(p, by: 1) } label: { Image(systemName: "chevron.down") }
                        .buttonStyle(.borderless).disabled(saved.items.last == p).help(L("Tried later"))
                    Button { saved.askRename(p) } label: { Image(systemName: "pencil") }
                        .buttonStyle(.borderless).help(L("Rename"))
                    Button { saved.remove(p) } label: { Image(systemName: "minus.circle") }
                        .buttonStyle(.borderless).help(L("Delete"))
                }
            }
            HStack {
                TextField(L("Label"), text: $newLabel).frame(maxWidth: 200)
                SecureField(L("Password"), text: $newPassword)
                Button(L("Add")) {
                    saved.add(label: newLabel, password: newPassword)
                    newLabel = ""; newPassword = ""
                }
                .disabled(newPassword.isEmpty)
            }
            HStack {
                Toggle(L("Show the real length"), isOn: $showLengths)
                Spacer()
                Button(L("Lock Now")) { saved.lock() }
                Button(L("Erase All…")) { saved.eraseAll() }
            }
        }
        if !saved.message.isEmpty { Text(saved.message).font(.caption).foregroundStyle(.orange) }
    }
}
