import Foundation
import NaturalLanguage
import SQLite3

/// One long-term memory item. Long-term memory is separate from the short-term
/// conversation context kept by `Assistant`.
public struct MemoryItem: Codable, Sendable, Equatable {
    public var id: Int64
    public var category: String      // preference | profile | project | decision | workflow | fact
    public var content: String
    public var source: String        // where it came from: "voice", "chat", "cli", "user-correction"...
    public var createdAt: Date
    public var updatedAt: Date
}

public enum MemoryError: Error, CustomStringConvertible {
    case sqlite(String)
    public var description: String { switch self { case .sqlite(let m): return "SQLite: \(m)" } }
}

/// SQLite-backed long-term memory with on-device semantic retrieval (Apple NLEmbedding).
/// Thread-safe: all access goes through a serial queue.
public final class MemoryStore: @unchecked Sendable {
    private var db: OpaquePointer?
    private let queue = DispatchQueue(label: "jarvis.memory")
    private let embedder: NLEmbedding?
    public static let alwaysInContext: Set<String> = ["preference", "profile"]

    public init(url: URL = JarvisPaths.memoryDatabase, language: String = "pt-BR") throws {
        try? JarvisPaths.ensure()
        let lang = NLLanguage(rawValue: String(language.prefix(2)))
        embedder = NLEmbedding.sentenceEmbedding(for: lang) ?? NLEmbedding.sentenceEmbedding(for: .english)
        if sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX, nil) != SQLITE_OK {
            throw MemoryError.sqlite("cannot open \(url.path)")
        }
        chmod(url.path, 0o600)
        try exec("""
        PRAGMA journal_mode=WAL;
        CREATE TABLE IF NOT EXISTS memories(
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            category TEXT NOT NULL,
            content TEXT NOT NULL,
            source TEXT NOT NULL,
            created_at REAL NOT NULL,
            updated_at REAL NOT NULL,
            embedding BLOB
        );
        CREATE TABLE IF NOT EXISTS messages(
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            session TEXT NOT NULL,
            role TEXT NOT NULL,
            content TEXT NOT NULL,
            created_at REAL NOT NULL
        );
        CREATE INDEX IF NOT EXISTS messages_session ON messages(session);
        """)
    }

    deinit { sqlite3_close(db) }

    // MARK: Long-term memory

    @discardableResult
    public func add(_ content: String, category: String = "fact", source: String) throws -> MemoryItem {
        let text = content.trimmingCharacters(in: .whitespacesAndNewlines)
        // Avoid exact duplicates: refresh the timestamp instead.
        if let existing = try all().first(where: { $0.content.caseInsensitiveCompare(text) == .orderedSame }) {
            return try update(id: existing.id, content: existing.content, source: source) ?? existing
        }
        let now = Date().timeIntervalSince1970
        let blob = embedding(text)
        return try queue.sync {
            let stmt = try prepare("INSERT INTO memories(category,content,source,created_at,updated_at,embedding) VALUES(?,?,?,?,?,?)")
            defer { sqlite3_finalize(stmt) }
            bind(stmt, 1, category); bind(stmt, 2, text); bind(stmt, 3, source)
            sqlite3_bind_double(stmt, 4, now); sqlite3_bind_double(stmt, 5, now)
            bindBlob(stmt, 6, blob)
            guard sqlite3_step(stmt) == SQLITE_DONE else { throw MemoryError.sqlite(errmsg) }
            let id = sqlite3_last_insert_rowid(db)
            return MemoryItem(id: id, category: category, content: text, source: source,
                              createdAt: Date(timeIntervalSince1970: now), updatedAt: Date(timeIntervalSince1970: now))
        }
    }

    /// Memory correction: replaces the content of an item and records where the correction came from.
    @discardableResult
    public func update(id: Int64, content: String, source: String) throws -> MemoryItem? {
        let now = Date().timeIntervalSince1970
        let blob = embedding(content)
        try queue.sync {
            let stmt = try prepare("UPDATE memories SET content=?, source=?, updated_at=?, embedding=? WHERE id=?")
            defer { sqlite3_finalize(stmt) }
            bind(stmt, 1, content); bind(stmt, 2, source); sqlite3_bind_double(stmt, 3, now)
            bindBlob(stmt, 4, blob); sqlite3_bind_int64(stmt, 5, id)
            guard sqlite3_step(stmt) == SQLITE_DONE else { throw MemoryError.sqlite(errmsg) }
        }
        return try all().first { $0.id == id }
    }

    @discardableResult
    public func delete(id: Int64) throws -> Bool {
        try queue.sync {
            let stmt = try prepare("DELETE FROM memories WHERE id=?")
            defer { sqlite3_finalize(stmt) }
            sqlite3_bind_int64(stmt, 1, id)
            guard sqlite3_step(stmt) == SQLITE_DONE else { throw MemoryError.sqlite(errmsg) }
            return sqlite3_changes(db) > 0
        }
    }

    public func all() throws -> [MemoryItem] {
        try queue.sync { try rows(where: nil).map(\.0) }
    }

    /// Items that are always placed in the system prompt (preferences and profile).
    public func pinned() throws -> [MemoryItem] {
        try all().filter { Self.alwaysInContext.contains($0.category) }
    }

    /// Semantic + lexical retrieval. Returns best matches first.
    public func search(_ query: String, limit: Int = 5, minScore: Double = 0.35) throws -> [(MemoryItem, Double)] {
        let q = query.lowercased()
        let qVec = embeddingVector(query)
        let candidates = try queue.sync { try rows(where: nil) }
        let qWords = Set(q.split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init).filter { $0.count > 3 })
        var scored: [(MemoryItem, Double)] = []
        for (item, vec) in candidates {
            var semantic = 0.0
            if let a = qVec, let b = vec, a.count == b.count { semantic = cosine(a, b) }
            let words = Set(item.content.lowercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init))
            let overlap = qWords.isEmpty ? 0 : Double(qWords.intersection(words).count) / Double(qWords.count)
            let lexical = overlap > 0 ? 0.4 + 0.6 * overlap : 0
            let score = max(semantic, lexical)
            if score >= minScore { scored.append((item, score)) }
        }
        return Array(scored.sorted { $0.1 > $1.1 }.prefix(limit))
    }

    // MARK: Conversation log (task / conversation history)

    public func logMessage(session: String, role: String, content: String) {
        queue.sync {
            guard let stmt = try? prepare("INSERT INTO messages(session,role,content,created_at) VALUES(?,?,?,?)") else { return }
            defer { sqlite3_finalize(stmt) }
            bind(stmt, 1, session); bind(stmt, 2, role); bind(stmt, 3, content)
            sqlite3_bind_double(stmt, 4, Date().timeIntervalSince1970)
            sqlite3_step(stmt)
        }
    }

    public func recentMessages(limit: Int = 20) -> [(role: String, content: String, date: Date)] {
        queue.sync {
            guard let stmt = try? prepare("SELECT role,content,created_at FROM messages ORDER BY id DESC LIMIT ?") else { return [] }
            defer { sqlite3_finalize(stmt) }
            sqlite3_bind_int(stmt, 1, Int32(limit))
            var out: [(String, String, Date)] = []
            while sqlite3_step(stmt) == SQLITE_ROW {
                out.append((col(stmt, 0), col(stmt, 1), Date(timeIntervalSince1970: sqlite3_column_double(stmt, 2))))
            }
            return out.reversed()
        }
    }

    // MARK: Internals

    private var errmsg: String { String(cString: sqlite3_errmsg(db)) }

    private func exec(_ sql: String) throws {
        var err: UnsafeMutablePointer<CChar>?
        if sqlite3_exec(db, sql, nil, nil, &err) != SQLITE_OK {
            let m = err.map { String(cString: $0) } ?? "unknown"; sqlite3_free(err)
            throw MemoryError.sqlite(m)
        }
    }

    private func prepare(_ sql: String) throws -> OpaquePointer? {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { throw MemoryError.sqlite(errmsg) }
        return stmt
    }

    private let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
    private func bind(_ s: OpaquePointer?, _ i: Int32, _ v: String) { sqlite3_bind_text(s, i, v, -1, transient) }
    private func bindBlob(_ s: OpaquePointer?, _ i: Int32, _ d: Data?) {
        guard let d else { sqlite3_bind_null(s, i); return }
        _ = d.withUnsafeBytes { sqlite3_bind_blob(s, i, $0.baseAddress, Int32(d.count), transient) }
    }
    private func col(_ s: OpaquePointer?, _ i: Int32) -> String {
        sqlite3_column_text(s, i).map { String(cString: $0) } ?? ""
    }

    private func rows(where clause: String?) throws -> [(MemoryItem, [Double]?)] {
        let stmt = try prepare("SELECT id,category,content,source,created_at,updated_at,embedding FROM memories ORDER BY updated_at DESC")
        defer { sqlite3_finalize(stmt) }
        var out: [(MemoryItem, [Double]?)] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            let item = MemoryItem(id: sqlite3_column_int64(stmt, 0), category: col(stmt, 1), content: col(stmt, 2),
                                  source: col(stmt, 3),
                                  createdAt: Date(timeIntervalSince1970: sqlite3_column_double(stmt, 4)),
                                  updatedAt: Date(timeIntervalSince1970: sqlite3_column_double(stmt, 5)))
            var vec: [Double]?
            if let p = sqlite3_column_blob(stmt, 6) {
                let n = Int(sqlite3_column_bytes(stmt, 6)) / MemoryLayout<Double>.size
                vec = Array(UnsafeBufferPointer(start: p.assumingMemoryBound(to: Double.self), count: n))
            }
            out.append((item, vec))
        }
        return out
    }

    private func embeddingVector(_ text: String) -> [Double]? { embedder?.vector(for: text.lowercased()) }
    private func embedding(_ text: String) -> Data? {
        guard let v = embeddingVector(text) else { return nil }
        return v.withUnsafeBufferPointer { Data(buffer: $0) }
    }
    private func cosine(_ a: [Double], _ b: [Double]) -> Double {
        var dot = 0.0, na = 0.0, nb = 0.0
        for i in 0..<a.count { dot += a[i] * b[i]; na += a[i] * a[i]; nb += b[i] * b[i] }
        return (na == 0 || nb == 0) ? 0 : dot / (na.squareRoot() * nb.squareRoot())
    }
}
