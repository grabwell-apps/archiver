import AppKit
import SwiftUI
import UniformTypeIdentifiers
import ArchiverCore

// MARK: The progress window (G-A2.21, G-A10.1–A10.12, G-A13.4)

struct JobsView: View {
    @ObservedObject var center: JobCenter
    var showErrors: (Job) -> Void
    var showLog: (Job) -> Void
    /// The rows' full height and the height the list has on screen, whenever either changes, so the window can grow
    /// to show every row.
    var heightsChanged: (_ content: CGFloat, _ visible: CGFloat) -> Void = { _, _ in }
    @State private var contentHeight: CGFloat = 0
    @State private var visibleHeight: CGFloat = 0

    var body: some View {
        VStack(spacing: 0) {
            if center.jobs.count > 1 {
                HStack(spacing: 10) {
                    Text(L("All jobs")).font(.caption).foregroundStyle(.secondary)
                    ProgressView(value: center.overallFraction).progressViewStyle(.linear)
                }
                .padding(.horizontal, 14).padding(.top, 10)
            }
            ScrollViewReader { proxy in
                ScrollView {
                    // Not lazy: every row is laid out, so the measured height is the whole list's.
                    VStack(spacing: 0) {
                        ForEach(center.jobs) { job in
                            VStack(spacing: 0) {
                                JobRow(job: job, center: center, showErrors: showErrors, showLog: showLog)
                                Divider()
                            }
                            .id(job.id)
                        }
                    }
                    .background(GeometryReader { g in
                        Color.clear.onAppear { contentHeight = g.size.height }
                            .onChange(of: g.size.height) { _, h in contentHeight = h }
                    })
                }
                .background(GeometryReader { g in
                    Color.clear.onAppear { visibleHeight = g.size.height }
                        .onChange(of: g.size.height) { _, h in visibleHeight = h }
                })
                .onChange(of: contentHeight) { _, _ in heightsChanged(contentHeight, visibleHeight) }
                .onChange(of: visibleHeight) { _, _ in heightsChanged(contentHeight, visibleHeight) }
                // A job just added is brought into view, after the window has had its chance to grow.
                .onChange(of: center.jobs.last?.id) { old, new in
                    guard let new, new != old else { return }
                    DispatchQueue.main.async {
                        withAnimation(.easeOut(duration: 0.2)) { proxy.scrollTo(new, anchor: .bottom) }
                    }
                }
            }
            .frame(minHeight: 90)
            Divider()
            HStack {
                Picker(L("When all jobs finish:"), selection: $center.whenDone) {
                    ForEach(PowerAction.allCases, id: \.self) { Text($0.label).tag($0) }
                }
                .fixedSize()
                .help(L("For this session only. A countdown lets you cancel before anything happens."))
                Spacer()
                Button(L("Clear")) { center.clearFinished() }
                    .disabled(!center.jobs.contains { $0.state.isFinished })
                    .help(L("Remove finished jobs from the list."))
            }
            .padding(10)
        }
        .frame(minWidth: 460, idealWidth: 560, maxWidth: .infinity, minHeight: 150, maxHeight: .infinity)
    }
}

struct JobRow: View {
    @ObservedObject var job: Job
    let center: JobCenter
    var showErrors: (Job) -> Void
    var showLog: (Job) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                icon
                Text(job.title).font(.headline).lineLimit(1).truncationMode(.middle)
                Spacer()
                if job.background && job.state.isActive {
                    Text(L("Background")).font(.caption2).padding(.horizontal, 5).background(Capsule().fill(.quaternary))
                }
            }
            if job.state.isFinished {
                finished
            } else {
                progress
            }
        }
        .padding(.horizontal, 14).padding(.vertical, 9)
        .contextMenu {
            Button(L("View Log")) { showLog(job) }
            if !job.log.problems.isEmpty { Button(L("Show Errors")) { showErrors(job) } }
        }
    }

    @ViewBuilder private var icon: some View {
        switch job.state {
        case .succeeded: Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
        case .warnings: Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.yellow)
        case .failed: Image(systemName: "xmark.octagon.fill").foregroundStyle(.red)
        case .stopped: Image(systemName: "stop.circle").foregroundStyle(.secondary)
        case .paused: Image(systemName: "pause.circle").foregroundStyle(.secondary)
        case .waiting: Image(systemName: "clock").foregroundStyle(.secondary)
        case .running:
            Image(systemName: job.kind == .compress ? "archivebox" : job.kind == .test ? "checkmark.shield" : job.kind == .update ? "pencil.and.list.clipboard" : "shippingbox")
                .foregroundStyle(.secondary)
        }
    }

    private var progress: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                ProgressView(value: job.state == .waiting ? 0 : job.fraction).progressViewStyle(.linear)
                if job.state == .running {
                    Button { center.pause(job) } label: { Image(systemName: "pause.fill") }
                        .buttonStyle(.borderless).help(L("Pause"))
                } else if job.state == .paused {
                    Button { center.resume(job) } label: { Image(systemName: "play.fill") }
                        .buttonStyle(.borderless).help(L("Resume"))
                }
                if job.state.isActive {
                    Button { center.setBackground(job, !job.background) } label: {
                        Image(systemName: job.background ? "tortoise.fill" : "tortoise")
                    }
                    .buttonStyle(.borderless)
                    .help(job.background ? L("Back to normal priority") : L("Run in the background at low priority"))
                }
                Button { center.stop(job) } label: { Image(systemName: "xmark.circle.fill") }
                    .buttonStyle(.borderless)
                    .help(job.state == .waiting ? L("Remove from the queue") : L("Stop. Nothing half-finished is left behind."))
            }
            TimelineView(.periodic(from: .now, by: 1)) { ctx in
                HStack {
                    Text(statusLine).lineLimit(1).truncationMode(.middle)
                    Spacer()
                    Text(numbers(at: ctx.date)).monospacedDigit().lineLimit(1)
                }
                .font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private var statusLine: String {
        switch job.state {
        case .waiting: return JobPhase.waiting.label
        case .paused: return L("Paused")
        default:
            let p = job.phase.label
            return job.currentName.isEmpty ? p : p + ": " + job.currentName
        }
    }

    private func numbers(at now: Date) -> String {
        guard job.state.isActive else { return "" }
        var parts: [String] = []
        if job.totalBytes > 0 { parts.append("\(Int(job.fraction * 100))%") }
        parts.append(Self.clock(job.elapsed(at: now)))
        if let left = job.remaining(at: now) { parts.append(L("%@ left", Self.clock(left))) }
        let v = job.speed(at: now)
        if v > 0 { parts.append(ByteFormat.string(Int64(v)) + "/s") }
        if job.entries > 0 { parts.append(fileCount(job.entries)) }
        return parts.joined(separator: " · ")
    }

    static func clock(_ t: TimeInterval) -> String {
        let s = Int(t.rounded())
        return s >= 3600 ? String(format: "%d:%02d:%02d", s / 3600, s / 60 % 60, s % 60) : String(format: "%d:%02d", s / 60, s % 60)
    }

    private var finished: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(job.summary).font(.callout).lineLimit(2)
            if !job.hint.isEmpty { Text(job.hint).font(.caption).foregroundStyle(.secondary).lineLimit(3) }
            HStack(spacing: 12) {
                if job.needsPermission {
                    Button(L("Open System Settings")) { center.gateway.open(PrivacyCheck.settingsURL) }
                }
                if !job.results.isEmpty && job.state != .stopped {
                    Button(L("Show in Finder")) { center.reveal(job) }
                }
                if job.kind == .extract && (job.state == .succeeded || job.state == .warnings) && !job.archiveTrashed {
                    Button(L("Move Archive to Trash")) { center.trashArchive(job) }
                }
                if !job.log.problems.isEmpty { Button(L("Show Errors")) { showErrors(job) } }
                Button(L("View Log")) { showLog(job) }
            }
            .buttonStyle(.link).font(.caption)
        }
    }
}

/// The progress window: one for all jobs. Height follows the rows up to the screen, then the list scrolls; the
/// width can grow (G-A13.4). While it's open it grows for new or taller rows (never shrinks under the user), and a
/// new job is scrolled into view. Closing it never stops jobs (G-A1.59); the Dock icon brings it back (G-A10.11).
final class JobsWindowController: NSWindowController, NSWindowDelegate {
    let center: JobCenter
    private var errorWindows: [UUID: NSWindow] = [:]
    private var logWindows: [UUID: NSWindow] = [:]
    /// The last measured height of all rows, and of everything around the list (title bar, overall bar, bottom bar).
    private var lastContent: CGFloat = 0
    private var lastChrome: CGFloat = 0

    init(center: JobCenter) {
        self.center = center
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 560, height: 200),
                         styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: true)
        w.title = L("Jobs")
        w.isReleasedWhenClosed = false
        w.setFrameAutosaveName("Jobs")
        w.contentMinSize = NSSize(width: 460, height: 150)
        super.init(window: w)
        w.delegate = self
        w.contentViewController = NSHostingController(rootView: JobsView(center: center,
            showErrors: { [weak self] in self?.showErrors($0) }, showLog: { [weak self] in self?.showLog($0) },
            heightsChanged: { [weak self] content, visible in self?.heightsChanged(content: content, visible: visible) }))
    }
    required init?(coder: NSCoder) { nil }

    func present() {
        guard let w = window else { return }
        if !w.isVisible {
            // The saved frame gives the place and width; the height then follows the rows (restoring the saved frame
            // after fitting used to cut the bottom row off).
            if !w.setFrameUsingName("Jobs") { WindowPlacement.place(w) }
            fitHeight()
            WindowPlacement.clamp(w)
        }
        w.orderFront(nil)
    }

    /// Tall enough for the rows, never taller than the screen: from the last measurement when there is one, else
    /// from an estimate per row (the window then grows once the rows are measured).
    func fitHeight() {
        guard let w = window, let screen = w.screen ?? WindowPlacement.activeScreen else { return }
        let rows = max(1, center.jobs.count)
        let want = lastContent > 0 ? lastContent + lastChrome
            : CGFloat(rows) * 96 + (rows > 1 ? 30 : 0) + 80
        w.setFrame(Self.frame(w.frame, height: max(want, 150 + 28), in: screen.visibleFrame), display: true)
    }

    /// The list measured itself: while the window is open, grow it so no row is cut off.
    private func heightsChanged(content: CGFloat, visible: CGFloat) {
        guard let w = window, visible > 0 else { return }
        lastContent = content
        lastChrome = w.frame.height - visible
        guard w.isVisible, !w.inLiveResize, content > visible + 0.5,
              let screen = w.screen ?? WindowPlacement.activeScreen else { return }
        // After this layout pass (changing the frame from inside one makes SwiftUI lay out again mid-pass), to the
        // height the latest measurement asks for: several rows arriving at once queue several of these, and adding
        // each one's difference would grow the window more than once.
        DispatchQueue.main.async { [weak self] in
            guard let self, w.isVisible else { return }
            let want = (self.lastContent + self.lastChrome).rounded(.up)
            let f = Self.frame(w.frame, height: want, in: screen.visibleFrame)
            if f.height > w.frame.height + 0.5 { w.setFrame(f, display: true) }
        }
    }

    /// `f` at height `h` (at most the screen's), keeping its top edge where it can and staying on the screen.
    static func frame(_ f: NSRect, height h: CGFloat, in screen: NSRect) -> NSRect {
        var r = f
        r.size.height = min(h, screen.height)
        r.origin.y = f.maxY - r.height
        if r.minY < screen.minY { r.origin.y = screen.minY }
        if r.maxY > screen.maxY { r.origin.y = screen.maxY - r.height }
        return r
    }

    func showErrors(_ job: Job) {
        if let w = errorWindows[job.id] { w.makeKeyAndOrderFront(nil); return }
        let view = ErrorListView(job: job, stop: { [weak self] in self?.center.stop(job) }, close: { [weak self] in
            self?.errorWindows[job.id]?.close()
        })
        let w = Self.textWindow(title: L("Errors: %@", job.title), view: view, size: NSSize(width: 560, height: 360))
        errorWindows[job.id] = w
        w.makeKeyAndOrderFront(nil)
    }

    func showLog(_ job: Job) {
        if let w = logWindows[job.id] { w.makeKeyAndOrderFront(nil); return }
        let w = Self.textWindow(title: L("Log: %@", job.title), view: JobLogView(job: job), size: NSSize(width: 620, height: 420))
        logWindows[job.id] = w
        w.makeKeyAndOrderFront(nil)
    }

    /// Resizable windows whose list or text fills them and scrolls (G-A13.9).
    static func textWindow<V: View>(title: String, view: V, size: NSSize) -> NSWindow {
        let w = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.titled, .closable, .resizable, .miniaturizable],
                         backing: .buffered, defer: true)
        w.title = title
        w.isReleasedWhenClosed = false
        w.contentMinSize = NSSize(width: 360, height: 200)
        w.contentViewController = NSHostingController(rootView: view)
        w.setContentSize(size)
        WindowPlacement.place(w)
        return w
    }
}

/// All errors and warnings of one job, with Copy, Stop and Close (G-A10.31, G-A10.32).
struct ErrorListView: View {
    @ObservedObject var job: Job
    var stop: () -> Void
    var close: () -> Void

    var body: some View {
        let problems = job.log.problems
        VStack(spacing: 0) {
            List(Array(problems.enumerated()), id: \.offset) { _, l in
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Image(systemName: l.kind == .error ? "xmark.octagon.fill" : "exclamationmark.triangle.fill")
                        .foregroundStyle(l.kind == .error ? .red : .yellow)
                    Text(l.text).textSelection(.enabled)
                }
            }
            if let more = job.log.hiddenNote {
                Text(more).font(.caption).foregroundStyle(.secondary).padding(.vertical, 4)
            }
            Divider()
            HStack {
                Button(L("Copy")) {
                    let text = problems.map(JobLog.format).joined(separator: "\n") + (job.log.hiddenNote.map { "\n" + $0 } ?? "")
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(text, forType: .string)
                }
                if job.state.isActive { Button(L("Stop Job"), action: stop) }
                Spacer()
                Button(L("Close"), action: close).keyboardShortcut(.cancelAction)
            }
            .padding(10)
        }
    }
}

/// One job's log: every step and message, with its inputs and outputs; find, copy and save (G-A10.38).
struct JobLogView: View {
    @ObservedObject var job: Job
    var body: some View {
        VStack(spacing: 0) {
            LogTextView(text: fullText)
            Divider()
            HStack {
                Button(L("Copy")) {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(fullText, forType: .string)
                }
                Button(L("Save…")) { save() }
                if let f = job.logFile {
                    Button(L("Show Log File")) { NSWorkspace.shared.activateFileViewerSelecting([f]) }
                }
                Spacer()
                Text(L("Find with ⌘F")).font(.caption).foregroundStyle(.secondary)
            }
            .padding(10)
        }
    }

    private var fullText: String {
        var parts = [L("Input: %@", job.item.path)]
        if !job.results.isEmpty { parts.append(L("Output: %@", job.results.map(\.path).joined(separator: ", "))) }
        parts.append("")
        parts.append(job.log.text)
        if !job.summary.isEmpty { parts.append(""); parts.append(job.summary) }
        return parts.joined(separator: "\n")
    }

    private func save() {
        let p = NSSavePanel()
        p.nameFieldStringValue = SafePath.cleanLeaf(job.title) + ".log"
        p.allowedContentTypes = [.log, .plainText]
        if p.runModal() == .OK, let u = p.url { try? fullText.write(to: u, atomically: true, encoding: .utf8) }
    }
}

/// Read-only text with a find bar, where absolute paths are links that show the item in Finder (G-A10.39).
struct LogTextView: NSViewRepresentable {
    var text: String

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSTextView.scrollableTextView()
        let tv = scroll.documentView as! NSTextView
        tv.isEditable = false
        tv.isSelectable = true
        tv.usesFindBar = true
        tv.isIncrementalSearchingEnabled = true
        tv.font = .monospacedSystemFont(ofSize: NSFont.smallSystemFontSize, weight: .regular)
        tv.textContainerInset = NSSize(width: 6, height: 6)
        tv.delegate = context.coordinator
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let tv = scroll.documentView as? NSTextView, tv.string != text else { return }
        tv.textStorage?.setAttributedString(Self.linked(text))
    }

    static let pathPattern = try! NSRegularExpression(pattern: "(/(?:Users|Volumes|Applications|private|tmp)/[^\\n()“”]+?)(?=\\s\\(|\\)|”|\\n|$)")

    static func linked(_ text: String) -> NSAttributedString {
        let s = NSMutableAttributedString(string: text, attributes: [
            .font: NSFont.monospacedSystemFont(ofSize: NSFont.smallSystemFontSize, weight: .regular),
            .foregroundColor: NSColor.textColor,
        ])
        let ns = text as NSString
        for m in pathPattern.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
            let path = ns.substring(with: m.range(at: 1)).trimmingCharacters(in: .whitespaces)
            s.addAttribute(.link, value: URL(fileURLWithPath: path), range: m.range(at: 1))
        }
        return s
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    final class Coordinator: NSObject, NSTextViewDelegate {
        func textView(_ textView: NSTextView, clickedOnLink link: Any, at charIndex: Int) -> Bool {
            guard let u = link as? URL, u.isFileURL else { return false }
            if FileManager.default.fileExists(atPath: u.path) {
                NSWorkspace.shared.activateFileViewerSelecting([u])
            } else {
                NSSound.beep()
            }
            return true
        }
    }
}

// MARK: Saved logs (G-A7.13, G-A10.39)

final class TranscriptModel: ObservableObject {
    let store: LogStore
    @Published var files: [URL] = []
    @Published var selected: URL?
    @Published var text = ""

    init(store: LogStore) {
        self.store = store
        reload()
    }

    func reload() {
        files = store.files()
        if selected == nil || !files.contains(where: { $0 == selected }) { selected = files.first }
        load()
    }

    func load() {
        text = selected.flatMap { try? String(contentsOf: $0, encoding: .utf8) } ?? L("No saved logs yet.")
    }

    func clear(_ age: TimeInterval?) {
        store.clear(olderThan: age)
        selected = nil
        reload()
    }
}

struct TranscriptView: View {
    @ObservedObject var model: TranscriptModel
    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Picker(L("Log:"), selection: $model.selected) {
                    ForEach(model.files, id: \.self) { Text($0.deletingPathExtension().lastPathComponent).tag(Optional($0)) }
                }
                .frame(maxWidth: 320)
                .onReceive(model.$selected.dropFirst()) { _ in DispatchQueue.main.async { model.load() } }
                Button { model.reload() } label: { Image(systemName: "arrow.clockwise") }.help(L("Reload"))
                Spacer()
                Menu(L("Clear Logs")) {
                    Button(L("Older Than a Week")) { model.clear(7 * 86_400) }
                    Button(L("Older Than a Month")) { model.clear(30 * 86_400) }
                    Divider()
                    Button(L("All Logs")) { model.clear(nil) }
                }
                .fixedSize()
                Button(L("Show in Finder")) {
                    try? FileManager.default.createDirectory(at: model.store.folder, withIntermediateDirectories: true)
                    NSWorkspace.shared.activateFileViewerSelecting([model.selected ?? model.store.folder])
                }
            }
            .padding(10)
            Divider()
            LogTextView(text: model.text)
        }
        .frame(minWidth: 480, minHeight: 260)
    }
}

// MARK: Dock icon (G-A10.12)

/// Draws the app icon with a progress bar and, after a failure, a red mark. The badge shows the jobs left.
final class DockTile {
    private let view = DockTileView()

    func show(_ st: DockState) {
        let tile = NSApp.dockTile
        tile.badgeLabel = st.badge.isEmpty ? nil : st.badge
        if st.fraction == nil && !st.failed {
            if tile.contentView != nil { tile.contentView = nil; tile.display() }
            return
        }
        view.fraction = st.fraction
        view.failed = st.failed
        view.frame = NSRect(origin: .zero, size: tile.size)
        tile.contentView = view
        tile.display()
    }
}

final class DockTileView: NSView {
    var fraction: Double?
    var failed = false

    override func draw(_ dirtyRect: NSRect) {
        NSApp.applicationIconImage?.draw(in: bounds)
        if let f = fraction {
            let bar = NSRect(x: bounds.width * 0.1, y: bounds.height * 0.08, width: bounds.width * 0.8, height: bounds.height * 0.1)
            NSColor.black.withAlphaComponent(0.55).setFill()
            NSBezierPath(roundedRect: bar, xRadius: bar.height / 2, yRadius: bar.height / 2).fill()
            var fill = bar.insetBy(dx: 2, dy: 2)
            fill.size.width = max(fill.height, fill.width * CGFloat(f))
            NSColor.white.setFill()
            NSBezierPath(roundedRect: fill, xRadius: fill.height / 2, yRadius: fill.height / 2).fill()
        }
        if failed {
            let d = bounds.width * 0.26
            let dot = NSRect(x: bounds.width * 0.04, y: bounds.height - d - bounds.height * 0.04, width: d, height: d)
            NSColor.systemRed.setFill()
            NSBezierPath(ovalIn: dot).fill()
            let mark = NSAttributedString(string: "!", attributes: [.font: NSFont.boldSystemFont(ofSize: d * 0.75), .foregroundColor: NSColor.white])
            let sz = mark.size()
            mark.draw(at: NSPoint(x: dot.midX - sz.width / 2, y: dot.midY - sz.height / 2))
        }
    }
}
