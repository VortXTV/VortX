import SwiftUI

/// Only mounted, visible previews with sound can make their parent recede.
struct TrailerBackdropPlayingKey: PreferenceKey {
    static let defaultValue = false
    static func reduce(value: inout Bool, nextValue: () -> Bool) {
        let child = nextValue()
        value = value || child
    }
}

/// Scoped to a single pending rebind. A pause, seek, foreground change or any
/// new media time invalidates both the deferred reload and its error fallback.
struct TrailerStallRetry {
    let position: Double

    func stillNeeded(at currentTime: Double, active: Bool, paused: Bool, seeking: Bool) -> Bool {
        active && !paused && !seeking && currentTime.isFinite && currentTime == position
    }
}

/// The audio clock can keep moving after video output stops. Sample the render thread's
/// drawable generation at the existing playhead cadence. No new timer or per-frame UI update.
@MainActor
final class TrailerVideoProgress<Owner: Equatable> {
    enum Action { case waiting, moving, recover, stop }

    private var owner: Owner?
    private var last: (time: Double, position: Double, count: UInt64)?
    private var baseline: (time: Double, position: Double)?
    private var recovered = false
    private var finished = false
    private var soundSampleAt: Double?

    /// Probe late sidecar readiness and audio-session changes without polling on every frame.
    func shouldSampleSound(at uptime: Double) -> Bool {
        if let soundSampleAt, uptime - soundSampleAt < 1 { return false }
        soundSampleAt = uptime
        return true
    }

    func observe(owner: Owner, seconds: Double, drawables: UInt64,
                 uptime: Double, active: Bool) -> Action {
        if self.owner != owner {
            self.owner = owner
            soundSampleAt = nil
            last = nil
            recovered = false
            finished = false
        }
        guard active, !finished, seconds.isFinite, seconds >= 0, uptime.isFinite else {
            last = nil
            return .waiting
        }
        defer { last = (uptime, seconds, drawables) }
        // A pause, menu, seek or missing observation interval cannot count as frozen video.
        guard let last, let baseline, uptime > last.time, uptime - last.time <= 2,
              seconds > last.position, seconds - last.position <= 3 else {
            self.baseline = (uptime, seconds)
            return .waiting
        }
        if drawables != last.count {
            self.baseline = (uptime, seconds)
            return .moving
        }
        guard uptime - baseline.time >= 6, seconds - baseline.position >= 3 else { return .waiting }
        self.baseline = (uptime, seconds)
        if recovered {
            finished = true
            return .stop
        }
        recovered = true
        return .recover
    }
}
