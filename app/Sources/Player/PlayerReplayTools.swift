import Foundation

/// One viewing, shared by both player menus. Only the chrome issues seeks, through its normal
/// transport path. Neither a menu press nor a requested destination is a playback clock.
@MainActor final class PlayerReplayTools {
    enum Action: String { case subtitles, onMute, onRewind, start, end, clear, previousFrame, nextFrame }

    struct Item {
        let action: Action?
        let label: String
        var detail = ""
        var selected = false
        var rewindViewer: RecommendationFeedback.Viewer?
    }

    /// A retry can reuse a logical token. The engine's existing revocable mount lifetime also
    /// fences cached menu rows and deferred subtitle restoration against that replacement.
    @MainActor struct Input {
        weak var player: (any PlayerEngine)?
        private let load: SubtitlePoolClient.ContributionLoad
        private let viewer: PlaybackMutationTarget
        private let session: String
        private let source, episode: Int
        let position, duration: Double
        let paused, upNext, captionsReady, busy: Bool
        let mute: Bool?
        let allowsRewind: Bool

        /// Resolve the local slot only for a menu, a manual command or its landing.
        var rewindViewer: RecommendationFeedback.Viewer? {
            guard allowsRewind, let owner = RecommendationFeedback.shared.viewer,
                  owner.target == viewer else { return nil }
            return owner
        }
        let preferences: @MainActor () -> TrackPreferences

        init?(player: (any PlayerEngine)?, viewer: PlaybackMutationTarget, session: String, source: Int, episode: Int,
              position: Double, duration: Double, paused: Bool, live: Bool, trailer: Bool, shared: Bool,
              upNext: Bool, mute: Bool?, captionsReady: Bool, busy: Bool,
              allowsRewind: Bool = false,
              preferences: @escaping @MainActor () -> TrackPreferences = { .current }) {
            guard !live, !trailer, !shared, duration.isFinite, duration > 0,
                  position.isFinite, position >= 0, position < duration,
                  let player, player.replayEligible, player.permitsReplay(from: position, through: position),
                  let token = player.activeLoadToken,
                  let load = player.captureSubtitleContributionLoad(for: token), load.isCurrent else { return nil }
            self.player = player
            self.load = load
            self.viewer = viewer
            self.session = session
            self.source = source
            self.episode = episode
            self.position = position
            self.duration = duration
            self.paused = paused
            self.upNext = upNext
            self.mute = mute
            self.captionsReady = captionsReady
            self.busy = busy
            self.allowsRewind = allowsRewind
            self.preferences = preferences
        }

        var current: Bool { load.isCurrent && player?.activeLoadToken == load.token }

        func matches(_ other: Self?) -> Bool {
            guard let other, current, other.current else { return false }
            return player === other.player && viewer == other.viewer && session == other.session &&
                source == other.source && episode == other.episode
        }

        var canMark: Bool { !upNext && duration - position > 2 }
    }

    private var owner: Input?
    private(set) var start: Double?
    private(set) var end: Double?
    private var notice: String?
    private var landing: (target: Double, before: Double, deadline: TimeInterval)?
    private var repeatNotBefore: TimeInterval = 0
    private var timeout: Task<Void, Never>?
    private var temporary: (track: Int, hidden: Int, revision: UInt64)?
    private var restoring: (owner: Input, track: Int, hidden: Int, revision: UInt64)?
    private var subtitleReturn: Double?
    private var captionsOnMute = false
    private var muted = false

    private enum CaptionChoice: Equatable {
        case visible
        case borrow(MPVTrack)
    }
    private struct AutomaticRewind {
        let viewer: RecommendationFeedback.Viewer
        let duration: Double
        let revision: UInt64
        let choice: CaptionChoice
    }
    private var automatic: AutomaticRewind?
    private var previous: (owner: Input, viewer: RecommendationFeedback.Viewer, track: MPVTrack)?

    var isActive: Bool { start != nil || temporary != nil || captionsOnMute || automatic != nil }
    // A passive caption must not suppress the viewer's scene mutes or skips.
    var controlsTimeline: Bool { start != nil || (automatic == nil && (landing != nil || subtitleReturn != nil)) }

    func revalidateRewindViewer() {
        if let previous, previous.viewer != RecommendationFeedback.shared.viewer { self.previous = nil }
        guard let automatic else { return }
        if !RecommendationFeedback.shared.rewindCaptionsEnabled(for: automatic.viewer) { finishRewind() }
    }

    func durationChanged(_ duration: Double) {
        if let automatic, duration != automatic.duration { finishRewind() }
    }

    private func reconcile(_ input: Input?) {
        if let owner, !owner.matches(input) { cancel() }
        if automatic != nil, let input {
            durationChanged(input.duration)
            if !input.allowsRewind || input.upNext || !input.captionsReady { finishRewind() }
        }
        if temporary != nil, !ownsTemporarySubtitle(on: input?.player) {
            temporary = nil
            finishRewind()
        }
        if input?.canMark != true { clearLoop() }
    }

    func items(_ input: Input?) -> [Item] {
        reconcile(input)
        guard let input, let player = input.player, input.current else {
            return [Item(action: nil, label: String(localized: "Replay unavailable for this video"))]
        }
        var items: [Item] = []
        let choice = subtitleChoice(input, player)
        if choice != nil, input.position > 0 {
            if player.permitsReplay(from: max(0, input.position - 10), through: input.position) {
                items.append(Item(action: .subtitles, label: String(localized: "Replay with subtitles"),
                                  detail: String(localized: "Back 10 seconds")))
            }
        } else if choice == nil {
            items.append(Item(action: nil, label: String(localized: "No matching subtitles loaded")))
        }
        if input.mute != nil, choice != nil || captionsOnMute {
            items.append(Item(action: .onMute, label: String(localized: "Subtitles when muted"),
                              detail: captionsOnMute ? String(localized: "On") : String(localized: "Off"),
                              selected: captionsOnMute))
        }
        if let viewer = input.rewindViewer, canOfferRewind(input, player) {
            let enabled = RecommendationFeedback.shared.rewindCaptionsEnabled(for: viewer)
            items.append(Item(action: .onRewind, label: String(localized: "Subtitles on rewind"),
                              detail: enabled ? String(localized: "On") : String(localized: "Off"),
                              selected: enabled, rewindViewer: viewer))
        }
        if input.canMark {
            items.append(Item(action: nil, label: end == nil
                              ? String(localized: "Repeat A to B") : String(localized: "Repeating A to B")))
            items.append(Item(action: .start, label: String(localized: "Set start (A)"), detail: clock(start)))
            if start != nil {
                let detail = end == nil ? String(localized: "At least 2 seconds after A") : clock(end)
                items.append(Item(action: .end, label: String(localized: "Set end (B)"), detail: detail))
                items.append(Item(action: .clear, label: String(localized: "Clear A to B")))
            }
        }
        if input.paused, !input.busy {
            if input.position > 0, player.canStepReplayFrame(-1) {
                items.append(Item(action: .previousFrame, label: String(localized: "Previous frame")))
            }
            if player.canStepReplayFrame(1) {
                items.append(Item(action: .nextFrame, label: String(localized: "Next frame")))
            }
        }
        if let notice, !items.contains(where: { $0.label == notice }) {
            items.append(Item(action: nil, label: notice))
        }
        return items
    }

    private func clock(_ seconds: Double?) -> String {
        guard let seconds, let value = Int(exactly: seconds.rounded(.down)) else { return "" }
        return String(format: "%lld:%02lld:%02lld", value / 3600, value / 60 % 60, value % 60)
    }

    /// The caller re-reads its active surface and viewer on each press, even for an unchanged menu.
    func perform(_ action: Action, shown: Input, current: Input?, rewindRow: Item? = nil,
                 now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Double? {
        reconcile(current)
        guard let input = current, shown.matches(input), let player = input.player else { return nil }
        owner = input
        notice = nil
        if action == .clear { clearLoop(); return nil }
        guard !input.busy || action == .onRewind else {
            notice = String(localized: "Wait for the video to finish seeking")
            return nil
        }
        switch action {
        case .start:
            guard input.canMark else { return nil }
            clearLoop()
            start = input.position
        case .end:
            guard input.canMark, let start else { return nil }
            guard input.position - start >= 2 else {
                notice = String(localized: "Set B at least 2 seconds after A")
                return nil
            }
            guard player.permitsReplay(from: start, through: input.position) else {
                notice = String(localized: "This section is no longer seekable")
                return nil
            }
            finishRewind()
            end = input.position
            return jump(to: start, from: input.position, now: now)
        case .clear: break
        case .previousFrame, .nextFrame:
            let direction = action == .nextFrame ? 1 : -1
            guard input.paused, direction > 0 || input.position > 0,
                  player.canStepReplayFrame(direction), player.stepReplayFrame(direction) else {
                notice = String(localized: "Frame step unavailable")
                return nil
            }
        case .onRewind:
            let settings = RecommendationFeedback.shared
            guard let row = rewindRow, row.action == .onRewind, let viewer = row.rewindViewer,
                  input.rewindViewer == viewer, canOfferRewind(input, player),
                  settings.rewindCaptionsEnabled(for: viewer) == row.selected else { return nil }
            settings.setRewindCaptions(!row.selected, for: viewer)
            if row.selected, automatic != nil { finishRewind() }
        case .onMute:
            guard let mute = input.mute else { return nil }
            captionsOnMute.toggle()
            muted = captionsOnMute && mute
            applyMute(input, player)
        case .subtitles:
            let target = max(0, input.position - 10)
            guard input.position > 0, player.permitsReplay(from: target, through: input.position) else {
                notice = String(localized: "This section is no longer seekable")
                return nil
            }
            guard showCaptions(input, player) else {
                notice = String(localized: "No matching subtitles loaded")
                return nil
            }
            // An explicit replay now owns the borrow, even if the viewer turns off auto-rewind.
            automatic = nil
            // An origin at or past B would never be reached if the repeat jumped first.
            if let start, let end, target < start || input.position >= end { clearLoop() }
            guard temporary != nil else { return target }
            subtitleReturn = max(subtitleReturn ?? 0, input.position)
            return jump(to: target, from: input.position, now: now)
        }
        return nil
    }

    private func jump(to target: Double, from position: Double, now: TimeInterval) -> Double {
        timeout?.cancel()
        landing = (target, position, now + 12)
        // Even a decoder that stops publishing altogether must release its temporary selection.
        timeout = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(12))
            guard !Task.isCancelled else { return }
            self?.failedLanding()
        }
        return target
    }

    private func failedLanding() {
        guard landing != nil else { return }
        if automatic != nil { finishRewind(); return }
        clearLoop()
        finishRewind()
        notice = String(localized: "Replay stopped because the seek did not finish")
    }

    /// Only a settled position on the earlier side of the jump can rearm a repeat. Pausing
    /// after arrival holds captions for the remaining media time, however long the pause lasts.
    func tick(_ input: Input?, settled: Bool, now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Double? {
        reconcile(input)
        guard let input, input.current else { return nil }
        if let landing, now >= landing.deadline { failedLanding(); return nil }
        guard settled, !input.busy else { return nil }
        // Some drivers publish their new mute state after the button callback returns.
        if captionsOnMute, input.mute != muted { muteChanged(input) }
        let position = input.position
        if let landing {
            // An overshoot must not become a match as ordinary playback advances.
            if automatic != nil, position < landing.target - 1.5 { finishRewind(); return nil }
            guard position >= landing.target - 1.5,
                  position <= landing.target + min(1.5, (landing.before - landing.target) / 2) else { return nil }
            if let automatic {
                guard (1...30).contains(landing.before - position), let origin = subtitleReturn,
                      let player = input.player, input.rewindViewer == automatic.viewer,
                      RecommendationFeedback.shared.rewindCaptionsEnabled(for: automatic.viewer),
                      player.permitsReplay(from: position, through: origin),
                      acceptRewind(automatic, input, player) else {
                    finishRewind()
                    return nil
                }
            }
            // Ignore an old B delivered immediately after the first accepted A sample.
            repeatNotBefore = now + 0.3
            clearLanding()
        }
        if let subtitleReturn, position >= subtitleReturn { finishRewind() }
        guard let start, let end, !input.paused, now >= repeatNotBefore, position >= end else { return nil }
        guard position - end <= 2, end < input.duration - 2,
              input.player?.permitsReplay(from: start, through: position) == true else {
            clearLoop()
            return nil
        }
        return jump(to: start, from: position, now: now)
    }

    private func acceptRewind(_ request: AutomaticRewind, _ input: Input, _ player: any PlayerEngine) -> Bool {
        // A mute may have acquired a track during the seek. Share that owned selection
        // without changing the track or mistaking our own revision for a viewer edit.
        if temporary != nil { return rewindChoice(input, player) == .visible }
        guard player.replaySubtitleRevision == request.revision,
              rewindChoice(input, player) == request.choice else { return false }
        return showCaptions(input, player, choice: request.choice)
    }

    static func isManualSeek(_ reason: String) -> Bool {
        reason == "relative" || reason == "scrub" || reason == "system-seek"
    }

    /// Called immediately before an explicit Off. Ignore the player's temporary selection.
    func rememberPrimary(_ input: Input?) {
        guard let input, input.current, let viewer = input.rewindViewer, let player = input.player,
              !ownsTemporarySubtitle(on: player), player.replayPrimaryID >= 0 else { return }
        let selected = player.replayPrimaryID
        previous = player.tracks(ofType: "sub").first(where: { $0.id == selected }).map { (input, viewer, $0) }
    }

    private func canOfferRewind(_ input: Input, _ player: any PlayerEngine) -> Bool {
        if automatic != nil { return true }
        guard !input.busy, !input.upNext, start == nil, input.duration > 1,
              player.permitsReplay(from: max(0, input.position - 1), through: max(1, input.position)) else { return false }
        return rewindChoice(input, player) != nil
    }

    /// Only enable a hidden dialogue track. An existing borrow (including mute) may be extended.
    private func rewindChoice(_ input: Input, _ player: any PlayerEngine) -> CaptionChoice? {
        guard player.secondarySubtitleID < 0, player.replaySubtitleRevision != nil,
              let choice = subtitleChoice(input, player, rewind: true) else { return nil }
        if choice == .visible {
            guard let temporary, ownsTemporarySubtitle(on: player) else { return nil }
            let current = player.tracks(ofType: "sub").filter { $0.id == temporary.track }
            guard current.count == 1, eligible(current[0], player, input.preferences(), rewind: true) else { return nil }
        }
        return choice
    }

    /// Only a dispatched viewer command supplies an input. Never infer intent from clock drift.
    /// Subsequent taps may replace an unsettled destination. They extend the same return point.
    func seek(to target: Double, manual input: Input? = nil,
              now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        guard target.isFinite else { return }
        if let input { reconcile(input) }
        let before = automatic != nil ? landing?.target : nil
        if let input, input.current, !input.upNext, input.captionsReady, start == nil,
           !input.busy || before != nil, target >= 0, target < input.position,
           (1...30).contains((before ?? input.position) - target),
           let viewer = input.rewindViewer, RecommendationFeedback.shared.rewindCaptionsEnabled(for: viewer),
           let player = input.player, player.permitsReplay(from: target, through: input.position),
           let revision = player.replaySubtitleRevision, let choice = rewindChoice(input, player) {
            owner = input
            automatic = AutomaticRewind(viewer: viewer, duration: input.duration, revision: revision, choice: choice)
            subtitleReturn = max(subtitleReturn ?? 0, input.position)
            _ = jump(to: target, from: before ?? input.position, now: now)
            return
        }
        finishRewind()
        clearLanding()
        // Seeking can be how the viewer chooses B. A seek outside a finished loop escapes it.
        if let start, let end, target < start - 0.25 || target > end + 0.25 { clearLoop() }
    }

    private func clearLanding() {
        landing = nil
        timeout?.cancel()
        timeout = nil
    }

    private func clearLoop() {
        if end != nil, subtitleReturn == nil { clearLanding() }
        start = nil
        end = nil
        repeatNotBefore = 0
    }

    func muteChanged(_ input: Input?) {
        reconcile(input)
        guard captionsOnMute, let input, let player = input.player, let mute = input.mute,
              mute != muted, !input.busy || !mute else { return }
        muted = mute
        applyMute(input, player)
    }

    private func applyMute(_ input: Input, _ player: any PlayerEngine) {
        if muted {
            _ = showCaptions(input, player)
            // Mute may use forced-only captions. They belong to mute alone, including
            // when the viewer unmutes before the pending seek publishes a landing.
            if automatic != nil, landing != nil, rewindChoice(input, player) == nil { finishRewind() }
        } else if subtitleReturn == nil { restoreCaptions() }
    }

    private func eligible(_ track: MPVTrack, _ player: any PlayerEngine, _ preferences: TrackPreferences,
                          rewind: Bool) -> Bool {
        track.id >= 0 && track.isSelectable &&
            (!rewind || (!track.forced && !TrackSelector.hasForcedLabel(track.title))) &&
            !preferences.hearing.rejects(title: track.title, terms: preferences.rejectTerms) &&
            player.canUseReplaySubtitle(track.id)
    }

    /// Never change an active primary or secondary, promote a secondary, or search
    /// for files outside the mounted inventory.
    private func subtitleChoice(_ input: Input, _ player: any PlayerEngine, rewind: Bool = false) -> CaptionChoice? {
        guard input.captionsReady else { return nil }
        if temporary != nil || player.secondarySubtitleID >= 0 { return .visible }
        // A just-finished replay may still have Off queued. Renew its selection behind that
        // operation instead of treating its stale selected row as an explicit viewer choice.
        let releasing = ownsTemporarySubtitle(on: player) ? restoring?.track : nil
        if player.replayPrimaryID >= 0, releasing == nil { return .visible }
        let tracks = player.tracks(ofType: "sub")
        if tracks.contains(where: { $0.selected && $0.isSelectable && $0.id != releasing }) { return .visible }
        guard player.replaySubtitleRevision != nil else { return nil }
        let preferences = input.preferences()
        let counts = Dictionary(grouping: tracks, by: \.id)
        let available = tracks.filter {
            counts[$0.id]?.count == 1 && eligible($0, player, preferences, rewind: rewind)
        }
        if rewind {
            if let previous, previous.owner.matches(input), previous.viewer == input.rewindViewer,
               let match = available.first(where: { $0.id == previous.track.id && $0.lang == previous.track.lang &&
                   $0.title == previous.track.title && $0.isAddedSubtitle == previous.track.isAddedSubtitle }) {
                return .borrow(match)
            }
            let hidden = player.hiddenPrimarySubtitleID
            if let held = available.first(where: { $0.id == hidden }) { return .borrow(held) }
        }
        for language in preferences.subtitleLanguages {
            if let track = SeriesSubtitleContinuity.toggleOnTrack(available, language: language,
                rejectTerms: preferences.rejectTerms, heldHiddenID: player.hiddenPrimarySubtitleID, hearing: preferences.hearing) {
                return .borrow(track)
            }
        }
        return nil
    }

    private func showCaptions(_ input: Input, _ player: any PlayerEngine, choice: CaptionChoice? = nil) -> Bool {
        guard let choice = choice ?? subtitleChoice(input, player), input.current else { return false }
        guard case .borrow(let track) = choice else { return true }
        let current = player.hiddenPrimarySubtitleID
        let hidden = current < 0 && ownsTemporarySubtitle(on: player) ? restoring?.hidden ?? current : current
        restoring = nil
        player.setReplaySubtitle(track.id)
        guard let revision = player.replaySubtitleRevision, input.current else { return false }
        temporary = (track.id, hidden, revision)
        return true
    }

    func ownsTemporarySubtitle(on player: (any PlayerEngine)?) -> Bool {
        guard let player else { return false }
        // A queued Off can briefly leave a selected row in the next source's capture window.
        if let restoring, restoring.owner.current, restoring.owner.player === player,
           player.replaySubtitleRevision == restoring.revision {
            let primary = player.replayPrimaryID
            return primary < 0 || primary == restoring.track
        }
        guard let temporary, let owner, owner.current, owner.player === player,
              player.replaySubtitleRevision == temporary.revision else { return false }
        // An asynchronous selection may still be queued when cancellation arrives. Off must
        // follow that request on the same queue. A different live choice is never obscured.
        let primary = player.replayPrimaryID
        return primary < 0 || primary == temporary.track
    }

    private func restoreCaptions() {
        defer { temporary = nil }
        guard let temporary, let owner, let player = owner.player, ownsTemporarySubtitle(on: player) else { return }
        player.restoreReplaySubtitle(hidden: temporary.hidden)
        if let revision = player.replaySubtitleRevision {
            restoring = (owner, temporary.track, temporary.hidden, revision)
        }
    }

    private func finishRewind() {
        guard subtitleReturn != nil else { return }
        subtitleReturn = nil
        automatic = nil
        clearLanding()
        if !muted { restoreCaptions() }
    }

    func subtitleChoiceChanged() {
        finishRewind()
        restoreCaptions()
    }

    func cancel() {
        subtitleChoiceChanged()
        clearLoop()
        clearLanding()
        owner = nil
        previous = nil
        captionsOnMute = false
        muted = false
        notice = nil
    }
}
