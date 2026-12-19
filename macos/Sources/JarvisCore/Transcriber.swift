import Foundation

public enum TranscriberError: Error, CustomStringConvertible {
    case modelMissing(String), serverFailed(String), binaryMissing
    public var description: String {
        switch self {
        case .modelMissing(let p): return "Modelo Whisper não encontrado em \(p)"
        case .serverFailed(let s): return "whisper-server falhou: \(s)"
        case .binaryMissing: return "whisper-server/whisper-cli não instalados (brew install whisper-cpp)"
        }
    }
}

/// Local speech-to-text using whisper.cpp. Keeps a `whisper-server` child process bound
/// to 127.0.0.1 so the model stays loaded between utterances; falls back to `whisper-cli`.
public final class Transcriber: @unchecked Sendable {
    let modelPath: String
    let language: String
    let port: Int
    private var server: Process?
    private let lock = NSLock()

    public init(modelPath: String, language: String, port: Int) {
        self.modelPath = modelPath; self.language = language; self.port = port
    }

    deinit { server?.terminate() }

    static func binary(_ name: String) -> String? {
        ["/opt/homebrew/bin/\(name)", "/usr/local/bin/\(name)"].first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    public func stop() { lock.withLock { server?.terminate(); server = nil } }

    /// Starts whisper-server if needed and waits until it answers.
    public func warmUp() async throws {
        guard FileManager.default.fileExists(atPath: modelPath) else { throw TranscriberError.modelMissing(modelPath) }
        if await isServerUp() { return }
        guard let bin = Self.binary("whisper-server") else { throw TranscriberError.binaryMissing }
        lock.withLock {
            if server?.isRunning == true { return }
            // Run under a small shell watchdog so the server never outlives this app,
            // even if the app is killed without a chance to clean up.
            let parent = ProcessInfo.processInfo.processIdentifier
            let quoted = ([bin, "-m", modelPath, "--host", "127.0.0.1", "--port", String(port),
                           "-l", language, "-t", "4", "--no-timestamps"]).map { "'" + $0.replacingOccurrences(of: "'", with: "'\\''") + "'" }
            let script = "\(quoted.joined(separator: " ")) >/dev/null 2>&1 & S=$!; trap 'kill $S 2>/dev/null; exit 0' TERM INT HUP; " +
                         "while kill -0 \(parent) 2>/dev/null && kill -0 $S 2>/dev/null; do sleep 2; done; kill $S 2>/dev/null"
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/bin/sh")
            p.arguments = ["-c", script]
            p.standardOutput = FileHandle.nullDevice; p.standardError = FileHandle.nullDevice
            try? p.run()
            server = p
        }
        for _ in 0..<120 {
            if await isServerUp() { return }
            try await Task.sleep(nanoseconds: 250_000_000)
        }
        throw TranscriberError.serverFailed("não respondeu em 30 s")
    }

    func isServerUp() async -> Bool {
        var req = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/")!, timeoutInterval: 1)
        req.httpMethod = "GET"
        return (try? await URLSession.shared.data(for: req)) != nil
    }

    /// Transcribes a 16 kHz mono WAV file.
    public func transcribe(wav: URL) async throws -> String {
        do {
            try await warmUp()
            return try await viaServer(wav)
        } catch let e as TranscriberError {
            if case .modelMissing = e { throw e }
            return try viaCLI(wav)
        }
    }

    private func viaServer(_ wav: URL) async throws -> String {
        let boundary = "jarvis-\(UUID().uuidString)"
        var body = Data()
        func field(_ name: String, _ value: String) {
            body.append("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(name)\"\r\n\r\n\(value)\r\n".data(using: .utf8)!)
        }
        field("response_format", "json"); field("language", language); field("temperature", "0.0")
        body.append("--\(boundary)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"a.wav\"\r\nContent-Type: audio/wav\r\n\r\n".data(using: .utf8)!)
        body.append(try Data(contentsOf: wav))
        body.append("\r\n--\(boundary)--\r\n".data(using: .utf8)!)
        var req = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/inference")!, timeoutInterval: 60)
        req.httpMethod = "POST"
        req.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        req.httpBody = body
        let (data, resp) = try await URLSession.shared.data(for: req)
        guard (resp as? HTTPURLResponse)?.statusCode == 200,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let text = json["text"] as? String else {
            throw TranscriberError.serverFailed(String(decoding: data, as: UTF8.self))
        }
        return Self.clean(text)
    }

    private func viaCLI(_ wav: URL) throws -> String {
        guard let bin = Self.binary("whisper-cli") else { throw TranscriberError.binaryMissing }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: bin)
        p.arguments = ["-m", modelPath, "-l", language, "-nt", "-np", "-f", wav.path]
        let pipe = Pipe(); p.standardOutput = pipe; p.standardError = FileHandle.nullDevice
        try p.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return Self.clean(String(decoding: data, as: UTF8.self))
    }

    /// Phrases Whisper tends to invent from silence or noise.
    static let hallucinations = ["legendas pela comunidade amara.org", "obrigado por assistir", "obrigada por assistir",
                                 "inscreva-se no canal", "thanks for watching", "legenda adriana zanotto", "tchau, tchau"]

    /// True when a transcript carries real words worth sending to the model.
    public static func isMeaningful(_ s: String) -> Bool {
        let letters = s.unicodeScalars.filter { CharacterSet.letters.contains($0) }.count
        guard letters >= 2 else { return false }
        let low = s.lowercased().trimmingCharacters(in: .punctuationCharacters.union(.whitespaces))
        return !hallucinations.contains { low == $0 || low.hasPrefix($0) }
    }

    /// Removes whisper artifacts such as "[BLANK_AUDIO]" and "(música)".
    static func clean(_ s: String) -> String {
        var t = s.replacingOccurrences(of: #"\[[^\]]*\]"#, with: "", options: .regularExpression)
        t = t.replacingOccurrences(of: #"\([^)]*\)"#, with: "", options: .regularExpression)
        t = t.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
        return t.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
