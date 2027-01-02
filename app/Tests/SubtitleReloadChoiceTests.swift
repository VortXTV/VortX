import Foundation

// The recovery runner supplies both actual capture methods. Vary just the inventory and the
// engine's mount receipt. Matching a new embedded track uses the real recovery policy.
struct AddonSubtitle {
    var url = "https://example.invalid/sub"
    var captionMenuTitle = "Dialogue"
    var lang = "en"
    var releaseName: String? = nil
    var forced = false
    var streamSession: UUID? = nil
}
struct PooledSubtitle { let id: Int; let url: URL; let contentKey = "title" }
enum TrackPreferences { case current }
enum MoatConsent { static let contributeAndConsume = true }
struct VortXSyncManager { static let shared = Self(); let isSignedIn = true }
enum DiagnosticsLog { static func log(_ category: String, _ message: String) {} }
enum VXProbe { static func event(_ category: String, _ message: String) {} }
enum AutomaticCaptionChoice {
    static func isForced(_ name: String?, explicit: Bool) -> Bool { explicit }
}
enum CaptionOffers {
    enum Choice { case addon(AddonSubtitle), community(PooledSubtitle), track, folder }
    static func mountedChoice(player: ReloadFixture, track: MPVTrack, addons: [AddonSubtitle],
                              pooled: [PooledSubtitle]) -> Choice? { player.receipt }
}

final class ReloadFixture {
    var coordinator: ReloadFixture { self }
    var player: ReloadFixture? { self }
    var alignedExternalSubtitle: (url: String, title: String, lang: String)?
    var selectedAetherExternalSubtitle: (url: String, title: String, lang: String)?
    var seriesSubtitleMemoryKey: String? = "show"
    var subtitleMenuFiles: [AddonSubtitle] = []
    var pooledSubs: [PooledSubtitle] = []
    var receipt: CaptionOffers.Choice?
    var subtitleTracks = [MPVTrack(id: 4, type: "sub", title: "Dialogue", lang: "eng", selected: true,
                                   isAddedSubtitle: true)]
    var primarySubtitleTrack: MPVTrack? { subtitleTracks.first { $0.selected } }
    var supportsSecondarySubtitles: Bool { false }
    var primarySubtitleID: Int { -1 }
    var pendingSubtitleReapply: SubtitleChoice?
    var hasStartedPlaying = false
    var userPickedSubtitle = true
    var autoAddonSubTried = true
    let hasDownloadSubtitle = false
    let activeLoadToken = 4
    let communityContentKey = "title"
    var subtitleLoadingURL: String?
    var addonSubsOwner: ReloadFixture? { self }
    var load: Int { activeLoadToken }
    var addonSubsResolution: ReloadFixture { self }
    var pending: Int?
    var addonSubsRequests: ReloadFixture { self }
    let isDiscovering = false
    var subtitleTiming: ReloadFixture { self }
    var actions: [String] = []
    func bindSubtitleTiming() {}
    func subtitleEnded() { actions.append("end") }
    func noteEmbeddedSubtitleTiming(_ id: Int) { actions.append("timing " + String(id)) }
    func setSubtitleTrack(_ id: Int) { actions.append("select " + String(id)) }
    func reapplySubtitleChoice(_ choice: SubtitleChoice) { actions.append(choice == .off ? "off" : "file") }
    func applySubtitleDecision(track: Int, visible: Bool) { actions.append("auto " + String(track)) }
    func langName(_ language: String) -> String { language }
    struct Decision {
        let track = 91, visible = true, external = false
        let forcedFile: String? = nil
        var source: Decision { self }
        let rawValue = "automatic"
    }
    func subtitleLoadDecision(_ preferences: TrackPreferences) -> Decision { Decision() }

    var replayTools: ReloadFixture { self }
    var infusePreviewTracks: ReloadFixture { self }
    var mountedViewerCaptions: ReloadFixture { self }
    var transferredSubtitle: ReloadFixture? { personal ? self : nil }
    var mountedForcedFiles: ReloadFixture { self }
    var personal = false
    func ownsTemporarySubtitle(on: ReloadFixture?) -> Bool { false }
    func selected(in: ReloadFixture?) -> Bool { false }
    func selected(on: ReloadFixture?) -> Bool { personal }
    func file(_ track: MPVTrack, on player: ReloadFixture) -> Bool? { personal ? true : nil }
    func forcedFile(track: Int, series: String, player: ReloadFixture) -> (identity: URL, language: String)? { nil }
}

@main
enum SubtitleReloadChoiceTests {
    static func main() {
        var failures = 0
        func check(_ ok: Bool, _ name: String) {
            print((ok ? "PASS " : "FAIL ") + name)
            if !ok { failures += 1 }
        }
        for tv in [false, true] {
            let host = tv ? "tvOS" : "iOS/Mac"
            let fixture = ReloadFixture()
            func capture() -> SubtitleChoice { tv ? fixture.captureTV() : fixture.captureTouch() }
            func restoresLabel() -> Bool {
                let rows = fixture.subtitleTracks + [
                    MPVTrack(id: 6, type: "sub", title: "Other", lang: "en", selected: false),
                    MPVTrack(id: 71, type: "sub", title: "Dialogue", lang: "en", selected: false)]
                return AppleTrackRecoveryPolicy.subtitleAction(choice: capture(), tracks: rows,
                    pooledChoiceAvailable: false) == .selectEmbedded(71)
            }
            var sub = AddonSubtitle(streamSession: UUID())
            fixture.subtitleMenuFiles = [sub]
            fixture.receipt = .addon(sub)
            check(restoresLabel(), host + " stream file becomes the exact new embedded label")
            fixture.alignedExternalSubtitle = (sub.url, sub.captionMenuTitle, sub.lang)
            check(restoresLabel(), host + " aligned stream file does not follow the old URL")
            fixture.pendingSubtitleReapply = .off
            check(capture() == .off, host + " a pending Off wins over a stale aligned file on a second reload")
            fixture.pendingSubtitleReapply = nil
            fixture.alignedExternalSubtitle = ("https://0123456789abcdef01234567.file.invalid/", "Private", "eng")
            check(capture() == .off, host + " a private identity reported before its track cannot supply a label")
            fixture.alignedExternalSubtitle = nil
            fixture.selectedAetherExternalSubtitle = (sub.url, sub.captionMenuTitle, sub.lang)
            check(restoresLabel(), host + " Aether stream file does not follow the old URL")
            fixture.selectedAetherExternalSubtitle = nil
            sub.streamSession = nil
            sub.forced = true
            fixture.receipt = .addon(sub)
            check(restoresLabel(), host + " forced file without its scoped installation keeps only the label")
            fixture.receipt = nil
            check(restoresLabel(), host + " an unproved added file never becomes an explicit Off")
            sub.forced = false
            fixture.receipt = .addon(sub)
            check(capture() == .external(url: sub.url, title: sub.captionMenuTitle, lang: sub.lang),
                  host + " an exact installed add-on remains restorable")
            fixture.receipt = .community(.init(id: 51, url: URL(string: sub.url)!))
            check(capture() == .pooled(id: 51), host + " the exact pool ID survives")
            fixture.receipt = nil
            fixture.personal = true
            check(capture() == .off, host + " a personal file cannot supply a reload label")
            fixture.personal = false
            fixture.subtitleTracks = []
            check(capture() == .off, host + " manual Off is preserved")
            func restore(_ initial: Bool = false) {
                if tv { fixture.restoreTV(applyAutomaticSelections: initial) }
                else { fixture.restoreTouch(applyAutomaticSelections: initial) }
            }
            fixture.pendingSubtitleReapply = .off
            restore(true)
            check(fixture.actions == ["off"] && fixture.userPickedSubtitle, host + " Off cannot release Auto")
            fixture.actions = []
            let label = SubtitleChoice.label(lang: "eng", title: "Dialogue")
            fixture.pendingSubtitleReapply = label
            restore(true)
            check(fixture.actions.isEmpty && capture() == label,
                  host + " audio-only discovery and an early retry keep the intended label")
            fixture.subtitleTracks = [MPVTrack(id: 9, type: "sub", title: "Other", lang: "en", selected: false)]
            restore()
            check(fixture.actions == ["timing 9", "select 9"] && fixture.pendingSubtitleReapply == nil,
                  host + " a language match uses only its own timing before selecting the new ID")
            fixture.actions = []
            fixture.subtitleTracks = []
            fixture.pendingSubtitleReapply = label
            fixture.hasStartedPlaying = true
            restore()
            restore()
            check(fixture.actions == ["end", "timing 91", "auto 91"] && fixture.pendingSubtitleReapply == nil &&
                  !fixture.userPickedSubtitle && !fixture.autoAddonSubTried,
                  host + " no subtitle inventory at playback releases normal automatic selection once")
            fixture.actions = []
            fixture.userPickedSubtitle = true
            fixture.pendingSubtitleReapply = label
            fixture.subtitleTracks = [MPVTrack(id: 11, type: "sub", title: "Dialogue", lang: "fr", selected: false),
                MPVTrack(id: 12, type: "sub", title: "Dialogue", lang: "en", selected: false, isAddedSubtitle: true)]
            restore(true)
            check(fixture.actions == ["end", "timing 91", "auto 91"],
                  host + " neither another language nor another added file can satisfy the label")

        }
        if failures > 0 { exit(1) }
    }
}
