// Cassette — Music client for Subsonic/OpenSubsonic servers
// Copyright (C) 2026 Mathieu Dubart
// Licensed under the Mozilla Public License 2.0.
// See LICENSE file in the project root for full license information.

import SwiftUI
import OSLog

/// Configures a self-hosted JamBridge server for Spotify Jam-style synchronized listening
/// and collaborative queues across Cassette and any open-source JamBridge client.
struct JamBridgeSettingsView: View {
    @Environment(\.appContainer) private var container

    @State private var urlInput = ""
    @State private var apiKeyInput = ""
    @State private var displayNameInput = ""
    @State private var isConnected = false
    @State private var isTesting = false
    @State private var testResult: TestResult?
    @State private var showDisconnectAlert = false
    @State private var didLoad = false

    private enum TestResult: Equatable {
        case success(String)
        case failure(String)
    }

    var body: some View {
        Form {
            aboutSection
            connectionSection
            identitySection
            if isConnected {
                disconnectSection
            }
        }
        .formStyle(.grouped)
        .navigationTitle(Text(verbatim: "JamBridge"))
        .navigationBarTitleDisplayModeInline()
        .task {
            guard !didLoad, let service = container?.jamBridgeService else { return }
            didLoad = true
            urlInput = await service.savedURLString()
            apiKeyInput = await service.savedAPIKey()
            displayNameInput = await service.savedDisplayName()
            isConnected = await service.isConfigured()
        }
    }

    // MARK: - Sections

    private var aboutSection: some View {
        Section {
            Text("Connect your self-hosted JamBridge server to listen in sync with friends, share a live collaborative queue, or control a shared speaker remotely.")
                .font(.cassetteCaption)
                .foregroundStyle(.secondary)
            Text("Works across Cassette and any other open-source app that supports the jambridge/v1 protocol.")
                .font(.cassetteCaption)
                .foregroundStyle(.secondary)
        }
    }

    private var connectionSection: some View {
        Section {
            TextField("", text: $urlInput, prompt: Text(verbatim: "https://jam.example.com"))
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

    private var identitySection: some View {
        Section {
            TextField("Your display name", text: $displayNameInput)
                .autocorrectionDisabled()
                .onChange(of: displayNameInput) { _, newValue in
                    guard let service = container?.jamBridgeService else { return }
                    Task { await service.saveDisplayName(newValue) }
                }
        } header: {
            Text("Profile")
        } footer: {
            Text("Shown to other participants when you host or join a Jam.")
        }
    }

    private var disconnectSection: some View {
        Section {
            Button("Disconnect", role: .destructive) {
                showDisconnectAlert = true
            }
        } footer: {
            Text("Disconnecting removes the saved JamBridge server and leaves any active Jam.")
        }
        .alert("Disconnect JamBridge?", isPresented: $showDisconnectAlert) {
            Button("Disconnect", role: .destructive) {
                Task { await disconnect() }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("You can reconnect anytime in Settings.")
        }
    }

    // MARK: - Actions

    private func testAndSave() async {
        guard let service = container?.jamBridgeService else { return }
        isTesting = true
        testResult = nil
        defer { isTesting = false }

        let url = urlInput.trimmingCharacters(in: .whitespacesAndNewlines)
        let key = apiKeyInput.trimmingCharacters(in: .whitespacesAndNewlines)

        do {
            let health = try await service.checkHealth(urlString: url, apiKey: key.isEmpty ? nil : key)
            guard health.status == "ok" else {
                testResult = .failure("Status: \(health.status)")
                return
            }
            try await service.verifyAuth(urlString: url, apiKey: key.isEmpty ? nil : key)
            try await service.saveConfiguration(
                urlString: url,
                apiKey: key,
                displayName: displayNameInput
            )
            await container?.jamSessionManager.refreshConfigurationFlag()
            isConnected = true
            testResult = .success("Connected — JamBridge v\(health.version) · \(health.protocolVersion)")
        } catch let error as JamBridgeError {
            Logger.jam.warning("JamBridge health check failed: \(String(describing: error), privacy: .public)")
            testResult = .failure(message(for: error))
        } catch {
            Logger.jam.warning("JamBridge health check failed: \(error, privacy: .public)")
            testResult = .failure(error.localizedDescription)
        }
    }

    private func disconnect() async {
        guard let container else { return }
        await container.jamSessionManager.leaveJam()
        await container.jamBridgeService.clearConfiguration()
        await container.jamSessionManager.refreshConfigurationFlag()
        urlInput = ""
        apiKeyInput = ""
        displayNameInput = ""
        isConnected = false
        testResult = nil
    }

    private func message(for error: JamBridgeError) -> String {
        switch error {
        case .invalidURL, .notConfigured:
            return String(localized: "That does not look like a valid address.")
        case .unauthorized:
            return String(localized: "JamBridge API key rejected")
        case .forbidden(let detail):
            return detail.isEmpty ? "HTTP 403" : detail
        case .notFound:
            return "HTTP 404"
        case .roomFull:
            return String(localized: "This Jam room is full.")
        case .serverError(let code, let detail):
            return detail.isEmpty ? "HTTP \(code)" : "HTTP \(code): \(detail)"
        case .transport(let detail), .decoding(let detail):
            return detail
        case .notConnected:
            return String(localized: "Not connected to JamBridge.")
        }
    }
}
