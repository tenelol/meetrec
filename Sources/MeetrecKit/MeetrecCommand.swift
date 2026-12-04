import ArgumentParser
import Foundation
import Synchronization

public struct MeetrecCommand: AsyncParsableCommand {
    public static let version = "0.3.0"
    public static let defaultLanguage = "ja-JP"

    public static let configuration = CommandConfiguration(
        commandName: "meetrec",
        abstract: "Record system audio and the microphone into one M4A file, or transcribe an audio file.",
        usage: """
            meetrec [<directory>] [--auto-transcribe]
            meetrec --transcribe <file> [--lang <lang>] [--timestamps] [--speakers] [--format <format>] [--stdout]
            """,
        discussion: """
            Recording starts immediately and runs until you press Ctrl+C. The file is named \
            after the start time (for example 2026-12-03_17-10-00.m4a) and never overwrites \
            an existing file.

            On first use macOS asks for microphone and system audio recording permission \
            for your terminal app.

            With --transcribe, nothing is recorded. The speech in <file> is recognised on \
            this Mac and saved as text next to it (meeting.m4a -> meeting.txt), without \
            overwriting an existing file. macOS downloads the speech model for a language \
            the first time it is used; after that no network is needed.

            Recordings made by meetrec 0.3.0 or later also hold the microphone and the \
            system audio as separate tracks. Players ignore them; --transcribe uses them to \
            recognise each side on its own, and --speakers shows which side spoke: "Me" is \
            the microphone, "Remote" is everyone on the other side of the call.

            With --auto-transcribe, the recording is transcribed as soon as it is saved. \
            The options of --transcribe apply to that transcript.
            """,
        version: version
    )

    @Argument(help: "Directory to save the recording in. Created if it does not exist. (default: current directory)")
    public var directory: String?

    @Option(name: [.customShort("t"), .long], help: ArgumentHelp("Transcribe this audio file instead of recording.", valueName: "file"))
    public var transcribe: String?

    @Flag(help: "Transcribe the recording when it has been saved.")
    public var autoTranscribe = false

    @Option(help: ArgumentHelp("Language spoken in the file. (default: \(defaultLanguage))", valueName: "lang"))
    public var lang: String?

    @Flag(help: "Start each line with the time it was spoken, like [00:01:23].")
    public var timestamps = false

    @Flag(help: "Start each line with who spoke: \"Me\" (microphone) or \"Remote\" (system audio). Needs a recording made by meetrec 0.3.0 or later.")
    public var speakers = false

    @Option(help: ArgumentHelp("Transcript format: txt, json or srt. json and srt always carry times. (default: txt)", valueName: "format"))
    public var format: TranscriptFormat?

    @Flag(help: "Print the transcript to standard output instead of saving a file.")
    public var stdout = false

    public init() {}

    public func validate() throws {
        if let transcribe {
            guard !transcribe.isEmpty else { throw ValidationError("--transcribe needs the path of an audio file.") }
            guard directory == nil else {
                throw ValidationError("Pass either a directory to record into or --transcribe <file>, not both.")
            }
            guard !autoTranscribe else {
                throw ValidationError("--auto-transcribe transcribes a new recording; with --transcribe <file> nothing is recorded.")
            }
        } else if !autoTranscribe, lang != nil || timestamps || stdout || speakers || format != nil {
            throw ValidationError("--lang, --timestamps, --speakers, --format and --stdout only apply together with --transcribe <file> or --auto-transcribe.")
        }
        if let lang, lang.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            throw ValidationError("--lang needs a language such as ja-JP or en-US.")
        }
    }

    public func run() async throws {
        let code: Int32
        do {
            // With --auto-transcribe the recording's signal watcher is kept and handed on
            // to the transcription: one watcher, so that no signal is missed between the
            // two and none is answered twice.
            let recordingWatcher = Mutex<SignalWatcher?>(nil)
            let transcription = { (file: String) async throws(MeetrecError) -> Int32 in
                try await TranscribeRun.run(
                    fileArgument: file, language: lang ?? Self.defaultLanguage, timestamps: timestamps, toStandardOutput: stdout,
                    speakers: speakers, format: format ?? .txt,
                    watchSignals: { handler in
                        let handed = recordingWatcher.withLock { held in defer { held = nil }; return held }
                        guard let watcher = handed else { return SignalWatcher(handler: handler) }
                        watcher.setHandler(handler)
                        return watcher
                    })
            }
            if let transcribe {
                code = try await transcription(transcribe)
            } else {
                let recording = try await RecordingRun.run(directoryArgument: directory, finished: { saved, code, watcher in
                    guard autoTranscribe else { return }
                    // Until the transcription takes over: a signal now means "no transcript".
                    watcher.setHandler { number in
                        Console.line("Cancelled. No transcript was saved.")
                        Console.line(Self.transcribeLaterHint(saved))
                        // A problem with the recording is the more important one to report.
                        _exit(code != 0 ? code : 128 + number)
                    }
                    recordingWatcher.withLock { $0 = watcher }
                })
                code = try await Self.afterRecording(recording, autoTranscribe: autoTranscribe, transcribe: transcription)
            }
        } catch {
            Console.error(error)
            code = error.exitCode
        }
        if code != 0 { throw ExitCode(code) }
    }
}

extension MeetrecCommand {
    /// The recording is on disk whatever happens to its transcript: a failed or cancelled
    /// transcription is reported, and can be repeated with --transcribe.
    static func afterRecording(
        _ recording: RecordingRun.Outcome, autoTranscribe: Bool, transcribe: (String) async throws(MeetrecError) -> Int32
    ) async throws(MeetrecError) -> Int32 {
        guard autoTranscribe, let saved = recording.saved else { return recording.code }
        Console.line()
        let code: Int32
        do {
            code = try await transcribe(saved)
        } catch {
            Console.error(error)
            code = error.exitCode
        }
        if code != 0 { Console.line(transcribeLaterHint(saved)) }
        // A problem with the recording is the more important one to report.
        return recording.code != 0 ? recording.code : code
    }

    static func transcribeLaterHint(_ saved: String) -> String {
        "The recording itself is saved. To transcribe it later: meetrec --transcribe \(shellQuoted(saved))"
    }

    static func shellQuoted(_ path: String) -> String {
        path.allSatisfy({ $0.isLetter || $0.isNumber || "/._-".contains($0) }) && !path.isEmpty ? path : "'" + path.replacing("'", with: "'\\''") + "'"
    }
}

extension TranscriptFormat: ExpressibleByArgument {}

/// Status output. Everything goes to stderr so stdout stays free for pipelines.
enum Console {
    static let isTerminal = isatty(STDERR_FILENO) == 1

    static func line(_ text: String = "") {
        write(text + "\n")
    }

    /// Rewrites the current line; only meaningful on a terminal.
    static func status(_ text: String) {
        guard isTerminal else { return }
        write("\r\u{1B}[2K" + text)
    }

    /// Best effort: stderr may be gone (closed terminal after SIGHUP, broken pipe), and
    /// that must never stop the recording from being finalized. `FileHandle.write(_:)`
    /// raises an Objective-C exception in that case, so this uses write(2) directly.
    private static func write(_ text: String) {
        var bytes = Array(text.utf8)[...]
        while !bytes.isEmpty {
            let written = bytes.withUnsafeBytes { Darwin.write(STDERR_FILENO, $0.baseAddress, $0.count) }
            if written < 0 && errno == EINTR { continue }
            guard written > 0 else { return }
            bytes = bytes.dropFirst(written)
        }
    }

    static func error(_ error: MeetrecError) {
        line("Error: \(error.message)")
        line("Fix: \(error.hint)")
    }

    static func decibels(_ peak: Float) -> String {
        peak > 0 ? String(format: "%.1f dBFS", 20 * log10(Double(peak))) : "silent"
    }

    static func elapsed(_ seconds: Double) -> String {
        let total = seconds.isFinite ? Int(min(max(0, seconds), 1e15)) : 0
        return String(format: "%02d:%02d:%02d", total / 3600, total / 60 % 60, total % 60)
    }
}

/// One recording from start to exit code.
enum RecordingRun {
    private enum Event: Sendable {
        case signal(Int32)
        case interrupted
    }

    struct Outcome: Sendable, Equatable {
        var code: Int32
        /// Path of the recording, when one was saved (also a partial one).
        var saved: String?
    }

    /// `finished` is told the path and exit code of a saved recording, and gets the signal
    /// watcher so that it can keep watching once the recording is done.
    static func run(
        directoryArgument: String?, finished: (String, Int32, SignalWatcher) -> Void = { _, _, _ in }
    ) async throws(MeetrecError) -> Outcome {
        signal(SIGPIPE, SIG_IGN)
        let directory = try OutputLocation.prepareDirectory(directoryArgument)
        try await Permissions.ensureMicrophoneAccess(onPrompt: {
            Console.line("Requesting microphone permission. Please allow it in the dialog...")
        })

        let (events, continuation) = AsyncStream.makeStream(of: Event.self)
        var options = Recorder.Options()
        // Long enough to answer the system audio permission dialog on first use.
        options.startTimeout = .seconds(60)
        // The file is created when audio starts flowing, so its name is the real start time
        // and nothing is left behind if the start fails.
        let output = Mutex<URL?>(nil)
        let recorder = Recorder(
            options: options,
            captureFactory: CoreAudioCaptureSession.open,
            makeSink: { () throws(MeetrecError) in
                let url = try OutputLocation.uniqueFileURL(in: directory, date: Date())
                let sink = try AssetWriterSink(url: url)
                output.withLock { $0 = url }
                return sink
            },
            onInterruption: { _ in continuation.yield(.interrupted) }
        )
        let signals = Mutex<[Int32]>([])
        let watcher = SignalWatcher { number in
            let count = signals.withLock { $0.append(number); return $0.count }
            if count == 2 {
                Console.line("Stopping, please wait... (repeat to quit immediately without finalizing)")
            } else if count > 2 {
                // Escape hatch if finalizing hangs; the fragments already on disk stay playable.
                Console.line("Quit without finalizing.")
                // _exit: audio and encoder threads are still running, so no atexit handlers.
                _exit(128 + number)
            }
            continuation.yield(.signal(number))
        }
        defer { withExtendedLifetime(watcher) {} }

        let firstEvent = Task { await events.first { _ in true } }
        // A stop request before recording has begun (e.g. during a permission dialog)
        // cancels the start; start() then throws .nothingRecorded.
        let earlyStop = Task {
            _ = await firstEvent.value
            let state = await recorder.state
            if state == .idle || state == .starting { _ = await recorder.stop() }
        }
        let slowStartHint = Task {
            try await Task.sleep(for: .seconds(2))
            Console.line("Waiting for audio... If macOS shows a permission dialog, please allow it.")
        }
        do {
            try await recorder.start(cancelRequested: { signals.withLock { !$0.isEmpty } })
            slowStartHint.cancel()
        } catch {
            slowStartHint.cancel()
            earlyStop.cancel()
            if error == .nothingRecorded, let number = signals.withLock({ $0.first }) {
                Console.line("Cancelled before recording started. Nothing was saved.")
                return Outcome(code: 128 + number)
            }
            throw error
        }
        guard let url = output.withLock({ $0 }) else { throw .nothingRecorded }

        Console.line("Recording system audio and microphone...")
        Console.line("Output: \(url.path)")
        Console.line("Press Ctrl+C to stop.")
        Console.line()
        let progress = Task {
            while !Task.isCancelled {
                Console.status("Recording: \(Console.elapsed(await recorder.recordedSeconds))")
                try? await Task.sleep(for: .milliseconds(500))
            }
        }

        _ = await firstEvent.value
        progress.cancel()
        await progress.value
        if Console.isTerminal { Console.line() }
        Console.line("Finalizing recording...")

        switch await recorder.stop() {
        case .success(let summary):
            let code = report(summary, url: url)
            finished(url.path, code, watcher)
            return Outcome(code: code, saved: url.path)
        case .failure(let error):
            Console.error(error)
            // The writer failed, but the fragments written before the failure may still play.
            if FileManager.default.fileExists(atPath: url.path) {
                Console.line("A partial recording may remain at: \(url.path)")
            }
            return Outcome(code: error.exitCode)
        }
    }

    private static func report(_ summary: Recorder.Summary, url: URL) -> Int32 {
        Console.line("Peak levels: system \(Console.decibels(summary.systemPeak)), microphone \(Console.decibels(summary.microphonePeak))")
        // Devices deliver a moment of digital silence while starting, so a recording of a
        // fraction of a second says nothing about permissions or muting.
        let longEnoughToJudge = summary.duration >= 1
        if summary.systemPeak == 0, longEnoughToJudge {
            Console.line("Warning: system audio was completely silent. If something was playing, allow your terminal app in "
                + "System Settings > Privacy & Security > Screen & System Audio Recording (System Audio Recording Only).")
        }
        if summary.microphonePeak == 0, longEnoughToJudge {
            Console.line("Warning: the microphone was completely silent. Check that the input is not muted and that your "
                + "terminal app is allowed in System Settings > Privacy & Security > Microphone.")
        }
        if summary.deviceRestarts > 0 {
            Console.line("Note: the audio devices changed \(summary.deviceRestarts) time(s); recording continued with the new devices.")
        }
        if summary.paddedSeconds >= 0.05 {
            Console.line(String(format: "Note: %.2f s of silence was inserted where audio could not be captured.", summary.paddedSeconds))
        }
        if let interruption = summary.interruption {
            Console.error(interruption)
            Console.line("Saved (partial, \(Console.elapsed(summary.duration))): \(url.path)")
            return interruption.exitCode
        }
        Console.line("Saved: \(url.path)")
        return 0
    }
}
