import ArgumentParser
import Foundation
import Synchronization

public struct MeetrecCommand: AsyncParsableCommand {
    public static let version = "0.1.0"

    public static let configuration = CommandConfiguration(
        commandName: "meetrec",
        abstract: "Record system audio and the microphone into one M4A file.",
        discussion: """
            Recording starts immediately and runs until you press Ctrl+C. The file is named \
            after the start time (for example 2026-12-03_17-10-00.m4a) and never overwrites \
            an existing file.

            On first use macOS asks for microphone and system audio recording permission \
            for your terminal app.
            """,
        version: version
    )

    @Argument(help: "Directory to save the recording in. Created if it does not exist. (default: current directory)")
    public var directory: String?

    public init() {}

    public func run() async throws {
        let code: Int32
        do {
            code = try await RecordingRun.run(directoryArgument: directory)
        } catch {
            Console.error(error)
            code = error.exitCode
        }
        if code != 0 { throw ExitCode(code) }
    }
}

/// Status output. Everything goes to stderr so stdout stays free for pipelines.
enum Console {
    static let isTerminal = isatty(STDERR_FILENO) == 1

    static func line(_ text: String = "") {
        FileHandle.standardError.write(Data((text + "\n").utf8))
    }

    /// Rewrites the current line; only meaningful on a terminal.
    static func status(_ text: String) {
        guard isTerminal else { return }
        FileHandle.standardError.write(Data(("\r\u{1B}[2K" + text).utf8))
    }

    static func error(_ error: MeetrecError) {
        line("Error: \(error.message)")
        line("Fix: \(error.hint)")
    }

    static func decibels(_ peak: Float) -> String {
        peak > 0 ? String(format: "%.1f dBFS", 20 * log10(Double(peak))) : "silent"
    }

    static func elapsed(_ seconds: Double) -> String {
        let total = max(0, Int(seconds))
        return String(format: "%02d:%02d:%02d", total / 3600, total / 60 % 60, total % 60)
    }
}

/// One recording from start to exit code.
enum RecordingRun {
    private enum Event: Sendable {
        case signal(Int32)
        case interrupted
    }

    static func run(directoryArgument: String?) async throws(MeetrecError) -> Int32 {
        signal(SIGPIPE, SIG_IGN)
        let directory = try OutputLocation.prepareDirectory(directoryArgument)
        try await Permissions.ensureMicrophoneAccess(onPrompt: {
            Console.line("Requesting microphone permission. Please allow it in the dialog...")
        })
        let url = try OutputLocation.uniqueFileURL(in: directory, date: Date())
        let sink = try AssetWriterSink(url: url)

        let (events, continuation) = AsyncStream.makeStream(of: Event.self)
        var options = Recorder.Options()
        // Long enough to answer the system audio permission dialog on first use.
        options.startTimeout = .seconds(60)
        let recorder = Recorder(
            sink: sink,
            options: options,
            captureFactory: CoreAudioCaptureSession.open,
            onInterruption: { _ in continuation.yield(.interrupted) }
        )
        let signalCount = Atomic<Int>(0)
        let watcher = SignalWatcher { number in
            if signalCount.add(1, ordering: .relaxed).newValue > 1 {
                Console.line("Still finalizing the recording, please wait...")
            }
            continuation.yield(.signal(number))
        }
        defer { withExtendedLifetime(watcher) {} }

        let firstEvent = Task { await events.first { _ in true } }
        // A stop request while still starting (e.g. during a permission dialog) cancels the start.
        let earlyStop = Task {
            _ = await firstEvent.value
            if await recorder.state == .starting { _ = await recorder.stop() }
        }
        let slowStartHint = Task {
            try await Task.sleep(for: .seconds(2))
            Console.line("Waiting for audio... If macOS shows a permission dialog, please allow it.")
        }
        do {
            try await recorder.start()
            slowStartHint.cancel()
        } catch {
            slowStartHint.cancel()
            earlyStop.cancel()
            if signalCount.load(ordering: .relaxed) > 0 {
                Console.line("Cancelled before recording started. Nothing was saved.")
                return 130
            }
            throw error
        }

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

        let summary = try await recorder.stop().get()
        return report(summary, url: url)
    }

    private static func report(_ summary: Recorder.Summary, url: URL) -> Int32 {
        Console.line("Peak levels: system \(Console.decibels(summary.systemPeak)), microphone \(Console.decibels(summary.microphonePeak))")
        if summary.systemPeak == 0 {
            Console.line("Warning: system audio was completely silent. If something was playing, allow your terminal app in "
                + "System Settings > Privacy & Security > Screen & System Audio Recording (System Audio Recording Only).")
        }
        if summary.microphonePeak == 0 {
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
