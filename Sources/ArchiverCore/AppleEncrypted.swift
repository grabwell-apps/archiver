import AppleArchive
import Foundation
import System

/// Apple Encrypted Archive (.aea) with a password, through macOS's own AppleArchive library, so the password stays
/// in memory: the `aea` tool only takes one as a file or a command-line argument (G-A5.26).
enum AppleEncrypted {
    /// Encrypts the plain Apple Archive at `plain` into `out` (password mode, scrypt, AES-CTR with HMAC).
    static func encrypt(_ plain: URL, to out: URL, password: String) throws {
        let ctx = ArchiveEncryptionContext(profile: .hkdf_sha256_aesctr_hmac__scrypt__none, compressionAlgorithm: .none)
        do { try ctx.setPassword(password) } catch {
            throw ArchiveError.other(L("macOS refused this password for an .aea archive; try a longer one."))
        }
        guard let input = ArchiveByteStream.fileStream(path: FilePath(plain.path), mode: .readOnly, options: [],
                                                       permissions: FilePermissions(rawValue: 0o644)) else {
            throw ArchiveError.fromErrno(errno, path: plain.path, writing: false)
        }
        defer { try? input.close() }
        guard let file = ArchiveByteStream.fileStream(path: FilePath(out.path), mode: .writeOnly, options: [.create, .truncate],
                                                      permissions: FilePermissions(rawValue: 0o644)) else {
            throw ArchiveError.fromErrno(errno, path: out.path, writing: true)
        }
        defer { try? file.close() }
        guard let enc = ArchiveByteStream.encryptionStream(writingTo: file, encryptionContext: ctx) else {
            throw ArchiveError.cannotWrite(path: out.path, reason: L("The archive couldn't be encrypted."))
        }
        do {
            _ = try ArchiveByteStream.process(readingFrom: input, writingTo: enc)
            try enc.close()
        } catch {
            try? enc.close()
            throw ArchiveError.cannotWrite(path: out.path, reason: L("The archive couldn't be encrypted."))
        }
    }

    /// Decrypts `archive` into the plain Apple Archive `out`. A wrong password throws `.wrongPassword`.
    static func decrypt(_ archive: URL, to out: URL, password: String) throws {
        let name = archive.lastPathComponent
        guard let file = ArchiveByteStream.fileStream(path: FilePath(archive.path), mode: .readOnly, options: [],
                                                      permissions: FilePermissions(rawValue: 0o644)) else {
            throw ArchiveError.fromErrno(errno, path: archive.path, writing: false)
        }
        defer { try? file.close() }
        guard let ctx = ArchiveEncryptionContext(from: file) else { throw ArchiveError.damaged(name: name, detail: L("It isn't a readable Apple Encrypted Archive.")) }
        do { try ctx.setPassword(password) } catch { throw ArchiveError.wrongPassword(name: name) }
        guard let dec = ArchiveByteStream.decryptionStream(readingFrom: file, encryptionContext: ctx) else {
            throw ArchiveError.wrongPassword(name: name)
        }
        defer { try? dec.close() }
        guard let output = ArchiveByteStream.fileStream(path: FilePath(out.path), mode: .writeOnly, options: [.create, .truncate],
                                                        permissions: FilePermissions(rawValue: 0o600)) else {
            throw ArchiveError.fromErrno(errno, path: out.path, writing: true)
        }
        defer { try? output.close() }
        do { _ = try ArchiveByteStream.process(readingFrom: dec, writingTo: output) } catch {
            throw ArchiveError.damaged(name: name, detail: L("It isn't a readable Apple Encrypted Archive."))
        }
    }
}
