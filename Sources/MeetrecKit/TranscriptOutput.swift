import Foundation

/// Decides where a transcript goes and writes it without ever replacing an existing file.
///
/// Paths are handled as strings, not URLs: a file URL rewrites Japanese names into their
/// decomposed form, and the transcript should be named exactly like the audio file.
public enum TranscriptOutput {
    /// Absolute path of the audio file argument. Relative paths resolve against the working directory.
    public static func resolveInput(
        _ argument: String,
        currentDirectory: String = FileManager.default.currentDirectoryPath,
        fileManager: FileManager = .default
    ) throws(MeetrecError) -> String {
        let expanded = (argument as NSString).expandingTildeInPath
        let absolute = expanded.hasPrefix("/") ? expanded : (currentDirectory as NSString).appendingPathComponent(expanded)
        let path = (absolute as NSString).standardizingPath
        var isDirectory: ObjCBool = false
        guard fileManager.fileExists(atPath: path, isDirectory: &isDirectory) else { throw .inputNotFound(path) }
        guard !isDirectory.boolValue else { throw .inputNotAFile(path) }
        guard fileManager.isReadableFile(atPath: path) else { throw .inputNotReadable(path) }
        return path
    }

    /// Fails early, before a long transcription, when the transcript could not be saved.
    public static func checkWritableDirectory(forAudio audio: String, fileManager: FileManager = .default) throws(MeetrecError) {
        let directory = (audio as NSString).deletingLastPathComponent
        guard fileManager.isWritableFile(atPath: directory) else { throw .directoryNotWritable(directory) }
    }

    /// `meeting.m4a` -> `meeting.txt`, then `meeting-2.txt`, `meeting-3.txt`, ...
    static func candidate(forAudio audio: String, index: Int) -> String {
        let base = (audio as NSString).deletingPathExtension
        return index == 1 ? "\(base).txt" : "\(base)-\(index).txt"
    }

    /// Writes the transcript next to the audio file and returns where it went.
    ///
    /// The text is written to a temporary file first. The final name is then claimed with
    /// O_EXCL, so two runs can never pick the same name, and the temporary file is renamed
    /// over that claim. A reader therefore sees either no file or the complete transcript.
    public static func write(_ text: String, forAudio audio: String) throws(MeetrecError) -> String {
        let directory = (audio as NSString).deletingLastPathComponent
        let temporary = (directory as NSString).appendingPathComponent(".meetrec-\(UUID().uuidString).tmp")
        do {
            try Data(text.utf8).write(to: URL(fileURLWithPath: temporary))
        } catch {
            unlink(temporary)
            throw .cannotWriteTranscript(directory, reason: error.localizedDescription)
        }
        for index in 1...9999 {
            let destination = candidate(forAudio: audio, index: index)
            let descriptor = open(destination, O_WRONLY | O_CREAT | O_EXCL, 0o666)
            if descriptor < 0 {
                if errno == EEXIST { continue }
                let reason = String(cString: strerror(errno))
                unlink(temporary)
                throw .cannotWriteTranscript(destination, reason: reason)
            }
            close(descriptor)
            if rename(temporary, destination) != 0 {
                let reason = String(cString: strerror(errno))
                unlink(destination)
                unlink(temporary)
                throw .cannotWriteTranscript(destination, reason: reason)
            }
            return destination
        }
        unlink(temporary)
        throw .noAvailableFileName(directory)
    }
}
