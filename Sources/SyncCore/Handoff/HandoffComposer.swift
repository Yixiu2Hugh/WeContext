import Foundation


/// Builds the continuation text and decides whether a safe, local-only prefill is possible.
/// Never sends anything: the user always presses send in the target client.
public enum HandoffComposer {
    public static let readingInstruction = """
    请先阅读以下文件夹中的 HANDOFF.md，结合本次任务需求按需查看 conversation.md 和相关附件，了解历史对话背景，然后处理我本次提出的需求。
    """
    /// The composer line the receiving user types after; always the exact tail of the prompt with nothing after it.
    public static let continuationMarker = "本次想继续的内容："

    public struct Prompt: Sendable, Hashable {
        public var text: String
        public var sessionFolder: URL
        public var agent: AgentKind
    }

    public enum Readiness: Sendable, Hashable {
        case ready
        case notInstalled(agent: AgentKind)
        case versionIncomplete
        case folderMissing
        case originProjectUnavailable(originalPath: String)
    }

    /// Prefill only when the latest complete version is on this Mac and readable.
    public static func readiness(for loaded: LoadedSession?, agent: AgentKind, installedAgents: Set<AgentKind>) -> Readiness {
        guard installedAgents.contains(agent) else { return .notInstalled(agent: agent) }
        guard let loaded else { return .versionIncomplete }
        guard FileManager.default.fileExists(atPath: loaded.handoffURL.path) else { return .folderMissing }
        if loaded.session.completeness == .partial || loaded.fallback { return .versionIncomplete }
        return .ready
    }

    public static func prompt(for loaded: LoadedSession, agent: AgentKind) -> Prompt {
        Prompt(text: compose(folder: loaded.directory), sessionFolder: loaded.directory, agent: agent)
    }

    /// Layout, exactly: instruction, blank line, absolute folder path on its own line (trailing `/` kept),
    /// blank line, continuation marker with nothing after it so the caret lands where the user types.
    public static func compose(folder: URL) -> String {
        readingInstruction + "\n\n" + Self.folderLine(folder) + "\n\n" + continuationMarker
    }

    /// The real, complete version directory as an absolute path with a trailing slash.
    public static func folderLine(_ folder: URL) -> String {
        let path = folder.path
        return path.hasSuffix("/") ? path : path + "/"
    }

    /// True when the text ends exactly at the continuation marker with no trailing newline or whitespace.
    public static func endsAtContinuationMarker(_ text: String) -> Bool {
        text.hasSuffix(continuationMarker) && text.dropLast(continuationMarker.count).hasSuffix("\n\n")
    }

    /// Index just after the marker, so a client can place the caret where the user's own words begin.
    public static func insertionIndex(in text: String) -> String.Index? {
        guard endsAtContinuationMarker(text) else { return nil }
        return text.endIndex
    }

    // MARK: Codex

    /// `codex://threads/new?prompt=` is the only link shape used. The workspace is never changed:
    /// no `path` parameter is ever set, so the new thread opens in whatever the user has now.
    public static func codexURL(for prompt: Prompt) -> URL? {
        var components = URLComponents()
        components.scheme = "codex"
        components.host = "threads"
        components.path = "/new"
        let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        guard let encoded = prompt.text.addingPercentEncoding(withAllowedCharacters: allowed) else { return nil }
        components.percentEncodedQuery = "prompt=" + encoded
        guard let url = components.url, url.absoluteString.hasPrefix("codex://threads/new?prompt=") else { return nil }
        // Guard: never carry a workspace path.
        if let query = components.queryItems, query.contains(where: { $0.name == "path" || $0.name == "cwd" }) { return nil }
        return url
    }

    public static func decodedPrompt(from url: URL) -> String? {
        guard url.scheme == "codex", url.host == "threads", url.path == "/new" else { return nil }
        guard let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems else { return nil }
        guard items.count == 1, items[0].name == "prompt" else { return nil }
        return items[0].value
    }

    // MARK: WorkBuddy

    public enum WorkBuddyDecision: Sendable, Hashable {
        /// The target is a confirmed blank new-task composer; prefill is allowed after the user clicks.
        case prefillAllowed
        /// The composer already holds a draft; nothing is typed and a manual path is offered.
        case refusedDraftPresent
        /// The focused target could not be confirmed as a blank new-task composer.
        case refusedUnverifiedTarget
    }

    public static func workBuddyDecision(targetVerifiedBlank: Bool, composerEmpty: Bool) -> WorkBuddyDecision {
        guard targetVerifiedBlank else { return .refusedUnverifiedTarget }
        guard composerEmpty else { return .refusedDraftPresent }
        return .prefillAllowed
    }

    /// Manual fallback shown whenever automatic prefill is refused or cannot be verified.
    public static func manualFallbackInstructions(agent: AgentKind) -> String {
        switch agent {
        case .codex:
            return "在 Codex 中新建会话，粘贴下面的说明和路径，确认后自行发送。"
        case .doubao, .doubaoWork: return manualFallbackInstructions(agent: .workbuddy)
        case .workbuddy:
            return "在 WorkBuddy 中新建任务，粘贴下面的说明和路径，确认后自行发送。"
        }
    }
}

public struct Destination {
    private let defaults: UserDefaults
    private let key = "continuationTarget"
    public init(defaults: UserDefaults = .standard) { self.defaults = defaults }
    public var choice: AgentKind? {
        defaults.string(forKey: key).flatMap(AgentKind.init(rawValue:)).flatMap { AgentKind.continuationTargets.contains($0) ? $0 : nil }
    }
    public func select(_ agent: AgentKind) { guard AgentKind.continuationTargets.contains(agent) else { return }; defaults.set(agent.rawValue, forKey: key) }
    public func resolve(_ original: AgentKind) -> AgentKind { choice ?? (AgentKind.continuationTargets.contains(original) ? original : .workbuddy) }
}
