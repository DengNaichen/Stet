#if os(macOS)
    import StetAI
    import SwiftUI

    struct MacCustomEndpointSheet: View {
        @ObservedObject var viewModel: MacOpenAISettingsViewModel
        let onClose: () -> Void
        @StateObject private var editor: RewriteCredentialEditor

        init(viewModel: MacOpenAISettingsViewModel, onClose: @escaping () -> Void) {
            self.viewModel = viewModel
            self.onClose = onClose
            _editor = StateObject(wrappedValue: viewModel.makeCredentialEditor(for: .custom))
        }

        private var models: [String] { editor.customEndpoint.discoveredModels }
        private var modelID: String { editor.customEndpoint.modelID }
        private var baseURL: String { editor.customEndpoint.baseURL }
        private var isLoading: Bool { editor.validationState == .validating }

        private static func singleLineURL(_ value: String) -> String {
            value.components(separatedBy: .newlines).joined()
        }

        private var baseURLBinding: Binding<String> {
            Binding(
                get: { baseURL },
                set: { editor.editCustomBaseURL(Self.singleLineURL($0)) }
            )
        }

        var body: some View {
            MacSettingsEditor(
                title: "Custom Connection", subtitle: "Connect your server, then choose a model for Stet to use."
            ) {
                VStack(alignment: .leading, spacing: MacUI.LinearMetrics.labelSpacing) {
                    Text("Base URL").font(MacUI.LinearTypography.fieldLabel)
                    TextField("https://api.example.com/v1", text: baseURLBinding, axis: .horizontal)
                        .lineLimit(1)
                        .labelsHidden()
                    Text("Include the API version path if your provider requires one.")
                        .font(MacUI.LinearTypography.caption).foregroundStyle(MacUI.Foreground.secondary)
                }
                VStack(alignment: .leading, spacing: MacUI.LinearMetrics.labelSpacing) {
                    Text("API key (optional)").font(MacUI.LinearTypography.fieldLabel)
                    SecureField("Leave empty for a server without authentication", text: $editor.apiKeyInput)
                        .labelsHidden()
                }
                VStack(alignment: .leading, spacing: MacUI.LinearMetrics.labelSpacing) {
                    Text("Model").font(MacUI.LinearTypography.fieldLabel)
                    Picker("Model", selection: $editor.customEndpoint.modelID) {
                        if models.isEmpty {
                            Text("Verify connection to load models").tag("")
                        } else {
                            Text("Choose a model").tag("")
                        }
                        ForEach(models, id: \.self) { Text(verbatim: $0).tag($0) }
                        if !modelID.isEmpty && !models.contains(modelID) {
                            Text("\(modelID) (saved)").tag(modelID)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.menu)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .disabled(models.isEmpty)
                }
                switch editor.validationState {
                case .success:
                    Text(
                        models.isEmpty
                            ? "Connected, but this server returned no models." : "Connected. Save to use this model."
                    )
                    .font(MacUI.LinearTypography.status).foregroundStyle(MacUI.Foreground.secondary)
                case .failed(let message):
                    Text(message).font(MacUI.LinearTypography.status).foregroundStyle(MacUI.Foreground.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                case .idle, .validating:
                    EmptyView()
                }
                HStack {
                    let verifyTitle: LocalizedStringKey = isLoading ? "Checking…" : "Verify & Load Models"
                    Button(verifyTitle) {
                        Task { await editor.validate(saveOnSuccess: false) }
                    }
                    .buttonStyle(.bordered)
                    .disabled(baseURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || isLoading)
                    Spacer()
                    Button("Cancel", action: onClose)
                        .buttonStyle(.bordered)
                        .keyboardShortcut(.cancelAction)
                    Button("Save") {
                        if editor.saveCustomEndpoint() {
                            viewModel.credentialDidSave(for: .custom)
                            onClose()
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(
                        isLoading || baseURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                            || modelID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            .textFieldStyle(.roundedBorder)
            .disabled(isLoading)
            .interactiveDismissDisabled(isLoading)
        }
    }
#endif
