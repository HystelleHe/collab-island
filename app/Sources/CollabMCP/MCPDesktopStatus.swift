import Foundation

package enum MCPCLICheck: String, Codable {
    case missing, signedIn, signedOut, unknown, apiKey
}

package enum MCPHandshake {
    private static func url(_ support: URL) -> URL { support.appendingPathComponent("last-handshake") }

    package static func record(in support: URL) throws {
        let now = Date().timeIntervalSince1970
        try Data("\(now)\n".utf8).write(to: url(support), options: .atomic)
    }

    package static func read(in support: URL) -> Date? {
        guard let text = try? String(contentsOf: url(support), encoding: .utf8),
              let time = Double(text.trimmingCharacters(in: .whitespacesAndNewlines)), time.isFinite, time > 0 else {
            return nil
        }
        return Date(timeIntervalSince1970: time)
    }
}
