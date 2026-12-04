@preconcurrency import AVFoundation
import CoreMedia

/// The separate microphone and system audio tracks of a recording made by meetrec 0.3.0
/// or later. Older recordings, and audio from elsewhere, have none.
public struct RecordingSources: @unchecked Sendable {
    let path: String
    let asset: AVURLAsset
    let microphone: AVAssetTrack
    let system: AVAssetTrack
    let duration: Double

    /// nil when the file does not carry both tracks. They are recognised by the titles
    /// the recorder gives them, not by guessing from the number or shape of the tracks.
    public static func find(in url: URL) async -> RecordingSources? {
        let asset = AVURLAsset(url: url)
        guard let tracks = try? await asset.loadTracks(withMediaType: .audio), tracks.count >= 3 else { return nil }
        var found: [RecordingTrack: AVAssetTrack] = [:]
        for track in tracks {
            guard let items = try? await track.load(.metadata) else { continue }
            for item in items where item.commonKey == .commonKeyTitle || item.identifier == .quickTimeUserDataTrackName || item.identifier?.rawValue.hasSuffix("/titl") == true {
                guard let title = try? await item.load(.stringValue) else { continue }
                for kind in [RecordingTrack.microphone, .system] where kind.title == title && found[kind] == nil {
                    found[kind] = track
                }
            }
        }
        guard let microphone = found[.microphone], let system = found[.system], microphone.trackID != system.trackID,
              let duration = try? await asset.load(.duration), duration.isNumeric, duration.seconds > 0
        else { return nil }
        return RecordingSources(path: url.path, asset: asset, microphone: microphone, system: system, duration: duration.seconds)
    }
}

/// One source of such a recording as 16 kHz mono. The microphone comes without what it
/// picked up of the loudspeakers (see `EchoRemover`), so that the other side of a call is
/// not transcribed a second time as if the local speaker had said it.
final class TrackAudioSource: MonoAudioSource {
    let path: String
    let sampleRate = EchoRemover.sampleRate
    let duration: Double

    private let reader: AVAssetReader
    private let output: AVAssetReaderTrackOutput
    /// Only for the microphone: the system audio, read in step with it.
    private let reference: AVAssetReaderTrackOutput?
    private let remover: EchoRemover?
    private let format: AVAudioFormat
    private var samples: [Float] = []
    private var referenceSamples: [Float] = []
    private var outputEnded = false
    private var referenceEnded = false
    private var finished = false

    /// Whether echo of the system audio was found in the microphone and removed.
    var removedEcho: Bool { remover?.removedEcho ?? false }

    init(_ sources: RecordingSources, part: AudioPart) throws(MeetrecError) {
        precondition(part != .whole)
        path = sources.path
        duration = sources.duration
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: EchoRemover.sampleRate,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false,
        ]
        do {
            reader = try AVAssetReader(asset: sources.asset)
        } catch {
            throw .unreadableAudio(sources.path, reason: error.localizedDescription)
        }
        output = AVAssetReaderTrackOutput(track: part == .microphone ? sources.microphone : sources.system, outputSettings: settings)
        reference = part == .microphone ? AVAssetReaderTrackOutput(track: sources.system, outputSettings: settings) : nil
        remover = part == .microphone ? EchoRemover() : nil
        guard let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: EchoRemover.sampleRate, channels: 1, interleaved: false) else {
            throw .unreadableAudio(sources.path, reason: "cannot create the audio format")
        }
        self.format = format
        for trackOutput in [output, reference].compactMap({ $0 }) {
            trackOutput.alwaysCopiesSampleData = false
            guard reader.canAdd(trackOutput) else { throw .unreadableAudio(sources.path, reason: "cannot decode the source tracks") }
            reader.add(trackOutput)
        }
        guard reader.startReading() else {
            throw .unreadableAudio(sources.path, reason: reader.error?.localizedDescription ?? "cannot start reading")
        }
    }

    deinit {
        if reader.status == .reading { reader.cancelReading() }
    }

    func read() throws(MeetrecError) -> AVAudioPCMBuffer? {
        while !finished {
            // Only the track that is behind is read on, so that neither queue grows when
            // the decoder hands out the two tracks in pieces of different sizes.
            if !outputEnded && (reference == nil || referenceEnded || samples.count <= referenceSamples.count) {
                outputEnded = try !pull(output, into: &samples)
            }
            if let reference, !referenceEnded && (outputEnded || referenceSamples.count <= samples.count) {
                referenceEnded = try !pull(reference, into: &referenceSamples)
            }
            var chunk: [Float]
            if let remover {
                // The two tracks are equally long up to the encoder's padding; whichever
                // ends first continues as silence.
                if outputEnded && samples.count < referenceSamples.count { samples += [Float](repeating: 0, count: referenceSamples.count - samples.count) }
                if referenceEnded && referenceSamples.count < samples.count { referenceSamples += [Float](repeating: 0, count: samples.count - referenceSamples.count) }
                let count = min(samples.count, referenceSamples.count)
                chunk = remover.process(microphone: Array(samples[..<count]), system: Array(referenceSamples[..<count]))
                samples.removeFirst(count)
                referenceSamples.removeFirst(count)
                if outputEnded && referenceEnded {
                    chunk += remover.finish()
                    finished = true
                }
            } else {
                chunk = samples
                samples = []
                finished = outputEnded
            }
            if !chunk.isEmpty { return try buffer(chunk) }
        }
        return nil
    }

    /// Appends the track's next decoded samples; false at its end.
    private func pull(_ trackOutput: AVAssetReaderTrackOutput, into samples: inout [Float]) throws(MeetrecError) -> Bool {
        guard let sampleBuffer = trackOutput.copyNextSampleBuffer() else {
            if reader.status == .failed {
                throw .unreadableAudio(path, reason: reader.error?.localizedDescription ?? "decoding failed")
            }
            return false
        }
        guard let block = CMSampleBufferGetDataBuffer(sampleBuffer) else { return true }
        let count = CMBlockBufferGetDataLength(block) / MemoryLayout<Float>.size
        guard count > 0 else { return true }
        let start = samples.count
        samples += [Float](repeating: 0, count: count)
        let status = samples.withUnsafeMutableBytes {
            CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: count * MemoryLayout<Float>.size, destination: $0.baseAddress! + start * MemoryLayout<Float>.size)
        }
        guard status == kCMBlockBufferNoErr else { throw .unreadableAudio(path, reason: "cannot read decoded audio (\(status))") }
        return true
    }

    private func buffer(_ samples: [Float]) throws(MeetrecError) -> AVAudioPCMBuffer {
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count)), let data = buffer.floatChannelData?[0] else {
            throw .unreadableAudio(path, reason: "cannot allocate audio buffer")
        }
        data.update(from: samples, count: samples.count)
        buffer.frameLength = AVAudioFrameCount(samples.count)
        return buffer
    }
}
