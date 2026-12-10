// The toolbar's checks at rest, in ad hoc builds only (trial.swift runs them): the bar's items, what is in the » overflow,
// the right-click menu (none: the bar is fixed), layout passes of the bar and the process's CPU while idle, and the
// widths at which the bar shows whole beside every sidebar width.
//
//   barcheck <label>      the bar now: its items, the overflow, the right-click menu, idle layout and CPU
//   idle <seconds>        the bar's layout passes and the process's CPU while nothing happens
//   sbneed, sbsweep       the note's need per sidebar width; the bar at the minimum for every sidebar width
#if TRIALS
import AppKit
import ObjectiveC

/// Layout passes of the window's bar (NSToolbarView, AppKit's own view), counted by wrapping its layout method.
enum BarLayouts {
    nonisolated(unsafe) static var count = 0
    /// Layouts of other bars (the measuring copy in Sizer), counted apart.
    nonisolated(unsafe) static var others = 0
    nonisolated(unsafe) static weak var window: NSWindow?
    nonisolated(unsafe) private static var installed = false

    static func install() {
        guard !installed, let cls = NSClassFromString("NSToolbarView") else { return }
        installed = true
        let sel = #selector(NSView.layout)
        typealias Layout = @convention(c) (AnyObject, Selector) -> Void
        // The class's own layout if it has one, NSView's otherwise (then added to the class, so other views are untouched).
        var own: Method?
        var n: UInt32 = 0
        if let list = class_copyMethodList(cls, &n) {
            for i in 0..<Int(n) where method_getName(list[i]) == sel { own = list[i] }
            free(list)
        }
        let original = unsafeBitCast(method_getImplementation(own ?? class_getInstanceMethod(NSView.self, sel)!), to: Layout.self)
        let block: @convention(block) (AnyObject) -> Void = { view in
            if let w = window, (view as? NSView)?.window === w { count += 1 } else { others += 1 }
            original(view, sel)
        }
        let imp = imp_implementationWithBlock(block)
        if let own { method_setImplementation(own, imp) } else { class_addMethod(cls, sel, imp, "v@:") }
    }
}

/// The longest the main thread went without answering, seen from another thread.
enum Watchdog {
    nonisolated(unsafe) static var beat = CACurrentMediaTime()
    nonisolated(unsafe) static var worst = 0.0
    nonisolated(unsafe) private static var started = false

    @MainActor static func start() {
        guard !started else { return }
        started = true
        let t = Timer(timeInterval: 0.02, repeats: true) { _ in beat = CACurrentMediaTime() }
        RunLoop.main.add(t, forMode: .common)
        Thread.detachNewThread {
            while true {
                Thread.sleep(forTimeInterval: 0.05)
                let gap = CACurrentMediaTime() - beat
                if gap > worst { worst = gap }
                if gap > 5 { FileHandle.standardError.write(Data("watchdog: main thread stuck \(Int(gap)) s\n".utf8)) }
            }
        }
    }
    static func reset() { beat = CACurrentMediaTime(); worst = 0 }
}

@MainActor enum BarCheck {
    static func cpuSeconds() -> Double {
        var u = rusage()
        getrusage(RUSAGE_SELF, &u)
        return Double(u.ru_utime.tv_sec) + Double(u.ru_utime.tv_usec) / 1e6 + Double(u.ru_stime.tv_sec) + Double(u.ru_stime.tv_usec) / 1e6
    }

    static func wait(_ s: Double) async { try? await Task.sleep(nanoseconds: UInt64(s * 1e9)) }

    /// The bar's layout passes a second and the CPU share while idle, after a settle.
    static func idle(settle: Double, look: Double) async -> (layouts: Double, cpu: Double) {
        await wait(settle)
        let c0 = BarLayouts.count, t0 = CACurrentMediaTime(), u0 = cpuSeconds()
        await wait(look)
        let dt = CACurrentMediaTime() - t0
        return (Double(BarLayouts.count - c0) / dt, (cpuSeconds() - u0) / dt)
    }

    static func find(_ v: NSView, _ name: String) -> NSView? {
        if String(describing: type(of: v)).contains(name) { return v }
        for s in v.subviews { if let f = find(s, name) { return f } }
        return nil
    }

    /// The items of the menu a right click on the bar would open, asked of the view under the click as AppKit asks it, at
    /// the bar's empty part over the note, its middle and over the sidebar: empty for a fixed bar.
    static func rightClickMenu(_ win: NSWindow) -> [String] {
        guard let frame = win.contentView?.superview, let bar = find(frame, "NSToolbarView") else { return ["no bar"] }
        let r = bar.convert(bar.bounds, to: nil)
        var points = [NSPoint(x: r.maxX - 12, y: r.midY), NSPoint(x: r.midX, y: r.midY), NSPoint(x: r.minX + 120, y: r.midY)]
        if let side = win.toolbar?.items.first(where: { $0.itemIdentifier == .sidebarTrackingSeparator })?.view {
            points.insert(NSPoint(x: side.convert(side.bounds, to: nil).maxX + 30, y: r.midY), at: 0)
        }
        var titles: [String] = []
        for p in points {
            guard let e = NSEvent.mouseEvent(with: .rightMouseDown, location: p, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                             windowNumber: win.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1) else { continue }
            var v = frame.hitTest(p)
            while let view = v {
                if let m = view.menu(for: e) { titles += m.items.map { $0.isSeparatorItem ? "—" : $0.title }; break }
                v = view.superview
            }
        }
        return titles
    }

    /// The bar's items that are buttons (not spaces) and how many of them are out of the overflow; the search as a field.
    static func overflow(_ tb: NSToolbar) -> (wanted: Int, shown: Int, searchFolded: Bool) {
        let spacers: Set<NSToolbarItem.Identifier> = [.flexibleSpace, .space, .sidebarTrackingSeparator]
        let wanted = tb.items.filter { !spacers.contains($0.itemIdentifier) }.count
        let shown = (tb.visibleItems ?? []).filter { !spacers.contains($0.itemIdentifier) }.count
        var folded = false
        for case let s as NSSearchToolbarItem in tb.items where s.searchField.isHiddenOrHasHiddenAncestor { folded = true }
        return (wanted, shown, folded)
    }

    static func barcheck(_ label: String, _ app: App) async {
        guard let win = app.main.window, let tb = win.toolbar else { return }
        BarLayouts.window = win; BarLayouts.install(); Watchdog.start()
        let i = await idle(settle: 1.0, look: 2.0)
        let o = overflow(tb)
        Trial.record(["barcheck": label, "bar": tb.items.map(\.itemIdentifier.rawValue), "fixedBar": tb.items.map(\.itemIdentifier) == MainWindow.barItems,
                      "buttons": o.wanted, "shown": o.shown, "searchFolded": o.searchFolded, "idleLayoutsPerS": i.layouts,
                      "idleCPU": i.cpu, "rightClickMenu": rightClickMenu(win), "frame": NSStringFromRect(win.frame),
                      "min": NSStringFromSize(win.minSize), "sidebarCollapsed": app.main.split.splitViewItems[0].isCollapsed,
                      "stored": (UserDefaults.standard.dictionary(forKey: "NSToolbar Configuration Merum")?["TB Item Identifiers"] as? [String]) ?? []])
    }

    /// The window at the minimum plus what a wider sidebar takes, for every sidebar width: the note's part of the bar is
    /// the same width each time, so the bar must show the same.
    static func sidebarSweep(_ app: App) async {
        guard let win = app.main.window, let tb = win.toolbar else { return }
        let m = win.minSize
        var rows: [[String: Any]] = []
        for extra in [0.0, 1, 2, 3, 4, 6, 10] {
            for sb in stride(from: MainWindow.sidebarMin, through: MainWindow.sidebarMax, by: 2) {
                win.setFrame(NSRect(x: 40, y: 40, width: m.width + (sb - MainWindow.sidebarMin) + extra, height: m.height), display: true)
                app.main.split.splitView.setPosition(sb, ofDividerAt: 0)
                win.layoutIfNeeded()
                await wait(0.05)
                let o = overflow(tb)
                let side = app.main.split.splitViewItems[0].viewController.view.frame.width
                if o.shown < o.wanted || o.searchFolded {
                    rows.append(["extra": extra, "sidebarAsked": sb, "sidebar": side, "window": win.frame.width, "shown": o.shown, "wanted": o.wanted, "folded": o.searchFolded])
                }
            }
        }
        Trial.record(["sidebarSweep": NSStringFromSize(m), "bad": rows.count, "rows": Array(rows.prefix(40))])
    }

    /// For several sidebar widths, the narrowest window at which the bar shows everything (scanned point by point from
    /// narrow to wide, and from wide to narrow), the minimum's own sidebar width as reference.
    static func sidebarNeed(_ app: App) async {
        guard let win = app.main.window, let tb = win.toolbar else { return }
        let keep = win.minSize, ed = app.main.split.splitViewItems[1], edMin = ed.minimumThickness
        let sideItem = app.main.split.splitViewItems[0], sideMax = sideItem.maximumThickness
        win.minSize = NSSize(width: 100, height: 100); ed.minimumThickness = 10; sideItem.maximumThickness = MainWindow.sidebarMax
        var out: [[String: Any]] = []
        for sb in stride(from: MainWindow.sidebarMin, through: MainWindow.sidebarMax, by: 8) + [MainWindow.sidebarMax] {
            func ok(_ width: CGFloat) -> Bool? {
                win.setFrame(NSRect(x: 40, y: 40, width: width, height: keep.height), display: true)
                app.main.split.splitView.setPosition(sb, ofDividerAt: 0)
                win.layoutIfNeeded()
                guard abs(sideItem.viewController.view.frame.width - sb) < 0.5 else { return nil }
                let o = overflow(tb); return o.shown >= o.wanted && !o.searchFolded
            }
            var down: CGFloat = 0, up: CGFloat = 0
            _ = ok(sb + 900)
            for wd in stride(from: sb + 700, through: sb + 200, by: -1) { if ok(wd) == true { down = wd } else { break } }
            _ = ok(sb + 250)
            for wd in stride(from: sb + 250, through: sb + 700, by: 1) where ok(wd) == true { up = wd; break }
            out.append(["sb": sb, "noteFromWide": down - sb, "noteFromNarrow": up - sb])
        }
        win.minSize = keep; ed.minimumThickness = edMin; sideItem.maximumThickness = sideMax
        Trial.record(["sidebarNeed": NSStringFromSize(keep), "editorMin": app.main.editorMin, "rows": out])
    }
}
#endif
