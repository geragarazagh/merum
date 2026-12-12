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
}
