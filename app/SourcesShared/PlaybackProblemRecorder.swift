import Combine
import Foundation

enum PlaybackProblemState {
    case starting, playing, paused, seeking, buffering, stalled, recovering, failed
}

enum PlaybackProblemRoute { case unknown, system, integrated }
enum PlaybackProblemAction { case start, tick, edge, seek, mark, stop }

/// The mount is only an equality witness for a live transition. It never enters a row.
struct PlaybackProblemInput<Mount: Equatable> {
    let mount: Mount?
    let state: PlaybackProblemState
    let route: PlaybackProblemRoute
    let position: Double?
}

/// The complete report schema. No free text, raw clock, identifiers or player objects.
struct PlaybackProblemRow: Equatable {
    enum Event { case sample, started, resumed, replacement, mark, stop }

    let offsetMS: Int
    let positionMS: Int?
    let state: PlaybackProblemState
    let route: PlaybackProblemRoute
    let event: Event
}

@MainActor final class PlaybackProblemRecorder<Mount: Equatable>: ObservableObject {
    enum Phase { case idle, recording, review }
    static var markLimit: Int { 32 }
    static var rowLimit: Int { 4096 }
    static var durationMS: Int { 30 * 60 * 1000 }

    @Published private(set) var phase = Phase.idle
    @Published private(set) var elapsedMS = 0
    private(set) var rows: [PlaybackProblemRow] = []
    private(set) var markCount = 0
    private(set) var lastMarkMS: Int?
    private var start: TimeInterval?
    private var mount: Mount?
    private var lastMovementMS = 0
    private var lastPositionMS: Int?
    private var needsRecovery = false

    func discard() {
        guard phase != .idle else { return }
        rows.removeAll()
        markCount = 0
        lastMarkMS = nil
        start = nil
        mount = nil
        lastMovementMS = 0
        lastPositionMS = nil
        needsRecovery = false
        elapsedMS = 0
        phase = .idle
    }

    /// Fetch a fresh, authorised sample synchronously. No sampling or view capture while idle.
    func accept(_ action: PlaybackProblemAction, at now: TimeInterval = ProcessInfo.processInfo.systemUptime,
                read: () -> PlaybackProblemInput<Mount>?) {
        guard now.isFinite, now >= 0,
              action == .start ? phase == .idle : phase == .recording else { return }
        guard let input = read() else { discard(); return }
        if action == .start {
            start = now
            phase = .recording
        }
        guard let start, now >= start else { return }
        let offset = Int(min(Double(Self.durationMS), (now - start) * 1000))
        guard offset >= elapsedMS else { return }
        let stop = offset == Self.durationMS || action == .stop || rows.count >= Self.rowLimit - 1
        if !stop && action == .mark && markCount >= Self.markLimit { return }
        // The timer may wake beyond the deadline. Nothing measured afterwards belongs to that instant.
        if now - start > Double(Self.durationMS) / 1000, let previous = rows.last {
            rows.append(.init(offsetMS: Self.durationMS, positionMS: nil, state: previous.state,
                              route: previous.route, event: .stop))
            finish(at: Self.durationMS)
            return
        }
        let replacement = mount != nil && input.mount != nil && mount != input.mount
        if let next = input.mount { mount = next }

        var state = action == .seek ? .seeking : input.state
        let position = input.position.flatMap { seconds -> Int? in
            guard !replacement, input.mount != nil, state != .seeking, state != .starting,
                  seconds.isFinite, (0...604_800).contains(seconds) else { return nil }
            return Int(seconds * 1000)
        }
        var event = PlaybackProblemRow.Event.sample
        if replacement {
            event = .replacement
            lastPositionMS = nil
            needsRecovery = false
        } else if state == .playing, rows.last?.state == .starting {
            event = .started
        }

        // A wait after a seek, a pause, a mount change or a gap in sampling is not a frozen picture.
        if state == .playing, let position {
            let progressed = lastPositionMS.map { position > $0 } ?? false
            if lastPositionMS != position || offset - elapsedMS > 2_500 {
                lastMovementMS = offset
                if needsRecovery && progressed {
                    event = .resumed
                    needsRecovery = false
                }
            } else if offset - lastMovementMS >= 4_000 {
                state = .stalled
            }
            lastPositionMS = position
        } else {
            lastPositionMS = position
            lastMovementMS = offset
        }
        switch state {
        case .stalled, .recovering, .failed, .buffering: needsRecovery = true
        case .paused, .seeking: needsRecovery = false
        default: break
        }
        if stop {
            event = .stop
        } else if action == .mark {
            markCount += 1
            lastMarkMS = offset
            event = .mark
        }
        rows.append(.init(offsetMS: offset, positionMS: position, state: state,
                          route: input.route, event: event))
        if stop { finish(at: offset) }
        else { elapsedMS = offset }
    }

    private func finish(at offset: Int) {
        elapsedMS = offset
        mount = nil
        start = nil
        phase = .review
    }
}
