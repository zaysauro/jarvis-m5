@preconcurrency import AVFoundation
import Foundation

/// One AVAudioEngine for both directions:
/// - microphone → 16 kHz mono chunks of 1280 samples (to the sidecar, the recorder and the level meter)
/// - speech playback through a player node on the same engine, so Apple's voice processing
///   can subtract JARVIS's own voice from the microphone (echo cancellation).
public final class LiveAudio: @unchecked Sendable {
    public static let chunkSize = 1280
    public static let sampleRate = 16_000.0

    public let engine = AVAudioEngine()
    let player = AVAudioPlayerNode()
    let playFormat = AVAudioFormat(standardFormatWithSampleRate: 24_000, channels: 1)!
    private let target = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false)!
    private var converter: AVAudioConverter?
    private let lock = NSLock()
    private var pending: [Float] = []
    private var ring: [Float] = []
    private let ringCapacity = 16_000 * 10   // 10 s: pre-roll and wake-phrase spotting
    private var recording: [Float]?
    private var attached = false
    private var configObserver: NSObjectProtocol?
    public private(set) var echoCancellationActive = false
    private var wantEchoCancellation = true

    /// Every 80 ms chunk of 16 kHz audio (Float in -1...1).
    public var onChunk: (@Sendable ([Float]) -> Void)?
    /// Microphone loudness 0…1.
    public var onInputLevel: (@Sendable (Float) -> Void)?
    /// Loudness of JARVIS's own voice 0…1, for the orb while speaking.
    public var onOutputLevel: (@Sendable (Float) -> Void)?
    public var onStatus: (@Sendable (String) -> Void)?

    public init() {}

    public var isRunning: Bool { engine.isRunning }

    public func start(echoCancellation: Bool) throws {
        guard !engine.isRunning else { return }
        wantEchoCancellation = echoCancellation
        let input = engine.inputNode
        echoCancellationActive = false
        if echoCancellation {
            do {
                try input.setVoiceProcessingEnabled(true)
                echoCancellationActive = true
                if #available(macOS 14.0, *) {
                    // Do not turn down the user's music/videos while the mic is open.
                    input.voiceProcessingOtherAudioDuckingConfiguration =
                        AVAudioVoiceProcessingOtherAudioDuckingConfiguration(enableAdvancedDucking: false, duckingLevel: .min)
                }
            } catch {
                onStatus?("Cancelamento de eco indisponível: \(error.localizedDescription)")
            }
        } else if input.isVoiceProcessingEnabled {
            try? input.setVoiceProcessingEnabled(false)
        }
        if !attached {
            engine.attach(player)
            attached = true
        }
        engine.connect(player, to: engine.mainMixerNode, format: playFormat)
        player.removeTap(onBus: 0)
        player.installTap(onBus: 0, bufferSize: 1024, format: playFormat) { [weak self] buf, _ in
            self?.onOutputLevel?(Self.rms(buf) * 8)
        }

        let inFormat = input.outputFormat(forBus: 0)
        guard inFormat.sampleRate > 0, inFormat.channelCount > 0 else { throw RecorderError.engine("nenhum microfone disponível") }
        let conv = AVAudioConverter(from: inFormat, to: target)
        conv?.downmix = true
        converter = conv
        input.removeTap(onBus: 0)
        input.installTap(onBus: 0, bufferSize: 1024, format: inFormat) { [weak self] buffer, _ in
            self?.ingest(buffer, from: inFormat)
        }
        engine.prepare()
        try engine.start()

        if configObserver == nil {
            // Device changes (headphones, display audio) reconfigure the engine; restart it.
            configObserver = NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange,
                                                                    object: engine, queue: .main) { [weak self] _ in
                guard let self else { return }
                self.onStatus?("Dispositivo de áudio mudou; reiniciando o áudio.")
                self.stop()
                try? self.start(echoCancellation: self.wantEchoCancellation)
            }
        }
    }

    public func stop() {
        engine.inputNode.removeTap(onBus: 0)
        player.removeTap(onBus: 0)
        player.stop()
        engine.stop()
        lock.withLock { pending.removeAll(); ring.removeAll() }
    }

    // MARK: Input

    private func ingest(_ buffer: AVAudioPCMBuffer, from inFormat: AVAudioFormat) {
        guard let converter else { return }
        let ratio = target.sampleRate / inFormat.sampleRate
        let cap = AVAudioFrameCount(Double(buffer.frameLength) * ratio + 64)
        guard let out = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: cap) else { return }
        var fed = false
        _ = converter.convert(to: out, error: nil) { _, status in
            if fed { status.pointee = .noDataNow; return nil }
            fed = true; status.pointee = .haveData; return buffer
        }
        guard out.frameLength > 0, let ch = out.floatChannelData?[0] else { return }
        if lock.withLock({ injecting }) { return }     // test audio replaces the mic while injecting
        let samples = Array(UnsafeBufferPointer(start: ch, count: Int(out.frameLength)))
        deliver(samples)
    }

    private var injecting = false

    /// Debug/testing: feeds 16 kHz audio through exactly the same path as the microphone,
    /// in real time, while the real microphone is muted. Used to test wake word → reply end to end.
    public func inject(_ samples: [Float]) async {
        lock.withLock { injecting = true }
        defer { lock.withLock { injecting = false } }
        let step = 320  // 20 ms
        var t = Date()
        var i = 0
        while i < samples.count {
            deliver(Array(samples[i..<min(i + step, samples.count)]))
            i += step
            t = t.addingTimeInterval(0.02)
            let wait = t.timeIntervalSinceNow
            if wait > 0 { try? await Task.sleep(nanoseconds: UInt64(wait * 1e9)) }
        }
    }

    private func deliver(_ samples: [Float]) {
        var sum: Float = 0
        for x in samples { sum += x * x }
        onInputLevel?(min(1, (sum / Float(max(1, samples.count))).squareRoot() * 12))

        var chunks: [[Float]] = []
        lock.withLock {
            pending.append(contentsOf: samples)
            ring.append(contentsOf: samples)
            if ring.count > ringCapacity { ring.removeFirst(ring.count - ringCapacity) }
            recording?.append(contentsOf: samples)
            while pending.count >= Self.chunkSize {
                chunks.append(Array(pending[0..<Self.chunkSize]))
                pending.removeFirst(Self.chunkSize)
            }
        }
        for c in chunks { onChunk?(c) }
    }

    /// Starts collecting an utterance, including `preRoll` seconds already heard.
    public func beginRecording(preRoll: Double = 0.3) {
        lock.withLock {
            let n = min(ring.count, Int(preRoll * Self.sampleRate))
            recording = Array(ring.suffix(n))
        }
    }

    public var isRecording: Bool { lock.withLock { recording != nil } }

    /// Stops collecting and returns the utterance's samples.
    public func endRecording() -> [Float] {
        lock.withLock { let r = recording ?? []; recording = nil; return r }
    }

    /// The last `seconds` of microphone audio.
    public func recent(seconds: Double) -> [Float] {
        lock.withLock { Array(ring.suffix(Int(seconds * Self.sampleRate))) }
    }

    // MARK: Output

    /// Plays a synthesized buffer on the shared engine. `completion` runs when it has been heard.
    func play(_ buffer: AVAudioPCMBuffer, completion: @escaping @Sendable () -> Void) {
        guard engine.isRunning else { completion(); return }
        let buf: AVAudioPCMBuffer
        if buffer.format == playFormat {
            buf = buffer
        } else if let c = AVAudioConverter(from: buffer.format, to: playFormat),
                  let out = AVAudioPCMBuffer(pcmFormat: playFormat,
                                             frameCapacity: AVAudioFrameCount(Double(buffer.frameLength) * playFormat.sampleRate / buffer.format.sampleRate + 64)) {
            var fed = false
            _ = c.convert(to: out, error: nil) { _, st in
                if fed { st.pointee = .endOfStream; return nil }
                fed = true; st.pointee = .haveData; return buffer
            }
            buf = out
        } else { completion(); return }
        player.scheduleBuffer(buf, completionCallbackType: .dataPlayedBack) { _ in completion() }
        if !player.isPlaying { player.play() }
    }

    func stopPlayback() {
        player.stop()
        onOutputLevel?(0)
    }

    static func rms(_ b: AVAudioPCMBuffer) -> Float {
        guard let ch = b.floatChannelData?[0], b.frameLength > 0 else { return 0 }
        var s: Float = 0
        for i in 0..<Int(b.frameLength) { s += ch[i] * ch[i] }
        return (s / Float(b.frameLength)).squareRoot()
    }

    public static func toInt16(_ f: [Float]) -> [Int16] {
        f.map { Int16(max(-1, min(1, $0)) * 32_767) }
    }
}

/// Speaks text in pieces as they arrive, through `LiveAudio`. Synthesis of the next sentence
/// happens while the previous one plays. `stop()` silences it immediately.
public final class StreamingSpeaker: @unchecked Sendable {
    private let audio: LiveAudio
    private let synth = AVSpeechSynthesizer()
    public var voice: AVSpeechSynthesisVoice?
    public var rate: Float
    private let lock = NSLock()
    private var queue: [String] = []
    private var working = false
    private var inFlight = 0          // buffers scheduled but not yet heard
    private var generation = 0
    private var waiters: [CheckedContinuation<Void, Never>] = []
    /// Called once per `speak` session when the first audio is scheduled.
    public var onFirstAudio: (@Sendable () -> Void)?
    private var announcedFirst = false
    /// Natural neural voice; when it is not ready (or fails) the system voice is used.
    public var neural: NeuralVoice?

    public init(audio: LiveAudio, language: String, voiceIdentifier: String, rate: Float) {
        self.audio = audio
        self.rate = rate
        voice = Speaker.bestVoice(language: language, identifier: voiceIdentifier)
    }

    public var isSpeaking: Bool { lock.withLock { working || !queue.isEmpty || inFlight > 0 } }

    public func enqueue(_ text: String) {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return }
        let start: Bool = lock.withLock {
            queue.append(t)
            if working { return false }
            working = true
            return true
        }
        if start { pump() }
    }

    /// Waits until everything queued so far has been heard (or `stop()` was called).
    public func waitUntilDone() async {
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            let done: Bool = lock.withLock {
                if !working && queue.isEmpty && inFlight == 0 { return true }
                waiters.append(c); return false
            }
            if done { c.resume() }
        }
    }

    public func beginSession() { lock.withLock { announcedFirst = false } }

    public func stop() {
        let w: [CheckedContinuation<Void, Never>] = lock.withLock {
            generation += 1
            queue.removeAll(); working = false; inFlight = 0
            let w = waiters; waiters.removeAll(); return w
        }
        if synth.isSpeaking { synth.stopSpeaking(at: .immediate) }
        audio.stopPlayback()
        w.forEach { $0.resume() }
    }

    private func pump() {
        let next: (String, Int)? = lock.withLock {
            if queue.isEmpty { working = false; return nil }
            return (queue.removeFirst(), generation)
        }
        guard let (text, gen) = next else { checkDone(); return }
        if let neural, neural.isReady {
            Task { [weak self] in
                guard let self else { return }
                do {
                    let pcm = try await neural.synthesize(text)
                    if self.lock.withLock({ self.generation != gen }) { return }
                    self.schedule(pcm, gen: gen)
                    self.pump()   // synthesize the next sentence while this one plays
                } catch {
                    if self.lock.withLock({ self.generation != gen }) { return }
                    self.systemVoice(text, gen: gen)
                }
            }
            return
        }
        systemVoice(text, gen: gen)
    }

    private func schedule(_ pcm: AVAudioPCMBuffer, gen: Int) {
        let first: Bool = lock.withLock {
            inFlight += 1
            if announcedFirst { return false }
            announcedFirst = true; return true
        }
        if first { onFirstAudio?() }
        audio.play(pcm) { [weak self] in
            guard let self else { return }
            let stale = self.lock.withLock { () -> Bool in
                if self.generation != gen { return true }
                self.inFlight = max(0, self.inFlight - 1); return false
            }
            if !stale { self.checkDone() }
        }
    }

    private func systemVoice(_ text: String, gen: Int) {
        let u = AVSpeechUtterance(string: text)
        u.voice = voice; u.rate = rate; u.prefersAssistiveTechnologySettings = false
        var finished = false
        synth.write(u) { [weak self] buffer in
            guard let self else { return }
            guard let pcm = buffer as? AVAudioPCMBuffer else { return }
            if self.lock.withLock({ self.generation != gen }) { return }
            if pcm.frameLength == 0 {
                if !finished { finished = true; self.pump() }
                return
            }
            let first: Bool = self.lock.withLock {
                self.inFlight += 1
                if self.announcedFirst { return false }
                self.announcedFirst = true; return true
            }
            if first { self.onFirstAudio?() }
            self.audio.play(pcm) { [weak self] in
                guard let self else { return }
                let stale = self.lock.withLock { () -> Bool in
                    if self.generation != gen { return true }
                    self.inFlight = max(0, self.inFlight - 1); return false
                }
                if !stale { self.checkDone() }
            }
        }
    }

    private func checkDone() {
        let w: [CheckedContinuation<Void, Never>] = lock.withLock {
            guard !working && queue.isEmpty && inFlight == 0 else { return [] }
            let w = waiters; waiters.removeAll(); return w
        }
        if !w.isEmpty { audio.onOutputLevel?(0) }
        w.forEach { $0.resume() }
    }
}
