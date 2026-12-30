import Foundation

@main
enum CaptionMenuTests {
    @MainActor static func main() {
        let embedded = MPVTrack(id: 3, type: "sub", title: "Main", lang: "eng", selected: false)
        let added = MPVTrack(id: 4, type: "sub", title: "Main", lang: "en-GB", selected: true,
                             isAddedSubtitle: true)
        let french = MPVTrack(id: 7, type: "sub", title: "French", lang: "fre", selected: false)
        let unavailable = MPVTrack(id: 10, type: "sub", title: "Images", lang: "en", selected: false,
                                   unavailableReason: "Not available")
        let tracks = [embedded, french, added, unavailable]
        let sections = CaptionMenu.sections(tracks, language: "en")
        precondition(sections.map(\.added) == [true, false])
        precondition(sections.flatMap(\.tracks) == [added, embedded, unavailable])
        precondition(CaptionMenu.sections(tracks, language: "fr").flatMap(\.tracks) == [french])
        precondition(CaptionMenu.sections(tracks, language: "it").isEmpty)
        let hidden = MPVTrack.presentingPrimarySubtitle(tracks, primaryID: 4, visible: false)
        precondition(!hidden[2].selected && hidden[2].isAddedSubtitle)
        precondition(CaptionMenu.languageKey("pt_BR") == "pt")
        for tag in ["", "unknown", "UND", "https://example.invalid", "ab?access=private", "en\nfr"] {
            precondition(CaptionMenu.languageKey(tag) == "und")
        }
        precondition(CaptionMenu.label("Signed · SDH") == "Signed · SDH")
        for name in ["https://example.invalid/file", "/home/viewer/Test.srt", "title?token=test",
                     "a%2Fb.srt", "abc\nprivate detail", "abc\u{202e}xyz", "someone@example.invalid"] {
            precondition(CaptionMenu.label(name) == nil)
        }

        let release = CaptionMenu.Release(filename: "River.S01E03.1080p.WEB-DL-Team.mkv",
                                          name: "Other title", description: nil)
        let miss = "River.S01E04.1080p.WEB-DL-Team.srt"
        let wrong = "River.S01E03.1080p.WEB-DL-Other.srt"
        let match = "river s01e03 1080p web dl Team.eng.SDH.srt"
        let otherMatch = "River.S01E03.1080p.WEB-DL-Team.forced.en.ass"
        let choices = [miss, wrong, match, "", otherMatch, "Other title.srt"]
        let ranked = release.ordered(choices, language: "en", releaseName: { $0 })
        precondition(ranked.map(\.file) == [match, otherMatch, miss, wrong, "", "Other title.srt"])
        precondition(ranked.map(\.matched) == [true, true, false, false, false, false])
        precondition(release.ordered(Array(repeating: miss, count: 70) + [match],
                                     language: "en", releaseName: { $0 }).prefix(60).first?.file == match)
        let fallback = CaptionMenu.Release(filename: nil, name: "1080p",
            description: "River.S01E03.1080p.WEB-DL-Team\nhttps://example.invalid/private")
        precondition(fallback.ordered([miss, match], language: "en", releaseName: { $0 }).first?.file == match)
        let absent = CaptionMenu.Release(filename: nil, name: nil, description: nil)
        precondition(absent.ordered(choices, language: "en", releaseName: { $0 }).map(\.file) == choices)
        let file = AddonSubtitle(url: "https://example.invalid/sub", lang: "eng", addonName: "Provider",
                                 releaseName: "https://example.invalid/private?token=abc")
        let second = AddonSubtitle(url: "https://example.invalid/other", lang: "fr", addonName: "Service")
        let pool = SubtitlePoolClient.PooledSubtitle(id: 77, lang: "en", url: URL(string: "https://example.invalid/list")!)
        precondition(file.captionMenuTitle == "Provider")
        func menu(_ engine: any PlayerEngine, list: [AddonSubtitle] = [file, second]) -> CaptionOffers {
            CaptionOffers(player: engine, tracks: tracks, addons: list, pooled: [pool],
                          folder: [.init(language: "en")], addedURLs: [file.url], addedPoolIDs: [pool.id])
        }
        let mpv = MPVMetalViewController()
        precondition(menu(mpv).counts == ["en": 4, "fr": 2])
        mpv.alignedExternalSubtitle = .init(url: file.url, title: "Selected", lang: "en")
        precondition(menu(mpv).alignedOnly != nil && menu(mpv).counts["en"] == 5)
        mpv.originalTrack = added.id
        precondition(menu(mpv).alignedTrack == added.id && menu(mpv).counts["en"] == 4)
        // A manual adjustment belongs to the exact added file even after the viewer
        // turns captions off and then returns to the second of two English tracks.
        let another = AddonSubtitle(url: "https://example.invalid/other-en", lang: "eng", addonName: "Other")
        mpv.alignedExternalSubtitle = nil
        mpv.mountedURL = another.url
        func mounted(_ engine: any PlayerEngine, _ row: MPVTrack, _ offers: [AddonSubtitle]) -> CaptionOffers.Choice? {
            CaptionOffers.mountedChoice(player: engine, track: row, addons: offers, pooled: [pool])
        }
        guard case let .addon(reopened) = mounted(mpv, added, [file, another]) else { preconditionFailure() }
        precondition(reopened == another)
        precondition(mounted(mpv, added, [file]) == nil)
        precondition(mounted(mpv, embedded, [another]) == nil)
        precondition(mounted(mpv, added, [another, another]) == nil)
        mpv.mountedURL = pool.url.absoluteString
        guard case let .community(reopenedPool) = mounted(mpv, added, [file, another]) else { preconditionFailure() }
        precondition(reopenedPool.id == pool.id)
        mpv.activeLoadToken = nil
        precondition(mounted(mpv, added, [file]) == nil)
        mpv.activeLoadToken = 2
        // The exact decoder receipt survives Off. Unknown Added tracks, stale identifiers,
        // expired permissions and load changes cannot authorize a community timing post.
        var own = CaptionOffers.MountedViewerFiles()
        var permitted = true
        let identity = URL(string: "https://abc.file.invalid/")!
        let personal = ViewerSubtitleFile.Loaded(source: PlayerLocalSubtitleSource(
            identityURL: identity, data: Data([1, 2, 3]), permitsUse: { permitted }), subtitleKey: "file:abc")
        own.remember(personal, player: mpv, load: 2)
        mpv.mountedURL = identity.absoluteString
        mpv.subtitleRows = [added]
        func authorized(_ key: String?) -> String? {
            CaptionOffers.communityTimingKey(key, player: mpv, addons: [file, another], pooled: [pool])
        }
        precondition(own.file(added, on: mpv)?.subtitleKey == personal.subtitleKey)
        precondition(own.file(embedded, on: mpv) == nil)
        precondition(own.file(added, on: MPVMetalViewController()) == nil)
        precondition(authorized(personal.subtitleKey) == nil && authorized(another.url) == nil)
        mpv.mountedURL = another.url
        precondition(authorized(another.url) == another.url && authorized(file.url) == nil)
        precondition(own.file(added, on: mpv) == nil)
        mpv.mountedURL = pool.url.absoluteString
        precondition(authorized(String(pool.id)) == String(pool.id))
        mpv.mountedURL = identity.absoluteString
        mpv.activeLoadToken = 3
        precondition(own.file(added, on: mpv) == nil)
        mpv.activeLoadToken = 2
        permitted = false
        precondition(own.file(added, on: mpv) == nil)
        permitted = true
        mpv.subtitleRows = hidden
        precondition(authorized(another.url) == nil)
        mpv.subtitleRows = [MPVTrack(id: 3, type: "sub", title: "Main", lang: "eng", selected: true)]
        precondition(authorized("eng:Main") == "eng:Main")
        mpv.subtitleRows.append(added)
        precondition(authorized("eng:Main") == nil)
        mpv.supportsSecondarySubtitles = true
        mpv.primarySubtitleID = added.id
        precondition(authorized("eng:Main") == nil)
        mpv.primarySubtitleID = embedded.id
        precondition(authorized("eng:Main") == "eng:Main")
        mpv.primarySubtitleID = -1
        precondition(authorized("eng:Main") == nil)
        mpv.subtitleRows = []
        var cached = CaptionOffers.MountedAddons()
        var current = true
        func retain(_ choice: AddonSubtitle, bytes: Int) {
            let source = PlayerLocalSubtitleSource(identityURL: URL(string: choice.url)!,
                data: Data(count: bytes), permitsUse: { current })
            cached.remember(choice, source: source, player: mpv, load: 2)
        }
        retain(file, bytes: 50)
        precondition(cached.source(for: file, player: mpv, load: 2) != nil)
        precondition(cached.source(for: file, player: MPVMetalViewController(), load: 2) == nil)
        precondition(cached.source(for: file, player: mpv, load: 3) == nil)
        retain(another, bytes: 40)
        precondition(cached.source(for: file, player: mpv, load: 2) == nil)
        precondition(cached.source(for: another, player: mpv, load: 2)?.data.count == 40)
        current = false
        precondition(cached.source(for: another, player: mpv, load: 2) == nil)
        mpv.mountedURL = nil
        mpv.alignedExternalSubtitle = .init(url: file.url, title: "Selected", lang: "en")
        let av = AVPlayerEngineController()
        own.remember(personal, player: av, load: 2)
        av.externalLocalSubtitleID = identity
        precondition(own.file(added, on: av)?.source.data == personal.source.data)
        av.externalLocalSubtitleID = pool.url
        precondition(own.file(added, on: av) == nil)
        guard case .community = mounted(av, added, [file]) else { preconditionFailure() }
        precondition(menu(av).pooled.isEmpty && menu(av).addons.count == 2)
        av.externalLocalSubtitleID = URL(string: file.url)
        precondition(menu(av).pooled.count == 1 && menu(av).addons.count == 1)
        let native = AetherEngineController()
        own.remember(personal, player: native, load: 2)
        native.mountedCaptionURLs = [identity.absoluteString]
        precondition(own.file(added, on: native)?.subtitleKey == personal.subtitleKey)
        native.mountedCaptionURLs = [file.url]
        precondition(own.file(added, on: native) == nil)
        guard case .addon = mounted(native, added, [another, file]) else { preconditionFailure() }
        precondition(menu(native).addons.count == 1)
        TrackSelector.preferred = "en"
        precondition(menu(native).addons.isEmpty && menu(native).counts["fr"] == 1)
        native.mountedCaptionURLs = []
        precondition(menu(native, list: Array(repeating: file, count: 90)).counts["en"] == 65)
        let best = AddonSubtitle(url: "https://example.invalid/best", lang: "en-GB",
                                  addonName: "Other provider", releaseName: match)
        let choicesMenu = menu(native, list: Array(repeating: file, count: 90) + [best])
        let rows = choicesMenu.rows(language: "en", primary: 4, release: release, loadingURL: nil, preferred: nil,
            addonBadge: { $0.url == best.url ? "Timing verified" : nil }, poolBadge: { _ in nil })
        precondition(rows.filter(\.header).map(\.label) == ["Added", "Embedded", "External"])
        precondition(rows.filter(\.selected).map(\.accessibilityID) == ["subtitles.primary.4"])
        precondition(rows.filter { !$0.header }.count == choicesMenu.counts["en"])
        precondition(rows.first { $0.label == "Images" }?.choice == nil)
        let links = rows.compactMap { row -> String? in
            if case .addon(let sub) = row.choice { return sub.url }
            return nil
        }
        precondition(links.count == 60 && links.first == best.url)
        precondition(rows.first { $0.label == best.captionMenuTitle }?.detail == "EN-GB · Release match · Timing verified")
        precondition(rows.allSatisfy { !($0.label + $0.detail + ($0.accessibilityID ?? "")).contains("example.invalid") })
        let off = choicesMenu.rows(language: "en", primary: nil, release: absent, loadingURL: best.url,
            preferred: nil, addonBadge: { _ in nil }, poolBadge: { _ in nil })
        precondition(off.allSatisfy { !$0.selected })
        precondition(CaptionMenu.presentation(added).lang == "en-gb")
        precondition(rows.contains { $0.accessibilityID == "subtitles.primary.4" && $0.detail.contains("EN-GB") })
        precondition(rows.contains { $0.label == best.captionMenuTitle && $0.detail.contains("EN-GB") })
        precondition(CaptionMenu.secondTrackNotice(supportsTwo: false, aligned: false, tracks: tracks) != nil)
        precondition(CaptionMenu.secondTrackNotice(supportsTwo: true, aligned: true, tracks: tracks) != nil)
        precondition(CaptionMenu.secondTrackNotice(supportsTwo: true, aligned: false, tracks: [added, unavailable]) != nil)
        precondition(CaptionMenu.secondTrackNotice(supportsTwo: true, aligned: false, tracks: tracks) == nil)
        precondition(CaptionMenu.secondaryTracks([added, added, unavailable, embedded]) == [embedded])
        let firstAudio = MPVTrack(id: 181, type: "audio", title: "Hi-Fi", lang: "pob",
                                  selected: false, original: true)
        let shown = CaptionMenu.presentation(firstAudio)
        precondition(shown.id == firstAudio.id && shown.lang == "pt-br" && shown.title.contains("Original"))
        let sdh = MPVTrack(id: 831, type: "sub", title: "Dialogue", lang: "en",
                           selected: true, hearingImpaired: true)
        precondition(CaptionMenu.presentation(sdh).title.contains("SDH"))
        print("PASS caption menus, private file re-picks, primary timing identity, ISO aliases, retained Off, private labels and exact release priority")
    }
}

// Minimal host boundaries for the maintained menu policies. The values stay entirely local.
struct PlayerAlignedSubtitleSelection { let url: String, title: String, lang: String }
struct AddonSubtitle: Equatable {
    let url: String, lang: String, addonName: String
    var releaseName: String?
}
struct NetworkShareSubtitle: Equatable { var language: String?; var label = "Local file" }
enum SubtitlePoolClient {
    struct PooledSubtitle { let id: Int, lang: String, url: URL }
}
typealias PlayerLoadToken = Int
enum SubtitleFileBudget { static let maximumBytes = 64 }
struct PlayerLocalSubtitleSource {
    let identityURL: URL
    let data: Data
    let permitsUse: () -> Bool
}
enum ViewerSubtitleFile {
    struct Loaded { let source: PlayerLocalSubtitleSource, subtitleKey: String }
}
@MainActor protocol PlayerEngine: AnyObject {
    func tracks(ofType type: String) -> [MPVTrack]
    var supportsSecondarySubtitles: Bool { get }
    var primarySubtitleID: Int { get }
    var activeLoadToken: Int? { get }
    var alignedExternalSubtitle: PlayerAlignedSubtitleSelection? { get }
}
extension PlayerEngine {
    func tracks(ofType type: String) -> [MPVTrack] { [] }
    var supportsSecondarySubtitles: Bool { false }
    var primarySubtitleID: Int { -1 }
}
@MainActor final class MPVMetalViewController: PlayerEngine {
    var supportsSecondarySubtitles = false
    var primarySubtitleID = -1
    var subtitleRows: [MPVTrack] = []
    func tracks(ofType type: String) -> [MPVTrack] { subtitleRows }
    var activeLoadToken: Int? = 2
    var alignedExternalSubtitle: PlayerAlignedSubtitleSelection?
    var originalTrack: Int?
    var mountedURL: String?
    func isMountedAddonSubtitle(track: Int, load: Int, url: URL, key: String) -> Bool {
        load == activeLoadToken && track == originalTrack && url.absoluteString == (mountedURL ?? alignedExternalSubtitle?.url)
    }
}
@MainActor final class AVPlayerEngineController: PlayerEngine {
    var alignedExternalSubtitle: PlayerAlignedSubtitleSelection?
    var activeLoadToken: Int? = 2
    static let externalSubtitleTrackID = 4
    var externalLocalSubtitleID: URL?
}
@MainActor final class AetherEngineController: PlayerEngine {
    var alignedExternalSubtitle: PlayerAlignedSubtitleSelection?
    var activeLoadToken: Int? = 2
    var mountedCaptionURLs = Set<String>()
    func isDownloadSubtitle(track: Int, file: URL) -> Bool {
        track == 4 && mountedCaptionURLs.contains(file.absoluteString)
    }
}
enum SubtitleTimingCoordinator {
    static func embeddedKey(language: String, title: String) -> String { language + ":" + title }
    static func poolKey(id: String) -> String { id }
    static func addonKey(url: String) -> String { url }
}
@MainActor enum TrackSelector {
    static var preferred: String?
    static func keepingPreferredSubtitleLanguages<T>(_ items: [T], languages: [String]? = nil, language: (T) -> String) -> [T] {
        guard let preferred else { return items }
        return items.filter { [preferred, "und"].contains(language($0)) }
    }
}
