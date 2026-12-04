import Foundation
import NaturalLanguage

/// One result as the recognition engine reported it. Times are seconds from the start of the audio.
public struct RecognizedResult: Sendable, Equatable {
    public struct Token: Sendable, Equatable {
        public var text: String
        /// When the engine heard this piece; nil when it gave no time for it.
        public var start: Double?
        public var end: Double?

        public init(_ text: String, start: Double? = nil, end: Double? = nil) {
            self.text = text
            self.start = start
            self.end = end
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

/// Who a line was said by, as far as the recording can tell: which of its two sources
/// the speech came from. Several people on the other side of a call are all `remote`.
public enum Speaker: String, Sendable, Equatable, CaseIterable {
    /// The microphone: whoever sat at this Mac.
    case me
    /// The system audio: everyone on the other side of the call.
    case remote

    /// How the speaker is written in a transcript.
    public var label: String { self == .me ? "Me" : "Remote" }
}

/// Collects engine results into the text that is saved.
///
/// Only final results count. A final result for a range that was already reported replaces
/// the earlier one, and the output follows audio order whatever order results arrived in.
public struct Transcript: Sendable {
    public struct Line: Sendable, Equatable {
        public var start: Double
        public var end: Double
        /// nil when the audio was recognised as a whole.
        public var speaker: Speaker?
        public var text: String

        public init(start: Double, end: Double? = nil, speaker: Speaker? = nil, text: String) {
            self.start = start
            self.end = end ?? start
            self.speaker = speaker
            self.text = text
        }
    }

    private struct Entry: Sendable {
        var speaker: Speaker?
        var result: RecognizedResult
    }

    private var results: [Entry] = []
    /// End of the audio covered by final results so far, of the source that is furthest.
    public private(set) var finalizedThrough: Double = 0

    public init() {}

    public mutating func add(_ result: RecognizedResult, speaker: Speaker? = nil) {
        guard result.isFinal else { return }
        // Times that are not numbers cannot be ordered or printed; such a result goes first.
        var result = result
        if !result.start.isFinite { result.start = 0 }
        if !result.end.isFinite { result.end = result.start }
        for index in result.tokens.indices {
            if result.tokens[index].start?.isFinite == false { result.tokens[index].start = nil }
            if result.tokens[index].end?.isFinite == false { result.tokens[index].end = nil }
        }
        finalizedThrough = max(finalizedThrough, result.end)
        let entry = Entry(speaker: speaker, result: result)
        if let index = results.firstIndex(where: {
            $0.speaker == speaker && abs($0.result.start - result.start) < 0.001 && abs($0.result.end - result.end) < 0.001
        }) {
            results[index] = entry
        } else {
            results.append(entry)
        }
    }

    /// One line per sentence, in audio order. Sentences of different speakers are
    /// interleaved by the time they begin; within one speaker the engine's order is kept.
    public var lines: [Line] {
        let perSpeaker = ([nil] + Speaker.allCases.map(Optional.some)).map { speaker in
            results
                .filter { $0.speaker == speaker }
                .enumerated()
                // Stable for equal start times: sort() gives no such guarantee.
                .sorted { ($0.element.result.start, $0.offset) < ($1.element.result.start, $1.offset) }
                .flatMap { Self.sentences(of: $0.element.result, speaker: speaker) }
        }
        // Merge: always the pending line that starts first; on a tie the earlier list.
        var merged: [Line] = []
        var positions = [Int](repeating: 0, count: perSpeaker.count)
        while true {
            var next: Int?
            for list in perSpeaker.indices where positions[list] < perSpeaker[list].count {
                if next.map({ perSpeaker[list][positions[list]].start < perSpeaker[$0][positions[$0]].start }) ?? true { next = list }
            }
            guard let next else { return merged }
            merged.append(perSpeaker[next][positions[next]])
            positions[next] += 1
        }
    }

    /// Plain text, one sentence per line: `[00:00:03] Me: お疲れ様です。` with both options.
    public func text(timestamps: Bool, speakers: Bool = false) -> String {
        lines.map { line in
            let time = timestamps ? "[\(Console.elapsed(line.start))] " : ""
            let speaker = speakers ? line.speaker.map { "\($0.label): " } ?? "" : ""
            return "\(time)\(speaker)\(line.text)\n"
        }.joined()
    }

    /// Splits a result at sentence boundaries. Each sentence starts at the time the engine
    /// gave for its first piece; the result's own start is the fallback.
    static func sentences(of result: RecognizedResult, speaker: Speaker? = nil) -> [Line] {
        // One line per sentence: a line break inside the text would start a line without a time.
        let pieces = result.tokens.map { $0.text.replacing(/[\r\n\u{2028}\u{2029}]/, with: " ") }
        let text = pieces.joined()
        // Where each token begins in `text`, to find the token a sentence starts in.
        var tokenStarts: [(offset: Int, time: Double?, end: Double?)] = []
        var offset = 0
        for (token, piece) in zip(result.tokens, pieces) {
            tokenStarts.append((offset, token.start, token.end))
            offset += piece.utf16.count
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
            // The tokenizer counts the space after a sentence as part of it; the next
            // sentence's first token may start with that space and must not lend its time.
            let to = from + trimmed.utf16.count
            let inside = tokenStarts.enumerated().filter { index, token in
                let tokenEnd = index + 1 < tokenStarts.count ? tokenStarts[index + 1].offset : offset
                return tokenEnd > from && token.offset < to
            }.map(\.element)
            let start = inside.first { $0.time != nil }?.time ?? result.start
            // nil for now: filled in below from the next sentence.
            lines.append(Line(start: start, end: inside.last { $0.end != nil }?.end ?? .nan, speaker: speaker, text: trimmed))
            return true
        }
        // A sentence without an end time lasts until the next one begins, or the result ends.
        for index in lines.indices {
            if lines[index].end.isNaN { lines[index].end = index + 1 < lines.count ? lines[index + 1].start : result.end }
            lines[index].end = max(lines[index].end, lines[index].start)
        }
        return lines
    }
}
