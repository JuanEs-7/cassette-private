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

/// Full native sheet for starting, joining, and collaborating in a JamBridge session.
/// Playback controls live in Cassette's main player — this panel focuses on room state,
/// collaborative queue, history, and suggestions.
struct JamSessionSheet: View {
    @Environment(\.appContainer) private var container
    @Environment(\.dismiss) private var dismiss

    private enum SetupTab: Int, CaseIterable {
        case start
        case join
    }

    private enum RoomTab: Int, CaseIterable {
        case queue
        case history
        case suggestions
    }

    @State private var selectedTab: SetupTab = .start
    @State private var roomTab: RoomTab = .queue
    @State private var displayName = ""
    @State private var roomName = ""
    @State private var selectedMode: JamMode = .syncedListen
    @State private var selectedPermission: JamPermissionMode = .everyoneControls
    @State private var joinCodeInput = ""
    @State private var preview: JamRoomPreviewDTO?
    @State private var copiedCodeFeedback = false
    @State private var showAddSongsSheet = false
    @State private var openPickerSuggestOnly = false
    @State private var playlistTargetSong: DisplayableSong?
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
                    Button("Cerrar") { dismiss() }
                }
                if let jam, jam.isConfigured {
                    ToolbarItem(placement: .primaryAction) {
                        NavigationLink {
                            JamBridgeSettingsView()
                        } label: {
                            Image(systemName: "gearshape")
                        }
                        .accessibilityLabel("Ajustes de JamBridge")
                    }
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 460, minHeight: 560)
        #endif
        .sheet(isPresented: $showAddSongsSheet) {
            JamAddSongsSheet(suggestOnly: openPickerSuggestOnly)
        }
        .sheet(item: $playlistTargetSong) { song in
            AddToPlaylistSheet(song: song)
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

            Text("Escucha en grupo con JamBridge")
                .font(.title3.weight(.semibold))
                .multilineTextAlignment(.center)

            Text("Conecta tu servidor JamBridge para sincronizar reproducción en vivo con cola colaborativa, historial y sugerencias.")
                .font(.cassetteBody)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, CassetteSpacing.xl)

            NavigationLink {
                JamBridgeSettingsView()
            } label: {
                Text("Configurar JamBridge")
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
                    Text("Crear Jam").tag(SetupTab.start)
                    Text("Unirse").tag(SetupTab.join)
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

            Section("Perfil") {
                TextField("Tu nombre", text: $displayName)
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
        Section("Configuración de sala") {
            TextField("Nombre de la sala (opcional)", text: $roomName)

            Picker("Modo de audio", selection: $selectedMode) {
                Text("Escucha sincronizada").tag(JamMode.syncedListen)
                Text("Altavoz remoto").tag(JamMode.remoteSpeaker)
            }

            Picker("Permisos", selection: $selectedPermission) {
                Text("Todos controlan").tag(JamPermissionMode.everyoneControls)
                Text("Invitados solo cola").tag(JamPermissionMode.guestsQueueOnly)
                Text("Solo anfitrión").tag(JamPermissionMode.hostOnly)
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
                        Label("Iniciar Jam", systemImage: "person.2.wave.2.fill")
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
        Section("Código de sala") {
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
                    Text("Anfitrión: \(preview.hostName) · \(preview.participantCount) en sala")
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
                        Label("Unirse al Jam", systemImage: "arrow.right.circle.fill")
                            .fontWeight(.semibold)
                    }
                    Spacer()
                }
            }
            .disabled(JamBridgeService.normalizeRoomCode(joinCodeInput).count < 4 || jam.isConnecting)
        }
    }

    // MARK: - State C: Active Room (NO Now Playing / Playback Controls here!)

    private func activeRoomView(jam: JamBridgeSessionManager, room: JamRoomSnapshotDTO) -> some View {
        List {
            if let reaction = jam.lastReaction {
                Section {
                    HStack(spacing: 8) {
                        Text(reaction.emoji).font(.title2)
                        Text("\(reaction.fromName) reaccionó")
                            .font(.subheadline.weight(.medium))
                        Spacer()
                    }
                    .listRowBackground(Color.cassetteAccent.opacity(0.14))
                }
            }

            // Room Code + Share + Reactions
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
                        .font(.system(size: 28, weight: .heavy, design: .monospaced))
                        .tracking(4)
                        .foregroundStyle(Color.cassetteAccent)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 8)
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
                                copiedCodeFeedback ? "Copiado" : "Copiar código",
                                systemImage: copiedCodeFeedback ? "checkmark" : "doc.on.doc"
                            )
                            .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.bordered)

                        if let shareURL = jam.shareURL {
                            ShareLink(
                                item: shareURL,
                                message: Text("Únete a mi Jam — Código: \(jam.formattedCode)")
                            ) {
                                Label("Compartir", systemImage: "square.and.arrow.up")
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

            // Segmented Switcher: Cola · Historial · Sugerencias
            Section {
                Picker("", selection: $roomTab) {
                    Text("Cola (\(room.queue.count))").tag(RoomTab.queue)
                    Text("Historial (\(room.history.count))").tag(RoomTab.history)
                    Text(room.suggestions.isEmpty ? "Sugerencias" : "Sugerencias (\(room.suggestions.count))")
                        .tag(RoomTab.suggestions)
                }
                .pickerStyle(.segmented)
                .listRowBackground(Color.clear)
                .listRowInsets(EdgeInsets(top: 4, leading: 0, bottom: 4, trailing: 0))
            }

            // Tab Body
            switch roomTab {
            case .queue:
                queueSection(jam: jam, room: room)
            case .history:
                historySection(jam: jam, room: room)
            case .suggestions:
                suggestionsSection(jam: jam, room: room)
            }

            // Host Live Controls
            if jam.isHost {
                Section("Controles de anfitrión") {
                    Picker(
                        "Modo de audio",
                        selection: Binding(
                            get: { room.mode },
                            set: { newMode in Task { await jam.requestUpdateSettings(mode: newMode) } }
                        )
                    ) {
                        Text("Escucha sincronizada").tag(JamMode.syncedListen)
                        Text("Altavoz remoto").tag(JamMode.remoteSpeaker)
                    }

                    Picker(
                        "Permisos",
                        selection: Binding(
                            get: { room.permissionMode },
                            set: { newPerm in Task { await jam.requestUpdateSettings(permissionMode: newPerm) } }
                        )
                    ) {
                        Text("Todos controlan").tag(JamPermissionMode.everyoneControls)
                        Text("Invitados solo cola").tag(JamPermissionMode.guestsQueueOnly)
                        Text("Solo anfitrión").tag(JamPermissionMode.hostOnly)
                    }
                }
            }

            // Participants
            Section("Participantes (\(room.participants.count))") {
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
                            Text("Anfitrión")
                                .font(.caption2.weight(.semibold))
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(Color.cassetteAccent.opacity(0.18), in: Capsule())
                                .foregroundStyle(Color.cassetteAccent)
                        }
                        Spacer()
                        if jam.isHost && !participant.isHost {
                            Menu {
                                Button("Hacer anfitrión") {
                                    Task { await jam.requestTransferHost(to: participant.id) }
                                }
                                Button("Expulsar", role: .destructive) {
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

            // Leave / End Actions
            Section {
                Button("Salir del Jam", role: .destructive) {
                    Task { await jam.leaveJam() }
                }
                if jam.isHost {
                    Button("Terminar Jam para todos", role: .destructive) {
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
        .alert("¿Terminar el Jam para todos?", isPresented: $showEndJamConfirm) {
            Button("Terminar Jam", role: .destructive) {
                Task { await jam.endJam() }
            }
            Button("Cancelar", role: .cancel) {}
        } message: {
            Text("Esto cierra la sala para todos los participantes.")
        }
    }

    @ViewBuilder
    private func queueSection(jam: JamBridgeSessionManager, room: JamRoomSnapshotDTO) -> some View {
        Section {
            Button {
                openPickerSuggestOnly = !jam.canEditQueue
                showAddSongsSheet = true
            } label: {
                Label(
                    jam.canEditQueue ? "Agregar canciones o playlists" : "Sugerir canción al anfitrión",
                    systemImage: jam.canEditQueue ? "plus.circle.fill" : "lightbulb.fill"
                )
                .foregroundStyle(Color.cassetteAccent)
            }

            if room.queue.isEmpty {
                Text("La cola está vacía. Agrega canciones para escuchar juntos.")
                    .font(.cassetteCaption)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(Array(room.queue.enumerated()), id: \.element.uid) { idx, track in
                    let isCurrent = idx == room.currentIndex
                    HStack(spacing: 10) {
                        JamTrackArtwork(
                            songId: track.songId,
                            coverArtId: track.coverArtId,
                            uid: track.uid
                        )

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
                        }

                        Menu {
                            if jam.canControlPlayback && !isCurrent {
                                Button {
                                    Task { await jam.requestJump(to: idx) }
                                } label: {
                                    Label("Reproducir ahora", systemImage: "play.fill")
                                }
                            }
                            if jam.isSongLocallyAccessibleCached(track.songId) != false {
                                Button {
                                    playlistTargetSong = track.toDisplayableSong()
                                } label: {
                                    Label("Agregar a mi playlist", systemImage: "text.badge.plus")
                                }
                            }
                            if jam.canEditQueue && !isCurrent {
                                Button(role: .destructive) {
                                    Task { await jam.requestRemoveTrack(uid: track.uid) }
                                } label: {
                                    Label("Quitar de la cola", systemImage: "minus.circle")
                                }
                            }
                        } label: {
                            Image(systemName: "ellipsis.circle")
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                    }
                    .contentShape(Rectangle())
                    .onTapGesture {
                        guard jam.canControlPlayback else { return }
                        Task { await jam.requestJump(to: idx) }
                    }
                }

                if jam.canEditQueue && room.queue.count > 1 {
                    Button("Limpiar cola", role: .destructive) {
                        Task { await jam.requestClearUpNext() }
                    }
                }
            }
        } header: {
            Text("Cola colaborativa (\(room.queue.count))")
        } footer: {
            Text("Usa el reproductor principal de Cassette para pausar, adelantar o cambiar canción.")
        }
    }

    @ViewBuilder
    private func historySection(jam: JamBridgeSessionManager, room: JamRoomSnapshotDTO) -> some View {
        Section {
            if room.history.isEmpty {
                Text("Aún no hay canciones en el historial de este Jam.")
                    .font(.cassetteCaption)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(room.history) { entry in
                    let inaccessible = jam.isSongLocallyAccessibleCached(entry.songId) == false
                    HStack(spacing: 10) {
                        JamTrackArtwork(
                            songId: entry.songId,
                            coverArtId: entry.coverArtId,
                            uid: entry.uid
                        )

                        VStack(alignment: .leading, spacing: 2) {
                            Text(entry.title)
                                .font(.subheadline)
                                .lineLimit(1)
                            Text(verbatim: "\(entry.artist) · \(entry.addedByName)")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                        Spacer()

                        Button {
                            Task { await jam.requestAddHistoryEntry(entry, playNext: false) }
                        } label: {
                            Image(systemName: jam.canEditQueue ? "text.append" : "lightbulb")
                                .foregroundStyle(Color.cassetteAccent)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(jam.canEditQueue ? "Agregar a la cola" : "Sugerir")

                        Button {
                            playlistTargetSong = entry.toDisplayableSong()
                        } label: {
                            Image(systemName: "text.badge.plus")
                                .foregroundStyle(inaccessible ? Color.secondary.opacity(0.35) : .primary)
                        }
                        .buttonStyle(.plain)
                        .disabled(inaccessible)
                        .accessibilityLabel("Agregar a mi playlist")
                    }
                }
            }
        } header: {
            Text("Historial del Jam (\(room.history.count))")
        }
    }

    @ViewBuilder
    private func suggestionsSection(jam: JamBridgeSessionManager, room: JamRoomSnapshotDTO) -> some View {
        Section {
            Button {
                openPickerSuggestOnly = true
                showAddSongsSheet = true
            } label: {
                Label("Sugerir canción", systemImage: "lightbulb.fill")
                    .foregroundStyle(Color.cassetteAccent)
            }

            if room.suggestions.isEmpty {
                Text("No hay sugerencias pendientes. Los invitados pueden sugerir canciones incluso si el anfitrión no las tiene en su biblioteca.")
                    .font(.cassetteCaption)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(room.suggestions) { sug in
                    let isMine = sug.addedById == jam.participantId
                    HStack(spacing: 10) {
                        JamTrackArtwork(
                            songId: sug.songId,
                            coverArtId: sug.coverArtId,
                            uid: sug.uid
                        )

                        VStack(alignment: .leading, spacing: 2) {
                            Text(sug.title)
                                .font(.subheadline)
                                .lineLimit(1)
                            Text(verbatim: "\(sug.artist) · Sugerida por \(sug.addedByName)")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                        Spacer()

                        if jam.isHost {
                            Menu {
                                Button {
                                    Task { await jam.requestAcceptSuggestion(uid: sug.uid, playNext: true) }
                                } label: {
                                    Label("Aceptar como siguiente", systemImage: "text.insert")
                                }
                                Button {
                                    Task { await jam.requestAcceptSuggestion(uid: sug.uid, playNext: false) }
                                } label: {
                                    Label("Aceptar al final de la cola", systemImage: "text.append")
                                }
                                Button(role: .destructive) {
                                    Task { await jam.requestRejectSuggestion(uid: sug.uid) }
                                } label: {
                                    Label("Rechazar", systemImage: "xmark.circle")
                                }
                            } label: {
                                Image(systemName: "checkmark.circle.fill")
                                    .font(.title3)
                                    .foregroundStyle(.green)
                            }
                            .buttonStyle(.plain)
                        } else if isMine {
                            Button(role: .destructive) {
                                Task { await jam.requestRejectSuggestion(uid: sug.uid) }
                            } label: {
                                Image(systemName: "xmark.circle")
                                    .foregroundStyle(.secondary)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }
        } header: {
            Text("Sugerencias (\(room.suggestions.count))")
        }
    }

    // MARK: - Helpers

    private func fetchRoomPreview(for code: String) async {
        guard let service = container?.jamBridgeService else { return }
        preview = try? await service.previewRoom(code: code)
    }

    private func statusBadgeText(jam: JamBridgeSessionManager, room: JamRoomSnapshotDTO) -> String {
        if jam.isReconnecting {
            return "Reconectando…"
        }
        if room.mode == .remoteSpeaker {
            return jam.isHost
                ? "Altavoz remoto · Suena aquí"
                : "Altavoz remoto · Suena en anfitrión"
        }
        let sign = jam.clockOffsetMs >= 0 ? "+" : ""
        return "Sincronizado · \(room.onlineCount) en línea · NTP \(sign)\(jam.clockOffsetMs) ms"
    }

    private func modeFooterDescription(_ mode: JamMode) -> String {
        switch mode {
        case .syncedListen:
            return "Todos los participantes escuchan sincronizados con arranque programado."
        case .remoteSpeaker:
            return "El audio suena solo en el anfitrión mientras todos comparten la cola."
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

// MARK: - Track Artwork with Proxy Fallback

private struct JamTrackArtwork: View {
    @Environment(\.appContainer) private var container
    let songId: String
    let coverArtId: String?
    let uid: String

    @State private var proxyURL: URL?
    @State private var useProxy = false

    var body: some View {
        Group {
            if useProxy, let proxyURL {
                AsyncImage(url: proxyURL) { phase in
                    if case .success(let image) = phase {
                        image.resizable().scaledToFill()
                    } else {
                        RoundedRectangle(cornerRadius: 6)
                            .fill(Color.secondary.opacity(0.2))
                            .overlay(Image(systemName: "music.note").foregroundStyle(.secondary))
                    }
                }
            } else {
                CoverArtView(id: coverArtId ?? songId, size: 40)
            }
        }
        .frame(width: 40, height: 40)
        .clipShape(RoundedRectangle(cornerRadius: 6))
        .task(id: uid) {
            guard let jam = container?.jamSessionManager else { return }
            if jam.isSongLocallyAccessibleCached(songId) == false {
                proxyURL = await jam.proxyCoverURL(for: uid)
                useProxy = proxyURL != nil
            }
        }
    }
}

// MARK: - Full Browse + Playlists + Search Picker for Jam

private struct JamAddSongsSheet: View {
    @Environment(\.appContainer) private var container
    @Environment(\.dismiss) private var dismiss

    let suggestOnly: Bool

    private enum PickerTab: Int, CaseIterable {
        case songs
        case playlists
        case search
    }

    @State private var tab: PickerTab = .songs
    @State private var query = ""
    @State private var librarySongs: [DisplayableSong] = []
    @State private var libraryOffset = 0
    @State private var hasMoreLibrarySongs = true
    @State private var isLoadingLibrary = false
    @State private var playlists: [Playlist] = []
    @State private var isLoadingPlaylists = false
    @State private var searchSongs: [DisplayableSong] = []
    @State private var isSearching = false
    @State private var actedIds: Set<String> = []

    private var jam: JamBridgeSessionManager? { container?.jamSessionManager }
    private var canAddDirectly: Bool { !suggestOnly && (jam?.canEditQueue ?? false) }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                Picker("", selection: $tab) {
                    Text("Canciones").tag(PickerTab.songs)
                    Text("Playlists").tag(PickerTab.playlists)
                    Text("Buscar").tag(PickerTab.search)
                }
                .pickerStyle(.segmented)
                .padding(.horizontal)
                .padding(.vertical, 8)

                switch tab {
                case .songs:
                    songsBrowserList
                case .playlists:
                    playlistsBrowserList
                case .search:
                    searchBrowserList
                }
            }
            .navigationTitle(canAddDirectly ? "Agregar al Jam" : "Sugerir al anfitrión")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .searchable(text: $query, prompt: "Buscar canciones, artistas o álbumes")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Listo") { dismiss() }
                }
            }
            .task {
                await loadInitialLibrarySongs()
                await loadPlaylists()
            }
            .task(id: query) {
                let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty && tab != .search {
                    tab = .search
                }
                guard !trimmed.isEmpty, let library = container?.libraryService else {
                    searchSongs = []
                    return
                }
                try? await Task.sleep(for: .milliseconds(300))
                guard !Task.isCancelled else { return }
                isSearching = true
                defer { isSearching = false }
                if let res = try? await library.search(trimmed) {
                    searchSongs = (res.song ?? []).map { DisplayableSong(from: $0) }
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 440, minHeight: 500)
        #endif
    }

    private var songsBrowserList: some View {
        List {
            if isLoadingLibrary && librarySongs.isEmpty {
                HStack { Spacer(); ProgressView(); Spacer() }
            } else if librarySongs.isEmpty {
                ContentUnavailableView("Sin canciones", systemImage: "music.note")
            } else {
                ForEach(librarySongs) { song in
                    songRow(song)
                }
                if hasMoreLibrarySongs {
                    Button {
                        Task { await loadMoreLibrarySongs() }
                    } label: {
                        HStack {
                            Spacer()
                            if isLoadingLibrary {
                                ProgressView().controlSize(.small)
                            } else {
                                Text("Cargar más canciones")
                            }
                            Spacer()
                        }
                    }
                }
            }
        }
    }

    private var playlistsBrowserList: some View {
        List {
            if isLoadingPlaylists && playlists.isEmpty {
                HStack { Spacer(); ProgressView(); Spacer() }
            } else if playlists.isEmpty {
                ContentUnavailableView("No hay playlists", systemImage: "music.note.list")
            } else {
                ForEach(playlists, id: \.id) { playlist in
                    NavigationLink {
                        JamPlaylistSongsView(
                            playlist: playlist,
                            canAddDirectly: canAddDirectly,
                            actedIds: $actedIds
                        )
                    } label: {
                        HStack(spacing: 10) {
                            CoverArtView(id: playlist.coverArt ?? playlist.id, size: 42)
                                .frame(width: 42, height: 42)
                                .clipShape(RoundedRectangle(cornerRadius: 6))
                            VStack(alignment: .leading, spacing: 2) {
                                Text(playlist.name)
                                    .font(.subheadline.weight(.medium))
                                    .lineLimit(1)
                                Text("\(playlist.songCount) canciones")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                }
            }
        }
    }

    private var searchBrowserList: some View {
        List {
            if isSearching {
                HStack { Spacer(); ProgressView(); Spacer() }
            } else if searchSongs.isEmpty && !query.trimmingCharacters(in: .whitespaces).isEmpty {
                ContentUnavailableView("Sin resultados", systemImage: "magnifyingglass")
            } else if searchSongs.isEmpty {
                ContentUnavailableView("Busca una canción", systemImage: "magnifyingglass")
            } else {
                ForEach(searchSongs) { song in
                    songRow(song)
                }
            }
        }
    }

    private func songRow(_ song: DisplayableSong) -> some View {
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

            if actedIds.contains(song.id) {
                Image(systemName: "checkmark.circle.fill")
                    .foregroundStyle(.green)
            } else if canAddDirectly {
                Menu {
                    Button {
                        enqueue(song, playNext: true)
                    } label: {
                        Label("Reproducir siguiente", systemImage: "text.insert")
                    }
                    Button {
                        enqueue(song, playNext: false)
                    } label: {
                        Label("Agregar a la cola", systemImage: "text.append")
                    }
                    if jam?.isHost == false {
                        Button {
                            suggest(song)
                        } label: {
                            Label("Sugerir al anfitrión", systemImage: "lightbulb")
                        }
                    }
                } label: {
                    Image(systemName: "plus.circle.fill")
                        .font(.title3)
                        .foregroundStyle(Color.cassetteAccent)
                }
                .buttonStyle(.plain)
            } else {
                Button {
                    suggest(song)
                } label: {
                    Image(systemName: "lightbulb.circle.fill")
                        .font(.title3)
                        .foregroundStyle(.orange)
                }
                .buttonStyle(.plain)
            }
        }
    }

    private func loadInitialLibrarySongs() async {
        guard librarySongs.isEmpty, let library = container?.libraryService else { return }
        isLoadingLibrary = true
        defer { isLoadingLibrary = false }
        let pageSize = 150
        if let raw = try? await library.allSongs(offset: 0, count: pageSize) {
            librarySongs = raw.map { DisplayableSong(from: $0) }
            libraryOffset = raw.count
            hasMoreLibrarySongs = raw.count >= pageSize
        } else if let random = try? await library.randomSongs(size: 60) {
            librarySongs = random.map { DisplayableSong(from: $0) }
            hasMoreLibrarySongs = false
        }
    }

    private func loadMoreLibrarySongs() async {
        guard !isLoadingLibrary, hasMoreLibrarySongs, let library = container?.libraryService else { return }
        isLoadingLibrary = true
        defer { isLoadingLibrary = false }
        let pageSize = 150
        if let raw = try? await library.allSongs(offset: libraryOffset, count: pageSize) {
            librarySongs.append(contentsOf: raw.map { DisplayableSong(from: $0) })
            libraryOffset += raw.count
            hasMoreLibrarySongs = raw.count >= pageSize
        } else {
            hasMoreLibrarySongs = false
        }
    }

    private func loadPlaylists() async {
        guard playlists.isEmpty, let library = container?.libraryService else { return }
        isLoadingPlaylists = true
        defer { isLoadingPlaylists = false }
        if let list = try? await library.playlists() {
            playlists = list
        }
    }

    private func enqueue(_ song: DisplayableSong, playNext: Bool) {
        guard let jam else { return }
        actedIds.insert(song.id)
        Task { await jam.requestAddSongs([song], playNext: playNext) }
    }

    private func suggest(_ song: DisplayableSong) {
        guard let jam else { return }
        actedIds.insert(song.id)
        Task { await jam.requestSuggestSongs([song]) }
    }
}

private struct JamPlaylistSongsView: View {
    @Environment(\.appContainer) private var container
    let playlist: Playlist
    let canAddDirectly: Bool
    @Binding var actedIds: Set<String>

    @State private var songs: [DisplayableSong] = []
    @State private var isLoading = true

    private var jam: JamBridgeSessionManager? { container?.jamSessionManager }

    var body: some View {
        List {
            if isLoading {
                HStack { Spacer(); ProgressView(); Spacer() }
            } else if songs.isEmpty {
                ContentUnavailableView("Playlist vacía", systemImage: "music.note.list")
            } else {
                Section {
                    Button {
                        addAll()
                    } label: {
                        Label(
                            canAddDirectly ? "Agregar toda la playlist (\(songs.count))" : "Sugerir canciones (\(min(songs.count, 20)))",
                            systemImage: canAddDirectly ? "text.append" : "lightbulb.fill"
                        )
                        .foregroundStyle(Color.cassetteAccent)
                    }
                }
                Section {
                    ForEach(songs) { song in
                        HStack(spacing: 10) {
                            CoverArtView(id: song.coverArtId ?? song.id, size: 40)
                                .frame(width: 40, height: 40)
                                .clipShape(RoundedRectangle(cornerRadius: 6))
                            VStack(alignment: .leading, spacing: 2) {
                                Text(song.title).font(.subheadline).lineLimit(1)
                                Text(song.artist ?? "").font(.caption).foregroundStyle(.secondary).lineLimit(1)
                            }
                            Spacer()
                            if actedIds.contains(song.id) {
                                Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                            } else if canAddDirectly {
                                Menu {
                                    Button {
                                        actedIds.insert(song.id)
                                        Task { await jam?.requestAddSongs([song], playNext: true) }
                                    } label: {
                                        Label("Reproducir siguiente", systemImage: "text.insert")
                                    }
                                    Button {
                                        actedIds.insert(song.id)
                                        Task { await jam?.requestAddSongs([song], playNext: false) }
                                    } label: {
                                        Label("Agregar a la cola", systemImage: "text.append")
                                    }
                                } label: {
                                    Image(systemName: "plus.circle.fill")
                                        .font(.title3)
                                        .foregroundStyle(Color.cassetteAccent)
                                }
                                .buttonStyle(.plain)
                            } else {
                                Button {
                                    actedIds.insert(song.id)
                                    Task { await jam?.requestSuggestSongs([song]) }
                                } label: {
                                    Image(systemName: "lightbulb.circle.fill")
                                        .font(.title3)
                                        .foregroundStyle(.orange)
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                }
            }
        }
        .navigationTitle(playlist.name)
        .task {
            guard let library = container?.libraryService else { return }
            isLoading = true
            defer { isLoading = false }
            if let detail = try? await library.playlist(id: playlist.id) {
                songs = (detail.entry ?? []).map { DisplayableSong(from: $0) }
            }
        }
    }

    private func addAll() {
        guard let jam, !songs.isEmpty else { return }
        let batch = Array(songs.prefix(canAddDirectly ? 100 : 20))
        for s in batch { actedIds.insert(s.id) }
        Task {
            if canAddDirectly {
                await jam.requestAddSongs(batch, playNext: false)
            } else {
                await jam.requestSuggestSongs(batch)
            }
        }
    }
}
