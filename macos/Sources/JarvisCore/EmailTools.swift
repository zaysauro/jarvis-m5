import Foundation

/// Read-only Gmail over IMAP via `Sidecar/jarvis_mail.py`. The address lives in config.json (`gmailAddress`),
/// the app password in the Keychain (account `gmail-app-password`). The password goes to the helper on
/// stdin and never reaches the language model.
public enum Gmail {
    public static let keychainAccount = "gmail-app-password"

    public static var isConfigured: Bool {
        !JarvisConfig.load().gmailAddress.isEmpty && Keychain.read(account: keychainAccount) != nil
    }

    public static func connect(address: String, appPassword: String) -> Bool {
        var c = JarvisConfig.load()
        c.gmailAddress = address.trimmingCharacters(in: .whitespaces)
        c.save()
        return Keychain.save(account: keychainAccount, secret: appPassword.replacingOccurrences(of: " ", with: ""))
    }

    static func locateScript() -> String? {
        var c: [String] = []
        if let r = Bundle.main.path(forResource: "jarvis_mail", ofType: "py") { c.append(r) }
        var dir = URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath().deletingLastPathComponent()
        for _ in 0..<5 { c.append(dir.appendingPathComponent("Sidecar/jarvis_mail.py").path); dir = dir.deletingLastPathComponent() }
        c.append(NSString(string: "~/.jarvis-m5/sidecar/jarvis_mail.py").expandingTildeInPath)
        return c.first { FileManager.default.fileExists(atPath: $0) }
    }

    static func request(_ fields: [String: Any]) async -> [String: Any] {
        let config = JarvisConfig.load()
        guard !config.gmailAddress.isEmpty, let pw = Keychain.read(account: keychainAccount) else {
            return ["ok": false, "error": "Gmail não conectado. Peça ao usuário para usar o menu do JARVIS › Conectar Gmail."]
        }
        guard let script = locateScript() else { return ["ok": false, "error": "jarvis_mail.py não encontrado"] }
        var req = fields
        req["user"] = config.gmailAddress
        req["password"] = pw
        return await withCheckedContinuation { cont in
            let p = Process()
            p.executableURL = URL(fileURLWithPath: config.sidecarPython)
            p.arguments = ["-I", script]
            let inP = Pipe(), outP = Pipe()
            p.standardInput = inP; p.standardOutput = outP; p.standardError = FileHandle.nullDevice
            do { try p.run() } catch { cont.resume(returning: ["ok": false, "error": "\(error)"]); return }
            inP.fileHandleForWriting.write((try? JSONSerialization.data(withJSONObject: req)) ?? Data())
            try? inP.fileHandleForWriting.close()
            DispatchQueue.global().async {
                let data = outP.fileHandleForReading.readDataToEndOfFile()
                p.waitUntilExit()
                cont.resume(returning: (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? ["ok": false, "error": "resposta inválida"])
            }
        }
    }

    static func format(_ r: [String: Any]) -> ToolResult {
        guard r["ok"] as? Bool == true else { return ToolResult(r["error"] as? String ?? "Erro no Gmail.", ok: false) }
        if let m = r["message"] as? [String: Any] {
            let body = "De: \(m["from"] ?? "")\nAssunto: \(m["subject"] ?? "")\nData: \(m["date"] ?? "")\n\n\(m["text"] ?? "")"
            return ToolResult(ExternalContent.wrap(body, source: "Gmail"))
        }
        let msgs = r["messages"] as? [[String: Any]] ?? []
        if msgs.isEmpty { return ToolResult("Nenhum e-mail encontrado.") }
        let lines = msgs.map { m in
            "[id \(m["id"] ?? "")]\((m["unread"] as? Bool == true) ? " (não lido)" : "") De: \(m["from"] ?? "") · \(m["date"] ?? "")\n  Assunto: \(m["subject"] ?? "")\n  \(m["preview"] ?? "")"
        }
        return ToolResult(ExternalContent.wrap(lines.joined(separator: "\n"), source: "Gmail"))
    }
}

public struct EmailListTool: Tool {
    public init() {}
    public let risk = ToolRisk.safe
    public let spec = ToolSpec(name: "email_list",
        description: "Lista e-mails recentes da caixa de entrada do Gmail do usuário (somente leitura). Use para 'tenho e-mails novos?', 'resuma meus e-mails'.",
        parametersJSON: schema(["unread_only": ("boolean", "Só não lidos (padrão true)"), "limit": ("integer", "Quantos (padrão 10, máx. 25)")], required: []))
    public func run(_ args: [String: Any]) async -> ToolResult {
        let unread = (args["unread_only"] as? Bool) ?? (str(args, "unread_only").map { $0 != "false" } ?? true)
        return Gmail.format(await Gmail.request(["action": "list", "unread": unread, "limit": Int(str(args, "limit") ?? "") ?? 10]))
    }
}

public struct EmailSearchTool: Tool {
    public init() {}
    public let risk = ToolRisk.safe
    public let spec = ToolSpec(name: "email_search",
        description: "Busca e-mails no Gmail com a sintaxe de busca do Gmail, ex.: 'from:ana newer_than:7d', 'subject:fatura', 'is:unread label:trabalho'.",
        parametersJSON: schema(["query": ("string", "Consulta no formato de busca do Gmail"), "limit": ("integer", "Quantos (padrão 10)")], required: ["query"]))
    public func run(_ args: [String: Any]) async -> ToolResult {
        Gmail.format(await Gmail.request(["action": "search", "query": str(args, "query") ?? "", "all": true,
                                          "limit": Int(str(args, "limit") ?? "") ?? 10]))
    }
}

public struct EmailReadTool: Tool {
    public init() {}
    public let risk = ToolRisk.safe
    public let spec = ToolSpec(name: "email_read",
        description: "Lê o conteúdo completo de um e-mail pelo id (obtido com email_list ou email_search).",
        parametersJSON: schema(["id": ("string", "Id do e-mail")], required: ["id"]))
    public func run(_ args: [String: Any]) async -> ToolResult {
        guard let id = str(args, "id"), id.allSatisfy(\.isNumber) else { return ToolResult("Id inválido.", ok: false) }
        return Gmail.format(await Gmail.request(["action": "read", "id": id, "all": true]))
    }
}
