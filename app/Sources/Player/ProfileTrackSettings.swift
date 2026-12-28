import SwiftUI

extension PlayerAutomaticCaptionChoice {
    /// Bind a read to the playback owner, including while an account or profile is changing.
    @MainActor static func preferences(target: PlaybackMutationTarget, core: CoreBridge, media: PlaybackMeta?,
                                       explicitAudio: [String]? = nil, audio: [MPVTrack] = []) -> TrackPreferences {
        let profile = preferenceProfile(target, core: core)
        let options = profile.map { ProfileTrackOptions.read(UserDefaults.standard.data(forKey: ProfileTrackOptions.key($0))) }
            ?? ProfileTrackOptions()
        let detail = options.anime ? core.metaDetails?.meta : nil
        let anime = ProfileTrackOptions.isAnime(type: media?.type, id: media?.libraryId,
                                                metadataID: detail?.type == media?.type ? detail?.id : nil,
                                                genres: detail?.genres)
        return options.applying(to: .current, isAnime: anime,
            explicitAudio: explicitAudio ?? TrackPreferences.audioLanguagesOverride,
            originalLanguage: TrackSelector.originalLanguage(in: audio))
    }

    @MainActor static func preparedAudio(_ media: PlaybackMeta, episodeAudio: String?) -> [String] {
        let core = CoreBridge.shared
        return preferences(target: core.captureNativePlaybackTarget(), core: core, media: media,
                           explicitAudio: episodeAudio.map { [$0] }).initialAudioLanguages
    }
}

extension TrackPreferences {
    /// Only the language list crosses the existing initial audio selection boundary.
    var initialAudioLanguages: [String] { originalAudio ? [ProfileTrackOptions.original] : audioLanguages }

    func withInitialAudio(_ languages: [String]?) -> Self {
        guard let languages else { return self }
        var copy = self
        copy.audioLanguages = languages
        return copy
    }
}

/// A menu opened before a profile change cannot read or write the next viewer's preferences.
@MainActor
struct ProfileTrackSettings: View {
    private let core: CoreBridge
    private let target: PlaybackMutationTarget
    private let profile: UUID
    @AppStorage private var data: Data
    @Environment(\.locale) private var locale

    init?(core: CoreBridge) {
        let target = core.captureNativePlaybackTarget()
        guard let profile = PlayerAutomaticCaptionChoice.preferenceProfile(target, core: core) else { return nil }
        self.core = core
        self.target = target
        self.profile = profile
        _data = AppStorage(wrappedValue: Data(), ProfileTrackOptions.key(profile))
    }

    private var current: Bool { PlayerAutomaticCaptionChoice.preferenceProfile(target, core: core) == profile }

    private func setting<Value>(_ key: WritableKeyPath<ProfileTrackOptions, Value>) -> Binding<Value> {
        Binding(get: {
            (current ? ProfileTrackOptions.read(data) : ProfileTrackOptions())[keyPath: key]
        }, set: { value in
            guard current else { return }
            var options = ProfileTrackOptions.read(data)
            options[keyPath: key] = value
            if let encoded = try? JSONEncoder().encode(options) { data = encoded }
        })
    }

    private var languageOptions: [(String, String)] {
        ProfileTrackOptions.languages.map { id in
            (id, locale.localizedString(forIdentifier: id) ?? id.uppercased())
        }
    }

    @ViewBuilder private func choice(_ name: String, options: [(String, String)], selection: Binding<String>) -> some View {
        #if os(tvOS)
        VStack(alignment: .leading, spacing: Theme.Space.sm) {
            Text(name).font(Theme.Typography.cardTitle).foregroundStyle(Theme.Palette.textPrimary)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: Theme.Space.sm) {
                    ForEach(options, id: \.0) { option in
                        let selected = option.0 == selection.wrappedValue
                        Button { selection.wrappedValue = option.0 } label: { Text(option.1) }
                            .buttonStyle(ChipButtonStyle(selected: selected))
                            .accessibilityLabel(Text(name + ", " + option.1))
                            .accessibilityAddTraits(selected ? .isSelected : [])
                    }
                }
            }
        }
        .focusSection()
        #else
        Picker(name, selection: selection) {
            ForEach(options, id: \.0) { option in Text(option.1).tag(option.0) }
        }
        .tint(Theme.Palette.accent)
        #endif
    }

    private func detail(_ value: String) -> some View {
        Text(value).font(Theme.Typography.label).foregroundStyle(Theme.Palette.textSecondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    var body: some View {
        if current {
            let inherit = [("", String(localized: "Use usual languages"))]
            let audio = inherit + [(ProfileTrackOptions.original, String(localized: "Original audio"))] + languageOptions
            let captions = inherit + [(ProfileTrackOptions.original, String(localized: "Original language"))] + languageOptions
            let hearing = setting(\.hearing)
            choice(String(localized: "Audio for this profile"), options: audio, selection: setting(\.audio))
            choice(String(localized: "Subtitles for this profile"), options: captions, selection: setting(\.captions))
            detail(String(localized: "On this device, try the selected region or script first, then the same language and your usual choices. Original audio uses marked tracks or keeps the player default. Original-language subtitles need an identified original audio language."))
            choice(String(localized: "SDH and CC tracks"), options: [
                ("auto", String(localized: "Automatic")), ("prefer", String(localized: "Prefer")),
                ("avoid", String(localized: "Avoid"))
            ], selection: Binding(get: { hearing.wrappedValue.rawValue }, set: { value in
                if let mode = TrackHearingPreference(rawValue: value) { hearing.wrappedValue = mode }
            }))
            detail(String(localized: "Prefer or avoid accessibility captions within a matching language. This does not remove sound descriptions from the text."))
            if hearing.wrappedValue == .auto, let preference = AddonSubtitleHearingToggle(core: core) {
                preference
            }
            Toggle("Use different languages for anime", isOn: setting(\.anime))
            if setting(\.anime).wrappedValue {
                choice(String(localized: "Anime audio"), options: audio, selection: setting(\.animeAudio))
                choice(String(localized: "Anime subtitles"), options: captions, selection: setting(\.animeCaptions))
                Toggle("Always show full subtitles for anime", isOn: setting(\.animeFullCaptions))
                detail(String(localized: "Only titles identified as anime use these choices. Your manual track and series choices still take priority."))
            }
        }
    }
}
