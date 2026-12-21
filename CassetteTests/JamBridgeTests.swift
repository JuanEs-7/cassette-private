// Cassette — Music client for Subsonic/OpenSubsonic servers
// Copyright (C) 2026 Mathieu Dubart
// Licensed under the Mozilla Public License 2.0.
// See LICENSE file in the project root for full license information.

import Testing
import Foundation
@testable import Cassette

// MARK: - Test Doubles

@MainActor
private final class JamMockKeychain: KeychainServiceProtocol {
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

private actor MockJamBridgeTransport: JamBridgeTransportProtocol {
    private(set) var recordedRequests: [URLRequest] = []
    private let handler: @Sendable (URLRequest) throws -> (Data, Int)

    init(handler: @escaping @Sendable (URLRequest) throws -> (Data, Int)) {
        self.handler = handler
    }

    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        recordedRequests.append(request)
        let (data, status) = try handler(request)
        let url = request.url ?? URL(string: "https://jam.example.com")!
        let http = HTTPURLResponse(
            url: url,
            statusCode: status,
            httpVersion: "HTTP/1.1",
            headerFields: nil
        )!
        return (data, http)
    }
}

// MARK: - Unit Tests

@Suite("JamBridge")
@MainActor
struct JamBridgeTests {

    private func makeDefaults() -> UserDefaults {
        let suiteName = "app.cassette.tests.jambridge.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        return defaults
    }

    @Test func urlAndCodeHelpers_normalizeAndExtractInviteCodes() {
        #expect(JamBridgeService.normalizedURL(from: "https://jam.example.com/")?.absoluteString == "https://jam.example.com")
        #expect(JamBridgeService.normalizedURL(from: "http://192.168.1.20:8766")?.absoluteString == "http://192.168.1.20:8766")
        #expect(JamBridgeService.normalizedURL(from: "javascript:alert(1)") == nil)

        #expect(JamBridgeService.normalizeRoomCode("k7m-4p9") == "K7M4P9")
        #expect(JamBridgeService.formatDisplayCode("k7m4p9") == "K7M-4P9")

        #expect(JamBridgeService.extractInviteCode(from: URL(string: "cassette://jam/k7m-4p9")!) == "K7M4P9")
        #expect(JamBridgeService.extractInviteCode(from: URL(string: "jambridge://join/K7M4P9")!) == "K7M4P9")
        #expect(JamBridgeService.extractInviteCode(from: URL(string: "https://jam.example.com/join/K7M4P9")!) == "K7M4P9")
        #expect(JamBridgeService.extractInviteCode(from: URL(string: "cassette://diagnostics/audio-session/on")!) == nil)
    }

    @Test func clockMath_computesNTPOffsetAndExpectedPlaybackPosition() {
        // Server clock is +500ms ahead of client clock, 40ms RTT (20ms each way)
        let offset = JamClockMath.computeOffsetMs(
            t1ClientSend: 10_000,
            t2ServerRecv: 10_520,
            t3ServerSend: 10_522,
            t4ClientRecv: 10_042
        )
        #expect(offset == 500)
        #expect(JamClockMath.median([490, 500, 950, 502, 498]) == 500)

        let anchor = JamPlaybackAnchorDTO(
            isPlaying: true,
            anchorPositionMs: 12_000,
            anchorServerTimeMs: 20_000,
            playbackRate: 1.0
        )
        // Local time is 21_500, server is +500ms ahead => server now = 22_000 => +2_000ms elapsed
        #expect(anchor.expectedPositionMs(clockOffsetMs: 500, nowLocalMs: 21_500) == 14_000)

        let paused = JamPlaybackAnchorDTO(
            isPlaying: false,
            anchorPositionMs: 12_000,
            anchorServerTimeMs: 20_000,
            playbackRate: 1.0
        )
        #expect(paused.expectedPositionMs(clockOffsetMs: 500, nowLocalMs: 25_000) == 12_000)
        #expect(JamClockMath.shouldCorrectDrift(localPosMs: 13_200, expectedPosMs: 14_000, thresholdMs: 550) == true)
        #expect(JamClockMath.shouldCorrectDrift(localPosMs: 13_700, expectedPosMs: 14_000, thresholdMs: 550) == false)
    }

    @Test func saveConfigCreateRoomAndVerifyAuth_usesAPIKeyHeader() async throws {
        let keychain = JamMockKeychain()
        let createJSON = """
        {
          "code": "K7M4P9",
          "participant_id": "p_host1",
          "participant_token": "tok_secret_1",
          "role": "host",
          "join_url": "https://jam.example.com/join/K7M4P9",
          "deep_link_url": "cassette://jam/K7M4P9",
          "ws_path": "/v1/ws/K7M4P9",
          "room": {
            "code": "K7M4P9",
            "name": "Night Jam",
            "mode": "synced_listen",
            "permission_mode": "everyone_controls",
            "host_id": "p_host1",
            "current_index": 0,
            "playback": {
              "is_playing": true,
              "anchor_position_ms": 5000,
              "anchor_server_time_ms": 1700000000000,
              "playback_rate": 1.0
            },
            "queue": [
              {
                "uid": "trk_1",
                "song_id": "song-101",
                "title": "IF I SAY, I LOVE YOU",
                "artist": "BOYNEXTDOOR",
                "album": "19.99",
                "duration_ms": 161000,
                "cover_art_id": "cov-101",
                "isrc": null,
                "added_by_id": "p_host1",
                "added_by_name": "Juanes",
                "added_at_ms": 1700000000000
              }
            ],
            "participants": [
              {
                "id": "p_host1",
                "name": "Juanes",
                "role": "host",
                "device_type": "ios",
                "online": true,
                "joined_at_ms": 1700000000000
              }
            ],
            "state_version": 1,
            "server_time_ms": 1700000000000
          }
        }
        """
        let transport = MockJamBridgeTransport { req in
            if req.url?.path.hasSuffix("/v1/stats") == true {
                return (Data("{\"detail\":\"Invalid\"}".utf8), 401)
            }
            return (Data(createJSON.utf8), 200)
        }
        let service = JamBridgeService(keychain: keychain, transport: transport, defaults: makeDefaults())
        try await service.saveConfiguration(
            urlString: "https://jam.example.com/",
            apiKey: "jam-secret-key",
            displayName: "Juanes"
        )

        #expect(await service.isConfigured() == true)
        await #expect(throws: JamBridgeError.unauthorized) {
            try await service.verifyAuth(urlString: "https://jam.example.com", apiKey: "bad")
        }

        let creds = try await service.createRoom(
            hostName: "Juanes",
            roomName: "Night Jam",
            mode: .syncedListen,
            permissionMode: .everyoneControls,
            initialTracks: [],
            initialIndex: 0,
            initialPositionMs: 0,
            initialPlaying: false
        )
        #expect(creds.code == "K7M4P9")
        #expect(creds.room.queue.count == 1)
        #expect(creds.room.queue[0].toDisplayableSong().id == "song-101")

        let createReq = try #require(await transport.recordedRequests.last)
        #expect(createReq.value(forHTTPHeaderField: "X-API-Key") == "jam-secret-key")
    }

    @Test func sessionManager_handlesDeepLinkAndOpensSheet() {
        let keychain = JamMockKeychain()
        let transport = MockJamBridgeTransport { _ in (Data(), 200) }
        let service = JamBridgeService(keychain: keychain, transport: transport, defaults: makeDefaults())
        let manager = JamBridgeSessionManager(
            service: service,
            playerService: MockPlayerService(),
            toastService: ToastService()
        )

        let handled = manager.handleDeepLink(URL(string: "cassette://jam/k7m4p9")!)
        #expect(handled == true)
        #expect(manager.pendingInviteCode == "K7M-4P9")
        #expect(manager.isSheetPresented == true)
    }

    @Test func v1_1_clockMinRTTAndFutureScheduledAnchor() {
        let best = JamClockMath.pickBestOffsetMs([
            JamClockSample(offsetMs: 820, rttMs: 220),
            JamClockSample(offsetMs: 495, rttMs: 24),
            JamClockSample(offsetMs: 600, rttMs: 95),
        ])
        #expect(best == 495)

        let nowMs: Int64 = 1_700_000_000_000
        let futureAnchor = JamPlaybackAnchorDTO(
            isPlaying: true,
            anchorPositionMs: 12_000,
            anchorServerTimeMs: nowMs + 1_500,
            playbackRate: 1.0
        )
        #expect(futureAnchor.scheduledDelayMs(clockOffsetMs: 0, nowLocalMs: nowMs) == 1_500)
        #expect(futureAnchor.expectedPositionMs(clockOffsetMs: 0, nowLocalMs: nowMs) == 12_000)
    }
}
