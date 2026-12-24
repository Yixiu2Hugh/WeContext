import SwiftUI
import SyncCore

// Captures the rail at rest, hovered, and with the pointer near the top,
// middle and bottom of the window, in light and dark. Pointer moves are
// delivered straight to the rail view, never to the system event stream.
@main enum RailLook {
    @MainActor static func main() {
        setbuf(stdout, nil)
        NSApplication.shared.setActivationPolicy(.prohibited)
        let out = URL(fileURLWithPath: CommandLine.arguments[1])
        let label = CommandLine.arguments.count > 2 ? CommandLine.arguments[2] : "run"
        let session = PolishFixture.session(turns: 1200)
        var worst = 0.0
        for (name, dark, width) in [("浅色", false, CGFloat(720)), ("深色", true, CGFloat(720)), ("窄窗", false, CGFloat(470))] {
            let harness = PolishHarness(size: CGSize(width: width, height: 600), dark: dark)
            harness.mount(session, restore: "q600")
            _ = harness.waitFor("ready", timeout: 10) { harness.documentHeight > 1000 }
            harness.spin(0.2)
            let rail = harness.rail()!
            let rect = rail.convert(rail.bounds, to: nil)
            func move(_ fraction: CGFloat) {
                let point = NSPoint(x: rect.midX, y: rect.minY + rect.height * fraction)
                let event = NSEvent.mouseEvent(with: .mouseMoved, location: point, modifierFlags: [],
                                               timestamp: ProcessInfo.processInfo.systemUptime,
                                               windowNumber: harness.window.windowNumber, context: nil,
                                               eventNumber: 1, clickCount: 0, pressure: 0)!
                let start = ProcessInfo.processInfo.systemUptime
                rail.mouseMoved(with: event)
                harness.layout()
                worst = max(worst, ProcessInfo.processInfo.systemUptime - start)
            }
            harness.snapshot(out.appendingPathComponent("未打包-终轮性能-目录-\(name)-默认-\(label).png"))
            move(0.15)
            harness.spin(0.35)
            harness.snapshot(out.appendingPathComponent("未打包-终轮性能-目录-\(name)-指针靠上-\(label).png"))
            move(0.5)
            harness.spin(0.35)
            harness.snapshot(out.appendingPathComponent("未打包-终轮性能-目录-\(name)-指针居中-\(label).png"))
            move(0.85)
            harness.spin(0.35)
            harness.snapshot(out.appendingPathComponent("未打包-终轮性能-目录-\(name)-指针靠下-\(label).png"))
            // Sweep the whole rail: each step is one state change, so the
            // time is what a user's pointer costs the main thread.
            let pulse = Pulse()
            harness.pulse = pulse
            pulse.start()
            let sweepStart = ProcessInfo.processInfo.systemUptime
            for step in 0...40 {
                move(CGFloat(step) / 40)
                harness.spin(0.016)
            }
            pulse.stop()
            harness.pulse = nil
            let gap = Pulse.summary(pulse.gaps)
            print(String(format: "%@ sweep ms %d gap p50=%.0f p95=%.0f max=%.0f worst single move %.1f ms",
                         name, Int((ProcessInfo.processInfo.systemUptime - sweepStart) * 1000),
                         gap.p50 * 1000, gap.p95 * 1000, gap.max * 1000, worst * 1000))
            harness.window.contentView = nil
        }
        harnessEnd()
    }

    static func harnessEnd() {}
}
