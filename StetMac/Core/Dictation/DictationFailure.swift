import Foundation
import StetASR
import StetAI
import StetCore

// Capture and transcription callers use the same failure values as the session.
typealias SpeechServiceError = DictationFailure

enum DictationFailure: LocalizedError, Equatable, Sendable {
    enum Classification: Equatable, Sendable {
        case permissions
        case configuration
        case authentication
        case network
        case noSpeech
        case output
        case service
        case state
        case unknown
    }

    case microphonePermissionDenied
    case unsupportedLocale
    case unsupportedAudioFormat
    case failedToStart
    case emptyTranscription
    case alreadyRecording
    case notRecording
    case missingProviderConfiguration(requirements: [ProviderConfigurationRequirement])
    case missingAPIKey(provider: DictationProvider)
    case invalidBaseURL(provider: DictationProvider)
    case invalidResponse(provider: DictationProvider)
    case providerAPI(provider: DictationProvider, statusCode: Int?, message: String)
    case network(code: URLError.Code, message: String)
    case clipboardWriteFailed
    case autoPastePermissionMissing
    case pasteVerificationUnavailable
    case pasteVerificationFailed
    case unknown(message: String)

    var classification: Classification {
        switch self {
        case .microphonePermissionDenied:
            return .permissions
        case .unsupportedLocale,
            .unsupportedAudioFormat,
            .failedToStart,
            .invalidResponse:
            return .service
        case .emptyTranscription:
            return .noSpeech
        case .alreadyRecording, .notRecording:
            return .state
        case .clipboardWriteFailed, .pasteVerificationUnavailable, .pasteVerificationFailed:
            return .output
        case .autoPastePermissionMissing:
            return .permissions
        case .missingProviderConfiguration,
            .missingAPIKey,
            .invalidBaseURL:
            return .configuration
        case .providerAPI(_, let statusCode, _):
            switch statusCode {
            case 401, 403:
                return .configuration
            case 408:
                return .network
            default:
                return .service
            }

        case .network:
            return .network
        case .unknown:
            return .unknown
        }
    }

    var statusText: String {
        switch self {
        case .microphonePermissionDenied:
            return "Microphone access required"
        case .unsupportedLocale:
            return "Language unavailable"
        case .unsupportedAudioFormat:
            return "Audio format unavailable"
        case .failedToStart:
            return "Couldn't start dictation"
        case .emptyTranscription:
            return "No speech detected"
        case .alreadyRecording, .notRecording:
            return "Dictation state mismatch"
        case .missingProviderConfiguration:
            return "Provider configuration required"
        case .missingAPIKey(let provider):
            return "\(provider.displayName) API key required"
        case .invalidBaseURL(let provider):
            return "\(provider.displayName) configuration invalid"
        case .invalidResponse(let provider):
            return "\(provider.displayName) returned invalid data"
        case .providerAPI(let provider, _, _):
            return "\(provider.displayName) request failed"
        case .network:
            return "Network problem"
        case .clipboardWriteFailed:
            return "Clipboard write failed"
        case .autoPastePermissionMissing:
            return "Input control permission required"
        case .pasteVerificationUnavailable, .pasteVerificationFailed:
            return "Text copied to clipboard"
        case .unknown:
            return "Something went wrong"
        }
    }

    var message: String {
        switch self {
        case .alreadyRecording:
            return "A dictation session is already in progress."
        case .notRecording:
            return "There is no active dictation session to stop."
        case .microphonePermissionDenied:
            return "Microphone access is required to start dictation."
        case .unsupportedLocale:
            return "The current language is not available for on-device dictation."
        case .unsupportedAudioFormat:
            return "This device could not provide a compatible audio format for transcription."
        case .failedToStart:
            return "The dictation engine could not be started."
        case .emptyTranscription:
            return "No speech was captured. Try speaking a little closer to the microphone."
        case .missingProviderConfiguration(let requirements):
            return Self.configurationMessage(requirements)
        case .missingAPIKey(let provider):
            return OpenAIError.missingAPIKey(provider: provider).localizedDescription
        case .invalidBaseURL(let provider):
            return OpenAIError.invalidBaseURL(provider: provider).localizedDescription
        case .invalidResponse(let provider):
            return OpenAIError.invalidResponse(provider: provider).localizedDescription
        case .providerAPI(let provider, let statusCode, let message):
            return OpenAIError.api(provider: provider, statusCode: statusCode, message: message).localizedDescription
        case .network(_, let message):
            return message
        case .clipboardWriteFailed:
            return "Failed to write text to clipboard. Please try again or paste manually."
        case .autoPastePermissionMissing:
            return
                "Stet needs Input Monitoring or Accessibility permission to paste text automatically. Text has been copied to clipboard."
        case .pasteVerificationUnavailable:
            return
                "Stet could not verify the paste because the target app did not expose enough text metadata. Text has been copied to clipboard."
        case .pasteVerificationFailed:
            return "Could not verify text was pasted successfully. Text has been copied to clipboard as a fallback."
        case .unknown(let message):
            return message
        }
    }

    private static func configurationMessage(_ requirements: [ProviderConfigurationRequirement]) -> String {
        let normalizedRequirements = requirements.sorted {
            if $0.step == $1.step {
                return $0.provider.displayName < $1.provider.displayName
            }

            return $0.step.rawValue < $1.step.rawValue
        }

        guard let firstRequirement = normalizedRequirements.first else {
            return "Provider configuration is incomplete."
        }

        if normalizedRequirements.count == 1 {
            return
                "Add a \(firstRequirement.provider.displayName) API key to use \(firstRequirement.provider.displayName) for \(firstRequirement.step.displayName)."
        }

        let detail =
            normalizedRequirements
            .map { "\($0.provider.displayName) for \($0.step.displayName)" }
            .joined(separator: ", ")
        return "Add API keys for \(detail) before starting dictation."
    }

    var preservesRecoveredTextInClipboard: Bool {
        switch self {
        case .autoPastePermissionMissing, .pasteVerificationUnavailable, .pasteVerificationFailed:
            return true
        default:
            return false
        }
    }

    var isInsufficientFunds: Bool {

        if case .providerAPI(_, let statusCode, _) = self, statusCode == 402 {
            return true
        }
        return false
    }

    var surfaceErrorMessage: String {
        if isInsufficientFunds {
            return String(localized: "Monthly quota reached.")
        }
        return String(localized: "Something went wrong.")
    }

    var errorDescription: String? {
        message
    }

    static func from(_ error: any Error) -> Self {
        if let failure = error as? Self {
            return failure
        }

        if case AppleSpeechAssetError.unsupportedLocale = error { return .unsupportedLocale }

        if let openAIError = error as? OpenAIError {
            switch openAIError {
            case .missingAPIKey(let provider):
                return .missingAPIKey(provider: provider)
            case .invalidBaseURL(let provider):
                return .invalidBaseURL(provider: provider)
            case .invalidResponse(let provider):
                return .invalidResponse(provider: provider)
            case .api(let provider, let statusCode, let message):
                return .providerAPI(provider: provider, statusCode: statusCode, message: message)
            case .missingTranscriptionText, .missingRewriteText:
                return .invalidResponse(provider: .openAI)
            case .fileNotFound(let url):
                return .unknown(message: "The audio file could not be found at \(url.path).")
            }
        }

        if let urlError = error as? URLError {
            return .network(code: urlError.code, message: urlError.localizedDescription)
        }

        let message = (error as? LocalizedError)?.errorDescription?.trimmingCharacters(in: .whitespacesAndNewlines)
        let localizedDescription = error.localizedDescription.trimmingCharacters(in: .whitespacesAndNewlines)
        return .unknown(message: message?.isEmpty == false ? message! : localizedDescription)
    }
}
