import Foundation
import LocalAuthentication
import Security
import ArchiverCore

/// Passwords while the app runs (G-A5.11 – G-A5.16, G-A5.26): what was typed with "Use for other archives" (kept in
/// memory until the job queue empties), the saved passwords (in the Keychain, behind Touch ID or the login password),
/// and the prompt. Opening and creating stay apart: a password typed to open an archive never protects a new one.
final class PasswordKeeper {
    let gateway: SystemGateway
    let settings: () -> ArchiverCore.Settings
    let vault: PasswordVault
    private let session = SessionPasswords()
    private let lock = NSLock()
    /// Called when the prompt's Show password changed, to remember it (G-A5.18).
    var rememberShowOnOpen: (Bool) -> Void = { _ in }

    init(gateway: SystemGateway, store: SecretStore, settings: @escaping () -> ArchiverCore.Settings, forbidden: Bool = PasswordKeeper.policyForbidsSaving) {
        self.gateway = gateway
        self.settings = settings
        vault = PasswordVault(store: store)
        vault.forbidden = forbidden
    }

    /// G-A5.25: an administrator can forbid saved passwords with a configuration profile that sets
    /// `ForbidSavedPasswords` for the app's domain. Only a managed (forced) value counts.
    static var policyForbidsSaving: Bool {
        let d = UserDefaults.standard
        return d.objectIsForced(forKey: "ForbidSavedPasswords") && d.bool(forKey: "ForbidSavedPasswords")
    }

    private func locked<T>(_ f: () throws -> T) rethrows -> T { lock.lock(); defer { lock.unlock() }; return try f() }

    var canSave: Bool { !vault.forbidden }
    var keptForOpening: [String] { locked { session.forOpening } }

    /// Runs `attempt` with the given passwords. When the archive needs a password (or another one), it tries the
    /// kept passwords, then the saved ones as the setting allows, then asks until it works or the prompt is
    /// cancelled. Returns the result and the passwords that worked; nil when cancelled.
    func run<T>(_ url: URL, given: [String] = [], _ attempt: ([String]) throws -> T) throws -> (T, [String])? {
        do { return (try attempt(given), given) } catch let e as ArchiveError where e.isPasswordProblem {}
        var tried = Set(given)
        let kept = keptForOpening.filter { !tried.contains($0) }
        if !kept.isEmpty {
            do { return (try attempt(kept), kept) } catch let e as ArchiveError where e.isPasswordProblem {
                // A kept password that fails here is tried last from now on, and we ask.
                locked { kept.forEach(session.demote) }
                tried.formUnion(kept)
            }
        }
        let saved = savedCandidates(for: url).filter { !tried.contains($0) }
        if !saved.isEmpty {
            do { return (try attempt(saved), saved) } catch let e as ArchiveError where e.isPasswordProblem {}
        }
        var retry = !given.isEmpty
        let show = settings().showPasswordOnOpen
        while true {
            let q = PasswordQuestion(archiveName: url.lastPathComponent, retry: retry, quick: PasswordRules.canCheckQuickly(url),
                                     canSave: canSave, showPassword: show)
            guard let a = gateway.askPassword(q) else { return nil }
            if a.showPassword != show { rememberShowOnOpen(a.showPassword) }
            do {
                let r = try attempt([a.password])
                keep(a, archiveName: url.lastPathComponent)
                return (r, [a.password])
            } catch let e as ArchiveError where e.isPasswordProblem {
                retry = true
            }
        }
    }

    /// After a password worked: kept for other archives and/or saved, as ticked in the prompt.
    private func keep(_ a: PasswordAnswer, archiveName: String) {
        locked {
            if a.applyToAll { session.keepForOpening(a.password) }
            if a.save, vault.unlock() { try? vault.add(SavedPassword(label: archiveName, password: a.password)) }
        }
    }

    /// Saved passwords to try on `url` (G-A5.16). Unlocks (Touch ID) only when there is something saved.
    func savedCandidates(for url: URL) -> [String] {
        let rule = settings().trySavedPasswords
        guard rule != .never else { return [] }
        return locked {
            guard vault.mightHaveSaved else { return [] }
            // The rule says no for RAR: don't ask for Touch ID at all.
            if rule == .exceptRAR && PasswordVault.isRAR(url) { return [] }
            guard vault.unlock() else { return [] }
            return vault.candidates(for: url, rule: rule)
        }
    }

    /// The default saved password for new archives (G-A9.44); nil when none, or the setting is off.
    func defaultPassword() -> String? {
        guard settings().useDefaultPassword else { return nil }
        return locked {
            guard vault.mightHaveSaved, vault.unlock() else { return nil }
            return vault.defaultPassword
        }
    }

    /// The job queue emptied: typed passwords are dropped (G-A5.13, G-A5.26).
    func forgetSession() { locked { session.forget() } }

    func lockSaved() { locked { vault.lock() } }

    /// Called by a timer: locks after the idle minutes in Settings (G-A13.30).
    func lockIfIdle(now: Date = Date()) {
        let minutes = settings().passwordAutoLockMinutes
        locked {
            vault.autoLockAfter = TimeInterval(max(0, minutes) * 60)
            vault.lockIfIdle(now: now)
        }
    }

    /// Changes to the saved list from the Settings page, under the same lock as the jobs.
    func withVault<T>(_ f: (PasswordVault) throws -> T) rethrows -> T { try locked { try f(vault) } }
}

/// Saved passwords in the login Keychain as one item. Reading it first asks who you are (Touch ID or the login
/// password) through LocalAuthentication; writing, and telling whether anything is saved, don't.
final class KeychainSecretStore: SecretStore {
    private let service: String
    private let account = "saved-passwords"

    init(service: String = AppIdentity.bundleID + ".passwords") { self.service = service }

    private var query: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: account]
    }

    var hasSaved: Bool {
        var q = query
        q[kSecReturnAttributes as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        return SecItemCopyMatching(q as CFDictionary, nil) == errSecSuccess
    }

    func load() throws -> [SavedPassword] {
        try authenticate()
        var q = query
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: CFTypeRef?
        let status = SecItemCopyMatching(q as CFDictionary, &out)
        if status == errSecItemNotFound { return [] }
        guard status == errSecSuccess, let data = out as? Data else { throw Self.error(status) }
        guard let list = try? JSONDecoder().decode([SavedPassword].self, from: data) else {
            throw ArchiveError.other(L("The saved passwords can't be read; they may be damaged. Reset them in Settings."))
        }
        return list
    }

    func save(_ list: [SavedPassword]) throws {
        if list.isEmpty {
            let s = SecItemDelete(query as CFDictionary)
            guard s == errSecSuccess || s == errSecItemNotFound else { throw Self.error(s) }
            return
        }
        let data = try JSONEncoder().encode(list)
        let update = [kSecValueData as String: data]
        var s = SecItemUpdate(query as CFDictionary, update as CFDictionary)
        if s == errSecItemNotFound {
            var add = query
            add[kSecValueData as String] = data
            add[kSecAttrLabel as String] = L("{app} saved passwords")
            add[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlocked
            s = SecItemAdd(add as CFDictionary, nil)
        }
        guard s == errSecSuccess else { throw Self.error(s) }
    }

    /// Touch ID, or the login password when there is no Touch ID. Blocks the calling thread until answered.
    private func authenticate() throws {
        let ctx = LAContext()
        var err: NSError?
        guard ctx.canEvaluatePolicy(.deviceOwnerAuthentication, error: &err) else { return }   // no lock set on this Mac
        let done = DispatchSemaphore(value: 0)
        var ok = false
        ctx.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: L("unlock your saved passwords")) { success, _ in
            ok = success
            done.signal()
        }
        done.wait()
        if !ok { throw ArchiveError.cancelled }
    }

    private static func error(_ s: OSStatus) -> ArchiveError {
        ArchiveError.other((SecCopyErrorMessageString(s, nil) as String?) ?? L("Keychain error %d.", Int(s)))
    }
}
