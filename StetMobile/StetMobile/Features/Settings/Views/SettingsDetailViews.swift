import StetAI
import StetCore
import SwiftUI

struct SpeechSettingsDetailView: View {
    @ObservedObject var viewModel: RewriteSettingsViewModel

    var body: some View {
        Form {
            Section {
                Picker(
                    selection: Binding(
                        get: { viewModel.selectedSpeechEngine },
                        set: { viewModel.selectedSpeechEngine = $0 }
                    )
                ) {
                    ForEach(MobileDictationEngine.allCases) { engine in
                        Text(engine.displayName).tag(engine)
                    }
                } label: {
                    SettingsRowLabel("Speech Engine", systemImage: "cpu")
                }
            } header: {
                Text("Engine")
            } footer: {
                switch viewModel.selectedSpeechEngine {
                case .appleSpeech:
                    Text("On-device transcription via Apple Speech.")
                case .qwenRealtime:
                    Text(
                        "Real-time streaming ASR via DashScope Beijing (\(QwenRealtimeProtocol.model)) with Dictionary hotwords, followed by your AI Rewrite model. Automatically falls back to Apple Speech when offline or out of quota."
                    )
                }
            }

            switch viewModel.selectedSpeechEngine {
            case .appleSpeech:
                appleSpeechSection
            case .qwenRealtime:
                qwenRealtimeSection
            }
        }
        .scrollDismissesKeyboard(.interactively)
        .navigationTitle("Speech")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            viewModel.refreshSpeechCredentials()
        }
        .task {
            if viewModel.selectedSpeechEngine == .appleSpeech {
                await viewModel.refreshSpeechAssetStatus()
            }
        }
    }

    private var appleSpeechSection: some View {
        Section {
            Picker(
                selection: Binding(
                    get: { viewModel.selectedLanguage },
                    set: { viewModel.selectedLanguage = $0 }
                )
            ) {
                ForEach(SpeechRecognitionLanguage.allCases) { language in
                    Text(language.displayName).tag(language)
                }
            } label: {
                SettingsRowLabel("Language", systemImage: "globe")
            }

            if viewModel.canConfigureAutoDetectEnglish {
                Toggle(
                    isOn: Binding(
                        get: { viewModel.autoDetectEnglishEnabled },
                        set: { viewModel.autoDetectEnglishEnabled = $0 }
                    )
                ) {
                    SettingsRowLabel("Auto-Detect English", systemImage: "character.bubble")
                }
            }

            HStack(spacing: 12) {
                SettingsRowLabel("Speech Model", systemImage: "waveform")
                Spacer()
                speechAssetTrailingView(for: viewModel.speechAssetStatus) {
                    Task { await viewModel.downloadSpeechAsset() }
                }
            }

            if case .failed(let message) = viewModel.speechAssetStatus {
                Text(message)
                    .font(.footnote)
                    .foregroundStyle(.red)
            }
            if let secondaryStatus = viewModel.secondarySpeechAssetStatus {
                HStack(spacing: 12) {
                    SettingsRowLabel("English Speech Model", systemImage: "waveform")
                    Spacer()
                    speechAssetTrailingView(for: secondaryStatus) {
                        Task { await viewModel.downloadSecondarySpeechAsset() }
                    }
                }

                if case .failed(let message) = secondaryStatus {
                    Text(message)
                        .font(.footnote)
                        .foregroundStyle(.red)
                }
            }
        } header: {
            Text("On-Device Speech")
        }
    }

    private var qwenRealtimeSection: some View {
        Section {
            HStack(spacing: 12) {
                SettingsRowLabel("Model", systemImage: "waveform")
                Spacer()
                Text(QwenRealtimeProtocol.model)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            HStack(spacing: 12) {
                SettingsRowLabel("Region", systemImage: "network")
                Spacer()
                Text("Beijing (dashscope.aliyuncs.com)")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            SecureField(
                "DashScope API Key (sk-...)",
                text: Binding(
                    get: { viewModel.qwenAPIKeyInput },
                    set: { viewModel.qwenAPIKeyInput = $0 }
                )
            )
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .onSubmit { viewModel.saveQwenAPIKey() }

            Button {
                Task { await viewModel.verifyAndSaveQwenAPIKey() }
            } label: {
                HStack {
                    Text("Verify & Save Key")
                    Spacer()
                    qwenValidationIndicator(viewModel.qwenKeyValidationState)
                }
            }
            .disabled(viewModel.qwenKeyValidationState == .validating)

            if case .failed(let message) = viewModel.qwenKeyValidationState {
                Text(message)
                    .font(.footnote)
                    .foregroundStyle(.red)
            }
        } header: {
            Text("Qwen3 ASR Realtime")
        } footer: {
            Text("Synced automatically to the Stet keyboard and your devices via iCloud Keychain.")
        }
    }

    @ViewBuilder
    private func qwenValidationIndicator(_ state: RewriteSettingsViewModel.QwenKeyValidationState) -> some View {
        switch state {
        case .idle:
            if viewModel.hasConfiguredQwenAPIKey {
                Label("Saved", systemImage: "checkmark.circle.fill")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.secondary)
            }
        case .validating:
            ProgressView()
                .controlSize(.small)
        case .success:
            Label("Verified", systemImage: "checkmark.circle.fill")
                .font(.subheadline.weight(.medium))
                .foregroundStyle(.green)
        case .failed:
            Image(systemName: "xmark.circle.fill")
                .foregroundStyle(.red)
        }
    }

    @ViewBuilder
    private func speechAssetTrailingView(
        for status: AppleSpeechAssetStatus, download: @escaping () -> Void
    ) -> some View {
        switch status {
        case .checking:
            HStack(spacing: 6) {
                ProgressView()
                    .controlSize(.small)
                Text("Checking")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }

        case .installed:
            HStack(spacing: 6) {
                Circle()
                    .fill(Color.green)
                    .frame(width: 6, height: 6)
                Text("Ready")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }

        case .available:
            Button("Download", action: download)
                .buttonStyle(.bordered)
                .buttonBorderShape(.capsule)
                .controlSize(.small)
                .tint(.primary)

        case .downloading:
            HStack(spacing: 6) {
                ProgressView()
                    .controlSize(.small)
                Text("Downloading")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }

        case .unsupportedLocale, .unavailable, .requiresOS26:
            Text("Unsupported")
                .font(.subheadline)
                .foregroundStyle(.secondary)

        case .failed:
            Button("Retry", action: download)
                .buttonStyle(.bordered)
                .buttonBorderShape(.capsule)
                .controlSize(.small)
        }
    }
}

struct AIRewriteSettingsDetailView: View {
    @ObservedObject var viewModel: RewriteSettingsViewModel

    var body: some View {
        Form {
            Section {
                Toggle(isOn: $viewModel.isRewriteEnabled) {
                    SettingsRowLabel("AI Polish & Rewrite", systemImage: "sparkles")
                }
                .tint(MobileLinearPalette.accentAmber)
            } header: {
                Text("Cloud Rewrite")
            } footer: {
                Text(
                    "Refines punctuation, removes filler words, and enforces spellings from your Dictionary using your configured API key."
                )
            }

            if viewModel.isRewriteEnabled {
                providerAndModelSection
                apiKeySection
            }
        }
        .scrollDismissesKeyboard(.interactively)
        .navigationTitle("AI Rewrite")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            viewModel.refreshSyncedAPIKey()
        }
    }

    private var providerAndModelSection: some View {
        Section("Provider & Model") {
            Picker(selection: $viewModel.selectedProvider) {
                ForEach(viewModel.availableProviders) { provider in
                    Text(
                        viewModel.isProviderEnabled(provider)
                            ? provider.displayName : "\(provider.displayName) (Unavailable)"
                    )
                    .tag(provider)
                    .disabled(!viewModel.isProviderEnabled(provider))
                }
            } label: {
                SettingsRowLabel("Provider", systemImage: "cloud")
            }

            if viewModel.selectedProvider == .custom {
                TextField(
                    "https://api.example.com/v1",
                    text: $viewModel.customBaseURL
                )
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .keyboardType(.URL)

                if !viewModel.discoveredCustomModels.isEmpty {
                    Picker("Model", selection: $viewModel.customModelID) {
                        ForEach(viewModel.discoveredCustomModels, id: \.self) { modelID in
                            Text(modelID).tag(modelID)
                        }
                        if !viewModel.discoveredCustomModels.contains(
                            viewModel.customModelID),
                            !viewModel.customModelID.isEmpty
                        {
                            Text(viewModel.customModelID).tag(
                                viewModel.customModelID)
                        }
                    }
                }

                TextField("Model ID", text: $viewModel.customModelID)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
            } else {
                if !viewModel.availableModels.isEmpty {
                    Picker(selection: Binding(get: { viewModel.selectedModelID }, set: viewModel.selectModel)) {
                        ForEach(viewModel.availableModels) { model in
                            Text(model.displayName).tag(model.id)
                        }
                    } label: {
                        SettingsRowLabel("Model", systemImage: "slider.horizontal.3")
                    }
                }

                if !viewModel.availableThinkingLevels.isEmpty {
                    Picker(selection: $viewModel.selectedThinkingLevel) {
                        ForEach(viewModel.availableThinkingLevels, id: \.self) { level in
                            Text(level.displayName).tag(level)
                        }
                    } label: {
                        SettingsRowLabel("Thinking Level", systemImage: "brain")
                    }
                }

                catalogUpdateRow
            }
        }
    }

    @ViewBuilder
    private var catalogUpdateRow: some View {
        Button {
            Task { await viewModel.refreshModelCatalog() }
        } label: {
            HStack(spacing: 10) {
                Image(systemName: "arrow.triangle.2.circlepath")
                    .font(.system(size: 14, weight: .regular))
                    .foregroundStyle(.secondary)
                    .frame(width: 20, alignment: .center)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Check for Model Updates")
                    Text("Catalog revision \(viewModel.catalogRevision)")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                catalogRefreshIndicator(viewModel.catalogRefreshState)
            }
            .contentShape(Rectangle())
        }
        .disabled(viewModel.catalogRefreshState == .checking)

        if viewModel.catalogRefreshState == .failed {
            Text("Check failed. Using current models.")
                .font(.footnote)
                .foregroundStyle(.red)
        }
    }

    @ViewBuilder
    private func catalogRefreshIndicator(_ state: RewriteModelCatalogStore.RefreshState) -> some View {
        switch state {
        case .idle:
            EmptyView()
        case .checking:
            ProgressView()
                .controlSize(.small)
        case .updated:
            Label("Updated", systemImage: "checkmark.circle.fill")
                .font(.subheadline.weight(.medium))
                .foregroundStyle(.green)
        case .upToDate:
            Label("Up to Date", systemImage: "checkmark.circle.fill")
                .font(.subheadline.weight(.medium))
                .foregroundStyle(.secondary)
        case .failed:
            Image(systemName: "xmark.circle.fill")
                .foregroundStyle(.red)
        }
    }

    private var apiKeySection: some View {
        Section {
            SecureField(
                viewModel.selectedProvider.apiKeyPlaceholder,
                text: Binding(
                    get: { viewModel.credentials.apiKeyInput },
                    set: { viewModel.credentials.apiKeyInput = $0 }
                )
            )
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .onSubmit { viewModel.credentials.saveAPIKey() }

            Button {
                Task { await viewModel.credentials.validate(saveOnSuccess: true) }
            } label: {
                HStack {
                    Text("Verify & Save Key")
                    Spacer()
                    validationIndicator(viewModel.credentials.validationState)
                }
            }
            .disabled(viewModel.credentials.validationState == .validating)

            if case .failed(let message) = viewModel.credentials.validationState {
                Text(message)
                    .font(.footnote)
                    .foregroundStyle(.red)
            }
        } header: {
            Text("API Key")
        } footer: {
            Text("Synced automatically across your devices via iCloud Keychain.")
        }
    }

    @ViewBuilder
    private func validationIndicator(_ state: RewriteCredentialEditor.ValidationState) -> some View {
        switch state {
        case .idle:
            EmptyView()
        case .validating:
            ProgressView()
                .controlSize(.small)
        case .success:
            Label("Verified", systemImage: "checkmark.circle.fill")
                .font(.subheadline.weight(.medium))
                .foregroundStyle(.green)
        case .failed:
            Image(systemName: "xmark.circle.fill")
                .foregroundStyle(.red)
        }
    }
}

struct AppearanceSettingsDetailView: View {
    @Binding var themeRawValue: String

    private let columns = [
        GridItem(.flexible(), spacing: 14),
        GridItem(.flexible(), spacing: 14),
        GridItem(.flexible(), spacing: 14),
    ]

    var body: some View {
        Form {
            Section {
                VStack(spacing: 14) {
                    ZStack {
                        Circle()
                            .fill(selectedTheme.accentColor.opacity(0.18))
                            .frame(width: 144, height: 144)
                            .blur(radius: 20)

                        DictationLevelShaderView(
                            level: 0.32,
                            diameter: 112,
                            preferredFramesPerSecond: 30,
                            isPaused: false,
                            theme: selectedTheme
                        )
                        .shadow(color: selectedTheme.accentColor.opacity(0.26), radius: 18, y: 6)
                    }
                    .frame(height: 140)

                    Text(selectedTheme.title)
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 10)
            }

            Section {
                LazyVGrid(columns: columns, spacing: 18) {
                    ForEach(MobileDictationVisualTheme.allCases) { theme in
                        let isSelected = selectedTheme == theme
                        Button {
                            withAnimation(.spring(response: 0.3, dampingFraction: 1.0)) {
                                themeRawValue = theme.rawValue
                            }
                        } label: {
                            VStack(spacing: 8) {
                                ZStack {
                                    ThemeOrbSwatch(theme: theme, size: 46)
                                    if isSelected {
                                        Circle()
                                            .strokeBorder(Color.primary, lineWidth: 2.5)
                                            .frame(width: 54, height: 54)
                                    }
                                }
                                .frame(width: 56, height: 56)

                                Text(theme.title)
                                    .font(.caption.weight(isSelected ? .semibold : .regular))
                                    .foregroundStyle(isSelected ? .primary : .secondary)
                            }
                            .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("\(theme.title) theme")
                        .accessibilityAddTraits(isSelected ? .isSelected : [])
                    }
                }
                .padding(.vertical, 8)
            } header: {
                Text("Voice Orb")
            } footer: {
                Text("Applies to the voice orb inside the app.")
            }
        }
        .navigationTitle("Appearance")
        .navigationBarTitleDisplayMode(.inline)
    }

    private var selectedTheme: MobileDictationVisualTheme {
        MobileDictationVisualTheme(rawValue: themeRawValue) ?? .egg
    }
}
