import Foundation

public enum SyntheticFixture {
    public struct Dates: Sendable {
        public let now = Date(timeIntervalSince1970: 1797652800)
        public var yesterday: Date { now.addingTimeInterval(-86400) }
        public var twoMonthsAgo: Date { now.addingTimeInterval(-61 * 86400) }
        public var oneYearAgo: Date { now.addingTimeInterval(-365 * 86400) }
        public var beforeYear: Date { oneYearAgo.addingTimeInterval(-1) }
    }

    public static let fixedDates = Dates()
    public static let mixedID = "00000000-0000-4000-8000-000000000001"
    public static let oldID = "00000000-0000-4000-8000-000000000002"

    public static func make(_ agent: AgentSource, id: String, text: String, date: Date?) throws -> Data {
        var row: [String: Any]
        if agent == .workbuddy {
            row = ["type":"message", "role":"user", "id":id, "content":[["type":"input_text","text":text]]]
            if let date { row["timestamp"] = Int64(date.timeIntervalSince1970 * 1000) }
        } else {
            row = ["type":"response_item", "payload":["type":"message","role":"user","id":id,
                   "content":[["type":"input_text","text":text]]]]
            if let date { row["timestamp"] = ISO8601DateFormatter().string(from: date) }
        }
        return try encode(row)
    }

    private static func encode(_ value: [String: Any]) throws -> Data {
        try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys]) + Data([10])
    }

    @discardableResult
    public static func makeSyntheticLibrary(at home: URL) throws -> [URL] {
        let manager = FileManager.default
        let root = home.standardizedFileURL
        for name in [".workbuddy", ".codex"] {
            if manager.fileExists(atPath: root.appendingPathComponent(name).path) {
                throw CocoaError(.fileWriteFileExists)
            }
        }
        var files: [URL] = []
        for agent in [AgentSource.workbuddy, .codex] {
            let folder = root.appendingPathComponent(agent == .workbuddy ? ".workbuddy/projects/demo" : ".codex/sessions/2025/12/19")
            try manager.createDirectory(at: folder, withIntermediateDirectories: true)
            for sessionID in [mixedID, oldID] {
                let filename = (agent == .codex ? "rollout-2025-12-19T11-59-59-" : "") + sessionID + ".jsonl"
                let url = folder.appendingPathComponent(filename)
                var data = Data()
                if agent == .codex {
                    data += try encode(["type":"session_meta","payload":["id":sessionID,"cwd":folder.path,
                                        "timestamp":ISO8601DateFormatter().string(from: fixedDates.beforeYear)]])
                } else {
                    data += try encode(["type":"session-meta","sessionId":sessionID,"cwd":folder.path,
                                        "timestamp":Int(fixedDates.beforeYear.timeIntervalSince1970 * 1000),
                                        "meta":["codebuddy.ai/sessionTitle":[["aiTitle":"合成会话"]]]])
                }
                data += try make(agent, id:"before", text:"早一秒", date:fixedDates.beforeYear)
                if sessionID == mixedID {
                    data += try make(agent, id:"boundary", text:"一年边界", date:fixedDates.oneYearAgo)
                    data += try make(agent, id:"unknown", text:"未知时间", date:nil)
                    data += try make(agent, id:"recent", text:"昨天追加", date:fixedDates.yesterday)
                    let answer: [String: Any] = ["type":"message","id":"answer","role":"assistant",
                                                  "content":[["type":"output_text","text":"合成回复"]]]
                    if agent == .codex {
                        data += try encode(["type":"response_item","payload":answer,
                                            "timestamp":ISO8601DateFormatter().string(from:fixedDates.yesterday)])
                    } else {
                        var row = answer
                        row["timestamp"] = Int(fixedDates.yesterday.timeIntervalSince1970 * 1000)
                        data += try encode(row)
                    }
                }
                data += try make(agent, id:"old", text:"较早的末行", date:fixedDates.twoMonthsAgo)
                try data.write(to: url, options: .withoutOverwriting)
                files.append(url)
            }
        }
        let index = root.appendingPathComponent(".codex/session_index.jsonl")
        let titles = try [mixedID, oldID].map { try encode(["id":$0,"thread_name":"合成会话"]) }
        try titles.reduce(Data(), +).write(to: index, options: .withoutOverwriting)
        return files
    }
}
