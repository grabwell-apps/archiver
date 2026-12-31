import Foundation
import Security

// M7: everything about passwords that can be tested without a screen: ZIP encryption methods, strength and rules,
// the generator, how a wrong password is worded, and the saved-passwords list with its lock. The secrets themselves
// are kept by a `SecretStore`: the Keychain in the app, memory in tests. Passwords are never written to settings,
// logs, presets or process arguments (G-A5.26).

/// How a ZIP is encrypted (G-A5.2). AES-192 isn't offered: libarchive doesn't write it and AES-256 is stronger.
public enum ZipEncryption: String, Codable, CaseIterable, Sendable {
    case aes256, aes128, zipCrypto

    public var label: String {
        switch self {
        case .aes256: return L("AES-256 (recommended)")
        case .aes128: return L("AES-128")
        case .zipCrypto: return L("ZipCrypto (weak; opens everywhere)")
        }
    }

    /// libarchive's name for it.
    var libarchiveName: String {
        switch self {
        case .aes256: return "aes256"
        case .aes128: return "aes128"
        case .zipCrypto: return "zipcrypt"
        }
    }

    /// One line on what opens it (G-A5.3).
    public var compatibilityNote: String {
        switch self {
        case .aes256, .aes128:
            return L("AES ZIPs open in most archivers but not in Finder's Archive Utility or Windows' built-in ZIP folders.")
        case .zipCrypto:
            return L("ZipCrypto opens everywhere but is easy to break. Use it only when the other side can't open AES.")
        }
    }
}

public enum PasswordStrength: Int, Comparable, Sendable, CaseIterable {
    case veryWeak, weak, good, strong

    public var label: String {
        switch self {
        case .veryWeak: return L("Very weak")
        case .weak: return L("Weak")
        case .good: return L("Good")
        case .strong: return L("Strong")
        }
    }

    public static func < (a: Self, b: Self) -> Bool { a.rawValue < b.rawValue }
}

public enum PasswordRules {
    /// A rough strength from length and the kinds of characters used (G-A5.8). Repeated or sequential characters
    /// and very common passwords count as very weak.
    public static func strength(_ p: String) -> PasswordStrength {
        if p.isEmpty { return .veryWeak }
        let lower = p.lowercased()
        let common: Set<String> = ["password", "123456", "12345678", "qwerty", "letmein", "111111", "abc123", "iloveyou",
                                   "admin", "welcome", "monkey", "dragon", "passw0rd", "123456789", "000000"]
        if common.contains(lower) || Set(p).count <= 2 { return .veryWeak }
        var kinds = 0
        if p.rangeOfCharacter(from: .lowercaseLetters) != nil { kinds += 1 }
        if p.rangeOfCharacter(from: .uppercaseLetters) != nil { kinds += 1 }
        if p.rangeOfCharacter(from: .decimalDigits) != nil { kinds += 1 }
        if p.rangeOfCharacter(from: CharacterSet.alphanumerics.inverted) != nil { kinds += 1 }
        let n = p.count
        if n >= 16 || (n >= 12 && kinds >= 3) { return .strong }
        if n >= 10 || (n >= 8 && kinds >= 3) { return .good }
        if n >= 6 { return .weak }
        return .veryWeak
    }

    /// Warnings shown under the password field (G-A5.8, G-A5.10). None of them stops the archive being made.
    public static func warnings(_ p: String, format: CreateFormat, zipEncryption: ZipEncryption = .aes256) -> [String] {
        guard !p.isEmpty else { return [] }
        var out: [String] = []
        if p.utf8.count < format.minimumPasswordBytes {
            out.append(L("This format needs at least %d characters.", format.minimumPasswordBytes))
        } else if p.count < 8 { out.append(L("At least 8 characters are recommended.")) }
        if p.first == " " || p.last == " " { out.append(L("The password starts or ends with a space.")) }
        let ascii = p.unicodeScalars.allSatisfy { $0.isASCII && $0.value >= 0x20 && $0.value < 0x7F }
        if !ascii && format == .zip && zipEncryption == .zipCrypto {
            out.append(L("Letters outside A–Z may not work with ZipCrypto in other apps. Use AES, or plain letters and digits."))
        } else if !ascii && format == .zip {
            out.append(L("Some older apps can't open ZIPs whose password has letters outside A–Z."))
        }
        return out
    }

    /// A random password from the system's secure random source (G-A5.9). Letters and digits only leaves out
    /// symbols; look-alike characters (0/O, 1/l/I) are never used.
    public static func generate(length: Int = 20, lettersAndDigitsOnly: Bool = false) -> String {
        let letters = Array("abcdefghijkmnpqrstuvwxyzABCDEFGHJKLMNPQRSTUVWXYZ23456789")
        let symbols = Array("-_.!@#%+=?")
        let pool = lettersAndDigitsOnly ? letters : letters + symbols
        let n = min(64, max(4, length))
        var bytes = [UInt8](repeating: 0, count: n * 2)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        var out = ""
        var i = 0
        while out.count < n {
            if i >= bytes.count { _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes); i = 0 }
            let b = Int(bytes[i]); i += 1
            // Reject values that would make some characters more likely than others.
            if b >= 256 - 256 % pool.count { continue }
            out.append(pool[b % pool.count])
        }
        return out
    }

    /// Whether the format can tell a wrong password at once (ZIP, RAR5). 7z and RAR 3/4 can't: a wrong password
    /// looks like damage.
    public static func canCheckQuickly(_ url: URL) -> Bool {
        let lower = url.lastPathComponent.lowercased()
        if lower.hasSuffix(".7z") || SevenZip.partNumber(url) != nil { return false }
        if lower.hasSuffix(".rar") {
            guard let h = try? FileHandle(forReadingFrom: url) else { return false }
            defer { try? h.close() }
            let b = [UInt8]((try? h.read(upToCount: 8)) ?? Data())
            return b.count == 8 && b[6] == 1   // "Rar!\x1a\x07\x01\x00" is RAR5
        }
        return true
    }

    /// The second line of the prompt after a password didn't work.
    public static func retryText(archiveName: String, quick: Bool) -> String {
        quick ? L("The password for “%@” is wrong.", archiveName)
              : L("The password for “%@” didn't work, or the archive is damaged.", archiveName)
    }
}

// MARK: Saved passwords (G-A5.14 – G-A5.16, G-A13.30)

public struct SavedPassword: Codable, Equatable, Identifiable, Sendable {
    public var id: UUID
    public var label: String
    public var password: String
    /// Used by "Encrypt with the default password" (G-A9.44).
    public var isDefault: Bool

    public init(id: UUID = UUID(), label: String, password: String, isDefault: Bool = false) {
        self.id = id; self.label = label; self.password = password; self.isDefault = isDefault
    }
}

/// Where saved passwords live. The app's store is the Keychain, which asks for Touch ID or the login password when
/// it is read; tests use `MemorySecretStore`.
public protocol SecretStore: AnyObject {
    func load() throws -> [SavedPassword]
    func save(_ list: [SavedPassword]) throws
    /// Whether anything is saved, told without unlocking (so nobody is asked for Touch ID for nothing).
    var hasSaved: Bool { get }
}

public final class MemorySecretStore: SecretStore {
    public var list: [SavedPassword]
    public private(set) var loads = 0
    public init(_ list: [SavedPassword] = []) { self.list = list }
    public func load() throws -> [SavedPassword] { loads += 1; return list }
    public func save(_ list: [SavedPassword]) throws { self.list = list }
    public var hasSaved: Bool { !list.isEmpty }
}

/// When saved passwords are tried on an archive (G-A5.16).
public enum TrySavedPasswords: String, Codable, CaseIterable, Sendable {
    case never, exceptRAR, always
    public var label: String {
        switch self {
        case .never: return L("Never")
        case .exceptRAR: return L("Except for RAR archives (they are slow to try)")
        case .always: return L("Always")
        }
    }
}

/// The saved-passwords list while the app runs: locked until unlocked (Touch ID or the login password, asked by
/// the store), locked again after some idle minutes, on sleep and on quit.
public final class PasswordVault {
    let store: SecretStore
    public private(set) var items: [SavedPassword] = []
    public private(set) var isLocked = true
    public var autoLockAfter: TimeInterval = 5 * 60
    private var lastUse = Date.distantPast
    /// Set by an administrator: nothing may be saved (G-A5.25).
    public var forbidden = false

    public init(store: SecretStore) { self.store = store }

    /// Unlocks by reading the store (which is when the system asks who you are). False when that was refused.
    @discardableResult
    public func unlock(now: Date = Date()) -> Bool {
        if forbidden { return false }
        if !isLocked { lastUse = now; return true }
        guard let list = try? store.load() else { return false }
        items = list
        isLocked = false
        lastUse = now
        return true
    }

    public func lock() {
        items = []
        isLocked = true
    }

    /// Locks when unused for `autoLockAfter`. Called by a timer; returns whether it locked.
    @discardableResult
    public func lockIfIdle(now: Date = Date()) -> Bool {
        guard !isLocked, autoLockAfter > 0, now.timeIntervalSince(lastUse) >= autoLockAfter else { return false }
        lock()
        return true
    }

    private func changed(_ list: [SavedPassword], now: Date) throws {
        guard !isLocked, !forbidden else { throw ArchiveError.other(L("Saved passwords are locked.")) }
        try store.save(list)
        items = list
        lastUse = now
    }

    public func add(_ p: SavedPassword, now: Date = Date()) throws {
        guard !p.password.isEmpty else { return }
        var list = items
        if let i = list.firstIndex(where: { $0.password == p.password }) {
            if !p.label.isEmpty { list[i].label = p.label }
        } else {
            list.append(p)
        }
        if p.isDefault { for i in list.indices { list[i].isDefault = list[i].password == p.password } }
        try changed(list, now: now)
    }

    public func update(_ p: SavedPassword, now: Date = Date()) throws {
        var list = items
        guard let i = list.firstIndex(where: { $0.id == p.id }) else { return }
        list[i] = p
        if p.isDefault { for j in list.indices where j != i { list[j].isDefault = false } }
        try changed(list, now: now)
    }

    public func remove(_ id: UUID, now: Date = Date()) throws {
        try changed(items.filter { $0.id != id }, now: now)
    }

    public func move(from: Int, to: Int, now: Date = Date()) throws {
        var list = items
        guard list.indices.contains(from) else { return }
        let p = list.remove(at: from)
        list.insert(p, at: min(max(0, to), list.count))
        try changed(list, now: now)
    }

    /// A RAR archive or one of its old-style parts (.r00 …).
    public static func isRAR(_ url: URL) -> Bool {
        let n = url.lastPathComponent.lowercased()
        return n.hasSuffix(".rar") || n.range(of: #"\.r[0-9]{2}$"#, options: .regularExpression) != nil
    }

    public var defaultPassword: String? { items.first { $0.isDefault }?.password }

    /// Whether unlocking could give anything to try.
    public var mightHaveSaved: Bool { !forbidden && (isLocked ? store.hasSaved : !items.isEmpty) }

    /// Erases every saved password (Reset, G-A5.15). Works while locked.
    public func eraseAll() throws {
        try store.save([])
        items = []
    }

    /// The saved passwords to try on `url` by the rule, in list order; empty while locked.
    public func candidates(for url: URL, rule: TrySavedPasswords, now: Date = Date()) -> [String] {
        guard !isLocked, rule != .never else { return [] }
        if rule == .exceptRAR, Self.isRAR(url) { return [] }
        lastUse = now
        return items.map(\.password)
    }
}

/// Passwords typed while the app runs, kept only in memory. Opening and creating are kept apart, so a password
/// typed to open an archive never protects a new one.
public final class SessionPasswords {
    public private(set) var forOpening: [String] = []
    public var forCreating: String?
    public init() {}

    public func keepForOpening(_ p: String) {
        guard !p.isEmpty else { return }
        forOpening.removeAll { $0 == p }
        forOpening.insert(p, at: 0)
    }

    /// A kept password that failed on an archive is no longer tried first for others.
    public func demote(_ p: String) {
        guard let i = forOpening.firstIndex(of: p) else { return }
        forOpening.remove(at: i)
        forOpening.append(p)
    }

    public func forget() { forOpening = []; forCreating = nil }
}
