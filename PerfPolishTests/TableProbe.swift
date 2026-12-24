import SwiftUI
@testable import SyncCore

// Measures what one table costs to lay out, and how that scales with the
// number of tables in a reply. This is the load that made outline jumps stall.
@main enum TableProbe {
    @MainActor static func main() {
        setbuf(stdout, nil)
        NSApplication.shared.setActivationPolicy(.prohibited)
        let table = PolishFixture.table
        for count in [1, 4, 16, 36] {
            let text = String(repeating: table + "\n\n", count: count)
            let reply = ReadingRow.build(PolishFixture.session(turns: 1)).first!
            var session = PolishFixture.session(turns: 1)
            if let index = session.messages.firstIndex(where: { $0.id == "a0" }) { session.messages[index].text = text }
            let harness = PolishHarness(size: CGSize(width: 720, height: 600))
            harness.mount(session, restore: "q0")
            let start = ProcessInfo.processInfo.systemUptime
            _ = harness.waitFor("ready", timeout: 20) { harness.documentHeight > 100 }
            let elapsed = ProcessInfo.processInfo.systemUptime - start
            // Walk the reply and record the worst main-thread gap.
            let pulse = Pulse()
            harness.pulse = pulse
            pulse.start()
            var steps = 0
            while !harness.atBottom && steps < 200 {
                let reader = harness.reader
                reader.contentView.scroll(to: CGPoint(x: 0, y: reader.documentVisibleRect.minY + reader.documentVisibleRect.height * 0.9))
                reader.reflectScrolledClipView(reader.contentView)
                harness.spin(0.02)
                steps += 1
            }
            pulse.stop()
            harness.pulse = nil
            let gap = Pulse.summary(pulse.gaps)
            print(String(format: "tables %2d bytes %6d ready %4d ms docHeight %6d steps %3d gap p50=%.0f p95=%.0f max=%.0f",
                         count, text.utf8.count, Int(elapsed * 1000), Int(harness.documentHeight), steps,
                         gap.p50 * 1000, gap.p95 * 1000, gap.max * 1000))
            harness.window.contentView = nil
        }
        // Pure layout cost of the table view, isolated from the transcript.
        for count in [1, 4, 16] {
            let text = String(repeating: table + "\n\n", count: count)
            let start = ProcessInfo.processInfo.systemUptime
            let blocks = ReadingBlock.parse(text)
            let parse = ProcessInfo.processInfo.systemUptime - start
            let host = NSHostingView(rootView: AnyView(ReadingText(text).frame(width: 660)))
            let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 680, height: 600), styleMask: .borderless, backing: .buffered, defer: false)
            window.contentView = host
            let layoutStart = ProcessInfo.processInfo.systemUptime
            host.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.1))
            host.layoutSubtreeIfNeeded()
            let layout = ProcessInfo.processInfo.systemUptime - layoutStart
            print(String(format: "isolated tables %2d blocks %3d parse %3d ms layout %4d ms", count, blocks.count, Int(parse * 1000), Int(layout * 1000)))
            window.contentView = nil
        }
    }
}
