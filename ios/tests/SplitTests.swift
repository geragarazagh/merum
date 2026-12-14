// The iPad's two columns (Split.swift) with «War and Peace»: opening it and switching notes must cost what they cost in
// the iPhone's stack. The same steps run in both forms in one process (Model.split on and off), so the two lines of
// figures compare like with like on any simulator or device; the iPhone's own are in AGENTS.md, «Measured (iPhone)».
// Each figure is main-thread work: the step, then layout and CATransaction.flush (the next frame's drawing included).
import QuartzCore
import UIKit
import XCTest
@testable import Merum

@MainActor final class SplitTests: XCTestCase {
    private func ms(_ s: Double) -> Double { (s * 10000).rounded() / 10 }
    private func flush(_ v: UIView) { v.layoutIfNeeded(); CATransaction.flush() }
    private func frame() { RunLoop.main.run(until: Date().addingTimeInterval(1.0 / 60)) }
    private func time(_ v: UIView, _ body: () -> Void) -> Double {
        let t = CACurrentMediaTime(); body(); flush(v); let w = ms(CACurrentMediaTime() - t); frame(); return w
    }
    private func median(_ a: [Double]) -> String { let s = a.sorted(); return "\(s[s.count / 2]) / \(s.last!)" }
    private func log(_ k: String, _ v: Any) { print("MERUMSPLIT \(k) \(v)") }

    func testOpenAndSwitch() throws {
        guard let url = Bundle(for: SplitTests.self).url(forResource: "war-and-peace", withExtension: "txt") else {
            throw XCTSkip("bench/war-and-peace.txt is not in the test bundle")
        }
        let text = try String(contentsOf: url, encoding: .utf8)
        for split in [false, true] {
            let lib = Library()
            let small = Note(title: "Small", position: 1, storage: NSTextStorage(string: "Milk, bread."))
            let big = Note(title: "War and Peace", position: 2, storage: NSTextStorage(string: text))
            lib.restore([small, big])
            let model = Model(library: lib)
            model.setSplit(split)
            let w = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first!.windows.first!
            let host = model.editors.container
            host.frame = w.bounds
            w.addSubview(host)
            defer { host.removeFromSuperview() }
            let form = split ? "split" : "stack"
            model.show(small); model.editors.showCurrent(); flush(host)
            for _ in 0..<10 { frame() }
            log("\(form) open.big", time(host) { model.show(big); model.editors.showCurrent() })
            var there: [Double] = [], back: [Double] = []
            for _ in 0..<10 {
                there.append(time(host) { model.show(small); model.editors.showCurrent() })
                back.append(time(host) { model.show(big); model.editors.showCurrent() })
            }
            log("\(form) switch.toSmall", median(there))
            log("\(form) switch.toBig", median(back))
            XCTAssertTrue(host.shown?.note === big)
            if split { XCTAssertNotNil(host.line, "the counter line stands in the container") }
            else { XCTAssertNil(host.line) }
        }
    }

    /// A standalone model whose editor fills the window, in the form asked (as testOpenAndSwitch).
    private func standalone(_ notes: [Note], split: Bool) throws -> (Model, EditorContainer) {
        let lib = Library()
        lib.restore(notes)
        let model = Model(library: lib)
        // No keyboard and no dock: the test plays the keyboard's frames itself (this model's dock, taking the input, put
        // a real bar on screen whose frames reached the observers between the steps; below).
        model.editors.focusNext = false
        model.setSplit(split)
        let w = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first?.windows.first)
        let host = model.editors.container
        host.frame = w.bounds
        w.addSubview(host)
        model.editors.showCurrent()
        // After showCurrent, which turns the dock on and may hand it the input.
        let dock = host.dock
        if dock.isFirstResponder { _ = dock.resignFirstResponder() }
        dock.enabled = false
        flush(host)
        return (model, host)
    }

    /// Two columns, the keyboard up; the window narrowed to the stack, the keyboard put away there; widened again: the
    /// counter line stands at the bottom, not where the keyboard's top was (code review 2026-12-13, M3). And widened
    /// with the keyboard still up, the line is on the keyboard.
    func testCounterLineAfterTheStackAndBack() throws {
        let n = Note(title: "A", position: 1, storage: NSTextStorage(string: "Milk, bread."))
        let (model, host) = try standalone([n], split: true)
        defer { _ = host.shown?.resignFirstResponder(); host.removeFromSuperview() }
        let w = try XCTUnwrap(host.window), screen = try XCTUnwrap(w.windowScene?.screen.bounds)
        let up = CGRect(x: 0, y: screen.height - 350, width: screen.width, height: 350)
        let down = CGRect(x: 0, y: screen.height, width: screen.width, height: 0)
        let ed: Editors = model.editors
        ed.keyboard(frame: up, duration: 0, curve: 7); flush(host)
        XCTAssertEqual(host.keyboardOverlap, 350, accuracy: 1, "on the keyboard")
        model.setSplit(false); flush(host)
        ed.keyboard(frame: down, duration: 0, curve: 7); flush(host)
        model.setSplit(true); flush(host)
        XCTAssertEqual(host.keyboardOverlap, 0, accuracy: 0.5, "no keyboard: nothing to stand on")
        let line = try XCTUnwrap(host.line)
        XCTAssertEqual(line.frame.maxY, host.bounds.maxY - host.safeAreaInsets.bottom, accuracy: 1, "the line at the bottom")
        model.setSplit(false); flush(host)
        // In the stack the bar rides on the keyboard, its frame part of the keyboard's.
        let bar = max(ed.bar.frame.height, KeyboardBar.height)
        ed.keyboard(frame: up.insetBy(dx: 0, dy: -bar / 2).offsetBy(dx: 0, dy: -bar / 2), duration: 0, curve: 7); flush(host)
        model.setSplit(true); flush(host)
        XCTAssertEqual(host.keyboardOverlap, 350, accuracy: 1, "widened with the keyboard up: the line on it")
        // The stack's bar alone (the keyboard down there) is no keyboard on the two columns.
        model.setSplit(false); flush(host)
        ed.keyboard(frame: CGRect(x: 0, y: screen.height - bar, width: screen.width, height: bar), duration: 0, curve: 7); flush(host)
        model.setSplit(true); flush(host)
        XCTAssertEqual(host.keyboardOverlap, 0, accuracy: 0.5, "the bar alone: nothing to stand on")
    }

    /// The open note deleted (from the list, by an undo, on another device): its neighbour or a fresh draft takes its
    /// place, and the counter and Share follow it instead of keeping the gone note's figures (review M8).
    func testCounterFollowsTheNoteThatTakesTheDeletedOnesPlace() throws {
        let big = Note(title: "Big", position: 1, storage: NSTextStorage(string: String(repeating: "word ", count: 2000)))
        let small = Note(title: "Small", position: 2, storage: NSTextStorage(string: "hi"))
        let (model, host) = try standalone([big, small], split: true)
        defer { _ = host.shown?.resignFirstResponder(); host.removeFromSuperview() }
        model.show(big); model.editors.showCurrent()
        XCTAssertEqual(model.facts?.characters, big.length)
        model.deleteOpen()
        XCTAssertTrue(model.current === small)
        let end = Date().addingTimeInterval(2)
        while Date() < end, model.facts?.characters != small.length { frame() }
        XCTAssertEqual(model.facts?.characters, small.length, "the neighbour's count")
        model.deleteOpen()
        XCTAssertNotNil(model.draft)
        let end2 = Date().addingTimeInterval(2)
        while Date() < end2, model.facts?.characters != 0 { frame() }
        XCTAssertEqual(model.facts?.characters, 0, "the draft's count: Share off")
    }
}
