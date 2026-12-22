// Cassette — Music client for Subsonic/OpenSubsonic servers
// Copyright (C) 2026 Mathieu Dubart
// Licensed under the Mozilla Public License 2.0.
// See LICENSE file in the project root for full license information.

import Foundation
import Observation
import OSLog
import SwiftSonic

/// Observable MainActor coordinator that bridges `JamBridgeService` (REST + WebSocket + NTP)
/// with Cassette's `PlayerService` and SwiftUI views.
@Observable
@MainActor
final class JamBridgeSessionManager {
    struct LiveReaction: Identifiable, Equatable {
        let id = UUID()
        let emoji: String
        let fromName: String
    }

    private let service: JamBridgeService
    private let playerService: any PlayerServiceProtocol
    private let toastService: ToastService
    private let libraryService: (any LibraryServiceProtocol)?

    private(set) var isConfigured: Bool = false
    private(set) var room: JamRoomSnapshotDTO? {
        didSet { rebuildMediaLookup() }
    }
    private(set) var credentials: JamSessionCredentialsDTO? {
        didSet { rebuildMediaLookup() }
    }
    private(set) var isConnecting: Bool = false
    private(set) var isConnected: Bool = false
    private(set) var isReconnecting: Bool = false
    @ObservationIgnored private(set) var clockOffsetMs: Int64 = 0
    private(set) var lastReaction: LiveReaction?
    var lastErrorMessage: String?

    /// Populated when the user opens a `cassette://jam/XXXXXX` or `jambridge://join/XXXXXX` deep link.
    var pendingInviteCode: String?
    var isSheetPresented: Bool = false

    private var eventLoopTask: Task<Void, Never>?
    private var driftWatchdogTask: Task<Void, Never>?
    private var scheduledPlayTask: Task<Void, Never>?
    private var pendingSeekTask: Task<Void, Never>?
    private var seekCalibrateTask: Task<Void, Never>?
    private var streamRetryTask: Task<Void, Never>?
    private var reactionClearTask: Task<Void, Never>?
    private var isIntentionallyLeaving: Bool = false
    private var suppressNextWelcomeApply: Bool = false
    private var hasCalibratedClock: Bool = false
    private var lastAppliedStateVersion: Int = 0
    private var lastAppliedTrackUid: String?
    private var applyGeneration: Int = 0
    private var lastSyncAt: Date = .distantPast
    private var localSeekLeadMs: Int = 220
    private var proxySeekLeadMs: Int = 440
    private var currentTrackUsesProxy: Bool = false
    @ObservationIgnored private var driftTickCounter: Int = 0

    private var activeSeekLeadMs: Int {
        currentTrackUsesProxy ? proxySeekLeadMs : localSeekLeadMs
    }

    private func updateActiveSeekLead(_ nextLeadMs: Int) {
        let clamped = min(950, max(60, nextLeadMs))
        if currentTrackUsesProxy {
            proxySeekLeadMs = clamped
        } else {
            localSeekLeadMs = clamped
        }
    }
    private var songAccessibilityCache: [String: Bool] = [:]
    @ObservationIgnored private var uidByMediaId: [String: String] = [:]
    @ObservationIgnored private var peerMediaIds: Set<String> = []
    @ObservationIgnored private var retryTrackUid: String?
    @ObservationIgnored private var retryCountForUid: Int = 0

    init(
        service: JamBridgeService,
        playerService: any PlayerServiceProtocol,
        toastService: ToastService,
        libraryService: (any LibraryServiceProtocol)? = nil
    ) {
        self.service = service
        self.playerService = playerService
        self.toastService = toastService
        self.libraryService = libraryService
    }

    // MARK: - Derived State

    var isActive: Bool { room != nil && credentials != nil }

    var participantId: String? { credentials?.participantId }

    var isHost: Bool {
        guard let room, let pid = credentials?.participantId else { return false }
        return room.hostId == pid
    }

    var canControlPlayback: Bool {
        guard let room else { return false }
        return isHost || room.permissionMode == .everyoneControls
    }

    var canEditQueue: Bool {
        guard let room else { return false }
        return isHost || room.permissionMode != .hostOnly
    }

    /// True when this device should output audio locally (`synced_listen` for everyone, or host in `remote_speaker`).
    var shouldPlayLocally: Bool {
        guard let room else { return true }
        return room.mode == .syncedListen || isHost
    }

    var formattedCode: String {
        guard let code = room?.code else { return "" }
        return JamBridgeService.formatDisplayCode(code)
    }

    var shareURL: URL? {
        guard let raw = credentials?.joinURL else { return nil }
        return URL(string: raw)
    }

    func refreshConfigurationFlag() async {
        isConfigured = await service.isConfigured()
    }

    // MARK: - Deep Link Handling

    @discardableResult
    func handleDeepLink(_ url: URL) -> Bool {
        guard let code = JamBridgeService.extractInviteCode(from: url) else {
            return false
        }
        pendingInviteCode = JamBridgeService.formatDisplayCode(code)
        isSheetPresented = true
        Logger.jam.info("Opened JamBridge invite link for room \(code, privacy: .public)")
        return true
    }

    // MARK: - Lifecycle Actions

    func startJam(
        roomName: String?,
        displayName: String,
        mode: JamMode,
        permissionMode: JamPermissionMode
    ) async {
        let cleanName = displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveName = cleanName.isEmpty ? "Host" : cleanName
        await service.saveDisplayName(effectiveName)

        isConnecting = true
        lastErrorMessage = nil
        isIntentionallyLeaving = false

        let ps = playerService.state
        let initialTracks = await makeTrackInputs(from: ps.queue)
        let initialIndex = initialTracks.isEmpty ? 0 : min(max(0, ps.currentIndex), initialTracks.count - 1)
        let liveStartMs = await playerService.livePlaybackPositionMs()
        let initialPositionMs = initialTracks.isEmpty ? 0 : max(0, liveStartMs)
        let initialPlaying = !initialTracks.isEmpty && ps.playbackState == .playing

        do {
            let creds = try await service.createRoom(
                hostName: effectiveName,
                roomName: roomName,
                mode: mode,
                permissionMode: permissionMode,
                initialTracks: initialTracks,
                initialIndex: initialIndex,
                initialPositionMs: initialPositionMs,
                initialPlaying: initialPlaying
            )
            credentials = creds
            room = creds.room
            clockOffsetMs = await service.currentClockOffsetMs()
            hasCalibratedClock = creds.room.serverTimeMs > 0
            lastAppliedStateVersion = creds.room.stateVersion
            lastAppliedTrackUid = creds.room.currentTrack?.uid
            suppressNextWelcomeApply = true
            await openStream(credentials: creds, applyInitialSnapshot: false)
            sendDiag("jam_started", data: ["code": creds.code, "q_len": "\(creds.room.queue.count)"])
            toastService.showConfirmation(String(localized: "Jam started — \(JamBridgeService.formatDisplayCode(creds.code))"))
        } catch {
            lastErrorMessage = Self.describe(error)
            isConnecting = false
        }
    }

    func joinJam(code: String, displayName: String) async {
        let cleanCode = JamBridgeService.normalizeRoomCode(code)
        guard cleanCode.count >= 4 else {
            lastErrorMessage = String(localized: "Enter a valid Jam room code.")
            return
        }
        let cleanName = displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveName = cleanName.isEmpty ? "Guest" : cleanName
        await service.saveDisplayName(effectiveName)

        isConnecting = true
        lastErrorMessage = nil
        isIntentionallyLeaving = false
        pendingInviteCode = nil

        do {
            let creds = try await service.joinRoom(code: cleanCode, name: effectiveName)
            credentials = creds
            room = creds.room
            clockOffsetMs = await service.currentClockOffsetMs()
            hasCalibratedClock = creds.room.serverTimeMs > 0
            lastAppliedStateVersion = 0
            lastAppliedTrackUid = nil
            suppressNextWelcomeApply = false
            await openStream(credentials: creds, applyInitialSnapshot: true)
            sendDiag("jam_joined", data: ["code": creds.code, "q_len": "\(creds.room.queue.count)"])
            toastService.showConfirmation(String(localized: "Joined Jam — \(creds.room.name)"))
        } catch {
            lastErrorMessage = Self.describe(error)
            isConnecting = false
        }
    }

    func leaveJam() async {
        guard let creds = credentials else {
            resetSessionState()
            return
        }
        isIntentionallyLeaving = true
        do {
            try await service.sendLeaveRoom()
        } catch {
            try? await service.leaveRoomRest(code: creds.code, participantToken: creds.participantToken)
        }
        resetSessionState()
        toastService.showConfirmation(String(localized: "Left Jam session"))
    }

    func endJam() async {
        guard let creds = credentials else {
            resetSessionState()
            return
        }
        isIntentionallyLeaving = true
        do {
            try await service.sendEndRoom()
        } catch {
            try? await service.endRoomRest(code: creds.code, participantToken: creds.participantToken)
        }
        resetSessionState()
        toastService.showConfirmation(String(localized: "Jam ended"))
    }

    func onAppBecameActive() async {
        guard isActive else { return }
        if isConnected {
            await service.sendClockPing()
            try? await service.requestSync()
        } else if let creds = credentials, !isReconnecting {
            await attemptReconnect(from: creds)
        }
    }

    // MARK: - Direct UI Room Commands

    func requestPlayPause() async {
        guard let room else { return }
        guard canControlPlayback else {
            showPermissionDeniedToast()
            return
        }
        if shouldPlayLocally {
            await playerService.togglePlayPause()
            return
        }
        do {
            if room.playback.isPlaying {
                try await service.sendPause(positionMs: nil)
            } else {
                try await service.sendPlay(positionMs: nil)
            }
        } catch {
            lastErrorMessage = Self.describe(error)
        }
    }

    func requestNext() async {
        guard canControlPlayback else {
            showPermissionDeniedToast()
            return
        }
        do {
            try await service.sendNext()
        } catch {
            lastErrorMessage = Self.describe(error)
        }
    }

    func requestPrevious() async {
        guard canControlPlayback else {
            showPermissionDeniedToast()
            return
        }
        do {
            try await service.sendPrevious()
        } catch {
            lastErrorMessage = Self.describe(error)
        }
    }

    func requestJump(to index: Int) async {
        guard canControlPlayback else {
            showPermissionDeniedToast()
            return
        }
        do {
            try await service.sendJump(index: index, autoPlay: true)
        } catch {
            lastErrorMessage = Self.describe(error)
        }
    }

    func requestAddSongs(_ songs: [DisplayableSong], playNext: Bool) async {
        guard !songs.isEmpty else { return }
        guard canEditQueue else {
            showQueueDeniedToast()
            return
        }
        let dtos = await makeTrackInputs(from: songs)
        do {
            try await service.sendAddTracks(dtos, playNext: playNext)
        } catch {
            lastErrorMessage = Self.describe(error)
        }
    }

    func requestRemoveTrack(uid: String) async {
        guard canEditQueue else {
            showQueueDeniedToast()
            return
        }
        do {
            try await service.sendRemoveTrack(uid: uid)
        } catch {
            lastErrorMessage = Self.describe(error)
        }
    }

    func requestClearUpNext() async {
        guard canEditQueue else {
            showQueueDeniedToast()
            return
        }
        do {
            try await service.sendClearQueue(keepCurrent: true)
        } catch {
            lastErrorMessage = Self.describe(error)
        }
    }

    func requestUpdateSettings(mode: JamMode? = nil, permissionMode: JamPermissionMode? = nil) async {
        guard isHost else { return }
        do {
            try await service.sendUpdateSettings(mode: mode, permissionMode: permissionMode)
        } catch {
            lastErrorMessage = Self.describe(error)
        }
    }

    func requestTransferHost(to participantId: String) async {
        guard isHost else { return }
        do {
            try await service.sendTransferHost(targetParticipantId: participantId)
        } catch {
            lastErrorMessage = Self.describe(error)
        }
    }

    func requestKickParticipant(_ participantId: String) async {
        guard isHost else { return }
        do {
            try await service.sendKickParticipant(targetParticipantId: participantId)
        } catch {
            lastErrorMessage = Self.describe(error)
        }
    }

    func sendReaction(_ emoji: String) async {
        guard isActive else { return }
        try? await service.sendReaction(emoji)
    }

    func requestSuggestSongs(_ songs: [DisplayableSong]) async {
        guard isActive, !songs.isEmpty else { return }
        let dtos = await makeTrackInputs(from: songs)
        do {
            try await service.sendSuggestTracks(dtos)
            toastService.showConfirmation(
                songs.count == 1 ? "Sugerencia enviada al anfitrión" : "\(songs.count) sugerencias enviadas",
                coverArtId: songs.first?.coverArtId
            )
        } catch {
            lastErrorMessage = Self.describe(error)
        }
    }

    func requestAcceptSuggestion(uid: String, playNext: Bool = false) async {
        guard isHost else { return }
        do {
            try await service.sendAcceptSuggestion(uid: uid, playNext: playNext)
        } catch {
            lastErrorMessage = Self.describe(error)
        }
    }

    func requestRejectSuggestion(uid: String) async {
        guard isActive else { return }
        do {
            try await service.sendRejectSuggestion(uid: uid)
        } catch {
            lastErrorMessage = Self.describe(error)
        }
    }

    func requestAddHistoryEntry(_ entry: JamHistoryEntryDTO, playNext: Bool = false) async {
        guard isActive else { return }
        var input = entry.toTrackInput()
        if songAccessibilityCache[entry.songId] != false,
           let auth = await extractSubsonicStreamAuth(sampleSongId: entry.songId) {
            input = input.withStreamAuth(u: auth.u, t: auth.t, s: auth.s)
        }
        do {
            if canEditQueue {
                try await service.sendAddTracks([input], playNext: playNext)
                toastService.showConfirmation(
                    playNext ? "Agregada como siguiente" : "Agregada a la cola del Jam",
                    coverArtId: entry.coverArtId
                )
            } else {
                try await service.sendSuggestTracks([input])
                toastService.showConfirmation(
                    "Sugerencia enviada al anfitrión",
                    coverArtId: entry.coverArtId
                )
            }
        } catch {
            lastErrorMessage = Self.describe(error)
        }
    }

    private func extractSubsonicStreamAuth(sampleSongId: String) async -> (u: String, t: String, s: String)? {
        guard let libraryService,
              let url = await libraryService.streamURL(songId: sampleSongId),
              let comps = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let items = comps.queryItems else {
            return nil
        }
        var u: String?
        var t: String?
        var s: String?
        for item in items {
            switch item.name {
            case "u": u = item.value
            case "t": t = item.value
            case "s": s = item.value
            default: break
            }
        }
        guard let u, !u.isEmpty, let t, !t.isEmpty, let s, !s.isEmpty else {
            return nil
        }
        return (u, t, s)
    }

    private func makeTrackInputs(from songs: [DisplayableSong]) async -> [JamTrackInputDTO] {
        guard let first = songs.first else { return [] }
        let auth = await extractSubsonicStreamAuth(sampleSongId: first.id)
        for song in songs where !peerMediaIds.contains(song.id) {
            songAccessibilityCache[song.id] = true
        }
        return songs.map {
            if peerMediaIds.contains($0.id) {
                return JamTrackInputDTO(from: $0)
            }
            return JamTrackInputDTO(from: $0).withStreamAuth(u: auth?.u, t: auth?.t, s: auth?.s)
        }
    }

    func isSongLocallyAccessibleCached(_ songId: String) -> Bool? {
        songAccessibilityCache[songId]
    }

    /// Probes whether `songId` is accessible under the user's own Navidrome credentials (cached in RAM).
    /// Fast-paths tracks we added ourselves in 0ms, and otherwise calls tiny `getSong.view` JSON.
    func checkSongLocallyAccessible(_ songId: String, addedById: String? = nil) async -> Bool {
        if let addedById, let myId = credentials?.participantId, addedById == myId {
            songAccessibilityCache[songId] = true
            return true
        }
        if let cached = songAccessibilityCache[songId] {
            return cached
        }
        guard let libraryService, let streamURL = await libraryService.streamURL(songId: songId),
              var comps = URLComponents(url: streamURL, resolvingAgainstBaseURL: false) else {
            return true
        }
        // Rewrite `/rest/stream` or `/rest/stream.view` -> `/rest/getSong.view` keeping exact Subsonic auth params
        if comps.path.hasSuffix("/stream.view") {
            comps.path = String(comps.path.dropLast("/stream.view".count)) + "/getSong.view"
        } else if comps.path.hasSuffix("/stream") {
            comps.path = String(comps.path.dropLast("/stream".count)) + "/getSong"
        } else {
            return true
        }
        var items = (comps.queryItems ?? []).filter { $0.name != "format" && $0.name != "maxBitRate" && $0.name != "f" }
        items.append(URLQueryItem(name: "f", value: "json"))
        comps.queryItems = items
        guard let checkURL = comps.url else { return true }

        var req = URLRequest(url: checkURL)
        req.httpMethod = "GET"
        req.timeoutInterval = 3.0
        do {
            let (data, resp) = try await URLSession.shared.data(for: req)
            guard let http = resp as? HTTPURLResponse else { return true }
            if http.statusCode == 403 || http.statusCode == 404 {
                songAccessibilityCache[songId] = false
                return false
            }
            if http.statusCode == 200,
               let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let sub = json["subsonic-response"] as? [String: Any] {
                let status = (sub["status"] as? String)?.lowercased() ?? ""
                let accessible = (status == "ok")
                songAccessibilityCache[songId] = accessible
                return accessible
            }
            return true
        } catch {
            return true
        }
    }

    func proxyCoverURL(for uid: String) async -> URL? {
        guard let creds = credentials else { return nil }
        return await service.proxyCoverURL(
            code: creds.code,
            uid: uid,
            participantToken: creds.participantToken
        )
    }

    private func rebuildMediaLookup() {
        uidByMediaId.removeAll(keepingCapacity: true)
        peerMediaIds.removeAll(keepingCapacity: true)
        guard let room else { return }
        let myId = credentials?.participantId
        func register(uid: String, songId: String, coverArtId: String?, addedById: String) {
            guard !uid.isEmpty else { return }
            let isPeer = (myId == nil) || (addedById != myId)
            if !songId.isEmpty {
                uidByMediaId[songId] = uid
                if isPeer && songAccessibilityCache[songId] != true {
                    peerMediaIds.insert(songId)
                }
            }
            if let coverArtId, !coverArtId.isEmpty {
                uidByMediaId[coverArtId] = uid
                if isPeer && songAccessibilityCache[coverArtId] != true {
                    peerMediaIds.insert(coverArtId)
                }
            }
        }
        for s in room.suggestions {
            register(uid: s.uid, songId: s.songId, coverArtId: s.coverArtId, addedById: s.addedById)
        }
        for h in room.history {
            register(uid: h.uid, songId: h.songId, coverArtId: h.coverArtId, addedById: h.addedById)
        }
        for q in room.queue {
            register(uid: q.uid, songId: q.songId, coverArtId: q.coverArtId, addedById: q.addedById)
        }
    }

    func isPeerMediaId(_ mediaId: String) -> Bool {
        isActive && peerMediaIds.contains(mediaId)
    }

    func proxyCoverURLForMediaId(_ mediaId: String, size: Int = 600, onlyForPeerTracks: Bool = false) async -> URL? {
        guard isActive, let creds = credentials, let uid = uidByMediaId[mediaId] else { return nil }
        if onlyForPeerTracks && !peerMediaIds.contains(mediaId) {
            return nil
        }
        return await service.proxyCoverURL(
            code: creds.code,
            uid: uid,
            participantToken: creds.participantToken,
            size: size
        )
    }

    func fetchProxyLyrics(forSongId songId: String) async -> LyricsList? {
        guard isActive, let creds = credentials, let uid = uidByMediaId[songId] else {
            sendDiag("lyrics_uid_miss", level: "warn", data: ["song_id": songId])
            return nil
        }
        let res = await service.fetchProxyLyrics(
            code: creds.code,
            uid: uid,
            participantToken: creds.participantToken
        )
        sendDiag(
            "lyrics_proxy_res",
            data: [
                "song_id": songId,
                "uid": uid,
                "found": res != nil ? "true" : "false",
                "tracks": "\(res?.structuredLyrics.count ?? 0)",
            ]
        )
        return res
    }

    func sendDiag(_ event: String, level: String = "info", data: [String: String] = [:]) {
        let code = credentials?.code
        let pid = credentials?.participantId
        Task {
            await service.sendClientDiag(
                event: event,
                level: level,
                roomCode: code,
                participantId: pid,
                data: data
            )
        }
    }

    /// Auto-heals transient Cloudflare Tunnel / HTTP stream drops on the guest (max 2 retries per track).
    func notifyStreamError(errorDescription: String = "unknown") async -> Bool {
        sendDiag(
            "stream_error",
            level: "error",
            data: [
                "err": errorDescription,
                "uid": room?.currentTrack?.uid ?? "",
                "pos_sec": String(format: "%.2f", playerService.state.position),
            ]
        )
        guard isActive, isConnected, shouldPlayLocally else {
            return false
        }
        guard let room, let cur = room.currentTrack, room.playback.isPlaying else {
            return false
        }
        if retryTrackUid != cur.uid {
            retryTrackUid = cur.uid
            retryCountForUid = 0
        }
        guard retryCountForUid < 3 else { return false }
        retryCountForUid += 1
        streamRetryTask?.cancel()
        let expectedUid = cur.uid
        let attemptNum = retryCountForUid
        let waitMs: Int = attemptNum == 1 ? 700 : (attemptNum == 2 ? 1200 : 1500)
        streamRetryTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(waitMs))
            guard let self, !Task.isCancelled, self.isActive, self.isConnected else { return }
            guard let latest = self.room, latest.currentTrack?.uid == expectedUid else { return }
            self.sendDiag(
                "stream_retry",
                level: "warn",
                data: [
                    "uid": expectedUid,
                    "attempt": "\(attemptNum)",
                    "fallback_fmt": attemptNum >= 3 ? "raw" : "jam_mp3",
                ]
            )
            self.lastAppliedTrackUid = nil
            await self.applyRemoteRoom(latest, action: "retry_stream", actorId: nil)
        }
        return true
    }

    // MARK: - PlayerService Local Action Interceptors

    /// Intercepts tapping a track in Library/Album/Queue while a Jam is active and connected.
    func handleLocalPlay(tracks: [DisplayableSong], startIndex: Int) async -> Bool {
        guard isActive, isConnected, !JamPlaybackOrigin.isApplyingRemoteState else { return false }
        guard tracks.indices.contains(startIndex) else { return true }
        let selected = tracks[startIndex]

        // Tapping a row inside Cassette's Up Next queue jumps directly to that index.
        if let room,
           startIndex < room.queue.count,
           room.queue[startIndex].songId == selected.id {
            guard canControlPlayback else {
                showPermissionDeniedToast()
                return true
            }
            Task { try? await service.sendJump(index: startIndex, autoPlay: true) }
            return true
        }

        guard canEditQueue else {
            showQueueDeniedToast()
            return true
        }

        let dtos = await makeTrackInputs(from: [selected])
        let roomWasEmpty = room?.queue.isEmpty ?? true
        if canControlPlayback {
            Task {
                try? await service.sendAddTracks(dtos, playNext: !roomWasEmpty)
                if !roomWasEmpty {
                    try? await service.sendNext()
                }
            }
        } else {
            Task { try? await service.sendAddTracks(dtos, playNext: false) }
            toastService.showConfirmation(
                String(localized: "Added to Jam queue"),
                coverArtId: selected.coverArtId
            )
        }
        return true
    }

    /// Event-driven JamBridge model:
    /// - Never broadcasts local OS audio interruptions/route disconnects as room-wide pauses.
    /// - When `shouldPlayLocally` is true, executes play/pause/seek immediately locally (0ms lag, single action)
    ///   while sending `positionMs` to peers, and skips our own echo in `applyRemoteRoom`.
    func handleLocalPause() async -> Bool {
        guard isActive, isConnected, !JamPlaybackOrigin.isApplyingRemoteState else { return false }
        let origin = PlaybackCommandOrigin.current
        if origin == .interruption || origin == .route {
            return false
        }
        guard canControlPlayback else {
            showPermissionDeniedToast()
            return true
        }
        scheduledPlayTask?.cancel()
        scheduledPlayTask = nil
        pendingSeekTask?.cancel()
        pendingSeekTask = nil
        seekCalibrateTask?.cancel()
        seekCalibrateTask = nil
        let posMs: Int? = shouldPlayLocally ? await playerService.livePlaybackPositionMs() : nil
        lastSyncAt = Date()
        Task { try? await service.sendPause(positionMs: posMs) }
        return !shouldPlayLocally
    }

    func handleLocalResume() async -> Bool {
        guard isActive, isConnected, !JamPlaybackOrigin.isApplyingRemoteState else { return false }
        if PlaybackCommandOrigin.current == .interruption {
            return false
        }
        guard canControlPlayback else {
            showPermissionDeniedToast()
            return true
        }
        scheduledPlayTask?.cancel()
        scheduledPlayTask = nil
        pendingSeekTask?.cancel()
        pendingSeekTask = nil
        seekCalibrateTask?.cancel()
        seekCalibrateTask = nil
        let posMs: Int? = shouldPlayLocally ? await playerService.livePlaybackPositionMs() : nil
        let estSrv: Int64? = hasCalibratedClock ? (Int64(Date().timeIntervalSince1970 * 1000) + clockOffsetMs) : nil
        lastSyncAt = Date()
        Task { try? await service.sendPlay(positionMs: posMs, clientServerTimeMs: estSrv) }
        return !shouldPlayLocally
    }

    func handleLocalSeek(to position: TimeInterval) async -> Bool {
        guard isActive, isConnected, !JamPlaybackOrigin.isApplyingRemoteState else { return false }
        guard canControlPlayback else {
            showPermissionDeniedToast()
            return true
        }
        scheduledPlayTask?.cancel()
        scheduledPlayTask = nil
        pendingSeekTask?.cancel()
        pendingSeekTask = nil
        seekCalibrateTask?.cancel()
        seekCalibrateTask = nil
        let posMs = max(0, Int((position * 1000.0).rounded()))
        let estSrv: Int64? = hasCalibratedClock ? (Int64(Date().timeIntervalSince1970 * 1000) + clockOffsetMs) : nil
        lastSyncAt = Date()
        Task { try? await service.sendSeek(positionMs: posMs, clientServerTimeMs: estSrv) }
        return !shouldPlayLocally
    }

    private func broadcastHostSpeakerAnchor(localPosMs: Int, reason: String) {
        guard isActive, isConnected, isHost else { return }
        let safePos = max(0, localPosMs)
        let estSrv: Int64? = hasCalibratedClock ? (Int64(Date().timeIntervalSince1970 * 1000) + clockOffsetMs) : nil
        lastSyncAt = Date()
        Task { try? await service.sendPlay(positionMs: safePos, clientServerTimeMs: estSrv) }
        sendDiag(
            "host_anchor_broadcast",
            data: [
                "reason": reason,
                "uid": room?.currentTrack?.uid ?? "",
                "pos_ms": "\(safePos)",
                "ntp_ms": "\(clockOffsetMs)",
            ]
        )
    }

    func handleLocalSkipToNext() async -> Bool {
        guard isActive, isConnected, !JamPlaybackOrigin.isApplyingRemoteState else { return false }
        guard canControlPlayback else {
            showPermissionDeniedToast()
            return true
        }
        Task { try? await service.sendNext() }
        return true
    }

    func handleLocalSkipToPrevious() async -> Bool {
        guard isActive, isConnected, !JamPlaybackOrigin.isApplyingRemoteState else { return false }
        guard canControlPlayback else {
            showPermissionDeniedToast()
            return true
        }
        Task { try? await service.sendPrevious() }
        return true
    }

    func handleLocalEndOfTrack() async -> Bool {
        guard isActive, isConnected, !JamPlaybackOrigin.isApplyingRemoteState else { return false }
        guard let current = room?.currentTrack else { return false }
        let posMs = Int((playerService.state.position * 1000.0).rounded())
        if current.durationMs >= 5000 && posMs < max(1500, current.durationMs - 4000) {
            Logger.jam.warning("Suppressed premature end-of-track at \(posMs)ms / \(current.durationMs)ms")
            _ = await notifyStreamError(errorDescription: "premature_eof_\(posMs)ms")
            return true
        }
        let uid = current.uid
        Task { try? await service.sendTrackEnded(uid: uid) }
        return true
    }

    func handleLocalAddToQueue(_ songs: [DisplayableSong], playNext: Bool) async -> Bool {
        guard isActive, isConnected, !JamPlaybackOrigin.isApplyingRemoteState else { return false }
        guard canEditQueue else {
            showQueueDeniedToast()
            return true
        }
        guard !songs.isEmpty else { return true }
        let dtos = await makeTrackInputs(from: songs)
        Task { try? await service.sendAddTracks(dtos, playNext: playNext) }
        let message = playNext
            ? String(localized: "\(songs.count) songs playing next")
            : String(localized: "\(songs.count) songs added to queue")
        toastService.showConfirmation(message, coverArtId: songs.first?.coverArtId)
        return true
    }

    func handleLocalRemoveFromQueue(at index: Int) async -> Bool {
        guard isActive, !JamPlaybackOrigin.isApplyingRemoteState else { return false }
        guard canEditQueue else {
            showQueueDeniedToast()
            return true
        }
        guard let room, index >= 0, index < room.queue.count else { return true }
        let uid = room.queue[index].uid
        Task { try? await service.sendRemoveTrack(uid: uid) }
        return true
    }

    func handleLocalMoveInQueue(fromIndex: Int, toIndex: Int) async -> Bool {
        guard isActive, !JamPlaybackOrigin.isApplyingRemoteState else { return false }
        guard canEditQueue else {
            showQueueDeniedToast()
            return true
        }
        guard let room, fromIndex >= 0, fromIndex < room.queue.count else { return true }
        let dest = fromIndex < toIndex ? max(0, toIndex - 1) : min(room.queue.count - 1, toIndex)
        Task { try? await service.sendMoveTrack(fromIndex: fromIndex, toIndex: dest) }
        return true
    }

    // MARK: - WebSocket Stream & Reconciliation

    private func openStream(credentials creds: JamSessionCredentialsDTO, applyInitialSnapshot: Bool) async {
        eventLoopTask?.cancel()
        driftWatchdogTask?.cancel()

        do {
            let stream = try await service.connectWebSocket(credentials: creds)
            isConnected = true
            isConnecting = false
            isReconnecting = false

            if !applyInitialSnapshot {
                suppressNextWelcomeApply = true
            }

            startDriftWatchdog()

            eventLoopTask = Task { [weak self] in
                for await event in stream {
                    guard let self, !Task.isCancelled else { break }
                    await self.handleEvent(event)
                }
            }
        } catch {
            isConnecting = false
            isConnected = false
            lastErrorMessage = Self.describe(error)
        }
    }

    private func handleEvent(_ event: JamEvent) async {
        switch event {
        case .connected(_, let snapshot):
            isConnected = true
            isConnecting = false
            isReconnecting = false
            room = snapshot
            if suppressNextWelcomeApply {
                suppressNextWelcomeApply = false
                lastAppliedStateVersion = max(lastAppliedStateVersion, snapshot.stateVersion)
                lastAppliedTrackUid = snapshot.currentTrack?.uid
            } else {
                await applyRemoteRoom(snapshot, action: "welcome", actorId: nil)
            }

        case .roomState(let snapshot, let action, let actorId):
            let prevHostId = room?.hostId
            room = snapshot
            if action == "host_transferred",
               snapshot.hostId == credentials?.participantId,
               prevHostId != snapshot.hostId {
                toastService.showConfirmation("Ahora eres el anfitrión del Jam")
            }
            await applyRemoteRoom(snapshot, action: action, actorId: actorId)

        case .participantJoined(let participant, let snapshot):
            room = snapshot
            if participant.id != credentials?.participantId {
                toastService.showConfirmation(String(localized: "\(participant.name) joined the Jam"))
            }

        case .reaction(let emoji, _, let fromName):
            lastReaction = LiveReaction(emoji: emoji, fromName: fromName)
            reactionClearTask?.cancel()
            reactionClearTask = Task { [weak self] in
                try? await Task.sleep(for: .seconds(3))
                guard !Task.isCancelled else { return }
                self?.lastReaction = nil
            }

        case .clockSynced(let offset):
            clockOffsetMs = offset
            let sampleCount = await service.clockSampleCount()
            if sampleCount >= 2 {
                hasCalibratedClock = true
            }

        case .kicked(let reason):
            isIntentionallyLeaving = true
            resetSessionState()
            lastErrorMessage = reason
            toastService.showConfirmation(String(localized: "You were removed from the Jam"))

        case .roomEnded(let endedBy):
            isIntentionallyLeaving = true
            resetSessionState()
            toastService.showConfirmation(String(localized: "Jam ended by \(endedBy)"))

        case .serverError(_, let message):
            lastErrorMessage = message

        case .disconnected:
            isConnected = false
            if !isIntentionallyLeaving, let creds = credentials {
                await attemptReconnect(from: creds)
            }
        }
    }

    private func attemptReconnect(from creds: JamSessionCredentialsDTO) async {
        guard !isReconnecting else { return }
        isReconnecting = true
        let delays: [UInt64] = [2, 4, 8, 12, 15]

        for delaySec in delays {
            guard !isIntentionallyLeaving, credentials?.code == creds.code else {
                isReconnecting = false
                return
            }
            try? await Task.sleep(for: .seconds(delaySec))
            guard !isIntentionallyLeaving else {
                isReconnecting = false
                return
            }
            do {
                let refreshed = try await service.joinRoom(
                    code: creds.code,
                    name: room?.participants.first(where: { $0.id == creds.participantId })?.name ?? "Guest",
                    participantToken: creds.participantToken
                )
                credentials = refreshed
                room = refreshed.room
                await openStream(credentials: refreshed, applyInitialSnapshot: true)
                return
            } catch JamBridgeError.notFound {
                resetSessionState()
                toastService.showConfirmation(String(localized: "Jam room expired"))
                return
            } catch {
                Logger.jam.warning("JamBridge reconnect retry failed: \(String(describing: error), privacy: .public)")
            }
        }

        isReconnecting = false
        lastErrorMessage = String(localized: "Lost connection to JamBridge server.")
    }

    private func applyRemoteRoom(_ snapshot: JamRoomSnapshotDTO, action: String?, actorId: String?) async {
        guard snapshot.stateVersion >= lastAppliedStateVersion || action == "welcome" || action == "join" else {
            return
        }
        lastAppliedStateVersion = snapshot.stateVersion

        // Cancel any previously scheduled start/seek/calibration and bump generation so superseded async loads abort.
        scheduledPlayTask?.cancel()
        scheduledPlayTask = nil
        pendingSeekTask?.cancel()
        pendingSeekTask = nil
        seekCalibrateTask?.cancel()
        seekCalibrateTask = nil
        applyGeneration += 1
        let gen = applyGeneration

        let shouldPlay = (snapshot.mode == .syncedListen) || (credentials?.participantId == snapshot.hostId)
        let ps = playerService.state

        await JamPlaybackOrigin.$isApplyingRemoteState.withValue(true) {
            if !shouldPlay {
                if ps.playbackState == .playing {
                    await playerService.pause()
                }
                return
            }

            guard !snapshot.queue.isEmpty,
                  snapshot.currentIndex >= 0,
                  snapshot.currentIndex < snapshot.queue.count else {
                if ps.playbackState == .playing {
                    await playerService.pause()
                }
                lastAppliedTrackUid = nil
                return
            }

            let targetTrack = snapshot.queue[snapshot.currentIndex]
            let targetSongs = snapshot.queue.map { $0.toDisplayableSong() }
            let anchor = snapshot.playback
            let trackChanged = (lastAppliedTrackUid != targetTrack.uid) || (ps.currentTrack?.id != targetTrack.songId)

            // Own-echo skip: we already executed play/pause/seek locally in 0ms without buffer flush!
            if !trackChanged,
               let actorId,
               actorId == credentials?.participantId,
               (action == "playback_play" || action == "playback_anchor_sync" || action == "playback_pause" || action == "playback_seek") {
                if ps.queue.map(\.id) != targetSongs.map(\.id) || ps.currentIndex != snapshot.currentIndex {
                    ps.queue = targetSongs
                    ps.currentIndex = snapshot.currentIndex
                }
                lastSyncAt = Date()
                return
            }

            if trackChanged {
                lastAppliedTrackUid = targetTrack.uid
                if action != "retry_stream" {
                    retryTrackUid = targetTrack.uid
                    retryCountForUid = 0
                }

                // Zero pre-probe delay: our own tracks play directly; peer tracks stream via JamBridge proxy immediately
                // (retrying jam_mp3 twice before falling back to `format=raw`).
                let isOwnTrack = (targetTrack.addedById == credentials?.participantId) || (songAccessibilityCache[targetTrack.songId] == true)
                currentTrackUsesProxy = !isOwnTrack
                let useRawFallback = (action == "retry_stream" && retryTrackUid == targetTrack.uid && retryCountForUid >= 3)
                let proxyFormat = useRawFallback ? "raw" : "jam_mp3"
                var overrideURL: URL?
                var overrideHeaders: [String: String] = [:]
                if !isOwnTrack, let creds = credentials,
                   let proxied = await service.proxyStreamRequest(
                       code: creds.code,
                       uid: targetTrack.uid,
                       participantToken: creds.participantToken,
                       format: proxyFormat
                   ) {
                    overrideURL = proxied.url
                    overrideHeaders = proxied.headers
                }
                guard gen == applyGeneration else { return }

                if anchor.isPlaying {
                    let amHost = (credentials?.participantId == snapshot.hostId)
                    let isFreshHostTrack = amHost && anchor.anchorPositionMs < 1500 && action != "welcome" && action != "join" && action != "retry_stream"
                    let expectedMs = await service.expectedPositionMs(for: anchor)
                    let maxStartMs = targetTrack.durationMs > 800 ? targetTrack.durationMs - 500 : 86_400_000
                    let leadMs = activeSeekLeadMs
                    let startMs = (!isFreshHostTrack && expectedMs > 400) ? min(maxStartMs, max(0, expectedMs + leadMs)) : 0
                    let initialSec = Double(startMs) / 1000.0
                    sendDiag(
                        "track_load",
                        data: [
                            "uid": targetTrack.uid,
                            "song_id": targetTrack.songId,
                            "title": targetTrack.title,
                            "source": isOwnTrack ? "local_lib" : (useRawFallback ? "raw_proxy_fallback" : "jam_mp3_proxy"),
                            "initial_sec": String(format: "%.2f", initialSec),
                            "expected_ms": "\(expectedMs)",
                            "lead_ms": "\(leadMs)",
                            "host_fresh": isFreshHostTrack ? "true" : "false",
                            "ntp_ms": "\(clockOffsetMs)",
                            "action": action ?? "none",
                        ]
                    )
                    do {
                        try await playerService.playJamTrack(
                            tracks: targetSongs,
                            startIndex: snapshot.currentIndex,
                            initialPositionSec: initialSec,
                            overrideStreamURL: overrideURL,
                            overrideHeaders: overrideHeaders
                        )
                        lastSyncAt = Date()
                        if snapshot.mode == .syncedListen {
                            scheduleDeferredSeekOncePlaying(
                                trackUid: targetTrack.uid,
                                durationMs: targetTrack.durationMs,
                                gen: gen,
                                isFreshHostTrack: isFreshHostTrack
                            )
                        }
                    } catch {
                        sendDiag(
                            "track_load_err",
                            level: "error",
                            data: ["uid": targetTrack.uid, "err": "\(error)"]
                        )
                        Logger.jam.error("JamBridge failed starting track \(targetTrack.songId, privacy: .public): \(error, privacy: .public)")
                    }
                } else {
                    let expectedSec = Double(anchor.anchorPositionMs) / 1000.0
                    ps.queue = targetSongs
                    ps.currentIndex = snapshot.currentIndex
                    ps.currentTrack = targetSongs[snapshot.currentIndex]
                    ps.position = expectedSec
                    if ps.playbackState == .playing {
                        await playerService.pause()
                    }
                    lastSyncAt = Date()
                }
            } else {
                // Same track: update queue metadata in place without interrupting audio
                if ps.queue.map(\.id) != targetSongs.map(\.id) || ps.currentIndex != snapshot.currentIndex {
                    ps.queue = targetSongs
                    ps.currentIndex = snapshot.currentIndex
                }

                let isPlaybackEvent = (
                    action == "playback_play" ||
                    action == "playback_anchor_sync" ||
                    action == "playback_pause" ||
                    action == "playback_seek" ||
                    action == "playback_prev" ||
                    action == "welcome" ||
                    action == "join"
                )
                guard isPlaybackEvent else { return }

                let expectedMs = await service.expectedPositionMs(for: anchor)

                if anchor.isPlaying {
                    let wasColdStart = (ps.playbackState != .playing && ps.playbackState != .loading)
                    if wasColdStart {
                        let isOwnTrack = (targetTrack.addedById == credentials?.participantId) || (songAccessibilityCache[targetTrack.songId] == true)
                        currentTrackUsesProxy = !isOwnTrack
                        var overrideURL: URL?
                        var overrideHeaders: [String: String] = [:]
                        if !isOwnTrack, let creds = credentials,
                           let proxied = await service.proxyStreamRequest(
                               code: creds.code,
                               uid: targetTrack.uid,
                               participantToken: creds.participantToken
                           ) {
                            overrideURL = proxied.url
                            overrideHeaders = proxied.headers
                        }
                        let maxStartMs = targetTrack.durationMs > 800 ? targetTrack.durationMs - 500 : 86_400_000
                        let startSec = expectedMs > 400 ? (Double(min(maxStartMs, max(0, expectedMs + activeSeekLeadMs))) / 1000.0) : 0
                        do {
                            try await playerService.ensureJamPlayback(
                                tracks: targetSongs,
                                startIndex: snapshot.currentIndex,
                                initialPositionSec: startSec,
                                overrideStreamURL: overrideURL,
                                overrideHeaders: overrideHeaders
                            )
                        } catch {
                            Logger.jam.error("JamBridge ensureJamPlayback failed: \(error, privacy: .public)")
                        }
                    }
                    let localMs = await playerService.livePlaybackPositionMs()
                    guard gen == applyGeneration else { return }
                    // If stream is still buffering initial audio, re-arm post-open catchup instead of dropping sync!
                    if wasColdStart || ps.playbackState == .loading || localMs < 180 {
                        if snapshot.mode == .syncedListen {
                            scheduleDeferredSeekOncePlaying(
                                trackUid: targetTrack.uid,
                                durationMs: targetTrack.durationMs,
                                gen: gen,
                                isFreshHostTrack: false
                            )
                        }
                        return
                    }
                    let freshExpectedMs = await service.expectedPositionMs(for: anchor)
                    if action == "playback_seek" || action == "playback_prev" || abs(localMs - freshExpectedMs) >= 150 {
                        await syncedSeek(
                            anchor: anchor,
                            trackUid: targetTrack.uid,
                            durationMs: targetTrack.durationMs,
                            gen: gen,
                            allowFineTune: true
                        )
                    }
                    lastSyncAt = Date()
                } else {
                    // Never seek AudioStreaming while paused (flushes queue and silences next resume).
                    // Just pause cleanly and display the exact anchor position until resume.
                    if ps.playbackState == .playing {
                        await playerService.pause()
                    }
                    ps.position = Double(anchor.anchorPositionMs) / 1000.0
                    lastSyncAt = Date()
                }
            }
        }
    }

    /// Closed-loop seek that accounts for end-to-end HTTP Range + AudioStreaming buffer refill latency (`seekLeadMs`)
    /// and measures actual post-seek residual error 1.45s later to self-calibrate within <100ms.
    private func syncedSeek(
        anchor: JamPlaybackAnchorDTO,
        trackUid: String,
        durationMs: Int,
        gen: Int,
        allowFineTune: Bool
    ) async {
        seekCalibrateTask?.cancel()
        seekCalibrateTask = nil

        let expectedNow = await service.expectedPositionMs(for: anchor)
        let maxMs = durationMs > 800 ? durationMs - 500 : 86_400_000
        let targetMs = min(maxMs, max(0, expectedNow + activeSeekLeadMs))
        await playerService.seek(to: Double(targetMs) / 1000.0)
        lastSyncAt = Date()

        seekCalibrateTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(1150))
            guard let self, !Task.isCancelled, self.applyGeneration == gen else { return }
            guard self.isActive, self.shouldPlayLocally,
                  let r = self.room,
                  let curTrack = r.currentTrack,
                  r.playback.isPlaying,
                  curTrack.uid == trackUid,
                  self.lastAppliedTrackUid == trackUid else { return }
            let ps = self.playerService.state
            guard ps.playbackState == .playing, ps.currentTrack?.id == curTrack.songId else { return }

            let nowLocal = await self.playerService.livePlaybackPositionMs()
            guard !Task.isCancelled, self.applyGeneration == gen else { return }
            guard nowLocal >= 250, abs(nowLocal - targetMs) >= 60 else { return }
            let nowExp = await self.service.expectedPositionMs(for: r.playback)
            let residual = nowExp - nowLocal
            if abs(residual) < 1800 {
                let adj = Int((Double(residual) * 0.65).rounded())
                self.updateActiveSeekLead(self.activeSeekLeadMs + adj)
            }
            let dur = curTrack.durationMs > 0 ? curTrack.durationMs : durationMs
            let nearEnd = dur > 0 && nowExp >= dur - 2200
            let willFineTune = allowFineTune && !nearEnd && abs(residual) >= 130
            self.sendDiag(
                "seek_calibrated",
                data: [
                    "uid": trackUid,
                    "local_ms": "\(nowLocal)",
                    "expected_ms": "\(nowExp)",
                    "residual_ms": "\(residual)",
                    "lead_ms": "\(self.activeSeekLeadMs)",
                    "proxy": self.currentTrackUsesProxy ? "true" : "false",
                    "fine_tune": willFineTune ? "true" : "false",
                ]
            )
            if willFineTune {
                await JamPlaybackOrigin.$isApplyingRemoteState.withValue(true) {
                    await self.syncedSeek(
                        anchor: r.playback,
                        trackUid: trackUid,
                        durationMs: dur,
                        gen: gen,
                        allowFineTune: false
                    )
                }
            }
        }
    }

    /// Waits until `AudioStreaming` genuinely begins advancing CoreAudio output (`localMs >= prevLocalMs + 60`).
    /// If this device is the Host starting a fresh track, broadcasts its real hardware speaker anchor;
    /// otherwise performs a closed-loop catch-up seek whenever initial buffering lagged by >= 130ms.
    private func scheduleDeferredSeekOncePlaying(
        trackUid: String,
        durationMs: Int,
        gen: Int,
        isFreshHostTrack: Bool
    ) {
        pendingSeekTask?.cancel()
        pendingSeekTask = Task { [weak self] in
            var prevLocalMs: Int = -1
            for _ in 0..<45 {
                try? await Task.sleep(for: .milliseconds(280))
                guard let self, !Task.isCancelled, self.applyGeneration == gen else { return }
                guard let curRoom = self.room,
                      curRoom.currentTrack?.uid == trackUid,
                      curRoom.playback.isPlaying else { return }
                let ps = self.playerService.state
                let localMs = await self.playerService.livePlaybackPositionMs()
                guard !Task.isCancelled, self.applyGeneration == gen else { return }
                let isAdvancing = prevLocalMs >= 0 && (localMs >= prevLocalMs + 60)
                if ps.playbackState == .playing && localMs >= 120 {
                    if !isAdvancing {
                        prevLocalMs = localMs
                        continue
                    }
                    self.pendingSeekTask = nil
                    if isFreshHostTrack && self.isHost {
                        self.broadcastHostSpeakerAnchor(localPosMs: localMs, reason: "track_start")
                        return
                    }
                    let targetMs = await self.service.expectedPositionMs(for: curRoom.playback)
                    if durationMs > 0 && targetMs >= durationMs - 2000 {
                        return
                    }
                    let diffMs = targetMs - localMs
                    let didSeek = abs(diffMs) >= 130
                    self.sendDiag(
                        "post_open_catchup",
                        data: [
                            "uid": trackUid,
                            "local_ms": "\(localMs)",
                            "expected_ms": "\(targetMs)",
                            "diff_ms": "\(diffMs)",
                            "lead_ms": "\(self.activeSeekLeadMs)",
                            "did_seek": didSeek ? "true" : "false",
                        ]
                    )
                    if didSeek {
                        await JamPlaybackOrigin.$isApplyingRemoteState.withValue(true) {
                            await self.syncedSeek(
                                anchor: curRoom.playback,
                                trackUid: trackUid,
                                durationMs: durationMs,
                                gen: gen,
                                allowFineTune: true
                            )
                        }
                    } else {
                        self.lastSyncAt = Date()
                    }
                    return
                } else {
                    prevLocalMs = -1
                }
            }
            self?.pendingSeekTask = nil
        }
    }

    private func startDriftWatchdog() {
        driftWatchdogTask?.cancel()
        driftWatchdogTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(3500))
                guard let self, !Task.isCancelled else { break }
                await self.checkAndCorrectDriftIfNeeded()
            }
        }
    }

    private func checkAndCorrectDriftIfNeeded() async {
        guard isConnected,
              hasCalibratedClock,
              shouldPlayLocally,
              let room,
              let curTrack = room.currentTrack,
              lastAppliedTrackUid == curTrack.uid,
              playerService.state.currentTrack?.id == curTrack.songId,
              room.mode == .syncedListen,
              room.playback.isPlaying,
              playerService.state.playbackState == .playing,
              scheduledPlayTask == nil,
              pendingSeekTask == nil,
              seekCalibrateTask == nil,
              Date().timeIntervalSince(lastSyncAt) >= 5.0 else {
            return
        }

        let localMs = await playerService.livePlaybackPositionMs()
        guard isActive,
              self.room?.currentTrack?.uid == curTrack.uid,
              lastAppliedTrackUid == curTrack.uid,
              playerService.state.currentTrack?.id == curTrack.songId,
              playerService.state.playbackState == .playing,
              localMs >= 1000 else {
            return
        }
        let expectedMs = await service.expectedPositionMs(for: room.playback)
        let durMs = curTrack.durationMs
        if durMs > 0 && expectedMs >= durMs - 2500 {
            return
        }
        let diffMs = expectedMs - localMs

        driftTickCounter += 1
        if driftTickCounter % 4 == 0 {
            sendDiag(
                "sync_heartbeat",
                data: [
                    "uid": curTrack.uid,
                    "role": isHost ? "host" : "guest",
                    "local_ms": "\(localMs)",
                    "expected_ms": "\(expectedMs)",
                    "diff_ms": "\(diffMs)",
                    "lead_ms": "\(activeSeekLeadMs)",
                    "ntp_ms": "\(clockOffsetMs)",
                ]
            )
        }

        // Host is the authoritative real-world speaker clock: if Host drifted >=120ms,
        // re-anchor the room to Host's exact live CoreAudio output (0ms stutter on Host!).
        if isHost {
            if abs(diffMs) >= 120 {
                broadcastHostSpeakerAnchor(localPosMs: localMs, reason: "host_drift_reanchor")
            }
            return
        }

        if JamClockMath.shouldCorrectDrift(localPosMs: localMs, expectedPosMs: expectedMs, thresholdMs: 140) {
            Logger.jam.debug("JamBridge drift alignment: local=\(localMs)ms expected=\(expectedMs)ms")
            sendDiag(
                "drift_correction",
                data: [
                    "uid": curTrack.uid,
                    "local_ms": "\(localMs)",
                    "expected_ms": "\(expectedMs)",
                    "diff_ms": "\(diffMs)",
                    "lead_ms": "\(activeSeekLeadMs)",
                ]
            )
            let gen = applyGeneration
            await JamPlaybackOrigin.$isApplyingRemoteState.withValue(true) {
                await syncedSeek(
                    anchor: room.playback,
                    trackUid: curTrack.uid,
                    durationMs: durMs,
                    gen: gen,
                    allowFineTune: abs(diffMs) >= 280
                )
            }
            lastSyncAt = Date()
        }
    }

    private func resetSessionState() {
        eventLoopTask?.cancel()
        eventLoopTask = nil
        driftWatchdogTask?.cancel()
        driftWatchdogTask = nil
        scheduledPlayTask?.cancel()
        scheduledPlayTask = nil
        pendingSeekTask?.cancel()
        pendingSeekTask = nil
        seekCalibrateTask?.cancel()
        seekCalibrateTask = nil
        streamRetryTask?.cancel()
        streamRetryTask = nil
        reactionClearTask?.cancel()
        reactionClearTask = nil
        applyGeneration += 1
        Task { await service.disconnect() }
        room = nil
        credentials = nil
        isConnecting = false
        isConnected = false
        isReconnecting = false
        suppressNextWelcomeApply = false
        hasCalibratedClock = false
        lastReaction = nil
        lastAppliedStateVersion = 0
        lastAppliedTrackUid = nil
        songAccessibilityCache.removeAll()
    }

    private func showPermissionDeniedToast() {
        toastService.showConfirmation(String(localized: "Only the host can control playback in this Jam"))
    }

    private func showQueueDeniedToast() {
        toastService.showConfirmation(String(localized: "Only the host can edit the queue in this Jam"))
    }

    private static func describe(_ error: Error) -> String {
        guard let jamErr = error as? JamBridgeError else {
            return error.localizedDescription
        }
        switch jamErr {
        case .notConfigured:
            return String(localized: "Configure your JamBridge server in Settings first.")
        case .invalidURL:
            return String(localized: "That does not look like a valid address.")
        case .unauthorized:
            return String(localized: "JamBridge API key rejected")
        case .forbidden(let detail):
            return detail.isEmpty ? String(localized: "Only the host can control playback in this Jam") : detail
        case .notFound:
            return String(localized: "Jam room not found or expired.")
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
