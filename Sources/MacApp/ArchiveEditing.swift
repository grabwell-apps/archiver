import AppKit
import ArchiverCore

/// Editing inside the archive window (M6): add, delete, rename, new folders and files, move, clean, comments,
/// copy and paste, Save a Copy, undo. Every change is written at once into the archive (a new copy replaces it in one
/// rename) and can be undone while the window is open (G-A4.15–A4.25, G-A1.39, G-A1.40).
extension ArchiveWindowController {

    // MARK: Can this archive be changed? (G-A4.21)

    func editState(of url: URL) -> Editability {
        if let s = editStates[url.path] { return s }
        let s = ArchiveEditor.editability(of: url)
        editStates[url.path] = s
        return s
    }

    /// The current level can be changed only when every archive around it can too.
    var levelEditability: Editability {
        guard let b = browser else { return .readOnly(L("The archive isn't open yet.")) }
        for (i, l) in b.levels.enumerated() {
            if case .readOnly(let why) = editState(of: l.url) {
                return i == b.levels.count - 1 ? .readOnly(why) : .readOnly(L("“%@” can't be changed: %@", l.name, why))
            }
        }
        return editState(of: b.level.url)
    }

    var canEdit: Bool { levelEditability.isWritable }

    /// The archive chain for a change, asking for a password where a ZIP needs one.
    func editTarget() -> EditTarget? {
        guard let b = browser else { return nil }
        var levels: [EditTarget.Level] = []
        for (i, l) in b.levels.enumerated() {
            var pw = l.passwords.first
            if case .writable(_, true) = editState(of: l.url), pw == nil {
                guard let p = host?.gateway.askPassword(archiveName: l.name, retry: false) else { return nil }
                pw = p
                b.setPasswords([p], depth: i)
            }
            levels.append(EditTarget.Level(url: l.url, entryPath: l.entryPath, password: pw))
        }
        return EditTarget(levels: levels)
    }

    private func explainReadOnly() {
        _ = host?.gateway.ask(Question(title: L("“%@” can't be changed", browser?.level.name ?? url.lastPathComponent),
                                       text: levelEditability.reason ?? "", buttons: [L("OK")]))
    }

    // MARK: Writing a change

    /// Runs a change as a job ("Updating “x”…", G-A4.23), then reloads every level and selects `select`. With a
    /// `target`, the change goes there (a write-back from the edit watcher) instead of the current level.
    func apply(_ edit: ArchiveEdit, label: String, select: [String]? = nil, target given: EditTarget? = nil,
               then: ((Bool) -> Void)? = nil) {
        guard let host else { then?(false); return }
        let target: EditTarget
        if let given {
            target = given
        } else {
            guard canEdit else { explainReadOnly(); then?(false); return }
            guard let t = editTarget() else { then?(false); return }
            target = t
        }
        let outer = target.outermost
        let tracksUndo = outer.standardizedFileURL == url.standardizedFileURL
        let history = self.history
        final class Box { var copy: URL? }
        let box = Box()
        pauseWatching()
        let job = host.jobs.add(.update, title: L("Updating “%@”", target.archive.lastPathComponent), item: outer) { runner, job in
            if tracksUndo { box.copy = history.snapshot(outer) }
            return runner.update(target, edit: edit, label: label, cancel: job.cancel, progress: job.post)
        }
        job.onFinish = { [weak self] outcome in
            var ok = false
            if case .updated = outcome { ok = true }
            guard let self else { history.discard(box.copy); then?(ok); return }
            self.editStates.removeAll()
            if ok {
                if tracksUndo {
                    history.record(label, archive: outer, copy: box.copy)
                    self.registerUndo(label)
                }
            } else {
                history.discard(box.copy)
            }
            self.resumeWatching()
            self.reloadLevels(select: ok ? select : nil)
            then?(ok)
        }
    }

    /// Reads every level again after a change.
    func reloadLevels(select: [String]? = nil) {
        guard let b = browser else { return }
        let levels = b.levels
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let trees = levels.compactMap { try? ArchiveListing.load($0.url, passwords: $0.passwords) }
            DispatchQueue.main.async {
                guard let self, let b = self.browser else { return }
                if trees.count == levels.count, b.levels.count == levels.count {
                    b.refresh(trees: trees, select: select)
                    self.sidebar.reload()
                } else {
                    self.load(keepState: true)
                }
            }
        }
    }

    // MARK: Undo (G-A4.22)

    func registerUndo(_ label: String) {
        undo.registerUndo(withTarget: self) { $0.stepHistory(undoing: true, label: label) }
        undo.setActionName(label)
    }

    private func stepHistory(undoing: Bool, label: String) {
        pauseWatching()
        defer { resumeWatching() }
        do {
            if undoing { try history.undo() } else { try history.redo() }
        } catch {
            _ = host?.gateway.ask(Question(title: undoing ? L("Can't undo “%@”", label) : L("Can't redo “%@”", label),
                                           text: (error as? ArchiveError)?.message ?? error.localizedDescription, buttons: [L("OK")], warning: true))
            undo.removeAllActions(withTarget: self)
            return
        }
        undo.registerUndo(withTarget: self) { $0.stepHistory(undoing: !undoing, label: label) }
        undo.setActionName(label)
        editStates.removeAll()
        // Nested levels are copies of the old outer archive: back to the outermost level.
        load(keepState: true)
    }

    // MARK: Adding (G-A1.39, G-A1.40, G-A4.15, G-A4.27, G-A3.24)

    @objc func addFiles(_ sender: Any?) {
        guard let b = browser else { return }
        guard canEdit else { explainReadOnly(); return }
        let urls = host?.gateway.chooseFiles(message: L("Choose files and folders to add to “%@”.", b.level.name), folders: true, prompt: L("Add")) ?? []
        if !urls.isEmpty { add(urls, into: b.folder.path) }
    }

    /// Adds disk items into a folder of the current level, asking about names already there.
    func add(_ urls: [URL], into folderPath: String, label: String? = nil, then: ((Bool) -> Void)? = nil) {
        guard let b = browser, let folder = b.tree.node(at: folderPath) ?? Optional(b.folder) else { return }
        guard canEdit else { explainReadOnly(); return }
        var names = folder.children.map(\.name)
        var changes: [EditChange] = []
        var select: [String] = []
        var forAll: ConflictAnswer?
        let outer = b.outermost.standardizedFileURL.path
        for u in urls {
            if u.standardizedFileURL.path == outer { continue }   // never into itself
            var name = u.lastPathComponent.precomposedStringWithCanonicalMapping
            if let existing = folder.children.first(where: { $0.name.lowercased() == name.lowercased() }) {
                let answer: ConflictAnswer
                if let forAll { answer = forAll } else {
                    let r = host?.gateway.askAddClash(name: name, existingSize: existing.isFolder ? nil : existing.size,
                                                      existingDate: existing.item?.modified, incoming: u, isFolder: existing.isFolder) ?? (.skip, false)
                    answer = r.0
                    if r.1 { forAll = r.0 }
                }
                switch answer {
                case .replace, .merge: name = existing.name
                case .keepBoth: name = EntryName.unique(name, among: names)
                case .skip: continue
                case .stop: then?(false); return
                }
            }
            names.append(name)
            let path = folderPath.isEmpty ? name : folderPath + "/" + name
            changes.append(.add(u, as: path))
            select.append(path)
        }
        guard !changes.isEmpty else { then?(false); return }
        apply(ArchiveEdit(changes), label: label ?? L("Add"), select: select, then: then)
    }

    /// Paste (⌘V): Finder files on the clipboard go into the current folder (G-A4.27).
    @objc func paste(_ sender: Any?) {
        guard let b = browser else { return }
        let urls = host?.gateway.pastedFiles() ?? []
        guard !urls.isEmpty else { NSSound.beep(); return }
        add(urls, into: b.folder.path)
    }

    /// Copy (⌘C): the selected entries are taken out, and the copies go on the clipboard for Finder (G-A4.27).
    @objc func copy(_ sender: Any?) {
        guard let b = browser, !b.selection.isEmpty else { return }
        take(b.selection.filter { $0.warning == nil }) { [weak self] got in
            guard let got else { NSSound.beep(); return }
            self?.host?.gateway.copyFiles(got.urls)
        }
    }

    // MARK: Deleting and cleaning (G-A4.16, G-A4.17)

    @objc func deleteEntries(_ sender: Any?) {
        guard let b = browser, !b.selection.isEmpty else { return }
        guard canEdit else { explainReadOnly(); return }
        let sel = b.selection
        let title: String
        if sel.count == 1 {
            title = sel[0].isFolder ? L("Delete the folder “%@” and everything in it?", sel[0].name) : L("Delete “%@” from the archive?", sel[0].name)
        } else {
            title = L("Delete these %d items from the archive?", sel.count)
        }
        let undoText = sel.count == 1 ? L("Edit › Undo brings it back while this window is open.") : L("Edit › Undo brings them back while this window is open.")
        let q = Question(title: title, text: undoText, buttons: [L("Delete"), L("Cancel")], warning: true)
        guard host?.gateway.ask(q) == 0 else { return }
        apply(ArchiveEdit(sel.map { .delete($0.path) }), label: L("Delete"), select: [])
    }

    @objc func deleteMacFiles(_ sender: Any?) {
        guard let b = browser else { return }
        guard canEdit else { explainReadOnly(); return }
        let junk = ArchiveClean.junk(in: b.tree)
        let metadata = ArchiveClean.macMetadataCount(in: b.tree)
        guard !junk.isEmpty || metadata > 0 else {
            _ = host?.gateway.ask(Question(title: L("No Mac files found"), text: L("“%@” has no __MACOSX, .DS_Store or ._ files.", b.level.name), buttons: [L("OK")]))
            return
        }
        var text = junk.isEmpty ? "" : ArchiveClean.describe(junk)
        if metadata > 0 { text += (text.isEmpty ? "" : "; ") + (metadata == 1 ? L("Mac metadata of 1 item") : L("Mac metadata of %d items", metadata)) }
        let q = Question(title: L("Delete Mac files from “%@”?", b.level.name), text: text, buttons: [L("Delete"), L("Cancel")])
        guard host?.gateway.ask(q) == 0 else { return }
        apply(ArchiveEdit(junk.map { .delete($0.path) }, dropMacMetadata: metadata > 0), label: L("Delete Mac Files"))
    }

    @objc func deleteMatching(_ sender: Any?) {
        guard let b = browser else { return }
        guard canEdit else { explainReadOnly(); return }
        guard let typed = host?.gateway.askText(title: L("Delete Matching Items"),
                                                text: L("Names to delete, such as *.log or *.tmp (separate several with commas):"), value: "*.log") else { return }
        let masks = typed.split(whereSeparator: { $0 == "," || $0 == ";" }).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        let found = ArchiveClean.matching(masks, in: b.tree)
        guard !found.isEmpty else {
            _ = host?.gateway.ask(Question(title: L("Nothing matches “%@”", typed), text: "", buttons: [L("OK")]))
            return
        }
        let q = Question(title: L("Delete the items matching “%@”?", typed), text: ArchiveClean.describe(found), buttons: [L("Delete"), L("Cancel")], warning: true)
        guard host?.gateway.ask(q) == 0 else { return }
        apply(ArchiveEdit(found.map { .delete($0.path) }), label: L("Delete Matching Items"))
    }

    // MARK: Names (G-A4.18, G-A4.19, G-A10.27)

    /// Checks a new name; a Windows-only problem asks first. nil: the name can't be used (the reason was shown).
    private func approve(_ name: String, siblings: [String]) -> String? {
        let n = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if let problem = EntryName.problem(n, siblings: siblings) {
            _ = host?.gateway.ask(Question(title: L("“%@” can't be used", n), text: problem, buttons: [L("OK")], warning: true))
            return nil
        }
        if let w = EntryName.windowsWarning(n),
           host?.gateway.ask(Question(title: L("Use “%@”?", n), text: w, buttons: [L("Use Anyway"), L("Cancel")])) != 0 { return nil }
        return n
    }

    @objc func renameEntry(_ sender: Any?) {
        guard let b = browser else { return }
        let sel = b.selection.filter { $0.warning == nil }
        guard !sel.isEmpty else { return }
        guard canEdit else { explainReadOnly(); return }
        if sel.count > 1 { replaceInNames(sel); return }
        let n = sel[0]
        let siblings = (n.parent?.children ?? []).filter { $0 !== n }.map(\.name)
        // A name that can't be used asks again, with what was typed, instead of losing it.
        var value = n.name
        var approved: String?
        while approved == nil {
            guard let typed = host?.gateway.askText(title: L("Rename"), text: L("A new name for “%@”:", n.name), value: value, baseName: !n.isFolder),
                  typed != n.name else { return }
            approved = approve(typed, siblings: siblings)
            value = typed
        }
        guard let name = approved else { return }
        let parent = n.parent?.path ?? ""
        let to = parent.isEmpty ? name : parent + "/" + name
        apply(ArchiveEdit([.rename(n.path, to: to)]), label: L("Rename"), select: [to])
    }

    @objc func replaceTextInNames(_ sender: Any?) {
        guard let b = browser else { return }
        guard canEdit else { explainReadOnly(); return }
        replaceInNames(b.selection.filter { $0.warning == nil })
    }

    private func replaceInNames(_ nodes: [ArchiveNode]) {
        guard !nodes.isEmpty,
              let (find, repl) = host?.gateway.askPair(title: L("Replace Text in Names"), text: L("In the names of the %d selected items:", nodes.count),
                                                     labels: (L("Find:"), L("Replace with:")), values: ("", "")) else { return }
        switch EntryName.batchRename(nodes, find: find, replace: repl) {
        case .failure(let e):
            _ = host?.gateway.ask(Question(title: L("The names can't be changed"), text: e.message, buttons: [L("OK")], warning: true))
        case .success(let pairs):
            guard !pairs.isEmpty else { return }
            apply(ArchiveEdit(pairs.map { .rename($0.from, to: $0.to) }), label: L("Rename"), select: pairs.map(\.to))
        }
    }

    @objc func newFolder(_ sender: Any?) { makeNew(folder: true) }
    @objc func newTextFile(_ sender: Any?) { makeNew(folder: false) }

    private func makeNew(folder: Bool) {
        guard let b = browser else { return }
        guard canEdit else { explainReadOnly(); return }
        let siblings = b.folder.children.map(\.name)
        let suggested = EntryName.unique(folder ? L("untitled folder") : L("untitled.txt"), among: siblings)
        var value = suggested
        var approved: String?
        while approved == nil {
            guard let typed = host?.gateway.askText(title: folder ? L("New Folder") : L("New Text File"),
                                                    text: L("Name:"), value: value, baseName: !folder) else { return }
            approved = approve(typed, siblings: siblings)
            value = typed
        }
        guard let name = approved else { return }
        let path = b.folder.path.isEmpty ? name : b.folder.path + "/" + name
        apply(ArchiveEdit([folder ? .newFolder(path) : .newFile(path)]), label: folder ? L("New Folder") : L("New Text File"), select: [path])
    }

    // MARK: Moving (G-A4.20)

    /// Moves entries into another folder of the same level (a drag inside the window).
    func move(_ paths: [String], into folderPath: String) {
        guard let b = browser else { return }
        guard canEdit else { explainReadOnly(); return }
        guard let dest = folderPath.isEmpty ? b.tree.root : b.tree.node(at: folderPath) else { return }
        var changes: [EditChange] = []
        var names = dest.children.map(\.name)
        var select: [String] = []
        for p in paths {
            guard let n = b.tree.node(at: p), n.parent !== dest else { continue }
            if folderPath == p || folderPath.hasPrefix(p + "/") {
                _ = host?.gateway.ask(Question(title: L("“%@” can't go into itself", n.name), text: "", buttons: [L("OK")], warning: true))
                return
            }
            if let problem = EntryName.problem(n.name, siblings: names) {
                _ = host?.gateway.ask(Question(title: L("“%@” can't be moved", n.name), text: problem, buttons: [L("OK")], warning: true))
                return
            }
            names.append(n.name)
            let to = folderPath.isEmpty ? n.name : folderPath + "/" + n.name
            changes.append(.rename(p, to: to))
            select.append(to)
        }
        guard !changes.isEmpty else { return }
        apply(ArchiveEdit(changes), label: L("Move"), select: select)
    }

    /// Copy To… a Finder folder: the selection is extracted there (G-A4.20).
    @objc func copyTo(_ sender: Any?) {
        guard browser?.selection.isEmpty == false, let dest = host?.gateway.chooseFolder(message: L("Choose where to copy the selected items.")) else { return }
        extractSelection(to: dest, then: nil)
    }

    /// Move To…: extracted there, then deleted from the archive once every item arrived.
    @objc func moveTo(_ sender: Any?) {
        guard let b = browser, !b.selection.isEmpty else { return }
        guard canEdit else { explainReadOnly(); return }
        guard let dest = host?.gateway.chooseFolder(message: L("Choose where to move the selected items.")) else { return }
        let paths = b.selection.map(\.path)
        extractSelection(to: dest) { [weak self] ok in
            guard ok else { return }
            self?.apply(ArchiveEdit(paths.map { .delete($0) }), label: L("Move To"), select: [])
        }
    }

    // MARK: Comments (G-A4.24)

    @objc func editComment(_ sender: Any?) {
        guard let b = browser else { return }
        guard canEdit else { explainReadOnly(); return }
        guard levelEditability.format == .zip else {
            _ = host?.gateway.ask(Question(title: L("Only ZIP archives have a comment"), text: "", buttons: [L("OK")]))
            return
        }
        let current = ZipComment.read(b.level.url) ?? ""
        guard let typed = host?.gateway.askLongText(title: L("Archive Comment"), text: L("The comment of “%@” (empty removes it):", b.level.name), value: current),
              typed != current else { return }
        if typed.utf8.count > 65_535 {
            _ = host?.gateway.ask(Question(title: L("The comment is too long"), text: L("Comments can be up to 64 KB."), buttons: [L("OK")], warning: true))
            return
        }
        apply(ArchiveEdit(comment: typed), label: L("Edit Comment"))
    }

    // MARK: Passwords (G-A5.19, G-A5.20)

    /// Set Password… / Change Password…: every file of the archive is written again with the new password. A ZIP
    /// takes the ZIP encryption chosen last in the Compress window; a 7z keeps its names hidden, or hides them when it
    /// had no password.
    @objc func setArchivePassword(_ sender: Any?) {
        guard let b = browser, let host else { return }
        guard canEdit else { explainReadOnly(); return }
        let format = levelEditability.format
        guard format == .zip || format == .sevenZip else {
            _ = host.gateway.ask(Question(title: L("Only ZIP and 7z archives can have a password"), text: "", buttons: [L("OK")]))
            return
        }
        guard let pw = host.gateway.askNewPassword(archiveName: b.level.name) else { return }
        var names = true
        if case .writable(_, true) = levelEditability, format == .sevenZip {
            // Names stay as they are: hidden when listing needed the password.
            names = (try? Inspector.list(b.level.url)) == nil
        }
        let zip = host.settings.value.lastChoicesByFormat[CreateFormat.zip.rawValue]?.zipEncryption ?? .aes256
        let changing: Bool
        if case .writable(_, true) = levelEditability { changing = true } else { changing = false }
        apply(ArchiveEdit(protection: Protection(password: pw, encryptNames: names, zipEncryption: zip)),
              label: changing ? L("Change Password") : L("Set Password")) { [weak self] ok in
            if ok { self?.browser?.setPasswords([pw], depth: b.levels.count - 1) }
        }
    }

    @objc func removeArchivePassword(_ sender: Any?) {
        guard let b = browser, let host else { return }
        guard canEdit else { explainReadOnly(); return }
        let q = Question(title: L("Remove the password of “%@”?", b.level.name),
                         text: L("Every file is written again without encryption. Anyone will be able to open it."),
                         buttons: [L("Remove Password"), L("Cancel")], warning: true)
        guard host.gateway.ask(q) == 0 else { return }
        apply(ArchiveEdit(protection: Protection(password: nil)), label: L("Remove Password")) { [weak self] ok in
            if ok { self?.browser?.setPasswords([], depth: b.levels.count - 1) }
        }
    }

    /// Check Password…: tries a password on the archive without extracting (G-A5.19).
    @objc func checkArchivePassword(_ sender: Any?) {
        guard let b = browser, let host else { return }
        let url = b.level.url, name = b.level.name
        guard let pw = host.gateway.askPassword(PasswordQuestion(archiveName: name, canSave: false,
                                                                 showPassword: host.settings.value.showPasswordOnOpen))?.password else { return }
        let gateway = host.gateway
        DispatchQueue.global(qos: .userInitiated).async {
            let q: Question
            do {
                switch try Inspector.checkPassword(url, password: pw) {
                case .correct:
                    q = Question(title: L("The password is correct"), text: L("It opens “%@”.", name), buttons: [L("OK")])
                case .wrong:
                    q = Question(title: L("The password is wrong"),
                                 text: PasswordRules.retryText(archiveName: name, quick: PasswordRules.canCheckQuickly(url)), buttons: [L("OK")], warning: true)
                case .notNeeded:
                    q = Question(title: L("“%@” has no password", name), text: L("Nothing in it is encrypted."), buttons: [L("OK")])
                }
            } catch let e as ArchiveError {
                q = Question(title: L("The password couldn't be checked"), text: e.message, buttons: [L("OK")], warning: true)
            } catch {
                q = Question(title: L("The password couldn't be checked"), text: error.localizedDescription, buttons: [L("OK")], warning: true)
            }
            _ = gateway.ask(q)
        }
    }

    // MARK: The archive file (G-A4.25)

    /// File › Save a Copy… (G-A12.2): a copy of the archive shown. A set of parts is copied whole, every part, into
    /// a chosen folder (this was a second menu item, Save a Copy As…, until the desk test).
    @objc func saveCopy(_ sender: Any?) {
        guard let b = browser else { return }
        if !b.isNested, VolumeSet.allParts(of: b.level.url).count > 1 { saveCopyOfParts(b.level.url); return }
        guard let dest = host?.gateway.chooseSaveLocation(name: b.level.name, message: L("Save a copy of “%@”.", b.level.name)) else { return }
        if dest.standardizedFileURL == b.level.url.standardizedFileURL { return }
        try? FileManager.default.removeItem(at: dest)
        if clonefile(b.level.url.path, dest.path, 0) != 0, copyfile(b.level.url.path, dest.path, nil, copyfile_flags_t(COPYFILE_ALL)) != 0 {
            _ = host?.gateway.ask(Question(title: L("The copy couldn't be saved"), text: String(cString: strerror(errno)), buttons: [L("OK")], warning: true))
        }
    }

    private func saveCopyOfParts(_ first: URL) {
        guard let gw = host?.gateway,
              let dest = gw.chooseFolder(message: L("Choose where to save a copy of “%@” and its parts.", first.lastPathComponent)) else { return }
        var made: [URL] = []
        for part in VolumeSet.allParts(of: first) {
            let to = dest.appendingPathComponent(ArchiveNaming.unique(part.lastPathComponent, in: dest))
            do { try FileManager.default.copyItem(at: part, to: to); made.append(to) }
            catch {
                _ = gw.ask(Question(title: L("The copy couldn't be saved"), text: error.localizedDescription, buttons: [L("OK")], warning: true))
                return
            }
        }
        gw.reveal(made)
    }

    // MARK: From the list views (EntryViewOwner)

    var dragToken: String { "\(ObjectIdentifier(self).hashValue)-\(browser?.levels.count ?? 0)" }
    func renameSelected() { renameEntry(nil) }
    func deleteSelected() { deleteEntries(nil) }
    func dropped(files: [URL], into folder: String) { add(files, into: folder) }

    /// Entries dragged from another archive window (or files promised by another app) arrive in the cache first,
    /// then are added (G-A3.24).
    func dropped(promises: [NSFilePromiseReceiver], into folder: String) {
        guard let cache = host?.entryCache else { return }
        let dest = cache.folder.appendingPathComponent("Dropped-" + UUID().uuidString, isDirectory: true)
        try? FileManager.default.createDirectory(at: dest, withIntermediateDirectories: true)
        let expected = promises.reduce(0) { $0 + max(1, $1.fileNames.count) }
        var received: [URL] = [], answered = 0
        let queue = OperationQueue()
        for r in promises {
            r.receivePromisedFiles(atDestination: dest, options: [:], operationQueue: queue) { [weak self] url, error in
                DispatchQueue.main.async {
                    if error == nil { received.append(url) }
                    answered += 1
                    guard answered == expected, let self else { return }
                    guard !received.isEmpty else { cache.discard(dest); return }
                    self.add(received, into: folder) { _ in cache.discard(dest) }
                }
            }
        }
    }

    // MARK: Pending edits (G-A4.13)

    /// Closing the window while opened entries were saved but not written back asks first.
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        guard let watcher = host?.editWatcher else { return true }
        let pending = watcher.pending(for: url)
        guard !pending.isEmpty else { return true }
        let title = pending.count == 1 ? L("“%@” was changed but isn't in the archive yet", pending[0].name)
                                       : L("%d opened items were changed but aren't in the archive yet", pending.count)
        switch host?.gateway.ask(Question(title: title, text: L("Update “%@” before closing?", url.lastPathComponent),
                                          buttons: [L("Update"), L("Don't Update"), L("Cancel")])) {
        case 0:
            watcher.writeAll(pending) { _ in }
            return true
        case 1:
            watcher.dismiss(pending)
            return true
        default:
            return false
        }
    }

    func windowWillReturnUndoManager(_ window: NSWindow) -> UndoManager? { undo }
}
