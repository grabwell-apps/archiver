import Foundation
import CLibArchive

// M8: split sets. Finding every part from any one of them (G-A2.37, G-A6.6), reporting missing parts
// (G-A6.7), reading them as one archive (G-A3.13), and writing ZIP and plain split sets (G-A6.1, G-A6.4). ZIP
// spanning follows the public ZIP layout (PKWARE APPNOTE, sections 4.3 and 8); everything here is our own code.

/// The parts of a split archive, in reading order.
public struct VolumeSet: Equatable, Sendable {
    public enum Kind: Equatable, Sendable {
        /// `name.001, name.002 …`: the bytes of one file cut in pieces (7-Zip's split, `split -d`, `.zip.001`).
        case numbered
        /// `name.z01, name.z02 … name.zip`: a spanned ZIP; the last part holds the directory.
        case zipSpanned
        /// `name.part1.rar …` or `name.rar, name.r00 …`.
        case rar
    }

    public let kind: Kind
    public let parts: [URL]
    /// The set's name without the part number ("x.7z" for x.7z.001).
    public let displayName: String

    /// "x.7z (3 parts)" (G-A3.13).
    public var title: String { parts.count == 1 ? displayName : L("%@ (%d parts)", displayName, parts.count) }
    public var first: URL { parts[0] }

    /// The set `url` belongs to; nil when it isn't one (only names and the archive's own marks are used, so a
    /// lone archive never makes us look for parts). Throws `.missingPart` when a part before the last one found is
    /// missing.
    public static func find(_ url: URL) throws -> VolumeSet? {
        let name = url.lastPathComponent
        let dir = url.deletingLastPathComponent()
        if let (stem, _, width) = match(name, #"^(.+)\.([0-9]{3,})$"#) {
            return try numbered(stem: stem, width: width, dir: dir, kind: .numbered, display: stem)
        }
        if let (stem, _, _) = match(name, #"^(.+)\.[zZ]([0-9]{2,})$"#) {
            return try zipSet(stem: stem, dir: dir, opened: name)
        }
        if name.lowercased().hasSuffix(".zip") {
            let stem = String(name.dropLast(4))
            guard let disks = ZipEnd.diskNumber(url), disks > 0 else { return nil }
            return try zipSet(stem: stem, dir: dir, opened: name, expected: disks)
        }
        if let (stem, number, width) = match(name, #"^(.+)\.part([0-9]+)\.rar$"#) {
            if number == 1 && !RARMark.isVolume(url) { return nil }
            return try rarNew(stem: stem, width: width, dir: dir)
        }
        if let (stem, _, _) = match(name, #"^(.+)\.[rsRS]([0-9]{2})$"#) {
            let first = dir.appendingPathComponent(stem + ".rar")
            guard FileManager.default.fileExists(atPath: first.path) else {
                throw ArchiveError.missingPart(name: stem + ".rar", part: stem + ".rar", first: true)
            }
            return try rarOld(first: first, stem: stem, dir: dir)
        }
        if name.lowercased().hasSuffix(".rar"), RARMark.isVolume(url), !name.lowercased().contains(".part") {
            return try rarOld(first: url, stem: String(name.dropLast(4)), dir: dir)
        }
        return nil
    }

    /// Every file on disk that belongs to `url`'s set, for moving the whole set to the Trash (G-A6.11); `[url]` for
    /// a single archive.
    public static func allParts(of url: URL) -> [URL] { ((try? find(url)) ?? nil)?.parts ?? [url] }

    /// Bytes of the whole set (of the file alone when it isn't one), for progress.
    public static func totalSize(of url: URL) -> Int64 {
        allParts(of: url).reduce(Int64(0)) { sum, u in
            sum + ((try? u.resourceValues(forKeys: [.fileSizeKey]).fileSize).map { Int64($0) } ?? 0)
        }
    }

    // MARK: Patterns

    /// (stem, number, digits) for a name matching `pattern` with groups (stem)(number).
    static func match(_ name: String, _ pattern: String) -> (String, Int, Int)? {
        guard let re = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]),
              let m = re.firstMatch(in: name, range: NSRange(name.startIndex..., in: name)), m.numberOfRanges >= 3,
              let s = Range(m.range(at: 1), in: name), let d = Range(m.range(at: 2), in: name),
              let n = Int(name[d]) else { return nil }
        return (String(name[s]), n, name[d].count)
    }

    private static func names(in dir: URL) -> Set<String> {
        Set((try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? [])
    }

    /// Highest number among names "stem.<digits>" (any width), for telling a gap from the end of the set.
    private static func highest(_ names: Set<String>, prefix: String, suffix: String = "") -> Int {
        var top = 0
        let lp = prefix.lowercased(), ls = suffix.lowercased()
        for n in names {
            let l = n.lowercased()
            guard l.hasPrefix(lp), l.hasSuffix(ls), l.count > lp.count + ls.count else { continue }
            let mid = l.dropFirst(lp.count).dropLast(ls.count)
            if mid.allSatisfy(\.isNumber), let v = Int(mid) { top = max(top, v) }
        }
        return top
    }

    public static func numberedName(_ stem: String, _ i: Int, width: Int) -> String {
        stem + "." + String(format: "%0\(width)d", i)
    }

    private static func numbered(stem: String, width: Int, dir: URL, kind: Kind, display: String) throws -> VolumeSet? {
        let all = names(in: dir)
        var parts: [URL] = []
        var i = 1
        while all.contains(numberedName(stem, i, width: width)) {
            parts.append(dir.appendingPathComponent(numberedName(stem, i, width: width)))
            i += 1
        }
        if parts.isEmpty {
            // "x.002" without "x.001" is a set missing its start; "report.2024" is just a name.
            guard width == 3 else { return nil }
            throw ArchiveError.missingPart(name: display, part: numberedName(stem, 1, width: width), first: true)
        }
        if highest(all, prefix: stem + ".") > parts.count {
            throw ArchiveError.missingPart(name: display, part: numberedName(stem, parts.count + 1, width: width), first: false)
        }
        return VolumeSet(kind: kind, parts: parts, displayName: display)
    }

    private static func zipSet(stem: String, dir: URL, opened: String, expected: Int? = nil) throws -> VolumeSet {
        let all = names(in: dir)
        let last = stem + ".zip"
        let display = last
        guard all.contains(last) || all.contains(stem + ".ZIP") else {
            throw ArchiveError.missingPart(name: display, part: last, first: false)
        }
        let lastURL = dir.appendingPathComponent(all.contains(last) ? last : stem + ".ZIP")
        let disks = expected ?? ZipEnd.diskNumber(lastURL) ?? 0
        var parts: [URL] = []
        for i in 1...max(1, disks) where disks > 0 {
            let n = stem + String(format: ".z%02d", i), up = stem + String(format: ".Z%02d", i)
            guard all.contains(n) || all.contains(up) else {
                throw ArchiveError.missingPart(name: display, part: n, first: i == 1)
            }
            parts.append(dir.appendingPathComponent(all.contains(n) ? n : up))
        }
        return VolumeSet(kind: .zipSpanned, parts: parts + [lastURL], displayName: display)
    }

    private static func rarNew(stem: String, width: Int, dir: URL) throws -> VolumeSet {
        let all = names(in: dir)
        func n(_ i: Int) -> String { stem + ".part" + String(format: "%0\(width)d", i) + ".rar" }
        var parts: [URL] = []
        var i = 1
        while all.contains(n(i)) { parts.append(dir.appendingPathComponent(n(i))); i += 1 }
        let display = stem + ".rar"
        if parts.isEmpty { throw ArchiveError.missingPart(name: display, part: n(1), first: true) }
        if highest(all, prefix: stem + ".part", suffix: ".rar") > parts.count {
            throw ArchiveError.missingPart(name: display, part: n(parts.count + 1), first: false)
        }
        return VolumeSet(kind: .rar, parts: parts, displayName: display)
    }

    /// Old style: name.rar, name.r00 … name.r99, then name.s00 … (each letter holds 100 parts).
    static func oldRARName(_ stem: String, _ k: Int) -> String {
        let letter = Character(UnicodeScalar(UInt8(ascii: "r") + UInt8(k / 100)))
        return stem + "." + String(letter) + String(format: "%02d", k % 100)
    }

    private static func rarOld(first: URL, stem: String, dir: URL) throws -> VolumeSet {
        let all = names(in: dir)
        var parts = [first]
        var k = 0
        while k < 900, all.contains(oldRARName(stem, k)) || all.contains(oldRARName(stem, k).uppercased()) {
            let n = all.contains(oldRARName(stem, k)) ? oldRARName(stem, k) : oldRARName(stem, k).uppercased()
            parts.append(dir.appendingPathComponent(n))
            k += 1
        }
        // A later part with a gap before it.
        if k < 899, all.contains(oldRARName(stem, k + 1)) || all.contains(oldRARName(stem, k + 2)) {
            throw ArchiveError.missingPart(name: first.lastPathComponent, part: oldRARName(stem, k), first: false)
        }
        return VolumeSet(kind: .rar, parts: parts, displayName: first.lastPathComponent)
    }
}

// MARK: The archive's own marks

/// The end record of a ZIP: which disk it is on (0 for a single-file ZIP).
enum ZipEnd {
    static func tail(_ url: URL) -> (bytes: [UInt8], start: Int64, size: Int64)? {
        guard let h = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? h.close() }
        guard let size = try? h.seekToEnd(), size >= 22 else { return nil }
        let start = Int64(size) - Int64(min(UInt64(65_557), size))
        try? h.seek(toOffset: UInt64(start))
        guard let d = try? h.readToEnd() else { return nil }
        return ([UInt8](d), start, Int64(size))
    }

    /// Index of the end record in `t`, searching backwards.
    static func find(_ t: [UInt8]) -> Int? {
        var i = t.count - 22
        while i >= 0 {
            if t[i] == 0x50, t[i + 1] == 0x4B, t[i + 2] == 5, t[i + 3] == 6 {
                let commentLen = Int(le16(t, i + 20))
                if i + 22 + commentLen <= t.count { return i }
            }
            i -= 1
        }
        return nil
    }

    /// The number of the disk holding the end record: parts before it are name.z01 … (0: not spanned).
    static func diskNumber(_ url: URL) -> Int? {
        guard let (t, _, _) = tail(url), let e = find(t) else { return nil }
        let d = Int(le16(t, e + 4))
        if d == 0xFFFF, e >= 20, t[e - 20] == 0x50, t[e - 19] == 0x4B, t[e - 18] == 6, t[e - 17] == 7 {
            return Int(le32(t, e - 20 + 16)) - 1   // the locator's total number of disks
        }
        return d
    }
}

/// Whether a RAR archive says it is a volume of a set (RAR 4 and RAR 5 main headers).
enum RARMark {
    static func isVolume(_ url: URL) -> Bool {
        guard let h = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? h.close() }
        let b = [UInt8]((try? h.read(upToCount: 64)) ?? Data())
        guard b.count >= 13, b[0] == 0x52, b[1] == 0x61, b[2] == 0x72, b[3] == 0x21, b[4] == 0x1A, b[5] == 0x07 else { return false }
        if b[6] == 0 {
            // RAR 4: block at 7: CRC(2) type(1) = 0x73 flags(2); 0x0001 = volume.
            return b[9] == 0x73 && (UInt16(b[10]) | UInt16(b[11]) << 8) & 1 != 0
        }
        guard b[6] == 1, b[7] == 0 else { return false }
        // RAR 5: CRC32(4), then variable-length numbers: header size, type (1 = main), flags, [extra], [data], archive flags.
        var p = 12
        func vint() -> UInt64? {
            var v: UInt64 = 0, shift: UInt64 = 0
            while p < b.count {
                let c = b[p]; p += 1
                v |= UInt64(c & 0x7F) << shift
                if c & 0x80 == 0 { return v }
                shift += 7
                if shift > 63 { return nil }
            }
            return nil
        }
        guard vint() != nil, vint() == 1, let flags = vint() else { return false }
        if flags & 1 != 0 { _ = vint() }
        if flags & 2 != 0 { _ = vint() }
        guard let archiveFlags = vint() else { return false }
        return archiveFlags & 1 != 0
    }
}

func put16(_ b: inout [UInt8], _ i: Int, _ v: UInt16) { b[i] = UInt8(v & 0xFF); b[i + 1] = UInt8(v >> 8) }
func put32(_ b: inout [UInt8], _ i: Int, _ v: UInt32) { put16(&b, i, UInt16(v & 0xFFFF)); put16(&b, i + 2, UInt16(v >> 16)) }
func put64(_ b: inout [UInt8], _ i: Int, _ v: UInt64) { put32(&b, i, UInt32(v & 0xFFFF_FFFF)); put32(&b, i + 4, UInt32(v >> 32)) }

// MARK: Reading a set as one file

/// Several files (or pieces of them, or bytes in memory) read as one, for libarchive. Reports the part being read
/// (G-A6.9).
final class VirtualFile {
    struct Segment {
        var start: Int64        // in the virtual file
        var length: Int64
        var fd: Int32           // -1: `data`
        var fileOffset: Int64
        var data: [UInt8] = []
        var part: Int
    }

    private(set) var segments: [Segment] = []
    private(set) var size: Int64 = 0
    private var fds: [Int32] = []
    var position: Int64 = 0
    private var buffer = [UInt8](repeating: 0, count: 1 << 17)
    private(set) var currentPart = 0
    let partCount: Int

    init(partCount: Int) { self.partCount = partCount }
    deinit { for fd in fds { Darwin.close(fd) } }

    func open(_ url: URL) throws -> Int32 {
        let fd = Darwin.open(url.path, O_RDONLY)
        guard fd >= 0 else { throw ArchiveError.fromErrno(errno, path: url.path, writing: false) }
        fds.append(fd)
        return fd
    }

    func add(fd: Int32, offset: Int64, length: Int64, part: Int) {
        guard length > 0 else { return }
        segments.append(Segment(start: size, length: length, fd: fd, fileOffset: offset, part: part))
        size += length
    }

    func add(bytes: [UInt8], part: Int) {
        guard !bytes.isEmpty else { return }
        segments.append(Segment(start: size, length: Int64(bytes.count), fd: -1, fileOffset: 0, data: bytes, part: part))
        size += Int64(bytes.count)
    }

    private func segment(at pos: Int64) -> Int? {
        var lo = 0, hi = segments.count - 1
        while lo <= hi {
            let mid = (lo + hi) / 2
            let s = segments[mid]
            if pos < s.start { hi = mid - 1 } else if pos >= s.start + s.length { lo = mid + 1 } else { return mid }
        }
        return nil
    }

    /// Reads up to `count` bytes at `pos` into `out`; returns the number read (0 at the end, -1 on error).
    func read(at pos: Int64, into out: UnsafeMutableRawPointer, count: Int) -> Int {
        guard let i = segment(at: pos) else { return 0 }
        let s = segments[i]
        currentPart = s.part
        let n = Int(min(Int64(count), s.start + s.length - pos))
        if s.fd < 0 {
            s.data.withUnsafeBytes { src in out.copyMemory(from: src.baseAddress! + Int(pos - s.start), byteCount: n) }
            return n
        }
        let r = pread(s.fd, out, n, off_t(s.fileOffset + (pos - s.start)))
        return r < 0 ? -1 : r
    }

    /// Reads exactly `count` bytes at `pos` (across segments).
    func bytes(at pos: Int64, count: Int) throws -> [UInt8] {
        var out = [UInt8](repeating: 0, count: count)
        var done = 0
        while done < count {
            let r = out.withUnsafeMutableBytes { read(at: pos + Int64(done), into: $0.baseAddress! + done, count: count - done) }
            guard r > 0 else { throw ArchiveError.damaged(name: "", detail: L("unexpected end of the archive.")) }
            done += r
        }
        return out
    }

    // libarchive callbacks.
    fileprivate func nextBlock(_ out: UnsafeMutablePointer<UnsafeRawPointer?>) -> Int {
        let r = buffer.withUnsafeMutableBytes { read(at: position, into: $0.baseAddress!, count: $0.count) }
        if r > 0 { position += Int64(r) }
        buffer.withUnsafeBytes { out.pointee = $0.baseAddress }
        return r
    }

    /// Hands the set to libarchive as its input.
    func attach(_ a: OpaquePointer) -> Int32 {
        archive_read_set_callback_data(a, Unmanaged.passUnretained(self).toOpaque())
        archive_read_set_read_callback(a) { _, ctx, out in
            guard let ctx, let out else { return -1 }
            return Unmanaged<VirtualFile>.fromOpaque(ctx).takeUnretainedValue().nextBlock(out)
        }
        archive_read_set_skip_callback(a) { _, ctx, request in
            guard let ctx else { return 0 }
            let v = Unmanaged<VirtualFile>.fromOpaque(ctx).takeUnretainedValue()
            let n = max(0, min(request, v.size - v.position))
            v.position += n
            return n
        }
        archive_read_set_seek_callback(a) { _, ctx, offset, whence in
            guard let ctx else { return -1 }
            let v = Unmanaged<VirtualFile>.fromOpaque(ctx).takeUnretainedValue()
            let base: Int64
            switch whence {
            case SEEK_SET: base = 0
            case SEEK_CUR: base = v.position
            case SEEK_END: base = v.size
            default: return Int64(ARCHIVE_FATAL)
            }
            let p = base + offset
            guard p >= 0 else { return Int64(ARCHIVE_FATAL) }
            v.position = min(p, v.size)
            return v.position
        }
        return archive_read_open1(a)
    }

    /// A numbered set: the parts one after another.
    static func concatenated(_ set: VolumeSet) throws -> VirtualFile {
        let v = VirtualFile(partCount: set.parts.count)
        for (i, u) in set.parts.enumerated() {
            let fd = try v.open(u)
            var st = stat()
            guard fstat(fd, &st) == 0 else { throw ArchiveError.fromErrno(errno, path: u.path, writing: false) }
            v.add(fd: fd, offset: 0, length: Int64(st.st_size), part: i)
        }
        return v
    }

    /// A spanned ZIP as the single-file ZIP it stands for: the parts one after another, minus the marker at the
    /// start, with the directory's disk numbers and offsets turned into offsets in that one file.
    static func spannedZip(_ set: VolumeSet) throws -> VirtualFile {
        let name = set.displayName
        func damaged(_ why: String) -> ArchiveError { .damaged(name: name, detail: why) }
        // 1. The parts as they are, to read the directory through.
        let raw = VirtualFile(partCount: set.parts.count)
        var fileStart: [Int64] = []     // where each part's byte 0 lands in `raw`
        var fdsBySize: [(Int32, Int64, Int64)] = []
        for (i, u) in set.parts.enumerated() {
            let fd = try raw.open(u)
            var st = stat()
            guard fstat(fd, &st) == 0 else { throw ArchiveError.fromErrno(errno, path: u.path, writing: false) }
            var skip: Int64 = 0
            if i == 0 {
                var sig = [UInt8](repeating: 0, count: 4)
                if pread(fd, &sig, 4, 0) == 4, sig[0] == 0x50, sig[1] == 0x4B, (sig[2] == 7 && sig[3] == 8) || (sig[2] == 0x30 && sig[3] == 0x30) {
                    skip = 4
                }
            }
            fileStart.append(raw.size - skip)
            fdsBySize.append((fd, skip, Int64(st.st_size) - skip))
            raw.add(fd: fd, offset: skip, length: Int64(st.st_size) - skip, part: i)
        }
        func at(_ disk: Int, _ rel: Int64) throws -> Int64 {
            guard disk >= 0, disk < fileStart.count else { throw damaged(L("its directory points to a part that isn't in the set.")) }
            return fileStart[disk] + rel
        }
        // 2. The end record (and the ZIP64 records) in the last part.
        guard let (t, tStart, _) = ZipEnd.tail(set.parts[set.parts.count - 1]), let e = ZipEnd.find(t) else {
            throw damaged(L("the end of its directory can't be found."))
        }
        let last = set.parts.count - 1
        let commentLen = Int(le16(t, e + 20))
        let comment = Array(t[(e + 22)..<(e + 22 + commentLen)])
        var total = Int64(le16(t, e + 10))
        var cdSize = Int64(le32(t, e + 12))
        var cdOffset = Int64(le32(t, e + 16))
        var cdDisk = Int(le16(t, e + 6))
        var zip64 = false
        if e >= 20, t[e - 20] == 0x50, t[e - 19] == 0x4B, t[e - 18] == 6, t[e - 17] == 7 {
            let recDisk = Int(le32(t, e - 20 + 4)), recRel = Int64(le64(t, e - 20 + 8))
            let rec = try raw.bytes(at: try at(recDisk, recRel), count: 56)
            if rec[0] == 0x50, rec[1] == 0x4B, rec[2] == 6, rec[3] == 6 {
                zip64 = true
                cdDisk = Int(le32(rec, 20))
                total = Int64(le64(rec, 32))
                cdSize = Int64(le64(rec, 40))
                cdOffset = Int64(le64(rec, 48))
            }
        }
        _ = tStart
        guard cdSize >= 0, cdSize < 512 << 20 else { throw damaged(L("its directory is too large.")) }
        let cdStart = try at(cdDisk, cdOffset)
        // 3. The directory with offsets in the one file.
        var cd = try raw.bytes(at: cdStart, count: Int(cdSize))
        var p = 0, count: Int64 = 0
        var needs64 = zip64 || cdStart > 0xFFFF_FFFE
        while p + 46 <= cd.count, cd[p] == 0x50, cd[p + 1] == 0x4B, cd[p + 2] == 1, cd[p + 3] == 2 {
            let nameLen = Int(le16(cd, p + 28)), extraLen = Int(le16(cd, p + 30)), commLen = Int(le16(cd, p + 32))
            guard p + 46 + nameLen + extraLen + commLen <= cd.count else { throw damaged(L("its directory is cut short.")) }
            var disk = Int(le16(cd, p + 34)), rel = Int64(le32(cd, p + 42))
            var relAt: Int? = nil, diskAt: Int? = nil
            var x = p + 46 + nameLen
            let xEnd = x + extraLen
            while x + 4 <= xEnd {
                let id = le16(cd, x), len = Int(le16(cd, x + 2))
                guard x + 4 + len <= xEnd else { break }
                if id == 0x0001 {
                    var q = x + 4
                    if le32(cd, p + 24) == 0xFFFF_FFFF { q += 8 }
                    if le32(cd, p + 20) == 0xFFFF_FFFF { q += 8 }
                    if le32(cd, p + 42) == 0xFFFF_FFFF, q + 8 <= x + 4 + len { rel = Int64(le64(cd, q)); relAt = q; q += 8 }
                    if le16(cd, p + 34) == 0xFFFF, q + 4 <= x + 4 + len { disk = Int(le32(cd, q)); diskAt = q }
                }
                x += 4 + len
            }
            let real = try at(disk, rel)
            if let relAt { put64(&cd, relAt, UInt64(real)) }
            else if real <= 0xFFFF_FFFE { put32(&cd, p + 42, UInt32(real)) }
            else { throw ArchiveError.unsupported(name: name, detail: L("this split ZIP is larger than 4 GB without ZIP64 records.")) }
            if let diskAt { put32(&cd, diskAt, 0) } else { put16(&cd, p + 34, 0) }
            count += 1
            p = xEnd + commLen
        }
        if count != total && total != 0xFFFF { throw damaged(L("its directory lists %d items but holds %d.", Int(total), Int(count))) }
        // 4. One file: everything before the directory, then the patched directory and a new end record.
        let v = VirtualFile(partCount: set.parts.count)
        var copied: Int64 = 0
        for (i, (fd0, skip, length)) in fdsBySize.enumerated() {
            let fd = dup(fd0)
            guard fd >= 0 else { throw ArchiveError.fromErrno(errno, path: set.parts[i].path, writing: false) }
            v.fds.append(fd)
            let take = min(length, max(0, cdStart - copied))
            v.add(fd: fd, offset: skip, length: take, part: i)
            copied += length
        }
        needs64 = needs64 || count > 0xFFFE
        var tail = cd
        let cdNew = v.size
        if needs64 {
            var rec = [UInt8](repeating: 0, count: 56)
            put32(&rec, 0, 0x0606_4B50); put64(&rec, 4, 44); put16(&rec, 12, 45); put16(&rec, 14, 45)
            put64(&rec, 24, UInt64(count)); put64(&rec, 32, UInt64(count)); put64(&rec, 40, UInt64(cd.count)); put64(&rec, 48, UInt64(cdNew))
            var loc = [UInt8](repeating: 0, count: 20)
            put32(&loc, 0, 0x0706_4B50); put64(&loc, 8, UInt64(cdNew) + UInt64(cd.count)); put32(&loc, 16, 1)
            tail += rec + loc
        }
        var end = [UInt8](repeating: 0, count: 22)
        put32(&end, 0, 0x0605_4B50)
        put16(&end, 8, needs64 ? 0xFFFF : UInt16(count)); put16(&end, 10, needs64 ? 0xFFFF : UInt16(count))
        put32(&end, 12, needs64 && cd.count > 0xFFFF_FFFE ? 0xFFFF_FFFF : UInt32(cd.count))
        put32(&end, 16, needs64 ? 0xFFFF_FFFF : UInt32(cdNew))
        put16(&end, 20, UInt16(comment.count))
        tail += end + comment
        v.add(bytes: tail, part: last)
        return v
    }
}

// MARK: Writing sets

public enum Splitter {
    /// Cuts `file` into `stem.001, .002 …` of `size` bytes in `dir` (the last part is smaller). Returns the parts.
    public static func split(_ file: URL, size: Int64, into dir: URL, stem: String, width: Int = 3, cancel: CancelToken = CancelToken(),
                             progress: (Int64) -> Void = { _ in }) throws -> [URL] {
        guard size > 0 else { throw ArchiveError.other(L("The part size must be more than 0 bytes.")) }
        let src = Darwin.open(file.path, O_RDONLY)
        guard src >= 0 else { throw ArchiveError.fromErrno(errno, path: file.path, writing: false) }
        defer { Darwin.close(src) }
        var st = stat()
        fstat(src, &st)
        let total = Int64(st.st_size)
        let count = max(1, Int((total + size - 1) / size))
        var out: [URL] = []
        var buf = [UInt8](repeating: 0, count: 1 << 20)
        var done: Int64 = 0
        do {
            for i in 1...count {
                let u = dir.appendingPathComponent(VolumeSet.numberedName(stem, i, width: width))
                let dst = Darwin.open(u.path, O_WRONLY | O_CREAT | O_EXCL, 0o644)
                guard dst >= 0 else { throw ArchiveError.fromErrno(errno, path: u.path, writing: true) }
                out.append(u)
                defer { Darwin.close(dst) }
                var left = min(size, total - done)
                while left > 0 {
                    if cancel.isCancelled { throw ArchiveError.cancelled }
                    let r = buf.withUnsafeMutableBytes { pread(src, $0.baseAddress!, Int(min(Int64($0.count), left)), off_t(done)) }
                    guard r > 0 else { throw ArchiveError.fromErrno(r < 0 ? errno : EIO, path: file.path, writing: false) }
                    let w = buf.withUnsafeBytes { Darwin.write(dst, $0.baseAddress!, r) }
                    guard w == r else { throw ArchiveError.fromErrno(w < 0 ? errno : ENOSPC, path: u.path, writing: true) }
                    left -= Int64(r); done += Int64(r)
                    progress(done)
                }
            }
        } catch {
            for u in out { unlink(u.path) }
            throw error
        }
        return out
    }

    /// Joins the parts of a numbered set into `target` (G-A6.12 "Join").
    public static func join(_ parts: [URL], into target: URL, cancel: CancelToken = CancelToken(), progress: (Int64) -> Void = { _ in }) throws {
        let dst = Darwin.open(target.path, O_WRONLY | O_CREAT | O_EXCL, 0o644)
        guard dst >= 0 else { throw ArchiveError.fromErrno(errno, path: target.path, writing: true) }
        var ok = false
        defer { Darwin.close(dst); if !ok { unlink(target.path) } }
        var buf = [UInt8](repeating: 0, count: 1 << 20)
        var done: Int64 = 0
        for u in parts {
            let src = Darwin.open(u.path, O_RDONLY)
            guard src >= 0 else { throw ArchiveError.fromErrno(errno, path: u.path, writing: false) }
            defer { Darwin.close(src) }
            while true {
                if cancel.isCancelled { throw ArchiveError.cancelled }
                let r = buf.withUnsafeMutableBytes { Darwin.read(src, $0.baseAddress!, $0.count) }
                if r == 0 { break }
                guard r > 0 else { throw ArchiveError.fromErrno(errno, path: u.path, writing: false) }
                let w = buf.withUnsafeBytes { Darwin.write(dst, $0.baseAddress!, r) }
                guard w == r else { throw ArchiveError.fromErrno(w < 0 ? errno : ENOSPC, path: target.path, writing: true) }
                done += Int64(r)
                progress(done)
            }
        }
        ok = true
    }

    /// Turns a finished single-file ZIP into a spanned set: `stem.z01 … stem.zip` in `dir` (G-A6.4). No header or
    /// directory record is cut across two parts, so a part may end a little before `size`. Returns the parts, the
    /// `.zip` last; a ZIP that fits in one part is moved there as it is.
    public static func spanZip(_ zip: URL, size: Int64, into dir: URL, stem: String, cancel: CancelToken = CancelToken()) throws -> [URL] {
        let name = zip.lastPathComponent
        guard let (t, tStart, fileSize) = ZipEnd.tail(zip), let e = ZipEnd.find(t) else {
            throw ArchiveError.damaged(name: name, detail: L("the end of its directory can't be found."))
        }
        let lastURL = dir.appendingPathComponent(stem + ".zip")
        if fileSize <= size {
            guard rename(zip.path, lastURL.path) == 0 else { throw ArchiveError.fromErrno(errno, path: lastURL.path, writing: true) }
            return [lastURL]
        }
        let src = Darwin.open(zip.path, O_RDONLY)
        guard src >= 0 else { throw ArchiveError.fromErrno(errno, path: zip.path, writing: false) }
        defer { Darwin.close(src) }
        func read(_ at: Int64, _ n: Int) throws -> [UInt8] {
            var b = [UInt8](repeating: 0, count: n)
            guard pread(src, &b, n, off_t(at)) == n else { throw ArchiveError.damaged(name: name, detail: L("unexpected end of the archive.")) }
            return b
        }
        let eocdAt = tStart + Int64(e)
        var cdSize = Int64(le32(t, e + 12)), cdStart = Int64(le32(t, e + 16))
        var tailStart = eocdAt
        var rec64At: Int64? = nil
        if e >= 20, t[e - 20] == 0x50, t[e - 19] == 0x4B, t[e - 18] == 6, t[e - 17] == 7 {
            let at = Int64(le64(t, e - 20 + 8))
            let r = try read(at, 56)
            if r[0] == 0x50, r[1] == 0x4B, r[2] == 6, r[3] == 6 {
                rec64At = at
                tailStart = at
                cdSize = Int64(le64(r, 40)); cdStart = Int64(le64(r, 48))
            }
        }
        // Pieces that must stay whole: each local header, each directory record, and the end records.
        var whole: [(Int64, Int64)] = []
        var cd = try read(cdStart, Int(cdSize))
        var recs: [(at: Int, lho: Int64, lhoAt: Int?, diskAt: Int?)] = []
        var p = 0
        while p + 46 <= cd.count, cd[p] == 0x50, cd[p + 1] == 0x4B, cd[p + 2] == 1, cd[p + 3] == 2 {
            let nameLen = Int(le16(cd, p + 28)), extraLen = Int(le16(cd, p + 30)), commLen = Int(le16(cd, p + 32))
            var lho = Int64(le32(cd, p + 42))
            var lhoAt: Int? = nil, diskAt: Int? = nil
            var x = p + 46 + nameLen
            let xEnd = x + extraLen
            while x + 4 <= xEnd {
                let id = le16(cd, x), len = Int(le16(cd, x + 2))
                guard x + 4 + len <= xEnd else { break }
                if id == 0x0001 {
                    var q = x + 4
                    if le32(cd, p + 24) == 0xFFFF_FFFF { q += 8 }
                    if le32(cd, p + 20) == 0xFFFF_FFFF { q += 8 }
                    if le32(cd, p + 42) == 0xFFFF_FFFF, q + 8 <= x + 4 + len { lho = Int64(le64(cd, q)); lhoAt = q; q += 8 }
                    if le16(cd, p + 34) == 0xFFFF, q + 4 <= x + 4 + len { diskAt = q }
                }
                x += 4 + len
            }
            let lh = try read(lho, 30)
            whole.append((lho, lho + 30 + Int64(le16(lh, 26)) + Int64(le16(lh, 28))))
            let recLen = 46 + nameLen + extraLen + commLen
            whole.append((cdStart + Int64(p), cdStart + Int64(p + recLen)))
            recs.append((p, lho, lhoAt, diskAt))
            p += recLen
        }
        whole.append((tailStart, fileSize))
        whole.sort { $0.0 < $1.0 }
        // Where each part starts, in the source. The first part also holds the 4-byte marker.
        var cuts: [Int64] = [0]
        var startOfPart: Int64 = 0
        var capacity = size - 4
        while startOfPart + capacity < fileSize {
            var cut = startOfPart + capacity
            if let w = whole.first(where: { $0.0 < cut && cut < $0.1 }) { cut = w.0 }
            guard cut > startOfPart else {
                throw ArchiveError.other(L("The part size is too small: one header doesn't fit in a part. Choose a larger size."))
            }
            cuts.append(cut)
            startOfPart = cut
            capacity = size
        }
        let n = cuts.count
        guard n <= 0xFFFE || rec64At != nil else { throw ArchiveError.other(L("A split ZIP can have at most 65,534 parts. Choose a larger size.")) }
        func disk(_ at: Int64) -> Int { (cuts.lastIndex { $0 <= at }) ?? 0 }
        func rel(_ at: Int64) -> Int64 { let d = disk(at); return at - cuts[d] + (d == 0 ? 4 : 0) }
        for r in recs {
            let d = disk(r.lho), o = rel(r.lho)
            if let a = r.lhoAt { put64(&cd, a, UInt64(o)) } else { put32(&cd, r.at + 42, UInt32(o)) }
            if let a = r.diskAt { put32(&cd, a, UInt32(d)) } else { put16(&cd, r.at + 34, UInt16(d)) }
        }
        var tail = try read(tailStart, Int(fileSize - tailStart))
        let lastDisk = n - 1, cdDisk = disk(cdStart)
        let inLast = recs.filter { disk(cdStart + Int64($0.at)) == lastDisk }.count
        let eo = Int(eocdAt - tailStart)
        put16(&tail, eo + 4, UInt16(min(lastDisk, 0xFFFF)))
        put16(&tail, eo + 6, UInt16(min(cdDisk, 0xFFFF)))
        if le16(tail, eo + 8) != 0xFFFF { put16(&tail, eo + 8, UInt16(inLast)) }
        if le32(tail, eo + 16) != 0xFFFF_FFFF { put32(&tail, eo + 16, UInt32(rel(cdStart))) }
        if let r64 = rec64At {
            let ro = Int(r64 - tailStart)
            put32(&tail, ro + 16, UInt32(lastDisk)); put32(&tail, ro + 20, UInt32(cdDisk))
            put64(&tail, ro + 24, UInt64(inLast)); put64(&tail, ro + 48, UInt64(rel(cdStart)))
            let lo = eo - 20
            put32(&tail, lo + 4, UInt32(lastDisk)); put64(&tail, lo + 8, UInt64(rel(r64))); put32(&tail, lo + 16, UInt32(n))
        }
        // Write the parts: bytes from the source, the directory and end records from the patched copies.
        var out: [URL] = []
        var buf = [UInt8](repeating: 0, count: 1 << 20)
        do {
            for i in 0..<n {
                let u = i == n - 1 ? lastURL : dir.appendingPathComponent(stem + String(format: ".z%02d", i + 1))
                let dst = Darwin.open(u.path, O_WRONLY | O_CREAT | O_EXCL, 0o644)
                guard dst >= 0 else { throw ArchiveError.fromErrno(errno, path: u.path, writing: true) }
                out.append(u)
                defer { Darwin.close(dst) }
                func emit(_ b: UnsafeRawBufferPointer) throws {
                    guard Darwin.write(dst, b.baseAddress!, b.count) == b.count else { throw ArchiveError.fromErrno(errno == 0 ? ENOSPC : errno, path: u.path, writing: true) }
                }
                if i == 0 { try [UInt8]([0x50, 0x4B, 7, 8]).withUnsafeBytes(emit) }
                var at = cuts[i]
                let end = i + 1 < n ? cuts[i + 1] : fileSize
                while at < end {
                    if cancel.isCancelled { throw ArchiveError.cancelled }
                    if at >= tailStart {
                        try tail[Int(at - tailStart)..<Int(end - tailStart)].withUnsafeBytes(emit); at = end
                    } else if at >= cdStart && at < cdStart + cdSize {
                        let stop = min(end, cdStart + cdSize)
                        try cd[Int(at - cdStart)..<Int(stop - cdStart)].withUnsafeBytes(emit); at = stop
                    } else {
                        let stop = min(end, at < cdStart ? cdStart : tailStart)
                        let want = Int(min(Int64(buf.count), stop - at))
                        let r = buf.withUnsafeMutableBytes { pread(src, $0.baseAddress!, want, off_t(at)) }
                        guard r > 0 else { throw ArchiveError.fromErrno(r < 0 ? errno : EIO, path: zip.path, writing: false) }
                        try buf.withUnsafeBytes { try emit(UnsafeRawBufferPointer(rebasing: $0[0..<r])) }
                        at += Int64(r)
                    }
                }
            }
        } catch {
            for u in out { unlink(u.path) }
            throw error
        }
        unlink(zip.path)
        return out
    }
}

// MARK: Part sizes (G-A6.1 – G-A6.3)

public enum VolumeSize {
    /// Built-in sizes, as typed text and bytes. Media sizes are their real capacities.
    public static let presets: [(label: String, bytes: Int64)] = [
        (L("10 MB (email)"), 10_000_000),
        (L("25 MB (email)"), 25_000_000),
        (L("100 MB"), 100_000_000),
        (L("700 MB (CD)"), 734_003_200),
        (L("1 GB"), 1_000_000_000),
        (L("4 GB (largest file on a FAT32 drive)"), 4_294_967_295),
        (L("4.7 GB (DVD)"), 4_700_372_992),
        (L("8.5 GB (dual-layer DVD)"), 8_543_666_176),
        (L("25 GB (Blu-ray)"), 25_025_314_816),
    ]

    /// The smallest part that is accepted; under `askBelow` the window asks first.
    public static let minimum: Int64 = 1_024
    public static let askBelow: Int64 = 1_000_000

    /// "700M", "700 MB", "4.7 GB", "100k", "1,5 GB", "2 GiB", "123456" (bytes). KB/MB/GB/TB count in thousands, as
    /// Finder does; KiB/MiB/GiB in 1,024s. nil when it can't be read; 0 for empty ("don't split").
    public static func parse(_ text: String) -> Int64? {
        let t = text.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: ",", with: ".").lowercased()
        if t.isEmpty { return 0 }
        guard let re = try? NSRegularExpression(pattern: #"^([0-9]+(?:\.[0-9]+)?)\s*([kmgt]?)(i?)(b?)$"#),
              let m = re.firstMatch(in: t, range: NSRange(t.startIndex..., in: t)),
              let numR = Range(m.range(at: 1), in: t), let value = Double(t[numR]) else { return nil }
        let unit = Range(m.range(at: 2), in: t).map { String(t[$0]) } ?? ""
        let binary = Range(m.range(at: 3), in: t).map { !t[$0].isEmpty } ?? false
        if binary && unit.isEmpty { return nil }
        let base: Double = binary ? 1024 : 1000
        let power: Double
        switch unit {
        case "k": power = 1
        case "m": power = 2
        case "g": power = 3
        case "t": power = 4
        default: power = 0
        }
        let bytes = value * pow(base, power)
        guard bytes.isFinite, bytes < 9e18 else { return nil }
        return Int64(bytes.rounded())
    }

    /// "1.5 GB" for showing a size the way it would be typed.
    public static func text(_ bytes: Int64) -> String {
        if let p = presets.first(where: { $0.bytes == bytes }) { return p.label }
        return ByteFormat.string(bytes)
    }

    /// About how many parts `total` bytes make.
    public static func partCount(total: Int64, size: Int64) -> Int {
        size > 0 ? max(1, Int((total + size - 1) / size)) : 1
    }
}
