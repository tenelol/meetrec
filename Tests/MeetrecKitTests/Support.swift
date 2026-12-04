@preconcurrency import AVFoundation
import CoreAudio
import Foundation
@testable import MeetrecKit

/// One input stream of an IO cycle: interleaved samples, or nil for a buffer without data
/// (Core Audio then reports a null pointer and zero bytes).
struct TestStream {
    var samples: [Float]?
    var channels: Int
}

/// Builds an input buffer list like the aggregate device delivers and runs one IO cycle.
func feed(_ processor: CaptureProcessor, streams: [TestStream], sampleTime: Double? = nil) {
    let list = AudioBufferList.allocate(maximumBuffers: streams.count)
    defer { list.unsafeMutablePointer.deallocate() }
    var storage: [UnsafeMutablePointer<Float>] = []
    defer { storage.forEach { $0.deallocate() } }
    for (index, stream) in streams.enumerated() {
        var pointer: UnsafeMutablePointer<Float>?
        if let samples = stream.samples {
            let memory = UnsafeMutablePointer<Float>.allocate(capacity: max(samples.count, 1))
            memory.update(from: samples, count: samples.count)
            storage.append(memory)
            pointer = memory
        }
        list[index] = AudioBuffer(mNumberChannels: UInt32(stream.channels), mDataByteSize: UInt32((stream.samples?.count ?? 0) * 4), mData: pointer)
    }
    processor.process(list.unsafePointer, sampleTime: sampleTime)
}

/// Microphone in buffer 0 and system audio in buffer 1, the layout of `makeProcessor`.
func feed(
    _ processor: CaptureProcessor,
    microphone: [Float]?, microphoneChannels: Int = 1,
    system: [Float]?, systemChannels: Int = 2,
    frames: Int,
    sampleTime: Double? = nil
) {
    precondition(microphone.map { $0.count == frames * microphoneChannels } ?? true)
    precondition(system.map { $0.count == frames * systemChannels } ?? true)
    feed(processor, streams: [.init(samples: microphone, channels: microphoneChannels), .init(samples: system, channels: systemChannels)], sampleTime: sampleTime)
}

/// Everything in the ring, all channels interleaved.
func readFrames(_ ring: FrameRingBuffer) -> [Float] {
    var output = [Float](repeating: 0, count: ring.availableFrames * ring.channels)
    let frames = output.withUnsafeMutableBufferPointer { ring.read(into: $0.baseAddress!, maxFrames: $0.count / ring.channels) }
    return Array(output.prefix(frames * ring.channels))
}

/// The stereo mix of everything in a capture ring (or all of a plain stereo ring).
func readAll(_ ring: FrameRingBuffer) -> [Float] {
    let frames = readFrames(ring)
    guard ring.channels == CaptureFrame.channels else { return frames }
    return stride(from: 0, to: frames.count, by: CaptureFrame.channels).flatMap { [frames[$0 + CaptureFrame.mixLeft], frames[$0 + CaptureFrame.mixRight]] }
}

/// One channel of interleaved capture frames.
func channel(_ index: Int, of frames: [Float]) -> [Float] {
    stride(from: index, to: frames.count, by: CaptureFrame.channels).map { frames[$0] }
}

func makeProcessor(sampleRate: Double = 48_000, bufferSeconds: Double = 10) -> CaptureProcessor {
    CaptureProcessor(sampleRate: sampleRate, layout: .init(microphoneBuffers: 0..<1, systemBuffer: 1), bufferSeconds: bufferSeconds)
}

func sine(frequency: Double, sampleRate: Double, frames: Int, amplitude: Float = 0.5, channels: Int = 2) -> [Float] {
    var samples = [Float](repeating: 0, count: frames * channels)
    for frame in 0..<frames {
        let value = amplitude * Float(sin(2 * .pi * frequency * Double(frame) / sampleRate))
        for channel in 0..<channels { samples[frame * channels + channel] = value }
    }
    return samples
}

/// Capture frames whose mix is the given interleaved stereo signal. The microphone channel
/// carries its left side and the system channel its right side, unless given.
func pcmBuffer(_ samples: [Float], sampleRate: Double, microphone: [Float]? = nil, system: [Float]? = nil) -> AVAudioPCMBuffer {
    let frames = samples.count / 2
    let buffer = AVAudioPCMBuffer(pcmFormat: AudioFormats.capture(sampleRate: sampleRate), frameCapacity: AVAudioFrameCount(max(frames, 1)))!
    buffer.frameLength = AVAudioFrameCount(frames)
    let data = buffer.floatChannelData![0]
    for frame in 0..<frames {
        data[4 * frame + CaptureFrame.mixLeft] = samples[2 * frame]
        data[4 * frame + CaptureFrame.mixRight] = samples[2 * frame + 1]
        data[4 * frame + CaptureFrame.microphone] = microphone?[frame] ?? samples[2 * frame]
        data[4 * frame + CaptureFrame.system] = system?[frame] ?? samples[2 * frame + 1]
    }
    return buffer
}

/// All channels of a capture buffer, interleaved.
func frames(of buffer: AVAudioPCMBuffer) -> [Float] {
    Array(UnsafeBufferPointer(start: buffer.floatChannelData![0], count: Int(buffer.frameLength) * Int(buffer.format.channelCount)))
}

/// The stereo mix of a capture buffer.
func samples(of buffer: AVAudioPCMBuffer) -> [Float] {
    let count = Int(buffer.frameLength)
    let data = UnsafeBufferPointer(start: buffer.floatChannelData![0], count: count * CaptureFrame.channels)
    var mix = [Float]()
    mix.reserveCapacity(count * 2)
    for frame in 0..<count {
        mix.append(data[frame * CaptureFrame.channels + CaptureFrame.mixLeft])
        mix.append(data[frame * CaptureFrame.channels + CaptureFrame.mixRight])
    }
    return mix
}

/// Dominant frequency of a mono signal by counting zero crossings.
func estimateFrequency(_ signal: [Float], sampleRate: Double) -> Double {
    var crossings = 0
    for index in 1..<signal.count where signal[index - 1] < 0 && signal[index] >= 0 { crossings += 1 }
    return Double(crossings) * sampleRate / Double(signal.count)
}

func makeTemporaryDirectory() throws -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("meetrec-tests-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url.resolvingSymlinksInPath()
}

final class FakeSession: CaptureSession, @unchecked Sendable {
    let processor: CaptureProcessor
    private let lock = NSLock()
    private var _stopCount = 0
    var stopCount: Int { lock.withLock { _stopCount } }

    init(sampleRate: Double = 48_000) {
        processor = makeProcessor(sampleRate: sampleRate)
    }

    func stop() { lock.withLock { _stopCount += 1 } }

    /// Delivers `frames` of constant-valued audio as one IO cycle.
    func deliver(frames: Int, microphone: Float = 0.1, system: Float = 0.2) {
        feed(processor, microphone: .init(repeating: microphone, count: frames), system: .init(repeating: system, count: frames * 2), frames: frames)
    }
}

final class FakeSink: AudioSink, @unchecked Sendable {
    private let lock = NSLock()
    private var _frames = 0
    private var _finishCount = 0
    private var _cancelCount = 0
    private var _samples: [Float] = []
    private var _keepSamples = true
    /// A long recording only needs the frames counted, not kept.
    func discardSamples() { lock.withLock { _keepSamples = false } }
    private var _failAppend: MeetrecError?
    private var _failFinish: MeetrecError?
    private var _created = 0
    private var _failCreate: MeetrecError?

    var frames: Int { lock.withLock { _frames } }
    var finishCount: Int { lock.withLock { _finishCount } }
    var cancelCount: Int { lock.withLock { _cancelCount } }
    var recorded: [Float] { lock.withLock { _samples } }
    func failAppend(with error: MeetrecError?) { lock.withLock { _failAppend = error } }
    func failFinish(with error: MeetrecError?) { lock.withLock { _failFinish = error } }
    func failCreate(with error: MeetrecError?) { lock.withLock { _failCreate = error } }
    /// How many times the recorder asked for the output file to be created.
    var created: Int { lock.withLock { _created } }

    var factory: SinkFactory {
        { [self] () throws(MeetrecError) in
            let failure = lock.withLock { () -> MeetrecError? in
                if _failCreate == nil { _created += 1 }
                return _failCreate
            }
            if let failure { throw failure }
            return self
        }
    }

    func append(_ buffer: AVAudioPCMBuffer) throws(MeetrecError) {
        let (failure, keep) = lock.withLock { (_failAppend, _keepSamples) }
        if let failure { throw failure }
        let new = keep ? samples(of: buffer) : []
        lock.withLock {
            _frames += Int(buffer.frameLength)
            if _keepSamples { _samples += new }
        }
    }

    func finish() async throws(MeetrecError) {
        let failure = lock.withLock { () -> MeetrecError? in
            _finishCount += 1
            return _failFinish
        }
        if let failure { throw failure }
    }

    func cancel() { lock.withLock { _cancelCount += 1 } }
}

/// Hands out prepared sessions (or errors) in order and remembers the device-change callback.
final class FakeCapture: @unchecked Sendable {
    private let lock = NSLock()
    private var queue: [Result<FakeSession, MeetrecError>]
    private var _opened: [FakeSession] = []
    private var callbacks: [@Sendable () -> Void] = []
    private var _attempts = 0

    init(_ results: [Result<FakeSession, MeetrecError>]) { queue = results }

    var opened: [FakeSession] { lock.withLock { _opened } }
    /// Number of times the recorder tried to open a session, including failures.
    var attempts: Int { lock.withLock { _attempts } }
    /// Fires the device-change notification of the latest opened session.
    func triggerDeviceChange() { lock.withLock { callbacks.last }?() }
    /// Fires the notification that belongs to the `index`-th opened session.
    func triggerDeviceChange(ofSession index: Int) { lock.withLock { callbacks[index] }() }

    var factory: CaptureFactory {
        { [self] onDeviceChange throws(MeetrecError) in
            let next: Result<FakeSession, MeetrecError> = lock.withLock {
                _attempts += 1
                return queue.isEmpty ? .failure(.noInputDevice) : queue.removeFirst()
            }
            let session = try next.get()
            lock.withLock {
                _opened.append(session)
                callbacks.append(onDeviceChange)
            }
            return session
        }
    }
}

// The timeout only matters when the condition never comes true; it is generous because the
// signal-processing tests can keep every core busy for seconds.
func eventually(timeout: Duration = .seconds(15), _ condition: @Sendable () async -> Bool) async -> Bool {
    let deadline = ContinuousClock.now.advanced(by: timeout)
    while ContinuousClock.now < deadline {
        if await condition() { return true }
        try? await Task.sleep(for: .milliseconds(5))
    }
    return await condition()
}
