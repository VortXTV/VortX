import Foundation

/// Resolution cleanup may finish after a manual action has replaced the old request.
/// Only the attempt that still owns preparation can settle the current spinner.
struct PlaybackPreparationState {
    enum Step: Sendable {
        case opening, usenet, checkingTorBox, existingDownload

        var label: String {
            switch self {
            case .opening: String(localized: "Preparing playback…")
            case .usenet: String(localized: "Preparing Usenet…")
            case .checkingTorBox: String(localized: "Checking TorBox…")
            case .existingDownload: String(localized: "Checking existing TorBox download…")
            }
        }
    }

    private(set) var owner: UUID?
    private(set) var step: Step = .opening
    private var stop: (@Sendable () -> Void)?
    var canStopWaiting: Bool { stop != nil }
    var isActive: Bool { owner != nil }

    mutating func begin() -> UUID {
        cancel()
        let attempt = UUID()
        owner = attempt
        return attempt
    }

    mutating func report(_ step: Step, for attempt: UUID) {
        guard owner == attempt else { return }
        self.step = step
    }

    mutating func allowStop(for attempt: UUID, _ action: @escaping @Sendable () -> Void) {
        guard owner == attempt else { return }
        stop = action
    }

    mutating func finishedWaiting(_ attempt: UUID) {
        guard owner == attempt else { return }
        step = .opening
        stop = nil
    }

    mutating func finish(_ attempt: UUID) {
        guard owner == attempt else { return }
        finishedWaiting(attempt)
        owner = nil
    }

    mutating func stopWaiting(for attempt: UUID) {
        guard owner == attempt, canStopWaiting else { return }
        cancel()
    }

    mutating func cancel() {
        guard let owner else { return }
        let stopWaiting = stop
        finish(owner)
        stopWaiting?()
    }
}
