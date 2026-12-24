import Foundation
import Darwin

struct MemoryHTTP {
    struct Failure: Error {
        let status: Int
        init(_ status: Int) { self.status = status }
    }

    let socket: Int32
    let deadline: DispatchTime

    static func configure(_ socket: Int32) -> Bool {
        var enabled: Int32 = 1
        return fcntl(socket, F_SETFD, FD_CLOEXEC) == 0 &&
            fcntl(socket, F_SETFL, O_NONBLOCK) == 0 &&
            setsockopt(socket, SOL_SOCKET, SO_NOSIGPIPE, &enabled, 4) == 0
    }

    static func listenOnLoopback(_ port: UInt16) throws -> (Int32, UInt16) {
        let descriptor = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard descriptor >= 0 else { throw MemoryFailure.socket }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        var enabled: Int32 = 1
        let size = socklen_t(address.sin_len)
        do {
            guard configure(descriptor), setsockopt(descriptor, SOL_SOCKET, SO_REUSEADDR, &enabled, 4) == 0
            else { throw MemoryFailure.socket }
            try withUnsafeMutablePointer(to: &address) { pointer in
                try pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { raw in
                    var length = size
                    guard Darwin.bind(descriptor, raw, size) == 0, listen(descriptor, 32) == 0,
                          getsockname(descriptor, raw, &length) == 0 else {
                        throw errno == EADDRINUSE ? MemoryFailure.occupied : MemoryFailure.socket
                    }
                }
            }
            return (descriptor, UInt16(bigEndian: address.sin_port))
        } catch {
            close(descriptor)
            throw error
        }
    }

    func ready(_ events: Int32) -> Bool {
        var descriptor = pollfd(fd: socket, events: Int16(events), revents: 0)
        let now = DispatchTime.now().uptimeNanoseconds
        guard deadline.uptimeNanoseconds > now else { return false }
        let timeout = Int32((deadline.uptimeNanoseconds - now) / 1_000_000)
        return poll(&descriptor, 1, timeout) > 0
    }

    func receive(host: String, authenticate: (Data) -> Bool) throws -> Data {
        var input = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        func more() throws {
            guard ready(POLLIN) else { throw Failure(408) }
            let count = recv(socket, &buffer, 4096, 0)
            guard count > 0 else { throw Failure(400) }
            input.append(contentsOf: buffer.prefix(count))
        }
        let marker = Data("\r\n\r\n".utf8)
        var offset = 0
        while input.range(of: marker, in: offset..<input.count) == nil {
            guard input.count < 16384 else { throw Failure(431) }
            offset = max(0, input.count - 3)
            try more()
        }
        guard let boundary = input.range(of: marker), boundary.upperBound <= 16384 else { throw Failure(431) }
        let lines = String(decoding: input[..<boundary.lowerBound], as: UTF8.self).components(separatedBy: "\r\n")
        let request = lines[0].components(separatedBy: " ")
        guard request.count == 3, request[2] == "HTTP/1.1", lines.count <= 65 else { throw Failure(400) }
        guard request[1] == "/mcp" else { throw Failure(404) }
        var headers = [String: String]()
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":"), colon != line.startIndex,
                  line.utf8.allSatisfy({ $0 == 9 || (32...126).contains($0) }),
                  line[..<colon].allSatisfy({ $0.isLetter || $0.isNumber || $0 == "-" }) else { throw Failure(400) }
            let key = line[..<colon].lowercased()
            guard headers[key] == nil, !["transfer-encoding", "content-encoding", "expect", "upgrade",
                "trailer", "forwarded", "proxy-authorization"].contains(key), !key.hasPrefix("x-forwarded-")
            else { throw Failure(400) }
            headers[key] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        guard headers["host"] == host else { throw Failure(400) }
        if let origin = headers["origin"], origin != "http://" + host { throw Failure(403) }
        guard let auth = headers["authorization"], auth.prefix(7).lowercased() == "bearer ",
              auth.count == 50, authenticate(MemoryAuth.digest(String(auth.dropFirst(7)))) else { throw Failure(401) }
        guard request[0] == "POST" else { throw Failure(405) }
        if let version = headers["mcp-protocol-version"], !MemoryRPC.versions.contains(version) { throw Failure(400) }
        let type = headers["content-type"]?.lowercased().components(separatedBy: ";")
            .map { $0.trimmingCharacters(in: .whitespaces) }
        guard type == ["application/json"] || type == ["application/json", "charset=utf-8"] ||
                type == ["application/json", "charset=\"utf-8\""] else { throw Failure(415) }
        if let accept = headers["accept"], !accept.lowercased().components(separatedBy: ",").contains(where: {
            ["application/json", "*/*", "application/*"].contains($0.components(separatedBy: ";")[0].trimmingCharacters(in: .whitespaces))
        }) { throw Failure(406) }
        guard let length = headers["content-length"] else { throw Failure(411) }
        guard let count = Int(length), String(count) == length, count >= 0 else { throw Failure(400) }
        guard count <= 65536 else { throw Failure(413) }
        let end = boundary.upperBound + count
        while input.count < end { try more() }
        guard input.count == end else { throw Failure(400) }
        return input.subdata(in: boundary.upperBound..<end)
    }

    static func response(_ status: Int, _ body: Data = Data()) -> Data {
        let reason = [200:"OK", 202:"Accepted", 400:"Bad Request", 401:"Unauthorized", 403:"Forbidden",
                      404:"Not Found", 405:"Method Not Allowed", 406:"Not Acceptable", 408:"Request Timeout",
                      411:"Length Required", 413:"Payload Too Large", 415:"Unsupported Media Type",
                      431:"Request Header Fields Too Large", 503:"Service Unavailable"][status] ?? "Error"
        var head = "HTTP/1.1 \(status) \(reason)\r\nConnection: close\r\nCache-Control: no-store\r\n"
        if status == 401 { head += "WWW-Authenticate: Bearer\r\n" }
        if status == 405 { head += "Allow: POST\r\n" }
        if !body.isEmpty { head += "Content-Type: application/json\r\n" }
        return Data((head + "Content-Length: \(body.count)\r\n\r\n").utf8) + body
    }
}
