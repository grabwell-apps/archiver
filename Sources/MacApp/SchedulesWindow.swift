import AppKit
import SwiftUI
import ArchiverCore

/// Tools › Scheduled Archiving… (G-A12.4): saved compress jobs that macOS starts at their times, also when the app
/// isn't open. Each task has a LaunchAgent that runs the command-line tool's `run-task`.
final class SchedulesModel: ObservableObject {
    let store: ScheduleStore
    let gateway: SystemGateway
    let staging: StagingRegistry
    /// The command-line tool inside the app; nil when the app isn't running from its bundle.
    var tool: URL?
    @Published var tasks: [ScheduleTask] = []
    @Published var selection: String?
    @Published var editing: ScheduleTask?
    @Published var message: String?
    @Published var running: Set<String> = []

    init(store: ScheduleStore, gateway: SystemGateway, staging: StagingRegistry, tool: URL?) {
        self.store = store
        self.gateway = gateway
        self.staging = staging
        self.tool = tool
        reload()
    }

    /// Reads the tasks again (runs started by macOS change their last run). A selection whose task is gone is
    /// cleared, so Edit, Run Now and Remove turn off (desk test: they stayed on after Remove All).
    func reload() {
        let fresh = store.load()
        if fresh != tasks { tasks = fresh }
        if let s = selection, !fresh.contains(where: { $0.id == s }) { selection = nil }
    }

    var prefix: String { AppIdentity.bundleID + ".task." }

    /// Saves a new or changed task and installs, updates or removes its macOS task.
    @discardableResult
    func save(_ t: ScheduleTask) -> Bool {
        if let p = t.problem { message = p; return false }
        var all = store.load()
        if let i = all.firstIndex(where: { $0.id == t.id }) { all[i] = t } else { all.append(t) }
        do { try store.save(all) } catch { message = error.localizedDescription; return false }
        reload()
        if let problem = syncAgent(t) {
            message = L("“%@” was saved, but macOS didn't take its schedule: %@", t.name, problem)
            return true
        }
        message = t.enabled ? L("Schedule created: “%@” runs %@.", t.name, t.when.summary.lowercasedFirst)
                            : L("“%@” was saved, turned off.", t.name)
        return true
    }

    /// The task's LaunchAgent matches the task: present and current when on, gone when off.
    @discardableResult
    func syncAgent(_ t: ScheduleTask) -> String? {
        let label = t.label()
        guard t.enabled else {
            if gateway.agentPlist(label: label) != nil { gateway.removeAgent(label: label) }
            return nil
        }
        guard let tool else { return L("{app} must run from its app bundle to schedule tasks.") }
        let plist = ScheduleAgent.plist(for: t, tool: tool.path)
        if gateway.agentPlist(label: label) == plist { return nil }
        return gateway.installAgent(label: label, plist: plist)
    }

    /// At launch: every task's agent is current (the app may have moved), agents without a task are removed.
    func syncAll() {
        let all = store.load()
        for t in all { syncAgent(t) }
        let ids = Set(all.map { prefix + $0.id })
        for label in gateway.agentLabels(prefix: prefix) where !ids.contains(label) { gateway.removeAgent(label: label) }
    }

    func setEnabled(_ id: String, _ on: Bool) {
        guard var t = tasks.first(where: { $0.id == id }) else { return }
        t.enabled = on
        if on, case .once(let d) = t.when, d < Date() { message = L("Choose a time in the future."); editing = t; return }
        save(t)
    }

    func remove(_ id: String) {
        guard let t = tasks.first(where: { $0.id == id }) else { return }
        let q = Question(title: L("Remove “%@”?", t.name), text: L("The task stops running. Archives it already made stay where they are."),
                         buttons: [L("Cancel"), L("Remove")], warning: true)
        guard gateway.ask(q) == 1 else { return }
        gateway.removeAgent(label: t.label())
        try? store.save(store.load().filter { $0.id != id })
        reload()
        message = L("“%@” was removed.", t.name)
    }

    /// Removes every task and every macOS task of this app (also before uninstalling).
    func removeAll() {
        let q = Question(title: L("Remove all scheduled tasks?"), text: L("Nothing runs on a schedule any more. Archives already made stay where they are."),
                         buttons: [L("Cancel"), L("Remove All")], warning: true)
        guard gateway.ask(q) == 1 else { return }
        for label in Set(gateway.agentLabels(prefix: prefix) + tasks.map { $0.label() }) { gateway.removeAgent(label: label) }
        try? store.save([])
        reload()
        message = L("All scheduled tasks were removed.")
    }

    /// Run Now: the same run as a scheduled one, here in the app.
    func runNow(_ id: String, done: (() -> Void)? = nil) {
        guard let t = tasks.first(where: { $0.id == id }), !running.contains(id) else { return }
        running.insert(id)
        let staging = self.staging, store = self.store, gateway = self.gateway
        DispatchQueue.global(qos: .utility).async {
            let started = Date()
            var result: (ok: Bool, text: String)
            do {
                let o = try ScheduledRun.run(t, staging: staging, trash: { try gateway.trash($0) }, now: started)
                var text = L("Made “%@”.", o.archive.lastPathComponent)
                if !o.removed.isEmpty { text += " " + L("%d older archives moved to the Trash.", o.removed.count) }
                if !o.skipped.isEmpty { text += " " + L("%@ left out.", itemCount(o.skipped.count)) }
                result = (o.skipped.isEmpty, text)
            } catch {
                result = (false, (error as? ArchiveError)?.message ?? error.localizedDescription)
            }
            store.update(id) { $0.lastRun = started.timeIntervalSince1970; $0.lastOK = result.ok; $0.lastResult = result.text }
            DispatchQueue.main.async { [weak self] in
                self?.running.remove(id)
                self?.reload()
                self?.message = result.text
                done?()
            }
        }
    }

    func newTask() -> ScheduleTask {
        var t = ScheduleTask()
        t.name = L("Backup")
        t.destination = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first?.path ?? ""
        return t
    }
}

extension String {
    var lowercasedFirst: String { prefix(1).lowercased() + dropFirst() }
}

struct SchedulesView: View {
    @ObservedObject var model: SchedulesModel

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if model.tasks.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "calendar.badge.clock").font(.largeTitle).foregroundStyle(.secondary)
                    Text(L("No scheduled tasks")).font(.headline)
                    Text(L("A task compresses chosen files and folders at set times, into a new dated archive each time."))
                        .foregroundStyle(.secondary).multilineTextAlignment(.center)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List(selection: $model.selection) {
                    ForEach(model.tasks) { t in row(t).tag(t.id) }
                }
                .frame(minHeight: 160)
            }
            if let m = model.message { Text(m).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true) }
            HStack {
                Button { model.editing = model.newTask() } label: { Label(L("New Task…"), systemImage: "plus") }
                Button(L("Edit…")) { model.editing = model.tasks.first { $0.id == model.selection } }.disabled(model.selection == nil)
                Button(L("Run Now")) { if let s = model.selection { model.runNow(s) } }
                    .disabled(model.selection == nil || model.running.contains(model.selection ?? ""))
                Button(L("Remove…")) { if let s = model.selection { model.remove(s) } }.disabled(model.selection == nil)
                Spacer()
                HelpButton(page: .schedules)
                Button(L("Remove All…")) { model.removeAll() }.disabled(model.tasks.isEmpty)
            }
        }
        .padding()
        .frame(minWidth: 560, idealWidth: 620, minHeight: 300, idealHeight: 380)
        // Runs that macOS starts on schedule happen in the command-line tool: show them while the window is open.
        .onReceive(Timer.publish(every: 5, on: .main, in: .common).autoconnect()) { _ in
            if (NSApp.delegate as? AppDelegate)?.schedulesWindow?.isVisible == true { model.reload() }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { _ in model.reload() }
        .sheet(item: $model.editing) { t in
            TaskEditor(task: t, model: model)
        }
    }

    func row(_ t: ScheduleTask) -> some View {
        HStack(alignment: .top) {
            Toggle("", isOn: Binding(get: { t.enabled }, set: { model.setEnabled(t.id, $0) })).labelsHidden()
            VStack(alignment: .leading, spacing: 2) {
                Text(t.name).bold()
                Text(t.when.summary + " · " + t.format.displayName + " · " + (t.destination as NSString).abbreviatingWithTildeInPath)
                    .font(.caption).foregroundStyle(.secondary)
                if model.running.contains(t.id) {
                    Text(L("Running…")).font(.caption)
                } else if let r = t.lastResult, let when = t.lastRun {
                    Label(Date(timeIntervalSince1970: when).formatted(date: .abbreviated, time: .shortened) + ": " + r,
                          systemImage: t.lastOK == true ? "checkmark.circle" : "exclamationmark.triangle")
                        .font(.caption).foregroundStyle(t.lastOK == true ? Color.secondary : Color.orange)
                }
            }
        }
        .contextMenu {
            Button(L("Edit…")) { model.editing = t }
            Button(L("Run Now")) { model.runNow(t.id) }
            Button(L("Remove…")) { model.remove(t.id) }
        }
    }
}

/// Making or changing one task.
struct TaskEditor: View {
    @State var task: ScheduleTask
    @ObservedObject var model: SchedulesModel
    @Environment(\.dismiss) private var dismiss
    @State private var kind: ScheduleWhen.Kind = .daily
    @State private var time = Calendar.current.date(bySettingHour: 18, minute: 0, second: 0, of: Date()) ?? Date()
    @State private var once = Date().addingTimeInterval(3600)
    @State private var minute = 0
    @State private var weekday = 2
    @State private var day = 1
    @State private var problem: String?

    static let formats: [CreateFormat] = [.zip, .sevenZip, .tarGz, .tarXz, .tarZst, .tarBz2, .tar]

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Form {
                TextField(L("Name:"), text: $task.name)
                Section(L("Items to compress")) {
                    if task.items.isEmpty { Text(L("None yet")).foregroundStyle(.secondary) }
                    ForEach(task.items, id: \.self) { p in
                        HStack {
                            Text((p as NSString).abbreviatingWithTildeInPath).lineLimit(1).truncationMode(.middle)
                            Spacer()
                            Button { task.items.removeAll { $0 == p } } label: { Image(systemName: "minus.circle") }.buttonStyle(.borderless)
                        }
                    }
                    Button(L("Add…")) {
                        for u in model.gateway.chooseFiles(message: L("Choose files and folders to compress on a schedule."), folders: true, prompt: L("Add"))
                        where !task.items.contains(u.path) { task.items.append(u.path) }
                    }
                }
                Section(L("Archives")) {
                    HStack {
                        Text(L("Put them in:"))
                        Text(task.destination.isEmpty ? L("Not chosen") : (task.destination as NSString).abbreviatingWithTildeInPath)
                            .lineLimit(1).truncationMode(.middle).foregroundStyle(.secondary)
                        Spacer()
                        Button(L("Choose…")) {
                            if let u = model.gateway.chooseFolder(message: L("Choose where the archives go.")) { task.destination = u.path }
                        }
                    }
                    TextField(L("Name before the date:"), text: $task.archiveName, prompt: Text(task.name))
                    Picker(L("Format:"), selection: $task.format) {
                        ForEach(Self.formats, id: \.self) { Text($0.displayName).tag($0) }
                    }
                    Picker(L("Compression:"), selection: $task.level) {
                        ForEach(CompressionLevel.allCases, id: \.self) { Text($0.label).tag($0) }
                    }
                    Stepper(value: $task.keepLast, in: 0...999) {
                        Text(task.keepLast == 0 ? L("Keep every archive") : L("Keep the last %d archives", task.keepLast))
                    }
                    Toggle(L("Leave out Mac-only files (.DS_Store, ._ files)"), isOn: $task.excludeJunk)
                }
                Section(L("When")) {
                    Picker(L("Run:"), selection: $kind) {
                        ForEach(ScheduleWhen.Kind.allCases, id: \.self) { Text(ScheduleWhen.label($0)).tag($0) }
                    }
                    switch kind {
                    case .once: DatePicker(L("On:"), selection: $once, in: Date()...)
                    case .hourly: Stepper(value: $minute, in: 0...59) { Text(L("At %02d minutes past the hour", minute)) }
                    case .daily: DatePicker(L("At:"), selection: $time, displayedComponents: .hourAndMinute)
                    case .weekly:
                        Picker(L("On:"), selection: $weekday) {
                            ForEach(1...7, id: \.self) { Text(Calendar.current.weekdaySymbols[$0 - 1]).tag($0) }
                        }
                        DatePicker(L("At:"), selection: $time, displayedComponents: .hourAndMinute)
                    case .monthly:
                        Stepper(value: $day, in: 1...28) { Text(L("On day %d of the month", day)) }
                        DatePicker(L("At:"), selection: $time, displayedComponents: .hourAndMinute)
                    case .atLogin: EmptyView()
                    }
                    Hint(L("Runs even when {app} isn't open; a Mac that was asleep runs it when it wakes. Tasks can't keep passwords, so their archives aren't encrypted."))
                }
            }
            .formStyle(.grouped)
            if let p = problem { Text(p).font(.callout).foregroundStyle(.orange) }
            HStack {
                HelpButton(page: .schedules)
                Spacer()
                Button(L("Cancel")) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(L("Save")) {
                    var t = task
                    t.when = when
                    if let p = t.problem { problem = p; return }
                    if model.save(t) { dismiss() } else { problem = model.message }
                }
                .keyboardShortcut(.defaultAction)
            }
            .padding([.horizontal, .bottom])
        }
        .frame(minWidth: 520, idealWidth: 560, minHeight: 480, idealHeight: 620)
        .onAppear(perform: load)
    }

    var when: ScheduleWhen {
        let c = Calendar.current.dateComponents([.hour, .minute], from: time)
        let h = c.hour ?? 18, m = c.minute ?? 0
        switch kind {
        case .once: return .once(once)
        case .hourly: return .hourly(minute: minute)
        case .daily: return .daily(hour: h, minute: m)
        case .weekly: return .weekly(weekday: weekday, hour: h, minute: m)
        case .monthly: return .monthly(day: day, hour: h, minute: m)
        case .atLogin: return .atLogin
        }
    }

    func load() {
        kind = task.when.kind
        func setTime(_ h: Int, _ m: Int) { time = Calendar.current.date(bySettingHour: h, minute: m, second: 0, of: Date()) ?? time }
        switch task.when {
        case .once(let d): once = max(d, Date().addingTimeInterval(60))
        case .hourly(let m): minute = m
        case .daily(let h, let m): setTime(h, m)
        case .weekly(let w, let h, let m): weekday = w; setTime(h, m)
        case .monthly(let d, let h, let m): day = d; setTime(h, m)
        case .atLogin: break
        }
    }
}

extension AppDelegate {
    /// The command-line tool inside the running app, which the macOS tasks start.
    var bundledTool: URL? {
        let b = Bundle.main.bundleURL
        guard b.pathExtension == "app" else { return nil }
        let u = b.appendingPathComponent("Contents/MacOS/" + AppIdentity.cliName)
        return FileManager.default.isExecutableFile(atPath: u.path) ? u : nil
    }

    @objc func showSchedules(_ sender: Any?) {
        schedules.reload()
        if SelfTest.isRunning { return }
        if schedulesWindow == nil {
            let w = NSWindow(contentViewController: NSHostingController(rootView: SchedulesView(model: schedules)))
            w.title = L("Scheduled Archiving")
            w.styleMask = [.titled, .closable, .miniaturizable, .resizable]
            w.isReleasedWhenClosed = false
            w.setFrameAutosaveName("Schedules")
            if !w.setFrameUsingName("Schedules") { w.center() }
            schedulesWindow = w
        }
        schedulesWindow?.makeKeyAndOrderFront(nil)
    }
}
