import SwiftUI
import SyncCore

enum AppAppearance: String, CaseIterable {
    case system, light, dark

    var label: String {
        switch self {
        case .system: return "跟随系统"
        case .light: return "浅色"
        case .dark: return "深色"
        }
    }

    static let key = "appAppearance"
    static func load(from defaults: UserDefaults) -> Self {
        Self(rawValue: defaults.string(forKey: key) ?? "") ?? .system
    }

    // A nil appearance keeps AppKit's live inheritance, including title bars,
    // sheets, popovers and SwiftUI's colorScheme environment.
    @MainActor func apply() {
        switch self {
        case .system: NSApp.appearance = nil
        case .light: NSApp.appearance = NSAppearance(named: .aqua)
        case .dark: NSApp.appearance = NSAppearance(named: .darkAqua)
        }
    }
}

// Whether the session list shows the archived preview line. A local reading preference for every
// library on this Mac; only an explicit opt-in shows body text.
enum SessionPreviewVisibility {
    static let key = "showSessionPreview"
    static func load(from defaults: UserDefaults = .standard) -> Bool {
        defaults.bool(forKey: key)
    }
    static func store(_ shown: Bool, to defaults: UserDefaults = .standard) {
        defaults.set(shown, forKey: key)
    }
}

// How the continue button picks its client. "follow" is the absence of a remembered choice.
enum ContinuationPreference: Hashable, CaseIterable {
    case follow
    case fixed(AgentKind)

    static var allCases: [Self] { [.follow, .fixed(.workbuddy), .fixed(.codex)] }

    var title: String {
        switch self {
        case .follow: return "跟随对话来源"
        case .fixed(let agent): return agent.displayName
        }
    }

    var note: String {
        switch self {
        case .follow: return "按每段对话原来的客户端继续；豆包和豆包工作默认用 WorkBuddy。"
        case .fixed(let agent): return "始终用 \(agent.displayName)，可在会话底部随时切换。"
        }
    }
}
