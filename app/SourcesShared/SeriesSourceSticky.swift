import Foundation
import os

/// The source a viewer chose BY HAND for a series, remembered so the next episode keeps picking it.
///
/// diag-21: auto-next re-ranked from scratch on every episode, so the only memory of a manual pick was the
/// in-session `curBinge` string - an add-on-authored `bingeGroup` that cannot match across add-ons at all and,
/// at +2500, loses to the cached (+8000) and source-type (15000) terms anyway. A viewer re-picked their source
/// every single episode. This store is the durable half of the fix: one record per series, per profile, keyed
/// on the app-owned add-on NAME (`manifest.name`, identical in the preload's groups and the engine's) rather
/// than on `bingeGroup` structure, which `SourceIndexContract` forbids parsing.
///
/// An automatic episode transition must respect the known add-on, release and source class. Every accepted
/// first frame anchors them to the source on screen: a viewer's pick seeds the add-on, release, class and
/// floor, and an automatic first frame from another add-on or release (a fallback, a failover hop, Watch Now)
/// re-anchors them, so the binge follows what is actually watched (`recordWatchedClass`).
/// Audio and decoded dimensions also come from accepted playback. Writes here
/// deliberately do NOT call `StreamRanking.invalidateCaches()`: the sticky preference is applied OUTSIDE the
/// score memo, so the memo stays valid and the 32768-entry cache that exists to keep re-ranks off the main
/// thread is never dropped.
enum SeriesSourceSticky {
    /// One remembered manual pick. Both signals are optional because a pick can arrive with only one in hand
    /// (many add-ons set no `bingeGroup`), and either one alone is enough to earn the ranking bonus.
    struct Choice: Codable {
        /// The source group's add-on name, as `StreamRanking.pinBonus` / `SourcePinStore.matches` key on it.
        var addon: String?
        /// The add-on's own same-release id (`behaviorHints.bingeGroup`) when it sets one.
        var bingeGroup: String?
        /// When the pick was made, so the cap below evicts the least recently chosen series.
        var ts: Date
        /// Actual selected audio, never inferred from the subtitle preference or release title.
        var audioLanguage: String? = nil
        /// The chosen release's resolution, a floor for later episodes so one fallback cannot lower the binge.
        var resolution: Int? = nil
        /// The source class of the episode being watched, observed at its accepted first frame.
        var watchedClass: WatchedClass? = nil
        var installation: String? = nil
        var measuredResolution: Int? = nil
        var displayedHeight: Int? = nil
        var sourceGrade: String? = nil
        var releaseTeamKey: String? = nil
        var numberedFileKey: String? = nil
    }

    /// After an episode played from a non-P2P source, automatic episodes must stay off P2P.
    /// A hash resolved through debrid is a direct link.
    enum WatchedClass: String, Codable, Sendable {
        case instant
        case peerToPeer
    }

    struct Snapshot: Equatable, Sendable {
        let seriesKey: String
        let profile: String
        let addon: String?
        let bingeGroup: String?
        let audioLanguage: String?
        let resolution: Int?
        var watchedClass: WatchedClass? = nil
        var installation: String? = nil
        var measuredResolution: Int? = nil
        var displayedHeight: Int? = nil
        var sourceGrade: String? = nil
        var releaseTeamKey: String? = nil
        var numberedFileKey: String? = nil
        var source: (addon: String?, bingeGroup: String?) { (addon, bingeGroup) }
        /// Automatic resolution requires a non-P2P transport for this series.
        var keepsInstantSource: Bool { watchedClass == .instant }

        func matchesRelease(installation: String?, group: String?) -> Bool {
            self.installation?.isEmpty == false && self.installation == installation
                && bingeGroup?.isEmpty == false && bingeGroup == group
        }
    }

    /// The class of the file that just rendered. A raw torrent row the debrid service resolved plays as a
    /// debrid link; the local torrent engine serving the file is peer to peer whatever the row looked like.
    static func watchedClass(isTorrent: Bool, debridResolved: Bool, servedByTorrentEngine: Bool) -> WatchedClass {
        servedByTorrentEngine || (isTorrent && !debridResolved) ? .peerToPeer : .instant
    }

    /// The anchor a mid-play failover ranks against. After the playing item's own first frame the stored anchor
    /// is that item (`recordWatchedClass`). Before it, only a binge continuation was picked against the stored
    /// anchor; a viewer's pick, a resume or a fresh start follows the source just chosen (its add-on, release,
    /// label floor and class), never a floor or class an earlier session left behind.
    static func failoverAnchor(stored: Snapshot, itemAnchored: Bool, bingeContinuation: Bool,
                               playing: (addon: String?, bingeGroup: String?), label: Int?,
                               playingClass: WatchedClass) -> Snapshot {
        if itemAnchored || bingeContinuation { return stored }
        return Snapshot(seriesKey: stored.seriesKey, profile: stored.profile, addon: playing.addon,
                        bingeGroup: playing.bingeGroup, audioLanguage: stored.audioLanguage, resolution: label,
                        watchedClass: playingClass)
    }

    /// An automatic pick must never teach an instant series to leave instant sources.
    /// Only an explicit selection can replace that class with P2P.
    static func shouldRecordWatchedClass(_ observed: WatchedClass, existing: WatchedClass?, explicit: Bool) -> Bool {
        guard existing != observed else { return false }
        return explicit || existing == nil || observed == .instant
    }

    /// One immutable selection context follows the asynchronous prepare/resolve transaction.
    /// The transport stays unisolated; live capture and admission below belong to the main actor.
    @TaskLocal static var resolvingChoice: Snapshot?
    @TaskLocal static var rejectedStreams: Set<String> = []

    @MainActor
    static func snapshot(for seriesKey: String) -> Snapshot {
        if let resolvingChoice, resolvingChoice.seriesKey == seriesKey,
           resolvingChoice.profile == activeProfileKey { return resolvingChoice }
        return currentSnapshot(for: seriesKey)
    }

    /// Admission must read the live profile, never its task-local (deliberately frozen) ranking context.
    @MainActor
    static func currentSnapshot(for seriesKey: String) -> Snapshot {
        let (profile, choices) = loaded()
        let choice = choices[seriesKey]
        return Snapshot(seriesKey: seriesKey, profile: profile, addon: choice?.addon,
                        bingeGroup: choice?.bingeGroup, audioLanguage: choice?.audioLanguage,
                        resolution: choice?.resolution, watchedClass: choice?.watchedClass,
                        installation: choice?.installation, measuredResolution: choice?.measuredResolution,
                        displayedHeight: choice?.displayedHeight, sourceGrade: choice?.sourceGrade,
                        releaseTeamKey: choice?.releaseTeamKey, numberedFileKey: choice?.numberedFileKey)
    }

    @MainActor
    static func admits(_ frozen: Snapshot?) -> Bool {
        guard let frozen else { return false }
        return frozen == currentSnapshot(for: frozen.seriesKey)
    }

    /// The operation may ignore cancellation; its old result still cannot reach the player command.
    @MainActor static func resolveIfCurrent<Value>(
        _ frozen: Snapshot?, operation: @MainActor () async -> Value?
    ) async -> Value? {
        guard !Task.isCancelled, admits(frozen) else { return nil }
        let value = await operation()
        guard !Task.isCancelled, admits(frozen) else { return nil }
        return value
    }

    /// Per-profile cap, pruned on the write that crosses it (the `LastStreamStore` shape): the headroom means
    /// pruning is rare rather than per-write.
    private static let maxSeries = 200
    private static let keepSeries = 180

    private static func key(_ profile: String) -> String { "stremiox.seriesSourceSticky.\(profile)" }

    /// The active profile's stable key, mirroring `SourcePinStore`: `activeID` is a `UUID?`, so a not-yet-loaded
    /// roster still has a namespace.
    @MainActor
    private static var activeProfileKey: String { ProfileStore.shared.activeID?.uuidString ?? "default" }

    /// Live cache state shares the synchronous main-actor owner with profile selection and preference edits.
    /// Never hold an app-level lock across UserDefaults I/O: its change notification can re-enter app code.
    @MainActor
    private static var cache: [String: Choice]?
    @MainActor
    private static var cachedProfile: String?

    /// The active profile's picks, decoded once and kept in memory (the ranking sites read this per pick, and
    /// a JSON decode per read would land in a render path). Capture is synchronous; detached ranking receives
    /// only the returned immutable preference, never a live store fallback.
    @MainActor
    private static func loaded() -> (profile: String, choices: [String: Choice]) {
        let profile = activeProfileKey
        if cachedProfile == profile, let hit = cache { return (profile, hit) }
        var decoded: [String: Choice] = [:]
        if let data = UserDefaults.standard.data(forKey: key(profile)) {
            if let blob = try? JSONDecoder().decode([String: Choice].self, from: data) {
                decoded = blob
            } else {
                quarantineUndecodableBlob(data, profile: profile)
            }
        }
        cachedProfile = profile
        cache = decoded
        return (profile, decoded)
    }

    /// A blob that does not decode leaves the in-memory view empty, and the very next `record()` ENCODES that
    /// empty dictionary straight back over it: one unreadable byte silently discards every remembered pick (up
    /// to `maxSeries` of them) with nothing left to recover from. Copy the raw bytes aside ONCE, before any
    /// write can land, so a later migration or a support export still has them.
    ///
    /// Fail-open by construction: the session still runs on the empty view (a sticky record is a preference, so
    /// losing it costs a re-pick, never playback), and a copy that cannot be written changes nothing. One-time
    /// per profile - a second failure must not overwrite the first, still-original copy with post-wipe bytes.
    /// The log line carries no series key, add-on, or profile id, only that it happened and how big it was.
    ///
    /// NOTE for whoever fixes the same shape elsewhere: `SourcePinStore` and `LastStreamStore` decode the same
    /// way and have the same wipe-on-next-write behavior. They are deliberately NOT touched here.
    @MainActor
    private static func quarantineUndecodableBlob(_ data: Data, profile: String) {
        let quarantineKey = key(profile) + ".undecodable"
        guard UserDefaults.standard.data(forKey: quarantineKey) == nil else { return }
        UserDefaults.standard.set(data, forKey: quarantineKey)
        DiagnosticsLog.log("app", "series sticky store did not decode; \(data.count) raw bytes kept aside before rewrite")
    }

    /// Remember the source the viewer just chose by hand for `seriesKey` (the show's meta id, so every episode
    /// shares it). A pick carrying neither signal is not worth a record.
    @MainActor
    static func record(seriesKey: String, addon: String?, bingeGroup: String?, resolution: Int? = nil) {
        guard !seriesKey.isEmpty,
              addon?.isEmpty == false || bingeGroup?.isEmpty == false else { return }
        let (profile, existing) = loaded()
        var dict = existing
        dict[seriesKey] = Choice(addon: addon, bingeGroup: bingeGroup, ts: Date(),
                                 audioLanguage: existing[seriesKey]?.audioLanguage, resolution: resolution,
                                 watchedClass: existing[seriesKey]?.watchedClass)
        store(dict, profile: profile)
    }

    /// Cap per profile (least recently chosen out), then cache and persist in this owner turn.
    @MainActor
    private static func store(_ choices: [String: Choice], profile: String) {
        var dict = choices
        if dict.count > maxSeries {
            dict = Dictionary(uniqueKeysWithValues:
                dict.sorted { $0.value.ts > $1.value.ts }.prefix(keepSeries).map { ($0.key, $0.value) })
        }
        cachedProfile = profile
        cache = dict
        if let data = try? JSONEncoder().encode(dict) {
            UserDefaults.standard.set(data, forKey: key(profile))
        }
    }

    @MainActor
    static func recordAudio(seriesKey: String, language: String) {
        let language = BingeAudioContinuityPolicy.canonical(language)
        guard !seriesKey.isEmpty, let language else { return }
        let (profile, existing) = loaded()
        guard existing[seriesKey]?.audioLanguage != language else { return }
        var dict = existing
        var choice = dict[seriesKey] ?? Choice(addon: nil, bingeGroup: nil, ts: Date())
        choice.audioLanguage = language
        choice.ts = Date()
        dict[seriesKey] = choice
        store(dict, profile: profile)
    }

    /// Capture the accepted episode in one owner turn: the binge follows what is on screen. A first frame
    /// from another add-on or release, automatic or chosen, re-anchors the add-on, release, class and floor
    /// to that source, so a stale remembered pick never steers the next episode away from it. A viewer's pick
    /// takes its decoded picture as the floor (its label when the size is unknown). An automatic anchor's
    /// floor is the picture actually watched, never above its own label, so the release on screen stays
    /// admissible and passes the decoded check on its next episode; with no known size it keeps the watched
    /// floor and only a first anchor takes its label. On the anchored release an automatic episode may raise
    /// the floor, up to its label, but never lower it. A source with no known add-on is not anchorable: it
    /// can record its class under the class rule, but an automatic one never moves the floor.
    @MainActor @discardableResult
    static func recordWatchedClass(seriesKey: String, watchedClass: WatchedClass, explicit: Bool,
                                   decodedResolution: Int? = nil, labelResolution: Int? = nil,
                                   addon: String? = nil, bingeGroup: String? = nil,
                                   installation: String? = nil, displayedHeight: Int? = nil,
                                   sourceGrade: String? = nil, releaseTeamKey: String? = nil,
                                   numberedFileKey: String? = nil) -> Bool {
        guard !seriesKey.isEmpty else { return false }
        let (profile, existing) = loaded()
        let previous = existing[seriesKey]
        var choice = previous ?? Choice(addon: nil, bingeGroup: nil, ts: Date())
        let decoded = decodedResolution.flatMap { $0 > 0 ? $0 : nil }
        let label = labelResolution.flatMap { $0 > 0 ? $0 : nil }
        let release = bingeGroup.flatMap { $0.isEmpty ? nil : $0 }
        switch anchorChange(choice, addon: addon, bingeGroup: release) {
        case .reanchor(let addon):
            choice.addon = addon
            choice.bingeGroup = release
            choice.watchedClass = watchedClass
            choice.resolution = explicit ? (decoded ?? label)
                : anchoredFloor(decoded: decoded, label: label, watched: choice.resolution)
        case .sameSource:
            if choice.bingeGroup?.isEmpty != false, let release { choice.bingeGroup = release }
            fallthrough
        case .unanchored:
            if shouldRecordWatchedClass(watchedClass, existing: choice.watchedClass, explicit: explicit) {
                choice.watchedClass = watchedClass
            }
            let anchored = explicit || addon.map { !$0.isEmpty } == true
            let watched = explicit ? decoded : decoded.map { lower($0, label) }
            if anchored, let watched, explicit || floorLines(watched) > floorLines(choice.resolution) {
                choice.resolution = watched
            }
        }
        if let installation {
            // An unidentified current mount must never borrow an older install or release.
            let sameEdition = !explicit && !installation.isEmpty && previous?.installation == installation
                && release != nil && previous?.bingeGroup == release
            choice.installation = installation
            choice.numberedFileKey = numberedFileKey
            choice.sourceGrade = sourceGrade ?? (sameEdition ? previous?.sourceGrade : nil)
            choice.releaseTeamKey = releaseTeamKey ?? (sameEdition ? previous?.releaseTeamKey : nil)
            choice.addon = addon
            choice.bingeGroup = release
            choice.measuredResolution = decoded
            // A per-episode padding allowance must not ratchet the quality floor down.
            choice.displayedHeight = displayedHeight.flatMap { height in
                guard height > 0 else { return nil }
                return sameEdition ? max(previous?.displayedHeight ?? 0, height) : height
            }
        }
        guard previous?.installation != choice.installation || previous?.measuredResolution != choice.measuredResolution
                || previous?.displayedHeight != choice.displayedHeight
                || previous?.numberedFileKey != choice.numberedFileKey
                || previous?.sourceGrade != choice.sourceGrade || previous?.releaseTeamKey != choice.releaseTeamKey
                || previous?.watchedClass != choice.watchedClass || previous?.resolution != choice.resolution
            || previous?.addon != choice.addon || previous?.bingeGroup != choice.bingeGroup else { return false }
        var dict = existing
        choice.ts = Date()
        dict[seriesKey] = choice
        store(dict, profile: profile)
        return true
    }

    private enum AnchorChange: Equatable {
        case reanchor(addon: String)
        case sameSource
        case unanchored
    }

    /// Whether an accepted source is the anchored one. A remembered pick with no release learns the
    /// release from its own add-on; a different add-on, or a different or missing release, is a new anchor.
    private static func anchorChange(_ choice: Choice, addon: String?, bingeGroup: String?) -> AnchorChange {
        guard let addon, !addon.isEmpty else { return .unanchored }
        guard let anchored = choice.addon, !anchored.isEmpty,
              anchored.caseInsensitiveCompare(addon) == .orderedSame else { return .reanchor(addon: addon) }
        let anchoredRelease = choice.bingeGroup.flatMap { $0.isEmpty ? nil : $0 }
        return anchoredRelease == nil || anchoredRelease == bingeGroup ? .sameSource : .reanchor(addon: addon)
    }

    /// Lines of a recorded floor, with the 4000 sentinel read as 2160 and no floor as zero.
    private static func floorLines(_ resolution: Int?) -> Int {
        resolution == 4000 ? 2160 : (resolution ?? 0)
    }

    /// The lower of a resolution and an optional cap, by lines; no cap leaves it as is.
    private static func lower(_ resolution: Int, _ cap: Int?) -> Int {
        guard let cap else { return resolution }
        return floorLines(cap) < floorLines(resolution) ? cap : resolution
    }

    /// An automatic new anchor's floor: its decoded picture capped at its label; with no known size, the
    /// watched floor capped at its label, or the label alone when nothing was watched yet.
    private static func anchoredFloor(decoded: Int?, label: Int?, watched: Int?) -> Int? {
        if let decoded { return lower(decoded, label) }
        guard let watched else { return label }
        return lower(watched, label)
    }

    /// The remembered pick for `seriesKey`, in the shape `StreamRanking.best` / `rankedCandidates` take.
    /// `nil` when the viewer has never chosen a source for this show.
    @MainActor
    static func preference(for seriesKey: String) -> (addon: String?, bingeGroup: String?)? {
        guard !seriesKey.isEmpty, let choice = loaded().choices[seriesKey] else { return nil }
        return (addon: choice.addon, bingeGroup: choice.bingeGroup)
    }
}

/// The inventory boundary is intentionally stricter than release metadata. An explicit multi/unknown
/// release remains a candidate, but a loaded file whose known audio inventory lacks the chosen language
/// must not publish episode progress while silently playing a different dub.
enum BingeAudioContinuityPolicy {
    static let maximumRejectedSources = 3

    static func shouldRetry(newlyRejected: Bool, rejectedCount: Int) -> Bool {
        newlyRejected && rejectedCount > 0 && rejectedCount < maximumRejectedSources
    }

    static func canonical(_ value: String?) -> String? {
        guard let value else { return nil }
        let raw = value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !["", "und", "unknown", "mul", "zxx"].contains(raw) else { return nil }
        let code = AudioLanguagePolicy.canonical(value.trimmingCharacters(in: .whitespacesAndNewlines))
        return code.isEmpty || ["und", "unknown", "mul", "zxx"].contains(code) ? nil : code
    }

    static func inventoryLacksDesired(_ languages: [String], desired: String?) -> Bool {
        guard let desired = canonical(desired), !languages.isEmpty else { return false }
        let known = languages.compactMap { canonical($0) }
        // A missing language tag is unknown, not evidence that this file cannot satisfy the viewer.
        return known.count == languages.count && !known.contains(desired)
    }

    static func shouldRecordManualSource(explicit: Bool, resume: Bool, accepted: Bool) -> Bool {
        explicit && !resume && accepted
    }
}

/// Empty is pending discovery, not an audio track with an unknown language. The owner keeps a late
/// topology receipt/deadline from accepting a replacement load; the player retains the exact episode
/// until this boundary admits its real inventory. A file with real untagged tracks remains eligible.
struct BingeAudioInventoryAdmission<Owner: Equatable> {
    enum Decision: Equatable { case waiting, accepted, mismatch, unavailable }
    static var observationGraceSeconds: TimeInterval { 3 }
    private(set) var owner: Owner?
    private var startedAt: TimeInterval = 0
    private var decision: Decision = .waiting
    private var requestedID: Int?
    private var resolvingMix = false

    func mixWaitElapsed(owner: Owner, now: TimeInterval) -> Bool {
        self.owner == owner && (resolvingMix || now - startedAt >= Self.observationGraceSeconds)
    }

    mutating func requestSelection(owner: Owner, id: Int) -> Bool {
        guard owner == self.owner, decision == .waiting, requestedID != id else { return false }
        requestedID = id
        return true
    }

    mutating func evaluate(owner: Owner, languages: [String], desired: String, now: TimeInterval,
                           requireKnownMatch: Bool = false, selectedLanguage: String? = nil,
                           verifiedMember: Bool = false, otherMain: Bool = false,
                           selectingMix: Bool = false) -> Decision {
        if self.owner != owner {
            self.owner = owner
            startedAt = now
            requestedID = nil
            resolvingMix = false
        } else if selectingMix, !resolvingMix, requestedID == nil, mixWaitElapsed(owner: owner, now: now) {
            // A selection issued at the discovery deadline needs its own bounded
            // confirmation period. Repeated track callbacks cannot restart it.
            resolvingMix = true
            startedAt = now
        }
        // For a provisional file, a language in the inventory or a dispatched
        // selection command is insufficient. Wait for the decoder to select it.
        let wanted = BingeAudioContinuityPolicy.canonical(desired)
        let available = languages.compactMap { BingeAudioContinuityPolicy.canonical($0) }
        let hasDesired = wanted.map(available.contains) ?? false
        // A real track without a tag is playable on a proven member. When the
        // desired track exists, continue waiting for that exact switch instead.
        let unknown = verifiedMember && !languages.isEmpty && (wanted == nil ||
            (!hasDesired && available.count < languages.count))
        if unknown {
            decision = .accepted
        } else if BingeAudioContinuityPolicy.inventoryLacksDesired(languages, desired: desired) {
            if !otherMain {
                decision = .mismatch
            } else if let selected = BingeAudioContinuityPolicy.canonical(selectedLanguage), available.contains(selected) {
                decision = .accepted
            } else {
                decision = now - startedAt >= Self.observationGraceSeconds ? .unavailable : .waiting
            }
        } else if languages.isEmpty || (requireKnownMatch && (!hasDesired ||
            BingeAudioContinuityPolicy.canonical(selectedLanguage) != wanted)) {
            decision = now - startedAt >= Self.observationGraceSeconds ? .unavailable : .waiting
        } else {
            decision = .accepted
        }
        return decision
    }

    func permitsCommit(owner: Owner) -> Bool { self.owner == owner && decision == .accepted }
}

/// Short-lived, in-memory memory of which add-on just FAILED, so ranking stops handing it the next episode.
///
/// diag-21: the only failure memory in the player is `exhaustedURLs`, which is keyed by exact URL (so it cannot
/// generalize to "this provider") and is wiped on every source switch and every episode advance. A provider that
/// TRUE-STALLED on episode N was therefore fully re-eligible on episode N+1 - and, being fast to answer, was
/// repeatedly re-picked, which is why a viewer had to re-pick the source every episode.
///
/// Deliberately in-memory only: this is a "just now" signal, not a durable verdict on a provider, and it must
/// not survive a relaunch or reach `SettingsBackup`. The lock guards only the dictionary; the clock read and
/// the comparison happen outside it (MIS-260731-02). Consumed as `StreamRanking.healthPenalty`, a demotion and
/// never an exclusion - a penalized provider still plays when it is the only thing that answers.
enum ProviderHealth {
    /// How long one failure keeps demoting its provider. Long enough to cover the next episode or two of a
    /// binge (where the re-pick loop happens), short enough that a transient outage is forgotten by the time
    /// the viewer comes back.
    static let failureDecaySeconds: TimeInterval = 600

    /// A checked shared owner, also independently constructible for deterministic in-memory tests.
    /// Copies share the same lock-owned state; neither keys nor the mutable dictionary escape.
    struct Store: Sendable {
        /// Add-on NAME (lowercased), not its transport URL, maps to the last monotonic uptime.
        private let failures = OSAllocatedUnfairLock(initialState: [String: TimeInterval]())

        /// Read-only diagnostics; this never exposes the stored names or timestamps.
        var rememberedAddonCount: Int { failures.withLock { $0.count } }

        func noteFailure(addonName: String,
                         uptime: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) {
            guard !addonName.isEmpty else { return }
            let now = uptime()
            let key = addonName.lowercased()
            failures.withLock { values in
                values[key] = now
                if values.count > 64 {
                    // Prune expired entries, not a hard cap: every still-live failure remains remembered.
                    values = values.filter { now - $0.value < ProviderHealth.failureDecaySeconds }
                }
            }
        }

        func penaltyActive(addonName: String?,
                           uptime: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) -> Bool {
            guard let addonName, !addonName.isEmpty else { return false }
            let key = addonName.lowercased()
            let failedAt = failures.withLock { $0[key] }
            guard let failedAt else { return false }
            // Read the clock after releasing the lock, preserving the original expiry boundary.
            return uptime() - failedAt < ProviderHealth.failureDecaySeconds
        }
    }

    private static let store = Store()

    /// Record that `addonName` just failed to produce playable video.
    static func noteFailure(addonName: String) {
        store.noteFailure(addonName: addonName)
    }

    /// Whether `addonName` failed inside the decay window. `nil`/empty is never penalized.
    static func penaltyActive(addonName: String?) -> Bool {
        store.penaltyActive(addonName: addonName)
    }
}
