import SwiftUI

struct ReaderQuietStyle: ButtonStyle {
    @Environment(\.isEnabled) private var enabled
    func makeBody(configuration: Configuration) -> some View {
        Face(label: configuration.label, pressed: configuration.isPressed).opacity(enabled ? 1 : 0.5)
    }

    private struct Face: View {
        let label: ButtonStyleConfiguration.Label
        let pressed: Bool
        @State private var hovered = false
        var body: some View {
            label.foregroundStyle(hovered || pressed ? WS.blue : WS.muted)
                .background(pressed ? WS.line : hovered ? WS.selection : Color.clear, in: RoundedRectangle(cornerRadius: 6))
                .contentShape(Rectangle()).onHover { hovered = $0 }
        }
    }
}

struct CopyControl: View {
    let value: String
    var showLabel = false
    @State private var copiedAt: Date?
    var body: some View {
        let copied = copiedAt != nil
        Button {
            copyText(value)
            copiedAt = Date()
        } label: {
            HStack(spacing: 4) {
                Image(systemName: copied ? "checkmark" : "doc.on.doc").font(.system(size: 13))
                if showLabel { Text(copied ? "已复制" : "复制说明") }
            }.frame(minWidth: 24, minHeight: 24)
        }.buttonStyle(ReaderQuietStyle()).help(copied ? "已复制" : "复制原文")
            .accessibilityLabel(copied ? "已复制" : showLabel ? "复制说明" : "复制原文")
            .task(id: copiedAt) {
                guard copiedAt != nil else { return }
                try? await Task.sleep(for: .seconds(1.4))
                if !Task.isCancelled { copiedAt = nil }
            }
    }
}

struct SourceBlock: View {
    let language: String
    let value: String
    /// The text a search hit, when this block is the one that holds it: the block then
    /// reports where the hit is and scrolls it into view sideways. Nil for every block that
    /// is not the hit's own, so nothing else measures or scrolls.
    var needle: String? = nil
    @Environment(\.colorScheme) var scheme
    /// Where `needle` is in `value`, as the search index finds it: the same query rules, so
    /// a hit the index reports is a hit here. The width of what was found is the width of
    /// the text as it is written, not of the query.
    static func hitRange(of needle: String, in value: String) -> Range<String.Index>? {
        guard !needle.isEmpty else { return nil }
        return value.range(of: needle, options: .caseInsensitive)
    }

    /// Where the first character of `needle` is on its line, as the block lays it out: no
    /// wrapping (the block scrolls sideways), monospaced 13 pt. Nil when the block does not
    /// hold the text. The line's vertical place is read from the laid-out page, not estimated.
    static func hitPoint(of needle: String, in value: String) -> (x: CGFloat, width: CGFloat)? {
        // Found the way the search index finds it, without regard to case, so a query the
        // index matched on upper-case letters is found here too.
        guard let range = Self.hitRange(of: needle, in: value) else { return nil }
        let lineStart = value[..<range.lowerBound].range(of: "\n", options: .backwards).map { value.index(after: $0.lowerBound) } ?? value.startIndex
        let prefix = String(value[lineStart..<range.lowerBound])
        let font = NSFont.monospacedSystemFont(ofSize: 13, weight: .regular)
        return ((prefix as NSString).size(withAttributes: [.font: font]).width,
                (needle as NSString).size(withAttributes: [.font: font]).width)
    }

    private func code(_ value: String) -> Text {
        guard language.lowercased() == "diff", value.utf8.count < 64000 else { return Text(verbatim: value) }
        var styled = AttributedString()
        for line in value.split(separator: "\n", omittingEmptySubsequences: false) {
            var part = AttributedString((styled.characters.isEmpty ? "" : "\n") + line)
            if line.hasPrefix("+") { part.foregroundColor = scheme == .dark ? Color.mint : Color(red: 0, green: 0.42, blue: 0.25) }
            if line.hasPrefix("-") { part.foregroundColor = scheme == .dark ? Color.pink : Color(red: 0.72, green: 0.11, blue: 0.15) }
            styled += part
        }
        return Text(styled)
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(verbatim: language).font(.system(size: 12, weight: .semibold)).lineLimit(1)
                Spacer()
                CopyControl(value: value)
            }.foregroundStyle(WS.muted)
            Rectangle().fill(WS.line).frame(height: 1)
            // Share one horizontal scroll position across the whole fence.
            CodeScroll(content: {
                ReaderPages(raw: value, split: .lines, anchorInRange: needle.flatMap { Self.hitRange(of: $0, in: value) }) { page in code(page) }
            }, hit: needle.flatMap { Self.hitPoint(of: $0, in: value) }).id(value)
        }.padding(12).background(WS.surface, in: RoundedRectangle(cornerRadius: 9))
    }
}

/// Where a hit is inside a code block, in the transcript's own coordinates (0 is the top of
/// the viewport), with the hit's length in points on its line. Reported by the block that
/// holds the hit, for the transcript to bring it into the viewport vertically.
struct ReadingHit: Equatable, PreferenceKey {
    var frame: CGRect = .zero
    var width: CGFloat = 0
    /// Where the hit is inside the page that holds it: its line (from 0) and how many lines
    /// the page has. A page of plain lines can be taller than the viewport, so the page's
    /// own top is not where the hit is.
    var line = 0
    var lines = 1
    init(frame: CGRect = .zero, width: CGFloat = 0, line: Int = 0, lines: Int = 1) {
        self.frame = frame; self.width = width; self.line = line; self.lines = lines
    }
    static func == (lhs: ReadingHit, rhs: ReadingHit) -> Bool {
        lhs.frame == rhs.frame && lhs.width == rhs.width && lhs.line == rhs.line && lhs.lines == rhs.lines
    }
    static var defaultValue: ReadingHit { ReadingHit() }
    static func reduce(value: inout ReadingHit, nextValue: () -> ReadingHit) {
        let next = nextValue()
        if next.frame != .zero { value = next }
    }
}

/// A code page that scrolls sideways. The bar stays visible so a long line
/// reads as scrollable rather than cut off, and while the text is wider than the
/// block the right edge fades, so the reader sees that the line goes on.
private struct CodeScroll<Content: View>: View {
    @ViewBuilder let content: () -> Content
    /// The search hit in this block, when this block is the hit's own: a zero-size anchor
    /// goes at its first character and the block scrolls sideways to it, so a hit near the
    /// end of a long line is on screen and not in the clipped part. The anchor's frame in the
    /// transcript is reported through `ReadingHit` for the vertical correction.
    var hit: (x: CGFloat, width: CGFloat)? = nil
    @State private var textWidth: CGFloat = 0
    @State private var visibleWidth: CGFloat = 0
    @State private var scrolled = false
    /// How far the block has scrolled sideways once it has scrolled to the hit.
    @State private var scrolledX: CGFloat?

    var body: some View {
        ScrollView(.horizontal, showsIndicators: true) {
            content()
                .foregroundColor(WS.ink).font(.system(size: 13, design: .monospaced))
                .lineSpacing(4).fixedSize().padding(.bottom, 6).textSelection(.enabled)
                .background(GeometryReader { text in
                    Color.clear.onAppear { textWidth = text.size.width }
                        .onChange(of: text.size.width) { textWidth = $0 }
                })
                // Inside the sideways scroll view, so the probe finds that scroll view.
                .background {
                    if hit != nil {
                        CodeScrollProbe(hit: hit, width: visibleWidth, scrolled: $scrolled, scrolledX: $scrolledX)
                    }
                }
        }
        .onPreferenceChange(ReadingHit.self) { page in
            pageFrame = page.frame
            pageLine = page.line
            pageLines = page.lines
        }
        .background {
            GeometryReader { frame in
                // Only the active search hit uses the block's position. Tracking
                // every fence in conversation coordinates invalidates it on each scroll.
                let place = hit == nil ? CGRect.zero : frame.frame(in: .named("conversation"))
                Color.clear.onAppear { visibleWidth = frame.size.width; blockFrame = place }
                    .onChange(of: frame.size.width) { visibleWidth = $0; blockFrame = place }
                    .onChange(of: place) { blockFrame = $0 }
            }
        }
        .preference(key: ReadingHit.self, value: hitFrame)
        .overlay(alignment: .trailing) {
            if textWidth - visibleWidth > 2 {
                LinearGradient(colors: [.clear, WS.surface], startPoint: .leading, endPoint: .trailing)
                    .frame(width: 28).allowsHitTesting(false)
            }
        }
    }

    /// The hit's rect in the reader's coordinates. The page that holds it reports its own
    /// frame through `ReadingHit` (laid out, so the line's vertical place is exact); the
    /// horizontal place is the hit's place on its line less how far the block has scrolled,
    /// read from the scroll view itself, added to the page's left edge.
    private var hitFrame: ReadingHit {
        guard let hit, let scrolledX, pageFrame != .zero, blockFrame != .zero else { return ReadingHit() }
        // The page's vertical place is read inside the block and is exact; its horizontal
        // reading inside a sideways scroll view is not, so x comes from the block's own place
        // read outside it, plus the hit's place on its line less the scroll.
        var frame = pageFrame
        frame.origin.x = blockFrame.minX + hit.x - scrolledX
        frame.size.width = hit.width
        // Down the page to the hit's own line: the page's lines are all one height (one
        // font, no wrapping), so the page's height over its line count is that height.
        let lineHeight = pageFrame.height / CGFloat(max(1, pageLines))
        frame.origin.y = pageFrame.minY + lineHeight * CGFloat(min(max(0, pageLine), max(0, pageLines - 1)))
        frame.size.height = lineHeight
        return ReadingHit(frame: frame, width: hit.width)
    }
    @State private var pageFrame: CGRect = .zero
    @State private var blockFrame: CGRect = .zero
    @State private var pageLine = 0
    @State private var pageLines = 1
}

/// Finds the AppKit scroll view under the code block and scrolls it sideways to the hit.
/// SwiftUI's own `scrollTo` did not move a sideways scroll view for an anchor laid out with
/// `position`, so the scroll view is told directly, the way the transcript's aligner does it.
private struct CodeScrollProbe: NSViewRepresentable {
    let hit: (x: CGFloat, width: CGFloat)?
    let width: CGFloat
    @Binding var scrolled: Bool
    /// How far the scroll view has moved sideways when it has reached the hit.
    @Binding var scrolledX: CGFloat?

    func makeNSView(context: Context) -> NSView { Probe() }
    func updateNSView(_ view: NSView, context: Context) {
        guard let hit, !scrolled, width > 0 else { return }
        // Only a hit that the block clips (its line is wider than the block) needs the
        // scroll; a hit already inside the visible width leaves the block where it is.
        let target = max(0, hit.x + hit.width / 2 - width / 2)
        let needsScroll = hit.x + hit.width > width - 24 || hit.x < 0
        // The text is laid out a moment after the view appears; try until it has its width.
        Task { @MainActor in
            for _ in 0..<10 {
                try? await Task.sleep(for: .milliseconds(40))
                guard !scrolled else { return }
                guard let scroll = view.enclosingScrollView else { continue }
                if needsScroll {
                    let clip = scroll.contentView
                    var bounds = clip.bounds
                    bounds.origin.x = target
                    clip.scroll(to: clip.constrainBoundsRect(bounds).origin)
                    scroll.reflectScrolledClipView(clip)
                }
                scrolled = true
                scrolledX = view.enclosingScrollView?.contentView.bounds.origin.x ?? 0
                return
            }
        }
    }

    final class Probe: NSView {
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            // A view that does not redraw keeps SwiftUI from laying out for it.
            wantsLayer = true
        }
    }
}

enum ReadingBlock {
    case line(String, String, Int)
    case code(String, String)
    case table([[String]])
    case rule

    static func parse(_ raw: String) -> [Self] {
        let lines = raw.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
        var result = [Self]()
        var i = 0
        while i < lines.count {
            let original = lines[i]
            var line = original.trimmingCharacters(in: .whitespaces)
            i += 1
            if line.isEmpty { continue }
            if line.hasPrefix("```") || line.hasPrefix("~~~") {
                let fence = String(line.prefix { $0 == line.first })
                let lang = line.dropFirst(fence.count).trimmingCharacters(in: .whitespaces)
                let start = i
                while i < lines.count && !lines[i].trimmingCharacters(in: .whitespaces).hasPrefix(fence) { i += 1 }
                result.append(.code(lang.isEmpty ? "代码" : lang, lines[start..<i].joined(separator: "\n")))
                i += 1
                continue
            }
            if let rows = ReadingTable.parse(lines, header: line, index: &i) {
                result.append(.table(rows))
                continue
            }
            if ["---", "***", "___"].contains(line) { result.append(.rule); continue }
            let depth = line.prefix { $0 == "#" }.count
            if (1...6).contains(depth), line.dropFirst(depth).first == " " {
                result.append(.line("", String(line.dropFirst(depth + 1)), depth))
                continue
            }
            var lead = ""
            if let match = line.range(of: #"^(?:[-*+] (?:\[[xX ]\] )?|\d+[.)] |>[ ]?)"#, options: .regularExpression) {
                lead = String(line[match]).trimmingCharacters(in: .whitespaces)
                line.removeSubrange(match)
                if lead.contains("[") { lead = lead.contains("[ ]") ? "☐" : "☑" }
                else if ["-","*","+"].contains(lead) { lead = "•" }
            }
            result.append(.line(lead, line, -min(6, original.prefix { $0 == " " }.count)))
        }
        return result
    }
}

// Scrolling tables have known column widths. Measure each cell at that
// width, independent of lazy-stack size proposals, and reuse the row height
// until SwiftUI changes the cells or their widths.
private struct FixedTableRow: Layout {
    let widths: [CGFloat]

    struct Cache {
        var widths = [CGFloat]()
        var size = CGSize.zero
    }

    func makeCache(subviews: Subviews) -> Cache { Cache() }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout Cache) -> CGSize {
        if cache.widths != widths {
            var height: CGFloat = 0
            for (cell, width) in zip(subviews, widths) {
                height = max(height, cell.sizeThatFits(ProposedViewSize(width: width, height: nil)).height)
            }
            cache.widths = widths
            cache.size = CGSize(width: widths.reduce(0, +) + CGFloat(max(0, widths.count - 1)) * 12,
                                height: height)
        }
        return cache.size
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout Cache) {
        var x = bounds.minX
        for (cell, width) in zip(subviews, widths) {
            cell.place(at: CGPoint(x: x, y: bounds.minY), anchor: .topLeading,
                       proposal: ProposedViewSize(width: width, height: nil))
            x += width + 12
        }
    }
}

struct ReadingText: View, Equatable {
    private let raw: String
    @Environment(\.colorScheme) private var scheme
    static func == (lhs: ReadingText, rhs: ReadingText) -> Bool { lhs.raw == rhs.raw }
    init(_ raw: String) { self.raw = raw }
    /// Table heads sit between body ink and muted: neutral in both themes, so a
    /// wide table reads as structure rather than as a wall of links.
    static func headingColor(_ scheme: ColorScheme) -> Color {
        scheme == .dark
            ? Color(red: 0.79, green: 0.83, blue: 0.88)
            : Color(red: 0.23, green: 0.28, blue: 0.36)
    }
    /// Set by the reader for a conversation held on this Mac; nil for any
    /// other device, whose paths stay plain copyable text.
    @Environment(\.localPathTable) private var localPathTable
    func inline(_ text: String) -> Text {
        guard text.contains(where: { "*_~[<\\`&".contains($0) }), text.utf8.count < 64000 else { return Text(verbatim: text) }
        let safe = text.replacingOccurrences(of: "![", with: "[")
        guard var rich = try? AttributedString(markdown: safe, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)) else { return Text(verbatim: text) }
        let original = rich
        for run in original.runs {
            if let link = run.link, !["https","http"].contains(link.scheme?.lowercased() ?? "") || link.host == nil {
                rich[run.range].link = nil
            }
            if run.inlinePresentationIntent?.contains(.code) == true {
                // A shade darker than the card, and a weight that separates the
                // glyph from surrounding prose, so a path or command to copy
                // reads as such at a glance in both themes.
                rich[run.range].font = Font.system(size: 13, weight: .medium, design: .monospaced)
                rich[run.range].foregroundColor = Self.codeColor(scheme)
                rich[run.range].backgroundColor = Self.codeBackground(scheme)
            }
        }
        return Text(rich)
    }
    /// Inline code sits on body text, not on a card, so it needs a tint that is
    /// clearly a step away from the canvas in light and dark alike.
    static func codeBackground(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? Color(red: 0.27, green: 0.31, blue: 0.38) : Color(red: 0.89, green: 0.92, blue: 0.97)
    }
    static func codeColor(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? Color(red: 0.87, green: 0.91, blue: 1.0) : Color(red: 0.16, green: 0.25, blue: 0.44)
    }
    /// Body is 15 pt. A level-two heading stands a full step above it, and the
    /// deeper levels step down so the hierarchy still reads in order.
    static func headingSize(_ depth: Int) -> CGFloat {
        switch depth {
        case 1: return 22
        case 2: return 20
        case 3: return 17
        case 4: return 16
        default: return 15
        }
    }
    func table(_ rows: [[String]], flexible: Bool) -> some View {
        // Measure each row at its final column widths, including inside a horizontal
        // ScrollView where an unconstrained Grid can report a single-line height.
        let widths = (rows.first ?? []).indices.map { c -> CGFloat in
            let length = rows.compactMap { row in
                row.indices.contains(c) ? row[c].split(separator: "\n").map(\.count).max() : nil
            }.max() ?? 0
            return min(300, max(76, CGFloat(length) * 14))
        }
        return VStack(alignment: .leading, spacing: 0) {
            ForEach(rows.indices, id: \.self) { r in
                Group {
                    if flexible {
                        HStack(alignment: .top, spacing: 12) {
                            ForEach(widths.indices, id: \.self) { c in
                                inline(ReadingTable.markdown(rows[r].indices.contains(c) ? rows[r][c] : ""))
                                    .frame(minWidth: widths[c], idealWidth: widths[c],
                                           maxWidth: .infinity, alignment: .topLeading)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                    } else {
                        FixedTableRow(widths: widths) {
                            ForEach(widths.indices, id: \.self) { c in
                                inline(ReadingTable.markdown(rows[r].indices.contains(c) ? rows[r][c] : ""))
                            }
                        }
                    }
                }
                // All cells in a row inherit the same typography and ink.
                .font(.system(size: 14, weight: r == 0 ? .semibold : .regular))
                .lineLimit(nil).lineSpacing(3)
                .foregroundStyle(r == 0 ? Self.headingColor(scheme) : WS.ink)
                .padding(.vertical, 8)
                if r + 1 < rows.count { Divider() }
            }
        }.padding(.horizontal, 10)
    }

    /// Column widths add up before layout. A table that fits in the narrowest
    /// window, or overflows even the widest, is laid out once; only the band
    /// in between needs ViewThatFits to measure both forms.
    private enum TableFit { case fits, scrolls, measure }

    private func tableFit(_ rows: [[String]]) -> TableFit {
        guard let first = rows.first else { return .fits }
        var total: CGFloat = 20
        for column in first.indices {
            let length = rows.compactMap { row in
                row.indices.contains(column) ? row[column].split(separator: "\n").map(\.count).max() : nil
            }.max() ?? 0
            total += min(300, max(76, CGFloat(length) * 14))
            if column > 0 { total += 12 }
        }
        // Narrowest reader is about 440 pt of content, widest about 712 pt.
        if total <= 430 { return .fits }
        if total > 720 { return .scrolls }
        return .measure
    }
    var body: some View {
        // The transcript has already separated the message off the main thread.
        content(raw).id(raw)
    }
    private func content(_ page: String) -> some View {
        let blocks = ReadingBlock.parse(page)
        return VStack(alignment: .leading, spacing: 8) {
            ForEach(blocks.indices, id: \.self) { index in
                switch blocks[index] {
                case .rule: Divider()
                case .code(let lang, let value): SourceBlock(language: lang, value: value)
                case .table(let rows):
                    Group {
                        switch tableFit(rows) {
                        case .fits:
                            table(rows, flexible: true)
                        case .scrolls:
                            ScrollView(.horizontal) { table(rows, flexible: false).padding(.bottom, 6) }
                                .fixedSize(horizontal: false, vertical: true)
                        case .measure:
                            ViewThatFits(in: .horizontal) {
                                table(rows, flexible: true)
                                ScrollView(.horizontal) { table(rows, flexible: false).padding(.bottom, 6) }
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                    }.background(WS.surface, in: RoundedRectangle(cornerRadius: 6))
                case .line(let lead, let value, let depth):
                    VStack(alignment: .leading, spacing: 6) {
                        HStack(alignment: .firstTextBaseline, spacing: 9) {
                            if !lead.isEmpty && lead != ">" { Text(lead).foregroundStyle(WS.blue) }
                            inline(value).lineSpacing(5).fixedSize(horizontal: false, vertical: true)
                                .foregroundStyle(lead == ">" ? WS.muted : WS.ink)
                        }.font(.system(size: Self.headingSize(depth), weight: depth > 0 ? .semibold : .regular))
                            .padding(.leading, lead == ">" ? 12 : 0)
                            .overlay(alignment: .leading) {
                                if lead == ">" { Capsule().fill(WS.blue.opacity(0.6)).frame(width: 3) }
                            }
                        // Paths in this paragraph become entries only when the
                        // table resolved them; the paragraph text is unchanged.
                        // The row does no scanning of its own: it asks the table
                        // which of the session's few resolved paths it contains.
                        if let table = localPathTable, !table.targets.isEmpty {
                            LocalPathLinks(targets: table.links(in: value))
                                .padding(.leading, lead == ">" ? 12 : 0)
                        }
                    }.padding(.top, depth > 0 && index > 0 ? 16 : 0).padding(.leading, CGFloat(max(0, -depth)) * 6)
                }
            }
        }.textSelection(.enabled).tint(WS.blue)
        .environment(\.openURL, OpenURLAction { url in
            guard ["https","http"].contains(url.scheme?.lowercased() ?? ""), url.host != nil else { return .discarded }
            return .systemAction
        })
    }
}

private struct LocalPathTableKey: EnvironmentKey {
    static let defaultValue: LocalPathTable? = nil
}

extension EnvironmentValues {
    /// Paths of the current conversation, when it was held on this Mac.
    var localPathTable: LocalPathTable? {
        get { self[LocalPathTableKey.self] }
        set { self[LocalPathTableKey.self] = newValue }
    }
}

/// Runs the check that precedes a file action off the main thread, then opens
/// the result only if nothing newer happened. Both file entries in the reader
/// go through here, so no button re-implements the guard: a tapped file is
/// checked in the background, a second tap of the same file while that is
/// running is merged into the first, a tap of another file or a session change
/// voids it, and a file that no longer checks out is never opened. The check
/// returns the URL it verified, so what opens is exactly what was checked.
/// It holds no published state: each row keeps its own checking or failure
/// state, so one file's check never re-lays out the whole transcript.
@MainActor final class FileActionRouter: ObservableObject {
    /// Why a file may not be opened, in words the reader can act on.
    struct Failure: Error, Equatable {
        let reason: String
        var evicted = false
    }
    /// What the background check hands back: the URL it verified, or why not.
    typealias Checked = @Sendable () -> Result<URL, Failure>
    enum State: Equatable { case idle, checking, failed(String) }

    private var generation = 0
    private var active: (key: String, state: @MainActor (State) -> Void)?
    private let queue = DispatchQueue(label: "reader.file-action", qos: .userInitiated)

    /// Voids every check in flight. Called when the session changes.
    func cancelAll() {
        generation += 1
        let previous = active
        active = nil
        previous?.state(.idle)
    }

    /// `check` runs on a background queue and returns the URL it verified or
    /// the reason the file may not be opened. `state` and `open` run on the
    /// main actor. Superseding a tap immediately resets its row to idle. Returns false when this key is already being checked,
    /// so a double tap does nothing.
    @discardableResult
    func run(_ key: String, check: @escaping @Sendable () -> Result<URL, Failure>,
             state: @escaping @MainActor (State) -> Void,
             failure: @escaping @MainActor (Failure) -> Void = { _ in },
             open: @escaping @MainActor (URL) -> Void) -> Bool {
        guard active?.key != key else { return false }
        cancelAll()
        let ticket = generation
        active = (key, state)
        state(.checking)
        queue.async { [weak self] in
            let result = check()
            Task { @MainActor [weak self] in
                guard let self, self.generation == ticket else { return }
                self.active = nil
                switch result {
                case .success(let url):
                    state(.idle)
                    open(url)
                case .failure(let error):
                    failure(error)
                    state(.failed(error.reason))
                }
            }
        }
        return true
    }
}

/// A file path that appears in the text of a conversation held on this Mac.
/// Resolved once in the background, so a row's body never touches the disk;
/// the resolved target is checked again when the reader taps it.
struct LocalPathTarget: Equatable, Identifiable {
    enum Kind: Equatable { case file, directory }
    /// The exact text shown in the conversation.
    let text: String
    let url: URL
    let kind: Kind
    var id: String { text }
}

enum LocalPathResolver {
    /// Extensions that would run code or open an app bundle when revealed is
    /// not enough and something else launches them. Never offered as a target.
    private static let refusedExtensions: Set<String> = [
        "app", "command", "tool", "sh", "bash", "zsh", "fish", "csh", "tcsh", "ksh",
        "py", "rb", "pl", "php", "scpt", "applescript", "action", "workflow",
        "pkg", "mpkg", "dmg", "iso", "jar", "class", "exe", "msi", "bat", "cmd", "com", "vbs", "ps1",
        "dylib", "bundle", "plugin", "prefpane", "saver", "wdgt", "osax", "crx", "xip",
    ]

    /// Characters that end a path: sentence punctuation, closing brackets and
    /// quotes. A path never contains them.
    private static let stops: Set<Character> = ["，", "。", "；", ",", ";", "!", "?", ")", "]", "}", ">", "》", "»", "”", "’", "\"", "'", "`", "|"]
    /// Characters that may not start a path: a word, a URL scheme, a Markdown
    /// link target, or another path.
    private static func canStart(_ text: Substring) -> Bool {
        guard let previous = text.last else { return true }
        return !(previous.isLetter || previous.isNumber || "~./-(".contains(previous))
    }

    /// Absolute paths written in prose: a leading `/Users/<name>/` or `~/`.
    /// Only that. Relative paths, `file://` and http(s) URLs, Markdown link
    /// targets and editor positions with a trailing `:line` are left as text,
    /// because the working directory the conversation assumed is not known and
    /// a guess could open the wrong thing. Redacted placeholders are skipped too.
    /// A path may contain spaces, since Chinese and English names often do; it
    /// is then read up to the next stop character and trimmed back, token by
    /// token, to the last token that still looks like part of a name.
    static func candidates(in text: String) -> [String] {
        guard text.contains("/"), text.count < 200_000 else { return [] }
        var result = [String]()
        var seen = Set<String>()
        var index = text.startIndex
        while index < text.endIndex {
            // The start of a path: "/Users/<name>/" or "~/".
            guard text[index] == "/" || text[index] == "~" else {
                index = text.index(after: index); continue
            }
            let rest = text[index...]
            let isUsers = rest.hasPrefix("/Users/")
            guard isUsers || rest.hasPrefix("~/"), canStart(text[..<index]) else {
                index = text.index(after: index); continue
            }
            // Read to the first stop character, or to where another path
            // starts ("~/a.txt 和 ~/b.txt" is two paths, not one).
            var cursor = index
            while cursor < text.endIndex, !stops.contains(text[cursor]) {
                if cursor > index, text[cursor] == " ",
                   text[cursor...].dropFirst().hasPrefix("~/") || text[cursor...].dropFirst().hasPrefix("/Users/") { break }
                cursor = text.index(after: cursor)
            }
            let raw = String(text[index..<cursor])
            var tokens = raw.split(separator: " ", omittingEmptySubsequences: false).map(String.init)
            // Trailing words that are not a name are trimmed: a name token has a
            // file extension. Trimming stops at the first token with one, so
            // "~/a.txt 与 ~/b.txt" keeps "~/a.txt" and drops "与". A path with
            // spaces and no token with an extension is left as text, unless it
            // is a folder written with a trailing slash.
            while tokens.count > 1, !(tokens[tokens.count - 1].contains(".") && !tokens[tokens.count - 1].hasPrefix(".")) {
                if let slash = raw.lastIndex(of: "/"), slash > raw.index(after: raw.startIndex),
                   raw[raw.index(after: slash)...].contains(".") == false {
                    tokens = [String(raw[...slash])]
                    break
                }
                tokens.removeLast()
            }
            var path = tokens.joined(separator: " ")
            let hasExtension = path.contains(".") || path.hasSuffix("/")
            guard hasExtension else { index = cursor; continue }
            while let last = path.last, ".,;:!?".contains(last), path.count > 1 { path.removeLast() }
            if path.hasSuffix("/"), path.count > 1 { path.removeLast() }
            index = cursor
            // An editor position such as ":120" or ":120:8" is not a file name
            // the reader can reveal; leave the whole thing as text.
            if let colon = path.lastIndex(of: ":"), path[path.index(after: colon)...].allSatisfy({ $0.isNumber || $0 == ":" }) { continue }
            // A redacted or elided name is not a path anyone can open.
            guard !path.contains("["), !path.contains("]"), !path.contains("…"), !path.contains("***"), path.count > 1 else { continue }
            guard seen.insert(path).inserted else { continue }
            result.append(path)
        }
        return result
    }

    /// Why a path is not offered, or the target it resolves to. Runs off the
    /// main thread. Everything is resolved to a real, readable file or folder
    /// inside this Mac's home; a link that points elsewhere, an executable
    /// package or script, and a path with `..` are all refused.
    static func resolve(_ text: String, home: URL) -> Result<LocalPathTarget, FileActionRouter.Failure> {
        if text.split(separator: "/", omittingEmptySubsequences: false).contains("..") { return .failure(FileActionRouter.Failure(reason: "路径含 ..，不解析")) }
        let expanded = text.hasPrefix("~") ? home.path + text.dropFirst(1) : text
        guard expanded.hasPrefix("/") else { return .failure(FileActionRouter.Failure(reason: "不是绝对路径")) }
        var url = URL(fileURLWithPath: expanded).standardizedFileURL
        // Resolve symlinks first, then check the real location is inside home:
        // a link inside home that points outside must not become a target.
        url = url.resolvingSymlinksInPath().standardizedFileURL
        let homePath = home.resolvingSymlinksInPath().standardizedFileURL.path
        guard url.path == homePath || url.path.hasPrefix(homePath + "/") else { return .failure(FileActionRouter.Failure(reason: "不在本机个人文件夹内")) }
        let ext = url.pathExtension.lowercased()
        if refusedExtensions.contains(ext) { return .failure(FileActionRouter.Failure(reason: "脚本或可执行包，不打开")) }
        let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey, .isReadableKey])
        guard let values, values.isSymbolicLink != true else { return .failure(FileActionRouter.Failure(reason: "不是普通文件或文件夹")) }
        if values.isDirectory == true {
            guard values.isReadable == true else { return .failure(FileActionRouter.Failure(reason: "文件夹不可读")) }
            return .success(LocalPathTarget(text: text, url: url, kind: .directory))
        }
        guard values.isRegularFile == true, values.isReadable == true else { return .failure(FileActionRouter.Failure(reason: "不是普通文件或不可读")) }
        // An extension alone does not make a file safe to single out: a binary
        // or script with no extension and the execute bit is refused too. Only
        // the permission bits are read here, never the file's bytes.
        if Self.isExecutable(url) { return .failure(FileActionRouter.Failure(reason: "可执行文件，不打开")) }
        return .success(LocalPathTarget(text: text, url: url, kind: .file))
    }

    /// True when any execute bit is set on the file. Read from the stat
    /// structure, so nothing is opened.
    private static func isExecutable(_ url: URL) -> Bool {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let mode = attrs[.posixPermissions] as? NSNumber else { return false }
        return mode.intValue & 0o111 != 0
    }

    /// The check made again when the reader taps: the file must still be the
    /// same kind of thing at the same place, after links are resolved.
    static func recheck(_ target: LocalPathTarget, home: URL) -> Result<URL, FileActionRouter.Failure> {
        switch resolve(target.text, home: home) {
        case .success(let now) where now.url == target.url && now.kind == target.kind: return .success(now.url)
        case .success: return .failure(FileActionRouter.Failure(reason: "文件已变化，未打开"))
        case .failure(let reason): return .failure(reason)
        }
    }
}

/// The local paths of one session, resolved once in the background. Rows read
/// it; nothing in a row's body touches the disk. A new session gets a new
/// table, so a result that arrives late for the previous session is dropped.
/// It publishes only when the table itself gains entries, which happens once
/// per session, never while scrolling or checking a file.
@MainActor final class LocalPathTable: ObservableObject {
    /// Keyed by the exact text in the conversation.
    @Published private(set) var targets = [String: LocalPathTarget]()
    /// Paths that were recognised but refused or not found; kept so they are
    /// not resolved again on every redraw.
    private var refused = Set<String>()
    private var generation = 0
    private let queue = DispatchQueue(label: "reader.local-paths", qos: .utility)

    func cancel() {
        generation += 1
    }

    /// The resolved paths that appear in this paragraph, in the order they are
    /// kept. Called from a row's body, so it only searches the few paths this
    /// session has; it never scans the paragraph for new ones.
    func links(in paragraph: String) -> [LocalPathTarget] {
        guard !targets.isEmpty else { return [] }
        return targets.values.filter { paragraph.contains($0.text) }.sorted { $0.text < $1.text }
    }

    /// Resolves the paths of the given texts once. Each text is asked only for
    /// paths it actually contains; an illegal path never hides the paragraph.
    /// Runs the scanner off the main thread.
    func resolve(_ texts: [String], home: URL) {
        // Only texts that can hold a path are scanned at all, and the scan
        // itself runs on the background queue, never in a row's body.
        let candidates = texts.filter { $0.contains("/") }
        guard !candidates.isEmpty else { return }
        let known = targets.keys
        let already = refused
        generation += 1
        let ticket = generation
        queue.async { [weak self] in
            var found = [String: LocalPathTarget]()
            var scanned = Set<String>()
            for text in candidates {
                for path in LocalPathResolver.candidates(in: text) where !known.contains(path) && !already.contains(path) {
                    scanned.insert(path)
                    if case .success(let target) = LocalPathResolver.resolve(path, home: home) { found[path] = target }
                }
            }
            Task { @MainActor [weak self] in
                guard let self, self.generation == ticket, !Task.isCancelled else { return }
                self.refused.formUnion(scanned)
                guard !found.isEmpty else { return }
                self.targets.merge(found) { _, new in new }
            }
        }
    }
}

/// The entry points for local paths found in one paragraph. Shown under the
/// paragraph so the text itself stays byte for byte what the conversation
/// said; each path is a short line, truncated when narrow, with the full path
/// on hover. Tapping reveals the file in Finder or opens the folder; nothing
/// is executed. The check runs again on tap through the shared router, and
/// only this line shows the checking or failure state.
struct LocalPathLinks: View {
    let targets: [LocalPathTarget]

    var body: some View {
        if !targets.isEmpty {
            VStack(alignment: .leading, spacing: 4) {
                ForEach(targets) { target in
                    LocalPathLink(target: target)
                }
            }
        }
    }
}

private struct LocalPathLink: View {
    let target: LocalPathTarget
    @EnvironmentObject var files: FileActionRouter
    @State private var state: FileActionRouter.State = .idle

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: target.kind == .directory ? "folder" : "doc").foregroundStyle(WS.blue)
            Text(verbatim: target.text).font(.system(size: 12)).lineLimit(1).truncationMode(.middle)
                .foregroundStyle(WS.muted).help(target.text).textSelection(.enabled)
            Spacer(minLength: 0)
            switch state {
            case .checking:
                ProgressView().controlSize(.small).scaleEffect(0.7).help("正在确认文件")
            case .failed(let reason):
                Text(reason).font(.system(size: 11)).foregroundStyle(WS.muted).lineLimit(1).help(reason)
                Button("重试") { open() }.buttonStyle(.link).fixedSize()
            case .idle:
                Button(target.kind == .directory ? "打开文件夹" : "在 Finder 中显示") { open() }
                    .buttonStyle(.link).fixedSize()
                    .help(target.kind == .directory ? "在 Finder 中打开文件夹" : "在 Finder 中选中文件，不执行")
                    .accessibilityLabel(target.kind == .directory ? "打开文件夹 \(target.text)" : "在 Finder 中显示 \(target.text)")
            }
        }
        .onAppear { state = .idle }
    }

    private func open() {
        let home = FileManager.default.homeDirectoryForCurrentUser
        files.run(target.text, check: {
            // Pure file-system check: runs on the router's background queue.
            LocalPathResolver.recheck(target, home: home)
        }, state: { state = $0 }, open: { url in
            // Reveal in Finder only: a file is selected, a folder is opened
            // with itself selected. Nothing is executed.
            NSWorkspace.shared.activateFileViewerSelecting([url])
        })
    }
}

// The transcript lays out Markdown fragments as siblings. A code block
// keeps one horizontal scroll view, with smaller text runs inside.
struct ReaderPages<Content: View>: View {
    enum Split {
        /// Markdown source: a chunk never cuts a block, so no remainder of a
        /// table or fence ever renders as literal pipe or backtick text.
        case markdown
        /// Plain text with no block structure: any line is a safe boundary.
        case lines
    }

    let raw: String
    @ViewBuilder let content: (String) -> Content
    private let points: [String.Index]

    /// The page that holds this range, when a search hit is in the text: that page reports
    /// its own frame (in the transcript's coordinates) through `ReadingHit`, so the hit's
    /// vertical place is the laid-out page's and not an estimate from a line count.
    private let anchorPage: Int?
    /// The anchor's line inside its page, and the lines that page draws.
    private let anchorLine: Int
    private let anchorLines: Int

    init(raw: String, split: Split = .markdown, anchorInRange: Range<String.Index>? = nil, @ViewBuilder content: @escaping (String) -> Content) {
        self.raw = raw
        self.content = content
        self.points = Self.boundaries(raw, split: split)
        var page: Int?, line = 0, lines = 1
        if let anchorInRange, let lower = points.lastIndex(where: { $0 <= anchorInRange.lowerBound }), lower + 1 < points.count {
            page = lower
            let text = raw[points[lower]..<points[lower + 1]]
            line = text[..<anchorInRange.lowerBound].filter { $0 == "\n" }.count
            lines = Self.drawnLines(text)
        }
        self.anchorPage = page
        self.anchorLine = line
        self.anchorLines = lines
    }

    /// The lines a page of plain text draws: one per newline, less the one a trailing
    /// newline would add, which draws nothing after it.
    static func drawnLines(_ text: Substring) -> Int {
        var lines = 1
        for character in text where character == "\n" { lines += 1 }
        if text.last == "\n" { lines -= 1 }
        return max(1, lines)
    }

    /// Split on complete lines, never inside a fence or a series of
    /// table rows. Dense lists need not have blank separators.
    static func end(_ text: String, from start: String.Index) -> String.Index {
        var cursor = start, lines = 0, characters = 0
        var fence: Substring?
        var lineStart = start
        var pipeLines = 0
        while cursor < text.endIndex {
            let isBreak = text[cursor].isNewline
            text.formIndex(after: &cursor)
            characters += 1
            guard isBreak else { continue }
            let trimmed = text[lineStart..<cursor].trimmingCharacters(in: .whitespacesAndNewlines)
            lineStart = cursor
            lines += 1
            if fence == nil, trimmed.hasPrefix("```") || trimmed.hasPrefix("~~~") {
                fence = trimmed.prefix { $0 == trimmed.first }
            } else if let open = fence, trimmed.hasPrefix(open) {
                fence = nil
            }
            guard fence == nil else { continue }
            if trimmed.contains("|") {
                pipeLines += 1
                continue
            }
            // A table can contain many independently selectable cells.
            // Don't instantiate several tables in the same visible row.
            if lines >= 32 || characters >= 2048 || (pipeLines >= 2 && trimmed.isEmpty) {
                while cursor < text.endIndex, text[cursor].isNewline {
                    text.formIndex(after: &cursor)
                }
                return cursor
            }
        }
        return cursor
    }

    /// Boundaries for the whole source. One pass over the text, no parsing.
    static func boundaries(_ text: String, split: Split = .markdown) -> [String.Index] {
        var points = [text.startIndex]
        var cursor = text.startIndex
        while cursor < text.endIndex {
            cursor = split == .lines ? plainEnd(text, from: cursor) : end(text, from: cursor)
            points.append(cursor)
        }
        return points
    }

    /// Plain text has no block structure, so a chunk is about 2048 characters
    /// ending at the next line end. A single line longer than that becomes one
    /// chunk, which still advances and so cannot loop.
    static func plainEnd(_ text: String, from start: String.Index) -> String.Index {
        var cursor = start
        var count = 0
        while cursor < text.endIndex {
            let isBreak = text[cursor].isNewline
            text.formIndex(after: &cursor)
            if isBreak, count >= 2048 { break }
            count += 1
        }
        return cursor
    }

    var body: some View {
        // The outer transcript virtualizes message fragments. Use exact
        // local sizes here, including inside horizontal code scroll views.
        VStack(alignment: .leading, spacing: 6) {
            ForEach(points.indices.dropLast(), id: \.self) { index in
                content(String(raw[points[index]..<points[index + 1]]))
                    .background {
                        if index == anchorPage {
                            GeometryReader { geometry in
                                Color.clear.preference(key: ReadingHit.self,
                                                       value: ReadingHit(frame: geometry.frame(in: .named("conversation")), width: 0,
                                                                         line: anchorLine, lines: anchorLines))
                            }
                        }
                    }
            }
        }
    }
}
