import Foundation
import os

/// The source categories the ranking system recognises. `mediaServer` is FIRST so `allCases` (the fresh-install
/// default order) puts your own servers at the top, which is what a person who connects one expects.
enum SourceType: String, CaseIterable, Codable, Sendable {
    case mediaServer = "mediaServer"
    case debrid  = "debrid"
    case usenet  = "usenet"
    case torrent = "torrent"
    case direct  = "direct"

    var label: String {
        switch self {
        case .mediaServer: return "My Servers"
        case .debrid:  return "Debrid"
        case .usenet:  return "Usenet"
        case .torrent: return "Torrent"
        case .direct:  return "Direct"
        }
    }

    var detail: String {
        switch self {
        case .mediaServer: return "Direct play from your Plex, Jellyfin, and Emby servers"
        case .debrid:  return "Real-Debrid, AllDebrid, Premiumize, TorBox, Debrid-Link"
        case .usenet:  return "NZB / Usenet sources"
        case .torrent: return "BitTorrent info-hash streams"
        case .direct:  return "Plain HTTP/HTTPS streams from add-ons"
        }
    }
}

/// One-tap source presets that set the quality caps + source-type order together, so a viewer can pick a
/// taste ("biggest/best files" vs "save data") without tuning each control. Applying one writes the same
/// `@Published` knobs the Settings controls bind to, so their `didSet`s persist + invalidate caches, and every
/// knob it sets is captured per-profile by the Settings `onChange(of: rankingSignature)` trigger exactly like a
/// manual edit. Presets leave the keyword/regex filters and safety mode alone (those are user-owned).
enum SourcePreset: String, CaseIterable, Identifiable, Sendable {
    case bestQuality, balanced, dataSaver
    var id: String { rawValue }
    var label: String {
        switch self {
        case .bestQuality: return "Best Quality"
        case .balanced:    return "Balanced"
        case .dataSaver:   return "Data Saver"
        }
    }
    var detail: String {
        switch self {
        case .bestQuality: return "Highest resolution, no size cap. Best for fast connections and big screens."
        case .balanced:    return "High quality with a sane size cap, so nothing absurdly large auto-plays."
        case .dataSaver:   return "Caps at 1080p and small files, instant sources only. Best on cellular or a tight plan."
        }
    }
}

/// The read surface `StreamRanking` needs from source preferences at score / filter time. Immutable
/// `Snapshot` values conform; the main-actor UI singleton does not cross this boundary. Task-local
/// worker captures and the checked owner publication avoid mutable UI reads. Keep it in lockstep.
protocol SourcePrefsReading {
    var useAddonOrder: Bool { get }
    var typeOrder: [SourceType] { get }
    var noFiltersActive: Bool { get }
    var keywordsAreRegex: Bool { get }
    var excludeRegex: NSRegularExpression? { get }
    var includeRegex: NSRegularExpression? { get }
    var excludeTerms: [String] { get }
    var patternTerms: [String] { get }
    var includeTerms: [String] { get }
    /// Smart Source Selection (Lane A): parsed Prefer terms (a ranking BOOST, never a filter), the Avoid
    /// behavior ("hide" = today's exact drop, "rank" = sink but keep visible), and the auto-pick-my-best
    /// routing flag. All read via the frozen Snapshot so the off-main rank never races the singleton.
    var preferTerms: [String] { get }
    var avoidBehavior: String { get }
    var autoPickBest: Bool { get }
    var safetyMode: String { get }
    var instantOnly: Bool { get }
    var hideDeadTorrents: Bool { get }
    var excludeAV1: Bool { get }
    var hdrOnly: Bool { get }
    var maxResolution: Int { get }
    var minResolution: Int { get }
    var hideUnknownResolution: Bool { get }
    var preferredAudioOnly: Bool { get }
    var maxFileSizeGB: Double { get }
    func tierWeight(for type: SourceType) -> Int
    func matches(_ regex: NSRegularExpression, _ text: String) -> Bool
}

/// Persisted source-ranking preferences.
/// Observed by SettingsView and read by StreamRanking at score time.
@MainActor
final class SourcePreferences: ObservableObject {
    static let shared = SourcePreferences()

    // Internal (not private) so ProfileStore.applyPlayback writes the same flat keys the singleton reads,
    // instead of re-typing the literal strings (they were the last two duplicated literals in that path).
    nonisolated static let orderKey              = "stremiox.streaming.sourceTypeOrder"
    nonisolated static let addonOrderKey         = "stremiox.streaming.useAddonOrder"
    nonisolated static let excludeKey            = "stremiox.streaming.excludeKeywords"
    nonisolated static let includeKey            = "stremiox.streaming.includeKeywords"
    nonisolated static let safetyKey             = "stremiox.streaming.safetyMode"
    nonisolated static let hideDeadKey           = "stremiox.streaming.hideDeadTorrents"
    nonisolated static let instantOnlyKey        = "stremiox.streaming.instantOnly"
    nonisolated static let maxResolutionKey      = "stremiox.streaming.maxResolution"
    nonisolated static let minResolutionKey      = "stremiox.streaming.minResolution"
    nonisolated static let hideUnknownResKey     = "stremiox.streaming.hideUnknownResolution"
    nonisolated static let preferredAudioKey     = "stremiox.streaming.preferredAudioOnly"
    nonisolated static let maxFileSizeKey        = "stremiox.streaming.maxFileSizeGB"
    nonisolated static let titleMatchThresholdKey = "stremiox.streaming.titleMatchThreshold"
    nonisolated static let hdrOnlyKey            = "stremiox.streaming.hdrOnly"
    nonisolated static let excludeAV1Key         = "stremiox.streaming.excludeAV1"
    nonisolated static let defaultSortKey        = "stremiox.streaming.defaultSourceSort"
    nonisolated static let regexKey              = "stremiox.streaming.keywordsAreRegex"
    // Smart Source Selection (Lane A). NEW keys use the vortx.* namespace (the 0.4 rename lands the older
    // stremiox.* keys via a separate dual-read directive; these fresh keys are born vortx.* directly, no
    // migration). Per-profile: they ARE part of Profiles.PlaybackPrefs (folded in exactly like the 13
    // sibling stream-filter knobs), so ProfileStore.applyPlayback captures-before-switch and writes these
    // keys, reload() re-syncs the singleton on a switch, and a Kids profile keeps its own parent-set
    // Avoid words + Avoid behavior instead of a global setting leaking across profiles.
    nonisolated static let preferKey             = "vortx.streaming.preferKeywords"
    nonisolated static let avoidBehaviorKey      = "vortx.streaming.avoidBehavior"
    nonisolated static let autoPickBestKey       = "vortx.streaming.autoPickBest"
    // Spoiler-safe mode (detail-page DISPLAY preference, not a ranking/filter knob). When on, an UNWATCHED
    // series episode shows its thumbnail blurred and its synopsis withheld behind a reveal affordance on the
    // detail episode list, so upcoming-episode art and descriptions do not spoil the show; a per-episode tap
    // (iOS/Mac) or focus (tvOS) reveals just that one episode. Global (NOT per-profile, like the existing
    // thumbnail-blur setting) and READ-ONLY against the watch state, so it never touches ranking or watch
    // writes and is deliberately absent from rankingSignature / the ranker Snapshot / reload().
    nonisolated static let spoilerSafeKey        = "vortx.detail.spoilerSafe"

    /// Documented per-profile stream-filter defaults, in ONE place. `init()` / `reload()` seed the
    /// string-valued props from these (an absent flat key already reads as the same intrinsic zero /
    /// false for the numeric and Bool ones), and `ProfileStore.applyPlayback` writes these back to the
    /// flat keys when a profile SWITCH lands on a profile that never recorded a field, so the new
    /// profile no longer INHERITS the previously active profile's value (b176 / #117). Change a default
    /// here and both the seed and the switch-reset move together, so the two can never drift.
    nonisolated static let defaultSafetyMode            = "off"
    /// Every id the Safety filter may hold, in Picker order (SourcesiOS/iOSSettingsView + SourcesTV/SettingsView
    /// render these tags). Named here, next to the default, because the ids used to exist ONLY as Picker tags:
    /// with no list to validate against, a synced doc could carry any string, `safetyMode != "off"` would read
    /// it as safety-ON, and the Picker had no matching tag to show it with (the webapp shipped "moderate" for
    /// exactly this reason). ProfileStore gates incoming values against this.
    nonisolated static let safetyModes: [String]        = ["off", "balanced", "strict"]
    nonisolated static let defaultInstantOnly           = false
    nonisolated static let defaultHideDeadTorrents      = false
    nonisolated static let defaultHDROnly               = false
    nonisolated static let defaultExcludeAV1            = false
    nonisolated static let defaultExcludeKeywords       = ""
    nonisolated static let defaultIncludeKeywords       = ""
    nonisolated static let defaultKeywordsAreRegex      = false
    nonisolated static let defaultMaxResolution         = 0
    nonisolated static let defaultMaxFileSizeGB         = 0.0
    nonisolated static let defaultTitleMatchThreshold   = 0
    nonisolated static let defaultMinResolution         = 0
    nonisolated static let defaultHideUnknownResolution = false
    nonisolated static let defaultPreferredAudioOnly    = false
    nonisolated static let defaultUseAddonOrder         = false
    // Smart Source Selection (Lane A) defaults. `avoidBehavior` defaults to "hide" so out of the box the
    // Avoid words behave EXACTLY as today's exclude-keyword drop; the viewer opts into "rank" to keep
    // avoided sources visible but demoted. Prefer is empty and auto-pick is off by default.
    nonisolated static let defaultPreferKeywords        = ""
    nonisolated static let defaultAvoidBehavior         = "hide"
    nonisolated static let defaultAutoPickBest          = false
    /// Spoiler-safe mode defaults ON, so a fresh install protects upcoming-episode art + synopses out of the
    /// box. An absent flat key reads as this default (no migration needed).
    nonisolated static let defaultSpoilerSafe           = true
    /// A fresh install's source-type priority: the declared `SourceType` order (Debrid, Usenet,
    /// Torrent, Direct), which is exactly the order `readOrder()` fills in for any missing type.
    nonisolated static let defaultTypeOrder: [SourceType] = SourceType.allCases
    /// The default type order as the comma-joined raw string the flat key stores.
    nonisolated static var defaultTypeOrderCSV: String { defaultTypeOrder.map(\.rawValue).joined(separator: ",") }

    // Max possible quality score is ~13,800 (4K + cached + remux + HDR + atmos + file-size cap).
    // A 15,000-point tier gap means the preferred type ALWAYS beats a lower type regardless of quality.
    // FIVE slots now (media servers is the added top tier): the 15k step is preserved, so the ladder
    // invariant (cache +8000 clears the ~5,800 quality spread but stays under the step; junk -100,000 sinks
    // below the ~73.8k legit ceiling) still holds. See architecture.md "StreamRanking weight relationships".
    fileprivate nonisolated static let tierWeights = [60_000, 45_000, 30_000, 15_000, 0]

    @Published var typeOrder: [SourceType] {
        didSet {
            publishReadingSnapshot()
            UserDefaults.standard.set(
                typeOrder.map(\.rawValue).joined(separator: ","),
                forKey: Self.orderKey
            )
            StreamRanking.invalidateCaches()   // memoized scores embed the tier weights
        }
    }

    @Published var useAddonOrder: Bool {
        didSet { publishReadingSnapshot(); UserDefaults.standard.set(useAddonOrder, forKey: Self.addonOrderKey) }
    }

    /// Comma-separated words to hide from the stream list (matched in the lowercased name+description+
    /// filename). Empty = no filtering. e.g. "cam, ts, hindi".
    @Published var excludeKeywords: String {
        didSet { rebuildKeywordRegexes(); UserDefaults.standard.set(excludeKeywords, forKey: Self.excludeKey) }
    }
    /// Comma-separated words a stream MUST contain to be shown. Empty = no allow-list. e.g. "remux, atmos".
    @Published var includeKeywords: String {
        didSet { rebuildKeywordRegexes(); UserDefaults.standard.set(includeKeywords, forKey: Self.includeKey) }
    }
    /// Treat Hide / Require words as full case-insensitive REGEX patterns instead of comma-separated
    /// substrings, for power users (e.g. require `2160p.*(remux|bluray)`, hide `\b(cam|ts|hdts)\b`). Off by
    /// default. An invalid pattern compiles to nil and simply applies no keyword filter (fail-open), so a
    /// typo can never hide every source. The two fields keep their own meaning: Hide = drop on match,
    /// Require = drop on no-match.
    @Published var keywordsAreRegex: Bool {
        didSet { rebuildKeywordRegexes(); UserDefaults.standard.set(keywordsAreRegex, forKey: Self.regexKey) }
    }
    /// Compiled forms of the keyword fields when `keywordsAreRegex` is on; nil when off, empty, or the
    /// pattern is invalid. Rebuilt whenever a field or the toggle changes, so the per-stream filter never
    /// recompiles in its hot loop.
    private(set) var excludeRegex: NSRegularExpression?
    private(set) var includeRegex: NSRegularExpression?
    /// Smart Source Selection (Lane A) - Prefer words: comma-separated terms that BOOST a matching source
    /// within its tier (a ranking nudge, never a filter, so it can never empty a list). Always matched as
    /// substrings (comma-separated), independent of the Hide/Require regex toggle. Empty = no boost.
    @Published var preferKeywords: String {
        didSet { publishReadingSnapshot(); UserDefaults.standard.set(preferKeywords, forKey: Self.preferKey); StreamRanking.invalidateCaches() }
    }
    /// Smart Source Selection (Lane A) - what "Avoid" (the Hide words / exclude terms) does. "hide" (default)
    /// DROPS a matching source exactly as today's exclude-keyword filter; "rank" keeps it VISIBLE but sinks
    /// its score far below the tier spread. CAM/TS and other junkClass sources stay HARD-hidden by the Safety
    /// filter in BOTH modes regardless of this setting.
    @Published var avoidBehavior: String {
        didSet { publishReadingSnapshot(); UserDefaults.standard.set(avoidBehavior, forKey: Self.avoidBehaviorKey); StreamRanking.invalidateCaches() }
    }
    /// Smart Source Selection (Lane A) - Auto-pick my best source: when on, the detail Play action plays the
    /// single best ranked source straight away (the existing settle + `StreamRanking.best` auto-pick) instead
    /// of surfacing the source list; a secondary/long-press still opens the full list. Off by default.
    @Published var autoPickBest: Bool {
        didSet { publishReadingSnapshot(); UserDefaults.standard.set(autoPickBest, forKey: Self.autoPickBestKey) }
    }
    /// "off" (default), "balanced" (drop CAM/TS/SCR junk), or "strict" (also drop implausible-for-resolution
    /// fakes). Reuses the existing junk classifiers.
    @Published var safetyMode: String {
        didSet { publishReadingSnapshot(); UserDefaults.standard.set(safetyMode, forKey: Self.safetyKey) }
    }
    /// Drop torrents an add-on EXPLICITLY reports as 0-seeders (dead swarms). Off by default. Torrents
    /// with no reported seeder count are kept (unknown is not the same as dead).
    @Published var hideDeadTorrents: Bool {
        didSet { publishReadingSnapshot(); UserDefaults.standard.set(hideDeadTorrents, forKey: Self.hideDeadKey) }
    }
    /// Show only sources that play instantly: cached debrid and plain direct links, never an uncached
    /// debrid result or a raw torrent that has to download first. Off by default.
    @Published var instantOnly: Bool {
        didSet { publishReadingSnapshot(); UserDefaults.standard.set(instantOnly, forKey: Self.instantOnlyKey) }
    }
    /// Cap the resolution of shown sources (0 = unlimited, else 4000 / 1080 / 720). Only drops a source
    /// whose KNOWN resolution exceeds the cap, so unlabelled sources are kept. Off (0) by default.
    @Published var maxResolution: Int {
        didSet { publishReadingSnapshot(); UserDefaults.standard.set(maxResolution, forKey: Self.maxResolutionKey) }
    }
    /// Floor the resolution of shown sources (0 = off, else 720 / 1080 / 2160): "hide everything below
    /// 1080p" (#117). The inverse of `maxResolution`, with the SAME unknown-keeps rule mirrored: it only
    /// drops a source whose KNOWN resolution sits below the floor, so an unlabelled source is never
    /// mistaken for a low one. Off (0) by default.
    @Published var minResolution: Int {
        didSet { publishReadingSnapshot(); UserDefaults.standard.set(minResolution, forKey: Self.minResolutionKey) }
    }
    /// Hide sources with no recognizable resolution token at all (#117). The resolution cap and floor
    /// both deliberately KEEP unlabelled sources; this is the separate opt-in for viewers who want only
    /// sources that state their quality. Off by default.
    @Published var hideUnknownResolution: Bool {
        didSet { publishReadingSnapshot(); UserDefaults.standard.set(hideUnknownResolution, forKey: Self.hideUnknownResKey) }
    }
    /// Best-effort audio-language filter (#117): hide a source only when its parsed language signals
    /// POSITIVELY identify a foreign-audio release (the same conservative detection as the ranking's
    /// foreign-audio demotion, `StreamRanking.languageScore`). A source that states no language, carries
    /// the viewer's language, or is multi-language is ALWAYS kept, so this can never empty a list just
    /// because add-ons do not tag languages. Off by default.
    @Published var preferredAudioOnly: Bool {
        didSet { publishReadingSnapshot(); UserDefaults.standard.set(preferredAudioOnly, forKey: Self.preferredAudioKey) }
    }
    /// Cap the file size of shown sources in GB (0 = unlimited). Only drops a source whose ADVERTISED
    /// size exceeds the cap, so sources with no stated size (many cached / debrid links) are kept.
    /// Off (0) by default. Pairs with `maxResolution` for "1080p but not a 20 GB file".
    @Published var maxFileSizeGB: Double {
        didSet { publishReadingSnapshot(); UserDefaults.standard.set(maxFileSizeGB, forKey: Self.maxFileSizeKey) }
    }
    /// Hide sources whose release name matches the opened title below this percent (0 = off, else one of
    /// `SourceTitleMatch.thresholds`; #172). Applied where a screen assembles its source list for a known title
    /// (`StreamRanking.titleMatched`): a stream naming no release, and a list the threshold would empty, stay.
    @Published var titleMatchThreshold: Int {
        didSet { UserDefaults.standard.set(titleMatchThreshold, forKey: Self.titleMatchThresholdKey) }
    }
    /// Show only HDR / Dolby Vision sources. Off by default (aggressive, hides most SDR releases).
    @Published var hdrOnly: Bool {
        didSet { publishReadingSnapshot(); UserDefaults.standard.set(hdrOnly, forKey: Self.hdrOnlyKey) }
    }
    /// Hide AV1 sources (Apple devices have no AV1 hardware decode, so 4K AV1 struggles). Off by default.
    @Published var excludeAV1: Bool {
        didSet { publishReadingSnapshot(); UserDefaults.standard.set(excludeAV1, forKey: Self.excludeAV1Key) }
    }
    /// The remembered Sources-list sort ("best" / "size" / "seeders"), so the list opens the way the user
    /// last left it. "best" (the engine ranking) by default.
    @Published var defaultSourceSort: String {
        didSet { UserDefaults.standard.set(defaultSourceSort, forKey: Self.defaultSortKey) }
    }

    /// Spoiler-safe mode: see `spoilerSafeKey`. A pure DISPLAY preference the detail episode list reads; it is
    /// NOT a ranking / filter input, so it is deliberately kept out of `rankingSignature`, `noFiltersActive`,
    /// the ranker `Snapshot`, and the per-profile `reload()` (it is global, exactly like the thumbnail-blur
    /// setting). The detail views observe the same flat key via `@AppStorage`, so a later Settings toggle bound
    /// to this property and the views stay in sync through UserDefaults.
    @Published var spoilerSafe: Bool {
        didSet { UserDefaults.standard.set(spoilerSafe, forKey: Self.spoilerSafeKey) }
    }

    /// True when none of the opt-in filters are engaged, so the ranking can take its no-op fast path.
    /// Prefer terms count as "active" too: even though they only BOOST (never filter), keeping the fast
    /// path off when any exist means the ranker always applies the prefer nudge (Lane A). Avoid terms in
    /// "rank" mode still register through `keywordFilterActive` (they are exclude terms), so they too keep
    /// the fast path off, which is what the rank-mode scoring needs.
    var noFiltersActive: Bool {
        patternTerms.isEmpty && !keywordFilterActive && preferTerms.isEmpty && safetyMode == "off"
            && !hideDeadTorrents && !instantOnly && !hdrOnly && !excludeAV1 && maxResolution == 0
            && minResolution == 0 && !hideUnknownResolution && !preferredAudioOnly && maxFileSizeGB == 0
    }

    /// Whether the Hide / Require fields impose any filter, accounting for regex vs substring mode.
    var keywordFilterActive: Bool {
        keywordsAreRegex ? (excludeRegex != nil || includeRegex != nil)
                         : (!excludeTerms.isEmpty || !includeTerms.isEmpty)
    }

    /// A compact fingerprint of every preference that changes stream FILTERING or RANKING order. The detail
    /// source list memoizes its expensive ranked-groups computation and folds this into the cache key, so a
    /// settings change (a new keyword filter, a different sort, add-on order on or off) invalidates that cache
    /// even when the stream set itself is unchanged. Keep in sync with what `applyUserFilters` / `rankedGroups`
    /// / `best` actually read.
    var rankingSignature: String {
        playbackSignature + "|patterns=" + String(patternRevision)
    }

    // The account register is separate from the flat playback preferences. Loading a peer's
    // patterns must refresh ranking without manufacturing a playback edit for that profile.
    private var patternRevision: UInt64 = 0
    @Published private(set) var patternTerms: [String] = []
    func publishPatternTerms(_ terms: [String]) {
        guard patternTerms != terms else { return }
        patternRevision &+= 1
        patternTerms = terms
        publishReadingSnapshot()
        StreamRanking.invalidateCaches()
    }

    var playbackSignature: String {
        [typeOrder.map(\.rawValue).joined(separator: ","),
         useAddonOrder ? "1" : "0",
         defaultSourceSort,
         excludeKeywords, includeKeywords, keywordsAreRegex ? "1" : "0",
         safetyMode,
         hideDeadTorrents ? "1" : "0",
         instantOnly ? "1" : "0",
         String(maxResolution),
         String(minResolution),
         hideUnknownResolution ? "1" : "0",
         preferredAudioOnly ? "1" : "0",
         String(maxFileSizeGB),
         String(titleMatchThreshold),
         hdrOnly ? "1" : "0",
         excludeAV1 ? "1" : "0",
         // Smart Source Selection (Lane A): the Prefer words and the Avoid behavior both change RANK order,
         // and the auto-pick flag changes which source Play lands on, so all three must invalidate the
         // detail memo when they change (per the off-main race + memo contract).
         preferKeywords, avoidBehavior, autoPickBest ? "1" : "0",
         // Preferred audio languages live in TrackPreferences (a separate UserDefaults key), but the ranker's
         // score() reads them via languageScore -> a -5000 foreign-audio demotion that reorders results. Fold them
         // in so the detail memo invalidates when the viewer changes preferred audio language.
         TrackPreferences.current.audioLanguages.joined(separator: ",")].joined(separator: "|")
    }

    /// Parsed, lowercased, non-empty exclude / include terms (substring mode).
    var excludeTerms: [String] { Self.terms(excludeKeywords) }
    var includeTerms: [String] { Self.terms(includeKeywords) }
    /// Parsed, lowercased, non-empty Prefer terms (Lane A). Always substring mode (the Prefer boost never
    /// uses regex), so it mirrors excludeTerms/includeTerms exactly.
    var preferTerms: [String] { Self.terms(preferKeywords) }
    private nonisolated static func terms(_ csv: String) -> [String] {
        csv.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces).lowercased() }.filter { !$0.isEmpty }
    }

    /// True if `text` matches `regex` anywhere. Used by the stream filter when regex mode is on.
    func matches(_ regex: NSRegularExpression, _ text: String) -> Bool {
        regex.firstMatch(in: text, options: [], range: NSRange(text.startIndex..., in: text)) != nil
    }

    private func rebuildKeywordRegexes() {
        excludeRegex = Self.compilePattern(excludeKeywords, enabled: keywordsAreRegex)
        includeRegex = Self.compilePattern(includeKeywords, enabled: keywordsAreRegex)
        publishReadingSnapshot()
    }

    /// Compile a user pattern case-insensitively, or nil when regex mode is off, the field is blank, or the
    /// pattern is invalid (fail-open: a bad regex applies no filter rather than hiding everything).
    private nonisolated static func compilePattern(_ pattern: String, enabled: Bool) -> NSRegularExpression? {
        let trimmed = pattern.trimmingCharacters(in: .whitespacesAndNewlines)
        guard enabled, !trimmed.isEmpty else { return nil }
        return try? NSRegularExpression(pattern: trimmed, options: [.caseInsensitive])
    }

    private init() {
        typeOrder       = Self.readOrder()
        useAddonOrder   = UserDefaults.standard.bool(forKey: Self.addonOrderKey)
        excludeKeywords = UserDefaults.standard.string(forKey: Self.excludeKey) ?? Self.defaultExcludeKeywords
        includeKeywords = UserDefaults.standard.string(forKey: Self.includeKey) ?? Self.defaultIncludeKeywords
        safetyMode      = UserDefaults.standard.string(forKey: Self.safetyKey) ?? Self.defaultSafetyMode
        hideDeadTorrents = UserDefaults.standard.bool(forKey: Self.hideDeadKey)
        instantOnly     = UserDefaults.standard.bool(forKey: Self.instantOnlyKey)
        maxResolution   = UserDefaults.standard.integer(forKey: Self.maxResolutionKey)
        minResolution   = UserDefaults.standard.integer(forKey: Self.minResolutionKey)
        hideUnknownResolution = UserDefaults.standard.bool(forKey: Self.hideUnknownResKey)
        preferredAudioOnly = UserDefaults.standard.bool(forKey: Self.preferredAudioKey)
        maxFileSizeGB   = UserDefaults.standard.double(forKey: Self.maxFileSizeKey)
        titleMatchThreshold = SourceTitleMatch.admittedThreshold(
            UserDefaults.standard.object(forKey: Self.titleMatchThresholdKey)) ?? Self.defaultTitleMatchThreshold
        hdrOnly         = UserDefaults.standard.bool(forKey: Self.hdrOnlyKey)
        excludeAV1      = UserDefaults.standard.bool(forKey: Self.excludeAV1Key)
        defaultSourceSort = UserDefaults.standard.string(forKey: Self.defaultSortKey) ?? "best"
        keywordsAreRegex = UserDefaults.standard.bool(forKey: Self.regexKey)
        // Smart Source Selection (Lane A). Absent keys read as the documented defaults ("" / "hide" / false),
        // so a fresh install reproduces today's exact behavior (empty Prefer, Avoid hides, no auto-pick).
        preferKeywords = UserDefaults.standard.string(forKey: Self.preferKey) ?? Self.defaultPreferKeywords
        avoidBehavior  = UserDefaults.standard.string(forKey: Self.avoidBehaviorKey) ?? Self.defaultAvoidBehavior
        autoPickBest   = UserDefaults.standard.object(forKey: Self.autoPickBestKey) as? Bool ?? Self.defaultAutoPickBest
        // Absent key reads as the ON default, so a fresh install is spoiler-safe without any migration. Global
        // (not per-profile), so it is intentionally NOT re-synced in reload() on a profile switch.
        spoilerSafe    = UserDefaults.standard.object(forKey: Self.spoilerSafeKey) as? Bool ?? Self.defaultSpoilerSafe
        rebuildKeywordRegexes()   // didSet does not fire for initial assignment, so seed the compiled forms
    }

    private nonisolated static func readOrder() -> [SourceType] {
        let saved = UserDefaults.standard.string(forKey: orderKey) ?? ""
        var order = saved.split(separator: ",").compactMap { SourceType(rawValue: String($0)) }
        // Media servers migrate to the FRONT when a stored order predates the tier (your own copy outranks
        // everything by default). Idempotent: a user who later reorders it away is never re-migrated (the token
        // is then present). New installs have an empty stored order, so the general append below already fronts
        // it (mediaServer is the first `allCases`).
        if !order.isEmpty, !order.contains(.mediaServer) { order.insert(.mediaServer, at: 0) }
        for t in SourceType.allCases where !order.contains(t) { order.append(t) }
        return order
    }

    /// Re-read both keys from UserDefaults into the published props. The singleton reads them only
    /// at init, so a profile switch (which rewrites the flat keys) must call this to take effect
    /// live. The didSet observers re-persist the same values (a no-op write) and invalidate the
    /// ranking cache, which is exactly what a source-preference change needs. Call on the main
    /// thread (same contract as the rest of the profile/theme switch path).
    func reload() {
        let d = UserDefaults.standard
        let order = Self.readOrder()
        if typeOrder != order { typeOrder = order }
        let addon = d.bool(forKey: Self.addonOrderKey)
        if useAddonOrder != addon { useAddonOrder = addon }
        // Stream filters, so a per-profile switch re-syncs the in-memory @Published values (not just the
        // type order). Guarded so an unchanged value never churns @Published or rebuilds keyword regexes.
        let safety = d.string(forKey: Self.safetyKey) ?? Self.defaultSafetyMode
        if safetyMode != safety { safetyMode = safety }
        let instant = d.bool(forKey: Self.instantOnlyKey)
        if instantOnly != instant { instantOnly = instant }
        let dead = d.bool(forKey: Self.hideDeadKey)
        if hideDeadTorrents != dead { hideDeadTorrents = dead }
        let hdr = d.bool(forKey: Self.hdrOnlyKey)
        if hdrOnly != hdr { hdrOnly = hdr }
        let av1 = d.bool(forKey: Self.excludeAV1Key)
        if excludeAV1 != av1 { excludeAV1 = av1 }
        let exc = d.string(forKey: Self.excludeKey) ?? Self.defaultExcludeKeywords
        if excludeKeywords != exc { excludeKeywords = exc }
        let inc = d.string(forKey: Self.includeKey) ?? Self.defaultIncludeKeywords
        if includeKeywords != inc { includeKeywords = inc }
        let rx = d.bool(forKey: Self.regexKey)
        if keywordsAreRegex != rx { keywordsAreRegex = rx }
        let maxRes = d.integer(forKey: Self.maxResolutionKey)
        if maxResolution != maxRes { maxResolution = maxRes }
        let minRes = d.integer(forKey: Self.minResolutionKey)
        if minResolution != minRes { minResolution = minRes }
        let hideUnknown = d.bool(forKey: Self.hideUnknownResKey)
        if hideUnknownResolution != hideUnknown { hideUnknownResolution = hideUnknown }
        let prefAudio = d.bool(forKey: Self.preferredAudioKey)
        if preferredAudioOnly != prefAudio { preferredAudioOnly = prefAudio }
        let maxGB = d.double(forKey: Self.maxFileSizeKey)
        if maxFileSizeGB != maxGB { maxFileSizeGB = maxGB }
        let titleMatch = SourceTitleMatch.admittedThreshold(d.object(forKey: Self.titleMatchThresholdKey))
            ?? Self.defaultTitleMatchThreshold
        if titleMatchThreshold != titleMatch { titleMatchThreshold = titleMatch }
        // Smart Source Selection (Lane A). Per-profile now (folded into PlaybackPrefs): a profile switch
        // rewrites these flat keys via applyPlayback, so this guarded re-read re-syncs the singleton's
        // in-memory @Published values on a switch, exactly like the filters above (and also picks up a
        // settings-backup restore). Guarded so an unchanged value never churns @Published.
        let prefer = d.string(forKey: Self.preferKey) ?? Self.defaultPreferKeywords
        if preferKeywords != prefer { preferKeywords = prefer }
        let avoid = d.string(forKey: Self.avoidBehaviorKey) ?? Self.defaultAvoidBehavior
        if avoidBehavior != avoid { avoidBehavior = avoid }
        let autoPick = d.object(forKey: Self.autoPickBestKey) as? Bool ?? Self.defaultAutoPickBest
        if autoPickBest != autoPick { autoPickBest = autoPick }
    }

    /// Dominant-tier score added to a stream so its source type is the primary sort key.
    func tierWeight(for type: SourceType) -> Int {
        let idx = typeOrder.firstIndex(of: type) ?? (typeOrder.count - 1)
        return Self.tierWeights.indices.contains(idx) ? Self.tierWeights[idx] : 0
    }

    /// Move the type at `index` one step toward the top (direction = -1) or bottom (+1).
    func moveType(at index: Int, direction: Int) {
        let target = index + direction
        guard target >= 0, target < typeOrder.count else { return }
        typeOrder.swapAt(index, target)
    }

    /// Apply a one-tap quality preset. Sets instant sources first (debrid/usenet play immediately) and the
    /// per-preset caps; each assignment goes through the published knobs so the Settings UI, the per-profile
    /// capture, and the ranking caches all update as if the user had set them by hand.
    func apply(_ preset: SourcePreset) {
        typeOrder = [.mediaServer, .debrid, .usenet, .torrent, .direct]
        hideDeadTorrents = true
        // Presets own the quality CAPS, so they also clear any resolution floor: leaving a user's 4K
        // floor under Data Saver's 1080p cap would filter out every labelled source.
        minResolution = 0
        switch preset {
        case .bestQuality:
            maxResolution = 0;    maxFileSizeGB = 0;  instantOnly = false; hdrOnly = false; excludeAV1 = false
        case .balanced:
            maxResolution = 0;    maxFileSizeGB = 15; instantOnly = false; hdrOnly = false; excludeAV1 = false
        case .dataSaver:
            maxResolution = 1080; maxFileSizeGB = 4;  instantOnly = true;  hdrOnly = false; excludeAV1 = true
        }
    }
}

// MARK: - Off-main snapshot (the race fix for SourceListModel's detached rank)

extension SourcePreferences {

    /// An immutable capture of the ranking-relevant preferences, taken ON THE MAIN ACTOR. `StreamRanking`
    /// installs one as a task-local (`readingOverride`) around its off-main rank so it never reads the
    /// mutable singleton's in-memory state across threads. The singleton's `@Published` props and the
    /// `excludeRegex` / `includeRegex` references are reassigned on the main thread (Settings edits,
    /// `reload()` on a profile switch); the old main-actor `DetailRankMemo` ran the rank on the main actor,
    /// so moving it into `Task.detached` made this the first off-main reader. Carrying the compiled regex
    /// references is safe: `NSRegularExpression` is documented immutable + thread-safe for matching, so only
    /// the singleton's concurrent REASSIGNMENT was the race, and a snapshot freezes that out.
    struct Snapshot: SourcePrefsReading, Sendable {
        let useAddonOrder: Bool
        let typeOrder: [SourceType]
        let noFiltersActive: Bool
        let keywordsAreRegex: Bool
        let excludeRegex: NSRegularExpression?
        let includeRegex: NSRegularExpression?
        let excludeTerms: [String]
        let includeTerms: [String]
        let preferTerms: [String]
        let avoidBehavior: String
        let autoPickBest: Bool
        let safetyMode: String
        let instantOnly: Bool
        let hideDeadTorrents: Bool
        let excludeAV1: Bool
        let hdrOnly: Bool
        let maxResolution: Int
        let minResolution: Int
        let hideUnknownResolution: Bool
        let preferredAudioOnly: Bool
        let maxFileSizeGB: Double
        var patternTerms: [String] = []

        /// Same logic as `SourcePreferences.tierWeight`, over the snapshotted `typeOrder`.
        func tierWeight(for type: SourceType) -> Int {
            let idx = typeOrder.firstIndex(of: type) ?? (typeOrder.count - 1)
            return SourcePreferences.tierWeights.indices.contains(idx) ? SourcePreferences.tierWeights[idx] : 0
        }
        /// Same matching as `SourcePreferences.matches` (pure; `NSRegularExpression` matching is thread-safe).
        func matches(_ regex: NSRegularExpression, _ text: String) -> Bool {
            regex.firstMatch(in: text, options: [], range: NSRange(text.startIndex..., in: text)) != nil
        }
    }

    /// Capture the ranking-relevant prefs into an immutable, thread-safe `Snapshot`. MUST be called on the
    /// main actor (the singleton is only ever mutated there), so every captured value is mutually consistent.
    func snapshot() -> Snapshot {
        Snapshot(useAddonOrder: useAddonOrder, typeOrder: typeOrder, noFiltersActive: noFiltersActive,
                 keywordsAreRegex: keywordsAreRegex, excludeRegex: excludeRegex, includeRegex: includeRegex,
                 excludeTerms: excludeTerms, includeTerms: includeTerms, preferTerms: preferTerms,
                 avoidBehavior: avoidBehavior, autoPickBest: autoPickBest, safetyMode: safetyMode,
                 instantOnly: instantOnly, hideDeadTorrents: hideDeadTorrents, excludeAV1: excludeAV1,
                 hdrOnly: hdrOnly, maxResolution: maxResolution, minResolution: minResolution,
                 hideUnknownResolution: hideUnknownResolution, preferredAudioOnly: preferredAudioOnly,
                 maxFileSizeGB: maxFileSizeGB, patternTerms: patternTerms)
    }

    private nonisolated static let readingState = OSAllocatedUnfairLock<Snapshot?>(initialState: nil)

    /// Called only by the UI owner after its complete value (including both regexes) changes.
    /// Never persist defaults, notify observers or invalidate ranking while holding the mirror lock.
    private func publishReadingSnapshot() {
        let current = snapshot()
        Self.readingState.withLock { $0 = current }
    }

    /// Before the UI singleton exists, reproduce its read-only initialization exactly. This path
    /// writes no defaults and creates no UI owner; after the first owner publication, in-memory
    /// edits win even if an external defaults writer has not yet called reload().
    private nonisolated static func initialReadingSnapshot() -> Snapshot {
        let defaults = UserDefaults.standard
        let exclude = defaults.string(forKey: excludeKey) ?? defaultExcludeKeywords
        let include = defaults.string(forKey: includeKey) ?? defaultIncludeKeywords
        let prefer = defaults.string(forKey: preferKey) ?? defaultPreferKeywords
        let regex = defaults.bool(forKey: regexKey)
        let excludeRegex = compilePattern(exclude, enabled: regex)
        let includeRegex = compilePattern(include, enabled: regex)
        let excludeTerms = terms(exclude)
        let includeTerms = terms(include)
        let preferTerms = terms(prefer)
        let safetyMode = defaults.string(forKey: safetyKey) ?? defaultSafetyMode
        let hideDead = defaults.bool(forKey: hideDeadKey)
        let instant = defaults.bool(forKey: instantOnlyKey)
        let hdr = defaults.bool(forKey: hdrOnlyKey)
        let av1 = defaults.bool(forKey: excludeAV1Key)
        let maxResolution = defaults.integer(forKey: maxResolutionKey)
        let minResolution = defaults.integer(forKey: minResolutionKey)
        let hideUnknown = defaults.bool(forKey: hideUnknownResKey)
        let preferredAudio = defaults.bool(forKey: preferredAudioKey)
        let maxFileSize = defaults.double(forKey: maxFileSizeKey)
        let keywordFilterActive = regex ? (excludeRegex != nil || includeRegex != nil)
            : (!excludeTerms.isEmpty || !includeTerms.isEmpty)
        let noFiltersActive = !keywordFilterActive && preferTerms.isEmpty && safetyMode == "off"
            && !hideDead && !instant && !hdr && !av1 && maxResolution == 0
            && minResolution == 0 && !hideUnknown && !preferredAudio && maxFileSize == 0
        return Snapshot(
            useAddonOrder: defaults.bool(forKey: addonOrderKey), typeOrder: readOrder(),
            noFiltersActive: noFiltersActive, keywordsAreRegex: regex,
            excludeRegex: excludeRegex, includeRegex: includeRegex,
            excludeTerms: excludeTerms, includeTerms: includeTerms, preferTerms: preferTerms,
            avoidBehavior: defaults.string(forKey: avoidBehaviorKey) ?? defaultAvoidBehavior,
            autoPickBest: defaults.object(forKey: autoPickBestKey) as? Bool ?? defaultAutoPickBest,
            safetyMode: safetyMode, instantOnly: instant, hideDeadTorrents: hideDead,
            excludeAV1: av1, hdrOnly: hdr, maxResolution: maxResolution, minResolution: minResolution,
            hideUnknownResolution: hideUnknown, preferredAudioOnly: preferredAudio,
            maxFileSizeGB: maxFileSize)
    }

    /// The off-main override for the ranker. When installed (by `SourceListModel`'s detached rank via
    /// `readingOverride.withValue(...)`), `reading` returns this frozen snapshot instead of the live
    /// singleton, so the off-main rank cannot race the main-thread mutation. `Task.detached` does NOT
    /// inherit task-locals, so the `withValue` MUST wrap the rank inside the detached task.
    // Explicit checked storage keeps the key nonisolated on compilers whose TaskLocal
    // macro does not carry the property modifier onto its synthesized backing member.
    nonisolated static let readingOverride = TaskLocal<Snapshot?>(wrappedValue: nil)

    /// Worker work keeps its captured task-local preferences. Synchronous callers otherwise read the
    /// latest immutable owner publication without hopping to MainActor or touching Published storage.
    nonisolated static var reading: SourcePrefsReading {
        if let readingOverride = readingOverride.get() { return readingOverride }
        if let current = readingState.withLock({ $0 }) { return current }
        let initial = initialReadingSnapshot()
        return readingState.withLock { current -> Snapshot in
            // A main-actor edit/initialization can finish while defaults are being read. Never
            // overwrite that newer in-memory intent with the delayed startup defaults snapshot.
            if let current { return current }
            current = initial
            return initial
        }
    }
}
