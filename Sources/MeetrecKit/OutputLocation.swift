import Foundation

/// Resolves and prepares the directory recordings are written to, and picks
/// non-conflicting file names inside it.
public enum OutputLocation {
    /// Turns the user's directory argument into an absolute, existing, writable directory.
    /// Creates the directory (and parents) when it does not exist yet.
    public static func prepareDirectory(
        _ argument: String?,
        currentDirectory: String = FileManager.default.currentDirectoryPath,
        fileManager: FileManager = .default
    ) throws(MeetrecError) -> URL {
        let url = resolve(argument, currentDirectory: currentDirectory)
        let path = url.path

        var isDirectory: ObjCBool = false
        if fileManager.fileExists(atPath: path, isDirectory: &isDirectory) {
            guard isDirectory.boolValue else { throw .notADirectory(path) }
        } else {
            do {
                try fileManager.createDirectory(at: url, withIntermediateDirectories: true)
            } catch {
                throw .cannotCreateDirectory(path, reason: underlyingReason(error))
            }
        }
        guard fileManager.isWritableFile(atPath: path) else { throw .directoryNotWritable(path) }
        return url
    }

    /// Absolute, standardized URL for the argument. `nil` or "" means the current directory.
    static func resolve(_ argument: String?, currentDirectory: String) -> URL {
        let raw = (argument?.isEmpty ?? true) ? "." : argument!
        let expanded = (raw as NSString).expandingTildeInPath
        let base = URL(fileURLWithPath: currentDirectory, isDirectory: true)
        return URL(fileURLWithPath: expanded, isDirectory: true, relativeTo: base).standardizedFileURL
    }

    /// `2026-12-03_17-10-00.m4a`, using the local time zone.
    public static func baseName(for date: Date, timeZone: TimeZone = .current) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = timeZone
        formatter.dateFormat = "yyyy-MM-dd_HH-mm-ss"
        return formatter.string(from: date)
    }

    /// The first `<base>.m4a`, `<base>-2.m4a`, `<base>-3.m4a`, ... that does not exist yet.
    /// The writer still refuses to overwrite, so a race only causes an error, never data loss.
    public static func uniqueFileURL(
        in directory: URL,
        date: Date,
        timeZone: TimeZone = .current,
        exists: (URL) -> Bool = isOccupied
    ) throws(MeetrecError) -> URL {
        let base = baseName(for: date, timeZone: timeZone)
        for index in 1...9999 {
            let name = index == 1 ? "\(base).m4a" : "\(base)-\(index).m4a"
            let candidate = directory.appendingPathComponent(name, isDirectory: false)
            if !exists(candidate) { return candidate }
        }
        throw .noAvailableFileName(directory.path)
    }

    /// True when anything has this name, including a symbolic link whose target is missing
    /// (`fileExists` follows links and would call that free).
    public static func isOccupied(_ url: URL) -> Bool {
        (try? FileManager.default.attributesOfItem(atPath: url.path)) != nil
    }

    private static func underlyingReason(_ error: Error) -> String {
        let nsError = error as NSError
        if let underlying = nsError.userInfo[NSUnderlyingErrorKey] as? NSError {
            return underlying.localizedDescription
        }
        return nsError.localizedDescription
    }
}
