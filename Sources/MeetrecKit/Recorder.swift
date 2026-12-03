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

/// Creates the output file. Called once, when audio is actually flowing.
public typealias SinkFactory = @Sendable () throws(MeetrecError) -> any AudioSink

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
        /// How long `start()` waits for the first audio (covers permission dialogs).
        public var startTimeout: Duration = .seconds(3)
        /// Silence from the device for this long means it stalled and is reopened.
        public var stallTimeout: Duration = .seconds(2)
        public var pumpInterval: Duration = .milliseconds(50)
        public var maxConsecutiveRestarts = 3
        /// How long to keep retrying when no device can be opened after a change. Unplugging
        /// a microphone is reported before macOS has picked the next default input.
        public var reopenTimeout: Duration = .seconds(5)
        public var reopenInterval: Duration = .milliseconds(250)
        public init() {}
    }

    // The recorder blocks briefly on Core Audio and the encoder, so it runs on its own
    // queue instead of Swift's cooperative thread pool.
    private let queue = DispatchSerialQueue(label: "meetrec.recorder")
    public nonisolated var unownedExecutor: UnownedSerialExecutor { queue.asUnownedSerialExecutor() }

    public private(set) var state: State = .idle

    private let captureFactory: CaptureFactory
    private let makeSink: SinkFactory
    private let options: Options
    private let onInterruption: @Sendable (MeetrecError) -> Void
    private let clock = SuspendingClock()

    private var sink: (any AudioSink)?
    private var session: (any CaptureSession)?
    /// Identifies the current session so that late notifications from an old one are ignored.
    private var generation = 0
    private var deviceChangedWhileStarting = false
    private var converter: RateConverter?
    private var readBuffer: AVAudioPCMBuffer?
    private var seenDroppedFrames = 0
    private var lastCallbacks = 0
    private var lastCallbackChange: SuspendingClock.Instant?
    private var consecutiveRestarts = 0
    /// Set while no session is open after a device change. `silentSince` is when audio last
    /// arrived (for padding); `deadline` is when to give up, counted from the first attempt.
    private var reopening: (silentSince: SuspendingClock.Instant, deadline: SuspendingClock.Instant, nextAttempt: SuspendingClock.Instant, reason: String)?

    private var framesWritten = 0
    private var paddedFrames = 0
    private var restarts = 0
    private var systemPeak: Float = 0
    private var microphonePeak: Float = 0
    private var interruption: MeetrecError?

    private var pumpTask: Task<Void, Never>?
    private var stopTask: Task<Result<Summary, MeetrecError>, Never>?

    public init(
        options: Options = Options(),
        captureFactory: @escaping CaptureFactory,
        makeSink: @escaping SinkFactory,
        onInterruption: @escaping @Sendable (MeetrecError) -> Void = { _ in }
    ) {
        self.options = options
        self.captureFactory = captureFactory
        self.makeSink = makeSink
        self.onInterruption = onInterruption
    }

    /// Seconds of audio written to the file so far.
    public var recordedSeconds: Double { Double(framesWritten) / AudioFormats.outputSampleRate }

    /// Opens the devices, waits until audio actually flows, then creates the output file.
    /// On failure everything opened so far is released and no file is left behind.
    /// Throws `.nothingRecorded` when `stop()` was requested before or during the start.
    ///
    /// - Parameter cancelRequested: Checked just before the file is created. Opening the
    ///   devices blocks this actor, so a stop request made meanwhile cannot reach `stop()`
    ///   in time; this lets the caller cancel the start anyway.
    public func start(cancelRequested: @Sendable () -> Bool = { false }) async throws(MeetrecError) {
        guard state == .idle else { throw .nothingRecorded }
        state = .starting
        do throws(MeetrecError) {
            try openSession()
            try await waitForAudio()
            // stop() ran while we were waiting and already released everything.
            guard state == .starting else { throw .nothingRecorded }
            guard !cancelRequested() else { throw .nothingRecorded }
            sink = try makeSink()
        } catch {
            if state == .starting {
                releaseSession()
                state = .failed
            }
            throw error
        }
        state = .recording
        pumpTask = Task { await self.pumpLoop() }
        if deviceChangedWhileStarting {
            restartSession(reason: "device change", silentSince: clock.now, stalled: false)
        }
    }

    /// Stops and finalizes the file. Safe to call any number of times, concurrently or not;
    /// every caller receives the same result.
    public func stop() async -> Result<Summary, MeetrecError> {
        if let stopTask { return await stopTask.value }
        let task = Task { await self.finalize() }
        stopTask = task
        return await task.value
    }

    // MARK: - Lifecycle

    private func finalize() async -> Result<Summary, MeetrecError> {
        let wasRecording = state == .recording
        state = .stopping
        let pump = pumpTask
        pumpTask = nil
        pump?.cancel()  // wakes it from its sleep; it exits on the state change
        await pump?.value

        guard wasRecording, let sink else {
            releaseSession()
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
        while state == .recording, interruption == nil {
            do {
                try drain()
                try checkForStall()
                reopenIfDue()
            } catch {
                interrupt(error)
            }
            try? await clock.sleep(for: options.pumpInterval)
        }
    }

    /// Records the failure and asks the owner to stop. Audio written so far is kept.
    private func interrupt(_ error: MeetrecError) {
        guard interruption == nil else { return }
        interruption = error
        reopening = nil
        // Release the devices now; the audio already captured is still drained by stop().
        session?.stop()
        onInterruption(error)
    }

    // MARK: - Capture sessions

    private func openSession() throws(MeetrecError) {
        generation += 1
        let generation = generation
        let session = try captureFactory { [weak self] in
            Task { await self?.handleDeviceChange(generation: generation) }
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

    /// The capture devices of session `generation` changed: reopen capture and keep
    /// writing the same file.
    private func handleDeviceChange(generation: Int) {
        guard generation == self.generation, session != nil else { return }
        switch state {
        case .starting: deviceChangedWhileStarting = true  // handled once recording
        case .recording: restartSession(reason: "device change", silentSince: clock.now, stalled: false)
        default: break
        }
    }

    /// Returns once audio arrives. If the devices change meanwhile (a microphone unplugged
    /// while a permission dialog is open), the session is reopened with the new ones.
    private func waitForAudio() async throws(MeetrecError) {
        let deadline = clock.now.advanced(by: options.startTimeout)
        var nextAttempt = clock.now
        var lastError = MeetrecError.captureDidNotStart
        while state == .starting {
            if deviceChangedWhileStarting {
                deviceChangedWhileStarting = false
                releaseSession()
            }
            if session == nil, clock.now >= nextAttempt {
                do {
                    try openSession()
                } catch {
                    lastError = error
                    nextAttempt = clock.now.advanced(by: options.reopenInterval)
                }
            }
            if let session, session.processor.callbacks > 0 { return }
            guard clock.now < deadline else { throw lastError }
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

    /// - Parameters:
    ///   - silentSince: When audio last arrived; the time from then until the new
    ///   session is open is filled with silence so the file stays aligned with real time.
    ///   - stalled: The restart is because audio stopped arriving. Only these count towards
    ///     the retry limit; a burst of device-change notifications must not end the recording.
    private func restartSession(reason: String, silentSince: SuspendingClock.Instant, stalled: Bool) {
        guard interruption == nil, reopening == nil else { return }
        if stalled {
            consecutiveRestarts += 1
            guard consecutiveRestarts <= options.maxConsecutiveRestarts else {
                interrupt(.deviceLost("audio stopped arriving after \(options.maxConsecutiveRestarts) attempts to reopen the devices"))
                return
            }
        }
        do {
            try closeSession()
            try flushConverter()
        } catch {
            interrupt(error)
            return
        }
        let now = clock.now
        reopening = (silentSince: silentSince, deadline: now.advanced(by: options.reopenTimeout), nextAttempt: now, reason: reason)
        reopenIfDue()
    }

    /// Tries to open a new session; keeps retrying on later pump ticks until `reopenTimeout`.
    private func reopenIfDue() {
        guard let reopening, interruption == nil, clock.now >= reopening.nextAttempt else { return }
        do {
            try openSession()
        } catch {
            if clock.now >= reopening.deadline {
                interrupt(.deviceLost("\(reopening.reason): \(error.message)"))
            } else {
                self.reopening?.nextAttempt = clock.now.advanced(by: options.reopenInterval)
            }
            return
        }
        self.reopening = nil
        restarts += 1
        let gap = reopening.silentSince.duration(to: clock.now)
        let gapFrames = Int(Double(gap.components.seconds) * AudioFormats.outputSampleRate
            + Double(gap.components.attoseconds) * 1e-18 * AudioFormats.outputSampleRate)
        do {
            // The previous converter was flushed, so this silence follows its audio exactly.
            try appendSilence(frames: gapFrames)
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
            restartSession(reason: "no audio for \(options.stallTimeout)", silentSince: last, stalled: true)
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
        // They go through the converter like the audio around them. (Their exact position
        // within the up-to-10 s backlog is not tracked; they are placed after it.)
        let dropped = processor.droppedFrames
        var missing = dropped - seenDroppedFrames
        seenDroppedFrames = dropped
        while missing > 0 {
            let count = min(missing, Int(readBuffer.frameCapacity))
            destination.update(repeating: 0, count: count * StereoRingBuffer.channels)
            readBuffer.frameLength = AVAudioFrameCount(count)
            for buffer in try converter.convert(readBuffer) { try append(buffer) }
            paddedFrames += Int((Double(count) * AudioFormats.outputSampleRate / processor.sampleRate).rounded())
            missing -= count
        }
    }

    private func flushConverter() throws(MeetrecError) {
        guard let converter else { return }
        self.converter = nil
        for buffer in try converter.finish() { try append(buffer) }
    }

    /// Appends silence at the output rate.
    private func appendSilence(frames: Int) throws(MeetrecError) {
        var remaining = frames
        let format = AudioFormats.stereo(sampleRate: AudioFormats.outputSampleRate)
        while remaining > 0 {
            let count = min(remaining, 4096)
            guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(count)) else {
                throw .writerFailed("cannot allocate silence buffer")
            }
            buffer.frameLength = AVAudioFrameCount(count)
            buffer.floatChannelData![0].update(repeating: 0, count: count * StereoRingBuffer.channels)
            try append(buffer)
            paddedFrames += count
            remaining -= count
        }
    }

    private func append(_ buffer: AVAudioPCMBuffer) throws(MeetrecError) {
        guard let sink else { return }
        try sink.append(buffer)
        framesWritten += Int(buffer.frameLength)
    }
}
