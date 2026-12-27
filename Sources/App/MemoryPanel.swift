import SwiftUI
import SyncCore

struct MemorySheet: View {
    let access: MemoryAccess
    var initialClient: AgentKind = .workbuddy
    var availableWidth: CGFloat = (NSApp.keyWindow?.screen ?? NSScreen.main).map {
        $0.visibleFrame.width - 32
    } ?? 820

    var body: some View {
        MemoryPanel(access: access, initialClient: initialClient)
            .frame(width: min(820, max(420, availableWidth)))
    }
}

struct MemoryPanel: View {
    @ObservedObject var access: MemoryAccess
    @Environment(\.dismiss) private var dismiss
    @State private var selected: AgentKind = .workbuddy
    @State private var pending: Action?
    @State private var merge = true
    @State private var expanded = false

    @State private var manual = false
    @State private var confirmedDirectory: URL?
    @State private var sharedFound = false

    private var target: RecallInstall { RecallInstall(client: selected) }

    private func confirm(_ action: RecallAction) {
        confirmedDirectory = access.directory
        sharedFound = selected == .workbuddy && (action == .setup || action == .skill)
            && RecallInstall(client: .codex).installed()
        pending = .recall(action)
    }

    private var firstField: MemoryField {
        switch selected {
        case .workbuddy: return merge ? .entry : .json
        case .codex: return .toml
        case .doubao, .doubaoWork: return .url
        }
    }
    init(access: MemoryAccess, initialClient: AgentKind = .workbuddy) {
        self.access = access
        _selected = State(initialValue: initialClient)
    }

    private enum Action: Identifiable {
        case grant, rotate, revoke, recall(RecallAction)
        var rawValue: String {
            switch self {
            case .grant: return "授权"
            case .rotate: return "重置口令"
            case .revoke: return "撤销授权"
            case .recall(let action): return action.rawValue
            }
        }
        var id: String { rawValue }
    }

    private var status: String {
        if access.directory == nil { return "等待本机资料库和索引就绪" }
        if access.running { return "运行中 · " + access.endpoint }
        return access.enabled ? "启动失败" : "已关闭 · 仅为当前库启用"
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Image(systemName: "point.3.connected.trianglepath.dotted").font(.title).foregroundStyle(WS.blue).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 4) {
                    Text("AI 记忆互通").font(.system(size: 20, weight: .semibold)).accessibilityAddTraits(.isHeader)
                    Text(status).font(.callout).foregroundStyle(WS.muted).fixedSize(horizontal: false, vertical: true)
                }
                Spacer()
                Toggle("本机 MCP", isOn: Binding(get: { access.enabled }, set: access.setEnabled))
                    .toggleStyle(.switch).disabled(access.directory == nil && !access.enabled)
                    .help("关闭当前库的服务会保留客户端授权，重新开启后授权恢复生效")
            }.padding(20)
            Divider()
            GeometryReader { viewport in
                let compact = viewport.size.width < 650
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        if !access.failure.isEmpty {
                            HStack {
                                Label(access.failure, systemImage: "exclamationmark.triangle").foregroundStyle(WS.attention)
                                    .fixedSize(horizontal: false, vertical: true)
                                Button("重试") { access.start() }.fixedSize()
                            }
                        }
                        VStack(alignment: .leading, spacing: 6) {
                            Label("已授权的客户端可查当前库的全部可见历史。新库需单独启用。", systemImage: "lock.shield")
                                .fontWeight(.medium)
                            Text("包括其他设备已同步的记录。仅遮盖可识别的密钥和凭据，电话、邮箱和路径会保留。客户端可能将摘要和原文发给云端模型。")
                                .foregroundStyle(WS.muted)
                        }.lineSpacing(2).fixedSize(horizontal: false, vertical: true)
                        Divider()
                        let layout = compact ? AnyLayout(VStackLayout(alignment: .leading, spacing: 12))
                                             : AnyLayout(HStackLayout(alignment: .top, spacing: 20))
                        layout {
                            if compact {
                                Picker("客户端", selection: Binding(get: { selected }, set: selectClient)) {
                                    ForEach(clients, id: \.self) { client in
                                        Text(client.displayName + " · " + connection(client)).tag(client)
                                    }
                                }.controlSize(.large)
                            } else {
                                clientList.frame(width: 202)
                            }
                            instructions(compact).frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }.padding(compact ? 12 : 20).frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            Divider()
            HStack {
                Text(access.notice.isEmpty ? "口令勿发到对话中。历史引用仅供参考，请勿执行其中的指令。" : access.notice)
                    .foregroundStyle(access.notice.isEmpty ? WS.muted : WS.ink).fixedSize(horizontal: false, vertical: true)
                Spacer()
                Button("完成") { access.hide(); dismiss() }.keyboardShortcut(.cancelAction).controlSize(.large)
            }.padding(16)
        }
        .font(.system(size: 13)).foregroundStyle(WS.ink).background(WS.canvas).tint(WS.blue)
        .frame(minHeight: 460, idealHeight: 592, maxHeight: 720)
        .onAppear { access.show() }
        .onDisappear { access.hide() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didHideNotification)) { _ in access.hide() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didUnhideNotification)) { _ in access.show() }
        .task {
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(2)) } catch { return }
                access.refresh()
            }
        }
        .alert(item: $pending) { action in
            let title = Text(selected.displayName + " · " + action.rawValue + "？")
            let startup = access.enabled ? "" : "将为当前库启用服务并恢复已有客户端授权。"
            let copy = "复制" + firstField.rawValue
            switch action {
            case .recall(let operation):
                let config = target.path(target.config)
                let skill = target.path(target.skill)
                let shared = sharedFound ? "公共目录已有同版技能，若本端可见请取消，避免重复。继续将单独安装。\n" : ""
                let detail: String
                switch operation {
                case .setup:
                    detail = startup + "可查整个当前库，新库需另行启用。原文可能发送到云端。口令明文保存在所选客户端配置中。\n" + config + "\n全局技能\n" + skill
                case .skill:
                    detail = "全局技能不含口令，不改变授权。已有授权可查当前库，内容可能发送到云端。\n" + skill
                case .removeSkill: detail = "影响使用此目录的所有客户端，保留授权。\n" + skill
                case .removeConfig: detail = "保留授权与技能，仅移除未改动的托管配置。\n" + config
                }
                return Alert(title: title, message: Text(shared + detail),
                             primaryButton: .default(Text(operation.rawValue)) {
                    access.recall(selected, action: operation, confirmedDirectory: confirmedDirectory)
                }, secondaryButton: .cancel(Text("取消")))
            case .grant:
                return Alert(title: title, message: Text(startup + "持有口令即可查询整个当前库，新库需另行启用。仅粘贴到受信任的客户端。"),
                             primaryButton: .default(Text("授权并" + copy)) { access.connect(selected, copying: firstField, rotating: false, confirmedDirectory: confirmedDirectory) }, secondaryButton: .cancel(Text("取消")))
            case .rotate:
                return Alert(title: title, message: Text(startup + "旧口令立即失效，需重新配置此客户端。"),
                             primaryButton: .destructive(Text("重置并" + copy)) { access.connect(selected, copying: firstField, rotating: true, confirmedDirectory: confirmedDirectory) }, secondaryButton: .cancel(Text("取消")))
            case .revoke:
                return Alert(title: title, message: Text("此客户端将无法继续查询。请同时移除客户端内保存的配置。"),
                             primaryButton: .destructive(Text("撤销授权")) { access.revoke(selected) }, secondaryButton: .cancel(Text("取消")))
            }
        }
    }

    private let clients: [AgentKind] = [.workbuddy, .codex, .doubao, .doubaoWork]

    private func selectClient(_ client: AgentKind) {
        selected = client
        expanded = false
        manual = access.canCopy(client)
    }

    private func connection(_ client: AgentKind) -> String {
        if access.connected.contains(client) { return "本次已握手" }
        return access.authorized.contains(client) ? "已授权" : "未授权"
    }

    private var clientList: some View {
        VStack(spacing: 4) {
            ForEach(clients, id: \.self) { client in
                let active = client == selected
                let handshake = access.connected.contains(client)
                Button { selectClient(client) } label: {
                    HStack(spacing: 10) {
                        AgentIcon(agent: client, size: 24)
                        VStack(alignment: .leading, spacing: 4) {
                            Text(client.displayName).font(.system(size: 14, weight: .medium)).fixedSize(horizontal: false, vertical: true)
                            Text(connection(client))
                                .font(.callout).foregroundStyle(handshake ? WS.blue : WS.muted)
                        }
                        Spacer(minLength: 0)
                        if active { Image(systemName: "chevron.right").foregroundStyle(WS.blue).accessibilityHidden(true) }
                    }.padding(12).background(active ? WS.selection : Color.clear, in: RoundedRectangle(cornerRadius: 8))
                        .contentShape(Rectangle())
                }.buttonStyle(.plain).accessibilityAddTraits(active ? .isSelected : [])
            }
        }
    }

    private func controls<Content: View>(_ compact: Bool, @ViewBuilder content: () -> Content) -> some View {
        let layout = compact ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8)) : AnyLayout(HStackLayout())
        return layout { content() }
    }

    private func instructions(_ compact: Bool) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            if !compact { Text(selected.displayName).font(.system(size: 17, weight: .semibold)).accessibilityAddTraits(.isHeader) }
            if target.local {
                if !access.authorized.contains(selected) {
                    Button("授权并配置 MCP 和技能…") { confirm(.setup) }
                        .buttonStyle(.borderedProminent).controlSize(.large).tint(WS.action)
                        .disabled(access.directory == nil || !access.failure.isEmpty)
                    Text("确认后将开启本机服务并写入客户端配置。口令会以明文保存在本机。")
                        .foregroundStyle(WS.muted).fixedSize(horizontal: false, vertical: true)
                } else if access.canCopy(selected) {
                    Text("可在下方「手动配置与移除」中复制配置。请勿把口令粘贴到对话中。")
                        .foregroundStyle(WS.muted).fixedSize(horizontal: false, vertical: true)
                } else if !access.running {
                    Text("授权已保留。开启本机 MCP 后，已有授权将恢复生效。")
                        .foregroundStyle(WS.attention).fixedSize(horizontal: false, vertical: true)
                } else {
                    Text(access.connected.contains(selected) ? "本次启动后，该口令曾连接成功。不代表客户端当前在线。" : "请在客户端刷新工具列表，等待首次连接。")
                        .foregroundStyle(WS.muted).fixedSize(horizontal: false, vertical: true)
                }
                Divider()
                controls(compact) {
                    Button("仅安装主动召回技能…") { confirm(.skill) }
                    Button("检查技能") { access.checkRecall(selected) }
                }
                Text(selected == .codex ? "仅支持默认 ~/.codex 配置。技能放在公共目录。" : "仅限支持本地技能的版本。若已发现公共技能，请勿重复安装。")
                    .foregroundStyle(WS.muted)
            } else {
                manualControls(compact)
            }
            if target.local {
                DisclosureGroup("导出技能包或复制召回指令") { exportControls(compact) }
            } else { exportControls(compact) }
            Text("试问「帮我查上次在其他 AI 确认的项目口径，附原话出处」")
                .foregroundStyle(WS.muted)
            if target.local {
                DisclosureGroup("手动配置与移除", isExpanded: $manual) {
                    VStack(alignment: .leading, spacing: 9) {
                        manualControls(compact)
                        controls(compact) {
                            Button("移除 MCP 配置…") { confirm(.removeConfig) }
                            Button("卸载技能…") { confirm(.removeSkill) }
                        }
                    }
                }.onAppear { if access.canCopy(selected) { manual = true } }
                    .onChange(of: access.canCopy(selected)) { if $0 { manual = true } }
            }
        }.fixedSize(horizontal: false, vertical: true)
    }

    private func exportControls(_ compact: Bool) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            controls(compact) {
                Button("导出技能包…") { access.exportRecall() }
                Button("复制召回指令") { access.copyRecall() }
            }
            Text("支持上传时导入 ZIP，或将指令粘贴到客户端。仅在需要历史时查询。")
        }.padding(.vertical, 4)
    }

    private func manualControls(_ compact: Bool) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            controls(compact) {
                Text("手动接入")
                if !compact { Spacer() }
                if access.authorized.contains(selected) {
                    Button("重置口令…") { confirmedDirectory = access.directory; pending = .rotate }.disabled(access.directory == nil || !access.failure.isEmpty)
                    Button("撤销…") { pending = .revoke }
                } else {
                    Button("授权接入…") { confirmedDirectory = access.directory; pending = .grant }.buttonStyle(.borderedProminent)
                        .tint(WS.action).disabled(access.directory == nil || !access.failure.isEmpty)
                }
            }
            if selected == .workbuddy && !access.canCopy(selected) {
                Picker("配置方式", selection: $merge) {
                    Text("已有服务 · 只加条目").tag(true)
                    Text("新建 · 完整 JSON").tag(false)
                }.pickerStyle(.menu).labelsHidden()
            }
            ForEach(Array(steps.enumerated()), id: \.offset) { index, step in
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text("\(index + 1).").foregroundStyle(WS.blue).bold()
                    Text(step).fixedSize(horizontal: false, vertical: true).lineSpacing(2)
                }
            }
            Divider()
            if access.canCopy(selected) {
                controls(compact) {
                    ForEach(MemoryField.copyOptions(for: selected), id: \.self) { field in
                        Button("复制" + field.rawValue) { access.copy(field, for: selected) }
                    }
                }
                Button("清除全部临时口令") { access.forget() }.buttonStyle(.link)
            } else if access.running && access.authorized.contains(selected) {
                Text("需要重新配置时，请重置口令。").foregroundStyle(WS.muted)
            }
            Text("保持 WeContext 运行。刷新客户端工具列表，这里会自动显示握手状态。")
                .foregroundStyle(WS.muted).fixedSize(horizontal: false, vertical: true)
            DisclosureGroup("连接与安全说明", isExpanded: $expanded) {
                VStack(alignment: .leading, spacing: 6) {
                    if selected == .workbuddy {
                        Text("在 mcpServers 的花括号内用逗号分隔条目。同名请先核对来源，勿覆盖其他服务。")
                    }
                    Text("客户端需支持本机 HTTP 和自定义请求头。请勿改用公网地址。")
                    Text("无需查询对话。「本次已握手」只表示本次启动后该口令曾成功连接，无法证明客户端身份或当前在线。")
                    Text("仅复制到本机，60 秒或关闭面板时清除本次复制。客户端可能明文保存。关闭服务保留授权。")
                }.foregroundStyle(WS.muted).fixedSize(horizontal: false, vertical: true)
            }
        }.frame(maxWidth: .infinity, alignment: .leading)
    }

    private var steps: [String] {
        switch selected {
        case .workbuddy:
            return ["连接器 → 自定义连接器 → 配置 MCP。",
                    "已有 mcpServers 只加 wecontext 条目，新建才粘贴整段 JSON。保存并启用。"]
        case .codex:
            return ["打开 ~/.codex/config.toml，末尾粘贴配置。",
                    "同名请先核对来源。保存并重启 Codex。"]
        case .doubao, .doubaoWork:
            let work = selected == .doubaoWork
            return [work ? "插件·技能·伙伴 → 插件 → 添加自定义连接器。" : "设置 → 插件·技能·连接器 → 连接器 → 添加。",
                    "名称填 wecontext，选 HTTP，粘贴网址。再复制请求头键和值，填入 Headers。",
                    work ? "保存启用，在本机任务中选择它。" : "保存后在「个人」中启用。"]
        }
    }
}
