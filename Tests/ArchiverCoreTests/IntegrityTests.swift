import XCTest
@testable import ArchiverCore

/// M8 part 2: testing formats without checksums, the outer stream of a compressed tar, a ZIP whose index is gone,
/// Repair, checksums against published values, and the damage help.
final class IntegrityTests: XCTestCase {
    var tmp: URL!
    var creator: Creator!
    var extractor: Extractor!
    var staging: StagingRegistry!

    override func setUpWithError() throws {
        tmp = FileManager.default.temporaryDirectory.appendingPathComponent("archiver-int-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        staging = StagingRegistry(folder: tmp.appendingPathComponent("support"))
        creator = Creator(staging: staging, trash: { _ in })
        extractor = Extractor(staging: staging, trash: { _ in })
    }
    override func tearDownWithError() throws { Extractor.removeTree(tmp, fm: .default) }

    func noise(_ n: Int, seed: UInt64) -> Data {
        var x = seed &* 6364136223846793005 &+ 1442695040888963407
        var d = Data(count: n)
        d.withUnsafeMutableBytes { b in for i in 0..<n { x = x &* 6364136223846793005 &+ 1442695040888963407; b[i] = UInt8(truncatingIfNeeded: x >> 33) } }
        return d
    }

    func source() throws -> URL {
        let src = tmp.appendingPathComponent("src/Box", isDirectory: true)
        if FileManager.default.fileExists(atPath: src.path) { return src }
        try FileManager.default.createDirectory(at: src, withIntermediateDirectories: true)
        try Data("abc".utf8).write(to: src.appendingPathComponent("a.txt"))
        try noise(200_000, seed: 7).write(to: src.appendingPathComponent("big.bin"))
        try Data("123456789".utf8).write(to: src.appendingPathComponent("z.txt"))
        return src
    }

    func make(_ name: String, _ format: CreateFormat, level: CompressionLevel = .normal) throws -> URL {
        var o = CreateOptions(); o.format = format; o.level = level
        return try creator.create(from: [try source()], at: tmp.appendingPathComponent(name), options: o).archive
    }

    func hash(_ kind: ChecksumKind, _ d: Data, chunks: [Int] = []) -> String {
        let h = ChecksumHasher(kind)
        d.withUnsafeBytes { b in
            var i = 0
            for c in chunks where i < b.count { let e = min(b.count, i + c); h.update(UnsafeRawBufferPointer(rebasing: b[i..<e])); i = e }
            if i < b.count { h.update(UnsafeRawBufferPointer(rebasing: b[i...])) }
        }
        return h.finish()
    }

    // MARK: Checksums (G-A7.3)

    func testChecksumKnownValues() {
        let abc = Data("abc".utf8), empty = Data()
        let long = Data((0..<1000).map { UInt8(truncatingIfNeeded: $0 * 7 + 3) })
        let odd = [1, 135, 137, 31, 500, 64]
        XCTAssertEqual(hash(.crc64, Data("123456789".utf8)), "995dc9bbdf1939fa")
        XCTAssertEqual(hash(.crc32, abc), "352441c2")
        XCTAssertEqual(hash(.crc32, long, chunks: odd), "17bc2a46")
        XCTAssertEqual(hash(.md5, abc), "900150983cd24fb0d6963f7d28e17f72")
        XCTAssertEqual(hash(.sha1, abc), "a9993e364706816aba3e25717850c26c9cd0d89d")
        XCTAssertEqual(hash(.sha256, abc), "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
        XCTAssertTrue(hash(.sha384, abc).hasPrefix("cb00753f45a35e8bb5a03d699ac65007"))
        XCTAssertTrue(hash(.sha384, long, chunks: odd).hasPrefix("94c38db521ca733b8904c2d14b6e82d3"))
        XCTAssertEqual(hash(.xxh64, empty), "ef46db3751d8e999")
        XCTAssertEqual(hash(.xxh64, abc), "44bc2cf5ad770999")
        XCTAssertEqual(hash(.xxh64, long, chunks: odd), "5f235fa033f1a3fb")
        XCTAssertEqual(hash(.sha3_256, empty), "a7ffc6f8bf1ed76651c14756a061d662f580ff4de43b49fa82d80a4b80f8434a")
        XCTAssertEqual(hash(.sha3_256, abc), "3a985da74fe225b2045c172d6bd390bd855f086e3e9d525b46bfe24511431532")
        XCTAssertEqual(hash(.sha3_256, long, chunks: odd), "bd8b4d76041e0135e53fab1aaf425c7b1c129d8878ffb64cc31230ccafd7dc7c")
        XCTAssertEqual(hash(.sha3_256, long), "bd8b4d76041e0135e53fab1aaf425c7b1c129d8878ffb64cc31230ccafd7dc7c")
        XCTAssertEqual(hash(.blake2b, empty), "786a02f742015903c6c6fd852552d272912f4740e15847618a86e217f71f5419d25e1031afee585313896444934eb04b903a685b1448b755d56f701afe9be2ce")
        XCTAssertEqual(hash(.blake2b, abc), "ba80a53f981c4d0d6a2797b69f12f6e94c212f14685ac4b74b12bb6fdbffa2d17d87c5392aab792dc252d5de4533cc9518d38aa8dbf1925ab92386edd4009923")
        XCTAssertEqual(hash(.blake2b, long, chunks: odd), "4bdd2c9cf31d797a81d245c989ffb7515143ca345c66f73087dd5c58bf642bf083ba16894eab79e3b08d5126404d833e7510271b50be36a7b7cbbb46f5c89fac")
        XCTAssertEqual(hash(.blake2b, long, chunks: [128, 128]), hash(.blake2b, long))
        for k in ChecksumKind.allCases { XCTAssertEqual(hash(k, long).count, k.hexLength, k.label) }
    }

    func testEntryChecksumsCombinedAndPasteCompare() throws {
        let zip = try make("box.zip", .zip)
        let rep = try Checksums.report(zip, kinds: [.sha256, .crc32])
        XCTAssertEqual(rep.lines.count, 3)
        let a = try XCTUnwrap(rep.lines.first { $0.path == "Box/a.txt" })
        XCTAssertEqual(a.values[.sha256], "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
        XCTAssertEqual(a.size, 3)
        // Combined: every entry's data one after another, in archive order.
        var all = Data()
        let x = tmp.appendingPathComponent("x", isDirectory: true)
        _ = try extractor.extract(zip, into: x, options: ExtractOptions())
        for l in rep.lines { all.append(try Data(contentsOf: x.appendingPathComponent(l.path))) }
        XCTAssertEqual(rep.combined[.sha256], hash(.sha256, all))
        // Only the chosen entries.
        XCTAssertEqual(try Checksums.entries(zip, paths: ["Box/z.txt"], kinds: [.crc32]).map(\.path), ["Box/z.txt"])
        // Paste-compare: case, 0x and "value  name" forms.
        XCTAssertEqual(rep.match("BA7816BF8F01CFEA414140DE5DAE2223B00361A396177A9CB410FF61F20015AD")?.line?.path, "Box/a.txt")
        XCTAssertEqual(rep.match("0x352441C2")?.kind, .crc32)
        XCTAssertEqual(rep.match("ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad  a.txt\n")?.line?.path, "Box/a.txt")
        XCTAssertEqual(rep.match(rep.combined[.sha256]!)?.combined, true)
        XCTAssertNil(rep.match("deadbeef"))
        XCTAssertNil(rep.match("not a checksum"))
        // shasum form, and CRC-32 as SFV.
        XCTAssertTrue(Checksums.text(rep.lines, kind: .sha256).contains("ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad  Box/a.txt\n"))
        XCTAssertTrue(Checksums.text(rep.lines, kind: .crc32).contains("Box/a.txt 352441C2"))
        // The archive file itself.
        XCTAssertEqual(try Checksums.file(zip, kinds: [.sha256]).values[.sha256], hash(.sha256, try Data(contentsOf: zip)))
    }

    // MARK: Testing (G-A7.1)

    func testTarCantBeVerifiedButCompressedTarStreamIsChecked() throws {
        let tar = try make("box.tar", .tar)
        let t = try Inspector.test(tar)
        XCTAssertTrue(t.isOK)
        XCTAssertEqual(t.unverifiable, t.entries)
        XCTAssertFalse(t.streamChecked)

        let tgz = try make("box.tar.gz", .tarGz)
        let good = try Inspector.test(tgz)
        XCTAssertTrue(good.isOK)
        XCTAssertTrue(good.streamChecked)

        // Damage the gzip trailer's checksum: the tar inside still lists, the stream check catches it.
        var d = try Data(contentsOf: tgz)
        d[d.count - 6] ^= 0xFF
        try d.write(to: tgz)
        let bad = try Inspector.test(tgz)
        XCTAssertFalse(bad.isOK, "\(bad.problems)")
    }

    /// The offset of a ZIP's central directory, found by its first record's signature.
    func centralDirectoryOffset(_ d: Data) -> Int? {
        let sig: [UInt8] = [0x50, 0x4B, 0x01, 0x02]
        return d.withUnsafeBytes { b -> Int? in
            for i in 0..<(b.count - 4) where b[i] == sig[0] && b[i + 1] == sig[1] && b[i + 2] == sig[2] && b[i + 3] == sig[3] { return i }
            return nil
        }
    }

    func testZipWithoutIndexIsReadFromStart() throws {
        let zip = try make("cut.zip", .zip)
        let d = try Data(contentsOf: zip)
        let cd = try XCTUnwrap(centralDirectoryOffset(d))
        try d.prefix(cd).write(to: zip)

        let t = try Inspector.test(zip)
        XCTAssertEqual(t.problems.first?.path, L("(archive)"))
        XCTAssertTrue(t.problems.first?.message.contains("Repair") == true)

        let x = tmp.appendingPathComponent("x", isDirectory: true)
        let r = try extractor.extract(zip, into: x, options: ExtractOptions())
        XCTAssertTrue(r.notes.contains { if case .readFromStart = $0.kind { return true }; return false })
        XCTAssertEqual(try Data(contentsOf: x.appendingPathComponent("Box/big.bin")), noise(200_000, seed: 7))
    }

    // MARK: Repair (G-A7.6)

    func testRepairKeepsSoundEntriesAndLeavesOriginal() throws {
        // Deflate: noise goes into stored deflate blocks, so a damaged byte gives a checksum error and the reader
        // finds the next entry after it.
        let zip = try make("hurt.zip", .zip)
        var d = try Data(contentsOf: zip)
        // Damage big.bin's data, then cut off the index.
        let name = Data("Box/big.bin".utf8)
        let at = try XCTUnwrap(d.range(of: name)).upperBound + 50_000
        d[at] ^= 0xFF
        let cd = try XCTUnwrap(centralDirectoryOffset(d))
        let hurt = d.prefix(cd)
        try hurt.write(to: zip)

        let scan = try Repairer.scanZip(zip)
        XCTAssertNil(scan.output)
        XCTAssertTrue(scan.indexMissing)
        XCTAssertEqual(scan.lost.map(\.path), ["Box/big.bin"], "\(scan.lost)")

        let r = try Repairer.repairZip(zip, staging: staging)
        let out = try XCTUnwrap(r.output)
        XCTAssertEqual(out.lastPathComponent, "hurt (repaired).zip")
        XCTAssertEqual(r.lost.map(\.path), ["Box/big.bin"])
        XCTAssertEqual(r.recovered, r.found - 1)
        XCTAssertEqual(r.recovered, scan.recovered)
        XCTAssertEqual(r.summary, L("Recovered %d of %d entries", r.recovered, r.found))
        XCTAssertEqual(try Data(contentsOf: zip), hurt, "the damaged archive is never changed")
        XCTAssertTrue(try Inspector.test(out).isOK)
        let x = tmp.appendingPathComponent("x", isDirectory: true)
        _ = try extractor.extract(out, into: x, options: ExtractOptions())
        XCTAssertEqual(try String(contentsOf: x.appendingPathComponent("Box/z.txt"), encoding: .utf8), "123456789")
        XCTAssertFalse(FileManager.default.fileExists(atPath: x.appendingPathComponent("Box/big.bin").path))

        // macOS's own unzip accepts the new index.
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/unzip")
        p.arguments = ["-tq", out.path]
        p.standardOutput = Pipe(); p.standardError = Pipe()
        try p.run(); p.waitUntilExit()
        XCTAssertEqual(p.terminationStatus, 0)

        // A second repair never replaces the first copy.
        XCTAssertEqual(try Repairer.repairZip(zip, staging: staging).output?.lastPathComponent, "hurt (repaired) 2.zip")

        // A download cut short in the middle of big.bin: what came before is kept.
        let short = tmp.appendingPathComponent("short.zip")
        let full = try Data(contentsOf: try make("full.zip", .zip))
        try full.prefix(try XCTUnwrap(full.range(of: name)).upperBound + 50_000).write(to: short)
        let s = try Repairer.repairZip(short, staging: staging)
        XCTAssertEqual(s.lost.map(\.path), ["Box/big.bin"])
        XCTAssertEqual(try Inspector.list(try XCTUnwrap(s.output)).1.map(\.path).sorted(), ["Box/", "Box/a.txt"])

        // Encrypted entries are copied as they are, without the password, and open with it afterwards.
        var o = CreateOptions(); o.format = .zip; o.password = "pass-word-1"
        let locked = try creator.create(from: [try source()], at: tmp.appendingPathComponent("locked.zip"), options: o).archive
        let ld = try Data(contentsOf: locked)
        try ld.prefix(try XCTUnwrap(centralDirectoryOffset(ld))).write(to: locked)
        let lr = try Repairer.repairZip(locked, staging: staging)
        XCTAssertEqual(lr.unchecked, 3)
        XCTAssertTrue(lr.lost.isEmpty)
        XCTAssertTrue(try Inspector.test(try XCTUnwrap(lr.output), passwords: ["pass-word-1"]).isOK)

        // Not a ZIP, whatever its name.
        let fake = tmp.appendingPathComponent("fake.zip")
        try Data("hello there".utf8).write(to: fake)
        XCTAssertThrowsError(try Repairer.scanZip(fake)) { e in
            guard case ArchiveError.notAnArchive = e else { return XCTFail("\(e)") }
        }
    }

    // MARK: Damage help (G-A7.9)

    func testDamageHelp() {
        let zip = URL(fileURLWithPath: "/nowhere/a.zip"), tgz = URL(fileURLWithPath: "/nowhere/a.tar.gz")
        let z = DamageHelp.steps(archive: zip, cause: .damaged)
        XCTAssertTrue(z.contains { $0.contains("Repair") })
        XCTAssertFalse(z.contains { $0.contains("solid") })
        XCTAssertTrue(DamageHelp.steps(archive: tgz, cause: .damaged).contains { $0.contains("solid") })
        XCTAssertFalse(DamageHelp.steps(archive: zip, cause: .missingPart).contains { $0.contains("Repair") })
        XCTAssertTrue(DamageHelp.steps(archive: zip, cause: .missingPart).first?.contains("part") == true)
        XCTAssertTrue(DamageHelp.steps(archive: tgz, cause: .truncated).first?.contains("full") == true)
        XCTAssertEqual(DamageHelp.cause(of: .damaged(name: "a", detail: DamageText.plain("Truncated input file"))), .truncated)
        XCTAssertEqual(DamageHelp.cause(of: .damaged(name: "a", detail: DamageText.plain("CRC error"))), .damaged)
        XCTAssertEqual(DamageHelp.cause(of: .missingPart(name: "a", part: "a.002", first: false)), .missingPart)
        XCTAssertNil(DamageHelp.cause(of: .cancelled))
        XCTAssertEqual(DamageText.plain("ZIP bad CRC"), L("its data is damaged (checksum error)."))
    }

    // MARK: Benchmark (G-A7.5)

    func testBenchmarkRoundsAndRun() throws {
        let d = Benchmark.testData(size: 300_000)
        XCTAssertEqual(d.count, 300_000)
        XCTAssertEqual(d, Benchmark.testData(size: 300_000), "the same data every time")
        for m in BenchMethod.allCases {
            var s = BenchSettings(); s.method = m; s.level = m.defaultLevel; s.dataSize = d.count; s.dictionary = 1 << 20
            var packed = [UInt8](repeating: 0, count: Benchmark.packedCapacity(s))
            var unpacked = [UInt8](repeating: 0, count: d.count)
            let (c, e, dd) = try Benchmark.round(s, data: d, packed: &packed, unpacked: &unpacked)
            XCTAssertLessThan(c, d.count / 2, m.label)   // compresses like ordinary text
            XCTAssertGreaterThan(e, 0); XCTAssertGreaterThan(dd, 0)
            XCTAssertGreaterThan(Benchmark.memoryPerThread(s), UInt64(d.count))
        }
        var small = BenchSettings(); small.dictionary = 1 << 20
        var large = small; large.dictionary = 64 << 20
        XCTAssertGreaterThan(Benchmark.memoryPerThread(large), Benchmark.memoryPerThread(small) + (300 << 20))
        large.threads = 4
        XCTAssertEqual(Benchmark.memoryNeeded(large), Benchmark.memoryPerThread(large) * 4)

        // Two threads until Stop.
        var s = BenchSettings(); s.method = .zstd; s.level = 1; s.threads = 2; s.dataSize = 200_000
        let run = BenchRun(s)
        run.start()
        let until = Date().addingTimeInterval(5)
        while run.snapshot().totals.allSatisfy({ $0.rounds < 2 }) && Date() < until { Thread.sleep(forTimeInterval: 0.05) }
        run.stop()
        while !run.isFinished && Date() < until { Thread.sleep(forTimeInterval: 0.02) }
        XCTAssertTrue(run.isFinished)
        let snap = run.snapshot()
        XCTAssertNil(snap.failure)
        let reading = BenchReading.between(Array(repeating: BenchTotals(), count: 2), snap.totals)
        XCTAssertGreaterThan(reading.compress, 0)
        XCTAssertGreaterThan(reading.decompress, reading.compress / 10)
        XCTAssertGreaterThan(reading.ratio, 2)
        XCTAssertGreaterThan(reading.overall, 0)
        XCTAssertTrue(Benchmark.Failure.mismatch.message.contains("memory"))
    }
}
