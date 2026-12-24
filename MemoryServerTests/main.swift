import Foundation
#if canImport(SyncCore)
import SyncCore
#endif

let root = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
let state = root.appendingPathComponent("auth")
let first = root.appendingPathComponent("library")
let second = root.appendingPathComponent("second")
for directory in [first, second] {
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
}
var server = MemoryServer(stateDirectory: state, port: 0)
var port: UInt16 = 0
while let line = readLine() {
    let command = line.split(separator: " ")
    let client = AgentKind.allCases[Int(command.last ?? "") ?? 0]
    do {
        switch command[0] {
        case "start", "switch":
            try server.start(localDirectory: line == "start" ? first : second)
            port = UInt16(URL(string: server.endpoint)!.port!)
            print(port)
        case "restart":
            server.stop()
            server = MemoryServer(stateDirectory: state, port: port)
            try server.start(localDirectory: first)
            print("ok")
        case "conflict":
            let other = MemoryServer(stateDirectory: state, port: port)
            try other.start(localDirectory: first)
            print("unexpected")
        case "stop": server.stop(); print("ok")
        case "grant": print(try server.grant(client))
        case "revoke": try server.revoke(client); print("ok")
        case "connected": print(server.connected.contains(client))
        case "authorized": print(server.authorized.contains(client))
        default: fatalError()
        }
    } catch { print(error.localizedDescription.contains("占用") ? "occupied" : "failed") }
    fflush(stdout)
}
server.stop()
