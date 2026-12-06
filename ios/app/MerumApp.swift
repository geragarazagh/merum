// Merum for iPhone: the entry, the window and the one library.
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
        library = Library(store: Store())
        model = Model(library: library)
        // iCloud only in a build that carries the CloudKit entitlement: without it CKContainer stops the process.
        #if MERUM_ICLOUD
        let s = Sync(library: library, database: CloudKitDatabase())
        s.start()
        sync = s
        let ss = SettingsSync(library: library)
        ss.start()
        settingsSync = ss
        #endif
    }
}

@main final class AppDelegate: UIResponder, UIApplicationDelegate {
    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?) -> Bool {
        _ = Merum.shared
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

    #if MERUM_ICLOUD
    func application(_ application: UIApplication,
                     didReceiveRemoteNotification userInfo: [AnyHashable: Any]) async -> UIBackgroundFetchResult {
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
        let w = HistoryWindow(windowScene: ws)
        w.proxy.history = app.library.history.undoManager
        w.watchAppearance()
        w.rootViewController = UIHostingController(rootView: RootView().environment(app.model))
        w.makeKeyAndVisible()
        window = w
    }

    func sceneDidEnterBackground(_ scene: UIScene) {
        Merum.shared.library.flush()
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
