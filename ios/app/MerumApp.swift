// Merum for iPhone and iPad: the entry, the window and the one library.
//
// UIKit owns the window (a UIHostingController inside it) for one reason: the window's undo manager. Shake to undo
// with no text view active (the list) asks the window, and it must reach the core's History, not a manager of its own.
import SwiftUI
import UIKit

/// The process's one library and what hangs off it.
@MainActor final class Merum {
    static let shared = Merum()
    let library: Library
    let model: Model
    #if MERUM_ICLOUD
    private(set) var sync: Sync?
    private(set) var settingsSync: SettingsSync?
    #endif

    private init() {
        #if DEBUG
        // The unit tests run inside the app: never on the notes of the phone they run on, nor on its iCloud.
        let testing = NSClassFromString("XCTestCase") != nil
        library = Library(store: testing ? Store(dir: FileManager.default.temporaryDirectory.appendingPathComponent("MerumTests-\(UUID().uuidString)")) : Store())
        #else
        let testing = false
        library = Library(store: Store())
        #endif
        model = Model(library: library)
        if !testing { Self.removeLeftFiles(); startSync() }
    }

    /// Files a run that was ended left in the temporary folder: upload copies (Sync) and the copies of Save….
    private static func removeLeftFiles() {
        #if MERUM_ICLOUD
        CloudKitDatabase.removeLeftFiles()
        #endif
        let fm = FileManager.default, dir = fm.temporaryDirectory
        for f in (try? fm.contentsOfDirectory(atPath: dir.path)) ?? [] where f.hasPrefix(Editors.saveFolder) { try? fm.removeItem(at: dir.appendingPathComponent(f)) }
    }

    /// Started by a silent push before the phone's first unlock since a restart, the app cannot read its files yet: no
    /// note is loaded, written or synced (Store.locked) until they can be read, and then all begins as at a launch.
    func unlock() {
        guard library.store?.locked == true, library.loadIfLocked() else { return }
        startSync()
    }

    private func startSync() {
        guard library.store?.locked != true else { return }
        // iCloud only in a build that carries the CloudKit entitlement: without it CKContainer stops the process.
        #if MERUM_ICLOUD
        guard sync == nil else { return }
        let s = Sync(library: library, database: CloudKitDatabase())
        s.start()
        sync = s
        let ss = SettingsSync(library: library)
        ss.start()
        settingsSync = ss
        #endif
    }

    /// What was typed last goes up before iOS suspends the app, a few seconds after it leaves the screen; asked for
    /// only when something waits.
    func sendBeforeSuspend() {
        #if MERUM_ICLOUD
        guard let sync, sync.waiting else { return }
        let app = UIApplication.shared
        var task = UIBackgroundTaskIdentifier.invalid
        func end() { if task != .invalid { app.endBackgroundTask(task); task = .invalid } }
        task = app.beginBackgroundTask(withName: "Merum: last edits to iCloud") { end() }
        Task { @MainActor in
            await sync.sendNow()
            end()
        }
        #endif
    }
}

@main final class AppDelegate: UIResponder, UIApplicationDelegate {
    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?) -> Bool {
        _ = Merum.shared
        NotificationCenter.default.addObserver(forName: UIApplication.protectedDataDidBecomeAvailableNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { Merum.shared.unlock() }
        }
        LineFields.install()   // one-line fields take one line of sane length (LineFields.swift)
        #if DEBUG && targetEnvironment(simulator)
        SimulatorModes.runIfAsked()
        Probe.runIfAsked()
        #endif
        #if MERUM_ICLOUD
        application.registerForRemoteNotifications()
        #if DEBUG
        CloudCheck.runIfAsked()
        SyncProbe.runIfAsked()
        #endif   // the zone's silent pushes; no alert, badge or sound is asked for
        #endif
        return true
    }

    // MARK: the iPad's keys (Split.swift, KeyMenu): reached at the end of the responder chain, from the text or the list

    override func buildMenu(with builder: UIMenuBuilder) {
        super.buildMenu(with: builder)
        KeyMenu.build(builder)
    }

    private var model: Model { Merum.shared.model }
    private var split: SplitController? {
        SplitController.current
    }

    @objc func newNote(_ sender: Any?) { model.compose() }
    @objc func deleteNote(_ sender: Any?) {
        if let ringed = split?.ringedNote { model.delete([ringed]) } else { model.deleteOpen() }
    }
    @objc func saveNote(_ sender: Any?) { model.editors.save() }
    @objc func zoomIn(_ sender: Any?) { model.editors.stepTextSize(1) }
    @objc func zoomOut(_ sender: Any?) { model.editors.stepTextSize(-1) }
    @objc func actualSize(_ sender: Any?) { model.editors.stepTextSize(0) }
    @objc func notesList(_ sender: Any?) { split?.showList() }
    /// ⌃⌘F: the list in front (over the note in portrait) and the keys in its search field, as iPad Notes' Note List Search.
    @objc func searchNotes(_ sender: Any?) {
        guard let split else { return }
        let hidden = split.displayMode == .secondaryOnly
        split.show(.primary)
        split.view.window?.endEditing(true)
        guard hidden else { model.searchList(); return }
        // The list coming over the note (portrait): its field takes the keys once it is on screen; asked while the
        // column was still off screen the focus was dropped and nothing showed (A16 simulator, iPadOS 27.2).
        if let tc = split.transitionCoordinator {
            tc.animate(alongsideTransition: nil) { [model] _ in model.searchList() }
        } else {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [model] in model.searchList() }   // the overlay's slide
        }
    }
    @objc func pinNote(_ sender: Any?) { if let n = model.open { model.togglePin([n.id]) } }
    @objc func sortBy(_ sender: Any?) {
        guard let raw = (sender as? UICommand)?.propertyList as? String, let s = Library.Sort(rawValue: raw) else { return }
        model.setSort(s)
    }
    @objc func sortOrder(_ sender: Any?) {
        guard let p = (sender as? UICommand)?.propertyList as? [String], p.count == 2 else { return }
        model.setAscending(p[1] == "1")
    }
    @objc func openNoteAtIndex(_ sender: Any?) {
        guard let i = (sender as? UICommand)?.propertyList as? Int, i < model.library.notes.count else { return }
        model.open(model.library.notes[i].id)
    }
    /// ⌘F in the list: Find in Note, as the Mac's Find… reaches the note from anywhere in the window. In the text the
    /// text view's own find interaction answers first.
    override func find(_ sender: Any?) { model.editors.findInNote() }

    override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
        switch action {
        case #selector(deleteNote(_:)): return split?.listFocused == true && model.open != nil
        case #selector(saveNote(_:)): return model.open != nil && model.noteInFront
        case #selector(zoomIn(_:)): return model.textSize < Library.textSizes.last!
        case #selector(zoomOut(_:)): return model.textSize > Library.textSizes.first!
        case #selector(openNoteAtIndex(_:)):
            guard let i = (sender as? UICommand)?.propertyList as? Int else { return false }
            return i < model.library.notes.count
        case #selector(find(_:)): return model.split
        case #selector(notesList(_:)), #selector(searchNotes(_:)): return model.split
        case #selector(pinNote(_:)): return model.open != nil && model.noteInFront
        case #selector(sortOrder(_:)):
            guard let p = (sender as? UICommand)?.propertyList as? [String], p.count == 2 else { return false }
            return Self.orderFits(p[0], model.sort)
        default: return super.canPerformAction(action, withSender: sender)
        }
    }

    override func validate(_ command: UICommand) {
        super.validate(command)
        // The first nine notes' names beside ⌘1…⌘9; a key with no note under it is not shown (the Mac's Window menu).
        if command.action == #selector(openNoteAtIndex(_:)), let i = command.propertyList as? Int {
            let notes = model.library.notes
            command.attributes = i < notes.count ? [] : .hidden
            command.title = i < notes.count ? notes[i].title : "Note \(i + 1)"
        }
        switch command.action {
        case #selector(pinNote(_:)):
            command.title = model.open?.pinned == true ? "Unpin Note" : "Pin Note"
        case #selector(sortBy(_:)):
            command.state = (command.propertyList as? String) == model.sort.rawValue ? .on : .off
        case #selector(sortOrder(_:)):
            guard let p = command.propertyList as? [String], p.count == 2 else { return }
            // Only the pair that fits the sort shows, none for Manual (the Mac's validateMenuItem).
            let fits = Self.orderFits(p[0], model.sort)
            command.attributes = fits ? [] : .hidden
            command.state = fits && (p[1] == "1") == model.ascending ? .on : .off
        default: break
        }
    }

    /// Whether a direction of the kind «date» or «title» belongs to the sort.
    static func orderFits(_ kind: String, _ sort: Library.Sort) -> Bool {
        switch sort {
        case .manual: return false
        case .title: return kind == "title"
        case .edited, .created: return kind == "date"
        }
    }

    #if MERUM_ICLOUD
    func application(_ application: UIApplication,
                     didReceiveRemoteNotification userInfo: [AnyHashable: Any]) async -> UIBackgroundFetchResult {
        Merum.shared.unlock()
        switch await Merum.shared.sync?.handlePushAndWait(userInfo) ?? .noData {
        case .newData: return .newData
        case .noData: return .noData
        case .failed: return .failed
        }
    }
    #endif
}

final class SceneDelegate: UIResponder, UIWindowSceneDelegate {
    var window: UIWindow?

    func scene(_ scene: UIScene, willConnectTo session: UISceneSession, options: UIScene.ConnectionOptions) {
        guard let ws = scene as? UIWindowScene else { return }
        let app = Merum.shared
        app.unlock()
        let w = HistoryWindow(windowScene: ws)
        w.proxy.history = app.library.history.undoManager
        w.watchAppearance()
        // The iPad gets the split (Split.swift), which collapses to the same RootView in a compact width; the iPhone
        // gets RootView itself, exactly as before the iPad.
        if UIDevice.current.userInterfaceIdiom == .pad {
            w.rootViewController = SplitController(model: app.model)
            // Known before the first note is shown (launch opens the last note ready to type): regular width is the
            // two columns, compact the stack; the split corrects it on every collapse and expand.
            app.model.setSplit(ws.traitCollection.horizontalSizeClass == .regular)
        } else {
            w.rootViewController = UIHostingController(rootView: RootView().environment(app.model))
        }
        w.makeKeyAndVisible()
        window = w
    }

    func sceneDidEnterBackground(_ scene: UIScene) {
        Merum.shared.library.flush()
        Merum.shared.sendBeforeSuspend()
    }

    // In front the core fetches at once and then every 15 s (silent pushes are throttled); behind, pushes and the
    // next time in front bring changes.
    func sceneDidBecomeActive(_ scene: UIScene) {
        #if MERUM_ICLOUD
        Merum.shared.sync?.setForeground(true)
        #endif
    }

    func sceneWillResignActive(_ scene: UIScene) {
        #if MERUM_ICLOUD
        Merum.shared.sync?.setForeground(false)
        #endif
    }
}

/// The window's undo manager is the History's, behind the same forwarding manager the text views use: whatever asks
/// the window (shake on the list, a text field in an alert) undoes the one history and registers nothing of its own.
final class HistoryWindow: UIWindow {
    let proxy = ForwardingUndoManager()
    override var undoManager: UndoManager? { proxy }

    // The app switcher's card must be in one appearance. Behind, iOS turns the window to the other appearance for its
    // second picture and turns it back; SwiftUI then reads the old one again but does not redraw (iOS 27.2: the list's
    // rows, the search field and New Note kept the light colours over the dark background). A later picture, taken
    // while the app is still behind (a refresh, as after a silent push), showed that mix on the card, 2026-12-05.
    // So once the turning is over every view is laid out again, which makes SwiftUI draw. The wait: on the next turn
    // of the run loop the glass buttons still came out with a rim the real picture has not; after 0.3 s the next
    // picture matched pixel for pixel. The background task keeps the app running until then.
    private var redrawPending = false
    func watchAppearance() {
        registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (w: HistoryWindow, _: UITraitCollection) in
            w.redrawInBackground()
        }
    }
    private func redrawInBackground() {
        let app = UIApplication.shared
        guard !redrawPending, app.applicationState == .background else { return }
        redrawPending = true
        let task = app.beginBackgroundTask()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
            if let self {
                self.redrawPending = false
                self.layOutAll(self)
                self.layoutIfNeeded()
            }
            app.endBackgroundTask(task)
        }
    }
    private func layOutAll(_ view: UIView) {
        view.setNeedsLayout()
        view.subviews.forEach(layOutAll)
    }
}
