@preconcurrency import AVFoundation
import Foundation

// MARK: - Microphone capture with energy-based voice activity detection

public enum RecorderError: Error, CustomStringConvertible {
    case permissionDenied, noSpeech, engine(String)
    public var description: String {
        switch self {
        case .permissionDenied: return "Sem permissão para o microfone (Ajustes do Sistema › Privacidade e Segurança › Microfone)."
        case .noSpeech: return "Não ouvi nada."
        case .engine(let s): return "Erro de áudio: \(s)"
        }
    }
}

/// Records one utterance: starts on demand, ends after `silence` seconds of quiet
/// following speech. Produces a 16 kHz mono 16-bit WAV, the format Whisper expects.
public final class UtteranceRecorder: @unchecked Sendable {
    public struct Options: Sendable {
        public var silence: Double = 1.1
        public var maxDuration: Double = 20
        public var maxInitialSilence: Double = 6
        public init() {}
    }

    private let engine = AVAudioEngine()
    private let lock = NSLock()
    private var samples: [Float] = []
    private var cont: CheckedContinuation<URL, Error>?
    private var stopRequested = false

    /// Called ~20×/s with a 0…1 loudness value (for the audio-reactive orb).
    public var onLevel: (@Sendable (Float) -> Void)?

    public init() {}

    public static func requestPermission() async -> Bool {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: return true
        case .notDetermined: return await AVCaptureDevice.requestAccess(for: .audio)
        default: return false
        }
    }

    /// Ends the current recording early (push-to-talk release / user pressed the hotkey again).
    public func finish() { lock.withLock { stopRequested = true } }

    public func record(to url: URL, options: Options = Options()) async throws -> URL {
        guard await Self.requestPermission() else { throw RecorderError.permissionDenied }
        let input = engine.inputNode
        let hwFormat = input.outputFormat(forBus: 0)
        guard hwFormat.sampleRate > 0 else { throw RecorderError.engine("nenhum microfone disponível") }
        let target = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false)!
        guard let converter = AVAudioConverter(from: hwFormat, to: target) else { throw RecorderError.engine("conversor") }

        lock.withLock { samples = []; stopRequested = false }
        let start = Date()
        var noiseFloor: Float = 0.004
        var speechStarted = false
        var lastVoice = Date()
        var finished = false

        return try await withCheckedThrowingContinuation { (c: CheckedContinuation<URL, Error>) in
            lock.withLock { cont = c }
            input.installTap(onBus: 0, bufferSize: 1024, format: hwFormat) { [weak self] buffer, _ in
                guard let self, !finished else { return }
                // Resample to 16 kHz mono.
                let ratio = target.sampleRate / hwFormat.sampleRate
                let cap = AVAudioFrameCount(Double(buffer.frameLength) * ratio + 32)
                guard let out = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: cap) else { return }
                var fed = false
                _ = converter.convert(to: out, error: nil) { _, status in
                    if fed { status.pointee = .noDataNow; return nil }
                    fed = true; status.pointee = .haveData; return buffer
                }
                let n = Int(out.frameLength)
                guard n > 0, let ch = out.floatChannelData?[0] else { return }
                let chunk = Array(UnsafeBufferPointer(start: ch, count: n))
                var sum: Float = 0
                for s in chunk { sum += s * s }
                let rms = (sum / Float(n)).squareRoot()
                self.onLevel?(min(1, rms * 12))

                // Adaptive VAD: speech = clearly above the running noise floor.
                let isVoice = rms > max(0.012, noiseFloor * 3.2)
                if !isVoice { noiseFloor = noiseFloor * 0.95 + rms * 0.05 }
                let now = Date()
                if isVoice { speechStarted = true; lastVoice = now }

                let stop: Bool = self.lock.withLock {
                    self.samples.append(contentsOf: chunk)
                    return self.stopRequested
                }
                let elapsed = now.timeIntervalSince(start)
                var done = stop || elapsed > options.maxDuration
                if speechStarted && now.timeIntervalSince(lastVoice) > options.silence { done = true }
                if !speechStarted && elapsed > options.maxInitialSilence { done = true }
                if done {
                    finished = true
                    DispatchQueue.main.async { self.complete(url: url, hadSpeech: speechStarted) }
                }
            }
            do { engine.prepare(); try engine.start() }
            catch {
                input.removeTap(onBus: 0)
                lock.withLock { cont = nil }
                c.resume(throwing: RecorderError.engine(error.localizedDescription))
            }
        }
    }

    private func complete(url: URL, hadSpeech: Bool) {
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        onLevel?(0)
        let (c, s) = lock.withLock { () -> (CheckedContinuation<URL, Error>?, [Float]) in
            let c = cont; cont = nil; return (c, samples)
        }
        guard let c else { return }
        guard hadSpeech, s.count > 16_000 / 4 else { c.resume(throwing: RecorderError.noSpeech); return }
        do { try WAV.write(samples: s, sampleRate: 16_000, to: url); c.resume(returning: url) }
        catch { c.resume(throwing: error) }
    }
}

public enum WAV {
    /// Reads 16-bit PCM samples from a WAV file, skipping any extra chunks before "data".
    public static func readPCM16(_ url: URL) -> [Float]? {
        guard let d = try? Data(contentsOf: url), d.count > 12, d.prefix(4) == Data("RIFF".utf8) else { return nil }
        var i = 12
        while i + 8 <= d.count {
            let id = String(decoding: d[i..<i + 4], as: UTF8.self)
            let size = Int(d[i + 4]) | Int(d[i + 5]) << 8 | Int(d[i + 6]) << 16 | Int(d[i + 7]) << 24
            if id == "data" {
                let body = d[(i + 8)..<min(d.count, i + 8 + size)]
                return body.withUnsafeBytes { raw in raw.bindMemory(to: Int16.self).map { Float(Int16(littleEndian: $0)) / 32_768 } }
            }
            i += 8 + size + (size & 1)
        }
        return nil
    }

    public static func write(samples: [Float], sampleRate: Int, to url: URL) throws {
        var d = Data()
        func u32(_ v: UInt32) { withUnsafeBytes(of: v.littleEndian) { d.append(contentsOf: $0) } }
        func u16(_ v: UInt16) { withUnsafeBytes(of: v.littleEndian) { d.append(contentsOf: $0) } }
        let dataBytes = UInt32(samples.count * 2)
        d.append(contentsOf: Array("RIFF".utf8)); u32(36 + dataBytes); d.append(contentsOf: Array("WAVE".utf8))
        d.append(contentsOf: Array("fmt ".utf8)); u32(16); u16(1); u16(1); u32(UInt32(sampleRate))
        u32(UInt32(sampleRate * 2)); u16(2); u16(16)
        d.append(contentsOf: Array("data".utf8)); u32(dataBytes)
        d.reserveCapacity(d.count + samples.count * 2)
        for s in samples { u16(UInt16(bitPattern: Int16(max(-1, min(1, s)) * 32_767))) }
        try d.write(to: url)
    }
}

// MARK: - Speech output

/// Native text-to-speech (AVSpeechSynthesizer). Starts speaking immediately, can be
/// interrupted at any time with `stop()`.
@MainActor
public final class Speaker: NSObject, AVSpeechSynthesizerDelegate {
    private let synth = AVSpeechSynthesizer()
    private var cont: CheckedContinuation<Void, Never>?
    public var voice: AVSpeechSynthesisVoice?
    public var rate: Float
    public private(set) var isSpeaking = false

    public init(language: String, voiceIdentifier: String = "", rate: Float = 0.52) {
        self.rate = rate
        super.init()
        synth.delegate = self
        voice = Self.bestVoice(language: language, identifier: voiceIdentifier)
    }

    /// Prefers an explicitly configured voice, then premium > enhanced > default quality.
    nonisolated public static func bestVoice(language: String, identifier: String) -> AVSpeechSynthesisVoice? {
        if !identifier.isEmpty, let v = AVSpeechSynthesisVoice(identifier: identifier) { return v }
        let voices = AVSpeechSynthesisVoice.speechVoices().filter { $0.language == language }
        let novelty = ["Grandma", "Grandpa", "Rocko", "Shelley", "Eddy", "Flo", "Reed", "Sandy"]
        let serious = voices.filter { !novelty.contains($0.name) }
        return (serious.isEmpty ? voices : serious).max { a, b in
            a.quality.rawValue < b.quality.rawValue
        } ?? AVSpeechSynthesisVoice(language: language)
    }

    public func speak(_ text: String) async {
        stop()
        let u = AVSpeechUtterance(string: text)
        u.voice = voice; u.rate = rate; u.prefersAssistiveTechnologySettings = false
        isSpeaking = true
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            cont = c
            synth.speak(u)
        }
        isSpeaking = false
    }

    public func stop() {
        if synth.isSpeaking { synth.stopSpeaking(at: .immediate) }
        resume()
    }

    private func resume() { let c = cont; cont = nil; c?.resume() }

    nonisolated public func speechSynthesizer(_ s: AVSpeechSynthesizer, didFinish u: AVSpeechUtterance) {
        Task { @MainActor in self.resume() }
    }
    nonisolated public func speechSynthesizer(_ s: AVSpeechSynthesizer, didCancel u: AVSpeechUtterance) {
        Task { @MainActor in self.resume() }
    }
}
