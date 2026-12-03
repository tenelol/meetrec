import Foundation
import Testing
@testable import MeetrecKit

/// Lifecycle tests with test doubles for the audio hardware and the file. They verify the
/// recorder's logic only; real devices are covered by scripts/verify.sh.
@Suite struct RecorderTests {
    static func fastOptions() -> Recorder.Options {
        var options = Recorder.Options()
        options.startTimeout = .milliseconds(200)
        options.stallTimeout = .seconds(30)
        options.pumpInterval = .milliseconds(5)
        return options
    }

    /// A recorder whose first session already has audio flowing.
    static func started(sessions: [Result<FakeSession, MeetrecError>]? = nil, options: Recorder.Options = fastOptions(),
                        onInterruption: @escaping @Sendable (MeetrecError) -> Void = { _ in }) async throws -> (Recorder, FakeCapture, FakeSink) {
        let first = FakeSession()
        first.deliver(frames: 480)
        let capture = FakeCapture(sessions ?? [.success(first)])
        if sessions != nil, case .success(let session) = sessions![0] { session.deliver(frames: 480) }
        let sink = FakeSink()
        let recorder = Recorder(sink: sink, options: options, captureFactory: capture.factory, onInterruption: onInterruption)
        try await recorder.start()
        return (recorder, capture, sink)
    }

    @Test func stateTransitionsThroughANormalRecording() async throws {
        let session = FakeSession()
        let capture = FakeCapture([.success(session)])
        let sink = FakeSink()
        let recorder = Recorder(sink: sink, options: Self.fastOptions(), captureFactory: capture.factory)
        #expect(await recorder.state == .idle)

        let starting = Task { try await recorder.start() }
        #expect(await eventually { await recorder.state == .starting })
        session.deliver(frames: 480)
        try await starting.value
        #expect(await recorder.state == .recording)

        session.deliver(frames: 4800)
        #expect(await eventually { sink.frames == 5280 })
        #expect(abs(await recorder.recordedSeconds - 0.11) < 1e-9)

        let summary = try await recorder.stop().get()
        #expect(await recorder.state == .finished)
        #expect(summary.duration == 0.11)
        #expect(summary.interruption == nil && summary.deviceRestarts == 0 && summary.paddedSeconds == 0)
        #expect(summary.microphonePeak == 0.1 && summary.systemPeak == 0.2)
        #expect(sink.finishCount == 1 && sink.cancelCount == 0)
        #expect(session.stopCount == 1)
    }

    @Test func audioCapturedJustBeforeStopIsNotLost() async throws {
        let (recorder, capture, sink) = try await Self.started()
        capture.opened[0].deliver(frames: 48_000)
        // No waiting for the pump: stop() itself must drain the ring.
        let summary = try await recorder.stop().get()
        #expect(sink.frames == 48_480)
        #expect(summary.duration == 1.01)
    }

    @Test func mixedContentReachesTheSinkInOrder() async throws {
        let (recorder, capture, sink) = try await Self.started()
        capture.opened[0].deliver(frames: 2, microphone: 0.25, system: 0.5)
        _ = await recorder.stop()
        #expect(Array(sink.recorded.suffix(4)) == [0.75, 0.75, 0.75, 0.75])
    }

    @Test func startFailureReleasesEverything() async {
        let capture = FakeCapture([.failure(.noInputDevice)])
        let sink = FakeSink()
        let recorder = Recorder(sink: sink, options: Self.fastOptions(), captureFactory: capture.factory)
        await #expect(throws: MeetrecError.noInputDevice) { try await recorder.start() }
        #expect(await recorder.state == .failed)
        #expect(sink.cancelCount == 1 && sink.finishCount == 0)
        // Stopping after a failed start is harmless and still reports failure.
        #expect(await recorder.stop() == .failure(.nothingRecorded))
    }

    @Test func startTimesOutWhenNoAudioArrivesAndReleasesTheDevice() async {
        let session = FakeSession()  // never delivers audio, like a blocked permission
        let capture = FakeCapture([.success(session)])
        let sink = FakeSink()
        let recorder = Recorder(sink: sink, options: Self.fastOptions(), captureFactory: capture.factory)
        await #expect(throws: MeetrecError.captureDidNotStart) { try await recorder.start() }
        #expect(session.stopCount == 1)
        #expect(sink.cancelCount == 1)
        #expect(await recorder.state == .failed)
    }

    @Test func stopDuringStartCancelsAndCleansUp() async {
        let session = FakeSession()
        let capture = FakeCapture([.success(session)])
        let sink = FakeSink()
        var options = Self.fastOptions()
        options.startTimeout = .seconds(30)
        let recorder = Recorder(sink: sink, options: options, captureFactory: capture.factory)
        let starting = Task { () -> MeetrecError? in
            do throws(MeetrecError) { try await recorder.start(); return nil } catch { return error }
        }
        #expect(await eventually { await recorder.state == .starting })
        #expect(await recorder.stop() == .failure(.nothingRecorded))
        #expect(await starting.value == .nothingRecorded)
        #expect(session.stopCount >= 1)
        #expect(sink.cancelCount >= 1 && sink.finishCount == 0)
    }

    @Test func stopBeforeStartSavesNothing() async {
        let sink = FakeSink()
        let recorder = Recorder(sink: sink, captureFactory: FakeCapture([]).factory)
        #expect(await recorder.stop() == .failure(.nothingRecorded))
        #expect(sink.cancelCount == 1 && sink.finishCount == 0)
    }

    @Test func repeatedStopFinalizesOnce() async throws {
        let (recorder, capture, sink) = try await Self.started()
        let first = await recorder.stop()
        let second = await recorder.stop()
        let third = await recorder.stop()
        #expect(first == second && second == third)
        #expect(try first.get().duration == 0.01)
        #expect(sink.finishCount == 1)
        #expect(capture.opened[0].stopCount == 1)
    }

    @Test func concurrentStopsFinalizeOnce() async throws {
        let (recorder, capture, sink) = try await Self.started()
        let results = await withTaskGroup(of: Result<Recorder.Summary, MeetrecError>.self) { group in
            for _ in 0..<20 { group.addTask { await recorder.stop() } }
            return await group.reduce(into: []) { $0.append($1) }
        }
        #expect(results.count == 20 && results.allSatisfy { $0 == results[0] })
        #expect(sink.finishCount == 1)
        #expect(capture.opened[0].stopCount == 1)
    }

    @Test func startAfterStopDoesNothing() async throws {
        let (recorder, capture, _) = try await Self.started()
        _ = await recorder.stop()
        try await recorder.start()
        #expect(capture.opened.count == 1)
        #expect(await recorder.state == .finished)
    }

    @Test func writeFailureInterruptsReleasesDeviceAndReports() async throws {
        let interrupted = AsyncStream.makeStream(of: MeetrecError.self)
        let (recorder, capture, sink) = try await Self.started(onInterruption: { interrupted.continuation.yield($0) })
        #expect(await eventually { sink.frames == 480 })
        sink.failAppend(with: .writerFailed("disk full"))
        capture.opened[0].deliver(frames: 480)
        var iterator = interrupted.stream.makeAsyncIterator()
        #expect(await iterator.next() == .writerFailed("disk full"))
        #expect(capture.opened[0].stopCount >= 1)  // device released before stop() is even called

        sink.failAppend(with: nil)
        let summary = try await recorder.stop().get()
        #expect(summary.interruption == .writerFailed("disk full"))
        #expect(sink.finishCount == 1)
    }

    @Test func finishFailureIsReported() async throws {
        let (recorder, capture, sink) = try await Self.started()
        sink.failFinish(with: .writerFailed("no space"))
        #expect(await recorder.stop() == .failure(.writerFailed("no space")))
        #expect(await recorder.state == .failed)
        #expect(capture.opened[0].stopCount == 1)
    }

    @Test func deviceChangeReopensCaptureAndKeepsWriting() async throws {
        let first = FakeSession()
        let second = FakeSession(sampleRate: 24_000)
        let (recorder, capture, sink) = try await Self.started(sessions: [.success(first), .success(second)])
        first.deliver(frames: 4800)
        capture.triggerDeviceChange()
        #expect(await eventually { capture.opened.count == 2 })
        #expect(first.stopCount == 1)
        // The second device runs at half the rate: 2400 frames are 0.1 s.
        second.deliver(frames: 2400, microphone: 0.3, system: 0)
        let summary = try await recorder.stop().get()
        #expect(summary.deviceRestarts == 1 && summary.interruption == nil)
        #expect(abs(summary.duration - (0.11 + 0.1 + summary.paddedSeconds)) < 0.002)
        #expect(summary.paddedSeconds < 0.5)
        #expect(summary.microphonePeak == 0.3)
        #expect(second.stopCount == 1 && sink.finishCount == 1)
        #expect(sink.frames == Int((summary.duration * 48_000).rounded()))
    }

    @Test func deviceChangeWithoutReplacementSavesWhatWasRecorded() async throws {
        let interrupted = AsyncStream.makeStream(of: MeetrecError.self)
        let first = FakeSession()
        let (recorder, capture, sink) = try await Self.started(
            sessions: [.success(first), .failure(.noInputDevice)], onInterruption: { interrupted.continuation.yield($0) })
        first.deliver(frames: 4800)
        capture.triggerDeviceChange()
        var iterator = interrupted.stream.makeAsyncIterator()
        guard case .deviceLost = await iterator.next() else { Issue.record("expected deviceLost"); return }
        let summary = try await recorder.stop().get()
        #expect(summary.duration == 0.11)
        guard case .deviceLost = summary.interruption else { Issue.record("expected deviceLost"); return }
        #expect(first.stopCount == 1 && sink.finishCount == 1 && sink.cancelCount == 0)
    }

    @Test func stalledDeviceIsReopened() async throws {
        var options = Self.fastOptions()
        options.stallTimeout = .milliseconds(40)
        let first = FakeSession()
        let second = FakeSession()
        let (recorder, capture, _) = try await Self.started(sessions: [.success(first), .success(second)], options: options)
        // `first` stops delivering audio; the recorder must notice and reopen.
        #expect(await eventually { capture.opened.count == 2 })
        #expect(first.stopCount == 1)
        let feeder = Task { while !Task.isCancelled { second.deliver(frames: 480); try? await Task.sleep(for: .milliseconds(5)) } }
        try? await Task.sleep(for: .milliseconds(150))
        #expect(capture.opened.count == 2)  // audio flows again, so no further restarts
        feeder.cancel()
        let summary = try await recorder.stop().get()
        // The 40 ms without audio before the restart is kept as silence.
        #expect(summary.deviceRestarts == 1 && summary.paddedSeconds >= 0.04)
    }

    @Test func permanentlySilentDeviceGivesUpAfterBoundedRetries() async throws {
        let interrupted = AsyncStream.makeStream(of: MeetrecError.self)
        var options = Self.fastOptions()
        options.stallTimeout = .milliseconds(20)
        options.maxConsecutiveRestarts = 2
        let sessions = [FakeSession(), FakeSession(), FakeSession(), FakeSession()]
        let (recorder, capture, sink) = try await Self.started(
            sessions: sessions.map { .success($0) }, options: options, onInterruption: { interrupted.continuation.yield($0) })
        var iterator = interrupted.stream.makeAsyncIterator()
        guard case .deviceLost = await iterator.next() else { Issue.record("expected deviceLost"); return }
        #expect(capture.opened.count == 3)
        #expect(capture.opened.allSatisfy { $0.stopCount >= 1 })
        _ = await recorder.stop()
        #expect(sink.finishCount == 1)
    }

    @Test func ringOverflowIsReplacedBySilenceToKeepDuration() async throws {
        // A pump that sleeps for a long time stands in for a stalled disk.
        var options = Self.fastOptions()
        options.pumpInterval = .seconds(60)
        let (recorder, capture, sink) = try await Self.started(options: options)
        let session = capture.opened[0]
        #expect(await eventually { sink.frames == 480 })
        // 12 s arrive at once while the ring holds 10 s: 2 s are dropped and must be padded.
        session.deliver(frames: 48_000 * 12)
        let summary = try await recorder.stop().get()
        #expect(session.processor.droppedFrames > 0)
        #expect(abs(summary.duration - 12.01) < 0.001)
        #expect(abs(summary.paddedSeconds - Double(session.processor.droppedFrames) / 48_000) < 0.001)
    }

    @Test func memoryStaysBoundedOverALongRecording() async throws {
        let (recorder, capture, sink) = try await Self.started()
        let session = capture.opened[0]
        // 10 simulated minutes in 100 ms blocks; the ring must never grow or overflow.
        var delivered = 480
        for _ in 0..<6000 {
            session.deliver(frames: 4800)
            delivered += 4800
            if session.processor.ring.availableFrames > 240_000 {
                _ = await eventually { session.processor.ring.availableFrames < 48_000 }
            }
        }
        let summary = try await recorder.stop().get()
        #expect(session.processor.ring.capacityFrames == 480_000)
        #expect(session.processor.droppedFrames == 0)
        #expect(sink.frames == delivered)
        #expect(summary.duration == Double(delivered) / 48_000)
    }
}
