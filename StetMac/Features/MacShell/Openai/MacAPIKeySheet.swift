#if os(macOS)
    import StetAI
    import StetCore
    import SwiftUI

    struct MacAPIKeySheet: View {
        let provider: DictationProvider
        @ObservedObject var viewModel: MacOpenAISettingsViewModel
        let onClose: () -> Void
        @StateObject private var editor: RewriteCredentialEditor
        @FocusState private var focused: Bool

        init(provider: DictationProvider, viewModel: MacOpenAISettingsViewModel, onClose: @escaping () -> Void) {
            self.provider = provider
            self.viewModel = viewModel
            self.onClose = onClose
            _editor = StateObject(wrappedValue: viewModel.makeCredentialEditor(for: provider))
        }

        private var isVerifying: Bool { editor.validationState == .validating }

        var body: some View {
            MacSettingsEditor(
                title: "\(provider.displayName) API Key",
                subtitle: "Your key is stored securely in Keychain. Verify it to check whether the provider accepts it."
            ) {
                VStack(alignment: .leading, spacing: MacUI.LinearMetrics.labelSpacing) {
                    Text("API key").font(MacUI.LinearTypography.fieldLabel)
                    SecureField("Paste your API key", text: $editor.apiKeyInput)
                        .textFieldStyle(.roundedBorder)
                        .labelsHidden()
                        .focused($focused)
                        .disabled(isVerifying)
                    if viewModel.hasAPIKey {
                        Text("Current key: \(viewModel.credentialPreview)")
                            .font(MacUI.LinearTypography.caption).foregroundStyle(MacUI.Foreground.secondary)
                    }
                }
                switch editor.validationState {
                case .success:
                    Label("Key accepted. Model access may depend on your account.", systemImage: "checkmark.circle")
                        .font(MacUI.LinearTypography.status)
                case .failed(let message):
                    Label(message, systemImage: "info.circle")
                        .font(MacUI.LinearTypography.status).foregroundStyle(MacUI.Foreground.secondaryColor)
                        .fixedSize(horizontal: false, vertical: true)
                case .idle, .validating:
                    EmptyView()
                }
                HStack {
                    let verifyTitle: LocalizedStringKey = isVerifying ? "Verifying…" : "Verify Key"
                    Button(verifyTitle) {
                        Task { await editor.validate(saveOnSuccess: false) }
                    }
                    .buttonStyle(.bordered)
                    .disabled(editor.apiKeyInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || isVerifying)
                    Spacer()
                    Button("Cancel", action: onClose)
                        .buttonStyle(.bordered)
                        .keyboardShortcut(.cancelAction)
                    Button("Save") {
                        if editor.saveAPIKey() {
                            viewModel.credentialDidSave(for: provider)
                            onClose()
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(editor.apiKeyInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || isVerifying)
                }
            }
            .interactiveDismissDisabled(isVerifying)
            .onAppear { focused = true }
        }
    }
#endif
