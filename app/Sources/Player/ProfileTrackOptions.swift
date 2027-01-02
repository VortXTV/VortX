import Foundation

/// Local overrides augment the existing language chain for one viewer. No title, account,
/// release, media identity or track index is ever serialized with these choices.
struct ProfileTrackOptions: Codable, Sendable, Equatable {
    static let prefix = "vortx.local.trackOptions.v1."
    static let original = "original"
    static let languages = [
        "en", "en-us", "en-gb", "en-au", "es", "es-es", "es-419", "es-mx",
        "fr", "fr-ca", "fr-fr", "pt", "pt-br", "pt-pt", "de", "it", "hi", "ja", "ko",
        "zh", "zh-hans", "zh-hant", "zh-cn", "zh-tw", "zh-hk", "sr", "sr-cyrl", "sr-latn",
        "ar", "ru", "tr", "nl", "pl", "sv", "da", "fi", "no", "cs", "he", "id", "th", "vi",
    ]
    var audio = ""
    var captions = ""
    var hearing = TrackHearingPreference.auto
    var anime = false
    var animeAudio = "ja"
    var animeCaptions = "en"
    var animeFullCaptions = false

    static func key(_ profile: UUID) -> String { prefix + profile.uuidString }

    static func read(_ data: Data?) -> Self {
        guard let data, data.count <= 1_024, let value = try? JSONDecoder().decode(Self.self, from: data),
              [value.audio, value.animeAudio, value.captions, value.animeCaptions].allSatisfy({
                  $0.isEmpty || $0 == original || languages.contains($0)
              })
        else { return Self() }
        return value
    }

    static func isAnime(type: String?, id: String?, metadataID: String? = nil, genres: [String]? = nil) -> Bool {
        guard let id, !id.isEmpty, let type = type?.lowercased(),
              ["series", "movie", "anime"].contains(type) else { return false }
        if type == "anime" { return true }
        if metadataID == id, genres?.contains(where: { $0.lowercased() == "anime" }) == true { return true }
        let fields = id.lowercased().split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
        return fields.count == 2 && ["kitsu", "anilist", "mal", "anidb"].contains(fields[0]) &&
            !fields[1].isEmpty && fields[1].utf8.allSatisfy { (48...57).contains($0) }
    }

    func applying(to prefs: TrackPreferences, isAnime: Bool, explicitAudio: [String]? = nil,
                  originalLanguage: String? = nil) -> TrackPreferences {
        let override = isAnime && anime
        func prepending(_ value: String, to languages: [String]) -> [String] {
            guard let tag = TrackLanguage(value) else { return languages }
            return [tag.code] + languages.filter { TrackLanguage($0)?.base != tag.base }
        }
        func subtitle(_ value: String) -> String {
            value == Self.original ? originalLanguage ?? "" : value
        }
        var result = prefs
        result.hearing = hearing
        let audioChoice = override && !animeAudio.isEmpty ? animeAudio : audio
        result.originalAudio = explicitAudio == nil && audioChoice == Self.original
        result.audioLanguages = prepending(audio, to: prefs.audioLanguages)
        result.subtitleLanguages = prepending(subtitle(captions), to: prefs.subtitleLanguages)
        if override {
            result.audioLanguages = prepending(animeAudio, to: result.audioLanguages)
            result.subtitleLanguages = prepending(subtitle(animeCaptions), to: result.subtitleLanguages)
            if animeFullCaptions { result.forcedPolicy = .always }
        }
        if let explicitAudio {
            // Episode continuity remembers a base language. Refine that base only if the
            // viewer supplied no explicit variant and this profile has a matching one.
            let own = result.audioLanguages
            let heard = explicitAudio.map { value in
                guard let code = TrackLanguage(value), !code.isVariant,
                      let matching = own.compactMap(TrackLanguage.init).first(where: {
                          $0.base == code.base && $0.isVariant
                      }) else { return value }
                return matching.code
            }
            // A file without that language plays in the viewer's next one, not in whatever it starts with.
            let bases = Set(heard.compactMap { TrackLanguage($0)?.base })
            result.audioLanguages = heard + own.filter { !bases.contains(TrackLanguage($0)?.base ?? $0) }
            result.viewerAudioLanguages = own
        }
        return result
    }
}
