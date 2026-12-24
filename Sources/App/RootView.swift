import SwiftUI
import SyncCore

extension AgentKind {
    var isDoubaoTask: Bool { self == .doubao || self == .doubaoWork }
    static let taskNote = "仅同步本地任务，未标时间的回复按提问时间归组"
    var symbol: String { self == .codex ? "terminal.fill" : "bubble.left.and.bubble.right.fill" }
    var tint: Color { self == .codex ? WS.ink : WS.blue }
}

struct RootView: View {
    @EnvironmentObject var model: AppModel
    var body: some View {
        Group {
            if model.choosing { Welcome() } else { LibraryView() }
        }
        .background(WS.canvas)
        .ignoresSafeArea(.container, edges: .top)
        .tint(WS.blue)
        .sheet(isPresented: $model.preferences, onDismiss: { model.cancelAppearance() }) { PreferencesView().tint(WS.blue) }
        .sheet(isPresented: $model.memoryPresented) { MemorySheet(access: model.memory) }
    }
}

private struct LibraryButton: ButtonStyle {
    var selected = false
    var hover = WS.surface
    func makeBody(configuration: Configuration) -> some View {
        Plate(content: configuration.label, active: selected, pressed: configuration.isPressed, hover: hover)
    }
    private struct Plate: View {
        let content: ButtonStyleConfiguration.Label
        let active: Bool
        let pressed: Bool
        let hover: Color
        @State private var inside = false
        var body: some View {
            content.contentShape(Rectangle())
                .background(pressed ? WS.blue.opacity(0.2) : active ? WS.selection : inside ? hover : Color.clear,
                            in: RoundedRectangle(cornerRadius: 8))
                .onHover { inside = $0 }
        }
    }
}

struct LibraryView: View {
    @EnvironmentObject var model: AppModel
    @State private var widths = LibrarySplit.load()
    @State var status = false
    @FocusState private var finding: Bool
    @FocusState private var archiveFocused: Bool
    @State private var listFocus = UUID()
    // Reading preference only: toggling it re-renders the list and never touches scanning or the index.
    @AppStorage(SessionPreviewVisibility.key) private var showPreview = false
    private var filtered: Bool { model.days != 0 || !model.project.isEmpty }
    private var warning: Bool { model.offline || model.cloudReport?.errors.isEmpty == false || model.progress.phase == .failed || !model.hint.isEmpty || !model.progress.failedSessions.isEmpty }
    private var state: String {
        if model.offline { return "资料库离线" }
        if model.busy { return model.progress.phase == .paused ? "归档已暂停" : "正在归档" }
        if model.progress.phase == .failed { return "归档失败" }
        if warning { return "需要处理" }
        if model.progress.phase == .cancelled { return "归档已停止" }
        if model.checkingCloud { return "正在检查" }
        if !model.indexed { return "更新索引中" }
        if let report = model.cloudReport {
            if report.pendingDownloads > 0 { return "待下载 " + String(report.pendingDownloads) }
            if report.pendingUploads > 0 { return "待上传 " + String(report.pendingUploads) }
        }
        if model.browseOnly { return "仅浏览" }
        return model.progress.finishedAt == nil ? "同步与归档" : "归档已结束"
    }

    var body: some View {
        GeometryReader { size in
            let layout = widths.layout(size.size.width, hidden: model.sidebarHidden)
            HStack(spacing: 0) {
                if !model.sidebarHidden {
                    sidebar(width: layout.devices).frame(width: layout.devices).background(WS.sidebar)
                    WS.line.frame(width: 1)
                }
                VStack(spacing: 0) {
                    header
                    results
                }.frame(width: layout.sessions)
                WS.line.frame(width: 1)
                DetailView().frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .overlay(alignment: .leading) {
                if !layout.hidden {
                    ColumnHandle(edge: .left, layout: layout, widths: $widths)
                        .frame(width: 11).offset(x: layout.devices - 5)
                }
            }
            .overlay(alignment: .leading) {
                ColumnHandle(edge: .right, layout: layout, widths: $widths)
                    .frame(width: 11).offset(x: layout.devices + layout.sessions + (layout.hidden ? 0 : 1) - 5)
            }
        }
        .overlayPreferenceValue(ArchiveAnchor.self) { anchor in
            if status, let anchor {
                GeometryReader { proxy in
                    let position = ArchivePlacement(button: proxy[anchor])
                    ZStack(alignment: .bottomLeading) {
                        Color.clear.contentShape(Rectangle()).onTapGesture { status = false }
                        ArchivePanel(dismiss: { status = false })
                            .clipShape(RoundedRectangle(cornerRadius: 11))
                            .padding(.bottom, ArchivePlacement.tip)
                            .background {
                                let bubble = ArchiveBubble(x: position.arrowX)
                                bubble.fill(WS.canvas)
                                    .overlay(bubble.stroke(Color.primary.opacity(0.19), lineWidth: 0.7))
                                    .shadow(color: .black.opacity(0.22), radius: 13, y: 4)
                            }
                            .padding(.leading, ArchivePlacement.inset)
                            .padding(.bottom, proxy.size.height - position.tipY)
                    }
                    .focusable()
                    .focused($archiveFocused)
                    .onAppear { archiveFocused = true }
                    .onExitCommand { status = false }
                    .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)) { _ in status = false }
                }
            }
        }
        .onChange(of: model.sidebarHidden) { if $0 { status = false } }
        .onChange(of: model.preferences) { if $0 { status = false } }
        .onChange(of: model.memoryPresented) { if $0 { status = false } }
        .foregroundStyle(WS.ink)
        .onChange(of: model.focusSearch) { _ in finding = true }
        .onChange(of: model.keyword) { _ in model.search() }
        .onChange(of: warning) { if $0 { model.sidebarHidden = false } }
    }

    private func sidebar(width: CGFloat) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 36, height: 36)
                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                Text(productName).font(.system(size: 16, weight: .semibold)).lineLimit(1)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, width < 200 ? 12 : 16)
            // Only the leading column needs clearance below the native window buttons.
            .padding(.top, 24).frame(height: 88)
            ScrollView {
                VStack(alignment: .leading, spacing: 4) {
                    source("", "全部会话", "tray.full", model.summaries.count)
                    ForEach([true,false], id: \.self) { local in
                        let devices = model.devices.filter { ($0.id == model.device.id) == local }
                        if !devices.isEmpty {
                            Text(local ? "本机" : "其他设备").font(.system(size: 12, weight: .medium))
                                .foregroundStyle(WS.muted).padding(.leading, 12).padding(.top, 20)
                            ForEach(devices) { device in
                                let duplicate = model.devices.filter { $0.name == device.name }.count > 1
                                source(device.id, duplicate ? device.name + " · " + device.id.suffix(5) : device.name,
                                       "desktopcomputer", model.counts[device.id, default: 0])
                                ForEach(model.archivedAgents(on: device.id), id: \.self) { agent in
                                    let key = device.id + agent.rawValue
                                    source(key, agent.displayName, agent.symbol, model.counts[key, default: 0], agent: agent)
                                }
                            }
                        }
                    }
                }.padding(.horizontal, 12)
            }
            Button { model.memoryPresented = true } label: {
                Label("AI 记忆互通", systemImage: "point.3.connected.trianglepath.dotted")
                    .foregroundStyle(WS.blue).padding(.horizontal, 10).frame(maxWidth: .infinity, minHeight: 36, alignment: .leading)
            }.buttonStyle(LibraryButton(hover: WS.line)).disabled(model.handoff).padding(.horizontal, 12).padding(.vertical, 6)
            WS.line.frame(height: 1).padding(.horizontal, 20)
            HStack(spacing: 4) {
                Button { status.toggle() } label: {
                    HStack(spacing: 8) {
                        Image(systemName: warning ? "exclamationmark.triangle" : "arrow.triangle.2.circlepath")
                            .foregroundStyle(warning ? Color.orange : WS.blue)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(state).font(.system(size: 13))
                            Text(model.lastCheck.map { "检查 " + $0.formatted(date: .omitted, time: .shortened) } ?? "尚未检查")
                                .font(.system(size: 12)).foregroundStyle(WS.muted).lineLimit(1)
                        }
                        Spacer(minLength: 0)
                        Image(systemName: "chevron.up").font(.caption).foregroundStyle(WS.muted)
                    }.padding(.horizontal, 8).frame(minHeight: 44).contentShape(Rectangle())
                }.anchorPreference(key: ArchiveAnchor.self, value: .bounds) { $0 }
                    .help("查看同步状态、手动同步和诊断")
                Button { model.preferences = true } label: {
                    Image(systemName: "gearshape").frame(width: 36, height: 44).contentShape(Rectangle())
                }.help("设置 ⌘,").accessibilityLabel("设置")
            }.buttonStyle(LibraryButton(hover: WS.line)).padding(12)
        }
    }

    private func source(_ id: String, _ title: String, _ symbol: String, _ total: Int, agent: AgentKind? = nil) -> some View {
        let child = agent != nil
        let active = id == model.filter
        let compact = total >= 10000
        return Button { if !active { model.changeFilter(id) } } label: {
            HStack(spacing: child || compact ? 4 : 8) {
                if let agent { AgentIcon(agent: agent) } else { Image(systemName: symbol).frame(width: 18) }
                Text(title).lineLimit(1).minimumScaleFactor(child ? 0.88 : 0.85).truncationMode(.middle)
                Spacer(minLength: 0)
                Text(String(total)).font(.system(size: 12)).monospacedDigit().fixedSize()
                    .foregroundStyle(active ? WS.blue : WS.muted)
            }.font(.system(size: child ? 13 : 14, weight: active || !child ? .semibold : .regular))
                .foregroundStyle(active ? WS.blue : child ? WS.muted : WS.ink)
                .padding(.leading, child ? 18 : (compact ? 6 : 12)).padding(.trailing, child || compact ? 4 : 12).frame(height: child ? 32 : 36)
        }.buttonStyle(LibraryButton(selected: active, hover: WS.line)).help(title)
            .accessibilityAddTraits(active ? .isSelected : [])
    }

    private func reset() {
        model.days = 0
        model.project = ""
        model.keyword = ""
    }

    private var header: some View {
        VStack(spacing: 12) {
            HStack(spacing: 8) {
                Button { model.sidebarHidden.toggle() } label: {
                    Image(systemName: "sidebar.left").font(.system(size: 16)).foregroundStyle(warning ? Color.orange : WS.muted)
                }.buttonStyle(.plain)
                    .help(model.sidebarHidden ? "显示侧栏" : "收起侧栏")
                Text(model.keyword.isEmpty ? "会话" : "搜索结果").font(.system(size: 19, weight: .semibold))
                Text(String(model.groups.reduce(0) { $0 + $1.1.count })).foregroundStyle(WS.muted).monospacedDigit()
                Spacer()
                Menu {
                    Picker("项目", selection: $model.project) {
                        Text("所有项目").tag("")
                        ForEach(model.projects, id: \.self) { Text($0).tag($0) }
                    }
                    Picker("消息日期", selection: $model.days) {
                        Text("不限日期").tag(0)
                        ForEach([7,30,90], id: \.self) { day in Text("近 \(day) 天").tag(day) }
                    }
                } label: {
                    Image(systemName: filtered ? "line.3.horizontal.decrease.circle.fill" : "line.3.horizontal.decrease.circle")
                        .font(.system(size: 18)).foregroundStyle(filtered ? WS.blue : WS.muted)
                }.menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().help("按项目和日期筛选")
            }
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass").foregroundStyle(WS.muted)
                TextField("搜索标题、正文或文件名", text: $model.keyword)
                    .textFieldStyle(.plain).focused($finding)
                    .onExitCommand { if model.keyword.isEmpty { finding = false } else { model.keyword = "" } }
                    .onSubmit { if let first = model.groups.first?.1.first { model.select(first); finding = false; listFocus = UUID() } }
                if model.keyword.isEmpty {
                    Button("⌘F") { finding = true }.foregroundStyle(WS.muted)
                } else {
                    Button { model.keyword = ""; finding = true } label: { Image(systemName: "xmark.circle.fill") }.help("清除搜索")
                }
            }.buttonStyle(.plain).padding(.horizontal, 10).frame(height: 34)
                .background(WS.surface, in: RoundedRectangle(cornerRadius: 8))
                .overlay(RoundedRectangle(cornerRadius: 8).stroke(finding ? WS.blue : .clear))
            if filtered {
                Button {
                    model.days = 0
                    model.project = ""
                } label: {
                    HStack {
                        Text([model.project, model.days > 0 ? "近 \(model.days) 天" : ""].filter { !$0.isEmpty }.joined(separator: " · "))
                            .lineLimit(1).truncationMode(.middle)
                        Spacer()
                        Image(systemName: "xmark")
                    }.foregroundStyle(WS.blue)
                }.buttonStyle(.plain).help("清除筛选")
            }
            if model.searching || !model.indexed || model.titleOnly || model.hits.count >= 1000 {
                Text(model.searching ? "正在搜索…" : !model.indexed ? "后台更新索引中" : model.titleOnly ? "索引不可用，仅搜索标题" : "正文仅显示前 1,000 条命中")
                    .font(.system(size: 12)).foregroundStyle(WS.muted)
            }
        }.padding(.horizontal, 20).padding(.top, model.sidebarHidden ? 36 : 20).padding(.bottom, 8)
    }

    @ViewBuilder private var results: some View {
        let groups = model.groups
        if groups.isEmpty {
            emptyState
        } else {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        ForEach(groups, id: \.0) { group in
                            Text(group.0).font(.system(size: 12, weight: .medium)).foregroundStyle(WS.muted)
                                .padding(.leading, 12).padding(.top, 12).padding(.bottom, 4)
                            ForEach(group.1) { row in
                                let active = row.id == model.selected?.id
                                Button { model.select(row); listFocus = UUID() } label: {
                                    SessionCell(row: row, snippet: model.byFolder[row.id]?.snippet, keyword: model.keyword,
                                                active: active, showSummary: showPreview, showDevice: model.filter.isEmpty)
                                }.buttonStyle(LibraryButton(selected: active)).accessibilityAddTraits(active ? .isSelected : [])
                                    .id(row.id)
                            }
                        }
                    }.padding(.horizontal, 8).padding(.bottom, 16)
                }
                .background(SessionKeys(request: listFocus, move: model.stepSelection))
                .onAppear { if let id = model.selected?.id { proxy.scrollTo(id) } }
                .onChange(of: model.selected?.id) { id in if let id { proxy.scrollTo(id) } }
                .onChange(of: model.filter) { _ in
                    if let id = model.selected?.id ?? groups.first?.1.first?.id { proxy.scrollTo(id, anchor: .center) }
                }
            }
        }
    }

    private var emptyState: some View {
        EmptyStateView(state: EmptyState.resolve(model, filtered: filtered), model: model, reset: reset)
    }
}

// One empty state per real situation, each with the single next step that is actually available.
// A brand-new library, a Mac that only browses and a failed search used to share one bare tray icon.
enum EmptyState: Equatable {
    case loading, searching, noMatch, libraryEmpty, browseOnly, offline

    @MainActor
    static func resolve(_ model: AppModel, filtered: Bool) -> Self {
        if !model.indexed { return .loading }
        if model.searching { return .searching }
        if filtered || !model.keyword.isEmpty { return .noMatch }
        if model.offline { return .offline }
        // An empty library reads differently depending on whether this Mac adds to it. With rows present
        // but none visible, the sidebar filter is the reason, which is the same story as a failed search.
        if model.summaries.isEmpty { return model.canArchive ? .libraryEmpty : .browseOnly }
        return .noMatch
    }

    var title: String {
        switch self {
        case .loading: return "正在读取资料库…"
        case .searching: return "正在搜索…"
        case .noMatch: return "没有匹配的会话"
        case .libraryEmpty: return "资料库里还没有对话"
        case .browseOnly: return "资料库里还没有对话"
        case .offline: return "资料库暂时连不上"
        }
    }

    var symbol: String {
        switch self {
        case .loading, .searching: return "arrow.triangle.2.circlepath"
        case .noMatch: return "magnifyingglass"
        case .offline: return "icloud.slash"
        case .libraryEmpty, .browseOnly: return "bubble.left.and.bubble.right"
        }
    }

    @MainActor
    func message(_ model: AppModel) -> String {
        switch self {
        case .loading: return "第一次打开需要稍等片刻。"
        case .searching: return "正在搜索标题、正文和文件名。"
        case .noMatch: return "换个关键词，或清除筛选再看。"
        case .libraryEmpty:
            return model.settings.autoScanOnLaunch
                ? "这台 Mac 已开始自动归档，之后的对话会出现在这里。"
                : "这台 Mac 目前是手动归档，只有你点下面的立即归档时，对话才会出现在这里。"
        case .browseOnly:
            return "这台 Mac 目前只查看资料库。其他 Mac 归档的对话同步过来后会出现在这里，也可以改为由这台 Mac 归档。"
        case .offline: return "请确认资料库文件夹可以访问，或 iCloud 已完成同步。"
        }
    }
}

private struct EmptyStateView: View {
    let state: EmptyState
    let model: AppModel
    let reset: () -> Void

    // Only calls that already exist, and none of them archives without the user's standing consent:
    // syncNow() stops at a library check when unauthorized, and scanAction() routes an unauthorized
    // Mac to the preview-and-confirm flow instead of importing.
    private var action: (title: String, run: () -> Void)? {
        switch state {
        case .loading, .searching: return nil
        case .noMatch: return (title: "清除搜索和筛选", run: reset)
        case .offline: return (title: "重新连接", run: model.syncNow)
        // Manual mode has no automatic way forward, so the same one-off button the popover offers belongs here.
        case .libraryEmpty:
            guard !model.settings.autoScanOnLaunch, !model.busy, !model.offline else { return nil }
            return (title: "立即归档", run: model.scanAction)
        // Routes to preview-and-confirm; it never starts archiving on its own.
        case .browseOnly:
            guard !model.busy else { return nil }
            return (title: "由这台 Mac 归档…", run: model.scanAction)
        }
    }

    var body: some View {
        VStack(spacing: 10) {
            Image(systemName: state.symbol).font(.system(size: 28)).padding(.bottom, 2).accessibilityHidden(true)
            Text(state.title).font(.system(size: 15, weight: .medium)).foregroundStyle(WS.ink)
            Text(state.message(model)).font(.system(size: 13)).multilineTextAlignment(.center).frame(maxWidth: 300)
            if let action {
                Button(action.title, action: action.run).buttonStyle(.bordered).controlSize(.large).padding(.top, 6)
            }
        }.foregroundStyle(WS.muted).frame(maxWidth: .infinity, maxHeight: .infinity).padding(20)
    }
}

struct SessionKeys: NSViewRepresentable {
    let request: UUID
    let move: (Int) -> Void

    final class Responder: NSView {
        var request: UUID?
        var move: ((Int) -> Void)?
        override var acceptsFirstResponder: Bool { true }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        override func keyDown(with event: NSEvent) {
            guard event.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty,
                  event.keyCode == 125 || event.keyCode == 126 else {
                super.keyDown(with: event)
                return
            }
            move?(event.keyCode == 125 ? 1 : -1)
        }
    }

    func makeNSView(context: Context) -> Responder {
        let view = Responder()
        view.focusRingType = .none
        view.setAccessibilityElement(false)
        return view
    }

    func updateNSView(_ view: Responder, context: Context) {
        view.move = move
        defer { view.request = request }
        if let last = view.request, last != request { view.window?.makeFirstResponder(view) }
    }
}

private struct SessionCell: View {
    let row: SessionSummary
    let snippet: String?
    let keyword: String
    let active: Bool
    let showSummary: Bool
    let showDevice: Bool
    var statusLabel: String? {
        switch row.status {
        case "已上传", "本地可读", "": return nil
        default: return row.status
        }
    }
    private func highlighted(_ value: String) -> Text {
        var result = AttributedString(value)
        if !keyword.isEmpty, let range = result.range(of: keyword, options: .caseInsensitive) {
            result[range].foregroundColor = WS.blue
            result[range].inlinePresentationIntent = .stronglyEmphasized
        }
        return Text(result)
    }
    // The archived preview keeps its original line breaks. One visible line followed by a break
    // used to reserve a second, empty line above the agent row; collapse to a single paragraph so
    // the row sits exactly one line below whatever is actually shown.
    private static func snippetLine(_ value: String) -> String {
        value.split(omittingEmptySubsequences: true, whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .joined(separator: " ")
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                AgentIcon(agent: row.agent, size: 18)
                    .accessibilityHidden(false).accessibilityLabel(row.agent.displayName)
                    .help(row.agent.displayName)
                highlighted(row.title).font(.system(size: 15, weight: .semibold)).foregroundStyle(active ? WS.blue : WS.ink)
                    .lineLimit(1).lineSpacing(2)
                Spacer(minLength: 0)
                if let date = row.lastMessageAt {
                    Text(Calendar.current.isDateInToday(date) ? date.formatted(.dateTime.hour().minute()) : date.formatted(.dateTime.month(.twoDigits).day()))
                        .font(.system(size: 12)).monospacedDigit().fixedSize()
                }
            }
            // Hidden means not built at all: no summary text, no search-hit snippet and no accessibility value.
            if showSummary, !summary.isEmpty {
                highlighted(summary).font(.system(size: 13)).lineLimit(1).truncationMode(.tail).multilineTextAlignment(.leading)
            }
            if showDevice || statusLabel != nil {
                HStack(spacing: 6) {
                    if showDevice { Text(row.deviceName).truncationMode(.middle) }
                    Spacer(minLength: 0)
                    if let statusLabel { Text(statusLabel).fixedSize() }
                }.lineLimit(1).font(.system(size: 12))
            }
        }.foregroundStyle(WS.muted).padding(12).help(row.title)
    }
    private var summary: String { Self.snippetLine(snippet ?? row.preview) }
}

private struct ArchiveAnchor: PreferenceKey {
    static var defaultValue: Anchor<CGRect>? { nil }
    static func reduce(value: inout Anchor<CGRect>?, nextValue: () -> Anchor<CGRect>?) {
        value = nextValue() ?? value
    }
}

// Keep the tip attached to the status button, even when the sidebar or window resizes.
struct ArchivePlacement {
    static let inset: CGFloat = 10
    static let tip: CGFloat = 10
    let arrowX: CGFloat
    let tipY: CGFloat
    init(button: CGRect) {
        arrowX = button.midX - Self.inset
        tipY = button.minY - 3
    }
}

private struct ArchiveBubble: Shape {
    let x: CGFloat
    func path(in rect: CGRect) -> Path {
        let y = rect.maxY - ArchivePlacement.tip
        var p = Path()
        p.move(to: CGPoint(x: x + 12, y: y))
        p.addCurve(to: CGPoint(x: x, y: rect.maxY), control1: CGPoint(x: x + 6, y: y), control2: CGPoint(x: x + 4, y: rect.maxY))
        p.addCurve(to: CGPoint(x: x - 12, y: y), control1: CGPoint(x: x - 4, y: rect.maxY), control2: CGPoint(x: x - 6, y: y))
        let corners = [CGPoint(x: rect.minX, y: y), CGPoint(x: rect.minX, y: rect.minY),
                       CGPoint(x: rect.maxX, y: rect.minY), CGPoint(x: rect.maxX, y: y),
                       CGPoint(x: x + 12, y: y)]
        for (corner, next) in zip(corners, corners.dropFirst()) {
            p.addArc(tangent1End: corner, tangent2End: next, radius: 11)
        }
        p.closeSubpath()
        return p
    }
}

struct ArchivePanel: View {
    @EnvironmentObject var model: AppModel
    var dismiss: () -> Void = {}
    // Measured from the content and the action bar while laying out, so no height of theirs is typed in.
    @State private var contentHeight: CGFloat = 0
    @State private var barHeight: CGFloat = 0

    // True in both archive modes, so it promises neither timing nor that the user can ignore it.
    static let rescanNote = "有会话还在追加，尚未写入完整，下次归档时会补上。"

    // The single manual action, named for what it does in the current state. In automatic mode it checks
    // the library and archives what is new, and "并归档" says so: on its own "立即同步" reads as if it only
    // registered this Mac, which is the wrong thing for a second Mac to take away.
    static func primaryTitle(offline: Bool, browseOnly: Bool, cancelled: Bool, failed: Bool, automatic: Bool) -> String {
        if offline { return "重新连接" }
        if browseOnly { return "启用本机归档…" }
        if cancelled { return "恢复自动归档" }
        if failed { return "重试归档" }
        return automatic ? "立即同步并归档" : "立即归档"
    }

    static let maxHeight: CGFloat = 504

    // Whether the panel takes its full height. Until the first check there is a title, one line and a folded
    // disclosure, and a fixed 504pt left about half the panel blank, so then the panel wraps its content.
    // Once anything has been found, run or still needs a step, it takes the height it always had, so the
    // layout does not jump around while numbers arrive.
    static func fillsHeight(checked: Bool, preparing: Bool, busy: Bool, scanned: Int, finished: Bool, hint: String) -> Bool {
        let hasResult = checked || scanned > 0 || finished || !hint.isEmpty
        return hasResult || preparing || busy
    }

    // The height of the scroll area for a content of the given height and a bar of the given height.
    // The bar is never sized, so the area gets what is left of the panel at most. Unchecked it is only
    // as tall as its content; once there is a result it is the full height. Past the limit it stops
    // growing and scrolls, so a long list of devices, errors or an opened disclosure can never push the
    // action bar off screen.
    static func scrollHeight(content: CGFloat, bar: CGFloat, fills: Bool) -> CGFloat {
        let room = max(0, maxHeight - bar)
        let wanted = fills ? max(content, room) : content
        return min(wanted, room)
    }

    var body: some View {
        let p = model.progress
        let fills = Self.fillsHeight(checked: model.libraryCheck != nil, preparing: model.preparingLibrary,
                                     busy: model.busy, scanned: p.totalSessions, finished: p.finishedAt != nil, hint: model.hint)
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("本机归档").font(.system(size: 17, weight: .semibold))
                Spacer()
                Text(model.range.title).foregroundStyle(WS.muted)
            }
            if model.browseOnly && !model.busy { Text("仅浏览 · 这台 Mac 只查看和下载资料库内容，不会加入本机对话。").foregroundStyle(WS.muted) }
            if model.pendingExplicitRequestVisible { Text("已安排一次本机补扫").foregroundStyle(WS.blue) }
            // Preparing is not archiving: it registers this Mac and repairs records, so it gets its own
            // line and no progress bar. A user who just picked a library sees what was actually done.
            if model.preparingLibrary && !model.busy { Text("正在检查资料库…").foregroundStyle(WS.muted) }
            if let check = model.libraryCheck {
                LibraryCheckBlock(check: check)
            }
            if model.busy {
                Text(p.phase == .paused ? "已暂停" : p.phase == .scanning ? "正在检查新增记录…" : "后台归档中")
                if p.phase != .scanning { ProgressView(value: p.fraction) }
            }
            if p.totalSessions > 0 {
                Text("已扫描 \(p.completedSessions) / \(p.totalSessions)   符合范围 \(p.matchedSessions)")
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), alignment: .leading), count: 2)) {
                    ForEach(AgentKind.allCases, id: \.self) { agent in
                        Text("\(agent.displayName)  \(p.matchedByAgent[agent, default: 0])")
                    }
                }.foregroundStyle(WS.muted).monospacedDigit()
            }
            if p.skippedByType > 0 && p.finishedAt == nil { Text("已跳过自动化及子 Agent \(p.skippedByType) 个") }
            // While the pass runs, the first of its notes: what it moved, deleted and struck so far.
            if p.finishedAt == nil, let line = p.cleanupNotes.first { Text(line) }
            if p.finishedAt != nil {
                // The pass that runs on its own archived nothing: its line does not count what it did not do.
                Text(model.shownCleanup ? (p.phase == .cancelled ? "已停止" : "本次维护")
                                         : "\(p.phase == .cancelled ? "已停止" : "本次归档") · 新增 \(p.importedThisRun) · 更新 \(p.updatedThisRun)")
                ForEach(p.cleanupNotes, id: \.self) { note in Text(note) }
                // What the pass kept, session by session and why, when it kept anything.
                if !p.cleanupDetails.isEmpty {
                    DisclosureGroup("保留明细（\(p.cleanupDetails.count) 条）") {
                        VStack(alignment: .leading, spacing: 4) {
                            ForEach(Array(p.cleanupDetails.enumerated()), id: \.offset) { _, line in Text(line).textSelection(.enabled) }
                        }
                    }
                }
                DisclosureGroup("扫描详情") {
                    Text("实际解析 \(p.parsedSessions) 个 · 未变化 \(p.skippedUnchanged) 个\n自动化及子 Agent \(p.skippedByType) 个\n时间未知 \(p.skippedUnknownTime) 条事件\n范围外 \(p.skippedOutOfRange) 条事件\n已删除 \(p.skippedDeleted) 个会话\n手动排除 \(p.skippedExcluded) 个会话\n异常 \(p.damaged) 个\n失败 \(p.failedSessions.count) 个").foregroundStyle(WS.muted)
                }
                // Sessions still being written are not a fault: say so instead of lumping them in with damage.
                // "Next archive" is the one phrase true in both modes: automatic mode reaches it by itself,
                // manual mode when the user clicks, and neither "automatically" nor "nothing to do" holds
                // for both.
                if p.needsRescan {
                    Text(ArchivePanel.rescanNote).foregroundStyle(WS.muted)
                }
            }
            if !model.hint.isEmpty { Text(model.hint).lineLimit(4).help(model.hint) }
            Divider()
            TransferDiagnostics()
                }.padding(20).frame(maxWidth: .infinity, alignment: .leading)
                .background(GeometryReader { content in
                    Color.clear.onAppear { contentHeight = content.size.height }
                        .onChange(of: content.size.height) { contentHeight = $0 }
                })
            }
            .frame(height: Self.scrollHeight(content: contentHeight, bar: barHeight, fills: fills))
            // The divider is counted with the bar, so the scroll area never reaches into it.
            VStack(spacing: 0) {
                Divider()
                HStack {
                    // Browse-only: checking is the only manual action and it never archives.
                    // Authorized and idle: one primary button already does it, so no look-alike second one.
                    if model.browseOnly && !model.busy {
                        Button("检查资料库") { dismiss(); model.syncNow() }
                            .help("只检查并请求下载资料库内容，不归档本机对话  ⌘R")
                    }
                    Spacer()
                    if model.busy {
                        Button(p.phase == .paused ? "恢复" : "暂停") { model.togglePause() }
                        Button("停止") { model.cancel() }
                    } else {
                        Button(Self.primaryTitle(offline: model.offline, browseOnly: model.browseOnly, cancelled: p.phase == .cancelled,
                                                 failed: p.phase == .failed || !p.failedSessions.isEmpty, automatic: model.settings.autoScanOnLaunch)) {
                            dismiss()
                            if model.offline { model.syncNow() } else { model.scanAction() }
                        }.buttonStyle(.borderedProminent).tint(WS.action)
                            .help(model.browseOnly ? "先预览本机来源，确认后才开始归档"
                                  : model.settings.autoScanOnLaunch ? "检查资料库并归档本机新记录，不影响已有归档  ⌘R" : "按当前范围归档本库新记录，不影响已有归档  ⌘R")
                    }
                }.padding(16)
            }.background(GeometryReader { bar in
                Color.clear.onAppear { barHeight = bar.size.height }
                    .onChange(of: bar.size.height) { barHeight = $0 }
            })
        }.font(.system(size: 13)).monospacedDigit().frame(width: 380)
            .background(WS.canvas).foregroundStyle(WS.ink)
    }
}

// What the library check actually found, as separate facts. "Initialised" on its own left a second
// Mac unable to tell whether its own device record, its sources or its sessions were the part that
// had not happened yet.
struct LibraryCheckBlock: View {
    let check: LibraryCheckSummary

    // Pure wording, so the check and the regression assert the very same three lines.
    static func devices(_ check: LibraryCheckSummary) -> String {
        "设备已登记 \(check.devicesRegistered) 台\(check.localDeviceRegistered ? "，含这台 Mac" : "，这台 Mac 尚未登记")"
    }
    static func sources(_ check: LibraryCheckSummary) -> String {
        "本机来源已扫描 \(check.sourcesScanned) 个"
    }
    static func cursors(_ check: LibraryCheckSummary) -> String {
        let empty = check.cursorsEmpty > 0 ? "，其中 \(check.cursorsEmpty) 条不在范围内" : ""
        let broken = check.cursorsBroken > 0 ? "，\(check.cursorsBroken) 条需要修复" : ""
        return "会话进度 \(check.cursorsChecked) 条\(empty)\(broken)"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            // A broken cursor is the one finding the user may have to act on, so it leads.
            HStack(spacing: 6) {
                Image(systemName: check.cursorsBroken > 0 ? "exclamationmark.triangle" : "checkmark.circle")
                    .foregroundStyle(check.cursorsBroken > 0 ? Color.orange : WS.muted).accessibilityHidden(true)
                Text(Self.devices(check))
            }
            Text(Self.sources(check))
            Text(Self.cursors(check))
        }.font(.system(size: 13)).foregroundStyle(WS.muted).monospacedDigit()
            .accessibilityElement(children: .combine)
    }
}

private struct TransferDiagnostics: View {
    @EnvironmentObject var model: AppModel
    private func stage(_ name: String, _ value: String, _ icon: String) -> some View {
        HStack {
            Label(name, systemImage: icon)
            Spacer()
            Text(value).foregroundStyle(WS.muted)
        }
    }
    private func count(_ report: CloudReport, _ amount: Int, _ label: String) -> String {
        if model.offline { return "离线" }
        guard report.isCloud == true else { return report.isCloud == false ? "本地资料库" : "未确认" }
        if amount > 0 { return "\(amount) 个文件\(label)" }
        if report.devices.isEmpty || report.unknown > 0 || !report.errors.isEmpty { return "未确认" }
        return "未发现待处理文件"
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("文件传输").font(.system(size: 16, weight: .semibold))
                Spacer()
                if model.checkingCloud { Text("检查中…").foregroundStyle(WS.blue) }
                else if let date = model.lastCheck { Text(date, style: .time).foregroundStyle(WS.muted) }
            }
            if let report = model.cloudReport {
                stage("iCloud 上传", count(report,report.pendingUploads,"待上传"), "icloud.and.arrow.up")
                stage("本机下载", count(report,report.pendingDownloads,"待下载"), "icloud.and.arrow.down")
                if report.requestedDownloads > 0 {
                    Text("本轮已请求下载 \(report.requestedDownloads) 个文件，等待系统处理。")
                }
                if report.unknown > 0 { Text("\(report.unknown) 个文件状态未知，可能包含待下载文件。") }
                if !report.errors.isEmpty {
                    DisclosureGroup("检查发现异常") {
                        ForEach(report.errors.indices, id: \.self) { index in
                            Text(report.errors[index]).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                }
                Text(report.isCloud == false ? "此资料库位于本地，无法通过 iCloud 同步。" : "上传由 iCloud 安排，无法确认其他 Mac 是否收到。")
                    .foregroundStyle(WS.muted)
                Divider()
                Text("设备与最近归档").font(.system(size: 16, weight: .semibold))
                ForEach(report.devices) { device in
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text(device.name).fontWeight(.medium).lineLimit(1).truncationMode(.middle)
                            Spacer()
                            Text("\(model.counts[device.id, default: 0]) 段会话").fixedSize()
                        }
                        Text(device.latestArchive?.formatted(date: .abbreviated, time: .shortened) ?? "尚未看到归档")
                            .foregroundStyle(WS.muted)
                        if device.pendingUploads + device.pendingDownloads + device.unknown + device.errors.count > 0 {
                            Text("待上传 \(device.pendingUploads) · 待下载 \(device.pendingDownloads) · 未知 \(device.unknown) · 异常 \(device.errors.count)")
                                .foregroundStyle(WS.muted)
                        }
                    }
                }
                Text("时间取本机可见的最新归档指针修改时间，数量按当前资料库列表统计。").foregroundStyle(WS.muted)
            } else {
                Text(model.offline ? "资料库离线，正在显示本机缓存。" : "尚无检查结果。").foregroundStyle(WS.muted)
            }
            DisclosureGroup("找不到另一台 Mac？") {
                Text("核对两台 Mac 的 Apple 账户、iCloud 云盘和“同步此 Mac”开关。确认选中同一资料库，并在来源设备上允许归档。")
            }
        }.fixedSize(horizontal: false, vertical: true)
    }
}
