import CoreAudio
import Synchronization

/// The work done on the real-time IO thread for each callback: mix microphone and
/// system audio into stereo, keep each of them separately as well (see `CaptureFrame`),
/// keep the timeline continuous, and hand frames to the ring.
///
/// Everything is preallocated, so `process` never allocates, locks or does I/O.
/// Statistics are exposed through atomics for the non-real-time side.
public final class CaptureProcessor: @unchecked Sendable {
    /// Positions of the sources in the IO proc's input buffer list. A microphone device
    /// can expose several streams; all of them are mixed.
    public struct Layout: Sendable, Equatable {
        public var microphoneBuffers: Range<Int>
        public var systemBuffer: Int

        public init(microphoneBuffers: Range<Int>, systemBuffer: Int) {
            self.microphoneBuffers = microphoneBuffers
            self.systemBuffer = systemBuffer
        }
    }

    public let sampleRate: Double
    public let ring: FrameRingBuffer
    let layout: Layout
    let maxGapFrames: Int

    private let chunkFrames = 4096
    private let scratch: UnsafeMutablePointer<Float>
    // Only touched by the producer thread.
    private var expectedSampleTime: Double?

    private let callbackCount = Atomic<Int>(0)
    private let droppedFrameCount = Atomic<Int>(0)
    private let paddedFrameCount = Atomic<Int>(0)
    private let systemPeakBits = Atomic<UInt32>(0)
    private let microphonePeakBits = Atomic<UInt32>(0)

    /// - Parameters:
    ///   - bufferSeconds: How far the writer may fall behind before frames are dropped.
    ///   - maxGapSeconds: Longest sample-clock jump that is filled with silence.
    public init(sampleRate: Double, layout: Layout, bufferSeconds: Double = 10, maxGapSeconds: Double = 2) {
        self.sampleRate = sampleRate
        self.layout = layout
        ring = FrameRingBuffer(capacityFrames: Int(sampleRate * bufferSeconds))
        maxGapFrames = Int(sampleRate * maxGapSeconds)
        scratch = .allocate(capacity: chunkFrames * CaptureFrame.channels)
    }

    deinit {
        scratch.deallocate()
    }

    public var callbacks: Int { callbackCount.load(ordering: .relaxed) }
    /// Frames lost because the ring was full. The writer replaces them with silence.
    public var droppedFrames: Int { droppedFrameCount.load(ordering: .acquiring) }
    /// Frames of silence inserted for gaps in the device's sample clock.
    public var paddedFrames: Int { paddedFrameCount.load(ordering: .relaxed) }
    public var systemPeak: Float { Float(bitPattern: systemPeakBits.load(ordering: .relaxed)) }
    public var microphonePeak: Float { Float(bitPattern: microphonePeakBits.load(ordering: .relaxed)) }

    /// Real-time entry point. `sampleTime` is the input timestamp's sample time, if valid.
    public func process(_ input: UnsafePointer<AudioBufferList>, sampleTime: Double?) {
        let buffers = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input))
        guard layout.systemBuffer < buffers.count, layout.microphoneBuffers.upperBound <= buffers.count else { return }

        // A buffer without data (a sub-device dropped out) counts as silence and must not
        // shorten the cycle, so the frame count comes from the buffers that carry data.
        var frames = Self.frameCount(buffers[layout.systemBuffer])
        for index in layout.microphoneBuffers { frames = min(frames, Self.frameCount(buffers[index])) }
        // Nothing to record in this cycle; it must not count as audio having arrived.
        guard frames != Int.max, frames > 0 else { return }

        if let sampleTime {
            let missing = TimelineGap.missingFrames(expected: expectedSampleTime, actual: sampleTime, maxFrames: maxGapFrames)
            if missing > 0 {
                // What does not fit is counted as dropped; the writer pads that part.
                let stored = ring.writeSilence(count: missing)
                paddedFrameCount.add(stored, ordering: .relaxed)
                if stored < missing { droppedFrameCount.add(missing - stored, ordering: .releasing) }
            }
            expectedSampleTime = sampleTime + Double(frames)
        } else if let expected = expectedSampleTime {
            // No valid timestamp for this cycle: assume it was contiguous.
            expectedSampleTime = expected + Double(frames)
        }
        callbackCount.add(1, ordering: .relaxed)

        var offset = 0
        while offset < frames {
            let count = min(chunkFrames, frames - offset)
            scratch.update(repeating: 0, count: count * CaptureFrame.channels)
            mix(buffers[layout.systemBuffer], offset: offset, frames: count, peak: systemPeakBits, channel: CaptureFrame.system)
            for index in layout.microphoneBuffers {
                mix(buffers[index], offset: offset, frames: count, peak: microphonePeakBits, channel: CaptureFrame.microphone)
            }
            // The separate sources go through the same limiter: several microphone streams
            // can add up beyond full scale just like the mix.
            Mixer.softClip(scratch, count: count * CaptureFrame.channels)
            let stored = ring.write(scratch, count: count)
            if stored < count { droppedFrameCount.add(count - stored, ordering: .releasing) }
            offset += count
        }
    }

    /// Frames in a buffer, or `Int.max` when it carries no data.
    @inline(__always)
    private static func frameCount(_ buffer: AudioBuffer) -> Int {
        let channels = Int(buffer.mNumberChannels)
        let frames = Int(buffer.mDataByteSize) / (MemoryLayout<Float>.size * max(channels, 1))
        guard buffer.mData != nil, channels > 0, frames > 0 else { return .max }
        return frames
    }

    @inline(__always)
    private func mix(_ buffer: AudioBuffer, offset: Int, frames: Int, peak: borrowing Atomic<UInt32>, channel: Int) {
        let channels = Int(buffer.mNumberChannels)
        guard Self.frameCount(buffer) != .max, let data = buffer.mData?.assumingMemoryBound(to: Float.self) else { return }
        let source = data + offset * channels
        updatePeak(peak, Mixer.peak(source, channels: channels, frames: frames))
        Mixer.accumulate(source, channels: channels, frames: frames, intoFrames: scratch, sourceChannel: channel)
    }

    @inline(__always)
    private func updatePeak(_ bits: borrowing Atomic<UInt32>, _ value: Float) {
        // Single producer, so a plain load/store pair cannot lose an update.
        if value > Float(bitPattern: bits.load(ordering: .relaxed)) {
            bits.store(value.bitPattern, ordering: .relaxed)
        }
    }
}
