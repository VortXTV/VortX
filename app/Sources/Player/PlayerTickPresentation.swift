import Foundation

/// Player chrome values derived from the 2-4 Hz engine clock. Each is reduced to what the viewer can
/// actually see, so a playback tick changes view state only when the visible value changes. The full
/// player body re-renders on every changed state value it reads; the raw clock stays in leaf views.
enum PlayerTickPresentation {
    /// Whole seconds left in the final Up Next stretch (rounded up), or nil outside it.
    static func upNextRemainingSeconds(duration: Double, position: Double) -> Int? {
        guard duration > 60, position > 0 else { return nil }
        let remaining = duration - position
        guard remaining > 0, remaining <= 20 else { return nil }
        return Int(remaining.rounded(.up))
    }
}

extension AutoSkipCountdownState {
    /// The countdown as the player renders it. `lastPosition` advances on every playback tick but is
    /// never shown, so it is dropped: an ordinary tick outside a countdown leaves this value unchanged.
    var renderedState: AutoSkipCountdownState {
        var rendered = self
        rendered.lastPosition = nil
        return rendered
    }
}
