import Foundation

struct LiveMultiviewPlayback {
    enum State { case waiting, playing, timedOut }
    private var lastAdvance: TimeInterval
    private var previous: Double?

    init(now: TimeInterval) { lastAdvance = now }

    /// Time-control status alone can stay at playing on a frozen decoder.
    mutating func poll(now: TimeInterval, advancing: Bool, verified: Bool, position: Double) -> State {
        if advancing, verified, position.isFinite {
            defer { previous = position }
            if let previous, position > previous {
                lastAdvance = now
                return .playing
            }
        }
        return now - lastAdvance >= 20 ? .timedOut : .waiting
    }

    /// A policy ceiling, not a promise of available decoders. A particular
    /// channel can still fail to mount and fail independently of the others.
    static func capacity(memory: UInt64, cores: Int, hardware: Bool, thermal: ProcessInfo.ThermalState) -> Int {
        switch thermal {
        case .critical: return 0
        case .serious: return 1
        case .nominal, .fair:
            guard hardware else { return 1 }
            return thermal == .nominal && memory >= 3_500_000_000 && cores >= 4 ? 4 : 2
        @unknown default: return 1
        }
    }
}
