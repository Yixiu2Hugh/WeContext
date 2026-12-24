import SwiftUI
import SyncCore

struct OutlineQuestion: Identifiable {
    let id: String
    let turn: Int
    let title: String
    var answer = "未记录最终答复"

    // ArchiveReader has already filtered the session. Keep the same IDs as the reader.
    static func build(_ rows: [ReadingRow]) -> [Self] {
        var items = [Self]()
        for row in rows {
            if Task.isCancelled { return [] }
            guard let message = row.message else { continue }
            if message.role == .user {
                items.append(Self(id: row.id, turn: row.turn, title: excerpt(message, fallback: "第 \(row.turn) 轮提问")))
            } else if row.turn > 0, items.last?.turn == row.turn, message.phase != "commentary", message.phase != "compaction" {
                items[items.count - 1].answer = excerpt(message, fallback: "未记录最终答复")
            }
        }
        return items
    }

    private static func excerpt(_ message: Message, fallback: String) -> String {
        let text = message.text.prefix(320).split(whereSeparator: \.isWhitespace).joined(separator: " ")
        if !text.isEmpty { return text }
        if let file = message.attachments.first { return "附件 · \(file.name)" }
        return fallback
    }

    static func window(count: Int, turn: Int, capacity: Int) -> Range<Int> {
        let length = min(count, max(1, capacity))
        let start = max(0, min(count - length, turn - 1 - length / 2))
        return start..<(start + length)
    }
}

struct OutlineLayout {
    static let columnWidth: CGFloat = 760
    let lineX: CGFloat
    let leading: CGFloat
    let trailing: CGFloat
    var hitWidth: CGFloat { lineX + 29 } // 24 pt at full extension plus 5 pt
    var previewX: CGFloat { hitWidth + 4 }

    init(width: CGFloat) {
        let fraction = min(1, max(0, (width - 470) / 310))
        lineX = 7 + 9 * fraction
        leading = 40 + 46 * fraction
        // Grow the right margin until the capped column can center itself.
        trailing = min(leading, max(14 + 10 * fraction, width - Self.columnWidth - leading))
    }
}

struct QuestionOutline: View {
    static let barHeight: CGFloat = 38

    let items: [OutlineQuestion]
    @Binding var turn: Int
    let last: () -> Void
    let select: (OutlineQuestion) -> Void
    @State private var hovering: Int?
    @State private var showing = false

    var body: some View {
        GeometryReader { geometry in
            let size = geometry.size
            let layout = OutlineLayout(width: size.width)
            let range = OutlineQuestion.window(count: items.count, turn: turn, capacity: Int((size.height - 64) / 14))
            let start = max(44, (size.height - CGFloat(range.count) * 14) / 2)
            HStack(spacing: 8) {
                Button { hovering = nil; showing.toggle() } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "list.bullet.indent")
                        Text("\(items.count) 轮对话")
                    }
                    .padding(.horizontal, 6)
                    .frame(height: 32)
                    .contentShape(Rectangle())
                }
                .buttonStyle(ReaderQuietStyle())
                .disabled(items.isEmpty)
                .accessibilityLabel("提问目录，\(items.count) 轮对话")
                .help("提问目录（⇧⌘O）")
                .keyboardShortcut("o", modifiers: [.command, .shift])
                .popover(isPresented: $showing, arrowEdge: .bottom) {
                    QuestionPicker(items: items, turn: turn) { item in
                        showing = false
                        select(item)
                    }
                }
                Spacer(minLength: 0)
                Button(action: last) {
                    Label("最后一轮", systemImage: "arrow.down")
                        .padding(.horizontal, 6)
                        .frame(height: 32).contentShape(Rectangle())
                }
                .buttonStyle(.plain).foregroundStyle(WS.blue)
            }
            .font(.system(size: 13))
            .lineLimit(1)
            .padding(.horizontal, 6)
            .frame(height: Self.barHeight)

            if items.count > 1 {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(range, id: \.self) { i in
                        let item = items[i]
                        let active = item.turn == turn
                        // Lines rest short and stretch only near the pointer: a
                        // smooth falloff by row distance, so the rail reads as one
                        // gesture rather than a set of independent ticks.
                        let width = Self.lineWidth(index: i, hovering: hovering, active: active)
                        Button { hovering = nil; select(item) } label: {
                            Rectangle()
                                .fill(hovering == i ? WS.blue : active ? WS.ink : WS.muted.opacity(0.46))
                                .frame(width: width, height: 2)
                                .padding(.leading, layout.lineX)
                                .frame(width: layout.hitWidth, height: 14, alignment: .leading)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .focusable(false)
                        .accessibilityLabel("第 \(item.turn) 轮，\(item.title)")
                        .accessibilityAddTraits(active ? .isSelected : [])
                        .animation(.spring(response: 0.22, dampingFraction: 0.82), value: hovering)
                    }
                }
                .background(OutlineHover { offset in
                    let index = offset.map { range.lowerBound + $0 }
                    if hovering != index { hovering = index }
                })
                .offset(y: start)
                .onChange(of: range) { _ in hovering = nil }

                if let index = hovering, range.contains(index), !showing {
                    let item = items[index]
                    let y = start + CGFloat(index - range.lowerBound) * 14 + 7
                    VStack(alignment: .leading, spacing: 6) {
                        Text(verbatim: item.title).fontWeight(.medium).foregroundStyle(WS.ink).lineLimit(1)
                        Text(verbatim: item.answer).foregroundStyle(WS.muted).lineSpacing(2).lineLimit(3)
                    }
                    .font(.system(size: 14))
                    .padding(12)
                    .frame(width: min(330, max(1, size.width - layout.previewX - 14)), alignment: .leading)
                    .background(WS.surface, in: RoundedRectangle(cornerRadius: 12))
                    .overlay(RoundedRectangle(cornerRadius: 12).stroke(WS.line))
                    .shadow(color: .black.opacity(0.14), radius: 8, y: 4)
                    .frame(height: 116)
                    .offset(x: layout.previewX, y: max(Self.barHeight + 4, min(size.height - 116, y - 58)))
                    .allowsHitTesting(false)
                }
            }
        }
    }

    /// Rest length is short. On hover the line under the pointer grows most
    /// and neighbours fall off smoothly; the current turn keeps a steady mark.
    static func lineWidth(index: Int, hovering: Int?, active: Bool) -> CGFloat {
        if active { return 20 }
        guard let hovering else { return 8 }
        let distance = CGFloat(abs(index - hovering))
        let weight = exp(-(distance * distance) / 5.2)
        return 8 + 16 * weight
    }
}

struct QuestionPicker: View {
    let items: [OutlineQuestion]
    let turn: Int
    let select: (OutlineQuestion) -> Void
    @State private var query = ""
    @State private var selection: String?
    @FocusState private var searching: Bool

    var body: some View {
        let matches = query.isEmpty ? items : items.filter {
            $0.title.localizedCaseInsensitiveContains(query) || String($0.turn) == query
        }
        VStack(alignment: .leading, spacing: 8) {
            Text("提问目录 · \(items.count) 轮").font(.headline)
            TextField("搜索提问或输入轮次", text: $query)
                .focused($searching)
                .onSubmit {
                    if let item = matches.first(where: { $0.id == selection }) ?? matches.first { select(item) }
                }
                .onChange(of: query) { _ in selection = matches.first?.id }
                .onMoveCommand { direction in
                    guard !matches.isEmpty, direction == .up || direction == .down else { return }
                    let index = matches.firstIndex { $0.id == selection } ?? 0
                    selection = matches[max(0, min(matches.count - 1, index + (direction == .up ? -1 : 1)))].id
                }
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: 2) {
                        ForEach(matches) { item in
                            Button { select(item) } label: {
                                HStack {
                                    Text("\(item.turn)").monospacedDigit().foregroundStyle(WS.muted)
                                    Text(verbatim: item.title).lineLimit(1)
                                    Spacer(minLength: 0)
                                    if item.turn == turn { Image(systemName: "checkmark").foregroundStyle(WS.blue) }
                                }.padding(7).contentShape(Rectangle())
                                    .background(selection == item.id ? WS.selection : .clear, in: RoundedRectangle(cornerRadius: 6))
                            }.buttonStyle(ReaderQuietStyle()).id(item.id)
                        }
                        if matches.isEmpty { Text("没有匹配的提问").foregroundStyle(WS.muted).padding() }
                    }
                }.onChange(of: selection) { id in if let id { proxy.scrollTo(id) } }
            }
        }
        .padding(14).frame(width: 310, height: 360)
        .onAppear {
            selection = items.first(where: { $0.turn == turn })?.id ?? items.first?.id
            searching = true
        }
    }
}

struct OutlineHover: NSViewRepresentable {
    let changed: (Int?) -> Void

    func makeNSView(context: Context) -> Rail { Rail() }
    func updateNSView(_ view: Rail, context: Context) { view.changed = changed }

    final class Rail: NSView {
        var changed: ((Int?) -> Void)?
        private var tracking: NSTrackingArea?
        override var isFlipped: Bool { true }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func updateTrackingAreas() {
            super.updateTrackingAreas()
            if let tracking { removeTrackingArea(tracking) }
            let area = NSTrackingArea(rect: .zero,
                options: [.inVisibleRect, .activeInKeyWindow, .mouseEnteredAndExited, .mouseMoved],
                owner: self, userInfo: nil)
            tracking = area
            addTrackingArea(area)
        }

        override func mouseEntered(with event: NSEvent) { mouseMoved(with: event) }
        override func mouseExited(with event: NSEvent) { changed?(nil) }
        override func mouseMoved(with event: NSEvent) {
            let point = convert(event.locationInWindow, from: nil)
            changed?(bounds.contains(point) ? Int(point.y / 14) : nil)
        }
    }
}
