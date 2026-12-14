// Simulator-only, Debug-only modes (nothing of this exists in a device build):
//   -merumMonkey <seconds>   random fast operations through the real model and editor: compose, typing, select all +
//                            delete, undo and redo bursts, a whole-book paste, back and forward, sort changes while
//                            editing, pins, deletes. Every step checks that the library and the screen agree; the tally
//                            goes to tmp/monkey.txt.
//   -merumShots              the notes of the App Store pictures: a book, a picture read as text, everyday notes
//                            (-shotsOpen N, -shotsSize P, -shotsEmpty, -shotsStart, -shotsMany, -shotsNone: see shots()).
//   -merumCaret              a note typed into at its end (characters, Return, a paste) with the keyboard up: after
//                            each, the caret's clearance above what covers the text's bottom (the bar's fade) and
//                            whether it is in view, to tmp/caret.txt; a pause after each phase for a screenshot
//                            (tmp/caret-phase.txt names the phase on screen). Then, the caret at the end and the
//                            keyboard up, the window turned all the ways it supports (landscape right, upside down,
//                            landscape left, portrait), measured after each turn. On the iPad's two columns «what
//                            covers» is the counter line (Editors.line), not the keyboard's bar.
// Both work on the simulator's own store, which they empty first.
#if DEBUG && targetEnvironment(simulator)
import UIKit
import Vision

@MainActor enum SimulatorModes {
    /// The launch arguments, a string of several split into words (a runner may pass them as one).
    static var args: [String] { ProcessInfo.processInfo.arguments.flatMap { $0.split(separator: " ").map(String.init) } }

    static func runIfAsked() {
        if let i = args.firstIndex(of: "-merumMonkey") {
            let secs = i + 1 < args.count ? Double(args[i + 1]) ?? 60 : 60
            Task { try? await Task.sleep(for: .seconds(2)); await monkey(seconds: secs) }
        }
        if args.contains("-merumShots") { Task { await shots() } }
        if args.contains("-merumCaret") { Task { try? await Task.sleep(for: .seconds(2)); await caret() } }
    }

    private static var app: Merum { Merum.shared }
    private static var lib: Library { app.library }
    private static var model: Model { app.model }
    private static var log: [String] = []
    private static func say(_ s: String) {
        log.append(s)
        try? log.joined(separator: "\n").appending("\n")
            .write(to: URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("monkey.txt"), atomically: true, encoding: .utf8)
    }

    private static func book() -> String {
        let path = args.firstIndex(of: "-merumBook").flatMap { $0 + 1 < args.count ? args[$0 + 1] : nil } ?? ""
        let text = (try? String(contentsOfFile: path, encoding: .utf8)) ?? String(repeating: "Война и мир. War and Peace. ", count: 100_000)
        // The file's first line is a download site's header, not the book.
        return text.split(separator: "\n", maxSplits: 1).last.map(String.init) ?? text
    }

    private static func emptyLibrary() {
        lib.delete(lib.notes)
        lib.history.undoManager.removeAllActions()
    }

    private static func pause(_ ms: Int) async { try? await Task.sleep(for: .milliseconds(ms)) }

    // MARK: monkey

    private static func monkey(seconds: Double) async {
        say("start \(Date())")
        emptyLibrary()
        let bookText = book()
        let end = Date().addingTimeInterval(seconds)
        var counts: [String: Int] = [:]
        var problems: [String] = []
        model.compose()
        await pause(400)
        while Date() < end {
            let op = Int.random(in: 0..<100)
            let name: String
            switch op {
            case 0..<14:
                name = "compose"; model.compose()
            case 14..<38:
                name = "type"
                if let tv = model.editors.container.shown {
                    for ch in ["M", "e", "r", "u", "m", " ", "ж", "\n"].shuffled().prefix(Int.random(in: 1...8)) {
                        if model.editors.textView(tv, shouldChangeTextIn: tv.selectedRange, replacementText: ch) { tv.insertText(ch) }
                    }
                }
            case 38..<48:
                name = "selectAllDelete"
                if let tv = model.editors.container.shown, let n = tv.note {
                    model.editors.replace(NSRange(location: 0, length: n.length), with: "", in: tv, kind: .cut)
                }
            case 48..<60 where !args.contains("-noUndo"):
                name = "undoBurst"
                let um = lib.history.undoManager
                for _ in 0..<Int.random(in: 1...6) where um.canUndo { um.undo() }
                if Bool.random() { for _ in 0..<Int.random(in: 1...3) where um.canRedo { um.redo() } }
            case 60..<63:
                name = "hugePaste"
                if let tv = model.editors.container.shown {
                    model.editors.replace(tv.selectedRange, with: bookText, in: tv, kind: .paste)
                }
            case 63..<75:
                name = "backForward"
                model.path = []
                await pause(Int.random(in: 0...250))
                if let r = model.rows.randomElement() { model.open(r.id) } else { model.compose() }
            case 75..<83:
                name = "sortWhileEditing"
                lib.sort = Library.Sort.allCases.randomElement()!
                lib.ascending.toggle()
            case 83..<90:
                name = "pin"
                if let r = model.rows.randomElement() { model.togglePin([r.id]) }
            case 90..<96:
                name = "deleteNote"
                if let r = model.rows.randomElement() { model.delete([r.id]) }
            default:
                name = "textSize/other"
                lib.textSize = Library.textSizes.randomElement()!
            }
            counts[name, default: 0] += 1
            await pause(Int.random(in: 0...40))
            // The screen and the library agree: the shown view belongs to the shown note, which the library holds or
            // which is the draft; every row is a note.
            if let tv = model.editors.container.shown, tv.note !== model.current, model.path == [.editor] {
                // SwiftUI puts the new view up on its next update; only a mismatch that outlives that is a fault.
                await pause(300)
                if let tv2 = model.editors.container.shown, tv2.note !== model.current, model.path == [.editor] {
                    problems.append("view/note mismatch after \(name)")
                }
            }
            if let c = model.open, !lib.contains(c), model.path == [.editor] { problems.append("open note not in library after \(name)") }
            if model.rows.count != lib.notes.count { problems.append("rows \(model.rows.count) vs notes \(lib.notes.count) after \(name)") }
        }
        model.path = []
        await pause(600)
        say("monkey \(Int(seconds)) s: \(counts.values.reduce(0, +)) operations \(counts.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: " "))")
        say("notes at the end \(lib.notes.count), problems \(problems.count)")
        for p in Set(problems) { say("problem: \(p)") }
        say("done")
    }

    // MARK: the App Store pictures

    private static func shots() async {
        emptyLibrary()
        lib.sort = .manual
        lib.textSize = 100
        func make(_ text: String, name: String? = nil, pinned: Bool = false) -> Note {
            let n = lib.newNote()
            n.storage.mutableString.setString(text)
            if let name { lib.rename(n, to: name) }
            if pinned { lib.pin([n], true) }
            return n
        }
        let war = make(book(), name: "War and Peace", pinned: true)
        _ = make("Milk\nEggs\nRye bread\nLemons\nCoffee beans\nOlive oil")
        // A picture with no file behind it, read as the paste reads it (Vision, on the device).
        let recognised = await Paste.recognize(recipeImage())
        _ = make(recognised.isEmpty ? "(nothing recognised)" : recognised)
        _ = make("git log --oneline --graph --all\ngit switch -c release\ngit push -u origin release")
        _ = make("Ideas for the weekend:\n– the river walk at seven\n– finish the chapter on Austerlitz\n– fix the bike's back brake")
        // -shotsMany: twenty-five more short notes, so the list scrolls.
        if args.contains("-shotsMany") {
            for i in 1...25 { _ = make("Short note \(i): a line of plain text.") }
        }
        // The texts above went into the storages behind the library's back: one more change of the list (a note made
        // and deleted) makes the rows read them, or the last note's row says «No additional text».
        lib.delete([lib.newNote()])
        // -shotsNone: no notes at all (the empty library).
        if args.contains("-shotsNone") { lib.delete(lib.notes) }
        lib.history.undoManager.removeAllActions()
        // -shotsOpen N opens the Nth note of the list (0: the book), -shotsSize P sets the text size.
        if let i = args.firstIndex(of: "-shotsSize"), i + 1 < args.count, let v = Int(args[i + 1]) { lib.textSize = v }
        var target = war
        if args.contains("-shotsEmpty") { target = lib.newNote() }
        if args.contains("-shotsNone") {
            model.path = [.editor]
            model.editors.container.shown?.accessibilityIdentifier = "shots-ready"
            say("shots ready")
            return
        }
        if let i = args.firstIndex(of: "-shotsOpen"), i + 1 < args.count, let k = Int(args[i + 1]), k < lib.notes.count { target = lib.notes[k] }
        model.path = []
        model.show(target)
        model.path = [.editor]
        // -shotsStart: the note shown from its beginning (its long paragraphs).
        if args.contains("-shotsStart") {
            await pause(1500)
            model.editors.container.shown?.endPending = false   // else the open's «keep the end in view» wins
            model.editors.select(NSRange(location: 0, length: 0), in: target)
            await pause(500)
        }
        // A UI test waits for this: the shown text view named «shots-ready».
        model.editors.container.shown?.accessibilityIdentifier = "shots-ready"
        say("shots ready")
        // -shotsNoKeyboard: no input at all once the open has settled (its keyboard retries end within 2 s): no caret,
        // and on the iPad no hardware keyboard's shortcuts bar, which the dock would keep holding the input for.
        if args.contains("-shotsNoKeyboard") {
            await pause(3000)
            let c = model.editors.container
            if let tv = c.shown, tv.isFirstResponder { _ = tv.resignFirstResponder() }
            if c.dock.isFirstResponder { _ = c.dock.resignFirstResponder() }
        }
    }

    /// A screenshot-like picture of a recipe, drawn here, for the paste-a-picture note.
    private static func recipeImage() -> CGImage {
        let size = CGSize(width: 1179, height: 900)
        let img = UIGraphicsImageRenderer(size: size).image { ctx in
            UIColor.white.setFill(); ctx.fill(CGRect(origin: .zero, size: size))
            let title: [NSAttributedString.Key: Any] = [.font: UIFont.systemFont(ofSize: 64, weight: .bold), .foregroundColor: UIColor.black]
            let body: [NSAttributedString.Key: Any] = [.font: UIFont.systemFont(ofSize: 46), .foregroundColor: UIColor.darkGray]
            ("Buckwheat Pancakes" as NSString).draw(at: CGPoint(x: 60, y: 60), withAttributes: title)
            let lines = ["200 g buckwheat flour", "2 eggs", "300 ml milk", "1 tsp baking powder", "A pinch of salt",
                         "Rest the batter for 20 minutes,", "then fry on a hot pan."]
            for (i, l) in lines.enumerated() { (l as NSString).draw(at: CGPoint(x: 60, y: 190 + i * 90), withAttributes: body) }
        }
        return img.cgImage!
    }

    // MARK: caret clearance

    private static func caret() async {
        let tmp = URL(fileURLWithPath: NSTemporaryDirectory())
        var out: [String] = []
        func write() { try? out.joined(separator: "\n").appending("\n").write(to: tmp.appendingPathComponent("caret.txt"), atomically: true, encoding: .utf8) }
        func phase(_ p: String) { try? p.write(to: tmp.appendingPathComponent("caret-phase.txt"), atomically: true, encoding: .utf8) }
        emptyLibrary()
        let lines = (1...40).map { "Line \($0): the quick brown fox jumps over the lazy dog, again and again." }.joined(separator: "\n")
        model.compose()
        await pause(1500)
        guard let tv = model.editors.container.shown else { out.append("no editor"); write(); return }
        model.editors.replace(NSRange(location: 0, length: 0), with: lines, in: tv, kind: .paste)
        await pause(1500)
        /// The caret's line against the top of the bar's fade (what hides the text's bottom), in the window.
        func measure(_ label: String) {
            guard let w = tv.window, let pos = tv.selectedTextRange?.end else { return }
            let c = tv.convert(tv.caretRect(for: pos), to: w)
            let bar = model.editors.bar, line = model.editors.line
            let split = model.split
            let barTop = split ? line.convert(line.bounds, to: w).minY : bar.convert(bar.bounds, to: w).minY
            // The row's top: the bar's solid strip begins there and its fade 24 points above.
            let rowTop = split ? barTop : barTop + max(0, bar.bounds.height - KeyboardBar.height - bar.under)
            let fadeTop = rowTop - 24
            let visBottom = tv.convert(CGPoint(x: 0, y: tv.contentOffset.y + tv.bounds.height - tv.adjustedContentInset.bottom), to: w).y
            let tvTop = tv.convert(CGPoint(x: 0, y: tv.contentOffset.y), to: w).y
            out.append("\(label) tvTop \(Int(tvTop)) visBottom \(Int(visBottom)) barTop \(Int(barTop)) barH \(Int(split ? line.bounds.height : bar.bounds.height)) caretBottom \(Int(c.maxY)) fadeTop \(Int(fadeTop)) clearance \(Int(fadeTop - c.maxY)) lineHeight \(Int(model.editors.font.lineHeight)) offset \(Int(tv.contentOffset.y)) contentH \(Int(tv.contentSize.height)) boundsH \(Int(tv.bounds.height)) insetB \(Int(tv.adjustedContentInset.bottom)) ci \(Int(tv.contentInset.bottom)) safeB \(Int(tv.safeAreaInsets.bottom)) reserve \(Int(model.editors.reserve)) overlap \(Int(model.editors.container.keyboardOverlap)) firstResponder \(tv.isFirstResponder) inView \(tv.caretInView && c.maxY <= fadeTop) split \(split) window \(Int(w.bounds.width))x\(Int(w.bounds.height)) screen \(Int(w.bounds.height)) size \(UIApplication.shared.preferredContentSizeCategory.rawValue)")
            write()
        }
        measure("start")
        phase("start"); await pause(3000)
        for (i, ch) in "Typing at the end".enumerated() {
            if model.editors.textView(tv, shouldChangeTextIn: tv.selectedRange, replacementText: String(ch)) { tv.insertText(String(ch)) }
            await pause(60)
            if i % 6 == 5 { measure("type\(i)") }
        }
        await pause(400); measure("typed")
        phase("typed"); await pause(3000)
        for i in 0..<3 {
            if model.editors.textView(tv, shouldChangeTextIn: tv.selectedRange, replacementText: "\n") { tv.insertText("\n") }
            await pause(300); measure("return\(i)")
        }
        phase("return"); await pause(3000)
        model.editors.replace(tv.selectedRange, with: "\n" + lines, in: tv, kind: .paste)
        await pause(1000); measure("paste")
        phase("paste"); await pause(3000)
        // Turns with the keyboard up and the caret at the end: the caret's line must stay above what covers the bottom.
        // The window is asked to turn each way it supports; where the system refuses (an iPad's full-screen and
        // windowed modes allow no programmatic turn), the device is turned from outside (a UI test, XCUIDevice) and
        // every turn seen in the next 30 s is measured 1.5 s after the window took its new size.
        phase("turns")
        var refused = false
        if let scene = tv.window?.windowScene {
            let turns: [(String, UIInterfaceOrientationMask)] = [("landscapeRight", .landscapeRight), ("upsideDown", .portraitUpsideDown),
                                                                  ("landscapeLeft", .landscapeLeft), ("portrait", .portrait)]
            for (name, mask) in turns where !refused {
                guard scene.windows.first?.rootViewController?.supportedInterfaceOrientations.contains(mask) ?? false else { continue }
                scene.requestGeometryUpdate(.iOS(interfaceOrientations: mask)) { _ in refused = true }
                await pause(2000)
                if !refused { measure("turn-\(name)") }
            }
        }
        if refused, let w = tv.window {
            func now() -> String { "\(w.bounds.size) \(w.windowScene?.effectiveGeometry.interfaceOrientation.rawValue ?? 0)" }
            var seen = now()
            for _ in 0..<200 {
                await pause(200)
                guard now() != seen else { continue }
                seen = now()
                await pause(1500)
                let o = w.windowScene?.effectiveGeometry.interfaceOrientation.rawValue ?? 0
                measure("turn-to-orientation\(o)")
            }
        }
        phase("done")
    }
}
#endif
