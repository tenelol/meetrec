import CoreAudio
import Foundation
import Testing
@testable import MeetrecKit

@Suite struct MixerTests {
    @Test func softClipIsIdentityBelowKnee() {
        for value: Float in [0, 0.001, -0.3, 0.5, -0.8, 0.8] {
            #expect(Mixer.softClip(value) == value)
        }
    }

    @Test func softClipNeverReachesFullScale() {
        for value: Float in [0.81, 1, 1.5, 2, 10, 1e6, .greatestFiniteMagnitude, .infinity] {
            #expect(Mixer.softClip(value) < 1)
            #expect(Mixer.softClip(-value) > -1)
            #expect(Mixer.softClip(value) >= Mixer.clipKnee)
        }
        #expect(Mixer.softClip(.nan) == 0)
    }

    @Test func softClipIsMonotonicAndSymmetric() {
        var previous: Float = -2
        for step in 0...400 {
            let input = Float(step) / 100
            let output = Mixer.softClip(input)
            #expect(output >= previous)
            #expect(Mixer.softClip(-input) == -output)
            previous = output
        }
    }

    @Test func accumulateMapsChannels() {
        // Frames are [mix left, mix right, microphone, system].
        var output = [Float](repeating: 0, count: 8)
        Mixer.accumulate([0.1, 0.2], channels: 1, frames: 2, intoFrames: &output, sourceChannel: CaptureFrame.microphone)
        #expect(output == [0.1, 0.1, 0.1, 0, 0.2, 0.2, 0.2, 0])
        Mixer.accumulate([0.5, -0.5, 0.25, -0.75], channels: 2, frames: 2, intoFrames: &output, sourceChannel: CaptureFrame.system)
        for (actual, expected) in zip(output, [0.6, -0.4, 0.1, 0, 0.45, -0.55, 0.2, -0.25] as [Float]) { #expect(abs(actual - expected) < 1e-6) }
        // More than two channels: first two are L/R, the rest are ignored.
        var surround = [Float](repeating: 0, count: 4)
        Mixer.accumulate([0.1, 0.3, 0.9, 0.9], channels: 4, frames: 1, intoFrames: &surround, sourceChannel: CaptureFrame.system)
        #expect(surround == [0.1, 0.3, 0, 0.2])
        Mixer.accumulate([0.5], channels: 0, frames: 1, intoFrames: &surround, sourceChannel: CaptureFrame.system)
        #expect(surround == [0.1, 0.3, 0, 0.2])
    }
}

@Suite struct TimelineGapTests {
    @Test func noExpectationMeansNoGap() {
        #expect(TimelineGap.missingFrames(expected: nil, actual: 1000, maxFrames: 96_000) == 0)
    }

    @Test func contiguousTimestampsHaveNoGap() {
        #expect(TimelineGap.missingFrames(expected: 512, actual: 512, maxFrames: 96_000) == 0)
        #expect(TimelineGap.missingFrames(expected: 512, actual: 512.3, maxFrames: 96_000) == 0)
    }

    @Test func forwardJumpIsReported() {
        #expect(TimelineGap.missingFrames(expected: 512, actual: 1024, maxFrames: 96_000) == 512)
        #expect(TimelineGap.missingFrames(expected: 0, actual: 96_000, maxFrames: 96_000) == 96_000)
    }

    @Test func backwardOrHugeJumpIsTreatedAsClockReset() {
        #expect(TimelineGap.missingFrames(expected: 512, actual: 0, maxFrames: 96_000) == 0)
        #expect(TimelineGap.missingFrames(expected: 0, actual: 96_001, maxFrames: 96_000) == 0)
        #expect(TimelineGap.missingFrames(expected: 0, actual: 1e12, maxFrames: 96_000) == 0)
    }
}

@Suite struct FrameRingBufferTests {
    @Test func readsBackWhatWasWritten() {
        let ring = FrameRingBuffer(capacityFrames: 8, channels: 2)
        #expect(ring.write([1, 2, 3, 4, 5, 6], count: 3) == 3)
        #expect(ring.availableFrames == 3)
        #expect(readAll(ring) == [1, 2, 3, 4, 5, 6])
        #expect(ring.availableFrames == 0)
    }

    @Test func wrapsAroundWithoutCorruption() {
        let ring = FrameRingBuffer(capacityFrames: 4, channels: 2)
        var next: Float = 0
        var expected: Float = 0
        for _ in 0..<1000 {
            let chunk = (0..<6).map { _ -> Float in next += 1; return next }
            #expect(ring.write(chunk, count: 3) == 3)
            for value in readAll(ring) {
                expected += 1
                #expect(value == expected)
            }
        }
    }

    @Test func rejectsFramesThatDoNotFit() {
        let ring = FrameRingBuffer(capacityFrames: 4, channels: 2)
        #expect(ring.write([Float](repeating: 1, count: 12), count: 6) == 4)
        #expect(ring.write([9, 9], count: 1) == 0)
        #expect(ring.writeSilence(count: 1) == 0)
        #expect(readAll(ring) == [Float](repeating: 1, count: 8))
        #expect(ring.writeSilence(count: 10) == 4)
        #expect(readAll(ring) == [Float](repeating: 0, count: 8))
    }

    @Test func partialReadKeepsTheRest() {
        let ring = FrameRingBuffer(capacityFrames: 4, channels: 2)
        ring.write([1, 1, 2, 2, 3, 3], count: 3)
        var output = [Float](repeating: 0, count: 4)
        #expect(ring.read(into: &output, maxFrames: 2) == 2)
        #expect(output == [1, 1, 2, 2])
        #expect(readAll(ring) == [3, 3])
    }

    /// Producer and consumer on different threads must never lose, duplicate or reorder frames.
    @Test func concurrentProducerAndConsumerPreserveOrder() async {
        let ring = FrameRingBuffer(capacityFrames: 256, channels: 2)
        let total = 400_000
        let producer = Task.detached {
            var next = 0
            var chunk = [Float](repeating: 0, count: 64 * 2)
            while next < total {
                let count = min(64, total - next)
                for index in 0..<count {
                    chunk[2 * index] = Float(next + index)
                    chunk[2 * index + 1] = -Float(next + index)
                }
                var offset = 0
                while offset < count {
                    offset += chunk.withUnsafeBufferPointer { ring.write($0.baseAddress! + offset * 2, count: count - offset) }
                }
                next += count
            }
        }
        var expected = 0
        var mismatches = 0
        var output = [Float](repeating: 0, count: 100 * 2)
        while expected < total {
            let frames = output.withUnsafeMutableBufferPointer { ring.read(into: $0.baseAddress!, maxFrames: 100) }
            for index in 0..<frames {
                if output[2 * index] != Float(expected) || output[2 * index + 1] != -Float(expected) { mismatches += 1 }
                expected += 1
            }
        }
        await producer.value
        #expect(mismatches == 0)
        #expect(ring.availableFrames == 0)
    }
}

@Suite struct CaptureProcessorTests {
    @Test func mixesMonoMicrophoneWithStereoSystemAudio() {
        let processor = makeProcessor()
        feed(processor, microphone: [0.1, 0.2], system: [0.3, -0.3, 0.4, -0.4], frames: 2)
        let mixed = readAll(processor.ring)
        let expected: [Float] = [0.4, -0.2, 0.6, -0.2]
        for (a, b) in zip(mixed, expected) { #expect(abs(a - b) < 1e-6) }
        #expect(mixed.count == 4)
        #expect(processor.callbacks == 1)
        #expect(processor.microphonePeak == 0.2)
        #expect(processor.systemPeak == 0.4)
    }

    @Test func mixesStereoMicrophoneWithMonoSystemAudio() {
        let processor = makeProcessor()
        feed(processor, microphone: [0.1, 0.2], microphoneChannels: 2, system: [0.3], systemChannels: 1, frames: 1)
        let mixed = readAll(processor.ring)
        #expect(abs(mixed[0] - 0.4) < 1e-6 && abs(mixed[1] - 0.5) < 1e-6)
    }

    @Test func silenceStaysExactlySilent() {
        let processor = makeProcessor()
        feed(processor, microphone: .init(repeating: 0, count: 512), system: .init(repeating: 0, count: 1024), frames: 512)
        #expect(readAll(processor.ring) == [Float](repeating: 0, count: 1024))
        #expect(processor.systemPeak == 0 && processor.microphonePeak == 0)
    }

    @Test func eachSourceIsAudibleOnItsOwn() {
        let processor = makeProcessor()
        feed(processor, microphone: [0.5], system: [0, 0], frames: 1)
        feed(processor, microphone: [0], system: [0.25, -0.25], frames: 1)
        #expect(readAll(processor.ring) == [0.5, 0.5, 0.25, -0.25])
    }

    @Test func missingBufferIsTreatedAsSilence() {
        let processor = makeProcessor()
        feed(processor, microphone: nil, system: [0.25, 0.5], frames: 1)
        feed(processor, microphone: [0.5], system: nil, frames: 1)
        #expect(readAll(processor.ring) == [0.25, 0.5, 0.5, 0.5])
    }

    @Test func fullScaleSourcesDoNotClip() {
        let processor = makeProcessor()
        let frames = 4800
        let tone = sine(frequency: 1000, sampleRate: 48_000, frames: frames, amplitude: 1, channels: 2)
        let microphone = sine(frequency: 1000, sampleRate: 48_000, frames: frames, amplitude: 1, channels: 1)
        feed(processor, microphone: microphone, system: tone, frames: frames)
        let mixed = readAll(processor.ring)
        #expect(mixed.count == frames * 2)
        let peak = mixed.map(abs).max()!
        #expect(peak < 1)
        #expect(peak > 0.9)
        // No hard clipping: there must not be runs of identical extreme samples.
        var flatRuns = 0
        for index in stride(from: 2, to: mixed.count, by: 2) where abs(mixed[index]) > 0.99 && mixed[index] == mixed[index - 2] {
            flatRuns += 1
        }
        #expect(flatRuns == 0)
    }

    @Test func quietMixIsBitExactSum() {
        let processor = makeProcessor()
        let frames = 480
        let system = sine(frequency: 440, sampleRate: 48_000, frames: frames, amplitude: 0.3)
        let microphone = sine(frequency: 880, sampleRate: 48_000, frames: frames, amplitude: 0.3, channels: 1)
        feed(processor, microphone: microphone, system: system, frames: frames)
        let mixed = readAll(processor.ring)
        for frame in 0..<frames {
            #expect(mixed[2 * frame] == system[2 * frame] + microphone[frame])
        }
    }

    @Test func largeCallbackIsProcessedInChunks() {
        let processor = makeProcessor()
        let frames = 10_000  // larger than the internal scratch buffer
        let microphone = (0..<frames).map { Float($0) / 100_000 }
        feed(processor, microphone: microphone, system: .init(repeating: 0, count: frames * 2), frames: frames)
        let mixed = readAll(processor.ring)
        #expect(mixed.count == frames * 2)
        for frame in stride(from: 0, to: frames, by: 997) { #expect(mixed[2 * frame] == microphone[frame]) }
    }

    @Test func mismatchedFrameCountsUseTheShorterBuffer() {
        let processor = makeProcessor()
        let list = AudioBufferList.allocate(maximumBuffers: 2)
        defer { list.unsafeMutablePointer.deallocate() }
        var microphone: [Float] = [0.1, 0.1, 0.1]
        var system: [Float] = [0.2, 0.2, 0.2, 0.2]
        microphone.withUnsafeMutableBytes { mic in
            system.withUnsafeMutableBytes { sys in
                list[0] = AudioBuffer(mNumberChannels: 1, mDataByteSize: 12, mData: mic.baseAddress)
                list[1] = AudioBuffer(mNumberChannels: 2, mDataByteSize: 16, mData: sys.baseAddress)
                processor.process(list.unsafePointer, sampleTime: nil)
            }
        }
        #expect(processor.ring.availableFrames == 2)
    }

    @Test func contiguousTimestampsAddNoPadding() {
        let processor = makeProcessor()
        for cycle in 0..<10 {
            feed(processor, microphone: .init(repeating: 0.1, count: 512), system: .init(repeating: 0, count: 1024), frames: 512, sampleTime: Double(cycle * 512))
        }
        #expect(processor.ring.availableFrames == 5120)
        #expect(processor.paddedFrames == 0)
    }

    @Test func skippedCycleIsFilledWithSilenceAtTheRightPosition() {
        let processor = makeProcessor()
        feed(processor, microphone: [0.1, 0.1], system: [0, 0, 0, 0], frames: 2, sampleTime: 1000)
        // The device skipped 3 frames: 1002...1004 are missing.
        feed(processor, microphone: [0.2, 0.2], system: [0, 0, 0, 0], frames: 2, sampleTime: 1005)
        #expect(readAll(processor.ring) == [0.1, 0.1, 0.1, 0.1, 0, 0, 0, 0, 0, 0, 0.2, 0.2, 0.2, 0.2])
        #expect(processor.paddedFrames == 3)
    }

    @Test func clockResetDoesNotPad() {
        let processor = makeProcessor()
        feed(processor, microphone: [0.1], system: [0, 0], frames: 1, sampleTime: 5000)
        feed(processor, microphone: [0.1], system: [0, 0], frames: 1, sampleTime: 0)
        feed(processor, microphone: [0.1], system: [0, 0], frames: 1, sampleTime: 1e9)
        // After a reset the timeline continues from the new clock.
        feed(processor, microphone: [0.1], system: [0, 0], frames: 1, sampleTime: 1e9 + 1)
        #expect(processor.ring.availableFrames == 4)
        #expect(processor.paddedFrames == 0)
    }

    /// A cycle without a valid timestamp still advances the timeline by its length.
    @Test func cycleWithoutTimestampIsAssumedContiguous() {
        let processor = makeProcessor()
        let microphone = [Float](repeating: 0.1, count: 512), system = [Float](repeating: 0, count: 1024)
        feed(processor, microphone: microphone, system: system, frames: 512, sampleTime: 100)
        feed(processor, microphone: microphone, system: system, frames: 512, sampleTime: nil)
        feed(processor, microphone: microphone, system: system, frames: 512, sampleTime: 1124)
        #expect(processor.ring.availableFrames == 1536)
        #expect(processor.paddedFrames == 0)
        // A real gap after the untimed cycle is still detected.
        feed(processor, microphone: microphone, system: system, frames: 512, sampleTime: 1636 + 100)
        #expect(processor.paddedFrames == 100)
    }

    /// Core Audio reports a dropped-out stream as a null pointer with zero bytes.
    @Test func emptyBufferDoesNotDiscardTheOtherSource() {
        let processor = makeProcessor()
        feed(processor, streams: [.init(samples: nil, channels: 1), .init(samples: [0.25, 0.5, 0.25, 0.5], channels: 2)])
        feed(processor, streams: [.init(samples: [0.5, 0.5], channels: 1), .init(samples: nil, channels: 2)])
        #expect(readAll(processor.ring) == [0.25, 0.5, 0.25, 0.5, 0.5, 0.5, 0.5, 0.5])
        feed(processor, streams: [.init(samples: nil, channels: 1), .init(samples: nil, channels: 2)])
        #expect(processor.ring.availableFrames == 0)
    }

    /// A buffer can also arrive with a valid pointer but no bytes.
    @Test func zeroLengthBufferDoesNotDiscardTheOtherSource() {
        let processor = makeProcessor()
        feed(processor, streams: [.init(samples: [], channels: 1), .init(samples: [0.25, 0.5], channels: 2)])
        #expect(readAll(processor.ring) == [0.25, 0.5])
        #expect(processor.callbacks == 1)
    }

    /// The recorder treats the first callback as "audio is flowing", so empty cycles must not count.
    @Test func cycleWithoutAnyFramesIsNotCountedAsAudio() {
        let processor = makeProcessor()
        feed(processor, streams: [.init(samples: [], channels: 1), .init(samples: [], channels: 2)])
        feed(processor, streams: [.init(samples: nil, channels: 1), .init(samples: nil, channels: 2)])
        #expect(processor.callbacks == 0 && processor.ring.availableFrames == 0)
    }

    @Test func everyMicrophoneStreamIsMixed() {
        let processor = CaptureProcessor(sampleRate: 48_000, layout: .init(microphoneBuffers: 0..<2, systemBuffer: 2))
        feed(processor, streams: [.init(samples: [0.125], channels: 1), .init(samples: [0.25], channels: 1), .init(samples: [0.25, 0], channels: 2)])
        #expect(readAll(processor.ring) == [0.625, 0.375])
        #expect(processor.microphonePeak == 0.25 && processor.systemPeak == 0.25)
    }

    /// Channels that are not mixed must not make a silent source look alive.
    @Test func peakOnlyCountsChannelsThatAreMixed() {
        let processor = makeProcessor()
        feed(processor, microphone: [0, 0, 0.9, 0, 0, 0.9], microphoneChannels: 3, system: [0, 0, 0, 0], frames: 2)
        #expect(processor.microphonePeak == 0)
        #expect(readAll(processor.ring) == [0, 0, 0, 0])
    }

    /// Silence that does not fit in the ring is counted once, as dropped, not also as padded.
    @Test func gapLargerThanFreeSpaceIsNotCountedTwice() {
        let processor = CaptureProcessor(sampleRate: 1000, layout: .init(microphoneBuffers: 0..<1, systemBuffer: 1), bufferSeconds: 1, maxGapSeconds: 2)
        feed(processor, microphone: .init(repeating: 0.1, count: 900), system: .init(repeating: 0, count: 1800), frames: 900, sampleTime: 0)
        feed(processor, microphone: [0.1], system: [0, 0], frames: 1, sampleTime: 900 + 500)
        #expect(processor.paddedFrames == 100)
        #expect(processor.droppedFrames == 400 + 1)
    }

    @Test func overflowIsCountedNotSilentlyLost() {
        let processor = CaptureProcessor(sampleRate: 1000, layout: .init(microphoneBuffers: 0..<1, systemBuffer: 1), bufferSeconds: 1)
        feed(processor, microphone: .init(repeating: 0.1, count: 1500), system: .init(repeating: 0, count: 3000), frames: 1500)
        #expect(processor.ring.availableFrames == 1000)
        #expect(processor.droppedFrames == 500)
    }

    @Test func layoutOutsideBufferListIsIgnored() {
        let processor = CaptureProcessor(sampleRate: 48_000, layout: .init(microphoneBuffers: 0..<1, systemBuffer: 5))
        feed(processor, microphone: [0.1], system: [0, 0], frames: 1)
        #expect(processor.ring.availableFrames == 0 && processor.callbacks == 0)
    }

    @Test func streamFormatValidation() throws {
        var format = AudioStreamBasicDescription(
            mSampleRate: 48_000, mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 8, mFramesPerPacket: 1, mBytesPerFrame: 8, mChannelsPerFrame: 2, mBitsPerChannel: 32, mReserved: 0)
        try CoreAudioCaptureSession.validate(format)
        format.mFormatFlags = kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked
        #expect(throws: MeetrecError.self) { try CoreAudioCaptureSession.validate(format) }
        format.mFormatFlags = kAudioFormatFlagIsFloat | kAudioFormatFlagIsNonInterleaved
        #expect(throws: MeetrecError.self) { try CoreAudioCaptureSession.validate(format) }
        format.mFormatFlags = kAudioFormatFlagIsFloat
        format.mBitsPerChannel = 64
        #expect(throws: MeetrecError.self) { try CoreAudioCaptureSession.validate(format) }
    }
}
