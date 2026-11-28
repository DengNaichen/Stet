import AVFoundation
import Foundation

protocol MicrophonePermissionProviding: Sendable {
    func requestPermission() async throws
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
