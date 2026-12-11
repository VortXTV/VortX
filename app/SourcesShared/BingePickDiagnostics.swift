import Foundation

/// Derived facts about an automatically picked next episode, for diagnosing a wrong episode, language or source.
/// Only numbers, flags, language codes and redaction tokens are logged: never a title, release name, file name,
/// add-on name or URL.
enum BingePickDiagnostics {
    /// `chosenAddon` is the add-on the viewer is watching; `supplyingAddon` the add-on whose row was picked.
    /// The pick line adds the supplier's token, its continuity priority (3 the chosen release from the chosen
    /// add-on, 2 another release of the chosen add-on, 0 any other add-on, - unknown) and the source class.
    static func describe(_ stream: CoreStream, resolvedURL: URL, season: Int?, episode: Int?,
                         desiredAudio: String?, chosenBingeGroup: String?,
                         chosenAddon: String? = nil, supplyingAddon: String? = nil) -> String {
        let releaseText = StreamRanking.signature(stream).lowercased()
        let fileName = (resolvedURL.lastPathComponent.removingPercentEncoding ?? resolvedURL.lastPathComponent).lowercased()
        let foreign = desiredAudio.map { StreamRanking.continuityLanguageMismatch(stream, desired: $0) }
        let sameRelease = chosenBingeGroup.map { stream.behaviorHints?.bingeGroup == $0 }
        let seasonText = season.map(String.init) ?? "?"
        let episodeText = episode.map(String.init) ?? "?"
        let foreignText = foreign.map(String.init) ?? "-"
        let releaseMatchText = sameRelease.map(String.init) ?? "-"
        var priorityText = "-"
        if let supplyingAddon, !supplyingAddon.isEmpty {
            let priority = ChosenReleaseContinuityPolicy.priority(
                addon: supplyingAddon, bingeGroup: stream.behaviorHints?.bingeGroup,
                preferredAddon: chosenAddon, preferredBingeGroup: chosenBingeGroup,
                unhealthy: ProviderHealth.penaltyActive(addonName: supplyingAddon))
            priorityText = String(priority)
        }
        let parts: [String] = [
            "target=S\(seasonText)E\(episodeText)",
            "res=\(StreamRanking.resolutionRank(stream))",
            "episodeInRelease=\(mention(of: episode, in: releaseText))",
            "episodeInFile=\(mention(of: episode, in: fileName))",
            "audio=\(desiredAudio ?? "-")",
            "foreignAudioClaim=\(foreignText)",
            "sameRelease=\(releaseMatchText)",
            "addon=\(VXProbeRedaction.identityToken(supplyingAddon))",
            "priority=\(priorityText)",
            "class=\(StreamRanking.sourceType(stream, StreamRanking.signature(stream)).rawValue)",
        ]
        return parts.joined(separator: " ")
    }

    /// The add-on that supplied `stream`. Two add-ons can return the identical row; the binge ranking puts
    /// the chosen add-on's copy first, so the chosen add-on supplies it whenever it carries it. Otherwise the
    /// first carrier in account order does.
    static func supplyingAddon(of stream: CoreStream, in groups: [CoreStreamSourceGroup], chosenAddon: String?) -> String? {
        let carriers = groups.filter { (group: CoreStreamSourceGroup) -> Bool in group.streams.contains(stream) }
        if let chosenAddon, !chosenAddon.isEmpty,
           let chosen = carriers.first(where: { (group: CoreStreamSourceGroup) -> Bool in
               group.addon.caseInsensitiveCompare(chosenAddon) == .orderedSame
           }) {
            return chosen.addon
        }
        return carriers.first?.addon
    }

    /// How many of the chosen add-on's rows the binge ranking received, how many stay playable after the
    /// viewer's source filters, and how many of those are compatible with the selected audio language. Nil when
    /// no add-on is chosen. The filters run under the same audio override as the ranking.
    static func chosenAddonRows(_ groups: [CoreStreamSourceGroup], chosenAddon: String?, desiredAudio: String?,
                                debridCachedHashes: Set<String>) -> String? {
        guard let chosenAddon, !chosenAddon.isEmpty else { return nil }
        if let desiredAudio, TrackPreferences.current.audioLanguages != [desiredAudio] {
            return TrackPreferences.$audioLanguagesOverride.withValue([desiredAudio]) { () -> String? in
                chosenAddonRows(groups, chosenAddon: chosenAddon, desiredAudio: desiredAudio,
                                debridCachedHashes: debridCachedHashes)
            }
        }
        let isChosen = { (group: CoreStreamSourceGroup) -> Bool in
            group.addon.caseInsensitiveCompare(chosenAddon) == .orderedSame
        }
        let rows = groups.filter(isChosen).reduce(0) { (count: Int, group: CoreStreamSourceGroup) -> Int in
            count + group.streams.count
        }
        let kept = StreamRanking.applyUserFilters(groups.filter(isChosen), debridCachedHashes: debridCachedHashes)
            .flatMap { (group: CoreStreamSourceGroup) -> [CoreStream] in group.streams }
            .filter { (stream: CoreStream) -> Bool in stream.playableURL != nil && !stream.isYouTubeTrailer }
        let compatible = kept.filter { (stream: CoreStream) -> Bool in
            !StreamRanking.continuityLanguageMismatch(stream, desired: desiredAudio)
        }
        return "addon=\(VXProbeRedaction.identityToken(chosenAddon)) rows=\(rows) afterUserFilters=\(kept.count) afterLanguage=\(compatible.count)"
    }

    /// `match` when the text names the target episode, `other` when it names only different episodes,
    /// `none` when it names no episode (a season pack or an unnumbered file).
    static func mention(of episode: Int?, in text: String) -> String {
        guard let episode else { return "untargeted" }
        let named = episodeNumbers(in: text)
        if named.isEmpty { return "none" }
        return named.contains(episode) ? "match" : "other"
    }

    /// Episode numbers written as `S01E53` / `E053` / `Ep 53` / `Episode 53`, or anime-style ` - 053`.
    static func episodeNumbers(in text: String) -> Set<Int> {
        let patterns = [#"(?<![a-z])e(?:p|pisode)?[ ._]?0*(\d{1,4})(?!\d)"#, #"(?:^|\s)-\s0*(\d{1,4})(?!\d)"#]
        var numbers = Set<Int>()
        for pattern in patterns {
            guard let regex = try? NSRegularExpression(pattern: pattern) else { continue }
            let range = NSRange(text.startIndex..., in: text)
            for match in regex.matches(in: text, range: range) {
                if let r = Range(match.range(at: 1), in: text), let value = Int(text[r]) { numbers.insert(value) }
            }
        }
        return numbers
    }
}
