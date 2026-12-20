// Cassette — Music client for Subsonic/OpenSubsonic servers
// Copyright (C) 2026 Mathieu Dubart
// Licensed under the Mozilla Public License 2.0.
// See LICENSE file in the project root for full license information.

import Foundation
import OSLog

/// Transport abstraction so `LyricBridgeService` can be unit-tested offline without hitting the network.
nonisolated protocol LyricBridgeTransportProtocol: Sendable {
    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse)
}

private nonisolated struct DirectTranslatePayload: Encodable, Sendable {
    let artist: String
    let title: String
    let album: String?
    let duration_sec: Int?
    let navidrome_song_id: String?
    let lines: [LyricBridgeLine]
    let target_lang: String
    let romanize: Bool
    let force: Bool
}

private nonisolated struct RetranslatePayload: Encodable, Sendable {
    let artist: String
    let title: String
    let album: String?
    let duration_sec: Int?
    let navidrome_song_id: String?
    let target_lang: String
    let romanize: Bool
}

nonisolated struct URLSessionLyricBridgeTransport: LyricBridgeTransportProtocol {
    private let session: URLSession

    init(session: URLSession = .shared) {
        self.session = session
    }

    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw LyricBridgeError.transport("Invalid HTTP response")
        }
        return (data, http)
    }
}

/// Manages LyricBridge server configuration (URL in UserDefaults, API key in Keychain)
/// and performs authenticated requests for synced lyrics, faithful AI translation, and romanization.
actor LyricBridgeService {
    private static let baseURLDefaultsKey = "cassette.lyricbridge.baseURL"
    private static let targetLangDefaultsKey = "cassette.lyricbridge.targetLanguage"
    private static let apiKeyKeychainKey = "lyricbridge.api-key"

    private let keychain: any KeychainServiceProtocol
    private let transport: any LyricBridgeTransportProtocol
    private let defaults: UserDefaults

    init(
        keychain: any KeychainServiceProtocol,
        transport: any LyricBridgeTransportProtocol = URLSessionLyricBridgeTransport(),
        defaults: UserDefaults = .standard
    ) {
        self.keychain = keychain
        self.transport = transport
        self.defaults = defaults
    }

    // MARK: - Configuration

    func currentConfiguration() async -> LyricBridgeConfiguration? {
        guard let rawURL = defaults.string(forKey: Self.baseURLDefaultsKey),
              let url = Self.normalizedURL(from: rawURL) else {
            return nil
        }
        let apiKey = (try? await keychain.retrieve(String.self, forKey: Self.apiKeyKeychainKey))
            .flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        let targetLang = defaults.string(forKey: Self.targetLangDefaultsKey) ?? "auto"
        return LyricBridgeConfiguration(
            baseURL: url,
            apiKey: (apiKey?.isEmpty == false) ? apiKey : nil,
            targetLanguage: targetLang
        )
    }

    func savedURLString() -> String {
        defaults.string(forKey: Self.baseURLDefaultsKey) ?? ""
    }

    func savedTargetLanguage() -> String {
        defaults.string(forKey: Self.targetLangDefaultsKey) ?? "auto"
    }

    func savedAPIKey() async -> String {
        (try? await keychain.retrieve(String.self, forKey: Self.apiKeyKeychainKey)) ?? ""
    }

    func isConfigured() -> Bool {
        guard let rawURL = defaults.string(forKey: Self.baseURLDefaultsKey) else { return false }
        return Self.normalizedURL(from: rawURL) != nil
    }

    func saveConfiguration(urlString: String, apiKey: String, targetLanguage: String) async throws {
        let trimmedURL = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let normalized = Self.normalizedURL(from: trimmedURL) else {
            throw LyricBridgeError.invalidURL
        }
        defaults.set(normalized.absoluteString, forKey: Self.baseURLDefaultsKey)
        let cleanLang = targetLanguage.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        defaults.set(cleanLang.isEmpty ? "auto" : cleanLang, forKey: Self.targetLangDefaultsKey)

        let trimmedKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedKey.isEmpty {
            try? await keychain.delete(forKey: Self.apiKeyKeychainKey)
        } else {
            try await keychain.store(trimmedKey, forKey: Self.apiKeyKeychainKey)
        }
        Logger.lyrics.info("Saved LyricBridge config — host=\(normalized.host() ?? "unknown", privacy: .public)")
    }

    func clearConfiguration() async {
        defaults.removeObject(forKey: Self.baseURLDefaultsKey)
        defaults.removeObject(forKey: Self.targetLangDefaultsKey)
        try? await keychain.delete(forKey: Self.apiKeyKeychainKey)
        Logger.lyrics.info("Cleared LyricBridge configuration")
    }

    // MARK: - Health check

    func checkHealth(urlString: String, apiKey: String?) async throws -> LyricBridgeHealthResponse {
        guard let baseURL = Self.normalizedURL(from: urlString) else {
            throw LyricBridgeError.invalidURL
        }
        let url = baseURL.appendingPathComponent("health")
        var req = URLRequest(url: url)
        req.httpMethod = "GET"
        req.timeoutInterval = 12
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        if let cleanKey = apiKey?.trimmingCharacters(in: .whitespacesAndNewlines), !cleanKey.isEmpty {
            req.setValue(cleanKey, forHTTPHeaderField: "X-API-Key")
        }

        let (data, http) = try await perform(req)
        guard http.statusCode == 200 || http.statusCode == 503 else {
            throw mapHTTPError(statusCode: http.statusCode, data: data)
        }
        return try decode(LyricBridgeHealthResponse.self, from: data)
    }

    /// Verifies `X-API-Key` against `/v1/stats` (which enforces server authentication when enabled).
    func verifyAuth(urlString: String, apiKey: String?) async throws {
        guard let baseURL = Self.normalizedURL(from: urlString) else {
            throw LyricBridgeError.invalidURL
        }
        let url = baseURL.appendingPathComponent("v1/stats")
        var req = URLRequest(url: url)
        req.httpMethod = "GET"
        req.timeoutInterval = 12
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        if let cleanKey = apiKey?.trimmingCharacters(in: .whitespacesAndNewlines), !cleanKey.isEmpty {
            req.setValue(cleanKey, forHTTPHeaderField: "X-API-Key")
        }

        let (data, http) = try await perform(req)
        guard http.statusCode == 200 else {
            throw mapHTTPError(statusCode: http.statusCode, data: data)
        }
    }

    // MARK: - Lyrics & Translation API

    /// Fetches synced lyrics + translation + romanization directly from LyricBridge (`GET /v1/lyrics`).
    /// Used as a fallback when Navidrome does not have lyrics for a track.
    func fetchLyrics(
        artist: String,
        title: String,
        album: String?,
        durationSec: Int?,
        songId: String?,
        deviceLanguage: String,
        force: Bool = false
    ) async throws -> LyricBridgeResponse {
        guard let config = await currentConfiguration() else {
            throw LyricBridgeError.notConfigured
        }
        let targetLang = config.resolvedTargetLanguage(deviceLanguage: deviceLanguage)

        var components = URLComponents(
            url: config.baseURL.appendingPathComponent("v1/lyrics"),
            resolvingAgainstBaseURL: false
        )
        var queryItems: [URLQueryItem] = [
            URLQueryItem(name: "artist", value: artist),
            URLQueryItem(name: "title", value: title),
            URLQueryItem(name: "lang", value: targetLang),
            URLQueryItem(name: "romanize", value: "true"),
            URLQueryItem(name: "force", value: force ? "true" : "false"),
        ]
        if let album, !album.isEmpty {
            queryItems.append(URLQueryItem(name: "album", value: album))
        }
        if let durationSec, durationSec > 0 {
            queryItems.append(URLQueryItem(name: "duration", value: String(durationSec)))
        }
        if let songId, !songId.isEmpty {
            queryItems.append(URLQueryItem(name: "song_id", value: songId))
        }
        components?.queryItems = queryItems
        // URLComponents leaves literal `+` unencoded, which HTTP servers decode as spaces.
        if let rawQuery = components?.percentEncodedQuery {
            components?.percentEncodedQuery = rawQuery.replacingOccurrences(of: "+", with: "%2B")
        }

        guard let url = components?.url else {
            throw LyricBridgeError.invalidURL
        }

        var req = URLRequest(url: url)
        req.httpMethod = "GET"
        req.timeoutInterval = 90
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        if let key = config.apiKey, !key.isEmpty {
            req.setValue(key, forHTTPHeaderField: "X-API-Key")
        }

        let (data, http) = try await perform(req)
        guard http.statusCode == 200 else {
            throw mapHTTPError(statusCode: http.statusCode, data: data)
        }
        return try decode(LyricBridgeResponse.self, from: data)
    }

    /// Translates and romanizes exact structured lines already fetched from Navidrome (`POST /v1/lyrics/translate`),
    /// preserving 1-to-1 line alignment with Cassette's active `StructuredLyrics`.
    func translateProvidedLines(
        artist: String,
        title: String,
        album: String?,
        durationSec: Int?,
        songId: String?,
        lines: [LyricBridgeLine],
        deviceLanguage: String,
        force: Bool = false
    ) async throws -> LyricBridgeResponse {
        guard let config = await currentConfiguration() else {
            throw LyricBridgeError.notConfigured
        }
        let targetLang = config.resolvedTargetLanguage(deviceLanguage: deviceLanguage)
        let url = config.baseURL.appendingPathComponent("v1/lyrics/translate")

        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = 90
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        if let key = config.apiKey, !key.isEmpty {
            req.setValue(key, forHTTPHeaderField: "X-API-Key")
        }

        let payload = DirectTranslatePayload(
            artist: artist,
            title: title,
            album: album,
            duration_sec: (durationSec ?? 0) > 0 ? durationSec : nil,
            navidrome_song_id: songId,
            lines: lines,
            target_lang: targetLang,
            romanize: true,
            force: force
        )
        req.httpBody = try JSONEncoder().encode(payload)

        let (data, http) = try await perform(req)
        guard http.statusCode == 200 else {
            throw mapHTTPError(statusCode: http.statusCode, data: data)
        }
        return try decode(LyricBridgeResponse.self, from: data)
    }

    /// Forces a fresh server-side AI translation (`POST /v1/lyrics/retranslate`).
    func retranslate(
        artist: String,
        title: String,
        album: String?,
        durationSec: Int?,
        songId: String?,
        deviceLanguage: String
    ) async throws -> LyricBridgeResponse {
        guard let config = await currentConfiguration() else {
            throw LyricBridgeError.notConfigured
        }
        let targetLang = config.resolvedTargetLanguage(deviceLanguage: deviceLanguage)
        let url = config.baseURL.appendingPathComponent("v1/lyrics/retranslate")

        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = 90
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        if let key = config.apiKey, !key.isEmpty {
            req.setValue(key, forHTTPHeaderField: "X-API-Key")
        }

        let payload = RetranslatePayload(
            artist: artist,
            title: title,
            album: album,
            duration_sec: (durationSec ?? 0) > 0 ? durationSec : nil,
            navidrome_song_id: songId,
            target_lang: targetLang,
            romanize: true
        )
        req.httpBody = try JSONEncoder().encode(payload)

        let (data, http) = try await perform(req)
        guard http.statusCode == 200 else {
            throw mapHTTPError(statusCode: http.statusCode, data: data)
        }
        return try decode(LyricBridgeResponse.self, from: data)
    }

    // MARK: - Helpers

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

    private func perform(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        do {
            return try await transport.data(for: request)
        } catch let err as LyricBridgeError {
            throw err
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw LyricBridgeError.transport(error.localizedDescription)
        }
    }

    private func decode<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        do {
            return try JSONDecoder().decode(type, from: data)
        } catch {
            throw LyricBridgeError.decoding(error.localizedDescription)
        }
    }

    private func mapHTTPError(statusCode: Int, data: Data) -> LyricBridgeError {
        switch statusCode {
        case 401:
            return .unauthorized
        case 404:
            return .notFound
        default:
            let detail = String(data: data, encoding: .utf8) ?? ""
            return .serverError(statusCode, detail)
        }
    }
}
