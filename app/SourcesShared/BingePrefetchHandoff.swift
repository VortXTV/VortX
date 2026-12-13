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
// demuxers, is what bounds it, so the cap stays at the prefetch cap for as long as a started prefetch can live.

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
    /// RemoteConfig feature key, the same on every platform. Android: RemoteConfigDefaults
    /// FEATURE_BINGE_PREFETCH_HANDOFF.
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

/// What the player armed, frozen until the advance. A refresh after arming must not move the URL the replace
/// opens, or mpv would drop the prefetch.
struct BingePrefetchArmRecord: Equatable, Sendable {
    let episodeID: String
    /// The add-on link: the identity of the prepared value.
    let sourceURL: URL
    /// The final URL that was armed, or nil when the add-on link itself was armed.
    let finalTransport: URL?

    var armedURL: URL { finalTransport ?? sourceURL }

    /// The advance's final transport: the frozen one for the armed episode and link, `adopt()` for anything else.
    func finalTransport(forEpisode episodeID: String, sourceURL: URL, adopt: () -> URL?) -> URL? {
        guard episodeID == self.episodeID, sourceURL == self.sourceURL else { return adopt() }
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
        case lower
        case restore
    }

    typealias ReplaceOutcome = MPVPrefetchReplaceOutcome

    let capBytes: Int64
    private(set) var armed: Armed?
    /// `demuxer-max-bytes` is held at `capBytes` because a started prefetch may be reading.
    private(set) var capLowered = false
    /// The URL whose prefetch mpv started, armed or orphaned by a disarm, until the next replace.
    private(set) var prefetchedURL: String?
    /// The load that spent its one arm.
    private var spentOwner: Owner?

    init(capBytes: Int64) {
        self.capBytes = capBytes
    }

    func keepsOpen(owner: Owner) -> Bool { armed?.owner == owner }

    /// Nothing is armed and `owner` has not spent its one arm.
    func canArm(owner: Owner) -> Bool { armed == nil && spentOwner != owner }

    mutating func arm(owner: Owner, url: String, requestIdentityMatches: Bool,
                      sink: MPVPrefetchCommandSink) -> ArmOutcome {
        if armed != nil { return .refused("armed") }
        if spentOwner == owner { return .refused("once") }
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

    /// A `demuxer-cache-state` sample of `owner`'s file. The first sample with the demuxer at its end lowers the
    /// cap: mpv starts the prefetch on that same condition (player/playloop.c handle_update_cache).
    mutating func observeCache(owner: Owner, demuxerEOF: Bool) -> CapChange? {
        guard let armed, armed.owner == owner, demuxerEOF, !capLowered else { return nil }
        capLowered = true
        prefetchedURL = armed.url
        return .lower
    }

    /// A seek that left the cached range: the current demuxer must read again, so its cap comes back. A later
    /// end of its reading lowers it again.
    mutating func observeSeekOutOfCache() -> CapChange? {
        guard capLowered else { return nil }
        capLowered = false
        return .restore
    }

    /// Every runtime `demuxer-max-bytes` write passes through here.
    func clamp(requestedBytes: Int64) -> Int64 {
        capLowered ? min(requestedBytes, capBytes) : requestedBytes
    }

    /// A non-advance end of the arm. The entry goes FIRST: with it still queued, `keep-open=no` would let mpv
    /// advance into it. A started prefetch keeps its clamp (it cannot be cancelled). `owner` nil disarms any.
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
    private(set) var claimed: Owner?

    mutating func claim(_ owner: Owner) -> Bool {
        guard claimed != owner else { return false }
        claimed = owner
        return true
    }

    static func synthesizes(eofReached: Bool, keptOpenOwner: Owner?, owner: Owner) -> Bool {
        eofReached && keptOpenOwner == owner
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
