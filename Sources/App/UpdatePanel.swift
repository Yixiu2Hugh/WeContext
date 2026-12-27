#if WECONTEXT_SPARKLE
import SwiftUI

enum UpdateScreen: Equatable {
    case checking
    case offer(version: String, notes: String)
    case progress(String, Int?, canCancel: Bool)
    case preparing(String)
    case waiting(String)
    case installing
    case retryQuit
    case restoreLibrary
    case interrupted(String)
    case message(String, String, retry: Bool)

    var title: String {
        switch self {
        case .checking: return "正在检查更新"
        case let .offer(version, _): return "WeContext \(version) 可用"
        case let .progress(label, _, _): return label
        case .preparing: return "正在等待资料库操作完成"
        case .waiting: return "更新已准备好"
        case .installing: return "正在安装更新并重启"
        case .retryQuit: return "正在等待 WeContext 退出"
        case .restoreLibrary: return "暂时不能退出"
        case .interrupted: return "更新已暂停"
        case let .message(label, _, _): return label
        }
    }

    var detail: String {
        switch self {
        case let .offer(_, notes): return notes
        case let .preparing(reason): return reason.replacingOccurrences(of: "自动重启", with: "继续更新")
        case let .waiting(reason): return reason
        case .installing: return "完成后会自动重新打开 WeContext。"
        case .retryQuit: return "请先处理未完成的操作，再重试退出。"
        case .restoreLibrary: return "请处理未完成的操作后重试。也可继续使用，再从菜单选择退出。退出后仍可能完成更新。"
        case let .interrupted(text), let .message(_, text, _): return text
        default: return ""
        }
    }

    var primary: String? {
        switch self {
        case .offer: return "立即更新并重启"
        case .interrupted: return "核对并退出"
        case .message(_, _, true): return "重试"
        case .retryQuit, .restoreLibrary: return "重试退出"
        case .message: return "好"
        default: return nil
        }
    }

    var secondary: String? {
        switch self {
        case .checking, .progress(_, _, true): return "取消"
        case .preparing, .waiting: return "取消更新"
        case .offer: return "稍后"
        case .restoreLibrary, .interrupted: return "继续使用"
        case .message(_, _, true): return "关闭"
        default: return nil
        }
    }

    var canClose: Bool {
        if case .message = self { return true }
        return secondary != nil
    }
}

/// Notes are always rendered as plain text. No web views, links or remote images.
struct UpdateView: View {
    let current: String
    let screen: UpdateScreen
    let accept: () -> Void
    let cancel: () -> Void
    var discardInstallation: (() -> Void)? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 12) {
                Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 52, height: 52)
                    .clipShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 4) {
                    Text(verbatim: screen.title).font(.title3.bold()).fixedSize(horizontal: false, vertical: true)
                    Text("当前版本 \(current)").foregroundStyle(.secondary)
                }
            }
            if !screen.detail.isEmpty {
                Text(verbatim: screen.detail).lineSpacing(4).fixedSize(horizontal: false, vertical: true)
            }
            switch screen {
            case let .progress(_, .some(percent), _):
                HStack {
                    ProgressView(value: Double(percent), total: 100).progressViewStyle(.linear)
                    Text("\(percent)%").monospacedDigit().foregroundStyle(.secondary)
                }
            case .checking, .progress, .installing:
                ProgressView().progressViewStyle(.linear)
            default: EmptyView()
            }
            if screen.primary != nil || screen.secondary != nil {
                HStack(spacing: 10) {
                    if case .interrupted = screen, let discardInstallation {
                        Button("取消更新", action: discardInstallation)
                    }
                    Spacer()
                    if let text = screen.secondary {
                        Button(text, action: cancel).keyboardShortcut(.cancelAction)
                    }
                    if let text = screen.primary {
                        Button(text, action: accept).keyboardShortcut(.defaultAction)
                            .buttonStyle(.borderedProminent)
                    }
                }
            }
        }
        .padding(.horizontal, 24).padding(.vertical, 20)
        .frame(width: 420, alignment: .leading)
        .background(Color(nsColor: .windowBackgroundColor))
        .tint(WS.action)
    }
}

@MainActor
final class UpdatePanel: NSObject, NSWindowDelegate {
    private let panel = NSPanel(contentRect: .zero, styleMask: [.titled, .closable],
                                backing: .buffered, defer: true)
    private var onClose: (() -> Void)?

    override init() {
        super.init()
        panel.title = "软件更新"
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.delegate = self
    }

    func present(_ view: UpdateView) {
        let host: NSHostingView<UpdateView>
        let visible = panel.isVisible
        if let existing = panel.contentView as? NSHostingView<UpdateView> {
            existing.rootView = view
            host = existing
        } else {
            host = NSHostingView(rootView: view)
            panel.contentView = host
        }
        panel.setContentSize(host.fittingSize)
        panel.standardWindowButton(.closeButton)?.isEnabled = view.screen.canClose
        onClose = view.screen.canClose ? view.cancel : nil
        if !visible && NSApp.activationPolicy() != .prohibited {
            panel.center()
            panel.makeKeyAndOrderFront(nil)
        }
    }

    func focus() {
        if NSApp.activationPolicy() != .prohibited { panel.makeKeyAndOrderFront(nil) }
    }
    func hide() {
        panel.orderOut(nil)
        panel.contentView = nil
        onClose = nil
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        onClose?()
        return false
    }
}
#endif
