import AppKit
import SwiftUI
import ArchiverCore

/// File › Assistant… (G-A11.5): a step-by-step way for beginners to unpack an archive, make a new one, or add
/// files to one. Each step asks one thing; the last shows what will happen. The work is the app's usual job.
final class AssistantModel: ObservableObject {
    enum Task: CaseIterable { case extract, create, add }
    enum Step: Int, CaseIterable { case task, items, options, summary }

    @Published var task: Task = .extract
    @Published var step: Step = .task
    @Published var items: [URL] = []
    /// Extract: next to each archive (nil) or into this folder. Create: the archive's folder (nil = next to the items).
    @Published var folder: URL?
    @Published var archiveName = ""
    @Published var format: CreateFormat = .zip
    @Published var password = ""
    /// Add: the archive to add to.
    @Published var archive: URL?

    static let formats: [CreateFormat] = [.zip, .sevenZip, .tarGz]

    static func label(_ t: Task) -> (String, String, String) {
        switch t {
        case .extract: return (L("Unpack an archive"), L("Get the files out of a .zip, .7z, .rar or other archive."), "arrow.down.doc")
        case .create: return (L("Make a new archive"), L("Put files and folders into one smaller file to send or keep."), "archivebox")
        case .add: return (L("Add files to an archive"), L("Put more files into an archive you already have."), "plus.rectangle.on.folder")
        }
    }

    var itemsPrompt: String {
        switch task {
        case .extract: return L("Choose the archives to unpack.")
        case .create: return L("Choose the files and folders to put in the archive.")
        case .add: return L("Choose the files to add.")
        }
    }

    /// Items that fit the task (archives for unpacking).
    func accept(_ urls: [URL]) {
        let fresh = urls.filter { !items.contains($0) }
        items += task == .extract ? Routing.split(fresh).archives : fresh
        if task == .create, archiveName.isEmpty, let first = items.first {
            archiveName = items.count == 1 ? first.deletingPathExtension().lastPathComponent : L("Archive")
        }
    }

    /// What stops the current step from going on, or nil.
    var problem: String? {
        switch step {
        case .task, .summary: return nil
        case .items:
            if items.isEmpty { return task == .extract ? L("Add at least one archive.") : L("Add at least one item.") }
            return nil
        case .options:
            switch task {
            case .extract: return nil
            case .create:
                if archiveName.trimmingCharacters(in: .whitespaces).isEmpty { return L("Name the archive.") }
                if !password.isEmpty && !format.canEncrypt { return L("%@ can't have a password: choose ZIP or 7z.", format.displayName) }
                return nil
            case .add: return archive == nil ? L("Choose the archive to add to.") : nil
            }
        }
    }

    func next() { if problem == nil, let n = Step(rawValue: step.rawValue + 1) { step = n } }
    func back() { if let p = Step(rawValue: step.rawValue - 1) { step = p } }

    func start(_ t: Task) {
        if t != task { items = []; folder = nil; archive = nil; archiveName = ""; password = "" }
        task = t
        step = .items
    }

    /// The last step's description.
    var summary: [String] {
        let names = items.prefix(3).map(\.lastPathComponent).joined(separator: ", ") + (items.count > 3 ? L(" and %d more", items.count - 3) : "")
        switch task {
        case .extract:
            return [L("Unpack: %@", names),
                    folder.map { L("Into: %@", $0.path) } ?? L("Into: a folder next to each archive (or the file itself, when there's only one)")]
        case .create:
            let where_ = folder ?? items.first?.deletingLastPathComponent()
            return [L("Put in the archive: %@", names),
                    L("Archive: %@", archiveName + "." + format.fileExtension) + (where_.map { " " + L("in %@", $0.path) } ?? ""),
                    password.isEmpty ? L("No password") : L("With a password (keep it safe: it can't be recovered)")]
        case .add:
            return [L("Add: %@", names), L("To: %@", archive?.lastPathComponent ?? "")]
        }
    }

    /// Hands the work to the app and returns.
    func perform(_ app: AppDelegate) {
        switch task {
        case .extract:
            for a in items { app.extract(a, into: folder) }
        case .create:
            var o = CreateOptions()
            o.format = format
            o.level = .normal
            if !password.isEmpty { o.password = password }
            var plan = CompressPlan(items: items, options: o)
            plan.folder = folder ?? items.first?.deletingLastPathComponent()
            plan.baseName = archiveName.trimmingCharacters(in: .whitespaces)
            plan.reveal = true
            app.compress(plan: plan)
        case .add:
            guard let archive else { return }
            app.automationEdit(archive, changes: items.map { .add($0, as: $0.lastPathComponent) }, password: nil, label: L("Add Files")) { _ in }
        }
        password = ""
    }
}

struct AssistantView: View {
    @ObservedObject var model: AssistantModel
    let gateway: SystemGateway
    let done: (Bool) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(title).font(.title2).bold()
            Group {
                switch model.step {
                case .task: taskStep
                case .items: itemsStep
                case .options: optionsStep
                case .summary: summaryStep
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            if let p = model.problem, model.step != .task { Text(p).font(.callout).foregroundStyle(.secondary) }
            HStack {
                HelpButton(page: .start)
                Spacer()
                Button(L("Cancel")) { done(false) }.keyboardShortcut(.cancelAction)
                if model.step != .task { Button(L("Back")) { model.back() } }
                if model.step == .summary {
                    Button(goTitle) { done(true) }.keyboardShortcut(.defaultAction)
                } else if model.step != .task {
                    Button(L("Continue")) { model.next() }.keyboardShortcut(.defaultAction).disabled(model.problem != nil)
                }
            }
        }
        .padding(20)
        .frame(width: 520, height: 420)
    }

    var title: String {
        switch model.step {
        case .task: return L("What would you like to do?")
        case .items: return model.itemsPrompt
        case .options: return model.task == .add ? L("Which archive?") : L("Where should it go?")
        case .summary: return L("Ready")
        }
    }

    var goTitle: String {
        switch model.task {
        case .extract: return L("Unpack")
        case .create: return L("Make Archive")
        case .add: return L("Add Files")
        }
    }

    var taskStep: some View {
        VStack(spacing: 10) {
            ForEach(AssistantModel.Task.allCases, id: \.self) { t in
                let (name, text, symbol) = AssistantModel.label(t)
                Button { model.start(t) } label: {
                    HStack(spacing: 12) {
                        Image(systemName: symbol).font(.title).frame(width: 36)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(name).font(.headline)
                            Text(text).font(.callout).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Image(systemName: "chevron.right").foregroundStyle(.secondary)
                    }
                    .padding(10)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .background(RoundedRectangle(cornerRadius: 8).fill(Color.secondary.opacity(0.08)))
            }
        }
    }

    var itemsStep: some View {
        VStack(alignment: .leading, spacing: 8) {
            List {
                ForEach(model.items, id: \.self) { u in
                    HStack {
                        Image(nsImage: NSWorkspace.shared.icon(forFile: u.path)).resizable().frame(width: 18, height: 18)
                        Text(u.lastPathComponent).lineLimit(1).truncationMode(.middle)
                        Spacer()
                        Button { model.items.removeAll { $0 == u } } label: { Image(systemName: "minus.circle") }.buttonStyle(.borderless)
                    }
                }
            }
            .onDrop(of: [.fileURL], isTargeted: nil) { providers in
                DropBarView(drop: { _, _ in }).load(providers) { model.accept($0) }
                return true
            }
            HStack {
                Button(L("Add…")) { model.accept(gateway.chooseFiles(message: model.itemsPrompt, folders: model.task != .extract)) }
                Text(L("Or drag them here.")).font(.callout).foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder var optionsStep: some View {
        switch model.task {
        case .extract:
            VStack(alignment: .leading, spacing: 10) {
                Picker("", selection: Binding(get: { model.folder == nil ? 0 : 1 }, set: { v in
                    if v == 0 { model.folder = nil } else if let u = gateway.chooseFolder(message: L("Choose where to put the files.")) { model.folder = u }
                })) {
                    Text(L("Next to each archive")).tag(0)
                    Text(model.folder.map { L("In “%@”", $0.lastPathComponent) } ?? L("In a folder I choose…")).tag(1)
                }
                .pickerStyle(.radioGroup).labelsHidden()
                Hint(L("An archive with several items gets its own folder, so nothing gets mixed up."))
            }
        case .create:
            Form {
                TextField(L("Name:"), text: $model.archiveName, prompt: Text(L("Archive name")))
                Picker(L("Kind:"), selection: $model.format) {
                    Text(L("ZIP: opens on every computer")).tag(CreateFormat.zip)
                    Text(L("7z: smaller, needs an archiver to open")).tag(CreateFormat.sevenZip)
                    Text(L("tar.gz: for Mac, Linux and servers")).tag(CreateFormat.tarGz)
                }
                HStack {
                    Text(L("Put it in:"))
                    Text(model.folder?.path ?? L("the same folder as the items")).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                    Spacer()
                    Button(L("Choose…")) { if let u = gateway.chooseFolder(message: L("Choose where to put the archive.")) { model.folder = u } }
                }
                SecureField(L("Password (optional):"), text: $model.password, prompt: Text(L("None")))
            }
            .formStyle(.grouped)
            // Fields in a grouped form have no box by default: the name looked like a label, the password row empty.
            .textFieldStyle(.roundedBorder)
        case .add:
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text(model.archive?.lastPathComponent ?? L("No archive chosen")).foregroundStyle(model.archive == nil ? .secondary : .primary)
                    Spacer()
                    Button(L("Choose…")) {
                        model.archive = gateway.chooseFiles(message: L("Choose the archive to add to."), folders: false).first { Routing.split([$0]).archives == [$0] }
                    }
                }
                Hint(L("Files with the same name in the archive are replaced. ZIP and 7z archives can take more files; compressed tar archives are rewritten."))
            }
        }
    }

    var summaryStep: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(model.summary, id: \.self) { Label($0, systemImage: "checkmark").fixedSize(horizontal: false, vertical: true) }
            Text(L("The Jobs window shows the progress.")).font(.callout).foregroundStyle(.secondary).padding(.top, 6)
        }
    }
}

extension AppDelegate {
    @objc func showAssistant(_ sender: Any?) {
        if SelfTest.isRunning { return }
        if let w = assistantWindow { w.makeKeyAndOrderFront(nil); return }
        let model = AssistantModel()
        var window: NSWindow?
        let view = AssistantView(model: model, gateway: gateway) { [weak self] go in
            if go, let self { model.perform(self) }
            window?.close()
            self?.assistantWindow = nil
        }
        let w = NSWindow(contentViewController: NSHostingController(rootView: view))
        w.title = L("Assistant")
        w.styleMask = [.titled, .closable]
        w.isReleasedWhenClosed = false
        WindowPlacement.place(w)
        NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: w, queue: .main) { [weak self] _ in
            self?.assistantWindow = nil
        }
        window = w
        assistantWindow = w
        w.makeKeyAndOrderFront(nil)
    }
}
