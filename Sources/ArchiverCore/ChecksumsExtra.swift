import Foundation

/// SHA3-256, written from FIPS 202: Keccak-f[1600], rate 136 bytes, domain padding 0x06 … 0x80.
struct SHA3State {
    private static let rc: [UInt64] = [
        0x0000000000000001, 0x0000000000008082, 0x800000000000808A, 0x8000000080008000, 0x000000000000808B,
        0x0000000080000001, 0x8000000080008081, 0x8000000000008009, 0x000000000000008A, 0x0000000000000088,
        0x0000000080008009, 0x000000008000000A, 0x000000008000808B, 0x800000000000008B, 0x8000000000008089,
        0x8000000000008003, 0x8000000000008002, 0x8000000000000080, 0x000000000000800A, 0x800000008000000A,
        0x8000000080008081, 0x8000000000008080, 0x0000000080000001, 0x8000000080008008,
    ]
    /// Rotation for lane x + 5y.
    private static let rot: [UInt64] = [0, 1, 62, 28, 27, 36, 44, 6, 55, 20, 3, 10, 43, 25, 39, 41, 45, 15, 21, 8, 18, 2, 61, 56, 14]
    private static let rate = 136

    private var a = [UInt64](repeating: 0, count: 25)
    private var buf = [UInt8]()

    private static func rotl(_ x: UInt64, _ n: UInt64) -> UInt64 { n == 0 ? x : (x << n) | (x >> (64 - n)) }

    /// Work space for one permutation: B (25 lanes) then C (5).
    private var scratch = [UInt64](repeating: 0, count: 30)

    private mutating func permute() {
        scratch.withUnsafeMutableBufferPointer { w in
            a.withUnsafeMutableBufferPointer { a in
                Self.rc.withUnsafeBufferPointer { rc in
                    Self.rot.withUnsafeBufferPointer { rot in
                        for round in 0..<24 {
                            for x in 0..<5 { w[25 + x] = a[x] ^ a[x + 5] ^ a[x + 10] ^ a[x + 15] ^ a[x + 20] }
                            for x in 0..<5 {
                                let d = w[25 + (x + 4) % 5] ^ Self.rotl(w[25 + (x + 1) % 5], 1)
                                a[x] ^= d; a[x + 5] ^= d; a[x + 10] ^= d; a[x + 15] ^= d; a[x + 20] ^= d
                            }
                            for x in 0..<5 { for y in 0..<5 { w[y + 5 * ((2 * x + 3 * y) % 5)] = Self.rotl(a[x + 5 * y], rot[x + 5 * y]) } }
                            for y in 0..<5 {
                                let r = 5 * y
                                for x in 0..<5 { a[x + r] = w[x + r] ^ (~w[(x + 1) % 5 + r] & w[(x + 2) % 5 + r]) }
                            }
                            a[0] ^= rc[round]
                        }
                    }
                }
            }
        }
    }

    private mutating func absorb(_ block: UnsafeRawBufferPointer) {
        for i in 0..<(Self.rate / 8) { a[i] ^= block.loadUnaligned(fromByteOffset: i * 8, as: UInt64.self).littleEndian }
        permute()
    }

    mutating func update(_ p: UnsafeRawBufferPointer) {
        var i = 0
        if !buf.isEmpty {
            let take = min(Self.rate - buf.count, p.count)
            buf.append(contentsOf: p[0..<take]); i = take
            if buf.count == Self.rate { buf.withUnsafeBytes { absorb($0) }; buf.removeAll(keepingCapacity: true) }
        }
        while i + Self.rate <= p.count { absorb(UnsafeRawBufferPointer(rebasing: p[i..<(i + Self.rate)])); i += Self.rate }
        if i < p.count { buf.append(contentsOf: p[i...]) }
    }

    mutating func finish() -> [UInt8] {
        var last = buf
        last.append(0x06)
        last.append(contentsOf: [UInt8](repeating: 0, count: Self.rate - last.count))
        last[Self.rate - 1] |= 0x80
        last.withUnsafeBytes { absorb($0) }
        var out = [UInt8]()
        for i in 0..<4 { withUnsafeBytes(of: a[i].littleEndian) { out.append(contentsOf: $0) } }
        return out
    }
}

/// BLAKE2b-512 without a key, written from RFC 7693 (what `b2sum` prints).
struct BLAKE2bState {
    private static let iv: [UInt64] = [
        0x6a09e667f3bcc908, 0xbb67ae8584caa73b, 0x3c6ef372fe94f82b, 0xa54ff53a5f1d36f1,
        0x510e527fade682d1, 0x9b05688c2b3e6c1f, 0x1f83d9abfb41bd6b, 0x5be0cd19137e2179,
    ]
    private static let sigma: [[Int]] = [
        [0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15],
        [14, 10, 4, 8, 9, 15, 13, 6, 1, 12, 0, 2, 11, 7, 5, 3],
        [11, 8, 12, 0, 5, 2, 15, 13, 10, 14, 3, 6, 7, 1, 9, 4],
        [7, 9, 3, 1, 13, 12, 11, 14, 2, 6, 5, 10, 4, 0, 15, 8],
        [9, 0, 5, 7, 2, 4, 10, 15, 14, 1, 11, 12, 6, 8, 3, 13],
        [2, 12, 6, 10, 0, 11, 8, 3, 4, 13, 7, 5, 15, 14, 1, 9],
        [12, 5, 1, 15, 14, 13, 4, 10, 0, 7, 6, 3, 9, 2, 8, 11],
        [13, 11, 7, 14, 12, 1, 3, 9, 5, 0, 15, 4, 8, 6, 2, 10],
        [6, 15, 14, 9, 11, 3, 0, 8, 12, 2, 13, 7, 1, 4, 10, 5],
        [10, 2, 8, 4, 7, 6, 1, 5, 15, 11, 9, 14, 3, 12, 13, 0],
    ]
    private var h: [UInt64] = {
        var h = BLAKE2bState.iv
        h[0] ^= 0x0101_0000 ^ 64
        return h
    }()
    private var t: UInt64 = 0
    /// Bytes not compressed yet: the last block is kept back until `finish`, which marks it as the last.
    private var buf = [UInt8]()

    private static func rotr(_ x: UInt64, _ n: UInt64) -> UInt64 { (x >> n) | (x << (64 - n)) }

    /// Work space for one block: the message words (16) then the state v (16).
    private var scratch = [UInt64](repeating: 0, count: 32)

    private mutating func compress(_ block: UnsafeRawBufferPointer, last: Bool) {
        let t = self.t
        scratch.withUnsafeMutableBufferPointer { w in
            h.withUnsafeMutableBufferPointer { h in
                for i in 0..<16 { w[i] = block.loadUnaligned(fromByteOffset: i * 8, as: UInt64.self).littleEndian }
                for i in 0..<8 { w[16 + i] = h[i]; w[24 + i] = Self.iv[i] }
                w[28] ^= t
                if last { w[30] = ~w[30] }
                @inline(__always) func g(_ a: Int, _ b: Int, _ c: Int, _ d: Int, _ x: UInt64, _ y: UInt64) {
                    let a = 16 + a, b = 16 + b, c = 16 + c, d = 16 + d
                    w[a] = w[a] &+ w[b] &+ x; w[d] = Self.rotr(w[d] ^ w[a], 32)
                    w[c] = w[c] &+ w[d]; w[b] = Self.rotr(w[b] ^ w[c], 24)
                    w[a] = w[a] &+ w[b] &+ y; w[d] = Self.rotr(w[d] ^ w[a], 16)
                    w[c] = w[c] &+ w[d]; w[b] = Self.rotr(w[b] ^ w[c], 63)
                }
                for r in 0..<12 {
                    let s = Self.sigma[r % 10]
                    g(0, 4, 8, 12, w[s[0]], w[s[1]]); g(1, 5, 9, 13, w[s[2]], w[s[3]])
                    g(2, 6, 10, 14, w[s[4]], w[s[5]]); g(3, 7, 11, 15, w[s[6]], w[s[7]])
                    g(0, 5, 10, 15, w[s[8]], w[s[9]]); g(1, 6, 11, 12, w[s[10]], w[s[11]])
                    g(2, 7, 8, 13, w[s[12]], w[s[13]]); g(3, 4, 9, 14, w[s[14]], w[s[15]])
                }
                for i in 0..<8 { h[i] ^= w[16 + i] ^ w[24 + i] }
            }
        }
    }

    mutating func update(_ p: UnsafeRawBufferPointer) {
        var i = 0
        while i < p.count {
            if buf.count == 128 {
                t &+= 128
                buf.withUnsafeBytes { compress($0, last: false) }
                buf.removeAll(keepingCapacity: true)
            }
            let take = min(128 - buf.count, p.count - i)
            buf.append(contentsOf: p[i..<(i + take)])
            i += take
        }
    }

    mutating func finish() -> [UInt8] {
        t &+= UInt64(buf.count)
        var last = buf
        last.append(contentsOf: [UInt8](repeating: 0, count: 128 - last.count))
        last.withUnsafeBytes { compress($0, last: true) }
        var out = [UInt8]()
        for w in h { withUnsafeBytes(of: w.littleEndian) { out.append(contentsOf: $0) } }
        return out
    }
}
