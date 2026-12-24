import Foundation
import ImporterKit
import CoreServices

/// Start and stop on the main thread. Each start owns fresh streams and timers.
public final class SyncWatcher {
    private var channels: [Channel] = []

    public init() {}

    public func start(home: URL, library: URL, onSources: @escaping () -> Void,
                      onLibrary: @escaping () -> Void) {
        stop()
        let paths = [".workbuddy/projects", ".codex/sessions", ".codex/archives",
                     ".codex/archived_sessions"].map { home.appendingPathComponent($0, isDirectory: true) } + ImporterKit.doubaoRoots(home: home)
        let archive = Self.canonical(library)
        channels = [
            Channel(roots: paths.map(Self.canonical),
                    excluding: archive, action: onSources),
            Channel(roots: [archive], excluding: nil, action: onLibrary)
        ]
    }

    // Foundation may strip /private from /var even after resolving symlinks.
    // Match the physical paths reported by FSEvents, including missing leaves.
    private static func canonical(_ url: URL) -> String {
        var parent = url.standardizedFileURL
        var suffix = ""
        while parent.path != "/" {
            if let resolved = realpath(parent.path, nil) {
                defer { free(resolved) }
                return String(cString: resolved) + suffix
            }
            suffix = "/" + parent.lastPathComponent + suffix
            parent.deleteLastPathComponent()
        }
        return suffix.isEmpty ? "/" : suffix
    }

    public func stop() {
        precondition(Thread.isMainThread)
        channels.removeAll()
    }
}

private final class Channel {
    // The stream retains this relay, never its owner. Queued deliveries after a
    // switch cannot reach the new channel even if stream addresses get reused.
    private final class Relay {
        weak var owner: Channel?
    }

    private let roots: [String]
    private let excluded: String?
    private let action: () -> Void
    private var stream: FSEventStreamRef?
    private var timer: DispatchSourceTimer?
    private var limit = DispatchTime.now()

    init(roots: [String], excluding: String?, action: @escaping () -> Void) {
        self.roots = roots
        excluded = excluding
        self.action = action
        let relay = Relay()
        relay.owner = self
        // Path subscriptions also cover future mkdir events for missing roots.
        var context = FSEventStreamContext(version: 0, info: Unmanaged.passUnretained(relay).toOpaque(),
            retain: { ptr in
                _ = Unmanaged<Relay>.fromOpaque(ptr!).retain()
                return ptr
            },
            release: { ptr in Unmanaged<Relay>.fromOpaque(ptr!).release() },
            copyDescription: nil)
        let flags = FSEventStreamCreateFlags(kFSEventStreamCreateFlagFileEvents |
                                             kFSEventStreamCreateFlagUseCFTypes)
        let created = withExtendedLifetime(relay) {
            FSEventStreamCreate(nil, { _, info, count, paths, flags, _ in
                guard let info, let owner = Unmanaged<Relay>.fromOpaque(info).takeUnretainedValue().owner
                else { return }
                let names = Unmanaged<NSArray>.fromOpaque(paths).takeUnretainedValue()
                for index in 0..<count {
                    let dropped = flags[index] & FSEventStreamEventFlags(kFSEventStreamEventFlagMustScanSubDirs) != 0
                    if dropped || owner.matches(names[index] as! String) {
                        owner.schedule()
                        break
                    }
                }
            }, &context, roots as CFArray, FSEventStreamEventId(kFSEventStreamEventIdSinceNow), 0.15, flags)
        }
        guard let created else { return }
        FSEventStreamSetDispatchQueue(created, .main)
        guard FSEventStreamStart(created) else {
            FSEventStreamInvalidate(created)
            FSEventStreamRelease(created)
            return
        }
        stream = created
    }

    private func matches(_ path: String) -> Bool {
        if let excluded, path == excluded || path.hasPrefix(excluded + "/") { return false }
        return roots.contains { path == $0 || path.hasPrefix($0 + "/") }
    }

    private func schedule() {
        if timer == nil {
            limit = .now() + .seconds(2)
            let source = DispatchSource.makeTimerSource(queue: .main)
            source.setEventHandler { [weak self] in
                guard let self else { return }
                self.timer?.cancel()
                self.timer = nil
                self.action()
            }
            timer = source
            source.schedule(deadline: .now() + .milliseconds(400))
            source.resume()
        } else {
            timer?.schedule(deadline: min(.now() + .milliseconds(400), limit))
        }
    }

    deinit {
        timer?.cancel()
        if let stream {
            FSEventStreamStop(stream)
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
        }
    }
}
