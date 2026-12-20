// Cassette — Music client for Subsonic/OpenSubsonic servers
// Copyright (C) 2026 Mathieu Dubart
// Licensed under the Mozilla Public License 2.0.
// See LICENSE file in the project root for full license information.

import Foundation
import Observation
import OSLog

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

    private(set) var isConfigured: Bool = false
    private(set) var room: JamRoomSnapshotDTO?
    private(set) var credentials: JamSessionCredentialsDTO?
    private(set) var isConnecting: Bool = false
    private(set) var isConnected: Bool = false
    private(set) var isReconnecting: Bool = false
    private(set) var clockOffsetMs: Int64 = 0
    private(set) var lastReaction: LiveReaction?
    var lastErrorMessage: String?

    /// Populated when the user opens a `cassette://jam/XXXXXX` or `jambridge://join/XXXXXX` deep link.
    var pendingInviteCode: String?
    var isSheetPresented: Bool = false

    private var eventLoopTask: Task<Void, Never>?
    private var driftWatchdogTask: Task<Void, Never>?
    private var pendingSeekTask: Task<Void, Never>?
    private var reactionClearTask: Task<Void, Never>?
    private var isIntentionallyLeaving: Bool = false
    private var suppressNextWelcomeApply: Bool = false
    private var hasCalibratedClock: Bool = false
    private var lastAppliedStateVersion: Int = 0
    private var lastAppliedTrackUid: String?
    private var lastRemoteSeekAt: Date = .distantPast
    private var lastTrackStartAt: Date = .distantPast

    init(
        service: JamBridgeService,
        playerService: any PlayerServiceProtocol,
        toastService: ToastService
    ) {
        self.service = service
        self.playerService = playerService
        self.toastService = toastService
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
        let initialTracks = ps.queue.map(JamTrackInputDTO.init(from:))
        let initialIndex = initialTracks.isEmpty ? 0 : min(max(0, ps.currentIndex), initialTracks.count - 1)
        let initialPositionMs = initialTracks.isEmpty ? 0 : max(0, Int((ps.position * 1000.0).rounded()))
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
            lastAppliedStateVersion = creds.room.stateVersion
            lastAppliedTrackUid = creds.room.currentTrack?.uid
            suppressNextWelcomeApply = true
            hasCalibratedClock = false
            await openStream(credentials: creds, applyInitialSnapshot: false)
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
            lastAppliedStateVersion = 0
            lastAppliedTrackUid = nil
            suppressNextWelcomeApply = false
            hasCalibratedClock = false
            await openStream(credentials: creds, applyInitialSnapshot: true)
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
        let posMs = shouldPlayLocally ? max(0, Int((playerService.state.position * 1000.0).rounded())) : nil
        do {
            if room.playback.isPlaying {
                try await service.sendPause(positionMs: posMs)
            } else {
                try await service.sendPlay(positionMs: posMs)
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
        do {
            try await service.sendAddTracks(songs.map(JamTrackInputDTO.init(from:)), playNext: playNext)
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

    // MARK: - PlayerService Local Action Interceptors

    /// Intercepts tapping a track in Library/Album/Queue while a Jam is active.
    func handleLocalPlay(tracks: [DisplayableSong], startIndex: Int) async -> Bool {
        guard isActive, !JamPlaybackOrigin.isApplyingRemoteState else { return false }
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

        let dto = JamTrackInputDTO(from: selected)
        let roomWasEmpty = room?.queue.isEmpty ?? true
        if canControlPlayback {
            Task {
                try? await service.sendAddTracks([dto], playNext: !roomWasEmpty)
                if !roomWasEmpty {
                    try? await service.sendNext()
                }
            }
        } else {
            Task { try? await service.sendAddTracks([dto], playNext: false) }
            toastService.showConfirmation(
                String(localized: "Added to Jam queue"),
                coverArtId: selected.coverArtId
            )
        }
        return true
    }

    /// Called by `PlayerService` when the user invokes pause locally (not from a remote Jam update).
    /// Returns `true` if JamBridge handled/blocked the command and `PlayerService` should skip local execution.
    func handleLocalPause() async -> Bool {
        guard isActive, !JamPlaybackOrigin.isApplyingRemoteState else { return false }
        guard canControlPlayback else {
            showPermissionDeniedToast()
            return true
        }
        let posMs = shouldPlayLocally ? max(0, Int((playerService.state.position * 1000.0).rounded())) : nil
        Task { try? await service.sendPause(positionMs: posMs) }
        return !shouldPlayLocally
    }

    func handleLocalResume() async -> Bool {
        guard isActive, !JamPlaybackOrigin.isApplyingRemoteState else { return false }
        guard canControlPlayback else {
            showPermissionDeniedToast()
            return true
        }
        let posMs = shouldPlayLocally ? max(0, Int((playerService.state.position * 1000.0).rounded())) : nil
        Task { try? await service.sendPlay(positionMs: posMs) }
        return !shouldPlayLocally
    }

    func handleLocalSeek(to position: TimeInterval) async -> Bool {
        guard isActive, !JamPlaybackOrigin.isApplyingRemoteState else { return false }
        guard canControlPlayback else {
            showPermissionDeniedToast()
            return true
        }
        let posMs = max(0, Int((position * 1000.0).rounded()))
        Task { try? await service.sendSeek(positionMs: posMs) }
        return !shouldPlayLocally
    }

    func handleLocalSkipToNext() async -> Bool {
        guard isActive, !JamPlaybackOrigin.isApplyingRemoteState else { return false }
        guard canControlPlayback else {
            showPermissionDeniedToast()
            return true
        }
        Task { try? await service.sendNext() }
        return true
    }

    func handleLocalSkipToPrevious() async -> Bool {
        guard isActive, !JamPlaybackOrigin.isApplyingRemoteState else { return false }
        guard canControlPlayback else {
            showPermissionDeniedToast()
            return true
        }
        Task { try? await service.sendPrevious() }
        return true
    }

    func handleLocalEndOfTrack() async -> Bool {
        guard isActive, !JamPlaybackOrigin.isApplyingRemoteState else { return false }
        guard let uid = room?.currentTrack?.uid else { return false }
        Task { try? await service.sendTrackEnded(uid: uid) }
        return true
    }

    func handleLocalAddToQueue(_ songs: [DisplayableSong], playNext: Bool) async -> Bool {
        guard isActive, !JamPlaybackOrigin.isApplyingRemoteState else { return false }
        guard canEditQueue else {
            showQueueDeniedToast()
            return true
        }
        guard !songs.isEmpty else { return true }
        let dtos = songs.map(JamTrackInputDTO.init(from:))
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

            if applyInitialSnapshot {
                await applyRemoteRoom(creds.room, action: "join", actorId: nil)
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
            room = snapshot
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
            hasCalibratedClock = true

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

        let shouldPlay = (snapshot.mode == .syncedListen) || (credentials?.participantId == snapshot.hostId)
        let ps = playerService.state

        // Do not seek-fight our own local play/pause/seek echo that just bounced back from the server.
        let isOwnLocalControlEcho = (actorId != nil && actorId == credentials?.participantId)
            && shouldPlay
            && (action == "playback_play" || action == "playback_pause" || action == "playback_seek")
        if isOwnLocalControlEcho {
            return
        }

        await JamPlaybackOrigin.$isApplyingRemoteState.withValue(true) {
            if !shouldPlay {
                // Guest in remote_speaker mode: keep local speaker quiet while UI tracks remote playback.
                pendingSeekTask?.cancel()
                pendingSeekTask = nil
                if ps.playbackState == .playing {
                    await playerService.pause()
                }
                return
            }

            guard !snapshot.queue.isEmpty,
                  snapshot.currentIndex >= 0,
                  snapshot.currentIndex < snapshot.queue.count else {
                pendingSeekTask?.cancel()
                pendingSeekTask = nil
                if ps.playbackState == .playing {
                    await playerService.pause()
                }
                lastAppliedTrackUid = nil
                return
            }

            let targetTrack = snapshot.queue[snapshot.currentIndex]
            let targetSongs = snapshot.queue.map { $0.toDisplayableSong() }
            let expectedMs = await service.expectedPositionMs(for: snapshot.playback)
            let expectedSec = Double(expectedMs) / 1000.0

            let trackChanged = (lastAppliedTrackUid != targetTrack.uid) || (ps.currentTrack?.id != targetTrack.songId)

            if trackChanged {
                lastAppliedTrackUid = targetTrack.uid
                lastTrackStartAt = Date()
                pendingSeekTask?.cancel()
                pendingSeekTask = nil

                if snapshot.playback.isPlaying {
                    do {
                        try await playerService.play(tracks: targetSongs, startIndex: snapshot.currentIndex)
                        if expectedSec > 1.2 {
                            scheduleDeferredSeekOncePlaying(expectedAnchor: snapshot.playback, trackUid: targetTrack.uid)
                        }
                    } catch {
                        Logger.jam.error("JamBridge failed starting track \(targetTrack.songId, privacy: .public): \(error, privacy: .public)")
                    }
                } else {
                    // Track changed while paused: update queue state without triggering an audio burst.
                    ps.queue = targetSongs
                    ps.currentIndex = snapshot.currentIndex
                    ps.currentTrack = targetSongs[snapshot.currentIndex]
                    ps.position = expectedSec
                    if ps.playbackState == .playing {
                        await playerService.pause()
                    }
                }
            } else {
                // Same track: update queue silently if tracks were added/removed/reordered
                if ps.queue.map(\.id) != targetSongs.map(\.id) || ps.currentIndex != snapshot.currentIndex {
                    ps.queue = targetSongs
                    ps.currentIndex = snapshot.currentIndex
                }

                // Sync play/pause state (using ensureJamPlayback so a cold/stopped AudioStreaming engine actually starts!)
                if snapshot.playback.isPlaying {
                    if ps.playbackState != .playing && ps.playbackState != .loading {
                        lastTrackStartAt = Date()
                        do {
                            try await playerService.ensureJamPlayback(tracks: targetSongs, startIndex: snapshot.currentIndex)
                            let localMs = Int((ps.position * 1000.0).rounded())
                            if abs(localMs - expectedMs) >= 1200 {
                                scheduleDeferredSeekOncePlaying(expectedAnchor: snapshot.playback, trackUid: targetTrack.uid)
                            }
                        } catch {
                            Logger.jam.error("JamBridge ensureJamPlayback failed: \(error, privacy: .public)")
                        }
                    }
                } else if ps.playbackState == .playing {
                    pendingSeekTask?.cancel()
                    pendingSeekTask = nil
                    await playerService.pause()
                }

                // Explicit seek from another participant: snap immediately if engine is already playing/paused
                if action == "playback_seek" {
                    pendingSeekTask?.cancel()
                    pendingSeekTask = nil
                    await playerService.seek(to: expectedSec)
                    lastRemoteSeekAt = Date()
                } else if hasCalibratedClock,
                          snapshot.playback.isPlaying,
                          ps.playbackState == .playing,
                          ps.position > 1.0,
                          Date().timeIntervalSince(lastTrackStartAt) >= 3.0 {
                    let localMs = Int((ps.position * 1000.0).rounded())
                    if JamClockMath.shouldCorrectDrift(localPosMs: localMs, expectedPosMs: expectedMs, thresholdMs: 1200) {
                        await playerService.seek(to: expectedSec)
                        lastRemoteSeekAt = Date()
                    }
                }
            }
        }
    }

    /// Waits until `AudioStreaming` has buffered and begun producing frames before issuing a single
    /// corrective seek (calling `seek()` immediately after `play()` flushes the nascent buffer and stalls audio).
    private func scheduleDeferredSeekOncePlaying(expectedAnchor: JamPlaybackAnchorDTO, trackUid: String) {
        pendingSeekTask?.cancel()
        pendingSeekTask = Task { [weak self] in
            for _ in 0..<20 {
                try? await Task.sleep(for: .milliseconds(250))
                guard let self, !Task.isCancelled else { return }
                guard self.room?.currentTrack?.uid == trackUid,
                      self.room?.playback.isPlaying == true else { return }
                let ps = self.playerService.state
                if ps.playbackState == .playing && ps.position > 0.15 {
                    let targetMs = await self.service.expectedPositionMs(for: expectedAnchor)
                    let localMs = Int((ps.position * 1000.0).rounded())
                    if abs(localMs - targetMs) >= 1000 {
                        await JamPlaybackOrigin.$isApplyingRemoteState.withValue(true) {
                            await self.playerService.seek(to: Double(targetMs) / 1000.0)
                        }
                        self.lastRemoteSeekAt = Date()
                    }
                    return
                }
            }
        }
    }

    private func startDriftWatchdog() {
        driftWatchdogTask?.cancel()
        driftWatchdogTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(4))
                guard let self, !Task.isCancelled else { break }
                await self.checkAndCorrectDriftIfNeeded()
            }
        }
    }

    private func checkAndCorrectDriftIfNeeded() async {
        // Only drift-correct when NTP clock is calibrated, we are in multi-device synced_listen,
        // AudioStreaming is genuinely advancing (>1.5s), and we haven't recently started/seeked.
        guard isConnected,
              hasCalibratedClock,
              shouldPlayLocally,
              let room,
              room.mode == .syncedListen,
              room.onlineCount >= 2,
              room.playback.isPlaying,
              playerService.state.playbackState == .playing,
              playerService.state.position > 1.5,
              Date().timeIntervalSince(lastTrackStartAt) >= 5.0,
              Date().timeIntervalSince(lastRemoteSeekAt) >= 8.0 else {
            return
        }
        let expectedMs = await service.expectedPositionMs(for: room.playback)
        let localMs = Int((playerService.state.position * 1000.0).rounded())
        let durMs = room.currentTrack?.durationMs ?? 0
        if durMs > 0 && expectedMs >= durMs - 1500 {
            return
        }
        if JamClockMath.shouldCorrectDrift(localPosMs: localMs, expectedPosMs: expectedMs, thresholdMs: 1200) {
            Logger.jam.debug("JamBridge drift correction: local=\(localMs)ms expected=\(expectedMs)ms")
            await JamPlaybackOrigin.$isApplyingRemoteState.withValue(true) {
                await playerService.seek(to: Double(expectedMs) / 1000.0)
            }
            lastRemoteSeekAt = Date()
        }
    }

    private func resetSessionState() {
        eventLoopTask?.cancel()
        eventLoopTask = nil
        driftWatchdogTask?.cancel()
        driftWatchdogTask = nil
        pendingSeekTask?.cancel()
        pendingSeekTask = nil
        reactionClearTask?.cancel()
        reactionClearTask = nil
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
