@preconcurrency import AVFoundation
import CoreMedia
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
    /// The model of another language was given up to make room for this one.
    case releasedModel(language: String)
}

/// Speech recognition for one audio file. The seam between the command and the Speech
/// framework, so the command's behaviour can be tested without a model.
public protocol TranscriptionEngine: Sendable {
    /// Returns when that part of the file has been recognised and every result has been reported.
    /// Cancelling the calling task stops recognition and makes this throw `CancellationError`.
    func transcribe(_ audio: URL, part: AudioPart, language: String, report: @escaping @Sendable (TranscriptionEvent) -> Void) async throws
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
    func transcribe(_ audio: URL, part: AudioPart, language: String, report: @escaping @Sendable (TranscriptionEvent) -> Void) async throws {
        guard SpeechTranscriber.isAvailable else { throw MeetrecError.transcriptionUnavailable }
        guard let locale = await SpeechTranscriber.supportedLocale(equivalentTo: Locale(identifier: language)) else {
            throw MeetrecError.unsupportedLanguage(language, supported: await Self.supportedLanguages())
        }
        // No volatile results: only text the engine has settled on is ever reported.
        let transcriber = SpeechTranscriber(locale: locale, transcriptionOptions: [], reportingOptions: [], attributeOptions: [.audioTimeRange])
        try await installModel(for: transcriber, locale: locale, report: report)
        try Task.checkCancellation()

        guard let format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [transcriber]) else {
            throw MeetrecError.transcriptionFailed("the speech model offers no audio format")
        }
        let reader: SpeechAudioReader
        if part == .whole {
            reader = try SpeechAudioReader(url: audio, outputFormat: format)
        } else {
            guard let sources = await RecordingSources.find(in: audio) else { throw MeetrecError.noSourceTracks(audio.path) }
            reader = try SpeechAudioReader(source: TrackAudioSource(sources, part: part), outputFormat: format)
        }
        report(.started(duration: reader.duration))

        // The analyzer pulls chunks as it needs them, so the file is never read ahead of
        // recognition. A read error ends the input and is rethrown below.
        let input = AudioInput(reader)
        let stream = AsyncThrowingStream<AnalyzerInput, any Error>(unfolding: { try input.next() })
        let analyzer = SpeechAnalyzer(modules: [transcriber])
        do {
            try await withTaskCancellationHandler {
                // Both halves live in one group: if either fails the other is stopped, and
                // neither outlives this function.
                try await withThrowingTaskGroup(of: Void.self) { group in
                    group.addTask {
                        for try await result in transcriber.results {
                            let recognized = Self.recognized(result)
                            // The engine makes up a word ("あ", "はい") for a stretch of pure
                            // digital silence. Nothing was said there, so it is not reported.
                            if input.isDigitalSilence(from: recognized.start, to: recognized.end) { continue }
                            report(.result(recognized))
                        }
                    }
                    group.addTask {
                        if let end = try await analyzer.analyzeSequence(stream) {
                            try await analyzer.finalizeAndFinish(through: end)
                        } else {
                            await analyzer.cancelAndFinishNow()
                        }
                    }
                    do {
                        // Results are complete only when their sequence has ended.
                        for try await _ in group {}
                    } catch {
                        group.cancelAll()
                        await analyzer.cancelAndFinishNow()
                        throw error
                    }
                }
            } onCancel: {
                // The handler cannot await; the group above still waits for the analyzer to stop.
                Task { await analyzer.cancelAndFinishNow() }
            }
        } catch {
            if Task.isCancelled { throw CancellationError() }
            throw input.failure ?? error
        }
        try Task.checkCancellation()
        if let failure = input.failure { throw failure }
    }

    private func installModel(for transcriber: SpeechTranscriber, locale: Locale, report: @escaping @Sendable (TranscriptionEvent) -> Void) async throws {
        let language = locale.identifier(.bcp47)
        let status = await AssetInventory.status(forModules: [transcriber])
        guard status != .installed else { return }
        guard status != .unsupported else {
            throw MeetrecError.unsupportedLanguage(language, supported: await Self.supportedLanguages())
        }
        // macOS keeps models for a limited number of languages per app, and refuses a
        // new one when that is used up. Give up what is not needed now.
        var reserved = await AssetInventory.reservedLocales
        while let victim = ModelReservations.localeToRelease(
            reserved: reserved.map { $0.identifier(.bcp47) }, requested: language, limit: AssetInventory.maximumReservedLocales),
            let index = reserved.firstIndex(where: { $0.identifier(.bcp47) == victim }) {
            // false: macOS did not hold it after all. Stop instead of trying forever.
            guard await AssetInventory.release(reservedLocale: reserved[index]) else { break }
            report(.releasedModel(language: victim))
            reserved.remove(at: index)
        }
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
            let outcome: Result<Void, any Error>
            do {
                try await withTaskCancellationHandler {
                    try await request.downloadAndInstall()
                } onCancel: {
                    progress.cancel()
                }
                outcome = .success(())
            } catch {
                outcome = .failure(error)
            }
            poll.cancel()
            await poll.value
            try outcome.get()
        } catch {
            if Task.isCancelled { throw CancellationError() }
            throw MeetrecError.modelDownloadFailed(language, reason: error.localizedDescription)
        }
    }

    private static func supportedLanguages() async -> [String] {
        await SpeechTranscriber.supportedLocales.map { $0.identifier(.bcp47) }.sorted()
    }

    static func recognized(_ result: SpeechTranscriber.Result) -> RecognizedResult {
        let text = result.text
        let tokens = text.runs.map { run in
            RecognizedResult.Token(
                String(text[run.range].characters),
                start: run.audioTimeRange.flatMap { Self.seconds($0.start) }, end: run.audioTimeRange.flatMap { Self.seconds($0.end) })
        }
        // A result without a usable range still carries text; it sorts to the front.
        let start = Self.seconds(result.range.start) ?? 0
        return RecognizedResult(start: start, end: Self.seconds(result.range.end) ?? start, isFinal: result.isFinal, tokens: tokens)
    }

    /// nil for the invalid, indefinite and infinite times CMTime can express.
    static func seconds(_ time: CMTime) -> Double? {
        time.isNumeric && time.seconds.isFinite ? time.seconds : nil
    }
}

/// Which language model to give up when macOS will not keep one more.
enum ModelReservations {
    /// nil while there is room, or when the requested language already holds a place.
    /// The default language is kept as long as there is another choice.
    static func localeToRelease(reserved: [String], requested: String, limit: Int, keep: String = MeetrecCommand.defaultLanguage) -> String? {
        guard limit > 0, reserved.count >= limit, !reserved.contains(requested) else { return nil }
        return reserved.first { $0 != keep } ?? reserved.first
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
    func isDigitalSilence(from start: Double, to end: Double) -> Bool {
        state.withLock { $0.reader.isDigitalSilence(from: start, to: end) }
    }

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
