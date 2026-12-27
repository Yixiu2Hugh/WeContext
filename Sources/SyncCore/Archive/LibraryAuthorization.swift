import Foundation
import Darwin

/// One grant per open library, shared by repair, import and maintenance.
/// The grant never follows a path to another folder. A task can additionally
/// withdraw its own child grant without cancelling other work on the library.
public final class LibraryAuthorization: @unchecked Sendable {
    private let root: URL
    private let parent: LibraryAuthorization?
    private let lock = NSLock()
    private var expected: LibraryStamp?
    private var revoked = false
    private let newFolder: Bool
    let preferences: LocalStateStore.PolicyRevision?
    private let confirmed: LibraryPreferences?

    public init(_ stamp: LibraryStamp, confirmed: LibraryPreferences? = nil) {
        self.confirmed = confirmed
        root = URL(fileURLWithPath: stamp.path)
        expected = stamp
        parent = nil
        preferences = nil
        newFolder = false
    }

    // Standalone writers can register a new root. Maintenance never creates it.
    init(root: URL, parent: LibraryAuthorization? = nil, state: LocalStateStore? = nil) {
        confirmed = parent?.confirmed
        preferences = state?.policyRevision
        self.root = root
        self.parent = parent
        expected = parent?.stamp ?? LibraryLayout.stamp(root: root)
        var info = stat()
        newFolder = parent == nil && expected == nil && lstat(root.path, &info) != 0 && errno == ENOENT
    }

    func checkedPreferences(_ state: LocalStateStore) throws -> LibraryPreferences? {
        let saved = try state.savedPreferences()
        if let confirmed, saved != confirmed { throw LocalStateStore.SettingsUnavailable() }
        guard preferences?.current != false else { throw LocalStateStore.SettingsUnavailable() }
        return saved
    }

    public func revoke() { lock.withLock { revoked = true } }
    private var active: Bool { lock.withLock { !revoked } && (parent?.active ?? true) }
    var stamp: LibraryStamp? { lock.withLock { expected } }
    public var valid: Bool {
        guard active, let stamp, stamp.belongs(to: root) else { return false }
        return stamp.status == .current
    }

    func registerRoot(_ url: URL) throws {
        guard preferences?.current != false else { throw LocalStateStore.SettingsUnavailable() }
        guard active, url.standardizedFileURL.path == root.standardizedFileURL.path else { throw StorageError.libraryChanged }
        if newFolder && stamp == nil {
            try files.createDirectory(at: root.deletingLastPathComponent(), withIntermediateDirectories: true)
            try files.createDirectory(at: root, withIntermediateDirectories: false)
            guard let first = LibraryLayout.stamp(root: root), first.libraryID == nil else { throw StorageError.libraryChanged }
            lock.withLock { expected = first }
        }
        try verify()
    }

    func verify() throws {
        guard preferences?.current != false else { throw LocalStateStore.SettingsUnavailable() }
        guard valid else { throw StorageError.libraryChanged }
    }

    // Resolve relative to a verified open directory. A rename of the root
    // between the check and the syscall cannot redirect a mutation to B.
    private func directory(_ url: URL, create: Bool = false) throws -> Int32 {
        guard active, let stamp else { throw StorageError.libraryChanged }
        let path = url.standardizedFileURL.path, base = stamp.path
        guard path == base || path.hasPrefix(base + "/"), !path.contains("\0") else { throw StorageError.unsafe }
        var fd = open(root.path, O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
        guard fd >= 0 else { throw StorageError.libraryChanged }
        do {
            var info = stat()
            guard fstat(fd, &info) == 0, stamp.matches(info) else { throw StorageError.libraryChanged }
            let relative = String(path.dropFirst(base.count)).split(separator: "/")
            for part in relative {
                let name = String(part)
                guard name != ".", name != ".." else { throw StorageError.unsafe }
                let flags = O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW
                var next = openat(fd, name, flags)
                if next < 0 && errno == ENOENT && create {
                    try verify()
                    guard mkdirat(fd, name, 0o755) == 0 || errno == EEXIST else { throw Self.error() }
                    next = openat(fd, name, flags)
                }
                guard next >= 0 else { throw Self.error() }
                close(fd)
                fd = next
            }
            return fd
        } catch {
            close(fd)
            throw error
        }
    }

    private static func error() -> POSIXError { POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }

    func makeDirectory(_ url: URL) throws { close(try directory(url, create: true)) }

    func openLock(_ url: URL) throws -> Int32 {
        let dir = try directory(url.deletingLastPathComponent(), create: true)
        defer { close(dir) }
        try verify()
        return openat(dir, url.lastPathComponent, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0o600)
    }

    func write(_ data: Data, to url: URL) throws {
        let dir = try directory(url.deletingLastPathComponent())
        defer { close(dir) }
        let name = ".write-" + UUID().uuidString
        try verify()
        let fd = openat(dir, name, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw Self.error() }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        do {
            try file.write(contentsOf: data)
            try file.close()
            try verify()
            guard renameat(dir, name, dir, url.lastPathComponent) == 0 else { throw Self.error() }
        } catch {
            _ = unlinkat(dir, name, 0)
            throw error
        }
    }

    func move(_ from: URL, to: URL) throws {
        let source = try directory(from.deletingLastPathComponent())
        defer { close(source) }
        let destination = try directory(to.deletingLastPathComponent(), create: true)
        defer { close(destination) }
        try verify()
        guard renameatx_np(source, from.lastPathComponent, destination, to.lastPathComponent, UInt32(RENAME_EXCL)) == 0
        else { throw Self.error() }
    }

    func remove(_ url: URL, folder: Bool = false) throws {
        let dir = try directory(url.deletingLastPathComponent())
        defer { close(dir) }
        try verify()
        guard unlinkat(dir, url.lastPathComponent, folder ? AT_REMOVEDIR : 0) == 0 else { throw Self.error() }
    }

    func discardStage(_ stage: URL) throws {
        try verify()
        for name in ["events", "attachments", "files", ""] {
            let folder = name.isEmpty ? stage : stage.appendingPathComponent(name)
            guard let safe = try? checked(folder, under: root),
                  let names = try? files.contentsOfDirectory(atPath: safe.path) else { continue }
            for entry in names { try? remove(safe.appendingPathComponent(entry)) }
            try? remove(safe, folder: true)
        }
    }
}
