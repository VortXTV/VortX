import Foundation

// The libmpv prefetch handoff: the next episode is already open when the current one ends.
//
// mpv opens the next playlist entry in the background once the current demuxer has read to its end
// (`prefetch-playlist`, player/loadfile.c prefetch_next), and a later `loadfile <same url> replace` adopts that
// open instead of starting a new one ("Using prefetched/prefetching URL.", open_demux_reentrant). VortX keeps
// owning every load: it appends the next episode's URL only to give mpv something to prefetch, holds the
// current file open at its end with `keep-open=always` so mpv never advances into the appended entry by itself,
// and then issues its own replace of exactly that URL.
//
// mpv reuses the open only for a byte-identical URL and only if no UPDATE_DEMUXER option (`demuxer`,
// `demuxer-lavf-*`, `demuxer-mkv-*`) changed since it started ("Dropping finished prefetch because demuxer
// options changed."). Request headers are plain options, so a prefetch opened with the current file's headers
// would be reused with them: arming requires the next file's request identity to equal the current one.
//
// A started prefetch cannot be cancelled or retargeted. Removing the playlist entry does not stop it; it lives
// until the next `loadfile` or the core's destruction. The global `demuxer-max-bytes`, read live by both
// demuxers, is what bounds it, so for as long as a started prefetch can live no write exceeds its bound: the
// prefetch cap while the current file is read to its end, and half the requested cap (never under the prefetch
// cap) after a seek out of cache makes the current file read again while the prefetch keeps reading. Only the
// next `loadfile` or the core's destruction ends the bound.
//
// That byte bound holds only for an in-memory cache. With `cache-on-disk`, mpv writes packet payloads out and
// counts only their metadata against `demuxer-max-bytes`, so the read-ahead would run to `cache-secs` instead: a
// core with the disk cache armed never arms (`VortXCacheShedPolicy.diskCachePayloadOffloadConfirmed` is false
// today; turning it on keeps this refusal).

enum BingePrefetchPlatform: String, Sendable {
    case macOS
    case iOS
    case tvOS

    static var current: Self {
        #if os(macOS)
        .macOS
        #elseif os(tvOS)
        .tvOS
        #else
        .iOS
        #endif
    }
}

enum BingePrefetchConfig {
    /// RemoteConfig feature key on Mac, iPhone, iPad and Apple TV. Android reads its own key
    /// (`bingePrefetchHandoffAndroid`, RemoteConfigDefaults FEATURE_BINGE_PREFETCH_HANDOFF): its libmpv has no
    /// MPVKeptOpenPositionPolicy yet, so a remote true that turns Apple TV on must not turn it on.
    static let remoteConfigKey = "bingePrefetchHandoff"
    /// An open that completes within this many milliseconds of a same-URL replace after a started prefetch is
    /// labelled `used`. A cold open of the measured streams took 6.7 s.
    static let usedOpenCeilingMs = 1_500

    /// Mac, iPhone and iPad on. Apple TV off: its process memory wall leaves no room for a second demuxer by
    /// default; a remote true turns it on.
    static func bakedDefault(for platform: BingePrefetchPlatform) -> Bool {
        platform != .tvOS
    }

    /// The global `demuxer-max-bytes` while the current file has been read to its end and the next one is
    /// prefetching.
    static func capBytes(for platform: BingePrefetchPlatform) -> Int64 {
        (platform == .macOS ? 128 : 64) * 1_048_576
    }

    static func isEnabled(platform: BingePrefetchPlatform, feature: (String, Bool) -> Bool) -> Bool {
        feature(remoteConfigKey, bakedDefault(for: platform))
    }
}

/// mpv's byte-size option text: plain bytes or a KiB, MiB or GiB suffix.
enum MPVByteSize {
    static func parse(_ text: String) -> Int64? {
        let units: [(suffix: String, scale: Int64)] = [("KiB", 1_024), ("MiB", 1_048_576), ("GiB", 1_073_741_824)]
        var digits = text
        var scale: Int64 = 1
        for unit in units where text.hasSuffix(unit.suffix) {
            digits = String(text.dropLast(unit.suffix.count))
            scale = unit.scale
        }
        guard !digits.isEmpty, digits.allSatisfy(\.isASCII), let value = Int64(digits), value >= 0 else {
            return nil
        }
        let (bytes, overflow) = value.multipliedReportingOverflow(by: scale)
        return overflow ? nil : bytes
    }
}

// MARK: - Arm gate

/// Everything the player knows about one tick that decides whether the next episode may be prefetched.
struct BingePrefetchArmCandidate: Equatable, Sendable {
    /// The remote switch for this platform.
    var enabled: Bool
    /// The mounted engine is libmpv.
    var libmpvLane: Bool
    var live: Bool
    /// Inside the last `PreparedEpisodeAttemptPolicy.transportRefreshRemainingSeconds`.
    var inArmWindow: Bool
    /// The end-of-episode branch would auto-advance to the prepared episode right now.
    var autoplayAdvances: Bool
    var stillWatchingDue: Bool
    var advanceInFlight: Bool
    /// No rewarm, refresh or retry of the prepared value can still change its URL.
    var transportSettled: Bool
    /// The URL the advance would open: the adopted final transport or the add-on link.
    var url: URL?
}

enum BingePrefetchHold: String, Sendable {
    case switchOff = "switch-off"
    case engine
    case live
    case window
    case noAdvance = "no-advance"
    case stillWatching = "still-watching"
    case advancing
    case unsettled
    case noValue = "no-value"
    case scheme
    case loopback
}

enum BingePrefetchArmGate {
    /// nil arms; otherwise the first reason to hold.
    static func hold(_ candidate: BingePrefetchArmCandidate) -> BingePrefetchHold? {
        if !candidate.enabled { return .switchOff }
        if !candidate.libmpvLane { return .engine }
        if candidate.live { return .live }
        if !candidate.inArmWindow { return .window }
        if !candidate.autoplayAdvances { return .noAdvance }
        if candidate.stillWatchingDue { return .stillWatching }
        if candidate.advanceInFlight { return .advancing }
        if !candidate.transportSettled { return .unsettled }
        guard let url = candidate.url else { return .noValue }
        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
              let host = url.host, !host.isEmpty else { return .scheme }
        if isLoopback(host) { return .loopback }
        return nil
    }

    /// The end-of-episode branch counts the advance first and then prompts at `max(1, after)`; this is the same
    /// comparison one advance ahead.
    static func stillWatchingDue(promptEnabled: Bool, consecutiveAutoAdvances: Int, after: Int) -> Bool {
        promptEnabled && consecutiveAutoAdvances + 1 >= max(1, after)
    }

    static func isLoopback(_ host: String) -> Bool {
        let name = host.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        return name == "localhost" || name.hasSuffix(".localhost") || name == "::1" || name.hasPrefix("127.")
    }
}

// MARK: - The end of an episode

/// What the end-of-episode branch reads to choose its way out (PlayerScreen `endFileEof`, TVPlayerView
/// `autoAdvanceDecision`). The arm asks the same route one tick ahead: a wrong arm cannot be undone.
struct BingeEpisodeEndState: Equatable, Sendable {
    var sleepAtEpisodeEnd = false
    /// Watch Credits: play to the end, then stop.
    var upNextSuppressed = false
    /// The skip editor is open (iPhone, iPad and Mac); its end-of-credits edit is never yanked away.
    var skipEditActive = false
    /// A PlaybackTitleQueue owns this title and its order.
    var queueOwnsTitle = false
    /// A downloaded episode, which finishes through its own path.
    var downloadedEpisode = false
    /// The series has a next episode the branch can open in place.
    var nextEpisodeAvailable = false
    /// The player is leaving; nothing advances.
    var playbackExited = false
}

enum BingeEpisodeEndRoute: Equatable, Sendable {
    case sleep
    case credits
    case queue
    case downloaded
    /// The in-place advance (or its still-watching prompt) to the next episode.
    case nextEpisode
    case other

    /// The branch order of the end-of-file handler.
    static func route(_ state: BingeEpisodeEndState) -> Self {
        if state.playbackExited { return .other }
        if state.sleepAtEpisodeEnd { return .sleep }
        if state.upNextSuppressed { return .credits }
        if state.skipEditActive { return .other }
        if state.queueOwnsTitle { return .queue }
        if state.downloadedEpisode { return .downloaded }
        return state.nextEpisodeAvailable ? .nextEpisode : .other
    }
}

/// What the player armed, frozen until the advance. A refresh after arming must not move the URL the replace
/// opens, or mpv would drop the prefetch.
struct BingePrefetchArmRecord: Equatable, Sendable {
    let episodeID: String
    /// The add-on link: the identity of the prepared value.
    let sourceURL: URL
    /// The final URL that was armed, or nil when the add-on link itself was armed.
    let finalTransport: URL?
    /// When `finalTransport` was captured. A signed final URL ages out like any capture
    /// (`PreparedTransportPolicy.maxAge`); nil for an add-on link arm.
    let resolvedAt: Date?

    var armedURL: URL { finalTransport ?? sourceURL }

    /// The final transport the advance hands the player. The frozen one only while mpv can still adopt the open
    /// (`reusableURL` is the armed or orphaned prefetch URL), for exactly the armed episode and link, and while
    /// a frozen final URL is fresh: a stale signed URL would play from the prefetched buffer and then fail its
    /// first reconnect mid-episode, so past the age limit the advance takes `adopt()` and a cold open instead.
    /// An add-on link arm opens the add-on link (nil). Anything else is `adopt()`.
    static func advanceTransport(_ record: Self?, reusableURL: URL?, episodeID: String, sourceURL: URL, now: Date,
                                 adopt: () -> URL?) -> URL? {
        guard let record, let reusableURL, reusableURL == record.armedURL,
              episodeID == record.episodeID, sourceURL == record.sourceURL else { return adopt() }
        guard let finalTransport = record.finalTransport else { return nil }
        guard let resolvedAt = record.resolvedAt,
              PreparedTransportPolicy.isFresh(resolvedAt: resolvedAt, now: now) else { return adopt() }
        return finalTransport
    }
}

// MARK: - The handoff state machine

/// The libmpv commands the handoff sends. The controller runs them against the core; tests record them.
protocol MPVPrefetchCommandSink: AnyObject {
    func setPrefetchOption(_ name: String, _ value: String) -> Bool
    /// `loadfile <url> append`; the returned playlist entry id.
    func appendPrefetchEntry(_ url: String) -> Int64?
    /// `playlist-remove` of the entry with this id, if it is still in the playlist.
    func removePrefetchEntry(id: Int64) -> Bool
}

/// What an accepted replace did to an armed or started prefetch.
enum MPVPrefetchReplaceOutcome: Equatable, Sendable {
    case notArmed
    case matched(prefetchStarted: Bool)
    case mismatched
}

/// One core's prefetch handoff. Owned by the mpv controller behind its own lock.
struct MPVPrefetchHandoff<Owner: Equatable & Sendable>: Sendable {
    struct Armed: Equatable, Sendable {
        let owner: Owner
        let url: String
        let entryID: Int64
    }

    enum ArmOutcome: Equatable, Sendable {
        case armed(entryID: Int64)
        case refused(String)
    }

    enum CapChange: Equatable, Sendable {
        /// The current file is read to its end and the prefetch starts: `capBytes`.
        case lower
        /// A seek out of cache makes the current file read again while the started prefetch keeps reading: the
        /// two share the requested cap (`clamp`).
        case share
    }

    typealias ReplaceOutcome = MPVPrefetchReplaceOutcome

    let capBytes: Int64
    private(set) var armed: Armed?
    /// `demuxer-max-bytes` is held at `capBytes` because a started prefetch may be reading.
    private(set) var capLowered = false
    /// The URL whose prefetch mpv started, armed or orphaned by a disarm, until the next replace. While set, no
    /// cap write exceeds the share (`clamp`).
    private(set) var prefetchedURL: String?
    /// The load that spent its one arm.
    private var spentOwner: Owner?

    init(capBytes: Int64) {
        self.capBytes = capBytes
    }

    func keepsOpen(owner: Owner) -> Bool { armed?.owner == owner }

    /// Nothing is armed and `owner` has not spent its one arm.
    func canArm(owner: Owner) -> Bool { armed == nil && spentOwner != owner }

    /// `diskCacheArmed`: the core runs with cache-on-disk, where `demuxer-max-bytes` no longer bounds the
    /// prefetch, so it refuses and spends the arm.
    mutating func arm(owner: Owner, url: String, requestIdentityMatches: Bool, diskCacheArmed: Bool,
                      sink: MPVPrefetchCommandSink) -> ArmOutcome {
        if armed != nil { return .refused("armed") }
        if spentOwner == owner { return .refused("once") }
        if diskCacheArmed {
            spentOwner = owner
            return .refused("disk-cache")
        }
        guard requestIdentityMatches else { return .refused("headers") }
        spentOwner = owner
        guard sink.setPrefetchOption("prefetch-playlist", "yes"),
              sink.setPrefetchOption("keep-open", "always"),
              sink.setPrefetchOption("keep-open-pause", "no") else {
            Self.optionsOff(sink)
            return .refused("option")
        }
        guard let entryID = sink.appendPrefetchEntry(url) else {
            Self.optionsOff(sink)
            return .refused("append")
        }
        armed = Armed(owner: owner, url: url, entryID: entryID)
        return .armed(entryID: entryID)
    }

    /// A `demuxer-cache-state` sample of `owner`'s file: `demuxerEOF` is the node's raw `eof` flag (nil when
    /// absent). The first sample with the demuxer at its end lowers the cap: mpv starts the prefetch on that
    /// same condition (player/playloop.c handle_update_cache).
    mutating func observeCache(owner: Owner, demuxerEOF: Bool?) -> CapChange? {
        guard let armed, armed.owner == owner, demuxerEOF == true, !capLowered else { return nil }
        capLowered = true
        prefetchedURL = armed.url
        return .lower
    }

    /// A seek to `target` seconds while the cap is held. `cachedStart` is the earliest start of the cached
    /// seekable ranges (nil when mpv reports none). A seek before it leaves the cache: the current demuxer must
    /// read again, but the started prefetch keeps reading, so the two share the requested cap instead of the
    /// current file taking all of it back. A later end of its reading lowers the cap again while armed.
    mutating func observeSeek(target: Double, cachedStart: Double?) -> CapChange? {
        guard capLowered, target.isFinite, target < (cachedStart ?? .infinity) else { return nil }
        capLowered = false
        return .share
    }

    /// Every runtime `demuxer-max-bytes` write passes through here. Held: the prefetch cap. Shared with a
    /// started prefetch: half the request, never under the prefetch cap, so the two demuxers together stay
    /// within the request (iPhone and iPad 256 MiB, Apple TV 384 MiB under its memory wall).
    func clamp(requestedBytes: Int64) -> Int64 {
        if capLowered { return min(requestedBytes, capBytes) }
        if prefetchedURL != nil { return min(requestedBytes, max(capBytes, requestedBytes / 2)) }
        return requestedBytes
    }

    /// The `demuxer-max-bytes` option text for a `requested` write: the request as written while nothing is
    /// bounded or it fits, else the clamped byte count. An unparsed request while bounded falls to the prefetch
    /// cap.
    func demuxerMaxBytesValue(requested: String) -> String {
        guard capLowered || prefetchedURL != nil else { return requested }
        guard let bytes = MPVByteSize.parse(requested) else { return String(capBytes) }
        let clamped = clamp(requestedBytes: bytes)
        return clamped == bytes ? requested : String(clamped)
    }

    /// A non-advance end of the arm. The entry goes FIRST: with it still queued, `keep-open=no` would let mpv
    /// advance into it. A started prefetch keeps its bound (it cannot be cancelled). `owner` nil disarms any.
    mutating func disarm(owner: Owner?, sink: MPVPrefetchCommandSink) -> Bool {
        guard let armed, owner == nil || armed.owner == owner else { return false }
        self.armed = nil
        _ = sink.removePrefetchEntry(id: armed.entryID)
        Self.optionsOff(sink)
        return true
    }

    /// After an accepted `loadfile <url> replace`. The replace already cleared mpv's playlist and either adopted
    /// the prefetch or abandoned it, so keep-open and the playlist prefetch go off only now.
    mutating func completeReplace(url: String, sink: MPVPrefetchCommandSink) -> ReplaceOutcome {
        let armedURL = armed?.url
        let started = prefetchedURL
        if armed != nil { Self.optionsOff(sink) }
        armed = nil
        capLowered = false
        prefetchedURL = nil
        guard let candidate = armedURL ?? started else { return .notArmed }
        return candidate == url ? .matched(prefetchStarted: started == url) : .mismatched
    }

    /// START_FILE of `startedEntryID`. If it is the appended entry, mpv advanced into it by itself (after an
    /// error end, which keep-open does not hold), so the caller removes it and the arm is over.
    mutating func unexpectedAdvance(startedEntryID: Int64) -> Int64? {
        guard let armed, armed.entryID == startedEntryID else { return nil }
        self.armed = nil
        return armed.entryID
    }

    /// The core was destroyed.
    mutating func reset() {
        armed = nil
        capLowered = false
        prefetchedURL = nil
        spentOwner = nil
    }

    private static func optionsOff(_ sink: MPVPrefetchCommandSink) {
        _ = sink.setPrefetchOption("keep-open", "no")
        _ = sink.setPrefetchOption("prefetch-playlist", "no")
    }
}

/// One end of file per load. With keep-open the armed file never sends END_FILE eof, so the controller
/// synthesizes it from eof-reached; a later real END_FILE of the same load (after a disarm) is then ignored.
struct MPVEOFDedupe<Owner: Equatable & Sendable>: Sendable {
    enum KeptOpenEnd: Equatable, Sendable {
        /// Not the kept-open file's end: nothing happens here.
        case ignore
        /// The kept-open file's one end of file: run the end-of-file handler.
        case end
        /// An end that cannot be accepted here (or a second one): drop the arm, so mpv's own END_FILE ends it.
        case disarm
    }

    private(set) var claimed: Owner?

    mutating func claim(_ owner: Owner) -> Bool {
        guard claimed != owner else { return false }
        claimed = owner
        return true
    }

    /// An `eof-reached` change of `owner`'s file. `flag` is mpv's raw flag value; only 1 is the end. Only the
    /// file the arm keeps open, while it is the active load of a live core (`activeOwner`), ends here, once.
    /// `accepted` is asked only for that file.
    mutating func keptOpenEnd(flag: Int32?, keptOpenOwner: Owner?, owner: Owner, activeOwner: Owner?,
                              accepted: () -> Bool) -> KeptOpenEnd {
        guard flag == 1, let keptOpenOwner, keptOpenOwner == owner, activeOwner == owner else { return .ignore }
        guard accepted(), claim(owner) else { return .disarm }
        return .end
    }
}

enum BingePrefetchLabel {
    /// mpv logs its reuse only at verbose level, which release builds do not subscribe to. A matched URL with a
    /// started prefetch and an open inside `usedOpenCeilingMs` is the reuse; anything slower is labelled missed.
    static func label(_ outcome: MPVPrefetchReplaceOutcome, openMs: Int?) -> BingeHandoffPrefetch {
        switch outcome {
        case .notArmed:
            return .notArmed
        case .mismatched:
            return .missed
        case .matched(let started):
            guard started, let openMs, openMs <= BingePrefetchConfig.usedOpenCeilingMs else { return .missed }
            return .used
        }
    }
}
