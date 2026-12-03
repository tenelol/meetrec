import CoreAudio
import Synchronization

/// The work done on the real-time IO thread for each callback: mix microphone and
/// system audio into stereo, keep the timeline continuous, and hand frames to the ring.
///
/// Everything is preallocated, so `process` never allocates, locks or does I/O.
/// Statistics are exposed through atomics for the non-real-time side.
public final class CaptureProcessor: @unchecked Sendable {
    /// Positions of the two sources in the IO proc's input buffer list.
    public struct Layout: Sendable, Equatable {
        public var microphoneBuffer: Int
        public var systemBuffer: Int

        public init(microphoneBuffer: Int, systemBuffer: Int) {
            self.microphoneBuffer = microphoneBuffer
            self.systemBuffer = systemBuffer
        }
    }

    public let sampleRate: Double
    public let ring: StereoRingBuffer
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
        ring = StereoRingBuffer(capacityFrames: Int(sampleRate * bufferSeconds))
        maxGapFrames = Int(sampleRate * maxGapSeconds)
        scratch = .allocate(capacity: chunkFrames * StereoRingBuffer.channels)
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
        guard layout.microphoneBuffer < buffers.count, layout.systemBuffer < buffers.count else { return }
        let microphone = buffers[layout.microphoneBuffer]
        let system = buffers[layout.systemBuffer]
        let microphoneChannels = Int(microphone.mNumberChannels)
        let systemChannels = Int(system.mNumberChannels)
        guard microphoneChannels > 0, systemChannels > 0 else { return }

        let microphoneFrames = Int(microphone.mDataByteSize) / (MemoryLayout<Float>.size * microphoneChannels)
        let systemFrames = Int(system.mDataByteSize) / (MemoryLayout<Float>.size * systemChannels)
        let frames = min(microphoneFrames, systemFrames)

        if let sampleTime {
            let missing = TimelineGap.missingFrames(expected: expectedSampleTime, actual: sampleTime, maxFrames: maxGapFrames)
            if missing > 0 {
                let stored = ring.writeSilence(count: missing)
                paddedFrameCount.add(missing, ordering: .relaxed)
                if stored < missing { droppedFrameCount.add(missing - stored, ordering: .releasing) }
            }
            expectedSampleTime = sampleTime + Double(frames)
        }
        callbackCount.add(1, ordering: .relaxed)

        // A buffer can be nil when a sub-device dropped out; treat it as silence.
        let microphoneData = microphone.mData?.assumingMemoryBound(to: Float.self)
        let systemData = system.mData?.assumingMemoryBound(to: Float.self)

        var offset = 0
        while offset < frames {
            let count = min(chunkFrames, frames - offset)
            scratch.update(repeating: 0, count: count * StereoRingBuffer.channels)
            if let systemData {
                let source = systemData + offset * systemChannels
                updatePeak(systemPeakBits, Mixer.peak(source, count: count * systemChannels))
                Mixer.accumulate(source, channels: systemChannels, frames: count, into: scratch)
            }
            if let microphoneData {
                let source = microphoneData + offset * microphoneChannels
                updatePeak(microphonePeakBits, Mixer.peak(source, count: count * microphoneChannels))
                Mixer.accumulate(source, channels: microphoneChannels, frames: count, into: scratch)
            }
            Mixer.softClip(scratch, count: count * StereoRingBuffer.channels)
            let stored = ring.write(scratch, count: count)
            if stored < count { droppedFrameCount.add(count - stored, ordering: .releasing) }
            offset += count
        }
    }

    @inline(__always)
    private func updatePeak(_ bits: borrowing Atomic<UInt32>, _ value: Float) {
        // Single producer, so a plain load/store pair cannot lose an update.
        if value > Float(bitPattern: bits.load(ordering: .relaxed)) {
            bits.store(value.bitPattern, ordering: .relaxed)
        }
    }
}
