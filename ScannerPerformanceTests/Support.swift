import Foundation
import ImporterKit
import Darwin

struct Sample: Codable {
    var label: String
    var wall: Double
    var cpuUser: Double
    var cpuSystem: Double
    var maxMainGapMS: Double
    var peakRSSMB: Double
    /// Peak phys_footprint in MB over the scenario. Unlike ru_maxrss it is the memory this task
    /// actually holds at that moment, so pages the kernel already took back are not counted.
    var peakFootprintMB: Double
    /// phys_footprint in MB right after the scenario, i.e. what stays allocated.
    var endFootprintMB: Double
    var bytesRead: Int
    var bytesWritten: Int
    var progressCallbacks: Int
    var maxProgressGapMS: Double
    var stages: [String: Double]
    var stageCalls: [String: Int]
}

/// Wall clock, CPU, I/O and peak memory for one measured scenario.
final class Probe {
    private var start = timespec()
    private var usage0 = rusage()
    private var progressTimes = [DispatchTime]()
    private(set) var maxMainGapMS: Double = 0
    private(set) var peakFootprintMB: Double = 0
    private let lock = NSLock()

    func begin() {
        lock.lock()
        defer { lock.unlock() }
        clock_gettime(CLOCK_MONOTONIC, &start)
        getrusage(RUSAGE_SELF, &usage0)
        progressTimes.removeAll(keepingCapacity: true)
        maxMainGapMS = 0
        peakFootprintMB = residentFootprintMB()
    }

    /// Heartbeat on the main run loop: the largest gap approximates how long a user would wait
    /// for the UI to respond while the scan runs on a utility queue.
    func startMainThreadHeartbeat() -> Thread {
        let quality = QualityOfService.userInitiated
        let thread = Thread { [weak self] in
            var last = DispatchTime.now()
            while !Thread.current.isCancelled, let self {
                Thread.sleep(forTimeInterval: 0.004)
                let now = DispatchTime.now()
                let gap = Double(now.uptimeNanoseconds - last.uptimeNanoseconds) / 1e6
                let footprint = residentFootprintMB()
                self.lock.lock()
                self.maxMainGapMS = max(self.maxMainGapMS, gap - 4)
                self.peakFootprintMB = max(self.peakFootprintMB, footprint)
                self.lock.unlock()
                last = now
            }
        }
        thread.qualityOfService = quality
        thread.start()
        return thread
    }

    func currentPeakRSSMB() -> Double {
        var usage = rusage()
        getrusage(RUSAGE_SELF, &usage)
        return Double(usage.ru_maxrss) / 1e6
    }

    func progress() {
        lock.lock(); progressTimes.append(DispatchTime.now()); lock.unlock()
    }

    func end(label: String, stages: [String: Double], calls: [String: Int]) -> Sample {
        var end = timespec()
        clock_gettime(CLOCK_MONOTONIC, &end)
        var usage1 = rusage()
        getrusage(RUSAGE_SELF, &usage1)
        let wall = Double(end.tv_sec - start.tv_sec) + Double(end.tv_nsec - start.tv_nsec) / 1e9
        let user = Double(usage1.ru_utime.tv_sec - usage0.ru_utime.tv_sec) + Double(usage1.ru_utime.tv_usec - usage0.ru_utime.tv_usec) / 1e6
        let system = Double(usage1.ru_stime.tv_sec - usage0.ru_stime.tv_sec) + Double(usage1.ru_stime.tv_usec - usage0.ru_stime.tv_usec) / 1e6
        lock.lock()
        let callbacks = progressTimes.count
        var maxGap = 0.0
        for (a, b) in zip(progressTimes, progressTimes.dropFirst()) {
            maxGap = max(maxGap, Double(b.uptimeNanoseconds - a.uptimeNanoseconds) / 1e6)
        }
        defer { lock.unlock() }
        let footprint = max(peakFootprintMB, residentFootprintMB())
        return Sample(label: label, wall: wall, cpuUser: user, cpuSystem: system, maxMainGapMS: maxMainGapMS,
                      peakRSSMB: Double(usage1.ru_maxrss) / 1e6,
                      peakFootprintMB: footprint, endFootprintMB: residentFootprintMB(),
                      bytesRead: Int(usage1.ru_inblock - usage0.ru_inblock) * 512,
                      bytesWritten: Int(usage1.ru_oublock - usage0.ru_oublock) * 512,
                      progressCallbacks: callbacks, maxProgressGapMS: maxGap, stages: stages, stageCalls: calls)
    }

    static func median(_ values: [Double]) -> Double {
        let sorted = values.sorted()
        guard !sorted.isEmpty else { return 0 }
        return sorted.count % 2 == 1 ? sorted[sorted.count / 2] : (sorted[sorted.count / 2 - 1] + sorted[sorted.count / 2]) / 2
    }
}

final class JSONL {
    let url: URL
    init(_ url: URL) { self.url = url }
    func append(_ sample: Sample) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        var line = (try? encoder.encode(sample)) ?? Data()
        line += Data([10])
        if let handle = try? FileHandle(forWritingTo: url) {
            defer { try? handle.close() }
            try? handle.seekToEnd()
            try? handle.write(contentsOf: line)
        } else {
            try? line.write(to: url)
        }
    }
}

/// Resident memory right now (not the lifetime peak that ru_maxrss reports), so a run can show
/// whether memory is released between rounds or stays allocated.
func residentFootprintMB() -> Double {
    var info = task_vm_info_data_t()
    var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
    let result = withUnsafeMutablePointer(to: &info) {
        $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
            task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
        }
    }
    guard result == KERN_SUCCESS else { return -1 }
    return Double(info.phys_footprint) / 1e6
}

enum Settings {
    static var count: Int { Int(ProcessInfo.processInfo.environment["SCANNER_PERF_COUNT"] ?? "") ?? 500 }
    static var rounds: Int { Int(ProcessInfo.processInfo.environment["SCANNER_PERF_ROUNDS"] ?? "") ?? 5 }
    static var out: URL {
        // The archive layer compares paths against resolvingSymlinksInPath, which on macOS folds
        // /private/tmp back to /tmp, and the Doubao reader refuses any symlinked component. So
        // the work directory must not live under /tmp at all; the caller passes a real path.
        URL(fileURLWithPath: ProcessInfo.processInfo.environment["SCANNER_PERF_OUT"] ?? "/Users/Shared/scanner-perf-work/out")
    }
    static var keep: Bool { ProcessInfo.processInfo.environment["SCANNER_PERF_KEEP"] != nil }
}
