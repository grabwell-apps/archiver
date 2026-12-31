import Foundation
import CLibArchive

/// Writes small archives with exactly the entries given, names unchecked: the unit tests and the app's self-test use
/// it to make hostile samples (G-A2.46 "a set of hostile sample archives"). Never used on user data.
public enum TestArchives {
    public enum Entry {
        case file(String, Data)
        /// A file with exact permission bits (e.g. 0o4755 for setuid).
        case fileMode(String, Data, mode: Int)
        case dir(String)
        /// A file whose name is stored as these exact bytes (no UTF-8 flag in ZIP).
        case rawName(Data, Data)
        case symlink(String, target: String)
        case hardlink(String, target: String)
    }

    public enum Kind { case tar, zip, sevenZip, tarGz }

    public static func write(_ entries: [Entry], kind: Kind = .tar, to url: URL, password: String? = nil) throws {
        // Raw names stand for archives made by old tools: written under the C locale, so a ZIP gets no UTF-8 flag.
        let c = newlocale(LC_CTYPE_MASK, "C", nil)
        let previous = uselocale(c)
        defer { uselocale(previous); freelocale(c) }
        guard let w = archive_write_new() else { throw ArchiveError.other("archive_write_new") }
        defer { archive_write_free(w) }
        switch kind {
        case .tar: archive_write_set_format_pax_restricted(w)
        case .tarGz: archive_write_set_format_pax_restricted(w); archive_write_add_filter_gzip(w)
        case .zip:
            archive_write_set_format_zip(w)
            if let password { archive_write_set_options(w, "zip:encryption=aes256"); archive_write_set_passphrase(w, password) }
        case .sevenZip: archive_write_set_format_7zip(w)
        }
        guard archive_write_open_filename(w, url.path) == ARCHIVE_OK else {
            throw ArchiveError.other(laError(w))
        }
        for item in entries {
            guard let e = archive_entry_new() else { continue }
            defer { archive_entry_free(e) }
            archive_entry_set_mtime(e, 1_700_000_000, 0)
            var data = Data()
            switch item {
            case .file(let p, let d):
                archive_entry_copy_pathname(e, p); archive_entry_set_mode(e, mode_t(EntryMode.file | 0o644))
                archive_entry_set_size(e, Int64(d.count)); data = d
            case .fileMode(let p, let d, let m):
                archive_entry_copy_pathname(e, p); archive_entry_set_mode(e, mode_t(EntryMode.file | UInt32(m)))
                archive_entry_set_size(e, Int64(d.count)); data = d
            case .rawName(let n, let d):
                (n + Data([0])).withUnsafeBytes { archive_entry_copy_pathname(e, $0.bindMemory(to: CChar.self).baseAddress) }
                archive_entry_set_mode(e, mode_t(EntryMode.file | 0o644))
                archive_entry_set_size(e, Int64(d.count)); data = d
            case .dir(let p):
                archive_entry_copy_pathname(e, p); archive_entry_set_mode(e, mode_t(EntryMode.directory | 0o755))
            case .symlink(let p, let t):
                archive_entry_copy_pathname(e, p); archive_entry_set_mode(e, mode_t(EntryMode.symlink | 0o755))
                archive_entry_copy_symlink(e, t)
            case .hardlink(let p, let t):
                archive_entry_copy_pathname(e, p); archive_entry_set_mode(e, mode_t(EntryMode.file | 0o644))
                archive_entry_copy_hardlink(e, t); archive_entry_set_size(e, 0)
            }
            guard archive_write_header(w, e) >= ARCHIVE_WARN else {
                throw ArchiveError.other(laError(w))
            }
            if !data.isEmpty { _ = data.withUnsafeBytes { archive_write_data(w, $0.baseAddress, data.count) } }
        }
        archive_write_close(w)
    }
}
