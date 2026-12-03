import Foundation
import Testing
@testable import MeetrecKit

@Suite struct OutputLocationTests {
    @Test func noArgumentUsesCurrentDirectory() throws {
        let directory = try makeTemporaryDirectory()
        let url = try OutputLocation.prepareDirectory(nil, currentDirectory: directory.path)
        #expect(url.path == directory.path)
    }

    @Test func emptyArgumentUsesCurrentDirectory() throws {
        let directory = try makeTemporaryDirectory()
        #expect(try OutputLocation.prepareDirectory("", currentDirectory: directory.path).path == directory.path)
    }

    @Test func absolutePathIsUsedAsIs() throws {
        let directory = try makeTemporaryDirectory()
        let url = try OutputLocation.prepareDirectory(directory.path, currentDirectory: "/")
        #expect(url.path == directory.path)
    }

    @Test func relativePathResolvesAgainstCurrentDirectory() throws {
        let directory = try makeTemporaryDirectory()
        let url = try OutputLocation.prepareDirectory("a/../b/./c", currentDirectory: directory.path)
        #expect(url.path == directory.appendingPathComponent("b/c").path)
        #expect(FileManager.default.fileExists(atPath: url.path))
        #expect(!FileManager.default.fileExists(atPath: directory.appendingPathComponent("a").path))
    }

    @Test func tildeExpandsToHome() {
        let url = OutputLocation.resolve("~/meetings", currentDirectory: "/tmp")
        #expect(url.path == NSHomeDirectory() + "/meetings")
    }

    @Test func pathWithSpacesAndJapanese() throws {
        let directory = try makeTemporaryDirectory()
        let name = "会議 録音/2026年 12月"
        let url = try OutputLocation.prepareDirectory(name, currentDirectory: directory.path)
        #expect(url.path == directory.path + "/" + name)
        var isDirectory: ObjCBool = false
        #expect(FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) && isDirectory.boolValue)
    }

    @Test func missingDirectoryIsCreatedWithParents() throws {
        let directory = try makeTemporaryDirectory()
        let url = try OutputLocation.prepareDirectory(directory.path + "/x/y/z")
        #expect(FileManager.default.fileExists(atPath: url.path))
    }

    @Test func fileInsteadOfDirectoryFails() throws {
        let directory = try makeTemporaryDirectory()
        let file = directory.appendingPathComponent("notes.txt")
        try Data("x".utf8).write(to: file)
        #expect(throws: MeetrecError.notADirectory(file.path)) {
            try OutputLocation.prepareDirectory(file.path)
        }
    }

    @Test func fileAsParentFails() throws {
        let directory = try makeTemporaryDirectory()
        let file = directory.appendingPathComponent("notes.txt")
        try Data("x".utf8).write(to: file)
        do {
            _ = try OutputLocation.prepareDirectory(file.path + "/sub")
            Issue.record("expected failure")
        } catch {
            guard case .cannotCreateDirectory = error else { Issue.record("unexpected \(error)"); return }
            #expect(error.exitCode == 73)
        }
    }

    @Test func unwritableDirectoryFails() throws {
        let directory = try makeTemporaryDirectory()
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: directory.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: directory.path) }
        #expect(throws: MeetrecError.directoryNotWritable(directory.path)) {
            try OutputLocation.prepareDirectory(directory.path)
        }
    }

    @Test func cannotCreateInsideUnwritableDirectory() throws {
        let directory = try makeTemporaryDirectory()
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: directory.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: directory.path) }
        do {
            _ = try OutputLocation.prepareDirectory(directory.path + "/new")
            Issue.record("expected failure")
        } catch {
            guard case .cannotCreateDirectory = error else { Issue.record("unexpected \(error)"); return }
        }
    }

    @Test func fileNameUsesStartTimeInGivenTimeZone() throws {
        let date = Date(timeIntervalSince1970: 1_796_285_400)  // 2026-12-03 08:10:00 UTC
        let tokyo = try #require(TimeZone(identifier: "Asia/Tokyo"))
        #expect(OutputLocation.baseName(for: date, timeZone: tokyo) == "2026-12-03_17-10-00")
        #expect(OutputLocation.baseName(for: date, timeZone: TimeZone(identifier: "UTC")!) == "2026-12-03_08-10-00")
    }

    @Test func fileNameAvoidsExistingFiles() throws {
        let directory = try makeTemporaryDirectory()
        let date = Date(timeIntervalSince1970: 1_796_285_400)
        let utc = TimeZone(identifier: "UTC")!
        let first = try OutputLocation.uniqueFileURL(in: directory, date: date, timeZone: utc)
        #expect(first.lastPathComponent == "2026-12-03_08-10-00.m4a")
        try Data().write(to: first)
        let second = try OutputLocation.uniqueFileURL(in: directory, date: date, timeZone: utc)
        #expect(second.lastPathComponent == "2026-12-03_08-10-00-2.m4a")
        try Data().write(to: second)
        let third = try OutputLocation.uniqueFileURL(in: directory, date: date, timeZone: utc)
        #expect(third.lastPathComponent == "2026-12-03_08-10-00-3.m4a")
        #expect(try Data(contentsOf: first).isEmpty)
    }

    /// A link whose target is missing still occupies the name; writing "through" it must not happen.
    @Test func danglingSymbolicLinkCountsAsExisting() throws {
        let directory = try makeTemporaryDirectory()
        let date = Date(timeIntervalSince1970: 1_796_285_400)
        let utc = TimeZone(identifier: "UTC")!
        let link = directory.appendingPathComponent("2026-12-03_08-10-00.m4a")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: directory.appendingPathComponent("missing-target"))
        #expect(!FileManager.default.fileExists(atPath: link.path))
        let url = try OutputLocation.uniqueFileURL(in: directory, date: date, timeZone: utc)
        #expect(url.lastPathComponent == "2026-12-03_08-10-00-2.m4a")
    }

    @Test func symbolicLinkToDirectoryIsAccepted() throws {
        let directory = try makeTemporaryDirectory()
        let target = directory.appendingPathComponent("real")
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        let link = directory.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
        #expect(try OutputLocation.prepareDirectory(link.path).path == link.path)
    }

    @Test func fileNameGivesUpWhenEverythingExists() throws {
        #expect(throws: MeetrecError.noAvailableFileName("/tmp")) {
            try OutputLocation.uniqueFileURL(in: URL(fileURLWithPath: "/tmp"), date: Date(), exists: { _ in true })
        }
    }
}
