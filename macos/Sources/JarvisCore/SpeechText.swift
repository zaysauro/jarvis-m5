import Foundation

/// Splits a streamed model reply into speakable pieces as soon as each sentence is complete,
/// so speech can start while the model is still generating.
public struct SentenceChunker: Sendable {
    private var buffer = ""
    /// Shortest piece worth speaking on its own (avoids "Ok." / "Sr." fragments).
    public var minLength = 12
    /// Long run-on text is split at a comma or space past this length.
    public var maxLength = 180

    public init() {}

    public mutating func push(_ delta: String) -> [String] {
        buffer += delta
        var out: [String] = []
        while let piece = nextPiece() { out.append(piece) }
        return out
    }

    /// Returns whatever is left at the end of the stream.
    public mutating func flush() -> String? {
        let rest = Self.clean(buffer)
        buffer = ""
        return rest.isEmpty ? nil : rest
    }

    private mutating func nextPiece() -> String? {
        let chars = Array(buffer)
        var i = 0
        while i < chars.count {
            let c = chars[i]
            let isEnd = ".!?…;:".contains(c) || c == "\n"
            if isEnd, i + 1 < chars.count, chars[i + 1].isWhitespace || c == "\n" {
                let candidate = String(chars[0...i])
                if Self.clean(candidate).count >= minLength || c == "\n" {
                    buffer = String(chars[(i + 1)...])
                    let cleaned = Self.clean(candidate)
                    if cleaned.isEmpty { return nextPiece() }
                    return cleaned
                }
            }
            i += 1
        }
        if chars.count > maxLength {
            let head = String(chars[0..<maxLength])
            let cut = head.range(of: ", ", options: .backwards) ?? head.range(of: " ", options: .backwards)
            if let cut {
                let piece = String(head[..<cut.lowerBound])
                buffer = String(head[cut.upperBound...]) + String(chars[maxLength...])
                return Self.clean(piece)
            }
        }
        return nil
    }

    /// Removes markdown and symbols a voice should not read aloud.
    public static func clean(_ s: String) -> String {
        var t = s.replacingOccurrences(of: #"[*_`#>]+"#, with: "", options: .regularExpression)
        t = t.replacingOccurrences(of: #"(?m)^\s*[-•]\s+"#, with: "", options: .regularExpression)
        t = t.replacingOccurrences(of: #"\[([^\]]+)\]\([^)]+\)"#, with: "$1", options: .regularExpression)
        t = t.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
        return t.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// Fuzzy matching of a configurable wake phrase at the start of a transcript
/// ("Ei Jarvis, abra o Safari" → matched, remainder "abra o Safari").
public enum WakePhrase {
    public static func words(_ s: String) -> [String] {
        s.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier: "pt_BR"))
            .split(whereSeparator: { !$0.isLetter && !$0.isNumber })
            .map(String.init)
    }

    /// Is this the phrase the bundled openWakeWord model detects?
    public static func isHeyJarvis(_ phrase: String) -> Bool { words(phrase) == ["hey", "jarvis"] }

    public static func match(_ transcript: String, phrase: String) -> (matched: Bool, remainder: String) {
        let p = words(phrase)
        let t = words(transcript)
        guard !p.isEmpty, t.count >= p.count else { return (false, transcript) }
        // Each phrase word must be close to the transcript word in the same position.
        for (a, b) in zip(p, t.prefix(p.count)) {
            let allowed = a.count <= 3 ? 1 : 2
            if levenshtein(a, b) > allowed { return (false, transcript) }
        }
        return (true, remainder(of: transcript, afterWords: p.count))
    }

    /// Removes a leading "hey/ei/oi/ok jarvis" (Whisper keeps it in the transcript after a wake).
    public static func stripLeadingWake(_ transcript: String, phrase: String) -> String {
        let r = match(transcript, phrase: phrase)
        if r.matched { return r.remainder }
        let t = words(transcript)
        if let first = t.first, ["hey", "ei", "hei", "oi", "ok", "jarvis"].contains(first) {
            let n = first == "jarvis" ? 1 : (t.count > 1 && levenshtein(t[1], "jarvis") <= 2 ? 2 : 0)
            if n > 0 { return remainder(of: transcript, afterWords: n) }
        }
        return transcript
    }

    static func remainder(of transcript: String, afterWords n: Int) -> String {
        var count = 0, inWord = false
        var idx = transcript.startIndex
        for i in transcript.indices {
            let isWordChar = transcript[i].isLetter || transcript[i].isNumber
            if isWordChar && !inWord { count += 1 }
            inWord = isWordChar
            if count > n { idx = i; break }
            idx = transcript.endIndex
        }
        return String(transcript[idx...]).trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters))
    }

    static func levenshtein(_ a: String, _ b: String) -> Int {
        let a = Array(a), b = Array(b)
        if a.isEmpty { return b.count }; if b.isEmpty { return a.count }
        var prev = Array(0...b.count)
        for i in 1...a.count {
            var cur = [i] + Array(repeating: 0, count: b.count)
            for j in 1...b.count {
                cur[j] = min(prev[j] + 1, cur[j - 1] + 1, prev[j - 1] + (a[i - 1] == b[j - 1] ? 0 : 1))
            }
            prev = cur
        }
        return prev[b.count]
    }
}
