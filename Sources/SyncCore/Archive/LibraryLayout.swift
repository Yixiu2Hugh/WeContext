import Foundation

public struct LibraryLayout: Sendable {
    public let root: URL

    let writes: LibraryAuthorization
    public init(root: URL, authorization: LibraryAuthorization? = nil) {
        self.root = root
        writes = authorization ?? LibraryAuthorization(root: root)
    }

    public var libraryFile: URL { root.appendingPathComponent("library.json") }
    public var devicesDirectory: URL { root.appendingPathComponent("devices") }
    public var stagingDirectory: URL { root.appendingPathComponent(".staging") }

    // Existing releases also created libraries without library.json. An evicted,
    // invalid or unreadable file is never evidence of such a directory.
    public static func stamp(root: URL) -> LibraryStamp? {
        var info = stat(), entry = stat()
        guard root.isFileURL, lstat(root.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else { return nil }
        let record = root.appendingPathComponent("library.json")
        var id: String?
        if lstat(record.path, &entry) == 0 {
            guard entry.st_mode & S_IFMT == S_IFREG, entry.st_size <= 65536,
                  entry.st_flags & UInt32(SF_DATALESS) == 0,
                  let data = try? Data(contentsOf: record), let file = try? decode(LibraryFile.self, data),
                  !file.libraryID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
            id = file.libraryID
        } else {
            guard errno == ENOENT, lstat(root.appendingPathComponent(".library.json.icloud").path, &entry) != 0,
                  errno == ENOENT else { return nil }
        }
        return LibraryStamp(path: root.standardizedFileURL.path, device: info.st_dev, inode: Int(info.st_ino), libraryID: id)
    }

    public var legacyDirectory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("com.wshoto.ai-conversation-sync")
            .appendingPathComponent(SHA256Hex.hash(string: root.standardizedFileURL.path))
    }

    public var localStateDirectory: URL {
        Self.stamp(root: root)?.directory ?? legacyDirectory
    }

    public func deviceDirectory(id: String, name: String) -> URL {
        root.appendingPathComponent(Self.deviceFolderName(id: id, name: name), isDirectory: true)
    }

    public func agentDirectory(deviceID: String, deviceName: String, agent: AgentKind) -> URL {
        deviceDirectory(id: deviceID, name: deviceName).appendingPathComponent(agent.rawValue, isDirectory: true)
    }

    public func sessionDirectory(deviceID: String, deviceName: String, agent: AgentKind, folderName: String) -> URL {
        agentDirectory(deviceID: deviceID, deviceName: deviceName, agent: agent).appendingPathComponent(folderName, isDirectory: true)
    }

    public func deviceRecordFile(deviceID: String) -> URL {
        devicesDirectory.appendingPathComponent("\(deviceID).json")
    }

    public func stagingSessionDirectory(deviceID: String, sessionID: String, version: Int) -> URL {
        stagingDirectory
            .appendingPathComponent(deviceID, isDirectory: true)
            .appendingPathComponent(Self.safeComponent(sessionID), isDirectory: true)
            .appendingPathComponent(String(format: "%06d", version), isDirectory: true)
    }

    public static func deviceFolderName(id: String, name: String) -> String {
        "Mac-" + SHA256Hex.hash(string: id).prefix(24)
    }

    public static func sessionFolderName(sequence: Int, sessionID: String) -> String {
        let hash = SHA256Hex.hash(string: sessionID).prefix(24).uppercased()
        return String(format: "S%03d-%@", sequence, hash)
    }

    public static func sanitizedName(_ name: String) -> String {
        let forbidden = CharacterSet(charactersIn: "/:\\")
        let cleaned = name
            .components(separatedBy: forbidden)
            .joined(separator: "-")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmed = String((cleaned.isEmpty ? "Mac" : cleaned).prefix(48))
        return trimmed.replacingOccurrences(of: "..", with: "·")
    }

    public static func safeFileName(_ name: String) -> String {
        let forbidden = CharacterSet(charactersIn: "/:\\")
        let cleaned = name.components(separatedBy: forbidden).joined(separator: "-")
        return String((cleaned.isEmpty ? "attachment" : cleaned).prefix(96))
    }

    public static func safeComponent(_ value: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_"))
        let scalars = value.unicodeScalars
        var out = String.UnicodeScalarView()
        for scalar in scalars where allowed.contains(scalar) { out.append(scalar) }
        let cleaned = String(out)
        return cleaned.isEmpty ? SHA256Hex.hash(string: value) : String(cleaned.prefix(80)) + "-" + SHA256Hex.hash(string: value).prefix(8)
    }
}

public struct LibraryFile: Codable, Sendable, Hashable {
    public var schemaVersion: Int
    public var libraryID: String
    public var createdAt: Date

    public init(schemaVersion: Int = 1, libraryID: String, createdAt: Date) {
        self.schemaVersion = schemaVersion
        self.libraryID = libraryID
        self.createdAt = createdAt
    }
}

/// What identifies the library folder at one path, as it stands now: the folder itself
/// (its device and inode on this volume, which change when the folder is moved away and
/// another is created at the same path) and the library's own id, when the folder carries
/// one in `library.json`. A scanned source list is bound to the stamp of the library it was
/// scanned for, and is used only while the stamp is the same.
///
/// The same identity scopes the local catalog, index, recovery journals and write grant.
public struct LibraryStamp: Sendable, Hashable, Codable {
    public enum Status { case current, unavailable, replaced }
    public var status: Status {
        let root = URL(fileURLWithPath: path)
        var info = stat()
        guard lstat(path, &info) == 0 else { return .unavailable }
        guard matches(info) else { return .replaced }
        guard let actual = LibraryLayout.stamp(root: root) else { return .unavailable }
        if libraryID != nil && actual.libraryID == nil { return .unavailable }
        return actual == self ? .current : .replaced
    }

    func matches(_ info: stat) -> Bool {
        info.st_mode & S_IFMT == S_IFDIR && device == info.st_dev && inode == Int(info.st_ino)
    }

    public func belongs(to root: URL) -> Bool { path == root.standardizedFileURL.path }

    public var directory: URL {
        let digest = SHA256Hex.hash(string: "\(device):\(inode):" + (libraryID ?? ""))
        return FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("com.wshoto.ai-conversation-sync/bound-v1")
            .appendingPathComponent(digest)
            .appendingPathComponent(SHA256Hex.hash(string: path))
    }

    let path: String
    let device: Int32
    let inode: Int
    /// The `libraryID` the folder's `library.json` names, when it has one that reads.
    let libraryID: String?
}

#if DEBUG
extension LibraryStamp {
    /// Debug builds only: what a stamp is made of, for the tests that pin the rule. A release
    /// adds no public interface for it (the same arrangement as `FixtureArchiveIdentity`).
    public var debugParts: (path: String, device: Int32, inode: Int, libraryID: String?) { (path, device, inode, libraryID) }
}
#endif

public struct DeviceRecord: Codable, Sendable, Hashable, Identifiable {
    public var id: String
    public var name: String
    public var firstSeenAt: Date
    public var lastWriteAt: Date
    public var appVersion: String

    public init(id: String, name: String, firstSeenAt: Date, lastWriteAt: Date, appVersion: String) {
        self.id = id
        self.name = name
        self.firstSeenAt = firstSeenAt
        self.lastWriteAt = lastWriteAt
        self.appVersion = appVersion
    }
}
