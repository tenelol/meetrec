@preconcurrency import AVFoundation

/// A running capture: hardware (or a test double) feeding a `CaptureProcessor`.
public protocol CaptureSession: AnyObject, Sendable {
    var processor: CaptureProcessor { get }
    /// Stops the device and releases every Core Audio object. Must be idempotent.
    func stop()
}

/// Opens a capture session. `onDeviceChange` is called (from any thread) when the
/// session's devices change and the recorder should reopen it.
public typealias CaptureFactory = @Sendable (_ onDeviceChange: @escaping @Sendable () -> Void) throws(MeetrecError) -> any CaptureSession

/// Owns the recording lifecycle: starting capture, moving audio from the real-time ring to
/// the file, reopening capture after device changes, and finalizing exactly once.
public actor Recorder {
    public enum State: Sendable, Equatable {
        case idle, starting, recording, stopping, finished, failed
    }

    public struct Summary: Sendable, Equatable {
        public var duration: Double
        /// Silence inserted for audio that could not be captured (dropouts, device switches).
        public var paddedSeconds: Double
        public var deviceRestarts: Int
        public var systemPeak: Float
        public var microphonePeak: Float
        /// Set when recording ended on its own; the audio up to that point is still saved.
        public var interruption: MeetrecError?
    }

    public struct Options: Sendable {
        public var startTimeout: Duration = .seconds(3)
        public var stallTimeout: Duration = .seconds(2)
        public var pumpInterval: Duration = .milliseconds(50)
        public var maxConsecutiveRestarts = 3
        public init() {}
    }

    public private(set) var state: State = .idle

    private let captureFactory: CaptureFactory
    private let sink: any AudioSink
    private let options: Options
    private let onInterruption: @Sendable (MeetrecError) -> Void
    private let clock = SuspendingClock()

    private var session: (any CaptureSession)?
    private var converter: RateConverter?
    private var readBuffer: AVAudioPCMBuffer?
    private var seenDroppedFrames = 0
    private var lastCallbacks = 0
    private var lastCallbackChange: SuspendingClock.Instant?
    private var consecutiveRestarts = 0

    private var framesWritten = 0
    private var paddedFrames = 0
    private var restarts = 0
    private var systemPeak: Float = 0
    private var microphonePeak: Float = 0
    private var interruption: MeetrecError?

    private var pumpTask: Task<Void, Never>?
    private var stopTask: Task<Result<Summary, MeetrecError>, Never>?

    public init(
        sink: any AudioSink,
        options: Options = Options(),
        captureFactory: @escaping CaptureFactory,
        onInterruption: @escaping @Sendable (MeetrecError) -> Void = { _ in }
    ) {
        self.sink = sink
        self.options = options
        self.captureFactory = captureFactory
        self.onInterruption = onInterruption
    }

    /// Seconds of audio written to the file so far.
    public var recordedSeconds: Double { Double(framesWritten) / AudioFormats.outputSampleRate }

    /// Opens the devices and waits until audio actually flows. On failure everything
    /// opened so far is released and the output file is removed.
    public func start() async throws(MeetrecError) {
        guard state == .idle else { return }
        state = .starting
        do {
            try openSession()
            try await waitForAudio()
        } catch {
            releaseSession()
            sink.cancel()
            state = .failed
            throw error
        }
        // stop() ran while we were waiting and already released everything.
        guard state == .starting else { throw .nothingRecorded }
        state = .recording
        pumpTask = Task { await self.pumpLoop() }
    }

    /// Stops and finalizes the file. Safe to call any number of times, concurrently or not;
    /// every caller receives the same result.
    public func stop() async -> Result<Summary, MeetrecError> {
        if let stopTask { return await stopTask.value }
        let task = Task { await self.finalize() }
        stopTask = task
        return await task.value
    }

    /// Called when the capture devices change; reopens capture and keeps writing the same file.
    public func handleDeviceChange() {
        guard state == .recording else { return }
        restartSession(reason: "device change", silentSince: clock.now)
    }

    // MARK: - Lifecycle

    private func finalize() async -> Result<Summary, MeetrecError> {
        let wasRecording = state == .recording
        state = .stopping
        let pump = pumpTask
        pumpTask = nil
        pump?.cancel()  // wakes it from its sleep; it exits on the state change
        await pump?.value

        guard wasRecording else {
            releaseSession()
            sink.cancel()
            state = .finished
            return .failure(.nothingRecorded)
        }

        do {
            try closeSession()
            try flushConverter()
        } catch {
            interruption = interruption ?? error
        }

        guard framesWritten > 0 else {
            sink.cancel()
            state = .failed
            return .failure(interruption ?? .nothingRecorded)
        }
        do {
            try await sink.finish()
        } catch {
            state = .failed
            return .failure(error)
        }
        state = .finished
        return .success(Summary(
            duration: recordedSeconds,
            paddedSeconds: Double(paddedFrames) / AudioFormats.outputSampleRate,
            deviceRestarts: restarts,
            systemPeak: systemPeak,
            microphonePeak: microphonePeak,
            interruption: interruption
        ))
    }

    private func pumpLoop() async {
        while state == .recording {
            do {
                try drain()
                try checkForStall()
            } catch {
                interrupt(error)
                return
            }
            try? await clock.sleep(for: options.pumpInterval)
        }
    }

    /// Records the failure and asks the owner to stop. Audio written so far is kept.
    private func interrupt(_ error: MeetrecError) {
        guard interruption == nil else { return }
        interruption = error
        // Release the devices now; the audio already captured is still drained by stop().
        session?.stop()
        onInterruption(error)
    }

    // MARK: - Capture sessions

    private func openSession() throws(MeetrecError) {
        let session = try captureFactory { [weak self] in
            Task { await self?.handleDeviceChange() }
        }
        let rate = session.processor.sampleRate
        do {
            converter = try RateConverter(inputSampleRate: rate)
        } catch {
            session.stop()
            throw error
        }
        readBuffer = AVAudioPCMBuffer(pcmFormat: AudioFormats.stereo(sampleRate: rate), frameCapacity: 4096)
        self.session = session
        seenDroppedFrames = 0
        lastCallbacks = 0
        lastCallbackChange = clock.now
    }

    private func waitForAudio() async throws(MeetrecError) {
        let deadline = clock.now.advanced(by: options.startTimeout)
        while session?.processor.callbacks == 0 {
            guard clock.now < deadline else { throw .captureDidNotStart }
            try? await clock.sleep(for: .milliseconds(10))
        }
    }

    /// Stops the device without saving anything further (start failure, stop before start).
    private func releaseSession() {
        session?.stop()
        session = nil
    }

    /// Stops the device, moves its remaining audio into the file and keeps its statistics.
    /// The device is released even when writing fails.
    private func closeSession() throws(MeetrecError) {
        guard let session else { return }
        session.stop()
        defer { self.session = nil }
        let processor = session.processor
        systemPeak = max(systemPeak, processor.systemPeak)
        microphonePeak = max(microphonePeak, processor.microphonePeak)
        paddedFrames += Int((Double(processor.paddedFrames) * AudioFormats.outputSampleRate / processor.sampleRate).rounded())
        try drain()
    }

    /// - Parameter silentSince: When audio last arrived; the time from then until the new
    ///   session is open is filled with silence so the file stays aligned with real time.
    private func restartSession(reason: String, silentSince: SuspendingClock.Instant) {
        guard interruption == nil else { return }
        consecutiveRestarts += 1
        guard consecutiveRestarts <= options.maxConsecutiveRestarts else {
            interrupt(.deviceLost("audio stopped arriving after \(options.maxConsecutiveRestarts) attempts to reopen the devices"))
            return
        }
        do {
            try closeSession()
            try flushConverter()
        } catch {
            interrupt(error)
            return
        }
        do {
            try openSession()
        } catch {
            interrupt(.deviceLost("\(reason): \(error.message)"))
            return
        }
        restarts += 1
        // Keep the file's timeline aligned with wall time across the switch.
        let gap = silentSince.duration(to: clock.now)
        let gapFrames = Int(Double(gap.components.seconds) * AudioFormats.outputSampleRate
            + Double(gap.components.attoseconds) * 1e-18 * AudioFormats.outputSampleRate)
        do {
            try writeSilence(frames: gapFrames)
        } catch {
            interrupt(error)
        }
    }

    private func checkForStall() throws(MeetrecError) {
        guard let session else { return }
        let callbacks = session.processor.callbacks
        if callbacks != lastCallbacks {
            lastCallbacks = callbacks
            lastCallbackChange = clock.now
            consecutiveRestarts = 0
            return
        }
        if let last = lastCallbackChange, last.duration(to: clock.now) > options.stallTimeout {
            restartSession(reason: "no audio for \(options.stallTimeout)", silentSince: last)
        }
    }

    // MARK: - Moving audio

    /// Moves everything currently in the ring into the file.
    private func drain() throws(MeetrecError) {
        guard let session, let converter, let readBuffer else { return }
        let processor = session.processor
        let destination = readBuffer.floatChannelData![0]
        while true {
            let frames = processor.ring.read(into: destination, maxFrames: Int(readBuffer.frameCapacity))
            guard frames > 0 else { break }
            readBuffer.frameLength = AVAudioFrameCount(frames)
            for buffer in try converter.convert(readBuffer) { try append(buffer) }
        }
        // Frames the ring could not hold are replaced by silence so the timeline stays intact.
        let dropped = processor.droppedFrames
        if dropped > seenDroppedFrames {
            let missing = Double(dropped - seenDroppedFrames) * AudioFormats.outputSampleRate / processor.sampleRate
            seenDroppedFrames = dropped
            try writeSilence(frames: Int(missing.rounded()))
        }
    }

    private func flushConverter() throws(MeetrecError) {
        guard let converter else { return }
        self.converter = nil
        for buffer in try converter.finish() { try append(buffer) }
    }

    private func writeSilence(frames: Int) throws(MeetrecError) {
        var remaining = frames
        let format = AudioFormats.stereo(sampleRate: AudioFormats.outputSampleRate)
        while remaining > 0 {
            let count = min(remaining, 4096)
            guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(count)) else {
                throw .writerFailed("cannot allocate silence buffer")
            }
            buffer.frameLength = AVAudioFrameCount(count)
            buffer.floatChannelData![0].update(repeating: 0, count: count * 2)
            try append(buffer)
            remaining -= count
        }
        paddedFrames += frames
    }

    private func append(_ buffer: AVAudioPCMBuffer) throws(MeetrecError) {
        try sink.append(buffer)
        framesWritten += Int(buffer.frameLength)
    }
}

