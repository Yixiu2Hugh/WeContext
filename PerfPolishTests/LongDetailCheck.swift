import SwiftUI
import SyncCore

// The smaller flow test has a step limit followed by a jump to the end.
// Here the scroll must actually visit every fragment without a jump.
@main enum LongDetailCheck {
    @MainActor static func main() {
        setbuf(stdout, nil)
        NSApplication.shared.setActivationPolicy(.prohibited)
        DispatchQueue.global().asyncAfter(deadline: .now() + 90) {
            print("FAIL main run loop stalled or walk exceeded deadline")
            exit(2)
        }
        var failures = 0
        func check(_ ok: Bool, _ reason: String) {
            if !ok { print("FAIL", reason); failures += 1 }
        }
        let h = PolishHarness(size: CGSize(width: 780, height: 700))
        let code = (0..<260).map { "let value\($0) = compute(\($0)) // 第 \($0) 行" }.joined(separator: "\n")
        let paragraph = String(repeating: "下面列出已确认的三个阶段的说明与依据。\n\n", count: 12)
        let section = "\(PolishFixture.table)\n\n\(paragraph)\n\n~~~swift\n\(code)\n~~~\n\n"
        let mixed = (0..<86).map { "## 第 \($0) 节\n\n\(section)" }.joined() + "最后一个标记"
        // A legitimate table fragment of the next session can be visible
        // after folding. Give every event a distinct ID to detect stale rows,
        // including non-fragment rows that used to share an ID across sessions.
        var simple = PolishFixture.session(turns: 4, id: "simple")
        simple.order = simple.order.map { "fresh-" + $0 }
        for i in simple.messages.indices { simple.messages[i].id = "fresh-" + simple.messages[i].id }
        for i in simple.toolCalls.indices { simple.toolCalls[i].id = "fresh-" + simple.toolCalls[i].id }
        for i in simple.fileChanges.indices { simple.fileChanges[i].id = "fresh-" + simple.fileChanges[i].id }
        let large = PolishFixture.session(turns: 1000, id: "many")
        var session = PolishFixture.session(turns: 3, id: "long")
        let index = session.messages.firstIndex { $0.id == "a0" }!
        session.messages[index].text = mixed
        let logical = ReadingRow.build(session)
        let parts = ReadingRow.displayRows(logical).filter { $0.message?.id == "a0" }
        let ids = Set(parts.map(\.id))
        check(mixed.utf8.count >= 1048576, "fixture too small")
        check(ids.count == parts.count && ids.count > 86, "unique fragments")
        check(parts.compactMap(\.fragment).joined().utf8.elementsEqual(mixed.utf8), "source bytes")
        check(parts.first?.message?.text == mixed && parts.first?.id == "a0", "copy and anchor")
        check(parts.filter { !$0.continuation }.count == 1 && parts.filter(\.endsMessage).count == 1 && parts.last?.endsMessage == true, "single header and attachment footer")
        check(OutlineQuestion.build(logical).count == 3, "one outline item per question")
        var row = parts[0]
        row.message?.text = String(repeating: "- 密集列表\r\n", count: 350)
        row.keys.append("a0#part:1")
        let dense = ReadingRow.displayRows([row])
        check(dense.count >= 10 && dense[0].keys == row.keys && !dense.dropFirst().contains { $0.id == "a0#part:1" }, "dense list and alias")
        let pulse = Pulse()
        h.pulse = pulse
        func jump(_ id: String) {
            h.model.jump = id
            let took = h.waitFor(id, timeout: 3) { PerfFrames.values[id].map { abs($0.minY) < 1 } ?? false }
            print("jump", id, took, "height", h.documentHeight, "y", PerfFrames.values[id]?.minY as Any)
            check(took >= 0, "jump \(id)")
        }
        func mount(_ s: ArchivedSession, first: String = "q0") {
            PerfFrames.values.removeAll()
            h.model.jump = nil
            h.mount(s, restore: first)
            let ready = h.waitFor("first row", timeout: 5) { PerfFrames.values[first] != nil }
            check(ready >= 0, "mount \(s.id)")
            h.spin(0.4)
            print("mount", s.id, ready, h.documentHeight)
        }
        print("start", mixed.utf8.count, "fragments", ids.count)
        mount(session)
        jump("a0")
        h.spin(0.35)
        var seen = Set<String>()
        func observe() {
            let height = h.reader.documentVisibleRect.height
            for (key, frame) in PerfFrames.values where ids.contains(key) && frame.minY < height && frame.maxY > 0 {
                seen.insert(key)
            }
        }
        observe()
        pulse.start()
        for step in 1...1500 {
            let reader = h.reader
            let target = reader.documentVisibleRect.minY + reader.documentVisibleRect.height * 0.8
            reader.contentView.scroll(to: CGPoint(x: 0, y: target))
            reader.reflectScrolledClipView(reader.contentView)
            h.spin(0.012)
            observe()
            if step % 160 == 0 { print("step", step, "top", Int(h.visibleTop), "height", Int(h.documentHeight), "seen", seen.count) }
            if h.atBottom { print("bottom", step); break }
        }
        pulse.stop()
        let worst = Pulse.summary(pulse.gaps).max
        print("end", h.atBottom, h.documentHeight, "worst", worst, "seen", seen.count, "missing", ids.subtracting(seen).sorted().prefix(8))
        check(h.atBottom && seen == ids, "continuous walk to last fragment")
        check(worst < 0.25, "scrolling exceeds 250 ms")
        h.spin(0.4)
        let stable = h.documentHeight
        let updates = PerfCounters.preference
        h.spin(1.0)
        print("idle updates", PerfCounters.preference - updates, "height drift", h.documentHeight - stable)
        check(abs(h.documentHeight - stable) < 1 && PerfCounters.preference - updates < 10, "layout does not settle")
        jump("q0")
        jump("q1")
        mount(large)
        jump("q600")
        jump("q999")
        mount(simple, first: "fresh-q0")
        jump("fresh-q1")
        check(!PerfFrames.values.isEmpty && PerfFrames.values.keys.allSatisfy { $0.hasPrefix("fresh-") }, "old session remains")
        print("failures", failures)
        exit(failures == 0 ? 0 : 1)
    }
}

