import Foundation
import Synchronization

/// One transcription from argument to exit code.
enum TranscribeRun {
    private struct Progress: Sendable {
        var transcript = Transcript()
        var duration: Double?
        var download: Double?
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
        writeStandardOutput: (String) -> Bool = StandardOutput.write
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
                    }
                }
            }
        }

        let signals = Mutex<[Int32]>([])
        let watcher = watchSignals { number in
            let count = signals.withLock { $0.append(number); return $0.count }
            // Nothing needs finalizing, so a second signal may end the process at once.
            if count > 1 { _exit(128 + number) }
            work.cancel()
        }
        defer { withExtendedLifetime(watcher) {} }

        Console.line("Transcribing: \(audio)")
        let started = ContinuousClock.now
        let elapsed: @Sendable () -> String = { Console.elapsed(Double((ContinuousClock.now - started).components.seconds)) }
        let display = Task {
            var announcedDownload = false
            while !Task.isCancelled {
                let state = progress.withLock { ($0.duration, $0.download, $0.transcript.finalizedThrough) }
                if let duration = state.0 {
                    Console.status(Self.statusLine(done: state.2, duration: duration, elapsed: elapsed()))
                } else if let fraction = state.1 {
                    if !announcedDownload {
                        announcedDownload = true
                        Console.line("Downloading the speech model for \(language) (first use only)...")
                    }
                    Console.status("Downloading: \(Int((fraction * 100).rounded()))%, elapsed \(elapsed())")
                }
                try? await Task.sleep(for: .milliseconds(250))
            }
        }

        let outcome = await work.result
        display.cancel()
        await display.value
        if Console.isTerminal { Console.status("") }

        switch outcome {
        case .success:
            break
        case .failure(let error):
            if let number = signals.withLock({ $0.first }) {
                Console.line("Cancelled. No transcript was saved.")
                return 128 + number
            }
            if error is CancellationError { throw .transcriptionFailed("cancelled") }
            throw (error as? MeetrecError) ?? .transcriptionFailed(error.localizedDescription)
        }
        // A signal that arrived after the last result still means "stop": do not write.
        if let number = signals.withLock({ $0.first }) {
            Console.line("Cancelled. No transcript was saved.")
            return 128 + number
        }

        let state = progress.withLock { $0 }
        let text = state.transcript.text(timestamps: timestamps)
        Console.line("Transcribed \(Console.elapsed(state.duration ?? 0)) of audio in \(elapsed()).")
        if text.isEmpty { Console.line("Warning: no speech was recognised, so the transcript is empty.") }
        if toStandardOutput {
            guard writeStandardOutput(text) else { throw .cannotWriteTranscript("standard output", reason: String(cString: strerror(errno))) }
        } else {
            Console.line("Saved: \(try TranscriptOutput.write(text, forAudio: audio))")
        }
        return 0
    }

    static func statusLine(done: Double, duration: Double, elapsed: String) -> String {
        let fraction = duration > 0 ? min(max(done / duration, 0), 1) : 0
        return "Transcribing: \(Console.elapsed(min(done, duration))) / \(Console.elapsed(duration)) (\(Int(fraction * 100))%), elapsed \(elapsed)"
    }
}

enum StandardOutput {
    /// Writes all of `text` to stdout. False when stdout is closed or broken.
    static func write(_ text: String) -> Bool {
        var bytes = Array(text.utf8)[...]
        while !bytes.isEmpty {
            let written = bytes.withUnsafeBytes { Darwin.write(STDOUT_FILENO, $0.baseAddress, $0.count) }
            if written < 0 && errno == EINTR { continue }
            guard written > 0 else { return false }
            bytes = bytes.dropFirst(written)
        }
        return true
    }
}
