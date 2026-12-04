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
    static func candidate(forAudio audio: String, index: Int, fileExtension: String = "txt") -> String {
        let base = (audio as NSString).deletingPathExtension
        return index == 1 ? "\(base).\(fileExtension)" : "\(base)-\(index).\(fileExtension)"
    }

    /// Writes the transcript next to the audio file and returns where it went.
    ///
    /// The text is written to a temporary file, which is then moved to the first free name
    /// with a rename that refuses to replace anything. A reader therefore sees either no
    /// file or the complete transcript, and two runs can never end up with the same name.
    public static func write(_ text: String, forAudio audio: String, fileExtension: String = "txt") throws(MeetrecError) -> String {
        try write(text, forAudio: audio, fileExtension: fileExtension, place: placeExclusively)
    }

    /// `place` moves the temporary file to a name nothing else has; it returns an errno, or 0.
    static func write(_ text: String, forAudio audio: String, fileExtension: String = "txt", place: (String, String) -> Int32) throws(MeetrecError) -> String {
        let directory = (audio as NSString).deletingLastPathComponent
        let temporary = (directory as NSString).appendingPathComponent(".meetrec-\(UUID().uuidString).tmp")
        // O_EXCL: never write through something that already has this name, link or not.
        let descriptor = open(temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o666)
        guard descriptor >= 0 else { throw .cannotWriteTranscript(directory, reason: describe(errno)) }
        var failure = FileDescriptorOutput.writeAll(text, to: descriptor)
        if close(descriptor) != 0, failure == 0 { failure = errno }
        guard failure == 0 else {
            unlink(temporary)
            throw .cannotWriteTranscript(directory, reason: describe(failure))
        }
        for index in 1...9999 {
            let destination = candidate(forAudio: audio, index: index, fileExtension: fileExtension)
            let code = place(temporary, destination)
            if code == 0 { return destination }
            if code == EEXIST { continue }
            unlink(temporary)
            throw .cannotWriteTranscript(destination, reason: describe(code))
        }
        unlink(temporary)
        throw .noAvailableFileName(directory)
    }

    /// Renames without replacing. Returns EEXIST when the name is taken (a dangling
    /// symbolic link counts as taken).
    static func placeExclusively(_ temporary: String, at destination: String) -> Int32 {
        if renamex_np(temporary, destination, UInt32(RENAME_EXCL)) == 0 { return 0 }
        let code = errno
        // Some file systems (FAT, some network shares) cannot rename exclusively.
        return code == ENOTSUP ? placeByClaiming(temporary, at: destination) : code
    }

    /// For file systems without an exclusive rename: claim the name with O_EXCL, then
    /// rename over the claim. The name is empty for a moment, but still never shared.
    static func placeByClaiming(_ temporary: String, at destination: String) -> Int32 {
        let descriptor = open(destination, O_WRONLY | O_CREAT | O_EXCL, 0o666)
        guard descriptor >= 0 else { return errno }
        close(descriptor)
        guard rename(temporary, destination) != 0 else { return 0 }
        let code = errno
        unlink(destination)
        return code
    }

    private static func describe(_ code: Int32) -> String {
        String(cString: strerror(code))
    }
}

enum FileDescriptorOutput {
    /// Writes all of `text`. Returns 0, or the errno of the write that failed.
    static func writeAll(_ text: String, to descriptor: Int32) -> Int32 {
        var bytes = Array(text.utf8)[...]
        while !bytes.isEmpty {
            let written = bytes.withUnsafeBytes { Darwin.write(descriptor, $0.baseAddress, $0.count) }
            if written < 0 {
                let code = errno
                if code == EINTR { continue }
                return code
            }
            // write(2) reports no progress only for a zero-length request; treat it as an I/O error.
            guard written > 0 else { return EIO }
            bytes = bytes.dropFirst(written)
        }
        return 0
    }
}
