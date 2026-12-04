@preconcurrency import AVFoundation

/// Reads an audio file chunk by chunk and hands it out as mono PCM in the format the
/// recognition engine wants. Only one chunk is in memory at a time, so the length of the
/// file does not matter.
///
/// Channels are averaged here instead of leaving it to a converter: the Speech framework's
/// own file input uses the first channel only, which loses speech that sits in another one.
public final class SpeechAudioReader {
    /// Length of the audio in seconds, as the file reports it.
    public let duration: Double
    /// Seconds of audio handed out so far.
    public private(set) var position: Double = 0

    /// One flag per 100 ms of audio read so far: true when any sample in it was not zero.
    private var audible: [Bool] = []
    private let sampleRate: Int
    private let length: AVAudioFramePosition
    private var framesRead = 0

    private let file: AVAudioFile
    private let monoFormat: AVAudioFormat
    private let outputFormat: AVAudioFormat
    private let converter: AVAudioConverter
    private let readBuffer: AVAudioPCMBuffer
    private var pending: [AVAudioPCMBuffer] = []
    private var reachedEnd = false

    private static let chunkFrames: AVAudioFrameCount = 32_768

    /// Throws when the file is not audio macOS can decode, or holds no audio.
    public static func checkReadable(_ url: URL) throws(MeetrecError) {
        _ = try open(url)
    }

    private static func open(_ url: URL) throws(MeetrecError) -> AVAudioFile {
        let file: AVAudioFile
        do {
            // Float32, deinterleaved, at the file's own rate and channel count.
            file = try AVAudioFile(forReading: url, commonFormat: .pcmFormatFloat32, interleaved: false)
        } catch {
            throw .unreadableAudio(url.path, reason: error.localizedDescription)
        }
        guard file.length > 0, file.processingFormat.sampleRate > 0, file.processingFormat.channelCount > 0 else {
            throw .unreadableAudio(url.path, reason: "the file contains no audio")
        }
        return file
    }

    public init(url: URL, outputFormat: AVAudioFormat) throws(MeetrecError) {
        guard outputFormat.channelCount == 1 else {
            throw .unreadableAudio(url.path, reason: "speech recognition asked for an unsupported audio format: \(outputFormat)")
        }
        file = try Self.open(url)
        let source = file.processingFormat
        // Asked once: computing it can be expensive for compressed files.
        length = file.length
        guard
            let monoFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: source.sampleRate, channels: 1, interleaved: false),
            let converter = AVAudioConverter(from: monoFormat, to: outputFormat),
            let readBuffer = AVAudioPCMBuffer(pcmFormat: source, frameCapacity: Self.chunkFrames)
        else {
            throw .unreadableAudio(url.path, reason: "cannot convert \(source) for speech recognition")
        }
        self.monoFormat = monoFormat
        self.outputFormat = outputFormat
        self.converter = converter
        self.readBuffer = readBuffer
        duration = Double(length) / source.sampleRate
        sampleRate = max(1, Int(source.sampleRate.rounded()))
    }

    /// True when every sample between the two times (seconds) was zero, judged on the part
    /// of that range that has been read. One window of margin on each side covers the few
    /// milliseconds the rate converter shifts the engine's clock, so real sound is never
    /// classed as silence. A range that is not finite, lies before the start, or lies
    /// entirely in audio not read yet is not silence.
    public func isDigitalSilence(from start: Double, to end: Double) -> Bool {
        guard !audible.isEmpty, start.isFinite, end.isFinite, start <= end else { return false }
        // Clamped as Double: converting an out-of-range value to Int would trap.
        let lower = max(0, (start * 10).rounded(.down) - 1)
        let upper = min(Double(audible.count - 1), (end * 10).rounded(.down) + 1)
        guard lower <= upper else { return false }
        return !audible[Int(lower)...Int(upper)].contains(true)
    }

    /// The next chunk, or nil after the last one.
    public func next() throws(MeetrecError) -> AVAudioPCMBuffer? {
        while pending.isEmpty && !reachedEnd {
            if let mono = try readMono() {
                pending = try convert(mono)
            } else {
                reachedEnd = true
                pending = try convert(nil)
            }
        }
        guard !pending.isEmpty else { return nil }
        let buffer = pending.removeFirst()
        position += Double(buffer.frameLength) / outputFormat.sampleRate
        return buffer
    }

    private func readMono() throws(MeetrecError) -> AVAudioPCMBuffer? {
        guard file.framePosition < length else { return nil }
        do {
            try file.read(into: readBuffer, frameCount: Self.chunkFrames)
        } catch {
            throw .unreadableAudio(file.url.path, reason: error.localizedDescription)
        }
        let frames = Int(readBuffer.frameLength)
        // Some compressed files report a length slightly longer than what decodes.
        guard frames > 0, let channels = readBuffer.floatChannelData else { return nil }
        guard let mono = AVAudioPCMBuffer(pcmFormat: monoFormat, frameCapacity: readBuffer.frameLength), let output = mono.floatChannelData?[0] else {
            throw .unreadableAudio(file.url.path, reason: "cannot allocate audio buffer")
        }
        let channelCount = Int(readBuffer.format.channelCount)
        let scale = 1 / Float(channelCount)
        for frame in 0..<frames {
            var sum: Float = 0
            for channel in 0..<channelCount { sum += channels[channel][frame] }
            output[frame] = sum * scale
            // By time, not by a fixed frame count: 11,025 Hz has no whole number of frames per 100 ms.
            let window = (framesRead + frame) * 10 / sampleRate
            while audible.count <= window { audible.append(false) }
            if output[frame] != 0 { audible[window] = true }
        }
        framesRead += frames
        mono.frameLength = readBuffer.frameLength
        return mono
    }

    /// Converts one chunk to the engine format; nil flushes what the converter still holds.
    private func convert(_ input: AVAudioPCMBuffer?) throws(MeetrecError) -> [AVAudioPCMBuffer] {
        // The converter calls the input block synchronously inside convert(to:...).
        nonisolated(unsafe) var next = input
        let atEnd = input == nil
        var output: [AVAudioPCMBuffer] = []
        while true {
            guard let buffer = AVAudioPCMBuffer(pcmFormat: outputFormat, frameCapacity: Self.chunkFrames) else {
                throw .unreadableAudio(file.url.path, reason: "cannot allocate audio buffer")
            }
            var error: NSError?
            let status = converter.convert(to: buffer, error: &error) { _, inputStatus in
                if let chunk = next {
                    next = nil
                    inputStatus.pointee = .haveData
                    return chunk
                }
                inputStatus.pointee = atEnd ? .endOfStream : .noDataNow
                return nil
            }
            if buffer.frameLength > 0 { output.append(buffer) }
            switch status {
            case .haveData:
                // "More to come" without any frames would never end.
                if buffer.frameLength == 0 { return output }
                continue
            case .inputRanDry, .endOfStream:
                return output
            case .error:
                throw .unreadableAudio(file.url.path, reason: "audio conversion failed: \(error?.localizedDescription ?? "unknown error")")
            @unknown default:
                return output
            }
        }
    }
}
