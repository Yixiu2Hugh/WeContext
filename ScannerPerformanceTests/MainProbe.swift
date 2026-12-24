import Foundation
import AppKit
import SwiftUI
import ImporterKit

/// What the 0.15 s progress callback costs on a real main thread while a real archive runs on
/// its utility queue. The view copies LibraryView's observation shape: one `@EnvironmentObject`
/// for the whole model, sidebar + header + LazyVStack results, and computed properties that
/// read `progress` on every body. It is a stand-in with the same observation graph, not the
/// app's RootView (which is being edited by another worker and reads real settings).
///
/// SCANNER_PERF_MAINPROBE=1. Prints one MAINPROBE line:
///   callbacks        progress writes that reached the main actor
///   bodyEvals        times the root view's body ran
///   bodyMS           total, and the single slowest body evaluation
///   mainGapMS        longest gap between two main-queue timer ticks
///   mainBusyMS       main-thread time inside SwiftUI updates over the whole archive
///   archiveWall      the archive itself, for the ratio
final class ProbeModel: ObservableObject {
    @Published var progress = ProbeProgress()
    let groups: [(String, [ProbeRow])]
    let devices: [String]
    init(groups: [(String, [ProbeRow])], devices: [String]) { self.groups = groups; self.devices = devices }
}

struct ProbeProgress { var phase = "idle"; var completed = 0; var total = 0; var failed = 0 }
struct ProbeRow: Identifiable, Hashable { let id: String; let title: String; let snippet: String }

/// Body timing lives in a class so nested views can add to it without mutating global state.
final class Counter {
    private let lock = NSLock()
    private var count = 0
    var value: Int { lock.lock(); defer { lock.unlock() }; return count }
    func increment() { lock.lock(); count += 1; lock.unlock() }
}

final class BodyMeter {
    static let shared = BodyMeter()
    var evaluations = 0
    var totalNanos: UInt64 = 0
    var maxNanos: UInt64 = 0
    var lock = NSLock()
    func add(_ nanos: UInt64) {
        lock.lock(); evaluations += 1; totalNanos += nanos; maxNanos = max(maxNanos, nanos); lock.unlock()
    }
}

struct ProbeLibraryView: View {
    @EnvironmentObject var model: ProbeModel
    var warning: Bool { model.progress.phase == "failed" || model.progress.failed > 0 }
    var state: String {
        if model.progress.phase == "importing" { return "正在归档 \(model.progress.completed)/\(model.progress.total)" }
        if model.progress.phase == "failed" { return "归档失败" }
        return "同步与归档"
    }
    var body: some View {
        let start = DispatchTime.now().uptimeNanoseconds
        defer { BodyMeter.shared.add(DispatchTime.now().uptimeNanoseconds - start) }
        return HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 4) {
                Text("AI 对话记录同步管家").font(.system(size: 14, weight: .semibold))
                ForEach(model.devices, id: \.self) { device in
                    ForEach(["WorkBuddy", "Codex", "豆包", "豆包工作"], id: \.self) { agent in
                        Text(device + " · " + agent).font(.system(size: 12))
                    }
                }
            }.frame(width: 220)
            VStack(spacing: 0) {
                HStack {
                    Text(state).font(.system(size: 12))
                    Text(String(model.groups.reduce(0) { $0 + $1.1.count })).monospacedDigit()
                    if warning { Text("警告") }
                }.frame(height: 44)
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        ForEach(model.groups, id: \.0) { group in
                            Text(group.0).font(.system(size: 12, weight: .medium))
                            ForEach(group.1) { row in
                                Button {} label: {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(row.title).font(.system(size: 13)).lineLimit(1)
                                        Text(row.snippet).font(.system(size: 11)).lineLimit(2)
                                    }.padding(.horizontal, 8).padding(.vertical, 4)
                                }.id(row.id)
                            }
                        }
                    }.padding(.horizontal, 8)
                }
            }.frame(width: 420)
            Text("详情").frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}

enum MainProbe {
    static func run(world: World) throws {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let rows: [ProbeRow] = (0..<Settings.count).map {
            ProbeRow(id: String(format: "row-%05d", $0), title: "合成会话 \($0) 的标题", snippet: "合成摘要，用来模拟列表单元的两行预览文字，长度接近真实首句。")
        }
        // About 28 day-groups, the way a month of history spreads over the list.
        let groups = Dictionary(grouping: rows, by: { String(format: "%02d", (Int($0.id.dropFirst(4)) ?? 0) % 28 + 1) })
            .sorted { $0.key < $1.key }.map { ("2026-12-\($0.key)", $0.value) }
        let model = ProbeModel(groups: groups, devices: ["这台 Mac"])
        let hosting = NSHostingView(rootView: ProbeLibraryView().environmentObject(model))
        hosting.frame = NSRect(x: 0, y: 0, width: 1200, height: 800)
        let window = NSWindow(contentRect: hosting.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = hosting
        window.orderFrontRegardless()
        // Let the first layout happen before anything is measured.
        RunLoop.main.run(until: Date().addingTimeInterval(0.8))

        let meter = BodyMeter.shared
        meter.lock.lock(); meter.evaluations = 0; meter.totalNanos = 0; meter.maxNanos = 0; meter.lock.unlock()

        // A timer on the main queue measures how long a user would wait for the UI.
        var lastTick = DispatchTime.now()
        var mainGap: Double = 0
        var ticks = 0
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now(), repeating: .milliseconds(4))
        timer.setEventHandler {
            let now = DispatchTime.now()
            mainGap = max(mainGap, Double(now.uptimeNanoseconds - lastTick.uptimeNanoseconds) / 1e6 - 4)
            lastTick = now
            ticks += 1
        }
        timer.resume()

        // Exactly AppModel.start()'s delivery: the coordinator throttles to 0.15 s, each
        // delivery hops to the main actor and writes a @Published property the view observes.
        let deliveries = Counter()
        let job = ImportCoordinator(libraryRoot: world.library, home: world.home,
                                    device: DeviceIdentity(id: "perf-device", name: "perf"),
                                    settings: LocalSettings(historyRange: .month),
                                    state: LocalStateStore(directory: world.local)) { result in
            Task { @MainActor in
                model.progress = ProbeProgress(
                    phase: result.phase == .importing ? "importing" : (result.phase == .failed ? "failed" : "idle"),
                    completed: result.completedSessions, total: result.totalSessions, failed: result.failedSessions.count)
                deliveries.increment()
            }
        }
        let archiveQueue = DispatchQueue(label: "com.wshoto.archive", qos: .utility)
        let started = Date()
        let done = DispatchSemaphore(value: 0)
        archiveQueue.async {
            let outcome = job.run(now: Fixture.now)
            check(outcome.failedSessions.isEmpty, "main probe archive failed: \(outcome.failedSessions.prefix(3))")
            done.signal()
        }
        // Pump the main run loop while the archive runs: SwiftUI updates and the timer both
        // need it, which is what the real app's main thread does.
        while done.wait(timeout: .now()) == .timedOut { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
        let archiveWall = Date().timeIntervalSince(started)
        // Drain the last queued hops and let SwiftUI finish the final update.
        RunLoop.main.run(until: Date().addingTimeInterval(0.6))
        timer.cancel()

        meter.lock.lock()
        let evaluations = meter.evaluations, total = meter.totalNanos, slowest = meter.maxNanos
        meter.lock.unlock()
        let bodyMS = Double(total) / 1e6
        print(String(format: "MAINPROBE rows=%d groups=%d archiveWall=%.3fs callbacks=%d bodyEvals=%d bodyMS=%.1f meanBodyMS=%.3f maxBodyMS=%.3f mainGapMax=%.0fms mainTicks=%d mainBusyPct=%.1f%%",
                     rows.count, groups.count, archiveWall, deliveries.value, evaluations, bodyMS,
                     evaluations > 0 ? bodyMS / Double(evaluations) : 0, Double(slowest) / 1e6, mainGap, ticks,
                     archiveWall > 0 ? bodyMS / (archiveWall * 1000) * 100 : 0))
        window.orderOut(nil)
    }
}
