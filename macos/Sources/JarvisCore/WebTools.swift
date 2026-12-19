import Foundation

/// Web access for research: a search (DuckDuckGo's HTML endpoint, no account or key) and a page reader
/// that turns HTML into plain text. Everything fetched is wrapped as untrusted external content.
enum Web {
    static let agent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 14_0) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Safari/605.1.15"

    static func get(_ url: URL, timeout: Double = 15) async throws -> (Data, HTTPURLResponse) {
        var req = URLRequest(url: url, timeoutInterval: timeout)
        req.setValue(agent, forHTTPHeaderField: "User-Agent")
        req.setValue("pt-BR,pt;q=0.9,en;q=0.8", forHTTPHeaderField: "Accept-Language")
        let (d, r) = try await URLSession.shared.data(for: req)
        guard let http = r as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        return (d, http)
    }

    static func decodeEntities(_ s: String) -> String {
        var t = s
        let map = ["&amp;": "&", "&lt;": "<", "&gt;": ">", "&quot;": "\"", "&#39;": "'", "&#x27;": "'", "&nbsp;": " ", "&apos;": "'"]
        for (k, v) in map { t = t.replacingOccurrences(of: k, with: v) }
        // Numeric entities
        let re = try! NSRegularExpression(pattern: "&#(x?)([0-9a-fA-F]+);")
        let ns = t as NSString
        var out = "", last = 0
        for m in re.matches(in: t, range: NSRange(location: 0, length: ns.length)) {
            out += ns.substring(with: NSRange(location: last, length: m.range.location - last))
            let hex = ns.substring(with: m.range(at: 1)) == "x"
            if let n = UInt32(ns.substring(with: m.range(at: 2)), radix: hex ? 16 : 10), let u = Unicode.Scalar(n) { out += String(u) }
            last = m.range.location + m.range.length
        }
        return out + ns.substring(from: last)
    }

    /// Readable text from an HTML page: drops scripts, styles, navigation and markup.
    static func text(fromHTML html: String) -> (title: String, text: String) {
        func strip(_ s: String, _ p: String) -> String {
            s.replacingOccurrences(of: p, with: " ", options: [.regularExpression, .caseInsensitive])
        }
        var h = html
        let title = h.range(of: "<title[^>]*>(.*?)</title>", options: [.regularExpression, .caseInsensitive])
            .map { decodeEntities(String(h[$0]).replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)) } ?? ""
        for p in ["<script[\\s\\S]*?</script>", "<style[\\s\\S]*?</style>", "<noscript[\\s\\S]*?</noscript>",
                  "<nav[\\s\\S]*?</nav>", "<footer[\\s\\S]*?</footer>", "<header[\\s\\S]*?</header>", "<svg[\\s\\S]*?</svg>",
                  "<!--[\\s\\S]*?-->"] { h = strip(h, p) }
        h = h.replacingOccurrences(of: "<(br|/p|/div|/h[1-6]|/li|/tr)[^>]*>", with: "\n", options: [.regularExpression, .caseInsensitive])
        h = h.replacingOccurrences(of: "<[^>]+>", with: " ", options: .regularExpression)
        h = decodeEntities(h)
        let lines = h.components(separatedBy: "\n")
            .map { $0.replacingOccurrences(of: "[ \\t]+", with: " ", options: .regularExpression).trimmingCharacters(in: .whitespaces) }
            .filter { $0.count > 2 }
        return (title.trimmingCharacters(in: .whitespacesAndNewlines), lines.joined(separator: "\n"))
    }
}

public struct WebSearchTool: Tool {
    public init() {}
    public let risk = ToolRisk.safe
    public let spec = ToolSpec(name: "web_search",
        description: "Pesquisa na internet (notícias, fatos atuais, preços, documentação). Retorna títulos, links e trechos. Use read_webpage para ler um resultado.",
        parametersJSON: schema(["query": ("string", "O que pesquisar, de preferência em poucas palavras"),
                                "max_results": ("integer", "Quantos resultados (padrão 6)")], required: ["query"]))

    public func run(_ args: [String: Any]) async -> ToolResult {
        guard let q = str(args, "query"), !q.isEmpty else { return ToolResult("Faltou o termo da pesquisa.", ok: false) }
        let n = Int(str(args, "max_results") ?? "") ?? 6
        var comps = URLComponents(string: "https://html.duckduckgo.com/html/")!
        comps.queryItems = [URLQueryItem(name: "q", value: q), URLQueryItem(name: "kl", value: "br-pt")]
        do {
            let (d, http) = try await Web.get(comps.url!)
            guard http.statusCode == 200 else { return ToolResult("A pesquisa falhou (HTTP \(http.statusCode)).", ok: false) }
            let html = String(decoding: d, as: UTF8.self)
            let results = Self.parse(html).prefix(max(1, min(n, 10)))
            guard !results.isEmpty else { return ToolResult("Nenhum resultado para “\(q)”.") }
            let body = results.enumerated().map { i, r in "\(i + 1). \(r.title)\n   \(r.url)\n   \(r.snippet)" }.joined(separator: "\n")
            return ToolResult(ExternalContent.wrap(body, source: "pesquisa na web"))
        } catch {
            return ToolResult("Sem acesso à internet: \(error.localizedDescription)", ok: false)
        }
    }

    static func parse(_ html: String) -> [(title: String, url: String, snippet: String)] {
        let linkRe = try! NSRegularExpression(pattern: "<a[^>]*class=\"result__a\"[^>]*href=\"([^\"]+)\"[^>]*>(.*?)</a>", options: [.dotMatchesLineSeparators])
        let snipRe = try! NSRegularExpression(pattern: "class=\"result__snippet\"[^>]*>(.*?)</a>", options: [.dotMatchesLineSeparators])
        let ns = html as NSString
        let links = linkRe.matches(in: html, range: NSRange(location: 0, length: ns.length))
        let snips = snipRe.matches(in: html, range: NSRange(location: 0, length: ns.length))
        func clean(_ s: String) -> String { Web.decodeEntities(s.replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)).trimmingCharacters(in: .whitespacesAndNewlines) }
        var out: [(String, String, String)] = []
        for (i, m) in links.enumerated() {
            var href = Web.decodeEntities(ns.substring(with: m.range(at: 1)))
            // DuckDuckGo wraps links: //duckduckgo.com/l/?uddg=<encoded>
            if let c = URLComponents(string: href.hasPrefix("//") ? "https:" + href : href),
               let u = c.queryItems?.first(where: { $0.name == "uddg" })?.value { href = u }
            if href.contains("duckduckgo.com/y.js") { continue }   // ads
            let snippet = i < snips.count ? clean(ns.substring(with: snips[i].range(at: 1))) : ""
            out.append((clean(ns.substring(with: m.range(at: 2))), href, snippet))
        }
        return out
    }
}

public struct ReadWebpageTool: Tool {
    public init() {}
    public let risk = ToolRisk.safe
    public let spec = ToolSpec(name: "read_webpage",
        description: "Lê o texto de uma página da web (artigo, notícia, documentação) para resumir ou responder perguntas sobre ela.",
        parametersJSON: schema(["url": ("string", "Endereço completo, começando com https://")], required: ["url"]))

    public func run(_ args: [String: Any]) async -> ToolResult {
        guard let s = str(args, "url"), let url = URL(string: s), ["http", "https"].contains(url.scheme ?? "") else {
            return ToolResult("Endereço inválido.", ok: false)
        }
        // Never fetch local or private-network addresses on the model's behalf.
        if let host = url.host?.lowercased(), host == "localhost" || host.hasSuffix(".local") || host.hasPrefix("127.") || host.hasPrefix("10.")
            || host.hasPrefix("192.168.") || host.hasPrefix("169.254.") || host == "::1" || host.range(of: "^172\\.(1[6-9]|2[0-9]|3[01])\\.", options: .regularExpression) != nil {
            return ToolResult("Não leio endereços da rede local.", ok: false)
        }
        do {
            let (d, http) = try await Web.get(url, timeout: 20)
            guard (200..<300).contains(http.statusCode) else { return ToolResult("A página respondeu HTTP \(http.statusCode).", ok: false) }
            let type = http.value(forHTTPHeaderField: "Content-Type") ?? ""
            let raw = String(decoding: d.prefix(3_000_000), as: UTF8.self)
            let (title, text) = type.contains("html") || raw.contains("<html") ? Web.text(fromHTML: raw) : ("", raw)
            let body = (title.isEmpty ? "" : "Título: \(title)\n") + String(text.prefix(7000))
            return ToolResult(ExternalContent.wrap(body, source: url.host ?? "web"))
        } catch {
            return ToolResult("Não consegui abrir a página: \(error.localizedDescription)", ok: false)
        }
    }
}
