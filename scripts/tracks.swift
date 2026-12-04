// Verification tool: lists the audio tracks of a recording and checks that the separate
// sources line up with the mix.
// Build: swiftc -O scripts/tracks.swift -o .build/tracks
// Usage: tracks <file> [--dump <prefix>]     (--dump writes <prefix>-<n>.wav, 16-bit mono, per track)
import AVFoundation
import Foundation

let arguments = CommandLine.arguments
guard arguments.count >= 2 else { print("usage: tracks <file> [--dump <prefix>]"); exit(2) }
let dump = arguments.count >= 4 && arguments[2] == "--dump" ? arguments[3] : nil
let asset = AVURLAsset(url: URL(fileURLWithPath: arguments[1]))

func writeWAV(_ samples: [Float], rate: Int, to path: String) throws {
    var data = Data()
    func append<T>(_ value: T) { withUnsafeBytes(of: value) { data.append(contentsOf: $0) } }
    data.append(contentsOf: Array("RIFF".utf8)); append(UInt32(36 + samples.count * 2).littleEndian)
    data.append(contentsOf: Array("WAVEfmt ".utf8)); append(UInt32(16).littleEndian); append(UInt16(1).littleEndian); append(UInt16(1).littleEndian)
    append(UInt32(rate).littleEndian); append(UInt32(rate * 2).littleEndian); append(UInt16(2).littleEndian); append(UInt16(16).littleEndian)
    data.append(contentsOf: Array("data".utf8)); append(UInt32(samples.count * 2).littleEndian)
    for sample in samples { append(Int16(max(-1, min(1, sample)) * 32767).littleEndian) }
    try data.write(to: URL(fileURLWithPath: path))
}

var decoded: [String: [Float]] = [:]
let tracks = try await asset.loadTracks(withMediaType: .audio)
print("tracks: \(tracks.count)")
for (index, track) in tracks.enumerated() {
    let description = try await track.load(.formatDescriptions).first!
    let stream = CMAudioFormatDescriptionGetStreamBasicDescription(description)!.pointee
    let channels = Int(stream.mChannelsPerFrame)
    var title = ""
    for item in try await track.load(.metadata) { title = try await item.load(.stringValue) ?? title }
    let reader = try AVAssetReader(asset: asset)
    let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
        AVFormatIDKey: kAudioFormatLinearPCM, AVLinearPCMBitDepthKey: 32, AVLinearPCMIsFloatKey: true,
        AVLinearPCMIsBigEndianKey: false, AVLinearPCMIsNonInterleaved: false,
    ])
    reader.add(output)
    guard reader.startReading() else { print("track \(index + 1): cannot decode (\(reader.error?.localizedDescription ?? "?"))"); exit(1) }
    // Channels are averaged, as the recorder does for the separate system track.
    var samples: [Float] = []
    while let buffer = output.copyNextSampleBuffer() {
        guard let block = CMSampleBufferGetDataBuffer(buffer) else { continue }
        var data = [Float](repeating: 0, count: CMBlockBufferGetDataLength(block) / 4)
        data.withUnsafeMutableBytes { _ = CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: $0.count, destination: $0.baseAddress!) }
        samples += stride(from: 0, to: data.count, by: channels).map { start in data[start..<(start + channels)].reduce(0, +) / Float(channels) }
    }
    guard reader.status == .completed else { print("track \(index + 1): decoding failed (\(reader.error?.localizedDescription ?? "?"))"); exit(1) }
    let peak = samples.map(abs).max() ?? 0
    let seconds = Double(samples.count) / stream.mSampleRate
    let kbps = Int((try await track.load(.estimatedDataRate) / 1000).rounded())
    print(String(format: "track %d: enabled %@ channels %d rate %.0f title \"%@\" seconds %.2f peak_dbfs %.1f kbps %d",
                 index + 1, try await track.load(.isEnabled) ? "yes" : "no", channels, stream.mSampleRate, title, seconds, peak > 0 ? 20 * log10(Double(peak)) : -999, kbps))
    decoded[title] = samples
    if let dump { try writeWAV(samples, rate: Int(stream.mSampleRate), to: "\(dump)-\(index + 1).wav") }
}

// The mix is the sum of the sources. If a source track were shifted against the mix by even
// a few samples, speech would not cancel and the remainder would be nearly as loud as the mix.
if let mix = decoded["Mix"], let microphone = decoded["Microphone"], let system = decoded["System audio"] {
    let count = min(mix.count, microphone.count, system.count)
    var remainder = 0.0, total = 0.0
    for index in 0..<count {
        remainder += pow(Double(mix[index] - microphone[index] - system[index]), 2)
        total += pow(Double(mix[index]), 2)
    }
    // Where does the system track fit best into (mix - microphone)? 0 means in step.
    // Measured in the first and in the last minute: a drift between the tracks would show
    // up as a different answer at the end.
    func lag(in span: Range<Int>) -> Int? {
        let window = min(5 * 48_000, span.count)
        var from = span.lowerBound, loudest = 0.0
        for start in stride(from: span.lowerBound, through: span.upperBound - window, by: 48_000) {
            let energy = system[start..<(start + window)].reduce(0.0) { $0 + Double($1) * Double($1) }
            if energy > loudest { (loudest, from) = (energy, start) }
        }
        guard loudest > 0 else { return nil }
        var bestLag = 0, best = -Double.infinity
        for lag in -4096...4096 where from + lag >= 0 && from + lag + window <= count {
            var sum = 0.0
            for index in 0..<window { sum += Double(mix[from + lag + index] - microphone[from + lag + index]) * Double(system[from + index]) }
            if sum > best { (best, bestLag) = (sum, lag) }
        }
        return bestLag
    }
    let minute = min(60 * 48_000, count)
    let describe = { (value: Int?) in value.map(String.init) ?? "silent" }
    print(String(format: "sync: system_lag_samples_start %@ system_lag_samples_end %@ remainder_db %.1f length_difference_samples %d",
                 describe(lag(in: 0..<minute)), describe(lag(in: (count - minute)..<count)),
                 total > 0 ? 10 * log10(max(remainder, 1e-30) / total) : 0, max(mix.count, microphone.count, system.count) - count))
}
