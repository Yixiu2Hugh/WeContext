import Foundation

// MARK: - Source & session identity

public enum AgentSource: String, Codable, Sendable, Equatable, Hashable {
    case workbuddy
    case codex
    case doubao, doubaoWork
}

public enum SessionCompleteness: String, Codable, Sendable, Equatable {
    /// Every byte of the source was consumed and the final line was newline-terminated.
    case complete
    /// The file is still being written (trailing partial line) or a segment could not be read.
    case partial
}

public enum MessageRole: String, Codable, Sendable, Equatable {
    case user
    case assistant
}

public enum MessagePhase: String, Codable, Sendable, Equatable {
    case final
    case commentary
    /// A context compaction the client ran: the text it kept is internal context, not a reply.
    case compaction
}

public enum ToolCallStatus: String, Codable, Sendable, Equatable {
    /// The call was recorded but its result has not been read yet.
    case pending
    case success
    case error
    case unknown
}

public enum FileChangeKind: String, Codable, Sendable, Equatable {
    case add
    case update
    case delete
    case move
}

public enum AttachmentKind: String, Codable, Sendable, Equatable {
    case image
    case file
    case blob
}

public enum AttachmentAvailability: String, Codable, Sendable, Equatable {
    /// `sourcePath` points at a readable local file.
    case present
    /// The original reference points at nothing readable on this Mac.
    case missing
    /// Readable but larger than the configured per-file attachment limit.
    case tooLarge
    /// Present but excluded because the name or path looks like a credential store.
    case unsafe
    /// The bytes are carried inline in `embeddedData` (data: URL images).
    case embedded
}

// MARK: - Inventory (no body parsing)

public struct AgentInventory: Codable, Sendable, Equatable {
    public var fileCount: Int
    public var totalBytes: Int
    /// Upper bound on visible sessions: one session per transcript file, before deduplication.
    public var estimatedSessionCount: Int
    public var jsonlCount: Int
    public var zstdCount: Int
}

public struct SourceInventory: Codable, Sendable, Equatable {
    public var home: URL
    public var workbuddy: AgentInventory
    public var codex: AgentInventory
    public var doubao: AgentInventory
    public var doubaoWork: AgentInventory
    public var estimatedSessionCount: Int { workbuddy.estimatedSessionCount + codex.estimatedSessionCount + doubao.estimatedSessionCount + doubaoWork.estimatedSessionCount }
    public var warnings: [ImportWarning] = []
    public var totalFileCount: Int { workbuddy.fileCount + codex.fileCount + doubao.fileCount + doubaoWork.fileCount }
    public var totalBytes: Int { workbuddy.totalBytes + codex.totalBytes + doubao.totalBytes + doubaoWork.totalBytes }
    public var archivedZstdCount: Int { workbuddy.zstdCount + codex.zstdCount }
    /// Always true: decoding uses a vendored zstd decoder, so no external tool is needed.
    public var zstdDecoderAvailable: Bool
    public var decoderKind: String
    public var workbuddyDatabasePresent: Bool
    public var codexSessionIndexPresent: Bool
}

// MARK: - Scan

public struct ScanOptions: Sendable, Equatable {
    public var includeDeleted: Bool
    public var includeBackgroundAutomations: Bool
    public var earliestEventDate: Date?
    public var maxLineBytes = 256 << 20
    public var maxDecompressedBytes = 512 << 20
    public var maxAttachmentBytes = 32 << 20
    public var batchLines: Int?

    public init(includeDeleted: Bool = false, includeBackgroundAutomations: Bool = true, earliestEventDate: Date? = nil) {
        self.includeDeleted = includeDeleted
        self.includeBackgroundAutomations = includeBackgroundAutomations
        self.earliestEventDate = earliestEventDate
    }
}

/// One transcript file discovered under a home directory. Carries no message bodies.
public struct SourceSnapshot: Codable, Sendable, Equatable, Identifiable {
    public var id: String { sessionID }
    public var source: AgentSource
    /// Stable across rescans: `workbuddy:<uuid>` or `codex:<uuid>`.
    public var sessionID: String
    public var fileURL: URL
    public var isCompressed: Bool
    public var byteCount: Int
    public var modifiedAt: Date?
    public var archived: Bool
    public var projectPath: String?
    public var projectName: String?
    public var title: String?
    public var status: String?
    public var model: String?
    public var isDeleted: Bool
    public var isBackgroundAutomation: Bool
    public var createdAt: Date?
    public var updatedAt: Date?
    /// Date of the last dated visible event found in the file. nil when unknown (not yet parsed).
    public var lastEventDate: Date?
    public var metadataWarning: String?
    public var pairFingerprint: String?
    public var segments: [URL] = []
    public var parentSessionID: String?
    public var transcriptURLs: [URL] { segments.isEmpty ? [fileURL] : segments }

    public init(
        source: AgentSource,
        sessionID: String,
        fileURL: URL,
        isCompressed: Bool,
        byteCount: Int,
        modifiedAt: Date?,
        archived: Bool = false,
        projectPath: String? = nil,
        projectName: String? = nil,
        title: String? = nil,
        status: String? = nil,
        model: String? = nil,
        isDeleted: Bool = false,
        isBackgroundAutomation: Bool = false,
        createdAt: Date? = nil,
        updatedAt: Date? = nil,
        lastEventDate: Date? = nil
    ) {
        self.source = source
        self.sessionID = sessionID
        self.fileURL = fileURL
        self.isCompressed = isCompressed
        self.byteCount = byteCount
        self.modifiedAt = modifiedAt
        self.archived = archived
        self.projectPath = projectPath
        self.projectName = projectName
        self.title = title
        self.status = status
        self.model = model
        self.isDeleted = isDeleted
        self.isBackgroundAutomation = isBackgroundAutomation
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.lastEventDate = lastEventDate
    }
}

// MARK: - Parsed output

public struct ImportWarning: Codable, Sendable, Equatable {
    public var line: Int?
    public var reason: String

    public init(line: Int?, reason: String) {
        self.line = line
        self.reason = reason
    }
}

public struct TextSegment: Codable, Sendable, Equatable {
    public var text: String
    public init(text: String) { self.text = text }
}

public struct Message: Codable, Sendable, Equatable, Identifiable {
    public var id: String
    public var role: MessageRole
    public var sentAt: Date?
    public var text: String
    public var segments: [TextSegment]
    public var phase: MessagePhase?
    public var attachments: [Attachment]
    public var turnID: String?
    public var parentMessageID: String?
    public var redactionCount: Int

    public init(
        id: String,
        role: MessageRole,
        sentAt: Date?,
        text: String,
        segments: [TextSegment] = [],
        phase: MessagePhase? = nil,
        attachments: [Attachment] = [],
        turnID: String? = nil,
        parentMessageID: String? = nil,
        redactionCount: Int = 0
    ) {
        self.id = id
        self.role = role
        self.sentAt = sentAt
        self.text = text
        self.segments = segments
        self.phase = phase
        self.attachments = attachments
        self.turnID = turnID
        self.parentMessageID = parentMessageID
        self.redactionCount = redactionCount
    }
}

public struct ToolCall: Codable, Sendable, Equatable, Identifiable {
    public var id: String
    public var callID: String?
    public var name: String
    public var arguments: String?
    /// Raw output as recorded (possibly JSON-encoded), already redacted.
    public var output: String?
    /// Human-readable text extracted from `output` when its shape is known.
    public var outputText: String?
    public var status: ToolCallStatus
    public var startedAt: Date?
    public var completedAt: Date?
    public var parentMessageID: String?
    public var turnID: String?
    public var redactionCount: Int

    public init(
        id: String,
        callID: String?,
        name: String,
        arguments: String? = nil,
        output: String? = nil,
        outputText: String? = nil,
        status: ToolCallStatus = .pending,
        startedAt: Date? = nil,
        completedAt: Date? = nil,
        parentMessageID: String? = nil,
        turnID: String? = nil,
        redactionCount: Int = 0
    ) {
        self.id = id
        self.callID = callID
        self.name = name
        self.arguments = arguments
        self.output = output
        self.outputText = outputText
        self.status = status
        self.startedAt = startedAt
        self.completedAt = completedAt
        self.parentMessageID = parentMessageID
        self.turnID = turnID
        self.redactionCount = redactionCount
    }
}

public struct FileChange: Codable, Sendable, Equatable, Identifiable {
    public var id: String
    public var path: String
    public var kind: FileChangeKind
    public var diff: String?
    public var content: String?
    public var movePath: String?
    /// When the change was recorded, from the source event's own timestamp.
    public var changedAt: Date?

    public init(id: String, path: String, kind: FileChangeKind, diff: String? = nil, content: String? = nil, movePath: String? = nil, changedAt: Date? = nil) {
        self.id = id
        self.path = path
        self.kind = kind
        self.diff = diff
        self.content = content
        self.movePath = movePath
        self.changedAt = changedAt
    }
}

public struct Attachment: Codable, Sendable, Equatable, Identifiable {
    public var id: String
    public var name: String
    public var kind: AttachmentKind
    public var mime: String?
    public var size: Int?
    /// Absolute local path. A reference only; ImporterKit never copies or moves it.
    public var sourcePath: String?
    public var blobID: String?
    public var availability: AttachmentAvailability
    /// Decoded bytes for inline `data:` images. Never written to disk by ImporterKit.
    public var embeddedData: Data?
    public var messageID: String?
    /// How the source recorded this reference, so the archive layer can classify it without
    /// guessing. nil on data produced before this field existed.
    public var origin: AttachmentOrigin?
    /// True only for references the assistant published as delivered files (WorkBuddy
    /// `present_files`). Never true for a plain message attachment.
    public var isPresented: Bool

    public enum AttachmentOrigin: String, Codable, Sendable, Equatable {
        /// Attachment on a user message (an input the user supplied).
        case userMessage
        /// Attachment on an assistant message.
        case assistantMessage
        /// A file the assistant explicitly presented as output.
        case presented
    }

    public init(
        id: String,
        name: String,
        kind: AttachmentKind,
        mime: String? = nil,
        size: Int? = nil,
        sourcePath: String? = nil,
        blobID: String? = nil,
        availability: AttachmentAvailability,
        embeddedData: Data? = nil,
        messageID: String? = nil,
        origin: AttachmentOrigin? = nil,
        isPresented: Bool = false
    ) {
        self.id = id
        self.name = name
        self.kind = kind
        self.mime = mime
        self.size = size
        self.sourcePath = sourcePath
        self.blobID = blobID
        self.availability = availability
        self.embeddedData = embeddedData
        self.messageID = messageID
        self.origin = origin
        self.isPresented = isPresented
    }

    private enum CodingKeys: String, CodingKey {
        case id, name, kind, mime, size, sourcePath, blobID, availability, embeddedData, messageID, origin, isPresented
    }

    /// Data written before `origin` and `isPresented` existed decodes as a plain attachment.
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        name = try container.decode(String.self, forKey: .name)
        kind = try container.decode(AttachmentKind.self, forKey: .kind)
        mime = try container.decodeIfPresent(String.self, forKey: .mime)
        size = try container.decodeIfPresent(Int.self, forKey: .size)
        sourcePath = try container.decodeIfPresent(String.self, forKey: .sourcePath)
        blobID = try container.decodeIfPresent(String.self, forKey: .blobID)
        availability = try container.decode(AttachmentAvailability.self, forKey: .availability)
        embeddedData = try container.decodeIfPresent(Data.self, forKey: .embeddedData)
        messageID = try container.decodeIfPresent(String.self, forKey: .messageID)
        origin = try container.decodeIfPresent(AttachmentOrigin.self, forKey: .origin)
        isPresented = try container.decodeIfPresent(Bool.self, forKey: .isPresented) ?? false
    }
}

public struct Usage: Codable, Sendable, Equatable {
    public var inputTokens: Int?
    public var outputTokens: Int?
    public var cachedTokens: Int?
    public var reasoningTokens: Int?
    public var totalTokens: Int?
    public var contextWindow: Int?
    public var contextTokens: Int?
    /// Category -> tokens. Only numeric values are kept; raw provider key names are dropped.
    public var byCategory: [String: Int]?
    /// When this usage sample was recorded, from the source event's own timestamp.
    public var recordedAt: Date?

    public init(
        inputTokens: Int? = nil,
        outputTokens: Int? = nil,
        cachedTokens: Int? = nil,
        reasoningTokens: Int? = nil,
        totalTokens: Int? = nil,
        contextWindow: Int? = nil,
        contextTokens: Int? = nil,
        byCategory: [String: Int]? = nil,
        recordedAt: Date? = nil
    ) {
        self.inputTokens = inputTokens
        self.outputTokens = outputTokens
        self.cachedTokens = cachedTokens
        self.reasoningTokens = reasoningTokens
        self.totalTokens = totalTokens
        self.contextWindow = contextWindow
        self.contextTokens = contextTokens
        self.byCategory = byCategory
        self.recordedAt = recordedAt
    }

    public var isEmpty: Bool {
        inputTokens == nil && outputTokens == nil && cachedTokens == nil && reasoningTokens == nil
            && totalTokens == nil && contextWindow == nil && contextTokens == nil && (byCategory?.isEmpty ?? true)
    }
}

public struct ModelSwitch: Codable, Sendable, Equatable, Hashable {
    public var model: String
    public var at: Date?
    public init(model: String, at: Date?) { self.model = model; self.at = at }
}

/// One ordered record in a session. `ParsedSession.events` is the single source of truth;
/// `messages` / `toolCalls` / `fileChanges` / `attachments` are derived views.
public enum ParsedEvent: Codable, Sendable, Equatable, Identifiable {
    case message(Message)
    case toolCall(ToolCall)
    case fileChange(FileChange)
    case usage(Usage)
    case titleChanged(title: String, at: Date?)
    case modelChanged(model: String, at: Date?)
    case turnMarker(kind: String, at: Date?)

    public var id: String {
        switch self {
        case .message(let m): return "message:" + m.id
        case .toolCall(let t): return "tool:" + t.id
        case .fileChange(let f): return "file:" + f.id
        case .usage(let sample): return "usage:" + DigestHelper.stableID(String(describing: sample.recordedAt?.timeIntervalSince1970), String(describing: sample.totalTokens), String(describing: sample.inputTokens), String(describing: sample.outputTokens), String(describing: sample.contextTokens), String(describing: sample.byCategory?.sorted { $0.key < $1.key }))
        case .titleChanged(let value, let date): return "title:" + DigestHelper.stableID(value, String(describing: date?.timeIntervalSince1970))
        case .modelChanged(let value, let date): return "model:" + DigestHelper.stableID(value, String(describing: date?.timeIntervalSince1970))
        case .turnMarker(let value, let date): return "turn:" + DigestHelper.stableID(value, String(describing: date?.timeIntervalSince1970))
        }
    }

    /// The event's own timestamp from the source record. nil when the source has none;
    /// never substituted with file mtime or the current time.
    public var eventDate: Date? {
        switch self {
        case .message(let m): return m.sentAt
        case .toolCall(let t): return t.startedAt ?? t.completedAt
        case .fileChange(let f): return f.changedAt
        case .usage(let u): return u.recordedAt
        case .titleChanged(_, let at): return at
        case .modelChanged(_, let at): return at
        case .turnMarker(_, let at): return at
        }
    }

    private enum CodingKeys: String, CodingKey { case message, toolCall, fileChange, usage, titleChanged, modelChanged, turnMarker }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        if let v = try container.decodeIfPresent(Message.self, forKey: .message) { self = .message(v); return }
        if let v = try container.decodeIfPresent(ToolCall.self, forKey: .toolCall) { self = .toolCall(v); return }
        if let v = try container.decodeIfPresent(FileChange.self, forKey: .fileChange) { self = .fileChange(v); return }
        if let v = try container.decodeIfPresent(Usage.self, forKey: .usage) { self = .usage(v); return }
        if container.contains(.titleChanged) {
            let c = try container.nestedContainer(keyedBy: TitleKeys.self, forKey: .titleChanged)
            self = .titleChanged(title: try c.decode(String.self, forKey: .title), at: try c.decodeIfPresent(Date.self, forKey: .at))
            return
        }
        if container.contains(.modelChanged) {
            let c = try container.nestedContainer(keyedBy: ModelKeys.self, forKey: .modelChanged)
            self = .modelChanged(model: try c.decode(String.self, forKey: .model), at: try c.decodeIfPresent(Date.self, forKey: .at))
            return
        }
        let c = try container.nestedContainer(keyedBy: TurnKeys.self, forKey: .turnMarker)
        self = .turnMarker(kind: try c.decode(String.self, forKey: .kind), at: try c.decodeIfPresent(Date.self, forKey: .at))
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .message(let v): try container.encode(v, forKey: .message)
        case .toolCall(let v): try container.encode(v, forKey: .toolCall)
        case .fileChange(let v): try container.encode(v, forKey: .fileChange)
        case .usage(let v): try container.encode(v, forKey: .usage)
        case .titleChanged(let title, let at):
            var c = container.nestedContainer(keyedBy: TitleKeys.self, forKey: .titleChanged)
            try c.encode(title, forKey: .title); try c.encodeIfPresent(at, forKey: .at)
        case .modelChanged(let model, let at):
            var c = container.nestedContainer(keyedBy: ModelKeys.self, forKey: .modelChanged)
            try c.encode(model, forKey: .model); try c.encodeIfPresent(at, forKey: .at)
        case .turnMarker(let kind, let at):
            var c = container.nestedContainer(keyedBy: TurnKeys.self, forKey: .turnMarker)
            try c.encode(kind, forKey: .kind); try c.encodeIfPresent(at, forKey: .at)
        }
    }

    private enum TitleKeys: String, CodingKey { case title, at }
    private enum ModelKeys: String, CodingKey { case model, at }
    private enum TurnKeys: String, CodingKey { case kind, at }
}

public struct ParsedSession: Codable, Sendable, Equatable {
    public var isSubagent: Bool?
    public var isAutomation: Bool?
    public var source: AgentSource
    public var sessionID: String
    public var parentSessionID: String?
    public var title: String?
    public var projectPath: String?
    public var projectName: String?
    public var model: String?
    public var modelSwitches: [ModelSwitch]
    public var createdAt: Date?
    public var updatedAt: Date?
    public var lastMessageAt: Date?
    public var isDeleted: Bool
    public var status: String?
    public var cliVersion: String?
    public var cwd: String?
    var evidence: FileStamp?
    var segmentEvidence: [FileStamp]?
    public var events: [ParsedEvent]
    public var usage: Usage?
    public var warnings: [ImportWarning]
    public var completeness: SessionCompleteness
    public var sourceFiles: [URL]
    public var redactionCount: Int

    /// Earliest and latest dated visible event. Either bound is nil when no event carries a date.
    public var eventTimeRange: (Date?, Date?) {
        let dates = events.compactMap(\.eventDate).sorted()
        return (dates.first, dates.last)
    }

    public var undatedEventCount: Int {
        events.filter { $0.eventDate == nil }.count
    }

    public init(
        source: AgentSource,
        sessionID: String,
        parentSessionID: String? = nil,
        title: String? = nil,
        projectPath: String? = nil,
        projectName: String? = nil,
        model: String? = nil,
        modelSwitches: [ModelSwitch] = [],
        createdAt: Date? = nil,
        updatedAt: Date? = nil,
        lastMessageAt: Date? = nil,
        isDeleted: Bool = false,
        status: String? = nil,
        cliVersion: String? = nil,
        cwd: String? = nil,
        events: [ParsedEvent] = [],
        usage: Usage? = nil,
        warnings: [ImportWarning] = [],
        completeness: SessionCompleteness = .complete,
        sourceFiles: [URL] = [],
        redactionCount: Int = 0
    ) {
        self.source = source
        self.sessionID = sessionID
        self.parentSessionID = parentSessionID
        self.title = title
        self.projectPath = projectPath
        self.projectName = projectName
        self.model = model
        self.modelSwitches = modelSwitches
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.lastMessageAt = lastMessageAt
        self.isDeleted = isDeleted
        self.status = status
        self.cliVersion = cliVersion
        self.cwd = cwd
        self.events = events
        self.usage = usage
        self.warnings = warnings
        self.completeness = completeness
        self.sourceFiles = sourceFiles
        self.redactionCount = redactionCount
    }

    public var messages: [Message] { events.compactMap { if case .message(let m) = $0 { return m }; return nil } }
    public var toolCalls: [ToolCall] { events.compactMap { if case .toolCall(let t) = $0 { return t }; return nil } }
    public var fileChanges: [FileChange] { events.compactMap { if case .fileChange(let f) = $0 { return f }; return nil } }
    public var attachments: [Attachment] { messages.flatMap(\.attachments) }

}

struct FileStamp: Codable, Sendable, Equatable, Hashable {
    var size: Int
    var modified: Date?
    var identity: UInt64
    var changed: Date?
}

struct ResumeState: Codable, Sendable, Equatable {
    var seen: Set<String> = []
    var pending: [String: ToolCall] = [:]
    var turnID: String?
    var previousMessage: String?
    var channel: String?
    /// The phase of the message `previousMessage` names, so a compaction summary and a final
    /// answer that happen to share a wording are not taken for the same reply.
    var previousPhase: MessagePhase?
    var model: String?
}

/// Opaque resume position for one transcript file.
public struct ByteCursor: Codable, Sendable, Equatable {
    var stamp: FileStamp?
    var segmentStamps: [FileStamp]?
    var segmentURLs: [URL]?
    var state: ResumeState?
    var session: String?
    var compressed: Bool?
    public var byteOffset: Int
    public var lineCount: Int
    public var fileSize: Int
    public var modifiedAt: Date?
    /// SHA-256 of the last 64 bytes before `byteOffset`; guards against in-place rewrites.
    public var tailDigest: String

    public init(byteOffset: Int, lineCount: Int, fileSize: Int, modifiedAt: Date?, tailDigest: String) {
        self.byteOffset = byteOffset
        self.lineCount = lineCount
        self.fileSize = fileSize
        self.modifiedAt = modifiedAt
        self.tailDigest = tailDigest
    }

    public static func initial(fileSize: Int, modifiedAt: Date?) -> ByteCursor {
        ByteCursor(byteOffset: 0, lineCount: 0, fileSize: fileSize, modifiedAt: modifiedAt, tailDigest: "")
    }
}

public struct IncrementalResult: Codable, Sendable, Equatable {
    public var events: [ParsedEvent]
    public var newCursor: ByteCursor
    public var completeness: SessionCompleteness
    public var warnings: [ImportWarning]
    /// True when the file shrank, was replaced, or its mtime went backwards; caller upserts from scratch.
    public var hasMore = false
    public var reset: Bool

    public init(events: [ParsedEvent], newCursor: ByteCursor, completeness: SessionCompleteness, warnings: [ImportWarning], reset: Bool) {
        self.events = events
        self.newCursor = newCursor
        self.completeness = completeness
        self.warnings = warnings
        self.reset = reset
    }
}
