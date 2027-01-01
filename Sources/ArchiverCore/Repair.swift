import Foundation
import zlib

/// Tools › Repair Archive… (G-A7.6): a damaged ZIP is scanned from its start for entries, without trusting its
/// index at the end. Every entry whose data checks out is copied byte for byte into a new ZIP next to it,
/// "name (repaired).zip", with a new index; what didn't check out is listed. The damaged archive is never changed.
///
/// Our own scanner rather than libarchive's streaming reader: after one bad checksum that reader loses the next
/// entry too, and it needs the password for encrypted entries, which are copied here as they are.
public struct RepairResult: Sendable {
    /// The repaired copy; nil after Test Only.
    public var output: URL?
    /// Entries found by scanning the file.
    public var found: Int
    /// Entries that checked out (and, after a repair, are in the copy).
    public var recovered: Int
    /// Items that couldn't be recovered, with why.
    public var lost: [(path: String, reason: String)]
    /// Kept without a check: encrypted entries (checked when opened with their password) and methods this app
    /// can't decompress on its own.
    public var unchecked: Int
    /// The index (central directory) at the end was missing or unreadable.
    public var indexMissing: Bool
    /// The names of the entries that checked out (or were kept unchecked), in file order.
    public var keptNames: [String] = []

    /// "Recovered n of m entries" and friends (G-A7.6).
    public var summary: String {
        if found == 0 || recovered == 0 { return L("Nothing could be recovered") }
        return output == nil ? L("%d of %d entries can be recovered", recovered, found) : L("Recovered %d of %d entries", recovered, found)
    }
}

public enum Repairer {
    /// A ZIP begins with a local header, or with the marker of a split set; anything else isn't one, whatever its
    /// name says.
    public static func looksLikeZip(_ url: URL) -> Bool {
        guard let h = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? h.close() }
        guard let d = try? h.read(upToCount: 4), d.count == 4 else { return false }
        let b = [UInt8](d)
        return b[0] == 0x50 && b[1] == 0x4B && ((b[2] == 3 && b[3] == 4) || (b[2] == 7 && b[3] == 8) || (b[2] == 0x30 && b[3] == 0x30))
    }

    static func indexMissing(_ url: URL) -> Bool {
        guard let (t, _, _) = ZipEnd.tail(url) else { return true }
        return ZipEnd.find(t) == nil
    }

    /// Test Only: scans the ZIP the way Repair would and says what a repair would keep, writing nothing.
    public static func scanZip(_ url: URL, cancel: CancelToken = CancelToken(), progress: (JobProgress) -> Void = { _ in }) throws -> RepairResult {
        try run(url, write: nil, cancel: cancel, progress: progress)
    }

    public static func repairZip(_ url: URL, staging: StagingRegistry, cancel: CancelToken = CancelToken(),
                                 progress: (JobProgress) -> Void = { _ in }) throws -> RepairResult {
        let folder = url.deletingLastPathComponent()
        let temp = folder.appendingPathComponent(StableIDs.stagingPrefix + UUID().uuidString + ".zip")
        staging.add(temp)
        defer { try? FileManager.default.removeItem(at: temp); staging.remove(temp) }
        var r = try run(url, write: temp, cancel: cancel, progress: progress)
        guard r.recovered > 0 else {
            throw ArchiveError.damaged(name: url.lastPathComponent, detail: L("nothing in it could be read back."))
        }
        let name = ArchiveNaming.unique(L("%@ (repaired)", ArchiveNaming.baseName(of: url)) + ".zip", in: folder)
        let out = folder.appendingPathComponent(name)
        do { try FileManager.default.moveItem(at: temp, to: out) } catch {
            throw ArchiveError.fromErrno(errno == 0 ? EIO : errno, path: out.path, writing: true)
        }
        r.output = out
        return r
    }

    // MARK: The scan

    /// One entry found in the file: its bytes from local header to the end of its data (and data descriptor), and
    /// what its index record needs.
    struct Found {
        var start: Int, end: Int
        var name: [UInt8]
        var versionNeeded: UInt16, flags: UInt16, method: UInt16, time: UInt16, date: UInt16
        var crc: UInt32, csize: UInt64, usize: UInt64
        /// Local extra fields worth repeating in the index: AES (0x9901) and the Unicode path (0x7075).
        var keptExtra: [UInt8]
    }

    private static func run(_ url: URL, write: URL?, cancel: CancelToken, progress: (JobProgress) -> Void) throws -> RepairResult {
        guard looksLikeZip(url) else { throw ArchiveError.notAnArchive(name: url.lastPathComponent) }
        let data: Data
        do { data = try Data(contentsOf: url, options: .alwaysMapped) } catch {
            throw ArchiveError.fromErrno(EIO, path: url.path, writing: false)
        }
        var kept: [Found] = []
        var lost: [(path: String, reason: String)] = []
        var unchecked = 0
        try data.withUnsafeBytes { (b: UnsafeRawBufferPointer) in
            var pos = 0
            while let at = nextLocalHeader(b, from: pos) {
                if cancel.isCancelled { throw ArchiveError.cancelled }
                progress(JobProgress(currentName: url.lastPathComponent, doneBytes: Int64(at), totalBytes: Int64(b.count), entries: kept.count, phase: .testing))
                switch examine(b, at) {
                case .notAHeader:
                    pos = at + 4
                case .entry(let f, let checked):
                    kept.append(f)
                    if !checked { unchecked += 1 }
                    pos = f.end
                case .damaged(let name, let why, let dataStart):
                    lost.append((path: name, reason: why))
                    pos = dataStart
                }
            }
        }
        if let write { try writeZip(kept, from: data, to: write, cancel: cancel) }
        return RepairResult(output: nil, found: kept.count + lost.count, recovered: kept.count, lost: lost, unchecked: unchecked,
                            indexMissing: indexMissing(url), keptNames: kept.map { String(decoding: $0.name, as: UTF8.self) })
    }

    private static func nextLocalHeader(_ b: UnsafeRawBufferPointer, from: Int) -> Int? {
        var i = from
        while i + 30 <= b.count {
            if b[i] == 0x50, b[i + 1] == 0x4B, b[i + 2] == 3, b[i + 3] == 4 { return i }
            i += 1
        }
        return nil
    }

    private enum Examined {
        case notAHeader
        case entry(Found, checked: Bool)
        case damaged(name: String, why: String, dataStart: Int)
    }

    private static func u16(_ b: UnsafeRawBufferPointer, _ i: Int) -> UInt16 { UInt16(b[i]) | UInt16(b[i + 1]) << 8 }
    private static func u32(_ b: UnsafeRawBufferPointer, _ i: Int) -> UInt32 { UInt32(u16(b, i)) | UInt32(u16(b, i + 2)) << 16 }
    private static func u64(_ b: UnsafeRawBufferPointer, _ i: Int) -> UInt64 { UInt64(u32(b, i)) | UInt64(u32(b, i + 4)) << 32 }

    private static func examine(_ b: UnsafeRawBufferPointer, _ at: Int) -> Examined {
        let flags = u16(b, at + 6), method = u16(b, at + 8)
        var crc = u32(b, at + 14)
        var csize = UInt64(u32(b, at + 18)), usize = UInt64(u32(b, at + 22))
        let nameLen = Int(u16(b, at + 26)), extraLen = Int(u16(b, at + 28))
        let dataStart = at + 30 + nameLen + extraLen
        guard nameLen > 0, dataStart <= b.count, u16(b, at + 4) < 100 else { return .notAHeader }
        let nameBytes = [UInt8](b[(at + 30)..<(at + 30 + nameLen)])
        let name = String(decoding: nameBytes, as: UTF8.self)
        // Extra fields: ZIP64 sizes, and the ones repeated in the index.
        var zip64 = false
        var keptExtra: [UInt8] = []
        var e = at + 30 + nameLen
        while e + 4 <= at + 30 + nameLen + extraLen {
            let id = u16(b, e), len = Int(u16(b, e + 2))
            guard e + 4 + len <= dataStart else { break }
            if id == 0x0001 {
                zip64 = true
                var p = e + 4
                if usize == 0xFFFF_FFFF, p + 8 <= e + 4 + len { usize = u64(b, p); p += 8 }
                if csize == 0xFFFF_FFFF, p + 8 <= e + 4 + len { csize = u64(b, p) }
            } else if id == 0x9901 || id == 0x7075 {
                keptExtra += [UInt8](b[e..<(e + 4 + len)])
            }
            e += 4 + len
        }
        let encrypted = flags & 1 != 0
        let usesDescriptor = flags & 8 != 0
        func damaged(_ why: String) -> Examined { .damaged(name: name, why: why, dataStart: dataStart) }

        var end: Int
        var checked = false
        if !usesDescriptor {
            guard dataStart + Int(clamping: csize) <= b.count else { return damaged(L("it ends too early (unexpected end of archive).")) }
            end = dataStart + Int(csize)
        } else if method == 8 && !encrypted {
            // Deflate shows where it ends; the data descriptor follows.
            switch inflateCheck(b, dataStart) {
            case .failed(let why): return damaged(why)
            case .ok(let used, let got, let count):
                guard let (dEnd, dCRC, dC, dU) = descriptor(b, dataStart + used, zip64: zip64) else {
                    return damaged(L("it ends too early (unexpected end of archive)."))
                }
                guard dCRC == got, dU == count, dC == UInt64(used) else { return damaged(L("its data is damaged (checksum error).")) }
                crc = dCRC; csize = dC; usize = dU; end = dEnd; checked = true
            }
        } else {
            // Stored or encrypted with a descriptor: the descriptor whose size matches marks the end.
            guard let (dEnd, dCRC, dC, dU) = findDescriptor(b, dataStart, zip64: zip64) else {
                return damaged(L("its end can't be found: the data is damaged or cut off."))
            }
            crc = dCRC; csize = dC; usize = dU; end = dEnd
        }
        let dataEnd = dataStart + Int(csize)
        if !checked && !encrypted {
            switch method {
            case 0:
                let c = crc32Of(b, dataStart, dataEnd)
                guard c == crc, UInt64(dataEnd - dataStart) == usize else { return damaged(L("its data is damaged (checksum error).")) }
                checked = true
            case 8:
                switch inflateCheck(b, dataStart, limit: dataEnd) {
                case .failed(let why): return damaged(why)
                case .ok(_, let got, let count):
                    guard got == crc, count == usize else { return damaged(L("its data is damaged (checksum error).")) }
                    checked = true
                }
            default: break
            }
        }
        let f = Found(start: at, end: end, name: nameBytes, versionNeeded: u16(b, at + 4), flags: flags, method: method,
                      time: u16(b, at + 10), date: u16(b, at + 12), crc: crc, csize: csize, usize: usize, keptExtra: keptExtra)
        return .entry(f, checked: checked)
    }

    private static func crc32Of(_ b: UnsafeRawBufferPointer, _ from: Int, _ to: Int) -> UInt32 {
        var c = zlib.crc32(0, nil, 0)
        var i = from
        while i < to {
            let n = min(1 << 20, to - i)
            c = zlib.crc32(c, b.baseAddress!.advanced(by: i).assumingMemoryBound(to: Bytef.self), uInt(n))
            i += n
        }
        return UInt32(c)
    }

    private enum Inflated { case ok(used: Int, crc: UInt32, count: UInt64), failed(String) }

    /// Inflates raw deflate data from `start` to its end marker (or `limit`), giving the bytes it used, the
    /// checksum and size of what came out.
    private static func inflateCheck(_ b: UnsafeRawBufferPointer, _ start: Int, limit: Int? = nil) -> Inflated {
        var z = z_stream()
        guard inflateInit2_(&z, -MAX_WBITS, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK else { return .failed(L("Out of memory.")) }
        defer { inflateEnd(&z) }
        let end = min(limit ?? b.count, b.count)
        let outSize = 1 << 18
        let out = UnsafeMutablePointer<Bytef>.allocate(capacity: outSize)
        defer { out.deallocate() }
        var c = zlib.crc32(0, nil, 0)
        var count: UInt64 = 0
        z.next_in = UnsafeMutablePointer(mutating: b.baseAddress!.advanced(by: start).assumingMemoryBound(to: Bytef.self))
        z.avail_in = uInt(min(end - start, Int(UInt32.max)))
        while true {
            z.next_out = out
            z.avail_out = uInt(outSize)
            let r = inflate(&z, Z_NO_FLUSH)
            let made = outSize - Int(z.avail_out)
            if made > 0 { c = zlib.crc32(c, out, uInt(made)); count += UInt64(made) }
            if r == Z_STREAM_END { return .ok(used: Int(z.total_in), crc: UInt32(c), count: count) }
            if r == Z_BUF_ERROR || (r == Z_OK && z.avail_in == 0 && made == 0) {
                return .failed(L("it ends too early (unexpected end of archive)."))
            }
            if r != Z_OK { return .failed(L("its data is damaged (checksum error).")) }
        }
    }

    /// A data descriptor at `at`: its end, checksum and sizes.
    private static func descriptor(_ b: UnsafeRawBufferPointer, _ at: Int, zip64: Bool) -> (Int, UInt32, UInt64, UInt64)? {
        var p = at
        if p + 4 <= b.count, b[p] == 0x50, b[p + 1] == 0x4B, b[p + 2] == 7, b[p + 3] == 8 { p += 4 }
        let w = zip64 ? 8 : 4
        guard p + 4 + 2 * w <= b.count else { return nil }
        let crc = u32(b, p)
        let c = zip64 ? u64(b, p + 4) : UInt64(u32(b, p + 4))
        let u = zip64 ? u64(b, p + 4 + w) : UInt64(u32(b, p + 4 + w))
        return (p + 4 + 2 * w, crc, c, u)
    }

    /// The first signed data descriptor after `start` whose compressed size is the distance from `start`.
    private static func findDescriptor(_ b: UnsafeRawBufferPointer, _ start: Int, zip64: Bool) -> (Int, UInt32, UInt64, UInt64)? {
        var i = start
        while i + 16 <= b.count {
            if b[i] == 0x50, b[i + 1] == 0x4B, b[i + 2] == 7, b[i + 3] == 8,
               let d = descriptor(b, i, zip64: zip64), d.2 == UInt64(i - start) {
                return d
            }
            i += 1
        }
        return nil
    }

    // MARK: Writing the copy

    private static func writeZip(_ entries: [Found], from data: Data, to url: URL, cancel: CancelToken) throws {
        guard FileManager.default.createFile(atPath: url.path, contents: nil),
              let h = try? FileHandle(forWritingTo: url) else { throw ArchiveError.fromErrno(errno, path: url.path, writing: true) }
        defer { try? h.close() }
        var offset: UInt64 = 0
        var central: [UInt8] = []
        func emit(_ d: Data) throws {
            do { try h.write(contentsOf: d) } catch { throw ArchiveError.fromErrno(errno == 0 ? EIO : errno, path: url.path, writing: true) }
            offset += UInt64(d.count)
        }
        for f in entries {
            if cancel.isCancelled { throw ArchiveError.cancelled }
            let local = offset
            var i = f.start
            while i < f.end { let n = min(1 << 22, f.end - i); try emit(data.subdata(in: i..<(i + n))); i += n }
            central += record(f, offset: local)
        }
        let cdOffset = offset
        try emit(Data(central))
        try emit(Data(endRecords(count: entries.count, cdOffset: cdOffset, cdSize: UInt64(central.count))))
    }

    /// The index record of one entry. Made on "Unix" so the files come out readable (0644, folders 0755).
    private static func record(_ f: Found, offset: UInt64) -> [UInt8] {
        var z64: [UInt8] = []
        func big(_ v: UInt64) -> Bool { v >= 0xFFFF_FFFF }
        if big(f.usize) { z64 += le(f.usize, 8) }
        if big(f.csize) { z64 += le(f.csize, 8) }
        if big(offset) { z64 += le(offset, 8) }
        var extra = f.keptExtra
        if !z64.isEmpty { extra = le(1, 2) + le(UInt64(z64.count), 2) + z64 + extra }
        let isDir = f.name.last == UInt8(ascii: "/")
        let mode: UInt64 = isDir ? 0o040755 : 0o100644
        var r = le(0x0201_4B50, 4)
        r += le(0x0314, 2)
        r += le(UInt64(z64.isEmpty ? f.versionNeeded : max(f.versionNeeded, 45)), 2)
        r += le(UInt64(f.flags), 2) + le(UInt64(f.method), 2) + le(UInt64(f.time), 2) + le(UInt64(f.date), 2)
        r += le(UInt64(f.crc), 4)
        r += le(big(f.csize) ? 0xFFFF_FFFF : f.csize, 4) + le(big(f.usize) ? 0xFFFF_FFFF : f.usize, 4)
        r += le(UInt64(f.name.count), 2) + le(UInt64(extra.count), 2) + le(0, 2) + le(0, 2) + le(0, 2)
        r += le((mode << 16) | (isDir ? 0x10 : 0), 4)
        r += le(big(offset) ? 0xFFFF_FFFF : offset, 4)
        return r + f.name + extra
    }

    private static func endRecords(count: Int, cdOffset: UInt64, cdSize: UInt64) -> [UInt8] {
        var r: [UInt8] = []
        let needs64 = count >= 0xFFFF || cdOffset >= 0xFFFF_FFFF || cdSize >= 0xFFFF_FFFF
        if needs64 {
            let at = cdOffset + cdSize
            r += le(0x0606_4B50, 4) + le(44, 8) + le(45, 2) + le(45, 2) + le(0, 4) + le(0, 4)
            r += le(UInt64(count), 8) + le(UInt64(count), 8) + le(cdSize, 8) + le(cdOffset, 8)
            r += le(0x0706_4B50, 4) + le(0, 4) + le(at, 8) + le(1, 4)
        }
        r += le(0x0605_4B50, 4) + le(0, 2) + le(0, 2)
        r += le(needs64 ? 0xFFFF : UInt64(count), 2) + le(needs64 ? 0xFFFF : UInt64(count), 2)
        r += le(needs64 ? 0xFFFF_FFFF : cdSize, 4) + le(needs64 ? 0xFFFF_FFFF : cdOffset, 4) + le(0, 2)
        return r
    }

    private static func le(_ v: UInt64, _ n: Int) -> [UInt8] { (0..<n).map { UInt8(truncatingIfNeeded: v >> (8 * UInt64($0))) } }
}
