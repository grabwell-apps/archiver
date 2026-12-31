import AppKit
import ArchiverCore

// `--selftest` runs the off-screen self-test and exits: no window, no saved settings, nothing outside temp folders.
if CommandLine.arguments.contains("--selftest") {
    exit(SelfTest.run() ? 0 : 1)
}
// `--print-plist-types <bundle id> <app name>`: the build writes the archive types into Info.plist from here.
if let i = CommandLine.arguments.firstIndex(of: "--print-plist-types"), CommandLine.arguments.count > i + 2 {
    print(ArchiveTypes.plistFragment(bundleID: CommandLine.arguments[i + 1], appName: CommandLine.arguments[i + 2]))
    exit(0)
}
// `--print-type-ids <bundle id>`: the types the Quick Look extension and the Spotlight importer claim, as plist strings.
if let i = CommandLine.arguments.firstIndex(of: "--print-type-ids"), CommandLine.arguments.count > i + 1 {
    print(ArchiveTypes.all(bundleID: CommandLine.arguments[i + 1]).map { "<string>\($0.id)</string>" }.joined())
    exit(0)
}

let app = NSApplication.shared
let delegate = AppDelegate(gateway: LiveGateway(), defaults: .standard, support: StableIDs.supportFolder())
app.delegate = delegate
app.setActivationPolicy(.regular)
app.run()
