import SwiftUI

/// Use the same acknowledged adult, device owner, profile epoch and PIN gate as the guide.
@MainActor private struct CinemaIntroViewer: Equatable {
    let guide: AdvisoryViewer
    let key: String

    static var current: Self? {
        guard let guide = AdvisoryViewer.current, case .native(let binding?) = guide.target else { return nil }
        return Self(guide: guide, key: CinemaIntro.Preferences.key(profile: binding.profileID, stamp: guide.grant.stamp))
    }

    var preferences: CinemaIntro.Preferences {
        CinemaIntro.Preferences.read(UserDefaults.standard.data(forKey: key))
    }

    func save(_ value: CinemaIntro.Preferences, replacing old: CinemaIntro.Preferences) -> Bool {
        guard self == Self.current, preferences == old, let bytes = try? JSONEncoder().encode(value) else { return false }
        VortXSyncManager.suppressHousekeeping { UserDefaults.standard.set(bytes, forKey: self.key) }
        return self == Self.current && preferences == value
    }
}

struct CinemaIntroSettings: View {
    @ObservedObject private var profiles = ProfileStore.shared
    @ObservedObject private var sync = VortXSyncManager.shared
    @ObservedObject private var feedback = RecommendationFeedback.shared

    var body: some View {
        if let viewer = CinemaIntroViewer.current {
            Controls(viewer: viewer).id(viewer.key)
        }
    }

    private struct Controls: View {
        let viewer: CinemaIntroViewer
        @State private var options = CinemaIntro.Preferences()
        @State private var failed = false

        private func choice(_ field: WritableKeyPath<CinemaIntro.Preferences, Bool>) -> Binding<Bool> {
            Binding(get: { options[keyPath: field] }, set: { value in
                var updated = options
                updated[keyPath: field] = value
                failed = !viewer.save(updated, replacing: options)
                options = viewer == CinemaIntroViewer.current ? viewer.preferences : .init()
            })
        }

        var body: some View {
            VStack(alignment: .leading, spacing: Theme.Space.md) {
                Toggle("Cinema intro", isOn: choice(\.enabled))
                Text("Show a short, skippable intro when you choose Watch for a movie. Resuming skips it. Only for this profile on this device.")
                    .font(.callout).foregroundStyle(Theme.Palette.textSecondary)
                if options.enabled {
                    Toggle("Ratings and advisories", isOn: choice(\.ratings))
                    Toggle("Film facts", isOn: choice(\.facts))
                    if RemoteConfig.snapshot.isFeatureOn("trailers", default: true) {
                        Toggle("Offer a trailer preview", isOn: choice(\.trailer))
                        if options.trailer {
                            Text("A silent preview plays for up to 15 seconds only when you select it.")
                                .font(.callout).foregroundStyle(Theme.Palette.textSecondary)
                        }
                    }
                    if !options.ratings && !options.facts && !options.trailer {
                        Text("Choose an item to show an intro.").font(.callout)
                    }
                }
                if failed { Text("Couldn’t save your cinema intro. Check the active profile and try again.") }
            }
            .foregroundStyle(Theme.Palette.textPrimary)
            .tint(Theme.Palette.accent)
            #if os(tvOS)
            .toggleStyle(.switch)
            .focusSection()
            #endif
            .onAppear { options = viewer.preferences }
        }
    }
}

/// The title and original Watch choice remain in memory only. No source is
/// resolved, renewed, primed or handed to a player until the intro finishes.
@MainActor struct CinemaIntroSession: Identifiable {
    let id = UUID()
    let intro: CinemaIntro
    let source: CoreStream
    let early: SourceListModel.EarlyWatch?
    let launch: @MainActor (Self) -> Void
    let restoreFocus: @MainActor () -> Void
    private let viewer: CinemaIntroViewer
    private let preferences: CinemaIntro.Preferences
    private let guideData: Data?
    private let item: CoreMetaItem
    private let provider: String
    private let target: MetaLoadTarget
    private let receipt: SourceListModel.PlaybackReceipt?
    private let origin: SourceOrigin
    private let savedRelease: LastStreamStore.Entry?
    private let list: SourceListModel
    private let routeIsCurrent: @MainActor () -> Bool

    /// Fast opt-out before gathering any playback state. The full viewer gate is
    /// checked again when the session is created and at every handoff.
    static var optedIn: Bool {
        guard let viewer = RecommendationFeedback.shared.viewer, case .native(let binding?) = viewer.target else { return false }
        let key = CinemaIntro.Preferences.key(profile: binding.profileID, stamp: viewer.stamp)
        return CinemaIntro.Preferences.read(UserDefaults.standard.data(forKey: key)).enabled
    }

    init?(entry: CinemaIntro.Entry, source: CoreStream, early: SourceListModel.EarlyWatch?,
          list: SourceListModel, pin: ResolvedPin?, rating: Double?,
          routeIsCurrent: @escaping @MainActor () -> Bool,
          restoreFocus: @escaping @MainActor () -> Void,
          launch: @escaping @MainActor (Self) -> Void) {
        let core = CoreBridge.shared
        guard entry.eligible, !source.isYouTubeTrailer, source.mediaServerPlaybackURL == nil,
              source.mediaServerSelectionID == nil, !core.playerActive, !FullscreenPlaybackGate.shared.playerActive,
              !WatchPartyLobby.shared.connected, let viewer = CinemaIntroViewer.current else { return nil }
        let preferences = viewer.preferences
        guard preferences.enabled, routeIsCurrent(),
              let target = core.currentMetaLoadTarget, target.metaID.utf8.elementsEqual(entry.titleID.utf8),
              let details = core.metaDetails, let item = details.advisoryMetadata,
              let provider = details.selectedEpisodeProvider, !provider.isEmpty,
              let intro = CinemaIntro(preferences: preferences, entry: entry, item: item,
                                      guide: preferences.ratings ? viewer.guide.read() : nil, enrichedIMDb: rating,
                                      trailersAllowed: RemoteConfig.snapshot.isFeatureOn("trailers", default: true)),
              let origin = SourceOrigin.current(for: source, clicked: nil, groups: list.groups) else { return nil }
        let receipt = early == nil ? list.playbackReceipt(pin: pin) : nil
        if let early {
            guard early.stream == source else { return nil }
        } else {
            guard receipt != nil, list.best == source else { return nil }
        }
        self.viewer = viewer
        self.preferences = preferences
        guideData = preferences.ratings ? UserDefaults.standard.data(forKey: viewer.guide.key) : nil
        self.item = item
        self.provider = provider
        self.target = target
        self.intro = intro
        self.source = source
        self.origin = origin
        savedRelease = LastStreamStore.entry(for: item.id, profileID: ProfileStore.shared.activeID)
        self.early = early
        self.receipt = receipt
        self.list = list
        self.routeIsCurrent = routeIsCurrent
        self.restoreFocus = restoreFocus
        self.launch = launch
    }

    var choicesAreCurrent: Bool {
        guard viewer.preferences == preferences else { return false }
        return !preferences.ratings || UserDefaults.standard.data(forKey: viewer.guide.key) == guideData
    }

    var current: Bool {
        let core = CoreBridge.shared
        guard routeIsCurrent(), !core.playerActive, !FullscreenPlaybackGate.shared.playerActive,
              !WatchPartyLobby.shared.connected, viewer == CinemaIntroViewer.current, choicesAreCurrent,
              core.currentMetaLoadTarget == target, let details = core.metaDetails,
              details.selectedEpisodeProvider == provider,
              details.advisoryMetadata?.hasSamePresentation(as: item) == true else { return false }
        return true
    }

    func sourceIsCurrent(pin: ResolvedPin?, now: Date = Date()) -> Bool {
        if let raw = source.url, let url = URL(string: raw), let expiry = VideoDelivery.expiry(url),
           expiry <= now { return false }
        guard savedRelease == LastStreamStore.entry(for: item.id, profileID: ProfileStore.shared.activeID),
              SourceOrigin.current(for: source, clicked: origin, groups: list.groups) == origin else { return false }
        if let early { return list.admittedEarlyWatchOrigin(source, offer: early, pin: pin) == origin }
        guard let receipt else { return false }
        return list.best == source && list.playbackReceiptIsCurrent(receipt, pin: pin)
    }
}

extension View {
    func cinemaIntroCover(_ session: Binding<CinemaIntroSession?>, routeID: String) -> some View {
        modifier(CinemaIntroCover(session: session, routeID: routeID))
    }
}

private struct CinemaIntroCover: ViewModifier {
    @Binding var session: CinemaIntroSession?
    let routeID: String
    @Environment(\.scenePhase) private var phase
    @Environment(\.engineObservationActive) private var visible

    func body(content: Content) -> some View {
        content
            .trailerAutoplayCovered(session != nil)
            .disabled(session != nil)
            .accessibilityHidden(session != nil)
            .overlay {
                if let active = session {
                    CinemaIntroScreen(session: active, isPresented: {
                        session?.id == active.id && phase == .active && visible
                    }, finish: { play in
                        guard session?.id == active.id else { return }
                        session = nil
                        if play, phase == .active, visible, active.current { active.launch(active) }
                        else { active.restoreFocus() }
                    })
                    .id(active.id)
                }
            }
            .onValueChange(of: phase) { if $0 != .active { session = nil } }
            .onValueChange(of: visible) { if !$0 { session = nil } }
            .onValueChange(of: routeID) { _ in session = nil }
            .onDisappear { session = nil }
    }
}

private struct CinemaIntroScreen: View {
    let session: CinemaIntroSession
    let isPresented: @MainActor () -> Bool
    let finish: @MainActor (Bool) -> Void
    @ObservedObject private var profiles = ProfileStore.shared
    @ObservedObject private var sync = VortXSyncManager.shared
    @ObservedObject private var feedback = RecommendationFeedback.shared
    @ObservedObject private var party = WatchPartyLobby.shared
    @ObservedObject private var gate = FullscreenPlaybackGate.shared
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver
    #if os(iOS)
    @Environment(\.horizontalSizeClass) private var widthClass
    @Environment(\.verticalSizeClass) private var heightClass
    @Environment(\.dynamicTypeSize) private var textSize
    #endif
    @Environment(\.scenePhase) private var phase
    @FocusState private var skipFocused: Bool
    @AccessibilityFocusState private var reading: CinemaIntro.Stage?
    @State private var intro: CinemaIntro
    @State private var previewURL: URL?

    init(session: CinemaIntroSession, isPresented: @escaping @MainActor () -> Bool, finish: @escaping @MainActor (Bool) -> Void) {
        self.session = session
        self.isPresented = isPresented
        self.finish = finish
        _intro = State(initialValue: session.intro)
    }

    private var current: Bool { phase == .active && isPresented() && session.current }

    var body: some View {
        let stage = intro.stage
        let active = current
        VStack(spacing: Theme.Space.md) {
            if active {
                presentation(stage)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .accessibilityElement(children: .combine)
                    .accessibilityFocused($reading, equals: stage)
                actions(stage)
            }
        }
        .padding(.horizontal, Theme.Space.screenInset)
        .padding(.vertical, Theme.Space.md)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .foregroundStyle(Theme.Palette.textPrimary)
        .background {
            Theme.Palette.canvas.ignoresSafeArea()
            RadialGradient(colors: [Theme.Palette.accent.opacity(0.11), .clear],
                           center: .top, startRadius: 0, endRadius: 540).ignoresSafeArea()
        }
        .contentShape(Rectangle())
        .privacySensitive()
        .accessibilityAddTraits(.isModal)
        .accessibilityAction(.escape) { send(.back) }
        #if os(tvOS)
        .defaultFocus($skipFocused, true)
        .onPlayPauseCommand { send(.skip) }
        .onExitCommand { send(.back) }
        #endif
        .onReceive(NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification)
            .receive(on: DispatchQueue.main)) { _ in
            if !session.choicesAreCurrent { send(.back) }
        }
        .onReceive(gate.$activePlayers) { if $0 > 0 { send(.back) } }
        .onValueChange(of: active) { if !$0 { send(.back) } }
        .task(id: stage) {
            guard !Task.isCancelled, intro.stage == stage else { return }
            guard current else { send(.back); return }
            if stage == .card(0) || stage == .loading { skipFocused = true }
            if voiceOver { reading = stage }
            let seconds = intro.duration(voiceOver: voiceOver)
            guard seconds > 0 else { return }
            do { try await Task.sleep(for: .seconds(seconds)) } catch { return }
            guard !Task.isCancelled else { return }
            send(.elapsed(stage))
        }
    }

    private var actionLayout: AnyLayout {
        #if os(iOS)
        if (widthClass == .compact && heightClass != .compact) || textSize.isAccessibilitySize {
            return AnyLayout(VStackLayout(spacing: Theme.Space.sm))
        }
        #endif
        return AnyLayout(HStackLayout(spacing: Theme.Space.sm))
    }

    private func actions(_ stage: CinemaIntro.Stage) -> some View {
        actionLayout {
            Button { send(.skip) } label: { Label("Skip intro", systemImage: "forward.end.fill") }
                .buttonStyle(PrimaryActionStyle())
                .focused($skipFocused)
                .accessibilityHint("Start the movie now.")
                #if !os(tvOS)
                .keyboardShortcut(.defaultAction)
                #endif
            HStack(spacing: Theme.Space.sm) {
                if case .card = stage, intro.trailer != nil {
                    Button { send(.trailer) } label: { Label("Preview trailer", systemImage: "movieclapper") }
                        .buttonStyle(ChipButtonStyle())
                }
                Button { send(.back) } label: { Text("Back") }
                    .buttonStyle(ChipButtonStyle())
                    .accessibilityHint("Return to details without playing.")
                    #if !os(tvOS)
                    .keyboardShortcut(.cancelAction)
                    #endif
            }
        }
    }

    @ViewBuilder private func presentation(_ stage: CinemaIntro.Stage) -> some View {
        switch stage {
        case .card(let index):
            let card = intro.cards[index]
            VStack(spacing: Theme.Space.md) {
                HStack(spacing: Theme.Space.xs) {
                    ForEach(intro.cards.indices, id: \.self) { position in
                        Capsule().fill(position == index ? Theme.Palette.accent : Theme.Palette.textSecondary.opacity(0.3))
                            .frame(width: 36, height: 4)
                    }
                }.accessibilityHidden(true)
                ViewThatFits(in: .vertical) {
                    cardBody(card).fixedSize(horizontal: false, vertical: true)
                    ScrollView { cardBody(card) }
                }
            }
        case .loading, .playing:
            ZStack {
                if let previewURL {
                    CinemaIntroPreview(url: previewURL, event: send)
                        .opacity(stage == .playing ? 1 : 0)
                }
                if stage == .loading {
                    ProgressView("Preparing trailer…")
                        .task { await resolveTrailer() }
                }
            }
        case .unavailable:
            Text("Trailer unavailable").font(.title2)
        case .finished:
            EmptyView()
        }
    }

    private func cardBody(_ card: CinemaIntro.Card) -> some View {
        VStack(spacing: Theme.Space.md) {
            switch card {
            case let .ratings(certificate, imdb, advisory):
                Text("Ratings and advisories").font(.headline).accessibilityAddTraits(.isHeader)
                HStack(spacing: Theme.Space.lg) {
                    if let certificate {
                        Text(verbatim: certificate).font(.largeTitle.bold())
                            .padding(.horizontal, Theme.Space.md)
                            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(lineWidth: 2))
                    }
                    if let imdb {
                        Label {
                            Text(verbatim: "IMDb " + (Double(imdb) / 10).formatted(.number.precision(.fractionLength(1))) + "/10")
                        } icon: { Image(systemName: "star.fill") }
                        .font(.title2.weight(.semibold))
                    }
                }
                if let advisory { Text(verbatim: advisory.summary).font(.body) }
            case let .facts(year, minutes):
                Text("Film facts").font(.headline).accessibilityAddTraits(.isHeader)
                if let year {
                    Text("Release year").font(.callout).foregroundStyle(Theme.Palette.textSecondary)
                    Text(verbatim: String(year)).font(.largeTitle.bold().monospacedDigit())
                }
                if let minutes {
                    Text("Running time").font(.callout).foregroundStyle(Theme.Palette.textSecondary)
                    Text(Duration.seconds(minutes * 60).formatted(.units(allowed: [.hours, .minutes], width: .abbreviated)))
                        .font(.title.bold().monospacedDigit())
                }
            case .preview:
                Label("Watch a silent trailer preview?", systemImage: "movieclapper")
                    .font(.title2.bold())
            }
        }
        .multilineTextAlignment(.center)
        .frame(maxWidth: 780)
    }

    private func send(_ event: CinemaIntro.Event) {
        guard isPresented() else { return }
        let accepted = event == .back || current
        let action = intro.send(accepted ? event : .back)
        switch action {
        case .play: finish(true)
        case .cancel: finish(false)
        case .resolve, .none: break
        }
    }

    /// Resolution starts only after a separate explicit press. Use the same direct-file
    /// guard and native fallback as the title's full trailer, with no movie credentials.
    private func resolveTrailer() async {
        guard !Task.isCancelled, intro.stage == .loading, previewURL == nil else { return }
        guard current, let request = intro.trailer,
              RemoteConfig.snapshot.isFeatureOn("trailers", default: true) else { send(.failed); return }
        if let direct = request.directURL {
            let allowed = await AddonURLGuard.validate(direct, access: .publicNetwork) == nil
            guard !Task.isCancelled, current, intro.stage == .loading else { return }
            if allowed { previewURL = direct; return }
        }
        guard let yt = TrailerRequest.videoID(request.youTubeID) else { send(.failed); return }
        let resolved = await YouTubeDirectResolver.resolve(videoID: yt, maxHeight: 1080)
        guard !Task.isCancelled, current, intro.stage == .loading else { return }
        previewURL = resolved?.videoURL ?? TrailerRequest(title: "", youTubeID: yt, directURL: nil)
            .nativeFullTrailerURL(languageCode: TMDBClient.trailerLanguageBaseCode)
        if previewURL == nil { send(.failed) }
    }
}

private struct CinemaIntroPreview: View {
    let url: URL
    let event: (CinemaIntro.Event) -> Void
    @StateObject private var coordinator = MPVMetalPlayerView.Coordinator()
    @State private var started = false

    var body: some View {
        MPVMetalPlayerView(coordinator: coordinator)
            .play(url)
            .muted(true, loop: false)
            .probeChannel("trailer")
            .onPropertyChange { engine, name, data, token in
                guard engine === coordinator.player, engine.activeLoadToken == token else { return }
                switch name {
                case MPVProperty.timePos:
                    guard !started, let position = data as? PlayerTimePositionEvent,
                          position.transportSettled, position.seconds > 0 else { return }
                    started = true
                    event(.ready)
                case MPVProperty.endFileError: event(.failed)
                case MPVProperty.endFileEof: event(started ? .ended : .failed)
                default: break
                }
            }
            .allowsHitTesting(false)
            .accessibilityLabel("Silent trailer preview")
    }
}
