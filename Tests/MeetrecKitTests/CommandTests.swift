import ArgumentParser
import Foundation
import Testing
@testable import MeetrecKit

@Suite struct CommandTests {
    @Test func noArguments() throws {
        let command = try MeetrecCommand.parse([])
        #expect(command.directory == nil)
    }

    @Test func directoryArgument() throws {
        #expect(try MeetrecCommand.parse(["~/Documents/meetings"]).directory == "~/Documents/meetings")
        #expect(try MeetrecCommand.parse(["会議 メモ"]).directory == "会議 メモ")
        #expect(try MeetrecCommand.parse(["--", "-odd"]).directory == "-odd")
    }

    @Test(arguments: [["a", "b"], ["--unknown"], ["-x"], ["dir", "--format", "wav"]])
    func invalidArgumentsAreRejected(arguments: [String]) {
        do {
            _ = try MeetrecCommand.parse(arguments)
            Issue.record("expected a parse error for \(arguments)")
        } catch {
            #expect(MeetrecCommand.exitCode(for: error) == .validationFailure)
            #expect(MeetrecCommand.fullMessage(for: error).contains("Usage: meetrec"))
        }
    }

    @Test func helpDescribesUsage() {
        let help = MeetrecCommand.helpMessage()
        #expect(help.contains("USAGE: meetrec [<directory>]"))
        #expect(help.contains("--version"))
        #expect(help.contains("Ctrl+C"))
    }

    @Test(arguments: ["--help", "-h"])
    func helpFlagExitsSuccessfully(flag: String) {
        do {
            _ = try MeetrecCommand.parse([flag])
            Issue.record("expected help request")
        } catch {
            #expect(MeetrecCommand.exitCode(for: error) == .success)
        }
    }

    @Test func versionFlag() {
        do {
            _ = try MeetrecCommand.parse(["--version"])
            Issue.record("expected version request")
        } catch {
            #expect(MeetrecCommand.exitCode(for: error) == .success)
            #expect(MeetrecCommand.message(for: error) == MeetrecCommand.version)
        }
    }

    @Test func elapsedFormatting() {
        #expect(Console.elapsed(0) == "00:00:00")
        #expect(Console.elapsed(59.9) == "00:00:59")
        #expect(Console.elapsed(754) == "00:12:34")
        #expect(Console.elapsed(3600 * 100 + 61) == "100:01:01")
        #expect(Console.elapsed(-5) == "00:00:00")
    }

    @Test func decibelFormatting() {
        #expect(Console.decibels(1) == "0.0 dBFS")
        #expect(Console.decibels(0.5) == "-6.0 dBFS")
        #expect(Console.decibels(0) == "silent")
    }

    @Test func everyErrorHasMessageHintAndExitCode() {
        let errors: [MeetrecError] = [
            .notADirectory("/x"), .cannotCreateDirectory("/x", reason: "r"), .directoryNotWritable("/x"),
            .noAvailableFileName("/x"), .microphonePermissionDenied, .noInputDevice,
            .coreAudio(operation: "start", status: 2_003_332_927), .unsupportedStreamFormat("f"),
            .captureDidNotStart, .writerFailed("disk full"), .nothingRecorded, .deviceLost("gone"),
        ]
        for error in errors {
            #expect(!error.message.isEmpty && !error.hint.isEmpty)
            #expect(error.exitCode > 0 && error.exitCode != 64)
        }
        #expect(MeetrecError.coreAudio(operation: "start", status: 2_003_332_927).message.contains("'who?'"))
        #expect(MeetrecError.microphonePermissionDenied.exitCode == 77)
    }
}

@Suite struct PermissionsTests {
    @Test func grantedDoesNotPrompt() async throws {
        try await Permissions.ensureMicrophoneAccess(status: { .granted }, request: { Issue.record("prompted"); return false })
    }

    @Test func deniedFailsWithoutPrompt() async {
        await #expect(throws: MeetrecError.microphonePermissionDenied) {
            try await Permissions.ensureMicrophoneAccess(status: { .denied }, request: { Issue.record("prompted"); return true })
        }
    }

    @Test func undeterminedPromptsAndHonoursAnswer() async throws {
        nonisolated(unsafe) var prompted = 0
        try await Permissions.ensureMicrophoneAccess(status: { .undetermined }, request: { true }, onPrompt: { prompted += 1 })
        #expect(prompted == 1)
        await #expect(throws: MeetrecError.microphonePermissionDenied) {
            try await Permissions.ensureMicrophoneAccess(status: { .undetermined }, request: { false })
        }
    }
}
