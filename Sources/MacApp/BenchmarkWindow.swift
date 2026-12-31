import AppKit
import ArchiverCore
import SwiftUI

/// Tools › Benchmark… (G-A7.5, G-A13.12, G-A13.33): method, level, dictionary and threads; a warning before it starts;
/// readings refreshed once a second until Stop; Restart; Copy Results.
final class BenchmarkModel: ObservableObject {
    let settings: SettingsModel
    let gateway: SystemGateway

    @Published var bench: BenchSettings { didSet { settings.value.benchmark = bench } }
    @Published private(set) var running = false
    @Published private(set) var current = BenchReading()
    @Published private(set) var result = BenchReading()
    @Published private(set) var cpuPercent = 0.0
    @Published private(set) var elapsed = 0.0
    @Published private(set) var failure: String?

    private var run: BenchRun?
    private var timer: Timer?
    private var last: [BenchTotals] = []
    private var startedAt = Date()
    private var lastTick = Date()
    private var lastCPU = 0.0

    init(settings: SettingsModel, gateway: SystemGateway) {
        self.settings = settings
        self.gateway = gateway
        var b = settings.value.benchmark
        b.threads = max(1, min(b.threads, Self.cores))
        if !b.method.levels.contains(b.level) { b.level = b.method.defaultLevel }
        bench = b
    }

    static var cores: Int { max(1, ProcessInfo.processInfo.activeProcessorCount) }
    static var memory: UInt64 { ProcessInfo.processInfo.physicalMemory }

    var memoryText: String { ByteFormat.string(Int64(clamping: Benchmark.memoryNeeded(bench))) }
    var tooMuchMemory: Bool { Benchmark.memoryNeeded(bench) > Self.memory / 2 }

    func setMethod(_ m: BenchMethod) {
        guard m != bench.method else { return }
        bench.method = m
        bench.level = m.defaultLevel
    }

    /// Start, after the warning (G-A7.5); `confirmed` skips it (Restart, tests).
    func start(confirmed: Bool = false) {
        if !confirmed {
            var text = L("It keeps %d of the Mac's %d cores busy and uses about %@ of memory until you click Stop. Other apps may slow down meanwhile.",
                         bench.threads, Self.cores, memoryText)
            if tooMuchMemory {
                text += "\n\n" + L("That's more than half of this Mac's memory (%@): fewer threads or a smaller dictionary are safer.",
                                   ByteFormat.string(Int64(clamping: Self.memory)))
            }
            guard gateway.ask(Question(title: L("Start the benchmark?"), text: text, buttons: [L("Start"), L("Cancel")], warning: tooMuchMemory)) == 0 else { return }
        }
        stop()
        failure = nil
        current = BenchReading(); result = BenchReading()
        let r = BenchRun(bench)
        run = r
        last = Array(repeating: BenchTotals(), count: max(1, bench.threads))
        startedAt = Date(); lastTick = startedAt; lastCPU = ProcessCPU.seconds()
        elapsed = 0; cpuPercent = 0
        running = true
        r.start()
        let t = Timer(timeInterval: 1, repeats: true) { [weak self] _ in self?.tick() }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    func restart() { start(confirmed: true) }

    func stop() {
        run?.stop()
        timer?.invalidate(); timer = nil
        if running { tick() }
        running = false
    }

    /// Once a second (G-A13.33).
    func tick() {
        guard let run else { return }
        let now = Date()
        let snap = run.snapshot()
        let cpu = ProcessCPU.seconds()
        let wall = now.timeIntervalSince(lastTick)
        if wall > 0 { cpuPercent = (cpu - lastCPU) / wall * 100 }
        lastCPU = cpu; lastTick = now
        let c = BenchReading.between(last, snap.totals)
        if c.rounds > 0 { current = c; last = snap.totals }
        result = BenchReading.between(Array(repeating: BenchTotals(), count: snap.totals.count), snap.totals)
        elapsed = now.timeIntervalSince(startedAt)
        if let f = snap.failure {
            failure = f.message
            timer?.invalidate(); timer = nil
            running = false
        }
    }

    func mbs(_ v: Double) -> String { v > 0 ? String(format: "%.1f MB/s", v) : "–" }

    var resultsText: String {
        var lines = [L("{app} benchmark")]
        lines.append(L("Method: %@, level %d", bench.method.label, bench.level) + (bench.method.hasDictionary ? ", " + L("dictionary %@", ByteFormat.string(Int64(bench.dictionary))) : ""))
        lines.append(L("Threads: %d of %d cores; test data %@ per thread", bench.threads, Self.cores, ByteFormat.string(Int64(bench.dataSize))))
        lines.append(L("Compressing: %@ (last second %@)", mbs(result.compress), mbs(current.compress)))
        lines.append(L("Decompressing: %@ (last second %@)", mbs(result.decompress), mbs(current.decompress)))
        lines.append(L("Ratio: %@ to 1; overall %@; %d rounds in %@ s", String(format: "%.2f", result.ratio), mbs(result.overall), result.rounds, String(format: "%.0f", elapsed)))
        lines.append("macOS " + ProcessInfo.processInfo.operatingSystemVersionString + ", " + Self.machine)
        if let failure { lines.append(failure) }
        return lines.joined(separator: "\n")
    }

    static var machine: String {
        var size = 0
        sysctlbyname("hw.model", nil, &size, nil, 0)
        var b = [CChar](repeating: 0, count: max(1, size))
        sysctlbyname("hw.model", &b, &size, nil, 0)
        return String(cString: b)
    }

    func copyResults() { gateway.copyText(resultsText) }
}

struct BenchmarkView: View {
    @ObservedObject var m: BenchmarkModel

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Form {
                Picker(L("Method:"), selection: Binding(get: { m.bench.method }, set: { m.setMethod($0) })) {
                    ForEach(BenchMethod.allCases, id: \.self) { Text($0.label).tag($0) }
                }
                Stepper(value: $m.bench.level, in: m.bench.method.levels) { Text(L("Level: %d", m.bench.level)) }
                if m.bench.method.hasDictionary {
                    Picker(L("Dictionary:"), selection: $m.bench.dictionary) {
                        ForEach(BenchSettings.dictionaries, id: \.self) { Text(ByteFormat.string(Int64($0))).tag($0) }
                    }
                }
                Stepper(value: $m.bench.threads, in: 1...BenchmarkModel.cores) { Text(L("Threads: %d of %d", m.bench.threads, BenchmarkModel.cores)) }
                Text(L("Memory: about %@", m.memoryText)).foregroundStyle(m.tooMuchMemory ? .orange : .secondary)
            }
            .disabled(m.running)

            Grid(alignment: .leading, horizontalSpacing: 18, verticalSpacing: 6) {
                GridRow {
                    Text("")
                    Text(L("Last second")).foregroundStyle(.secondary)
                    Text(L("Result")).foregroundStyle(.secondary)
                }
                GridRow { Text(L("Compressing")); Text(m.mbs(m.current.compress)).monospacedDigit(); Text(m.mbs(m.result.compress)).monospacedDigit().bold() }
                GridRow { Text(L("Decompressing")); Text(m.mbs(m.current.decompress)).monospacedDigit(); Text(m.mbs(m.result.decompress)).monospacedDigit().bold() }
                GridRow { Text(L("Ratio")); Text(m.current.ratio > 0 ? String(format: "%.2f : 1", m.current.ratio) : "–"); Text(m.result.ratio > 0 ? String(format: "%.2f : 1", m.result.ratio) : "–") }
                GridRow { Text(L("CPU usage")); Text(m.running ? String(format: "%.0f %%", m.cpuPercent) : "–").monospacedDigit(); Text("") }
                GridRow { Text(L("Overall")); Text(""); Text(m.mbs(m.result.overall)).monospacedDigit().bold() }
                GridRow { Text(L("Rounds")); Text(""); Text("\(m.result.rounds)  ·  " + String(format: "%.0f s", m.elapsed)).monospacedDigit() }
            }
            Text(L("Overall is the geometric mean of both speeds. Compare runs made with the same settings."))
                .font(.caption).foregroundStyle(.secondary)
            if let f = m.failure {
                Label(f, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
            HStack {
                Button(L("Copy Results")) { m.copyResults() }.disabled(m.result.rounds == 0)
                Spacer()
                if m.running {
                    Button(L("Restart")) { m.restart() }
                    Button(L("Stop")) { m.stop() }.keyboardShortcut(.cancelAction)
                } else {
                    Button(L("Start")) { m.start() }.keyboardShortcut(.defaultAction)
                }
            }
        }
        .padding(18)
        .frame(minWidth: 520, minHeight: 420)
    }
}
