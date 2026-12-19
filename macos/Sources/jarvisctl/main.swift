import AVFoundation
import Foundation
import JarvisCore

// jarvisctl — command-line access to each JARVIS subsystem, for testing and scripting.

let usage = """
jarvisctl <command>
  ask "texto" [--yes] [--stream]  Envia um pedido ao assistente (ferramentas reais; --yes aprova ações que pedem confirmação)
  transcribe arquivo.wav   Transcreve áudio com o Whisper local
  listen                   Grava uma fala do microfone e transcreve
  speak "texto" [--out f]  Fala o texto (ou grava em arquivo .caf/.wav com --out)
  memory list|add|search|delete ...
  voices                   Lista vozes instaladas para o idioma configurado
  route "texto"            Mostra qual modelo seria usado
  config                   Mostra a configuração ativa
"""

let args = Array(CommandLine.arguments.dropFirst())
guard let cmd = args.first else { print(usage); exit(0) }
let config = JarvisConfig.load()
let autoYes = args.contains("--yes")

func value(after flag: String) -> String? {
    guard let i = args.firstIndex(of: flag), i + 1 < args.count else { return nil }
    return args[i + 1]
}

func fail(_ s: String) -> Never { FileHandle.standardError.write(Data((s + "\n").utf8)); exit(1) }

@MainActor func run() async {
    switch cmd {
    case "ask":
        guard args.count > 1 else { fail("uso: jarvisctl ask \"texto\"") }
        let text = args[1]
        do {
            let a = try await Assistant.makeDefault(config: config, source: { "cli" }, approval: { desc in
                if autoYes { print("  [aprovado por --yes] \(desc)"); return true }
                print("  Confirmar: \(desc)? [s/N] ", terminator: "")
                return ["s", "sim", "y", "yes"].contains((readLine() ?? "").lowercased())
            }, log: { print("  [\($0)]") })
            let streamMode = args.contains("--stream")
            let t0 = Date()
            final class Flag: @unchecked Sendable { var first = true; var chunker = SentenceChunker() }
            let flag = Flag()
            let t = try await a.handle(text, stream: streamMode) { ev in
                switch ev {
                case .delta(let d):
                    for piece in flag.chunker.push(d) {
                        print(String(format: "  » [%.2fs] %@", Date().timeIntervalSince(t0), piece))
                        flag.first = false
                    }
                case .thinking(let m): print("  · pensando (\(m))")
                case .toolStarted(let n, let a): print("  · ferramenta \(n) \(a)")
                case .toolFinished(let n, let ok, let o): print("  · \(n) \(ok ? "ok" : "FALHOU"): \(o)")
                }
            }
            if streamMode, let rest = flag.chunker.flush() { print(String(format: "  » [%.2fs] %@", Date().timeIntervalSince(t0), rest)) }
            print("JARVIS: \(t.reply)")
            print(String(format: "  [modelo %@, %.2fs de LLM, ferramentas: %@]", t.model, t.llmSeconds,
                         t.toolsUsed.isEmpty ? "nenhuma" : t.toolsUsed.joined(separator: ",")))
        } catch { fail("Erro: \(error)") }

    case "transcribe":
        guard args.count > 1 else { fail("uso: jarvisctl transcribe arquivo.wav") }
        let tr = Transcriber(modelPath: config.whisperModelPath, language: config.whisperLanguage, port: config.whisperServerPort)
        do {
            let t0 = Date(); try await tr.warmUp(); let warm = Date().timeIntervalSince(t0)
            let t1 = Date(); let text = try await tr.transcribe(wav: URL(fileURLWithPath: args[1]))
            print(text)
            print(String(format: "  [warm-up %.2fs, transcrição %.2fs]", warm, Date().timeIntervalSince(t1)))
            tr.stop()
        } catch { fail("Erro: \(error)") }

    case "listen":
        let rec = UtteranceRecorder()
        var opts = UtteranceRecorder.Options()
        opts.silence = config.silenceSeconds; opts.maxDuration = config.maxRecordingSeconds
        opts.maxInitialSilence = config.maxInitialSilenceSeconds
        let tr = Transcriber(modelPath: config.whisperModelPath, language: config.whisperLanguage, port: config.whisperServerPort)
        do {
            try? JarvisPaths.ensure()
            async let warm: Void = tr.warmUp()
            print("Fale agora…")
            let url = try await rec.record(to: JarvisPaths.recordingsDirectory.appendingPathComponent("cli.wav"), options: opts)
            try await warm
            let t = Date(); let text = try await tr.transcribe(wav: url)
            print("Você disse: \(text)")
            print(String(format: "  [transcrição %.2fs]", Date().timeIntervalSince(t)))
            tr.stop()
        } catch { tr.stop(); fail("Erro: \(error)") }

    case "speak":
        guard args.count > 1 else { fail("uso: jarvisctl speak \"texto\"") }
        let speaker = Speaker(language: config.language, voiceIdentifier: config.voiceIdentifier, rate: config.speechRate)
        print("Voz: \(speaker.voice?.name ?? "?") (\(speaker.voice?.identifier ?? "?"))")
        if let out = value(after: "--out") {
            do { try await writeSpeech(args[1], voice: speaker.voice, rate: config.speechRate, to: URL(fileURLWithPath: out)); print("Gravado em \(out)") }
            catch { fail("Erro: \(error)") }
        } else {
            let t = Date(); await speaker.speak(args[1]); print(String(format: "  [%.2fs]", Date().timeIntervalSince(t)))
        }

    case "voices":
        for v in AVSpeechSynthesisVoice.speechVoices().filter({ $0.language == config.language }) {
            print("\(v.name)\t\(v.quality == .premium ? "premium" : v.quality == .enhanced ? "enhanced" : "default")\t\(v.identifier)")
        }
        print("Escolhida: \(Speaker.bestVoice(language: config.language, identifier: config.voiceIdentifier)?.name ?? "-")")

    case "memory":
        do {
            let m = try MemoryStore(language: config.language)
            switch args.dropFirst().first {
            case "add":
                guard args.count > 2 else { fail("uso: memory add \"texto\" [categoria]") }
                let item = try m.add(args[2], category: args.count > 3 ? args[3] : "fact", source: "cli")
                print("#\(item.id) [\(item.category)] \(item.content)")
            case "search":
                for (i, s) in try m.search(args.count > 2 ? args[2] : "", limit: 10, minScore: 0.0) {
                    print(String(format: "%.2f  #%lld [%@] %@", s, i.id, i.category, i.content))
                }
            case "delete":
                guard args.count > 2, let id = Int64(args[2]) else { fail("uso: memory delete <id>") }
                print(try m.delete(id: id) ? "Apagada." : "Não existe.")
            default:
                let df = ISO8601DateFormatter()
                for i in try m.all() { print("#\(i.id) [\(i.category)] \(i.content)  — origem: \(i.source), \(df.string(from: i.updatedAt))") }
            }
        } catch { fail("Erro: \(error)") }

    case "tool":
        // Runs one tool directly, without the model: jarvisctl tool weather '{"city":"Recife"}'
        guard args.count > 1 else { fail("uso: jarvisctl tool <nome> '{json}'") }
        let a = try? await Assistant.makeDefault(config: config, source: { "cli" }, approval: { desc in
            print("  Confirmar: \(desc)? [s/N] ", terminator: "")
            return ["s", "sim", "y", "yes"].contains((readLine() ?? "").lowercased())
        })
        guard let a else { fail("não consegui iniciar") }
        let json = args.count > 2 ? args[2] : "{}"
        let r = await a.tools.execute(ToolCall(id: "cli", name: args[1], argumentsJSON: json))
        print((r.ok ? "" : "FALHOU: ") + r.output)
    case "route":
        let r = ModelRouter(mainModel: config.mainModel, fastModel: config.fastModel)
        let t = args.count > 1 ? args[1] : ""
        print("\(ModelRouter.classify(t).rawValue) → \(r.model(for: t))")

    case "config":
        let enc = JSONEncoder(); enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        print(String(decoding: try! enc.encode(config), as: UTF8.self))
        print("Dados em: \(JarvisPaths.supportDirectory.path)")

    default:
        print(usage)
    }
}

/// Renders speech to a file (used to verify TTS output without speakers, e.g. round-trip through Whisper).
@MainActor func writeSpeech(_ text: String, voice: AVSpeechSynthesisVoice?, rate: Float, to url: URL) async throws {
    let synth = AVSpeechSynthesizer()
    let u = AVSpeechUtterance(string: text); u.voice = voice; u.rate = rate
    var file: AVAudioFile?
    try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
        var done = false
        synth.write(u) { buffer in
            guard let pcm = buffer as? AVAudioPCMBuffer else { return }
            if pcm.frameLength == 0 {
                if !done { done = true; c.resume() }
                return
            }
            do {
                if file == nil {
                    file = try AVAudioFile(forWriting: url, settings: pcm.format.settings,
                                           commonFormat: pcm.format.commonFormat, interleaved: pcm.format.isInterleaved)
                }
                try file?.write(from: pcm)
            } catch { if !done { done = true; c.resume(throwing: error) } }
        }
    }
    _ = synth
}

Task { @MainActor in await run(); exit(0) }
RunLoop.main.run()
