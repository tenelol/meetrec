import Foundation
import Synchronization

/// One transcription from argument to exit code.
enum TranscribeRun {
    private struct Progress: Sendable {
        var transcript = Transcript()
        var duration: Double?
        var download: Double?
        var released: [String] = []
    }

    private struct Signals: Sendable {
        var received: [Int32] = []
        /// Set while the transcript is written: stopping then would leave a temporary file.
        var saving = false
    }

    /// Shared between the engine's callbacks and the status display.
    private final class ProgressBox: Sendable {
        private let state = Mutex(Progress())
        func withLock<R: Sendable>(_ body: (inout Progress) -> R) -> R { state.withLock { body(&$0) } }
    }

    static func run(
        fileArgument: String,
        language: String,
        timestamps: Bool,
        toStandardOutput: Bool,
        currentDirectory: String = FileManager.default.currentDirectoryPath,
        engine: (any TranscriptionEngine)? = nil,
        watchSignals: (@escaping @Sendable (Int32) -> Void) -> AnyObject? = { SignalWatcher(handler: $0) },
        writeStandardOutput: (String) -> Int32 = { FileDescriptorOutput.writeAll($0, to: STDOUT_FILENO) }
    ) async throws(MeetrecError) -> Int32 {
        signal(SIGPIPE, SIG_IGN)
        let audio = try TranscriptOutput.resolveInput(fileArgument, currentDirectory: currentDirectory)
        // Reject a file that is not audio before a model download or a long run starts.
        try SpeechAudioReader.checkReadable(URL(fileURLWithPath: audio))
        if !toStandardOutput { try TranscriptOutput.checkWritableDirectory(forAudio: audio) }
        let engine: any TranscriptionEngine = if let engine { engine } else { try TranscriptionSupport.defaultEngine() }

        let progress = ProgressBox()
        let work = Task {
            try await engine.transcribe(URL(fileURLWithPath: audio), language: language) { event in
                progress.withLock { state in
                    switch event {
                    case .downloadingModel(let fraction): state.download = fraction
                    case .started(let duration): state.duration = duration
                    case .result(let result): state.transcript.add(result)
                    case .releasedModel(let language): state.released.append(language)
                    }
                }
            }
        }

        let signals = Mutex(Signals())
        let watcher = watchSignals { number in
            let (count, saving) = signals.withLock { $0.received.append(number); return ($0.received.count, $0.saving) }
            // Saving takes a moment and then the run is over; let it finish cleanly.
            guard !saving else { return }
            // Nothing needs finalizing, so a second signal may end the process at once.
            if count > 1 { _exit(128 + number) }
            work.cancel()
        }
        let firstSignal = { signals.withLock { $0.received.first } }
        defer { withExtendedLifetime(watcher) {} }

        Console.line("Transcribing: \(audio)")
        let started = ContinuousClock.now
        let elapsed: @Sendable () -> String = { Console.elapsed(Double((ContinuousClock.now - started).components.seconds)) }
        let display = Task {
            var announcedDownload = false
            var announcedReleases = 0
            while !Task.isCancelled {
                let state = progress.withLock { ($0.duration, $0.download, $0.transcript.finalizedThrough, $0.released) }
                for released in state.3.dropFirst(announcedReleases) {
                    Console.line("Note: macOS keeps speech models for a limited number of languages per app. "
                        + "Gave up the one for \(released) to make room; it is downloaded again when next used.")
                }
                announcedReleases = state.3.count
                if let duration = state.0 {
                    Console.status(Self.statusLine(done: state.2, duration: duration, elapsed: elapsed()))
                } else if let fraction = state.1 {
                    if !announcedDownload {
                        announcedDownload = true
                        Console.line("Downloading the speech model for \(language) (first use only)...")
                    }
                    let percent = fraction.isFinite ? Int((min(max(fraction, 0), 1) * 100).rounded()) : 0
                    Console.status("Downloading: \(percent)%, elapsed \(elapsed())")
                }
                try? await Task.sleep(for: .milliseconds(250))
            }
        }

        // If whoever runs this is cancelled, stop the engine too.
        let outcome = await withTaskCancellationHandler { await work.result } onCancel: { work.cancel() }
        display.cancel()
        await display.value
        if Console.isTerminal { Console.status("") }

        switch outcome {
        case .success:
            break
        case .failure(let error):
            if let number = firstSignal() { return cancelled(number) }
            if error is CancellationError { throw .transcriptionFailed("cancelled") }
            throw (error as? MeetrecError) ?? .transcriptionFailed(error.localizedDescription)
        }
        let state = progress.withLock { $0 }
        let text = state.transcript.text(timestamps: timestamps)
        // A signal that arrived after the last result, or while the text was put together,
        // still means "stop". From here on signals are left for the save to finish.
        let stop = signals.withLock { state -> Int32? in
            if let number = state.received.first { return number }
            state.saving = true
            return nil
        }
        if let stop { return cancelled(stop) }

        Console.line("Transcribed \(Console.elapsed(state.duration ?? 0)) of audio in \(elapsed()).")
        if text.isEmpty { Console.line("Warning: no speech was recognised, so the transcript is empty.") }
        if toStandardOutput {
            let code = writeStandardOutput(text)
            guard code == 0 else { throw .cannotWriteTranscript("standard output", reason: String(cString: strerror(code))) }
        } else {
            Console.line("Saved: \(try TranscriptOutput.write(text, forAudio: audio))")
        }
        return 0
    }

    private static func cancelled(_ number: Int32) -> Int32 {
        Console.line("Cancelled. No transcript was saved.")
        return 128 + number
    }

    static func statusLine(done: Double, duration: Double, elapsed: String) -> String {
        let fraction = duration > 0 ? min(max(done / duration, 0), 1) : 0
        return "Transcribing: \(Console.elapsed(min(done, duration))) / \(Console.elapsed(duration)) (\(Int(fraction * 100))%), elapsed \(elapsed)"
    }
}
