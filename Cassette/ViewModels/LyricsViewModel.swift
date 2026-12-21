// Cassette — Music client for Subsonic/OpenSubsonic servers
// Copyright (C) 2026 Mathieu Dubart
// Licensed under the Mozilla Public License 2.0.
// See LICENSE file in the project root for full license information.

import Foundation
import NaturalLanguage
import OSLog
import SwiftUI
import SwiftSonic

@Observable
@MainActor
final class LyricsViewModel {
    private let lyricsService: LyricsService
    private let lyricBridgeService: LyricBridgeService?
    private let playerService: any PlayerServiceProtocol
    private let playerState: PlayerState
    /// Readable so the view can tell one song's view model from the next: a new instance arrives
    /// without the view appearing again, and that difference is what has to be noticed.
    let songId: String
    private let serverId: UUID
    private let songArtist: String?
    private let songTitle: String?
    private let songAlbum: String?
    private let songDurationSec: Int?

    private(set) var state: State = .loading
    private(set) var currentLineIndex: Int?
    private(set) var availableLanguages: [String] = []
    var selectedLanguage: String?
    var autoScrollEnabled: Bool = true
    private(set) var isUserScrolling: Bool = false

    // MARK: - Translation & Romanization state

    private static let translationEnabledKey = "cassette.lyrics.translationEnabled"
    private static let romanizationEnabledKey = "cassette.lyrics.romanizationEnabled"

    private(set) var isTranslationEnabled: Bool
    private(set) var isRomanizationEnabled: Bool
    private(set) var translationState: TranslationState = .idle
    private(set) var availableRomanizedLines: [String]?
    private(set) var detectedSourceLanguageCode: String?
    private(set) var translationRequestId: UUID?
    private(set) var isLyricBridgeConfigured: Bool = false
    private(set) var isUsingLyricBridge: Bool = false
    let targetLanguageIdentifier: String

    /// The pending translation preparation task (LyricBridge / server match / SwiftData cache / detection).
    /// Exposed so tests can await completion deterministically without sleeping.
    private(set) var translationPrepTask: Task<Void, Never>?

    private var lyricsList: LyricsList?
    private var trackingTimer: Timer?
    /// The pending auto-scroll resume. Exposed so a caller can await the reset rather than
    /// wait out `resumeDelay` and hope the continuation has been scheduled.
    private(set) var resumeTask: Task<Void, Never>?

    /// How long after the user stops scrolling before auto-scroll resumes. Injected so tests
    /// exercise the behaviour without spending the real delay.
    private let resumeDelay: Duration
    private var isShown = false
    private var loadedFromLyricBridgeFallback = false

    nonisolated enum State: Equatable {
        case loading
        case loaded(StructuredLyrics)
        case empty
        case unsupported
        case error(String)
    }

    nonisolated enum TranslationState: Equatable, Sendable {
        case idle
        case translating
        case translated([String])
        case sameLanguage
        case unavailable(String)
    }

    init(
        songId: String,
        serverId: UUID,
        lyricsService: LyricsService,
        playerService: any PlayerServiceProtocol,
        playerState: PlayerState,
        resumeDelay: Duration = .seconds(3),
        targetLanguageIdentifier: String = Locale.current.language.languageCode?.identifier ?? "en",
        translationEnabled: Bool? = nil,
        romanizationEnabled: Bool? = nil,
        songArtist: String? = nil,
        songTitle: String? = nil,
        songAlbum: String? = nil,
        songDurationSec: Int? = nil,
        lyricBridgeService: LyricBridgeService? = nil
    ) {
        self.songId = songId
        self.serverId = serverId
        self.lyricsService = lyricsService
        self.lyricBridgeService = lyricBridgeService
        self.playerService = playerService
        self.playerState = playerState
        self.resumeDelay = resumeDelay
        self.targetLanguageIdentifier = targetLanguageIdentifier
        self.songArtist = songArtist
        self.songTitle = songTitle
        self.songAlbum = songAlbum
        self.songDurationSec = songDurationSec
        self.isTranslationEnabled = translationEnabled
            ?? UserDefaults.standard.bool(forKey: Self.translationEnabledKey)
        if let romanizationEnabled {
            self.isRomanizationEnabled = romanizationEnabled
        } else if UserDefaults.standard.object(forKey: Self.romanizationEnabledKey) != nil {
            self.isRomanizationEnabled = UserDefaults.standard.bool(forKey: Self.romanizationEnabledKey)
        } else {
            self.isRomanizationEnabled = true
        }
    }

    // MARK: - Load

    func load() async {
        state = .loading
        loadedFromLyricBridgeFallback = false
        isUsingLyricBridge = false
        availableRomanizedLines = nil
        isLyricBridgeConfigured = await lyricBridgeService?.isConfigured() ?? false

        do {
            let list = try await lyricsService.fetchLyrics(forSongId: songId, serverId: serverId)
            lyricsList = list
            if list.structuredLyrics.isEmpty, await tryLoadLyricsFromLyricBridgeFallback() {
                return
            }
            applyCurrentLanguage()
        } catch LyricsError.notSupportedByServer {
            if await tryLoadLyricsFromLyricBridgeFallback() { return }
            state = .unsupported
        } catch LyricsError.notFound {
            if await tryLoadLyricsFromLyricBridgeFallback() { return }
            state = .empty
        } catch let error as LyricsError {
            if await tryLoadLyricsFromLyricBridgeFallback() { return }
            state = .error(networkErrorMessage(from: error))
        } catch {
            if await tryLoadLyricsFromLyricBridgeFallback() { return }
            state = .error(error.localizedDescription)
        }
    }

    // MARK: - Line tracking

    func update(elapsedMs: Int) {
        guard case .loaded(let structured) = state, structured.synced else {
            currentLineIndex = nil
            return
        }
        let adjustedMs = elapsedMs - structured.offset
        var newIndex: Int? = nil
        for (index, line) in structured.line.enumerated() {
            guard let start = line.start else { continue }
            if start <= adjustedMs {
                newIndex = index
            } else {
                break
            }
        }
        if newIndex != currentLineIndex {
            currentLineIndex = newIndex
        }
    }

    // MARK: - Seek

    func userTapped(lineIndex: Int) {
        guard case .loaded(let structured) = state, structured.synced else { return }
        guard lineIndex < structured.line.count else { return }
        guard let startMs = structured.line[lineIndex].start else { return }
        // Cancel any lingering manual-scroll pause and snap immediately to the tapped line
        // so the lyrics never lag behind or look desynced (including while paused).
        resumeTask?.cancel()
        resumeTask = nil
        isUserScrolling = false
        currentLineIndex = lineIndex

        let targetSeconds = TimeInterval(startMs + structured.offset) / 1000.0
        Task { [weak self] in
            await self?.playerService.seek(to: targetSeconds)
        }
    }

    // MARK: - Auto-scroll

    func userStartedScrolling() {
        isUserScrolling = true
        resumeTask?.cancel()
        resumeTask = Task { [weak self, resumeDelay] in
            try? await Task.sleep(for: resumeDelay)
            guard !Task.isCancelled else { return }
            self?.isUserScrolling = false
        }
    }

    func userStoppedScrolling() {
        userStartedScrolling()
    }

    // MARK: - Translation & Romanization

    /// Active translated lines aligned 1:1 with the displayed lyrics when translation is toggled on.
    var translatedLines: [String]? {
        guard isTranslationEnabled, case .translated(let lines) = translationState else {
            return nil
        }
        return lines
    }

    /// True when the current song has at least one non-empty phonetic romanization line.
    var hasRomanizedLines: Bool {
        availableRomanizedLines?.contains(where: { !$0.isEmpty }) == true
    }

    /// Active romanized lines aligned 1:1 with the displayed lyrics when romanization is toggled on.
    var romanizedLines: [String]? {
        guard isRomanizationEnabled, let lines = availableRomanizedLines, hasRomanizedLines else {
            return nil
        }
        return lines
    }

    /// Currently loaded `StructuredLyrics`, if any.
    var currentStructuredLyrics: StructuredLyrics? {
        if case .loaded(let structured) = state { return structured }
        return nil
    }

    /// Toggles bilingual lyrics translation and persists the preference across songs.
    func toggleTranslation() {
        isTranslationEnabled.toggle()
        UserDefaults.standard.set(isTranslationEnabled, forKey: Self.translationEnabledKey)

        if isTranslationEnabled {
            if case .translated = translationState { return }
            translationPrepTask?.cancel()
            translationPrepTask = Task { [weak self] in
                await self?.prepareTranslationIfNeeded()
            }
        } else {
            translationPrepTask?.cancel()
            translationPrepTask = nil
            if case .translating = translationState {
                translationState = .idle
            } else if case .unavailable = translationState {
                translationState = .idle
            }
        }
    }

    /// Toggles phonetic romanization display independently of translation and persists the preference.
    func toggleRomanization() {
        isRomanizationEnabled.toggle()
        UserDefaults.standard.set(isRomanizationEnabled, forKey: Self.romanizationEnabledKey)

        if isRomanizationEnabled,
           availableRomanizedLines == nil,
           isLyricBridgeConfigured,
           case .loaded = state {
            translationPrepTask?.cancel()
            translationPrepTask = Task { [weak self] in
                await self?.prepareTranslationIfNeeded()
            }
        }
    }

    /// Forces a fresh AI translation + romanization from LyricBridge and refreshes the offline cache.
    func retranslateWithLyricBridge() {
        guard isLyricBridgeConfigured, case .loaded = state else { return }
        if !isTranslationEnabled {
            isTranslationEnabled = true
            UserDefaults.standard.set(true, forKey: Self.translationEnabledKey)
        }
        translationPrepTask?.cancel()
        translationPrepTask = Task { [weak self] in
            await self?.prepareTranslationIfNeeded(force: true)
        }
    }

    /// Resolves translation + romanization in priority order:
    /// 1. Offline SwiftData cache (`CachedTranslatedLyrics`, skipped when `force == true`)
    /// 2. Configured LyricBridge server (`POST /v1/lyrics/translate` or `/retranslate`)
    /// 3. Server-provided second language track from Navidrome/OpenSubsonic
    /// 4. Same-language short-circuit
    /// 5. Signals `LyricsView` to run Apple's on-device `Translation` framework
    func prepareTranslationIfNeeded(force: Bool = false) async {
        let lbConfig = await lyricBridgeService?.currentConfiguration()
        isLyricBridgeConfigured = lbConfig != nil

        let shouldRun = isTranslationEnabled || (isRomanizationEnabled && lbConfig != nil)
        guard shouldRun, case .loaded(let structured) = state else { return }
        guard !structured.line.isEmpty else {
            translationState = .idle
            return
        }

        let effectiveTargetLang = lbConfig?.resolvedTargetLanguage(deviceLanguage: targetLanguageIdentifier)
            ?? targetLanguageIdentifier
        let serverLang = LyricsService.baseLanguageCode(structured.lang)
        let sourceLang = serverLang.isEmpty
            ? Self.detectLanguageCode(for: structured.line)
            : serverLang
        detectedSourceLanguageCode = sourceLang.isEmpty ? nil : sourceLang

        let targetBase = LyricsService.baseLanguageCode(effectiveTargetLang)
        let cacheSourceKey = sourceLang.isEmpty ? "auto" : sourceLang
        let cacheTargetKey = targetBase.isEmpty ? effectiveTargetLang.lowercased() : targetBase

        // When LyricBridge is NOT configured, preserve the exact upstream priority order.
        if lbConfig == nil {
            if !sourceLang.isEmpty && !targetBase.isEmpty && sourceLang == targetBase {
                translationState = .sameLanguage
                return
            }

            if let list = lyricsList,
               let serverLines = lyricsService.serverTranslationLines(
                   from: list,
                   primary: structured,
                   targetLanguageCode: effectiveTargetLang
               ) {
                guard !Task.isCancelled else { return }
                translationState = .translated(serverLines)
                return
            }

            if !force,
               let cached = await lyricsService.cachedTranslationLayers(
                   forSongId: songId,
                   serverId: serverId,
                   sourceLanguage: cacheSourceKey,
                   targetLanguage: cacheTargetKey,
                   expectedLineCount: structured.line.count
               ) {
                guard !Task.isCancelled else { return }
                availableRomanizedLines = cached.romanized
                translationState = .translated(cached.translations)
                return
            }

            guard !Task.isCancelled else { return }
            translationState = .translating
            translationRequestId = UUID()
            return
        }

        // LyricBridge path: check offline SwiftData cache first unless forcing a retranslation.
        if !force,
           let cached = await lyricsService.cachedTranslationLayers(
               forSongId: songId,
               serverId: serverId,
               sourceLanguage: cacheSourceKey,
               targetLanguage: cacheTargetKey,
               expectedLineCount: structured.line.count
           ) {
            guard !Task.isCancelled else { return }
            availableRomanizedLines = cached.romanized
            isUsingLyricBridge = true
            let hasAnyTranslation = cached.translations.contains(where: { !$0.isEmpty })
            if hasAnyTranslation {
                translationState = .translated(cached.translations)
            } else if !sourceLang.isEmpty && sourceLang == targetBase {
                translationState = .sameLanguage
            } else {
                translationState = .translated(cached.translations)
            }
            return
        }

        guard let lbService = lyricBridgeService,
              let title = songTitle?.trimmingCharacters(in: .whitespacesAndNewlines),
              !title.isEmpty else {
            // No track metadata available to query LyricBridge — fall back to on-device if enabled.
            if isTranslationEnabled {
                translationState = .translating
                translationRequestId = UUID()
            }
            return
        }

        let artist = songArtist?.trimmingCharacters(in: .whitespacesAndNewlines).nonEmptyOrFallback("Unknown Artist")
            ?? "Unknown Artist"

        guard !Task.isCancelled else { return }
        translationState = .translating

        do {
            let response: LyricBridgeResponse
            if force && loadedFromLyricBridgeFallback {
                response = try await lbService.retranslate(
                    artist: artist,
                    title: title,
                    album: songAlbum,
                    durationSec: songDurationSec,
                    songId: songId,
                    deviceLanguage: targetLanguageIdentifier
                )
            } else {
                let bridgeLines = structured.line.enumerated().map { idx, ln in
                    LyricBridgeLine(
                        index: idx,
                        timeMs: ln.start,
                        original: ln.value,
                        translation: nil,
                        romanized: nil
                    )
                }
                response = try await lbService.translateProvidedLines(
                    artist: artist,
                    title: title,
                    album: songAlbum,
                    durationSec: songDurationSec,
                    songId: songId,
                    lines: bridgeLines,
                    deviceLanguage: targetLanguageIdentifier,
                    force: force
                )
            }

            guard !Task.isCancelled else { return }
            let aligned = Self.alignLayers(from: response.lines, to: structured)
            availableRomanizedLines = aligned.romanized
            isUsingLyricBridge = true
            if let detected = response.sourceLang, !detected.isEmpty {
                detectedSourceLanguageCode = LyricsService.baseLanguageCode(detected)
            }

            let hasAnyTranslation = aligned.translations.contains(where: { !$0.isEmpty })
            if hasAnyTranslation {
                translationState = .translated(aligned.translations)
            } else if let detected = detectedSourceLanguageCode, !detected.isEmpty, detected == targetBase {
                translationState = .sameLanguage
            } else {
                translationState = .translated(aligned.translations)
            }

            await lyricsService.persistTranslationLayers(
                aligned,
                forSongId: songId,
                serverId: serverId,
                sourceLanguage: cacheSourceKey,
                targetLanguage: cacheTargetKey
            )
        } catch is CancellationError {
            return
        } catch LyricBridgeError.unauthorized {
            guard !Task.isCancelled else { return }
            translationState = .unavailable(String(localized: "LyricBridge API key rejected"))
        } catch {
            guard !Task.isCancelled else { return }
            Logger.lyrics.warning("LyricBridge request failed for \(title, privacy: .public): \(String(describing: error), privacy: .public)")
            // Fall back cleanly to Apple's on-device Translation when LyricBridge is offline.
            if isTranslationEnabled {
                if !sourceLang.isEmpty && !targetBase.isEmpty && sourceLang == targetBase {
                    translationState = .sameLanguage
                } else {
                    translationState = .translating
                    translationRequestId = UUID()
                }
            } else {
                translationState = .idle
            }
        }
    }

    /// Stores the on-device Apple Translation output and persists it to SwiftData for offline playback.
    func applyOnDeviceTranslation(_ lines: [String], expectedSongId: String) async {
        guard expectedSongId == songId,
              case .loaded(let structured) = state,
              lines.count == structured.line.count else {
            return
        }
        translationState = .translated(lines)

        let cacheSourceKey = detectedSourceLanguageCode.flatMap { $0.isEmpty ? nil : $0 } ?? "auto"
        let targetBase = LyricsService.baseLanguageCode(targetLanguageIdentifier)
        let cacheTargetKey = targetBase.isEmpty ? targetLanguageIdentifier.lowercased() : targetBase
        await lyricsService.persistTranslation(
            lines,
            forSongId: songId,
            serverId: serverId,
            sourceLanguage: cacheSourceKey,
            targetLanguage: cacheTargetKey
        )
    }

    /// Records a non-fatal translation error (e.g., user declined language download or unsupported pair).
    func markTranslationUnavailable(_ message: String, expectedSongId: String) {
        guard expectedSongId == songId else { return }
        translationState = .unavailable(message)
    }

    nonisolated static func detectLanguageCode(for lines: [Line]) -> String {
        let sample = lines
            .map { $0.value.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .prefix(40)
            .joined(separator: "\n")
        guard !sample.isEmpty else { return "" }
        let recognizer = NLLanguageRecognizer()
        recognizer.processString(sample)
        guard let dominant = recognizer.dominantLanguage, dominant != .undetermined else {
            return ""
        }
        return LyricsService.baseLanguageCode(dominant.rawValue)
    }

    /// Aligns LyricBridge response lines 1:1 to Cassette's active `StructuredLyrics`,
    /// falling back to nearest-timestamp (<= 1.5s) or normalized original text when line counts differ.
    nonisolated static func alignLayers(
        from bridgeLines: [LyricBridgeLine],
        to structured: StructuredLyrics
    ) -> CachedLyricsLayersPayload {
        let count = structured.line.count
        if bridgeLines.count == count {
            return CachedLyricsLayersPayload(
                translations: bridgeLines.map { $0.translation ?? "" },
                romanized: bridgeLines.map { $0.romanized ?? "" }
            )
        }

        var translations = Array(repeating: "", count: count)
        var romanized = Array(repeating: "", count: count)
        let toleranceMs = 1500

        var byNormalizedText: [String: LyricBridgeLine] = [:]
        for candidate in bridgeLines {
            let key = candidate.original.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if !key.isEmpty && byNormalizedText[key] == nil {
                byNormalizedText[key] = candidate
            }
        }

        for (idx, line) in structured.line.enumerated() {
            var matched: LyricBridgeLine?

            if structured.synced, let start = line.start {
                let targetMs = start + structured.offset
                var bestDelta = Int.max
                for candidate in bridgeLines {
                    guard let cMs = candidate.timeMs else { continue }
                    let delta = abs(cMs - targetMs)
                    if delta < bestDelta && delta <= toleranceMs {
                        bestDelta = delta
                        matched = candidate
                    }
                }
            }

            if matched == nil {
                let key = line.value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                matched = byNormalizedText[key]
            }

            if let matched {
                translations[idx] = matched.translation ?? ""
                romanized[idx] = matched.romanized ?? ""
            }
        }

        return CachedLyricsLayersPayload(translations: translations, romanized: romanized)
    }

    // MARK: - Language selection

    func selectLanguage(_ lang: String) {
        guard selectedLanguage != lang else { return }
        selectedLanguage = lang
        currentLineIndex = nil
        applyCurrentLanguage()
    }

    // MARK: - Timer lifecycle

    /// True while playback is playing. Exposed so the lyrics view can reconcile tracking on play/pause.
    var isPlaying: Bool { playerState.playbackState == .playing }

    private var hasSyncedLyrics: Bool {
        if case .loaded(let structured) = state { return structured.synced }
        return false
    }

    /// Called when the lyrics view appears/disappears. The auto-scroll resume task is torn down on hide.
    func setVisible(_ visible: Bool) {
        isShown = visible
        if !visible {
            resumeTask?.cancel()
            resumeTask = nil
        }
        reconcileTracking()
    }

    /// Single source of truth for the 10 Hz line-tracking timer: it runs ONLY while the lyrics are
    /// visible AND playback is playing AND the current lyrics are time-synced.
    func reconcileTracking() {
        if isShown && isPlaying && hasSyncedLyrics {
            startTimer()
        } else {
            stopTimer()
        }
    }

    private func startTimer() {
        guard trackingTimer == nil else { return }
        trackingTimer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.update(elapsedMs: Int(self.playerState.position * 1000))
            }
        }
    }

    private func stopTimer() {
        trackingTimer?.invalidate()
        trackingTimer = nil
    }

    // MARK: - Private helpers

    /// When Navidrome has no lyrics for a song and LyricBridge is configured, fetches full synced
    /// lyrics + translation + romanization directly from LyricBridge so the track still gets rich lyrics.
    private func tryLoadLyricsFromLyricBridgeFallback() async -> Bool {
        guard let lbService = lyricBridgeService,
              let lbConfig = await lbService.currentConfiguration(),
              let title = songTitle?.trimmingCharacters(in: .whitespacesAndNewlines),
              !title.isEmpty else {
            return false
        }
        let artist = songArtist?.trimmingCharacters(in: .whitespacesAndNewlines).nonEmptyOrFallback("Unknown Artist")
            ?? "Unknown Artist"

        do {
            let response = try await lbService.fetchLyrics(
                artist: artist,
                title: title,
                album: songAlbum,
                durationSec: songDurationSec,
                songId: songId,
                deviceLanguage: targetLanguageIdentifier
            )
            guard !response.lines.isEmpty else { return false }

            let structured = StructuredLyrics(
                lang: response.sourceLang ?? "und",
                synced: response.synced,
                line: response.lines.map { Line(value: $0.original, start: $0.timeMs) }
            )
            let aligned = Self.alignLayers(from: response.lines, to: structured)

            loadedFromLyricBridgeFallback = true
            isUsingLyricBridge = true
            availableLanguages = []
            currentLineIndex = nil
            availableRomanizedLines = aligned.romanized
            detectedSourceLanguageCode = response.sourceLang.map { LyricsService.baseLanguageCode($0) }
            state = .loaded(structured)
            if playerState.position > 0 {
                update(elapsedMs: Int(playerState.position * 1000))
            }

            let targetBase = LyricsService.baseLanguageCode(
                lbConfig.resolvedTargetLanguage(deviceLanguage: targetLanguageIdentifier)
            )
            let hasAnyTranslation = aligned.translations.contains(where: { !$0.isEmpty })
            if hasAnyTranslation {
                translationState = .translated(aligned.translations)
            } else if let src = detectedSourceLanguageCode, !src.isEmpty, src == targetBase {
                translationState = .sameLanguage
            } else {
                translationState = .idle
            }

            let cacheSourceKey = (detectedSourceLanguageCode?.isEmpty == false) ? detectedSourceLanguageCode! : "auto"
            let cacheTargetKey = targetBase.isEmpty ? response.targetLang.lowercased() : targetBase
            await lyricsService.persistTranslationLayers(
                aligned,
                forSongId: songId,
                serverId: serverId,
                sourceLanguage: cacheSourceKey,
                targetLanguage: cacheTargetKey
            )
            reconcileTracking()
            return true
        } catch {
            Logger.lyrics.debug("LyricBridge fallback returned no lyrics for \(title, privacy: .public): \(String(describing: error), privacy: .public)")
            return false
        }
    }

    private func applyCurrentLanguage() {
        guard let list = lyricsList else { return }
        var seen = Set<String>()
        availableLanguages = list.structuredLyrics
            .compactMap { $0.lang }
            .filter { seen.insert($0).inserted }
        let best = lyricsService.selectBestLanguage(from: list, preferred: selectedLanguage)
        currentLineIndex = nil
        translationPrepTask?.cancel()
        translationPrepTask = nil
        translationState = .idle
        availableRomanizedLines = nil
        detectedSourceLanguageCode = nil
        state = best.map { .loaded($0) } ?? .empty
        if playerState.position > 0 {
            update(elapsedMs: Int(playerState.position * 1000))
        }
        reconcileTracking()
        if (isTranslationEnabled || (isRomanizationEnabled && isLyricBridgeConfigured)),
           case .loaded = state {
            translationPrepTask = Task { [weak self] in
                await self?.prepareTranslationIfNeeded()
            }
        }
    }

    private func networkErrorMessage(from error: LyricsError) -> String {
        if case .networkError(let msg) = error { return msg }
        return error.localizedDescription
    }
}

private extension String {
    nonisolated func nonEmptyOrFallback(_ fallback: String) -> String {
        isEmpty ? fallback : self
    }
}
