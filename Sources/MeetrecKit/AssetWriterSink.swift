@preconcurrency import AVFoundation
import CoreMedia

/// Destination for captured audio at `AudioFormats.outputSampleRate`.
public protocol AudioSink: AnyObject, Sendable {
    /// Appends `CaptureFrame` frames (interleaved Float32) at the output sample rate.
    func append(_ buffer: AVAudioPCMBuffer) throws(MeetrecError)
    /// Completes the file so it is playable.
    func finish() async throws(MeetrecError)
    /// Abandons the file and removes it.
    func cancel()
}

/// The audio tracks of a recording file, in file order.
public enum RecordingTrack: Int, CaseIterable, Sendable {
    /// Stereo mix of both sources. The only enabled track: players play this one, and it is
    /// what recordings made before 0.3.0 consist of.
    case mix
    /// Each source on its own, mono, disabled so that players ignore them. Transcription
    /// uses them to tell the two sides of a call apart.
    case microphone, system

    public var channels: Int { self == .mix ? 2 : 1 }
    public var bitRate: Int { self == .mix ? 128_000 : 64_000 }
    /// Shown by players that list tracks, and how a file is recognised as having sources.
    public var title: String {
        switch self {
        case .mix: "Mix"
        case .microphone: "Microphone"
        case .system: "System audio"
        }
    }
}

/// Encodes AAC into an M4A file with AVAssetWriter: the mix and, as extra tracks, each source.
///
/// The file is written as fragmented MPEG-4 while recording, so a crash or SIGKILL still
/// leaves a file that plays up to the last fragment. `finish()` writes the final header.
// Unchecked: the recorder actor is the only user, so calls never overlap.
public final class AssetWriterSink: AudioSink, @unchecked Sendable {
    public static let fragmentInterval = CMTime(seconds: 5, preferredTimescale: 600)

    public let url: URL
    private let writer: AVAssetWriter
    private let inputs: [AVAssetWriterInput]
    private let trackFormats: [AVAudioFormat]
    private let format: AVAudioFormat
    private var framesWritten: Int64 = 0

    public init(url: URL) throws(MeetrecError) {
        self.url = url
        let rate = AudioFormats.outputSampleRate
        format = AudioFormats.capture(sampleRate: rate)
        do {
            writer = try AVAssetWriter(outputURL: url, fileType: .m4a)
        } catch {
            throw .writerFailed(error.localizedDescription)
        }
        writer.movieFragmentInterval = Self.fragmentInterval
        writer.shouldOptimizeForNetworkUse = false
        var inputs: [AVAssetWriterInput] = []
        for track in RecordingTrack.allCases {
            let input = AVAssetWriterInput(mediaType: .audio, outputSettings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: rate,
                AVNumberOfChannelsKey: track.channels,
                AVEncoderBitRateKey: track.bitRate,
            ])
            input.expectsMediaDataInRealTime = true
            input.marksOutputTrackAsEnabled = track == .mix
            let title = AVMutableMetadataItem()
            title.identifier = .quickTimeUserDataTrackName
            title.value = track.title as NSString
            input.metadata = [title]
            guard writer.canAdd(input) else { throw .writerFailed("AAC output is not supported") }
            writer.add(input)
            inputs.append(input)
        }
        self.inputs = inputs
        trackFormats = RecordingTrack.allCases.map {
            $0 == .mix ? AudioFormats.stereo(sampleRate: rate) : AudioFormats.mono(sampleRate: rate)
        }
        guard writer.startWriting() else {
            throw .writerFailed(writer.error?.localizedDescription ?? "cannot start writing")
        }
        writer.startSession(atSourceTime: .zero)
    }

    /// Set when an append reached only some of the tracks.
    private var broken: MeetrecError?

    /// Seconds of audio appended so far.
    public var duration: Double { Double(framesWritten) / AudioFormats.outputSampleRate }

    public func append(_ buffer: AVAudioPCMBuffer) throws(MeetrecError) {
        precondition(buffer.format == format, "unexpected sink format \(buffer.format)")
        let frames = Int(buffer.frameLength)
        guard frames > 0 else { return }
        try throwIfFailed()
        let source = buffer.floatChannelData![0]
        // Every track gets the same frames at the same timestamp: that is what keeps the
        // sources in step with each other and with the mix. All three are prepared first,
        // so that a failure cannot leave one track ahead of the others.
        var sampleBuffers: [CMSampleBuffer] = []
        for track in RecordingTrack.allCases {
            guard let part = AVAudioPCMBuffer(pcmFormat: trackFormats[track.rawValue], frameCapacity: AVAudioFrameCount(frames)) else {
                throw .writerFailed("cannot allocate track buffer")
            }
            part.frameLength = AVAudioFrameCount(frames)
            let destination = part.floatChannelData![0]
            switch track {
            case .mix:
                for frame in 0..<frames {
                    destination[2 * frame] = source[CaptureFrame.channels * frame + CaptureFrame.mixLeft]
                    destination[2 * frame + 1] = source[CaptureFrame.channels * frame + CaptureFrame.mixRight]
                }
            case .microphone:
                for frame in 0..<frames { destination[frame] = source[CaptureFrame.channels * frame + CaptureFrame.microphone] }
            case .system:
                for frame in 0..<frames { destination[frame] = source[CaptureFrame.channels * frame + CaptureFrame.system] }
            }
            sampleBuffers.append(try makeSampleBuffer(part))
        }
        // In real-time mode an input may briefly refuse data while the encoder catches
        // up. The capture ring buffer absorbs this wait, so blocking here is safe.
        var waited = 0
        while !inputs.allSatisfy(\.isReadyForMoreMediaData) {
            try throwIfFailed()
            guard waited < 2000 else { throw .writerFailed("encoder stopped accepting audio") }
            usleep(1000)
            waited += 1
        }
        for (index, (input, sampleBuffer)) in zip(inputs, sampleBuffers).enumerated() {
            guard input.append(sampleBuffer) else {
                let error = MeetrecError.writerFailed(writer.error?.localizedDescription ?? "append failed")
                // The tracks before this one already hold these frames. Nothing more may
                // be appended, or the same time would be written twice.
                if index > 0 { broken = error }
                throw error
            }
        }
        framesWritten += Int64(frames)
    }

    public func finish() async throws(MeetrecError) {
        if writer.status == .failed { try throwIfFailed() }
        // Also after a refused append: what was written before it is closed properly, and
        // the failure is reported afterwards.
        for input in inputs { input.markAsFinished() }
        await writer.finishWriting()
        if writer.status != .completed {
            throw .writerFailed(writer.error?.localizedDescription ?? "finishing failed (status \(writer.status.rawValue))")
        }
        if let broken { throw broken }
    }

    public func cancel() {
        if writer.status == .writing { writer.cancelWriting() }
        try? FileManager.default.removeItem(at: url)
    }

    private func throwIfFailed() throws(MeetrecError) {
        if let broken { throw broken }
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
            makeDataReadyCallback: nil, refcon: nil, formatDescription: buffer.format.formatDescription,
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
