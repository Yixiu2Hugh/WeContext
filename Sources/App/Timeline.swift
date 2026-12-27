import SwiftUI
import Combine
import SyncCore

private extension Color {
    static func caution(_ scheme: ColorScheme) -> Color {
        scheme == .light ? Color(red: 0.64, green: 0.29, blue: 0.02) : .orange
    }
    static func outcome(_ scheme: ColorScheme) -> Color {
        scheme == .light ? Color(red: 0.02, green: 0.41, blue: 0.4) : .teal
    }
}

enum Step: Equatable {
    case note(Message), call(ToolCall), file(FileChange), marker(String)
    var warning: String? {
        switch self {
        case .call(let t): return t.status == .error ? "调用失败" : nil
        case .marker(let m):
            let s = m.lowercased()
            if ["abort","cancel","interrupt"].contains(where: s.contains) { return "已中断" }
            if ["fail","error"].contains(where: s.contains) { return "执行失败" }
            return nil
        default: return nil
        }
    }
}

struct ReadingRow: Identifiable, Equatable {
    private(set) var id: String
    let turn: Int
    var message: Message?
    var steps: [Step] = []
    var keys: [String] = []
    var noAnswer = false
    // Nested lazy stacks can keep invalidating each other's height estimates.
    // Virtualize only at transcript level. The first cell owns the original
    // ID, aliases, header and copy action. The last owns the attachments.
    var fragment: String?
    var continuation = false
    var endsMessage = true

    // Short, table-rich sessions can fit entirely in memory. Keeping those
    // few views mounted avoids repeated estimation as tables enter/leave the
    // viewport. Never inspect tool payloads or unbounded text for this choice.
    static func prefersFixedLayout(_ rows: [Self]) -> Bool {
        guard !rows.isEmpty, rows.count <= 16 else { return false }
        var bytes = 0, lines = 0, pipes = 0, files = 0
        for row in rows {
            files += row.deliveries.count + (row.message?.attachments.count ?? 0)
            guard files <= 8 else { return false }
            guard let body = row.fragment ?? row.message?.text else { continue }
            bytes += body.utf8.count
            guard bytes <= 8192 else { return false }
            for byte in body.utf8 {
                if byte == 10 { lines += 1 }
                if byte == 124 { pipes += 1 }
            }
            guard lines <= 96, pipes <= 128 else { return false }
        }
        return true
    }

    static func displayRows(_ logical: [Self]) -> [Self] {
        var used = Set<String>()
        for row in logical {
            guard !Task.isCancelled else { return [] }
            used.formUnion(row.keys)
        }
        var result = [Self]()
        for row in logical {
            guard !Task.isCancelled else { return [] }
            guard let message = row.message, message.text.utf8.count >= 32, message.text.utf8.contains(10) else {
                result.append(row)
                continue
            }
            let text = message.text
            let points = ReaderPages<Text>.boundaries(text)
            guard points.count > 2 else {
                result.append(row)
                continue
            }
            for i in 0..<(points.count - 1) {
                guard !Task.isCancelled else { return [] }
                var cell = row
                if i > 0 {
                    var key = "\(row.id)#part:\(i)"
                    while !used.insert(key).inserted { key.append("#") }
                    cell = Self(id: key, turn: row.turn, message: message, keys: [key],
                                noAnswer: row.noAnswer, continuation: true)
                }
                cell.fragment = String(text[points[i]..<points[i + 1]])
                cell.endsMessage = i == points.count - 2
                result.append(cell)
            }
        }
        return result
    }

    // Prepared once off the main thread. A search alias points to the
    // original event, even if the process has thousands of steps.
    var summary = ""
    var hasWarning = false
    var stepOffsets = [String: Int]()
    var deliveries = [AttachmentRef]()

    private mutating func summarize() {
        var calls = 0, files = 0, missing = 0, errors = 0
        var status = ""
        for step in steps {
            switch step {
            case .file: files += 1
            case .call(let t):
                calls += 1
                if t.status == .error { errors += 1 }
                if t.status == .pending || t.status == .unknown { missing += 1 }
            case .marker: if let label = step.warning { status = label }
            default: break
            }
        }
        hasWarning = noAnswer || errors > 0 || !status.isEmpty
        summary = [status, errors > 0 ? "\(errors) 次失败" : "", noAnswer && status.isEmpty ? "未记录最终答复" : "",
                calls > 0 ? "\(calls) 次工具调用" : "", files > 0 ? "\(files) 个文件变更" : "",
                missing > 0 ? "\(missing) 次状态未明" : ""].filter { !$0.isEmpty }.joined(separator: " · ")
    }

    static func build(_ s: ArchivedSession) -> [Self] {
        var messages = [String: Message](), tools = [String: ToolCall](), files = [String: FileChange]()
        for m in s.messages { if Task.isCancelled { return [] }; messages[m.id] = m }
        for t in s.toolCalls { if Task.isCancelled { return [] }; tools[t.id] = t }
        for f in s.fileChanges { if Task.isCancelled { return [] }; files[f.id] = f }
        var result = [Self](), seen = Set<String>(), turn = 0
        var events = [(key: String, step: Step)]()
        var aliases = [String: [String]]()
        var completed = false
        var last: Message?

        // WorkBuddy has no phase and Doubao can label interim messages final.
        // Keep contiguous answer parts when the archive has no conclusive end.
        // An interrupted turn must never hide its only readable update.
        // A context compaction is a program action: its text stays in the process, never a reply.
        func finish() {
            defer {
                events.removeAll(keepingCapacity: true)
                aliases.removeAll(keepingCapacity: true)
                completed = false
            }
            var lastAction = -1, lastText: Int?, lastReply: Int?, firstFinal: Int?, lastDelivery: Int?
            var firstTool: String?
            for (i, event) in events.enumerated() {
                if Task.isCancelled { return }
                switch event.step {
                case .call:
                    if firstTool == nil { firstTool = event.key }
                    lastAction = i
                case .file: lastAction = i
                case .note(let m):
                    // A compaction counts as neither a reply nor a delivery, whatever it carries.
                    if m.phase == "compaction" { continue }
                    if !m.attachments.isEmpty { lastDelivery = i }
                    guard !m.text.allSatisfy(\.isWhitespace) else { continue }
                    lastText = i
                    if m.phase != "commentary" {
                        lastReply = i
                        if s.source == .codex && m.phase == "final" && firstFinal == nil { firstFinal = i }
                    }
                case .marker: break
                }
            }
            var group = Self(id: "", turn: turn)
            var replies = [Self]()
            for (i, event) in events.enumerated() {
                if Task.isCancelled { return }
                let key = event.key
                if case .note(let m) = event.step {
                    // A context compaction is kept as a step with its text, so the open process
                    // shows the summary the client kept and a search hit still reveals it.
                    let keepPart = firstFinal.map { i >= $0 } ?? (!completed && i > lastAction)
                    if m.phase != "compaction",
                       i == (lastReply ?? lastText) || i == lastDelivery && i > (lastReply ?? lastText ?? -1)
                        || (m.phase != "commentary" && keepPart && !m.text.isEmpty) {
                        replies.append(Self(id: key, turn: turn, message: m, keys: [key] + (aliases[key] ?? [])))
                        continue
                    }
                }
                if group.steps.isEmpty { group.id = firstTool ?? key }
                let offset = group.steps.count
                group.steps.append(event.step)
                group.keys.append(key)
                group.stepOffsets[key] = offset
                if let other = aliases[key] {
                    group.keys.append(contentsOf: other)
                    for alias in other { group.stepOffsets[alias] = offset }
                }
                if case .note(let m) = event.step, !m.attachments.isEmpty {
                    group.deliveries.append(contentsOf: m.displayedAttachments)
                }
            }
            let missing = turn > 0 && lastReply == nil && lastDelivery == nil
            if !group.steps.isEmpty {
                group.noAnswer = missing
                group.summarize()
                result.append(group)
            } else if missing {
                if !replies.isEmpty { replies[replies.count - 1].noAnswer = true }
                else if !result.isEmpty { result[result.count - 1].noAnswer = true }
            }
            result.append(contentsOf: replies)
        }
        for key in s.order + s.messages.map(\.id) + s.toolCalls.map(\.id) + s.fileChanges.map(\.id) where seen.insert(key).inserted {
            if Task.isCancelled { return [] }
            if let m = messages[key] {
                if let a = last, a.role == m.role, a.sentAt != nil, a.sentAt == m.sentAt,
                   a.text == m.text, a.attachments == m.attachments, a.phase == m.phase {
                    if a.role == .user { result[result.count - 1].keys.append(key) }
                    else { aliases[a.id, default: []].append(key) }
                    continue
                }
                last = m
                // A compaction is a program action whatever role the client filed it under: a
                // user record that carries the compaction mark is kept as a step of the turn
                // in progress, never as the question that opens a new one.
                if m.role == .user && m.phase != "compaction" {
                    finish()
                    turn += 1
                    result.append(Self(id: key, turn: turn, message: m, keys: [key]))
                } else { events.append((key, .note(m))) }
            } else {
                last = nil
                if let t = tools[key] { events.append((key, .call(t))) }
                else if let f = files[key] { events.append((key, .file(f))) }
                else if let label = s.markers[key] {
                    switch label {
                    case "task_started", "file-history-snapshot": break
                    case "task_complete", "acp-terminal:end_turn": completed = true
                    default: events.append((key, .marker(label)))
                    }
                }
            }
        }
        finish()
        return result
    }
}

struct ActivityView: View {
    let grouped: Bool
    @Environment(\.colorScheme) var scheme
    let row: ReadingRow
    var loaded: LoadedSession?
    @Binding var preview: URL?
    // nil means closed. Bound the number of materialized details independently
    // of the length of a turn, and start at the exact search hit.
    @State var start: Int?
    let reveal: Int?
    private static let batch = 8
    let navigation: OutlineAligner
    var local = true
    var busy = false
    var folder: URL? = nil
    var actions = ReaderActions.unavailable
    /// The search text, for the one step a hit named: its long payload is scrolled to the hit.
    var keyword = ""
    var body: some View {
        let warning = row.hasWarning
        let expanded = start != nil
        let summary = row.summary
        VStack(alignment: .leading, spacing: 12) {
            Button { start = expanded ? nil : (reveal ?? 0) } label: {
                HStack(spacing: 8) {
                    Image(systemName: warning ? "exclamationmark.triangle.fill" : "list.bullet")
                    Text("执行过程").fontWeight(.medium).fixedSize()
                    Text(summary).lineLimit(2).truncationMode(.tail)
                    Spacer(minLength: 0)
                    Image(systemName: expanded ? "chevron.up" : "chevron.down").font(.system(size: 12))
                }.font(.system(size: 13)).foregroundStyle(warning ? Color.caution(scheme) : WS.muted)
                    .padding(.vertical, 6)
                    .frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
            }.buttonStyle(ReaderQuietStyle()).help(summary).accessibilityValue(expanded ? "已展开" : "已折叠")
            if let start, row.steps.indices.contains(start) {
                let end = min(row.steps.count, start + Self.batch)
                if start > 0 || end < row.steps.count {
                    HStack {
                        Button("上一组") { self.start = max(0, start - Self.batch) }.disabled(start == 0)
                        Text("\(start + 1)–\(end) / \(row.steps.count)").monospacedDigit()
                        Button("下一组") { self.start = end }.disabled(end == row.steps.count)
                    }.font(.caption).foregroundStyle(WS.muted)
                }
                VStack(alignment: .leading, spacing: 16) {
                    ForEach(start..<end, id: \.self) { i in
                        HStack(alignment: .top, spacing: 12) {
                            Text("\(i+1)").font(.system(size: 12).monospacedDigit()).minimumScaleFactor(0.6)
                                .lineLimit(1).foregroundStyle(i == reveal ? WS.blue : WS.muted).frame(width: 28, height: 28)
                                .background(WS.canvas, in: Circle()).overlay(Circle().stroke(WS.line))
                            StepView(step: row.steps[i], grouped: grouped, loaded: loaded, preview: $preview,
                                     revealed: i == reveal, keyword: keyword)
                        }
                    }
                }.background(alignment: .leading) { Rectangle().fill(WS.line).frame(width: 1).padding(.leading, 14) }
            }
            ForEach(row.deliveries.indices, id: \.self) { i in
                AttachmentRow(file: row.deliveries[i], loaded: loaded, mine: false, preview: $preview,
                              local: local, busy: busy, folder: folder, actions: actions)
            }
        }
        .onAppear { if let start { navigation.processStarts[row.id] = start } }
        .onChange(of: start) { navigation.processStarts[row.id] = $0 }
        .onChange(of: reveal) { if let hit = $0 { start = hit } }
    }
}

struct StepView: View {
    @Environment(\.colorScheme) var scheme
    @EnvironmentObject var files: FileActionRouter
    @EnvironmentObject var artifacts: ArtifactTable
    let step: Step
    let grouped: Bool
    var loaded: LoadedSession?
    @Binding var preview: URL?
    /// This step is the one a search hit named. Only a compaction summary folded inside it
    /// opens with it: the summary is the text the hit is in, so the reader has to see it.
    /// Tool payloads stay folded as before, so a jump to a tool row does not lay out a
    /// large output; the reader can still fold the summary back by hand and copy it.
    var revealed = false
    /// The search text. Only the step a hit named, and only its summary payload, is told
    /// where the hit is; every other payload is laid out as before.
    var keyword = ""
    @State private var payloadOpen = false
    func time(_ date: Date?) -> String { grouped ? "" : date?.formatted(date: .omitted, time: .standard) ?? "" }
    @ViewBuilder func payload(_ label: String, _ text: String, opensWithStep: Bool = false) -> some View {
        if text.utf8.count > 2048 || text.prefix(2048).filter({ $0 == "\n" }).count > 10 {
            if opensWithStep {
                DisclosureGroup(isExpanded: $payloadOpen) {
                    SourceBlock(language: label, value: text, needle: revealed ? keyword : nil)
                } label: {
                    HStack {
                        Text(label + " · " + ByteCountFormatter.string(fromByteCount: Int64(text.utf8.count), countStyle: .file))
                        Spacer()
                        CopyControl(value: text)
                    }
                }
                .onAppear { if revealed { payloadOpen = true } }
                .onChange(of: revealed) { if $0 { payloadOpen = true } }
            } else {
                DisclosureGroup {
                    SourceBlock(language: label, value: text)
                } label: {
                    HStack {
                        Text(label + " · " + ByteCountFormatter.string(fromByteCount: Int64(text.utf8.count), countStyle: .file))
                        Spacer()
                        CopyControl(value: text)
                    }
                }
            }
        } else { SourceBlock(language: label, value: text) }
    }
    func duration(_ t: ToolCall) -> String {
        if grouped { return "" }
        guard let a = t.startedAt, let b = t.completedAt, b >= a else { return "" }
        let d = b.timeIntervalSince(a)
        return d < 1 ? "\(Int(d*1000)) ms" : String(format: "%.1f 秒", d)
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            switch step {
            case .note(let m):
                let compaction = m.phase == "compaction"
                HStack {
                    Text((compaction ? "上下文已压缩  " : "过程更新  ") + time(m.sentAt))
                    Spacer()
                    if !m.text.isEmpty && m.text.utf8.count <= 4096 { CopyControl(value: m.text) }
                }.foregroundStyle(WS.muted)
                if m.text.utf8.count > 4096 { payload(compaction ? "压缩摘要" : "过程原文", m.text, opensWithStep: compaction) }
                else if !m.text.isEmpty { ReadingText(m.text).equatable() }
            case .marker(let marker):
                Text((step.warning ?? "状态记录") + " · " + marker).foregroundStyle(step.warning == nil ? WS.muted : Color.caution(scheme))
            case .file(let f):
                HStack {
                    Image(systemName: "doc.badge.plus")
                    Text(verbatim: f.path).lineLimit(2).truncationMode(.middle).help(f.path)
                    CopyControl(value: f.path)
                }.foregroundStyle(Color.outcome(scheme))
                Text(f.kind + "  " + time(f.changedAt)).foregroundStyle(WS.muted)
                if let status = f.artifactStatus, status != "synced" {
                    Text(SyncedFileLink.statusLabel(status, kind: "产物")).font(.system(size: 12)).foregroundStyle(WS.muted)
                } else if let entry = artifacts.entry(for: f) {
                    if f.historicalArtifactPath != nil { Text("历史副本").font(.caption).foregroundStyle(WS.muted) }
                    SyncedFileLink(entry: entry, kind: "产物", preview: $preview)
                } else if f.artifactStatus != nil {
                    Text(artifacts.wording(for: f)).font(.system(size: 12)).foregroundStyle(WS.muted)
                }
                if let value = f.diff ?? f.content { payload(f.diff == nil ? "文件内容" : "diff", value) }
            case .call(let t):
                HStack {
                    Text(verbatim: t.name).font(.system(size: 14, weight: .semibold)).lineLimit(2).truncationMode(.middle)
                    Spacer()
                    Text([.pending:"未记录结果",.success:"成功",.error:"失败",.unknown:"状态未知"][t.status] ?? "")
                        .foregroundStyle(t.status == .error ? Color.caution(scheme) : t.status == .success ? Color.outcome(scheme) : WS.muted)
                }
                Text([time(t.startedAt), duration(t)].filter { !$0.isEmpty }.joined(separator: "  ·  ")).foregroundStyle(WS.muted)
                if let args = t.arguments { payload("参数", args) }
                if let output = t.output { payload("输出  " + time(t.completedAt), output) }
            }
        }.font(.system(size: 13)).foregroundStyle(WS.ink).textSelection(.enabled)
    }
}

/// What the reading page shows and acts on, and nothing else. The detail view builds it from
/// the app model, which it already reads; the transcript then depends on these values alone,
/// so a sync's progress, a cloud check or any other app model change does not re-run its body.
struct ReaderState: Equatable {
    /// The device whose conversation is shown, as the transcript's own identity spells it.
    let deviceID: String
    /// The conversation was held on this Mac, so its local paths resolve.
    let local: Bool
    let keyword: String
    let jump: String?
    /// An import is running: the one attachment action that writes waits for it.
    let busy: Bool
    /// The selected row's folder: the identity of each attachment's download check.
    let folder: URL?
}

/// What the reading page may do to the app, each read at the moment of the tap and never
/// from a value kept with the row.
struct ReaderActions {
    var download: @MainActor () -> Void
    var approve: @MainActor (AttachmentRef) -> Void
    /// For a transcript mounted without the app, which never reaches an attachment action.
    static let unavailable = ReaderActions(download: { fatalError("this reader has no app to download from") },
                                           approve: { _ in fatalError("this reader has no app to approve with") })
}

/// Where the reader keeps and restores the reading position of each conversation.
struct ReadingPositions {
    var restore: @MainActor (String) -> String?
    var save: @MainActor (String, String) -> Void
}

struct Transcript: View, Equatable {
    let loaded: LoadedSession
    @Binding var preview: URL?
    var reloads: AnyPublisher<LoadedSession?, Never> = Empty().eraseToAnyPublisher()
    let state: ReaderState
    let actions: ReaderActions
    let positions: ReadingPositions
    @State private var rows = [ReadingRow]()
    @State private var fixedLayout = false

    @ViewBuilder private func transcriptStack<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        if fixedLayout {
            VStack(alignment: .leading, spacing: 20, content: content)
        } else {
            LazyVStack(alignment: .leading, spacing: 20, content: content)
        }
    }

    @State private var ready = false
    @State private var renderedIdentity: String?
    /// A jump that arrived before the rows it names were built.
    @State private var pendingJump: String?
    /// The newest snapshot for this conversation, kept across the asynchronous build so the
    /// attachment table is prepared from what is current when the build ends, never from the
    /// value the build started with.
    @State private var latestSnapshot: LoadedSession?
    /// The hit last brought into view, so one layout is corrected once.
    @State private var lastRevealedHit = ReadingHit()
    /// Which navigation a hit belongs to, and until when its layout may still be corrected:
    /// a hit is corrected while it settles (the step opens, the block scrolls sideways), for a
    /// short while only. The key names the hit and the width it was revealed at, so the same
    /// hit asked for again, and the same hit after a resize, is a new navigation and is
    /// revealed again; after that the reader's own scrolling is left alone. A hit that leaves
    /// the viewport because the reader scrolled is not dragged back.
    @State private var revealedHitKey: String?
    @State private var revealDeadline = Date.distantPast
    @State private var questions = [OutlineQuestion]()
    @State private var current = 1
    @State private var aligner = OutlineAligner()
    @State private var layoutWidth: CGFloat?
    /// File actions for this reader: prepared once per session, checked again on tap.
    @StateObject private var files = FileActionRouter()
    @StateObject private var artifacts = ArtifactTable()
    /// Local paths of the current conversation; nil unless it was held on this Mac.
    @State private var localPaths: LocalPathTable?

    /// Everything this body reads: the conversation with its file verification results, and
    /// the reading state above. A snapshot that arrived for the same version (a file checked
    /// in the background or on a click, a downloaded copy, a fallback) is a different value and
    /// must update, exactly as it did when the body ran on every app model change. The
    /// binding, the publishers and the closures are not compared, exactly as a row's are not.
    static func == (lhs: Transcript, rhs: Transcript) -> Bool {
        lhs.loaded.sameVerification(as: rhs.loaded) && lhs.loaded.session == rhs.loaded.session && lhs.state == rhs.state
    }

    /// What the rows and the outline are built from. The conversation's identity alone is not
    /// enough: the same folder at the same version can be republished with other text, and the
    /// reader then has to build again. Only the content takes part in the comparison, so a
    /// snapshot that merely carries a new file verification result does not restart the build.
    private struct Build: Equatable {
        let identity: String
        let session: ArchivedSession
        static func == (lhs: Build, rhs: Build) -> Bool {
            lhs.identity == rhs.identity && lhs.session == rhs.session
        }
    }

    var body: some View {
        let s = loaded.session
        let identity = "\(s.id)|\(loaded.version)|\(loaded.directory.path)|\(state.deviceID)"
        let folder = loaded.directory.deletingLastPathComponent().deletingLastPathComponent().path
        GeometryReader { viewport in
            let width = layoutWidth ?? viewport.size.width
            let layout = OutlineLayout(width: width)
            let barHeight = rows.isEmpty ? CGFloat.zero : QuestionOutline.barHeight
            ScrollViewReader { proxy in
                ScrollView {
                    transcriptStack {
                        if rows.isEmpty {
                            if ready {
                                Label("暂无可显示的对话", systemImage: "bubble.left").foregroundStyle(WS.muted)
                            } else { ProgressView("正在整理对话…").controlSize(.small) }
                        }

                        let expandKey = state.keyword.isEmpty ? "" : (state.jump ?? "")
                        ForEach(rows) { row in
                            ReadingRowView(row: row, agent: s.source, loaded: loaded, preview: $preview,
                                           reveal: expandKey.isEmpty ? nil : row.stepOffsets[expandKey], navigation: aligner,
                                           local: state.local, busy: state.busy, folder: state.folder, actions: actions,
                                           keyword: expandKey.isEmpty ? "" : state.keyword)
                                .equatable()
                                .background(GeometryReader { geometry in
                                    let frame = geometry.frame(in: .named("conversation"))
                                    Color.clear.preference(key: ReadingPosition.self,
                                                           value: [row.id: ReadingLocation(turn: row.turn, frame: frame)])
                                })
                        }
                    }
                    .background(ReadingScrollProbe(aligner: aligner))
                    .frame(maxWidth: OutlineLayout.columnWidth, alignment: .leading)
                    .padding(.leading, questions.count < 2 ? 24 : layout.leading)
                    .padding(.trailing, questions.count < 2 ? (width < 500 ? 14 : 24) : layout.trailing)
                    .padding(.vertical, 16).frame(maxWidth: .infinity)
                }
                .frame(width: width)
                .id(width)
                .frame(width: viewport.size.width, alignment: .leading)
                .clipped()
                .coordinateSpace(name: "conversation")
                .onPreferenceChange(ReadingHit.self) { hit in
                    // Where the search hit is inside a long folded summary, once the step has
                    // opened and laid it out: the row was aligned to the top, and this brings
                    // the hit itself into the viewport. A hit is corrected while it settles
                    // and not afterwards, so the reader's own scrolling is never undone. A
                    // manual scroll closes this navigation's correction for good (the aligner
                    // keeps that, so later frames of the same hit do not reopen it); only a new
                    // navigation, named by its own key here, opens it again.
                    guard hit.frame != .zero else { return }
                    // A hit is named by its text, its message and the width it is laid out at:
                    // the same hit again (a second click on the same result, a jump back to it
                    // from the outline) and the same hit after a resize are each a navigation
                    // of their own and are brought into view again.
                    let key = state.keyword + "\u{1}" + (state.jump ?? "") + "\u{1}" + String(Int(width))
                    if revealedHitKey != key {
                        revealedHitKey = key
                        revealDeadline = Date().addingTimeInterval(0.8)
                        lastRevealedHit = ReadingHit()
                        aligner.openSearchReveal()
                    }
                    guard Date() <= revealDeadline, hit != lastRevealedHit else { return }
                    lastRevealedHit = hit
                    aligner.revealHitLater(hit.frame)
                }
                .onPreferenceChange(ReadingPosition.self) { values in
                    // A reused host can still report the previous session
                    // while the new transcript is being prepared.
                    guard renderedIdentity == identity else { return }
                    aligner.report(values)
                    let height = max(0, viewport.size.height - barHeight)
                    aligner.height = height
                    let top = values.filter { $0.value.frame.minY <= 32 }.max { $0.value.frame.minY < $1.value.frame.minY }
                    let bottom = rows.last.flatMap { values[$0.id] }.map { $0.frame.maxY <= height - 15 } ?? false
                    if aligner.target != nil || aligner.width != width { return }
                    if let pinned = aligner.pinned, aligner.aligned(pinned) { return }
                    aligner.releaseAfterScroll()
                    if bottom, top != nil, let last = questions.last {
                        if current != last.turn { current = last.turn }
                        positions.save(folder, last.id)
                    } else if let top {
                        let turn = max(1, top.value.turn)
                        if current != turn { current = turn }
                        positions.save(folder, top.key)
                    } else if let first = rows.first, let location = values[first.id], location.frame.minY >= 0 {
                        if current != 1 { current = 1 }
                        positions.save(folder, first.id)
                    }
                }
                .padding(.top, barHeight)
                .overlay {
                    if !rows.isEmpty {
                        QuestionOutline(items: questions, turn: $current, last: {
                            // A choice in the outline is the reader's own navigation: the search
                            // hit is not brought back into view after it, whatever its task
                            // still had queued.
                            revealDeadline = .distantPast
                            navigate(questions.last?.id ?? rows.last?.id, folder: folder, proxy: proxy)
                        }) { item in
                            revealDeadline = .distantPast
                            navigate(item.id, folder: folder, proxy: proxy)
                        }
                    }
                }
                .onChange(of: state.jump) { key in
                    // A jump that arrives while the rows are still being built has no target
                    // yet; it is kept and applied as soon as they are. The task below reads the
                    // reading state it was started with, so a later jump would otherwise be lost.
                    // Each jump is a navigation of its own: the same hit asked for again (after
                    // the reader went elsewhere) is brought into view again, so what was revealed
                    // for the jump before it is forgotten.
                    revealedHitKey = nil
                    guard renderedIdentity == identity, ready else { pendingJump = key; return }
                    navigate(key, folder: folder, proxy: proxy)
                }
                .onAppear {
                    aligner.width = width
                    layoutWidth = width
                }
                .task(id: viewport.size.width) {
                    guard layoutWidth != viewport.size.width else { return }
                    try? await Task.sleep(for: .milliseconds(90))
                    if !Task.isCancelled { layoutWidth = viewport.size.width }
                }
                .onChange(of: width) { width in
                    aligner.width = width
                    if let id = aligner.pinned ?? positions.restore(folder), aligner.indices[id] != nil {
                        positions.save(folder, id)
                        if let index = aligner.indices[id] { current = max(1, rows[index].turn) }
                        aligner.request(id, proxy: proxy, resizing: true)
                    }
                }
                .onDisappear { aligner.cancel(); files.cancelAll(); artifacts.cancel() }
                .onReceive(reloads) { next in
                    files.cancelAll()
                    // A snapshot that arrives during a build is not dropped: it is kept, and
                    // the build ends by preparing the attachment table from it.
                    latestSnapshot = next ?? latestSnapshot
                    artifacts.reload(next, current: loaded, ready: ready)
                }
                .background(WS.canvas)
                .task(id: Build(identity: identity, session: s)) {
                    aligner.cancel()
                    // The same conversation built again because its text changed keeps the
                    // reader as it is until the new rows are ready, and then goes back to
                    // where the reader was. Another conversation starts empty.
                    let sameConversation = renderedIdentity == identity && ready
                    let keep: String? = sameConversation ? (aligner.pinned ?? positions.restore(folder) ?? topRow) : nil
                    if !sameConversation {
                        // Nothing of the previous conversation may stay on screen
                        // or answer a callback while the new rows are built: the
                        // old rows, their frame table, the outline, the file links
                        // and every scroll target go first, then the new rows
                        // arrive into an empty reader.
                        aligner.report([:])
                        aligner.indices.removeAll()
                        aligner.processStarts.removeAll()
                        aligner.pinned = nil
                        aligner.lastID = nil
                        rows.removeAll()
                        questions.removeAll()
                        renderedIdentity = nil
                        current = 1
                        localPaths?.cancel()
                        localPaths = nil
                        // A new session voids every file action in flight, drops the
                        // previous session's prepared files and closes any preview,
                        // so nothing checked for the old session can open now.
                        files.cancelAll()
                        artifacts.cancel()
                        preview = nil
                    } else {
                        localPaths?.cancel()
                        localPaths = nil
                    }
                    latestSnapshot = loaded
                    ready = false
                    let build = Task.detached(priority: .userInitiated) { () -> ([ReadingRow], [OutlineQuestion], [String: Int], Bool)? in
                        let logical = ReadingRow.build(s)
                        let rows = ReadingRow.displayRows(logical)
                        var indices = [String: Int]()
                        for index in rows.indices {
                            guard !Task.isCancelled else { return nil }
                            for key in rows[index].keys { indices[key] = index }
                        }
                        return (rows, OutlineQuestion.build(logical), indices, ReadingRow.prefersFixedLayout(rows))
                    }
                    let result = await withTaskCancellationHandler {
                        await build.value
                    } onCancel: {
                        build.cancel()
                    }
                    guard !Task.isCancelled, let prepared = result else { return }
                    aligner.cancel()
                    let restore = sameConversation ? keep : positions.restore(folder)
                    aligner.indices = prepared.2
                    aligner.lastID = prepared.0.last?.id
                    renderedIdentity = identity
                    ready = true
                    fixedLayout = prepared.3
                    rows = prepared.0
                    questions = prepared.1
                    // The attachment table is prepared once, from the newest snapshot of this
                    // conversation: the one that arrived while the rows were being built, when
                    // it is this conversation's, and otherwise the one the build started with.
                    // Preparing the starting snapshot after it would put back the file states
                    // the newer snapshot had already replaced.
                    if let newest = latestSnapshot, newest.directory == loaded.directory, newest.version == loaded.version,
                       newest.session.id == loaded.session.id {
                        artifacts.prepare(newest)
                    } else {
                        artifacts.prepare(loaded)
                    }
                    let local = state.local
                    if local {
                        let table = LocalPathTable()
                        localPaths = table
                        table.resolve(prepared.0.flatMap { row -> [String] in
                            var texts = row.steps.compactMap { step -> String? in
                                switch step {
                                case .note(let message): return message.text
                                case .call(let tool): return tool.arguments ?? tool.output
                                default: return nil
                                }
                            }
                            if !row.continuation, let text = row.message?.text { texts.append(text) }
                            return texts
                        }, home: FileManager.default.homeDirectoryForCurrentUser)
                    } else {
                        localPaths = nil
                    }
                    let jump = pendingJump ?? (sameConversation ? nil : state.jump)
                    pendingJump = nil
                    navigate(jump.flatMap { prepared.2[$0] == nil ? nil : $0 } ?? restore, folder: folder, proxy: proxy)
                }
                .environmentObject(files)
                .environmentObject(artifacts)
                .environment(\.localPathTable, localPaths)
            }
        }
    }

    /// The topmost row now in view, for when a rebuild finds no saved position.
    private var topRow: String? {
        let top = rows.first { aligner.frames[$0.id] != nil && aligner.frames[$0.id]!.frame.minY <= 32 }
        return top?.id ?? rows.first?.id
    }

    private func navigate(_ key: String?, folder: String, proxy: ScrollViewProxy) {
        guard let key, let index = aligner.indices[key] else { return }
        let row = rows[index]
        current = max(1, row.turn)
        positions.save(folder, row.id)
        aligner.request(row.id, proxy: proxy)
    }
}

struct ReadingRowView: View, Equatable {
    let row: ReadingRow
    let agent: AgentKind
    let loaded: LoadedSession?
    @Binding var preview: URL?
    let reveal: Int?
    let navigation: OutlineAligner
    var local = true
    var busy = false
    var folder: URL? = nil
    var actions = ReaderActions.unavailable
    var keyword = ""
    static func == (lhs: ReadingRowView, rhs: ReadingRowView) -> Bool {
        lhs.row == rhs.row && lhs.agent == rhs.agent && lhs.reveal == rhs.reveal
            && lhs.loaded?.directory == rhs.loaded?.directory && lhs.loaded?.version == rhs.loaded?.version
            && lhs.local == rhs.local && lhs.busy == rhs.busy && lhs.folder == rhs.folder && lhs.keyword == rhs.keyword
    }
    var body: some View {
        if let m = row.message {
            let mine = m.role == .user
            VStack(alignment: .leading, spacing: 8) {
                if !row.continuation {
                    HStack(spacing: 8) {
                        if mine { Image(systemName: "person.fill").foregroundStyle(WS.blue) }
                        else { AgentIcon(agent: agent, size: 22) }
                        Text(mine ? "我" : agent.displayName).font(.system(size: 14, weight: .semibold)).fixedSize()
                        if mine { Text("第 \(row.turn) 轮").foregroundStyle(WS.muted).fixedSize() }
                        if mine || !agent.isDoubaoTask, let date = m.sentAt { Text(date.formatted(date: .abbreviated, time: .shortened)).foregroundStyle(WS.muted).lineLimit(1) }
                        Spacer(minLength: 0)
                        if !m.text.isEmpty { CopyControl(value: m.text) }
                    }.font(.system(size: 12))
                }
                if !m.text.isEmpty { ReadingText(row.fragment ?? m.text).equatable() }
                if row.endsMessage {
                    ForEach(m.displayedAttachments) { file in
                        AttachmentRow(file: file, loaded: loaded, mine: mine, preview: $preview,
                                      local: local, busy: busy, folder: folder, actions: actions)
                    }
                    if row.noAnswer { Label("未记录最终答复", systemImage: "clock").foregroundStyle(WS.muted) }
                }
            }.foregroundStyle(WS.ink).padding(.horizontal, mine ? 16 : 0).padding(.vertical, mine ? 12 : 0)
                .background(mine ? WS.selection : .clear, in: RoundedRectangle(cornerRadius: 10))
        } else {
            ActivityView(grouped: agent.isDoubaoTask, row: row, loaded: loaded, preview: $preview,
                         start: reveal ?? navigation.processStarts[row.id], reveal: reveal, navigation: navigation,
                         local: local, busy: busy, folder: folder, actions: actions, keyword: keyword)
        }
    }
}

/// One attachment line. A plain attachment keeps its original behaviour; a
/// synced input or output file follows its sync state, so the wording always
/// says what happened to that file and never offers a link it cannot verify.
struct AttachmentRow: View {
    let file: AttachmentRef
    let loaded: LoadedSession?
    let mine: Bool
    @Binding var preview: URL?
    @EnvironmentObject var files: FileActionRouter
    @EnvironmentObject var artifacts: ArtifactTable
    /// Reading state handed down from the transcript, so this row depends on no app model.
    var local = true
    var busy = false
    var folder: URL? = nil
    var actions = ReaderActions.unavailable
    /// Nil until the session folder has been checked; see `canDownload`.
    @State private var downloadable: Bool?

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Image(systemName: file.kind == "image" ? "photo" : file.category == nil ? "doc" : "doc.text")
                    .foregroundStyle(WS.blue).accessibilityHidden(true)
                Text(verbatim: file.name).fontWeight(.medium).lineLimit(2).truncationMode(.middle).help(file.name)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
            }
            if file.isStandaloneCopy { Text("单列旧副本").font(.caption).foregroundStyle(WS.muted) }
            HStack(spacing: 8) {
                if file.category != nil || entry != nil {
                    detail.foregroundStyle(WS.muted).fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                }
                trailing
            }
        }.font(.system(size: 13)).padding(8).background(mine ? WS.canvas : WS.surface, in: RoundedRectangle(cornerRadius: 8))
            .accessibilityElement(children: .contain)
            .accessibilityLabel(file.name)
            .task(id: folder) {
                downloadable = false
                guard let folder,
                      file.syncStatus == "synced" || file.archivedRelativePath != nil else { return }
                let cloud = await Task.detached(priority: .utility) {
                    (try? folder.resourceValues(forKeys: [.isUbiquitousItemKey]))?.isUbiquitousItem == true
                }.value
                if !Task.isCancelled { downloadable = cloud }
            }
    }

    private var kind: String { file.category == nil ? "附件" : file.category == "input" ? "输入文件" : "产物" }
    private var isLocal: Bool { local }
    /// Read from the table prepared once per session in the background. A row's
    /// body never reads the file or hashes it.
    private var entry: ArtifactTable.Entry? { artifacts.entry(for: file) }

    @ViewBuilder private var detail: some View {
        if let status = file.syncStatus, status != "synced" {
            Text(SyncedFileLink.statusLabel(status, kind: kind, local: isLocal))
        } else if let entry, entry.state == .evicted {
            // "Not downloaded" is said only for a real eviction, never for too
            // large, missing or pending, which are the original Mac's result.
            Text("已同步到资料库，这台 Mac 还没下载，暂时无法预览")
        } else if let entry, entry.state == .failed {
            Text(ArtifactTable.wording(.failed))
        } else if let entry {
            Text(verbatim: entry.relativePath).lineLimit(1).truncationMode(.middle).help(entry.relativePath)
        } else {
            Text(artifacts.wording(for: file))
        }
    }

    @ViewBuilder private var trailing: some View {
        if file.category == nil && entry == nil {
            AttachmentApproval(file: file, local: local, busy: busy, actions: actions)
        } else if let entry, entry.state == .evicted, downloadable == true {
            // Only offered when the session folder really is an iCloud item, so
            // the request can do something. It asks iCloud to fetch the folder
            // and reloads the session; it never archives or opens the file. The
            // actions appear once the file has arrived and its hash checks out.
            // The action reads the selected row when tapped, never a row kept here.
            Button("下载") { actions.download() }.buttonStyle(.link).fixedSize()
        } else if let entry {
            FileEntryButtons(entry: entry, kind: kind, preview: $preview).id(entry.generation)
        } else if file.syncStatus == "synced", downloadable == true {
            // Only offered when the session folder really is an iCloud item, so
            // the request can do something. It asks iCloud to fetch the folder
            // and reloads the session; it never archives or opens the file. The
            // actions appear once the file has arrived and its hash checks out.
            // The action reads the selected row when tapped, never a row kept here.
            Button("下载") { actions.download() }.buttonStyle(.link).fixedSize()
        }
    }


}

private struct AttachmentApproval: View {
    let file: AttachmentRef
    var local = true
    var busy = false
    var actions = ReaderActions.unavailable
    private var isLocal: Bool { local }
    var body: some View {
        Text(Self.wording(file.availability, local: isLocal))
            .font(.system(size: 12)).foregroundStyle(WS.muted).fixedSize(horizontal: false, vertical: true)
        Spacer(minLength: 0)
        if isLocal, file.availability == .sensitivePending, !file.needsConfirmation {
            Button("确认附件…") { actions.approve(file) }.fixedSize().disabled(busy)
                .accessibilityLabel("确认附件，\(file.name)")
        }
    }

    /// What happened to the file and, where this Mac can act, what to do next.
    /// A file that is simply not downloaded here is not "missing": that word is
    /// kept for a file that was already gone when it was archived.
    static func wording(_ availability: AttachmentRef.AttachmentAvailability, local: Bool) -> String {
        switch availability {
        case .sensitivePending: local ? "待确认，确认后才会归档" : "待确认，需在原设备上确认"
        case .tooLarge: "超过附件上限，未归档"
        case .missing: "归档时未找到原文件"
        case .archived, .embedded: "已归档"
        }
    }
}

/// One synced input or output file. The entry was prepared once for the
/// session in the background from LoadedSession, which checks the path is
/// inside the version directory, is a plain readable file and matches its
/// manifest hash. The tap checks it again before anything opens. Nothing here
/// executes a file: preview goes through Quick Look and the second action
/// only reveals the file in Finder.
struct SyncedFileLink: View {
    let entry: ArtifactTable.Entry
    let kind: String
    @Binding var preview: URL?
    @EnvironmentObject var files: FileActionRouter

    /// What happened to the file. Confirmation is an action on the Mac that
    /// imported it, so from another Mac the wording says to go back there.
    static func statusLabel(_ status: String, kind: String, local: Bool = true) -> String {
        switch status {
        case "tooLarge": return "\(kind)超过 \(FileSyncOptions.limitDescription)，未同步到资料库"
        case "disabled", "removed": return "\(kind)归档已关闭，未保留副本"
        case "missing": return "原\(kind)已不在原位置，未能同步"
        case "pending": return local ? "\(kind)待确认，确认后才会同步" : "\(kind)待确认，需回原设备确认后才会同步"
        default: return "\(kind)未同步"
        }
    }

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "doc.text").foregroundStyle(WS.blue)
            Text(verbatim: entry.relativePath).font(.system(size: 12)).lineLimit(1).truncationMode(.middle)
                .foregroundStyle(WS.muted).help(entry.relativePath).textSelection(.enabled)
            Spacer(minLength: 0)
            // The entry's URL was verified by LoadedSession, so it may be
            // opened on this Mac whether or not this Mac imported the file;
            // another Mac's downloaded copy is still a verified copy.
            FileEntryButtons(entry: entry, kind: kind, preview: $preview).id(entry.generation)
        }
    }
}

/// Preview and reveal for a verified synced file. Both go through the shared
/// router: the file is hashed again in the background on tap, and the action
/// runs only if that still passes and nothing newer has happened.
struct FileEntryButtons: View {
    let entry: ArtifactTable.Entry
    let kind: String
    @Binding var preview: URL?
    @EnvironmentObject var files: FileActionRouter
    /// Only this row shows the checking or failure state.
    @State private var state: FileActionRouter.State = .idle
    /// What the reader last asked for, so a retry repeats that action and does
    /// not turn a failed preview into a Finder reveal.
    @State private var intent: ArtifactTable.Intent = .check
    @EnvironmentObject var artifacts: ArtifactTable

    var body: some View {
        HStack(spacing: 6) {
            if state == .checking {
                ProgressView().controlSize(.small).scaleEffect(0.7)
                    .help("正在确认文件")
            } else if case .failed(let reason) = state {
                Text(reason).font(.system(size: 12)).foregroundStyle(WS.attention).lineLimit(3).help(reason)
                    .fixedSize(horizontal: false, vertical: true)
                Button(intent.rawValue) { run(intent) }.buttonStyle(.link).fixedSize()
            } else if entry.state == .unverified {
                // Confirmed in the background, one file at a time; until then
                // there is no link, so no button pretends there is one.
                ProgressView().controlSize(.small).scaleEffect(0.7)
                    .help("正在确认这台 Mac 上的副本")
            } else if entry.state != .verified {
                // Not confirmed on this Mac. The reason is said once, by the
                // row that shows this file; here only the check that confirms
                // the file again without opening anything, so a narrow window
                // does not carry the same sentence twice. The reader has not
                // been offered a preview or a reveal for this file, so a stale
                // wish from an earlier tap must not turn a successful recheck
                // into an action they never chose here.
                Button("重新检查") { run(.check) }.buttonStyle(.link).fixedSize()
                    .help(ArtifactTable.wording(entry.state) + "；重新确认这个文件，不会打开它")
            } else {
                Button("预览") { run(.preview) }.buttonStyle(.link).fixedSize()
                    .help("用快速预览打开，不执行文件")
                Button { run(.reveal) } label: {
                    Image(systemName: "folder").frame(width: 24, height: 24)
                }.buttonStyle(ReaderQuietStyle()).help("在 Finder 中定位\(kind)").accessibilityLabel("定位\(kind)")
            }
        }
        .onAppear { state = .idle }
    }

    private func run(_ action: ArtifactTable.Intent) {
        if artifacts.perform(action, entry: entry, files: files, state: { state = $0 },
                             preview: { preview = $0 }, reveal: { NSWorkspace.shared.activateFileViewerSelecting([$0]) }) {
            intent = action
        }
    }
}

/// The synced files of one session, verified once in the background. Rows read
/// this table; a row's body never reads a file, never hashes one and never
/// parses the manifest. A new session gets a new generation, so a result that
/// arrives for the previous session is dropped. It publishes when a file's
/// state arrives, which is once per file per session, never while scrolling.
@MainActor final class ArtifactTable: ObservableObject {
    struct Entry: Equatable {
        /// Stable key for the tap router: one per archived file.
        let generation: Int
        let key: String
        let path: String
        let relativePath: String
        /// The session snapshot carrying this file's verified state; the tap
        /// check re-reads and re-hashes the file through it.
        let loaded: LoadedSession
        let state: FileVerificationState
        /// Set only when the file is verified to be on this Mac.
        var url: URL? { loaded.fileURL(path) }
        static func == (lhs: Entry, rhs: Entry) -> Bool {
            lhs.generation == rhs.generation && lhs.key == rhs.key && lhs.state == rhs.state && lhs.relativePath == rhs.relativePath
                && lhs.loaded.directory == rhs.loaded.directory && lhs.loaded.version == rhs.loaded.version
        }
    }

    @Published private(set) var entries = [String: Entry]()
    @Published private(set) var verifying = false
    private var generation = 0
    private let verifier = SessionFileVerifier()
    private var manual = Set<String>()

    enum Intent: String {
        case check = "重新检查", preview = "重试预览", reveal = "重试定位"
    }

    @discardableResult
    func perform(_ intent: Intent, entry: Entry, files: FileActionRouter,
                 state: @escaping @MainActor (FileActionRouter.State) -> Void,
                 preview: @escaping @MainActor (URL) -> Void,
                 reveal: @escaping @MainActor (URL) -> Void) -> Bool {
        guard entry.generation == generation, entries[entry.path] == entry else { return false }
        let loaded = entry.loaded
        let path = entry.path
        return files.run(entry.key, check: {
            // Full check off the main thread: the file is read and hashed again
            // right now. The state names what is wrong in words the reader can act on.
            switch loaded.reverifyFile(path) {
            case .verified:
                if let url = loaded.applying(FileVerification(path: path, state: .verified)).fileURL(path) { return .success(url) }
                return .failure(FileActionRouter.Failure(reason: "文件无法确认，未打开"))
            case .evicted: return .failure(FileActionRouter.Failure(reason: "这台 Mac 还没下载这个文件", evicted: true))
            case .failed: return .failure(FileActionRouter.Failure(reason: "文件不在这台 Mac 上了、没有权限，或与归档时的内容不一致"))
            case .unverified: return .failure(FileActionRouter.Failure(reason: "文件尚未确认，未打开"))
            }
        }, state: state, failure: { [weak self] error in
            self?.merge(entry, error.evicted ? .evicted : .failed)
        }, open: { [weak self] url in
            guard self?.merge(entry, .verified) == true else { return }
            switch intent {
            case .check: break
            case .preview: preview(url)
            case .reveal: reveal(url)
            }
        })
    }

    @discardableResult
    func merge(_ entry: Entry, _ state: FileVerificationState) -> Bool {
        guard entry.generation == generation, entries[entry.path] != nil else { return false }
        let path = entry.path
        manual.insert(path)
        let snapshot = entry.loaded.applying(FileVerification(path: path, state: state))
        entries[path] = Entry(generation: generation, key: path, path: path,
                              relativePath: Self.display(path, in: snapshot, state: state), loaded: snapshot, state: state)
        return true
    }

    /// A snapshot of the conversation the reader shows now, with other file results: the
    /// same text, and a file checked since, a copy downloaded, a re-check that failed. The
    /// links are taken back at once (none of the previous results may answer a click while the
    /// new ones are being confirmed) and the table is prepared once from the new snapshot.
    ///
    /// A snapshot with other text is not this table's to prepare. The rows are built again for
    /// it, and that build prepares the table once, from the newest snapshot of the conversation
    /// when it ends. Preparing here as well would verify the same files twice and, with a
    /// snapshot arriving during the build, put back file states the newer snapshot had
    /// replaced. The links are still taken back now, so nothing of the old text offers a link
    /// in the meantime.
    func reload(_ next: LoadedSession?, current: LoadedSession, ready: Bool) {
        cancel()
        guard ready, let next, next.directory == current.directory,
              next.version == current.version, next.session.id == current.session.id else { return }
        guard next.session == current.session else { return }
        prepare(next)
    }

    func cancel() {
        generation += 1
        entries.removeAll()
        verifier.cancel()
        verifying = false
    }

    /// Verifies every linkable file of the session, one at a time, off the main
    /// thread. Each file publishes once as it finishes, so links appear as they
    /// are confirmed rather than all at once at the end.
    func prepare(_ loaded: LoadedSession) {
        manual.removeAll()
        entries.removeAll()
        // Set before the early return, so a table that carried files into a
        // session without any never keeps saying it is still confirming.
        verifying = false
        generation += 1
        let ticket = generation
        let paths = loaded.verifiableFiles
        guard !paths.isEmpty else { return }
        verifying = true
        // Entries exist from the start in their unverified state, so a row says
        // "being confirmed" rather than "not downloaded" before the result.
        for path in paths { entries[path] = Entry(generation: generation, key: path, path: path, relativePath: Self.display(path, in: loaded, state: .unverified), loaded: loaded, state: .unverified) }
        // The verifier publishes on the main thread already, so the state is
        // applied in the same turn it arrives: no extra hop for a row to show
        // a state the table has already moved past.
        // The verifier publishes on the main queue, but its callback is typed
        // as a plain @Sendable function, so the hop through the main queue is
        // what makes the isolation a checked fact rather than an assumption.
        verifier.verify(loaded, generation: ticket) { [weak self] snapshot, generation, outcome in
            DispatchQueue.main.async { [weak self] in
                guard let self, generation == self.generation else { return }
                for path in paths where !self.manual.contains(path) {
                    let state = snapshot.fileVerification(path)
                    guard state != self.entries[path]?.state else { continue }
                    self.entries[path] = Entry(generation: generation, key: path, path: path, relativePath: Self.display(path, in: snapshot, state: state), loaded: snapshot, state: state)
                }
                if outcome != nil { self.verifying = false }
            }
        }
    }

    /// The library-relative path once the file is verified, as LoadedSession
    /// reports it; before that the archived relative path, which is still true.
    private static func display(_ path: String, in loaded: LoadedSession, state: FileVerificationState) -> String {
        state == .verified ? (loaded.filePath(path) ?? path) : path
    }

    func entry(for file: AttachmentRef) -> Entry? {
        guard let path = file.archivedRelativePath, !path.isEmpty, !file.needsConfirmation,
              file.availability != .sensitivePending else { return nil }
        let retained = file.category == nil && file.syncStatus == nil && file.availability == .archived
        guard file.syncStatus == "synced" || retained else { return nil }
        // Match the core's normalization exactly. Never fall back to a different file.
        return entries[path.contains("/") ? path : "attachments/" + path]
    }

    func entry(for change: FileChange) -> Entry? {
        guard change.kind != "move", change.kind != "delete" else { return nil }
        let path = change.artifactStatus == "synced" ? change.artifactPath : change.historicalArtifactPath
        return path.flatMap { entries[$0] }
    }

    /// Wording for a file that is synced but not openable here yet. Says what
    /// is actually true for its state, never a guess.
    func wording(for file: AttachmentRef) -> String {
        guard file.syncStatus == "synced" else { return SyncedFileLink.statusLabel(file.syncStatus ?? "", kind: "文件") }
        return Self.wording(entry(for: file)?.state)
    }

    func wording(for change: FileChange) -> String {
        Self.wording(change.artifactPath.flatMap { entries[$0]?.state })
    }

    static func wording(_ state: FileVerificationState?) -> String {
        switch state {
        case .verified, .none: return "已同步到资料库，正在确认这台 Mac 上的副本…"
        case .unverified: return "已同步到资料库，正在确认这台 Mac 上的副本…"
        case .evicted: return "已同步到资料库，这台 Mac 还没下载，暂时无法预览"
        case .failed: return "已同步到资料库，但这台 Mac 上的副本与归档不一致或不可读，未打开"
        }
    }
}

struct ReadingLocation: Equatable {
    let turn: Int
    let frame: CGRect
}

fileprivate struct ReadingPosition: PreferenceKey {
    static var defaultValue = [String: ReadingLocation]()
    static func reduce(value: inout [String: ReadingLocation], nextValue: () -> [String: ReadingLocation]) {
        value.merge(nextValue(), uniquingKeysWith: { _, latest in latest })
    }
}
