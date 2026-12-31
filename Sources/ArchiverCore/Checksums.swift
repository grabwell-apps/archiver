import CryptoKit
import Foundation
import zlib

/// Checksums of entries inside an archive, or of any file (G-A7.3). CRC-32 from zlib, MD5/SHA from CryptoKit,
/// CRC-64 (the ECMA-182 polynomial as xz and 7-Zip use it), XXH64, SHA3-256 (FIPS 202) and BLAKE2b-512 (RFC 7693)
/// written from their public definitions.
public enum ChecksumKind: String, Codable, CaseIterable, Sendable {
    case crc32, crc64, xxh64, md5, sha1, sha256, sha384, sha512, sha3_256, blake2b

    public var label: String {
        switch self {
        case .crc32: return "CRC-32"
        case .crc64: return "CRC-64"
        case .xxh64: return "XXH64"
        case .md5: return "MD5"
        case .sha1: return "SHA-1"
        case .sha256: return "SHA-256"
        case .sha384: return "SHA-384"
        case .sha512: return "SHA-512"
        case .sha3_256: return "SHA3-256"
        case .blake2b: return "BLAKE2b"
        }
    }

    /// The extension of a checksum file that tools such as `shasum -c` and `b2sum -c` read back.
    public var fileExtension: String {
        switch self {
        case .crc32: return "sfv"
        case .sha3_256: return "sha3"
        case .blake2b: return "b2"
        default: return rawValue
        }
    }

    /// Which kinds a typed or pasted value could be, by its length in hex digits.
    public static func matching(hexLength n: Int) -> [ChecksumKind] { allCases.filter { $0.hexLength == n } }
    public var hexLength: Int {
        switch self {
        case .crc32: return 8
        case .crc64, .xxh64: return 16
        case .md5: return 32
        case .sha1: return 40
        case .sha256, .sha3_256: return 64
        case .sha384: return 96
        case .sha512, .blake2b: return 128
        }
    }
}

/// One running checksum.
public final class ChecksumHasher {
    public let kind: ChecksumKind
    private var crc32v: uLong = 0
    private var crc64v: UInt64 = ~0
    private var xx = XXH64State()
    private var md5 = Insecure.MD5()
    private var sha1 = Insecure.SHA1()
    private var sha256 = SHA256()
    private var sha384 = SHA384()
    private var sha512 = SHA512()
    private var sha3 = SHA3State()
    private var b2 = BLAKE2bState()

    public init(_ kind: ChecksumKind) {
        self.kind = kind
        crc32v = zlib.crc32(0, nil, 0)
    }

    public func update(_ p: UnsafeRawBufferPointer) {
        guard p.count > 0 else { return }
        switch kind {
        case .crc32: crc32v = zlib.crc32(crc32v, p.baseAddress!.assumingMemoryBound(to: Bytef.self), uInt(p.count))
        case .crc64: crc64v = CRC64.update(crc64v, p)
        case .xxh64: xx.update(p)
        case .md5: md5.update(bufferPointer: p)
        case .sha1: sha1.update(bufferPointer: p)
        case .sha256: sha256.update(bufferPointer: p)
        case .sha384: sha384.update(bufferPointer: p)
        case .sha512: sha512.update(bufferPointer: p)
        case .sha3_256: sha3.update(p)
        case .blake2b: b2.update(p)
        }
    }

    public func finish() -> String {
        func hex<D: Sequence>(_ d: D) -> String where D.Element == UInt8 { d.map { String(format: "%02x", $0) }.joined() }
        switch kind {
        case .crc32: return String(format: "%08x", UInt32(crc32v))
        case .crc64: return String(format: "%016llx", ~crc64v)
        case .xxh64: return String(format: "%016llx", xx.digest())
        case .md5: return hex(md5.finalize())
        case .sha1: return hex(sha1.finalize())
        case .sha256: return hex(sha256.finalize())
        case .sha384: return hex(sha384.finalize())
        case .sha512: return hex(sha512.finalize())
        case .sha3_256: return hex(sha3.finish())
        case .blake2b: return hex(b2.finish())
        }
    }
}

enum CRC64 {
    static let table: [UInt64] = (0..<256).map { i -> UInt64 in
        var c = UInt64(i)
        for _ in 0..<8 { c = c & 1 != 0 ? (c >> 1) ^ 0xC96C_5795_D787_0F42 : c >> 1 }
        return c
    }
    static func update(_ crc: UInt64, _ p: UnsafeRawBufferPointer) -> UInt64 {
        var c = crc
        for b in p { c = table[Int((c ^ UInt64(b)) & 0xFF)] ^ (c >> 8) }
        return c
    }
}

/// XXH64 with seed 0.
struct XXH64State {
    static let p1: UInt64 = 11400714785074694791, p2: UInt64 = 14029467366897019727, p3: UInt64 = 1609587929392839161
    static let p4: UInt64 = 9650029242287828579, p5: UInt64 = 2870177450012600261
    var v = (p1 &+ p2, p2, UInt64(0), UInt64(0) &- p1)
    var total: UInt64 = 0
    var buf = [UInt8]()

    static func rotl(_ x: UInt64, _ r: UInt64) -> UInt64 { (x << r) | (x >> (64 - r)) }
    static func round(_ acc: UInt64, _ input: UInt64) -> UInt64 { rotl(acc &+ input &* p2, 31) &* p1 }
    static func merge(_ acc: UInt64, _ val: UInt64) -> UInt64 { (acc ^ round(0, val)) &* p1 &+ p4 }
    static func read64(_ b: UnsafeRawBufferPointer, _ i: Int) -> UInt64 { b.loadUnaligned(fromByteOffset: i, as: UInt64.self).littleEndian }

    mutating func stripe(_ b: UnsafeRawBufferPointer, _ i: Int) {
        v.0 = Self.round(v.0, Self.read64(b, i)); v.1 = Self.round(v.1, Self.read64(b, i + 8))
        v.2 = Self.round(v.2, Self.read64(b, i + 16)); v.3 = Self.round(v.3, Self.read64(b, i + 24))
    }

    mutating func update(_ p: UnsafeRawBufferPointer) {
        total &+= UInt64(p.count)
        var i = 0
        if !buf.isEmpty {
            let take = min(32 - buf.count, p.count)
            buf += p[0..<take]; i = take
            if buf.count == 32 { let b = buf; b.withUnsafeBytes { stripe($0, 0) }; buf.removeAll(keepingCapacity: true) }
        }
        while i + 32 <= p.count { stripe(p, i); i += 32 }
        if i < p.count { buf += p[i..<p.count] }
    }

    func digest() -> UInt64 {
        var h: UInt64
        if total >= 32 {
            h = Self.rotl(v.0, 1) &+ Self.rotl(v.1, 7) &+ Self.rotl(v.2, 12) &+ Self.rotl(v.3, 18)
            h = Self.merge(h, v.0); h = Self.merge(h, v.1); h = Self.merge(h, v.2); h = Self.merge(h, v.3)
        } else {
            h = v.2 &+ Self.p5
        }
        h &+= total
        buf.withUnsafeBytes { b in
            var i = 0
            while i + 8 <= b.count { h ^= Self.round(0, Self.read64(b, i)); h = Self.rotl(h, 27) &* Self.p1 &+ Self.p4; i += 8 }
            if i + 4 <= b.count {
                h ^= UInt64(b.loadUnaligned(fromByteOffset: i, as: UInt32.self).littleEndian) &* Self.p1
                h = Self.rotl(h, 23) &* Self.p2 &+ Self.p3; i += 4
            }
            while i < b.count { h ^= UInt64(b[i]) &* Self.p5; h = Self.rotl(h, 11) &* Self.p1; i += 1 }
        }
        h ^= h >> 33; h &*= Self.p2; h ^= h >> 29; h &*= Self.p3; h ^= h >> 32
        return h
    }
}

public struct ChecksumLine: Sendable, Equatable {
    public var path: String
    public var size: Int64
    public var values: [ChecksumKind: String]
    public init(path: String, size: Int64, values: [ChecksumKind: String]) { self.path = path; self.size = size; self.values = values }
}

/// The checksums of several entries, plus one combined value per kind: the checksum of all their data read one
/// after another in archive order (G-A7.3 "a combined value for several").
public struct ChecksumReport: Sendable {
    public var lines: [ChecksumLine]
    public var combined: [ChecksumKind: String]
    public init(lines: [ChecksumLine], combined: [ChecksumKind: String]) { self.lines = lines; self.combined = combined }

    /// Which line a typed or pasted value belongs to (G-A7.3 paste-compare). Case, spaces and a `0x` are ignored;
    /// a line's own text in `shasum` form ("value  name") counts as its value.
    public func match(_ typed: String) -> (line: ChecksumLine?, kind: ChecksumKind, combined: Bool)? {
        let v = Checksums.normalised(typed)
        guard !v.isEmpty else { return nil }
        for k in ChecksumKind.matching(hexLength: v.count) {
            if let l = lines.first(where: { $0.values[k] == v }) { return (l, k, false) }
            if lines.count > 1, combined[k] == v { return (nil, k, true) }
        }
        return nil
    }
}

public enum Checksums {
    /// A pasted checksum reduced to lowercase hex: the first word of "value  name", without spaces or "0x".
    public static func normalised(_ typed: String) -> String {
        var t = typed.trimmingCharacters(in: .whitespacesAndNewlines)
        if let first = t.split(whereSeparator: { $0 == " " || $0 == "\t" }).first, t.contains("  ") || t.contains("\t") { t = String(first) }
        t = t.lowercased()
        if t.hasPrefix("0x") { t.removeFirst(2) }
        t.removeAll { $0 == " " || $0 == ":" || $0 == "-" }
        return t.allSatisfy(\.isHexDigit) ? t : ""
    }

    /// Checksums of the entries at `paths` (all files when empty) of an archive.
    public static func entries(_ url: URL, paths: [String] = [], kinds: [ChecksumKind], passwords: [String] = [],
                               cancel: CancelToken = CancelToken(), progress: (JobProgress) -> Void = { _ in }) throws -> [ChecksumLine] {
        try report(url, paths: paths, kinds: kinds, passwords: passwords, cancel: cancel, progress: progress).lines
    }

    /// The same, with the combined values.
    public static func report(_ url: URL, paths: [String] = [], kinds: [ChecksumKind], passwords: [String] = [],
                              cancel: CancelToken = CancelToken(), progress: (JobProgress) -> Void = { _ in }) throws -> ChecksumReport {
        let all = kinds.map(ChecksumHasher.init)
        let r = try LAReader(url: url, passwords: passwords)
        let wanted = Set(paths)
        let total = VolumeSet.totalSize(of: url)
        var out: [ChecksumLine] = []
        let chunk = 1 << 18
        let buf = UnsafeMutableRawPointer.allocate(byteCount: chunk, alignment: 16)
        defer { buf.deallocate() }
        while let e = try r.next() {
            let item = ArchiveItem(entry: e, rawName: r.isSingleFile ? ArchiveNaming.rawContentName(of: url) : nil)
            let clean: String
            if case .ok(let p, _) = SafePath.clean(item.path) { clean = p } else { clean = item.path }
            guard item.kind == .file, wanted.isEmpty || wanted.contains(clean) || wanted.contains(item.path) else { r.skipData(); continue }
            let hashers = kinds.map(ChecksumHasher.init)
            var size: Int64 = 0
            while true {
                if cancel.isCancelled { throw ArchiveError.cancelled }
                let n = r.readData(buf, chunk)
                if n == 0 { break }
                if n < 0 { throw r.errorFor(code: Int32(n), firstHeader: false) }
                let p = UnsafeRawBufferPointer(start: buf, count: n)
                for h in hashers { h.update(p) }
                for h in all { h.update(p) }
                size += Int64(n)
                progress(JobProgress(currentName: item.path, doneBytes: r.compressedPosition, totalBytes: total, entries: out.count, phase: .testing))
            }
            out.append(ChecksumLine(path: clean, size: size, values: Dictionary(uniqueKeysWithValues: hashers.map { ($0.kind, $0.finish()) })))
        }
        return ChecksumReport(lines: out, combined: Dictionary(uniqueKeysWithValues: all.map { ($0.kind, $0.finish()) }))
    }

    /// Checksums of a file on disk (the archive itself in Info).
    public static func file(_ url: URL, kinds: [ChecksumKind], cancel: CancelToken = CancelToken()) throws -> ChecksumLine {
        let fd = Darwin.open(url.path, O_RDONLY)
        guard fd >= 0 else { throw ArchiveError.fromErrno(errno, path: url.path, writing: false) }
        defer { Darwin.close(fd) }
        let hashers = kinds.map(ChecksumHasher.init)
        var buf = [UInt8](repeating: 0, count: 1 << 20)
        var size: Int64 = 0
        while true {
            if cancel.isCancelled { throw ArchiveError.cancelled }
            let n = buf.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress!, $0.count) }
            if n == 0 { break }
            guard n > 0 else { throw ArchiveError.fromErrno(errno, path: url.path, writing: false) }
            buf.withUnsafeBytes { b in for h in hashers { h.update(UnsafeRawBufferPointer(rebasing: b[0..<n])) } }
            size += Int64(n)
        }
        return ChecksumLine(path: url.lastPathComponent, size: size, values: Dictionary(uniqueKeysWithValues: hashers.map { ($0.kind, $0.finish()) }))
    }

    /// Lines in the format `shasum -c`, `md5sum -c` and `b2sum -c` read back ("value  path"); CRC-32 as an SFV
    /// file ("path VALUE"), the form CRC-32 lists are usually shared in.
    public static func text(_ lines: [ChecksumLine], kind: ChecksumKind, uppercase: Bool = false) -> String {
        lines.compactMap { l in
            l.values[kind].map { v in
                kind == .crc32 ? "\(l.path) \(v.uppercased())" : "\(uppercase ? v.uppercased() : v)  \(l.path)"
            }
        }.joined(separator: "\n") + "\n"
    }
}
