import EventKit
import AppKit
import Foundation
import JarvisCore
import SwiftUI

enum JarvisState: Equatable {
    case starting, idle, listening(followUp: Bool), transcribing, thinking(String), tool(String), speaking, error(String)

    var label: String {
        switch self {
        case .starting: return "Iniciando…"
        case .idle: return "Pronto"
        case .listening(let f): return f ? "Pode continuar…" : "Ouvindo…"
        case .transcribing: return "Transcrevendo…"
        case .thinking(let m): return "Pensando · \(m)"
        case .tool(let t): return "Executando · \(t)"
        case .speaking: return "Falando…"
        case .error(let e): return e
        }
    }
    var symbol: String {
        switch self {
        case .starting: return "hourglass"
        case .idle: return "circle.circle"
        case .listening: return "waveform"
        case .transcribing: return "text.bubble"
        case .thinking: return "brain"
        case .tool: return "gearshape.2"
        case .speaking: return "speaker.wave.2"
        case .error: return "exclamationmark.triangle"
        }
    }
    var isListening: Bool { if case .listening = self { return true }; return false }
    var isError: Bool { if case .error = self { return true }; return false }
}

struct Entry: Identifiable {
    enum Kind { case user, assistant, tool, system }
    let id = UUID()
    let kind: Kind
    let text: String
}

/// Flags read from audio threads without hopping to the main actor.
final class AudioFlags: @unchecked Sendable {
    private let lock = NSLock()
    private var _levels = false, _vad = false
    private var _sidecar: AudioSidecar?
    var sidecar: AudioSidecar? { get { lock.withLock { _sidecar } } set { lock.withLock { _sidecar = newValue } } }
    var wantLevels: Bool { get { lock.withLock { _levels } } set { lock.withLock { _levels = newValue } } }
    var wantVAD: Bool { get { lock.withLock { _vad } } set { lock.withLock { _vad = newValue } } }
}

/// Owns the voice pipeline and drives UI state.
///
/// Always-on mode: mic → LiveAudio → sidecar (Silero VAD + openWakeWord) → wake →
/// record until Silero hears the end of the turn → Whisper → model (streamed) →
/// sentence-by-sentence speech on the same audio engine (echo-cancelled) →
/// short follow-up window → idle. The hotkey works in every mode.
@MainActor
final class Controller: ObservableObject {
    @Published var state: JarvisState = .starting
    @Published var level: Float = 0
    @Published var entries: [Entry] = []
    @Published var typed = ""
    @Published var listeningEnabled: Bool
    @Published var wakeInfo = ""

    var config = JarvisConfig.load()
    private var assistant: Assistant?
    private let audio = LiveAudio()
    private var sidecar: AudioSidecar? { didSet { flags.sidecar = sidecar } }
    private let flags = AudioFlags()
    private lazy var transcriber = Transcriber(modelPath: config.whisperModelPath,
                                               language: config.whisperLanguage, port: config.whisperServerPort)
    private lazy var speaker = StreamingSpeaker(audio: audio, language: config.language,
                                                voiceIdentifier: config.voiceIdentifier, rate: config.speechRate)
    private var turnTask: Task<Void, Never>?
    var onStateChange: ((JarvisState) -> Void)?

    // Current utterance capture
    private struct Capture { var start = Date(); var speechStarted = false; var lastSpeech = Date(); var followUp = false }
    private var capture: Capture?
    private var sidecarVAD = false        // true once the sidecar reports VAD; otherwise energy fallback

    // Whisper phrase spotting (custom wake phrases)
    private var spotStart: Date?
    private var spotLast = Date()
    private var spotBusy = false
    private var spotCount = 0

    // Metrics for diagnostics (state.json)
    private(set) var lastTimings: [String: Double] = [:]
    private var turnStart = Date()

    init() {
        listeningEnabled = JarvisConfig.load().wakeWordEnabled
        audio.onInputLevel = { [weak self, flags] l in
            guard flags.wantLevels else { return }
            Task { @MainActor in if self?.state.isListening == true { self?.level = l } }
        }
        audio.onOutputLevel = { [weak self, flags] l in
            guard flags.wantLevels else { return }
            Task { @MainActor in if self?.state == .speaking { self?.level = min(1, l) } }
        }
        audio.onChunk = { [weak self, flags] chunk in
            guard let self else { return }
            flags.sidecar?.send(LiveAudio.toInt16(chunk))
            // Energy VAD fallback when the sidecar is not available.
            if flags.wantVAD {
                var s: Float = 0; for x in chunk { s += x * x }
                let rms = (s / Float(chunk.count)).squareRoot()
                Task { @MainActor in if !self.sidecarVAD { self.handleVAD(rms > 0.015 ? 0.9 : 0.05) } }
            }
        }
        audio.onStatus = { [weak self] s in Task { @MainActor in self?.add(.system, s) } }
        speaker.onFirstAudio = { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                self.lastTimings["toFirstAudio"] = Date().timeIntervalSince(self.turnStart)
                if !self.state.isListening { self.set(.speaking) }
            }
        }
    }

    // MARK: Lifecycle

    private var neural: NeuralVoice?

    /// Starts the Kokoro voice in the background; until it is ready the system voice speaks.
    private func startNeuralVoice() {
        guard config.voiceEngine == "neural", let script = NeuralVoice.locateScript(),
              FileManager.default.isExecutableFile(atPath: config.sidecarPython) else { return }
        let n = NeuralVoice(settings: .init(python: config.sidecarPython, script: script, voicePT: config.neuralVoicePT,
                                            voiceEN: config.neuralVoiceEN, speed: config.neuralVoiceSpeed))
        n.onStatus = { [weak self] msg in Task { @MainActor in self?.add(.system, msg) } }
        n.start()
        neural = n
        speaker.neural = n
    }

    func boot() {
        startNeuralVoice()
        Task {
            do {
                assistant = try await Assistant.makeDefault(config: config, source: { "voz" }, approval: { desc in
                    await MainActor.run { Controller.askApproval(desc) }
                }, log: { [weak self] msg in Task { @MainActor in self?.add(.system, msg) } })
                add(.system, "Carregando modelos locais…")
                let loads = await assistant!.warmUp()
                for (m, t) in loads.sorted(by: { $0.key < $1.key }) { add(.system, String(format: "%@ pronto em %.1fs", m, t)) }
                add(.system, "Modelo principal: \(assistant!.router.mainModel)" +
                    (assistant!.router.fastModel.map { " · rápido: \($0)" } ?? ""))
            } catch { set(.error("Falha ao iniciar: \(error)")); return }
            do { try await transcriber.warmUp() } catch { add(.system, "Reconhecimento de voz indisponível: \(error)") }
            if listeningEnabled { await startAlwaysOn() }
            if !state.isError { set(.idle) }
            startEventAlerts()
            maybeBriefing()
        }
    }

    // MARK: Proactive: daily briefing and event heads-ups

    private var alerted = Set<String>()
    private var alertTimer: Timer?

    static var todayKey: String { let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd"; return f.string(from: Date()) }

    /// Speaks the briefing the first time JARVIS is used each day (launch, Mac wake, panel opened). `force` runs it on demand.
    func maybeBriefing(force: Bool = false) {
        let today = Controller.todayKey
        var fresh = JarvisConfig.load()
        guard force || (fresh.briefingEnabled && fresh.lastBriefing != today) else { return }
        guard assistant != nil, state == .idle else { return }
        fresh.lastBriefing = today; fresh.save()
        speaker.stop(); turnTask?.cancel()
        turnTask = Task {
            add(.system, "Preparando o briefing do dia…")
            set(.tool("briefing"))
            let data = await Briefing.gather()
            if Task.isCancelled { return }
            await process("Briefing do dia", spokenAt: Date(), briefing: data)
        }
    }

    /// Every minute: a spoken heads-up `eventAlertMinutes` before each calendar event (only once calendar access was granted).
    private func startEventAlerts() {
        alertTimer?.invalidate()
        alertTimer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
            Task { @MainActor in await self?.checkEvents() }
        }
        Task { await checkEvents() }
    }

    private func checkEvents() async {
        let minutes = JarvisConfig.load().eventAlertMinutes
        guard minutes > 0, EKEventStore.authorizationStatus(for: .event) == .fullAccess else { return }
        let now = Date()
        guard let evs = await Agenda.shared.events(from: now, to: now.addingTimeInterval(Double(minutes) * 60 + 30)) else { return }
        for e in evs where !e.isAllDay && e.startDate > now {
            let key = "\(e.eventIdentifier ?? e.title ?? "")@\(e.startDate.timeIntervalSince1970)"
            guard !alerted.contains(key), state == .idle else { continue }
            alerted.insert(key)
            let mins = max(1, Int((e.startDate.timeIntervalSince(now) / 60).rounded()))
            await announce("Lembrete: daqui a \(mins) minuto\(mins == 1 ? "" : "s"), \(e.title ?? "um compromisso")\(e.location.map { ", em \($0)" } ?? "").")
        }
    }

    /// Speaks a proactive notice (shown in the panel and the island).
    func announce(_ text: String) async {
        guard await ensureAudio() else { return }
        add(.assistant, text)
        speaker.beginSession()
        speaker.enqueue(text)
        await speaker.waitUntilDone()
        if state == .speaking { set(.idle) }
    }

    func shutdown() {
        neural?.stop()
        sidecar?.stop()
        audio.stop()
        transcriber.stop()
    }

    var hint: String {
        listeningEnabled ? "Diga “\(config.wakePhrase)” ou ⌥⌘J" : "⌥⌘J para falar"
    }

    private func set(_ s: JarvisState) {
        state = s
        flags.wantLevels = s.isListening || s == .speaking
        flags.wantVAD = capture != nil || (listeningEnabled && !config.usesOpenWakeWord)
        if !(s.isListening || s == .speaking) { level = 0 }
        onStateChange?(s)
        if s == .idle && !listeningEnabled { stopAudioIfIdle() }
    }

    func add(_ k: Entry.Kind, _ t: String) {
        entries.append(Entry(kind: k, text: t))
        if entries.count > 200 { entries.removeFirst(entries.count - 200) }
        onStateChange?(state)
    }

    // MARK: Audio engine and sidecar

    private func ensureAudio() async -> Bool {
        if audio.isRunning { return true }
        guard await UtteranceRecorder.requestPermission() else {
            add(.system, RecorderError.permissionDenied.description)
            set(.error("Sem acesso ao microfone")); return false
        }
        do {
            try audio.start(echoCancellation: config.echoCancellation)
        } catch {
            // Voice processing can fail on some device combinations: retry without it.
            let code = (error as NSError).code
            do {
                try audio.start(echoCancellation: false)
                add(.system, "Cancelamento de eco indisponível com esta saída de áudio (código \(code)); usando proteção por software.")
            }
            catch { set(.error("Áudio indisponível: \(error.localizedDescription)")); return false }
        }
        return true
    }

    private func startAlwaysOn() async {
        guard await ensureAudio() else { return }
        startSidecar()
        add(.system, "Escuta contínua ligada · \(config.usesOpenWakeWord ? "openWakeWord" : "Whisper") · eco: \(audio.echoCancellationActive ? "cancelado" : "sem cancelamento")")
    }

    private func startSidecar() {
        guard sidecar == nil else { return }
        guard let script = AudioSidecar.locateScript(), FileManager.default.isExecutableFile(atPath: config.sidecarPython) else {
            add(.system, "Detector de voz não instalado (rode scripts/setup-voice.sh). Usando detecção por energia; palavra de ativação indisponível.")
            return
        }
        let sc = AudioSidecar(settings: .init(python: config.sidecarPython, script: script,
                                              modelsDirectory: config.wakeModelsDirectory,
                                              wakeModel: listeningEnabled && config.usesOpenWakeWord ? "hey_jarvis_v0.1.onnx" : nil,
                                              threshold: config.wakeThreshold))
        sc.onVAD = { [weak self, flags] (p: Float) in
            guard flags.wantVAD else { return }
            Task { @MainActor in self?.sidecarVAD = true; self?.handleVAD(p) }
        }
        sc.onWake = { [weak self] (name: String, score: Double) in
            Task { @MainActor in self?.handleWake(source: name, score: score) }
        }
        sc.onStatus = { [weak self] s in Task { @MainActor in self?.add(.system, s) } }
        sc.start()
        sidecar = sc
    }

    private func stopAudioIfIdle() {
        guard !listeningEnabled, capture == nil, !speaker.isSpeaking else { return }
        sidecar?.stop(); sidecar = nil; sidecarVAD = false
        audio.stop()
    }

    func toggleListening() {
        listeningEnabled.toggle()
        config.wakeWordEnabled = listeningEnabled
        // Re-read before saving so changes made by tools (stocks, city, feeds…) are kept.
        var fresh = JarvisConfig.load(); fresh.wakeWordEnabled = listeningEnabled; fresh.save()
        sidecar?.stop(); sidecar = nil; sidecarVAD = false
        if listeningEnabled {
            Task { await startAlwaysOn(); set(state) }
        } else {
            add(.system, "Escuta contínua desligada. Use ⌥⌘J.")
            set(state)
        }
    }

    // MARK: Triggers

    /// The hotkey: listen; if listening, finish now; if speaking, interrupt and listen.
    func hotkeyPressed() {
        switch state {
        case .listening: finishCapture(cancelled: false)
        case .speaking: bargeIn()
        case .idle, .error: Task { if await ensureAudio() { if !listeningEnabled { startSidecar() }; startCapture(followUp: false) } }
        default: break
        }
    }

    private func handleWake(source: String, score: Double) {
        guard listeningEnabled else { return }
        wakeInfo = String(format: "%@ %.2f", source, score)
        switch state {
        case .idle, .error: startCapture(followUp: false)
        case .speaking:
            // Without hardware echo cancellation JARVIS can hear itself: demand a clear detection.
            if audio.echoCancellationActive || score >= 0.85 { bargeIn() }
        case .listening(let followUp) where followUp: break   // already listening
        default: break
        }
    }

    private func bargeIn() {
        speaker.stop()
        turnTask?.cancel()
        startCapture(followUp: false)
    }

    // MARK: Capture

    private func startCapture(followUp: Bool) {
        if !followUp && config.earcon { NSSound(named: "Tink")?.play() }
        audio.beginRecording(preRoll: followUp ? (audio.echoCancellationActive ? 0.2 : 0) : 0.4)
        capture = Capture(followUp: followUp)
        spotStart = nil
        set(.listening(followUp: followUp))
    }

    private func handleVAD(_ p: Float) {
        let now = Date()
        if var c = capture {
            if p >= 0.5 { c.speechStarted = true; c.lastSpeech = now }
            else if p >= 0.3 && c.speechStarted { c.lastSpeech = now }
            capture = c
            let waited = now.timeIntervalSince(c.start)
            let initialLimit = c.followUp ? config.followUpSeconds : config.maxInitialSilenceSeconds
            if c.speechStarted && now.timeIntervalSince(c.lastSpeech) > config.silenceSeconds {
                finishCapture(cancelled: false)
            } else if !c.speechStarted && waited > initialLimit {
                finishCapture(cancelled: true)
            } else if waited > config.maxRecordingSeconds {
                finishCapture(cancelled: false)
            }
            return
        }
        // Whisper phrase spotting for custom wake phrases.
        guard listeningEnabled, !config.usesOpenWakeWord, state == .idle || state == .speaking, !spotBusy else { return }
        if p >= 0.5 { if spotStart == nil { spotStart = now }; spotLast = now }
        else if p >= 0.3, spotStart != nil { spotLast = now }
        guard let s = spotStart else { return }
        if now.timeIntervalSince(s) > 8 { spotStart = nil; return }          // long talk: not a wake phrase
        guard now.timeIntervalSince(spotLast) > 0.6 else { return }
        spotStart = nil
        let dur = spotLast.timeIntervalSince(s)
        guard dur > 0.25 else { return }
        let samples = audio.recent(seconds: now.timeIntervalSince(s) + 0.4)
        spotBusy = true
        spotCount += 1
        Task {
            defer { spotBusy = false }
            let text: String
            do { text = try await transcribe(samples, name: "spot.wav") }
            catch { wakeInfo = "spot #\(spotCount) erro: \(error)"; return }
            let m = WakePhrase.match(text, phrase: config.wakePhrase)
            wakeInfo = String(format: "spot #%d %.1fs: \"%@\" → %@", spotCount, dur, text, m.matched ? "ativou" : "ignorado")
            onStateChange?(state)
            guard m.matched else { return }
            wakeInfo = "whisper: \(text)"
            if state == .speaking { speaker.stop(); turnTask?.cancel() }
            if Transcriber.isMeaningful(m.remainder) && m.remainder.split(separator: " ").count >= 2 {
                if config.earcon { NSSound(named: "Tink")?.play() }
                turnTask = Task { await process(m.remainder, spokenAt: Date()) }
            } else {
                startCapture(followUp: false)
            }
        }
    }

    private func finishCapture(cancelled: Bool) {
        guard let c = capture else { return }
        capture = nil
        let samples = audio.endRecording()
        if cancelled || !c.speechStarted && c.followUp {
            set(.idle); return
        }
        let ended = Date()
        set(.transcribing)
        turnTask = Task {
            do {
                let t0 = Date()
                let raw = try await transcribe(samples, name: "utterance.wav")
                lastTimings["stt"] = Date().timeIntervalSince(t0)
                let text = WakePhrase.stripLeadingWake(raw, phrase: config.wakePhrase)
                guard Transcriber.isMeaningful(text) else {
                    if !c.followUp { add(.system, "Não entendi o áudio.") }
                    set(.idle); return
                }
                await process(text, spokenAt: ended)
            } catch { set(.error("\(error)")) }
        }
    }

    private func transcribe(_ samples: [Float], name: String) async throws -> String {
        guard samples.count > 16_000 / 4 else { return "" }
        let url = JarvisPaths.recordingsDirectory.appendingPathComponent(name)
        try WAV.write(samples: samples, sampleRate: 16_000, to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        return try await transcriber.transcribe(wav: url)
    }

    // MARK: Requests

    func submitTyped() {
        let t = typed.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return }
        typed = ""
        if capture != nil { capture = nil; _ = audio.endRecording() }
        speaker.stop(); turnTask?.cancel()
        turnTask = Task { await process(t, spokenAt: Date()) }
    }

    private func process(_ text: String, spokenAt: Date, briefing: String? = nil) async {
        guard let assistant else { set(.error("Assistente ainda iniciando")); return }
        guard await ensureAudio() else { return }
        turnStart = spokenAt
        lastTimings = lastTimings.filter { $0.key == "stt" }
        if briefing == nil { add(.user, text) }
        speaker.beginSession()
        let streaming = config.streamingSpeech
        final class Box: @unchecked Sendable {
            let lock = NSLock(); var chunker = SentenceChunker()
            func push(_ d: String) -> [String] { lock.withLock { chunker.push(d) } }
            func flush() -> String? { lock.withLock { chunker.flush() } }
        }
        let box = Box()
        let speaker = self.speaker
        do {
            let onEvent: @Sendable (AssistantEvent) -> Void = { [weak self] ev in
                // Runs inside this turn's task: stop feeding speech as soon as it is cancelled (barge-in).
                if Task.isCancelled { return }
                if case .delta(let d) = ev {
                    for piece in box.push(d) { speaker.enqueue(piece) }
                    return
                }
                Task { @MainActor in
                    guard let self else { return }
                    switch ev {
                    case .thinking(let m): if self.state != .speaking && !self.state.isListening { self.set(.thinking(m)) }
                    case .toolStarted(let n, _): if self.state != .speaking && !self.state.isListening { self.set(.tool(n)) }
                    case .toolFinished(let n, let ok, let out):
                        // Hide the internal "external content" markers in the panel.
                        let shown = out.components(separatedBy: "\n").filter { !$0.hasPrefix("<<") }.joined(separator: " ")
                        self.add(.tool, "\(ok ? "✓" : "✗") \(n): \(shown)")
                    case .delta: break
                    }
                }
            }
            let turn: AssistantTurn
            if let briefing {
                turn = try await assistant.narrate(Briefing.instruction, data: briefing, stream: streaming, onEvent: onEvent)
            } else {
                turn = try await assistant.handle(text, stream: streaming, onEvent: onEvent)
            }
            if Task.isCancelled { return }
            if streaming { if let rest = box.flush() { speaker.enqueue(rest) } }
            else { speaker.enqueue(SentenceChunker.clean(turn.reply)) }
            lastTimings["llm"] = turn.llmSeconds
            add(.assistant, turn.reply)
            await speaker.waitUntilDone()
            lastTimings["total"] = Date().timeIntervalSince(spokenAt)
            if Task.isCancelled || state.isListening { return }
            if config.followUpSeconds > 0 && audio.isRunning && (listeningEnabled || sidecar != nil) {
                if !audio.echoCancellationActive {
                    // Let our own voice and the room's echo fade before opening the mic for a follow-up.
                    try? await Task.sleep(nanoseconds: 350_000_000)
                    if Task.isCancelled || state.isListening { return }
                }
                startCapture(followUp: true)
            } else {
                set(.idle)
            }
        } catch {
            if !Task.isCancelled { set(.error("\(error)")) }
        }
    }

    /// Debug: feeds a 16 kHz mono 16-bit WAV file into the audio pipeline (see main.swift).
    func inject(path: String) {
        guard let samples = WAV.readPCM16(URL(fileURLWithPath: path)) else { add(.system, "inject: arquivo inválido"); return }
        add(.system, String(format: "inject: %.1fs de áudio de teste", Double(samples.count) / 16_000))
        Task { _ = await ensureAudio(); await audio.inject(samples) }
    }

    func stopSpeaking() { speaker.stop(); turnTask?.cancel(); if state == .speaking { set(.idle) } }

    /// Sensitive actions always ask the user through a native dialog. The model cannot approve them.
    static func askApproval(_ description: String) -> Bool {
        NSApp.activate(ignoringOtherApps: true)
        let a = NSAlert()
        a.messageText = "JARVIS quer executar uma ação"
        a.informativeText = description
        a.addButton(withTitle: "Permitir")
        a.addButton(withTitle: "Recusar")
        a.alertStyle = .warning
        return a.runModal() == .alertFirstButtonReturn
    }
}
