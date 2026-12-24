import Foundation
import Darwin

public final class MemoryServer: @unchecked Sendable {
    private final class Connection {
        let socket: Int32
        var client: AgentKind?
        var active = true

        init(_ socket: Int32) { self.socket = socket }

        func invalidate() {
            active = false
            shutdown(socket, SHUT_RDWR)
        }
    }

    private let lock = NSLock()
    private let store: MemoryAuth
    private let requestedPort: UInt16
    private var port: UInt16
    private var listener: Int32 = -1
    private var generation = UUID()
    private var connections = [Int32: Connection]()
    private var grants: MemoryAuth.Records
    private var handshakes = Set<AgentKind>()
    private var failed = false
    private let queries = DispatchSemaphore(value: 4)

    public init(stateDirectory: URL, port: UInt16 = 19327) {
        store = MemoryAuth(root: stateDirectory)
        requestedPort = port
        self.port = port
        grants = (try? store.load()) ?? [:]
    }

    deinit { stop() }

    public var endpoint: String { lock.withLock { "http://127.0.0.1:\(port)/mcp" } }
    public var authorized: Set<AgentKind> { lock.withLock { Set(grants.keys) } }
    public var connected: Set<AgentKind> { lock.withLock { handshakes } }

    public func grant(_ client: AgentKind) throws -> String {
        let token = MemoryAuth.issue()
        try update(client, MemoryAuth.digest(token))
        return token
    }

    public func revoke(_ client: AgentKind) throws { try update(client, nil) }

    private func update(_ client: AgentKind, _ digest: Data?) throws {
        try lock.withLock {
            guard !failed else { throw MemoryFailure.storage }
            handshakes.remove(client)
            for connection in connections.values where connection.client == client { connection.invalidate() }
            var next = grants
            next[client] = digest
            do {
                try store.save(next, replacing: grants)
                grants = next
            } catch {
                failed = true
                grants.removeAll()
                stopLocked()
                throw error
            }
        }
    }

    public func start(localDirectory: URL) throws {
        try lock.withLock {
            stopLocked()
            guard !failed, let stored = try? store.load(), stored == grants else {
                grants.removeAll()
                failed = true
                throw MemoryFailure.storage
            }
            guard localDirectory.isFileURL, localDirectory.path != "/", !localDirectory.path.utf8.contains(0) else {
                throw MemoryFailure.directory
            }
            let folder = open(localDirectory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
            if folder >= 0 { close(folder) }
            else if errno != ENOENT { throw MemoryFailure.directory }
            (listener, port) = try MemoryHTTP.listenOnLoopback(requestedPort)
            let current = generation
            let descriptor = listener
            let host = "127.0.0.1:\(port)"
            Thread.detachNewThread { [weak self] in
                var event = pollfd(fd: descriptor, events: Int16(POLLIN), revents: 0)
                while true {
                    let result = poll(&event, 1, 100)
                    if result < 0 && errno == EINTR { continue }
                    guard let self, self.lock.withLock({
                        guard self.generation == current else { return false }
                        if result > 0 { self.acceptOne(descriptor, host, localDirectory) }
                        return true
                    }) else { return }
                }
            }
        }
    }

    public func stop() { lock.withLock { stopLocked() } }

    private func stopLocked() {
        generation = UUID()
        handshakes.removeAll()
        if listener >= 0 {
            shutdown(listener, SHUT_RDWR)
            close(listener)
            listener = -1
        }
        for connection in connections.values { connection.invalidate() }
    }

    private func acceptOne(_ descriptor: Int32, _ host: String, _ directory: URL) {
        var peer = sockaddr_in()
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let socket = withUnsafeMutablePointer(to: &peer) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { accept(descriptor, $0, &length) }
        }
        guard socket >= 0 else { return }
        guard peer.sin_addr.s_addr == inet_addr("127.0.0.1"), connections.count < 16,
              MemoryHTTP.configure(socket) else { close(socket); return }
        let connection = Connection(socket)
        connections[socket] = connection
        let deadline = DispatchTime.now() + 15
        DispatchQueue.global().asyncAfter(deadline: deadline) { [weak self, weak connection] in
            guard let self, let connection else { return }
            self.lock.withLock {
                if self.connections[socket] === connection { connection.invalidate() }
            }
        }
        DispatchQueue.global(qos: .utility).async {
            defer {
                self.lock.withLock {
                    self.connections[socket] = nil
                    close(socket)
                }
            }
            self.serve(connection, host, directory, deadline)
        }
    }

    private func serve(_ connection: Connection, _ host: String, _ directory: URL, _ deadline: DispatchTime) {
        let socket = connection.socket
        let response: Data
        var handshake = false
        do {
            let reader = MemoryHTTP(socket: socket, deadline: .now() + 4)
            let data = try reader.receive(host: host) { hash in
                lock.withLock {
                    guard connection.active, let client = grants.first(where: { $0.value == hash })?.key else { return false }
                    connection.client = client
                    return true
                }
            }
            guard queries.wait(timeout: .now() + 1) == .success else { throw MemoryHTTP.Failure(503) }
            defer { queries.signal() }
            guard lock.withLock({ connection.active }) else { return }
            (response, handshake) = MemoryRPC.handle(data, directory: directory)
        } catch {
            var discard = [UInt8](repeating: 0, count: 4096)
            for _ in 0..<20 {
                if recv(socket, &discard, 4096, 0) <= 0 { break }
            }
            response = MemoryHTTP.response((error as? MemoryHTTP.Failure)?.status ?? 400)
        }
        let writer = MemoryHTTP(socket: socket, deadline: deadline)
        response.withUnsafeBytes { bytes in
            var offset = 0
            while offset < bytes.count && writer.ready(POLLOUT) {
                let sent = lock.withLock { () -> Int in
                    guard connection.active, DispatchTime.now() < deadline else { return -1 }
                    let count = Darwin.send(socket, bytes.baseAddress!.advanced(by: offset),
                                            min(16384, bytes.count - offset), 0)
                    if count > 0, offset + count == bytes.count, handshake, let client = connection.client {
                        handshakes.insert(client)
                    }
                    return count
                }
                guard sent > 0 else { return }
                offset += sent
            }
        }
    }
}
