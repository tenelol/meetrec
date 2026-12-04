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
    private let framesPerWindow: Int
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
        precondition(outputFormat.channelCount == 1, "the engine format must be mono")
        file = try Self.open(url)
        let source = file.processingFormat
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
        duration = Double(file.length) / source.sampleRate
        framesPerWindow = max(1, Int(source.sampleRate / 10))
    }

    /// False when every sample between the two times (seconds) was zero. Only meaningful
    /// for audio that has already been handed out.
    public func hasSound(from start: Double, to end: Double) -> Bool {
        let first = max(0, Int(start * 10))
        let last = min(audible.count - 1, Int(end * 10))
        guard first <= last else { return false }
        return audible[first...last].contains(true)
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
        guard file.framePosition < file.length else { return nil }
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
            let window = (framesRead + frame) / framesPerWindow
            if window == audible.count { audible.append(false) }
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
