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

/// A player-local, non-observed limiter for optional engine queries. Does not
/// schedule work or retain media. A replacement load gets its first probe immediately.
final class PlayerMetadataRetry<Owner: Equatable> {
    private var audio: (owner: Owner, last: TimeInterval, delay: TimeInterval)?
    private var deniedPreview: (owner: Owner, hdr: Bool, last: TimeInterval)?

    func shouldRetryAudio(owner: Owner, now: TimeInterval) -> Bool {
        guard now.isFinite else { return false }
        var delay = 1.0
        if let audio, audio.owner == owner, now >= audio.last {
            guard now - audio.last >= audio.delay else { return false }
            delay = min(8, audio.delay * 2)
        }
        audio = (owner, now, delay)
        return true
    }

    // A newly selected track or a late language tag bypasses the fallback timer.
    func audioTracksChanged() { audio = nil }

    func shouldCheckPreview(owner: Owner, hdr: Bool, now: TimeInterval) -> Bool {
        guard let deniedPreview, deniedPreview.owner == owner, deniedPreview.hdr == hdr,
              now >= deniedPreview.last else { return true }
        return now - deniedPreview.last >= 3
    }

    func previewDenied(owner: Owner, hdr: Bool, now: TimeInterval) {
        deniedPreview = (owner, hdr, now)
    }
}
