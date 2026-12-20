// Cassette — Music client for Subsonic/OpenSubsonic servers
// Copyright (C) 2026 Mathieu Dubart
// Licensed under the Mozilla Public License 2.0.
// See LICENSE file in the project root for full license information.

import SwiftUI
import SwiftSonic
#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

/// Full native sheet for starting, joining, and controlling a JamBridge listening session.
struct JamSessionSheet: View {
    @Environment(\.appContainer) private var container
    @Environment(\.dismiss) private var dismiss

    private enum SetupTab: Int, CaseIterable {
        case start
        case join
    }

    @State private var selectedTab: SetupTab = .start
    @State private var displayName = ""
    @State private var roomName = ""
    @State private var selectedMode: JamMode = .syncedListen
    @State private var selectedPermission: JamPermissionMode = .everyoneControls
    @State private var joinCodeInput = ""
    @State private var preview: JamRoomPreviewDTO?
    @State private var copiedCodeFeedback = false
    @State private var showAddSongsSheet = false
    @State private var showEndJamConfirm = false
    @State private var didInit = false

    private static let quickReactions = ["🔥", "❤️", "🎉", "👏", "😮", "😭", "🎵", "⚡"]

    private var jam: JamBridgeSessionManager? { container?.jamSessionManager }

    var body: some View {
        NavigationStack {
            Group {
                if let jam {
                    if !jam.isConfigured {
                        unconfiguredView
                    } else if let room = jam.room, jam.isActive {
                        activeRoomView(jam: jam, room: room)
                    } else {
                        lobbyView(jam: jam)
                    }
                } else {
                    ProgressView()
                }
            }
            .navigationTitle(Text(verbatim: "Jam"))
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") { dismiss() }
                }
                if let jam, jam.isConfigured {
                    ToolbarItem(placement: .primaryAction) {
                        NavigationLink {
                            JamBridgeSettingsView()
                        } label: {
                            Image(systemName: "gearshape")
                        }
                        .accessibilityLabel("JamBridge Settings")
                    }
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 460, minHeight: 540)
        #endif
        .sheet(isPresented: $showAddSongsSheet) {
            JamAddSongsSheet()
        }
        .task {
            guard !didInit, let container else { return }
            didInit = true
            await container.jamSessionManager.refreshConfigurationFlag()
            let savedName = await container.jamBridgeService.savedDisplayName()
            if !savedName.isEmpty {
                displayName = savedName
            } else {
                displayName = defaultDeviceDisplayName()
            }
            if let pending = container.jamSessionManager.pendingInviteCode, !pending.isEmpty {
                joinCodeInput = pending
                selectedTab = .join
                await fetchRoomPreview(for: pending)
            }
        }
        .onChange(of: jam?.pendingInviteCode) { _, newCode in
            guard let newCode, !newCode.isEmpty else { return }
            joinCodeInput = newCode
            selectedTab = .join
            Task { await fetchRoomPreview(for: newCode) }
        }
    }

    // MARK: - State A: Unconfigured

    private var unconfiguredView: some View {
        VStack(spacing: CassetteSpacing.l) {
            Spacer()
            Image(systemName: "person.2.wave.2.fill")
                .font(.system(size: 52))
                .foregroundStyle(Color.cassetteAccent)

            Text("Listen Together with JamBridge")
                .font(.title3.weight(.semibold))
                .multilineTextAlignment(.center)

            Text("Connect your self-hosted JamBridge server to start synchronized listening sessions and share a live collaborative queue.")
                .font(.cassetteBody)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, CassetteSpacing.xl)

            NavigationLink {
                JamBridgeSettingsView()
            } label: {
                Text("Configure JamBridge")
                    .font(.headline)
                    .frame(maxWidth: 260)
                    .padding(.vertical, 12)
            }
            .buttonStyle(.borderedProminent)
            .tint(Color.cassetteAccent)

            Spacer()
        }
        .padding()
    }

    // MARK: - State B: Lobby (Start or Join)

    private func lobbyView(jam: JamBridgeSessionManager) -> some View {
        Form {
            Section {
                Picker("", selection: $selectedTab) {
                    Text("Start Jam").tag(SetupTab.start)
                    Text("Join Jam").tag(SetupTab.join)
                }
                .pickerStyle(.segmented)
                .listRowBackground(Color.clear)
                .listRowInsets(EdgeInsets(top: 4, leading: 0, bottom: 4, trailing: 0))
            }

            if let err = jam.lastErrorMessage, !err.isEmpty {
                Section {
                    Label(err, systemImage: "exclamationmark.triangle")
                        .font(.cassetteCaption)
                        .foregroundStyle(.orange)
                }
            }

            Section("Profile") {
                TextField("Your display name", text: $displayName)
                    .autocorrectionDisabled()
            }

            if selectedTab == .start {
                startJamSections(jam: jam)
            } else {
                joinJamSections(jam: jam)
            }
        }
        .formStyle(.grouped)
    }

    @ViewBuilder
    private func startJamSections(jam: JamBridgeSessionManager) -> some View {
        Section("Room Setup") {
            TextField("Room name (optional)", text: $roomName)

            Picker("Audio Mode", selection: $selectedMode) {
                Text("Synced Listening").tag(JamMode.syncedListen)
                Text("Remote Speaker").tag(JamMode.remoteSpeaker)
            }

            Picker("Permissions", selection: $selectedPermission) {
                Text("Everyone Controls").tag(JamPermissionMode.everyoneControls)
                Text("Guests Queue Only").tag(JamPermissionMode.guestsQueueOnly)
                Text("Host Only").tag(JamPermissionMode.hostOnly)
            }
        }

        Section {
            Button {
                Task {
                    await jam.startJam(
                        roomName: roomName,
                        displayName: displayName,
                        mode: selectedMode,
                        permissionMode: selectedPermission
                    )
                }
            } label: {
                HStack {
                    Spacer()
                    if jam.isConnecting {
                        ProgressView().controlSize(.small)
                    } else {
                        Label("Start Jam", systemImage: "person.2.wave.2.fill")
                            .fontWeight(.semibold)
                    }
                    Spacer()
                }
            }
            .disabled(jam.isConnecting)
        } footer: {
            Text(modeFooterDescription(selectedMode))
        }
    }

    @ViewBuilder
    private func joinJamSections(jam: JamBridgeSessionManager) -> some View {
        Section("Room Code") {
            TextField("", text: $joinCodeInput, prompt: Text(verbatim: "K7M-4P9"))
                .font(.system(.title3, design: .monospaced).weight(.semibold))
                .autocorrectionDisabled()
                #if os(iOS)
                .textInputAutocapitalization(.characters)
                #endif
                .onChange(of: joinCodeInput) { _, newValue in
                    let clean = JamBridgeService.normalizeRoomCode(newValue)
                    if clean.count == 6 {
                        Task { await fetchRoomPreview(for: clean) }
                    } else {
                        preview = nil
                    }
                }

            if let preview {
                VStack(alignment: .leading, spacing: 4) {
                    Text(preview.name)
                        .font(.headline)
                    Text("\(preview.hostName) · \(preview.participantCount) listening")
                        .font(.cassetteCaption)
                        .foregroundStyle(.secondary)
                    if let track = preview.currentTrack {
                        Label {
                            Text(verbatim: "\(track.title) — \(track.artist)")
                        } icon: {
                            Image(systemName: "music.note")
                        }
                        .font(.cassetteCaption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    }
                }
                .padding(.vertical, 4)
            }
        }

        Section {
            Button {
                Task {
                    await jam.joinJam(code: joinCodeInput, displayName: displayName)
                }
            } label: {
                HStack {
                    Spacer()
                    if jam.isConnecting {
                        ProgressView().controlSize(.small)
                    } else {
                        Label("Join Jam", systemImage: "arrow.right.circle.fill")
                            .fontWeight(.semibold)
                    }
                    Spacer()
                }
            }
            .disabled(JamBridgeService.normalizeRoomCode(joinCodeInput).count < 4 || jam.isConnecting)
        }
    }

    // MARK: - State C: Active Room

    private func activeRoomView(jam: JamBridgeSessionManager, room: JamRoomSnapshotDTO) -> some View {
        List {
            if let reaction = jam.lastReaction {
                Section {
                    HStack(spacing: 8) {
                        Text(reaction.emoji).font(.title2)
                        Text(reaction.fromName)
                            .font(.subheadline.weight(.medium))
                        Spacer()
                    }
                    .listRowBackground(Color.cassetteAccent.opacity(0.14))
                }
            }

            // Room Code + Share Card
            Section {
                VStack(spacing: CassetteSpacing.m) {
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(room.name)
                                .font(.title3.weight(.bold))
                            HStack(spacing: 6) {
                                Circle()
                                    .fill(jam.isConnected ? Color.green : Color.orange)
                                    .frame(width: 8, height: 8)
                                Text(statusBadgeText(jam: jam, room: room))
                                    .font(.cassetteCaption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        Spacer()
                    }

                    Text(jam.formattedCode)
                        .font(.system(size: 30, weight: .heavy, design: .monospaced))
                        .tracking(4)
                        .foregroundStyle(Color.cassetteAccent)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 10)
                        .background(Color.cassetteAccent.opacity(0.10), in: RoundedRectangle(cornerRadius: 12))

                    HStack(spacing: CassetteSpacing.s) {
                        Button {
                            copyToClipboard(room.code)
                            copiedCodeFeedback = true
                            Task {
                                try? await Task.sleep(for: .seconds(1.8))
                                copiedCodeFeedback = false
                            }
                        } label: {
                            Label(
                                copiedCodeFeedback ? "Copied" : "Copy Code",
                                systemImage: copiedCodeFeedback ? "checkmark" : "doc.on.doc"
                            )
                            .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.bordered)

                        if let shareURL = jam.shareURL {
                            ShareLink(
                                item: shareURL,
                                message: Text("Join my Jam on JamBridge — Code: \(jam.formattedCode)")
                            ) {
                                Label("Share Link", systemImage: "square.and.arrow.up")
                                    .frame(maxWidth: .infinity)
                            }
                            .buttonStyle(.borderedProminent)
                            .tint(Color.cassetteAccent)
                        }
                    }

                    // Quick live reactions
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            ForEach(Self.quickReactions, id: \.self) { emoji in
                                Button {
                                    Task { await jam.sendReaction(emoji) }
                                } label: {
                                    Text(emoji)
                                        .font(.title3)
                                        .padding(.horizontal, 10)
                                        .padding(.vertical, 6)
                                        .background(.quaternary.opacity(0.6), in: Capsule())
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                }
                .padding(.vertical, 4)
            }

            // Remote Playback Controls Card
            if let track = room.currentTrack {
                Section("Now Playing") {
                    HStack(spacing: 12) {
                        CoverArtView(id: track.coverArtId ?? track.songId, size: 52)
                            .frame(width: 52, height: 52)
                            .clipShape(RoundedRectangle(cornerRadius: 8))

                        VStack(alignment: .leading, spacing: 2) {
                            Text(track.title)
                                .font(.headline)
                                .lineLimit(1)
                            Text(track.artist)
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                            Text("Added by \(track.addedByName)")
                                .font(.caption2)
                                .foregroundStyle(.tertiary)
                                .lineLimit(1)
                        }
                        Spacer()
                    }

                    HStack(spacing: 28) {
                        Spacer()
                        Button {
                            Task { await jam.requestPrevious() }
                        } label: {
                            Image(systemName: "backward.fill").font(.title3)
                        }
                        .buttonStyle(.plain)
                        .disabled(!jam.canControlPlayback)

                        Button {
                            Task { await jam.requestPlayPause() }
                        } label: {
                            Image(systemName: room.playback.isPlaying ? "pause.circle.fill" : "play.circle.fill")
                                .font(.system(size: 38))
                                .foregroundStyle(jam.canControlPlayback ? Color.cassetteAccent : .secondary)
                        }
                        .buttonStyle(.plain)
                        .disabled(!jam.canControlPlayback)

                        Button {
                            Task { await jam.requestNext() }
                        } label: {
                            Image(systemName: "forward.fill").font(.title3)
                        }
                        .buttonStyle(.plain)
                        .disabled(!jam.canControlPlayback)
                        Spacer()
                    }
                    .padding(.vertical, 4)
                }
            }

            // Host Live Controls
            if jam.isHost {
                Section("Host Controls") {
                    Picker(
                        "Audio Mode",
                        selection: Binding(
                            get: { room.mode },
                            set: { newMode in Task { await jam.requestUpdateSettings(mode: newMode) } }
                        )
                    ) {
                        Text("Synced Listening").tag(JamMode.syncedListen)
                        Text("Remote Speaker").tag(JamMode.remoteSpeaker)
                    }

                    Picker(
                        "Permissions",
                        selection: Binding(
                            get: { room.permissionMode },
                            set: { newPerm in Task { await jam.requestUpdateSettings(permissionMode: newPerm) } }
                        )
                    ) {
                        Text("Everyone Controls").tag(JamPermissionMode.everyoneControls)
                        Text("Guests Queue Only").tag(JamPermissionMode.guestsQueueOnly)
                        Text("Host Only").tag(JamPermissionMode.hostOnly)
                    }
                }
            }

            // Participants
            Section("Participants (\(room.participants.count))") {
                ForEach(room.participants) { participant in
                    HStack(spacing: 10) {
                        Circle()
                            .fill(participant.online ? Color.green : Color.secondary.opacity(0.4))
                            .frame(width: 8, height: 8)
                        Image(systemName: participant.deviceSymbolName)
                            .foregroundStyle(.secondary)
                            .frame(width: 20)
                        Text(participant.name)
                            .fontWeight(participant.id == jam.participantId ? .semibold : .regular)
                        if participant.isHost {
                            Text("Host")
                                .font(.caption2.weight(.semibold))
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(Color.cassetteAccent.opacity(0.18), in: Capsule())
                                .foregroundStyle(Color.cassetteAccent)
                        }
                        Spacer()
                        if jam.isHost && !participant.isHost {
                            Menu {
                                Button("Make Host") {
                                    Task { await jam.requestTransferHost(to: participant.id) }
                                }
                                Button("Remove", role: .destructive) {
                                    Task { await jam.requestKickParticipant(participant.id) }
                                }
                            } label: {
                                Image(systemName: "ellipsis.circle")
                                    .foregroundStyle(.secondary)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }

            // Collaborative Queue
            Section {
                if jam.canEditQueue {
                    Button {
                        showAddSongsSheet = true
                    } label: {
                        Label("Add Songs to Jam", systemImage: "plus.circle.fill")
                            .foregroundStyle(Color.cassetteAccent)
                    }
                }

                if room.queue.isEmpty {
                    Text("Queue is empty — add songs to start listening together.")
                        .font(.cassetteCaption)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(Array(room.queue.enumerated()), id: \.element.uid) { idx, track in
                        let isCurrent = idx == room.currentIndex
                        HStack(spacing: 10) {
                            CoverArtView(id: track.coverArtId ?? track.songId, size: 40)
                                .frame(width: 40, height: 40)
                                .clipShape(RoundedRectangle(cornerRadius: 6))

                            VStack(alignment: .leading, spacing: 2) {
                                Text(track.title)
                                    .font(.subheadline.weight(isCurrent ? .semibold : .regular))
                                    .foregroundStyle(isCurrent ? Color.cassetteAccent : .primary)
                                    .lineLimit(1)
                                Text(verbatim: "\(track.artist) · \(track.addedByName)")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                            Spacer()

                            if isCurrent {
                                Image(systemName: room.playback.isPlaying ? "waveform" : "pause.fill")
                                    .font(.caption)
                                    .foregroundStyle(Color.cassetteAccent)
                            } else if jam.canEditQueue {
                                Button(role: .destructive) {
                                    Task { await jam.requestRemoveTrack(uid: track.uid) }
                                } label: {
                                    Image(systemName: "minus.circle")
                                        .foregroundStyle(.secondary)
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .contentShape(Rectangle())
                        .onTapGesture {
                            guard jam.canControlPlayback else { return }
                            Task { await jam.requestJump(to: idx) }
                        }
                    }

                    if jam.canEditQueue && room.queue.count > 1 {
                        Button("Clear Up Next", role: .destructive) {
                            Task { await jam.requestClearUpNext() }
                        }
                    }
                }
            } header: {
                Text("Jam Queue (\(room.queue.count))")
            }

            // Leave / End Actions
            Section {
                Button("Leave Jam", role: .destructive) {
                    Task { await jam.leaveJam() }
                }
                if jam.isHost {
                    Button("End Jam for Everyone", role: .destructive) {
                        showEndJamConfirm = true
                    }
                }
            }
        }
        #if os(iOS)
        .listStyle(.insetGrouped)
        #else
        .listStyle(.inset)
        #endif
        .alert("End Jam for Everyone?", isPresented: $showEndJamConfirm) {
            Button("End Jam", role: .destructive) {
                Task { await jam.endJam() }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This closes the room for all participants.")
        }
    }

    // MARK: - Helpers

    private func fetchRoomPreview(for code: String) async {
        guard let service = container?.jamBridgeService else { return }
        preview = try? await service.previewRoom(code: code)
    }

    private func statusBadgeText(jam: JamBridgeSessionManager, room: JamRoomSnapshotDTO) -> String {
        if jam.isReconnecting {
            return String(localized: "Reconnecting…")
        }
        if room.mode == .remoteSpeaker {
            return jam.isHost
                ? String(localized: "Remote Speaker · Playing on this device")
                : String(localized: "Remote Speaker · Audio on host")
        }
        return String(localized: "Synced Listening · \(room.onlineCount) online")
    }

    private func modeFooterDescription(_ mode: JamMode) -> String {
        switch mode {
        case .syncedListen:
            return String(localized: "Every participant plays from Navidrome synced to the millisecond.")
        case .remoteSpeaker:
            return String(localized: "Audio plays only on the host's speaker while guests control the shared queue.")
        }
    }

    private func defaultDeviceDisplayName() -> String {
        #if os(iOS)
        return UIDevice.current.name
        #elseif os(macOS)
        return Host.current().localizedName ?? "Mac"
        #else
        return "Cassette"
        #endif
    }

    private func copyToClipboard(_ text: String) {
        #if canImport(UIKit)
        UIPasteboard.general.string = text
        #elseif canImport(AppKit)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        #endif
    }
}

// MARK: - Inline Navidrome Search Sheet to Add Songs to the Jam

private struct JamAddSongsSheet: View {
    @Environment(\.appContainer) private var container
    @Environment(\.dismiss) private var dismiss

    @State private var query = ""
    @State private var songs: [DisplayableSong] = []
    @State private var isSearching = false
    @State private var addedIds: Set<String> = []

    var body: some View {
        NavigationStack {
            List {
                if isSearching {
                    HStack {
                        Spacer()
                        ProgressView()
                        Spacer()
                    }
                } else if songs.isEmpty && !query.trimmingCharacters(in: .whitespaces).isEmpty {
                    ContentUnavailableView("No results", systemImage: "magnifyingglass")
                } else {
                    ForEach(songs) { song in
                        HStack(spacing: 10) {
                            CoverArtView(id: song.coverArtId ?? song.id, size: 42)
                                .frame(width: 42, height: 42)
                                .clipShape(RoundedRectangle(cornerRadius: 6))

                            VStack(alignment: .leading, spacing: 2) {
                                Text(song.title)
                                    .font(.subheadline.weight(.medium))
                                    .lineLimit(1)
                                Text(song.artist ?? "")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                            Spacer()

                            if addedIds.contains(song.id) {
                                Image(systemName: "checkmark.circle.fill")
                                    .foregroundStyle(.green)
                            } else {
                                Menu {
                                    Button {
                                        enqueue(song, playNext: true)
                                    } label: {
                                        Label("Play Next", systemImage: "text.insert")
                                    }
                                    Button {
                                        enqueue(song, playNext: false)
                                    } label: {
                                        Label("Add to Queue", systemImage: "text.append")
                                    }
                                } label: {
                                    Image(systemName: "plus.circle.fill")
                                        .font(.title3)
                                        .foregroundStyle(Color.cassetteAccent)
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                }
            }
            .navigationTitle("Add Songs to Jam")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .searchable(text: $query, prompt: "Search songs")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
            .task(id: query) {
                let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty, let library = container?.libraryService else {
                    songs = []
                    return
                }
                try? await Task.sleep(for: .milliseconds(300))
                guard !Task.isCancelled else { return }
                isSearching = true
                defer { isSearching = false }
                if let res = try? await library.search(trimmed) {
                    songs = (res.song ?? []).map { DisplayableSong(from: $0) }
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 420, minHeight: 460)
        #endif
    }

    private func enqueue(_ song: DisplayableSong, playNext: Bool) {
        guard let jam = container?.jamSessionManager else { return }
        addedIds.insert(song.id)
        Task {
            await jam.requestAddSongs([song], playNext: playNext)
        }
    }
}
