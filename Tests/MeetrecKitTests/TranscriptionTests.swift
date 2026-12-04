@preconcurrency import AVFoundation
import ArgumentParser
import Foundation
import Synchronization
import Testing
@testable import MeetrecKit

private typealias Token = RecognizedResult.Token

private func result(_ start: Double, _ end: Double, _ text: String, final: Bool = true) -> RecognizedResult {
    RecognizedResult(start: start, end: end, isFinal: final, tokens: [Token(text, start: start)])
}

@Suite struct TranscribeArgumentTests {
    @Test(arguments: ["-t", "--transcribe"])
    func shortAndLongFlagAreEquivalent(flag: String) throws {
        let command = try MeetrecCommand.parse([flag, "meeting.m4a"])
        #expect(command.transcribe == "meeting.m4a")
        #expect(command.directory == nil && command.lang == nil && !command.timestamps && !command.stdout)
    }

    @Test func allTranscribeOptions() throws {
        let command = try MeetrecCommand.parse(["--timestamps", "-t", "会議 メモ/録音 1.m4a", "--lang", "en-US", "--stdout"])
        #expect(command.transcribe == "会議 メモ/録音 1.m4a")
        #expect(command.lang == "en-US" && command.timestamps && command.stdout)
    }

    @Test func japaneseIsTheDefaultLanguage() {
        #expect(MeetrecCommand.defaultLanguage == "ja-JP")
    }

    @Test func recordingArgumentsAreUnchanged() throws {
        let command = try MeetrecCommand.parse(["~/Documents/meetings"])
        #expect(command.directory == "~/Documents/meetings" && command.transcribe == nil)
        #expect(try MeetrecCommand.parse([]).transcribe == nil)
    }

    @Test(arguments: [
        ["-t"], ["-t", "a.m4a", "dir"], ["dir", "--transcribe", "a.m4a"], ["--lang", "en-US"], ["--timestamps"], ["--stdout"],
        ["dir", "--stdout"], ["-t", "a.m4a", "--lang"], ["-t", "a.m4a", "--lang", " "], ["-t", "a.m4a", "--lang", "\n"], ["-t", ""],
    ])
    func invalidCombinationsAreUsageErrors(arguments: [String]) {
        do {
            _ = try MeetrecCommand.parse(arguments)
            Issue.record("expected a parse error for \(arguments)")
        } catch {
            #expect(MeetrecCommand.exitCode(for: error) == .validationFailure)
        }
    }

    @Test func helpDescribesBothModes() {
        let help = MeetrecCommand.helpMessage()
        #expect(help.contains("USAGE: meetrec [<directory>] [--auto-transcribe]"))
        #expect(help.contains("meetrec --transcribe <file> [--lang <lang>] [--timestamps] [--speakers] [--format <format>] [--stdout]"))
        #expect(help.contains("-t, --transcribe <file>"))
        #expect(help.contains("default: ja-JP"))
    }
}

@Suite struct TranscriptTests {
    @Test func emptyTranscriptIsEmptyText() {
        let transcript = Transcript()
        #expect(transcript.lines.isEmpty)
        #expect(transcript.text(timestamps: false) == "" && transcript.text(timestamps: true) == "")
        #expect(transcript.finalizedThrough == 0)
    }

    @Test func provisionalResultsNeverReachTheText() {
        var transcript = Transcript()
        transcript.add(result(0, 5, "こん", final: false))
        transcript.add(result(0, 5, "こんにち", final: false))
        #expect(transcript.text(timestamps: false) == "")
        transcript.add(result(0, 5, "こんにちは。"))
        transcript.add(result(5, 9, "さよ", final: false))
        #expect(transcript.text(timestamps: false) == "こんにちは。\n")
        #expect(transcript.finalizedThrough == 5)
    }

    @Test func repeatedFinalResultForTheSameRangeReplacesInsteadOfDuplicating() {
        var transcript = Transcript()
        transcript.add(result(0, 5, "最初の文です。"))
        transcript.add(result(5, 9, "次の文です。"))
        transcript.add(result(0, 5, "最初の文です。"))
        transcript.add(result(5, 9, "次の文でした。"))
        #expect(transcript.text(timestamps: false) == "最初の文です。\n次の文でした。\n")
    }

    @Test func outputFollowsAudioOrderWhateverTheArrivalOrder() {
        var transcript = Transcript()
        transcript.add(result(20, 30, "三番目。"))
        transcript.add(result(0, 10, "一番目。"))
        transcript.add(result(10, 20, "二番目。"))
        #expect(transcript.lines.map(\.text) == ["一番目。", "二番目。", "三番目。"])
        #expect(transcript.finalizedThrough == 30)
    }

    @Test func everyFinalResultIsKeptIncludingTheLast() {
        var transcript = Transcript()
        for index in 0..<500 { transcript.add(result(Double(index), Double(index + 1), "文\(index)。")) }
        let lines = transcript.lines
        #expect(lines.count == 500)
        #expect(lines.first?.text == "文0。" && lines.last?.text == "文499。")
    }

    @Test func resultsWithoutTextAddNoLines() {
        var transcript = Transcript()
        transcript.add(RecognizedResult(start: 0, end: 5, tokens: []))
        transcript.add(result(5, 10, "  \n "))
        #expect(transcript.text(timestamps: true) == "")
    }

    @Test func sentencesTakeTheTimeOfTheirFirstToken() {
        let japanese = RecognizedResult(start: 0, end: 12, tokens: [
            Token("お", start: 0.5), Token("疲れ様", start: 0.7), Token("です", start: 1.1), Token("。", start: 1.3),
            Token("今日", start: 3.2), Token("の", start: 3.6), Token("会議", start: 3.8), Token("を", start: 4.1), Token("始めます", start: 4.3), Token("。", start: 5.0),
            Token("まず", start: 61.9), Token("確認", start: 62.4), Token("します", start: 62.8), Token("。", start: 63.2),
        ])
        var transcript = Transcript()
        transcript.add(japanese)
        #expect(transcript.text(timestamps: true) == "[00:00:00] お疲れ様です。\n[00:00:03] 今日の会議を始めます。\n[00:01:01] まず確認します。\n")
        #expect(transcript.text(timestamps: false) == "お疲れ様です。\n今日の会議を始めます。\nまず確認します。\n")
    }

    @Test func englishSentencesSplitAndLeadingSpaceDoesNotShiftTheTime() {
        var transcript = Transcript()
        transcript.add(RecognizedResult(start: 0, end: 4, tokens: [Token("Good", start: 0.2), Token(" morning,", start: 0.5), Token(" everyone.", start: 0.9)]))
        transcript.add(RecognizedResult(start: 4, end: 9, tokens: [
            Token(" ", start: nil), Token("Version", start: 5.1), Token(" 2.5", start: 5.6), Token(" is", start: 6.0), Token(" out.", start: 6.2),
            Token(" Thanks.", start: 8.0),
        ]))
        #expect(transcript.text(timestamps: true) == "[00:00:00] Good morning, everyone.\n[00:00:05] Version 2.5 is out.\n[00:00:08] Thanks.\n")
    }

    @Test func untimedSentenceDoesNotBorrowTheTimeOfTheNextOne() {
        // The tokenizer counts the space after "Hello." as part of that sentence, and the next
        // token starts with that same space.
        var transcript = Transcript()
        transcript.add(RecognizedResult(start: 2, end: 9, tokens: [Token("Hello."), Token(" Thanks.", start: 8.0)]))
        #expect(transcript.lines == [.init(start: 2, end: 8, text: "Hello."), .init(start: 8, end: 9, text: "Thanks.")])
    }

    @Test func lineBreaksInsideAResultDoNotBreakTheLineFormat() {
        var transcript = Transcript()
        transcript.add(RecognizedResult(start: 5, end: 9, tokens: [Token("一行目の\n続きです。", start: 5), Token("\r\n二つ目です。", start: 7)]))
        let text = transcript.text(timestamps: true)
        // Where the sentence tokenizer splits is its business; every line must carry a time.
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false).dropLast()
        #expect(lines.allSatisfy { $0.hasPrefix("[00:00:05] ") || $0.hasPrefix("[00:00:07] ") })
        #expect(lines.last == "[00:00:07] 二つ目です。")
        #expect(lines.map { $0.dropFirst(11) }.joined() == "一行目の続きです。二つ目です。")
    }

    @Test func progressFollowsTheFurthestFinalResult() {
        var transcript = Transcript()
        transcript.add(result(10, 20, "b."))
        transcript.add(result(0, 10, "a."))
        transcript.add(result(20, 25, "c", final: false))
        #expect(transcript.finalizedThrough == 20)
    }

    @Test func missingTokenTimesFallBackToTheResultStart() {
        var transcript = Transcript()
        transcript.add(RecognizedResult(start: 42, end: 50, tokens: [Token("時間のない結果です。"), Token("二つ目です。")]))
        #expect(transcript.lines == [.init(start: 42, end: 42, text: "時間のない結果です。"), .init(start: 42, end: 50, text: "二つ目です。")])
    }

    @Test func timestampsBeyondAnHourAndADay() {
        var transcript = Transcript()
        transcript.add(result(3599.9, 3600, "a."))
        transcript.add(result(3600, 3601, "b."))
        transcript.add(result(2 * 3600 + 34 * 60 + 56.7, 9300, "c."))
        transcript.add(result(100 * 3600 + 61, 400_000, "d."))
        #expect(transcript.text(timestamps: true) == "[00:59:59] a.\n[01:00:00] b.\n[02:34:56] c.\n[100:01:01] d.\n")
    }

    @Test func textIsNeverInventedOrAltered() {
        var transcript = Transcript()
        transcript.add(result(0, 3, "102月 15日までに こう開しました"))
        #expect(transcript.lines.map(\.text) == ["102月 15日までに こう開しました"])
    }
}

@Suite struct TranscriptOutputTests {
    @Test func resolvesRelativeAbsoluteAndTildePaths() throws {
        let directory = try makeTemporaryDirectory().resolvingSymlinksInPath().path
        let nested = directory + "/会議 録音/2026年"
        try FileManager.default.createDirectory(atPath: nested, withIntermediateDirectories: true)
        let file = nested + "/定例 ミーティング.m4a"
        try Data("x".utf8).write(to: URL(fileURLWithPath: file))

        #expect(try TranscriptOutput.resolveInput(file) == file)
        #expect(try TranscriptOutput.resolveInput("会議 録音/2026年/定例 ミーティング.m4a", currentDirectory: directory) == file)
        #expect(try TranscriptOutput.resolveInput("./会議 録音/../会議 録音/2026年/定例 ミーティング.m4a", currentDirectory: directory) == file)
        #expect(throws: MeetrecError.inputNotFound(NSHomeDirectory() + "/no-such-meetrec-file.m4a")) {
            try TranscriptOutput.resolveInput("~/no-such-meetrec-file.m4a")
        }
    }

    @Test func missingFileDirectoryAndUnreadableFileAreDistinctErrors() throws {
        let directory = try makeTemporaryDirectory().resolvingSymlinksInPath().path
        #expect(throws: MeetrecError.inputNotFound(directory + "/nope.m4a")) {
            try TranscriptOutput.resolveInput("nope.m4a", currentDirectory: directory)
        }
        #expect(throws: MeetrecError.inputNotAFile(directory)) { try TranscriptOutput.resolveInput(directory) }
        let locked = directory + "/locked.m4a"
        try Data("x".utf8).write(to: URL(fileURLWithPath: locked))
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: locked)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: locked) }
        #expect(throws: MeetrecError.inputNotReadable(locked)) { try TranscriptOutput.resolveInput(locked) }
    }

    @Test func transcriptGoesNextToTheAudioWithTheSameName() {
        let audio = "/tmp/会議 録音/2026-12-04_13-29-28.m4a"
        #expect(TranscriptOutput.candidate(forAudio: audio, index: 1) == "/tmp/会議 録音/2026-12-04_13-29-28.txt")
        #expect(TranscriptOutput.candidate(forAudio: audio, index: 2) == "/tmp/会議 録音/2026-12-04_13-29-28-2.txt")
        #expect(TranscriptOutput.candidate(forAudio: "/tmp/a.b.wav", index: 1) == "/tmp/a.b.txt")
        #expect(TranscriptOutput.candidate(forAudio: "/tmp/noext", index: 3) == "/tmp/noext-3.txt")
    }

    @Test func transcriptNameKeepsTheExactCharactersOfTheAudioName() throws {
        // File URLs turn "グ" into "ク" + a combining mark; the transcript must not be renamed that way.
        let directory = try makeTemporaryDirectory().resolvingSymlinksInPath().path
        let audio = try TranscriptOutput.resolveInput("ミーティング ガイド.wav".precomposedStringWithCanonicalMapping, currentDirectory: {
            try Data("x".utf8).write(to: URL(fileURLWithPath: directory + "/ミーティング ガイド.wav"))
            return directory
        }())
        let saved = try TranscriptOutput.write("text", forAudio: audio)
        #expect(Array(saved.unicodeScalars) == Array((directory + "/ミーティング ガイド.txt").precomposedStringWithCanonicalMapping.unicodeScalars))
        let names = try FileManager.default.contentsOfDirectory(atPath: directory)
        #expect(names.contains { Array($0.unicodeScalars) == Array("ミーティング ガイド.txt".precomposedStringWithCanonicalMapping.unicodeScalars) })
    }

    @Test func writesExactTextAndLeavesNoTemporaryFile() throws {
        let directory = try makeTemporaryDirectory().path
        let audio = directory + "/日本語 の 会議.m4a"
        try Data("audio".utf8).write(to: URL(fileURLWithPath: audio))
        let saved = try TranscriptOutput.write("一行目。\n二行目。\n", forAudio: audio)
        #expect(saved == directory + "/日本語 の 会議.txt")
        #expect(try String(contentsOfFile: saved, encoding: .utf8) == "一行目。\n二行目。\n")
        #expect(try FileManager.default.contentsOfDirectory(atPath: directory).sorted() == ["日本語 の 会議.m4a", "日本語 の 会議.txt"])
        #expect(try Data(contentsOf: URL(fileURLWithPath: audio)) == Data("audio".utf8))
        // Same permissions as any file created here, whatever the umask is.
        let permissions = { (path: String) in try FileManager.default.attributesOfItem(atPath: path)[.posixPermissions] as? Int }
        #expect(try permissions(saved) == permissions(audio))
    }

    @Test func existingFilesAreNeverOverwritten() throws {
        let directory = try makeTemporaryDirectory().path
        let audio = directory + "/meeting.m4a"
        try Data("mine".utf8).write(to: URL(fileURLWithPath: directory + "/meeting.txt"))
        // A dangling symbolic link also counts as taken.
        try FileManager.default.createSymbolicLink(atPath: directory + "/meeting-2.txt", withDestinationPath: "/nonexistent/target")
        let saved = try TranscriptOutput.write("new", forAudio: audio)
        #expect(saved == directory + "/meeting-3.txt")
        #expect(try String(contentsOfFile: directory + "/meeting.txt", encoding: .utf8) == "mine")
        #expect(try String(contentsOfFile: saved, encoding: .utf8) == "new")
        #expect(try TranscriptOutput.write("newer", forAudio: audio) == directory + "/meeting-4.txt")
    }

    @Test func fallbackForFileSystemsWithoutExclusiveRenameAlsoNeverOverwrites() throws {
        let directory = try makeTemporaryDirectory().path
        let audio = directory + "/meeting.m4a"
        try Data("mine".utf8).write(to: URL(fileURLWithPath: directory + "/meeting.txt"))
        try FileManager.default.createSymbolicLink(atPath: directory + "/meeting-2.txt", withDestinationPath: "/nonexistent/target")
        let saved = try TranscriptOutput.write("new", forAudio: audio, place: TranscriptOutput.placeByClaiming)
        #expect(saved == directory + "/meeting-3.txt")
        #expect(try String(contentsOfFile: directory + "/meeting.txt", encoding: .utf8) == "mine")
        #expect(try String(contentsOfFile: saved, encoding: .utf8) == "new")
        #expect(try FileManager.default.contentsOfDirectory(atPath: directory).sorted() == ["meeting-2.txt", "meeting-3.txt", "meeting.txt"])
    }

    @Test func failureToPlaceTheFileRemovesTheTemporaryFile() throws {
        let directory = try makeTemporaryDirectory().path
        do {
            _ = try TranscriptOutput.write("text", forAudio: directory + "/meeting.m4a", place: { _, _ in ENOSPC })
            Issue.record("expected an error")
        } catch {
            #expect(error == .cannotWriteTranscript(directory + "/meeting.txt", reason: "No space left on device"))
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: directory).isEmpty)
    }

    @Test func writeAllReportsTheErrnoOfAClosedDescriptorAndWritesLargeTextThroughAPipe() throws {
        var descriptors: [Int32] = [0, 0]
        #expect(pipe(&descriptors) == 0)
        let text = String(repeating: "文字起こし。\n", count: 20_000)  // larger than the pipe buffer
        let reader = FileHandle(fileDescriptor: descriptors[0], closeOnDealloc: true)
        let received = Mutex(Data())
        let done = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            let data = reader.readDataToEndOfFile()
            received.withLock { $0 = data }
            done.signal()
        }
        #expect(FileDescriptorOutput.writeAll(text, to: descriptors[1]) == 0)
        close(descriptors[1])
        done.wait()
        #expect(received.withLock { $0 } == Data(text.utf8))
        #expect(FileDescriptorOutput.writeAll("x", to: descriptors[1]) == EBADF)
        #expect(FileDescriptorOutput.writeAll("", to: -1) == 0)
    }

    @Test func audioFileNamedLikeItsTranscriptIsNotReplaced() throws {
        let directory = try makeTemporaryDirectory().path
        let audio = directory + "/notes.txt"
        try Data("audio bytes".utf8).write(to: URL(fileURLWithPath: audio))
        #expect(try TranscriptOutput.write("text", forAudio: audio) == directory + "/notes-2.txt")
        #expect(try Data(contentsOf: URL(fileURLWithPath: audio)) == Data("audio bytes".utf8))
    }

    @Test func concurrentWritersGetDistinctFiles() async throws {
        let directory = try makeTemporaryDirectory().path
        let audio = directory + "/meeting.m4a"
        let names = try await withThrowingTaskGroup(of: String.self) { group in
            for index in 0..<24 {
                group.addTask { try TranscriptOutput.write("writer \(index)", forAudio: audio) }
            }
            return try await group.reduce(into: [String]()) { $0.append($1) }
        }
        #expect(Set(names).count == 24)
        let files = try FileManager.default.contentsOfDirectory(atPath: directory)
        #expect(files.count == 24 && files.allSatisfy { $0.hasSuffix(".txt") })
        let contents = try files.map { try String(contentsOfFile: directory + "/" + $0, encoding: .utf8) }
        #expect(Set(contents) == Set((0..<24).map { "writer \($0)" }))
    }

    @Test func unwritableDirectoryFailsBeforeAndDuringWriting() throws {
        let directory = try makeTemporaryDirectory().path
        let audio = directory + "/meeting.m4a"
        try Data("audio".utf8).write(to: URL(fileURLWithPath: audio))
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: directory)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: directory) }
        #expect(throws: MeetrecError.directoryNotWritable(directory)) { try TranscriptOutput.checkWritableDirectory(forAudio: audio) }
        do {
            _ = try TranscriptOutput.write("text", forAudio: audio)
            Issue.record("expected a write error")
        } catch {
            guard case .cannotWriteTranscript = error else { Issue.record("unexpected \(error)"); return }
            #expect(error.exitCode == 73)
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: directory) == ["meeting.m4a"])
    }
}

/// Writes test tones through AVAudioFile, the same decoder path real files take.
func writeAudio(
    _ url: URL, sampleRate: Double, channels: [[Float]], settings: [String: Any]? = nil
) throws {
    // More than two channels need an explicit layout.
    let format = channels.count <= 2
        ? AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate, channels: AVAudioChannelCount(channels.count), interleaved: false)!
        : AVAudioFormat(standardFormatWithSampleRate: sampleRate, channelLayout: AVAudioChannelLayout(layoutTag: kAudioChannelLayoutTag_Quadraphonic)!)
    var fileSettings = settings ?? [
        AVFormatIDKey: kAudioFormatLinearPCM, AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false,
    ]
    fileSettings[AVSampleRateKey] = sampleRate
    fileSettings[AVNumberOfChannelsKey] = channels.count
    let file = try AVAudioFile(forWriting: url, settings: fileSettings, commonFormat: .pcmFormatFloat32, interleaved: false)
    let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(max(channels[0].count, 1)))!
    buffer.frameLength = AVAudioFrameCount(channels[0].count)
    for (index, samples) in channels.enumerated() { buffer.floatChannelData![index].update(from: samples, count: samples.count) }
    try file.write(from: buffer)
}

func tone(_ frequency: Double, sampleRate: Double, seconds: Double, amplitude: Float = 0.5) -> [Float] {
    sine(frequency: frequency, sampleRate: sampleRate, frames: Int(sampleRate * seconds), amplitude: amplitude, channels: 1)
}

private let engineFormat = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16_000, channels: 1, interleaved: true)!

private func readAll(_ url: URL) throws -> (samples: [Float], chunks: Int, reader: SpeechAudioReader) {
    let reader = try SpeechAudioReader(url: url, outputFormat: engineFormat)
    var samples: [Float] = []
    var chunks = 0
    while let buffer = try reader.next() {
        #expect(buffer.format == engineFormat)
        #expect(buffer.frameLength > 0 && buffer.frameLength <= 32_768)
        let data = buffer.int16ChannelData![0]
        for frame in 0..<Int(buffer.frameLength) { samples.append(Float(data[frame]) / 32768) }
        chunks += 1
    }
    #expect(try reader.next() == nil)
    return (samples, chunks, reader)
}

@Suite struct SpeechAudioReaderTests {
    @Test(arguments: [8_000.0, 16_000, 22_050, 44_100, 48_000, 96_000])
    func convertsAnySampleRateKeepingDurationPitchAndLevel(rate: Double) throws {
        let url = try makeTemporaryDirectory().appendingPathComponent("tone.wav")
        try writeAudio(url, sampleRate: rate, channels: [tone(440, sampleRate: rate, seconds: 5)])
        let (samples, _, reader) = try readAll(url)
        #expect(abs(reader.duration - 5) < 0.001)
        #expect(abs(Double(samples.count) - 5 * 16_000) <= 32, "got \(samples.count) frames")
        #expect(abs(reader.position - 5) < 0.01)
        let middle = Array(samples[1600..<(samples.count - 1600)])
        #expect(abs(estimateFrequency(middle, sampleRate: 16_000) - 440) < 2)
        #expect(abs(middle.map(abs).max()! - 0.5) < 0.02)
    }

    @Test func speechInOnlyTheRightChannelSurvivesTheDownmix() throws {
        let url = try makeTemporaryDirectory().appendingPathComponent("right.wav")
        let silence = [Float](repeating: 0, count: 48_000 * 2)
        try writeAudio(url, sampleRate: 48_000, channels: [silence, tone(440, sampleRate: 48_000, seconds: 2, amplitude: 0.8)])
        let (samples, _, _) = try readAll(url)
        let middle = Array(samples[1600..<(samples.count - 1600)])
        #expect(abs(middle.map(abs).max()! - 0.4) < 0.02)
        #expect(abs(estimateFrequency(middle, sampleRate: 16_000) - 440) < 2)
    }

    @Test func stereoAndSurroundAreAveragedToMono() throws {
        let directory = try makeTemporaryDirectory()
        let left = tone(440, sampleRate: 48_000, seconds: 2, amplitude: 0.6)
        let stereo = directory.appendingPathComponent("stereo.wav")
        try writeAudio(stereo, sampleRate: 48_000, channels: [left, left])
        #expect(abs(try readAll(stereo).samples[8000..<24000].map(abs).max()! - 0.6) < 0.02)

        let quad = directory.appendingPathComponent("quad.caf")
        try writeAudio(quad, sampleRate: 48_000, channels: [left, left, left, left])
        #expect(abs(try readAll(quad).samples[8000..<24000].map(abs).max()! - 0.6) < 0.02)
    }

    @Test func readsCompressedM4ALikeMeetrecWrites() async throws {
        let directory = try makeTemporaryDirectory()
        let url = directory.appendingPathComponent("recording.m4a")
        let sink = try AssetWriterSink(url: url)
        let stereo = sine(frequency: 440, sampleRate: 48_000, frames: 48_000 * 3, amplitude: 0.5)
        for start in stride(from: 0, to: stereo.count, by: 9600) {
            try sink.append(pcmBuffer(Array(stereo[start..<min(start + 9600, stereo.count)]), sampleRate: 48_000))
        }
        try await sink.finish()
        let (samples, _, reader) = try readAll(url)
        #expect(abs(reader.duration - 3) < 0.1)
        #expect(abs(Double(samples.count) / 16_000 - 3) < 0.1)
        #expect(abs(estimateFrequency(Array(samples[8000..<40000]), sampleRate: 16_000) - 440) < 2)
    }

    @Test func longFileIsHandedOutInBoundedChunks() throws {
        let url = try makeTemporaryDirectory().appendingPathComponent("long.wav")
        try writeAudio(url, sampleRate: 16_000, channels: [tone(300, sampleRate: 16_000, seconds: 120, amplitude: 0.3)])
        let (samples, chunks, reader) = try readAll(url)
        #expect(samples.count == 120 * 16_000)
        #expect(chunks >= 58)
        #expect(abs(reader.position - 120) < 0.001)
    }

    @Test func silenceStaysSilent() throws {
        let url = try makeTemporaryDirectory().appendingPathComponent("silence.wav")
        try writeAudio(url, sampleRate: 44_100, channels: [[Float](repeating: 0, count: 44_100)])
        let (samples, _, reader) = try readAll(url)
        #expect(samples.allSatisfy { $0 == 0 })
        #expect(reader.isDigitalSilence(from: 0, to: 1))
    }

    @Test(arguments: [11_025.0, 16_000, 44_100, 48_000])
    func knowsWhichStretchesAreDigitalSilence(rate: Double) throws {
        // 3 s silence, 2 s of a very quiet tone, 40 s silence, one single non-zero sample, 5 s silence.
        let zeros = { (seconds: Double) in [Float](repeating: 0, count: Int(rate * seconds)) }
        var blip = zeros(1)
        blip[blip.count / 2] = 0.01
        let url = try makeTemporaryDirectory().appendingPathComponent("gaps.wav")
        try writeAudio(url, sampleRate: rate, channels: [zeros(3) + tone(440, sampleRate: rate, seconds: 2, amplitude: 0.001) + zeros(40) + blip + zeros(5)])
        let reader = try readAll(url).reader
        #expect(reader.isDigitalSilence(from: 0.42, to: 2.7))
        #expect(!reader.isDigitalSilence(from: 0, to: 3.2))
        #expect(!reader.isDigitalSilence(from: 3.5, to: 4.5))
        #expect(!reader.isDigitalSilence(from: 4.9, to: 20))
        #expect(reader.isDigitalSilence(from: 5.3, to: 45.2))
        #expect(!reader.isDigitalSilence(from: 45.45, to: 45.55))
        #expect(reader.isDigitalSilence(from: 46.2, to: 51))
        // A result right next to sound is kept: the converter shifts the engine's clock slightly.
        #expect(!reader.isDigitalSilence(from: 2.95, to: 2.99))
        #expect(!reader.isDigitalSilence(from: 5.01, to: 5.05))
    }

    @Test func rangesThatAreNotReadOrNotFiniteAreNeverCalledSilence() throws {
        let url = try makeTemporaryDirectory().appendingPathComponent("silence.wav")
        try writeAudio(url, sampleRate: 16_000, channels: [[Float](repeating: 0, count: 16_000 * 5)])
        let unread = try SpeechAudioReader(url: url, outputFormat: engineFormat)
        #expect(!unread.isDigitalSilence(from: 0, to: 1))
        let reader = try readAll(url).reader
        #expect(reader.isDigitalSilence(from: 1, to: 2))
        #expect(!reader.isDigitalSilence(from: 60, to: 70))
        #expect(!reader.isDigitalSilence(from: 4, to: 3))
        for bad in [Double.nan, .infinity, -.infinity] {
            #expect(!reader.isDigitalSilence(from: bad, to: 2))
            #expect(!reader.isDigitalSilence(from: 1, to: bad))
        }
        // Before the start, far beyond the end, and values no Int can hold.
        #expect(!reader.isDigitalSilence(from: -5, to: -1))
        #expect(!reader.isDigitalSilence(from: -0.2, to: -0.2))
        #expect(!reader.isDigitalSilence(from: 1e300, to: 1e300))
        #expect(!reader.isDigitalSilence(from: -1e300, to: -1e20))
        #expect(!reader.isDigitalSilence(from: 1e20, to: 1e21))
        // A range that sticks out is judged on the part that was read.
        #expect(reader.isDigitalSilence(from: -5, to: 500))
        #expect(reader.isDigitalSilence(from: -1e300, to: 1e300))
        #expect(reader.isDigitalSilence(from: 4.9, to: 5.0))
    }

    @Test func silenceWindowsDoNotDriftAtRatesWithoutWholeFramesPer100ms() throws {
        // 10 minutes at 11,025 Hz (1102.5 frames per 100 ms) with a 50 ms blip at 590 s.
        let rate = 11_025.0
        var samples = [Float](repeating: 0, count: Int(rate * 600))
        for frame in Int(rate * 590)..<Int(rate * 590.05) { samples[frame] = 0.2 }
        let url = try makeTemporaryDirectory().appendingPathComponent("drift.wav")
        try writeAudio(url, sampleRate: rate, channels: [samples])
        let reader = try readAll(url).reader
        #expect(!reader.isDigitalSilence(from: 589.95, to: 590.1))
        #expect(reader.isDigitalSilence(from: 580, to: 589.8))
        #expect(reader.isDigitalSilence(from: 590.3, to: 599))
    }

    @Test func engineFormatThatIsNotMonoIsAnErrorNotACrash() throws {
        let url = try makeTemporaryDirectory().appendingPathComponent("tone.wav")
        try writeAudio(url, sampleRate: 16_000, channels: [tone(440, sampleRate: 16_000, seconds: 1)])
        let stereo = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16_000, channels: 2, interleaved: true)!
        do {
            _ = try SpeechAudioReader(url: url, outputFormat: stereo)
            Issue.record("expected an error")
        } catch {
            guard case .unreadableAudio = error else { Issue.record("unexpected \(error)"); return }
        }
    }

    @Test func filesThatAreNotAudioAreRejected() throws {
        let directory = try makeTemporaryDirectory()
        let text = directory.appendingPathComponent("notes.m4a")
        try Data("this is not audio".utf8).write(to: text)
        let empty = directory.appendingPathComponent("empty.wav")
        try Data().write(to: empty)
        for url in [text, empty] {
            do {
                try SpeechAudioReader.checkReadable(url)
                Issue.record("expected \(url.lastPathComponent) to be rejected")
            } catch {
                guard case .unreadableAudio(let path, _) = error else { Issue.record("unexpected \(error)"); continue }
                #expect(path == url.path && error.exitCode == 65)
            }
        }
    }

    @Test func audioFileWithoutFramesIsRejected() throws {
        let url = try makeTemporaryDirectory().appendingPathComponent("zero.wav")
        try writeAudio(url, sampleRate: 16_000, channels: [[]])
        #expect(throws: MeetrecError.unreadableAudio(url.path, reason: "the file contains no audio")) { try SpeechAudioReader.checkReadable(url) }
    }
}

/// Plays back a script of events instead of recognising speech.
final class FakeEngine: TranscriptionEngine, Sendable {
    enum Step: Sendable {
        case event(TranscriptionEvent)
        case fail(MeetrecError)
        /// Waits until the task is cancelled, like recognition of a long file.
        case hang
    }

    let steps: [Step]
    let calls = Mutex<[(URL, String)]>([])
    let parts = Mutex<[AudioPart]>([])
    /// Results reported for one part only, after the scripted steps.
    let perPart = Mutex<[AudioPart: [RecognizedResult]]>([:])
    let reachedHang = Mutex(false)
    let sawCancellation = Mutex(false)

    init(_ steps: [Step]) { self.steps = steps }

    func transcribe(_ audio: URL, part: AudioPart, language: String, report: @escaping @Sendable (TranscriptionEvent) -> Void) async throws {
        calls.withLock { $0.append((audio, language)) }
        parts.withLock { $0.append(part) }
        for result in perPart.withLock({ $0[part] ?? [] }) { report(.result(result)) }
        for step in steps {
            switch step {
            case .event(let event): report(event)
            case .fail(let error): throw error
            case .hang:
                reachedHang.withLock { $0 = true }
                do {
                    try await Task.sleep(for: .seconds(60))
                } catch {
                    sawCancellation.withLock { $0 = true }
                    throw CancellationError()
                }
            }
        }
    }
}

final class SignalHook: Sendable {
    let handler = Mutex<(@Sendable (Int32) -> Void)?>(nil)
    func install(_ handler: @escaping @Sendable (Int32) -> Void) -> AnyObject? {
        self.handler.withLock { $0 = handler }
        return nil
    }
    func send(_ number: Int32) { handler.withLock { $0 }?(number) }
}

@Suite struct TranscribeRunTests {
    struct Fixture {
        let directory: URL
        let audio: URL

        init(name: String = "meeting.wav") throws {
            directory = try makeTemporaryDirectory().resolvingSymlinksInPath()
            audio = directory.appendingPathComponent(name)
            try writeAudio(audio, sampleRate: 16_000, channels: [tone(440, sampleRate: 16_000, seconds: 1)])
        }

        var files: [String] { (try? FileManager.default.contentsOfDirectory(atPath: directory.path).sorted()) ?? [] }
    }

    static let script: [FakeEngine.Step] = [
        .event(.started(duration: 60)),
        .event(.result(result(30, 60, "後半です。"))),
        .event(.result(result(0, 30, "ぜん", final: false))),
        .event(.result(result(0, 30, "前半です。"))),
    ]

    @Test func savesTranscriptNextToTheAudio() async throws {
        let fixture = try Fixture(name: "定例 会議.wav")
        let engine = FakeEngine(Self.script)
        let before = try Data(contentsOf: fixture.audio)
        let code = try await TranscribeRun.run(
            fileArgument: "定例 会議.wav", language: "ja-JP", timestamps: false, toStandardOutput: false,
            currentDirectory: fixture.directory.path, engine: engine, watchSignals: { _ in nil },
            writeStandardOutput: { _ in Issue.record("nothing may go to stdout"); return 0 })
        #expect(code == 0)
        #expect(fixture.files == ["定例 会議.txt", "定例 会議.wav"])
        #expect(try String(contentsOf: fixture.directory.appendingPathComponent("定例 会議.txt"), encoding: .utf8) == "前半です。\n後半です。\n")
        #expect(try Data(contentsOf: fixture.audio) == before)
        #expect(engine.calls.withLock { $0.map(\.0.path) } == [fixture.audio.path])
        #expect(engine.calls.withLock { $0.map(\.1) } == ["ja-JP"])
    }

    @Test func standardOutputGetsOnlyTheTranscriptAndNoFileIsWritten() async throws {
        let fixture = try Fixture()
        let printed = Mutex<[String]>([])
        let code = try await TranscribeRun.run(
            fileArgument: fixture.audio.path, language: "en-US", timestamps: true, toStandardOutput: true,
            engine: FakeEngine(Self.script), watchSignals: { _ in nil },
            writeStandardOutput: { text in printed.withLock { $0.append(text) }; return 0 })
        #expect(code == 0)
        #expect(printed.withLock { $0 } == ["[00:00:00] 前半です。\n[00:00:30] 後半です。\n"])
        #expect(fixture.files == ["meeting.wav"])
    }

    @Test func standardOutputWorksFromAReadOnlyDirectory() async throws {
        let fixture = try Fixture()
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: fixture.directory.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fixture.directory.path) }
        let code = try await TranscribeRun.run(
            fileArgument: fixture.audio.path, language: "ja-JP", timestamps: false, toStandardOutput: true,
            engine: FakeEngine(Self.script), watchSignals: { _ in nil }, writeStandardOutput: { _ in 0 })
        #expect(code == 0)
    }

    @Test func unwritableDirectoryFailsBeforeTheEngineRuns() async throws {
        let fixture = try Fixture()
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: fixture.directory.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fixture.directory.path) }
        let engine = FakeEngine(Self.script)
        await #expect(throws: MeetrecError.directoryNotWritable(fixture.directory.path)) {
            try await TranscribeRun.run(
                fileArgument: fixture.audio.path, language: "ja-JP", timestamps: false, toStandardOutput: false,
                engine: engine, watchSignals: { _ in nil })
        }
        #expect(engine.calls.withLock { $0.isEmpty })
    }

    @Test func missingAndNonAudioFilesFailBeforeTheEngineRuns() async throws {
        let fixture = try Fixture()
        let engine = FakeEngine(Self.script)
        await #expect(throws: MeetrecError.inputNotFound(fixture.directory.path + "/nope.m4a")) {
            try await TranscribeRun.run(
                fileArgument: "nope.m4a", language: "ja-JP", timestamps: false, toStandardOutput: false,
                currentDirectory: fixture.directory.path, engine: engine, watchSignals: { _ in nil })
        }
        let text = fixture.directory.appendingPathComponent("fake.mp3")
        try Data("not audio".utf8).write(to: text)
        do {
            _ = try await TranscribeRun.run(
                fileArgument: text.path, language: "ja-JP", timestamps: false, toStandardOutput: false, engine: engine, watchSignals: { _ in nil })
            Issue.record("expected an error")
        } catch {
            guard case .unreadableAudio = error else { Issue.record("unexpected \(error)"); return }
        }
        #expect(engine.calls.withLock { $0.isEmpty })
        #expect(fixture.files == ["fake.mp3", "meeting.wav"])
    }

    @Test func emptyRecognitionSavesAnEmptyTranscript() async throws {
        let fixture = try Fixture()
        let code = try await TranscribeRun.run(
            fileArgument: fixture.audio.path, language: "ja-JP", timestamps: true, toStandardOutput: false,
            engine: FakeEngine([.event(.started(duration: 1))]), watchSignals: { _ in nil })
        #expect(code == 0)
        #expect(try Data(contentsOf: fixture.directory.appendingPathComponent("meeting.txt")).isEmpty)
    }

    @Test(arguments: [
        MeetrecError.unsupportedLanguage("xx-YY", supported: ["en-US", "ja-JP"]), .modelDownloadFailed("fr-FR", reason: "offline"),
        .transcriptionFailed("engine broke"), .unreadableAudio("/x", reason: "truncated"),
    ])
    func engineFailureIsReportedAndLeavesNothingBehind(failure: MeetrecError) async throws {
        let fixture = try Fixture()
        let steps: [FakeEngine.Step] = [.event(.started(duration: 60)), .event(.result(result(0, 30, "途中まで。"))), .fail(failure)]
        await #expect(throws: failure) {
            try await TranscribeRun.run(
                fileArgument: fixture.audio.path, language: "ja-JP", timestamps: false, toStandardOutput: false,
                engine: FakeEngine(steps), watchSignals: { _ in nil },
                writeStandardOutput: { _ in Issue.record("partial text must not be printed"); return 0 })
        }
        #expect(fixture.files == ["meeting.wav"])
    }

    @Test(arguments: [SIGINT, SIGTERM, SIGHUP])
    func signalCancelsRecognitionAndSavesNothing(number: Int32) async throws {
        let fixture = try Fixture()
        let engine = FakeEngine([.event(.started(duration: 3600)), .event(.result(result(0, 30, "途中まで。"))), .hang])
        let hook = SignalHook()
        let run = Task {
            try await TranscribeRun.run(
                fileArgument: fixture.audio.path, language: "ja-JP", timestamps: false, toStandardOutput: false,
                engine: engine, watchSignals: hook.install,
                writeStandardOutput: { _ in Issue.record("partial text must not be printed"); return 0 })
        }
        #expect(await eventually { engine.reachedHang.withLock { $0 } })
        hook.send(number)
        #expect(try await run.value == 128 + number)
        #expect(engine.sawCancellation.withLock { $0 })
        #expect(fixture.files == ["meeting.wav"])
    }

    @Test func signalAfterTheLastResultStillSavesNothing() async throws {
        let fixture = try Fixture()
        let hook = SignalHook()
        // The engine finishes normally, but the user asked to stop while it did.
        final class LateSignalEngine: TranscriptionEngine, Sendable {
            let hook: SignalHook
            init(hook: SignalHook) { self.hook = hook }
            func transcribe(_ audio: URL, part: AudioPart, language: String, report: @escaping @Sendable (TranscriptionEvent) -> Void) async throws {
                report(.result(result(0, 1, "全部。")))
                hook.send(SIGINT)
            }
        }
        let code = try await TranscribeRun.run(
            fileArgument: fixture.audio.path, language: "ja-JP", timestamps: false, toStandardOutput: false,
            engine: LateSignalEngine(hook: hook), watchSignals: hook.install)
        #expect(code == 130)
        #expect(fixture.files == ["meeting.wav"])
    }

    @Test func closedStandardOutputIsAnError() async throws {
        let fixture = try Fixture()
        do {
            _ = try await TranscribeRun.run(
                fileArgument: fixture.audio.path, language: "ja-JP", timestamps: false, toStandardOutput: true,
                engine: FakeEngine(Self.script), watchSignals: { _ in nil }, writeStandardOutput: { _ in EPIPE })
            Issue.record("expected an error")
        } catch {
            #expect(error == .cannotWriteTranscript("standard output", reason: "Broken pipe"))
        }
    }

    @Test func signalsWhileTheFileIsSavedDoNotInterruptTheSave() async throws {
        let fixture = try Fixture()
        let hook = SignalHook()
        let code = try await TranscribeRun.run(
            fileArgument: fixture.audio.path, language: "ja-JP", timestamps: false, toStandardOutput: false,
            engine: FakeEngine(Self.script), watchSignals: hook.install,
            save: { (text, audio, _) throws(MeetrecError) in
                // Twice: during recognition the second signal would end the process.
                hook.send(SIGINT)
                hook.send(SIGTERM)
                return try TranscriptOutput.write(text, forAudio: audio)
            })
        #expect(code == 0)
        #expect(fixture.files == ["meeting.txt", "meeting.wav"])
        #expect(try String(contentsOf: fixture.directory.appendingPathComponent("meeting.txt"), encoding: .utf8) == "前半です。\n後半です。\n")
    }

    @Test func reactionToSignalsDependsOnWhatTheRunIsDoing() {
        #expect(TranscribeRun.reaction(toSignal: 1, during: .recognising) == .cancelRecognition)
        #expect(TranscribeRun.reaction(toSignal: 2, during: .recognising) == .exitNow)
        #expect(TranscribeRun.reaction(toSignal: 3, during: .recognising) == .exitNow)
        // A temporary file exists only while saving, and saving ends by itself.
        #expect(TranscribeRun.reaction(toSignal: 1, during: .saving) == .ignore)
        #expect(TranscribeRun.reaction(toSignal: 5, during: .saving) == .ignore)
        // A reader that stopped reading must not make meetrec unstoppable.
        #expect(TranscribeRun.reaction(toSignal: 1, during: .printing) == .exitNow)
    }

    @Test func cancellingTheCallerStopsTheEngine() async throws {
        let fixture = try Fixture()
        let engine = FakeEngine([.event(.started(duration: 3600)), .hang])
        let run = Task {
            try await TranscribeRun.run(
                fileArgument: fixture.audio.path, language: "ja-JP", timestamps: false, toStandardOutput: false,
                engine: engine, watchSignals: { _ in nil })
        }
        #expect(await eventually { engine.reachedHang.withLock { $0 } })
        run.cancel()
        await #expect(throws: MeetrecError.transcriptionFailed("cancelled")) { try await run.value }
        #expect(engine.sawCancellation.withLock { $0 })
        #expect(fixture.files == ["meeting.wav"])
    }

    @Test func modelDownloadAndReleaseEventsDoNotDisturbTheResult() async throws {
        let fixture = try Fixture()
        let steps: [FakeEngine.Step] = [
            .event(.releasedModel(language: "fr-FR")), .event(.downloadingModel(fraction: 0)), .event(.downloadingModel(fraction: .nan)),
            .event(.downloadingModel(fraction: 7)), .event(.started(duration: 60)), .event(.result(result(0, 60, "本文。"))),
        ]
        let code = try await TranscribeRun.run(
            fileArgument: fixture.audio.path, language: "en-US", timestamps: false, toStandardOutput: false,
            engine: FakeEngine(steps), watchSignals: { _ in nil })
        #expect(code == 0)
        #expect(try String(contentsOf: fixture.directory.appendingPathComponent("meeting.txt"), encoding: .utf8) == "本文。\n")
    }

    @Test func statusLineShowsPositionPercentAndElapsedTime() {
        #expect(TranscribeRun.statusLine(done: 754, duration: 1926, elapsed: "00:00:21") == "Transcribing: 00:12:34 / 00:32:06 (39%), elapsed 00:00:21")
        #expect(TranscribeRun.statusLine(done: 99, duration: 60, elapsed: "00:00:01").contains("00:01:00 / 00:01:00 (100%)"))
        #expect(TranscribeRun.statusLine(done: 0, duration: 0, elapsed: "00:00:00").contains("(0%)"))
    }
}

@Suite struct TranscriptionSupportTests {
    @Test(arguments: [(15, 0), (15, 7), (16, 0), (25, 9)])
    func olderSystemsGetAClearError(major: Int, minor: Int) {
        let version = OperatingSystemVersion(majorVersion: major, minorVersion: minor, patchVersion: 0)
        #expect(TranscriptionSupport.requiredOSError(for: version) == .transcriptionRequiresNewerOS(current: "\(major).\(minor)"))
        #expect(throws: MeetrecError.transcriptionRequiresNewerOS(current: "\(major).\(minor)")) {
            try TranscriptionSupport.defaultEngine(osVersion: version)
        }
    }

    @Test(arguments: [(26, 0), (26, 4), (27, 0), (30, 1)])
    func macOS26AndLaterAreSupported(major: Int, minor: Int) {
        #expect(TranscriptionSupport.requiredOSError(for: .init(majorVersion: major, minorVersion: minor, patchVersion: 0)) == nil)
    }

    @Test func aLanguageIsGivenUpOnlyWhenTheLimitIsReached() {
        let release = { (reserved: [String], requested: String) in
            ModelReservations.localeToRelease(reserved: reserved, requested: requested, limit: 5, keep: "ja-JP")
        }
        #expect(release([], "en-US") == nil)
        #expect(release(["ja-JP", "en-US", "fr-FR", "de-DE"], "ko-KR") == nil)
        #expect(release(["ja-JP", "en-US", "fr-FR", "de-DE", "ko-KR"], "en-US") == nil)
        // Full: the default language is the last one to go.
        #expect(release(["ja-JP", "en-US", "fr-FR", "de-DE", "ko-KR"], "zh-CN") == "en-US")
        #expect(release(["en-US", "ja-JP", "fr-FR", "de-DE", "ko-KR", "it-IT"], "zh-CN") == "en-US")
        #expect(ModelReservations.localeToRelease(reserved: ["ja-JP"], requested: "en-US", limit: 1, keep: "ja-JP") == "ja-JP")
        // Releasing one at a time until there is room ends, also when the limit shrank.
        var reserved = ["ja-JP", "en-US", "fr-FR", "de-DE", "ko-KR", "it-IT", "es-ES"]
        while let victim = release(reserved, "zh-CN") { reserved.removeAll { $0 == victim } }
        #expect(reserved == ["ja-JP", "ko-KR", "it-IT", "es-ES"])
        #expect(ModelReservations.localeToRelease(reserved: [], requested: "en-US", limit: 0) == nil)
    }

    @Test func timesThatAreNotNumbersNeverCrashTheFormatting() {
        #expect(Console.elapsed(.nan) == "00:00:00")
        #expect(Console.elapsed(.infinity) == "00:00:00")
        #expect(Console.elapsed(-.infinity) == "00:00:00")
        #expect(Console.elapsed(1e300).hasSuffix(":46:40"))
        var transcript = Transcript()
        transcript.add(result(5, 6, "b."))
        transcript.add(RecognizedResult(start: .nan, end: .infinity, tokens: [Token("a.", start: .nan)]))
        transcript.add(RecognizedResult(start: 7, end: .nan, tokens: [Token("c.", start: -.infinity)]))
        #expect(transcript.text(timestamps: true) == "[00:00:00] a.\n[00:00:05] b.\n[00:00:07] c.\n")
        #expect(transcript.finalizedThrough == 7)
    }

    @Test func transcriptionErrorsHaveMessageHintAndExitCode() {
        let errors: [MeetrecError] = [
            .inputNotFound("/x"), .inputNotAFile("/x"), .inputNotReadable("/x"), .unreadableAudio("/x", reason: "r"),
            .transcriptionRequiresNewerOS(current: "15.5"), .transcriptionUnavailable, .unsupportedLanguage("xx", supported: ["ja-JP"]),
            .unsupportedLanguage("xx", supported: []), .modelDownloadFailed("ja-JP", reason: "r"), .transcriptionFailed("r"),
            .cannotWriteTranscript("/x", reason: "r"),
        ]
        for error in errors {
            #expect(!error.message.isEmpty && !error.hint.isEmpty)
            #expect(error.exitCode > 0 && error.exitCode != 64)
        }
        #expect(MeetrecError.unsupportedLanguage("xx", supported: ["en-US", "ja-JP"]).hint.contains("en-US, ja-JP"))
        #expect(MeetrecError.transcriptionRequiresNewerOS(current: "15.5").message.contains("15.5"))
        #expect(MeetrecError.inputNotFound("/x").exitCode == 66)
    }
}
