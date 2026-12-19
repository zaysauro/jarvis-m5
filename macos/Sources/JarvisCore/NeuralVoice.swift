import AVFoundation
import Foundation
import NaturalLanguage

/// Natural neural voice (Kokoro-82M via MLX) in a supervised Python process.
/// Each sentence is synthesized in ~0.15–0.6 s on Apple Silicon; Portuguese and English voices,
/// chosen per sentence by language detection. Falls back to the system voice if unavailable.
public final class NeuralVoice: @unchecked Sendable {
    public struct Settings: Sendable {
        public var python: String
        public var script: String
        public var voicePT: String
        public var voiceEN: String
        public var speed: Double
        public init(python: String, script: String, voicePT: String, voiceEN: String, speed: Double) {
            self.python = python; self.script = script; self.voicePT = voicePT; self.voiceEN = voiceEN; self.speed = speed
        }
    }

    public var onStatus: (@Sendable (String) -> Void)?
    public private(set) var isReady = false

    private let settings: Settings
    private let outDir: URL
    private var process: Process?
    private var stdin: FileHandle?
    private let lock = NSLock()
    private var nextID = 0
    private var pending: [Int: CheckedContinuation<URL, Error>] = [:]
    private var stopped = false
    private var restarts = 0

    public init(settings: Settings) {
        self.settings = settings
        outDir = JarvisPaths.supportDirectory.appendingPathComponent("tmp/tts", isDirectory: true)
        try? FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
    }

    public static func locateScript() -> String? {
        var c: [String] = []
        if let r = Bundle.main.path(forResource: "jarvis_tts", ofType: "py") { c.append(r) }
        var dir = URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath().deletingLastPathComponent()
        for _ in 0..<5 { c.append(dir.appendingPathComponent("Sidecar/jarvis_tts.py").path); dir = dir.deletingLastPathComponent() }
        c.append(NSString(string: "~/.jarvis-m5/sidecar/jarvis_tts.py").expandingTildeInPath)
        return c.first { FileManager.default.fileExists(atPath: $0) }
    }

    /// "en" when the sentence is clearly English, otherwise "pt".
    public static func language(of text: String) -> String {
        let r = NLLanguageRecognizer()
        r.languageConstraints = [.portuguese, .english]
        r.processString(text)
        let h = r.languageHypotheses(withMaximum: 2)
        return (h[.english] ?? 0) > 0.7 ? "en" : "pt"
    }

    public func start() {
        lock.withLock { stopped = false }
        launch()
    }

    public func stop() {
        let p: Process? = lock.withLock { stopped = true; isReady = false; let p = process; process = nil; stdin = nil; return p }
        p?.terminate()
        failAll(CancellationError())
    }

    private func launch() {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: settings.python)
        p.arguments = ["-I", settings.script, "--out", outDir.path, "--voice-pt", settings.voicePT,
                       "--voice-en", settings.voiceEN, "--speed", String(settings.speed)]
        var env = ProcessInfo.processInfo.environment
        env["HF_HUB_DISABLE_TELEMETRY"] = "1"
        p.environment = env
        let inPipe = Pipe(), outPipe = Pipe(), errPipe = Pipe()
        p.standardInput = inPipe; p.standardOutput = outPipe; p.standardError = errPipe
        var buffer = Data()
        outPipe.fileHandleForReading.readabilityHandler = { [weak self] h in
            let d = h.availableData
            guard !d.isEmpty, let self else { return }
            buffer.append(d)
            while let nl = buffer.firstIndex(of: 0x0A) {
                let line = Data(buffer[buffer.startIndex..<nl])
                buffer.removeSubrange(buffer.startIndex...nl)
                self.handle(line)
            }
        }
        errPipe.fileHandleForReading.readabilityHandler = { h in _ = h.availableData }  // drain
        p.terminationHandler = { [weak self] _ in
            guard let self else { return }
            let again: Bool = self.lock.withLock {
                self.isReady = false; self.process = nil; self.stdin = nil
                if self.stopped || self.restarts >= 3 { return false }
                self.restarts += 1; return true
            }
            self.failAll(CancellationError())
            if again {
                self.onStatus?("Voz neural reiniciando…")
                DispatchQueue.global().asyncAfter(deadline: .now() + 2) { self.launch() }
            } else if !self.lock.withLock({ self.stopped }) {
                self.onStatus?("Voz neural indisponível; usando a voz do sistema.")
            }
        }
        do {
            try p.run()
            lock.withLock { process = p; stdin = inPipe.fileHandleForWriting }
        } catch {
            onStatus?("Voz neural não iniciou: \(error.localizedDescription)")
        }
    }

    private func handle(_ line: Data) {
        guard let obj = try? JSONSerialization.jsonObject(with: line) as? [String: Any], let t = obj["t"] as? String else { return }
        switch t {
        case "ready":
            lock.withLock { isReady = true; restarts = 0 }
            onStatus?("Voz neural pronta (Kokoro)")
        case "audio", "error":
            guard let id = obj["id"] as? Int else { return }
            let c = lock.withLock { pending.removeValue(forKey: id) }
            if t == "audio", let path = obj["path"] as? String { c?.resume(returning: URL(fileURLWithPath: path)) }
            else { c?.resume(throwing: NSError(domain: "NeuralVoice", code: 1, userInfo: [NSLocalizedDescriptionKey: obj["error"] as? String ?? "erro"])) }
        default: break
        }
    }

    private func failAll(_ e: Error) {
        let all = lock.withLock { let a = pending; pending.removeAll(); return a }
        all.values.forEach { $0.resume(throwing: e) }
    }

    /// Synthesizes one sentence and returns it as a PCM buffer (24 kHz mono float).
    public func synthesize(_ text: String, language: String? = nil) async throws -> AVAudioPCMBuffer {
        let lang = language ?? Self.language(of: text)
        let url: URL = try await withCheckedThrowingContinuation { (c: CheckedContinuation<URL, Error>) in
            let (id, h): (Int, FileHandle?) = lock.withLock {
                nextID += 1
                guard isReady, let s = stdin else { return (nextID, nil) }
                pending[nextID] = c
                return (nextID, s)
            }
            guard let h else { c.resume(throwing: NSError(domain: "NeuralVoice", code: 2, userInfo: [NSLocalizedDescriptionKey: "não está pronta"])); return }
            let req = ["id": id, "text": text, "lang": lang] as [String: Any]
            var data = (try? JSONSerialization.data(withJSONObject: req)) ?? Data()
            data.append(0x0A)
            do { try h.write(contentsOf: data) } catch {
                if let c = lock.withLock({ pending.removeValue(forKey: id) }) { c.resume(throwing: error) }
            }
        }
        defer { try? FileManager.default.removeItem(at: url) }
        let file = try AVAudioFile(forReading: url)
        guard let buf = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)) else {
            throw NSError(domain: "NeuralVoice", code: 3)
        }
        try file.read(into: buf)
        return buf
    }
}
