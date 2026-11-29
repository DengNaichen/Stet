import Combine
import Foundation
import StetCore

@MainActor
public final class RewriteCredentialEditor: ObservableObject {
    public enum ValidationState: Equatable {
        case idle
        case validating
        case success
        case failed(String)
    }

    @Published public var apiKeyInput: String {
        didSet { if apiKeyInput != oldValue { resetValidation() } }
    }
    @Published public var customEndpoint: RewriteCustomEndpoint {
        didSet {
            if customEndpoint.baseURL != oldValue.baseURL { resetValidation() }
        }
    }
    @Published public private(set) var validationState: ValidationState = .idle

    public private(set) var provider: DictationProvider
    private let settings: RewriteSettingsStore
    private let validator: any ProviderCredentialValidating
    private let modelProbe: any OpenAICompatibleModelProbing
    private var lastLoadedAPIKey: String
    private var requestID: UUID?

    public init(
        settings: RewriteSettingsStore,
        provider: DictationProvider,
        validator: any ProviderCredentialValidating = ProviderCredentialValidationService(),
        modelProbe: any OpenAICompatibleModelProbing = OpenAICompatibleModelProbe(),
        startsWithSavedKey: Bool = true
    ) {
        self.settings = settings
        self.provider = provider
        self.validator = validator
        self.modelProbe = modelProbe
        lastLoadedAPIKey = startsWithSavedKey ? (try? settings.loadAPIKey(for: provider)) ?? "" : ""
        apiKeyInput = lastLoadedAPIKey
        customEndpoint = settings.customEndpoint
    }

    public func editCustomBaseURL(_ baseURL: String) {
        guard baseURL != customEndpoint.baseURL else { return }
        customEndpoint = RewriteCustomEndpoint(baseURL: baseURL)
    }

    public func refreshSyncedAPIKey(for provider: DictationProvider) {
        if provider != self.provider {
            self.provider = provider
            resetValidation()
            customEndpoint = settings.customEndpoint
            lastLoadedAPIKey = (try? settings.loadAPIKey(for: provider)) ?? ""
            apiKeyInput = lastLoadedAPIKey
            return
        }
        guard apiKeyInput == lastLoadedAPIKey,
            let syncedKey = try? settings.loadAPIKey(for: provider), syncedKey != apiKeyInput
        else { return }
        lastLoadedAPIKey = syncedKey
        apiKeyInput = syncedKey
    }

    public func validate(saveOnSuccess: Bool) async {
        guard validationState != .validating else { return }
        let key = RewriteSettingsStore.trim(apiKeyInput)
        let provider = self.provider
        guard !provider.requiresAPIKey || !key.isEmpty else {
            validationState = .failed("Enter an API key first.")
            return
        }

        let request = UUID()
        requestID = request
        validationState = .validating
        defer {
            if requestID == request {
                requestID = nil
                if validationState == .validating { validationState = .idle }
            }
        }

        do {
            if provider == .custom {
                let url = try OpenAICompatibleBaseURL.normalize(customEndpoint.baseURL)
                let models = try await modelProbe.listModels(baseURL: url, apiKey: key)
                guard requestID == request, !Task.isCancelled else { return }
                var endpoint = customEndpoint
                endpoint.discoveredModels = RewriteSettingsStore.modelIDs(models)
                endpoint.modelID = RewriteSettingsStore.trim(endpoint.modelID)
                if endpoint.modelID.isEmpty { endpoint.modelID = endpoint.discoveredModels.first ?? "" }
                if saveOnSuccess {
                    endpoint.baseURL = url.absoluteString
                    guard persistKey(key) else { return }
                    settings.customEndpoint = endpoint
                }
                customEndpoint = endpoint
            } else {
                try await validator.validateCredential(apiKey: key, provider: provider)
                guard requestID == request, !Task.isCancelled else { return }
                if saveOnSuccess, !persistKey(key) { return }
            }
            validationState = .success
        } catch {
            guard requestID == request, !Task.isCancelled else { return }
            validationState = .failed(
                provider == .custom
                    ? error.localizedDescription
                    : "The API key couldn't be validated. Check it and try again.")
        }
    }

    @discardableResult
    public func saveAPIKey() -> Bool {
        resetValidation()
        return persistKey(RewriteSettingsStore.trim(apiKeyInput))
    }

    @discardableResult
    public func saveCustomEndpoint() -> Bool {
        resetValidation()
        var endpoint = customEndpoint
        do {
            endpoint.baseURL = try OpenAICompatibleBaseURL.normalize(endpoint.baseURL).absoluteString
        } catch {
            validationState = .failed(error.localizedDescription)
            return false
        }
        guard persistKey(RewriteSettingsStore.trim(apiKeyInput)) else { return false }
        settings.customEndpoint = endpoint
        customEndpoint = settings.customEndpoint
        return true
    }

    public static func keychainSaveErrorMessage(for error: Error) -> String {
        let detail = RewriteSettingsStore.trim(error.localizedDescription)
        guard !detail.isEmpty else { return "Could not save the API key to Keychain." }
        return "Could not save the API key to Keychain: \(detail)"
    }

    private func persistKey(_ key: String) -> Bool {
        do {
            try settings.saveAPIKey(key, for: provider)
            lastLoadedAPIKey = key
            if apiKeyInput != key { apiKeyInput = key }
            return true
        } catch {
            validationState = .failed(Self.keychainSaveErrorMessage(for: error))
            return false
        }
    }

    private func resetValidation() {
        requestID = nil
        if validationState != .idle { validationState = .idle }
    }
}
