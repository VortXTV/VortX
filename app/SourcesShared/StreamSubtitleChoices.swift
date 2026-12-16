import Foundation

/// A stream is already in memory. Only an explicit menu pick may read one of its files.
enum StreamSubtitleChoices {
    static func offered(by stream: CoreStream, base: String, installed: [CoreDescriptor],
                        disabled: Set<String>, session: UUID, excluding indexed: [AddonSubtitle]) -> [AddonSubtitle] {
        guard !stream.streamSubtitles.isEmpty else { return [] }
        let matches = installed.filter { $0.transportUrl == base || $0.baseUrl == base }
        guard matches.count == 1, let addon = matches.first, addon.providesMeta || addon.providesStreams,
              !disabled.contains(ProfileAddonPreferencesPolicy.identity(addon.transportUrl)),
              let origin = URL(string: addon.baseUrl), origin.scheme?.lowercased() == "https",
              origin.user == nil, origin.password == nil, origin.host != nil else { return [] }

        let urls = Set(indexed.map(\.url))
        let ids = Set(indexed.lazy.filter { $0.installedBaseURL == origin }.map(\.id))
        return stream.streamSubtitles.compactMap { file in
            guard !ids.contains(file.id), !urls.contains(file.url) else { return nil }
            return AddonSubtitle(id: file.id, url: file.url, lang: file.lang, addonName: addon.manifest.name,
                                 installedBaseURL: origin, releaseName: file.label, forced: file.forced,
                                 streamSession: session)
        }
    }
}
