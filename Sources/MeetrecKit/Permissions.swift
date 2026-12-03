@preconcurrency import AVFoundation

/// Microphone permission through the public AVFoundation API. macOS attributes the request
/// to the app that launched meetrec (usually the terminal), and shows its prompt once.
///
/// System audio capture has no public preflight API. macOS asks on the first tap; when it
/// is denied the tap delivers silence, which the command reports after recording.
public enum Permissions {
    public enum Microphone: Equatable, Sendable {
        case granted, denied, undetermined
    }

    public static func microphoneStatus() -> Microphone {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: .granted
        case .notDetermined: .undetermined
        case .denied, .restricted: .denied
        @unknown default: .denied
        }
    }

    /// Returns normally when access is granted, prompting first if it was never asked.
    public static func ensureMicrophoneAccess(
        status: () -> Microphone = microphoneStatus,
        request: () async -> Bool = { await AVCaptureDevice.requestAccess(for: .audio) },
        onPrompt: () -> Void = {}
    ) async throws(MeetrecError) {
        switch status() {
        case .granted:
            return
        case .denied:
            throw .microphonePermissionDenied
        case .undetermined:
            onPrompt()
            guard await request() else { throw .microphonePermissionDenied }
        }
    }
}
