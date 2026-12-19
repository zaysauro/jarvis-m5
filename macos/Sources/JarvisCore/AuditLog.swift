import Foundation

/// Append-only JSON-lines audit log of every tool call and its outcome.
public final class AuditLog: @unchecked Sendable {
    public static let shared = AuditLog()
    private let queue = DispatchQueue(label: "jarvis.audit")
    private let url: URL

    public init(url: URL = JarvisPaths.auditLog) {
        self.url = url
        try? JarvisPaths.ensure()
        if !FileManager.default.fileExists(atPath: url.path) {
            FileManager.default.createFile(atPath: url.path, contents: nil, attributes: [.posixPermissions: 0o600])
        }
    }

    public func record(_ event: String, _ fields: [String: String] = [:]) {
        var obj = fields
        obj["event"] = event
        obj["ts"] = ISO8601DateFormatter().string(from: Date())
        guard var line = try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys]) else { return }
        line.append(0x0A)
        queue.async { [url] in
            guard let h = try? FileHandle(forWritingTo: url) else { return }
            defer { try? h.close() }
            _ = try? h.seekToEnd()
            try? h.write(contentsOf: line)
        }
    }
}
