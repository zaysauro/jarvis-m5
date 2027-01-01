import AppKit
import Foundation

/// Real actions on the Mac: websites, browser searches and tabs, files and folders, Shortcuts and (with
/// confirmation every time) terminal commands.
enum Browser {
    /// Bundle id → (name used by AppleScript, family)
    static let scriptable: [String: (String, Family)] = [
        "com.apple.Safari": ("Safari", .safari), "com.google.Chrome": ("Google Chrome", .chromium),
        "com.brave.Browser": ("Brave Browser", .chromium), "com.microsoft.edgemac": ("Microsoft Edge", .chromium),
        "company.thebrowser.Browser": ("Arc", .chromium), "com.vivaldi.Vivaldi": ("Vivaldi", .chromium),
    ]
    enum Family { case safari, chromium }

    static var defaultBundleID: String? {
        NSWorkspace.shared.urlForApplication(toOpen: URL(string: "https://example.com")!).flatMap { Bundle(url: $0)?.bundleIdentifier }
    }

    /// The browser to script: the one the user named, else the default browser, else Safari.
    static func pick(_ name: String?) -> (String, Family)? {
        if let n = name?.lowercased(), !n.isEmpty {
            return scriptable.values.first { $0.0.lowercased().contains(n) || n.contains($0.0.lowercased().split(separator: " ").first.map(String.init) ?? "") }
        }
        if let id = defaultBundleID, let b = scriptable[id] { return b }
        return scriptable["com.apple.Safari"]
    }

    static func normalizeURL(_ s: String) -> URL? {
        var t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        let known = ["youtube": "youtube.com", "google": "google.com", "gmail": "mail.google.com", "netflix": "netflix.com",
                     "instagram": "instagram.com", "whatsapp": "web.whatsapp.com", "github": "github.com", "x": "x.com",
                     "twitter": "x.com", "linkedin": "linkedin.com", "spotify": "open.spotify.com", "chatgpt": "chatgpt.com",
                     "claude": "claude.ai", "facebook": "facebook.com", "reddit": "reddit.com", "maps": "maps.google.com",
                     "google maps": "maps.google.com", "drive": "drive.google.com", "agenda": "calendar.google.com"]
        if let k = known[t.lowercased()] { t = k }
        if !t.contains("://") {
            guard t.contains("."), !t.contains(" ") else { return nil }
            t = "https://" + t
        }
        guard let u = URL(string: t), ["http", "https"].contains(u.scheme?.lowercased() ?? ""), u.host != nil else { return nil }
        return u
    }

    static func open(_ url: URL, in browser: String?) async -> ToolResult {
        let cfg = NSWorkspace.OpenConfiguration(); cfg.activates = true
        do {
            if let b = browser, !b.isEmpty, let app = AppLocator.find(b) {
                _ = try await NSWorkspace.shared.open([url], withApplicationAt: app, configuration: cfg)
                return ToolResult("Aberto no \(AppLocator.appName(app)): \(url.absoluteString)")
            }
            _ = try await NSWorkspace.shared.open(url, configuration: cfg)
            return ToolResult("Aberto no navegador: \(url.absoluteString)")
        } catch {
            return ToolResult("Não consegui abrir \(url.absoluteString): \(error.localizedDescription)", ok: false)
        }
    }
}

/// Runs AppleScript through osascript (macOS asks the user once to allow JARVIS to control each app).
enum AppleScript {
    /// Killed by our timeout: almost always macOS still waiting for the one-time Automation permission.
    static let timedOut = "o app não respondeu a tempo. Se apareceu um aviso do macOS pedindo para controlar o navegador, clique em Permitir e peça de novo; senão, veja Ajustes do Sistema › Privacidade e Segurança › Automação."

    static func run(_ source: String, timeout: Double = 15) async -> (ok: Bool, output: String) {
        await withCheckedContinuation { cont in
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
            p.arguments = ["-e", source]
            let out = Pipe(), err = Pipe()
            p.standardOutput = out; p.standardError = err
            do { try p.run() } catch { cont.resume(returning: (false, "\(error)")); return }
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout) { if p.isRunning { p.terminate() } }
            DispatchQueue.global().async {
                let o = out.fileHandleForReading.readDataToEndOfFile(), e = err.fileHandleForReading.readDataToEndOfFile()
                p.waitUntilExit()
                var text = String(decoding: p.terminationStatus == 0 ? o : e, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                if p.terminationReason == .uncaughtSignal { text = timedOut }
                cont.resume(returning: (p.terminationStatus == 0, text))
            }
        }
    }

    static func quote(_ s: String) -> String { "\"" + s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\"" }

    static func explain(_ err: String) -> String {
        if err.contains("-1743") || err.lowercased().contains("not authorized") {
            return "O macOS não autorizou o JARVIS a controlar esse app. Libere em Ajustes do Sistema › Privacidade e Segurança › Automação › JARVIS M5."
        }
        return err
    }
}

public struct OpenURLTool: Tool {
    public init() {}
    public let risk = ToolRisk.safe
    public let spec = ToolSpec(name: "open_website",
        description: "Abre um site no navegador (nova aba). Use para 'abra o YouTube', 'entre no G1', 'abra github.com'. Aceita nome conhecido (youtube, google, gmail, netflix, whatsapp…) ou endereço.",
        parametersJSON: schema(["url": ("string", "Endereço ou nome do site, ex.: youtube, g1.globo.com, https://…"),
                                "browser": ("string", "Navegador específico (opcional): Safari, Chrome, Arc…")], required: ["url"]))
    public func run(_ args: [String: Any]) async -> ToolResult {
        let raw = str(args, "url") ?? ""
        guard let url = Browser.normalizeURL(raw) else {
            // Not an address: search for it instead of failing.
            return await BrowserSearchTool().run(["query": raw, "browser": str(args, "browser") ?? ""])
        }
        return await Browser.open(url, in: str(args, "browser"))
    }
}

public struct BrowserSearchTool: Tool {
    public init() {}
    public let risk = ToolRisk.safe
    public let spec = ToolSpec(name: "browser_search",
        description: "Abre uma pesquisa no navegador para o usuário ver: Google (padrão), YouTube, Google Maps, Google Imagens ou Wikipedia. Ex.: 'pesquise vídeos de jazz no YouTube', 'procure restaurantes perto de mim no mapa'.",
        parametersJSON: schema(["query": ("string", "O que pesquisar"),
                                "site": ("string", "google, youtube, maps, imagens ou wikipedia (padrão google)"),
                                "browser": ("string", "Navegador específico (opcional)")], required: ["query"]))
    public func run(_ args: [String: Any]) async -> ToolResult {
        let q = str(args, "query") ?? ""
        guard !q.isEmpty else { return ToolResult("Faltou o que pesquisar.", ok: false) }
        let site = (str(args, "site") ?? "google").lowercased()
        let base: (String, String) = site.contains("youtube") ? ("https://www.youtube.com/results", "search_query")
            : site.contains("map") || site.contains("mapa") ? ("https://www.google.com/maps/search/", "")
            : site.contains("imag") ? ("https://www.google.com/search?tbm=isch", "q")
            : site.contains("wiki") ? ("https://pt.wikipedia.org/w/index.php", "search")
            : ("https://www.google.com/search", "q")
        var url: URL?
        if base.1.isEmpty {
            url = URL(string: base.0 + (q.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? ""))
        } else {
            var c = URLComponents(string: base.0)!
            c.queryItems = (c.queryItems ?? []) + [URLQueryItem(name: base.1, value: q)]
            url = c.url
        }
        guard let u = url else { return ToolResult("Pesquisa inválida.", ok: false) }
        let r = await Browser.open(u, in: str(args, "browser"))
        return r.ok ? ToolResult("Pesquisa “\(q)” aberta (\(site)) no navegador.") : r
    }
}

public struct BrowserTabsTool: Tool {
    public init() {}
    /// Listing/switching is harmless; closing tabs asks first (unsaved work in a page could be lost).
    public let risk = ToolRisk.safe
    private static func action(_ args: [String: Any]) -> String { (str(args, "action") ?? "list").lowercased() }
    public func risk(for args: [String: Any]) -> ToolRisk { Self.action(args) == "close" ? .confirm : .safe }
    public func describe(_ args: [String: Any]) -> String {
        let n = (args["index"] as? Int).map(String.init) ?? str(args, "index")
        return "Fechar a aba \(n ?? "atual") do navegador (o que não foi salvo na página se perde)"
    }
    public let spec = ToolSpec(name: "browser_tabs",
        description: "Controla as abas do navegador (Safari, Chrome, Brave, Edge, Arc): list (lista abas), new (nova aba, com url opcional), switch (vai para a aba nº), close (fecha a aba nº ou a atual), reload.",
        parametersJSON: schema(["action": ("string", "list, new, switch, close ou reload"),
                                "index": ("integer", "Número da aba na janela da frente, como em list (opcional; padrão a atual)"),
                                "url": ("string", "Para new: site a abrir (opcional)"),
                                "browser": ("string", "Navegador (opcional; padrão o navegador padrão)")], required: ["action"]))

    public func run(_ args: [String: Any]) async -> ToolResult {
        guard let (name, family) = Browser.pick(str(args, "browser")) else {
            return ToolResult("Esse navegador não aceita automação de abas (Firefox não aceita). Use Safari, Chrome, Brave, Edge ou Arc.", ok: false)
        }
        let action = Self.action(args)
        let idx = Int(str(args, "index") ?? "")
        let app = AppleScript.quote(name)
        let safari = family == .safari
        let tabRef = idx.map { "tab \($0) of front window" } ?? (safari ? "current tab of front window" : "active tab of front window")
        var script: String
        switch action {
        case "list":
            script = safari
                ? "tell application \(app)\nset out to \"\"\nset i to 0\nrepeat with t in tabs of front window\nset i to i + 1\nset out to out & i & \". \" & (name of t) & \" — \" & (URL of t) & linefeed\nend repeat\nreturn out\nend tell"
                : "tell application \(app)\nset out to \"\"\nset i to 0\nrepeat with t in tabs of front window\nset i to i + 1\nset out to out & i & \". \" & (title of t) & \" — \" & (URL of t) & linefeed\nend repeat\nreturn out\nend tell"
        case "new":
            let u = str(args, "url").flatMap(Browser.normalizeURL)?.absoluteString
            if safari {
                script = "tell application \(app)\nactivate\nif (count of windows) = 0 then make new document\ntell front window\nset current tab to (make new tab\(u.map { " with properties {URL:\(AppleScript.quote($0))}" } ?? ""))\nend tell\nend tell"
            } else {
                script = "tell application \(app)\nactivate\nif (count of windows) = 0 then make new window\ntell front window to make new tab\(u.map { " with properties {URL:\(AppleScript.quote($0))}" } ?? "")\nend tell"
            }
        case "switch":
            guard let i = idx else { return ToolResult("Diga o número da aba (use list para ver).", ok: false) }
            script = safari ? "tell application \(app)\nactivate\nset current tab of front window to tab \(i) of front window\nend tell"
                            : "tell application \(app)\nactivate\nset active tab index of front window to \(i)\nend tell"
        case "close":
            script = "tell application \(app) to close \(tabRef)"
        case "reload":
            script = safari ? "tell application \(app) to tell \(tabRef) to do JavaScript \"location.reload()\""
                            : "tell application \(app) to reload \(tabRef)"
        default:
            return ToolResult("Ação desconhecida: \(action).", ok: false)
        }
        let (ok, out) = await AppleScript.run(script)
        guard ok else { return ToolResult("Falhou no \(name): \(AppleScript.explain(out))", ok: false) }
        switch action {
        case "list": return ToolResult(out.isEmpty ? "Nenhuma aba aberta no \(name)." : "Abas do \(name):\n\(out)")
        case "new": return ToolResult("Nova aba aberta no \(name)\(str(args, "url").map { " com \($0)" } ?? "").")
        case "switch": return ToolResult("Aba \(idx!) do \(name) ativada.")
        case "close": return ToolResult("Aba \(idx.map(String.init) ?? "atual") do \(name) fechada.")
        default: return ToolResult("Aba recarregada no \(name).")
        }
    }
}

public struct OpenPathTool: Tool {
    public init() {}
    public let risk = ToolRisk.safe
    public let spec = ToolSpec(name: "open_path",
        description: "Abre uma pasta no Finder ou um arquivo no app padrão. Atalhos: downloads, documentos, mesa (desktop), imagens, músicas, filmes, home, aplicativos. Também aceita caminho como ~/Projetos/relatorio.pdf.",
        parametersJSON: schema(["path": ("string", "Pasta conhecida ou caminho do arquivo/pasta"),
                                "reveal": ("boolean", "true para só mostrar o item selecionado no Finder")], required: ["path"]))
    public func run(_ args: [String: Any]) async -> ToolResult {
        let raw = (str(args, "path") ?? "").trimmingCharacters(in: .whitespaces)
        let known: [String: FileManager.SearchPathDirectory] = ["downloads": .downloadsDirectory, "documentos": .documentDirectory,
            "documents": .documentDirectory, "mesa": .desktopDirectory, "desktop": .desktopDirectory, "imagens": .picturesDirectory,
            "fotos": .picturesDirectory, "músicas": .musicDirectory, "musicas": .musicDirectory, "filmes": .moviesDirectory,
            "aplicativos": .applicationDirectory]
        var url: URL
        if let d = known[raw.lowercased()], let u = FileManager.default.urls(for: d, in: d == .applicationDirectory ? .localDomainMask : .userDomainMask).first {
            url = u
        } else if ["home", "início", "inicio", "~"].contains(raw.lowercased()) {
            url = FileManager.default.homeDirectoryForCurrentUser
        } else {
            url = URL(fileURLWithPath: NSString(string: raw).expandingTildeInPath)
        }
        guard FileManager.default.fileExists(atPath: url.path) else { return ToolResult("Não encontrei \(raw).", ok: false) }
        if (args["reveal"] as? Bool) == true || str(args, "reveal") == "true" {
            NSWorkspace.shared.activateFileViewerSelecting([url])
            return ToolResult("Mostrando \(url.lastPathComponent) no Finder.")
        }
        let ok = NSWorkspace.shared.open(url)
        return ok ? ToolResult("Aberto: \(url.path)") : ToolResult("Não consegui abrir \(url.path).", ok: false)
    }
}

public struct RunShortcutTool: Tool {
    public init() {}
    public let risk = ToolRisk.confirm
    public let spec = ToolSpec(name: "run_shortcut",
        description: "Executa um atalho do app Atalhos (Shortcuts) do usuário pelo nome — serve para automações da casa, mensagens, rotinas etc. Use list para ver os atalhos disponíveis.",
        parametersJSON: schema(["name": ("string", "Nome do atalho, ou 'list' para listar"), "input": ("string", "Texto de entrada (opcional)")], required: ["name"]))
    public func describe(_ args: [String: Any]) -> String { "Executar o atalho “\(str(args, "name") ?? "?")”" }
    public func run(_ args: [String: Any]) async -> ToolResult {
        let name = str(args, "name") ?? ""
        let list = name.lowercased() == "list"
        var a = list ? ["list"] : ["run", name]
        if !list, let i = str(args, "input"), !i.isEmpty {
            let f = FileManager.default.temporaryDirectory.appendingPathComponent("jarvis-shortcut-\(UUID().uuidString).txt")
            try? i.write(to: f, atomically: true, encoding: .utf8)
            a += ["--input-path", f.path]
        }
        let (code, out) = await Shell.run("/usr/bin/shortcuts", a, timeout: 60)
        if code != 0 { return ToolResult("O atalho falhou: \(out.prefix(300))", ok: false) }
        return ToolResult(list ? "Atalhos disponíveis:\n\(out.prefix(2000))" : "Atalho “\(name)” executado.\(out.isEmpty ? "" : " Resultado: \(out.prefix(800))")")
    }
}

public struct RunCommandTool: Tool {
    public init() {}
    /// Always asks: the exact command is shown in the approval dialog. sudo is refused.
    public let risk = ToolRisk.confirm
    public let spec = ToolSpec(name: "run_command",
        description: "Executa um comando de terminal (zsh) no Mac quando nenhuma outra ferramenta resolve, ex.: listar arquivos, ver espaço de uma pasta, git status. O usuário confirma cada comando. Nunca use sudo.",
        parametersJSON: schema(["command": ("string", "Comando zsh completo"), "cwd": ("string", "Pasta onde rodar (opcional, padrão home)")], required: ["command"]))
    public func describe(_ args: [String: Any]) -> String { "Executar no terminal:\n\(str(args, "command") ?? "")" }
    public func run(_ args: [String: Any]) async -> ToolResult {
        let cmd = str(args, "command") ?? ""
        if cmd.range(of: "(^|[;&|\\s])sudo\\s", options: .regularExpression) != nil {
            return ToolResult("Não executo comandos com sudo.", ok: false)
        }
        let cwd = NSString(string: str(args, "cwd") ?? "~").expandingTildeInPath
        let (code, out) = await Shell.run("/bin/zsh", ["-lc", "cd \(AppleScript.quote(cwd)) && \(cmd)"], timeout: 60)
        return ToolResult("código \(code)\n\(String(out.suffix(4000)))", ok: code == 0)
    }
}

enum Shell {
    static func run(_ exe: String, _ args: [String], stdin: String? = nil, timeout: Double) async -> (Int32, String) {
        await withCheckedContinuation { cont in
            let p = Process()
            p.executableURL = URL(fileURLWithPath: exe)
            p.arguments = args
            let out = Pipe(), inP = Pipe()
            p.standardOutput = out; p.standardError = out
            if stdin != nil { p.standardInput = inP }
            do { try p.run() } catch { cont.resume(returning: (-1, "\(error)")); return }
            if let s = stdin { inP.fileHandleForWriting.write(Data(s.utf8)); try? inP.fileHandleForWriting.close() }
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout) { if p.isRunning { p.terminate() } }
            DispatchQueue.global().async {
                let d = out.fileHandleForReading.readDataToEndOfFile()
                p.waitUntilExit()
                cont.resume(returning: (p.terminationStatus, String(decoding: d, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)))
            }
        }
    }
}

/// Catches replies that claim an action ("abri o YouTube") when no tool ran.
public enum ActionClaim {
    static let requestRe = try! NSRegularExpression(pattern: "\\b(abr[aei]\\w*|fech[aeo]\\w*|pesquis\\w*|procur\\w*|busqu\\w*|coloqu\\w*|coloc\\w*|toqu\\w*|tocar|paus\\w*|lig[au]\\w*|deslig\\w*|aument\\w*|diminu\\w*|cri[ae]\\w*|marqu\\w*|marc[ae]\\w*|agend\\w*|lembr\\w*|envi[ae]\\w*|mand[ae]\\w*|execut\\w*|rod[ae]r?|entr[ae]\\w*|acess[ae]\\w*|mostr[ae]\\w*|volt[ae]\\w*|recarreg\\w*|open|close|search|play)\\b", options: [.caseInsensitive])
    static let claimRe = try! NSRegularExpression(pattern: "\\b(abri|abrindo|aberto|aberta|fechei|fechado|fechada|pesquisei|procurei|coloquei|criei|criado|criada|marquei|agendei|agendado|enviei|mandei|executei|executado|liguei|desliguei|ajustei|toquei|tocando|acessei|recarreguei|pronto|feito|prontinho|done|opened)\\b", options: [.caseInsensitive])

    static func matches(_ re: NSRegularExpression, _ s: String) -> Bool {
        re.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)) != nil
    }
    public static func isActionRequest(_ text: String) -> Bool { matches(requestRe, text) }
    public static func isUnbacked(request: String, reply: String, toolsUsed: [String]) -> Bool {
        toolsUsed.isEmpty && isActionRequest(request) && matches(claimRe, reply)
    }
}
