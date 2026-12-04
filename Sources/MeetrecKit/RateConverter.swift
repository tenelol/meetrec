@preconcurrency import AVFoundation

/// Formats shared by the capture side and the file writer: interleaved Float32.
public enum AudioFormats {
    /// Sample rate of every recording file, whatever the device runs at.
    public static let outputSampleRate: Double = 48_000

    /// `CaptureFrame` frames: what travels from the IO thread to the file writer.
    public static func capture(sampleRate: Double) -> AVAudioFormat {
        // More than two channels need a layout; these are not loudspeaker positions.
        let layout = AVAudioChannelLayout(layoutTag: kAudioChannelLayoutTag_DiscreteInOrder | UInt32(CaptureFrame.channels))!
        return AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate, interleaved: true, channelLayout: layout)
    }

    public static func mono(sampleRate: Double) -> AVAudioFormat {
        AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate, channels: 1, interleaved: true)!
    }

    public static func stereo(sampleRate: Double) -> AVAudioFormat {
        AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate, channels: 2, interleaved: true)!
    }
}

/// Streams capture frames from the capture sample rate to the output rate.
/// Passes buffers through untouched when the rates already match. Not real-time:
/// used on the writer side only.
public final class RateConverter {
    public let inputFormat: AVAudioFormat
    public let outputFormat: AVAudioFormat
    private let converter: AVAudioConverter?
    private var finished = false

    public init(inputSampleRate: Double, outputSampleRate: Double = AudioFormats.outputSampleRate) throws(MeetrecError) {
        inputFormat = AudioFormats.capture(sampleRate: inputSampleRate)
        outputFormat = AudioFormats.capture(sampleRate: outputSampleRate)
        if inputSampleRate == outputSampleRate {
            converter = nil
        } else {
            guard let converter = AVAudioConverter(from: inputFormat, to: outputFormat) else {
                throw .unsupportedStreamFormat("cannot convert \(inputSampleRate) Hz to \(outputSampleRate) Hz")
            }
            converter.sampleRateConverterQuality = AVAudioQuality.high.rawValue
            self.converter = converter
        }
    }

    /// Converts one chunk. May return fewer (or more) frames than an exact ratio while the
    /// converter's filter fills; the remainder comes out of later calls or `finish()`.
    public func convert(_ buffer: AVAudioPCMBuffer) throws(MeetrecError) -> [AVAudioPCMBuffer] {
        guard let converter else { return [buffer] }
        precondition(!finished, "convert after finish")
        // The converter calls the input block synchronously inside convert(to:...).
        nonisolated(unsafe) var pending: AVAudioPCMBuffer? = buffer
        return try drain(converter) { _, status in
            if let next = pending {
                pending = nil
                status.pointee = .haveData
                return next
            }
            status.pointee = .noDataNow
            return nil
        }
    }

    /// Flushes the converter's remaining frames at the end of a stream.
    public func finish() throws(MeetrecError) -> [AVAudioPCMBuffer] {
        guard let converter, !finished else { return [] }
        finished = true
        return try drain(converter) { _, status in
            status.pointee = .endOfStream
            return nil
        }
    }

    private func drain(_ converter: AVAudioConverter, _ input: @escaping AVAudioConverterInputBlock) throws(MeetrecError) -> [AVAudioPCMBuffer] {
        var output: [AVAudioPCMBuffer] = []
        while true {
            let capacity = AVAudioFrameCount(4096)
            guard let buffer = AVAudioPCMBuffer(pcmFormat: outputFormat, frameCapacity: capacity) else {
                throw .writerFailed("cannot allocate conversion buffer")
            }
            var error: NSError?
            let status = converter.convert(to: buffer, error: &error, withInputFrom: input)
            if buffer.frameLength > 0 { output.append(buffer) }
            switch status {
            case .haveData:
                // "More to come" without having produced anything would never end.
                if buffer.frameLength == 0 { return output }
                continue
            case .inputRanDry, .endOfStream:
                return output
            case .error:
                throw .writerFailed("sample rate conversion failed: \(error?.localizedDescription ?? "unknown error")")
            @unknown default:
                return output
            }
        }
    }
}
