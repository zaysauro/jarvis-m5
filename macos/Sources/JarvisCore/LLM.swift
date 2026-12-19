import Foundation

public struct ToolCall: Sendable, Equatable {
    public var id: String
    public var name: String
    public var argumentsJSON: String
    public var arguments: [String: Any] {
        (try? JSONSerialization.jsonObject(with: Data(argumentsJSON.utf8))) as? [String: Any] ?? [:]
    }
    public init(id: String, name: String, argumentsJSON: String) { self.id = id; self.name = name; self.argumentsJSON = argumentsJSON }
    public static func == (a: ToolCall, b: ToolCall) -> Bool { a.id == b.id && a.name == b.name && a.argumentsJSON == b.argumentsJSON }
}

public struct ChatMessage: Sendable {
    public enum Role: String, Sendable { case system, user, assistant, tool }
    public var role: Role
    public var content: String
    public var toolCalls: [ToolCall] = []
    public var toolCallID: String? = nil
    public var toolName: String? = nil
    public init(role: Role, content: String, toolCalls: [ToolCall] = [], toolCallID: String? = nil, toolName: String? = nil) {
        self.role = role; self.content = content; self.toolCalls = toolCalls
        self.toolCallID = toolCallID; self.toolName = toolName
    }
}

public struct ToolSpec: Sendable {
    public var name: String
    public var description: String
    /// JSON schema object for parameters, as a JSON string.
    public var parametersJSON: String
    var asOpenAIDict: [String: Any] {
        ["type": "function", "function": [
            "name": name, "description": description,
            "parameters": (try? JSONSerialization.jsonObject(with: Data(parametersJSON.utf8))) ?? [:],
        ]]
    }
}

public struct LLMReply: Sendable {
    public var content: String
    public var toolCalls: [ToolCall]
    public var model: String
    public var seconds: Double
}

public enum LLMError: Error, CustomStringConvertible {
    case http(Int, String), invalidResponse(String), unreachable(String)
    public var description: String {
        switch self {
        case .http(let c, let b): return "HTTP \(c): \(b.prefix(300))"
        case .invalidResponse(let s): return "Resposta inválida do modelo: \(s.prefix(300))"
        case .unreachable(let s): return "Servidor de modelo indisponível: \(s)"
        }
    }
}

public protocol LLMProvider: Sendable {
    var name: String { get }
    func chat(model: String, messages: [ChatMessage], tools: [ToolSpec]) async throws -> LLMReply
    /// Like `chat`, but delivers text as it is generated. Default: one delta at the end.
    func chatStream(model: String, messages: [ChatMessage], tools: [ToolSpec],
                    onDelta: @escaping @Sendable (String) -> Void) async throws -> LLMReply
}

public extension LLMProvider {
    func chatStream(model: String, messages: [ChatMessage], tools: [ToolSpec],
                    onDelta: @escaping @Sendable (String) -> Void) async throws -> LLMReply {
        let r = try await chat(model: model, messages: messages, tools: tools)
        if !r.content.isEmpty { onDelta(r.content) }
        return r
    }
}

// MARK: - Ollama (default, fully local)

public struct OllamaProvider: LLMProvider {
    public let name = "ollama"
    public var baseURL: URL
    public var keepAlive: String
    public init(baseURL: URL, keepAlive: String = "15m") { self.baseURL = baseURL; self.keepAlive = keepAlive }

    func body(model: String, messages: [ChatMessage], tools: [ToolSpec], stream: Bool) -> [String: Any] {
        let msgs: [[String: Any]] = messages.map { m in
            var d: [String: Any] = ["role": m.role.rawValue, "content": m.content]
            if !m.toolCalls.isEmpty {
                d["tool_calls"] = m.toolCalls.map { tc in
                    ["function": ["name": tc.name,
                                  "arguments": (try? JSONSerialization.jsonObject(with: Data(tc.argumentsJSON.utf8))) ?? [:]]]
                }
            }
            if let n = m.toolName { d["tool_name"] = n }
            return d
        }
        var body: [String: Any] = ["model": model, "messages": msgs, "stream": stream,
                                   "think": false, "keep_alive": keepAlive,
                                   "options": ["temperature": 0.3, "num_ctx": Self.contextTokens]]
        if !tools.isEmpty { body["tools"] = tools.map(\.asOpenAIDict) }
        return body
    }

    static func toolCalls(_ message: [String: Any], offset: Int = 0) -> [ToolCall] {
        var calls: [ToolCall] = []
        for (i, c) in ((message["tool_calls"] as? [[String: Any]]) ?? []).enumerated() {
            guard let f = c["function"] as? [String: Any], let name = f["name"] as? String else { continue }
            let args = f["arguments"] ?? [:]
            let argData = (try? JSONSerialization.data(withJSONObject: args)) ?? Data("{}".utf8)
            calls.append(ToolCall(id: (c["id"] as? String) ?? "call_\(i + offset)", name: name,
                                  argumentsJSON: String(decoding: argData, as: UTF8.self)))
        }
        return calls
    }

    public func chat(model: String, messages: [ChatMessage], tools: [ToolSpec]) async throws -> LLMReply {
        let start = Date()
        let json = try await postJSON(baseURL.appendingPathComponent("api/chat"),
                                      body: body(model: model, messages: messages, tools: tools, stream: false), headers: [:])
        guard let message = json["message"] as? [String: Any] else { throw LLMError.invalidResponse("\(json)") }
        Self.logStats(json, model: model)
        return LLMReply(content: Self.stripThinking((message["content"] as? String) ?? ""),
                        toolCalls: Self.toolCalls(message), model: model, seconds: Date().timeIntervalSince(start))
    }

    /// Streams NDJSON from /api/chat. Text deltas go to `onDelta` as they arrive; tool calls are collected.
    public func chatStream(model: String, messages: [ChatMessage], tools: [ToolSpec],
                           onDelta: @escaping @Sendable (String) -> Void) async throws -> LLMReply {
        var req = URLRequest(url: baseURL.appendingPathComponent("api/chat"), timeoutInterval: 180)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONSerialization.data(withJSONObject: body(model: model, messages: messages, tools: tools, stream: true))
        let start = Date()
        let bytes: URLSession.AsyncBytes, resp: URLResponse
        do { (bytes, resp) = try await URLSession.shared.bytes(for: req) }
        catch { throw LLMError.unreachable("\(baseURL.host ?? ""): \(error.localizedDescription)") }
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        var content = "", calls: [ToolCall] = []
        var inThink = false
        if code != 200 {
            var b = ""; for try await l in bytes.lines { b += l }
            throw LLMError.http(code, b)
        }
        for try await line in bytes.lines {
            try Task.checkCancellation()
            guard let obj = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any] else { continue }
            if let err = obj["error"] as? String { throw LLMError.invalidResponse(err) }
            if let m = obj["message"] as? [String: Any] {
                calls += Self.toolCalls(m, offset: calls.count)
                if var piece = m["content"] as? String, !piece.isEmpty {
                    // Never speak <think> blocks some models emit.
                    if piece.contains("<think>") { inThink = true; piece = piece.components(separatedBy: "<think>")[0] }
                    if inThink, let r = piece.range(of: "</think>") { inThink = false; piece = String(piece[r.upperBound...]) }
                    else if inThink { piece = "" }
                    if !piece.isEmpty { content += piece; onDelta(piece) }
                }
            }
            if obj["done"] as? Bool == true { Self.logStats(obj, model: model); break }
        }
        return LLMReply(content: Self.stripThinking(content), toolCalls: calls, model: model,
                        seconds: Date().timeIntervalSince(start))
    }

    /// JARVIS_LLM_STATS=1: prints Ollama's own timings (prompt evaluation vs generation) to stderr.
    static func logStats(_ o: [String: Any], model: String) {
        guard ProcessInfo.processInfo.environment["JARVIS_LLM_STATS"] == "1" else { return }
        func n(_ k: String) -> Double { (o[k] as? Double) ?? Double((o[k] as? Int) ?? 0) }
        let line = String(format: "[llm %@] prompt %.0f tok (%.2fs, cache miss part) · gera %.0f tok (%.2fs) · load %.2fs · total %.2fs\n",
                          model, n("prompt_eval_count"), n("prompt_eval_duration") / 1e9, n("eval_count"), n("eval_duration") / 1e9,
                          n("load_duration") / 1e9, n("total_duration") / 1e9)
        FileHandle.standardError.write(Data(line.utf8))
    }

    /// Some models emit <think>...</think> even with think=false; never speak it.
    static func stripThinking(_ s: String) -> String {
        var out = s
        while let r = out.range(of: "<think>"), let e = out.range(of: "</think>", range: r.upperBound..<out.endIndex) {
            out.removeSubrange(r.lowerBound..<e.upperBound)
        }
        return out.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Context window. The instructions plus ~35 tools are ≈4k tokens, so 4096 (Ollama's default) would cut them off.
    public static let contextTokens = 8192

    /// Loads the model and evaluates `messages` + `tools` once (1 token generated), filling Ollama's prompt cache.
    public func prime(_ model: String, messages: [ChatMessage], tools: [ToolSpec]) async -> Double {
        let start = Date()
        var b = body(model: model, messages: messages, tools: tools, stream: false)
        b["options"] = ["temperature": 0.3, "num_ctx": Self.contextTokens, "num_predict": 1]
        _ = try? await postJSON(baseURL.appendingPathComponent("api/chat"), body: b, headers: [:])
        return Date().timeIntervalSince(start)
    }

    /// Loads a model into memory ahead of the first request (empty chat = load only).
    public func preload(_ model: String) async -> Double {
        let start = Date()
        _ = try? await postJSON(baseURL.appendingPathComponent("api/chat"),
                                body: ["model": model, "messages": [], "keep_alive": keepAlive], headers: [:])
        return Date().timeIntervalSince(start)
    }

    public func installedModels() async -> [String] {
        guard let (data, _) = try? await URLSession.shared.data(from: baseURL.appendingPathComponent("api/tags")),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let models = json["models"] as? [[String: Any]] else { return [] }
        return models.compactMap { $0["name"] as? String }
    }
}

// MARK: - OpenAI-compatible (LM Studio, mlx_lm.server, OpenAI, Gemini's OpenAI endpoint, ...)

public struct OpenAICompatibleProvider: LLMProvider {
    public let name = "openai-compatible"
    public var baseURL: URL          // e.g. http://127.0.0.1:8080/v1
    public var apiKey: String?       // read from Keychain by the caller; never sent to the model
    public init(baseURL: URL, apiKey: String?) { self.baseURL = baseURL; self.apiKey = apiKey }

    public func chat(model: String, messages: [ChatMessage], tools: [ToolSpec]) async throws -> LLMReply {
        let msgs: [[String: Any]] = messages.map { m in
            var d: [String: Any] = ["role": m.role.rawValue, "content": m.content]
            if !m.toolCalls.isEmpty {
                d["tool_calls"] = m.toolCalls.map { ["id": $0.id, "type": "function",
                                                     "function": ["name": $0.name, "arguments": $0.argumentsJSON]] }
            }
            if let id = m.toolCallID { d["tool_call_id"] = id }
            return d
        }
        var body: [String: Any] = ["model": model, "messages": msgs, "temperature": 0.3]
        if !tools.isEmpty { body["tools"] = tools.map(\.asOpenAIDict) }
        var headers: [String: String] = [:]
        if let k = apiKey, !k.isEmpty { headers["Authorization"] = "Bearer \(k)" }
        let start = Date()
        let json = try await postJSON(baseURL.appendingPathComponent("chat/completions"), body: body, headers: headers)
        guard let choice = (json["choices"] as? [[String: Any]])?.first,
              let message = choice["message"] as? [String: Any] else { throw LLMError.invalidResponse("\(json)") }
        let calls: [ToolCall] = ((message["tool_calls"] as? [[String: Any]]) ?? []).compactMap { c in
            guard let f = c["function"] as? [String: Any], let n = f["name"] as? String else { return nil }
            return ToolCall(id: (c["id"] as? String) ?? UUID().uuidString, name: n,
                            argumentsJSON: (f["arguments"] as? String) ?? "{}")
        }
        return LLMReply(content: OllamaProvider.stripThinking((message["content"] as? String) ?? ""),
                        toolCalls: calls, model: model, seconds: Date().timeIntervalSince(start))
    }
}

func postJSON(_ url: URL, body: [String: Any], headers: [String: String]) async throws -> [String: Any] {
    var req = URLRequest(url: url, timeoutInterval: 180)
    req.httpMethod = "POST"
    req.setValue("application/json", forHTTPHeaderField: "Content-Type")
    for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
    req.httpBody = try JSONSerialization.data(withJSONObject: body)
    let data: Data, resp: URLResponse
    do { (data, resp) = try await URLSession.shared.data(for: req) }
    catch { throw LLMError.unreachable("\(url.host ?? ""): \(error.localizedDescription)") }
    let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
    guard code == 200 else { throw LLMError.http(code, String(decoding: data, as: UTF8.self)) }
    guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
        throw LLMError.invalidResponse(String(decoding: data, as: UTF8.self))
    }
    return json
}

// MARK: - Routing

/// Chooses which model handles a request. Short, direct commands go to the fast model
/// (when one is configured); everything else goes to the main model.
public struct ModelRouter: Sendable {
    public var mainModel: String
    public var fastModel: String?
    public init(mainModel: String, fastModel: String?) {
        self.mainModel = mainModel
        self.fastModel = (fastModel?.isEmpty ?? true) ? nil : fastModel
    }

    public enum Complexity: String, Sendable { case simple, complex }

    /// Imperative verbs that start a direct device command. Only these go to the fast model;
    /// questions, memory and conversation need the stronger model.
    static let commandVerbs: Set<String> = [
        "abra", "abre", "abrir", "feche", "fecha", "fechar", "encerre", "aumente", "aumenta", "diminua", "diminui",
        "abaixe", "abaixa", "ajuste", "ajusta", "coloque", "coloca", "mute", "silencie", "liste", "lista", "mostre",
        "mostra", "inicie", "inicia", "open", "close", "quit", "launch", "set", "mute", "list", "show",
    ]

    public static func classify(_ text: String) -> Complexity {
        var words = text.lowercased()
            .split(whereSeparator: { !$0.isLetter && !$0.isNumber })
            .map { $0.folding(options: .diacriticInsensitive, locale: nil) }
        while let w = words.first, ["jarvis", "ei", "hey", "ok", "por", "favor"].contains(w) { words.removeFirst() }
        guard let first = words.first, words.count <= 12 else { return .complex }
        return commandVerbs.contains(first) ? .simple : .complex
    }

    public func model(for text: String) -> String {
        if let fast = fastModel, Self.classify(text) == .simple { return fast }
        return mainModel
    }
}
