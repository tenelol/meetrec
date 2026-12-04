import Synchronization

/// Lock-free single-producer/single-consumer ring of interleaved Float32 frames.
///
/// The producer is the real-time audio thread, so `write` and `writeSilence` never
/// allocate, lock or block. Storage is fixed at init, so memory does not grow with
/// recording length.
public final class FrameRingBuffer: @unchecked Sendable {
    public let channels: Int
    public let capacityFrames: Int
    private let storage: UnsafeMutablePointer<Float>
    // Monotonic frame counters; 64-bit, so they cannot wrap in any realistic recording.
    private let written = Atomic<Int>(0)
    private let read = Atomic<Int>(0)

    public init(capacityFrames: Int, channels: Int = CaptureFrame.channels) {
        precondition(capacityFrames > 0 && channels > 0)
        self.capacityFrames = capacityFrames
        self.channels = channels
        storage = .allocate(capacity: capacityFrames * channels)
        storage.initialize(repeating: 0, count: capacityFrames * channels)
    }

    deinit {
        storage.deallocate()
    }

    public var availableFrames: Int {
        written.load(ordering: .acquiring) - read.load(ordering: .acquiring)
    }

    /// Producer side. Returns the number of frames stored; the rest did not fit.
    @discardableResult
    public func write(_ frames: UnsafePointer<Float>, count: Int) -> Int {
        copyIn(count: count) { destination, sourceOffset, length in
            destination.update(from: frames + sourceOffset * channels, count: length * channels)
        }
    }

    /// Producer side. Appends `count` frames of silence; returns how many fit.
    @discardableResult
    public func writeSilence(count: Int) -> Int {
        copyIn(count: count) { destination, _, length in
            destination.update(repeating: 0, count: length * channels)
        }
    }

    /// Consumer side. Copies up to `maxFrames` frames into `destination`; returns the count.
    public func read(into destination: UnsafeMutablePointer<Float>, maxFrames: Int) -> Int {
        let readIndex = read.load(ordering: .relaxed)
        let writeIndex = written.load(ordering: .acquiring)
        let count = min(maxFrames, writeIndex - readIndex)
        guard count > 0 else { return 0 }
        var copied = 0
        while copied < count {
            let position = (readIndex + copied) % capacityFrames
            let length = min(count - copied, capacityFrames - position)
            (destination + copied * channels)
                .update(from: storage + position * channels, count: length * channels)
            copied += length
        }
        read.store(readIndex + count, ordering: .releasing)
        return count
    }

    @inline(__always)
    private func copyIn(
        count: Int,
        _ body: (_ destination: UnsafeMutablePointer<Float>, _ sourceOffset: Int, _ length: Int) -> Void
    ) -> Int {
        let writeIndex = written.load(ordering: .relaxed)
        let readIndex = read.load(ordering: .acquiring)
        let accepted = min(count, capacityFrames - (writeIndex - readIndex))
        guard accepted > 0 else { return 0 }
        var copied = 0
        while copied < accepted {
            let position = (writeIndex + copied) % capacityFrames
            let length = min(accepted - copied, capacityFrames - position)
            body(storage + position * channels, copied, length)
            copied += length
        }
        written.store(writeIndex + accepted, ordering: .releasing)
        return accepted
    }
}
