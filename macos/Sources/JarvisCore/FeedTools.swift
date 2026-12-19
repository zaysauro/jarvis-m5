import Foundation

/// RSS / Atom reader for news and social sources that publish feeds without a login:
/// YouTube, Bluesky, Mastodon, blogs and news sites (Reddit, X, Instagram and LinkedIn need a login: use MCP).
public struct FeedItem: Sendable { public var title: String; public var link: String; public var date: String; public var summary: String }

final class FeedParser: NSObject, XMLParserDelegate {
    private(set) var feedTitle = ""
    private(set) var items: [FeedItem] = []
    private var cur: [String: String]?
    private var text = ""
    private var link = ""

    static func parse(_ data: Data) -> (String, [FeedItem]) {
        let p = FeedParser(); let x = XMLParser(data: data); x.delegate = p; x.parse()
        return (p.feedTitle, p.items)
    }

    func parser(_ parser: XMLParser, didStartElement el: String, namespaceURI: String?, qualifiedName: String?, attributes: [String: String] = [:]) {
        text = ""
        let name = el.lowercased()
        if name == "item" || name == "entry" { cur = [:]; link = "" }
        if name == "link", cur != nil, let href = attributes["href"], link.isEmpty || attributes["rel"] == "alternate" { link = href }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) { text += string }
    func parser(_ parser: XMLParser, foundCDATA CDATABlock: Data) { text += String(decoding: CDATABlock, as: UTF8.self) }

    func parser(_ parser: XMLParser, didEndElement el: String, namespaceURI: String?, qualifiedName: String?) {
        let name = el.lowercased(), t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if cur == nil {
            if name == "title", feedTitle.isEmpty { feedTitle = t }
            return
        }
        switch name {
        case "title": cur?["title"] = t
        case "link": if !t.isEmpty { link = t }
        case "pubdate", "published", "updated", "dc:date": if cur?["date"] == nil { cur?["date"] = t }
        case "description", "summary", "content", "content:encoded", "media:description":
            if (cur?["summary"] ?? "").count < t.count { cur?["summary"] = t }
        case "item", "entry":
            if let c = cur {
                let summary = Web.decodeEntities(Web.text(fromHTML: "<p>" + (c["summary"] ?? "") + "</p>").text)
                items.append(FeedItem(title: Web.decodeEntities(c["title"] ?? ""), link: link, date: c["date"] ?? "",
                                      summary: String(summary.replacingOccurrences(of: "\n", with: " ").prefix(400))))
            }
            cur = nil
        default: break
        }
    }
}

enum Feeds {
    /// Turns a social profile into its public feed URL.
    static func socialURL(platform: String, handle: String) -> String? {
        let h = handle.trimmingCharacters(in: .whitespaces).trimmingCharacters(in: CharacterSet(charactersIn: "@/"))
        switch platform.lowercased() {
        case "reddit": return nil   // Reddit now requires a login even for RSS
        case "bluesky", "bsky": return "https://bsky.app/profile/\(h.contains(".") ? h : h + ".bsky.social")/rss"
        case "youtube":
            if h.hasPrefix("UC") { return "https://www.youtube.com/feeds/videos.xml?channel_id=\(h)" }
            return nil
        case "mastodon":
            let parts = h.split(separator: "@")   // user@server
            return parts.count == 2 ? "https://\(parts[1])/@\(parts[0]).rss" : nil
        default: return nil
        }
    }

    static func fetch(_ urlString: String, limit: Int) async -> Result<(String, [FeedItem]), Error> {
        guard let url = URL(string: urlString), url.scheme == "https" || url.scheme == "http" else { return .failure(URLError(.badURL)) }
        do {
            let (d, http) = try await Web.get(url, timeout: 15)
            guard (200..<300).contains(http.statusCode) else { return .failure(URLError(.badServerResponse)) }
            let (title, items) = FeedParser.parse(d)
            return .success((title, Array(items.prefix(limit))))
        } catch { return .failure(error) }
    }

    static func render(_ name: String, _ items: [FeedItem]) -> String {
        "## \(name)\n" + items.map { "- \($0.title) (\($0.date))\n  \($0.summary)\n  \($0.link)" }.joined(separator: "\n")
    }
}

public struct ReadFeedsTool: Tool {
    public init() {}
    public let risk = ToolRisk.safe
    public let spec = ToolSpec(name: "read_feeds",
        description: "Lê as novidades das fontes que o usuário acompanha (notícias, YouTube, Bluesky, Mastodon, blogs), para resumir 'o que há de novo'. Sem parâmetros lê todas; 'name' filtra uma fonte.",
        parametersJSON: schema(["name": ("string", "Nome de uma fonte (opcional)"), "per_feed": ("integer", "Itens por fonte (padrão 5)")], required: []))
    public func run(_ args: [String: Any]) async -> ToolResult {
        var feeds = JarvisConfig.load().feeds
        if let n = str(args, "name"), !n.isEmpty { feeds = feeds.filter { $0.name.localizedCaseInsensitiveContains(n) } }
        guard !feeds.isEmpty else {
            return ToolResult("Nenhuma fonte cadastrada. Use add_feed (ex.: Reddit r/apple, Bluesky, YouTube, sites de notícias).")
        }
        let per = Int(str(args, "per_feed") ?? "") ?? 5
        let parts = await withTaskGroup(of: (Int, String).self) { g in
            for (i, f) in feeds.enumerated() {
                g.addTask {
                    switch await Feeds.fetch(f.url, limit: per) {
                    case .success((_, let items)): return (i, Feeds.render(f.name, items))
                    case .failure(let e): return (i, "## \(f.name)\n(indisponível: \(e.localizedDescription))")
                    }
                }
            }
            var out: [(Int, String)] = []
            for await r in g { out.append(r) }
            return out.sorted { $0.0 < $1.0 }.map(\.1)
        }
        return ToolResult(ExternalContent.wrap(String(parts.joined(separator: "\n\n").prefix(9000)), source: "feeds"))
    }
}

public struct ReadFeedTool: Tool {
    public init() {}
    public let risk = ToolRisk.safe
    public let spec = ToolSpec(name: "read_social",
        description: "Lê as postagens públicas recentes de um perfil ou comunidade: bluesky (handle), mastodon (usuario@servidor), youtube (id do canal UC…), ou qualquer URL de feed RSS/Atom.",
        parametersJSON: schema(["platform": ("string", "bluesky, mastodon, youtube ou rss"),
                                "handle": ("string", "Perfil, ou a URL do feed quando platform=rss"),
                                "limit": ("integer", "Quantos itens (padrão 8)")], required: ["platform", "handle"]))
    public func run(_ args: [String: Any]) async -> ToolResult {
        let platform = str(args, "platform") ?? "rss", handle = str(args, "handle") ?? ""
        guard let url = platform == "rss" ? handle : Feeds.socialURL(platform: platform, handle: handle) else {
            return ToolResult("Não sei ler \(platform) “\(handle)”. Reddit, X/Twitter, Instagram, TikTok e LinkedIn exigem login e não oferecem feed público; dá para ligar um servidor MCP para eles.", ok: false)
        }
        switch await Feeds.fetch(url, limit: Int(str(args, "limit") ?? "") ?? 8) {
        case .success((let title, let items)):
            return ToolResult(ExternalContent.wrap(Feeds.render(title.isEmpty ? handle : title, items), source: platform))
        case .failure(let e):
            return ToolResult("Não consegui ler o feed (\(url)): \(e.localizedDescription)", ok: false)
        }
    }
}

public struct AddFeedTool: Tool {
    public init() {}
    public let risk = ToolRisk.safe
    public let spec = ToolSpec(name: "add_feed",
        description: "Adiciona uma fonte às que o usuário acompanha (para read_feeds): um perfil social (bluesky, mastodon, youtube) ou uma URL RSS/Atom.",
        parametersJSON: schema(["name": ("string", "Nome curto da fonte"), "platform": ("string", "bluesky, mastodon, youtube ou rss"),
                                "handle": ("string", "Perfil ou URL do feed")], required: ["name", "platform", "handle"]))
    public func run(_ args: [String: Any]) async -> ToolResult {
        let platform = str(args, "platform") ?? "rss", handle = str(args, "handle") ?? "", name = str(args, "name") ?? handle
        guard let url = platform == "rss" ? handle : Feeds.socialURL(platform: platform, handle: handle) else {
            return ToolResult("Essa fonte não tem feed público.", ok: false)
        }
        if case .failure(let e) = await Feeds.fetch(url, limit: 1) { return ToolResult("O feed não respondeu (\(e.localizedDescription)); não adicionei.", ok: false) }
        var c = JarvisConfig.load()
        c.feeds.removeAll { $0.url == url }
        c.feeds.append(FeedSource(name: name, url: url))
        c.save()
        return ToolResult("Fonte “\(name)” adicionada (\(c.feeds.count) no total).")
    }
}
