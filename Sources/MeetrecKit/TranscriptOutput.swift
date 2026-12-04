import Foundation

/// Decides where a transcript goes and writes it without ever replacing an existing file.
public enum TranscriptOutput {
    /// Absolute URL of the audio file argument. Relative paths resolve against the working directory.
    public static func resolveInput(
        _ argument: String,
        currentDirectory: String = FileManager.default.currentDirectoryPath,
        fileManager: FileManager = .default
    ) throws(MeetrecError) -> URL {
        let expanded = (argument as NSString).expandingTildeInPath
        let base = URL(fileURLWithPath: currentDirectory, isDirectory: true)
        let url = URL(fileURLWithPath: expanded, isDirectory: false, relativeTo: base).standardizedFileURL
        var isDirectory: ObjCBool = false
        guard fileManager.fileExists(atPath: url.path, isDirectory: &isDirectory) else { throw .inputNotFound(url.path) }
        guard !isDirectory.boolValue else { throw .inputNotAFile(url.path) }
        guard fileManager.isReadableFile(atPath: url.path) else { throw .inputNotReadable(url.path) }
        return url
    }

    /// Fails early, before a long transcription, when the transcript could not be saved.
    public static func checkWritableDirectory(for audio: URL, fileManager: FileManager = .default) throws(MeetrecError) {
        let directory = audio.deletingLastPathComponent().path
        guard fileManager.isWritableFile(atPath: directory) else { throw .directoryNotWritable(directory) }
    }

    /// `meeting.m4a` -> `meeting.txt`, then `meeting-2.txt`, `meeting-3.txt`, ...
    static func candidate(for audio: URL, index: Int) -> URL {
        let directory = audio.deletingLastPathComponent()
        let base = audio.deletingPathExtension().lastPathComponent
        return directory.appendingPathComponent(index == 1 ? "\(base).txt" : "\(base)-\(index).txt", isDirectory: false)
    }

    /// Writes the transcript next to the audio file and returns where it went.
    ///
    /// The text is written to a temporary file first. The final name is then claimed with
    /// O_EXCL, so two runs can never pick the same name, and the temporary file is renamed
    /// over that claim. A reader therefore sees either no file or the complete transcript.
    public static func write(_ text: String, forAudio audio: URL) throws(MeetrecError) -> URL {
        let directory = audio.deletingLastPathComponent()
        let temporary = directory.appendingPathComponent(".meetrec-\(UUID().uuidString).tmp", isDirectory: false)
        do {
            try Data(text.utf8).write(to: temporary)
        } catch {
            try? FileManager.default.removeItem(at: temporary)
            throw .cannotWriteTranscript(directory.path, reason: error.localizedDescription)
        }
        for index in 1...9999 {
            let destination = candidate(for: audio, index: index)
            let descriptor = open(destination.path, O_WRONLY | O_CREAT | O_EXCL, 0o666)
            if descriptor < 0 {
                if errno == EEXIST { continue }
                let reason = String(cString: strerror(errno))
                try? FileManager.default.removeItem(at: temporary)
                throw .cannotWriteTranscript(destination.path, reason: reason)
            }
            close(descriptor)
            if rename(temporary.path, destination.path) != 0 {
                let reason = String(cString: strerror(errno))
                try? FileManager.default.removeItem(at: destination)
                try? FileManager.default.removeItem(at: temporary)
                throw .cannotWriteTranscript(destination.path, reason: reason)
            }
            return destination
        }
        try? FileManager.default.removeItem(at: temporary)
        throw .noAvailableFileName(directory.path)
    }
}
