@preconcurrency import AVFoundation

/// Mono Float32 audio, handed out chunk by chunk.
protocol MonoAudioSource: AnyObject {
    var path: String { get }
    var sampleRate: Double { get }
    /// Length of the audio in seconds, as the file reports it.
    var duration: Double { get }
    /// The next chunk (deinterleaved Float32, one channel), or nil after the last one.
    func read() throws(MeetrecError) -> AVAudioPCMBuffer?
}

/// Which audio of a file to recognise.
public enum AudioPart: Sendable, Equatable {
    /// The file as any player would play it. All channels are averaged.
    case whole
    /// One side of a recording that carries its sources as separate tracks (see `RecordingTrack`).
    case microphone, system
}

/// Hands audio to the recognition engine as mono PCM in the format it wants, chunk by chunk.
/// Only one chunk is in memory at a time, so the length of the file does not matter.
public final class SpeechAudioReader {
    /// Length of the audio in seconds, as the file reports it.
    public let duration: Double
    /// Seconds of audio handed out so far.
    public private(set) var position: Double = 0

    /// One flag per 100 ms of audio read so far: true when any sample in it was not zero.
    private var audible: [Bool] = []
    private let sampleRate: Int
    private var framesRead = 0

    private let source: any MonoAudioSource
    private let outputFormat: AVAudioFormat
    private let converter: AVAudioConverter
    private var pending: [AVAudioPCMBuffer] = []
    private var reachedEnd = false

    private static let chunkFrames: AVAudioFrameCount = 32_768

    /// Throws when the file is not audio macOS can decode, or holds no audio.
    public static func checkReadable(_ url: URL) throws(MeetrecError) {
        _ = try FileAudioSource(url: url)
    }

    /// The whole file, all channels averaged.
    public convenience init(url: URL, outputFormat: AVAudioFormat) throws(MeetrecError) {
        try self.init(source: FileAudioSource(url: url), outputFormat: outputFormat)
    }

    init(source: any MonoAudioSource, outputFormat: AVAudioFormat) throws(MeetrecError) {
        guard outputFormat.channelCount == 1 else {
            throw .unreadableAudio(source.path, reason: "speech recognition asked for an unsupported audio format: \(outputFormat)")
        }
        guard
            let monoFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: source.sampleRate, channels: 1, interleaved: false),
            let converter = AVAudioConverter(from: monoFormat, to: outputFormat)
        else {
            throw .unreadableAudio(source.path, reason: "cannot convert \(source.sampleRate) Hz audio for speech recognition")
        }
        self.source = source
        self.outputFormat = outputFormat
        self.converter = converter
        duration = source.duration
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
        guard let mono = try source.read(), let samples = mono.floatChannelData?[0] else { return nil }
        let frames = Int(mono.frameLength)
        for frame in 0..<frames where samples[frame] != 0 {
            // By time, not by a fixed frame count: 11,025 Hz has no whole number of frames per 100 ms.
            let window = (framesRead + frame) * 10 / sampleRate
            while audible.count <= window { audible.append(false) }
            audible[window] = true
        }
        framesRead += frames
        // Silent stretches count as read too.
        if framesRead > 0 {
            let last = (framesRead - 1) * 10 / sampleRate
            while audible.count <= last { audible.append(false) }
        }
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
                throw .unreadableAudio(source.path, reason: "cannot allocate audio buffer")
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
                throw .unreadableAudio(source.path, reason: "audio conversion failed: \(error?.localizedDescription ?? "unknown error")")
            @unknown default:
                return output
            }
        }
    }
}

/// A whole audio file. Channels are averaged here instead of leaving it to a converter: the
/// Speech framework's own file input uses the first channel only, which loses speech that
/// sits in another one.
final class FileAudioSource: MonoAudioSource {
    let path: String
    let sampleRate: Double
    let duration: Double
    private let file: AVAudioFile
    private let length: AVAudioFramePosition
    private let monoFormat: AVAudioFormat
    private let readBuffer: AVAudioPCMBuffer
    private static let chunkFrames: AVAudioFrameCount = 32_768

    init(url: URL) throws(MeetrecError) {
        path = url.path
        do {
            // Float32, deinterleaved, at the file's own rate and channel count.
            file = try AVAudioFile(forReading: url, commonFormat: .pcmFormatFloat32, interleaved: false)
        } catch {
            throw .unreadableAudio(url.path, reason: error.localizedDescription)
        }
        let format = file.processingFormat
        guard file.length > 0, format.sampleRate > 0, format.channelCount > 0 else {
            throw .unreadableAudio(url.path, reason: "the file contains no audio")
        }
        // Asked once: computing it can be expensive for compressed files.
        length = file.length
        guard
            let monoFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: format.sampleRate, channels: 1, interleaved: false),
            let readBuffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: Self.chunkFrames)
        else {
            throw .unreadableAudio(url.path, reason: "cannot convert \(format) for speech recognition")
        }
        self.monoFormat = monoFormat
        self.readBuffer = readBuffer
        sampleRate = format.sampleRate
        duration = Double(length) / format.sampleRate
    }

    func read() throws(MeetrecError) -> AVAudioPCMBuffer? {
        guard file.framePosition < length else { return nil }
        do {
            try file.read(into: readBuffer, frameCount: Self.chunkFrames)
        } catch {
            throw .unreadableAudio(path, reason: error.localizedDescription)
        }
        let frames = Int(readBuffer.frameLength)
        // Some compressed files report a length slightly longer than what decodes.
        guard frames > 0, let channels = readBuffer.floatChannelData else { return nil }
        guard let mono = AVAudioPCMBuffer(pcmFormat: monoFormat, frameCapacity: readBuffer.frameLength), let output = mono.floatChannelData?[0] else {
            throw .unreadableAudio(path, reason: "cannot allocate audio buffer")
        }
        let channelCount = Int(readBuffer.format.channelCount)
        let scale = 1 / Float(channelCount)
        for frame in 0..<frames {
            var sum: Float = 0
            for channel in 0..<channelCount { sum += channels[channel][frame] }
            output[frame] = sum * scale
        }
        mono.frameLength = readBuffer.frameLength
        return mono
    }
}
