// Cassette — Music client for Subsonic/OpenSubsonic servers
// Copyright (C) 2026 Mathieu Dubart
// Licensed under the Mozilla Public License 2.0.
// See LICENSE file in the project root for full license information.

import Foundation

/// TaskLocal guard so PlayerService knows when a playback/queue mutation came from
/// a remote JamBridge room_state broadcast and must NOT be echoed back to the server.
enum JamPlaybackOrigin {
    @TaskLocal static var isApplyingRemoteState: Bool = false
}

nonisolated enum JamMode: String, Codable, Sendable, CaseIterable, Identifiable {
    case syncedListen = "synced_listen"
    case remoteSpeaker = "remote_speaker"

    var id: String { rawValue }
}

nonisolated enum JamPermissionMode: String, Codable, Sendable, CaseIterable, Identifiable {
    case everyoneControls = "everyone_controls"
    case guestsQueueOnly = "guests_queue_only"
    case hostOnly = "host_only"

    var id: String { rawValue }
}

nonisolated enum JamDeviceType: String, Codable, Sendable {
    case ios
    case android
    case macos
    case windows
    case linux
    case web
    case unknown

    static var current: JamDeviceType {
        #if os(macOS)
        return .macos
        #elseif os(iOS)
        return .ios
        #else
        return .unknown
        #endif
    }
}

nonisolated struct JamTrackDTO: Codable, Sendable, Equatable, Hashable, Identifiable {
    let uid: String
    let songId: String
    let title: String
    let artist: String
    let album: String?
    let durationMs: Int
    let coverArtId: String?
    let isrc: String?
    let addedById: String
    let addedByName: String
    let addedAtMs: Int64

    var id: String { uid }

    enum CodingKeys: String, CodingKey {
        case uid, title, artist, album, isrc
        case songId = "song_id"
        case durationMs = "duration_ms"
        case coverArtId = "cover_art_id"
        case addedById = "added_by_id"
        case addedByName = "added_by_name"
        case addedAtMs = "added_at_ms"
    }

    func toDisplayableSong() -> DisplayableSong {
        DisplayableSong(
            id: songId,
            title: title,
            artist: artist,
            albumId: nil,
            albumName: album,
            artistId: nil,
            genre: nil,
            duration: TimeInterval(max(0, durationMs)) / 1000.0,
            trackNumber: nil,
            isDownloaded: false,
            coverArtId: coverArtId ?? songId,
            audioFormat: nil,
            replayGainTrackGain: nil,
            replayGainTrackPeak: nil,
            replayGainAlbumGain: nil,
            replayGainAlbumPeak: nil,
            replayGainBaseGain: nil,
            replayGainFallbackGain: nil
        )
    }
}

nonisolated struct JamTrackInputDTO: Codable, Sendable, Equatable {
    let songId: String
    let title: String
    let artist: String
    let album: String?
    let durationMs: Int
    let coverArtId: String?
    let isrc: String?
    let streamU: String?
    let streamT: String?
    let streamS: String?

    init(
        songId: String,
        title: String,
        artist: String,
        album: String? = nil,
        durationMs: Int = 0,
        coverArtId: String? = nil,
        isrc: String? = nil,
        streamU: String? = nil,
        streamT: String? = nil,
        streamS: String? = nil
    ) {
        self.songId = songId
        self.title = title
        self.artist = artist
        self.album = album
        self.durationMs = max(0, durationMs)
        self.coverArtId = coverArtId
        self.isrc = isrc
        self.streamU = streamU
        self.streamT = streamT
        self.streamS = streamS
    }

    init(from song: DisplayableSong) {
        self.songId = song.id
        self.title = song.title
        self.artist = song.artist?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
            ? (song.artist ?? "Unknown Artist")
            : "Unknown Artist"
        self.album = song.albumName
        self.durationMs = song.duration.isFinite && song.duration > 0 ? Int((song.duration * 1000.0).rounded()) : 0
        self.coverArtId = song.coverArtId
        self.isrc = nil
        self.streamU = nil
        self.streamT = nil
        self.streamS = nil
    }

    func withStreamAuth(u: String?, t: String?, s: String?) -> JamTrackInputDTO {
        guard let u, !u.isEmpty, let t, !t.isEmpty, let s, !s.isEmpty else { return self }
        return JamTrackInputDTO(
            songId: songId,
            title: title,
            artist: artist,
            album: album,
            durationMs: durationMs,
            coverArtId: coverArtId,
            isrc: isrc,
            streamU: u,
            streamT: t,
            streamS: s
        )
    }

    enum CodingKeys: String, CodingKey {
        case title, artist, album, isrc
        case songId = "song_id"
        case durationMs = "duration_ms"
        case coverArtId = "cover_art_id"
        case streamU = "stream_u"
        case streamT = "stream_t"
        case streamS = "stream_s"
    }
}

nonisolated struct JamHistoryEntryDTO: Codable, Sendable, Equatable, Hashable, Identifiable {
    let uid: String
    let songId: String
    let title: String
    let artist: String
    let album: String?
    let durationMs: Int
    let coverArtId: String?
    let isrc: String?
    let addedById: String
    let addedByName: String
    let addedAtMs: Int64
    let playedAtMs: Int64

    var id: String { "\(uid)_\(playedAtMs)" }

    enum CodingKeys: String, CodingKey {
        case uid, title, artist, album, isrc
        case songId = "song_id"
        case durationMs = "duration_ms"
        case coverArtId = "cover_art_id"
        case addedById = "added_by_id"
        case addedByName = "added_by_name"
        case addedAtMs = "added_at_ms"
        case playedAtMs = "played_at_ms"
    }

    func toTrackInput() -> JamTrackInputDTO {
        JamTrackInputDTO(
            songId: songId,
            title: title,
            artist: artist,
            album: album,
            durationMs: durationMs,
            coverArtId: coverArtId,
            isrc: isrc
        )
    }

    func toDisplayableSong() -> DisplayableSong {
        DisplayableSong(
            id: songId,
            title: title,
            artist: artist,
            albumId: nil,
            albumName: album,
            artistId: nil,
            genre: nil,
            duration: TimeInterval(max(0, durationMs)) / 1000.0,
            trackNumber: nil,
            isDownloaded: false,
            coverArtId: coverArtId ?? songId,
            audioFormat: nil,
            replayGainTrackGain: nil,
            replayGainTrackPeak: nil,
            replayGainAlbumGain: nil,
            replayGainAlbumPeak: nil,
            replayGainBaseGain: nil,
            replayGainFallbackGain: nil
        )
    }
}

nonisolated struct JamSuggestionDTO: Codable, Sendable, Equatable, Hashable, Identifiable {
    let uid: String
    let songId: String
    let title: String
    let artist: String
    let album: String?
    let durationMs: Int
    let coverArtId: String?
    let isrc: String?
    let addedById: String
    let addedByName: String
    let addedAtMs: Int64
    let suggestedAtMs: Int64

    var id: String { uid }

    enum CodingKeys: String, CodingKey {
        case uid, title, artist, album, isrc
        case songId = "song_id"
        case durationMs = "duration_ms"
        case coverArtId = "cover_art_id"
        case addedById = "added_by_id"
        case addedByName = "added_by_name"
        case addedAtMs = "added_at_ms"
        case suggestedAtMs = "suggested_at_ms"
    }
}

nonisolated struct JamPlaybackAnchorDTO: Codable, Sendable, Equatable {
    let isPlaying: Bool
    let anchorPositionMs: Int
    let anchorServerTimeMs: Int64
    let playbackRate: Double

    enum CodingKeys: String, CodingKey {
        case isPlaying = "is_playing"
        case anchorPositionMs = "anchor_position_ms"
        case anchorServerTimeMs = "anchor_server_time_ms"
        case playbackRate = "playback_rate"
    }

    func scheduledDelayMs(
        clockOffsetMs: Int64,
        nowLocalMs: Int64 = Int64(Date().timeIntervalSince1970 * 1000)
    ) -> Int64 {
        let estimatedServerNow = nowLocalMs + clockOffsetMs
        return anchorServerTimeMs - estimatedServerNow
    }

    func expectedPositionMs(
        clockOffsetMs: Int64,
        nowLocalMs: Int64 = Int64(Date().timeIntervalSince1970 * 1000)
    ) -> Int {
        guard isPlaying else { return max(0, anchorPositionMs) }
        let estimatedServerNow = nowLocalMs + clockOffsetMs
        let elapsed = max(0, estimatedServerNow - anchorServerTimeMs)
        return max(0, anchorPositionMs + Int((Double(elapsed) * playbackRate).rounded()))
    }
}

nonisolated struct JamParticipantDTO: Codable, Sendable, Equatable, Identifiable {
    let id: String
    let name: String
    let role: String
    let deviceType: String
    let online: Bool
    let joinedAtMs: Int64

    var isHost: Bool { role == "host" }

    var deviceSymbolName: String {
        switch deviceType.lowercased() {
        case "ios": return "iphone"
        case "android": return "smartphone"
        case "macos": return "laptopcomputer"
        case "windows", "linux": return "desktopcomputer"
        case "web": return "globe"
        default: return "hifispeaker"
        }
    }

    enum CodingKeys: String, CodingKey {
        case id, name, role, online
        case deviceType = "device_type"
        case joinedAtMs = "joined_at_ms"
    }
}

nonisolated struct JamRoomSnapshotDTO: Codable, Sendable, Equatable {
    let code: String
    let name: String
    let mode: JamMode
    let permissionMode: JamPermissionMode
    let hostId: String
    let currentIndex: Int
    let playback: JamPlaybackAnchorDTO
    let queue: [JamTrackDTO]
    let history: [JamHistoryEntryDTO]
    let suggestions: [JamSuggestionDTO]
    let participants: [JamParticipantDTO]
    let stateVersion: Int
    let serverTimeMs: Int64

    init(
        code: String,
        name: String,
        mode: JamMode,
        permissionMode: JamPermissionMode,
        hostId: String,
        currentIndex: Int,
        playback: JamPlaybackAnchorDTO,
        queue: [JamTrackDTO],
        history: [JamHistoryEntryDTO] = [],
        suggestions: [JamSuggestionDTO] = [],
        participants: [JamParticipantDTO],
        stateVersion: Int,
        serverTimeMs: Int64
    ) {
        self.code = code
        self.name = name
        self.mode = mode
        self.permissionMode = permissionMode
        self.hostId = hostId
        self.currentIndex = currentIndex
        self.playback = playback
        self.queue = queue
        self.history = history
        self.suggestions = suggestions
        self.participants = participants
        self.stateVersion = stateVersion
        self.serverTimeMs = serverTimeMs
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        code = try c.decode(String.self, forKey: .code)
        name = try c.decode(String.self, forKey: .name)
        mode = try c.decode(JamMode.self, forKey: .mode)
        permissionMode = try c.decode(JamPermissionMode.self, forKey: .permissionMode)
        hostId = try c.decode(String.self, forKey: .hostId)
        currentIndex = try c.decode(Int.self, forKey: .currentIndex)
        playback = try c.decode(JamPlaybackAnchorDTO.self, forKey: .playback)
        queue = try c.decodeIfPresent([JamTrackDTO].self, forKey: .queue) ?? []
        history = try c.decodeIfPresent([JamHistoryEntryDTO].self, forKey: .history) ?? []
        suggestions = try c.decodeIfPresent([JamSuggestionDTO].self, forKey: .suggestions) ?? []
        participants = try c.decodeIfPresent([JamParticipantDTO].self, forKey: .participants) ?? []
        stateVersion = try c.decode(Int.self, forKey: .stateVersion)
        serverTimeMs = try c.decode(Int64.self, forKey: .serverTimeMs)
    }

    var currentTrack: JamTrackDTO? {
        guard currentIndex >= 0 && currentIndex < queue.count else { return nil }
        return queue[currentIndex]
    }

    var onlineCount: Int {
        participants.filter(\.online).count
    }

    enum CodingKeys: String, CodingKey {
        case code, name, mode, playback, queue, history, suggestions, participants
        case permissionMode = "permission_mode"
        case hostId = "host_id"
        case currentIndex = "current_index"
        case stateVersion = "state_version"
        case serverTimeMs = "server_time_ms"
    }
}

nonisolated struct JamRoomPreviewDTO: Codable, Sendable, Equatable {
    let code: String
    let name: String
    let mode: JamMode
    let permissionMode: JamPermissionMode
    let hostName: String
    let participantCount: Int
    let onlineCount: Int
    let currentTrack: JamTrackDTO?
    let isPlaying: Bool

    enum CodingKeys: String, CodingKey {
        case code, name, mode
        case permissionMode = "permission_mode"
        case hostName = "host_name"
        case participantCount = "participant_count"
        case onlineCount = "online_count"
        case currentTrack = "current_track"
        case isPlaying = "is_playing"
    }
}

nonisolated struct JamSessionCredentialsDTO: Codable, Sendable, Equatable {
    let code: String
    let participantId: String
    let participantToken: String
    let role: String
    let joinURL: String
    let deepLinkURL: String
    let wsPath: String
    let room: JamRoomSnapshotDTO

    enum CodingKeys: String, CodingKey {
        case code, role, room
        case participantId = "participant_id"
        case participantToken = "participant_token"
        case joinURL = "join_url"
        case deepLinkURL = "deep_link_url"
        case wsPath = "ws_path"
    }
}

nonisolated struct JamHealthDTO: Codable, Sendable, Equatable {
    let status: String
    let version: String
    let protocolVersion: String
    let activeRooms: Int
    let connectedClients: Int
    let authEnabled: Bool

    enum CodingKeys: String, CodingKey {
        case status, version
        case protocolVersion = "protocol"
        case activeRooms = "active_rooms"
        case connectedClients = "connected_clients"
        case authEnabled = "auth_enabled"
    }
}

nonisolated struct JamBridgeConfiguration: Sendable, Equatable {
    let baseURL: URL
    let apiKey: String?
    let displayName: String
}

nonisolated enum JamEvent: Sendable, Equatable {
    case connected(participantId: String, room: JamRoomSnapshotDTO)
    case roomState(JamRoomSnapshotDTO, action: String?, actorId: String?)
    case participantJoined(JamParticipantDTO, room: JamRoomSnapshotDTO)
    case reaction(emoji: String, fromId: String, fromName: String)
    case clockSynced(offsetMs: Int64)
    case kicked(reason: String)
    case roomEnded(endedBy: String)
    case serverError(code: String, message: String)
    case disconnected(reason: String?)
}

nonisolated enum JamBridgeError: Error, Sendable, Equatable {
    case notConfigured
    case invalidURL
    case unauthorized
    case forbidden(String)
    case notFound(String)
    case roomFull
    case serverError(Int, String)
    case transport(String)
    case decoding(String)
    case notConnected
}

nonisolated struct JamClockSample: Sendable, Equatable {
    let offsetMs: Int64
    let rttMs: Int64
}

nonisolated enum JamClockMath {
    static func computeOffsetMs(
        t1ClientSend: Int64,
        t2ServerRecv: Int64,
        t3ServerSend: Int64,
        t4ClientRecv: Int64
    ) -> Int64 {
        ((t2ServerRecv - t1ClientSend) + (t3ServerSend - t4ClientRecv)) / 2
    }

    static func computeRttMs(
        t1ClientSend: Int64,
        t2ServerRecv: Int64,
        t3ServerSend: Int64,
        t4ClientRecv: Int64
    ) -> Int64 {
        max(0, (t4ClientRecv - t1ClientSend) - (t3ServerSend - t2ServerRecv))
    }

    static func pickBestOffsetMs(_ samples: [JamClockSample]) -> Int64 {
        guard let best = samples.min(by: { $0.rttMs < $1.rttMs }) else { return 0 }
        return best.offsetMs
    }

    static func median(_ samples: [Int64]) -> Int64 {
        guard !samples.isEmpty else { return 0 }
        let sorted = samples.sorted()
        return sorted[sorted.count / 2]
    }

    static func shouldCorrectDrift(localPosMs: Int, expectedPosMs: Int, thresholdMs: Int = 400) -> Bool {
        abs(localPosMs - expectedPosMs) >= thresholdMs
    }
}
