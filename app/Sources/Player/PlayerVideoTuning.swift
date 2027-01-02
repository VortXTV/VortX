import SwiftUI

/// A viewer must still own the credential and the acknowledged, unrestricted profile.
struct SeekPreviewViewer: Equatable {
    let viewer: RecommendationFeedback.Viewer
    let profile: UUID
    static let changed = Notification.Name("seekPreviewPreferencesChanged")

    @MainActor static func current() -> Self? {
        guard let viewer = RecommendationFeedback.shared.viewer,
              case .native(let binding?) = viewer.target,
              viewer.target.stillOwnsCurrentContext(core: .shared) else { return nil }
        return Self(viewer: viewer, profile: binding.profileID)
    }

    @MainActor var accountPreviewNamespace: String? {
        guard Self.current() == self, case .native(let binding?) = viewer.target,
              case .account(let id) = binding.credential.scope,
              let active = ProfileStore.shared.active, active.id == profile else { return nil }
        var namespace: String?
        VortXSyncManager.suppressHousekeeping {
            namespace = DevicePreviewSlot.namespace(for: id, unrestricted: !active.hasPin && !active.isKids, defaults: .standard)
        }
        return namespace
    }

    @MainActor var options: SeekPreviewOptions {
        guard Self.current() == self else { return .init(density: .off) }
        return SeekPreviewOptions.read(profile: profile, stamp: viewer.stamp)
    }

    @MainActor func update(_ next: SeekPreviewOptions, replacing shown: SeekPreviewOptions) {
        guard Self.current() == self, options == shown, next != shown else { return }
        VortXSyncManager.suppressHousekeeping {
            guard Self.current() == self else { return }
            next.save(profile: profile, stamp: viewer.stamp)
            NotificationCenter.default.post(name: Self.changed, object: nil)
        }
    }
}

struct PlayerVideoVisit: Equatable {
    let viewer: SeekPreviewViewer
    let source: TrickplayCaptureSource
    let session: String
    let sourceGeneration: Int
    let episodeGeneration: Int
}

struct SeekPreviewVisit: Equatable {
    let owner: PlayerVideoVisit
    let options: SeekPreviewOptions
    let window: SeekPreviewWindow
    let edition: HostedScrubPreview.Edition?
    let localFile: String?
    let accountMedia: String?
    let isEpisode: Bool

    @MainActor init?(owner: PlayerVideoVisit?, duration: Double?, isEpisode: Bool, timeline: SkipTimeline, pending: Bool,
                     personal: @autoclosure () -> PlayerSceneCare.Input?, edition: HostedScrubPreview.Edition?,
                     localFile: @autoclosure () -> String? = nil, accountMedia: String? = nil) {
        guard let owner, let duration, duration.isFinite, duration > 0,
              !pending, !timeline.hasIncompleteCache else { return nil }
        let options = owner.viewer.options
        guard options.density != .off else { return nil }
        var ranges: [Range<Double>] = []
        if SceneCareAccess.hasEdits(owner.viewer.viewer.target) {
            guard let input = personal(), input.current,
                  let rules = input.access.store.read(input.title) else { return nil }
            if rules.enabled {
                ranges += rules.spans.map { Double($0.start)..<Double($0.end) }
            }
        }
        self.owner = owner
        self.options = options
        guard let window = SeekPreviewWindow(duration: duration, timeline: timeline, pending: pending,
                                             personal: ranges) else { return nil }
        self.window = window
        self.edition = edition
        self.isEpisode = isEpisode
        self.accountMedia = accountMedia
        self.localFile = edition == nil && !window.hasHiddenScenes ? localFile() : nil
    }
}

extension SeekPreviewOptions {
    static var availableDelays: [Delay] {
        #if os(tvOS)
        Delay.allCases.filter { $0 != .long }
        #else
        Delay.allCases
        #endif
    }

    var delayMilliseconds: Int {
        #if os(tvOS)
        delay.milliseconds(tv: true)
        #else
        delay.milliseconds(tv: false)
        #endif
    }

    static func delayLabel(_ delay: Delay) -> String {
        delay == .instant ? String(localized: "Instant") : String(localized: "\(delay.rawValue) ms")
    }

    static func densityLabel(_ value: Density) -> String {
        let name = String(localized: LocalizedStringResource(stringLiteral: value.label))
        guard let seconds = value.interval(defaultSeconds: RemoteConfig.snapshot.captureIntervalSecs) else { return name }
        return name + " · " + String(localized: "\(seconds.formatted()) s")
    }
}

struct SeekPreviewSettings: View {
    @State private var shown: SeekPreviewViewer?
    @State private var options = SeekPreviewOptions()
    @ObservedObject private var profiles = ProfileStore.shared

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Theme.Space.md) {
                Text("Seek previews").screenTitleStyle()
                if let shown, profiles.activeID == shown.profile, shown == SeekPreviewViewer.current() {
                    Text("Preview density").font(Theme.Typography.cardTitle)
                    Text("Save a frame at this interval while watching. Off hides previews and stops new captures for this profile on this device.")
                    Text("Scrub to preview any part of a video, even on your first watch. Hidden scenes, credits and episode previews stay hidden.")
                    ForEach(SeekPreviewOptions.Density.allCases, id: \.self) { density in
                        choice(SeekPreviewOptions.densityLabel(density), selected: density == options.density,
                               next: .init(density: density, delay: options.delay))
                    }
                    if options.density != .off {
                        Text("Preview delay").font(Theme.Typography.cardTitle)
                        Text("Wait here before showing the picture at a new position. The seek time updates immediately.")
                        ForEach(SeekPreviewOptions.availableDelays, id: \.self) { delay in
                            choice(SeekPreviewOptions.delayLabel(delay), selected: delay.rawValue == options.delayMilliseconds,
                                   next: .init(density: options.density, delay: delay))
                        }
                    }
                    Button("Reset seek previews") { save(SeekPreviewOptions(), for: shown) }
                        .buttonStyle(ChipButtonStyle(selected: false))
                } else {
                    Text("Choose an unrestricted profile to change seek previews.")
                }
            }
            .foregroundStyle(Theme.Palette.textPrimary)
            .frame(maxWidth: 760, alignment: .leading)
            .padding(.horizontal, Theme.Space.screenInset)
            .padding(.vertical, Theme.Space.xl)
        }
        .background(Theme.Palette.canvas.ignoresSafeArea())
        .onAppear { shown = SeekPreviewViewer.current(); options = shown?.options ?? .init(density: .off) }
        .onDisappear { shown = nil }
    }

    private func choice(_ label: String, selected: Bool, next: SeekPreviewOptions) -> some View {
        let viewer = shown
        return Button {
            if let viewer { save(next, for: viewer) }
        } label: {
            HStack {
                Text(label)
                Spacer()
                if selected { Image(systemName: "checkmark").accessibilityHidden(true) }
            }
            .frame(minHeight: 44)
        }
        .buttonStyle(ChipButtonStyle(selected: selected))
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func save(_ next: SeekPreviewOptions, for viewer: SeekPreviewViewer) {
        viewer.update(next, replacing: options)
        options = viewer.options
    }
}

#if !os(tvOS)
struct SessionPictureControls: View {
    @ObservedObject var picture: SessionPicture
    let shown: SessionPicture.Target
    let current: @MainActor () -> SessionPicture.Target?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Picture for this video").font(.headline)
            ForEach(PlaybackPicture.Preset.allCases, id: \.self) { preset in
                let selected = picture.selection?.preset == preset
                Button {
                    picture.apply(preset.values, to: shown, current: current())
                } label: {
                    HStack {
                        Text(String(localized: LocalizedStringResource(stringLiteral: preset.rawValue)))
                        Spacer()
                        if selected { Image(systemName: "checkmark").accessibilityHidden(true) }
                    }
                    .padding(.horizontal).frame(minHeight: 44)
                    .background(.white.opacity(selected ? 0.2 : 0.08), in: RoundedRectangle(cornerRadius: 10))
                }
                .buttonStyle(.plain)
                .disabled(picture.selection == nil && preset != .original)
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
            if picture.selection != nil {
                ForEach(PlaybackPicture.Channel.allCases, id: \.self) { field in
                    adjustment(field)
                }
            }
            if picture.failed {
                Text("The player couldn’t update the picture. Choose Original to reset.").font(.subheadline)
            }
        }
        .foregroundStyle(.white)
        .padding()
    }

    private func adjustment(_ field: PlaybackPicture.Channel) -> some View {
        let name = String(localized: LocalizedStringResource(stringLiteral: field.label))
        let value = Binding<Double>(get: { Double(picture.selection?[field] ?? 0) }, set: { amount in
            guard amount.isFinite, var next = picture.selection else { return }
            next[field] = Int(min(30, max(-30, amount)).rounded())
            picture.apply(next, to: shown, current: current())
        })
        return VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text(name)
                Spacer()
                Text(Int(value.wrappedValue).formatted()).monospacedDigit()
            }
            .accessibilityHidden(true)
            Slider(value: value, in: -30...30, step: 1) { Text(name) }
                .frame(minHeight: 44)
                .accessibilityValue(Text(Int(value.wrappedValue).formatted()))
        }
    }
}
#endif
