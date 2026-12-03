import Foundation

/// Every failure meetrec reports to the user. Each case carries a cause, a fix and an exit code.
public enum MeetrecError: Error, Equatable, Sendable {
    case notADirectory(String)
    case cannotCreateDirectory(String, reason: String)
    case directoryNotWritable(String)
    case noAvailableFileName(String)
    case microphonePermissionDenied
    case noInputDevice
    case coreAudio(operation: String, status: Int32)
    case unsupportedStreamFormat(String)
    case captureDidNotStart
    case writerFailed(String)
    case nothingRecorded
    case deviceLost(String)

    public var message: String {
        switch self {
        case .notADirectory(let path):
            "Output path is not a directory: \(path)"
        case .cannotCreateDirectory(let path, let reason):
            "Cannot create output directory: \(path) (\(reason))"
        case .directoryNotWritable(let path):
            "Output directory is not writable: \(path)"
        case .noAvailableFileName(let path):
            "No free file name left in: \(path)"
        case .microphonePermissionDenied:
            "Microphone access is denied."
        case .noInputDevice:
            "No audio input device (microphone) is available."
        case .coreAudio(let operation, let status):
            "Core Audio failed: \(operation) (OSStatus \(status)\(Self.fourCC(status)))"
        case .unsupportedStreamFormat(let description):
            "Unsupported audio stream format: \(description)"
        case .captureDidNotStart:
            "Audio capture did not start: no audio arrived from the devices."
        case .writerFailed(let reason):
            "Failed to write the recording: \(reason)"
        case .nothingRecorded:
            "No audio was captured, so no file was saved."
        case .deviceLost(let reason):
            "Recording stopped because the audio device became unavailable: \(reason)"
        }
    }

    public var hint: String {
        switch self {
        case .notADirectory:
            "Pass a directory, not a file, as the output location."
        case .cannotCreateDirectory, .directoryNotWritable:
            "Choose a directory you can write to, or fix its permissions (ls -ld <dir>)."
        case .noAvailableFileName:
            "Remove old recordings or choose another directory."
        case .microphonePermissionDenied:
            "Allow your terminal app in System Settings > Privacy & Security > Microphone, then run meetrec again."
        case .noInputDevice:
            "Connect a microphone or select an input in System Settings > Sound > Input."
        case .coreAudio, .captureDidNotStart:
            "Check System Settings > Privacy & Security > Microphone and > Screen & System Audio Recording "
                + "(System Audio Recording Only) for your terminal app, then try again."
        case .unsupportedStreamFormat:
            "Select a different input device in System Settings > Sound > Input."
        case .writerFailed:
            "Check free disk space and that the output directory is still available."
        case .nothingRecorded:
            "Record for longer than a moment before stopping."
        case .deviceLost:
            "The audio recorded before the failure was saved. Reconnect the device and run meetrec again."
        }
    }

    /// Exit codes follow sysexits(3).
    public var exitCode: Int32 {
        switch self {
        case .notADirectory, .cannotCreateDirectory, .directoryNotWritable, .noAvailableFileName:
            73  // EX_CANTCREAT
        case .microphonePermissionDenied:
            77  // EX_NOPERM
        case .noInputDevice, .coreAudio, .unsupportedStreamFormat, .captureDidNotStart, .deviceLost:
            69  // EX_UNAVAILABLE
        case .writerFailed, .nothingRecorded:
            74  // EX_IOERR
        }
    }

    private static func fourCC(_ status: Int32) -> String {
        let bytes = withUnsafeBytes(of: UInt32(bitPattern: status).bigEndian, Array.init)
        guard bytes.allSatisfy({ (0x20...0x7E).contains($0) }) else { return "" }
        return " '\(String(decoding: bytes, as: UTF8.self))'"
    }
}
