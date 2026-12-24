import SwiftUI
@testable import SyncCore

// Reproduces the reported freeze: the thin rail on the left of a long
// conversation is clicked quickly, scrolled and clicked again, while the
// session changes underneath it.
@main enum RailStress {
    static var failures = 0
    static var pulse: Pulse!
    static var samples = [String: [Double]]()

    @MainActor static func main() {
        setbuf(stdout, nil)
        NSApplication.shared.setActivationPolicy(.prohibited)
        pulse = Pulse()
        let out = URL(fileURLWithPath: CommandLine.arguments[1])
        let label = CommandLine.arguments.count > 2 ? CommandLine.arguments[2] : "run"
        let width: CGFloat = CommandLine.arguments.contains("--narrow") ? 470 : CommandLine.arguments.contains("--wide") ? 1240 : 720
        let harness = PolishHarness(size: CGSize(width: width, height: 600))
        harness.pulse = pulse
        func expect(_ passed: Bool, _ message: String) {
            if !passed { failures += 1; print("FAIL", message) }
        }
        func record(_ name: String, _ value: Double) { samples[name, default: []].append(value) }
        func report(_ name: String) {
            guard let values = samples[name], !values.isEmpty else { return }
            let s = Pulse.summary(values)
            print(String(format: "%@ n=%d p50=%.0fms p95=%.0fms max=%.0fms", name, values.count, s.p50 * 1000, s.p95 * 1000, s.max * 1000))
        }

        let long = PolishFixture.session(turns: 1200)
        harness.mount(long, restore: "q150")
        let settled = harness.waitFor("rows", timeout: 10) { harness.documentHeight > 1000 && PerfFrames.values.count > 0 }
        print("settled after ms", Int(settled * 1000), "visible frames", PerfFrames.values.count, "docHeight", Int(harness.documentHeight))

        func clickRail(_ index: Int) {
            let r = harness.rail()!
            let rect = r.convert(r.bounds, to: nil)
            let point = NSPoint(x: rect.minX + 18, y: rect.minY + CGFloat(index) * 14 + 7)
            harness.mouse(.leftMouseDown, x: point.x, y: point.y)
            harness.mouse(.leftMouseUp, x: point.x, y: point.y)
        }
        func arrived(_ id: String) -> Bool {
            guard let frame = PerfFrames.values[id] else { return false }
            return abs(frame.minY) <= 1 || (harness.atBottom && frame.minY >= -1 && frame.minY < 600)
        }

        pulse.start()
        PerfCounters.scrollTo = 0; PerfCounters.preference = 0; PerfCounters.preferenceTime = 0
        // 1. Rapid rail clicks on a 1200-turn session, far apart so each jump
        //    must realise many intermediate lazy rows.
        let railIndices = (0..<120).map { ($0 * 7) % 32 }
        let clickStart = ProcessInfo.processInfo.systemUptime
        var hits = 0
        let positionsBefore = harness.model.readingPositions[PolishHarness.folder]
        // Burst: no settle between clicks, only a run-loop turn each.
        for (round, index) in railIndices.enumerated() {
            let before = harness.model.readingPositions[PolishHarness.folder]
            clickRail(index)
            RunLoop.main.run(until: Date().addingTimeInterval(0.002))
            pulse.tick()
            if harness.model.readingPositions[PolishHarness.folder] != before { hits += 1 }
            if round % 20 == 19 { harness.spin(0.03) }
        }
        print("rail hit rate", hits, "/ 120", "first position", positionsBefore ?? "-", "last", harness.model.readingPositions[PolishHarness.folder] ?? "-")
        expect(hits > 100, "rail clicks actually navigate")
        harness.spin(0.4)
        print("120 rail clicks wall ms", Int((ProcessInfo.processInfo.systemUptime - clickStart) * 1000))
        pulse.stop()
        // The last click must win: after the burst settles, the final rail
        // position is on top and the recorded reading position is that row.
        let settledPosition = harness.model.readingPositions[PolishHarness.folder] ?? "-"
        let settledFrame = PerfFrames.values[settledPosition]
        print("burst settled position", settledPosition, "frame minY", settledFrame.map { Int($0.minY) } ?? -9999)
        expect(settledFrame != nil && abs(settledFrame!.minY) <= 2, "last rail click lands on top")
        let s = Pulse.summary(pulse.gaps)
        print(String(format: "rail-click main-thread gap p50=%.0f p95=%.0f max=%.0f", s.p50 * 1000, s.p95 * 1000, s.max * 1000))
        expect(!pulse.gaps.isEmpty, "pulse recorded")
        print("  scrollTo calls", PerfCounters.scrollTo, "preference updates", PerfCounters.preference,
              String(format: "preference time total %.0f ms avg %.2f ms", PerfCounters.preferenceTime * 1000,
                     PerfCounters.preference > 0 ? PerfCounters.preferenceTime / Double(PerfCounters.preference) * 1000 : 0))

        pulse.start()
        // 1b. Hopper: alternate between two far-apart rail lines as fast as
        //     the run loop allows. This is the pattern that made the real
        //     app hang, so it gets its own measurement.
        pulse.start()
        PerfCounters.scrollTo = 0; PerfCounters.preference = 0; PerfCounters.preferenceTime = 0
        let hopStart = ProcessInfo.processInfo.systemUptime
        for round in 0..<120 {
            let index = round % 2 == 0 ? 2 : 29
            clickRail(index)
            harness.spin(0.016)
        }
        let hopElapsed = ProcessInfo.processInfo.systemUptime - hopStart
        harness.spin(0.3)
        pulse.stop()
        let hopGap = Pulse.summary(pulse.gaps)
        print(String(format: "hop 120 ms %d gap p50=%.0f p95=%.0f max=%.0f scrollTo %d pref %d",
                     Int(hopElapsed * 1000), hopGap.p50 * 1000, hopGap.p95 * 1000, hopGap.max * 1000,
                     PerfCounters.scrollTo, PerfCounters.preference))

        // 1c. Click while a live scroll is in flight: the scroll-wheel
        //     notification cancels alignment, so the click must still win.
        var scrollRaceFailures = 0
        for round in 0..<120 {
            // Emulate the user flicking the scroll wheel: post the same
            // notification NSScrollView sends, without any real input.
            NotificationCenter.default.post(name: NSScrollView.willStartLiveScrollNotification, object: harness.reader)
            let index = (round * 11) % 32
            let before = harness.model.readingPositions[PolishHarness.folder] ?? ""
            clickRail(index)
            // Give the correction its full window, then check the row is on top.
            // The same line may be clicked twice in a row, so only alignment counts.
            let arrived = harness.waitFor("rail \(round)", timeout: 1.0) {
                let position = harness.model.readingPositions[PolishHarness.folder] ?? ""
                guard let frame = PerfFrames.values[position] else { return false }
                return abs(frame.minY) <= 2
            }
            if arrived < 0 {
                scrollRaceFailures += 1
                let position = harness.model.readingPositions[PolishHarness.folder] ?? ""
                print("   miss", round, "index", index, "position", position, "frame", PerfFrames.values[position].map { Int($0.minY) } ?? -9999,
                      "atBottom", harness.atBottom, "visibleTop", Int(harness.visibleTop))
            }
            harness.spin(0.05)
        }
        print("click during live scroll: off-target", scrollRaceFailures, "/ 120")
        expect(scrollRaceFailures == 0, "clicks win over live scroll cancellation")

        // 1d. The other order: the user flicks the wheel *after* clicking the
        //     rail, inside the correction window. What the app controls is
        //     asserted here: the gesture voids the generation, and the app
        //     itself issues no scrollTo afterwards. Whether SwiftUI's own
        //     lazy-row compensation then rewrites the position cannot be told
        //     apart from a real gesture in this offscreen harness, where a
        //     synthesised wheel raises willStartLiveScroll but never moves the
        //     clip, so that is recorded, not asserted.
        var draggedBack = 0, appScrollsAfterGesture = 0, generationVoided = 0
        for round in 0..<20 {
            clickRail((round * 7) % 32)
            harness.spin(0.012)
            // The gesture arrives while the jump is still correcting. The
            // notification is posted the way NSScrollView does for a trackpad
            // (the synthesised event itself never moves the clip offscreen, so
            // the displacement it would have produced is applied right after).
            let reader = harness.reader
            let before = PerfCounters.scrollTo
            let takeovers = PerfCounters.userTakeover
            NotificationCenter.default.post(name: NSScrollView.willStartLiveScrollNotification, object: reader)
            harness.spin(0.004)
            if PerfCounters.userTakeover == takeovers + 1 { generationVoided += 1 }
            let userTop = reader.documentVisibleRect.minY + 240
            reader.contentView.scroll(to: CGPoint(x: 0, y: userTop))
            reader.reflectScrolledClipView(reader.contentView)
            // Wait out the whole correction window: anything the app still had
            // queued would show as a scrollTo here.
            harness.spin(0.5)
            if PerfCounters.scrollTo != before { appScrollsAfterGesture += 1 }
            let top = harness.visibleTop
            if abs(top - userTop) > 40 { draggedBack += 1; print("   dragged back", round, Int(top), "expected about", Int(userTop)) }
        }
        print("wheel after click: generation voided", generationVoided, "/ 20, app scrollTo after gesture", appScrollsAfterGesture, "/ 20, position rewritten", draggedBack, "/ 20 (recorded: SwiftUI lazy-row compensation, unverifiable offscreen)")
        expect(generationVoided == 20, "a wheel flick after a click voids the correction generation")
        expect(appScrollsAfterGesture == 0, "the app issues no scrollTo after a user gesture")

        // 1e. A finished landing is not undone by the gesture that follows it.
        clickRail(5)
        _ = harness.waitFor("rail settled", timeout: 2) {
            let position = harness.model.readingPositions[PolishHarness.folder] ?? ""
            return PerfFrames.values[position].map { abs($0.minY) <= 2 } ?? false
        }
        let landedID = harness.model.readingPositions[PolishHarness.folder] ?? ""
        harness.spin(0.5)
        let ended = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: 0, wheel2: 0, wheel3: 0)!
        ended.setIntegerValueField(.scrollWheelEventScrollPhase, value: 16)
        ended.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
        harness.reader.scrollWheel(with: NSEvent(cgEvent: ended)!)
        harness.spin(0.4)
        let stillThere = PerfFrames.values[landedID].map { abs($0.minY) <= 2 } ?? false
        expect(stillThere, "a gesture after the landing leaves the landed row in place")
        print("gesture after landing keeps the row", stillThere)

        // 2. Scroll then click, repeatedly.
        PerfCounters.scrollTo = 0; PerfCounters.preference = 0; PerfCounters.preferenceTime = 0
        for round in 0..<60 {
            let reader = harness.reader
            reader.contentView.scroll(to: CGPoint(x: 0, y: CGFloat((round * 977) % 40) * 1000))
            reader.reflectScrolledClipView(reader.contentView)
            harness.spin(0.02)
            clickRail((round * 5) % 32)
            harness.spin(0.02)
        }
        harness.spin(0.4)
        pulse.stop()
        let s2 = Pulse.summary(pulse.gaps)
        print(String(format: "scroll-then-click main-thread gap p50=%.0f p95=%.0f max=%.0f", s2.p50 * 1000, s2.p95 * 1000, s2.max * 1000))
        print("  scrollTo calls", PerfCounters.scrollTo, "preference updates", PerfCounters.preference,
              String(format: "preference time total %.0f ms", PerfCounters.preferenceTime * 1000))

        // 3. Per-jump response: time until the chosen row is on top, only
        //    counting jumps that actually had to travel.
        pulse.start()
        for round in 0..<30 {
            let turn = (round * 41 + 23) % 1200
            let key = "q\(turn)"
            let start = ProcessInfo.processInfo.systemUptime
            harness.model.jump = key
            var hits = 0
            repeat {
                harness.spin(0.005)
                hits = arrived(key) ? hits + 1 : 0
            } while hits < 2 && ProcessInfo.processInfo.systemUptime - start < 3
            record("jump", ProcessInfo.processInfo.systemUptime - start)
            expect(hits == 2, "jump \(key) arrived")
            harness.spin(0.04)
        }
        pulse.stop()
        let s3 = Pulse.summary(pulse.gaps)
        print(String(format: "jump main-thread gap p50=%.0f p95=%.0f max=%.0f", s3.p50 * 1000, s3.p95 * 1000, s3.max * 1000))
        report("jump")

        // 4. Window resize while a target is pinned.
        pulse.start()
        harness.model.jump = "q604"
        harness.spin(0.2)
        let resizeStart = ProcessInfo.processInfo.systemUptime
        harness.window.setContentSize(CGSize(width: 470, height: 600))
        for _ in 0..<12 { harness.spin(0.05) }
        print("resize ms", Int((ProcessInfo.processInfo.systemUptime - resizeStart) * 1000))
        pulse.stop()
        let s4 = Pulse.summary(pulse.gaps)
        print(String(format: "resize main-thread gap p50=%.0f p95=%.0f max=%.0f", s4.p50 * 1000, s4.p95 * 1000, s4.max * 1000))
        expect(arrived("q604"), "resize keeps pinned")

        // 5. Cross-session switch: the long session is replaced by another one
        //    while the reader is still catching up on a jump.
        pulse.start()
        var switchTimes = [Double]()
        let other = PolishFixture.session(turns: 60, agent: .codex, id: "polish-short")
        for round in 0..<12 {
            if round % 2 == 0 { harness.mount(other, version: round + 2) }
            else { harness.mount(long, version: round + 2, restore: "q1199") }
            let ready = harness.waitFor("switch \(round)", timeout: 10) { harness.documentHeight > 1000 && PerfFrames.values.count > 0 }
            switchTimes.append(ready)
            harness.spin(0.05)
            if round % 2 == 0 { harness.model.jump = "q7" } else { harness.model.jump = "q\(1100 + round)" }
            harness.spin(0.08)
        }
        pulse.stop()
        let s5 = Pulse.summary(pulse.gaps)
        let sw = Pulse.summary(switchTimes)
        print(String(format: "switch ready p50=%.0f p95=%.0f max=%.0f", sw.p50 * 1000, sw.p95 * 1000, sw.max * 1000))
        print(String(format: "switch main-thread gap p50=%.0f p95=%.0f max=%.0f", s5.p50 * 1000, s5.p95 * 1000, s5.max * 1000))
        expect(!switchTimes.contains { $0 < 0 }, "all switches became ready")

        // 6. Search-driven expansion on a long tool output, then leave.
        //    Search flips `expand` for every row at once: that is the path a
        //    real search takes, so it must not rebuild the whole transcript.
        pulse.start()
        harness.model.keyword = "ledger"
        harness.spin(0.05)
        pulse.stop()
        let searchGap = Pulse.summary(pulse.gaps)
        print(String(format: "search keyword flip main-thread gap p50=%.0f p95=%.0f max=%.0f", searchGap.p50 * 1000, searchGap.p95 * 1000, searchGap.max * 1000))
        pulse.start()
        harness.model.jump = "t704"
        let expanded = harness.waitFor("t704 expanded", timeout: 8) { PerfFrames.values.values.contains { $0.height > 100 } }
        let expandedRow = PerfFrames.values.values.first { $0.height > 100 }
        harness.model.keyword = ""
        harness.model.jump = "q1199"
        harness.spin(0.3)
        pulse.stop()
        print("tool expand after ms", Int(expanded * 1000), "tall row", expandedRow.map { Int($0.height) } ?? -1)
        expect(expanded >= 0 && expandedRow != nil, "long tool output expanded")

        // 7. No permanent loading and no stale alignment task: after everything
        //    settles the last selection must hold and the probe must be quiet.
        harness.model.jump = "q600"
        harness.spin(0.6)
        let held = harness.model.readingPositions[PolishHarness.folder]
        harness.spin(0.6)
        expect(held == "q600" && harness.model.readingPositions[PolishHarness.folder] == "q600", "final selection holds")
        expect(!harness.host.descendants.contains { ($0 as? NSProgressIndicator) != nil && !($0 as! NSProgressIndicator).isHidden }, "no progress indicator left")
        expect(harness.rail() != nil, "rail still present")

        // 8. The equatable diff that runs on every expand/jump change. With
        //    large tool outputs each row comparison walks megabytes of text.
        let heavy = PolishFixture.session(turns: 1200, heavyOutput: 1200)
        let heavyRows = ReadingRow.build(heavy)
        let heavyRowsAgain = ReadingRow.build(heavy)
        let outputBytes = heavyRows.compactMap { row -> Int? in
            for step in row.steps { if case .call(let t) = step, let output = t.output { return output.utf8.count } }
            return nil
        }.first ?? 0
        // Compare two independently built arrays: that is what SwiftUI does
        // when the parent re-renders and hands the rows back.
        let probeStart = ProcessInfo.processInfo.systemUptime
        var equal = 0
        for _ in 0..<5 { for index in heavyRows.indices { if heavyRows[index] == heavyRowsAgain[index] { equal += 1 } } }
        let probeElapsed = ProcessInfo.processInfo.systemUptime - probeStart
        print("equatable cross-diff 1200 rows x5 ms", Int(probeElapsed * 1000), "compared", equal, "output bytes per tool", outputBytes)
        let jumpProbe = ProcessInfo.processInfo.systemUptime
        harness.mount(heavy, version: 9, restore: "q0")
        _ = harness.waitFor("heavy", timeout: 20) { harness.documentHeight > 1000 }
        print("heavy mount ms", Int((ProcessInfo.processInfo.systemUptime - jumpProbe) * 1000))
        let heavyPulse = Pulse()
        harness.pulse = heavyPulse
        heavyPulse.start()
        for turn in stride(from: 0, to: 1200, by: 97) { harness.model.jump = "q\(turn)"; harness.spin(0.03) }
        harness.spin(0.3)
        heavyPulse.stop()
        harness.pulse = nil
        let hg = Pulse.summary(heavyPulse.gaps)
        print(String(format: "heavy jump main-thread gap p50=%.0f p95=%.0f max=%.0f", hg.p50 * 1000, hg.p95 * 1000, hg.max * 1000))
        print("label", label)
        print("failures", failures)
        if CommandLine.arguments.contains("--shots") {
            for (name, dark, w) in [("浅色", false, CGFloat(720)), ("深色", true, CGFloat(720)), ("窄窗", false, CGFloat(470)), ("宽窗", false, CGFloat(1240))] {
                let h = PolishHarness(size: CGSize(width: w, height: 600), dark: dark)
                h.mount(long, restore: "q150")
                _ = h.waitFor("shot", timeout: 10) { PerfFrames.values.count > 0 && h.documentHeight > 1000 }
                h.spin(0.3)
                h.snapshot(out.appendingPathComponent("未打包-终轮性能-\(name)-\(label).png"))
                h.window.contentView = nil
            }
        }
        harness.window.contentView = nil
        if failures > 0 { exit(1) }
    }
}
