import AppKit
import SwiftUI
import ArchiverCore

/// The help pages (G-A11.18, G-A11.27, G-A11.45, G-A9.6): built into the app, so they match this version and work
/// offline. Text uses light Markdown: "## " headings, "- " lists, indented lines as commands, `code` and **bold**.
/// {app}, {cli}, {scheme} and {bundle} are filled in when shown.
enum HelpPage: String, CaseIterable, Identifiable {
    case start, extracting, creating, browsing, passwords, volumes, finder, convert, commandLine, automation,
         launchers, dropBar, schedules, settings, expert, troubleshooting, diagnostics, uninstall, releaseNotes
    var id: String { rawValue }

    var title: String {
        switch self {
        case .start: return L("Getting started")
        case .extracting: return L("Opening and extracting")
        case .creating: return L("Creating archives")
        case .browsing: return L("Browsing and editing inside archives")
        case .passwords: return L("Passwords and saved passwords")
        case .volumes: return L("Split archives, testing and repair")
        case .finder: return L("Finder menu, Services and default app")
        case .convert: return L("Converting archives")
        case .commandLine: return L("The command-line tool")
        case .automation: return L("AppleScript, Shortcuts and links")
        case .launchers: return L("Alfred, LaunchBar, Hazel and other launchers")
        case .dropBar: return L("Drop Bar, menu bar icon and collecting")
        case .schedules: return L("Scheduled archiving")
        case .settings: return L("Settings files and resets")
        case .expert: return L("Expert and administrator settings")
        case .troubleshooting: return L("Troubleshooting")
        case .diagnostics: return L("Logs and diagnostic reports")
        case .uninstall: return L("Uninstalling {app}")
        case .releaseNotes: return L("What's new")
        }
    }

    var symbol: String {
        switch self {
        case .start: return "star"
        case .extracting: return "arrow.down.doc"
        case .creating: return "archivebox"
        case .browsing: return "sidebar.left"
        case .passwords: return "key"
        case .volumes: return "square.split.2x1"
        case .finder: return "folder"
        case .convert: return "arrow.triangle.2.circlepath"
        case .commandLine: return "terminal"
        case .automation: return "gearshape.2"
        case .launchers: return "bolt"
        case .dropBar: return "tray.and.arrow.down"
        case .schedules: return "calendar.badge.clock"
        case .settings: return "slider.horizontal.3"
        case .expert: return "wrench.and.screwdriver"
        case .troubleshooting: return "stethoscope"
        case .diagnostics: return "doc.text.magnifyingglass"
        case .uninstall: return "trash"
        case .releaseNotes: return "sparkles"
        }
    }

    /// The page's text with names filled in.
    var text: String {
        Self.fill(raw)
    }

    static func fill(_ s: String) -> String {
        s.replacingOccurrences(of: "{app}", with: AppIdentity.name)
            .replacingOccurrences(of: "{cli}", with: AppIdentity.cliName)
            .replacingOccurrences(of: "{scheme}", with: AppIdentity.urlScheme)
            .replacingOccurrences(of: "{bundle}", with: AppIdentity.bundleID)
            .replacingOccurrences(of: "{env}", with: "`" + CommandLineTool.environmentKey(for: AppIdentity.cliName) + "`")
    }

    private var raw: String {
        switch self {
        case .start: return L("""
            {app} opens, creates and tests archives: ZIP, 7z, tar (with gzip, bzip2, xz, zstd and lz4), RAR (opening only), disk images and many older formats.

            ## The quickest ways
            - **Open an archive:** double-click it in Finder, or drop it on the {app} icon. What happens is set in Settings › Extracting › Opening archives: show what's inside, extract next to it, or ask.
            - **Make an archive:** drop files or folders on the {app} icon, or choose File › Compress… Right-click in Finder for Compress and Extract without opening {app}.
            - **Look inside first:** File › Open Archive… shows the contents in a window. Quick Look (space bar in Finder) also lists an archive's contents.

            ## Where things are
            - The **Jobs** window (Window › Jobs) shows everything that runs, with pause and stop.
            - **Settings** (⌘,) has a page for each part; grey hints under each setting say what it does (General › Show hints under settings hides them).
            - **Help buttons** (?) in windows open the page about that window.
            """)
        case .extracting: return L("""
            ## What opening does
            Settings › Extracting › Opening archives chooses between showing the contents, extracting next to the archive, extracting with the Extract window, extracting to a chosen folder, or asking each time. Holding ⌥ while opening does the other of browsing and extracting.

            ## Where items go
            - **Smart folders:** an archive with one item at the top is extracted as that item; one with several gets a folder named after the archive. Settings › Extracting › Where items go can always or never make a folder.
            - **Existing items:** keep both (the new one gets a number), replace, skip, replace only older ones, or ask.
            - Archive › Extract To puts items on the Desktop, in Documents or Downloads, in the last folder used, or in a folder named after the archive, without a window.
            - Extract to Place puts items in a folder you added to the list (Archive › Extract to Place).

            ## Safety
            {app} never writes outside the chosen folder: names with "../", absolute paths and links that point outside are left out and listed in the job's log. Files from a downloaded archive keep macOS's download warning unless you turn that off in Settings › Security.
            """)
        case .creating: return L("""
            ## Compress
            File › Compress… (⌥⌘N) shows the options: format, level, password, volumes, filters and where the archive goes. Presets save a set of choices; Compress with Preset uses one directly.

            ## Formats
            - **ZIP:** opens everywhere. AES-256 encryption needs a recent unzip tool on other systems; "ZipCrypto" opens everywhere but is weak.
            - **7z:** smaller archives, AES-256 with hidden names, solid compression.
            - **tar.gz, tar.bz2, tar.xz, tar.zst:** for Mac, Linux and servers; keep permissions and links. No encryption.
            - RAR archives can't be made: that needs a licence from RAR's owner. {app} opens them.

            ## Before compressing
            Tools › Analyse Before Compressing… shows how much each item is likely to shrink, and says when something is already compressed and better stored.

            ## Left out on purpose
            Mac-only files (.DS_Store, resource forks shown as "._" files) are left out by default for other systems; Settings › Compressing › Filters lists the rules.
            """)
        case .browsing: return L("""
            ## The archive window
            The list shows the archive's folders like Finder: double-click a folder to go in, use the path bar or ⌘↑ to go back up. View › Flat List shows every file at once. The sidebar holds places and favourites; the preview pane shows the selected file.

            ## Opening and editing items
            - Double-click a file to open it in its app. When you save it there, {app} asks whether to put the changed file back into the archive.
            - Drag items out to Finder to extract just those; drag files in to add them.
            - Archive › Add Files…, New Folder…, Rename…, Delete… change the archive in place. A changed archive is written to a temporary copy first, so a failure leaves the original as it was.

            ## Finding things
            Edit › Find filters the list; Find in Archives… searches names inside many archives at once.
            """)
        case .passwords: return L("""
            ## Opening an encrypted archive
            {app} asks for the password when it needs it. Settings › Passwords › Try saved passwords chooses whether saved passwords are tried first.

            ## Saved passwords
            - Saved passwords stay in your login Keychain, never in settings, logs or presets.
            - Settings › Passwords can lock them with Touch ID or your Mac password, and lock again after some minutes.
            - Because {app} isn't signed by a registered developer, macOS may ask once after each update whether the new version may read them.

            ## Making an encrypted archive
            Type the password twice in the Compress window. 7z can also hide the file names. A forgotten password can't be recovered by {app} or anyone else.
            """)
        case .volumes: return L("""
            ## Split archives
            The Compress window's "Split into parts of" makes volumes of a chosen size (.7z.001, .zip.001 or .z01, …). To open a split archive, open its first part; all parts must be in the same folder. Tools › Join Parts… makes one file from numbered parts; Split File… cuts any file into parts.

            ## Testing
            Archive › Test Archive… (⇧⌘T) reads everything and checks it without writing files. Settings › Compressing can test every new archive.

            ## Damaged archives
            When an archive is damaged, {app} extracts what it can and lists what failed. Tools › Repair Archive… rebuilds a damaged ZIP's directory into a new copy; the original is left alone. Show Checksums… lists CRC, MD5, SHA-1 and SHA-256 values to compare with a published list.
            """)
        case .finder: return L("""
            ## The Finder menu
            Right-click files in Finder for {app}'s items: Extract Here, Compress to ZIP and more in the {app} submenu. Settings › Integration chooses which items appear and which go in the submenu. If the menu is missing, turn {app} on in System Settings › General › Login Items & Extensions; Settings › Integration › If something doesn't show has more.

            ## Services
            Compress with {app}, Extract Here, Extract To… and Open in {app} are in every app's Services menu and in Finder under Quick Actions. Shortcuts for them are set in System Settings › Keyboard › Keyboard Shortcuts › Services.

            ## Default app
            Settings › Integration › Open archives with {app} makes {app} open the archive types you tick. **Give All Back** returns every type to the app that had it before; do this before deleting {app}.
            """)
        case .convert: return L("""
            Tools › Convert Archives… (⇧⌘K) turns archives into another format: for example RAR or tar.gz into ZIP, or ZIP into 7z.

            - Each archive is unpacked into a hidden folder beside the new one and packed again; nothing is replaced, and a taken name gets a number.
            - The password can be kept, removed, or replaced with a new one.
            - With "Move originals to the Trash", an original goes only after its new archive tested good.
            - The new archive keeps the original's date.
            - RAR is never a target format.
            """)
        case .commandLine: return L("""
            The command-line tool comes inside the app. App menu › Install Command-Line Tool… links it as `{cli}` in /usr/local/bin (it may ask for an administrator password).

            ## Commands
                {cli} l archive.zip                  list
                {cli} x archive.7z -o ~/Out          extract with folders
                {cli} e archive.zip                  extract without folders
                {cli} t *.zip                        test
                {cli} a -t7z -mx9 Backup.7z Folder   create or add
                {cli} d archive.zip "old/*"          delete entries
                {cli} rn archive.zip a.txt b.txt     rename an entry
                {cli} c -tzip old.rar                convert
                {cli} p archive.zip notes.txt        print an entry
                {cli} i archive.zip                  information
                {cli} open archive.zip               open in the app

            ## Useful options
            - `-p` asks for the password; `-pSECRET` takes it typed (other programs can see typed passwords: avoid it).
            - `-o` output folder (`*` stands for the archive's name), `-ao a|s|r|u` existing files: replace, skip, keep both (the default), replace older.
            - `-x` and `-i` exclude and include masks (`@list.txt` reads a list), `-v100m` volumes, `-mhe` hide names in 7z.
            - `-y` yes to every question, `-q` quiet, `-bb` more detail, `-slt` technical list, `-gui` show the job in the app.

            ## Results
            0 no error · 1 warnings (names that matched nothing, files left out) · 2 error · 7 bad command line · 8 not enough memory · 255 stopped. Ctrl-C stops and removes partial files.

            ## Defaults
            Options in the environment variable {env} and in the file `~/.config/{cli}/options` come before typed ones; `-ignore-defaults` leaves them out. The app's own settings are never used by the tool, so scripts behave the same on every Mac.
            """)
        case .automation: return L("""
            ## AppleScript
            Open Script Editor › File › Open Dictionary… › {app}. Commands: compress, extract, test, list contents of, add, remove, new folder, convert. Each waits until its job ends; `queued true` returns at once.

                tell application "{app}" to extract (POSIX file "/path/Archive.zip") to (path to desktop)

            ## Shortcuts
            macOS runs Shortcuts actions only from apps signed through Apple's developer program, and the free build of {app} isn't: its actions (Compress Files, Extract Archive, Test Archive and the others) are listed in Shortcuts but stop with an error when run. Use the command-line tool instead:

            1. In Shortcuts › Settings › Advanced, turn on Allow Running Scripts.
            2. Add the action Run Shell Script and set Pass Input to "as arguments".
            3. Type a command, for example `for f in "$@"; do "/Applications/{app}.app/Contents/MacOS/{cli}" x -y "$f" -o "${f%/*}"; done` to extract each archive next to itself, or `"/Applications/{app}.app/Contents/MacOS/{cli}" a -tzip ~/Desktop/Archive.zip "$@"` to compress.

            In the shortcut's details, Use as Quick Action puts it in Finder's right-click menu under Quick Actions. The Services Compress with {app}, Extract Here, Extract To… and Open in {app} are there already.

            ## Links for other apps
            Other apps can use links such as `{scheme}://extract?path=/path/Archive.zip&to=/path/Folder`. Commands: open, extract, test, compress (`format=`), convert (`format=`) and collect. Everything but open asks before it runs; Settings › Advanced can turn links off.

            ## Run when done
            Settings › Advanced › Automation runs a script, an AppleScript or a Shortcut after extracting or after compressing. It receives the finished items.
            """)
        case .launchers: return L("""
            Launchers reach {app} through its command-line tool, its links and its Services.

            - **Alfred and LaunchBar:** a File Action or Action that runs `{cli} x "$1"` (extract) or `{cli} a -tzip "$1.zip" "$1"` (compress). Or use the Services "Compress with {app}" and "Extract Here", which both list.
            - **Dropzone:** a "Run shell script" destination with `{cli} a -tzip ~/Desktop/Dropped.zip "$@"`.
            - **Hazel:** a rule with "Run shell script": `{cli} x -y "$1" -o "$(dirname "$1")"` extracts new archives in a watched folder. Add `-sdel` to move them to the Trash afterwards.
            - **BetterTouchTool and Keyboard Maestro:** run a shell script with the command-line tool, or open a link such as `{scheme}://compress?path=…`.

            Install the command-line tool first (App menu › Install Command-Line Tool…).
            """)
        case .dropBar: return L("""
            ## Drop Bar
            Window › Drop Bar shows a small floating panel on every Space with five areas: Extract, Compress (with the default preset), Compress… (to choose), Test and Collect. Settings › General › Dock and menu bar has the same switch; while it's on, the Drop Bar comes back at launch.

            ## Menu bar icon
            Settings › General › Dock and menu bar adds an icon to the menu bar. Drop items on it as on the app icon; its menu has Compress…, Extract…, the Drop Bar, collecting, recent jobs and Settings. With "Dock icon: never", the menu bar icon is always shown.

            ## Collecting
            A collection gathers items from different folders for one new archive: Window › Collection. Window › Collect Copied Items adds every file you copy (⌘C in Finder) while it's ticked; copied text and pictures are ignored.
            """)
        case .schedules: return L("""
            Tools › Scheduled Archiving… saves a compress job and runs it on a schedule: once, every hour, every day, every week, every month, or at login.

            - Each run makes a new archive named with the date and time, so earlier ones are kept. "Keep the last" removes older ones to the Trash.
            - Runs happen even when {app} isn't open, through a small task macOS starts at the chosen time (in ~/Library/LaunchAgents). A Mac that was asleep runs a missed task when it wakes.
            - Tasks can't hold passwords; archives made by a schedule aren't encrypted. Use an encrypted disk or folder for them if needed.
            - Each scheduled run is written to the log (Window › View Log); the window shows every task's last result. Run Now runs a task at once.
            - Turning a task off, removing it, or Remove All… removes its macOS task too.
            """)
        case .settings: return L("""
            ## Moving settings to another Mac
            Settings › General › Settings › Export… saves a file; Import… on the other Mac replaces every setting with it. Saved passwords are never in the file.

            ## Resetting
            - **Reset "Don't Ask Again" Answers** brings back every question you silenced.
            - **Reset All Settings…** puts everything back to standard, including presets and Finder menu choices. Saved passwords stay.

            ## Where settings live
            ~/Library/Preferences/{bundle}.plist. Reveal Settings File shows it in Finder.
            """)
        case .expert: return L("""
            ## Expert settings
            Any setting can be set from Terminal, also those without a control. Quit {app} first, then:

                defaults write {bundle} expert.errorLimit -int 500
                defaults delete {bundle} expert.errorLimit

            Expert values are applied at each launch and can still be changed in Settings for that session. Values of the wrong type are ignored. The names are listed below.

            ## Administrator settings
            An administrator can fix settings with a configuration profile for {bundle} (managed preferences), using the same names without "expert.". Locked settings can't be changed and come straight back; Settings › General says which are locked. For example `finderHidden` hides Finder menu items, and `memoryLimitMB` fixes a memory limit. To forbid saving passwords, force `ForbidSavedPasswords` to true.

            ## Setting names
            """) + "\n" + Self.settingNames()
        case .troubleshooting: return L("""
            ## "{app}" can't be opened because Apple cannot check it
            {app} isn't notarised. Open System Settings › Privacy & Security and click Open Anyway, once.

            ## The Finder menu or Quick Look is missing
            Open {app} once from Applications. Then check System Settings › General › Login Items & Extensions. Logging out and in again makes macOS look for new extensions.

            ## Wrong password
            Passwords are case-sensitive; check the keyboard layout. A ZIP made on Windows with non-English letters in the password may need the password typed the way that system encoded it.

            ## Strange names after extracting
            ZIP archives from older Windows or Japanese systems may use another name encoding. Settings › Extracting › Names in old ZIP archives chooses how {app} reads them (guess, ask when unsure, or a fixed encoding).

            ## "Not enough memory"
            Very large 7z dictionaries need a lot of memory. Settings › Advanced has a memory limit; closing other apps helps.

            ## RAR archives
            {app} opens RAR archives with the unRAR library, but can't make them.

            ## Still stuck
            Help › Save Diagnostic Report… and Help › Report a Problem…
            """)
        case .diagnostics: return L("""
            ## Logs
            Window › View Log shows what jobs did. Settings › Jobs › Logs sets how much is written ("Every step" gives the most detail), how logs are split and how long they're kept. Help › Open Logs Folder shows the files.

            ## Diagnostic report
            Help › Save Diagnostic Report… writes a text file with the app and macOS versions, the Mac model, the engines, the settings and the end of the recent logs. You choose whether file and folder names are included; without them they show as "[name]" with their type. Passwords are never in it. Read it before you send it; nothing is sent by {app}.
            """)
        case .uninstall: return L("""
            1. If {app} opens your archives, choose Settings › Integration › Open archives with {app} › **Give All Back** so each type goes back to the app that had it before.
            2. Remove scheduled tasks: Tools › Scheduled Archiving… › Remove All (or remove ~/Library/LaunchAgents/{bundle}.task.* files).
            3. If you installed the command-line tool, remove the link: `rm /usr/local/bin/{cli}`.
            4. Quit {app} and drag it from Applications to the Trash. Its Finder menu, Quick Look and Spotlight parts go with it.
            5. Optional: delete ~/Library/Application Support/{bundle}, ~/Library/Preferences/{bundle}.plist and ~/Library/Caches/{bundle}. Saved passwords are in Keychain Access, under "{app}".
            """)
        case .releaseNotes: return ReleaseNotes.text
        }
    }

    /// Every setting's name, type and standard value, from the settings themselves (always current).
    static func settingNames() -> String {
        guard let data = try? JSONEncoder().encode(ArchiverCore.Settings.defaults),
              let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return "" }
        return dict.keys.sorted().compactMap { k in
            let v = dict[k]!
            let kind: String
            switch v {
            case let n as NSNumber where CFGetTypeID(n) == CFBooleanGetTypeID(): kind = "-bool " + (n.boolValue ? "true" : "false")
            case let n as NSNumber: kind = (n.stringValue.contains(".") ? "-float " : "-int ") + n.stringValue
            case let s as String: kind = "-string \"\(s)\""
            default: return "- `\(k)` (a list or group: Export… shows its form)"
            }
            return "- `\(k)` \(kind)"
        }.joined(separator: "\n")
    }

    /// Searching: title and text.
    func matches(_ q: String) -> Bool {
        q.isEmpty || title.localizedCaseInsensitiveContains(q) || text.localizedCaseInsensitiveContains(q)
    }
}

/// What changed in each version (G-A11.19), newest first.
enum ReleaseNotes {
    static let versions: [(version: String, notes: String)] = [
        ("0.1.3", L("""
            - Undo and Redo inside an archive go back and forward more than one step.
            - AppleScript: test no longer stops the app, and list contents of works.
            - Test reports each damaged ZIP entry on its own and checks the rest.
            - The Archive menu fits on a laptop screen: fixed places are under Archive › Extract To; Split File… and Join Parts… are in Tools.
            - Rename asks again with what you typed when a name can't be used; clearer wording in choosers and messages.
            - Settings › Jobs says when notifications are turned off for the app in System Settings.
            """)),
        ("0.1.2", L("""
            - What's New lists every version again.
            - Help explains how to use the command-line tool from Shortcuts: the free build's own Shortcuts actions can't run, because macOS runs them only from apps signed through Apple's developer program.
            """)),
        ("0.1.1", L("""
            - The Jobs window grows to show every job, scrolls when they don't fit on the screen, and keeps the newest job in view.
            """)),
        ("0.1.0", L("""
            - The first version: opening, extracting, creating and testing ZIP, 7z, tar and more; opening RAR.
            - Browsing and editing inside archives, with Quick Look and Spotlight.
            - Encryption and saved passwords, split archives, repair and checksums.
            - Finder menu, Services, the command-line tool, AppleScript and Shortcuts.
            - Convert, Drop Bar, menu bar icon, collecting and scheduled archiving.
            """)),
    ]

    static var text: String {
        versions.map { "## " + L("Version %@", $0.version) + "\n" + $0.notes }.joined(separator: "\n\n")
    }

    /// Whether What's New should appear: after an update, not on the first launch.
    static func shouldShow(lastSeen: String, current: String) -> Bool {
        !lastSeen.isEmpty && UpdateCheck.compare(current, lastSeen) == .orderedDescending
    }
}

/// One block of a help page.
enum HelpBlock: Hashable {
    case heading(String), paragraph(String), bullet(String), number(String, String), code(String)

    static func parse(_ text: String) -> [HelpBlock] {
        var out: [HelpBlock] = []
        var code: [String] = []
        func flush() { if !code.isEmpty { out.append(.code(code.joined(separator: "\n"))); code = [] } }
        for raw in text.components(separatedBy: "\n") {
            if raw.hasPrefix("    ") { code.append(String(raw.dropFirst(4))); continue }
            flush()
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.isEmpty { continue }
            if line.hasPrefix("## ") { out.append(.heading(String(line.dropFirst(3)))) }
            else if line.hasPrefix("- ") { out.append(.bullet(String(line.dropFirst(2)))) }
            else if let dot = line.firstIndex(of: "."), line[..<dot].allSatisfy(\.isNumber), !line[..<dot].isEmpty,
                    line[line.index(after: dot)...].hasPrefix(" ") {
                out.append(.number(String(line[..<dot]), String(line[line.index(dot, offsetBy: 2)...])))
            }
            else { out.append(.paragraph(line)) }
        }
        flush()
        return out
    }
}

/// The help window: pages on the left (searchable), the page on the right.
final class HelpModel: ObservableObject {
    @Published var page: HelpPage? = .start
    @Published var search = ""
    var pages: [HelpPage] { HelpPage.allCases.filter { $0.matches(search) } }
}

struct HelpView: View {
    @ObservedObject var model: HelpModel

    var body: some View {
        NavigationSplitView {
            List(model.pages, selection: $model.page) { p in
                Label(HelpPage.fill(p.title), systemImage: p.symbol).tag(p)
            }
            .searchable(text: $model.search, placement: .sidebar, prompt: L("Search Help"))
            .navigationSplitViewColumnWidth(min: 200, ideal: 240)
        } detail: {
            if let p = model.page {
                ScrollView {
                    VStack(alignment: .leading, spacing: 10) {
                        Text(HelpPage.fill(p.title)).font(.title).bold().padding(.bottom, 4)
                        ForEach(Array(HelpBlock.parse(p.text).enumerated()), id: \.offset) { _, b in block(b) }
                    }
                    .textSelection(.enabled)
                    .frame(maxWidth: 680, alignment: .leading)
                    .padding(24)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            } else {
                Text(L("Choose a page.")).foregroundStyle(.secondary)
            }
        }
        .frame(minWidth: 640, idealWidth: 860, minHeight: 360, idealHeight: 600)
    }

    @ViewBuilder func block(_ b: HelpBlock) -> some View {
        switch b {
        case .heading(let t): Text(inline(t)).font(.title3).bold().padding(.top, 8)
        case .paragraph(let t): Text(inline(t)).fixedSize(horizontal: false, vertical: true)
        case .bullet(let t):
            HStack(alignment: .firstTextBaseline, spacing: 6) { Text("•"); Text(inline(t)).fixedSize(horizontal: false, vertical: true) }
        case .number(let n, let t):
            HStack(alignment: .firstTextBaseline, spacing: 6) { Text(n + ".").monospacedDigit(); Text(inline(t)).fixedSize(horizontal: false, vertical: true) }
        case .code(let t):
            ScrollView(.horizontal) {
                Text(t).font(.system(.body, design: .monospaced)).padding(8)
            }
            .background(RoundedRectangle(cornerRadius: 6).fill(Color.secondary.opacity(0.1)))
        }
    }

    func inline(_ s: String) -> AttributedString {
        (try? AttributedString(markdown: s, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))) ?? AttributedString(s)
    }
}

/// A round help button that opens a page (G-A11.18).
struct HelpButton: View {
    let page: HelpPage
    static var open: ((HelpPage) -> Void)?
    var body: some View {
        Button { Self.open?(page) } label: { Image(systemName: "questionmark") }
            .buttonStyle(.bordered)
            .clipShape(Circle())
            .help(L("Help: %@", HelpPage.fill(page.title)))
    }
}

extension AppDelegate {
    @objc func showHelpIndex(_ sender: Any?) { showHelp(nil) }
    @objc func showReleaseNotes(_ sender: Any?) { showHelp(.releaseNotes) }
    @objc func showUninstallHelp(_ sender: Any?) { showHelp(.uninstall) }
    @objc func showCommandLineHelp(_ sender: Any?) { showHelp(.commandLine) }
    @objc func showTroubleshootingHelp(_ sender: Any?) { showHelp(.troubleshooting) }

    /// Shows the help window, on a page or where it was.
    func showHelp(_ page: HelpPage?) {
        if let page { helpModel.page = page; helpModel.search = "" }
        if SelfTest.isRunning { return }
        if helpWindow == nil {
            let w = NSWindow(contentViewController: NSHostingController(rootView: HelpView(model: helpModel)))
            w.title = L("{app} Help")
            w.styleMask = [.titled, .closable, .miniaturizable, .resizable]
            w.isReleasedWhenClosed = false
            w.setFrameAutosaveName("Help")
            if !w.setFrameUsingName("Help") { w.setContentSize(NSSize(width: 860, height: 600)); w.center() }
            helpWindow = w
        }
        helpWindow?.makeKeyAndOrderFront(nil)
    }

    /// After an update, What's New once (G-A11.19). The first launch only records the version.
    func showWhatsNewIfUpdated() {
        let current = AppIdentity.version
        let seen = settings.value.lastVersionSeen
        if seen != current { settings.value.lastVersionSeen = current }
        if ReleaseNotes.shouldShow(lastSeen: seen, current: current) { showHelp(.releaseNotes) }
    }

    // MARK: Diagnostics (G-A11.30)

    @objc func openLogsFolder(_ sender: Any?) {
        try? FileManager.default.createDirectory(at: logs.folder, withIntermediateDirectories: true)
        gateway.reveal([logs.folder])
    }

    @objc func saveDiagnosticReport(_ sender: Any?) {
        let q = Question(title: L("Include file and folder names?"),
                         text: L("The report has the app and macOS versions, your settings and the end of the recent logs. Names of your files and folders can help find a problem, but you may not want to share them. Passwords are never included."),
                         buttons: [L("Leave Names Out"), L("Include Names"), L("Cancel")])
        let answer = gateway.ask(q)
        guard answer != 2 else { return }
        let stamp = LogStore.dayFormat.string(from: Date())
        guard let url = gateway.chooseSaveLocation(name: L("%@ Diagnostic Report %@.txt", AppIdentity.name, stamp),
                                                   message: L("Save the report, read it, then attach it to your message.")) else { return }
        let text = diagnosticReport(includeNames: answer == 1)
        do {
            try text.write(to: url, atomically: true, encoding: .utf8)
            gateway.reveal([url])
        } catch {
            _ = gateway.ask(Question(title: L("The report wasn't saved"), text: error.localizedDescription, buttons: [L("OK")], warning: true))
        }
    }

    func diagnosticReport(includeNames: Bool) -> String {
        let m = Diagnostics.machine()
        let ext: (String, Bool?) -> String = { name, on in name + ": " + (on.map { $0 ? "on" : "off" } ?? "unknown") }
        let facts = Diagnostics.Facts(
            app: AppIdentity.name, version: AppIdentity.version, build: AppIdentity.info["CFBundleVersion"] as? String ?? "?", macOS: m.macOS, model: m.model,
            memoryGB: m.memoryGB,
            engines: ["libarchive " + EngineInfo.libarchiveVersion, "unRAR: " + (UnRAR.isAvailable ? "available" : "not used")],
            extensions: [ext("Finder menu", gateway.finderExtensionEnabled())])
        let files = logs.files().sorted { $0.lastPathComponent > $1.lastPathComponent }.prefix(3)
        let texts = files.map { (name: $0.lastPathComponent, text: (try? String(contentsOf: $0, encoding: .utf8)) ?? "") }
        return Diagnostics.report(facts, settings: settings.value, logs: texts, includeNames: includeNames)
    }
}
