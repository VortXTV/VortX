import Foundation

/// One viewing, shared by both player menus. Only the chrome issues seeks, through its normal
/// transport path. Neither a menu press nor a requested destination is a playback clock.
@MainActor final class PlayerReplayTools {
    enum Action: String { case subtitles, onMute, start, end, clear, previousFrame, nextFrame }

    struct Item {
        let action: Action?
        let label: String
        var detail = ""
        var selected = false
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
        let preferences: @MainActor () -> TrackPreferences

        init?(player: (any PlayerEngine)?, viewer: PlaybackMutationTarget, session: String, source: Int, episode: Int,
              position: Double, duration: Double, paused: Bool, live: Bool, trailer: Bool, shared: Bool,
              upNext: Bool, mute: Bool?, captionsReady: Bool, busy: Bool,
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

    var isActive: Bool { start != nil || temporary != nil || captionsOnMute }
    var controlsTimeline: Bool { start != nil || landing != nil || subtitleReturn != nil }

    private func reconcile(_ input: Input?) {
        if let owner, !owner.matches(input) { cancel() }
        if temporary != nil, !ownsTemporarySubtitle(on: input?.player) {
            if subtitleReturn != nil { clearLanding() }
            temporary = nil
            subtitleReturn = nil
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
    func perform(_ action: Action, shown: Input, current: Input?,
                 now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Double? {
        reconcile(current)
        guard let input = current, shown.matches(input), let player = input.player else { return nil }
        owner = input
        notice = nil
        if action == .clear { clearLoop(); return nil }
        guard !input.busy else {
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
        case .onMute:
            guard let mute = input.mute else { return nil }
            captionsOnMute.toggle()
            muted = captionsOnMute && mute
            if muted { _ = showCaptions(input, player) }
            else if subtitleReturn == nil { restoreCaptions() }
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
            guard position >= landing.target - 1.5,
                  position <= landing.target + min(1.5, (landing.before - landing.target) / 2) else { return nil }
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

    /// A manual seek can be the way the viewer chooses B. Once both marks exist, a seek
    /// outside the interval is an escape, not an instruction to snap back on the next tick.
    func seek(to target: Double) {
        guard target.isFinite else { return }
        finishRewind()
        clearLanding()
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
        if muted { _ = showCaptions(input, player) }
        else if subtitleReturn == nil { restoreCaptions() }
    }

    /// A negative choice means subtitles are already visible. Never change an active primary
    /// or secondary, promote a secondary, or search for files outside the mounted inventory.
    private func subtitleChoice(_ input: Input, _ player: any PlayerEngine) -> Int? {
        guard input.captionsReady else { return nil }
        if temporary != nil || player.secondarySubtitleID >= 0 { return -1 }
        // A just-finished replay may still have Off queued. Renew its selection behind that
        // operation instead of treating its stale selected row as an explicit viewer choice.
        let releasing = ownsTemporarySubtitle(on: player) ? restoring?.track : nil
        if player.replayPrimaryID >= 0, releasing == nil { return -1 }
        let tracks = player.tracks(ofType: "sub")
        if tracks.contains(where: { $0.selected && $0.isSelectable && $0.id != releasing }) { return -1 }
        guard player.replaySubtitleRevision != nil else { return nil }
        let preferences = input.preferences()
        let counts = Dictionary(grouping: tracks, by: \.id)
        let available = tracks.filter {
            $0.id >= 0 && $0.isSelectable && counts[$0.id]?.count == 1 &&
                !preferences.hearing.rejects(title: $0.title, terms: preferences.rejectTerms) && player.canUseReplaySubtitle($0.id)
        }
        for language in preferences.subtitleLanguages {
            if let track = SeriesSubtitleContinuity.toggleOnTrack(available, language: language,
                rejectTerms: preferences.rejectTerms, heldHiddenID: player.hiddenPrimarySubtitleID, hearing: preferences.hearing) {
                return track.id
            }
        }
        return nil
    }

    private func showCaptions(_ input: Input, _ player: any PlayerEngine) -> Bool {
        guard let choice = subtitleChoice(input, player), input.current else { return false }
        if choice < 0 { return true }
        let current = player.hiddenPrimarySubtitleID
        let hidden = current < 0 && ownsTemporarySubtitle(on: player) ? restoring?.hidden ?? current : current
        restoring = nil
        player.setReplaySubtitle(choice)
        guard let revision = player.replaySubtitleRevision, input.current else { return false }
        temporary = (choice, hidden, revision)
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
        captionsOnMute = false
        muted = false
        notice = nil
    }
}
