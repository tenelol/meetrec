import Foundation
import Synchronization

/// One transcription from argument to exit code.
enum TranscribeRun {
    private struct Progress: Sendable {
        var transcript = Transcript()
        /// Parts of the file recognised so far, and how far the current one has come (seconds).
        var partsDone = 0
        var partDone = 0.0
        var duration: Double?
        var download: Double?
        var released: [String] = []
        var announcedReleases = 0
    }

    /// What the run is doing when a signal arrives.
    enum Phase: Sendable {
        case recognising
        /// Writing the transcript file: stopping now would leave a temporary file behind.
        case saving
        /// Writing to standard output, which blocks for as long as the reader does not read.
        case printing
    }

    enum SignalReaction: Equatable {
        case cancelRecognition, exitNow, ignore
    }

    /// `count` is the number of signals received so far, including this one.
    static func reaction(toSignal count: Int, during phase: Phase) -> SignalReaction {
        switch phase {
        // Nothing needs finalizing, so a second signal may end the process at once.
        case .recognising: count > 1 ? .exitNow : .cancelRecognition
        // Takes a moment and then the run is over; let it finish cleanly.
        case .saving: .ignore
        // No file is involved, and a stuck pipe must not make the process unstoppable.
        case .printing: .exitNow
        }
    }

    private struct Signals: Sendable {
        var received: [Int32] = []
        var phase = Phase.recognising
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
        speakers: Bool = false,
        format: TranscriptFormat = .txt,
        currentDirectory: String = FileManager.default.currentDirectoryPath,
        engine: (any TranscriptionEngine)? = nil,
        hasSourceTracks: (URL) async -> Bool = { await RecordingSources.find(in: $0) != nil },
        watchSignals: (@escaping @Sendable (Int32) -> Void) -> AnyObject? = { SignalWatcher(handler: $0) },
        writeStandardOutput: (String) -> Int32 = { FileDescriptorOutput.writeAll($0, to: STDOUT_FILENO) },
        save: (String, String, String) throws(MeetrecError) -> String = { (text, audio, fileExtension) throws(MeetrecError) in
            try TranscriptOutput.write(text, forAudio: audio, fileExtension: fileExtension)
        }
    ) async throws(MeetrecError) -> Int32 {
        signal(SIGPIPE, SIG_IGN)
        // Watched from the first moment: after --auto-transcribe's recording, there must be
        // no gap in which a signal would end the process without a word.
        let signals = Mutex(Signals())
        let workBox = Mutex<Task<Void, any Error>?>(nil)
        let watcher = watchSignals { number in
            let (count, phase) = signals.withLock { $0.received.append(number); return ($0.received.count, $0.phase) }
            switch reaction(toSignal: count, during: phase) {
            case .cancelRecognition: workBox.withLock { $0?.cancel() }
            // _exit: no atexit handlers; there is nothing to flush or finalize.
            case .exitNow: _exit(128 + number)
            case .ignore: break
            }
        }
        let firstSignal = { signals.withLock { $0.received.first } }
        defer { withExtendedLifetime(watcher) {} }

        let audio = try TranscriptOutput.resolveInput(fileArgument, currentDirectory: currentDirectory)
        // Reject a file that is not audio before a model download or a long run starts.
        try SpeechAudioReader.checkReadable(URL(fileURLWithPath: audio))
        if !toStandardOutput { try TranscriptOutput.checkWritableDirectory(forAudio: audio) }
        // A recording that carries its two sources separately is recognised source by
        // source: speech that overlaps, or is much quieter on one side, survives that way,
        // and every sentence is known to come from this Mac or from the other side.
        let separate = await hasSourceTracks(URL(fileURLWithPath: audio))
        if speakers && !separate { throw .noSourceTracks(audio) }
        let parts: [(part: AudioPart, speaker: Speaker?)] = separate ? [(.microphone, .me), (.system, .remote)] : [(.whole, nil)]
        let engine: any TranscriptionEngine = if let engine { engine } else { try TranscriptionSupport.defaultEngine() }

        // A signal that came in while the file was being checked: nothing is recognised.
        if let number = firstSignal() { return cancelled(number) }

        let progress = ProgressBox()
        let work = Task {
            for (index, (part, speaker)) in parts.enumerated() {
                progress.withLock { $0.partsDone = index; $0.partDone = 0 }
                try await engine.transcribe(URL(fileURLWithPath: audio), part: part, language: language) { event in
                    progress.withLock { state in
                        switch event {
                        case .downloadingModel(let fraction): state.download = fraction
                        case .started(let duration): state.duration = duration
                        case .result(let result):
                            state.transcript.add(result, speaker: speaker)
                            if result.isFinal, result.end.isFinite { state.partDone = max(state.partDone, result.end) }
                        case .releasedModel(let language): state.released.append(language)
                        }
                    }
                }
            }
        }

        workBox.withLock { $0 = work }
        // One that arrived just before the task could be cancelled by the handler.
        if let number = firstSignal() {
            work.cancel()
            _ = await work.result
            return cancelled(number)
        }

        Console.line("Transcribing: \(audio)")
        let started = ContinuousClock.now
        let elapsed: @Sendable () -> String = { Console.elapsed(Double((ContinuousClock.now - started).components.seconds)) }
        let display = Task {
            var announcedDownload = false
            while !Task.isCancelled {
                announceReleases(progress)
                let state = progress.withLock { ($0.duration, $0.download, $0.partsDone, $0.partDone) }
                if let duration = state.0 {
                    let done = (Double(state.2) * duration + min(state.3, duration)) / Double(parts.count)
                    Console.status(Self.statusLine(done: done, duration: duration, elapsed: elapsed()))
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
        // The display may have stopped before it got to say this.
        announceReleases(progress)

        switch outcome {
        case .success:
            break
        case .failure(let error):
            if let number = firstSignal() { return cancelled(number) }
            if error is CancellationError { throw .transcriptionFailed("cancelled") }
            throw (error as? MeetrecError) ?? .transcriptionFailed(error.localizedDescription)
        }
        let state = progress.withLock { $0 }
        let text = format.render(
            state.transcript, options: .init(timestamps: timestamps, speakers: speakers, language: language, duration: state.duration ?? 0))
        // A signal that arrived after the last result, or while the text was put together,
        // still means "stop". From here on signals are left for the save to finish.
        let stop = signals.withLock { state -> Int32? in
            if let number = state.received.first { return number }
            state.phase = toStandardOutput ? .printing : .saving
            return nil
        }
        if let stop { return cancelled(stop) }

        Console.line("Transcribed \(Console.elapsed(state.duration ?? 0)) of audio in \(elapsed()).")
        if state.transcript.lines.isEmpty { Console.line("Warning: no speech was recognised, so the transcript is empty.") }
        if toStandardOutput {
            let code = writeStandardOutput(text)
            guard code == 0 else { throw .cannotWriteTranscript("standard output", reason: String(cString: strerror(code))) }
        } else {
            Console.line("Saved: \(try save(text, audio, format.fileExtension))")
        }
        return 0
    }

    private static func announceReleases(_ progress: ProgressBox) {
        let released = progress.withLock { state in
            defer { state.announcedReleases = state.released.count }
            return Array(state.released.dropFirst(state.announcedReleases))
        }
        for language in released {
            Console.line("Note: macOS keeps speech models for a limited number of languages per app. "
                + "Gave up the one for \(language) to make room; it is downloaded again when next used.")
        }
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
