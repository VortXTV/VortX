import Foundation

/// A sync row belongs to the sound the viewer heard when the row was drawn.
@MainActor
struct PlayerAudioDelayControl {
    enum Step { case earlier, later, reset }

    private weak var original: (any PlayerEngine)?
    private let viewer: PlaybackMutationTarget
    private let load: PlayerLoadToken
    private let revision: UInt64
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

    init?(player: (any PlayerEngine)?, viewer: PlaybackMutationTarget, revision: UInt64) {
        guard let player, let load = player.activeLoadToken, let reading = Self.read(player, load),
              reading.seconds.isFinite else { return nil }
        self.original = player
        self.viewer = viewer
        self.load = load
        self.revision = revision
        self.reading = reading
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
        return restore(next, player: player, viewer: viewer, core: core, revision: revision, current: { true })
    }

    func restore(_ next: Double, player: (any PlayerEngine)?, viewer: PlaybackMutationTarget,
                 core: CoreBridge, revision: UInt64, current: @escaping () -> Bool) -> Bool {
        guard next.isFinite, let player, original === player, self.revision == revision,
              self.viewer == viewer, viewer.stillOwnsCurrentContext(core: core), current(),
              player.activeLoadToken == load, let today = Self.read(player, load),
              today == reading else { return false }
        #if VORTX_AETHER_ENGINE
        if let bridge = player as? AetherEngineController {
            guard (-2...2).contains(next) else { return false }
            return bridge.requestAudioDelay(next, whileCurrent: { current() && viewer.stillOwnsCurrentContext(core: core) })
        }
        #endif
        player.setAudioDelay(next)
        return true
    }

    private static func read(_ player: any PlayerEngine, _ load: PlayerLoadToken)
        -> (entry: Int64, track: Int, seconds: Double)? {
        if let native = player as? MPVMetalViewController { return native.audioDelayReading(for: load) }
        #if VORTX_AETHER_ENGINE
        if let bridge = player as? AetherEngineController { return bridge.audioDelayReading(for: load) }
        #endif
        return nil
    }
}
