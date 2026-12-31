import Foundation

/// What a ZIP's central directory records beyond libarchive's entry fields: packed size, CRC, method, flags and
/// per-file comments, plus where the archive starts (a self-extracting stub in front) and data after its end
/// (G-A2.40, G-A3.7, G-A3.18). Read from the public ZIP layout (PKWARE APPNOTE); never writes.
public struct ZipDirectory: Sendable, Equatable {
    public struct Entry: Sendable, Equatable {
        public var rawName: Data
        public var name: String
        public var utf8Flag: Bool
        /// The method that compressed the data (for AES entries, the method inside the encryption).
        public var method: UInt16
        public var encrypted: Bool
        /// WinZip AES: the stored CRC isn't the file's CRC (AE-2 stores 0).
        public var aes: Bool
        public var crc: UInt32
        public var packed: Int64
        public var size: Int64
        public var comment: String?
    }

    public var entries: [Entry] = []
    public var comment: String?
    /// Bytes in front of the first entry (a self-extracting program, or another file glued in front).
    public var startOffset: Int64 = 0
    /// Bytes after the end record and its comment.
    public var trailingBytes: Int64 = 0
    public var isZip64 = false

    /// nil when `url` isn't a readable ZIP (or the directory is damaged; libarchive then reports the problem).
    public static func read(_ url: URL, maxDirectoryBytes: Int64 = 256 << 20) -> ZipDirectory? {
        guard let h = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? h.close() }
        guard let size = try? h.seekToEnd(), size >= 22 else { return nil }
        let tailLen = min(UInt64(65_557), size)
        try? h.seek(toOffset: size - tailLen)
        guard let tail = try? h.read(upToCount: Int(tailLen)), tail.count == Int(tailLen) else { return nil }
        let t = [UInt8](tail)
        let tailStart = Int64(size - tailLen)

        // The end record: the last signature whose fields are consistent.
        var eocd = -1
        var i = t.count - 22
        while i >= 0 {
            if t[i] == 0x50, t[i + 1] == 0x4B, t[i + 2] == 5, t[i + 3] == 6 {
                let commentLen = Int(le16(t, i + 20))
                if i + 22 + commentLen <= t.count { eocd = i; break }
            }
            i -= 1
        }
        guard eocd >= 0 else { return nil }
        var d = ZipDirectory()
        let commentLen = Int(le16(t, eocd + 20))
        let eocdAbs = tailStart + Int64(eocd)
        d.trailingBytes = Int64(size) - (eocdAbs + 22 + Int64(commentLen))
        if commentLen > 0 { d.comment = text(Data(t[(eocd + 22)..<(eocd + 22 + commentLen)]), utf8: false) }
        var count = Int64(le16(t, eocd + 10))
        var cdSize = Int64(le32(t, eocd + 12))
        var cdOffset = Int64(le32(t, eocd + 16))
        var cdEnd = eocdAbs

        // ZIP64: the locator sits just before the end record.
        if count == 0xFFFF || cdSize == 0xFFFF_FFFF || cdOffset == 0xFFFF_FFFF, eocd >= 20,
           t[eocd - 20] == 0x50, t[eocd - 19] == 0x4B, t[eocd - 18] == 6, t[eocd - 17] == 7 {
            let recOffset = Int64(le64(t, eocd - 20 + 8))
            // The record's real place: just before the locator (the stored offset may be shifted by a stub).
            let realRec = eocdAbs - 20 - 56
            try? h.seek(toOffset: UInt64(max(0, realRec)))
            if let rec = try? h.read(upToCount: 56), rec.count == 56 {
                let r = [UInt8](rec)
                if r[0] == 0x50, r[1] == 0x4B, r[2] == 6, r[3] == 6 {
                    d.isZip64 = true
                    count = Int64(le64(r, 32))
                    cdSize = Int64(le64(r, 40))
                    cdOffset = Int64(le64(r, 48))
                    cdEnd = realRec
                    _ = recOffset
                }
            }
        }
        guard cdSize >= 0, cdSize <= maxDirectoryBytes, cdEnd - cdSize >= 0 else { return nil }
        let realCd = cdEnd - cdSize
        d.startOffset = max(0, realCd - cdOffset)
        try? h.seek(toOffset: UInt64(realCd))
        guard let cdData = try? h.read(upToCount: Int(cdSize)), cdData.count == Int(cdSize) else { return nil }
        let c = [UInt8](cdData)
        var p = 0
        d.entries.reserveCapacity(Int(min(count, 1_000_000)))
        while p + 46 <= c.count, c[p] == 0x50, c[p + 1] == 0x4B, c[p + 2] == 1, c[p + 3] == 2 {
            let flags = le16(c, p + 8)
            var method = le16(c, p + 10)
            let crc = le32(c, p + 16)
            var packed = Int64(le32(c, p + 20))
            var unpacked = Int64(le32(c, p + 24))
            let nameLen = Int(le16(c, p + 28)), extraLen = Int(le16(c, p + 30)), commLen = Int(le16(c, p + 32))
            guard p + 46 + nameLen + extraLen + commLen <= c.count else { break }
            let name = Data(c[(p + 46)..<(p + 46 + nameLen)])
            var aes = false
            // Extra fields: ZIP64 sizes (0x0001) and WinZip AES (0x9901).
            var x = p + 46 + nameLen
            let xEnd = x + extraLen
            while x + 4 <= xEnd {
                let id = le16(c, x), len = Int(le16(c, x + 2))
                guard x + 4 + len <= xEnd else { break }
                if id == 0x0001 {
                    var q = x + 4
                    if unpacked == 0xFFFF_FFFF, q + 8 <= x + 4 + len { unpacked = Int64(le64(c, q)); q += 8 }
                    if packed == 0xFFFF_FFFF, q + 8 <= x + 4 + len { packed = Int64(le64(c, q)); q += 8 }
                } else if id == 0x9901, len >= 7 {
                    aes = true
                    method = le16(c, x + 4 + 5)
                }
                x += 4 + len
            }
            let utf8 = flags & 0x800 != 0
            let comment = commLen > 0 ? text(Data(c[xEnd..<(xEnd + commLen)]), utf8: utf8) : nil
            d.entries.append(Entry(rawName: name, name: text(name, utf8: utf8) ?? "", utf8Flag: utf8, method: method,
                                   encrypted: flags & 1 != 0, aes: aes, crc: crc, packed: packed, size: unpacked, comment: comment))
            p = xEnd + commLen
        }
        return d
    }

    /// Plain names for ZIP methods (APPNOTE 4.4.5).
    public static func methodName(_ m: UInt16) -> String {
        switch m {
        case 0: return L("Store")
        case 1: return "Shrink"
        case 6: return "Implode"
        case 8: return "Deflate"
        case 9: return "Deflate64"
        case 12: return "BZip2"
        case 14: return "LZMA"
        case 93: return "Zstandard"
        case 95: return "xz"
        case 96: return "JPEG"
        case 97: return "WavPack"
        case 98: return "PPMd"
        default: return L("Method %d", Int(m))
        }
    }

    static func text(_ d: Data, utf8: Bool) -> String? {
        if let s = String(data: d, encoding: .utf8) { return s }
        if utf8 { return String(decoding: d, as: UTF8.self) }
        return NameEncoding.decode(d, with: NameEncoding.guess([d]).best) ?? String(decoding: d, as: UTF8.self)
    }
}

@inline(__always) func le16(_ b: [UInt8], _ i: Int) -> UInt16 { UInt16(b[i]) | UInt16(b[i + 1]) << 8 }
@inline(__always) func le32(_ b: [UInt8], _ i: Int) -> UInt32 {
    UInt32(b[i]) | UInt32(b[i + 1]) << 8 | UInt32(b[i + 2]) << 16 | UInt32(b[i + 3]) << 24
}
@inline(__always) func le64(_ b: [UInt8], _ i: Int) -> UInt64 { UInt64(le32(b, i)) | UInt64(le32(b, i + 4)) << 32 }
