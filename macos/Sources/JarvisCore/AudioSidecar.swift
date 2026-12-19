import Foundation

/// Supervises the Python audio sidecar (openWakeWord + Silero VAD). Audio goes in on
/// stdin as 16 kHz int16 chunks of 1280 samples; events come back as JSON lines.
/// Restarts the process (with backoff) if it exits unexpectedly.
public final class AudioSidecar: @unchecked Sendable {
    public struct Settings: Sendable {
        public var python: String
        public var script: String
        public var modelsDirectory: String
        public var wakeModel: String?      // nil = VAD only
        public var threshold: Double
        public init(python: String, script: String, modelsDirectory: String, wakeModel: String?, threshold: Double) {
            self.python = python; self.script = script; self.modelsDirectory = modelsDirectory
            self.wakeModel = wakeModel; self.threshold = threshold
        }
    }

    public var onVAD: (@Sendable (Float) -> Void)?
    public var onWake: (@Sendable (String, Double) -> Void)?
    public var onStatus: (@Sendable (String) -> Void)?

    private let settings: Settings
    private var process: Process?
    private var stdin: FileHandle?
    private let lock = NSLock()
    private let writeQueue = DispatchQueue(label: "jarvis.sidecar.write")
    private var stopped = false
    private var restarts = 0
    public private(set) var isReady = false

    public init(settings: Settings) { self.settings = settings }

    /// Finds the sidecar script: inside the app bundle, then next to the executable's repo, then ~/.jarvis-m5.
    public static func locateScript() -> String? {
        var candidates: [String] = []
        if let r = Bundle.main.path(forResource: "jarvis_audio", ofType: "py") { candidates.append(r) }
        if let env = ProcessInfo.processInfo.environment["JARVIS_SIDECAR"] { candidates.append(env) }
        let exe = URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath()
        var dir = exe.deletingLastPathComponent()
        for _ in 0..<5 { candidates.append(dir.appendingPathComponent("Sidecar/jarvis_audio.py").path); dir = dir.deletingLastPathComponent() }
        candidates.append(NSString(string: "~/.jarvis-m5/sidecar/jarvis_audio.py").expandingTildeInPath)
        return candidates.first { FileManager.default.fileExists(atPath: $0) }
    }

    public func start() {
        lock.withLock { stopped = false }
        launch()
    }

    public func stop() {
        let p: Process? = lock.withLock { stopped = true; isReady = false; let p = process; process = nil; stdin = nil; return p }
        p?.terminate()
    }

    private func launch() {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: settings.python)
        var args = ["-I", settings.script, "--models", settings.modelsDirectory, "--threshold", String(settings.threshold)]
        args += ["--wake", settings.wakeModel ?? ""]
        p.arguments = args
        let inPipe = Pipe(), outPipe = Pipe(), errPipe = Pipe()
        p.standardInput = inPipe; p.standardOutput = outPipe; p.standardError = errPipe

        var lineBuffer = Data()
        outPipe.fileHandleForReading.readabilityHandler = { [weak self] h in
            let data = h.availableData
            guard !data.isEmpty, let self else { return }
            lineBuffer.append(data)
            while let nl = lineBuffer.firstIndex(of: 0x0A) {
                let line = lineBuffer[lineBuffer.startIndex..<nl]
                lineBuffer.removeSubrange(lineBuffer.startIndex...nl)
                self.handle(line: Data(line))
            }
        }
        errPipe.fileHandleForReading.readabilityHandler = { [weak self] h in
            let d = h.availableData
            if !d.isEmpty { self?.onStatus?("sidecar: " + String(decoding: d, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)) }
        }
        p.terminationHandler = { [weak self] proc in
            guard let self else { return }
            outPipe.fileHandleForReading.readabilityHandler = nil
            errPipe.fileHandleForReading.readabilityHandler = nil
            let (shouldRestart, delay): (Bool, Double) = self.lock.withLock {
                self.isReady = false
                if self.stopped || self.process !== proc { return (false, 0) }
                self.process = nil; self.stdin = nil
                self.restarts += 1
                return (self.restarts <= 5, min(30, pow(2, Double(self.restarts))))
            }
            self.onStatus?("Detector de voz parou (código \(proc.terminationStatus))" + (shouldRestart ? "; reiniciando." : "."))
            if shouldRestart { DispatchQueue.global().asyncAfter(deadline: .now() + delay) { self.launch() } }
        }
        do {
            try p.run()
            lock.withLock { process = p; stdin = inPipe.fileHandleForWriting }
        } catch {
            onStatus?("Não consegui iniciar o detector de voz: \(error.localizedDescription)")
        }
    }

    private func handle(line: Data) {
        guard let obj = try? JSONSerialization.jsonObject(with: line) as? [String: Any], let t = obj["t"] as? String else { return }
        switch t {
        case "vad": if let p = obj["p"] as? Double { onVAD?(Float(p)) }
        case "wake": onWake?(obj["name"] as? String ?? "wake", obj["score"] as? Double ?? 0)
        case "ready":
            lock.withLock { isReady = true; restarts = 0 }
            onStatus?("Detector de voz pronto")
        default: break
        }
    }

    /// Sends one 1280-sample chunk (16 kHz mono). Drops audio if the sidecar is not running.
    public func send(_ samples: [Int16]) {
        guard let h = lock.withLock({ stdin }) else { return }
        let data = samples.withUnsafeBufferPointer { Data(buffer: $0) }
        writeQueue.async { try? h.write(contentsOf: data) }
    }
}
