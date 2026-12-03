@preconcurrency import AVFoundation
import Foundation
import Testing
@testable import MeetrecKit

@Suite struct RateConverterTests {
    @Test func sameRatePassesThroughUntouched() throws {
        let converter = try RateConverter(inputSampleRate: 48_000)
        let input = pcmBuffer(sine(frequency: 440, sampleRate: 48_000, frames: 480), sampleRate: 48_000)
        let output = try converter.convert(input)
        #expect(output.count == 1 && output[0] === input)
        #expect(try converter.finish().isEmpty)
    }

    @Test(arguments: [8_000.0, 16_000, 24_000, 44_100, 96_000])
    func resamplesToOutputRatePreservingDurationAndPitch(rate: Double) throws {
        let converter = try RateConverter(inputSampleRate: rate)
        let seconds = 2.0
        let chunk = Int(rate / 100)
        let tone = sine(frequency: 1000, sampleRate: rate, frames: Int(rate * seconds), amplitude: 0.5)
        var output: [Float] = []
        for start in stride(from: 0, to: tone.count / 2, by: chunk) {
            let slice = Array(tone[(start * 2)..<min((start + chunk) * 2, tone.count)])
            for buffer in try converter.convert(pcmBuffer(slice, sampleRate: rate)) { output += samples(of: buffer) }
        }
        for buffer in try converter.finish() { output += samples(of: buffer) }

        let frames = output.count / 2
        #expect(abs(Double(frames) - seconds * 48_000) <= 48, "duration drifted: \(frames) frames")
        let left = stride(from: 0, to: output.count, by: 2).map { output[$0] }
        let middle = Array(left[4800..<(left.count - 4800)])
        #expect(abs(estimateFrequency(middle, sampleRate: 48_000) - 1000) < 2)
        let peak = middle.map(abs).max()!
        #expect(abs(peak - 0.5) < 0.02)
        // Stereo stays aligned.
        for frame in stride(from: 4800, to: frames - 4800, by: 211) { #expect(output[2 * frame] == output[2 * frame + 1]) }
    }

    @Test func silenceStaysSilentWhenResampled() throws {
        let converter = try RateConverter(inputSampleRate: 44_100)
        var output: [Float] = []
        for buffer in try converter.convert(pcmBuffer(.init(repeating: 0, count: 44_100 * 2), sampleRate: 44_100)) { output += samples(of: buffer) }
        for buffer in try converter.finish() { output += samples(of: buffer) }
        #expect(output.allSatisfy { $0 == 0 })
        #expect(abs(output.count / 2 - 48_000) <= 48)
    }
}

@Suite struct AssetWriterSinkTests {
    /// Decodes the whole file back to interleaved stereo Float32.
    static func decode(_ url: URL) throws -> (samples: [Float], sampleRate: Double, format: AVAudioFormat) {
        let file = try AVAudioFile(forReading: url, commonFormat: .pcmFormatFloat32, interleaved: true)
        let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length))!
        try file.read(into: buffer)
        let count = Int(buffer.frameLength) * Int(file.processingFormat.channelCount)
        return (Array(UnsafeBufferPointer(start: buffer.floatChannelData![0], count: count)), file.processingFormat.sampleRate, file.fileFormat)
    }

    static func write(_ tone: [Float], to url: URL, chunk: Int = 4800) async throws {
        let sink = try AssetWriterSink(url: url)
        for start in stride(from: 0, to: tone.count / 2, by: chunk) {
            try sink.append(pcmBuffer(Array(tone[(start * 2)..<min((start + chunk) * 2, tone.count)]), sampleRate: 48_000))
        }
        try await sink.finish()
    }

    @Test func writesDecodableAACWithCorrectDurationAndContent() async throws {
        let url = try makeTemporaryDirectory().appendingPathComponent("tone.m4a")
        let seconds = 3.0
        try await Self.write(sine(frequency: 1000, sampleRate: 48_000, frames: Int(48_000 * seconds), amplitude: 0.5), to: url)

        let decoded = try Self.decode(url)
        #expect(decoded.sampleRate == 48_000)
        #expect(decoded.format.channelCount == 2)
        #expect(decoded.format.streamDescription.pointee.mFormatID == kAudioFormatMPEG4AAC)
        let frames = decoded.samples.count / 2
        #expect(abs(Double(frames) / 48_000 - seconds) < 0.03, "duration \(Double(frames) / 48_000)")
        let left = stride(from: 0, to: decoded.samples.count, by: 2).map { decoded.samples[$0] }
        let middle = Array(left[9600..<(left.count - 9600)])
        #expect(abs(estimateFrequency(middle, sampleRate: 48_000) - 1000) < 2)
        #expect(abs(middle.map(abs).max()! - 0.5) < 0.05)

        let asset = AVURLAsset(url: url)
        let duration = try await asset.load(.duration).seconds
        #expect(abs(duration - seconds) < 0.03)
        #expect(try await asset.load(.isPlayable))
    }

    @Test func silenceEncodesAsSilence() async throws {
        let url = try makeTemporaryDirectory().appendingPathComponent("silence.m4a")
        try await Self.write(.init(repeating: 0, count: 48_000 * 2), to: url)
        let decoded = try Self.decode(url)
        #expect(decoded.samples.map(abs).max()! < 1e-4)
        #expect(abs(decoded.samples.count / 2 - 48_000) < 1500)
    }

    @Test func veryShortRecordingIsPlayable() async throws {
        let url = try makeTemporaryDirectory().appendingPathComponent("short.m4a")
        try await Self.write(sine(frequency: 440, sampleRate: 48_000, frames: 512), to: url, chunk: 512)
        #expect(try await AVURLAsset(url: url).load(.isPlayable))
        #expect(try Self.decode(url).samples.count > 0)
    }

    @Test func refusesToOverwriteAnExistingFile() throws {
        let url = try makeTemporaryDirectory().appendingPathComponent("existing.m4a")
        let original = Data("precious".utf8)
        try original.write(to: url)
        #expect(throws: MeetrecError.self) { _ = try AssetWriterSink(url: url) }
        #expect(try Data(contentsOf: url) == original)
    }

    @Test func cancelRemovesThePartialFile() throws {
        let url = try makeTemporaryDirectory().appendingPathComponent("cancelled.m4a")
        let sink = try AssetWriterSink(url: url)
        try sink.append(pcmBuffer(sine(frequency: 440, sampleRate: 48_000, frames: 4800), sampleRate: 48_000))
        sink.cancel()
        #expect(!FileManager.default.fileExists(atPath: url.path))
    }

    @Test func failsWhenDirectoryDoesNotExist() {
        let url = URL(fileURLWithPath: "/nonexistent-\(UUID().uuidString)/x.m4a")
        #expect(throws: MeetrecError.self) { _ = try AssetWriterSink(url: url) }
    }

    /// Long input in small chunks: the file must stay continuous (no dropped or repeated blocks).
    @Test func longStreamHasNoDiscontinuities() async throws {
        let url = try makeTemporaryDirectory().appendingPathComponent("long.m4a")
        let seconds = 60.0
        try await Self.write(sine(frequency: 1000, sampleRate: 48_000, frames: Int(48_000 * seconds), amplitude: 0.5), to: url, chunk: 480)
        let decoded = try Self.decode(url)
        let left = stride(from: 0, to: decoded.samples.count, by: 2).map { decoded.samples[$0] }
        #expect(abs(Double(left.count) / 48_000 - seconds) < 0.03)
        // Every 100 ms window must contain the tone at steady level.
        var badWindows = 0
        for start in stride(from: 4800, to: left.count - 9600, by: 4800) {
            let window = Array(left[start..<(start + 4800)])
            let peak = window.map(abs).max()!
            if abs(peak - 0.5) > 0.05 || abs(estimateFrequency(window, sampleRate: 48_000) - 1000) > 15 { badWindows += 1 }
        }
        #expect(badWindows == 0)
    }
}
