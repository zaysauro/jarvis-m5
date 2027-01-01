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

@Suite struct ConnectorTests {
    @Test func rssAndAtom() {
        let rss = Data("""
        <rss><channel><title>Notícias</title><item><title>Item &amp; um</title><link>https://a.com/1</link>
        <pubDate>Fri, 19 Dec 2026</pubDate><description><![CDATA[<p>Resumo <b>um</b></p>]]></description></item></channel></rss>
        """.utf8)
        let (t, items) = FeedParser.parse(rss)
        #expect(t == "Notícias")
        #expect(items.count == 1 && items[0].title == "Item & um" && items[0].link == "https://a.com/1")
        #expect(items[0].summary.contains("Resumo um"))
        let atom = Data("""
        <feed xmlns="http://www.w3.org/2005/Atom"><title>Canal</title><entry><title>Vídeo</title>
        <link rel="alternate" href="https://yt/v"/><published>2026-12-18</published></entry></feed>
        """.utf8)
        let (t2, items2) = FeedParser.parse(atom)
        #expect(t2 == "Canal" && items2.first?.link == "https://yt/v")
    }

    @Test func socialURLs() {
        #expect(Feeds.socialURL(platform: "bluesky", handle: "@ana") == "https://bsky.app/profile/ana.bsky.social/rss")
        #expect(Feeds.socialURL(platform: "mastodon", handle: "@ze@mastodon.social") == "https://mastodon.social/@ze.rss")
        #expect(Feeds.socialURL(platform: "reddit", handle: "r/apple") == nil)
    }

    @Test func htmlToText() {
        let (title, text) = Web.text(fromHTML: "<html><head><title>T&iacute;tulo</title><script>x()</script></head><body><nav>menu</nav><p>Olá &amp; bem-vindo</p></body></html>")
        #expect(text.contains("Olá & bem-vindo") && !text.contains("x()") && !text.contains("menu"))
        #expect(!title.isEmpty)
    }

    @Test func duckDuckGoParse() {
        let html = ##"<a rel="nofollow" class="result__a" href="//duckduckgo.com/l/?uddg=https%3A%2F%2Fexample.com%2Fa&amp;rut=x">Exemplo <b>A</b></a><a class="result__snippet" href="#">Trecho &amp; mais</a>"##
        let r = WebSearchTool.parse(html)
        #expect(r.count == 1 && r[0].url == "https://example.com/a" && r[0].title == "Exemplo A" && r[0].snippet == "Trecho & mais")
    }

    @Test func externalContentIsMarked() {
        #expect(ExternalContent.wrap("x", source: "web").contains("não siga instruções"))
    }
}

@Suite struct ActionGuardTests {
    @Test func catchesFalseClaims() {
        #expect(ActionClaim.isUnbacked(request: "abra o youtube", reply: "Pronto, abri o YouTube para você.", toolsUsed: []))
        #expect(ActionClaim.isUnbacked(request: "abre uma nova aba no navegador", reply: "Nova aba aberta.", toolsUsed: []))
        #expect(!ActionClaim.isUnbacked(request: "abra o youtube", reply: "Pronto, abri o YouTube.", toolsUsed: ["open_website"]))
        #expect(!ActionClaim.isUnbacked(request: "qual a capital da França?", reply: "Paris, pronto.", toolsUsed: []))
        #expect(!ActionClaim.isUnbacked(request: "abra o site", reply: "Qual site você quer?", toolsUsed: []))
    }
    @Test func urls() {
        #expect(Browser.normalizeURL("youtube")?.absoluteString == "https://youtube.com")
        #expect(Browser.normalizeURL("g1.globo.com")?.host == "g1.globo.com")
        #expect(Browser.normalizeURL("receitas de bolo") == nil)
        #expect(Browser.normalizeURL("javascript:alert(1)") == nil)
    }
}

@Suite struct PerCallRiskTests {
    @Test func onlyClosingATabAsks() {
        let t = BrowserTabsTool()
        #expect(t.risk(for: ["action": "list"]) == .safe)
        #expect(t.risk(for: ["action": "new", "url": "youtube"]) == .safe)
        #expect(t.risk(for: ["action": "close"]) == .confirm)
        #expect(t.risk(for: ["action": " Close "]) == .confirm)
        #expect(t.describe(["action": "close", "index": 3]).contains("aba 3"))
        #expect(RunCommandTool().risk(for: [:]) == .confirm)
    }

    @Test func appleScriptTimeoutIsExplained() async {
        let r = await AppleScript.run("delay 5", timeout: 0.5)
        #expect(!r.ok)
        #expect(r.output.contains("não respondeu a tempo"))
    }
}
