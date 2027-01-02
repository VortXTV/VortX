import Foundation

/// A sync row belongs to the sound the viewer heard when the row was drawn.
@MainActor
struct PlayerAudioDelayControl {
    enum Step { case earlier, later, reset }

    private weak var original: (any PlayerEngine)?
    private let viewer: PlaybackMutationTarget
    private let load: PlayerLoadToken
    private let revision: UInt64
    private let currentOutput: () -> Bool
    private let reading: (entry: Int64, track: Int, seconds: Double)
    var seconds: Double { reading.seconds }

    var title: String {
        #if VORTX_AETHER_ENGINE
        if original is AetherEngineController { return String(localized: "Requested audio delay") }
        #endif
        return String(localized: "Sync")
    }

    var canReset: Bool {
        #if VORTX_AETHER_ENGINE
        if let bridge = original as? AetherEngineController, bridge.player?.requestedAudioDelaySeconds == nil { return true }
        #endif
        return seconds != 0
    }

    init?(player: (any PlayerEngine)?, viewer: PlaybackMutationTarget, revision: UInt64,
          currentOutput: @escaping () -> Bool = { true }) {
        guard let player, let load = player.activeLoadToken, let reading = Self.read(player, load),
              reading.seconds.isFinite else { return nil }
        self.original = player
        self.viewer = viewer
        self.load = load
        self.revision = revision
        self.currentOutput = currentOutput
        self.reading = reading
    }

    func supports(_ value: Double) -> Bool {
        #if VORTX_AETHER_ENGINE
        if original is AetherEngineController { return (-2...2).contains(value) }
        #endif
        return (-60...60).contains(value)
    }

    func requestedSeconds(_ step: Step) -> Double {
        let next: Double
        switch step {
        case .earlier: next = ((seconds - 0.1) * 10).rounded() / 10
        case .later: next = ((seconds + 0.1) * 10).rounded() / 10
        case .reset: next = 0
        }
        return next
    }

    /// True means the command was issued. The next menu reads the engine again.
    func issue(_ step: Step, player: (any PlayerEngine)?, viewer: PlaybackMutationTarget,
               core: CoreBridge, revision: UInt64) -> Bool {
        let next = requestedSeconds(step)
        guard next != seconds || (step == .reset && canReset) else { return false }
        return restore(next, player: player, viewer: viewer, core: core, revision: revision, current: currentOutput)
    }

    func isCurrent(player: (any PlayerEngine)?, viewer: PlaybackMutationTarget, core: CoreBridge, revision: UInt64) -> Bool {
        guard let player, original === player, self.revision == revision, currentOutput(),
              self.viewer == viewer, viewer.stillOwnsCurrentContext(core: core),
              player.activeLoadToken == load, let today = Self.read(player, load) else { return false }
        return today == reading
    }

    func restore(_ next: Double, player: (any PlayerEngine)?, viewer: PlaybackMutationTarget,
                 core: CoreBridge, revision: UInt64, current: @escaping () -> Bool) -> Bool {
        guard supports(next), let player, current(),
              isCurrent(player: player, viewer: viewer, core: core, revision: revision) else { return false }
        #if VORTX_AETHER_ENGINE
        if let bridge = player as? AetherEngineController {
            return bridge.requestAudioDelay(next, whileCurrent: { current() && viewer.stillOwnsCurrentContext(core: core) })
        }
        #endif
        player.setAudioDelay(next)
        return true
    }

    fileprivate static func read(_ player: any PlayerEngine, _ load: PlayerLoadToken)
        -> (entry: Int64, track: Int, seconds: Double)? {
        if let native = player as? MPVMetalViewController { return native.audioDelayReading(for: load) }
        #if VORTX_AETHER_ENGINE
        if let bridge = player as? AetherEngineController { return bridge.audioDelayReading(for: load) }
        #endif
        return nil
    }
}

/// An unsaved adjustment follows unconfigured outputs until the player closes.
/// On a calibrated output, a temporary override lasts for this title only.
@MainActor
final class PlayerAudioDelaySession {
    private var applied: PlayerLoadToken?
    private var manualSession: String?
    private var liveAdjustment: Double?
    private var temporary: (origin: String?, seconds: Double)?
    private var manual: [String?: Double] = [:]
    private var hasOffset = false
    // A runtime write on a file opened without audio-delay may change mpv's
    // global option. Later files need an explicit zero even after a scoped reset.
    private var wroteAtRuntime = false

    private var output: String?
    private var lastProbe: (load: PlayerLoadToken, time: TimeInterval)?
    var replayingEpisode = false

    func matchesOutput(_ key: String) -> Bool { output == key }

    /// The first picture can precede the audio track. Probe late audio at
    /// most once a second without looking up profiles or routes on every tick.
    func canRecall(_ load: PlayerLoadToken, player: (any PlayerEngine)?, now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Bool {
        guard needsRecall(load), let player, player.activeLoadToken == load else { return false }
        if let lastProbe, lastProbe.load == load, now - lastProbe.time < 1 { return false }
        lastProbe = (load, now)
        return PlayerAudioDelayControl.read(player, load) != nil
    }

    /// File-scoped options reach libmpv before decoding and revert at EOF.
    static func fileOptions(_ base: String?, seconds: Double?) -> String? {
        guard let seconds, seconds.isFinite, (-60...60).contains(seconds) else { return base }
        let delay = String(format: "audio-delay=%.2f", seconds)
        return base.map { $0 + "," + delay } ?? delay
    }

    func observeOutput(_ key: String?) {
        // An empty route during a display mode change is not a new speaker.
        guard let key, output != key else { return }
        output = key
        applied = nil
        lastProbe = nil
    }

    /// A pending episode still shares the old session ID until its first
    /// accepted frame. Keep its output override only if the switch is cancelled.
    func opening(_ saved: Double?, session: String?) -> Double? {
        let canCarry = !replayingEpisode && session == manualSession
        let follows = temporary?.origin == output || saved == nil ? temporary?.seconds : nil
        let next = (canCarry ? manual[output] : nil) ?? follows ?? saved
        if let next, next != 0 { hasOffset = true }
        return next ?? (hasOffset || wroteAtRuntime ? 0 : nil)
    }

    func didSave(_ seconds: Double) {
        manual[output] = seconds
        if temporary?.origin == output { temporary = nil }
    }

    /// A clear from the player also restores the inherited value on this file.
    func restoreDefault() {
        applied = nil
        manual[output] = nil
        if temporary?.origin == output { temporary = nil }
        lastProbe = nil
    }

    func needsRecall(_ load: PlayerLoadToken) -> Bool { applied != load }

    private func useSession(_ session: String) {
        guard session != manualSession else { return }
        manualSession = session
        manual.removeAll()
        liveAdjustment = nil
    }

    // A channel can own its delay, including an explicit zero. Let the
    // station restore it when its audio track is ready.
    func stationOwnsDelay(_ load: PlayerLoadToken, corrected: Bool) {
        // A station's runtime change may outlive that file on a reused player.
        if corrected { hasOffset = true; wroteAtRuntime = true }
        applied = load
    }

    func adjusted(_ seconds: Double, session: String, load: PlayerLoadToken?, overSaved: Bool, live: Bool = false) {
        useSession(session)
        if live { liveAdjustment = seconds }
        wroteAtRuntime = true
        if overSaved { manual[output] = seconds }
        else { temporary = (output, seconds) }
        applied = load
        hasOffset = seconds != 0
    }

    func recall(_ saved: Double?, session: String, load: PlayerLoadToken, player: any PlayerEngine,
                 viewer: PlaybackMutationTarget, core: CoreBridge, revision: UInt64, live: Bool = false) {
        guard player.activeLoadToken == load else { return }
        useSession(session)
        if !live, saved != nil, let temporary, temporary.origin == output { didSave(temporary.seconds) }
        guard needsRecall(load) else { return }
        let current = live ? liveAdjustment : manual[output]
        let desired = current ?? saved ?? temporary?.seconds
        // libmpv may keep the previous file's offset on the next file. Leave a
        // fresh engine untouched when the viewer has never opted in.
        guard desired != nil || hasOffset else { applied = load; return }
        var seconds = desired ?? 0
        #if VORTX_AETHER_ENGINE
        if player is AetherEngineController && !(-2...2).contains(seconds) {
            seconds = 0
        }
        #endif
        // The picture can arrive before the audio track or while a seek is
        // settling. Leave the load pending until the control has a real reading.
        guard let edit = PlayerAudioDelayControl(player: player, viewer: viewer, revision: revision),
              viewer.stillOwnsCurrentContext(core: core),
              edit.seconds == seconds || edit.restore(seconds, player: player, viewer: viewer, core: core,
                                                      revision: revision, current: { true }) else { return }
        if edit.seconds != seconds { wroteAtRuntime = true }
        applied = load
        hasOffset = seconds != 0
    }
}
