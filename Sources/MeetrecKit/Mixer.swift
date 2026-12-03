import Foundation

/// Real-time safe mixing primitives. They only touch the pointers passed in.
public enum Mixer {
    /// Samples up to this magnitude pass through unchanged.
    public static let clipKnee: Float = 0.8

    /// Adds an interleaved source with any channel count into an interleaved stereo output.
    /// Mono goes to both sides; for more than two channels the first two are used as L/R.
    @inline(__always)
    public static func accumulate(
        _ source: UnsafePointer<Float>,
        channels: Int,
        frames: Int,
        gain: Float = 1,
        into output: UnsafeMutablePointer<Float>
    ) {
        guard channels > 0 else { return }
        if channels == 1 {
            for frame in 0..<frames {
                let sample = source[frame] * gain
                output[2 * frame] += sample
                output[2 * frame + 1] += sample
            }
        } else {
            for frame in 0..<frames {
                output[2 * frame] += source[frame * channels] * gain
                output[2 * frame + 1] += source[frame * channels + 1] * gain
            }
        }
    }

    /// Largest absolute sample among the channels `accumulate` uses (the first two).
    @inline(__always)
    public static func peak(_ source: UnsafePointer<Float>, channels: Int, frames: Int) -> Float {
        var result: Float = 0
        let used = min(channels, 2)
        for frame in 0..<frames {
            for channel in 0..<used { result = max(result, abs(source[frame * channels + channel])) }
        }
        return result
    }

    /// Soft clipper: identity up to `clipKnee`, then a tanh curve that approaches but never
    /// reaches 1.0. It stops the sum of two full-scale sources from wrapping or hard clipping.
    @inline(__always)
    public static func softClip(_ sample: Float) -> Float {
        let magnitude = abs(sample)
        // Written so that NaN (which fails every comparison) does not take the fast path.
        if magnitude <= clipKnee { return sample }
        // NaN/inf would otherwise poison the encoder; treat them as full scale.
        guard magnitude.isFinite else { return sample.isNaN ? 0 : (sample > 0 ? 0.999 : -0.999) }
        let headroom = 1 - clipKnee
        let shaped = clipKnee + headroom * tanh((magnitude - clipKnee) / headroom)
        return min(shaped, 0.999_999) * (sample < 0 ? -1 : 1)
    }

    @inline(__always)
    public static func softClip(_ buffer: UnsafeMutablePointer<Float>, count: Int) {
        for index in 0..<count { buffer[index] = softClip(buffer[index]) }
    }
}

/// Decides how many frames of silence to insert when the audio device's sample clock jumps.
public enum TimelineGap {
    /// Returns the number of missing frames between the expected and actual sample time.
    /// Backward jumps and jumps longer than `maxFrames` are treated as a clock reset
    /// (no padding), because padding hours of silence after e.g. a sleep would be wrong.
    public static func missingFrames(expected: Double?, actual: Double, maxFrames: Int) -> Int {
        guard let expected else { return 0 }
        let difference = (actual - expected).rounded()
        guard difference >= 1, difference <= Double(maxFrames) else { return 0 }
        return Int(difference)
    }
}
