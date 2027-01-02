import SwiftUI

extension EpisodeEndPreferences {
    /// Use the same spoiler controls as the in-player episode list. Missing ownership
    /// or an unrelated detail page is never evidence that an episode has been seen.
    @MainActor static func conceal(_ id: String, series: String, viewer: PlaybackMutationTarget, core: CoreBridge) -> Bool {
        guard PlayerAutomaticCaptionChoice.preferenceProfile(viewer, core: core) != nil else { return true }
        let safe = UserDefaults.standard.object(forKey: SourcePreferences.spoilerSafeKey) as? Bool
            ?? SourcePreferences.defaultSpoilerSafe
        guard safe || SpoilerBlurSetting.isEnabled else { return false }
        let profiles = ProfileStore.shared
        if !profiles.activeUsesEngineHistory { return !profiles.watchedVideoIds(forMeta: series).contains(id) }
        guard let details = core.metaDetails, details.meta?.id == series, details.meta?.type == "series" else { return true }
        return !core.effectiveWatchedVideoIDs(for: details).contains(id)
    }
}

extension CoreVideo: EpisodeEndRow {
    var endTitle: String? { title }
    func permitsEndDetails(_ seriesID: String) -> Bool { labelScope.allows(seriesID) }
}

@MainActor extension EpisodeEndTicket {
    func canChooseSource(viewer: PlaybackMutationTarget, core: CoreBridge) -> Bool {
        guard let season = video.season, season >= 0, let number = video.episode, number > 0,
              PlayerAutomaticCaptionChoice.preferenceProfile(viewer, core: core) != nil else { return false }
        let queue = PlaybackTitleQueue.shared
        return queue.route == nil && queue.editorID == nil
    }

    /// Only an explicit press may capture the source registry. Rendering and focus
    /// never start a lookup, re-rank the prepared episode, or touch a provider.
    func sourceRequest<Row: EpisodeEndRow>(rows: [Row], index: Int?,
            refreshed: (id: String, type: String, rows: [Row])?, account: StremioAccount,
            viewer: PlaybackMutationTarget) -> FailedEpisodeSources? {
        guard metadata(in: rows, index: index, refreshed: refreshed) != nil,
              let target = sourceTarget(
                rows: rows.map { .init(id: $0.id, season: $0.season, episode: $0.episode) },
                refreshed: refreshed?.rows.map { .init(id: $0.id, season: $0.season, episode: $0.episode) })
        else { return nil }
        return FailedEpisodeSources(next: target, account: account, viewer: viewer,
                                    episodeGeneration: episode, sourceGeneration: source)
    }

    func preview<Row: EpisodeEndRow>(rows: [Row], index: Int?,
            refreshed: (id: String, type: String, rows: [Row])?, viewer: PlaybackMutationTarget,
            choices: EpisodeEndPreferences, remaining: Int?, skipping: Double?, paused: Bool,
            confirm: Bool, sourceUnavailable: Bool) -> EpisodeEndPreview {
        let row = metadata(in: rows, index: index, refreshed: refreshed)
        let concealed = row == nil || EpisodeEndPreferences.conceal(video.id, series: series, viewer: viewer, core: .shared)
        return EpisodeEndPreview(season: video.season, episode: video.episode, title: row?.endTitle,
            overview: row?.overview, artwork: row?.thumbnail, choices: choices, concealed: concealed,
            remaining: remaining, skipping: skipping.map { max(1, Int($0.rounded(.up))) },
            paused: paused, confirm: confirm, sourceUnavailable: sourceUnavailable)
    }
}

struct EpisodeEndSettings: View {
    private let core: CoreBridge
    private let viewer: PlaybackMutationTarget
    private let profile: UUID

    init?(core: CoreBridge) {
        let viewer = core.captureNativeViewerTarget()
        guard let profile = PlayerAutomaticCaptionChoice.preferenceProfile(viewer, core: core) else { return nil }
        self.core = core
        self.viewer = viewer
        self.profile = profile
    }

    var body: some View {
        Text("Up Next").font(.headline).accessibilityAddTraits(.isHeader)
        ForEach(EpisodeEndPreferences.Field.allCases, id: \.self) { field in
            Choice(field: field, profile: profile, viewer: viewer, core: core)
                .tint(Theme.Palette.accent)
                #if os(tvOS)
                .font(Theme.Typography.cardTitle).foregroundStyle(Theme.Palette.textPrimary)
                .toggleStyle(.switch)
                #endif
        }
        Text("These settings apply to this profile on this device. Spoiler-safe mode hides unwatched episode details. Watch Credits cancels autoplay for this episode.")
            #if os(tvOS)
            .font(Theme.Typography.label).foregroundStyle(Theme.Palette.textSecondary)
            #else
            .font(.caption).foregroundStyle(.secondary)
            #endif
    }

    private struct Choice: View {
        let field: EpisodeEndPreferences.Field
        let profile: UUID
        let viewer: PlaybackMutationTarget
        let core: CoreBridge
        @AppStorage private var value: Bool

        init(field: EpisodeEndPreferences.Field, profile: UUID, viewer: PlaybackMutationTarget, core: CoreBridge) {
            self.field = field
            self.profile = profile
            self.viewer = viewer
            self.core = core
            _value = AppStorage(wrappedValue: field.initial, field.key(profile))
        }

        private var label: LocalizedStringKey {
            switch field {
            case .autoplay: "Autoplay next episode"
            case .title: "Show episode title"
            case .overview: "Show episode description"
            case .artwork: "Show episode artwork"
            case .countdown: "Show countdown"
            case .compact: "Compact Up Next"
            }
        }

        var body: some View {
            Toggle(label, isOn: Binding(get: {
                PlayerAutomaticCaptionChoice.preferenceProfile(viewer, core: core) == profile && value
            }, set: { enabled in
                guard !core.playerActive,
                      PlayerAutomaticCaptionChoice.preferenceProfile(viewer, core: core) == profile else { return }
                value = enabled
            }))
            .disabled(core.playerActive)
        }
    }
}

/// Use only already-decoded episode cards. A missing thumbnail costs no focus,
/// network request, placeholder or extra space in the prompt.
struct EpisodeEndDetails: View {
    let preview: EpisodeEndPreview

    var body: some View {
        #if os(tvOS)
        let width: CGFloat = preview.compact ? 128 : 200
        #else
        let width: CGFloat = preview.compact ? 66 : 96
        #endif
        HStack(spacing: preview.compact ? 8 : 14) {
            if let url = preview.artwork, let image = PosterImageLoader.cached(url, maxPixel: 300)
                ?? PosterImageLoader.cached(url, maxPixel: 600) ?? PosterImageLoader.cached(url) {
                Group {
                    #if os(macOS)
                    Image(nsImage: image).resizable().scaledToFill()
                    #else
                    Image(uiImage: image).resizable().scaledToFill()
                    #endif
                }
                .frame(width: width, height: width * 9 / 16)
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                .accessibilityHidden(true)
            }
            VStack(alignment: .leading, spacing: preview.compact ? 2 : 5) {
                if !preview.compact {
                    Text("UP NEXT").font(.caption.weight(.bold)).tracking(1)
                }
                Text(verbatim: preview.label)
                    .font(.headline.weight(.semibold)).lineLimit(preview.compact ? 1 : 2)
                if let overview = preview.overview {
                    Text(verbatim: overview).font(.subheadline).lineLimit(preview.compact ? 1 : 2)
                }
                Text(verbatim: preview.message).font(.subheadline.weight(.semibold))
                    .contentTransition(.identity)
                    .monospacedDigit().fixedSize(horizontal: false, vertical: true).layoutPriority(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .foregroundStyle(.white)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Up Next")
        .accessibilityValue(Text(verbatim: preview.spoken))
    }
}
