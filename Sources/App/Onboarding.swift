import SwiftUI
import SyncCore

private extension View {
    func setupNote() -> some View {
        font(.system(size: 13)).foregroundStyle(WS.muted)
            .fixedSize(horizontal: false, vertical: true)
    }

    func setupHeading() -> some View {
        font(.system(size: 17, weight: .semibold)).foregroundStyle(WS.ink)
            .accessibilityAddTraits(.isHeader)
    }
}

private struct LibraryPath: View {
    let url: URL
    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: "folder.fill").foregroundStyle(WS.blue).accessibilityHidden(true)
            Text(verbatim: url.path).setupNote().textSelection(.enabled).help(url.path)
        }.accessibilityLabel("资料库路径，\(url.path)")
    }
}

struct RangeField: View {
    @EnvironmentObject private var model: AppModel
    var draft: Binding<LocalSettings>? = nil

    var body: some View {
        let settings = draft ?? $model.settings
        let earliest = settings.wrappedValue.historyRange.earliestDate(at: Date())
        let rolling = draft == nil || settings.wrappedValue.rollingRetention == true ||
            settings.wrappedValue.historyRange != model.settings.historyRange
        VStack(alignment: .leading, spacing: 12) {
            Text("本机同步范围").setupHeading()
            Picker("本机同步范围", selection: settings.historyRange) {
                ForEach(HistoryRange.allCases) { range in Text(range.title).tag(range) }
            }.labelsHidden().pickerStyle(.segmented).controlSize(.large)
            Text("从扫描时刻回溯，当前最早到 \(earliest.formatted(date: .numeric, time: .shortened))。只归档时间明确的记录。").setupNote()
            HStack(spacing: 24) {
                Toggle("包含后台自动化", isOn: settings.includeAutomations)
                Toggle("包含子 Agent 会话", isOn: settings.includeSubagents)
            }.toggleStyle(.checkbox)
            Text(rolling
                 ? "启用归档后，过期会话将按期限清理，移除会同步到共享库的其他 Mac。AI 应用里的原始对话保留。"
                 : "尚未开启滚动清理。更改期限会启用清理，移除会同步到共享库的其他 Mac。AI 应用里的原始对话保留。").setupNote()
        }
    }
}

private struct LibraryChoice: View {
    let symbol: String
    let title: String
    let detail: String
    var primary = false
    let action: () -> Void
    @State private var hovered = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 16) {
                Image(systemName: symbol).font(.system(size: 24)).frame(width: 36)
                    .foregroundStyle(WS.blue).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 4) {
                    Text(title).font(.system(size: 16, weight: .medium))
                        .foregroundStyle(primary ? WS.blue : WS.ink)
                    Text(detail).setupNote()
                }
                Spacer()
                Image(systemName: "chevron.right").foregroundStyle(WS.blue).accessibilityHidden(true)
            }
            .padding(20)
            .background(primary ? WS.selection : WS.surface, in: RoundedRectangle(cornerRadius: 10))
            .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(hovered ? WS.blue : .clear))
            .contentShape(Rectangle())
        }.buttonStyle(.plain).onHover { hovered = $0 }
    }
}

struct Welcome: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        GeometryReader { geometry in
            VStack(spacing: 0) {
                ScrollView {
                    VStack(alignment: .leading, spacing: model.candidate == nil ? 20 : 16) {
                        HStack(spacing: 16) {
                            Image(nsImage: NSApp.applicationIconImage).resizable()
                                .frame(width: 52, height: 52).clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                                .accessibilityHidden(true)
                            VStack(alignment: .leading, spacing: 4) {
                                Text(productName).font(.system(size: 20, weight: .semibold))
                                Label(model.device.name, systemImage: "desktopcomputer").setupNote()
                            }
                        }
                        if let url = model.candidate {
                            confirmation(url)
                        } else {
                            choices
                        }
                        if !model.hint.isEmpty {
                            Label(model.hint, systemImage: "exclamationmark.triangle").foregroundStyle(WS.attention)
                                .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                        }
                    }
                    .padding(.vertical, 24)
                    .frame(width: min(640, max(0, geometry.size.width - 48)), alignment: .leading)
                    .frame(maxWidth: .infinity, minHeight: max(0, geometry.size.height - (model.candidate == nil ? 0 : 80)))
                }
                .id(model.candidate)
                if model.candidate != nil {
                    if !model.saveFailure.isEmpty {
                        Label(model.saveFailure, systemImage: "exclamationmark.triangle").foregroundStyle(WS.attention)
                            .fixedSize(horizontal: false, vertical: true).padding(8)
                    }
                    Rectangle().fill(WS.line).frame(height: 1)
                    HStack(spacing: 12) {
                        Button("返回") { model.cancelConfirmation() }.keyboardShortcut(.cancelAction)
                        Spacer()
                        Button("仅浏览资料库") { model.confirm(false) }
                            .help("只查看已有归档，停用本机自动导入")
                            .accessibilityHint("只查看并下载已有记录，不归档本机对话")
                        Button(model.confirmingLegacyPolicy ? "确认原库并开始归档" : "确认并开始归档") { model.confirm(true) }
                            .buttonStyle(.borderedProminent).tint(WS.action)
                            .disabled(model.preview == nil)
                    }.controlSize(.large).frame(width: min(640, max(0, geometry.size.width - 48))).padding(.vertical, 16)
                }
            }
        }
        .font(.system(size: 15)).foregroundStyle(WS.ink).background(WS.canvas)
        .tint(WS.action)
    }

    @ViewBuilder private var choices: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("对话要存在哪里？").setupHeading()
            Text("资料库保存对话和附件。下一步会预览本机来源，确认前不会导入或写入资料库。")
                .setupNote()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        VStack(spacing: 12) {
            let location = AppModel.cloudLibrary(in: model.cloud, current: model.root)
            LibraryChoice(symbol: "icloud.fill", title: "通过 iCloud 在多台 Mac 间同步", detail: "在各台 Mac 选择同一位置 · iCloud 云盘 / \(location.lastPathComponent)", primary: true) {
                model.estimate(location)
            }.keyboardShortcut(.defaultAction)
            LibraryChoice(symbol: "folder.fill", title: "选择本地文件夹或已有资料库…", detail: "仅在本机使用可选非云盘文件夹。已有资料库请选择包含 devices 的文件夹。") {
                model.pick()
            }.keyboardShortcut("o", modifiers: .command).help("选择文件夹  ⌘O")
        }
        Label("每台 Mac 只写入自己的对话。只想查看其他设备的记录，下一步可选「仅浏览资料库」。", systemImage: "eye").setupNote()
        if model.root != nil {
            Button("返回当前资料库") { model.choosing = false }.keyboardShortcut(.cancelAction)
        }
    }

    private func estimates(_ agents: [AgentKind], _ preview: ImportPreview, columns: Int) -> some View {
        Grid(alignment: .leading, horizontalSpacing: 24, verticalSpacing: 10) {
            ForEach(Array(stride(from: 0, to: agents.count, by: columns)), id: \.self) { start in
                GridRow {
                    ForEach(Array(agents.dropFirst(start).prefix(columns)), id: \.self) { agent in
                        HStack(spacing: 6) {
                            AgentIcon(agent: agent)
                            Text("\(agent.displayName)  \(String(preview.perAgent[agent, default: 0])) 个会话")
                        }.fixedSize()
                    }
                }
            }
        }.fixedSize()
    }

    @ViewBuilder private func confirmation(_ url: URL) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("确认资料库和本机归档范围").setupHeading()
            LibraryPath(url: url)
        }
        VStack(alignment: .leading, spacing: 8) {
            if let preview = model.preview {
                let agents = AgentKind.allCases.filter { preview.perAgent[$0, default: 0] > 0 }
                if !agents.isEmpty {
                    Text("本机发现 \(preview.candidateSessions) 个候选会话").font(.system(size: 14, weight: .semibold))
                    ViewThatFits(in: .horizontal) {
                        estimates(agents, preview, columns: 2)
                        estimates(agents, preview, columns: 1)
                    }.monospacedDigit()
                    Text("本机来源约 \(ByteCountFormatter.string(fromByteCount: Int64(preview.estimatedBytes), countStyle: .file))，实际归档量取决于下方范围和会话类型。").setupNote()
                    let tasks = agents.filter(\.isDoubaoTask)
                    if !tasks.isEmpty {
                        Text(tasks.map(\.displayName).joined(separator: "和") + AgentKind.taskNote + "。").setupNote()
                    }
                }
                if preview.candidateSessions == 0 || !preview.inventory.warnings.isEmpty {
                    Label(preview.candidateSessions == 0 ? "未找到会话。请检查本机记录和读取权限，或仅浏览资料库。" : "部分来源可能未计入，请检查读取权限。", systemImage: "exclamationmark.triangle").setupNote()
                }
            } else {
                HStack { ProgressView().controlSize(.small); Text("正在只读统计本机来源…") }
            }
        }.padding(16).frame(maxWidth: .infinity, alignment: .leading)
            .background(WS.surface, in: RoundedRectangle(cornerRadius: 8))
        RangeField()
        Label("只读采集，跳过敏感附件。自动遮盖凭据可能有遗漏。获授权的设备可读取正文和附件。", systemImage: "lock.shield").setupNote()
    }
}

private final class ArchiveSettingsDraft: ObservableObject {
    @Published var value = LocalSettings()
}

// Files read or written during a conversation, archived next to the session. Off by default and off
// for every library saved before the switches existed; existing records are never re-copied.
struct FileSyncToggles: View {
    @Binding var settings: LocalSettings

    static func cleanupScope(_ settings: LocalSettings) -> String {
        var names = [String]()
        if !settings.syncInputFiles && settings.clearInputCopies == true { names.append("输入文件") }
        if !settings.syncOutputFiles && settings.clearOutputCopies == true { names.append("产物文件") }
        return names.joined(separator: "和")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Toggle(isOn: $settings.syncInputFiles) {
                Text("输入文件").frame(maxWidth: .infinity, alignment: .leading)
            }
            if !settings.syncInputFiles {
                Toggle("同时清除已归档的输入文件副本", isOn: Binding(
                    get: { settings.clearInputCopies == true },
                    set: { settings.clearInputCopies = $0 ? true : nil }))
                    .toggleStyle(.checkbox).padding(.leading, 16)
            }
            Toggle(isOn: $settings.syncOutputFiles) {
                Text("产物文件").frame(maxWidth: .infinity, alignment: .leading)
            }
            if !settings.syncOutputFiles {
                Toggle("同时清除已归档的产物文件副本", isOn: Binding(
                    get: { settings.clearOutputCopies == true },
                    set: { settings.clearOutputCopies = $0 ? true : nil }))
                    .toggleStyle(.checkbox).padding(.leading, 16)
            }
            if !Self.cleanupScope(settings).isEmpty {
                Label("清理时会移除本机归档的所选副本，删除会同步到共享库。旧版本先移入待清理目录，后续维护时才删除。原文件和其他设备的归档保留。", systemImage: "exclamationmark.triangle")
                    .fixedSize(horizontal: false, vertical: true).foregroundStyle(WS.attention)
            }
            Text("关闭后默认保留已有副本。勾选清除并保存才会提前移除。单个文件上限 \(FileSyncOptions.limitDescription)，敏感文件仍需你确认。")
                .setupNote()
        }.toggleStyle(.switch)
    }
}

// Excluded project folders for this Mac's current library. Exact-path matches only; the rules
// affect what gets archived next and never remove records already in the library.
struct ExclusionEditor: View {
    @Binding var text: String
    @Binding var invalid: [Int]
    @Binding var error: String?

    // Indices here always refer to this filtered list, so 恢复归档 removes the row the user sees.
    private var paths: [String] { text.split(separator: "\n").map { String($0).trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty } }

    private func validate() {
        let result = Self.review(paths)
        invalid = result.invalid
        error = result.error
    }

    // Pure rule so the editor and the regression check agree on what counts as invalid.
    static func review(_ paths: [String]) -> (invalid: [Int], error: String?) {
        var bad = [Int]()
        var seen = Set<String>()
        var duplicate: String?
        for (index, path) in paths.enumerated() {
            if !path.hasPrefix("/") { bad.append(index) }
            else if !seen.insert(path).inserted { duplicate = path }
        }
        if !bad.isEmpty {
            return (bad, "第 " + bad.map { String($0 + 1) }.joined(separator: "、") + " 行不是以 / 开头的完整路径，请修正或删掉这一行。")
        }
        if let duplicate { return ([], "重复的路径只会保留一行：\(duplicate)") }
        return ([], nil)
    }

    private func remove(at index: Int) {
        var lines = paths
        guard lines.indices.contains(index) else { return }
        lines.remove(at: index)
        text = lines.joined(separator: "\n")
    }

    private func pick() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = true
        panel.prompt = "排除这些文件夹"
        guard panel.runModal() == .OK else { return }
        var lines = paths
        for url in panel.urls where !lines.contains(url.path) { lines.append(url.path) }
        text = lines.joined(separator: "\n")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                Text("排除本机项目").setupHeading()
                Spacer()
                Button("选择文件夹…") { pick() }.fixedSize()
            }
            Text("只跳过项目路径完全相同的对话，子项目请分别添加。没有项目路径的对话仍可能归档。已保存的记录会保留。").setupNote()
            if !paths.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(Array(paths.enumerated()), id: \.offset) { index, path in
                        HStack(spacing: 8) {
                            Image(systemName: "folder").foregroundStyle(WS.blue)
                            Text(verbatim: path).lineLimit(1).truncationMode(.middle).help(path)
                                .foregroundStyle(invalid.contains(index) ? Color.red : WS.ink)
                            Spacer()
                            Button("恢复归档") { remove(at: index) }
                                .buttonStyle(.link).help("下次起符合范围的记录可能补入，已保存的记录不受影响")
                                .accessibilityLabel("恢复归档，\(path)")
                        }
                    }
                }
            }
            TextEditor(text: $text).font(.system(size: 14, design: .monospaced))
                .scrollContentBackground(.hidden).padding(8).frame(height: 96)
                .background(WS.surface, in: RoundedRectangle(cornerRadius: 8))
                .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(invalid.isEmpty ? WS.line : Color.red))
                .accessibilityLabel("排除本机项目，每行一个完整路径")
                .onChange(of: text) { _ in validate() }
                .onAppear { validate() }
            if let error {
                Label(error, systemImage: "exclamationmark.triangle").font(.system(size: 13))
                    .foregroundStyle(WS.attention).fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

struct PreferencesView: View {
    #if DEBUG
    var inspectDraft: ((Binding<LocalSettings>) -> Void)? = nil
    // The sheet's bottom-row actions by name, for the offscreen regression check. SwiftUI buttons
    // hosted offscreen expose neither a title nor an accessibility identifier to AppKit, so matching
    // them by position is the only alternative, and that breaks whenever the row gains a button.
    enum Action: CaseIterable { case switchLibrary, cancel, archiveOnce, save }
    var inspectActions: (([Action: () -> Void]) -> Void)? = nil
    #endif
    @EnvironmentObject private var model: AppModel
    @State private var name = ""
    @StateObject private var archive = ArchiveSettingsDraft()
    @State private var exclusions = ""
    @State private var showPreview = SessionPreviewVisibility.load()
    @State private var continuation: ContinuationPreference = Destination().choice.map(ContinuationPreference.fixed) ?? .follow
    @State private var invalidExclusions: [Int] = []
    @State private var excludeError: String?
    @State private var pendingBrowseOnly = false
    @State private var memoryPresented = false
    @State private var saveError: String?

    private var archiveChanged: Bool {
        // The migration flag is bookkeeping written on save, not a choice: leaving it nil in the draft
        // must not make an otherwise untouched sheet look changed.
        var draft = archive.value
        draft.fileSyncMigrated = model.settings.fileSyncMigrated
        return name != model.name || draft != model.settings || exclusions != model.exclusions
    }
    private var previewChanged: Bool { showPreview != SessionPreviewVisibility.load() }
    private var followChanged: Bool { continuation != (Destination().choice.map(ContinuationPreference.fixed) ?? .follow) }
    private var exclusionsInvalid: Bool { !invalidExclusions.isEmpty }
    // Effective state of this Mac for the current library, read-only; saving other preferences never grants consent.
    private var archiveMode: String { model.archiveMode }

    /// Returns false and keeps the sheet open when the file could not be written. A successful
    /// save behaves exactly as before.
    private func save() -> Bool {
        var saved = true
        model.saveAppearance()
        if !exclusionsInvalid {
            SessionPreviewVisibility.store(showPreview)
            // Follow-source clears the remembered client; picking one keeps it. Same key as the detail menu.
            if followChanged {
                if case .follow = continuation {
                    model.followSource()
                } else if case .fixed(let agent) = continuation {
                    Destination().select(agent)
                    model.choices = agent
                }
            }
        }
        defer { if saved { model.preferences = false } }
        guard archiveChanged, !model.busy else { return true }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        model.name = trimmed.isEmpty ? model.device.name : trimmed
        // The switches only take effect once the flag is explicitly true, and it is written here and
        // nowhere else: opening or cancelling the sheet never migrates a library saved before they existed.
        var settings = archive.value
        if settings.syncInputFiles || settings.syncOutputFiles || model.settings.fileSyncMigrated == true {
            settings.fileSyncMigrated = true
        }
        if settings.historyRange != model.settings.historyRange { settings.rollingRetention = true }
        model.settings = settings
        model.exclusions = exclusions
        // On a failed write the model has put its in-memory settings back, and the draft stays as
        // the user typed it: the sheet stays open with one line, the next save still has something
        // to write, and nothing downstream (a library switch, the one-off archive) runs on
        // settings that are not on disk.
        saved = model.save()
        if !saved {
            saveError = model.saveFailure
        } else {
            saveError = nil
        }
        return saved
    }

    private func saveAndApply() {
        let changed = archiveChanged
        if save() && changed { model.cleanSavedArchive() }
    }

    private func switchLibrary() {
        // Save first, switch only once it is on disk: a failed write keeps this library and the sheet.
        if changed { guard save() else { return } } else { model.preferences = false }
        model.hint = ""
        model.choosing = true
    }

    private func archiveOnce() {
        // A one-off archive must run on the settings that are actually saved.
        guard save() else { return }
        model.scanAction()
    }

    private func cancel() {
        model.cancelAppearance()
        model.preferences = false
    }

    // Name both manual entry points, including the explicit one-off action in this sheet.
    static func modeNote(browseOnly: Bool, automatic: Bool) -> String {
        if browseOnly { return "只查看和下载资料库内容，不会加入这台 Mac 的对话。" }
        if automatic { return "打开应用、发现新记录或重新连接时自动归档，运行期间每 5 分钟再检查一次。" }
        return "手动归档可点浮窗里的立即归档，或在这里选择「保存并归档一次」。"
    }

    private var changed: Bool { archiveChanged || previewChanged || followChanged || model.savedAppearance != model.appearance }

    private enum Section: String, CaseIterable {
        case reading = "阅读与续聊", library = "资料库", range = "范围与清理", files = "文件与排除"
    }

    var body: some View {
        ScrollViewReader { proxy in content(proxy) }
    }

    private func content(_ proxy: ScrollViewProxy) -> some View {
        let cleanup = FileSyncToggles.cleanupScope(archive.value)
        return VStack(spacing: 0) {
            HStack {
                Text("归档设置").font(.system(size: 20, weight: .semibold)).accessibilityAddTraits(.isHeader)
                Spacer()
                Menu("跳转到…") {
                    ForEach(Section.allCases, id: \.self) { section in
                        Button(section.rawValue) { proxy.scrollTo(section, anchor: .top) }
                    }
                }.fixedSize().menuStyle(.borderlessButton)
                Button("AI 记忆互通…") { memoryPresented = true }.buttonStyle(.link)
            }.padding(.horizontal, 24).padding(.vertical, 16)
                .sheet(isPresented: $memoryPresented) { MemorySheet(access: model.memory) }
            Rectangle().fill(WS.line).frame(height: 1)
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    HStack(spacing: 16) {
                        Text("外观").setupHeading()
                        Spacer()
                        Picker("外观", selection: $model.appearance) {
                            ForEach(AppAppearance.allCases, id: \.self) { choice in
                                Text(choice.label).tag(choice)
                            }
                        }.labelsHidden().pickerStyle(.segmented).controlSize(.large).frame(width: 320)
                    }.id(Section.reading)
                    Rectangle().fill(WS.line).frame(height: 1)
                    VStack(alignment: .leading, spacing: 8) {
                        Toggle(isOn: $showPreview) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("在会话列表显示正文预览")
                                Text("关闭后列表只显示标题、时间和来源，适合共享屏幕时使用。").setupNote()
                            }
                        }
                        HStack(spacing: 12) {
                            Text("继续对话时使用")
                            Spacer()
                            Picker("继续对话时使用", selection: $continuation) {
                                ForEach(ContinuationPreference.allCases, id: \.self) { choice in
                                    Text(choice.title).tag(choice)
                                }
                            }.labelsHidden().fixedSize().controlSize(.large)
                        }
                        Text(continuation.note).setupNote()
                        Text("选择客户端不会打开应用，消息由你确认发送。").setupNote()
                    }
                    Rectangle().fill(WS.line).frame(height: 1)
                    if model.busy { Text("归档期间可切换外观，其他设置将在归档结束后开放。").setupNote() }
                    Group {
                        VStack(alignment: .leading, spacing: 12) {
                            Text("资料库与设备").setupHeading()
                            if let root = model.root { LibraryPath(url: root) }
                            if model.root != nil {
                                HStack(spacing: 8) {
                                    Text("这台 Mac")
                                    Text(archiveMode)
                                        .padding(.horizontal, 8).padding(.vertical, 3)
                                        .background(WS.selection, in: RoundedRectangle(cornerRadius: 6))
                                        .foregroundStyle(model.browseOnly ? WS.muted : WS.blue)
                                    Spacer()
                                    if !model.browseOnly {
                                        Button("改为仅浏览") { pendingBrowseOnly = true }
                                            .help("只查看资料库，不再加入这台 Mac 的对话。已归档的记录保留，之后可重新启用。")
                                    }
                                }
                                Text(Self.modeNote(browseOnly: model.browseOnly, automatic: model.settings.autoScanOnLaunch))
                                    .setupNote()
                            }
                            HStack(spacing: 16) {
                                Text("本机名称")
                                TextField("本机名称", text: $name, prompt: Text(model.device.name))
                                    .labelsHidden().textFieldStyle(.roundedBorder).controlSize(.large)
                            }
                            Text("下次归档后，打开这个资料库的其他 Mac 也能看到此名称。").setupNote()
                        }.id(Section.library)
                        Rectangle().fill(WS.line).frame(height: 1)
                        RangeField(draft: $archive.value).id(Section.range)
                        if model.settings.rollingRetention != true &&
                           archive.value.historyRange == model.settings.historyRange {
                            Toggle("启用滚动清理（修改期限时自动启用）", isOn: Binding(
                                get: { archive.value.rollingRetention == true },
                                set: { archive.value.rollingRetention = $0 ? true : nil }))
                        }
                        Rectangle().fill(WS.line).frame(height: 1)
                        VStack(alignment: .leading, spacing: 12) {
                            Text("附件与文件副本").setupHeading().id(Section.files)
                            Toggle(isOn: $archive.value.includeAttachments) {
                                Text("归档可安全读取的附件").frame(maxWidth: .infinity, alignment: .leading)
                            }
                            FileSyncToggles(settings: $archive.value)
                            Rectangle().fill(WS.line).frame(height: 1)
                            Toggle(isOn: $archive.value.autoScanOnLaunch) {
                                Text("自动补扫").frame(maxWidth: .infinity, alignment: .leading)
                            }
                            Text("豆包和豆包工作\(AgentKind.taskNote)。").setupNote()
                            Text("授权后监听本机新增记录，启动时及每 5 分钟补扫。关闭后仍会检查资料库并下载。").setupNote()
                        }.toggleStyle(.switch)
                        Rectangle().fill(WS.line).frame(height: 1)
                        ExclusionEditor(text: $exclusions, invalid: $invalidExclusions, error: $excludeError)
                            .id("exclusions")
                        Text("默认跳过原端已删除的会话。设置、进度和搜索索引仅存于本机。iCloud 传输由系统安排。").setupNote()
                    }.disabled(model.busy)
                }.padding(.horizontal, 24).padding(.vertical, 16)
            }
            Rectangle().fill(WS.line).frame(height: 1)
            if exclusionsInvalid || !cleanup.isEmpty {
                HStack {
                    Label(exclusionsInvalid ? "请修正排除项目中的路径" : "已选择清除本机归档的\(cleanup)副本", systemImage: "exclamationmark.triangle")
                        .foregroundStyle(WS.attention)
                    Spacer()
                    Button("查看") {
                        if exclusionsInvalid { proxy.scrollTo("exclusions", anchor: .bottom) }
                        else { proxy.scrollTo(Section.files, anchor: .top) }
                    }.buttonStyle(.link)
                }.font(.system(size: 13)).padding(.horizontal, 24).padding(.top, 10)
            }
            if let saveError {
                Label(saveError, systemImage: "exclamationmark.triangle").font(.system(size: 13)).foregroundStyle(WS.attention)
                    .help(saveError).padding(.horizontal, 24).padding(.top, 12)
            }
            HStack(spacing: 12) {
                Button(changed ? "保存并切换资料库…" : "切换资料库…", action: switchLibrary)
                    .disabled(model.busy || exclusionsInvalid)
                Spacer()
                Button("取消", action: cancel).keyboardShortcut(.cancelAction)
                // Saving never archives. Only this explicit one-off button does, and only when authorized.
                if model.canArchive && !model.browseOnly {
                    Button("保存并归档一次", action: archiveOnce).disabled(model.busy || model.offline || exclusionsInvalid)
                    .help(model.offline ? "资料库离线，连接后可归档" : "保存后按当前保留范围归档并清理一次")
                }
                Button("保存") { saveAndApply() }.keyboardShortcut("s", modifiers: .command)
                    .buttonStyle(.borderedProminent).tint(WS.action)
                    .disabled(model.busy || exclusionsInvalid)
                    .help(model.busy ? "归档进行中，完成后再保存设置" : exclusionsInvalid ? "请先修正标红的路径" : "保存并应用清理规则，不扫描新对话")
            }.controlSize(.large).padding(.horizontal, 24).padding(.vertical, 16)
        }
        .frame(width: 660, height: 640)
        .font(.system(size: 15)).foregroundStyle(WS.ink)
        .background(WS.canvas).tint(WS.action)
        .interactiveDismissDisabled()
        .confirmationDialog("改为仅浏览这个资料库？", isPresented: $pendingBrowseOnly, titleVisibility: .visible) {
            Button("改为仅浏览", role: .destructive) { model.setBrowseOnly() }
            Button("取消", role: .cancel) {}
        } message: {
            Text("这台 Mac 不再向当前资料库加入新对话。已归档的记录会保留，之后可以重新启用归档。")
        }
        .onAppear {
            name = model.name
            archive.value = model.settings
            exclusions = model.exclusions
            showPreview = SessionPreviewVisibility.load()
            continuation = Destination().choice.map(ContinuationPreference.fixed) ?? .follow
            #if DEBUG
            inspectDraft?($archive.value)
            // Mirrors the row: archiveOnce is offered only when this Mac may archive, and an action is a
            // no-op exactly while its button is disabled, so the check cannot pass where a click would not.
            var actions: [Action: () -> Void] = [
                .switchLibrary: { if !model.busy && !exclusionsInvalid { switchLibrary() } },
                .cancel: cancel,
                .save: { if !model.busy && !exclusionsInvalid { saveAndApply() } },
            ]
            if model.canArchive && !model.browseOnly {
                actions[.archiveOnce] = { if !model.busy && !model.offline && !exclusionsInvalid { archiveOnce() } }
            }
            inspectActions?(actions)
            #endif
        }
    }
}
