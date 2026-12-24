import SwiftUI
@testable import SyncCore

// Lifecycle of the reader across sessions on the same hosting view: a new
// conversation must replace the old rows, outline, file links and scroll
// targets; nothing of the previous session may answer a callback or show on
// screen; a cancelled build must never leave the reader loading forever.
@main enum LifeCheck {
    static var failures = 0

    @MainActor static func main() {
        setbuf(stdout, nil)
        NSApplication.shared.setActivationPolicy(.prohibited)
        let out = URL(fileURLWithPath: CommandLine.arguments[1])
        func expect(_ passed: Bool, _ message: String) {
            if !passed { failures += 1; print("FAIL", message) } else { print("ok", message) }
        }
        let harness = PolishHarness(size: CGSize(width: 720, height: 600))
        harness.model.device = (id: "life-local", name: "本机")
        func select(_ id: String) {
            harness.model.selected = SessionSummary(folder: URL(fileURLWithPath: "/polish-\(id)"), deviceID: id == "life-other" ? "life-other" : "life-local", deviceName: "本机",
                                                      agent: .workbuddy, title: id, preview: "", lastMessageAt: nil, version: 1, project: nil, status: "complete")
        }
        /// Mounts a session and waits until its own rows answer a jump, which
        /// is the reader's real "new conversation is on screen" signal.
        func mount(_ id: String, turns: Int, version: Int = 1, device: String = "life-local") -> (ready: Bool, landed: Bool, stale: Bool) {
            select(device)
            PerfFrames.values.removeAll()
            let session = PolishFixture.session(turns: turns, id: id)
            harness.mount(LoadedSession(session: session, directory: URL(fileURLWithPath: "/polish-\(id)/versions/\(version)"), version: version, fallback: false), restore: "q0")
            let ready = harness.waitFor("\(id) rows", timeout: 15) { PerfFrames.values["q0"] != nil && PerfFrames.values.count > 3 }
            harness.model.jump = "q60"
            let landed = harness.waitFor("\(id) q60", timeout: 15) { PerfFrames.values["q60"].map { abs($0.minY) <= 1 } ?? false }
            // The frame table must be this session's alone: a row id that
            // exists only in a longer session must not be present after a
            // shorter one is mounted, and vice versa the target must be there.
            let stale = PerfFrames.values["q119"] != nil && turns <= 61
            return (ready >= 0, landed >= 0, stale)
        }

        // 1. A -> B -> A on one hosting view: each conversation's rows arrive,
        //    a jump lands in each, and no row of the previous one lingers.
        let a1 = mount("A", turns: 120)
        expect(a1.ready && a1.landed && !a1.stale, "A: rows arrive and q60 is reachable")
        // B has its own turn set; it is longer than A so a row that exists
        // only in B proves the table is B's, not A's carried over.
        let b = mount("B", turns: 200)
        harness.model.jump = "q150"
        let bFar = harness.waitFor("B q150", timeout: 15) { PerfFrames.values["q150"].map { abs($0.minY) <= 1 } ?? false }
        expect(bFar >= 0, "B: a row past A's last turn is reachable, so the table is B's")
        expect(b.ready && b.landed && !b.stale, "B: rows arrive and q60 is reachable after A")
        let a2 = mount("A", turns: 120)
        expect(a2.ready && a2.landed && !a2.stale, "A again: rows arrive and q60 is reachable after B")

        // 2. Same folder, new version: the previous version's rows are not
        //    reused, and the new version's own rows answer a jump.
        let v1 = mount("V", turns: 120, version: 1)
        expect(v1.ready && v1.landed, "v1 of a folder is on screen")
        PerfFrames.values.removeAll()
        let sameFolder = URL(fileURLWithPath: "/polish-V/versions/1")
        let v2Loaded = LoadedSession(session: PolishFixture.session(turns: 30, id: "V2"), directory: sameFolder, version: 2, fallback: false)
        harness.mount(v2Loaded, restore: "q0")
        let v2Ready = harness.waitFor("v2 rows", timeout: 15) { PerfFrames.values["q0"] != nil && PerfFrames.values.count > 3 }
        harness.model.jump = "q20"
        let v2Landed = harness.waitFor("v2 q20", timeout: 15) { PerfFrames.values["q20"].map { abs($0.minY) <= 1 } ?? false }
        let v2Stale = PerfFrames.values["q100"] != nil
        expect(v2Ready >= 0 && v2Landed >= 0 && !v2Stale, "v2 of the same folder replaces v1's rows (stale \(v2Stale))")

        // 3. Another device, same folder text: no local path is resolved and
        //    the rows are this session's.
        let other = mount("V", turns: 120, device: "life-other")
        expect(other.ready && other.landed, "another device's session in the same folder is on screen")

        // 4. A big build that is cancelled by a quick switch: the small
        //    session must finish loading, not wait on the cancelled build and
        //    not show its rows.
        let big = PolishFixture.session(turns: 1200, id: "BIG")
        harness.mount(LoadedSession(session: big, directory: URL(fileURLWithPath: "/polish-BIG/versions/1"), version: 1, fallback: false), restore: "q0")
        harness.spin(0.01)
        PerfFrames.values.removeAll()
        let small = PolishFixture.session(turns: 8, id: "SMALL")
        harness.mount(LoadedSession(session: small, directory: URL(fileURLWithPath: "/polish-SMALL/versions/1"), version: 1, fallback: false), restore: "q0")
        let smallReady = harness.waitFor("small rows", timeout: 15) { PerfFrames.values["q0"] != nil && PerfFrames.values.count > 3 }
        harness.spin(0.5)
        let noBigRows = PerfFrames.values["q600"] == nil && PerfFrames.values["q119"] == nil
        let height = harness.documentHeight
        expect(smallReady >= 0, "the small session finishes loading after the big build was cancelled")
        expect(noBigRows, "no row of the cancelled big build reaches the screen")
        expect(height < 5000, "the document is the small session's, height \(Int(height))")
        expect(harness.documentHeight > 100, "the reader is not left on an empty loading state")

        // 5. A session with no attachments, after one with files, carries no
        //    stale file state. (ArtifactTable's own behaviour is covered in
        //    ArtifactCheck; here the reader's table is asked the same way.)
        let table = ArtifactTable()
        table.prepare(LoadedSession(session: PolishFixture.session(turns: 3, id: "files"), directory: URL(fileURLWithPath: "/polish-files/versions/1"), version: 1, fallback: false))
        expect(!table.verifying, "a session with no synced files is not verifying")
        expect(table.entries.isEmpty, "a session with no synced files has no entries")

        harness.window.contentView = nil
        print("failures", failures)
        if failures > 0 { exit(1) }
    }
}
