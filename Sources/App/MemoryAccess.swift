import UniformTypeIdentifiers
import SwiftUI
import SyncCore

protocol MemoryServing: AnyObject {
    var endpoint: String { get }
    var authorized: Set<AgentKind> { get }
    var connected: Set<AgentKind> { get }
    func grant(_ client: AgentKind) throws -> String
    func revoke(_ client: AgentKind) throws
    func start(localDirectory: URL) throws
    func stop()
}

extension MemoryServer: MemoryServing {}

@MainActor final class MemoryClipboard {
    private let board: () -> NSPasteboard
    private var owned: (generation: Int, digest: String)?
    private var timer: Task<Void, Never>?

    init(board: @escaping () -> NSPasteboard = { .general }) {
        self.board = board
    }

    func clear() {
        timer?.cancel()
        timer = nil
        guard let owned else { return }
        self.owned = nil
        let target = board()
        guard target.changeCount == owned.generation,
              let value = target.string(forType: .string),
              SHA256Hex.hash(string: value) == owned.digest,
              target.changeCount == owned.generation else { return }
        target.clearContents()
    }

    func copy(_ value: String, lifetime: Duration = .seconds(60)) -> Bool {
        let item = NSPasteboardItem()
        guard item.setString(value, forType: .string),
              item.setData(Data(), forType: .init("org.nspasteboard.TransientType")),
              item.setData(Data(), forType: .init("org.nspasteboard.ConcealedType")) else { return false }
        let target = board()
        timer?.cancel()
        let generation = target.prepareForNewContents(with: .currentHostOnly)
        owned = (generation, SHA256Hex.hash(string: value))
        guard target.writeObjects([item]), target.changeCount == generation,
              target.string(forType: .string) == value else { clear(); return false }
        timer = Task { [weak self] in
            do { try await Task.sleep(for: lifetime) } catch { return }
            self?.clear()
        }
        return true
    }
}

enum MemoryField: String, CaseIterable {
    case json = "JSON 配置", toml = "TOML 配置", url = "服务器 URL", header = "请求头键", bearer = "请求头值"
    case entry = " wecontext 条目"

    static func copyOptions(for client: AgentKind) -> [Self] {
        fields(for: client) + (client == .workbuddy ? [.entry] : [])
    }

    static func fields(for client: AgentKind) -> [Self] {
        switch client {
        case .workbuddy: return [.json]
        case .codex: return [.toml]
        case .doubao, .doubaoWork: return [.url, .header, .bearer]
        }
    }

    func value(endpoint: String, token: String) throws -> String {
        let authorization = "Bearer " + token
        switch self {
        case .url: return endpoint
        case .header: return "Authorization"
        case .bearer: return authorization
        case .json, .entry:
            let config: [String: Any] = ["type": "streamableHttp", "url": endpoint, "headers": ["Authorization": authorization]]
            if self == .entry {
                let data = try JSONSerialization.data(withJSONObject: config,
                                                      options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
                return "\"wecontext\": " + String(decoding: data, as: UTF8.self)
            }
            let data = try JSONSerialization.data(withJSONObject: ["mcpServers": ["wecontext": config]],
                                                  options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
            return String(decoding: data, as: UTF8.self)
        case .toml:
            func quote(_ value: String) throws -> String {
                let encoder = JSONEncoder()
                encoder.outputFormatting = .withoutEscapingSlashes
                return String(decoding: try encoder.encode(value), as: UTF8.self)
            }
            return """
            [mcp_servers.wecontext]
            url = \(try quote(endpoint))
            http_headers = { Authorization = \(try quote(authorization)) }
            """
        }
    }
}

@MainActor final class MemoryAccess: ObservableObject {
    private let defaults: UserDefaults
    private let server: MemoryServing
    private let clipboard: MemoryClipboard
    private var tokens = [AgentKind: String]()
    private var visible = false
    private static let key = "memoryMCPEnabled"

    @Published private(set) var enabled: Bool
    @Published private(set) var directory: URL?
    @Published private(set) var running = false
    @Published private(set) var authorized = Set<AgentKind>()
    @Published private(set) var connected = Set<AgentKind>()
    @Published private(set) var failure = ""
    @Published private(set) var notice = ""
    var endpoint: String { server.endpoint }

    init(defaults: UserDefaults, service: MemoryServing? = nil, clipboard: MemoryClipboard? = nil) {
        self.defaults = defaults
        enabled = defaults.bool(forKey: Self.key)
        self.clipboard = clipboard ?? MemoryClipboard()
        let state = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("com.wshoto.ai-conversation-sync/memory-mcp")
        server = service ?? MemoryServer(stateDirectory: state)
    }

    // AppModel supplies a device folder scoped by the confirmed physical
    // library and its path. Keep existing explicit choices for migrated folders.
    private var preparedDirectory: URL?
    private var consentKey: String? {
        preparedDirectory.map { "memory.migrated.v1." + SHA256Hex.hash(string: $0.standardizedFileURL.path) }
    }

    func setDirectory(_ next: URL?, deferUntilRequested: Bool = false) {
        guard preparedDirectory != next || next == nil && enabled else { return }
        stop()
        preparedDirectory = next
        enabled = consentKey.map { defaults.bool(forKey: $0) } ?? false
        // A cache-only reader can opt into MCP without first allowing imports.
        directory = deferUntilRequested && !visible && !enabled ? nil : next
        start()
    }

    func setEnabled(_ value: Bool) {
        guard value != enabled, let consentKey else { return }
        if value {
            guard let preparedDirectory, LocalStateStore.readable(preparedDirectory) else {
                notice = "资料库已切换，请重新确认。"
                return
            }
        }
        defaults.set(value, forKey: consentKey)
        if value { directory = preparedDirectory }
        enabled = value
        if value { start() } else { stop() }
    }

    func start() {
        guard enabled, !running, let directory, let consentKey, defaults.bool(forKey: consentKey),
              LocalStateStore.readable(directory) else { return }
        do {
            try server.start(localDirectory: directory)
            running = true
            failure = ""
            refresh()
        } catch {
            server.stop()
            let reason = (error as? LocalizedError)?.errorDescription ?? "请检查端口和本机目录权限。"
            failure = "未能启动本机服务（19327）。" + reason
        }
    }

    private func stop() {
        if running { server.stop() }
        running = false
        failure = ""
        connected = []
        forget()
    }

    func show() {
        visible = true
        if preparedDirectory == nil { enabled = false }
        directory = preparedDirectory
        authorized = server.authorized
        refresh()
    }

    func hide() {
        visible = false
        forget()
    }

    func forget() {
        tokens.removeAll()
        clipboard.clear()
        notice = ""
    }

    func refresh() {
        guard visible, running else { return }
        let current = server.connected.intersection(authorized)
        if connected != current { connected = current }
    }

    func canCopy(_ client: AgentKind) -> Bool {
        visible && running && authorized.contains(client) && tokens[client] != nil
    }

    func connect(_ client: AgentKind, copying field: MemoryField, rotating: Bool, confirmedDirectory: URL?) {
        guard confirmedDirectory == directory else {
            notice = "资料库已切换，请重新确认。"
            return
        }
        connect(client, copying: field, rotating: rotating)
    }

    func connect(_ client: AgentKind, copying field: MemoryField, rotating: Bool) {
        guard visible, directory != nil, authorized.contains(client) == rotating,
              MemoryField.copyOptions(for: client).contains(field) else { return }
        if !enabled { setEnabled(true) }
        guard running else { return }
        grant(client, rotating: rotating)
        if canCopy(client) { copy(field, for: client) }
    }

    func grant(_ client: AgentKind, rotating: Bool) {
        guard visible, running, authorized.contains(client) == rotating else { return }
        do {
            let token = try server.grant(client)
            clipboard.clear()
            tokens[client] = token
            authorized = server.authorized
            refresh()
            notice = "\(client.displayName) 已授权，请复制配置。"
        } catch {
            authorizationFailure("未能保存 \(client.displayName) 的授权。")
        }
    }

    func revoke(_ client: AgentKind) {
        guard visible, authorized.contains(client) else { return }
        do {
            try server.revoke(client)
            clipboard.clear()
            tokens[client] = nil
            authorized = server.authorized
            connected.remove(client)
            notice = "已撤销 \(client.displayName) 的授权。"
        } catch {
            authorizationFailure("撤销失败，\(client.displayName) 的旧口令可能仍有效。")
        }
    }

    private func authorizationFailure(_ message: String) {
        setEnabled(false)
        authorized = server.authorized
        notice = message + "服务已关闭，请检查本机目录权限，重启 WeContext 后核对授权。"
    }

    func copy(_ field: MemoryField, for client: AgentKind) {
        guard canCopy(client), let token = tokens[client], MemoryField.copyOptions(for: client).contains(field) else { return }
        guard let text = try? field.value(endpoint: endpoint, token: token), clipboard.copy(text) else {
            notice = "复制失败，请重试。"
            return
        }
        notice = "已复制 \(client.displayName) 的\(field.rawValue)，60 秒后清除。"
    }
}

extension MemoryAccess {
    func recall(_ client: AgentKind, action: RecallAction, confirmedDirectory: URL?) {
        guard visible, directory == confirmedDirectory else {
            notice = "资料库已切换，请重新确认。"
            return
        }
        let target = RecallInstall(client: client)
        let wasEnabled = enabled
        var attempted = false
        var issued = false
        do {
            switch action {
            case .removeSkill, .removeConfig:
                try target.remove(skillOnly: action == .removeSkill)
                notice = action == .removeSkill ? "已卸载技能，授权不变。" : "已移除 MCP 配置，授权和技能不变。"
                return
            case .skill:
                let existed = target.installed()
                try target.install(endpoint: endpoint, grant: nil)
                notice = (existed ? "已有相同技能。" : "已安装技能。") + "授权不变，请在客户端检查是否可用。"
                return
            case .setup:
                guard directory != nil, target.local, !server.authorized.contains(client),
                      !authorized.contains(client) else { throw RecallError.conflict }
                try target.install(endpoint: endpoint) {
                    guard !self.server.authorized.contains(client) else { throw RecallError.conflict }
                    if !self.enabled { self.setEnabled(true) }
                    guard self.running else { throw RecallError.unsafe }
                    attempted = true
                    let token = try self.server.grant(client)
                    issued = true
                    return token
                }
                authorized = server.authorized
                refresh()
                notice = "已写入 MCP 和技能。请刷新客户端并试问，尚未验证召回。"
            }
        } catch {
            if attempted && !issued {
                authorizationFailure("新授权保存失败，请核对授权和技能文件。")
                return
            }
            if issued {
                do { try server.revoke(client) }
                catch { authorizationFailure("新授权撤销失败，请手动撤销。"); return }
            }
            if !wasEnabled && enabled { setEnabled(false) }
            authorized = server.authorized
            if (error as? RecallError) == .rollback {
                notice = "技能回滚失败，请检查文件。"
            } else if action == .setup {
                let path = client == .codex ? "实际 CODEX_HOME 下的 config.toml（默认 ~/.codex/config.toml）" : "~/.workbuddy/mcp.json"
                let reason: String
                switch error as? RecallError {
                case .tomlSyntax(let line): reason = "第\(line) 行有重复定义、语法错误或暂不支持的 TOML 结构。"
                case .mcpConflict: reason = "已有同名 MCP 或 mcp_servers 无法安全追加。"
                case .tomlEncoding: reason = "配置不是有效 UTF-8 或含非法控制字符。"
                case .customHome: reason = "检测到自定义 CODEX_HOME，仅支持自动写入默认目录。"
                default: reason = ""
                }
                notice = "未自动配置。\(reason)展开「手动配置与移除」，核对\(path)的权限和同名项，按提示接入。已有 MCP 可仅安装技能，不重置授权。"
            } else {
                let path = action == .removeConfig ? target.config : target.skill
                notice = "未更改文件。请核对 ~/\(path) 的权限、内容和来源，勿覆盖已有修改。"
            }
        }
    }

    func checkRecall(_ client: AgentKind) {
        guard visible else { return }
        if RecallInstall(client: client).installed() {
            notice = "本端目录已有相同技能。请在客户端试问，确认是否生效。"
        } else if client == .workbuddy && RecallInstall(client: .codex).installed() {
            notice = "公共目录已有相同技能。请先检查本端能否发现，连接状态需另行核实。"
        } else {
            notice = "未发现同版技能或目录不可读。"
        }
    }

    func copyRecall() {
        guard visible else { return }
        notice = clipboard.copy(String(decoding: RecallPayload.markdown, as: UTF8.self)) ? "已复制召回指令，60 秒后清除。" : "复制失败。"
    }

    func exportRecall() {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "wecontext-recall.zip"
        panel.allowedContentTypes = [.zip]
        panel.begin { [weak self] result in
            guard result == .OK, let url = panel.url else { return }
            do {
                try RecallPayload.archive.write(to: url, options: .withoutOverwriting)
                self?.notice = "已导出，请在支持的版本中上传技能。"
            } catch { self?.notice = "未导出，请选用新的文件名。" }
        }
    }
}

enum RecallAction: String {
    case setup = "授权并配置", skill = "仅安装技能", removeSkill = "卸载技能", removeConfig = "移除 MCP 配置"
}
