// swiftc Sources/SyncCore/Import/SyncWatcher.swift WatcherTests/main.swift -o "$TMPDIR/watcher-check" && "$TMPDIR/watcher-check"
import Foundation

let fm = FileManager.default
let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
let home = root.appendingPathComponent("home")
let library = root.appendingPathComponent("第一库")
let watcher = SyncWatcher()
var sources = 0, libraries = 0, next = 0

func write(_ base: URL, _ name: String, _ text: String = "entry") throws {
    let file = base.appendingPathComponent(name)
    try fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data(text.utf8).write(to: file, options: .atomic)
}

func spin(_ seconds: Double) {
    RunLoop.main.run(until: Date(timeIntervalSinceNow: seconds))
}

func check(_ condition: @autoclosure () -> Bool, _ label: String) {
    let deadline = Date(timeIntervalSinceNow: 5)
    while !condition() && Date() < deadline { spin(0.05) }
    precondition(condition(), label)
    print("PASS", label, sources, libraries, next)
}

try fm.createDirectory(at: home, withIntermediateDirectories: true)
defer { watcher.stop(); try? fm.removeItem(at: root) }
watcher.start(home: home, library: library, onSources: {
    precondition(Thread.isMainThread)
    sources += 1
}, onLibrary: {
    precondition(Thread.isMainThread)
    libraries += 1
})
let deep = ".codex/sessions/2026/12/18/rollout.jsonl"
for path in [deep, ".workbuddy/projects/项目/深层/session.jsonl", ".codex/archives/a/b.jsonl",
             ".codex/archived_sessions/old.jsonl", "Library/Application Support/Doubao/Default/.doubao/agent_mode/workspace/.sessions/a/agents/m_a/system/assignment.md", "Library/Application Support/DoubaoWork/Default/.doubaowork/agent_mode/workspace/.sessions/a/agents/m_a/system/trajectory.jsonl", deep] {
    let before = sources
    try write(home, path, "version \(before)")
    check(sources > before, path)
}
let beforeAppend = sources
let handle = try FileHandle(forWritingTo: home.appendingPathComponent(deep))
try handle.seekToEnd()
try handle.write(contentsOf: Data("\nappend".utf8))
try handle.close()
check(sources > beforeAppend, "append")
precondition(libraries == 0)
spin(0.8)
let prior = sources
try write(library, "devices/A/a/b/current.json")
check(libraries > 0, "library created")
try write(home, ".codex/sessions-other/tmp")
spin(1)
precondition(sources == prior)
for i in 0..<150 { try write(home, ".codex/sessions/bulk/\(i).jsonl") }
check(sources > prior, "bulk")
spin(0.8)
precondition(sources - prior <= 3)
let baseline = sources
for i in 0..<35 {
    try write(home, deep, "continuous \(i)")
    spin(0.1)
}
precondition(sources > baseline, "continuous writes starved")
print("PASS continuous", sources)
watcher.stop()
let stopped = [sources, libraries]
try write(library, "after-stop")
try write(home, deep)
spin(1)
precondition(stopped == [sources, libraries])
print("PASS stop")
watcher.start(home: home, library: library, onSources: { sources += 1 }, onLibrary: { libraries += 1 })
try write(library, "pending")
try write(home, deep)
spin(0.25)
let other = root.appendingPathComponent("second")
watcher.start(home: other, library: other.appendingPathComponent("library"),
              onSources: { sources += 1 }, onLibrary: { next += 1 })
try write(library, "old")
try write(home, deep)
spin(1.2)
precondition(next == 0 && stopped == [sources, libraries])
try write(other, "library/devices/B/current.json")
check(next > 0, "restart")
precondition(stopped == [sources, libraries])
print("PASS isolated switch")
watcher.stop()
weak var released: SyncWatcher?
var stale = false
do {
    let transient = SyncWatcher()
    released = transient
    transient.start(home: home, library: library, onSources: { stale = true }, onLibrary: { stale = true })
    try write(home, deep)
    spin(0.25)
    withExtendedLifetime(transient) {}
}
spin(1)
precondition(released == nil && !stale)
print("PASS deinit")
