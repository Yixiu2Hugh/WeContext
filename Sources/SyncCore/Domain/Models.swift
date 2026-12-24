import Foundation

public enum AgentKind: String, Codable, CaseIterable, Sendable, Hashable {
    case workbuddy = "WorkBuddy"
    case codex = "Codex"

    case doubao = "Doubao"
    case doubaoWork = "DoubaoWork"
    public static let continuationTargets: [AgentKind] = [.workbuddy, .codex]
    public var displayName: String { self == .doubao ? "豆包" : self == .doubaoWork ? "豆包工作" : rawValue }
}

public enum MessageRole: String, Codable, Sendable, Hashable {
    case user, assistant
}

public struct TextSegment: Codable, Sendable, Hashable {
    public var text: String
    public init(text: String) { self.text = text }
}

public struct AttachmentRef: Codable, Sendable, Hashable, Identifiable {
    /// Legacy copies kept separately from the derived source positions.
    public var isStandaloneCopy: Bool {
        archivedRelativePath != nil && !(id.utf8.count == 64 && id.utf8.allSatisfy {
            (48...57).contains($0) || (97...102).contains($0)
        })
    }

    public var id: String
    public var name: String
    public var kind: String
    public var mime: String?
    public var size: Int?
    /// Absolute path on the Mac that performed the import. Reference only; never written for other devices.
    public var sourcePath: String?
    /// Inline image bytes decoded from the source record (not written to manifest.json).
    public var embeddedData: Data?
    public var archivedRelativePath: String?
    public var availability: AttachmentAvailability
    public var needsConfirmation: Bool
    /// nil for a plain attachment (the original behaviour). "input" or "output" only when the
    /// user opted that category in and the event could be classified without guessing.
    public var category: String?
    /// nil for a plain attachment. For file sync: synced, tooLarge, missing, pending.
    public var syncStatus: String?

    public enum AttachmentAvailability: String, Codable, Sendable, Hashable {
        case archived, missing, tooLarge, sensitivePending, embedded
    }

    public init(id: String, name: String, kind: String, mime: String? = nil, size: Int? = nil,
                sourcePath: String? = nil, embeddedData: Data? = nil,
                archivedRelativePath: String? = nil, availability: AttachmentAvailability,
                needsConfirmation: Bool = false, category: String? = nil, syncStatus: String? = nil) {
        self.id = id
        self.name = name
        self.kind = kind
        self.mime = mime
        self.size = size
        self.sourcePath = sourcePath
        self.embeddedData = embeddedData
        self.archivedRelativePath = archivedRelativePath
        self.availability = availability
        self.needsConfirmation = needsConfirmation
        self.category = category
        self.syncStatus = syncStatus
    }
}

public struct Message: Codable, Sendable, Hashable, Identifiable {
    public var id: String
    public var role: MessageRole
    /// Event time from the source record. nil when the source carries none; never substituted.
    public var sentAt: Date?
    public var text: String
    public var attachments: [AttachmentRef]
    /// Original, unresolved slots only. Empty seals an interrupted adoption.
    public var pendingLegacySlots: [String: String]?
    /// A lone pending source is not an additional archive link. Retain its
    /// safe display fields separately so the reader can still offer approval.
    public var pendingSource: AttachmentRef?
    public var displayedAttachments: [AttachmentRef] {
        if let pendingSource, pendingSource.archivedRelativePath == nil, pendingSource.sourcePath == nil,
           pendingSource.embeddedData == nil, pendingSource.availability != .archived,
           pendingLegacySlots?[pendingSource.id] == pendingSource.name,
           !attachments.contains(where: { $0.id == pendingSource.id }) {
            return [pendingSource] + attachments
        }
        return attachments
    }
    public var phase: String?

    public init(id: String, role: MessageRole, sentAt: Date?, text: String,
                attachments: [AttachmentRef] = [], phase: String? = nil) {
        self.id = id
        self.role = role
        self.sentAt = sentAt
        self.text = text
        self.attachments = attachments
        self.phase = phase
    }
}

public struct ToolCall: Codable, Sendable, Hashable, Identifiable {
    public var id: String
    public var callID: String
    public var name: String
    public var arguments: String?
    public var output: String?
    public var status: ToolStatus
    public var startedAt: Date?
    public var completedAt: Date?
    public var parentMessageID: String?

    public enum ToolStatus: String, Codable, Sendable, Hashable {
        case pending, success, error, unknown
    }

    public init(id: String, callID: String, name: String, arguments: String? = nil, output: String? = nil,
                status: ToolStatus, startedAt: Date? = nil, completedAt: Date? = nil, parentMessageID: String? = nil) {
        self.id = id
        self.callID = callID
        self.name = name
        self.arguments = arguments
        self.output = output
        self.status = status
        self.startedAt = startedAt
        self.completedAt = completedAt
        self.parentMessageID = parentMessageID
    }
}

public struct FileChange: Codable, Sendable, Hashable, Identifiable {
    public var id: String
    public var path: String
    public var kind: String
    public var diff: String?
    public var content: String?
    public var changedAt: Date?
    /// Relative to the version directory ("files/<sha256>.<ext>") when an add/update change
    /// referenced a file that was copied. nil when not synced.
    public var artifactPath: String?
    /// nil when output sync is off for this change. synced always has a path; tooLarge,
    /// missing and pending never do.
    public var artifactStatus: String?

    public init(id: String, path: String, kind: String, diff: String? = nil, content: String? = nil, changedAt: Date? = nil,
                artifactPath: String? = nil, artifactStatus: String? = nil) {
        self.id = id
        self.path = path
        self.kind = kind
        self.diff = diff
        self.content = content
        self.changedAt = changedAt
        self.artifactPath = artifactPath
        self.artifactStatus = artifactStatus
    }
}

/// Opt-in file sync. Both categories default to off, which is exactly the pre-existing
/// behaviour of `includeAttachments`: only attachments the old pipeline already copied.
public struct FileSyncOptions: Codable, Sendable, Hashable {
    public var input: Bool
    public var output: Bool

    public init(input: Bool = false, output: Bool = false) {
        self.input = input
        self.output = output
    }

    public static let none = FileSyncOptions()

    /// Per-file ceiling, the same one the attachment pipeline applies.
    public static let limitBytes = 50 * 1024 * 1024
    /// Ready-made wording for the UI so the number is never hard-coded twice.
    public static let limitDescription = "50 MB"
    public var isEnabled: Bool { input || output }
}

public struct SessionUsage: Codable, Sendable, Hashable {
    public var inputTokens: Int?
    public var outputTokens: Int?
    public var cachedTokens: Int?
    public var reasoningTokens: Int?
    public var totalTokens: Int?
    public var contextWindow: Int?

    public init(inputTokens: Int? = nil, outputTokens: Int? = nil, cachedTokens: Int? = nil,
                reasoningTokens: Int? = nil, totalTokens: Int? = nil, contextWindow: Int? = nil) {
        self.inputTokens = inputTokens
        self.outputTokens = outputTokens
        self.cachedTokens = cachedTokens
        self.reasoningTokens = reasoningTokens
        self.totalTokens = totalTokens
        self.contextWindow = contextWindow
    }
}

public struct ImportIssue: Codable, Sendable, Hashable {
    public var line: Int?
    public var reason: String

    public init(line: Int? = nil, reason: String) {
        self.line = line
        self.reason = reason
    }
}

/// One archived conversation, independent of any source client's schema.
public struct ArchivedSession: Codable, Sendable, Hashable, Identifiable {
    public var id: String
    public var source: AgentKind
    public var originSessionID: String
    public var title: String
    public var projectName: String?
    public var originProjectPath: String?
    public var model: String?
    public var createdAt: Date?
    public var updatedAt: Date?
    public var lastMessageAt: Date?
    public var order: [String] = []
    public var markers: [String: String] = [:]
    public var messages: [Message]
    public var toolCalls: [ToolCall]
    public var fileChanges: [FileChange]
    public var usage: SessionUsage?
    public var issues: [ImportIssue]
    public var redactionCount: Int
    public var completeness: Completeness
    public var isOriginDeleted: Bool
    public var parentSessionID: String?

    public enum Completeness: String, Codable, Sendable, Hashable {
        case complete, partial
    }

    public init(id: String, source: AgentKind, originSessionID: String, title: String,
                projectName: String? = nil, originProjectPath: String? = nil, model: String? = nil,
                createdAt: Date? = nil, updatedAt: Date? = nil, lastMessageAt: Date? = nil,
                messages: [Message] = [], toolCalls: [ToolCall] = [], fileChanges: [FileChange] = [],
                usage: SessionUsage? = nil, issues: [ImportIssue] = [], redactionCount: Int = 0,
                completeness: Completeness = .complete, isOriginDeleted: Bool = false, parentSessionID: String? = nil) {
        self.id = id
        self.source = source
        self.originSessionID = originSessionID
        self.title = title
        self.projectName = projectName
        self.originProjectPath = originProjectPath
        self.model = model
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.lastMessageAt = lastMessageAt
        self.messages = messages
        self.toolCalls = toolCalls
        self.fileChanges = fileChanges
        self.usage = usage
        self.issues = issues
        self.redactionCount = redactionCount
        self.completeness = completeness
        self.isOriginDeleted = isOriginDeleted
        self.parentSessionID = parentSessionID
    }
}
