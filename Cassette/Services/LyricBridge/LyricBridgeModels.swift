// Cassette — Music client for Subsonic/OpenSubsonic servers
// Copyright (C) 2026 Mathieu Dubart
// Licensed under the Mozilla Public License 2.0.
// See LICENSE file in the project root for full license information.

import Foundation

/// Single lyric line returned by a LyricBridge server, with independent layers so
/// Cassette can toggle original, romanization, and translation instantaneously.
nonisolated struct LyricBridgeLine: Codable, Sendable, Equatable, Hashable, Identifiable {
    let index: Int
    let timeMs: Int?
    let original: String
    let translation: String?
    let romanized: String?

    var id: Int { index }

    enum CodingKeys: String, CodingKey {
        case index
        case timeMs = "time_ms"
        case original
        case translation
        case romanized
    }
}

nonisolated struct LyricBridgeResponse: Codable, Sendable, Equatable {
    let songKey: String
    let navidromeSongId: String?
    let artist: String
    let title: String
    let album: String?
    let durationSec: Int?
    let synced: Bool
    let source: String
    let sourceLang: String?
    let targetLang: String
    let provider: String?
    let model: String?
    let promptVersion: String?
    let cached: Bool
    let filePath: String?
    let lines: [LyricBridgeLine]

    enum CodingKeys: String, CodingKey {
        case songKey = "song_key"
        case navidromeSongId = "navidrome_song_id"
        case artist, title, album, synced, source, provider, model, cached, lines
        case durationSec = "duration_sec"
        case sourceLang = "source_lang"
        case targetLang = "target_lang"
        case promptVersion = "prompt_version"
        case filePath = "file_path"
    }
}

nonisolated struct LyricBridgeHealthResponse: Codable, Sendable, Equatable {
    let status: String
    let version: String
    let promptVersion: String?
    let postgres: String
    let deepseekConfigured: Bool
    let navidromeConfigured: Bool
    let lyricsFilesEnabled: Bool

    enum CodingKeys: String, CodingKey {
        case status, version, postgres
        case promptVersion = "prompt_version"
        case deepseekConfigured = "deepseek_configured"
        case navidromeConfigured = "navidrome_configured"
        case lyricsFilesEnabled = "lyrics_files_enabled"
    }
}

nonisolated struct LyricBridgeConfiguration: Sendable, Equatable {
    let baseURL: URL
    let apiKey: String?
    /// `"auto"` follows the device language; otherwise an ISO-639-1 code such as `"es"` or `"en"`.
    let targetLanguage: String

    /// Resolves `"auto"` to the provided fallback device language code (defaulting to `"en"`).
    func resolvedTargetLanguage(deviceLanguage: String) -> String {
        let trimmed = targetLanguage.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if trimmed.isEmpty || trimmed == "auto" {
            let cleanDevice = deviceLanguage.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            return cleanDevice.isEmpty ? "en" : cleanDevice
        }
        return trimmed
    }
}

nonisolated enum LyricBridgeError: Error, Sendable, Equatable {
    case notConfigured
    case invalidURL
    case unauthorized
    case notFound
    case serverError(Int, String)
    case transport(String)
    case decoding(String)
}

/// Optional SwiftData payload format storing both translated and romanized layers
/// inside `CachedTranslatedLyrics.linesPayload` without altering the SwiftData schema.
nonisolated struct CachedLyricsLayersPayload: Codable, Sendable, Equatable {
    let translations: [String]
    let romanized: [String]
}
