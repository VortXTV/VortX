import AVFAudio
import SwiftUI

/// Only the primary, locally picked presentation can supply the timed text.
@MainActor struct CaptionVoiceFile {
    struct Identity: Equatable {
        let scope: CaptionReadingSession.Scope
        let presentation: UUID
        let revision: UInt64
        let selection: UInt64
        let primary: Int
        let key: String
        let base: SubtitleMountBase
        let language: String
    }
    let identity: Identity
    let read: SubtitleTimingCueSource
    let offsetMs: Int64
    let player: any PlayerEngine

    init?(scope: CaptionReadingSession.Scope?, player: (any PlayerEngine)?, timing: SubtitleTimingCoordinator,
          presentation: UUID, language: String, title: String?) {
        guard let scope, let player, let file = timing.voiceSource, player.activeLoadToken == scope.load,
              ObjectIdentifier(player) == scope.engine, let revision = player.subtitleAlignmentRevision,
              let selection = player.replaySubtitleRevision, player.replayPrimaryID >= 0,
              !CaptionVoicePlayback.music(title ?? ""), PlaybackProblemViewer.inPlayer(player),
              player.replayEligible, CaptionReadingSession.eligible(scope.viewer) else { return nil }
        identity = Identity(scope: scope, presentation: presentation, revision: revision,
                            selection: selection, primary: player.replayPrimaryID, key: file.key,
                            base: file.base, language: language)
        read = file.read
        offsetMs = file.offsetMs
        self.player = player
    }
}

@MainActor final class CaptionVoiceSession: ObservableObject {
    struct Request: Identifiable {
        let id = UUID()
        let file: CaptionVoiceFile
        let voices: [CaptionVoiceChoice]
        let permits: @Sendable () -> Bool
    }
    struct Sound: Equatable {
        let playing: Bool
        let rate: Double
        let volume: Double
    }
    @Published var picker: Request?
    @Published private(set) var active: Request?
    private var playback: CaptionVoicePlayback?
    private var catalog: [CaptionVoiceChoice]?
    private var voice: CaptionVoiceChoice?
    private var loading: Task<Void, Never>?

    // Only built-in Apple identifiers enumerated on this device. Never ask for
    // Personal Voice access or let a default language select a fallback.
    private static func choice(_ voice: AVSpeechSynthesisVoice) -> CaptionVoiceChoice? {
        if #available(iOS 17, tvOS 17, macOS 14, *),
           !voice.voiceTraits.isDisjoint(with: [.isPersonalVoice, .isNoveltyVoice]) { return nil }
        let row = CaptionVoiceChoice(id: voice.identifier, name: voice.name, language: voice.language)
        return row.compatible(with: "") ? row : nil
    }

    private static func installed(_ row: CaptionVoiceChoice) -> AVSpeechSynthesisVoice? {
        guard let voice = AVSpeechSynthesisVoice(identifier: row.id), choice(voice) == row else { return nil }
        return voice
    }

    func voicesChanged() {
        catalog = nil
        if let voice, Self.installed(voice) == nil { stop() }
        if picker != nil { picker = nil }
        objectWillChange.send()
    }

    func action(for file: CaptionVoiceFile?) -> (title: String, detail: String, perform: @MainActor () -> Void)? {
        if let voice {
            return (String(localized: "Stop reading aloud"), voice.name, { [weak self] in self?.stop() })
        }
        guard let file else { return nil }
        if catalog == nil {
            catalog = AVSpeechSynthesisVoice.speechVoices().compactMap(Self.choice).sorted {
                ($0.language, $0.name) < ($1.language, $1.name)
            }
        }
        let rows = catalog?.filter { $0.compatible(with: file.identity.language) } ?? []
        guard !rows.isEmpty else { return nil }
        return (String(localized: "Read subtitles aloud"), "›", { [weak self] in
            let scope = file.identity.scope
            guard let self, let lifetime = file.player.captureSubtitleContributionLoad(for: scope.load),
                  let epoch = LegacyWatchOwnership.captureApplicationEpoch(),
                  let access = CoreBridge.shared.captureNativePlaybackReadCapability(scope.viewer) else { return }
            picker = Request(file: file, voices: rows, permits: {
                lifetime.isCurrent && LegacyWatchOwnership.applicationEpochIsCurrent(epoch) && access.isCurrent()
            })
        })
    }

    func stop() {
        guard loading != nil || playback != nil || active != nil || picker != nil || voice != nil else { return }
        loading?.cancel()
        loading = nil
        playback?.retire()
        playback = nil
        voice = nil
        active = nil
        picker = nil
    }

    func interrupt() { playback?.interrupt() }

    func choose(_ choice: CaptionVoiceChoice, request: Request, current: @escaping @MainActor () -> CaptionVoiceFile?,
                unavailable: @escaping @MainActor () -> Void) {
        guard picker?.id == request.id, request.permits(), current()?.identity == request.file.identity,
              request.voices.contains(choice), Self.installed(choice) != nil else {
            stop(); unavailable(); return
        }
        picker = nil
        voice = choice
        active = request
        let read = request.file.read
        loading = Task { [weak self] in
            let job = Task.detached(priority: .userInitiated) { request.permits() ? read() : nil }
            let cues = await withTaskCancellationHandler { await job.value } onCancel: { job.cancel() }
            guard !Task.isCancelled, let self, active?.id == request.id else { return }
            loading = nil
            guard request.permits(), current()?.identity == request.file.identity else { stop(); return }
            let synthesizer = AVSpeechSynthesizer()
            #if os(iOS) || os(tvOS)
            // Share the player's configured session. Do not activate, duck or change its category.
            synthesizer.usesApplicationAudioSession = true
            #endif
            playback = CaptionVoicePlayback(cues: cues ?? [], speak: { text, rate, volume in
                guard let voice = Self.installed(choice), request.permits() else { return false }
                let utterance = AVSpeechUtterance(string: text)
                utterance.voice = voice
                utterance.rate = min(AVSpeechUtteranceMaximumSpeechRate,
                                     max(AVSpeechUtteranceMinimumSpeechRate, AVSpeechUtteranceDefaultSpeechRate * Float(rate)))
                utterance.volume = Float(volume)
                synthesizer.speak(utterance)
                return true
            }, stop: { synthesizer.stopSpeaking(at: .immediate) })
            if playback == nil { stop(); unavailable() }
        }
    }

    func validate(_ file: CaptionVoiceFile?) {
        guard let request = active ?? picker else { return }
        guard request.permits(), file?.identity == request.file.identity else { stop(); return }
        if file?.player.replayReady != true || file?.player.replayMute != false { interrupt() }
    }

    func sample(file: CaptionVoiceFile?, sound: Sound, seconds: Double, visible: (String) -> Bool) -> Bool {
        validate(file)
        guard let playback, let file, file.player.replayReady, file.player.replayMute == false,
              sound.playing, seconds.isFinite, (0...604800).contains(seconds) else { interrupt(); return true }
        let played = playback.sample(positionMs: Int64(seconds * 1000), offsetMs: file.offsetMs,
                                     rate: sound.rate, volume: sound.volume, visible: visible)
        if !played { stop() }
        return played
    }
}

@MainActor struct CaptionVoiceControls: View {
    @ObservedObject var session: CaptionVoiceSession
    let current: @MainActor () -> CaptionVoiceFile?
    let sound: CaptionVoiceSession.Sound
    let unavailable: @MainActor () -> Void
    @Environment(\.scenePhase) private var phase

    var body: some View {
        Color.clear.frame(width: 0, height: 0).accessibilityHidden(true)
            .sheet(item: $session.picker) { request in
                VStack(alignment: .leading, spacing: 16) {
                    HStack {
                        Text("Read subtitles aloud").font(.title2.bold()).accessibilityAddTraits(.isHeader)
                        Spacer()
                        Button("Cancel") { session.stop() }
                            #if !os(tvOS)
                            .keyboardShortcut(.cancelAction)
                            #endif
                    }
                    Text("Choose a voice for the subtitle language. Reading stays on this device and ends with this playback.")
                        .font(.callout).foregroundStyle(.secondary)
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 12) {
                            ForEach(request.voices) { choice in
                                Button {
                                    guard phase == .active else { session.stop(); return }
                                    session.choose(choice, request: request, current: current, unavailable: unavailable)
                                } label: {
                                    Text(verbatim: choice.name + " · " + choice.language)
                                        .frame(maxWidth: .infinity, alignment: .leading).padding(.vertical, 8)
                                        .contentShape(Rectangle())
                                }
                            }
                        }.padding()
                    }
                }
                .padding()
                .vortxDialogSurface()
            }
            .onValueChange(of: phase) { if $0 != .active { session.stop() } }
            .onValueChange(of: sound) { _ in session.interrupt() }
            .onDisappear { if session.active != nil { session.stop() } }
            .task(id: session.active?.id ?? session.picker?.id) {
                // A paused player can also lose its viewer, selection or route.
                while !Task.isCancelled, session.active != nil || session.picker != nil {
                    session.validate(current())
                    do { try await Task.sleep(for: .milliseconds(200)) } catch { return }
                }
            }
            .task {
                if #available(iOS 17, tvOS 17, macOS 14, *) {
                    for await _ in NotificationCenter.default.notifications(named: AVSpeechSynthesizer.availableVoicesDidChangeNotification) {
                        if Task.isCancelled { return }
                        session.voicesChanged()
                    }
                }
            }
    }
}
