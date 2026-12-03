@preconcurrency import AVFoundation
import CoreMedia

/// Destination for mixed audio at `AudioFormats.outputSampleRate`.
public protocol AudioSink: AnyObject, Sendable {
    /// Appends interleaved stereo Float32 frames at the output sample rate.
    func append(_ buffer: AVAudioPCMBuffer) throws(MeetrecError)
    /// Completes the file so it is playable.
    func finish() async throws(MeetrecError)
    /// Abandons the file and removes it.
    func cancel()
}

/// Encodes AAC into an M4A file with AVAssetWriter.
///
/// The file is written as fragmented MPEG-4 while recording, so a crash or SIGKILL still
/// leaves a file that plays up to the last fragment. `finish()` writes the final header.
// Unchecked: the recorder actor is the only user, so calls never overlap.
public final class AssetWriterSink: AudioSink, @unchecked Sendable {
    public static let bitRate = 128_000
    public static let fragmentInterval = CMTime(seconds: 5, preferredTimescale: 600)

    public let url: URL
    private let writer: AVAssetWriter
    private let input: AVAssetWriterInput
    private let format: AVAudioFormat
    private var framesWritten: Int64 = 0

    public init(url: URL) throws(MeetrecError) {
        self.url = url
        format = AudioFormats.stereo(sampleRate: AudioFormats.outputSampleRate)
        do {
            writer = try AVAssetWriter(outputURL: url, fileType: .m4a)
        } catch {
            throw .writerFailed(error.localizedDescription)
        }
        writer.movieFragmentInterval = Self.fragmentInterval
        writer.shouldOptimizeForNetworkUse = false
        input = AVAssetWriterInput(mediaType: .audio, outputSettings: [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: AudioFormats.outputSampleRate,
            AVNumberOfChannelsKey: 2,
            AVEncoderBitRateKey: Self.bitRate,
        ])
        input.expectsMediaDataInRealTime = true
        guard writer.canAdd(input) else { throw .writerFailed("AAC output is not supported") }
        writer.add(input)
        guard writer.startWriting() else {
            throw .writerFailed(writer.error?.localizedDescription ?? "cannot start writing")
        }
        writer.startSession(atSourceTime: .zero)
    }

    /// Seconds of audio appended so far.
    public var duration: Double { Double(framesWritten) / AudioFormats.outputSampleRate }

    public func append(_ buffer: AVAudioPCMBuffer) throws(MeetrecError) {
        precondition(buffer.format == format, "unexpected sink format \(buffer.format)")
        guard buffer.frameLength > 0 else { return }
        try throwIfFailed()
        // In real-time mode the input may briefly refuse data while the encoder catches up.
        // The capture ring buffer absorbs this wait, so blocking here is safe.
        var waited = 0
        while !input.isReadyForMoreMediaData {
            try throwIfFailed()
            guard waited < 2000 else { throw .writerFailed("encoder stopped accepting audio") }
            usleep(1000)
            waited += 1
        }
        let sampleBuffer = try makeSampleBuffer(buffer)
        guard input.append(sampleBuffer) else {
            throw .writerFailed(writer.error?.localizedDescription ?? "append failed")
        }
        framesWritten += Int64(buffer.frameLength)
    }

    public func finish() async throws(MeetrecError) {
        try throwIfFailed()
        input.markAsFinished()
        await writer.finishWriting()
        if writer.status != .completed {
            throw .writerFailed(writer.error?.localizedDescription ?? "finishing failed (status \(writer.status.rawValue))")
        }
    }

    public func cancel() {
        if writer.status == .writing { writer.cancelWriting() }
        try? FileManager.default.removeItem(at: url)
    }

    private func throwIfFailed() throws(MeetrecError) {
        if writer.status == .failed {
            throw .writerFailed(writer.error?.localizedDescription ?? "writer failed")
        }
    }

    private func makeSampleBuffer(_ buffer: AVAudioPCMBuffer) throws(MeetrecError) -> CMSampleBuffer {
        let frames = CMItemCount(buffer.frameLength)
        var timing = CMSampleTimingInfo(
            duration: CMTime(value: 1, timescale: CMTimeScale(AudioFormats.outputSampleRate)),
            presentationTimeStamp: CMTime(value: framesWritten, timescale: CMTimeScale(AudioFormats.outputSampleRate)),
            decodeTimeStamp: .invalid
        )
        var sampleBuffer: CMSampleBuffer?
        var status = CMSampleBufferCreate(
            allocator: kCFAllocatorDefault, dataBuffer: nil, dataReady: false,
            makeDataReadyCallback: nil, refcon: nil, formatDescription: format.formatDescription,
            sampleCount: frames, sampleTimingEntryCount: 1, sampleTimingArray: &timing,
            sampleSizeEntryCount: 0, sampleSizeArray: nil, sampleBufferOut: &sampleBuffer
        )
        guard status == noErr, let sampleBuffer else { throw .writerFailed("CMSampleBufferCreate failed (\(status))") }
        status = CMSampleBufferSetDataBufferFromAudioBufferList(
            sampleBuffer, blockBufferAllocator: kCFAllocatorDefault, blockBufferMemoryAllocator: kCFAllocatorDefault,
            flags: 0, bufferList: buffer.audioBufferList
        )
        guard status == noErr else { throw .writerFailed("cannot attach audio data (\(status))") }
        return sampleBuffer
    }
}
