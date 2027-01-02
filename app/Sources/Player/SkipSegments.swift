import Foundation

/// One entry from mpv's `chapter-list` (a title and its start time, in seconds).
struct MPVChapter: Equatable {
    let title: String
    let start: Double
}

/// A skippable span the player offers to jump past.
struct SkipSegment: Equatable, Identifiable {
    enum Kind: String, Codable { case intro, recap, credits, preview }
    let kind: Kind
    let start: Double
    let end: Double
    var manualOnly = false
    var id: String { "\(kind.rawValue)-\(Int(start))" }

    func contains(_ position: Double) -> Bool { position >= start && position < end }

    func endsEpisode(duration: Double, automatic: Bool = true) -> Bool {
        kind == .credits && (!automatic || !manualOnly) && duration.isFinite && duration > 60
            && start.isFinite && start >= 0 && start < duration && end > start
            && end.isFinite && abs(duration - end) <= 10
    }

    // Each action is a complete phrase. Word order and the case of the segment name vary by language.
    var label: String {
        switch kind {
        case .intro:   return String(localized: "Skip Intro")
        case .recap:   return String(localized: "Skip Recap")
        case .credits: return String(localized: "Skip Credits")
        case .preview: return String(localized: "Skip Preview")
        }
    }

    func countdownLabel(remaining: Double) -> String {
        let seconds = max(1, Int(remaining.rounded(.up)))
        switch kind {
        case .intro:   return String(localized: "Skip Intro in \(seconds)s")
        case .recap:   return String(localized: "Skip Recap in \(seconds)s")
        case .credits: return String(localized: "Skip Credits in \(seconds)s")
        case .preview: return String(localized: "Skip Preview in \(seconds)s")
        }
    }

    var skipNowLabel: String {
        switch kind {
        case .intro:   return String(localized: "Skip intro now")
        case .recap:   return String(localized: "Skip recap now")
        case .credits: return String(localized: "Skip credits now")
        case .preview: return String(localized: "Skip preview now")
        }
    }

    var cancelLabel: String {
        switch kind {
        case .intro:   return String(localized: "Cancel automatic skip for intro")
        case .recap:   return String(localized: "Cancel automatic skip for recap")
        case .credits: return String(localized: "Cancel automatic skip for credits")
        case .preview: return String(localized: "Cancel automatic skip for preview")
        }
    }

    static let skipHint = String(localized: "Skips this segment immediately")
    static let cancelHint = String(localized: "Hides this prompt and will not auto-skip this segment again")
}

/// Only the manual button moves. Keep the admitted span intact for seeks and countdown identity.
enum IntroPromptTiming {
    static let range = -10...10

    // This suffix inherits the profile purge and device-only backup rules of its parent key.
    static func key(_ profile: UUID) -> String { AutoSkipKinds.introKey(profile) + ".promptOffsetSeconds" }

    static func bounded(_ seconds: Int) -> Int { min(range.upperBound, max(range.lowerBound, seconds)) }

    static func start(for intro: SkipSegment, offset: Int) -> Double {
        let latest = max(intro.start, intro.end - 1)
        return min(latest, max(0, intro.start + Double(bounded(offset))))
    }

    static func label(_ offset: Int) -> String {
        let value = bounded(offset)
        if value < 0 { return String(localized: "−\(-value)s (earlier)") }
        if value > 0 { return String(localized: "+\(value)s (later)") }
        return String(localized: "0s (at intro start)")
    }

    static func example(_ offset: Int) -> String {
        let intro = SkipSegment(kind: .intro, start: 30, end: 90)
        let time = String(format: "0:%02d", Int(start(for: intro, offset: offset)))
        return String(localized: "For a 0:30–1:30 intro with auto-skip off, the button appears at \(time) and skips to 1:30.")
    }
}

/// A title may opt back into a countdown without changing any profile or episode-end settings.
struct TitleSkipRules: Codable, Equatable {
    enum Mode: String, Codable, CaseIterable { case inherit, automatic, ask, never }
    struct Choice: Codable, Equatable {
        var mode = Mode.inherit
        var showButton = true
    }

    var intro = Choice()
    var recap = Choice()
    var credits = Choice()
    var requireAgreement = false

    subscript(kind: SkipSegment.Kind) -> Choice {
        get {
            switch kind {
            case .intro: intro
            case .recap: recap
            case .credits: credits
            case .preview: Choice()
            }
        }
        set {
            switch kind {
            case .intro: intro = newValue
            case .recap: recap = newValue
            case .credits: credits = newValue
            case .preview: break
            }
        }
    }

    func showsButton(for segment: SkipSegment) -> Bool {
        self[segment.kind].mode != .never && self[segment.kind].showButton
    }
}

struct AutoSkipKinds: Equatable {
    var intro = true
    var recap = true
    var introPromptOffset = 0
    var title = TitleSkipRules()

    static func introKey(_ profile: UUID) -> String { "vortx.autoSkipIntro." + profile.uuidString }
    static func recapKey(_ profile: UUID) -> String { "vortx.autoSkipRecap." + profile.uuidString }

    static func read(profile: UUID?, in defaults: UserDefaults = .standard) -> Self {
        guard let profile else { return Self() }
        return Self(intro: defaults.object(forKey: introKey(profile)) as? Bool ?? true,
                    recap: defaults.object(forKey: recapKey(profile)) as? Bool ?? true,
                    introPromptOffset: IntroPromptTiming.bounded(
                        defaults.object(forKey: IntroPromptTiming.key(profile)) as? Int ?? 0))
    }

    func delay(for segment: SkipSegment?, configured: Double) -> Double {
        guard let segment, !segment.manualOnly, configured.isFinite, (0...120).contains(configured) else { return 0 }
        switch title[segment.kind].mode {
        case .automatic: return configured == 0 ? Double(AutoSkipSettings.defaultDelaySeconds) : configured
        case .ask, .never: return 0
        case .inherit: break
        }
        switch segment.kind {
        case .intro: return intro ? configured : 0
        case .recap: return recap ? configured : 0
        case .credits, .preview: return configured
        }
    }
}

/// The persisted automatic-skip delay. The old `stremiox.autoSkip` Bool predates the countdown and
/// defaulted to false, so it cannot be read with a typed default without changing the meaning of an
/// existing user's explicit Off choice. Keep the migration here, beside the shared segment model, so
/// tvOS, iOS, and macOS all resolve the same setting before their player or Settings surface renders.
enum AutoSkipSettings {
    static let delayKey = "stremiox.autoSkipDelaySeconds"
    static let legacyKey = "stremiox.autoSkip"
    static let defaultDelaySeconds = 5

    /// A small, honest choice grid: Off plus the common 5/10/15 second waits and a longer 30 second
    /// option. The policy still accepts any finite value in the safe 0...120 range for synced/custom
    /// values, while Settings only exposes these reachable presets.
    static let choices: [Int] = [0, 5, 10, 15, 30]
    static let choiceLabels: [Int: String] = [
        0: String(localized: "Off"), 5: String(localized: "5 seconds"),
        10: String(localized: "10 seconds"), 15: String(localized: "15 seconds"),
        30: String(localized: "30 seconds"),
    ]

    static func delaySeconds(in defaults: UserDefaults = .standard) -> Double {
        migrateIfNeeded(in: defaults)
        guard let value = defaults.object(forKey: delayKey) as? NSNumber else {
            return Double(defaultDelaySeconds)
        }
        return Double(sanitized(Double(value.intValue)))
    }

    static func setDelaySeconds(_ seconds: Double, in defaults: UserDefaults = .standard) {
        let normalized = sanitized(seconds)
        defaults.set(normalized, forKey: delayKey)
        // Keep the old key coherent for older builds and account restore readers. This Bool is not the
        // source of truth once the delay key exists; in particular, legacy false is migrated to Off.
        defaults.set(normalized > 0, forKey: legacyKey)
    }

    static func migrateIfNeeded(in defaults: UserDefaults = .standard) {
        guard defaults.object(forKey: delayKey) == nil else { return }
        guard let legacy = defaults.object(forKey: legacyKey) as? NSNumber else { return }
        defaults.set(legacy.boolValue ? defaultDelaySeconds : 0, forKey: delayKey)
    }

    private static func sanitized(_ seconds: Double) -> Int {
        guard seconds.isFinite else { return defaultDelaySeconds }
        // Clamp before converting: a finite synced/custom value can still exceed Int's range.
        return Int(Swift.min(Swift.max(seconds.rounded(), 0), 120))
    }
}

/// Stable identity for one skip span. Start alone is insufficient: two providers can legitimately expose
/// different segment kinds at the same time, and their cancel/completion state must not collide.
struct AutoSkipSegmentKey: Hashable, Equatable {
    let kind: String
    let startMilliseconds: Int
    let endMilliseconds: Int

    init(segment: SkipSegment) {
        kind = segment.kind.rawValue
        startMilliseconds = Int((segment.start * 1000).rounded())
        endMilliseconds = Int((segment.end * 1000).rounded())
    }

    // Late evidence can correct either edge of the same cue. Keep interaction epochs exact,
    // but never re-arm an equivalent countdown the viewer has already dismissed.
    func equivalent(to other: Self) -> Bool {
        kind == other.kind && abs(startMilliseconds - other.startMilliseconds) <= 2000
            && abs(endMilliseconds - other.endMilliseconds) <= 2000
    }
}

/// State for the position-driven automatic-skip countdown. It deliberately contains no Task, Timer, Date,
/// or wall-clock value: only genuine playback position deltas can spend the wait. `epoch` is an ownership
/// fence for player hooks that issue a seek after a decision; source/episode changes and user seeks advance
/// it so an old decision cannot jump a new title.
struct AutoSkipCountdownState: Equatable {
    var mediaID: String?
    var epoch: UInt64 = 0
    var lastPosition: Double?
    var activeSegment: AutoSkipSegmentKey?
    var accruedPlaybackSeconds: Double = 0
    var cancelledSegments: Set<AutoSkipSegmentKey> = []
    var completedSegments: Set<AutoSkipSegmentKey> = []

    init(mediaID: String? = nil) { self.mediaID = mediaID }

    /// The transport uses the same exact seek for every automatic skip. Only
    /// the closing cue that just fired, credits or the preview behind them, can
    /// explain an EOF without another frame.
    func completionReason(for reason: String) -> String {
        guard reason == "automatic-skip", let activeSegment,
              [SkipSegment.Kind.credits, .preview].contains(where: { $0.rawValue == activeSegment.kind }),
              completedSegments.contains(activeSegment) else { return reason }
        return "automatic-credits"
    }

    func isCompleted(for segment: SkipSegment) -> Bool {
        let key = AutoSkipSegmentKey(segment: segment)
        return completedSegments.contains { $0.equivalent(to: key) }
    }

    func isSuppressed(for segment: SkipSegment) -> Bool {
        let key = AutoSkipSegmentKey(segment: segment)
        return cancelledSegments.contains { $0.equivalent(to: key) } || isCompleted(for: segment)
    }
}

enum AutoSkipCountdownDecision: Equatable {
    case idle
    case prompt(segment: AutoSkipSegmentKey, remainingSeconds: Double)
    case skip(segment: AutoSkipSegmentKey, targetSeconds: Double, epoch: UInt64)
}

/// Pure countdown policy shared by the native Apple players. Call `advance` from the existing playback
/// position callback; pass `playbackActive = !isPaused && !buffering`. A paused or buffering callback may
/// still update the remembered position, but it can never spend countdown time.
enum AutoSkipCountdownPolicy {
    /// A delayed position sample larger than this is treated as a seek/telemetry discontinuity, not as real
    /// viewing time. This is intentionally conservative: the player must receive several ordinary samples
    /// before an automatic skip can complete.
    static let maximumSampleDeltaSeconds = 2.0

    static func advance(
        state: inout AutoSkipCountdownState,
        mediaID: String,
        segment: SkipSegment?,
        position: Double,
        duration: Double? = nil,
        playbackActive: Bool,
        delaySeconds: Double
    ) -> AutoSkipCountdownDecision {
        guard position.isFinite else { return .idle }
        bindMediaIfNeeded(&state, mediaID: mediaID)

        guard let segment else {
            clearActive(&state, position: position)
            return .idle
        }
        let key = AutoSkipSegmentKey(segment: segment)
        if state.activeSegment != key {
            state.activeSegment = key
            state.accruedPlaybackSeconds = 0
            state.epoch &+= 1
        }

        let safeDelay = !segment.manualOnly && delaySeconds.isFinite ? max(0, delaySeconds) : 0
        let previous = state.lastPosition
        state.lastPosition = position
        if let previous {
            let delta = position - previous
            if !delta.isFinite || delta < 0 || delta > maximumSampleDeltaSeconds {
                // Backward/large jumps are manual seeks or bad telemetry. They invalidate a pending
                // decision but do not permanently cancel the segment.
                state.accruedPlaybackSeconds = 0
                state.epoch &+= 1
            } else if playbackActive, delta > 0, safeDelay > 0 {
                state.accruedPlaybackSeconds = min(safeDelay, state.accruedPlaybackSeconds + delta)
            }
        }

        guard safeDelay > 0, !state.isSuppressed(for: segment) else {
            return .idle
        }
        if state.accruedPlaybackSeconds >= safeDelay {
            state.completedSegments.insert(key)
            state.epoch &+= 1
            let target = clampedEnd(segment.end, duration: duration, start: segment.start)
            return .skip(segment: key, targetSeconds: target, epoch: state.epoch)
        }
        return .prompt(
            segment: key,
            remainingSeconds: max(0, safeDelay - state.accruedPlaybackSeconds)
        )
    }

    /// Permanently suppress automatic handling of this segment for the current media identity. A later
    /// manual seek back into the span remains possible, but it will never auto-fire again for this media.
    static func cancel(state: inout AutoSkipCountdownState, segment: SkipSegment) {
        let key = AutoSkipSegmentKey(segment: segment)
        state.cancelledSegments.insert(key)
        state.accruedPlaybackSeconds = 0
        state.epoch &+= 1
    }

    /// Manual Skip is immediate and records completion, so the same segment cannot auto-fire after a user
    /// seek or a source failover in the same episode.
    static func complete(state: inout AutoSkipCountdownState, segment: SkipSegment) {
        state.completedSegments.insert(AutoSkipSegmentKey(segment: segment))
        state.accruedPlaybackSeconds = 0
        state.epoch &+= 1
    }

    /// Invalidate a queued automatic decision while preserving cancelled/completed segment memory. Use for
    /// manual seeks and source replacement within the same media identity.
    static func invalidatePending(state: inout AutoSkipCountdownState, position: Double? = nil) {
        state.activeSegment = nil
        state.accruedPlaybackSeconds = 0
        state.lastPosition = position
        state.epoch &+= 1
    }

    /// Bind a new episode/movie identity. A new media identity starts with empty per-segment memory; the
    /// same media identity is treated as a source/seek rebind and retains cancel/completion decisions.
    static func bindMedia(_ state: inout AutoSkipCountdownState, mediaID: String) {
        bindMediaIfNeeded(&state, mediaID: mediaID)
    }

    static func isCurrent(
        state: AutoSkipCountdownState,
        mediaID: String,
        segment: SkipSegment,
        epoch: UInt64
    ) -> Bool {
        state.mediaID == mediaID
            && state.activeSegment == AutoSkipSegmentKey(segment: segment)
            && state.epoch == epoch
    }

    private static func bindMediaIfNeeded(_ state: inout AutoSkipCountdownState, mediaID: String) {
        guard state.mediaID != mediaID else { return }
        state.mediaID = mediaID
        state.lastPosition = nil
        state.activeSegment = nil
        state.accruedPlaybackSeconds = 0
        state.cancelledSegments.removeAll()
        state.completedSegments.removeAll()
        state.epoch &+= 1
    }

    private static func clearActive(_ state: inout AutoSkipCountdownState, position: Double) {
        if state.activeSegment != nil { state.epoch &+= 1 }
        state.activeSegment = nil
        state.accruedPlaybackSeconds = 0
        state.lastPosition = position
    }

    private static func clampedEnd(_ end: Double, duration: Double?, start: Double) -> Double {
        let lower = max(0, start)
        guard let duration, duration.isFinite, duration > 0 else { return max(lower, end) }
        return min(duration, max(lower, end))
    }
}

/// A nil kind is protection only. It can never be displayed or submitted as a skip action.
struct SegmentCandidate: Equatable {
    enum Source: Int { case incompleteCache = -1, chapter, crowdAPI, manual }
    let kind: SkipSegment.Kind?
    let start: Double
    let end: Double
    let source: Source
    let confidence: Double
    var releaseMatched = false
    var identityConfirmed = false

    // Pre-scene caches supply no trustworthy tail boundary and no interval to subtract.
    static let incompleteCache = Self(kind: nil, start: 0, end: 0, source: .incompleteCache, confidence: 0)

    enum Scene: Hashable { case mid, post }
    var scene: Scene?

    static func story(start: Double, end: Double?, source: Source, scene: Scene? = .post) -> Self {
        Self(kind: nil, start: start, end: end ?? .infinity, source: source, confidence: 1, scene: scene)
    }

    var manualOnly: Bool { source == .crowdAPI && (!releaseMatched || confidence <= 0) }
}

struct SkipTimeline: Equatable {
    let segments: [SkipSegment]
    let protectedUntil: Double
    var protectedSceneEnds: [Double] = []
    var protectedScenes: [Range<Double>] = []
    var hasIncompleteCache = false
    var sceneHints = Set<SegmentCandidate.Scene>()
    enum Agreement { case single, confirmed, conflict, unsupported }
    var agreement: [AutoSkipSegmentKey: Agreement] = [:]

    func evidence(for segment: SkipSegment) -> Agreement {
        if segment.manualOnly { return .unsupported }
        return agreement[AutoSkipSegmentKey(segment: segment)] ?? .single
    }

    func allowsCountdown(for segment: SkipSegment?, requireAgreement: Bool, pending: Bool) -> Bool {
        guard let segment, !pending else { return false }
        switch evidence(for: segment) {
        case .single: return !requireAgreement || segment.kind == .preview
        case .confirmed: return true
        case .conflict, .unsupported: return false
        }
    }

    /// The first upcoming cue owns its lead-in. Never offer a jump over another cue or protected scene.
    func manualPrompt(at position: Double, offset: Int, pending: Bool) -> SkipSegment? {
        guard position.isFinite, position >= 0 else { return nil }
        if let active = segments.first(where: { $0.contains(position) }) {
            if active.kind == .intro, position < IntroPromptTiming.start(for: active, offset: offset) { return nil }
            return active
        }
        // A lookup in flight or an older cache can omit a scene in the gap before this intro.
        guard offset < 0, !pending, !hasIncompleteCache,
              let next = segments.first(where: { $0.start > position }),
              next.kind == .intro, position >= IntroPromptTiming.start(for: next, offset: offset),
              !protectedSceneEnds.contains(where: { position < $0 && $0 <= next.start }) else { return nil }
        return next
    }

    // An unknown boundary holds until true EOF, which is handled separately.
    func holdsAdvance(at position: Double) -> Bool { position < protectedUntil }
    func terminalBoundary(pending: Bool) -> Double { pending ? .infinity : protectedUntil }

    // A decoder can clear its clock between a duration correction and the final EOF event.
    func retiringDuration(pending: Bool) -> Self {
        Self(segments: [], protectedUntil: terminalBoundary(pending: pending))
    }

    // The normal history path can mark a high progress sample watched even without an EOF.
    func permitsHistory(at position: Double, duration: Double, pending: Bool) -> Bool {
        position < duration * 0.9 || (!pending && !holdsAdvance(at: position))
    }
}

enum SegmentResolver {
    static func resolve(_ candidates: [SegmentCandidate], duration: Double) -> [SkipSegment] {
        timeline(candidates, duration: duration).segments
    }

    static func timeline(_ candidates: [SegmentCandidate], duration: Double) -> SkipTimeline {
        guard duration.isFinite, duration > 0 else { return SkipTimeline(segments: [], protectedUntil: 0) }
        guard duration <= 604800 else { return SkipTimeline(segments: [], protectedUntil: .infinity) }
        func ms(_ time: Double) -> Double { (time * 1000).rounded() / 1000 }
        let stories = candidates.filter {
            $0.kind == nil && $0.start.isFinite && $0.start >= 0 && $0.start < duration && $0.end > $0.start
        }.sorted { $0.start < $1.start }
        let incomplete = candidates.contains { $0.source == .incompleteCache }
        let last = stories.reduce(incomplete ? Double.infinity : 0) { boundary, story in
            max(boundary, story.end.isFinite ? min(story.end, duration) : story.end)
        }
        var pool = candidates.compactMap { c -> (span: SegmentCandidate, original: SegmentCandidate)? in
            guard let kind = c.kind, c.start.isFinite, c.end.isFinite, c.confidence.isFinite else { return nil }
            let start = ms(max(0, min(c.start, duration)))
            var end = min(duration, ms(max(0, min(c.end, duration))))
            guard end - start >= 5 else { return nil }
            switch kind {
            case .intro, .recap:
                guard end - start <= 1200, end <= duration * 0.6 else { return nil }
            case .credits, .preview:
                guard start >= duration * 0.5 else { return nil }
            }
            // A protection inside a cue shortens the action. No inferred restart on the other side.
            if let scene = stories.first(where: { $0.end > start && $0.start < end }) {
                end = min(scene.start, ms(scene.start))
                guard end > start else { return nil }
            }
            let span = SegmentCandidate(kind: kind, start: start, end: end, source: c.source,
                                        confidence: c.confidence, releaseMatched: c.releaseMatched,
                                        identityConfirmed: c.identityConfirmed)
            return (span, c)
        }
        // Resolve manual actions as before. Assess the original timings separately, before a scene
        // shortens two different cues to the same end or the overlap resolver discards a dissenting cue.
        func bounded(_ cue: SegmentCandidate) -> Bool {
            guard let kind = cue.kind, cue.start.isFinite, cue.end.isFinite, cue.start >= 0,
                  cue.end <= duration, cue.end - cue.start >= 5,
                  cue.confidence.isFinite, cue.confidence > 0, cue.confidence <= 1 else { return false }
            switch kind {
            case .intro, .recap: return cue.end - cue.start <= 1200 && cue.end <= duration * 0.6
            case .credits, .preview: return cue.start >= duration * 0.5
            }
        }
        let evidence = candidates.filter(bounded)
        func agreement(_ original: SegmentCandidate) -> SkipTimeline.Agreement {
            guard !original.manualOnly, bounded(original) else { return .unsupported }
            var firstStart = original.start, lastStart = original.start
            var firstEnd = original.end, lastEnd = original.end
            var chapter = false, matched = false
            for cue in evidence {
                let overlaps = cue.start < original.end && original.start < cue.end
                guard cue.kind == original.kind else {
                    if overlaps { return .conflict }
                    continue
                }
                // Two credit rolls separated by a story chapter are distinct actions.
                if !overlaps {
                    if cue.source == .chapter && original.source == .chapter { continue }
                    if stories.contains(where: { $0.start >= min(cue.end, original.end) &&
                        $0.start < max(cue.start, original.start) }) { continue }
                }
                firstStart = min(firstStart, cue.start)
                lastStart = max(lastStart, cue.start)
                firstEnd = min(firstEnd, cue.end)
                lastEnd = max(lastEnd, cue.end)
                guard lastStart - firstStart <= 2, lastEnd - firstEnd <= 2 else { return .conflict }
                // The public service, a mirror and an aggregator can share the same data.
                // Only a named chapter in this file can independently confirm an exact remote cue.
                if cue.source == .chapter { chapter = true }
                if cue.source == .crowdAPI && cue.releaseMatched && cue.identityConfirmed { matched = true }
            }
            return chapter && matched ? .confirmed : .single
        }
        // A different cut can combine the recap and opening. Keep the split named in this file.
        let opening = pool.compactMap { candidate -> SegmentCandidate? in
            let span = candidate.span
            return span.source == .chapter && (span.kind == .intro || span.kind == .recap) ? span : nil
        }
        if opening.contains(where: { $0.kind == .intro }), opening.contains(where: { $0.kind == .recap }) {
            pool.removeAll { candidate in
                let span = candidate.span
                guard span.source == .crowdAPI, span.kind == .intro || span.kind == .recap else { return false }
                let matched = opening.filter { $0.start < span.end && span.start < $0.end }
                return matched.isEmpty || matched.contains { $0.kind != span.kind }
            }
        }
        // Compare evidence before boundaries. Only a winning span can exclude an overlapping neighbour.
        pool.sort { lhs, rhs in
            let a = lhs.span, b = rhs.span
            if (a.source == .manual) != (b.source == .manual) { return a.source == .manual }
            if a.manualOnly != b.manualOnly { return !a.manualOnly }
            if a.confidence != b.confidence { return a.confidence > b.confidence }
            if a.source != b.source { return a.source.rawValue > b.source.rawValue }
            if a.start != b.start { return a.start < b.start }
            if a.end != b.end { return a.end < b.end }
            let kinds: [SkipSegment.Kind?] = [.intro, .recap, .credits, .preview]
            return kinds.firstIndex(of: a.kind)! < kinds.firstIndex(of: b.kind)!
        }
        var result: [SkipSegment] = []
        var agreements: [AutoSkipSegmentKey: SkipTimeline.Agreement] = [:]
        for candidate in pool {
            let span = candidate.span
            guard let kind = span.kind, !result.contains(where: { $0.start < span.end && span.start < $0.end })
            else { continue }
            let tail = kind == .credits || kind == .preview
            let segment = SkipSegment(kind: kind, start: span.start, end: span.end,
                                      manualOnly: span.manualOnly || (incomplete && tail))
            result.append(segment)
            agreements[AutoSkipSegmentKey(segment: segment)] = agreement(candidate.original)
        }
        return SkipTimeline(segments: result.sorted { $0.start < $1.start }, protectedUntil: last,
                            protectedSceneEnds: stories.map(\.end),
                            protectedScenes: stories.map { $0.start..<$0.end }, hasIncompleteCache: incomplete,
                            sceneHints: Set(stories.compactMap(\.scene)), agreement: agreements)
    }
}

enum SkipSegments {
    private static let storyTitles: Set<String> = [
        "post credits", "post credit", "postcredits", "post credit scene", "post credits scene",
        "mid credit", "mid credits", "mid credit scene", "mid credits scene", "after credits", "after credits scene",
        "stinger", "scène post générique", "escena post créditos", "エンドカード後", "彩蛋",
    ]

    private static func isStory(_ title: String) -> Bool {
        if storyTitles.contains(title) { return true }
        guard let space = title.lastIndex(of: " ") else { return false }
        let suffix = title[title.index(after: space)...]
        guard suffix.utf8.count <= 2, let index = Int(suffix), index > 0, String(index) == suffix else { return false }
        return storyTitles.contains(String(title[..<space]))
    }

    /// Match the whole chapter name. An ordinary title like "Ending a friendship" is not a cue.
    static func chapterCandidates(chapters: [MPVChapter], duration: Double) -> [SegmentCandidate] {
        guard !chapters.isEmpty, duration.isFinite, duration > 0 else { return [] }
        let sorted = chapters.filter { $0.start.isFinite && $0.start >= 0 && $0.start < duration }
            .sorted { $0.start < $1.start }
        var candidates: [SegmentCandidate] = []
        var end = duration
        for (i, chapter) in sorted.enumerated().reversed() {
            if i + 1 < sorted.count, sorted[i + 1].start > chapter.start { end = sorted[i + 1].start }
            let title = chapter.title.lowercased().split { !$0.isLetter && !$0.isNumber }.joined(separator: " ")
            if isStory(title) {
                let generic = title.hasPrefix("stinger") || title.hasPrefix("彩蛋")
                candidates.append(.story(start: chapter.start, end: end, source: .chapter,
                                         scene: generic ? nil : (title.hasPrefix("mid ") ? .mid : .post)))
                continue
            }
            let kind: SkipSegment.Kind
            switch title {
            case "opening", "intro", "opening credits", "opening theme", "op", "vorspann", "générique de début",
                 "apertura", "オープニング", "片头", "片頭":
                kind = .intro
            case "recap", "previously", "previously on", "récapitulatif", "resumen", "前回まで", "前情提要":
                kind = .recap
            case "ending", "outro", "credits", "closing", "closing credits", "end credits", "ending credits",
                 "ending theme", "ed", "crédits", "générique de fin", "abspann", "créditos", "エンディング", "片尾":
                kind = .credits
            case "preview", "next episode", "next episode preview", "vorschau", "avance", "次回予告":
                kind = .preview
            default: continue
            }
            candidates.append(SegmentCandidate(kind: kind, start: chapter.start, end: end,
                                               source: .chapter, confidence: 0.8))
        }
        return candidates.reversed()
    }

    static func detect(chapters: [MPVChapter], duration: Double) -> [SkipSegment] {
        SegmentResolver.resolve(chapterCandidates(chapters: chapters, duration: duration), duration: duration)
    }
}

/// Pure helper for drawing chapter boundary ticks on the seek bar (both players share it). Lives beside
/// `MPVChapter` and is side-effect-free so it unit-tests like the skip logic above.
enum ChapterMarks {
    /// Chapter start times as fractions of the runtime (0...1), for tick marks along the scrubber. Drops
    /// the implicit leading chapter (start < 1s) and any marker within 5s of the end (cosmetic noise),
    /// then collapses fractions that round to the same 0.1% position so a `ForEach(id: \.self)` over the
    /// result is always stable (no duplicate ids, no crash).
    static func fractions(chapters: [MPVChapter], duration: Double) -> [Double] {
        guard duration > 0 else { return [] }
        var seen = Set<Int>()
        var out: [Double] = []
        for start in chapters.map(\.start).sorted() where start > 1 && start < duration - 5 {
            let key = Int(((start / duration) * 1000).rounded())
            guard key > 0, key < 1000, seen.insert(key).inserted else { continue }
            out.append(Double(key) / 1000)
        }
        return out
    }
}
