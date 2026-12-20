// Cassette — Music client for Subsonic/OpenSubsonic servers
// Copyright (C) 2026 Mathieu Dubart
// Licensed under the Mozilla Public License 2.0.
// See LICENSE file in the project root for full license information.

import Testing
import Foundation
import SwiftData
import SwiftSonic
@testable import Cassette

// MARK: - Test Doubles

@MainActor
private final class InMemoryKeychain: KeychainServiceProtocol {
    private var storage: [String: Data] = [:]

    func store<T: Codable & Sendable>(_ value: T, forKey key: String) async throws {
        storage[key] = try JSONEncoder().encode(value)
    }

    func retrieve<T: Codable & Sendable>(_ type: T.Type, forKey key: String) async throws -> T? {
        guard let data = storage[key] else { return nil }
        return try JSONDecoder().decode(type, from: data)
    }

    func delete(forKey key: String) async throws {
        storage.removeValue(forKey: key)
    }
}

private actor MockLyricBridgeTransport: LyricBridgeTransportProtocol {
    private(set) var recordedRequests: [URLRequest] = []
    private let handler: @Sendable (URLRequest) throws -> (Data, Int)

    init(handler: @escaping @Sendable (URLRequest) throws -> (Data, Int)) {
        self.handler = handler
    }

    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        recordedRequests.append(request)
        let (data, status) = try handler(request)
        let url = request.url ?? URL(string: "https://lyrics.example.com")!
        let http = HTTPURLResponse(
            url: url,
            statusCode: status,
            httpVersion: "HTTP/1.1",
            headerFields: nil
        )!
        return (data, http)
    }
}

// MARK: - Service Tests

@Suite("LyricBridgeService")
@MainActor
struct LyricBridgeServiceTests {

    private func makeDefaults() -> UserDefaults {
        let suiteName = "app.cassette.tests.lyricbridge.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        return defaults
    }

    @Test func normalizedURL_stripsTrailingSlashAndRejectsInvalidSchemes() {
        #expect(LyricBridgeService.normalizedURL(from: "https://lyrics.example.com/")?.absoluteString == "https://lyrics.example.com")
        #expect(LyricBridgeService.normalizedURL(from: "http://192.168.1.20:8765")?.absoluteString == "http://192.168.1.20:8765")
        #expect(LyricBridgeService.normalizedURL(from: "ftp://lyrics.example.com") == nil)
        #expect(LyricBridgeService.normalizedURL(from: "not a url") == nil)
    }

    @Test func saveLoadAndClearConfiguration_usesKeychainForAPIKey() async throws {
        let keychain = InMemoryKeychain()
        let transport = MockLyricBridgeTransport { _ in (Data(), 200) }
        let service = LyricBridgeService(keychain: keychain, transport: transport, defaults: makeDefaults())

        #expect(await service.isConfigured() == false)
        try await service.saveConfiguration(
            urlString: "https://lyrics.example.com/",
            apiKey: "secret-family-key",
            targetLanguage: "es"
        )
        #expect(await service.isConfigured() == true)

        let config = try #require(await service.currentConfiguration())
        #expect(config.baseURL.absoluteString == "https://lyrics.example.com")
        #expect(config.apiKey == "secret-family-key")
        #expect(config.resolvedTargetLanguage(deviceLanguage: "en") == "es")

        await service.clearConfiguration()
        #expect(await service.isConfigured() == false)
        #expect(await service.savedAPIKey().isEmpty)
    }

    @Test func verifyAuth_throwsUnauthorizedOn401() async throws {
        let keychain = InMemoryKeychain()
        let transport = MockLyricBridgeTransport { _ in (Data("{\"detail\":\"Invalid\"}".utf8), 401) }
        let service = LyricBridgeService(keychain: keychain, transport: transport, defaults: makeDefaults())

        await #expect(throws: LyricBridgeError.unauthorized) {
            try await service.verifyAuth(urlString: "https://lyrics.example.com", apiKey: "wrong")
        }
    }

    @Test func fetchLyrics_encodesPlusSignAndSendsAPIKeyHeader() async throws {
        let keychain = InMemoryKeychain()
        let sampleJSON = """
        {
          "song_key": "k1",
          "navidrome_song_id": "song-1",
          "artist": "A+B",
          "title": "IF I SAY, I LOVE YOU",
          "album": "19.99",
          "duration_sec": 161,
          "synced": true,
          "source": "lrclib",
          "source_lang": "ko",
          "target_lang": "es",
          "provider": "deepseek",
          "model": "deepseek-chat",
          "prompt_version": "v5-studio-lyrical",
          "cached": false,
          "file_path": "A+B/19.99/IF I SAY, I LOVE YOU.es.lyrics.json",
          "lines": [
            {"index": 0, "time_ms": 1000, "original": "오늘만 I love you", "translation": "Solo por hoy, te amo", "romanized": "Oneulman I love you"}
          ]
        }
        """
        let transport = MockLyricBridgeTransport { _ in (Data(sampleJSON.utf8), 200) }
        let service = LyricBridgeService(keychain: keychain, transport: transport, defaults: makeDefaults())
        try await service.saveConfiguration(urlString: "https://lyrics.example.com", apiKey: "my-key", targetLanguage: "es")

        let resp = try await service.fetchLyrics(
            artist: "A+B",
            title: "IF I SAY, I LOVE YOU",
            album: "19.99",
            durationSec: 161,
            songId: "song-1",
            deviceLanguage: "en"
        )
        #expect(resp.lines.count == 1)
        #expect(resp.lines[0].translation == "Solo por hoy, te amo")
        #expect(resp.lines[0].romanized == "Oneulman I love you")

        let req = try #require(await transport.recordedRequests.first)
        #expect(req.value(forHTTPHeaderField: "X-API-Key") == "my-key")
        #expect(req.url?.absoluteString.contains("A%2BB") == true)
    }
}

// MARK: - ViewModel + Offline Layers Tests

@Suite("LyricsViewModel — LyricBridge integration")
@MainActor
struct LyricsViewModelLyricBridgeTests {

    @Test func alignLayers_matchesByNearestTimestampWhenCountsDiffer() {
        let structured = StructuredLyrics(
            lang: "ko",
            synced: true,
            line: [
                Line(value: "오늘만 I love you", start: 55800),
                Line(value: "Love you", start: 69650),
            ]
        )
        let bridgeLines = [
            LyricBridgeLine(index: 0, timeMs: 140, original: "Intro", translation: "Intro", romanized: nil),
            LyricBridgeLine(index: 1, timeMs: 55900, original: "오늘만 I love you", translation: "Solo por hoy, te amo", romanized: "Oneulman I love you"),
            LyricBridgeLine(index: 2, timeMs: 69700, original: "Love you", translation: "Te amo", romanized: nil),
        ]

        let aligned = LyricsViewModel.alignLayers(from: bridgeLines, to: structured)
        #expect(aligned.translations == ["Solo por hoy, te amo", "Te amo"])
        #expect(aligned.romanized == ["Oneulman I love you", ""])
    }

    @Test func lyricBridgeTranslatesAndTogglesLayersIndependentlyOffline() async throws {
        let serverId = UUID()
        let container = try ModelContainer(
            for: Schema([CachedLyrics.self, CachedTranslatedLyrics.self]),
            configurations: ModelConfiguration(isStoredInMemoryOnly: true)
        )
        let list = LyricsList(structuredLyrics: [
            StructuredLyrics(
                lang: "ko",
                synced: true,
                line: [
                    Line(value: "오늘만 I love you", start: 55810),
                    Line(value: "Love you", start: 69650),
                ]
            )
        ])
        let ctx = ModelContext(container)
        ctx.insert(CachedLyrics(songId: "song-ko", serverId: serverId, jsonPayload: try JSONEncoder().encode(list)))
        try ctx.save()

        let responseJSON = """
        {
          "song_key": "boynextdoor_if-i-say",
          "navidrome_song_id": "song-ko",
          "artist": "BOYNEXTDOOR",
          "title": "IF I SAY, I LOVE YOU",
          "album": "19.99",
          "duration_sec": 161,
          "synced": true,
          "source": "client",
          "source_lang": "ko",
          "target_lang": "es",
          "provider": "deepseek",
          "model": "deepseek-chat",
          "prompt_version": "v5-studio-lyrical",
          "cached": false,
          "file_path": null,
          "lines": [
            {"index": 0, "time_ms": 55810, "original": "오늘만 I love you", "translation": "Solo por hoy, te amo", "romanized": "Oneulman I love you"},
            {"index": 1, "time_ms": 69650, "original": "Love you", "translation": "Te amo", "romanized": null}
          ]
        }
        """
        let keychain = InMemoryKeychain()
        let defaults = UserDefaults(suiteName: "app.cassette.tests.vm.\(UUID().uuidString)")!
        let transport = MockLyricBridgeTransport { _ in (Data(responseJSON.utf8), 200) }
        let lbService = LyricBridgeService(keychain: keychain, transport: transport, defaults: defaults)
        try await lbService.saveConfiguration(urlString: "https://lyrics.example.com", apiKey: "", targetLanguage: "es")

        let lyricsService = LyricsService(serverService: MockLyricsServerService(), modelContainer: container)
        let playerService = MockPlayerService()
        let playerState = PlayerState()

        let vm = LyricsViewModel(
            songId: "song-ko",
            serverId: serverId,
            lyricsService: lyricsService,
            playerService: playerService,
            playerState: playerState,
            resumeDelay: .milliseconds(1),
            targetLanguageIdentifier: "es",
            translationEnabled: true,
            romanizationEnabled: true,
            songArtist: "BOYNEXTDOOR",
            songTitle: "IF I SAY, I LOVE YOU",
            songAlbum: "19.99",
            songDurationSec: 161,
            lyricBridgeService: lbService
        )
        await vm.load()
        await vm.translationPrepTask?.value

        #expect(vm.translatedLines == ["Solo por hoy, te amo", "Te amo"])
        #expect(vm.romanizedLines == ["Oneulman I love you", ""])
        #expect(vm.hasRomanizedLines == true)

        // Independent toggles work immediately without network
        vm.toggleTranslation()
        #expect(vm.translatedLines == nil)
        #expect(vm.romanizedLines == ["Oneulman I love you", ""])

        vm.toggleRomanization()
        #expect(vm.romanizedLines == nil)

        // Re-opening the same song hits SwiftData offline cache (0 additional network calls)
        let vm2 = LyricsViewModel(
            songId: "song-ko",
            serverId: serverId,
            lyricsService: lyricsService,
            playerService: playerService,
            playerState: playerState,
            resumeDelay: .milliseconds(1),
            targetLanguageIdentifier: "es",
            translationEnabled: true,
            romanizationEnabled: true,
            songArtist: "BOYNEXTDOOR",
            songTitle: "IF I SAY, I LOVE YOU",
            songAlbum: "19.99",
            songDurationSec: 161,
            lyricBridgeService: lbService
        )
        await vm2.load()
        await vm2.translationPrepTask?.value
        #expect(vm2.translatedLines == ["Solo por hoy, te amo", "Te amo"])
        #expect(vm2.romanizedLines == ["Oneulman I love you", ""])
        #expect(await transport.recordedRequests.count == 1)
    }
}
