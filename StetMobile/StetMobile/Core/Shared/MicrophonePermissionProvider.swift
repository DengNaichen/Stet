import AVFoundation
import Foundation
import Speech

protocol MicrophonePermissionProviding: Sendable {
    func requestPermission() async throws
}

enum SpeechRecognitionAuthorizationHelper {
    /// Requests `SFSpeechRecognizer` authorization once from the containing app so the keyboard
    /// extension can fall back to `SFSpeechRecognizer` when iOS 26 `SpeechAnalyzer` assets are
    /// unavailable in the keyboard sandbox.
    static func requestIfNotDetermined() {
        guard SFSpeechRecognizer.authorizationStatus() == .notDetermined else { return }
        SFSpeechRecognizer.requestAuthorization { status in
            KeyboardDiagnosticLog.record("app_sf_speech_auth_result status=\(status.rawValue)")
        }
    }
}

enum MicrophonePermissionError: LocalizedError {
    case denied

    var errorDescription: String? {
        "Microphone permission was not granted."
    }
}

struct SystemMicrophonePermissionProvider: MicrophonePermissionProviding {
    func requestPermission() async throws {
        let granted: Bool
        if #available(iOS 17.0, *) {
            granted = await AVAudioApplication.requestRecordPermission()
        } else {
            granted = await withCheckedContinuation { continuation in
                AVAudioSession.sharedInstance().requestRecordPermission { granted in
                    continuation.resume(returning: granted)
                }
            }
        }

        guard granted else { throw MicrophonePermissionError.denied }
    }
}

/// Checks whether microphone permission has already been granted by the containing app without
/// attempting to trigger a system permission prompt from inside a keyboard extension.
struct ExistingMicrophonePermissionProvider: MicrophonePermissionProviding {
    func requestPermission() async throws {
        guard AVAudioApplication.shared.recordPermission == .granted else {
            throw MicrophonePermissionError.denied
        }
    }
}
