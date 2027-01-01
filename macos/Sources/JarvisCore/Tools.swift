import AppKit
import Foundation

/// How much a tool can affect the user's system. Anything above `.safe` needs explicit approval.
public enum ToolRisk: String, Sendable { case safe, confirm }

public struct ToolResult: Sendable {
    public var output: String
    public var ok: Bool
    /// The user said no in the approval dialog: the turn ends here, without asking the model again.
    public var refused = false
    public init(_ output: String, ok: Bool = true, refused: Bool = false) { self.output = output; self.ok = ok; self.refused = refused }
}

public protocol Tool: Sendable {
    var spec: ToolSpec { get }
    var risk: ToolRisk { get }
    /// Risk of this specific call; defaults to `risk`. Lets one tool ask only for its risky actions.
    func risk(for args: [String: Any]) -> ToolRisk
    /// Short human description of what this specific call will do, shown when asking for approval.
    func describe(_ args: [String: Any]) -> String
    func run(_ args: [String: Any]) async -> ToolResult
}

public extension Tool {
    var name: String { spec.name }
    func risk(for args: [String: Any]) -> ToolRisk { risk }
    func describe(_ args: [String: Any]) -> String { "\(spec.name) \(args)" }
}

/// Asked before any `.confirm` tool runs. Return true only on an explicit user yes.
public typealias ApprovalHandler = @Sendable (_ description: String) async -> Bool

/// Holds the tools and enforces the execution policy: unknown tools are refused,
/// risky tools need approval, every call is written to the audit log.
public final class ToolRegistry: @unchecked Sendable {
    public private(set) var tools: [String: Tool] = [:]
    public var approval: ApprovalHandler
    private let audit: AuditLog

    public init(approval: @escaping ApprovalHandler, audit: AuditLog = .shared) {
        self.approval = approval; self.audit = audit
    }

    public func register(_ t: Tool) { tools[t.name] = t }
    public var specs: [ToolSpec] { tools.values.map(\.spec).sorted { $0.name < $1.name } }

    public func execute(_ call: ToolCall) async -> ToolResult {
        guard let tool = tools[call.name] else {
            audit.record("tool.refused", ["tool": call.name, "reason": "unknown"])
            return ToolResult("Ferramenta desconhecida: \(call.name)", ok: false)
        }
        let args = call.arguments
        if tool.risk(for: args) == .confirm {
            let desc = tool.describe(args)
            let ok = await approval(desc)
            audit.record("tool.approval", ["tool": call.name, "args": call.argumentsJSON, "approved": ok ? "yes" : "no"])
            if !ok { return ToolResult("O usuário não autorizou: \(desc)", ok: false, refused: true) }
        }
        let start = Date()
        let result = await tool.run(args)
        audit.record("tool.run", ["tool": call.name, "args": call.argumentsJSON, "ok": result.ok ? "yes" : "no",
                                  "ms": String(Int(Date().timeIntervalSince(start) * 1000)),
                                  "output": String(result.output.prefix(500))])
        return result
    }
}

// MARK: - Helpers

func schema(_ props: [String: (type: String, desc: String)], required: [String]) -> String {
    let p = props.mapValues { ["type": $0.type, "description": $0.desc] }
    let obj: [String: Any] = ["type": "object", "properties": p, "required": required]
    return String(decoding: (try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys])) ?? Data(), as: UTF8.self)
}

func str(_ a: [String: Any], _ k: String) -> String? {
    if let s = a[k] as? String { return s.trimmingCharacters(in: .whitespacesAndNewlines) }
    if let n = a[k] as? NSNumber { return n.stringValue }
    return nil
}

// MARK: - Application lookup

public enum AppLocator {
    /// Common Portuguese / English spoken names → bundle display name on disk.
    static let aliases: [String: String] = [
        "calculadora": "Calculator", "notas": "Notes", "lembretes": "Reminders", "calendario": "Calendar",
        "agenda": "Calendar", "musica": "Music", "fotos": "Photos", "mensagens": "Messages", "mapas": "Maps",
        "correio": "Mail", "email": "Mail", "e-mail": "Mail", "contatos": "Contacts", "relogio": "Clock",
        "configuracoes": "System Settings", "ajustes": "System Settings", "ajustes do sistema": "System Settings",
        "configuracoes do sistema": "System Settings", "preferencias do sistema": "System Settings",
        "visualizar": "Preview", "pre-visualizacao": "Preview", "editor de texto": "TextEdit",
        "monitor de atividade": "Activity Monitor", "atalhos": "Shortcuts", "livros": "Books", "bolsa": "Stocks",
        "tempo": "Weather", "clima": "Weather", "podcasts": "Podcasts", "lojas de apps": "App Store",
        "loja de aplicativos": "App Store", "app store": "App Store", "chrome": "Google Chrome",
        "google chrome": "Google Chrome", "vs code": "Visual Studio Code", "vscode": "Visual Studio Code",
        "code": "Visual Studio Code", "word": "Microsoft Word", "excel": "Microsoft Excel",
        "powerpoint": "Microsoft PowerPoint", "outlook": "Microsoft Outlook", "teams": "Microsoft Teams",
        "whats": "WhatsApp", "zap": "WhatsApp", "facetime": "FaceTime", "gravador de tela": "Screenshot",
        "captura de tela": "Screenshot", "dicionario": "Dictionary", "xadrez": "Chess", "lupa": "Magnifier",
    ]

    static let searchDirs = ["/Applications", "/System/Applications", "/System/Applications/Utilities",
                             "/Applications/Utilities", NSString(string: "~/Applications").expandingTildeInPath,
                             "/System/Library/CoreServices/Applications"]

    static func normalize(_ s: String) -> String {
        s.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier: "pt_BR"))
            .replacingOccurrences(of: ".app", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters))
    }

    public static func find(_ spoken: String) -> URL? {
        let key = normalize(spoken)
        guard !key.isEmpty else { return nil }
        var candidates = [key]
        if let alias = aliases[key] { candidates.insert(normalize(alias), at: 0) }

        var all: [(name: String, url: URL)] = []
        let fm = FileManager.default
        for dir in searchDirs {
            guard let items = try? fm.contentsOfDirectory(atPath: dir) else { continue }
            for item in items where item.hasSuffix(".app") {
                let url = URL(fileURLWithPath: dir).appendingPathComponent(item)
                all.append((normalize(item), url))
                // Localized display name (e.g. "Calculadora" on a pt-BR system).
                let display = fm.displayName(atPath: url.path)
                if normalize(display) != normalize(item) { all.append((normalize(display), url)) }
            }
        }
        for c in candidates { if let hit = all.first(where: { $0.name == c }) { return hit.url } }
        for c in candidates where c.count >= 3 {
            if let hit = all.filter({ $0.name.hasPrefix(c) }).min(by: { $0.name.count < $1.name.count }) { return hit.url }
        }
        for c in candidates where c.count >= 4 {
            if let hit = all.filter({ $0.name.contains(c) }).min(by: { $0.name.count < $1.name.count }) { return hit.url }
        }
        return spotlight(spoken)
    }

    /// Spotlight fallback for apps installed in unusual locations.
    static func spotlight(_ name: String) -> URL? {
        let safe = name.replacingOccurrences(of: "\"", with: "").replacingOccurrences(of: "'", with: "")
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/mdfind")
        p.arguments = ["kMDItemContentType == 'com.apple.application-bundle' && kMDItemDisplayName == '\(safe)*'cd"]
        let pipe = Pipe(); p.standardOutput = pipe; p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return nil }
        p.waitUntilExit()
        let out = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        return out.split(separator: "\n").map(String.init).first.map { URL(fileURLWithPath: $0) }
    }

    static func appName(_ url: URL) -> String {
        FileManager.default.displayName(atPath: url.path).replacingOccurrences(of: ".app", with: "")
    }
}

// MARK: - macOS control tools

public struct OpenAppTool: Tool {
    public init() {}
    public let risk = ToolRisk.safe
    public let spec = ToolSpec(name: "open_app",
        description: "Abre (ou traz para frente) um aplicativo do macOS pelo nome, ex.: Safari, Calculadora, Notas, Música.",
        parametersJSON: schema(["name": ("string", "Nome do aplicativo como o usuário falou")], required: ["name"]))
    public func run(_ args: [String: Any]) async -> ToolResult {
        guard let name = str(args, "name"), !name.isEmpty else { return ToolResult("Faltou o nome do aplicativo.", ok: false) }
        guard let url = AppLocator.find(name) else { return ToolResult("Não encontrei um aplicativo chamado \"\(name)\".", ok: false) }
        let cfg = NSWorkspace.OpenConfiguration(); cfg.activates = true
        do {
            let app = try await NSWorkspace.shared.openApplication(at: url, configuration: cfg)
            return ToolResult("Aplicativo aberto: \(app.localizedName ?? AppLocator.appName(url)) (pid \(app.processIdentifier)).")
        } catch {
            return ToolResult("Falha ao abrir \(AppLocator.appName(url)): \(error.localizedDescription)", ok: false)
        }
    }
}

public struct QuitAppTool: Tool {
    public init() {}
    /// Quitting asks the app to close normally (it can still prompt to save); never force-quits.
    public let risk = ToolRisk.confirm
    public let spec = ToolSpec(name: "quit_app",
        description: "Fecha um aplicativo aberto pelo nome (encerramento normal, o app pode pedir para salvar).",
        parametersJSON: schema(["name": ("string", "Nome do aplicativo")], required: ["name"]))
    public func describe(_ args: [String: Any]) -> String { "Fechar o aplicativo \(str(args, "name") ?? "?")" }
    public func run(_ args: [String: Any]) async -> ToolResult {
        guard let name = str(args, "name") else { return ToolResult("Faltou o nome.", ok: false) }
        let key = AppLocator.normalize(AppLocator.aliases[AppLocator.normalize(name)] ?? name)
        let target = AppLocator.find(name)
        let apps = await MainActor.run { NSWorkspace.shared.runningApplications }
        let match = apps.first { app in
            if let t = target, app.bundleURL?.standardizedFileURL == t.standardizedFileURL { return true }
            return AppLocator.normalize(app.localizedName ?? "") == key
        }
        guard let app = match else { return ToolResult("\(name) não está aberto.", ok: false) }
        let ok = await MainActor.run { app.terminate() }
        return ToolResult(ok ? "Pedi para \(app.localizedName ?? name) fechar." : "\(name) recusou o pedido de encerramento.", ok: ok)
    }
}

public struct RunningAppsTool: Tool {
    public init() {}
    public let risk = ToolRisk.safe
    public let spec = ToolSpec(name: "list_running_apps", description: "Lista os aplicativos abertos no momento.",
                               parametersJSON: schema([:], required: []))
    public func run(_ args: [String: Any]) async -> ToolResult {
        let names = await MainActor.run {
            NSWorkspace.shared.runningApplications.filter { $0.activationPolicy == .regular }.compactMap(\.localizedName)
        }
        return ToolResult("Aplicativos abertos: " + names.sorted().joined(separator: ", "))
    }
}

public struct SystemStatusTool: Tool {
    public init() {}
    public let risk = ToolRisk.safe
    public let spec = ToolSpec(name: "system_status",
        description: "Informa data e hora, bateria, armazenamento livre e memória do Mac.",
        parametersJSON: schema([:], required: []))
    public func run(_ args: [String: Any]) async -> ToolResult {
        var parts: [String] = []
        let df = DateFormatter(); df.locale = Locale(identifier: "pt_BR"); df.dateFormat = "EEEE, d 'de' MMMM 'de' yyyy, HH:mm"
        parts.append("Agora: \(df.string(from: Date()))")
        if let batt = shell("/usr/bin/pmset", ["-g", "batt"]),
           let line = batt.split(separator: "\n").first(where: { $0.contains("%") }) {
            parts.append("Bateria: " + line.split(separator: "\t").last.map(String.init)!.trimmingCharacters(in: .whitespaces))
        }
        if let v = try? URL(fileURLWithPath: "/").resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey, .volumeTotalCapacityKey]),
           let free = v.volumeAvailableCapacityForImportantUsage, let total = v.volumeTotalCapacity {
            parts.append(String(format: "Armazenamento: %.0f GB livres de %.0f GB", Double(free) / 1e9, Double(total) / 1e9))
        }
        parts.append(String(format: "Memória física: %.0f GB", Double(ProcessInfo.processInfo.physicalMemory) / 1_073_741_824))
        return ToolResult(parts.joined(separator: ". "))
    }
}

public struct VolumeTool: Tool {
    public init() {}
    public let risk = ToolRisk.safe
    public let spec = ToolSpec(name: "set_volume", description: "Ajusta o volume de saída do sistema (0 a 100).",
                               parametersJSON: schema(["level": ("integer", "Volume de 0 a 100")], required: ["level"]))
    public func run(_ args: [String: Any]) async -> ToolResult {
        guard let s = str(args, "level"), let n = Double(s) else { return ToolResult("Volume inválido.", ok: false) }
        let level = Int(max(0, min(100, n)))
        _ = shell("/usr/bin/osascript", ["-e", "set volume output volume \(level)"])
        return ToolResult("Volume ajustado para \(level)%.")
    }
}

@discardableResult
func shell(_ path: String, _ args: [String]) -> String? {
    let p = Process(); p.executableURL = URL(fileURLWithPath: path); p.arguments = args
    let pipe = Pipe(); p.standardOutput = pipe; p.standardError = FileHandle.nullDevice
    guard (try? p.run()) != nil else { return nil }
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    return String(decoding: data, as: UTF8.self)
}

// MARK: - Memory tools

public struct RememberTool: Tool {
    let store: MemoryStore; let source: @Sendable () -> String
    public init(store: MemoryStore, source: @escaping @Sendable () -> String) { self.store = store; self.source = source }
    public let risk = ToolRisk.safe
    public let spec = ToolSpec(name: "remember",
        description: "Guarda na memória de longo prazo algo que o usuário pediu para lembrar ou uma preferência dele. Escreva o fato em terceira pessoa, completo e autoexplicativo.",
        parametersJSON: schema([
            "content": ("string", "O fato, ex.: 'O usuário prefere respostas curtas.'"),
            "category": ("string", "preference, profile, project, decision, workflow ou fact"),
        ], required: ["content", "category"]))
    public func run(_ args: [String: Any]) async -> ToolResult {
        guard let c = str(args, "content"), !c.isEmpty else { return ToolResult("Nada para lembrar.", ok: false) }
        let allowed = ["preference", "profile", "project", "decision", "workflow", "fact"]
        let cat = str(args, "category").flatMap { allowed.contains($0) ? $0 : nil } ?? "fact"
        do { let m = try store.add(c, category: cat, source: source()); return ToolResult("Memória #\(m.id) salva (\(cat)): \(m.content)") }
        catch { return ToolResult("Erro ao salvar: \(error)", ok: false) }
    }
}

public struct RecallTool: Tool {
    let store: MemoryStore
    public init(store: MemoryStore) { self.store = store }
    public let risk = ToolRisk.safe
    public let spec = ToolSpec(name: "recall",
        description: "Busca na memória de longo prazo fatos relacionados a um assunto. Retorna id, categoria, conteúdo e origem.",
        parametersJSON: schema(["query": ("string", "Assunto a buscar")], required: ["query"]))
    public func run(_ args: [String: Any]) async -> ToolResult {
        let q = str(args, "query") ?? ""
        guard let hits = try? store.search(q, limit: 6, minScore: 0.3), !hits.isEmpty else { return ToolResult("Nada encontrado na memória sobre \"\(q)\".") }
        return ToolResult(hits.map { "#\($0.0.id) [\($0.0.category)] \($0.0.content) (origem: \($0.0.source))" }.joined(separator: "\n"))
    }
}

public struct CorrectMemoryTool: Tool {
    let store: MemoryStore; let source: @Sendable () -> String
    public init(store: MemoryStore, source: @escaping @Sendable () -> String) { self.store = store; self.source = source }
    public let risk = ToolRisk.safe
    public let spec = ToolSpec(name: "correct_memory",
        description: "Corrige uma memória existente pelo id (use recall para achar o id).",
        parametersJSON: schema(["id": ("integer", "Id da memória"), "content": ("string", "Novo conteúdo correto")], required: ["id", "content"]))
    public func run(_ args: [String: Any]) async -> ToolResult {
        guard let s = str(args, "id"), let id = Int64(s), let c = str(args, "content") else { return ToolResult("Parâmetros inválidos.", ok: false) }
        guard let m = try? store.update(id: id, content: c, source: "correção: " + source()) else { return ToolResult("Memória #\(id) não existe.", ok: false) }
        return ToolResult("Memória #\(m.id) corrigida: \(m.content)")
    }
}

public struct ForgetTool: Tool {
    let store: MemoryStore
    public init(store: MemoryStore) { self.store = store }
    public let risk = ToolRisk.confirm
    public let spec = ToolSpec(name: "forget",
        description: "Apaga uma memória pelo id (use recall para achar o id). Pede confirmação ao usuário.",
        parametersJSON: schema(["id": ("integer", "Id da memória")], required: ["id"]))
    public func describe(_ args: [String: Any]) -> String {
        let id = str(args, "id").flatMap { Int64($0) }
        let text = id.flatMap { i in try? store.all().first { $0.id == i }?.content } ?? "?"
        return "Apagar a memória #\(id.map(String.init) ?? "?"): \(text)"
    }
    public func run(_ args: [String: Any]) async -> ToolResult {
        guard let s = str(args, "id"), let id = Int64(s) else { return ToolResult("Id inválido.", ok: false) }
        return (try? store.delete(id: id)) == true ? ToolResult("Memória #\(id) apagada.") : ToolResult("Memória #\(id) não existe.", ok: false)
    }
}
