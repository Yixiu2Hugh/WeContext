import Combine
import SwiftUI
import SyncCore
import QuickLook

func copyText(_ text: String) {
    NSPasteboard.general.clearContents()
    NSPasteboard.general.setString(text, forType: .string)
}

struct DetailView: View {
    @EnvironmentObject var model: AppModel
    @State private var preview: URL?
    @State private var info = false
    @State private var showPrompt = false

    var body: some View {
        VStack(spacing: 0) {
            if let row = model.selected {
                header(row)
                if row.agent.isDoubaoTask {
                    Text(AgentKind.taskNote).foregroundStyle(WS.muted)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 20).padding(.bottom, 8)
                }
                Rectangle().fill(WS.line).frame(height: 1)
                if let loaded = model.loaded {
                    if loaded.fallback || loaded.version < row.version {
                        HStack {
                            Label("新版尚未就绪，当前显示 v\(loaded.version)", systemImage: "clock")
                            Spacer()
                            if model.opening { ProgressView().controlSize(.small) }
                            else { retry(row) }
                        }.padding(.horizontal, 20).padding(.vertical, 8).background(WS.surface)
                    }
                    if loaded.session.completeness == .partial || !loaded.session.issues.isEmpty {
                        Label("原记录仍在追加或有损坏行，仅显示已确认的内容。", systemImage: "exclamationmark.triangle")
                            .padding(.horizontal, 20).padding(.vertical, 8)
                    }
                    // Identity follows the conversation itself, not only its
                    // folder: the same folder at a new version, or the same
                    // folder seen for another device, is a different transcript
                    // and must not inherit the previous rows, file links or
                    // scroll state.
                    // The transcript gets only the reading state it shows and acts on, and
                    // skips its body while that state and the snapshot are unchanged, so an
                    // import's progress no longer re-runs it. Each action reads the model
                    // when tapped, never a row kept from when this body ran.
                    Transcript(loaded: loaded, preview: $preview, reloads: model.$loaded.dropFirst().eraseToAnyPublisher(),
                               state: ReaderState(deviceID: model.selected?.deviceID ?? "",
                                                  local: model.selected?.deviceID == model.device.id,
                                                  keyword: model.keyword, jump: model.jump, busy: model.busy,
                                                  folder: model.selected?.folder),
                               actions: ReaderActions(download: { if let row = model.selected { model.select(row, download: true) } },
                                                      approve: { model.approve($0) }),
                               positions: ReadingPositions(restore: { model.readingPositions[$0] },
                                                           save: { model.readingPositions[$0] = $1 }))
                        .equatable()
                        .id("\(loaded.session.id)|\(loaded.version)|\(loaded.directory.path)|\(model.selected?.deviceID ?? "")")
                    Rectangle().fill(WS.line).frame(height: 1)
                    if !model.targetStatus.isEmpty {
                        HStack(spacing: 8) {
                            Text(verbatim: model.targetStatus).font(.system(size: 13)).foregroundStyle(WS.ink)
                                .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                            Spacer(minLength: 0)
                            if model.needsAccess {
                                Button("请求权限") { Client.requestAccess() }
                            }
                            Button { model.targetStatus = "" } label: { Image(systemName: "xmark").frame(width: 24, height: 24) }
                                .buttonStyle(ReaderQuietStyle()).help("关闭提示").accessibilityLabel("关闭提示").fixedSize()
                        }.padding(.horizontal, 18).padding(.vertical, 8).background(WS.surface)
                    }
                    HStack(spacing: 8) {
                        Button { showPrompt.toggle() } label: {
                            Label("查看交接内容", systemImage: "doc.text.magnifyingglass")
                        }.buttonStyle(.link).fixedSize()
                            .popover(isPresented: $showPrompt) {
                                HandoffPreview(prompt: HandoffComposer.prompt(for: loaded, agent: model.target))
                            }
                        Spacer(minLength: 0)
                        Text(model.targetStatus.isEmpty ? "预填说明和本机路径，不自动发送" : "如需粘贴，请先确认新任务为空")
                            .foregroundStyle(WS.muted).multilineTextAlignment(.trailing).fixedSize(horizontal: false, vertical: true)
                    }.font(.system(size: 12)).padding(.horizontal, 18).padding(.top, 8)
                    HStack(spacing: 10) {
                        Button { NSWorkspace.shared.activateFileViewerSelecting([loaded.handoffURL]) } label: {
                            Image(systemName: "folder").frame(width: 28, height: 28)
                        }.buttonStyle(ReaderQuietStyle()).help("在 Finder 中查看交接说明").accessibilityLabel("定位交接说明")
                        Button("复制说明") { model.continueDialog(copyOnly: true) }
                            .disabled(model.opening || model.handoff).fixedSize().help("复制交接提示词和本机路径")
                        Spacer(minLength: 0)
                        DestinationMenu().disabled(model.handoff)
                        Button { model.continueDialog() } label: {
                            Label(model.handoff ? "处理中…" : "继续对话", systemImage: "arrow.up.forward").font(.system(size: 14, weight: .medium))
                        }.buttonStyle(ReaderPrimaryStyle()).controlSize(.large)
                            .layoutPriority(1)
                            .accessibilityLabel("用 \(model.target.displayName) 继续对话")
                            .accessibilityHint("预填交接说明和本机路径，由你确认发送")
                            .disabled(model.opening || model.handoff).help("前往所选客户端并预填本机交接路径，不自动发送")
                    }.padding(.horizontal, 16).padding(.top, 7).padding(.bottom, 10)
                } else if model.opening {
                    ProgressView("正在读取本机记录…").frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    VStack(spacing: 16) {
                        if model.offline {
                            placeholder("icloud.slash", "资料库离线", "本机暂时读不到这段对话。请检查资料库文件夹，恢复连接后再下载。")
                            Button("重试读取") { model.select(row) }.help("优先读取本机缓存，不请求下载")
                        } else {
                            placeholder("icloud.and.arrow.down", "此版本尚未就绪", "请检查归档目录和网络连接，再下载这段对话。")
                        }
                        retry(row)
                    }.frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            } else {
                placeholder("bubble.left.and.bubble.right", "选择一段对话", "从左侧选择记录，回看答复或在其他客户端继续。")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }.font(.system(size: 13)).foregroundStyle(WS.ink).background(WS.canvas).tint(WS.blue)
            .quickLookPreview($preview)
            .onChange(of: model.selected?.id) { _ in preview = nil; info = false; showPrompt = false }
            .onChange(of: model.loaded?.directory) { _ in showPrompt = false }
    }

    private func retry(_ row: SessionSummary) -> some View {
        Button("下载并重试") { model.select(row, download: true) }.fixedSize()
    }

    private func placeholder(_ icon: String, _ title: String, _ hint: String) -> some View {
        VStack(spacing: 8) {
            Image(systemName: icon).font(.system(size: 36, weight: .light)).foregroundStyle(WS.blue).padding(.bottom, 8)
            Text(title).font(.system(size: 18, weight: .semibold))
            Text(hint).foregroundStyle(WS.muted).multilineTextAlignment(.center)
        }.padding(.horizontal, 24)
    }

    private func header(_ row: SessionSummary) -> some View {
        HStack(alignment: .top, spacing: 12) {
            VStack(alignment: .leading, spacing: 8) {
                Text(verbatim: row.title).font(.system(size: 18, weight: .semibold)).lineLimit(2).help(row.title)
                    .accessibilityAddTraits(.isHeader)
                HStack(spacing: 8) {
                    Label { Text(row.agent.displayName) } icon: { AgentIcon(agent: row.agent) }.fixedSize()
                    Text("·")
                    Text(verbatim: row.deviceName).truncationMode(.middle)
                }.lineLimit(1).foregroundStyle(WS.muted)
            }
            Spacer(minLength: 0)
            Button { info.toggle() } label: {
                Image(systemName: "info.circle").font(.system(size: 16)).frame(width: 28, height: 28)
            }.buttonStyle(ReaderQuietStyle()).help("查看版本、项目和归档统计").accessibilityLabel("对话信息")
                .popover(isPresented: $info) {
                    VStack(alignment: .leading, spacing: 12) {
                        Text(verbatim: row.title).font(.headline).lineLimit(4)
                        Text("\(row.deviceName) · \(row.agent.displayName)")
                        Text("版本 v\(model.loaded?.version ?? row.version) · \(row.status)")
                        Text(verbatim: row.project ?? "项目未知").lineLimit(6).truncationMode(.middle).help(row.project ?? "")
                        if let s = model.loaded?.session {
                            Text("\(s.messages.count) 条消息 · \(s.toolCalls.count) 次调用 · \(s.fileChanges.count) 个变更 · 遮盖 \(s.redactionCount) 处")
                        }
                    }.textSelection(.enabled).padding(20).frame(width: 320, alignment: .leading)
                }
        }.padding(.horizontal, 20).padding(.vertical, 14)
    }
}

struct HandoffPreview: View {
    let prompt: HandoffComposer.Prompt
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("交接给 \(prompt.agent.displayName)").font(.headline).accessibilityAddTraits(.isHeader)
            Text("发送后，客户端可按说明读取本机原文和附件，内容可能传给云端模型。")
                .foregroundStyle(WS.muted).fixedSize(horizontal: false, vertical: true)
            Divider()
            ScrollView {
                Text(verbatim: prompt.text)
                    .textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
            }.frame(height: 200)
        }.lineSpacing(2).padding(16).frame(width: 380)
    }
}

struct DestinationMenu: View {
    @EnvironmentObject var model: AppModel
    var body: some View {
        Menu {
            Picker("续聊偏好", selection: Binding(get: { model.choices }, set: { value in
                if let value { model.chooseTarget(value) } else { model.followSource() }
            })) {
                Text("跟随对话来源").tag(Optional<AgentKind>.none)
                ForEach(AgentKind.continuationTargets, id: \.self) { agent in
                    Label { Text(agent.displayName) } icon: { AgentIcon(agent: agent) }.tag(Optional(agent))
                }
            }.pickerStyle(.inline)
            Divider()
            Button("只打开客户端") { model.continueDialog(paste: false) }
                .disabled(model.opening)
        } label: {
            Label { Text(model.target.displayName) } icon: { AgentIcon(agent: model.target) }
        }.fixedSize().controlSize(.large).tint(WS.blue).help("切换继续对话的客户端，下次沿用此选择；跟随对话来源则按每段对话的来源决定")
            .accessibilityLabel("续聊客户端，\(model.target.displayName)")
            .accessibilityValue(model.choices == nil ? "跟随对话来源" : "固定客户端")
    }
}

private struct ReaderPrimaryStyle: ButtonStyle {
    @Environment(\.isEnabled) private var enabled
    func makeBody(configuration: Configuration) -> some View {
        Face(label: configuration.label, pressed: configuration.isPressed).opacity(enabled ? 1 : 0.55)
    }
    private struct Face: View {
        let label: ButtonStyleConfiguration.Label
        let pressed: Bool
        @State private var hovered = false
        var body: some View {
            label.fixedSize().padding(.horizontal, 14).frame(height: 34).foregroundStyle(.white)
                .background(WS.action, in: RoundedRectangle(cornerRadius: 8))
                .brightness(pressed ? -0.12 : hovered ? -0.05 : 0)
                .onHover { hovered = $0 }
        }
    }
}
