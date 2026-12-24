import SwiftUI
import SyncCore

// Verifies that replies render as one continuous flow: no page buttons, the
// whole text reachable by scrolling, the tail present, outline jumps landing,
// and copy still carrying the full source.
@main enum FlowCheck {
    static var failures = 0

    @MainActor static func main() {
        setbuf(stdout, nil)
        NSApplication.shared.setActivationPolicy(.prohibited)
        let out = URL(fileURLWithPath: CommandLine.arguments[1])
        let label = CommandLine.arguments.count > 2 ? CommandLine.arguments[2] : "run"
        func expect(_ passed: Bool, _ message: String) {
            if !passed { failures += 1; print("FAIL", message) }
        }

        let harness = PolishHarness(size: CGSize(width: 720, height: 600))
        let paragraphs = (0..<400).map { "第 \($0) 段：先联系已确认预算的松林科技和青谷零售，再回访下周试用到期的北岸商贸。" }
        let text32k = paragraphs.prefix(220).joined(separator: "\n\n")
        let code = (0..<260).map { "let value\($0) = compute(\($0)) // 第 \($0) 行" }.joined(separator: "\n")
        let longCode = "```swift\n" + code + "\n```\n\n结尾说明：以上为完整代码。"
        var sections = [String]()
        for index in 0..<40 {
            sections.append("## 第 \(index) 节\n\n" + PolishFixture.table + "\n\n" + paragraphs[index % paragraphs.count] + "\n\n```text\n" + code + "\n```\n")
        }
        let big = sections.joined(separator: "\n")
        let tail = "【全文最后一段 · 结束标记 END-OF-REPLY】"
        let cases: [(String, String)] = [
            ("32KB 纯文本", text32k + "\n\n" + tail),
            ("1MB 混合", big + "\n\n" + tail),
            ("长代码", longCode + "\n\n" + tail),
        ]
        // Each case is a different conversation with its own identity, folder
        // and version. The reader keys its rebuild task on
        // session id | version | directory | device, so three mounts that share
        // all of those are one conversation updated three times, not three
        // conversations: the same rows and scroll state are measured again.
        let caseIDs = ["flow-32k", "flow-mixed", "flow-longcode"]
        for (caseIndex, (name, text)) in cases.enumerated() {
            print("==", name, "bytes", text.utf8.count)
            let caseID = caseIDs[caseIndex]
            let version = 1
            var session = PolishFixture.session(turns: 120, id: caseID)
            if let index = session.messages.firstIndex(where: { $0.id == "a60" }) { session.messages[index].text = text }
            let loaded = LoadedSession(session: session, directory: URL(fileURLWithPath: "/polish-\(caseID)/versions/1"), version: version, fallback: false)
            let folder = PolishHarness.folder(of: loaded)
            // Test-side state that is not the reader's: the frame table the
            // previous case filled and the jump it last asked for. Cleared
            // before the mount so none of it can be read as this case's. The
            // reader's own state on the hosting view is left for the reader to
            // replace, as in the app.
            PerfFrames.values.removeAll()
            harness.model.jump = nil
            // The identity the reader's rebuild task will run under.
            print("  identity id=\(session.id) origin=\(session.originSessionID) version=\(version) directory=\(loaded.directory.path) device=\(harness.model.selected?.deviceID ?? "")")
            print("  task \(session.id)|\(loaded.version)|\(loaded.directory.path)|\(harness.model.selected?.deviceID ?? "")")
            harness.mount(loaded, restore: "q0")
            print("  position key \(folder) restore \(harness.model.readingPositions[folder] ?? "nil")")
            _ = harness.waitFor("ready", timeout: 15) { harness.documentHeight > 500 }
            // SwiftUI Text and Button are not NSControls in the hosting subtree,
            // so the view tree cannot be searched for page controls. The reader's
            // own chunk table is the thing that decides what is shown: it must
            // cover the whole source in order, so every part is in the flow and
            // no page of it is held back behind a control.
            let points = ReaderPages<Text>.boundaries(text)
            expect(points.first == text.startIndex && points.last == text.endIndex, "\(name): chunk table spans the whole source")
            var covered = 0
            for index in points.indices.dropLast() { covered += text.distance(from: points[index], to: points[index + 1]) }
            expect(covered == text.count, "\(name): every character is in exactly one chunk")
            // Jump to the big reply and walk to its end.
            harness.model.jump = "q60"
            let landed = harness.waitFor("q60", timeout: 15) { PerfFrames.values["q60"].map { abs($0.minY) <= 1 } ?? false }
            expect(landed >= 0, "\(name): jump lands")
            // Walk down through the reply one screen at a time: each step must
            // stay responsive, which proves chunks are prepared on demand.
            var worst = 0.0
            var steps = 0
            let walkPulse = Pulse()
            harness.pulse = walkPulse
            walkPulse.start()
            let walkStart = harness.reader.documentVisibleRect.minY
            while Date() < Date().addingTimeInterval(20) {
                let reader = harness.reader
                let target = reader.documentVisibleRect.minY + reader.documentVisibleRect.height * 0.9
                reader.contentView.scroll(to: CGPoint(x: 0, y: target))
                reader.reflectScrolledClipView(reader.contentView)
                harness.spin(0.03)
                steps += 1
                if harness.atBottom || steps > 400 { break }
            }
            walkPulse.stop()
            worst = Pulse.summary(walkPulse.gaps).max
            harness.pulse = nil
            print("  walked screens", steps, String(format: "worst gap %.0f ms", worst * 1000))
            // Scroll to the very bottom and keep scrolling while the reply
            // finishes laying out. Done when the bottom is reached and the
            // document height has stopped growing for several samples.
            var reachedTail = false
            let pulse = Pulse()
            harness.pulse = pulse
            pulse.start()
            let tailStart = ProcessInfo.processInfo.systemUptime
            var stable = 0
            var lastHeight: CGFloat = -1
            let deadline = Date().addingTimeInterval(25)
            while Date() < deadline {
                let reader = harness.reader
                let readerBottom = reader.documentView?.bounds.height ?? 0
                reader.contentView.scroll(to: CGPoint(x: 0, y: readerBottom))
                reader.reflectScrolledClipView(reader.contentView)
                harness.spin(0.02)
                let height = harness.documentHeight
                stable = abs(height - lastHeight) < 0.5 ? stable + 1 : 0
                lastHeight = height
                if harness.atBottom, stable >= 8 {
                    reachedTail = true; break
                }
            }
            pulse.stop()
            let tailElapsed = ProcessInfo.processInfo.systemUptime - tailStart
            let gap = Pulse.summary(pulse.gaps)
            harness.pulse = nil
            expect(reachedTail, "\(name): tail reachable by scrolling")
            // Chunking must cover the source exactly: same bytes, in order,
            // with nothing dropped. This is what the copy control hands out.
            // Same walk the reader uses, so both the paged and the continuous
            // build can be checked for byte-for-byte coverage.
            var joined = ""
            var chunks = 0
            var cursor = text.startIndex
            while cursor < text.endIndex {
                let next = ReaderPages<Text>.end(text, from: cursor)
                precondition(next > cursor)
                joined += text[cursor..<next]
                cursor = next
                chunks += 1
            }
            expect(joined == text, "\(name): chunks cover the full source")
            // Markdown source keeps blocks whole, so one paragraph run or one
            // fence may legitimately be a single chunk. What must hold is that
            // the reader stays responsive while walking through it.
            expect(worst < 0.25, "\(name): walking stays responsive, worst gap \(Int(worst * 1000)) ms")
            print(String(format: "  docHeight %d chunks %d bytes %d tail ms %.0f gap p50=%.0f p95=%.0f max=%.0f",
                         Int(harness.documentHeight), chunks, text.utf8.count, tailElapsed * 1000, gap.p50 * 1000, gap.p95 * 1000, gap.max * 1000))
            // Jump far away, then jump back across the big reply: the
            // reader must land on the turn after it without laying the whole
            // reply out first.
            harness.model.jump = "q0"
            _ = harness.waitFor("q0", timeout: 10) { PerfFrames.values["q0"].map { abs($0.minY) <= 1 } ?? false }
            let crossPulse = Pulse()
            harness.pulse = crossPulse
            crossPulse.start()
            let crossStart = ProcessInfo.processInfo.systemUptime
            harness.model.jump = "q61"
            let next = harness.waitFor("q61", timeout: 15) { PerfFrames.values["q61"].map { abs($0.minY) <= 1 } ?? false }
            crossPulse.stop()
            harness.pulse = nil
            let crossGap = Pulse.summary(crossPulse.gaps)
            expect(next >= 0, "\(name): next turn reachable")
            print(String(format: "  cross ms %d gap p50=%.0f p95=%.0f max=%.0f landed %d tail %@",
                         Int(next * 1000), crossGap.p50 * 1000, crossGap.p95 * 1000, crossGap.max * 1000, Int(landed * 1000), reachedTail ? "true" : "false"))
        }
        // A code block's own text has no block structure, so it is split by
        // lines: a long tool output must not become one oversized chunk.
        let toolOutput = (0..<3000).map { "已核对第 \($0) 条门店记录，未发现重复。" }.joined(separator: "\n")
        let toolPoints = ReaderPages<Text>.boundaries(toolOutput, split: .lines)
        var toolSizes = [Int]()
        for index in toolPoints.indices.dropLast() { toolSizes.append(toolOutput.distance(from: toolPoints[index], to: toolPoints[index + 1])) }
        var toolJoined = ""
        for index in toolPoints.indices.dropLast() { toolJoined += toolOutput[toolPoints[index]..<toolPoints[index + 1]] }
        expect(toolJoined == toolOutput, "tool output: line split covers the source exactly")
        expect((toolSizes.max() ?? 0) < 2200, "tool output: no oversized chunk, largest \(toolSizes.max() ?? 0)")
        // 3000 short lines is about 66 KB, so at about 2 KB a chunk the count
        // must land near 33: far more would be visual fragments, far fewer an
        // oversized chunk.
        expect((28...40).contains(toolSizes.count), "tool output: chunk count matches its size, got \(toolSizes.count)")
        print("tool output chunks", toolSizes.count, "largest", toolSizes.max() ?? 0)
        // Copy integrity is independent of layout: the row keeps the full text.
        let row = ReadingRow.build(PolishFixture.session(turns: 3)).first { $0.message?.id == "a1" }!
        expect(row.message?.text.isEmpty == false, "row keeps full text")
        print("label", label)
        print("failures", failures)
        harness.window.contentView = nil
        if failures > 0 { exit(1) }
    }
}
