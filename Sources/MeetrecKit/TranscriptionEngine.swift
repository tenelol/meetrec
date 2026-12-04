@preconcurrency import AVFoundation
import Foundation
import Speech
import Synchronization

/// What an engine reports while it works.
public enum TranscriptionEvent: Sendable, Equatable {
    /// The speech model for the language is being downloaded (0...1).
    case downloadingModel(fraction: Double)
    /// Recognition is starting on audio of this length in seconds.
    case started(duration: Double)
    case result(RecognizedResult)
}

/// Speech recognition for one audio file. The seam between the command and the Speech
/// framework, so the command's behaviour can be tested without a model.
public protocol TranscriptionEngine: Sendable {
    /// Returns when the whole file has been recognised and every result has been reported.
    /// Cancelling the calling task stops recognition and makes this throw `CancellationError`.
    func transcribe(_ audio: URL, language: String, report: @escaping @Sendable (TranscriptionEvent) -> Void) async throws
}

public enum TranscriptionSupport {
    /// SpeechAnalyzer arrived in macOS 26. Recording still works on macOS 15.
    public static let minimumOSVersion = OperatingSystemVersion(majorVersion: 26, minorVersion: 0, patchVersion: 0)

    public static func requiredOSError(for version: OperatingSystemVersion) -> MeetrecError? {
        guard version.majorVersion < minimumOSVersion.majorVersion else { return nil }
        return .transcriptionRequiresNewerOS(current: "\(version.majorVersion).\(version.minorVersion)")
    }

    /// The on-device engine, or the reason this Mac cannot transcribe.
    public static func defaultEngine(osVersion: OperatingSystemVersion = ProcessInfo.processInfo.operatingSystemVersion) throws(MeetrecError) -> any TranscriptionEngine {
        if let error = requiredOSError(for: osVersion) { throw error }
        guard #available(macOS 26.0, *) else {
            throw .transcriptionRequiresNewerOS(current: "\(osVersion.majorVersion).\(osVersion.minorVersion)")
        }
        return SpeechAnalyzerEngine()
    }
}

/// On-device recognition with Apple's SpeechAnalyzer. Audio never leaves the Mac; the
/// only network use is the one-time download of a language's model by macOS.
@available(macOS 26.0, *)
struct SpeechAnalyzerEngine: TranscriptionEngine {
    func transcribe(_ audio: URL, language: String, report: @escaping @Sendable (TranscriptionEvent) -> Void) async throws {
        guard SpeechTranscriber.isAvailable else { throw MeetrecError.transcriptionUnavailable }
        guard let locale = await SpeechTranscriber.supportedLocale(equivalentTo: Locale(identifier: language)) else {
            let supported = await SpeechTranscriber.supportedLocales.map { $0.identifier(.bcp47) }.sorted()
            throw MeetrecError.unsupportedLanguage(language, supported: supported)
        }
        // No volatile results: only text the engine has settled on is ever reported.
        let transcriber = SpeechTranscriber(locale: locale, transcriptionOptions: [], reportingOptions: [], attributeOptions: [.audioTimeRange])
        try await installModel(for: transcriber, language: locale.identifier(.bcp47), report: report)
        try Task.checkCancellation()

        guard let format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [transcriber]) else {
            throw MeetrecError.transcriptionFailed("the speech model offers no audio format")
        }
        let reader = try SpeechAudioReader(url: audio, outputFormat: format)
        report(.started(duration: reader.duration))

        // The analyzer pulls chunks as it needs them, so the file is never read ahead of
        // recognition. A read error ends the input and is rethrown below.
        let input = AudioInput(reader)
        let stream = AsyncThrowingStream<AnalyzerInput, any Error>(unfolding: { try input.next() })
        let analyzer = SpeechAnalyzer(modules: [transcriber])
        let collector = Task {
            for try await result in transcriber.results {
                let recognized = Self.recognized(result)
                // The engine makes up a word ("あ", "はい") for a stretch of pure digital
                // silence. Nothing was said there, so such a result is not reported.
                guard input.hasSound(from: recognized.start, to: recognized.end) else { continue }
                report(.result(recognized))
            }
        }
        do {
            try await withTaskCancellationHandler {
                if let end = try await analyzer.analyzeSequence(stream) {
                    try await analyzer.finalizeAndFinish(through: end)
                } else {
                    await analyzer.cancelAndFinishNow()
                }
                // Results are complete only when the sequence has ended.
                try await collector.value
            } onCancel: {
                collector.cancel()
                Task { await analyzer.cancelAndFinishNow() }
            }
        } catch {
            collector.cancel()
            await analyzer.cancelAndFinishNow()
            if Task.isCancelled { throw CancellationError() }
            throw input.failure ?? error
        }
        try Task.checkCancellation()
        if let failure = input.failure { throw failure }
    }

    private func installModel(for transcriber: SpeechTranscriber, language: String, report: @escaping @Sendable (TranscriptionEvent) -> Void) async throws {
        let status = await AssetInventory.status(forModules: [transcriber])
        guard status != .installed else { return }
        guard status != .unsupported else { throw MeetrecError.unsupportedLanguage(language, supported: []) }
        do {
            guard let request = try await AssetInventory.assetInstallationRequest(supporting: [transcriber]) else { return }
            report(.downloadingModel(fraction: 0))
            let progress = request.progress
            let poll = Task {
                while !Task.isCancelled {
                    report(.downloadingModel(fraction: progress.fractionCompleted))
                    try? await Task.sleep(for: .milliseconds(500))
                }
            }
            defer { poll.cancel() }
            try await withTaskCancellationHandler {
                try await request.downloadAndInstall()
            } onCancel: {
                progress.cancel()
            }
        } catch {
            if Task.isCancelled { throw CancellationError() }
            throw MeetrecError.modelDownloadFailed(language, reason: error.localizedDescription)
        }
    }

    static func recognized(_ result: SpeechTranscriber.Result) -> RecognizedResult {
        let text = result.text
        let tokens = text.runs.map { run in
            RecognizedResult.Token(String(text[run.range].characters), start: run.audioTimeRange?.start.seconds)
        }
        return RecognizedResult(start: result.range.start.seconds, end: result.range.end.seconds, isFinal: result.isFinal, tokens: tokens)
    }
}

/// Lets the analyzer's input stream own the reader. The stream calls `next()` from one
/// task at a time; the lock makes that safe to state to the compiler.
@available(macOS 26.0, *)
private final class AudioInput: Sendable {
    private struct State: @unchecked Sendable {
        var reader: SpeechAudioReader
        var failure: MeetrecError?
    }

    private let state: Mutex<State>

    init(_ reader: SpeechAudioReader) {
        state = Mutex(State(reader: reader))
    }

    var failure: MeetrecError? { state.withLock { $0.failure } }
    func hasSound(from start: Double, to end: Double) -> Bool { state.withLock { $0.reader.hasSound(from: start, to: end) } }

    func next() throws -> AnalyzerInput? {
        try Task.checkCancellation()
        return try state.withLock { state throws(MeetrecError) -> AnalyzerInput? in
            do throws(MeetrecError) {
                return try state.reader.next().map { AnalyzerInput(buffer: $0) }
            } catch {
                state.failure = error
                throw error
            }
        }
    }
}
