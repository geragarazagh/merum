// Merum for Mac: plain-text notes in one window called by a hot key (⌥⌘M until the person sets another).
//
// Opened by a person it shows the window; started at login (--login, from the agent in the bundle) or with
// --background it shows nothing and waits for the hot key. merum-cli (cli.swift) runs from the same binary.
// The notes live in ~/Library/Application Support/Merum (the core's Store); the Mac's own settings (the hot key, Keep on
// Top, Save To, the window's frame) in the app's defaults. Network: iCloud and Sparkle's daily update check only
// (the Mac App Store edition, built with -D APPSTORE: iCloud only; the store updates it).
import AppKit

let args = CommandLine.arguments

// Open at Login: launchd starts this copy with --login; it starts the app through `open -g … --background` and exits,
// because launchd kills what it started when the agent is unregistered (dev/apps.md, «Open at Login»). Only as the one
// argument, as the agent passes it: anywhere among others it turned any call into a start that exits 0
// (`merum-cli write 1 --login` wrote nothing and said nothing; security pass 2026-12-14, F3).
if args.dropFirst().filter({ !$0.hasPrefix("-psn_") }) == ["--login"] {
    if let me = Bundle.main.bundleIdentifier,
       !NSRunningApplication.runningApplications(withBundleIdentifier: me).contains(where: { $0 != .current }) {
        #if APPSTORE
        // Sandboxed (the Mac App Store edition): macOS drops a sandboxed app's launch arguments, so the agent leaves
        // the word in the app's own defaults (the same container) and starts it without activating it.
        UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: "loginStart")
        UserDefaults.standard.synchronize()
        let done = DispatchSemaphore(value: 0)
        let c = NSWorkspace.OpenConfiguration()
        c.activates = false
        c.addsToRecentItems = false
        NSWorkspace.shared.openApplication(at: Bundle.main.bundleURL, configuration: c) { _, _ in done.signal() }
        _ = done.wait(timeout: .now() + 30)
        #else
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        p.arguments = ["-g", Bundle.main.bundlePath, "--args", "--background"]
        try? p.run()
        p.waitUntilExit()
        #endif
    }
    exit(0)
}

Store.testCopy = appBundle.bundleIdentifier?.hasSuffix(".test") == true   // before the command line reads a folder

// The Mac App Store edition is sandboxed and has no merum-cli (its Mach port would need an app group's name): the
// command line comes with the edition from GitHub.
#if !APPSTORE
_ = MainActor.assumeIsolated { runCLI(args) }
#endif

// One copy at a time: two would write the same store. A second one started from a terminal shows the first's window.
if let me = Bundle.main.bundleIdentifier,
   NSRunningApplication.runningApplications(withBundleIdentifier: me).contains(where: { $0 != .current }) {
    #if !APPSTORE
    _ = CommandServer.send(["show"])
    #endif
    exit(0)
}

// The window never takes a Space of its own (it comes over the one in use, window.swift): no Enter Full Screen item.
UserDefaults.standard.register(defaults: ["NSFullScreenMenuItemEverywhere": false])

MainActor.assumeIsolated {
    var dir = Store.defaultDirectory
    #if TRIALS
    if let i = args.firstIndex(of: "--data"), i + 1 < args.count { dir = URL(fileURLWithPath: args[i + 1]) }
    #endif
    let library = Library(store: Store(dir: dir))
    let app = NSApplication.shared
    var background = args.contains("--background")
    #if APPSTORE
    // Started by the login agent (above) within the last minute: the word is used once.
    let login = UserDefaults.standard.double(forKey: "loginStart")
    if login > 0 {
        UserDefaults.standard.removeObject(forKey: "loginStart")
        if abs(Date().timeIntervalSince1970 - login) < 60 { background = true }
    }
    #endif
    let delegate = App(library: library, background: background)
    app.delegate = delegate
    // Accessory for good (app.swift says why).
    app.setActivationPolicy(.accessory)
    withExtendedLifetime(delegate) { app.run() }
}
