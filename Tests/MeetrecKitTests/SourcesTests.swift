@preconcurrency import AVFoundation
import ArgumentParser
import Foundation
import Synchronization
import Testing
@testable import MeetrecKit

private typealias Token = RecognizedResult.Token

private func result(_ start: Double, _ end: Double, _ text: String) -> RecognizedResult {
    RecognizedResult(start: start, end: end, tokens: [Token(text, start: start, end: end)])
}

/// Deterministic noise in bursts with pauses, roughly like speech: loud and quiet stretches,
/// energy across the band. `seed` selects an unrelated signal.
func speechLike(seconds: Double, seed: UInt64, sampleRate: Double = 16_000, startsAt: Double = 0, burst: Double = 0.7, pause: Double = 0.5) -> [Float] {
    // SplitMix64: sequences of different seeds are unrelated.
    // (Not a multiple of the increment below, or two seeds would give the same sequence, shifted.)
    var state = (seed &+ 1) &* 0x2545_F491_4F6C_DD1D
    var previous: Float = 0
    return (0..<Int(seconds * sampleRate)).map { index in
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        z ^= z >> 31
        let noise = Float(Int32(truncatingIfNeeded: z >> 32)) / Float(Int32.max)
        // A gentle low-pass, so that not all energy sits where speech has little.
        previous = 0.7 * previous + 0.3 * noise
        let time = Double(index) / sampleRate - startsAt
        guard time >= 0 else { return 0 }
        let phase = time.truncatingRemainder(dividingBy: burst + pause)
        let envelope = phase < burst ? Float(sin(Double.pi * phase / burst)) : 0
        return previous * envelope * 0.6
    }
}

/// What a microphone hears of loudspeakers playing `signal`: a few reflections, quieter.
func echo(of signal: [Float], gain: Float = 0.5) -> [Float] {
    let reflections: [(delay: Int, gain: Float)] = [(180, 1), (410, 0.5), (900, -0.3), (1700, 0.2), (2600, 0.1)]
    var output = [Float](repeating: 0, count: signal.count)
    for (delay, weight) in reflections {
        for index in delay..<signal.count { output[index] += signal[index - delay] * weight * gain }
    }
    return output
}

private func power(_ samples: some Collection<Float>) -> Double {
    samples.isEmpty ? 0 : samples.reduce(0.0) { $0 + Double($1) * Double($1) } / Double(samples.count)
}

private func decibels(_ ratio: Double) -> Double { 10 * log10(max(ratio, 1e-30)) }

private func clean(microphone: [Float], system: [Float], chunk: Int = 16_000) -> (output: [Float], removedEcho: Bool) {
    let remover = EchoRemover()
    var output: [Float] = []
    for start in stride(from: 0, to: microphone.count, by: chunk) {
        let end = min(start + chunk, microphone.count)
        output += remover.process(microphone: Array(microphone[start..<end]), system: Array(system[start..<end]))
    }
    output += remover.finish()
    return (output, remover.removedEcho)
}

// One at a time: these tests compute for seconds and would otherwise keep the
// time-limited tests elsewhere from getting a thread.
@Suite(.serialized) struct EchoRemoverTests {
    @Test func microphonePassesThroughWhenNothingWasPlayed() {
        let microphone = speechLike(seconds: 24, seed: 1)
        let (output, removed) = clean(microphone: microphone, system: .init(repeating: 0, count: microphone.count))
        #expect(output.count == microphone.count)
        #expect(!removed)
        #expect(zip(output, microphone).map { abs($0 - $1) }.max()! < 1e-4)
    }

    @Test func aPureEchoBecomesSilence() {
        let system = speechLike(seconds: 24, seed: 2)
        // A real microphone always has a noise floor.
        let noise = speechLike(seconds: 24, seed: 9, burst: 10, pause: 0).map { $0 * 0.001 }
        let microphone = zip(echo(of: system), noise).map(+)
        let (output, removed) = clean(microphone: microphone, system: system)
        #expect(output.count == microphone.count)
        #expect(removed)
        #expect(decibels(power(output) / power(microphone)) < -25)
        // Not just quieter: the stretches that held only echo are digital silence.
        #expect(Double(output.count(where: { $0 == 0 })) / Double(output.count) > 0.5)
    }

    @Test func localSpeechSurvivesWhileTheEchoGoes() {
        // The other side talks for 0.7 s of every 1.6 s; the local speaker in the gaps.
        let system = speechLike(seconds: 30, seed: 3, burst: 0.7, pause: 0.9)
        let local = speechLike(seconds: 30, seed: 4, startsAt: 0.8, burst: 0.6, pause: 1.0)
        let microphone = zip(echo(of: system), local).map(+)
        let (output, removed) = clean(microphone: microphone, system: system)
        #expect(removed)
        // Compare where only one of them was active.
        var localError = 0.0, localPower = 0.0, echoLeft = 0.0, echoPower = 0.0
        let systemEcho = echo(of: system)
        for index in 16_000..<(output.count - 16_000) {
            let phase = (Double(index) / 16_000).truncatingRemainder(dividingBy: 1.6)
            if phase > 0.95 && phase < 1.25 {  // middle of a local burst, echo has decayed
                localError += pow(Double(output[index] - local[index]), 2)
                localPower += pow(Double(local[index]), 2)
            } else if phase > 0.1 && phase < 0.6 {  // only the echo
                echoLeft += pow(Double(output[index]), 2)
                echoPower += pow(Double(systemEcho[index]), 2)
            }
        }
        #expect(decibels(localError / localPower) < -10, "local speech was damaged: \(decibels(localError / localPower)) dB")
        #expect(decibels(echoLeft / echoPower) < -25, "echo left: \(decibels(echoLeft / echoPower)) dB")
    }

    @Test func unrelatedSignalsAreLeftAlone() {
        // Headphones: the microphone hears nothing of the system audio, and both sides
        // talk at once. Nothing may be subtracted, or it would add sound.
        let system = speechLike(seconds: 24, seed: 5)
        let microphone = speechLike(seconds: 24, seed: 6)
        let (output, removed) = clean(microphone: microphone, system: system)
        #expect(!removed)
        #expect(zip(output, microphone).map { abs($0 - $1) }.max()! < 1e-4)
    }

    @Test func resultDoesNotDependOnHowTheAudioIsHandedIn() {
        let system = speechLike(seconds: 22, seed: 7)
        let microphone = zip(echo(of: system), speechLike(seconds: 22, seed: 8, startsAt: 0.9)).map(+)
        let whole = clean(microphone: microphone, system: system, chunk: microphone.count).output
        for chunk in [1000, 4096, 7777] {
            let pieces = clean(microphone: microphone, system: system, chunk: chunk).output
            #expect(pieces.count == whole.count)
            #expect(zip(pieces, whole).map { abs($0 - $1) }.max()! < 1e-5, "chunk \(chunk)")
        }
    }

    @Test(arguments: [0, 1, 255, 256, 257, 511, 512, 513, 16_000, 20 * 16_000 + 123])
    func exactlyAsManySamplesComeOutAsWentIn(count: Int) {
        let microphone = speechLike(seconds: Double(count) / 16_000 + 0.001, seed: 10).prefix(count)
        let (output, _) = clean(microphone: Array(microphone), system: .init(repeating: 0, count: count), chunk: 3000)
        #expect(output.count == count)
        if count > 1024 { #expect(zip(output, microphone).map { abs($0 - $1) }.max()! < 1e-4) }
        let remover = EchoRemover()
        _ = remover.finish()
        #expect(remover.finish().isEmpty)
    }

    @Test func echoPathThatChangesIsFollowed() {
        // After 40 s the loudspeaker is twice as loud and further away.
        let system = speechLike(seconds: 80, seed: 11)
        let first = echo(of: system, gain: 0.3)
        let second = echo(of: [Float](repeating: 0, count: 300) + system.dropLast(300), gain: 0.6)
        let microphone = (0..<system.count).map { $0 < 40 * 16_000 ? first[$0] : second[$0] }
        let (output, removed) = clean(microphone: microphone, system: system)
        #expect(removed)
        #expect(decibels(power(output[..<(38 * 16_000)]) / power(microphone[..<(38 * 16_000)])) < -15)
        #expect(decibels(power(output[(62 * 16_000)...]) / power(microphone[(62 * 16_000)...])) < -15)
    }

    @Test func aLoudspeakerThatPlaysLateIsFollowed() {
        // Bluetooth: the microphone hears the system audio 300 ms late, far beyond the
        // reach of the filter itself.
        let system = speechLike(seconds: 64, seed: 12)
        let late = [Float](repeating: 0, count: 4800) + system.dropLast(4800)
        let noise = speechLike(seconds: 64, seed: 13, burst: 10, pause: 0).map { $0 * 0.001 }
        let microphone = zip(echo(of: late), noise).map(+)
        let (output, removed) = clean(microphone: microphone, system: system)
        #expect(removed)
        // From the first block on: the delay found later is applied to it too.
        #expect(decibels(power(output) / power(microphone)) < -20)
        #expect(decibels(power(output[..<(18 * 16_000)]) / power(microphone[..<(18 * 16_000)])) < -20)
    }

    @Test func aDelayThatAppearsLaterLeavesTheBlocksBeforeItAlone() {
        // Built-in loudspeakers for 40 s, then a Bluetooth one that plays 300 ms late.
        let system = speechLike(seconds: 84, seed: 30)
        let change = 40 * 16_000
        let direct = echo(of: system)
        let late = echo(of: [Float](repeating: 0, count: 4800) + system.dropLast(4800))
        let noise = speechLike(seconds: 84, seed: 31, burst: 10, pause: 0).map { $0 * 0.001 }
        let microphone = (0..<system.count).map { ($0 < change ? direct[$0] : late[$0]) + noise[$0] }
        let (output, _) = clean(microphone: microphone, system: system)
        // The block just before the change was measured with no delay and keeps it.
        let before = (22 * 16_000)..<(38 * 16_000)
        #expect(decibels(power(output[before]) / power(microphone[before])) < -20)
        let after = (62 * 16_000)..<(80 * 16_000)
        #expect(decibels(power(output[after]) / power(microphone[after])) < -15)
    }

    @Test func nearlySilentAudioDoesNotBreakTheDelaySearch() {
        // Energies whose product is below what single precision can hold.
        let system = speechLike(seconds: 24, seed: 32).map { $0 * 1e-13 }
        let microphone = echo(of: system)
        let (output, _) = clean(microphone: microphone, system: system)
        #expect(output.count == microphone.count)
        #expect(output.allSatisfy { $0.isFinite })
    }

    @Test func oneLoudMomentDoesNotHideAQuietSpeakerLater() {
        // A notification sound at full scale, then a speaker 46 dB below it.
        var system = speechLike(seconds: 84, seed: 14).map { $0 * 0.005 }
        for index in 16_000..<24_000 { system[index] = 0.9 * Float(sin(Double(index) * 0.4)) }
        let noise = speechLike(seconds: 84, seed: 15, burst: 10, pause: 0).map { $0 * 0.00002 }
        let microphone = zip(echo(of: system), noise).map(+)
        let (output, _) = clean(microphone: microphone, system: system)
        let late = (62 * 16_000)..<(80 * 16_000)
        #expect(decibels(power(output[late]) / power(microphone[late])) < -20)
    }

    @Test func aShortReplyIsTreatedLikeTheBlockBeforeIt() {
        // 40 s of the other side talking, then nothing but one "yes" of 0.3 s in the third block.
        var system = speechLike(seconds: 64, seed: 16)
        for index in (40 * 16_000)..<system.count { system[index] = 0 }
        let reply = speechLike(seconds: 0.3, seed: 17, burst: 0.3, pause: 0)
        for (offset, sample) in reply.enumerated() { system[50 * 16_000 + offset] = sample }
        let noise = speechLike(seconds: 64, seed: 18, burst: 10, pause: 0).map { $0 * 0.001 }
        let microphone = zip(echo(of: system), noise).map(+)
        let (output, _) = clean(microphone: microphone, system: system)
        let around = (50 * 16_000)..<(51 * 16_000)
        #expect(decibels(power(output[around]) / power(microphone[around])) < -15)
    }

    @Test func localSpeechSurvivesAnEchoAsLoudAsItselfAtTheSameTime() {
        // Both talk at once, all the time, and the echo is as loud as the local voice.
        let system = speechLike(seconds: 44, seed: 19, burst: 0.9, pause: 0.3)
        let local = speechLike(seconds: 44, seed: 20, startsAt: 0.2, burst: 0.8, pause: 0.5)
        let systemEcho = echo(of: system, gain: 0.9)
        let microphone = zip(systemEcho, local).map(+)
        let (output, removed) = clean(microphone: microphone, system: system)
        #expect(removed)
        // Most of the local speech is still there (not gated away), and it is closer to
        // the local voice than the microphone signal was.
        let span = 16_000..<(42 * 16_000)
        let kept = power(output[span]) / power(local[span])
        #expect(kept > 0.4 && kept < 1.3, "kept \(kept)")
        let errorAfter = power(zip(output[span], local[span]).map { $0 - $1 })
        let errorBefore = power(zip(microphone[span], local[span]).map { $0 - $1 })
        #expect(decibels(errorAfter / errorBefore) < -3, "\(decibels(errorAfter / errorBefore)) dB")
    }

    @Test func samplesThatAreNotNumbersDoNotSpread() {
        var system = speechLike(seconds: 24, seed: 23)
        var microphone = zip(echo(of: system), speechLike(seconds: 24, seed: 24, burst: 10, pause: 0).map { $0 * 0.001 }).map(+)
        microphone[5000] = .nan
        microphone[5001] = .infinity
        system[9000] = -.infinity
        let (output, removed) = clean(microphone: microphone, system: system)
        #expect(output.count == microphone.count && output.allSatisfy(\.isFinite))
        #expect(removed)
    }

    @Test func solvesHermitianSystemsAndRejectsOthers() {
        // A = [[4, 1+2i], [1-2i, 9]], x = [1+i, 2-i]  ->  b = A x
        var ar: [Double] = [4, 1, 1, 9], ai: [Double] = [0, 2, -2, 0]
        var br: [Double] = [4 + (2 + 2) * 1.0, 3 + 18], bi: [Double] = [4 + 3, -1 - 9]
        // (1+2i)(2-i) = 4+3i ; (1-2i)(1+i) = 3-i
        br = [4 * 1 + 4, 3 + 9 * 2]; bi = [4 * 1 + 3, -1 + 9 * -1]
        #expect(EchoRemover.solveHermitian(&ar, &ai, &br, &bi, size: 2))
        for (actual, expected) in zip(br + bi, [1, 2, 1, -1] as [Double]) { #expect(abs(actual - expected) < 1e-9) }

        var notPositive: [Double] = [1, 2, 2, 1], zero: [Double] = [0, 0, 0, 0]
        var b1: [Double] = [1, 1], b2: [Double] = [0, 0]
        #expect(!EchoRemover.solveHermitian(&notPositive, &zero, &b1, &b2, size: 2))
        var nan: [Double] = [.nan, 0, 0, 1]
        #expect(!EchoRemover.solveHermitian(&nan, &zero, &b1, &b2, size: 2))
    }

    @Test func movingSumIsCentredAndZeroPadded() {
        #expect(EchoRemover.movingSum([1, 2, 3, 4, 5], width: 3) == [3, 6, 9, 12, 9])
        #expect(EchoRemover.movingSum([1, 0, 0, 0, 0, 0, 1], width: 5) == [1, 1, 1, 0, 1, 1, 1])
        #expect(EchoRemover.movingSum([], width: 9).isEmpty)
        #expect(EchoRemover.movingSum([2], width: 9) == [2])
    }
}

/// Decodes one audio track of a file to mono Float32 at its own sample rate.
func decodeTrack(_ url: URL, index: Int) async throws -> (samples: [Float], sampleRate: Double, channels: Int, enabled: Bool, title: String?) {
    let asset = AVURLAsset(url: url)
    let track = try await asset.loadTracks(withMediaType: .audio)[index]
    let description = try await track.load(.formatDescriptions).first!
    let stream = CMAudioFormatDescriptionGetStreamBasicDescription(description)!.pointee
    let channels = Int(stream.mChannelsPerFrame)
    let reader = try AVAssetReader(asset: asset)
    let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
        AVFormatIDKey: kAudioFormatLinearPCM, AVLinearPCMBitDepthKey: 32, AVLinearPCMIsFloatKey: true,
        AVLinearPCMIsBigEndianKey: false, AVLinearPCMIsNonInterleaved: false,
    ])
    reader.add(output)
    reader.startReading()
    var samples: [Float] = []
    while let buffer = output.copyNextSampleBuffer() {
        guard let block = CMSampleBufferGetDataBuffer(buffer) else { continue }
        var data = [Float](repeating: 0, count: CMBlockBufferGetDataLength(block) / 4)
        data.withUnsafeMutableBytes { _ = CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: $0.count, destination: $0.baseAddress!) }
        samples += stride(from: 0, to: data.count, by: channels).map { data[$0] }
    }
    var title: String?
    for item in try await track.load(.metadata) { title = try await item.load(.stringValue) ?? title }
    return (samples, stream.mSampleRate, channels, try await track.load(.isEnabled), title)
}

/// A recording with a 440 Hz microphone and a 1 kHz system signal that both start at `onset` seconds.
private func writeRecording(_ url: URL, seconds: Double = 3, onset: Double = 0) async throws {
    let frames = Int(48_000 * seconds), start = Int(48_000 * onset)
    let microphone = (0..<frames).map { $0 < start ? 0 : 0.4 * Float(sin(2 * Double.pi * 440 * Double($0 - start) / 48_000)) }
    let system = (0..<frames).map { $0 < start ? 0 : 0.3 * Float(sin(2 * Double.pi * 1000 * Double($0 - start) / 48_000)) }
    let mix = (0..<frames).flatMap { [microphone[$0] + system[$0], microphone[$0] + system[$0]] }
    let sink = try AssetWriterSink(url: url)
    for from in stride(from: 0, to: frames, by: 4800) {
        let to = min(from + 4800, frames)
        try sink.append(pcmBuffer(Array(mix[(2 * from)..<(2 * to)]), sampleRate: 48_000, microphone: Array(microphone[from..<to]), system: Array(system[from..<to])))
    }
    try await sink.finish()
}

@Suite struct RecordingTrackTests {
    @Test func recordingHoldsTheMixAndEachSourceAsItsOwnTrack() async throws {
        let url = try makeTemporaryDirectory().appendingPathComponent("recording.m4a")
        try await writeRecording(url)
        #expect(try await AVURLAsset(url: url).loadTracks(withMediaType: .audio).count == 3)

        let mix = try await decodeTrack(url, index: 0)
        #expect(mix.enabled && mix.channels == 2 && mix.title == "Mix" && mix.sampleRate == 48_000)
        let microphone = try await decodeTrack(url, index: 1)
        #expect(!microphone.enabled && microphone.channels == 1 && microphone.title == "Microphone" && microphone.sampleRate == 48_000)
        #expect(abs(estimateFrequency(Array(microphone.samples[24_000..<120_000]), sampleRate: 48_000) - 440) < 2)
        #expect(abs(microphone.samples[24_000..<120_000].map(abs).max()! - 0.4) < 0.04)
        let system = try await decodeTrack(url, index: 2)
        #expect(!system.enabled && system.channels == 1 && system.title == "System audio")
        #expect(abs(estimateFrequency(Array(system.samples[24_000..<120_000]), sampleRate: 48_000) - 1000) < 2)
        #expect(abs(system.samples[24_000..<120_000].map(abs).max()! - 0.3) < 0.03)
        for track in [mix, microphone, system] { #expect(abs(Double(track.samples.count) / 48_000 - 3) < 0.03) }
    }

    @Test func playersThatKnowOneTrackGetTheMix() async throws {
        // AVAudioFile, like most players and tools, reads the first enabled track.
        let url = try makeTemporaryDirectory().appendingPathComponent("recording.m4a")
        try await writeRecording(url)
        let decoded = try AssetWriterSinkTests.decode(url)
        #expect(decoded.format.channelCount == 2)
        let left = stride(from: 0, to: decoded.samples.count, by: 2).map { decoded.samples[$0] }
        // 440 Hz at 0.4 plus 1 kHz at 0.3: neither source alone reaches 0.6.
        #expect(left[24_000..<120_000].map(abs).max()! > 0.6)
        #expect(try await AVURLAsset(url: url).load(.isPlayable))
    }

    @Test func tracksStartAtTheSameSample() async throws {
        let url = try makeTemporaryDirectory().appendingPathComponent("recording.m4a")
        try await writeRecording(url, seconds: 4, onset: 1.5)
        var onsets: [Int] = []
        for index in 0..<3 {
            let samples = try await decodeTrack(url, index: index).samples
            onsets.append(samples.firstIndex { abs($0) > 0.1 } ?? -1)
        }
        // Lossy coding smears an onset by a few samples; a slipped track would be off by
        // an encoder delay (thousands of samples).
        for onset in onsets { #expect(abs(onset - 72_000) < 100, "onsets \(onsets)") }
        #expect(onsets.max()! - onsets.min()! < 100)
    }

    @Test func sourcesAreFoundOnlyInRecordingsThatCarryThem() async throws {
        let directory = try makeTemporaryDirectory()
        let recording = directory.appendingPathComponent("recording.m4a")
        try await writeRecording(recording)
        let sources = try #require(await RecordingSources.find(in: recording))
        #expect(abs(sources.duration - 3) < 0.03)
        #expect(sources.microphone.trackID != sources.system.trackID)

        // What 0.1.0 and 0.2.0 wrote: one stereo AAC track.
        let old = directory.appendingPathComponent("old.m4a")
        let file = try AVAudioFile(forWriting: old, settings: [
            AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 48_000, AVNumberOfChannelsKey: 2, AVEncoderBitRateKey: 128_000,
        ])
        let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 48_000)!
        buffer.frameLength = 48_000
        try file.write(from: buffer)
        file.close()
        #expect(await RecordingSources.find(in: old) == nil)

        let wav = directory.appendingPathComponent("plain.wav")
        try writeAudio(wav, sampleRate: 16_000, channels: [tone(440, sampleRate: 16_000, seconds: 1)])
        #expect(await RecordingSources.find(in: wav) == nil)
        let text = directory.appendingPathComponent("notes.m4a")
        try Data("not audio".utf8).write(to: text)
        #expect(await RecordingSources.find(in: text) == nil)
        #expect(await RecordingSources.find(in: directory.appendingPathComponent("missing.m4a")) == nil)
    }

    @Test func eachSourceIsReadOnItsOwnAt16kHz() async throws {
        let url = try makeTemporaryDirectory().appendingPathComponent("recording.m4a")
        try await writeRecording(url)
        let sources = try #require(await RecordingSources.find(in: url))
        for (part, frequency) in [(AudioPart.system, 1000.0), (.microphone, 440.0)] {
            let source = try TrackAudioSource(sources, part: part)
            #expect(source.sampleRate == 16_000)
            var samples: [Float] = []
            while let chunk = try source.read() {
                #expect(chunk.format.channelCount == 1 && chunk.format.sampleRate == 16_000)
                samples += UnsafeBufferPointer(start: chunk.floatChannelData![0], count: Int(chunk.frameLength))
            }
            #expect(try source.read() == nil)
            #expect(abs(Double(samples.count) / 16_000 - 3) < 0.05, "\(part): \(samples.count)")
            // The two tones are unrelated, so nothing is taken out of the microphone.
            #expect(abs(estimateFrequency(Array(samples[8000..<40_000]), sampleRate: 16_000) - frequency) < 2)
            #expect(!source.removedEcho)
        }
    }

    @Test func echoIsRemovedFromARealRecordingFile() async throws {
        // Through the whole chain: AAC tracks, decoding at 16 kHz, echo removal.
        let url = try makeTemporaryDirectory().appendingPathComponent("echo.m4a")
        let system16 = speechLike(seconds: 30, seed: 21)
        let noise = speechLike(seconds: 30, seed: 22, burst: 10, pause: 0).map { $0 * 0.002 }
        let microphone16 = zip(echo(of: system16), noise).map(+)
        // 48 kHz by repeating samples: crude, but the same for both tracks.
        let upsample = { (signal: [Float]) in signal.flatMap { [$0, $0, $0] } }
        let system = upsample(system16), microphone = upsample(microphone16)
        let sink = try AssetWriterSink(url: url)
        for from in stride(from: 0, to: system.count, by: 4800) {
            let to = min(from + 4800, system.count)
            let mix = (from..<to).flatMap { [microphone[$0] + system[$0], microphone[$0] + system[$0]] }
            try sink.append(pcmBuffer(mix, sampleRate: 48_000, microphone: Array(microphone[from..<to]), system: Array(system[from..<to])))
        }
        try await sink.finish()

        let sources = try #require(await RecordingSources.find(in: url))
        let source = try TrackAudioSource(sources, part: .microphone)
        var cleaned: [Float] = []
        while let chunk = try source.read() { cleaned += UnsafeBufferPointer(start: chunk.floatChannelData![0], count: Int(chunk.frameLength)) }
        #expect(source.removedEcho)
        #expect(abs(cleaned.count - microphone16.count) < 2048)
        #expect(decibels(power(cleaned) / power(microphone16)) < -15)
    }

    @Test func readerHandsASourceToTheEngineFormat() async throws {
        let url = try makeTemporaryDirectory().appendingPathComponent("recording.m4a")
        try await writeRecording(url)
        let sources = try #require(await RecordingSources.find(in: url))
        let format = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16_000, channels: 1, interleaved: true)!
        let reader = try SpeechAudioReader(source: TrackAudioSource(sources, part: .system), outputFormat: format)
        var frames = 0
        while let chunk = try reader.next() {
            #expect(chunk.format == format)
            frames += Int(chunk.frameLength)
        }
        #expect(abs(Double(frames) / 16_000 - 3) < 0.05)
        #expect(abs(reader.duration - 3) < 0.03)
        #expect(!reader.isDigitalSilence(from: 1, to: 2))
    }
}

@Suite struct CaptureSourcesTests {
    @Test func eachSourceTravelsInItsOwnChannelNextToTheMix() {
        let processor = makeProcessor()
        feed(processor, microphone: [0.1, 0.2], system: [0.5, 0.3, -0.2, -0.4], frames: 2)
        let frames = readFrames(processor.ring)
        // [mix left, mix right, microphone, system (mean of left and right)]
        for (actual, expected) in zip(frames, [0.6, 0.4, 0.1, 0.4, 0.0, -0.2, 0.2, -0.3] as [Float]) { #expect(abs(actual - expected) < 1e-6) }
    }

    @Test func stereoMicrophoneAndMonoSystemAreReducedToMono() {
        let processor = makeProcessor()
        feed(processor, microphone: [0.1, 0.3], microphoneChannels: 2, system: [0.4], systemChannels: 1, frames: 1)
        let frames = readFrames(processor.ring)
        for (actual, expected) in zip(frames, [0.5, 0.7, 0.2, 0.4] as [Float]) { #expect(abs(actual - expected) < 1e-6) }
    }

    @Test func severalMicrophoneStreamsAddUpInTheMicrophoneChannel() {
        let processor = CaptureProcessor(sampleRate: 48_000, layout: .init(microphoneBuffers: 0..<2, systemBuffer: 2))
        feed(processor, streams: [.init(samples: [0.25], channels: 1), .init(samples: [0.125], channels: 1), .init(samples: [0.25, 0.25], channels: 2)])
        #expect(readFrames(processor.ring) == [0.625, 0.625, 0.375, 0.25])
    }

    @Test func insertedSilenceCoversEveryChannelSoTheSourcesStayInStep() {
        let processor = makeProcessor()
        feed(processor, microphone: [0.1], system: [0.2, 0.2], frames: 1, sampleTime: 0)
        feed(processor, microphone: [0.3], system: [0.4, 0.4], frames: 1, sampleTime: 3)
        let frames = readFrames(processor.ring)
        #expect(frames.count == 4 * 4)
        #expect(channel(CaptureFrame.microphone, of: frames) == [0.1, 0, 0, 0.3])
        #expect(channel(CaptureFrame.system, of: frames) == [0.2, 0, 0, 0.4])
    }

    @Test func aSourceLouderThanFullScaleIsLimitedLikeTheMix() {
        let processor = CaptureProcessor(sampleRate: 48_000, layout: .init(microphoneBuffers: 0..<2, systemBuffer: 2))
        feed(processor, streams: [.init(samples: [0.9], channels: 1), .init(samples: [0.9], channels: 1), .init(samples: [0, 0], channels: 2)])
        let frames = readFrames(processor.ring)
        #expect(frames[CaptureFrame.microphone] < 1 && frames[CaptureFrame.microphone] > 0.9)
        #expect(frames[CaptureFrame.system] == 0)
    }

    @Test func rateConversionKeepsAllFourChannels() throws {
        let converter = try RateConverter(inputSampleRate: 44_100)
        let frames = 44_100
        let mix = sine(frequency: 300, sampleRate: 44_100, frames: frames, amplitude: 0.5)
        let microphone = (0..<frames).map { 0.4 * Float(sin(2 * Double.pi * 440 * Double($0) / 44_100)) }
        let system = (0..<frames).map { 0.3 * Float(sin(2 * Double.pi * 1000 * Double($0) / 44_100)) }
        var output = try converter.convert(pcmBuffer(mix, sampleRate: 44_100, microphone: microphone, system: system))
        output += try converter.finish()
        let all = output.flatMap { MeetrecKitTests.frames(of: $0) }
        #expect(abs(all.count / 4 - 48_000) < 64)
        let middle = { (index: Int) in Array(channel(index, of: all)[4800..<43_200]) }
        #expect(abs(estimateFrequency(middle(CaptureFrame.mixLeft), sampleRate: 48_000) - 300) < 2)
        #expect(abs(estimateFrequency(middle(CaptureFrame.microphone), sampleRate: 48_000) - 440) < 2)
        #expect(abs(estimateFrequency(middle(CaptureFrame.system), sampleRate: 48_000) - 1000) < 2)
    }
}

@Suite struct SpeakerTranscriptTests {
    @Test func sentencesOfBothSidesAreInterleavedByTime() {
        var transcript = Transcript()
        transcript.add(result(7, 10, "今日の進捗を確認しましょう。"), speaker: .me)
        transcript.add(result(1, 3, "お疲れ様です。"), speaker: .me)
        transcript.add(result(4, 6, "お疲れ様です。"), speaker: .remote)
        #expect(transcript.text(timestamps: true, speakers: true) == """
            [00:00:01] Me: お疲れ様です。
            [00:00:04] Remote: お疲れ様です。
            [00:00:07] Me: 今日の進捗を確認しましょう。

            """)
        #expect(transcript.text(timestamps: false, speakers: true) == "Me: お疲れ様です。\nRemote: お疲れ様です。\nMe: 今日の進捗を確認しましょう。\n")
        // Without --speakers the order is the same and nothing hints at a speaker.
        #expect(transcript.text(timestamps: false) == "お疲れ様です。\nお疲れ様です。\n今日の進捗を確認しましょう。\n")
        #expect(transcript.lines.map(\.speaker) == [.me, .remote, .me])
    }

    @Test func aLongResultOfOneSideIsSplitAroundWhatTheOtherSideSaid() {
        var transcript = Transcript()
        transcript.add(RecognizedResult(start: 0, end: 20, tokens: [Token("最初の文です。", start: 1, end: 3), Token("ずっと後の文です。", start: 15, end: 18)]), speaker: .me)
        transcript.add(result(6, 9, "間に入ります。"), speaker: .remote)
        #expect(transcript.lines.map(\.text) == ["最初の文です。", "間に入ります。", "ずっと後の文です。"])
    }

    @Test func bothSidesSpeakingAtTheSameMomentAreBothKept() {
        var transcript = Transcript()
        transcript.add(result(2, 5, "同時です。"), speaker: .remote)
        transcript.add(result(2, 5, "同時です。"), speaker: .me)
        // Same range, but another speaker: not a replacement.
        #expect(transcript.lines.map(\.speaker) == [.me, .remote])
        // The same range from the same speaker still replaces.
        transcript.add(result(2, 5, "言い直しです。"), speaker: .me)
        #expect(transcript.lines.map(\.text) == ["言い直しです。", "同時です。"])
    }

    @Test func noSpeakerIsNamedWhenTheAudioWasRecognisedAsAWhole() {
        var transcript = Transcript()
        transcript.add(result(0, 2, "誰の声かはわかりません。"))
        #expect(transcript.text(timestamps: true, speakers: true) == "[00:00:00] 誰の声かはわかりません。\n")
        #expect(transcript.lines.first?.speaker == nil)
    }

    @Test func labelsNeverNameAPerson() {
        #expect(Speaker.allCases.map(\.label) == ["Me", "Remote"])
        #expect(Speaker.allCases.map(\.rawValue) == ["me", "remote"])
    }

    @Test func sentencesEndWhereTheirLastPieceEnds() {
        var transcript = Transcript()
        transcript.add(RecognizedResult(start: 0, end: 12, tokens: [
            Token("First", start: 1, end: 1.4), Token(" one.", start: 1.4, end: 2.1), Token(" Second", start: 5, end: 5.5), Token(" one.", start: 5.5, end: 6.25),
        ]))
        #expect(transcript.lines == [.init(start: 1, end: 2.1, text: "First one."), .init(start: 5, end: 6.25, text: "Second one.")])
    }

    @Test func endTimesFallBackAndNeverPrecedeTheStart() {
        var transcript = Transcript()
        transcript.add(RecognizedResult(start: 3, end: 9, tokens: [Token("One.", start: 4), Token(" Two.", start: 6), Token(" Three.", start: 8, end: 7)]))
        // No end: until the next sentence; an end before the start: the start.
        #expect(transcript.lines.map(\.end) == [6, 8, 8])
        transcript = Transcript()
        transcript.add(RecognizedResult(start: 3, end: .infinity, tokens: [Token("Only.", start: 4, end: .nan)]))
        #expect(transcript.lines == [.init(start: 4, end: 4, text: "Only.")])
    }
}

@Suite struct TranscriptFormatTests {
    static func sample() -> Transcript {
        var transcript = Transcript()
        transcript.add(RecognizedResult(start: 1, end: 3.5, tokens: [Token("お疲れ様です。", start: 1.234, end: 3.4567)]), speaker: .me)
        transcript.add(RecognizedResult(start: 4, end: 7, tokens: [Token("A \"quote\" / and a \\ backslash", start: 4.0, end: 6.0)]), speaker: .remote)
        return transcript
    }

    @Test func jsonCarriesTimesTextAndLanguage() throws {
        let text = TranscriptFormat.json.render(Self.sample(), options: .init(speakers: true, language: "ja-JP", duration: 7.5004))
        #expect(text.hasSuffix("}\n"))
        let object = try #require(try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
        #expect(Set(object.keys) == ["language", "duration", "segments"])
        #expect(object["language"] as? String == "ja-JP")
        #expect(object["duration"] as? Double == 7.5)
        let segments = try #require(object["segments"] as? [[String: Any]])
        #expect(segments.count == 2)
        #expect(segments[0]["start"] as? Double == 1.234 && segments[0]["end"] as? Double == 3.457)
        #expect(segments[0]["speaker"] as? String == "me" && segments[0]["text"] as? String == "お疲れ様です。")
        #expect(segments[1]["speaker"] as? String == "remote" && segments[1]["text"] as? String == "A \"quote\" / and a \\ backslash")
        // Readable by people too: slashes are not escaped, Japanese is not turned into \u codes.
        #expect(text.contains("お疲れ様です。") && text.contains(#"A \"quote\" / and a \\ backslash"#))
    }

    @Test func jsonNamesSpeakersOnlyOnRequest() throws {
        let text = TranscriptFormat.json.render(Self.sample(), options: .init())
        let object = try #require(try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
        let segments = try #require(object["segments"] as? [[String: Any]])
        #expect(segments.allSatisfy { Set($0.keys) == ["start", "end", "text"] })
    }

    @Test func emptyTranscriptIsStillValidJSONAndAnEmptySubtitleFile() throws {
        let text = TranscriptFormat.json.render(Transcript(), options: .init(duration: 12))
        let object = try #require(try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
        #expect((object["segments"] as? [Any])?.isEmpty == true && object["duration"] as? Double == 12)
        #expect(TranscriptFormat.srt.render(Transcript(), options: .init()) == "")
        #expect(TranscriptFormat.txt.render(Transcript(), options: .init(timestamps: true, speakers: true)) == "")
    }

    @Test func jsonSurvivesTimesThatAreNotNumbers() throws {
        var transcript = Transcript()
        transcript.add(RecognizedResult(start: .nan, end: .infinity, tokens: [Token("a.", start: .nan, end: -.infinity)]))
        for duration in [Double.zero, .infinity, -.infinity, .nan, .greatestFiniteMagnitude] {
            let text = TranscriptFormat.json.render(transcript, options: .init(duration: duration))
            let object = try #require(try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
            let segment = try #require((object["segments"] as? [[String: Any]])?.first)
            #expect(segment["start"] as? Double == 0 && segment["text"] as? String == "a.")
            #expect((object["duration"] as? Double)?.isFinite == true)
        }
    }

    @Test func srtIsNumberedCuesWithMillisecondTimes() {
        let text = TranscriptFormat.srt.render(Self.sample(), options: .init(speakers: true))
        #expect(text == """
            1
            00:00:01,234 --> 00:00:03,457
            Me: お疲れ様です。

            2
            00:00:04,000 --> 00:00:06,000
            Remote: A "quote" / and a \\ backslash


            """)
        #expect(TranscriptFormat.srt.render(Self.sample(), options: .init()).contains("\n00:00:01,234 --> 00:00:03,457\nお疲れ様です。\n\n"))
    }

    @Test func srtCuesAlwaysLastAndStayInOrder() throws {
        var transcript = Transcript()
        transcript.add(RecognizedResult(start: 3600, end: 3600, tokens: [Token("One.", start: 3600.5), Token(" Two.", start: 3600.5)]))
        let text = TranscriptFormat.srt.render(transcript, options: .init())
        let pattern = /(\d+)\n(\d\d):(\d\d):(\d\d),(\d\d\d) --> (\d\d):(\d\d):(\d\d),(\d\d\d)\n.+\n\n/
        let cues = text.matches(of: pattern)
        #expect(cues.count == 2 && cues.map { Int($0.1)! } == [1, 2])
        #expect(cues.map(\.0).joined() == text)
        #expect(text.contains("01:00:00,500 --> 01:00:01,000"))
    }

    @Test func srtTimeRoundsAndClamps() {
        #expect(TranscriptFormat.srtTime(0) == "00:00:00,000")
        #expect(TranscriptFormat.srtTime(59.9996) == "00:01:00,000")
        #expect(TranscriptFormat.srtTime(3661.0625) == "01:01:01,063" || TranscriptFormat.srtTime(3661.0625) == "01:01:01,062")
        #expect(TranscriptFormat.srtTime(-5) == "00:00:00,000")
        #expect(TranscriptFormat.srtTime(.nan) == "00:00:00,000")
        #expect(TranscriptFormat.srtTime(.infinity) == "00:00:00,000")
        #expect(TranscriptFormat.srtTime(1e12) == "99:59:59,000")
    }

    @Test func extensionsFollowTheFormat() {
        #expect(TranscriptFormat.allCases.map(\.fileExtension) == ["txt", "json", "srt"])
        #expect(TranscriptOutput.candidate(forAudio: "/a/会議 1.m4a", index: 1, fileExtension: "srt") == "/a/会議 1.srt")
        #expect(TranscriptOutput.candidate(forAudio: "/a/会議 1.m4a", index: 3, fileExtension: "json") == "/a/会議 1-3.json")
        #expect(TranscriptOutput.candidate(forAudio: "/a/b.m4a", index: 1) == "/a/b.txt")
    }
}

@Suite struct SourceTranscribeRunTests {
    typealias Fixture = TranscribeRunTests.Fixture

    static func engine() -> FakeEngine {
        let engine = FakeEngine([.event(.started(duration: 60))])
        engine.perPart.withLock {
            $0[.microphone] = [result(1, 3, "お疲れ様です。"), result(7, 9, "始めましょう。")]
            $0[.system] = [result(4, 6, "お疲れ様です。")]
            $0[.whole] = [result(1, 9, "全部まとめてです。")]
        }
        return engine
    }

    @Test func recordingWithSourcesIsRecognisedSideBySide() async throws {
        let fixture = try Fixture()
        let engine = Self.engine()
        let printed = Mutex<[String]>([])
        let code = try await TranscribeRun.run(
            fileArgument: fixture.audio.path, language: "ja-JP", timestamps: true, toStandardOutput: true, speakers: true,
            engine: engine, hasSourceTracks: { _ in true }, watchSignals: { _ in nil },
            writeStandardOutput: { text in printed.withLock { $0.append(text) }; return 0 })
        #expect(code == 0)
        #expect(engine.parts.withLock { $0 } == [.microphone, .system])
        #expect(printed.withLock { $0 } == ["[00:00:01] Me: お疲れ様です。\n[00:00:04] Remote: お疲れ様です。\n[00:00:07] Me: 始めましょう。\n"])
    }

    @Test func withoutSpeakersTheSidesAreStillRecognisedSeparatelyButNotNamed() async throws {
        let fixture = try Fixture()
        let engine = Self.engine()
        let code = try await TranscribeRun.run(
            fileArgument: fixture.audio.path, language: "ja-JP", timestamps: false, toStandardOutput: false,
            engine: engine, hasSourceTracks: { _ in true }, watchSignals: { _ in nil })
        #expect(code == 0)
        #expect(engine.parts.withLock { $0 } == [.microphone, .system])
        #expect(try String(contentsOf: fixture.directory.appendingPathComponent("meeting.txt"), encoding: .utf8) == "お疲れ様です。\nお疲れ様です。\n始めましょう。\n")
    }

    @Test func otherAudioIsRecognisedAsAWholeAsBefore() async throws {
        let fixture = try Fixture()
        let engine = Self.engine()
        let code = try await TranscribeRun.run(
            fileArgument: fixture.audio.path, language: "ja-JP", timestamps: false, toStandardOutput: false,
            engine: engine, watchSignals: { _ in nil })
        #expect(code == 0)
        // A real check of the file: a WAV has no source tracks.
        #expect(engine.parts.withLock { $0 } == [.whole])
        #expect(try String(contentsOf: fixture.directory.appendingPathComponent("meeting.txt"), encoding: .utf8) == "全部まとめてです。\n")
    }

    @Test func speakersCannotBeNamedWithoutSourceTracks() async throws {
        let fixture = try Fixture()
        let engine = Self.engine()
        await #expect(throws: MeetrecError.noSourceTracks(fixture.audio.path)) {
            try await TranscribeRun.run(
                fileArgument: fixture.audio.path, language: "ja-JP", timestamps: false, toStandardOutput: false, speakers: true,
                engine: engine, watchSignals: { _ in nil })
        }
        #expect(engine.parts.withLock { $0 }.isEmpty)
        #expect(fixture.files == ["meeting.wav"])
        #expect(MeetrecError.noSourceTracks("x").exitCode == 65)
        #expect(MeetrecError.noSourceTracks("x").hint.contains("without --speakers"))
    }

    @Test(arguments: [TranscriptFormat.json, .srt])
    func otherFormatsAreSavedUnderTheirOwnExtension(format: TranscriptFormat) async throws {
        let fixture = try Fixture()
        for expected in ["meeting.\(format.rawValue)", "meeting-2.\(format.rawValue)"] {
            let code = try await TranscribeRun.run(
                fileArgument: fixture.audio.path, language: "en-US", timestamps: false, toStandardOutput: false, speakers: true, format: format,
                engine: Self.engine(), hasSourceTracks: { _ in true }, watchSignals: { _ in nil })
            #expect(code == 0)
            #expect(fixture.files.contains(expected))
        }
        #expect(fixture.files.count == 3)
        let text = try String(contentsOf: fixture.directory.appendingPathComponent("meeting.\(format.rawValue)"), encoding: .utf8)
        if format == .json {
            let object = try #require(try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
            #expect(object["language"] as? String == "en-US" && object["duration"] as? Double == 60)
            #expect((object["segments"] as? [[String: Any]])?.map { $0["speaker"] as? String } == ["me", "remote", "me"])
        } else {
            #expect(text.hasPrefix("1\n00:00:01,000 --> 00:00:03,000\nMe: お疲れ様です。\n\n2\n00:00:04,000"))
        }
    }

    @Test func aFailureInTheSecondSourceSavesNothing() async throws {
        let fixture = try Fixture()
        final class FailsOnSystem: TranscriptionEngine, Sendable {
            func transcribe(_ audio: URL, part: AudioPart, language: String, report: @escaping @Sendable (TranscriptionEvent) -> Void) async throws {
                report(.started(duration: 10))
                if part == .system { throw MeetrecError.transcriptionFailed("boom") }
                report(.result(result(0, 5, "前半だけです。")))
            }
        }
        await #expect(throws: MeetrecError.transcriptionFailed("boom")) {
            try await TranscribeRun.run(
                fileArgument: fixture.audio.path, language: "ja-JP", timestamps: false, toStandardOutput: false,
                engine: FailsOnSystem(), hasSourceTracks: { _ in true }, watchSignals: { _ in nil },
                writeStandardOutput: { _ in Issue.record("nothing may be printed"); return 0 })
        }
        #expect(fixture.files == ["meeting.wav"])
    }

    @Test func cancellingDuringTheSecondSourceSavesNothing() async throws {
        let fixture = try Fixture()
        let hook = SignalHook()
        final class HangsOnSystem: TranscriptionEngine, Sendable {
            let reached = Mutex(false)
            func transcribe(_ audio: URL, part: AudioPart, language: String, report: @escaping @Sendable (TranscriptionEvent) -> Void) async throws {
                report(.started(duration: 10))
                report(.result(result(0, 5, "話しました。")))
                guard part == .system else { return }
                reached.withLock { $0 = true }
                try await Task.sleep(for: .seconds(60))
            }
        }
        let engine = HangsOnSystem()
        let run = Task {
            try await TranscribeRun.run(
                fileArgument: fixture.audio.path, language: "ja-JP", timestamps: false, toStandardOutput: false,
                engine: engine, hasSourceTracks: { _ in true }, watchSignals: hook.install)
        }
        #expect(await eventually { engine.reached.withLock { $0 } })
        hook.send(SIGTERM)
        #expect(try await run.value == 128 + SIGTERM)
        #expect(fixture.files == ["meeting.wav"])
    }

    @Test func aSignalWhileTheFileIsStillBeingCheckedCancelsBeforeAnythingIsRecognised() async throws {
        let fixture = try Fixture()
        let hook = SignalHook()
        let engine = Self.engine()
        let code = try await TranscribeRun.run(
            fileArgument: fixture.audio.path, language: "ja-JP", timestamps: false, toStandardOutput: false,
            engine: engine, hasSourceTracks: { _ in hook.send(SIGINT); return true }, watchSignals: hook.install)
        #expect(code == 128 + SIGINT)
        #expect(engine.calls.withLock { $0.isEmpty })
        #expect(fixture.files == ["meeting.wav"])
    }

    @Test func progressCountsBothSources() {
        // One source of a 100 s recording done, the other at 50 s: three quarters.
        #expect(TranscribeRun.statusLine(done: (100 + 50) / 2, duration: 100, elapsed: "00:00:02").contains("(75%)"))
    }
}

@Suite struct NewArgumentTests {
    @Test func speakersFormatAndAutoTranscribeParse() throws {
        var command = try MeetrecCommand.parse(["-t", "a.m4a", "--speakers", "--timestamps", "--format", "srt"])
        #expect(command.speakers && command.timestamps && command.format == .srt && !command.autoTranscribe)
        command = try MeetrecCommand.parse(["-t", "a.m4a"])
        #expect(!command.speakers && command.format == nil)
        command = try MeetrecCommand.parse(["--auto-transcribe"])
        #expect(command.autoTranscribe && command.directory == nil && command.transcribe == nil)
        command = try MeetrecCommand.parse(["~/Documents/meetings", "--auto-transcribe", "--speakers", "--format", "json", "--lang", "en-US", "--timestamps", "--stdout"])
        #expect(command.autoTranscribe && command.directory == "~/Documents/meetings" && command.speakers && command.format == .json && command.lang == "en-US" && command.stdout)
    }

    @Test func recordingAloneStillTakesNoTranscriptOptions() throws {
        let command = try MeetrecCommand.parse([])
        #expect(!command.autoTranscribe && !command.speakers && command.format == nil)
        #expect(try MeetrecCommand.parse(["dir"]).directory == "dir")
    }

    @Test(arguments: [
        ["--speakers"], ["--format", "json"], ["dir", "--speakers"], ["dir", "--format", "srt"],
        ["-t", "a.m4a", "--auto-transcribe"], ["-t", "a.m4a", "--format", "xml"], ["-t", "a.m4a", "--format"], ["--auto-transcribe", "--format", "TXT"],
        ["--auto-transcribe", "--lang", " "],
    ])
    func misuseIsRejected(arguments: [String]) {
        do {
            _ = try MeetrecCommand.parse(arguments)
            Issue.record("expected a parse error for \(arguments)")
        } catch {
            #expect(MeetrecCommand.exitCode(for: error) == .validationFailure)
        }
    }

    @Test func helpExplainsTheNewOptions() {
        let help = MeetrecCommand.helpMessage()
        for expected in ["--auto-transcribe", "--speakers", "--format <format>", "txt, json or srt", "\"Me\"", "\"Remote\""] {
            #expect(help.contains(expected), "missing \(expected)")
        }
        #expect(!help.contains("--engine"))
    }
}

@Suite struct AutoTranscribeTests {
    private static func run(_ recording: RecordingRun.Outcome, auto: Bool = true, result: Result<Int32, MeetrecError> = .success(0)) async throws -> (code: Int32, asked: [String]) {
        let asked = Mutex<[String]>([])
        let code = try await MeetrecCommand.afterRecording(recording, autoTranscribe: auto) { (file) throws(MeetrecError) in
            asked.withLock { $0.append(file) }
            return try result.get()
        }
        return (code, asked.withLock { $0 })
    }

    @Test func savedRecordingIsTranscribed() async throws {
        let outcome = try await Self.run(.init(code: 0, saved: "/rec/会議 1.m4a"))
        #expect(outcome.code == 0 && outcome.asked == ["/rec/会議 1.m4a"])
    }

    @Test func nothingIsTranscribedUnlessAsked() async throws {
        let outcome = try await Self.run(.init(code: 0, saved: "/rec/a.m4a"), auto: false)
        #expect(outcome.code == 0 && outcome.asked.isEmpty)
    }

    @Test func nothingIsTranscribedWhenNothingWasSaved() async throws {
        let outcome = try await Self.run(.init(code: 130, saved: nil))
        #expect(outcome.code == 130 && outcome.asked.isEmpty)
    }

    @Test func aFailedOrCancelledTranscriptIsReportedButTheRecordingStands() async throws {
        var outcome = try await Self.run(.init(code: 0, saved: "/rec/a.m4a"), result: .failure(.unsupportedLanguage("tlh", supported: [])))
        #expect(outcome.code == 69 && outcome.asked == ["/rec/a.m4a"])
        outcome = try await Self.run(.init(code: 0, saved: "/rec/a.m4a"), result: .success(130))
        #expect(outcome.code == 130)
    }

    @Test func aPartialRecordingIsTranscribedAndKeepsItsOwnExitCode() async throws {
        var outcome = try await Self.run(.init(code: 69, saved: "/rec/a.m4a"))
        #expect(outcome.code == 69 && outcome.asked == ["/rec/a.m4a"])
        outcome = try await Self.run(.init(code: 69, saved: "/rec/a.m4a"), result: .failure(.transcriptionFailed("x")))
        #expect(outcome.code == 69)
    }

    @Test func pathsInTheHintCanBePastedIntoAShell() {
        #expect(MeetrecCommand.shellQuoted("/Users/me/rec/2026-12-04_10-00-00.m4a") == "/Users/me/rec/2026-12-04_10-00-00.m4a")
        #expect(MeetrecCommand.shellQuoted("/rec/会議 メモ.m4a") == "'/rec/会議 メモ.m4a'")
        #expect(MeetrecCommand.shellQuoted("/rec/it's.m4a") == "'/rec/it'\\''s.m4a'")
        #expect(MeetrecCommand.shellQuoted("") == "''")
    }
}

@Suite(.serialized) struct SignalHandoverTests {
    @Test func aSignalGoesOnceToWhoeverWatchesAtThatMoment() async {
        let first = Mutex(0), second = Mutex(0)
        let watcher = SignalWatcher(signals: [SIGUSR1]) { _ in first.withLock { $0 += 1 } }
        kill(getpid(), SIGUSR1)
        #expect(await eventually { first.withLock { $0 } == 1 })
        watcher.setHandler { _ in second.withLock { $0 += 1 } }
        kill(getpid(), SIGUSR1)
        #expect(await eventually { second.withLock { $0 } == 1 })
        #expect(first.withLock { $0 } == 1)
        withExtendedLifetime(watcher) {}
    }
}
