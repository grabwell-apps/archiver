import CLZMA
import CZstd
import Foundation
import zlib

/// Benchmark (G-A7.5, G-A13.33): our main methods compress and decompress test data in memory, again and again on
/// each thread until Stop; readings are taken by the window about once a second. The data is our own: made-up words
/// with a little binary mixed in, so it compresses about as well as ordinary documents. Each round's output is
/// decompressed and compared with the input: a mismatch stops the run and is reported as a possible memory fault.
public enum BenchMethod: String, CaseIterable, Codable, Sendable {
    case lzma2, deflate, zstd

    public var label: String {
        switch self {
        case .lzma2: return "LZMA2"
        case .deflate: return "Deflate"
        case .zstd: return "Zstandard"
        }
    }
    public var levels: ClosedRange<Int> {
        switch self {
        case .lzma2: return 0...9
        case .deflate: return 1...9
        case .zstd: return 1...19
        }
    }
    public var defaultLevel: Int {
        switch self {
        case .lzma2: return 5
        case .deflate: return 6
        case .zstd: return 3
        }
    }
    public var hasDictionary: Bool { self == .lzma2 }
}

public struct BenchSettings: Equatable, Codable, Sendable {
    public var method: BenchMethod = .lzma2
    public var level = 5
    /// LZMA2 only.
    public var dictionary: Int = 16 << 20
    public var threads = max(1, ProcessInfo.processInfo.activeProcessorCount)
    /// Test data per thread.
    public var dataSize = 8 << 20
    public init() {}

    public static let dictionaries = [1 << 20, 4 << 20, 16 << 20, 64 << 20, 256 << 20]
}

public enum Benchmark {
    /// Made-up words, spaces and line breaks, with a short random run now and then. The same for a given seed.
    public static func testData(size: Int, seed: UInt64 = 1) -> [UInt8] {
        var x = seed &* 0x9E37_79B9_7F4A_7C15 | 1
        func next() -> UInt64 { x ^= x << 13; x ^= x >> 7; x ^= x << 17; return x }
        let letters = Array("etaoinshrdlucmfwypvbgkjqxz".utf8)
        var words: [[UInt8]] = []
        for _ in 0..<4096 {
            let n = 2 + Int(next() % 9)
            words.append((0..<n).map { _ in let r = Int(next() % 676); return letters[Int(Double(r).squareRoot()) % letters.count] })
        }
        var out = [UInt8]()
        out.reserveCapacity(size)
        var count = 0
        while out.count < size {
            let r = Double(next() % 1_000_000) / 1_000_000
            out += words[Int(r * r * Double(words.count))]
            count += 1
            if count % 97 == 0 { for _ in 0..<16 { out.append(UInt8(truncatingIfNeeded: next())) } }
            out.append(count % 13 == 0 ? 0x0A : 0x20)
        }
        return Array(out.prefix(size))
    }

    /// Memory one thread needs, in bytes: the coders plus the data and its compressed copy.
    public static func memoryPerThread(_ s: BenchSettings) -> UInt64 {
        let buffers = UInt64(s.dataSize) * 3
        switch s.method {
        case .lzma2:
            var opts = lzma2Options(s)
            return withUnsafeMutablePointer(to: &opts) { p in
                var f = [lzma_filter(id: 0x21, options: p), lzma_filter(id: UInt64.max, options: nil)]
                let enc = lzma_raw_encoder_memusage(&f), dec = lzma_raw_decoder_memusage(&f)
                return (enc == UInt64.max ? 0 : enc) + (dec == UInt64.max ? 0 : dec) + buffers
            }
        case .deflate:
            return 400 << 10 + buffers
        case .zstd:
            // Zstandard's window grows with the level (about 2 MB at level 1, 8 MB at 19 in its tables); three
            // windows cover its tables.
            let log: UInt64 = s.level <= 3 ? 21 : s.level <= 9 ? 22 : s.level <= 15 ? 23 : 24
            return (UInt64(1) << log) * 3 + buffers
        }
    }

    public static func memoryNeeded(_ s: BenchSettings) -> UInt64 { memoryPerThread(s) * UInt64(max(1, s.threads)) }

    static func lzma2Options(_ s: BenchSettings) -> lzma_options_lzma {
        var o = lzma_options_lzma()
        _ = lzma_lzma_preset(&o, UInt32(max(0, min(9, s.level))))
        o.dict_size = UInt32(max(4096, s.dictionary))
        return o
    }

    public enum Failure: Error, Equatable, Sendable {
        case mismatch
        case coder(String)

        public var message: String {
            switch self {
            case .mismatch:
                return L("The decompressed data didn't match the original. This can be a memory fault: run the benchmark again, and if it happens again, have the Mac's memory checked.")
            case .coder(let why): return L("The benchmark stopped: %@", why)
            }
        }
    }

    /// One round: compress `data`, decompress it, compare. Returns the compressed size and the seconds each took.
    public static func round(_ s: BenchSettings, data: [UInt8], packed: inout [UInt8], unpacked: inout [UInt8]) throws -> (Int, Double, Double) {
        let t0 = DispatchTime.now().uptimeNanoseconds
        let csize: Int
        switch s.method {
        case .lzma2:
            var opts = lzma2Options(s)
            csize = try withUnsafeMutablePointer(to: &opts) { p -> Int in
                var f = [lzma_filter(id: 0x21, options: p), lzma_filter(id: UInt64.max, options: nil)]
                var pos = 0
                let r = data.withUnsafeBufferPointer { i in packed.withUnsafeMutableBufferPointer { o in
                    lzma_raw_buffer_encode(&f, nil, i.baseAddress, i.count, o.baseAddress, &pos, o.count) } }
                guard r == LZMA_OK else { throw Failure.coder(r == LZMA_MEM_ERROR ? L("not enough memory.") : "LZMA2 \(r.rawValue)") }
                return pos
            }
        case .deflate:
            var n = uLongf(packed.count)
            let r = data.withUnsafeBufferPointer { i in packed.withUnsafeMutableBufferPointer { o in
                compress2(o.baseAddress, &n, i.baseAddress, uLong(i.count), Int32(s.level)) } }
            guard r == Z_OK else { throw Failure.coder(r == Z_MEM_ERROR ? L("not enough memory.") : "Deflate \(r)") }
            csize = Int(n)
        case .zstd:
            let n = data.withUnsafeBufferPointer { i in packed.withUnsafeMutableBufferPointer { o in
                ZSTD_compress(o.baseAddress, o.count, i.baseAddress, i.count, Int32(s.level)) } }
            guard ZSTD_isError(n) == 0 else { throw Failure.coder(String(cString: ZSTD_getErrorName(n))) }
            csize = n
        }
        let t1 = DispatchTime.now().uptimeNanoseconds
        let usize: Int
        switch s.method {
        case .lzma2:
            var opts = lzma2Options(s)
            usize = try withUnsafeMutablePointer(to: &opts) { p -> Int in
                var f = [lzma_filter(id: 0x21, options: p), lzma_filter(id: UInt64.max, options: nil)]
                var ip = 0, op = 0
                let r = packed.withUnsafeBufferPointer { i in unpacked.withUnsafeMutableBufferPointer { o in
                    lzma_raw_buffer_decode(&f, nil, i.baseAddress, &ip, csize, o.baseAddress, &op, o.count) } }
                guard r == LZMA_OK || r == LZMA_STREAM_END else { throw Failure.mismatch }
                return op
            }
        case .deflate:
            var n = uLongf(unpacked.count)
            let r = packed.withUnsafeBufferPointer { i in unpacked.withUnsafeMutableBufferPointer { o in
                uncompress(o.baseAddress, &n, i.baseAddress, uLong(csize)) } }
            guard r == Z_OK else { throw Failure.mismatch }
            usize = Int(n)
        case .zstd:
            let n = packed.withUnsafeBufferPointer { i in unpacked.withUnsafeMutableBufferPointer { o in
                ZSTD_decompress(o.baseAddress, o.count, i.baseAddress, csize) } }
            guard ZSTD_isError(n) == 0 else { throw Failure.mismatch }
            usize = n
        }
        let t2 = DispatchTime.now().uptimeNanoseconds
        guard usize == data.count, unpacked.withUnsafeBytes({ u in data.withUnsafeBytes { memcmp(u.baseAddress, $0.baseAddress, data.count) == 0 } }) else {
            throw Failure.mismatch
        }
        return (csize, Double(t1 - t0) / 1e9, Double(t2 - t1) / 1e9)
    }

    /// Room for the worst case of each method.
    public static func packedCapacity(_ s: BenchSettings) -> Int {
        switch s.method {
        case .lzma2: return s.dataSize + s.dataSize / 3 + (1 << 16)
        case .deflate: return Int(compressBound(uLong(s.dataSize)))
        case .zstd: return ZSTD_compressBound(s.dataSize)
        }
    }
}

/// Totals of one thread so far.
public struct BenchTotals: Equatable, Sendable {
    public var rounds = 0
    public var bytes: Int64 = 0
    public var packed: Int64 = 0
    public var encodeSeconds = 0.0
    public var decodeSeconds = 0.0
    public init() {}
}

/// What the window shows: speeds in MB/s (10^6 bytes), the sum over threads.
public struct BenchReading: Equatable, Sendable {
    public var compress = 0.0
    public var decompress = 0.0
    public var ratio = 0.0
    public var rounds = 0
    /// The geometric mean of both speeds: one number to compare runs with the same settings.
    public var overall: Double { compress > 0 && decompress > 0 ? (compress * decompress).squareRoot() : 0 }
    public init() {}

    public static func between(_ old: [BenchTotals], _ new: [BenchTotals]) -> BenchReading {
        var r = BenchReading()
        var bytes: Int64 = 0, packed: Int64 = 0
        for (o, n) in zip(old, new) where n.rounds > o.rounds {
            let b = Double(n.bytes - o.bytes)
            if n.encodeSeconds > o.encodeSeconds { r.compress += b / (n.encodeSeconds - o.encodeSeconds) / 1e6 }
            if n.decodeSeconds > o.decodeSeconds { r.decompress += b / (n.decodeSeconds - o.decodeSeconds) / 1e6 }
            r.rounds += n.rounds - o.rounds
            bytes += n.bytes - o.bytes; packed += n.packed - o.packed
        }
        r.ratio = packed > 0 ? Double(bytes) / Double(packed) : 0
        return r
    }
}

/// A running benchmark: one worker thread per `threads`, until `stop()` or an error.
public final class BenchRun: @unchecked Sendable {
    public let settings: BenchSettings
    private let lock = NSLock()
    private var totals: [BenchTotals]
    private var stopped = false
    private var failure: Benchmark.Failure?
    private var running = 0

    public init(_ settings: BenchSettings) {
        self.settings = settings
        totals = Array(repeating: BenchTotals(), count: max(1, settings.threads))
    }

    public func start() {
        let s = settings
        lock.lock(); running = totals.count; lock.unlock()
        DispatchQueue.global(qos: .utility).async { [self] in
            let data = Benchmark.testData(size: s.dataSize)
            for t in 0..<totals.count {
                let th = Thread { [self] in work(t, data) }
                th.qualityOfService = .utility
                th.stackSize = 1 << 20
                th.start()
            }
        }
    }

    private func work(_ t: Int, _ data: [UInt8]) {
        defer { lock.lock(); running -= 1; lock.unlock() }
        var packed = [UInt8](repeating: 0, count: Benchmark.packedCapacity(settings))
        var unpacked = [UInt8](repeating: 0, count: data.count)
        while !isStopped {
            do {
                let (c, e, d) = try Benchmark.round(settings, data: data, packed: &packed, unpacked: &unpacked)
                lock.lock()
                totals[t].rounds += 1; totals[t].bytes += Int64(data.count); totals[t].packed += Int64(c)
                totals[t].encodeSeconds += e; totals[t].decodeSeconds += d
                lock.unlock()
            } catch let f as Benchmark.Failure {
                lock.lock(); if failure == nil { failure = f }; stopped = true; lock.unlock()
            } catch {
                lock.lock(); stopped = true; lock.unlock()
            }
        }
    }

    public var isStopped: Bool { lock.lock(); defer { lock.unlock() }; return stopped }
    /// All workers have ended (after Stop or an error).
    public var isFinished: Bool { lock.lock(); defer { lock.unlock() }; return stopped && running == 0 }
    public func stop() { lock.lock(); stopped = true; lock.unlock() }
    public func snapshot() -> (totals: [BenchTotals], failure: Benchmark.Failure?) {
        lock.lock(); defer { lock.unlock() }
        return (totals, failure)
    }
}

/// CPU time this process has used, user and system, in seconds (for "CPU usage" in the benchmark).
public enum ProcessCPU {
    public static func seconds() -> Double {
        var u = rusage()
        getrusage(RUSAGE_SELF, &u)
        func s(_ t: timeval) -> Double { Double(t.tv_sec) + Double(t.tv_usec) / 1e6 }
        return s(u.ru_utime) + s(u.ru_stime)
    }
}
