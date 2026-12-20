// Cassette — Music client for Subsonic/OpenSubsonic servers
// Copyright (C) 2026 Mathieu Dubart
// Licensed under the Mozilla Public License 2.0.
// See LICENSE file in the project root for full license information.

import SwiftUI
import OSLog

/// Configures an optional self-hosted LyricBridge server for faithful contextual AI lyric
/// translation, phonetic romanization, and synced lyrics fallback.
struct LyricBridgeSettingsView: View {
    @Environment(\.appContainer) private var container

    @State private var urlInput = ""
    @State private var apiKeyInput = ""
    @State private var targetLanguage = "auto"
    @State private var isConnected = false
    @State private var isTesting = false
    @State private var testResult: TestResult?
    @State private var showDisconnectAlert = false
    @State private var didLoad = false

    private enum TestResult: Equatable {
        case success(String)
        case failure(String)
    }

    private static let languageOptions: [(code: String, label: String)] = [
        ("es", "Español (es)"),
        ("en", "English (en)"),
        ("pt", "Português (pt)"),
        ("fr", "Français (fr)"),
        ("de", "Deutsch (de)"),
        ("it", "Italiano (it)"),
        ("ja", "日本語 (ja)"),
        ("ko", "한국어 (ko)"),
        ("zh", "中文 (zh)"),
    ]

    var body: some View {
        Form {
            aboutSection
            connectionSection
            languageSection
            if isConnected {
                disconnectSection
            }
        }
        .formStyle(.grouped)
        .navigationTitle(Text(verbatim: "LyricBridge"))
        .navigationBarTitleDisplayModeInline()
        .task {
            guard !didLoad, let service = container?.lyricBridgeService else { return }
            didLoad = true
            urlInput = await service.savedURLString()
            apiKeyInput = await service.savedAPIKey()
            targetLanguage = await service.savedTargetLanguage()
            isConnected = await service.isConfigured()
        }
    }

    // MARK: - Sections

    private var aboutSection: some View {
        Section {
            Text("Connect your self-hosted LyricBridge server for full-song contextual lyric translations, phonetic romanization, and synced lyrics fallback.")
                .font(.cassetteCaption)
                .foregroundStyle(.secondary)
            Text("Translations and romanization are cached locally on this device for instant offline playback and can be toggled on or off anytime in the player.")
                .font(.cassetteCaption)
                .foregroundStyle(.secondary)
        }
    }

    private var connectionSection: some View {
        Section {
            TextField("", text: $urlInput, prompt: Text(verbatim: "https://lyrics.example.com"))
                .textContentType(.URL)
                .autocorrectionDisabled()
                #if os(iOS)
                .textInputAutocapitalization(.never)
                .keyboardType(.URL)
                #endif

            SecureField("API key (optional)", text: $apiKeyInput)
                .textContentType(.password)
                .autocorrectionDisabled()

            Button {
                Task { await testAndSave() }
            } label: {
                HStack {
                    Text(isConnected ? "Test and Update" : "Connect")
                    if isTesting {
                        Spacer()
                        ProgressView().controlSize(.small)
                    }
                }
            }
            .disabled(urlInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || isTesting)

            if let testResult {
                switch testResult {
                case .success(let summary):
                    Label(summary, systemImage: "checkmark.circle")
                        .font(.cassetteCaption)
                        .foregroundStyle(.green)
                case .failure(let message):
                    Label(message, systemImage: "exclamationmark.triangle")
                        .font(.cassetteCaption)
                        .foregroundStyle(.orange)
                }
            }
        } header: {
            Text("Server")
        } footer: {
            Text("Enter your HTTPS domain (e.g. Cloudflare Tunnel) or local LAN URL. Leave the API key empty if authentication is disabled on your server.")
        }
    }

    private var languageSection: some View {
        Section {
            Picker("Translation language", selection: $targetLanguage) {
                Text("System Language").tag("auto")
                ForEach(Self.languageOptions, id: \.code) { option in
                    Text(verbatim: option.label).tag(option.code)
                }
            }
            .onChange(of: targetLanguage) { _, newValue in
                guard isConnected, let service = container?.lyricBridgeService else { return }
                Task {
                    try? await service.saveConfiguration(
                        urlString: urlInput,
                        apiKey: apiKeyInput,
                        targetLanguage: newValue
                    )
                }
            }
        } header: {
            Text("Language")
        }
    }

    private var disconnectSection: some View {
        Section {
            Button("Disconnect", role: .destructive) {
                showDisconnectAlert = true
            }
        } footer: {
            Text("Disconnecting removes the saved server and reverts Cassette to on-device translation.")
        }
        .alert("Disconnect LyricBridge?", isPresented: $showDisconnectAlert) {
            Button("Disconnect", role: .destructive) {
                Task { await disconnect() }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Previously cached translations on this device remain available offline.")
        }
    }

    // MARK: - Actions

    private func testAndSave() async {
        guard let service = container?.lyricBridgeService else { return }
        isTesting = true
        testResult = nil
        defer { isTesting = false }

        let url = urlInput.trimmingCharacters(in: .whitespacesAndNewlines)
        let key = apiKeyInput.trimmingCharacters(in: .whitespacesAndNewlines)

        do {
            let health = try await service.checkHealth(urlString: url, apiKey: key.isEmpty ? nil : key)
            guard health.status == "ok" else {
                testResult = .failure("PostgreSQL: \(health.postgres)")
                return
            }
            try await service.verifyAuth(urlString: url, apiKey: key.isEmpty ? nil : key)
            try await service.saveConfiguration(
                urlString: url,
                apiKey: key,
                targetLanguage: targetLanguage
            )
            isConnected = true
            let engineStatus = health.deepseekConfigured ? "DeepSeek OK" : "DeepSeek not configured"
            let versionTag = health.promptVersion ?? "v\(health.version)"
            testResult = .success("Connected — LyricBridge \(versionTag) · \(engineStatus)")
        } catch let error as LyricBridgeError {
            Logger.lyrics.warning("LyricBridge health check failed: \(String(describing: error), privacy: .public)")
            testResult = .failure(message(for: error))
        } catch {
            Logger.lyrics.warning("LyricBridge health check failed: \(error, privacy: .public)")
            testResult = .failure(error.localizedDescription)
        }
    }

    private func disconnect() async {
        guard let service = container?.lyricBridgeService else { return }
        await service.clearConfiguration()
        urlInput = ""
        apiKeyInput = ""
        targetLanguage = "auto"
        isConnected = false
        testResult = nil
    }

    private func message(for error: LyricBridgeError) -> String {
        switch error {
        case .invalidURL:
            return String(localized: "That does not look like a valid address.")
        case .unauthorized:
            return String(localized: "LyricBridge API key rejected")
        case .notFound:
            return "HTTP 404"
        case .serverError(let code, let detail):
            return detail.isEmpty ? "HTTP \(code)" : "HTTP \(code): \(detail)"
        case .transport(let detail), .decoding(let detail):
            return detail
        case .notConfigured:
            return String(localized: "That does not look like a valid address.")
        }
    }
}
