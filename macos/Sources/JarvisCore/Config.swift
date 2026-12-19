import Foundation

/// User-editable configuration, stored as JSON in the app's support directory.
/// Missing keys fall back to defaults, so old config files keep working.
public struct JarvisConfig: Codable, Sendable {
    public var language: String = "pt-BR"
    public var assistantName: String = "Jarvis"
    public var wakePhrase: String = "Hey Jarvis"

    // Intelligence
    public var ollamaURL: String = "http://127.0.0.1:11434"
    public var mainModel: String = "qwen3.5:9b"
    /// Optional small model for short, simple commands. Empty or not installed = always use mainModel.
    public var fastModel: String = "qwen3.5:2b"
    /// Optional OpenAI-compatible endpoint (LM Studio, mlx_lm.server, OpenAI, Gemini compat...).
    public var openAICompatibleURL: String = ""
    public var openAICompatibleModel: String = ""
    /// Name of the Keychain item holding the API key for the OpenAI-compatible endpoint.
    public var openAICompatibleKeychainItem: String = ""
    public var keepAlive: String = "15m"

    // Speech
    public var whisperModelPath: String = NSString(string: "~/.jarvis-m5/models/ggml-large-v3-turbo-q5_0.bin").expandingTildeInPath
    public var whisperServerPort: Int = 18_178
    public var voiceIdentifier: String = ""   // empty = best installed pt-BR voice
    public var speechRate: Float = 0.52

    // Recording / VAD
    public var silenceSeconds: Double = 1.1
    public var maxRecordingSeconds: Double = 20
    public var maxInitialSilenceSeconds: Double = 6

    // Context
    public var maxConversationTurns: Int = 12

    // Phase 3: always-on listening
    /// Listen continuously for the wake phrase. Off = push-to-talk only (mic off when idle).
    public var wakeWordEnabled: Bool = true
    /// "auto": openWakeWord when the phrase is "Hey Jarvis", Whisper phrase spotting otherwise.
    /// "openwakeword" or "whisper" force one engine.
    public var wakeEngine: String = "auto"
    public var wakeThreshold: Double = 0.5
    /// After answering, keep listening this long for a follow-up without the wake phrase (0 = off).
    public var followUpSeconds: Double = 4
    /// Apple voice processing (echo cancellation) on the microphone; speech is played through the same engine.
    public var echoCancellation: Bool = true
    /// Speak sentence by sentence while the model is still writing.
    public var streamingSpeech: Bool = true
    /// Short sound when JARVIS starts listening.
    public var earcon: Bool = true
    public var sidecarPython: String = NSString(string: "~/.jarvis-m5/venv/bin/python").expandingTildeInPath
    public var wakeModelsDirectory: String = NSString(string: "~/.jarvis-m5/models/oww").expandingTildeInPath
    /// "neural" (Kokoro, natural voice; falls back to the system voice) or "system" (AVSpeechSynthesizer).
    public var voiceEngine: String = "neural"
    public var neuralVoicePT: String = "pf_dora"
    public var neuralVoiceEN: String = "af_heart"
    public var neuralVoiceSpeed: Double = 1.0
    /// Gmail address for read-only e-mail tools (the app password is in the Keychain).
    public var gmailAddress: String = ""
    /// RSS/Atom feeds to summarize: [{"name": "...", "url": "..."}]
    public var feeds: [FeedSource] = []
    /// City for weather and the daily briefing.
    public var weatherCity: String = ""
    /// Tickers the user follows (PETR4, AAPL…), for the briefing. Information only, never advice.
    public var stocks: [String] = []
    /// Speak a briefing the first time JARVIS is opened (or the Mac wakes) each day.
    public var briefingEnabled: Bool = true
    /// Last day (yyyy-MM-dd) a briefing ran.
    public var lastBriefing: String = ""
    /// Spoken heads-up this many minutes before calendar events (0 = off).
    public var eventAlertMinutes: Int = 10

    public init() {}

    public init(from decoder: Decoder) throws {
        self.init()
        let c = try decoder.container(keyedBy: CodingKeys.self)
        func v<T: Decodable>(_ k: CodingKeys, _ d: T) -> T { (try? c.decodeIfPresent(T.self, forKey: k)) ?? d }
        language = v(.language, language)
        assistantName = v(.assistantName, assistantName)
        wakePhrase = v(.wakePhrase, wakePhrase)
        ollamaURL = v(.ollamaURL, ollamaURL)
        mainModel = v(.mainModel, mainModel)
        fastModel = v(.fastModel, fastModel)
        openAICompatibleURL = v(.openAICompatibleURL, openAICompatibleURL)
        openAICompatibleModel = v(.openAICompatibleModel, openAICompatibleModel)
        openAICompatibleKeychainItem = v(.openAICompatibleKeychainItem, openAICompatibleKeychainItem)
        keepAlive = v(.keepAlive, keepAlive)
        whisperModelPath = v(.whisperModelPath, whisperModelPath)
        whisperServerPort = v(.whisperServerPort, whisperServerPort)
        voiceIdentifier = v(.voiceIdentifier, voiceIdentifier)
        speechRate = v(.speechRate, speechRate)
        silenceSeconds = v(.silenceSeconds, silenceSeconds)
        maxRecordingSeconds = v(.maxRecordingSeconds, maxRecordingSeconds)
        maxInitialSilenceSeconds = v(.maxInitialSilenceSeconds, maxInitialSilenceSeconds)
        maxConversationTurns = v(.maxConversationTurns, maxConversationTurns)
        wakeWordEnabled = v(.wakeWordEnabled, wakeWordEnabled)
        wakeEngine = v(.wakeEngine, wakeEngine)
        wakeThreshold = v(.wakeThreshold, wakeThreshold)
        followUpSeconds = v(.followUpSeconds, followUpSeconds)
        echoCancellation = v(.echoCancellation, echoCancellation)
        streamingSpeech = v(.streamingSpeech, streamingSpeech)
        earcon = v(.earcon, earcon)
        sidecarPython = v(.sidecarPython, sidecarPython)
        wakeModelsDirectory = v(.wakeModelsDirectory, wakeModelsDirectory)
        voiceEngine = v(.voiceEngine, voiceEngine)
        neuralVoicePT = v(.neuralVoicePT, neuralVoicePT)
        neuralVoiceEN = v(.neuralVoiceEN, neuralVoiceEN)
        neuralVoiceSpeed = v(.neuralVoiceSpeed, neuralVoiceSpeed)
        gmailAddress = v(.gmailAddress, gmailAddress)
        feeds = v(.feeds, feeds)
        weatherCity = v(.weatherCity, weatherCity)
        stocks = v(.stocks, stocks)
        briefingEnabled = v(.briefingEnabled, briefingEnabled)
        lastBriefing = v(.lastBriefing, lastBriefing)
        eventAlertMinutes = v(.eventAlertMinutes, eventAlertMinutes)
    }

    /// True when the bundled "hey jarvis" model should be used instead of Whisper phrase spotting.
    public var usesOpenWakeWord: Bool {
        switch wakeEngine {
        case "openwakeword": return true
        case "whisper": return false
        default: return WakePhrase.isHeyJarvis(wakePhrase)
        }
    }

    /// Whisper uses ISO-639-1 codes.
    public var whisperLanguage: String { String(language.prefix(2)) }
}

public enum JarvisPaths {
    public static var supportDirectory: URL {
        if let override = ProcessInfo.processInfo.environment["JARVIS_HOME"] {
            return URL(fileURLWithPath: override, isDirectory: true)
        }
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("JarvisM5", isDirectory: true)
    }
    public static var configFile: URL { supportDirectory.appendingPathComponent("config.json") }
    public static var memoryDatabase: URL { supportDirectory.appendingPathComponent("memory.sqlite") }
    public static var auditLog: URL { supportDirectory.appendingPathComponent("audit.jsonl") }
    public static var recordingsDirectory: URL { supportDirectory.appendingPathComponent("tmp", isDirectory: true) }

    public static func ensure() throws {
        for d in [supportDirectory, recordingsDirectory] {
            try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
        }
    }
}

public extension JarvisConfig {
    /// Saves user-changed settings (e.g. toggles from the menu).
    func save() {
        let enc = JSONEncoder(); enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        try? enc.encode(self).write(to: JarvisPaths.configFile, options: .atomic)
    }

    /// Loads config.json, writing a default one if none exists. Never overwrites an existing file.
    static func load() -> JarvisConfig {
        try? JarvisPaths.ensure()
        let url = JarvisPaths.configFile
        if let data = try? Data(contentsOf: url),
           let cfg = try? JSONDecoder().decode(JarvisConfig.self, from: data) {
            return cfg
        }
        let cfg = JarvisConfig()
        if !FileManager.default.fileExists(atPath: url.path) {
            let enc = JSONEncoder(); enc.outputFormatting = [.prettyPrinted, .sortedKeys]
            try? enc.encode(cfg).write(to: url)
        }
        return cfg
    }
}

public struct FeedSource: Codable, Sendable, Equatable {
    public var name: String
    public var url: String
    public init(name: String, url: String) { self.name = name; self.url = url }
}
