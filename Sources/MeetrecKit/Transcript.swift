import Foundation
import NaturalLanguage

/// One result as the recognition engine reported it. Times are seconds from the start of the audio.
public struct RecognizedResult: Sendable, Equatable {
    public struct Token: Sendable, Equatable {
        public var text: String
        /// When the engine heard this piece; nil when it gave no time for it.
        public var start: Double?

        public init(_ text: String, start: Double? = nil) {
            self.text = text
            self.start = start
        }
    }

    public var start: Double
    public var end: Double
    /// False for a provisional guess the engine may still replace.
    public var isFinal: Bool
    public var tokens: [Token]

    public init(start: Double, end: Double, isFinal: Bool = true, tokens: [Token]) {
        self.start = start
        self.end = end
        self.isFinal = isFinal
        self.tokens = tokens
    }
}

/// Collects engine results into the text that is saved.
///
/// Only final results count. A final result for a range that was already reported replaces
/// the earlier one, and the output follows audio order whatever order results arrived in.
public struct Transcript: Sendable {
    public struct Line: Sendable, Equatable {
        public var start: Double
        public var text: String
    }

    private var results: [RecognizedResult] = []

    public init() {}

    public mutating func add(_ result: RecognizedResult) {
        guard result.isFinal else { return }
        if let index = results.firstIndex(where: { abs($0.start - result.start) < 0.001 && abs($0.end - result.end) < 0.001 }) {
            results[index] = result
        } else {
            results.append(result)
        }
    }

    /// End of the audio covered by final results so far.
    public var finalizedThrough: Double {
        results.map(\.end).max() ?? 0
    }

    /// One line per sentence, in audio order.
    public var lines: [Line] {
        results
            .enumerated()
            // Stable for equal start times: sort() gives no such guarantee.
            .sorted { ($0.element.start, $0.offset) < ($1.element.start, $1.offset) }
            .flatMap { Self.sentences(of: $0.element) }
    }

    public func text(timestamps: Bool) -> String {
        lines.map { line in
            timestamps ? "[\(Console.elapsed(line.start))] \(line.text)\n" : "\(line.text)\n"
        }.joined()
    }

    /// Splits a result at sentence boundaries. Each sentence starts at the time the engine
    /// gave for its first piece; the result's own start is the fallback.
    static func sentences(of result: RecognizedResult) -> [Line] {
        let text = result.tokens.map(\.text).joined()
        // Where each token begins in `text`, to find the token a sentence starts in.
        var tokenStarts: [(offset: Int, time: Double?)] = []
        var offset = 0
        for token in result.tokens {
            tokenStarts.append((offset, token.start))
            offset += token.text.utf16.count
        }

        let tokenizer = NLTokenizer(unit: .sentence)
        tokenizer.string = text
        var lines: [Line] = []
        tokenizer.enumerateTokens(in: text.startIndex..<text.endIndex) { range, _ in
            let sentence = text[range]
            let trimmed = sentence.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return true }
            // Skip the whitespace the engine puts in front of a sentence, so the time is
            // that of the first spoken piece.
            let leading = sentence.prefix { $0.isWhitespace }.utf16.count
            let from = text.utf16.distance(from: text.utf16.startIndex, to: range.lowerBound) + leading
            let to = text.utf16.distance(from: text.utf16.startIndex, to: range.upperBound)
            let time = tokenStarts.enumerated().first { index, token in
                let tokenEnd = index + 1 < tokenStarts.count ? tokenStarts[index + 1].offset : offset
                return tokenEnd > from && token.offset < to && token.time != nil
            }?.element.time
            lines.append(Line(start: time ?? result.start, text: trimmed))
            return true
        }
        return lines
    }
}
