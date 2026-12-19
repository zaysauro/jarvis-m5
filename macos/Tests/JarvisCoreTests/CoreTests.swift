import Foundation
import Testing
@testable import JarvisCore

@Suite struct MemoryTests {
    func tempStore() throws -> MemoryStore {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("jarvis-test-\(UUID().uuidString).sqlite")
        return try MemoryStore(url: url)
    }

    @Test func addSearchCorrectDelete() throws {
        let m = try tempStore()
        let a = try m.add("O usuário prefere café sem açúcar.", category: "preference", source: "test")
        try m.add("O projeto Atlas usa Swift e SQLite.", category: "project", source: "test")
        #expect(try m.all().count == 2)
        #expect(try m.pinned().map(\.id) == [a.id])

        let hits = try m.search("como o usuário gosta do café?")
        #expect(hits.first?.0.id == a.id)

        let fixed = try m.update(id: a.id, content: "O usuário prefere café com leite.", source: "correção")
        #expect(fixed?.content == "O usuário prefere café com leite.")
        #expect(fixed?.source == "correção")

        #expect(try m.delete(id: a.id))
        #expect(try m.all().count == 1)
    }

    @Test func duplicatesAreMerged() throws {
        let m = try tempStore()
        try m.add("Gosta de jazz.", category: "preference", source: "a")
        try m.add("gosta de jazz.", category: "preference", source: "b")
        #expect(try m.all().count == 1)
    }
}

@Suite struct RouterTests {
    @Test func routesSimpleToFast() {
        let r = ModelRouter(mainModel: "big", fastModel: "small")
        #expect(r.model(for: "abra o Safari") == "small")
        #expect(r.model(for: "explique a diferença entre threads e processos") == "big")
        #expect(r.model(for: "Jarvis, abra a calculadora.") == "small")
        #expect(r.model(for: "Qual é o meu apelido?") == "big")
        #expect(ModelRouter(mainModel: "big", fastModel: "").model(for: "abra o Safari") == "big")
    }
}

@Suite struct AppLocatorTests {
    @Test func findsPortugueseNames() {
        #expect(AppLocator.find("Calculadora")?.lastPathComponent == "Calculator.app")
        #expect(AppLocator.find("safari")?.lastPathComponent == "Safari.app")
        #expect(AppLocator.find("Notas")?.lastPathComponent == "Notes.app")
        #expect(AppLocator.find("aplicativoquenaoexiste123") == nil)
    }
}

@Suite struct PolicyTests {
    struct Danger: Tool {
        let risk = ToolRisk.confirm
        let spec = ToolSpec(name: "danger", description: "", parametersJSON: "{}")
        func run(_ args: [String: Any]) async -> ToolResult { ToolResult("ran") }
    }

    @Test func confirmToolsNeedApproval() async {
        let log = AuditLog(url: FileManager.default.temporaryDirectory.appendingPathComponent("audit-\(UUID()).jsonl"))
        let denied = ToolRegistry(approval: { _ in false }, audit: log)
        denied.register(Danger())
        let r1 = await denied.execute(ToolCall(id: "1", name: "danger", argumentsJSON: "{}"))
        #expect(!r1.ok)

        let allowed = ToolRegistry(approval: { _ in true }, audit: log)
        allowed.register(Danger())
        let r2 = await allowed.execute(ToolCall(id: "2", name: "danger", argumentsJSON: "{}"))
        #expect(r2.ok && r2.output == "ran")

        let unknown = await allowed.execute(ToolCall(id: "3", name: "rm_rf", argumentsJSON: "{}"))
        #expect(!unknown.ok)
    }
}

@Suite struct TextTests {
    @Test func cleansWhisperArtifacts() {
        #expect(Transcriber.clean(" [BLANK_AUDIO] Olá (música)  mundo ") == "Olá mundo")
        #expect(!Transcriber.isMeaningful("..."))
        #expect(!Transcriber.isMeaningful("Legendas pela comunidade Amara.org"))
        #expect(Transcriber.isMeaningful("Abra o Safari"))
        #expect(OllamaProvider.stripThinking("<think>x</think> Oi") == "Oi")
    }
}

@Suite struct SpeechTextTests {
    @Test func chunksSentencesAsTheyArrive() {
        var c = SentenceChunker()
        var out: [String] = []
        for d in ["Claro, ", "vou abrir o Safari agora", ". Depois ", "posso ajudar com", " mais alguma coisa? ", "Ok"] {
            out += c.push(d)
        }
        #expect(out == ["Claro, vou abrir o Safari agora.", "Depois posso ajudar com mais alguma coisa?"])
        #expect(c.flush() == "Ok")
    }

    @Test func doesNotSplitDecimalsOrShortFragments() {
        var c = SentenceChunker()
        #expect(c.push("A versão 3.5 é boa. Sim. ").isEmpty == false)
        #expect(SentenceChunker.clean("**Olá** _mundo_ `x`") == "Olá mundo x")
    }

    @Test func matchesConfigurableWakePhrase() {
        #expect(WakePhrase.match("Ei, Jarvis! Abra o Safari.", phrase: "Ei Jarvis") == (true, "Abra o Safari"))
        #expect(WakePhrase.match("Hei Jarvis", phrase: "Ei Jarvis").matched)
        #expect(WakePhrase.match("Ei Jarbas, tudo bem", phrase: "Ei Jarvis").matched)   // close mishearing
        #expect(!WakePhrase.match("Hoje está calor", phrase: "Ei Jarvis").matched)
        #expect(WakePhrase.stripLeadingWake("Hey Jarvis, que horas são?", phrase: "Hey Jarvis") == "que horas são")
        #expect(WakePhrase.stripLeadingWake("Abra as notas", phrase: "Hey Jarvis") == "Abra as notas")
        #expect(WakePhrase.isHeyJarvis("Hey, Jarvis"))
    }
}

@Suite struct WAVTests {
    @Test func roundTrip() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("t-\(UUID()).wav")
        let src: [Float] = (0..<1600).map { sin(Float($0) / 10) * 0.5 }
        try WAV.write(samples: src, sampleRate: 16_000, to: url)
        let back = try #require(WAV.readPCM16(url))
        #expect(back.count == src.count)
        #expect(abs(back[100] - src[100]) < 0.001)
    }
}
