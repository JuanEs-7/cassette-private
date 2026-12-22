// Cassette — Music client for Subsonic/OpenSubsonic servers
// Copyright (C) 2026 Mathieu Dubart
// Licensed under the Mozilla Public License 2.0.
// See LICENSE file in the project root for full license information.

import Foundation
import OSLog
import SwiftSonic

/// Transport abstraction so `JamBridgeService` REST endpoints can be unit-tested offline.
nonisolated protocol JamBridgeTransportProtocol: Sendable {
    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse)
}

nonisolated struct URLSessionJamBridgeTransport: JamBridgeTransportProtocol {
    private let session: URLSession

    init(session: URLSession = .shared) {
        self.session = session
    }

    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw JamBridgeError.transport("Invalid HTTP response")
        }
        return (data, http)
    }
}

private nonisolated struct CreateJamRoomPayload: Encodable, Sendable {
    let host_name: String
    let room_name: String?
    let device_type: String
    let mode: String
    let permission_mode: String
    let initial_tracks: [JamTrackInputDTO]
    let initial_index: Int
    let initial_position_ms: Int
    let initial_playing: Bool
}

private nonisolated struct JoinJamRoomPayload: Encodable, Sendable {
    let name: String
    let device_type: String
    let participant_token: String?
}

private nonisolated struct QueueAddJamWsPayload: Encodable, Sendable {
    let type = "queue_add"
    let tracks: [JamTrackInputDTO]
    let play_next: Bool
}

private nonisolated struct SuggestAddJamWsPayload: Encodable, Sendable {
    let type = "suggest_add"
    let tracks: [JamTrackInputDTO]
}

private nonisolated struct JamInboundEnvelope: Decodable, Sendable {
    let type: String
    let participant_id: String?
    let actor_id: String?
    let action: String?
    let room: JamRoomSnapshotDTO?
    let participant: JamParticipantDTO?
    let emoji: String?
    let from_id: String?
    let from_name: String?
    let ended_by: String?
    let reason: String?
    let code: String?
    let message: String?
    let client_send_ms: Int64?
    let server_recv_ms: Int64?
    let server_send_ms: Int64?
}

/// Manages JamBridge server configuration (URL & display name in UserDefaults, API key in Keychain),
/// REST room lifecycle endpoints, real-time WebSocket stream, and NTP clock synchronization.
actor JamBridgeService {
    private static let baseURLDefaultsKey = "cassette.jambridge.baseURL"
    private static let displayNameDefaultsKey = "cassette.jambridge.displayName"
    private static let apiKeyKeychainKey = "jambridge.api-key"

    private let keychain: any KeychainServiceProtocol
    private let transport: any JamBridgeTransportProtocol
    private let session: URLSession
    private let defaults: UserDefaults

    private var wsTask: URLSessionWebSocketTask?
    private var receiveTask: Task<Void, Never>?
    private var heartbeatTask: Task<Void, Never>?
    private var clockSamples: [JamClockSample] = []
    private var clockOffsetMs: Int64 = 0

    init(
        keychain: any KeychainServiceProtocol,
        transport: any JamBridgeTransportProtocol = URLSessionJamBridgeTransport(),
        session: URLSession = .shared,
        defaults: UserDefaults = .standard
    ) {
        self.keychain = keychain
        self.transport = transport
        self.session = session
        self.defaults = defaults
    }

    // MARK: - Configuration

    func currentConfiguration() async -> JamBridgeConfiguration? {
        guard let rawURL = defaults.string(forKey: Self.baseURLDefaultsKey),
              let url = Self.normalizedURL(from: rawURL) else {
            return nil
        }
        let apiKey = (try? await keychain.retrieve(String.self, forKey: Self.apiKeyKeychainKey))
            .flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        let name = defaults.string(forKey: Self.displayNameDefaultsKey)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return JamBridgeConfiguration(
            baseURL: url,
            apiKey: (apiKey?.isEmpty == false) ? apiKey : nil,
            displayName: name
        )
    }

    func savedURLString() -> String {
        defaults.string(forKey: Self.baseURLDefaultsKey) ?? ""
    }

    func savedDisplayName() -> String {
        defaults.string(forKey: Self.displayNameDefaultsKey) ?? ""
    }

    func savedAPIKey() async -> String {
        (try? await keychain.retrieve(String.self, forKey: Self.apiKeyKeychainKey)) ?? ""
    }

    func isConfigured() -> Bool {
        guard let rawURL = defaults.string(forKey: Self.baseURLDefaultsKey) else { return false }
        return Self.normalizedURL(from: rawURL) != nil
    }

    func saveConfiguration(urlString: String, apiKey: String, displayName: String) async throws {
        let trimmedURL = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let normalized = Self.normalizedURL(from: trimmedURL) else {
            throw JamBridgeError.invalidURL
        }
        defaults.set(normalized.absoluteString, forKey: Self.baseURLDefaultsKey)
        defaults.set(displayName.trimmingCharacters(in: .whitespacesAndNewlines), forKey: Self.displayNameDefaultsKey)

        let trimmedKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedKey.isEmpty {
            try? await keychain.delete(forKey: Self.apiKeyKeychainKey)
        } else {
            try await keychain.store(trimmedKey, forKey: Self.apiKeyKeychainKey)
        }
        Logger.jam.info("Saved JamBridge config — host=\(normalized.host() ?? "unknown", privacy: .public)")
    }

    func saveDisplayName(_ displayName: String) {
        defaults.set(displayName.trimmingCharacters(in: .whitespacesAndNewlines), forKey: Self.displayNameDefaultsKey)
    }

    func clearConfiguration() async {
        disconnectInternal()
        defaults.removeObject(forKey: Self.baseURLDefaultsKey)
        defaults.removeObject(forKey: Self.displayNameDefaultsKey)
        try? await keychain.delete(forKey: Self.apiKeyKeychainKey)
        Logger.jam.info("Cleared JamBridge configuration")
    }

    // MARK: - Static Helpers

    nonisolated static func normalizedURL(from raw: String) -> URL? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let candidate = trimmed.hasSuffix("/") ? String(trimmed.dropLast()) : trimmed
        guard let url = URL(string: candidate),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = url.host(),
              !host.isEmpty else {
            return nil
        }
        return url
    }

    nonisolated static func normalizeRoomCode(_ raw: String) -> String {
        let filtered = raw.uppercased().unicodeScalars.filter { scalar in
            scalar.isASCII && (
                (scalar.value >= 48 && scalar.value <= 57) ||
                (scalar.value >= 65 && scalar.value <= 90)
            )
        }
        return String(String.UnicodeScalarView(filtered.prefix(12)))
    }

    nonisolated static func formatDisplayCode(_ raw: String) -> String {
        let clean = normalizeRoomCode(raw)
        guard clean.count == 6 else { return clean }
        let idx = clean.index(clean.startIndex, offsetBy: 3)
        return "\(clean[..<idx])-\(clean[idx...])"
    }

    /// Parses `cassette://jam/K7M4P9`, `jambridge://join/K7M4P9`, or `https://.../join/K7M4P9`.
    nonisolated static func extractInviteCode(from url: URL) -> String? {
        let scheme = url.scheme?.lowercased() ?? ""
        let host = url.host()?.lowercased() ?? ""
        let parts = url.pathComponents.filter { $0 != "/" && !$0.isEmpty }

        if scheme == "cassette" && host == "jam", let first = parts.first {
            let clean = normalizeRoomCode(first)
            return clean.count >= 4 ? clean : nil
        }
        if scheme == "jambridge" && (host == "join" || host == "jam"), let first = parts.first {
            let clean = normalizeRoomCode(first)
            return clean.count >= 4 ? clean : nil
        }
        if (scheme == "http" || scheme == "https"),
           parts.count >= 2,
           parts[0].lowercased() == "join" {
            let clean = normalizeRoomCode(parts[1])
            return clean.count >= 4 ? clean : nil
        }
        return nil
    }

    // MARK: - Health & Auth Verification

    func checkHealth(urlString: String, apiKey: String?) async throws -> JamHealthDTO {
        guard let baseURL = Self.normalizedURL(from: urlString) else {
            throw JamBridgeError.invalidURL
        }
        let req = makeRequest(baseURL: baseURL, apiKey: apiKey, path: "health", method: "GET")
        let (data, http) = try await perform(req)
        guard http.statusCode == 200 else {
            throw mapHTTPError(statusCode: http.statusCode, data: data)
        }
        return try decode(JamHealthDTO.self, from: data)
    }

    func verifyAuth(urlString: String, apiKey: String?) async throws {
        guard let baseURL = Self.normalizedURL(from: urlString) else {
            throw JamBridgeError.invalidURL
        }
        let req = makeRequest(baseURL: baseURL, apiKey: apiKey, path: "v1/stats", method: "GET")
        let (data, http) = try await perform(req)
        guard http.statusCode == 200 else {
            throw mapHTTPError(statusCode: http.statusCode, data: data)
        }
    }

    // MARK: - Room Lifecycle REST API

    func createRoom(
        hostName: String,
        roomName: String?,
        mode: JamMode,
        permissionMode: JamPermissionMode,
        initialTracks: [JamTrackInputDTO],
        initialIndex: Int,
        initialPositionMs: Int,
        initialPlaying: Bool
    ) async throws -> JamSessionCredentialsDTO {
        guard let cfg = await currentConfiguration() else { throw JamBridgeError.notConfigured }
        var req = makeRequest(baseURL: cfg.baseURL, apiKey: cfg.apiKey, path: "v1/rooms", method: "POST")
        let body = CreateJamRoomPayload(
            host_name: hostName,
            room_name: roomName?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false ? roomName : nil,
            device_type: JamDeviceType.current.rawValue,
            mode: mode.rawValue,
            permission_mode: permissionMode.rawValue,
            initial_tracks: initialTracks,
            initial_index: max(0, initialIndex),
            initial_position_ms: max(0, initialPositionMs),
            initial_playing: initialPlaying
        )
        req.httpBody = try JSONEncoder().encode(body)
        let t1Ms = Int64(Date().timeIntervalSince1970 * 1000)
        let (data, http) = try await perform(req)
        let t4Ms = Int64(Date().timeIntervalSince1970 * 1000)
        guard http.statusCode == 200 else {
            throw mapHTTPError(statusCode: http.statusCode, data: data)
        }
        let creds = try decode(JamSessionCredentialsDTO.self, from: data)
        if creds.room.serverTimeMs > 0 {
            clockOffsetMs = creds.room.serverTimeMs - ((t1Ms + t4Ms) / 2)
        }
        return creds
    }

    func previewRoom(code: String) async throws -> JamRoomPreviewDTO {
        guard let cfg = await currentConfiguration() else { throw JamBridgeError.notConfigured }
        let clean = Self.normalizeRoomCode(code)
        let req = makeRequest(baseURL: cfg.baseURL, apiKey: cfg.apiKey, path: "v1/rooms/\(clean)", method: "GET")
        let (data, http) = try await perform(req)
        guard http.statusCode == 200 else {
            throw mapHTTPError(statusCode: http.statusCode, data: data)
        }
        return try decode(JamRoomPreviewDTO.self, from: data)
    }

    func joinRoom(
        code: String,
        name: String,
        participantToken: String? = nil
    ) async throws -> JamSessionCredentialsDTO {
        guard let cfg = await currentConfiguration() else { throw JamBridgeError.notConfigured }
        let clean = Self.normalizeRoomCode(code)
        var req = makeRequest(baseURL: cfg.baseURL, apiKey: cfg.apiKey, path: "v1/rooms/\(clean)/join", method: "POST")
        let body = JoinJamRoomPayload(
            name: name,
            device_type: JamDeviceType.current.rawValue,
            participant_token: participantToken
        )
        req.httpBody = try JSONEncoder().encode(body)
        let t1Ms = Int64(Date().timeIntervalSince1970 * 1000)
        let (data, http) = try await perform(req)
        let t4Ms = Int64(Date().timeIntervalSince1970 * 1000)
        guard http.statusCode == 200 else {
            throw mapHTTPError(statusCode: http.statusCode, data: data)
        }
        let creds = try decode(JamSessionCredentialsDTO.self, from: data)
        if creds.room.serverTimeMs > 0 {
            clockOffsetMs = creds.room.serverTimeMs - ((t1Ms + t4Ms) / 2)
        }
        return creds
    }

    func leaveRoomRest(code: String, participantToken: String) async throws {
        guard let cfg = await currentConfiguration() else { throw JamBridgeError.notConfigured }
        let clean = Self.normalizeRoomCode(code)
        var req = makeRequest(baseURL: cfg.baseURL, apiKey: cfg.apiKey, path: "v1/rooms/\(clean)/leave", method: "POST")
        req.setValue(participantToken, forHTTPHeaderField: "X-Participant-Token")
        let (data, http) = try await perform(req)
        guard http.statusCode == 200 else {
            throw mapHTTPError(statusCode: http.statusCode, data: data)
        }
    }

    func endRoomRest(code: String, participantToken: String) async throws {
        guard let cfg = await currentConfiguration() else { throw JamBridgeError.notConfigured }
        let clean = Self.normalizeRoomCode(code)
        var req = makeRequest(baseURL: cfg.baseURL, apiKey: cfg.apiKey, path: "v1/rooms/\(clean)", method: "DELETE")
        req.setValue(participantToken, forHTTPHeaderField: "X-Participant-Token")
        let (data, http) = try await perform(req)
        guard http.statusCode == 200 else {
            throw mapHTTPError(statusCode: http.statusCode, data: data)
        }
    }

    // MARK: - WebSocket Real-Time Engine

    func currentClockOffsetMs() -> Int64 {
        clockOffsetMs
    }

    func clockSampleCount() -> Int {
        clockSamples.count
    }

    func expectedPositionMs(for anchor: JamPlaybackAnchorDTO) -> Int {
        anchor.expectedPositionMs(clockOffsetMs: clockOffsetMs)
    }

    func scheduledDelayMs(for anchor: JamPlaybackAnchorDTO) -> Int64 {
        anchor.scheduledDelayMs(clockOffsetMs: clockOffsetMs)
    }

    func proxyStreamRequest(
        code: String,
        uid: String,
        participantToken: String,
        format: String = "jam_mp3"
    ) async -> (url: URL, headers: [String: String])? {
        guard let cfg = await currentConfiguration() else { return nil }
        let cleanCode = Self.normalizeRoomCode(code)
        guard var components = URLComponents(
            url: cfg.baseURL.appendingPathComponent("v1/rooms/\(cleanCode)/stream/\(uid)"),
            resolvingAgainstBaseURL: false
        ) else {
            return nil
        }
        var items = [
            URLQueryItem(name: "token", value: participantToken),
            URLQueryItem(name: "format", value: format),
        ]
        var headers: [String: String] = [:]
        if let key = cfg.apiKey, !key.isEmpty {
            headers["X-API-Key"] = key
            items.append(URLQueryItem(name: "api_key", value: key))
        }
        components.queryItems = items
        guard let url = components.url else { return nil }
        return (url, headers)
    }

    func proxyCoverURL(
        code: String,
        uid: String,
        participantToken: String,
        size: Int = 300
    ) async -> URL? {
        guard let cfg = await currentConfiguration() else { return nil }
        let cleanCode = Self.normalizeRoomCode(code)
        guard var components = URLComponents(
            url: cfg.baseURL.appendingPathComponent("v1/rooms/\(cleanCode)/cover/\(uid)"),
            resolvingAgainstBaseURL: false
        ) else {
            return nil
        }
        var items = [
            URLQueryItem(name: "token", value: participantToken),
            URLQueryItem(name: "size", value: String(size)),
        ]
        if let key = cfg.apiKey, !key.isEmpty {
            items.append(URLQueryItem(name: "api_key", value: key))
        }
        components.queryItems = items
        return components.url
    }

    func fetchProxyLyrics(
        code: String,
        uid: String,
        participantToken: String
    ) async -> LyricsList? {
        guard let cfg = await currentConfiguration() else { return nil }
        let cleanCode = Self.normalizeRoomCode(code)
        guard var components = URLComponents(
            url: cfg.baseURL.appendingPathComponent("v1/rooms/\(cleanCode)/lyrics/\(uid)"),
            resolvingAgainstBaseURL: false
        ) else {
            return nil
        }
        var items = [URLQueryItem(name: "token", value: participantToken)]
        if let key = cfg.apiKey?.trimmingCharacters(in: .whitespacesAndNewlines), !key.isEmpty {
            items.append(URLQueryItem(name: "api_key", value: key))
        }
        components.queryItems = items
        guard let url = components.url else { return nil }

        var req = URLRequest(url: url)
        req.httpMethod = "GET"
        req.timeoutInterval = 10
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        if let key = cfg.apiKey?.trimmingCharacters(in: .whitespacesAndNewlines), !key.isEmpty {
            req.setValue(key, forHTTPHeaderField: "X-API-Key")
        }

        guard let (data, http) = try? await perform(req),
              http.statusCode == 200,
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }

        if let listObj = root["lyricsList"],
           let listData = try? JSONSerialization.data(withJSONObject: listObj),
           let decoded = try? JSONDecoder().decode(LyricsList.self, from: listData),
           !decoded.structuredLyrics.isEmpty {
            return decoded
        }

        if let plain = root["lyrics_value"] as? String {
            let trimmed = plain.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty, let fallback = Self.parsePlainOrLrcToLyricsList(trimmed) {
                return fallback
            }
        }
        return nil
    }

    nonisolated private static func parsePlainOrLrcToLyricsList(_ text: String) -> LyricsList? {
        var lineDicts: [[String: Any]] = []
        var anyTimestamp = false
        let pattern = #"^\[(\d{1,3}):(\d{2})(?:[\.:](\d{1,3}))?\](.*)$"#
        let regex = try? NSRegularExpression(pattern: pattern)

        for rawLine in text.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if line.isEmpty { continue }
            let nsRange = NSRange(line.startIndex..<line.endIndex, in: line)
            if let match = regex?.firstMatch(in: line, range: nsRange),
               let mRange = Range(match.range(at: 1), in: line),
               let sRange = Range(match.range(at: 2), in: line),
               let txtRange = Range(match.range(at: 4), in: line),
               let mins = Int(line[mRange]),
               let secs = Int(line[sRange]) {
                var millis = 0
                if match.range(at: 3).location != NSNotFound,
                   let msRange = Range(match.range(at: 3), in: line) {
                    let rawMs = String(line[msRange])
                    let padded = rawMs.padding(toLength: 3, withPad: "0", startingAt: 0)
                    millis = Int(padded.prefix(3)) ?? 0
                }
                let startMs = (mins * 60 + secs) * 1000 + millis
                let val = String(line[txtRange]).trimmingCharacters(in: .whitespaces)
                anyTimestamp = true
                lineDicts.append(["start": startMs, "value": val])
            } else if !line.hasPrefix("[ti:") && !line.hasPrefix("[ar:") && !line.hasPrefix("[al:") {
                lineDicts.append(["value": line])
            }
        }
        guard !lineDicts.isEmpty else { return nil }
        let payload: [String: Any] = [
            "structuredLyrics": [
                [
                    "lang": "und",
                    "synced": anyTimestamp,
                    "line": lineDicts,
                ]
            ]
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: payload) else { return nil }
        return try? JSONDecoder().decode(LyricsList.self, from: data)
    }

    func connectWebSocket(credentials: JamSessionCredentialsDTO) async throws -> AsyncStream<JamEvent> {
        guard let cfg = await currentConfiguration() else { throw JamBridgeError.notConfigured }
        disconnectInternal()
        clockSamples.removeAll()

        guard var components = URLComponents(url: cfg.baseURL, resolvingAgainstBaseURL: false) else {
            throw JamBridgeError.invalidURL
        }
        components.scheme = (components.scheme?.lowercased() == "https") ? "wss" : "ws"
        let basePath = components.path.hasSuffix("/") ? String(components.path.dropLast()) : components.path
        let relPath = credentials.wsPath.hasPrefix("/") ? credentials.wsPath : "/\(credentials.wsPath)"
        components.path = basePath + relPath
        components.queryItems = [URLQueryItem(name: "token", value: credentials.participantToken)]

        guard let wsURL = components.url else {
            throw JamBridgeError.invalidURL
        }

        var req = URLRequest(url: wsURL)
        if let key = cfg.apiKey, !key.isEmpty {
            req.setValue(key, forHTTPHeaderField: "X-API-Key")
        }

        let task = session.webSocketTask(with: req)
        self.wsTask = task
        task.resume()

        let (stream, continuation) = AsyncStream.makeStream(of: JamEvent.self)

        self.receiveTask = Task { [weak self] in
            await self?.receiveLoop(task: task, continuation: continuation)
        }

        self.heartbeatTask = Task { [weak self] in
            // 3 calm NTP pings 300ms apart for min-RTT calibration, then 1 every 30s (low radio/thermal overhead)
            for i in 0..<3 {
                if i > 0 {
                    try? await Task.sleep(for: .milliseconds(300))
                }
                guard !Task.isCancelled else { return }
                await self?.sendClockPing()
            }

            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(30))
                guard !Task.isCancelled else { break }
                await self?.sendClockPing()
            }
        }

        return stream
    }

    func disconnect() {
        disconnectInternal()
    }

    // MARK: - WebSocket Commands

    func sendClockPing() async {
        let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
        try? await sendJSONObject(["type": "clock_ping", "client_send_ms": nowMs])
    }

    func requestSync() async throws {
        try await sendJSONObject(["type": "sync_request"])
    }

    func sendPlay(positionMs: Int? = nil, clientServerTimeMs: Int64? = nil) async throws {
        var msg: [String: Any] = ["type": "playback_play"]
        if let positionMs { msg["position_ms"] = max(0, positionMs) }
        if let clientServerTimeMs { msg["client_server_time_ms"] = clientServerTimeMs }
        try await sendJSONObject(msg)
    }

    func sendPause(positionMs: Int? = nil) async throws {
        var msg: [String: Any] = ["type": "playback_pause"]
        if let positionMs { msg["position_ms"] = max(0, positionMs) }
        try await sendJSONObject(msg)
    }

    func sendSeek(positionMs: Int, clientServerTimeMs: Int64? = nil) async throws {
        var msg: [String: Any] = ["type": "playback_seek", "position_ms": max(0, positionMs)]
        if let clientServerTimeMs { msg["client_server_time_ms"] = clientServerTimeMs }
        try await sendJSONObject(msg)
    }

    func sendNext() async throws {
        try await sendJSONObject(["type": "playback_next"])
    }

    func sendPrevious() async throws {
        try await sendJSONObject(["type": "playback_prev"])
    }

    func sendJump(index: Int, autoPlay: Bool = true) async throws {
        try await sendJSONObject(["type": "playback_jump", "index": index, "auto_play": autoPlay])
    }

    func sendTrackEnded(uid: String) async throws {
        try await sendJSONObject(["type": "track_ended", "uid": uid])
    }

    func sendAddTracks(_ tracks: [JamTrackInputDTO], playNext: Bool = false) async throws {
        guard !tracks.isEmpty else { return }
        let payload = QueueAddJamWsPayload(tracks: tracks, play_next: playNext)
        let data = try JSONEncoder().encode(payload)
        guard let text = String(data: data, encoding: .utf8) else { return }
        try await sendRawText(text)
    }

    func sendRemoveTrack(uid: String) async throws {
        try await sendJSONObject(["type": "queue_remove", "uid": uid])
    }

    func sendMoveTrack(fromIndex: Int, toIndex: Int) async throws {
        try await sendJSONObject(["type": "queue_move", "from_index": fromIndex, "to_index": toIndex])
    }

    func sendClearQueue(keepCurrent: Bool = true) async throws {
        try await sendJSONObject(["type": "queue_clear", "keep_current": keepCurrent])
    }

    func sendSuggestTracks(_ tracks: [JamTrackInputDTO]) async throws {
        guard !tracks.isEmpty else { return }
        let payload = SuggestAddJamWsPayload(tracks: tracks)
        let data = try JSONEncoder().encode(payload)
        guard let text = String(data: data, encoding: .utf8) else { return }
        try await sendRawText(text)
    }

    func sendAcceptSuggestion(uid: String, playNext: Bool = false) async throws {
        try await sendJSONObject(["type": "suggest_accept", "uid": uid, "play_next": playNext])
    }

    func sendRejectSuggestion(uid: String) async throws {
        try await sendJSONObject(["type": "suggest_reject", "uid": uid])
    }

    func sendUpdateSettings(mode: JamMode? = nil, permissionMode: JamPermissionMode? = nil, name: String? = nil) async throws {
        var msg: [String: Any] = ["type": "update_settings"]
        if let mode { msg["mode"] = mode.rawValue }
        if let permissionMode { msg["permission_mode"] = permissionMode.rawValue }
        if let name, !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            msg["name"] = name.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        try await sendJSONObject(msg)
    }

    func sendTransferHost(targetParticipantId: String) async throws {
        try await sendJSONObject(["type": "transfer_host", "target_participant_id": targetParticipantId])
    }

    func sendKickParticipant(targetParticipantId: String) async throws {
        try await sendJSONObject(["type": "kick_participant", "target_participant_id": targetParticipantId])
    }

    func sendReaction(_ emoji: String) async throws {
        try await sendJSONObject(["type": "reaction", "emoji": emoji])
    }

    func sendLeaveRoom() async throws {
        try await sendJSONObject(["type": "leave_room"])
    }

    func sendEndRoom() async throws {
        try await sendJSONObject(["type": "end_room"])
    }

    /// Delivers sanitized client telemetry to JamBridge (`/data/jambridge_diag.jsonl`) over WS or HTTP fallback.
    func sendClientDiag(
        event: String,
        level: String = "info",
        roomCode: String? = nil,
        participantId: String? = nil,
        data: [String: String] = [:]
    ) async {
        if wsTask != nil {
            do {
                try await sendJSONObject([
                    "type": "client_log",
                    "event": event,
                    "level": level,
                    "data": data,
                ])
                return
            } catch {
                // Fall back to HTTP POST /v1/diag below
            }
        }
        guard let cfg = await currentConfiguration() else { return }
        var req = makeRequest(baseURL: cfg.baseURL, apiKey: cfg.apiKey, path: "v1/diag", method: "POST")
        req.timeoutInterval = 5
        var body: [String: Any] = [
            "source": "client:\(JamDeviceType.current.rawValue)",
            "event": event,
            "level": level,
            "device": "\(JamDeviceType.current.rawValue):\(cfg.displayName)",
            "data": data,
        ]
        if let roomCode { body["room"] = roomCode }
        if let participantId { body["pid"] = participantId }
        req.httpBody = try? JSONSerialization.data(withJSONObject: body)
        _ = try? await perform(req)
    }

    // MARK: - Internals

    private func disconnectInternal() {
        heartbeatTask?.cancel()
        heartbeatTask = nil
        receiveTask?.cancel()
        receiveTask = nil
        wsTask?.cancel(with: .normalClosure, reason: nil)
        wsTask = nil
    }

    private func sendJSONObject(_ dict: [String: Any]) async throws {
        let data = try JSONSerialization.data(withJSONObject: dict)
        guard let text = String(data: data, encoding: .utf8) else { return }
        try await sendRawText(text)
    }

    private func sendRawText(_ text: String) async throws {
        guard let task = wsTask else { throw JamBridgeError.notConnected }
        do {
            try await task.send(.string(text))
        } catch {
            throw JamBridgeError.transport(error.localizedDescription)
        }
    }

    private func receiveLoop(
        task: URLSessionWebSocketTask,
        continuation: AsyncStream<JamEvent>.Continuation
    ) async {
        defer { continuation.finish() }
        while !Task.isCancelled {
            do {
                let message = try await task.receive()
                let data: Data
                switch message {
                case .string(let str):
                    data = Data(str.utf8)
                case .data(let raw):
                    data = raw
                @unknown default:
                    continue
                }
                if let event = handleInbound(data) {
                    continuation.yield(event)
                    if case .kicked = event { break }
                    if case .roomEnded = event { break }
                }
            } catch {
                if !Task.isCancelled {
                    continuation.yield(.disconnected(reason: error.localizedDescription))
                }
                break
            }
        }
    }

    private func handleInbound(_ data: Data) -> JamEvent? {
        guard let env = try? JSONDecoder().decode(JamInboundEnvelope.self, from: data) else {
            return nil
        }
        switch env.type {
        case "clock_pong":
            guard let t1 = env.client_send_ms,
                  let t2 = env.server_recv_ms,
                  let t3 = env.server_send_ms else {
                return nil
            }
            let t4 = Int64(Date().timeIntervalSince1970 * 1000)
            let offset = JamClockMath.computeOffsetMs(
                t1ClientSend: t1,
                t2ServerRecv: t2,
                t3ServerSend: t3,
                t4ClientRecv: t4
            )
            let rtt = JamClockMath.computeRttMs(
                t1ClientSend: t1,
                t2ServerRecv: t2,
                t3ServerSend: t3,
                t4ClientRecv: t4
            )
            clockSamples.append(JamClockSample(offsetMs: offset, rttMs: rtt))
            if clockSamples.count > 8 { clockSamples.removeFirst() }
            clockOffsetMs = JamClockMath.pickBestOffsetMs(clockSamples)
            return .clockSynced(offsetMs: clockOffsetMs)

        case "welcome":
            guard let room = env.room else { return nil }
            return .connected(participantId: env.participant_id ?? "", room: room)

        case "room_state":
            guard let room = env.room else { return nil }
            return .roomState(room, action: env.action, actorId: env.actor_id)

        case "participant_joined":
            guard let room = env.room else { return nil }
            if let p = env.participant {
                return .participantJoined(p, room: room)
            }
            return .roomState(room, action: "participant_joined", actorId: nil)

        case "reaction":
            guard let emoji = env.emoji else { return nil }
            return .reaction(emoji: emoji, fromId: env.from_id ?? "", fromName: env.from_name ?? "Guest")

        case "kicked":
            return .kicked(reason: env.reason ?? "Removed by host")

        case "room_ended":
            return .roomEnded(endedBy: env.ended_by ?? "Host")

        case "error":
            return .serverError(code: env.code ?? "error", message: env.message ?? "Server error")

        default:
            return nil
        }
    }

    private func makeRequest(baseURL: URL, apiKey: String?, path: String, method: String) -> URLRequest {
        let url = baseURL.appendingPathComponent(path)
        var req = URLRequest(url: url)
        req.httpMethod = method
        req.timeoutInterval = 15
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        if method != "GET" {
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        if let cleanKey = apiKey?.trimmingCharacters(in: .whitespacesAndNewlines), !cleanKey.isEmpty {
            req.setValue(cleanKey, forHTTPHeaderField: "X-API-Key")
        }
        return req
    }

    private func perform(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        do {
            return try await transport.data(for: request)
        } catch let err as JamBridgeError {
            throw err
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw JamBridgeError.transport(error.localizedDescription)
        }
    }

    private func decode<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        do {
            return try JSONDecoder().decode(type, from: data)
        } catch {
            throw JamBridgeError.decoding(error.localizedDescription)
        }
    }

    private func mapHTTPError(statusCode: Int, data: Data) -> JamBridgeError {
        let detail = String(data: data, encoding: .utf8) ?? ""
        switch statusCode {
        case 401: return .unauthorized
        case 403: return .forbidden(detail)
        case 404: return .notFound(detail)
        case 409: return .roomFull
        default: return .serverError(statusCode, detail)
        }
    }
}
