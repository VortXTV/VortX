import SwiftUI

/// A choice between a few options, drawn as VortX chips so the selection carries the chosen accent. The system
/// segmented control draws its selected segment in neutral grey (macOS and iOS dark mode alike) and ignores
/// the app's tint, which left these choices as the only uncoloured selections in the app.
struct VortXSegmented<Value: Hashable>: View {
    struct Option: Identifiable {
        let value: Value
        let title: LocalizedStringKey
        var id: Value { value }
    }

    let options: [Option]
    @Binding var selection: Value

    var body: some View {
        HStack(spacing: Theme.Space.xs) {
            ForEach(options) { option in
                let selected = option.value == selection
                Button { selection = option.value } label: { Text(option.title) }
                    .buttonStyle(ChipButtonStyle(selected: selected))
                    .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
        .fixedSize()
        .accessibilityElement(children: .contain)
    }
}

#if !os(tvOS)
/// The VortX slider: an accent-filled capsule track and a knob, drawn here so it carries the chosen accent.
/// The macOS system slider ignores the app's tint and paints in the system colour (the player's volume slider
/// came out white). Drag anywhere on it, or adjust with VoiceOver / the arrow keys in 5% steps.
struct VortXSlider: View {
    @Binding var value: Double
    var range: ClosedRange<Double> = 0...1
    var onEditingChanged: (Bool) -> Void = { _ in }
    @State private var dragging = false
    @ReducedMotion private var reduceMotion

    private var span: Double { max(range.upperBound - range.lowerBound, .ulpOfOne) }
    private var fraction: Double { min(max((value - range.lowerBound) / span, 0), 1) }

    var body: some View {
        GeometryReader { geometry in
            let width = max(geometry.size.width, 1)
            let knob: CGFloat = dragging ? 14 : 12
            ZStack(alignment: .leading) {
                Capsule().fill(Theme.Palette.textPrimary.opacity(0.22)).frame(height: 4)
                Capsule().fill(Theme.Palette.accent).frame(width: width * fraction, height: 4)
                Circle()
                    .fill(Theme.Palette.textPrimary)
                    .frame(width: knob, height: knob)
                    .shadow(color: .black.opacity(0.35), radius: 3, y: 1)
                    .offset(x: min(max(width * fraction - knob / 2, 0), width - knob))
            }
            .frame(maxHeight: .infinity)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { gesture in
                        if !dragging { dragging = true; onEditingChanged(true) }
                        let ratio = min(max(gesture.location.x / width, 0), 1)
                        value = range.lowerBound + ratio * span
                    }
                    .onEnded { _ in
                        dragging = false
                        onEditingChanged(false)
                    }
            )
            .animation(reduceMotion ? nil : Theme.Motion.state, value: dragging)
        }
        .frame(height: 22)
        .accessibilityElement()
        .accessibilityValue("\(Int((fraction * 100).rounded())) percent")
        .accessibilityAdjustableAction { direction in
            let step = span * 0.05
            switch direction {
            case .increment: value = min(range.upperBound, value + step)
            case .decrement: value = max(range.lowerBound, value - step)
            @unknown default: break
            }
        }
    }
}
#endif

/// A secondary description can offer individual choices, never a series playlist. Numbers avoid
/// leaking spoilers and don't require another metadata, image or source fetch to render.
struct SupplementalEpisodeChoices: View {
    struct Selection {
        let owner: PlaybackMutationTarget
        let stationRevision: UUID
        let meta: CoreMetaItem
        let video: CoreVideo
        let disabled = ProfileStore.activeDisabledAddons()
        let order = ProfileStore.activeAddonOrder(accountOrder: VortXSyncManager.appliedAddonOrder)
    }

    let meta: CoreMetaItem
    let core: CoreBridge
    let select: (Selection) -> Void
    @EnvironmentObject private var profiles: ProfileStore

    static func permitted(_ owner: PlaybackMutationTarget, profiles: ProfileStore, core: CoreBridge) -> Bool {
        !profiles.needsPicker && profiles.active?.isKids == false
            && profiles.pickerPresentation().pinChallenge == nil
            && owner.stillOwnsCurrentContext(core: core)
    }

    private func choices(_ owner: PlaybackMutationTarget) -> [CoreVideo] {
        guard let request = core.currentMetaLoadTarget, request.metaID == meta.id,
              let details = core.metaDetails, details.meta == meta else { return [] }
        return details.supplementalEpisodes(for: meta.id, streamID: request.streamID,
            admitted: Self.permitted(owner, profiles: profiles, core: core))
    }

    var body: some View {
        let owner = PlaybackMutationTarget.capture(core: core)
        let videos = choices(owner)
        if videos.isEmpty {
            Text("No episodes available yet.")
                .foregroundStyle(Theme.Palette.textSecondary)
        } else {
            VStack(alignment: .leading, spacing: Theme.Space.sm) {
                Text("Episodes from another add-on").font(.headline)
                ScrollView(.horizontal) {
                    LazyHStack(spacing: Theme.Space.sm) {
                        ForEach(videos) { video in
                            if let season = video.season, let episode = video.episode {
                                Button {
                                    guard choices(owner).contains(video) else { return }
                                    select(Selection(owner: owner, stationRevision: LiveStationPrivacy.shared.revision, meta: meta, video: video))
                                } label: {
                                    Text("S\(season)E\(episode)")
                                }
                                .buttonStyle(ChipButtonStyle())
                                .accessibilityLabel("Season \(season), episode \(episode)")
                                .accessibilityHint("Show sources")
                            }
                        }
                    }
                    .padding(.vertical, Theme.Space.sm)
                }
            }
        }
    }
}

extension View {
    /// Keep navigation on the stable detail container. Loading the selected episode's sources
    /// can temporarily replace both ready descriptions with loading rows.
    func supplementalEpisodeDestination(_ selection: Binding<SupplementalEpisodeChoices.Selection?>,
                                        requestedID: String, core: CoreBridge, profiles: ProfileStore) -> some View {
        navigationDestination(isPresented: Binding(
            get: { selection.wrappedValue != nil },
            set: { if !$0 { selection.wrappedValue = nil } }
        )) {
            if let chosen = selection.wrappedValue, chosen.meta.id == requestedID,
               chosen.stationRevision == LiveStationPrivacy.shared.revision,
               SupplementalEpisodeChoices.permitted(chosen.owner, profiles: profiles, core: core),
               chosen.disabled == ProfileStore.activeDisabledAddons(),
               chosen.order == ProfileStore.activeAddonOrder(accountOrder: VortXSyncManager.appliedAddonOrder),
               let season = chosen.video.season {
                #if os(tvOS)
                CoreEpisodeStreams(meta: chosen.meta, video: chosen.video, season: season,
                                   episodes: [chosen.video], suppressPreferenceAutoPlay: true)
                #else
                iOSEpisodeStreams(meta: chosen.meta, video: chosen.video, season: season,
                                  seasonEpisodes: [chosen.video], suppressPreferenceAutoPlay: true)
                #endif
            }
        }
    }
}
