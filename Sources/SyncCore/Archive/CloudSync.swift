import Foundation

public struct CloudReport: Sendable {
    public let checkedAt: Date
    public let isCloud: Bool?
    public let pendingUploads, pendingDownloads, requestedDownloads, unknown: Int
    public let errors: [String]
    public let devices: [CloudDeviceReport]
}

public struct CloudDeviceReport: Sendable, Identifiable {
    public let id, name: String
    public let latestArchive: Date?
    public let pendingUploads, pendingDownloads, unknown: Int
    public let errors: [String]
}

// All access is serialized by the caller. Keep one instance across checks.
public final class CloudSync {
    struct State {
        var uploaded: Bool? = true
        var current: Bool? = true
        var downloading = false
        var conflict = false
        var problems: [String] = []
    }

    struct Provider {
        var cloud: (URL) throws -> Bool?
        var state: (URL) throws -> State
        var download: (URL) throws -> Void
        var now: () -> Date = Date.init

        static let system = Provider(cloud: { url in
            let values = try url.resourceValues(forKeys: [.isUbiquitousItemKey, .isReadableKey])
            guard values.isReadable == true else { throw CocoaError(.fileReadNoPermission) }
            if values.isUbiquitousItem == true || files.isUbiquitousItem(at: url) { return true }
            // Ordinary local volumes often omit the URL resource key entirely.
            if url.pathComponents.contains("Mobile Documents") || url.pathComponents.contains("CloudStorage") { return nil }
            return false
        }, state: { url in
            let v = try url.resourceValues(forKeys: [
                .isUbiquitousItemKey, .ubiquitousItemDownloadingStatusKey, .ubiquitousItemIsDownloadingKey,
                .ubiquitousItemIsUploadedKey, .ubiquitousItemIsUploadingKey,
                .ubiquitousItemHasUnresolvedConflictsKey, .ubiquitousItemDownloadingErrorKey,
                .ubiquitousItemUploadingErrorKey
            ])
            guard v.isUbiquitousItem == true else { return State(uploaded: nil, current: nil) }
            var state = State(uploaded: v.ubiquitousItemIsUploading == true ? false : v.ubiquitousItemIsUploaded,
                              current: v.ubiquitousItemDownloadingStatus.map { $0 == .current },
                              downloading: v.ubiquitousItemIsDownloading == true,
                              conflict: v.ubiquitousItemHasUnresolvedConflicts == true)
            if let error = v.ubiquitousItemDownloadingError { state.problems.append("下载失败 " + error.localizedDescription) }
            if let error = v.ubiquitousItemUploadingError { state.problems.append("上传失败 " + error.localizedDescription) }
            return state
        }, download: { try files.startDownloadingUbiquitousItem(at: $0) })
    }

    private final class Device {
        let id: String
        var name: String
        var latest: Date?
        var uploads = 0, downloads = 0, unknown = 0
        var errors = [String]()
        init(_ id: String) { self.id = id; name = id }
        func problem(_ message: String) {
            if errors.count < 12 { errors.append(message) }
            else if errors.count == 12 { errors.append("其他异常已省略") }
        }
        var report: CloudDeviceReport {
            CloudDeviceReport(id: id, name: name, latestArchive: latest, pendingUploads: uploads,
                              pendingDownloads: downloads, unknown: unknown, errors: errors)
        }
    }

    private struct Request {
        let url: URL
        let device: Device
        let priority: Int
        let since: UInt64
    }

    private final class CachedManifest {
        let value: Manifest
        init(_ value: Manifest) { self.value = value }
    }

    private let provider: Provider
    private let limit: Int
    private let cache = NSCache<NSString, CachedManifest>()
    private var round: UInt64 = 0
    private var waiting = [String: UInt64]()
    private var inFlight = Set<String>()
    private var attempted = [String: Date]()
    private var requests = [Request]()
    public convenience init() { self.init(provider: .system) }
    init(provider: Provider, limit: Int = 24) {
        self.provider = provider
        self.limit = max(1, limit)
        cache.countLimit = 8192
        cache.totalCostLimit = 16 * 1024 * 1024
    }

    // Inspect each directory before descending. Missing optional stages are normal
    // during publication. Unlike fileExists, lstat preserves permission failures.
    private func info(_ url: URL) throws -> stat? {
        var value = stat()
        if lstat(url.path, &value) == 0 { return value }
        if errno == ENOENT { return nil }
        throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }

    private func directory(_ url: URL) throws -> Bool {
        guard let value = try info(url) else { return false }
        guard value.st_mode & S_IFMT == S_IFDIR else { throw StorageError.unsafe }
        return true
    }

    private func children(_ url: URL) throws -> [String] {
        try files.contentsOfDirectory(atPath: url.path).sorted()
    }

    private func logical(_ name: String) -> String {
        if name.hasPrefix("."), name.hasSuffix(".icloud") { return String(name.dropFirst().dropLast(7)) }
        return name
    }

    // A nil result stops only this branch. Never open an evicted or stale JSON.
    private func inspect(_ url: URL, device: Device, cloud: Bool, priority: Int,
                         optional: Bool = false) -> stat? {
        do {
            let actual = try info(url)
            let marker = url.deletingLastPathComponent().appendingPathComponent("." + url.lastPathComponent + ".icloud")
            guard let item = try actual ?? info(marker) else {
                if !optional { device.unknown += 1 }
                return nil
            }
            guard item.st_mode & S_IFMT == S_IFREG else { throw StorageError.unsafe }
            if priority == 1 && actual != nil {
                let date = Date(timeIntervalSince1970: Double(item.st_mtimespec.tv_sec) + Double(item.st_mtimespec.tv_nsec) / 1e9)
                device.latest = max(device.latest ?? date, date)
            }
            if !cloud && actual != nil && access(url.path, R_OK) != 0 { throw CocoaError(.fileReadNoPermission) }
            guard cloud else {
                if actual == nil { device.unknown += 1 }
                return actual
            }
            let state = try actual == nil ? State(uploaded: nil, current: false) : provider.state(url)
            if state.uploaded == false { device.uploads += 1 }
            if state.current == false || state.downloading { device.downloads += 1 }
            if state.downloading { inFlight.insert(url.path) }
            if state.uploaded == nil || state.current == nil { device.unknown += 1 }
            if state.conflict { device.problem(url.lastPathComponent + " 存在未解决的 iCloud 冲突"); return nil }
            for message in state.problems { device.problem(url.lastPathComponent + " " + message) }
            if state.current == false && !state.downloading {
                requests.append(Request(url: url, device: device, priority: priority,
                                        since: waiting[url.path] ?? round))
            }
            guard state.current == true, !state.downloading, state.problems.isEmpty else { return nil }
            return actual
        } catch {
            device.problem(url.lastPathComponent + " " + error.localizedDescription)
            return nil
        }
    }

    private func read(_ url: URL, _ item: stat) throws -> Data {
        guard item.st_size <= 16 * 1024 * 1024 else { throw CocoaError(.fileReadTooLarge) }
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var current = stat()
        guard fstat(fd, &current) == 0, current.st_ino == item.st_ino, current.st_dev == item.st_dev,
              current.st_size == item.st_size else { throw StorageError.unavailable }
        return try handle.read(upToCount: Int(item.st_size)) ?? Data()
    }

    private func manifest(_ url: URL, _ item: stat, pointer: Pointer) throws -> Manifest {
        let stamp = item.st_ctimespec
        let key = "\(url.path)|\(item.st_ino)|\(stamp.tv_sec)|\(stamp.tv_nsec)|\(item.st_size)|\(pointer.digest)" as NSString
        if let hit = cache.object(forKey: key) { return hit.value }
        let data = try read(url, item)
        guard SHA256Hex.hash(data: data) == pointer.digest else { throw StorageError.unavailable }
        let value = try decode(Manifest.self, data)
        cache.setObject(CachedManifest(value), forKey: key, cost: data.count)
        return value
    }

    private func session(_ folder: URL, agent: AgentKind, device: Device, cloud: Bool,
                         cancelled: () -> Bool) throws {
        guard try directory(folder) else { return }
        let current = folder.appendingPathComponent("current.json")
        guard let file = inspect(current, device: device, cloud: cloud, priority: 1, optional: true) else { return }
        let pointer = try decode(Pointer.self, read(current, file))
        if pointer.retiredVersion != nil { return }
        guard (1...99999999).contains(pointer.version), pointer.digest.count == 64 else { throw StorageError.unavailable }
        let versions = folder.appendingPathComponent("versions")
        let version = versions.appendingPathComponent(String(format: "%08d", pointer.version))
        guard try directory(versions), try directory(version) else { device.unknown += 1; return }
        let url = version.appendingPathComponent("manifest.json")
        guard let item = inspect(url, device: device, cloud: cloud, priority: 2) else { return }
        let value = try manifest(url, item, pointer: pointer)
        guard value.schema == 1, value.version == pointer.version, value.deviceID == device.id,
              value.source == agent else { throw StorageError.unavailable }
        let required = ["events/session.json", "conversation.md", "HANDOFF.md"]
        guard required.allSatisfy({ value.files[$0] != nil }) else { throw StorageError.unavailable }
        let events = try directory(version.appendingPathComponent("events"))
        for path in required {
            if cancelled() { return }
            if path == required[0] && !events { device.unknown += 1; continue }
            _ = inspect(version.appendingPathComponent(path), device: device, cloud: cloud, priority: 3)
        }
        guard value.files.count > required.count else { return }
        // Both the legacy attachment folder and the opt-in synced-file folder are validated
        // the same way: one content-addressed name the manifest hash must equal.
        var folders: [String: Bool] = [:]
        for path in value.files.keys.sorted() where !required.contains(path) {
            if cancelled() { return }
            let parts = path.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
            guard parts.count == 2, ["attachments", "files"].contains(parts[0]) else { device.problem("清单包含无效附件路径"); continue }
            let (folder, name) = (parts[0], parts[1])
            let ext = (name as NSString).pathExtension
            let allowed = folder == "attachments" ? ["png", "jpg", "txt", "pdf"] : FileMaterializer.openableExtensions
            guard allowed.contains(ext.lowercased()), let hash = value.files[path], hash.utf8.count == 64, hash.allSatisfy(\.isHexDigit),
                  name == hash + "." + ext else { device.problem("清单包含无效附件路径"); continue }
            if folders[folder] == nil { folders[folder] = try directory(version.appendingPathComponent(folder)) }
            guard folders[folder] == true else { device.unknown += 1; continue }
            _ = inspect(version.appendingPathComponent(path), device: device, cloud: cloud, priority: 4)
        }
    }

    private static let sessionPattern = try! NSRegularExpression(pattern: #"^S(-[a-fA-F0-9]{32}|[0-9]{3,}-[A-F0-9]{24})\z"#)

    private func scan(_ layout: LibraryLayout, device: Device, cloud: Bool, cancelled: () -> Bool) throws {
        let url = layout.deviceRecordFile(deviceID: device.id)
        guard let item = inspect(url, device: device, cloud: cloud, priority: 0) else { return }
        let record = try decode(DeviceRecord.self, read(url, item))
        guard record.id == device.id else { throw StorageError.unavailable }
        device.name = record.name
        guard try directory(layout.deviceDirectory(id: record.id, name: record.name)) else { return }
        for agent in AgentKind.allCases {
            if cancelled() { return }
            let parent = layout.agentDirectory(deviceID: record.id, deviceName: record.name, agent: agent)
            do {
                guard try directory(parent) else { continue }
                for name in try children(parent) where name.hasPrefix("S") {
                    if cancelled() { return }
                    guard Self.sessionPattern.firstMatch(in: name, range: NSRange(name.startIndex..., in: name)) != nil else { continue }
                    autoreleasepool {
                        do { try session(parent.appendingPathComponent(name), agent: agent, device: device,
                                         cloud: cloud, cancelled: cancelled) }
                        catch { device.problem(name + " " + error.localizedDescription) }
                    }
                }
            } catch { device.problem(agent.rawValue + " " + error.localizedDescription) }
        }
    }

    private func schedule(root: URL, enabled: Bool, cancelled: () -> Bool) -> Int {
        let now = provider.now()
        waiting.removeAll(keepingCapacity: true)
        for request in requests { waiting[request.url.path] = request.since }
        attempted = attempted.filter { (waiting[$0.key] != nil || inFlight.contains($0.key)) && (0..<60).contains(now.timeIntervalSince($0.value)) }
        guard enabled else { return 0 }
        // Serve older batches before new arrivals. Requeue attempts (including
        // failures) at the tail so one stuck file cannot monopolize the budget.
        let eligible = requests.filter { attempted[$0.url.path] == nil }.sorted {
            if $0.since != $1.since { return $0.since < $1.since }
            return $0.priority < $1.priority
        }
        var count = 0
        for request in eligible.prefix(limit) {
            if cancelled() { break }
            let path = request.url.path
            attempted[path] = now
            waiting[path] = round + 1
            do {
                let url = try checked(request.url, under: root)
                try provider.download(url)
                count += 1
            } catch { request.device.problem(request.url.lastPathComponent + " 请求下载失败 " + error.localizedDescription) }
        }
        return count
    }

    public func check(root: URL, deviceID: String, requestDownloads: Bool,
                      cancelled: @escaping () -> Bool) -> CloudReport {
        inFlight.removeAll(keepingCapacity: true)
        round &+= 2
        let start = provider.now()
        var devices = [Device]()
        var errors = [String]()
        var cloud: Bool?
        var count = 0
        requests.removeAll(keepingCapacity: true)
        defer { requests.removeAll(keepingCapacity: true) }
        do {
            guard root.isFileURL, root.path == root.resolvingSymlinksInPath().path,
                  try directory(root) else { throw StorageError.unsafe }
            let layout = LibraryLayout(root: root)
            cloud = try provider.cloud(root)
            if cloud == nil { errors.append("无法判断资料库的 iCloud 状态") }
            else if try directory(layout.devicesDirectory) {
                let names = Set(try children(layout.devicesDirectory).map(logical))
                for name in names.sorted() where name.hasSuffix(".json") {
                    if cancelled() { break }
                    let id = String(name.dropLast(5))
                    guard !id.isEmpty, id.utf8.allSatisfy({ byte in
                        (48...57).contains(byte) || (65...90).contains(byte) || (97...122).contains(byte) || byte == 45 || byte == 95
                    }) else { continue }
                    let device = Device(id)
                    devices.append(device)
                    do { try scan(layout, device: device, cloud: cloud == true, cancelled: cancelled) }
                    catch { device.problem(name + " " + error.localizedDescription) }
                }
                if !cancelled() { count = schedule(root: root, enabled: requestDownloads, cancelled: cancelled) }
            }
        } catch { errors.append(error.localizedDescription) }
        if cancelled() { errors.append("检查已取消") }
        let reports = devices.map(\.report).sorted {
            if $0.id == deviceID { return $1.id != deviceID }
            if $1.id == deviceID { return false }
            return ($0.name, $0.id) < ($1.name, $1.id)
        }
        for device in reports where errors.count < 32 {
            errors += device.errors.prefix(32 - errors.count).map { device.name + " " + $0 }
        }
        return CloudReport(checkedAt: start, isCloud: cloud,
                           pendingUploads: reports.reduce(0) { $0 + $1.pendingUploads },
                           pendingDownloads: reports.reduce(0) { $0 + $1.pendingDownloads },
                           requestedDownloads: count, unknown: reports.reduce(0) { $0 + $1.unknown },
                           errors: errors, devices: reports)
    }
}
