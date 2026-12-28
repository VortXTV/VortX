import Foundation

/// One snapshot for both the language counts and the drill-down. Only the engine retaining a
/// file may remove it from External. The single-file engines can replace their mounted row.
@MainActor
struct CaptionOffers {
    private let tracks: [MPVTrack]
    let addons: [AddonSubtitle]
    let pooled: [SubtitlePoolClient.PooledSubtitle]
    let folder: [NetworkShareSubtitle]
    let counts: [String: Int]
    let alignedTrack: Int?
    let alignedOnly: PlayerAlignedSubtitleSelection?

    init(player: (any PlayerEngine)?, tracks: [MPVTrack], addons: [AddonSubtitle],
         pooled: [SubtitlePoolClient.PooledSubtitle], folder: [NetworkShareSubtitle],
         addedURLs: Set<String>, addedPoolIDs: Set<Int>, preferredLanguages: [String]? = nil) {
        let aligned = player?.alignedExternalSubtitle
        var mounted = Set<String>()
        var matchingTrack: Int?
        if let av = player as? AVPlayerEngineController {
            if let file = av.externalLocalSubtitleID { mounted.insert(file.absoluteString) }
            if aligned != nil { matchingTrack = tracks.first(where: \.isAddedSubtitle)?.id }
        }
        #if VORTX_AETHER_ENGINE
        if let engine = player as? AetherEngineController {
            mounted = engine.mountedCaptionURLs
        }
        #endif
        if let mpv = player as? MPVMetalViewController, let load = mpv.activeLoadToken {
            mounted = addedURLs
            mounted.formUnion(pooled.filter { addedPoolIDs.contains($0.id) }.map { $0.url.absoluteString })
            if let aligned, let url = URL(string: aligned.url) {
                let key = pooled.first { $0.url == url }.map { SubtitleTimingCoordinator.poolKey(id: String($0.id)) }
                    ?? SubtitleTimingCoordinator.addonKey(url: aligned.url)
                matchingTrack = tracks.first { $0.isAddedSubtitle &&
                    mpv.isMountedAddonSubtitle(track: $0.id, load: load, url: url, key: key)
                }?.id
            }
        }
        if let aligned { mounted.insert(aligned.url) }
        alignedTrack = matchingTrack
        alignedOnly = matchingTrack == nil ? aligned : nil
        self.tracks = tracks
        self.folder = folder
        self.addons = TrackSelector.keepingPreferredSubtitleLanguages(
            addons.filter { !mounted.contains($0.url) }, languages: preferredLanguages, language: { CaptionMenu.languageKey($0.lang) })
        self.pooled = TrackSelector.keepingPreferredSubtitleLanguages(
            pooled.filter { !mounted.contains($0.url.absoluteString) }, languages: preferredLanguages, language: { CaptionMenu.languageKey($0.lang) })
        var total: [String: Int] = [:]
        for track in tracks { total[CaptionMenu.languageKey(track.lang), default: 0] += 1 }
        if let alignedOnly { total[CaptionMenu.languageKey(alignedOnly.lang), default: 0] += 1 }
        for sub in folder { total[CaptionMenu.languageKey(sub.language ?? ""), default: 0] += 1 }
        for languages in [self.addons.map(\.lang), self.pooled.map(\.lang)] {
            for (code, rows) in Dictionary(grouping: languages, by: CaptionMenu.languageKey) {
                total[code, default: 0] += min(rows.count, 60)
            }
        }
        counts = total
    }

    enum Choice {
        case track(MPVTrack)
        case addon(AddonSubtitle)
        case community(SubtitlePoolClient.PooledSubtitle)
        case folder(NetworkShareSubtitle)
    }

    struct Row {
        var accessibilityID: String?
        let label: String
        var detail = ""
        var selected = false
        var header = false
        var choice: Choice?
    }

    func rows(language: String, primary: Int?, release: CaptionMenu.Release, loadingURL: String?,
              preferred: NetworkShareSubtitle?, addonBadge: (AddonSubtitle) -> String?,
              poolBadge: (SubtitlePoolClient.PooledSubtitle) -> String?) -> [Row] {
        var rows: [Row] = []
        let active = alignedOnly.flatMap { CaptionMenu.languageKey($0.lang) == language ? $0 : nil }
        if let active {
            rows.append(Row(label: String(localized: "Added"), header: true))
            rows.append(Row(label: CaptionMenu.label(active.title) ?? String(localized: "Subtitles"),
                            detail: CaptionMenu.detail("", language: active.lang), selected: true))
        }
        for section in CaptionMenu.sections(tracks, language: language) {
            if active == nil || !section.added {
                let title = section.added ? String(localized: "Added") : String(localized: "Embedded")
                rows.append(Row(label: title, header: true))
            }
            for (index, track) in section.tracks.enumerated() {
                let selected = alignedOnly == nil && (alignedTrack ?? primary) == track.id
                let label = CaptionMenu.label(track.title) ?? String(localized: "Track \(index + 1)")
                rows.append(Row(accessibilityID: "subtitles.primary.\(track.id)", label: label,
                    detail: CaptionMenu.detail(track.unavailableReason ?? (track.forced ? String(localized: "Forced") : ""),
                        language: track.lang, title: track.title, hearing: track.hearingImpaired),
                    selected: track.isSelectable && selected, choice: track.isSelectable ? .track(track) : nil))
            }
        }
        let files = addons.filter { CaptionMenu.languageKey($0.lang) == language }
        let community = pooled.filter { CaptionMenu.languageKey($0.lang) == language }
        let siblings = folder.filter { CaptionMenu.languageKey($0.language ?? "") == language }
        if !files.isEmpty || !community.isEmpty || !siblings.isEmpty {
            rows.append(Row(label: String(localized: "External"), header: true))
        }
        for (index, choice) in siblings.enumerated() {
            let label = CaptionMenu.label(choice.label) ?? String(localized: "Track \(index + 1)")
            let source = choice == preferred ? String(localized: "Recommended") : String(localized: "From this folder")
            rows.append(Row(accessibilityID: "subtitles.folder.\(index)", label: label, detail: source, choice: .folder(choice)))
        }
        let ranked = release.ordered(files, language: language, limit: 60, releaseName: \.releaseName)
        var ordinals: [String: Int] = [:]
        for (index, choice) in ranked.enumerated() {
            let sub = choice.file
            let badge = addonBadge(sub)
            let source = choice.matched ? String(localized: "Release match") : String(localized: "Add-on")
            let detail = CaptionMenu.detail(badge.map { source + " · " + $0 } ?? source,
                                            language: sub.lang, title: sub.releaseName)
            let title = sub.captionMenuTitle
            ordinals[title, default: 0] += 1
            let number = ordinals[title, default: 1]
            let label = number == 1 ? title : title + " #\(number)"
            rows.append(Row(accessibilityID: "subtitles.addon.\(index)", label: label,
                detail: loadingURL == sub.url ? String(localized: "Loading…") : detail, choice: .addon(sub)))
        }
        for (index, sub) in community.prefix(60).enumerated() {
            let source = poolBadge(sub) ?? String(localized: "Community")
            let label = String(localized: "Track \(index + 1)")
            rows.append(Row(accessibilityID: "subtitles.pool.\(index)", label: label,
                detail: loadingURL == sub.url.absoluteString ? String(localized: "Loading…")
                    : CaptionMenu.detail(source, language: sub.lang),
                choice: .community(sub)))
        }
        if rows.isEmpty { rows.append(Row(label: String(localized: "No subtitles available"), header: true)) }
        return rows
    }
}

extension AddonSubtitle {
    var captionMenuTitle: String {
        let provider = CaptionMenu.label(addonName) ?? String(localized: "Add-on")
        guard let name = CaptionMenu.label(releaseName) else { return provider }
        return provider + " · " + name
    }
}
