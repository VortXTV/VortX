import AVFoundation
import SwiftUI
#if !os(tvOS)
import UniformTypeIdentifiers
#endif

@MainActor enum MusicRoomAccess {
    static func allowed(_ viewer: OfflineViewer, additionalAccess: @MainActor () -> Bool = { true }) -> Bool {
        #if os(iOS) && !CINEMA_UI_SMOKE_RENDERER
        let cast = GoogleCastManager.shared.state
        guard !cast.owned, !cast.connecting, !cast.suspended else { return false }
        #endif
        return viewer.currentlyAdmitted && ProfileStore.shared.nativeProfileError == nil &&
            !FullscreenPlaybackGate.shared.playerActive && !CoreBridge.shared.playerActive && !WatchPartyLobby.shared.connected &&
            additionalAccess()
    }
}

#if !os(tvOS)
struct LocalMusicLink: View {
    let viewer: OfflineViewer
    @ObservedObject private var lobby = WatchPartyLobby.shared

    var body: some View {
        if !lobby.connected, MusicRoomAccess.allowed(viewer) {
            NavigationLink { MusicRoom(viewer: viewer) { MusicFilePicker(queue: $0) } } label: {
                Label("Music", systemImage: "music.note.list")
            }
            .buttonStyle(ChipButtonStyle())
        }
    }
}

private struct MusicFilePicker: View {
    let queue: MusicQueue
    @State private var choosing = false
    @State private var ticket = UUID()

    var body: some View {
        Button {
            ticket = queue.ticket
            choosing = true
        } label: { Label("Add audio files", systemImage: "plus.circle") }
        .buttonStyle(ChipButtonStyle())
        .fileImporter(isPresented: $choosing, allowedContentTypes: [.audio], allowsMultipleSelection: true) { [ticket] result in
            guard queue.accepts(ticket) else { return }
            guard case .success(let files) = result else {
                queue.issue = String(localized: "Couldn’t open the selected files.")
                return
            }
            let tracks = files.compactMap(MusicTrack.picked)
            queue.add(tracks, ticket: ticket)
            if tracks.count != files.count {
                queue.issue = String(localized: "Some files were skipped. Choose AAC, AIFF, CAF, FLAC, M4A, MP3 or WAV files.")
            }
        }
    }
}
#endif

struct MusicRoom<Picker: View>: View {
    @StateObject private var queue: MusicQueue
    @Environment(\.scenePhase) private var phase
    @Environment(\.engineObservationActive) private var visible
    private let picker: (MusicQueue) -> Picker

    init(viewer: OfflineViewer, additionalAccess: @escaping @MainActor () -> Bool = { true },
         @ViewBuilder picker: @escaping (MusicQueue) -> Picker) {
        _queue = StateObject(wrappedValue: MusicQueue(allowed: {
            MusicRoomAccess.allowed(viewer, additionalAccess: additionalAccess)
        }))
        self.picker = picker
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Theme.Space.md) {
                Text("Music").font(.title.bold()).accessibilityAddTraits(.isHeader)
                if visible, phase == .active, queue.accepts(queue.ticket) {
                    Text("Play your own audio here. Leaving this screen or switching apps clears the queue.")
                        .foregroundStyle(Theme.Palette.textSecondary)
                    picker(queue).id(queue.ticket)
                    if let issue = queue.issue { Label(issue, systemImage: "exclamationmark.circle") }
                    if !queue.tracks.isEmpty {
                        controls
                        library
                    }
                } else {
                    Text("Return to Library to start a new listening session.")
                }
            }
            .padding(Theme.Space.md)
            .frame(maxWidth: 840, alignment: .leading)
            .frame(maxWidth: .infinity)
        }
        .foregroundStyle(Theme.Palette.textPrimary)
        .background(Theme.Palette.canvas.ignoresSafeArea())
        .privacySensitive()
        .onAppear { queue.setActive(visible && phase == .active) }
        .onDisappear { queue.setActive(false) }
        .onValueChange(of: visible && phase == .active) { queue.setActive($0) }
        .onReceive(FullscreenPlaybackGate.shared.$activePlayers) { if $0 > 0 { queue.clear() } }
        .onReceive(CoreBridge.shared.$playerActive) { if $0 { queue.clear() } }
        .onReceive(WatchPartyLobby.shared.$connected) { if $0 { queue.clear() } }
        #if os(iOS) && !CINEMA_UI_SMOKE_RENDERER
        .onReceive(GoogleCastManager.shared.$state) { if $0.owned || $0.connecting || $0.suspended { queue.clear() } }
        #endif
        .onReceive(ProfileStore.shared.$nativeProfileError) { if $0 != nil { queue.clear() } }
        .onReceive(RecommendationFeedback.shared.$revision.dropFirst()) { _ in queue.tick() }
        .onReceive(NotificationCenter.default.publisher(for: SceneCareAccess.ownerChanged)) { _ in queue.tick() }
        .onReceive(Timer.publish(every: 0.5, on: .main, in: .common).autoconnect()) { _ in
            if !queue.tracks.isEmpty { queue.tick() }
        }
        #if !os(macOS)
        .onReceive(NotificationCenter.default.publisher(for: AVAudioSession.interruptionNotification)
            .receive(on: DispatchQueue.main)) { _ in queue.clear() }
        .onReceive(NotificationCenter.default.publisher(for: AVAudioSession.routeChangeNotification)
            .receive(on: DispatchQueue.main)) { note in
                if note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt ==
                    AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue { queue.clear() }
            }
        #endif
        #if os(tvOS)
        .onPlayPauseCommand { queue.toggle() }
        #else
        .macBackAffordance(reservingSpace: true)
        #endif
    }

    private var controls: some View {
        VStack(spacing: Theme.Space.sm) {
            Text(verbatim: queue.tracks[queue.index].label).font(.headline).lineLimit(2)
            HStack {
                Text(verbatim: PlayerTimeLabelCore.formatMediaTime(queue.position))
                #if os(tvOS)
                ProgressView(value: queue.position, total: max(0.01, queue.duration))
                #else
                Slider(value: Binding(get: { queue.position }, set: queue.seek), in: 0...max(0.01, queue.duration))
                    .accessibilityLabel("Track position")
                    .accessibilityValue(Text(verbatim: PlayerTimeLabelCore.formatMediaTime(queue.position)))
                    .disabled(queue.duration <= 0)
                #endif
                Text(verbatim: PlayerTimeLabelCore.formatMediaTime(queue.duration))
            }.monospacedDigit().environment(\.layoutDirection, .leftToRight)
            HStack {
                Button { queue.move(-1) } label: { Label("Previous track", systemImage: "backward.end.fill") }
                    .disabled(queue.index == 0)
                #if os(tvOS)
                Button { queue.seek(queue.position - 15) } label: { Label("Back 15 seconds", systemImage: "gobackward.15") }
                    .disabled(queue.duration <= 0)
                #endif
                Button(action: queue.toggle) {
                    if queue.loading { Label("Cancel loading", systemImage: "stop.fill") }
                    else if queue.playing { Label("Pause", systemImage: "pause.fill") }
                    else { Label("Play", systemImage: "play.fill") }
                }
                .buttonStyle(ChipButtonStyle(selected: true))
                #if os(tvOS)
                Button { queue.seek(queue.position + 15) } label: { Label("Forward 15 seconds", systemImage: "goforward.15") }
                    .disabled(queue.duration <= 0)
                #endif
                Button { queue.move(1) } label: { Label("Next track", systemImage: "forward.end.fill") }
                    .disabled(queue.index + 1 >= queue.tracks.count)
            }.labelStyle(.iconOnly).buttonStyle(ChipButtonStyle())
            if queue.loading { ProgressView("Loading audio…") }
        }
        .padding(Theme.Space.sm).vortxSettingsCard()
    }

    private var library: some View {
        LazyVStack(alignment: .leading, spacing: Theme.Space.sm) {
            HStack {
                TextField("Search queue", text: $queue.search).autocorrectionDisabled()
                Button("Clear queue", action: queue.clear).buttonStyle(ChipButtonStyle())
            }
            if queue.matches.isEmpty { Text("No matching tracks") }
            ForEach(queue.matches) { track in
                HStack {
                    Button { queue.play(track.id) } label: {
                        Label { Text(verbatim: track.label).lineLimit(2) } icon: { Image(systemName: "music.note") }
                            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                    }
                    .buttonStyle(ChipButtonStyle(selected: queue.tracks.indices.contains(queue.index) && queue.tracks[queue.index].id == track.id))
                    .accessibilityLabel(Text("Play \(track.label)"))
                    Button { queue.remove(track.id) } label: {
                        Image(systemName: "minus.circle")
                            #if os(tvOS)
                            .frame(minWidth: 44, minHeight: 44)
                            #endif
                    }
                    .buttonStyle(ChipButtonStyle())
                    .accessibilityLabel(Text("Remove \(track.label)"))
                }
            }
        }
    }
}
