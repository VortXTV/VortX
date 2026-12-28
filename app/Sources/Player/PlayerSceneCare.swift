import Combine
import Foundation

/// One player presentation. Audio and caption work stays on the captured physical load.
/// This controller never sets volume, changes preferences on a tick or publishes a playback event.
@MainActor final class PlayerSceneCare: ObservableObject {
    @MainActor struct Input {
        let playback: PlayerReplayTools.Input
        let title: SceneCareTitle
        let access: SceneCareAccess

        var current: Bool { playback.current && access.current }
        func matches(_ next: Self?) -> Bool {
            guard let next, title == next.title, access.matches(next.access) else { return false }
            return playback.matches(next.playback)
        }
    }

    struct Editor: Identifiable {
        let id = UUID()
        let input: Input
        let settings: SceneCareSettings
        let previous: SceneCareSettings?
    }

    enum Notice: Equatable { case warn, muteSoon, skipSoon, muted, unavailable }

    @Published private(set) var notice: Notice?
    @Published private(set) var captionMask = SceneCaptionMask()
    private var owner: Input?
    private weak var overlay: SubtitleOverlayView?
    private var rules = SceneCareSettings()
    private var clock = SceneCareClock()
    private var previous: SceneCareSettings?
    private var position: Double = 0
    private(set) var muted = false

    var active: Bool { owner != nil }
    private var emptySlot = false

    func matches(_ input: Input) -> Bool { owner?.matches(input) == true }

    /// A viewer who has never saved a mark pays a single defaults lookup, not a
    /// property probe, source search or document decode on every clock callback.
    func needsClock(_ hasEdits: @autoclosure () -> Bool) -> Bool {
        if active { return rules.enabled || !captionMask.isEmpty }
        guard !emptySlot else { return false }
        emptySlot = !hasEdits()
        return !emptySlot
    }

    private func announce(_ value: Notice?) {
        if notice != value { notice = value }
    }

    private func display(_ value: SceneCaptionMask) {
        let next = value.isEmpty ? nil : owner?.playback.player?.sceneCareOverlay
        guard captionMask != value || next !== overlay else { return }
        if next !== overlay { overlay?.setSceneFilter(nil) }
        overlay = next
        // A paused reading panel samples the projected cue during publication.
        // Repaint first so replacing a mask also restores newly visible words.
        overlay?.setSceneFilter { [weak self] text in
            guard let self, self.owner?.current == true else { return text }
            return value.display(text)
        }
        if value != captionMask { captionMask = value }
    }

    private func releaseAudio() {
        guard muted else { return }
        muted = false
        // A viewer switch revokes access to settings immediately, but the departing viewer's
        // temporary mute still needs releasing on the original physical load, and only there.
        guard let playback = owner?.playback, playback.current,
              let player = playback.player, player.replayMute == true else { return }
        player.setMuted(false)
    }

    func retire() {
        releaseAudio()
        announce(nil)
        display(SceneCaptionMask())
        owner = nil
        emptySlot = false
        rules = SceneCareSettings()
        clock = SceneCareClock()
        previous = nil
    }

    private func bind(_ input: Input?) -> Bool {
        guard let input, input.current else { retire(); return false }
        guard owner?.matches(input) == true else {
            retire()
            guard let saved = input.access.store.read(input.title) else { return false }
            owner = input
            rules = saved
            position = input.playback.position
            display(rules.captionMask)
            return true
        }
        return true
    }

    func editor(_ input: Input?) -> Editor? {
        guard let input, bind(input) else { return nil }
        return Editor(input: input, settings: rules, previous: previous)
    }

    func save(_ editor: Editor, settings: SceneCareSettings, current: Input?) -> Bool {
        guard let input = current, editor.input.matches(input), owner?.matches(input) == true,
              input.current, editor.settings == rules else { return false }
        var saved = false
        SceneCareAccess.locally {
            guard input.current else { return }
            saved = input.access.store.write(settings, title: input.title, replacing: editor.settings)
        }
        guard saved, input.current else { return false }
        // Caption words and edits to other ranges never cancel a manual seek, an
        // unmute override or an active mute. A changed interval is a different mark.
        let owned = rules.spans.first { $0.action == .mute && $0.contains(position) }
        if !settings.enabled || !settings.spans.contains(where: { $0 == owned && $0.contains(input.playback.position) }) {
            releaseAudio()
        }
        if !muted { announce(nil) }
        if settings.enabled != rules.enabled { clock = SceneCareClock() }
        previous = rules
        rules = settings.empty ? SceneCareSettings() : settings
        display(rules.captionMask)
        return true
    }

    func userChangedAudio() {
        clock.override(rules, at: position)
        releaseAudio()
        announce(nil)
    }

    func seek(to target: Double) {
        guard active, target.isFinite else { return }
        clock.seek(to: target, rules: rules)
        releaseAudio()
        announce(nil)
    }

    func tick(_ input: Input?, settled: Bool, blocked: Bool, menuOpen: Bool,
              timeline: SkipTimeline, pending: Bool) -> Double? {
        guard bind(input), let input, let player = input.playback.player else { return nil }
        let playback = input.playback
        if muted, player.replayMute == false { userChangedAudio() }
        if !captionMask.isEmpty, overlay !== player.sceneCareOverlay { display(captionMask) }
        if !blocked, !playback.upNext, playback.paused, !playback.busy { return nil }
        let effect = clock.advance(rules, at: playback.position, duration: playback.duration,
            settled: settled && !playback.busy, paused: playback.paused, blocked: blocked || playback.upNext,
            timeline: timeline, pending: pending || menuOpen,
            canSeek: { player.permitsReplay(from: playback.position, through: $0) })
        if settled, !playback.busy { position = playback.position }
        if effect != .mute { releaseAudio() }
        switch effect {
        case .none: announce(nil)
        case .warning(let action):
            switch action {
            case .warn: announce(.warn)
            case .mute: announce(.muteSoon)
            case .skip: announce(.skipSoon)
            }
        case .mute:
            guard !muted else { return nil }
            if player.replayMute == true { announce(nil); return nil }
            guard player.sceneCareCanMute, player.replayMute == false, input.current else {
                clock.override(rules, at: position)
                announce(.unavailable)
                return nil
            }
            player.setMuted(true)
            muted = playback.current && player.replayMute == true
            if !muted { clock.override(rules, at: position) }
            announce(muted ? .muted : .unavailable)
        case .skip(let target):
            announce(nil)
            if input.current { return target }
        }
        return nil
    }
}
