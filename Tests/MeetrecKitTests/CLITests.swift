import Foundation
import Testing

/// Runs the built `meetrec` binary. Only paths that end before any audio device is opened
/// are exercised here, so the tests need no permissions or hardware.
@Suite struct CLITests {
    struct Output {
        var status: Int32
        var stdout: String
        var stderr: String
    }

    static let binary: URL = {
        // Tests/MeetrecKitTests/CLITests.swift -> package root
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let bundle = Bundle(for: Marker.self).bundleURL  // .build/<triple>/<config>/meetrecPackageTests.xctest
        let sameConfiguration = bundle.deletingLastPathComponent().appendingPathComponent("meetrec")
        return FileManager.default.isExecutableFile(atPath: sameConfiguration.path) ? sameConfiguration : root.appendingPathComponent(".build/debug/meetrec")
    }()

    final class Marker {}

    static func run(_ arguments: [String], currentDirectory: URL? = nil) throws -> Output {
        let process = Process()
        process.executableURL = binary
        process.arguments = arguments
        process.currentDirectoryURL = currentDirectory
        let stdout = Pipe(), stderr = Pipe()
        process.standardOutput = stdout
        process.standardError = stderr
        process.standardInput = FileHandle.nullDevice
        try process.run()
        let out = stdout.fileHandleForReading.readDataToEndOfFile()
        let err = stderr.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return Output(status: process.terminationStatus, stdout: String(decoding: out, as: UTF8.self), stderr: String(decoding: err, as: UTF8.self))
    }

    @Test func versionPrintsToStdout() throws {
        let output = try Self.run(["--version"])
        #expect(output.status == 0)
        #expect(output.stdout == "0.3.0\n")
        #expect(output.stderr.isEmpty)
    }

    @Test(arguments: ["--help", "-h"])
    func helpPrintsUsage(flag: String) throws {
        let output = try Self.run([flag])
        #expect(output.status == 0)
        #expect(output.stdout.contains("USAGE: meetrec [<directory>]"))
    }

    @Test(arguments: [["--bogus"], ["a", "b"], ["-z"]])
    func invalidArgumentsExitWithUsageError(arguments: [String]) throws {
        let output = try Self.run(arguments)
        #expect(output.status == 64)
        #expect(output.stderr.contains("Error:"))
        #expect(output.stderr.contains("Usage: meetrec"))
        #expect(output.stdout.isEmpty)
    }

    @Test func fileAsDirectoryExplainsCauseAndFix() throws {
        let directory = try makeTemporaryDirectory()
        let file = directory.appendingPathComponent("file.txt")
        try Data("x".utf8).write(to: file)
        let output = try Self.run([file.path])
        #expect(output.status == 73)
        #expect(output.stderr.contains("Error: Output path is not a directory: \(file.path)"))
        #expect(output.stderr.contains("Fix: "))
        #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path) == ["file.txt"])
    }

    @Test func unwritableDirectoryExplainsCauseAndFix() throws {
        let directory = try makeTemporaryDirectory()
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: directory.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: directory.path) }
        let output = try Self.run([directory.path])
        #expect(output.status == 73)
        #expect(output.stderr.contains("Error: Output directory is not writable"))
        #expect(output.stderr.contains("Fix: "))
    }

    @Test func relativeFileArgumentResolvesAgainstWorkingDirectory() throws {
        let directory = try makeTemporaryDirectory()
        try Data("x".utf8).write(to: directory.appendingPathComponent("日本語 file"))
        let output = try Self.run(["日本語 file"], currentDirectory: directory)
        #expect(output.status == 73)
        #expect(output.stderr.contains("\(directory.path)/日本語 file"))
    }

    // Transcription paths that end before the speech model is needed.

    @Test func transcribeMissingFileExplainsCauseAndFixOnStderrOnly() throws {
        let directory = try makeTemporaryDirectory().resolvingSymlinksInPath()
        let output = try Self.run(["-t", "会議 録音.m4a"], currentDirectory: directory)
        #expect(output.status == 66)
        // The child reports its working directory with /private in front of /var.
        #expect(output.stderr.contains("Error: Audio file not found: /"))
        #expect(output.stderr.contains("\(directory.lastPathComponent)/会議 録音.m4a\n"))
        #expect(output.stderr.contains("Fix: "))
        #expect(output.stdout.isEmpty)
        #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path).isEmpty)
    }

    @Test(arguments: [false, true])
    func transcribeRejectsFilesThatAreNotAudio(toStandardOutput: Bool) throws {
        let directory = try makeTemporaryDirectory()
        let file = directory.appendingPathComponent("notes.m4a")
        try Data("not audio".utf8).write(to: file)
        let output = try Self.run(["--transcribe", file.path] + (toStandardOutput ? ["--stdout"] : []))
        #expect(output.status == 65)
        #expect(output.stderr.contains("Error: Cannot read audio from: "))
        #expect(output.stdout.isEmpty)
        #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path) == ["notes.m4a"])
    }

    @Test(arguments: [["dir", "-t", "a.m4a"], ["--stdout"], ["--timestamps"], ["--lang", "en-US"], ["-t"]])
    func transcribeOptionMisuseIsAUsageError(arguments: [String]) throws {
        let output = try Self.run(arguments)
        #expect(output.status == 64)
        #expect(output.stderr.contains("Error:"))
        #expect(output.stderr.contains("Usage: meetrec"))
        #expect(output.stdout.isEmpty)
    }

    @Test func helpShowsTranscribeOptions() throws {
        let output = try Self.run(["--help"])
        #expect(output.status == 0)
        #expect(output.stdout.contains("meetrec --transcribe <file> [--lang <lang>] [--timestamps] [--speakers] [--format <format>] [--stdout]"))
        #expect(output.stdout.contains("-t, --transcribe <file>"))
    }
}
