import Foundation

/// How a transcript is written out.
public enum TranscriptFormat: String, Sendable, CaseIterable {
    /// One sentence per line; times and speakers only on request.
    case txt
    /// Every sentence with its start and end in seconds, for other programs.
    case json
    /// SubRip subtitles, for players and video editors.
    case srt

    public var fileExtension: String { rawValue }

    public struct Options: Sendable, Equatable {
        public var timestamps = false
        public var speakers = false
        public var language = MeetrecCommand.defaultLanguage
        /// Length of the audio in seconds.
        public var duration = 0.0

        public init(timestamps: Bool = false, speakers: Bool = false, language: String = MeetrecCommand.defaultLanguage, duration: Double = 0) {
            self.timestamps = timestamps
            self.speakers = speakers
            self.language = language
            self.duration = duration
        }
    }

    public func render(_ transcript: Transcript, options: Options) -> String {
        switch self {
        case .txt: transcript.text(timestamps: options.timestamps, speakers: options.speakers)
        case .json: Self.json(transcript.lines, options: options)
        case .srt: Self.srt(transcript.lines, speakers: options.speakers)
        }
    }

    private struct Document: Encodable {
        struct Segment: Encodable {
            var start: Double
            var end: Double
            var speaker: String?
            var text: String
        }

        var language: String
        var duration: Double
        var segments: [Segment]
    }

    /// `{"language", "duration", "segments": [{"start", "end", "speaker"?, "text"}]}`.
    /// Times are seconds from the start of the audio, rounded to milliseconds.
    static func json(_ lines: [Transcript.Line], options: Options) -> String {
        // JSON has no way to write a number that is not finite.
        let round = { (value: Double) in value.isFinite ? (min(max(value, 0), 1e12) * 1000).rounded() / 1000 : 0 }
        let document = Document(
            language: options.language,
            duration: round(options.duration),
            segments: lines.map {
                .init(start: round($0.start), end: round($0.end), speaker: options.speakers ? $0.speaker?.rawValue : nil, text: $0.text)
            })
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        // Finite numbers and strings always encode.
        let data = (try? encoder.encode(document)) ?? Data("{}".utf8)
        return String(decoding: data, as: UTF8.self) + "\n"
    }

    /// Numbered cues: `HH:MM:SS,mmm --> HH:MM:SS,mmm`, the text, a blank line.
    static func srt(_ lines: [Transcript.Line], speakers: Bool) -> String {
        lines.enumerated().map { index, line in
            // A cue must last: players drop cues that end when they start.
            let end = max(line.end, line.start + 0.5)
            let speaker = speakers ? line.speaker.map { "\($0.label): " } ?? "" : ""
            return "\(index + 1)\n\(srtTime(line.start)) --> \(srtTime(end))\n\(speaker)\(line.text)\n\n"
        }.joined()
    }

    static func srtTime(_ seconds: Double) -> String {
        let milliseconds = seconds.isFinite ? Int((min(max(seconds, 0), 359_999) * 1000).rounded()) : 0
        return String(format: "%02d:%02d:%02d,%03d", milliseconds / 3_600_000, milliseconds / 60_000 % 60, milliseconds / 1000 % 60, milliseconds % 1000)
    }
}
