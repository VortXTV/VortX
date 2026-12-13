import Foundation

/// Ambient screen: after the shell has sat untouched for the chosen delay, Apple TV shows the viewer's own
/// shows full screen, drifting slowly and dimming in steps, and after the maximum time hands the screen back to
/// the system screen saver or sleep. Off until the viewer turns it on.
///
/// These are the pure rules only, so the same answers come out on every Apple
/// platform and on Android (AmbientIdleController.kt). Both replay scripts/fixtures/ambient-idle-v1.json.
enum AmbientIdle {
    // MARK: Settings (all three stay on the device, see SettingsBackup.deviceLocalKeys)

    static let enabledKey = "vortx.ambient.enabled"
    static let enabledDefault = false
    static let delayKey = "vortx.ambient.delayMinutes"
    static let delayDefaultMinutes = 5
    static let delayChoices = [2, 5, 10, 15, 30]
    static let genericArtKey = "vortx.ambient.genericArt"
    static let genericArtDefault = false
    /// Remote config `features.ambientScreen`: false stops ambient everywhere without an update.
    static let remoteFeature = "ambientScreen"
    static let remoteDefault = true

    // MARK: Timing

    /// After this long on screen the system takes over again (screen saver or sleep).
    static let maximumMinutes = 60
    static let slideSeconds = 20
    /// One brightness step every quarter of an hour: full, then three gentler steps down.
    static let dimStepSeconds = 900.0
    static let dimLevels: [Double] = [1.0, 0.75, 0.55, 0.4]
    /// The slow drift that keeps a still picture off the same pixels: points either side of centre and the
    /// seconds each axis takes to travel there and back.
    static let driftX = 40.0
    static let driftY = 24.0
    static let driftPeriodX = 600.0
    static let driftPeriodY = 420.0

    static func isEnabled(_ defaults: UserDefaults = .standard) -> Bool {
        (defaults.object(forKey: enabledKey) as? Bool) == true
    }

    static func usesGenericArt(_ defaults: UserDefaults = .standard) -> Bool {
        (defaults.object(forKey: genericArtKey) as? Bool) == true
    }

    static func delayMinutes(_ defaults: UserDefaults = .standard) -> Int {
        delayMinutes(stored: (defaults.object(forKey: delayKey) as? NSNumber)?.intValue)
    }

    /// A stored delay that is not one of the offered choices reads as the default.
    static func delayMinutes(stored: Int?) -> Int {
        guard let stored, delayChoices.contains(stored) else { return delayDefaultMinutes }
        return stored
    }

    // MARK: Phase

    enum Phase: String, Sendable {
        /// Switched off here or by remote config.
        case off
        /// Playback, a profile picker, a PIN or another full-screen step owns the screen.
        case blocked
        /// Counting down to the delay.
        case waiting
        case showing
        /// The maximum time has passed: the system screen saver or sleep takes over.
        case handedBack

        /// While waiting or showing the app keeps the system from starting its own screen saver, so ambient can
        /// appear first; it lets go at the maximum time and whenever ambient is off or blocked.
        var holdsSystemIdle: Bool { self == .waiting || self == .showing }
    }

    static func phase(enabled: Bool, remoteAllowed: Bool, blocked: Bool,
                      idleSeconds: Double, delayMinutes: Int) -> Phase {
        guard enabled, remoteAllowed else { return .off }
        guard !blocked else { return .blocked }
        let delay = Double(Self.delayMinutes(stored: delayMinutes) * 60)
        // A clock that moved backwards, or no reading at all, counts as fresh input.
        let idle = idleSeconds.isFinite ? max(0, idleSeconds) : 0
        if idle < delay { return .waiting }
        if idle < delay + Double(maximumMinutes * 60) { return .showing }
        return .handedBack
    }

    /// Seconds ambient has been on screen, given how long the shell has been idle.
    static func shownSeconds(idleSeconds: Double, delayMinutes: Int) -> Double {
        max(0, idleSeconds - Double(Self.delayMinutes(stored: delayMinutes) * 60))
    }

    // MARK: Picture

    static func dimLevel(shownSeconds: Double) -> Double {
        guard shownSeconds.isFinite, shownSeconds > 0 else { return dimLevels[0] }
        let step = min(Int(shownSeconds / dimStepSeconds), dimLevels.count - 1)
        return dimLevels[step]
    }

    static func slideIndex(shownSeconds: Double, count: Int) -> Int {
        guard count > 1, shownSeconds.isFinite, shownSeconds > 0 else { return 0 }
        return (Int(shownSeconds) / slideSeconds) % count
    }

    struct Offset: Equatable, Sendable {
        let x: Double
        let y: Double
    }

    /// Where the picture sits. It glides continuously; with Reduce Motion it holds still for each slide and
    /// moves only at the slide change, hidden by the cross-fade.
    static func drift(shownSeconds: Double, reduceMotion: Bool) -> Offset {
        guard shownSeconds.isFinite, shownSeconds > 0 else { return Offset(x: 0, y: 0) }
        let seconds = reduceMotion
            ? (shownSeconds / Double(slideSeconds)).rounded(.down) * Double(slideSeconds)
            : shownSeconds
        return Offset(x: driftX * triangle(seconds / driftPeriodX), y: driftY * triangle(seconds / driftPeriodY))
    }

    /// 0 at the start of each period, out to 1, back through 0 to -1, and home to 0.
    private static func triangle(_ cycles: Double) -> Double {
        let phase = cycles - cycles.rounded(.down)
        if phase < 0.25 { return 4 * phase }
        if phase < 0.75 { return 2 - 4 * phase }
        return 4 * phase - 4
    }

    // MARK: Presses

    enum Press: String, Sendable { case select, back, other }
    enum PressOutcome: String, Sendable {
        /// Ambient is not on screen: the press does what it always does.
        case passThrough
        /// The press only wakes the screen; nothing else happens.
        case dismiss
        /// Select on a Continue Watching slide resumes that title.
        case resume
    }

    static func pressOutcome(phase: Phase, press: Press, resumable: Bool) -> PressOutcome {
        guard phase == .showing else { return .passThrough }
        return press == .select && resumable ? .resume : .dismiss
    }
}

/// A wake owns its repeats, drag and release. No key values or pointer
/// locations are needed to distinguish that gesture from the next one.
struct BrowseAmbientPress {
    private(set) var held = false
    private var waking = false

    mutating func change(held: Bool, showing: Bool) -> Bool {
        if held, !self.held { waking = showing }
        let consume = waking
        self.held = held
        if !held { waking = false }
        return consume
    }
}

/// Home never takes an idle assertion on iPad or Mac. After sleep, a clock jump or
/// a blocked window, wait a complete uninterrupted interval in the foreground.
struct BrowseAmbientCountdown {
    private var start: Date?
    private var previous: Date?
    private var delay: Int?

    mutating func reset() { self = Self() }

    mutating func update(now: Date, ready: Bool, delayMinutes: Int) -> Date? {
        guard ready, now.timeIntervalSinceReferenceDate.isFinite else { reset(); return nil }
        let minutes = AmbientIdle.delayMinutes(stored: delayMinutes)
        if let previous, !(0...5).contains(now.timeIntervalSince(previous)) { reset() }
        if delay != minutes { start = now; delay = minutes }
        previous = now
        guard let start, AmbientIdle.phase(enabled: true, remoteAllowed: true, blocked: false,
                 idleSeconds: now.timeIntervalSince(start), delayMinutes: minutes) == .showing else { return nil }
        return start.addingTimeInterval(Double(minutes * 60))
    }
}

/// One full-screen picture in the ambient rotation.
struct AmbientSlide: Equatable, Sendable, Identifiable {
    enum Kind: String, Sendable {
        case continueWatching, airingToday, watchlist, forYou
        /// No title and no artwork from the viewer's history: the privacy choice, or nothing to show yet.
        case generic
    }

    let kind: Kind
    let id: String
    let type: String
    /// The title of the show or film, never an episode title: ambient shows no episode names or stills.
    let title: String
    let poster: String?
    let videoID: String?
    let resumeSeconds: Double?

    var resumable: Bool { kind == .continueWatching }
    var identity: String { "\(kind.rawValue):\(type):\(id)" }

    static let generic = AmbientSlide(kind: .generic, id: "generic", type: "", title: "",
                                      poster: nil, videoID: nil, resumeSeconds: nil)
}

/// Builds the rotation: Continue Watching first, then today's episodes, the watchlist and For You.
enum AmbientFeed {
    struct Candidate: Equatable, Sendable {
        let id: String
        let type: String
        let title: String
        let poster: String?
        let videoID: String?
        let resumeSeconds: Double?

        init(id: String, type: String, title: String, poster: String? = nil,
             videoID: String? = nil, resumeSeconds: Double? = nil) {
            self.id = id; self.type = type; self.title = title; self.poster = poster
            self.videoID = videoID; self.resumeSeconds = resumeSeconds
        }
    }

    static let limits: [AmbientSlide.Kind: Int] = [.continueWatching: 6, .airingToday: 4, .watchlist: 4, .forYou: 4]

    /// Only use recent picks from the active profile. Apply the shelf's title and artwork rules afresh
    /// because the viewer may have hidden the Home rail or watched a film since these picks were saved.
    static func recommendations(retained: TopShelfPlan.RetainedRecommendations?, profileID: String,
                                hidden: Bool, watchedIDs: Set<String>, now: Date) -> [Candidate] {
        guard let retained, retained.profileID == profileID,
              (0...TopShelfPlan.retentionRefreshInterval).contains(now.timeIntervalSince(retained.savedAt)) else { return [] }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0) ?? calendar.timeZone
        let selected = TopShelfPlan.select(forYou: retained.forYou, catalogs: [], scope: .all,
                                           forYouAllowed: !hidden, catalogsAllowed: false,
                                           excluding: [], watchedIDs: watchedIDs, currentYear: calendar.component(.year, from: now))
        return selected.items.map { item in
            let wide = TopShelfPlan.wideCandidates(source: .forYou, scope: .all, derived: nil, routeHint: nil,
                                                   supplied: item.background, poster: item.poster)
            return Candidate(id: item.id, type: item.type, title: item.title, poster: wide.first ?? item.poster)
        }
    }

    /// A Kids profile sees only its own Continue Watching and today's episodes of its own shows, never a
    /// watchlist or a recommendation. Generic art, or nothing to show, gives the one generic slide.
    /// A movie and a series may share an id, so a title is the pair of type and id; it appears once.
    static func build(continueWatching: [Candidate], airingToday: [Candidate], watchlist: [Candidate],
                      forYou: [Candidate], isKids: Bool, genericArt: Bool) -> [AmbientSlide] {
        guard !genericArt else { return [.generic] }
        let sections: [(AmbientSlide.Kind, [Candidate])] = isKids
            ? [(.continueWatching, continueWatching), (.airingToday, airingToday)]
            : [(.continueWatching, continueWatching), (.airingToday, airingToday),
               (.watchlist, watchlist), (.forYou, forYou)]
        var seen = Set<String>()
        var slides: [AmbientSlide] = []
        for (kind, items) in sections {
            var taken = 0
            for item in items where taken < limits[kind, default: 0] && !item.id.isEmpty {
                guard seen.insert("\(item.type):\(item.id)").inserted else { continue }
                let resumes = kind == .continueWatching
                slides.append(AmbientSlide(kind: kind, id: item.id, type: item.type, title: item.title,
                                           poster: item.poster, videoID: resumes ? item.videoID : nil,
                                           resumeSeconds: resumes ? item.resumeSeconds : nil))
                taken += 1
            }
        }
        return slides.isEmpty ? [.generic] : slides
    }
}
