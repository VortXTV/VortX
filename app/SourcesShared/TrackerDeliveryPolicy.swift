import Foundation

/// A confirmation belongs to the exact viewer, provider session and item that raised the prompt.
struct TrackerConfirmation<Viewer: Equatable & Sendable, Session: Equatable & Sendable>: Equatable, Sendable {
    let viewer: Viewer
    let session: Session
    let item: String

    func matches(viewer: Viewer?, session: Session?, item: String) -> Bool {
        self.viewer == viewer && self.session == session && self.item == item
    }
}

/// A conflict and an accepted check-in each authorise at most their own explicit removal.
/// Once a known expiry has passed the account-wide slot may belong to a different watch.
struct TrackerCheckInReceipt: Equatable, Sendable {
    private let id = UUID()
    private let recheckAt = Date().addingTimeInterval(60)
    let expiresAt: Date?

    // The fallback only bounds the local confirmation. Trakt may still have an active check-in.
    private var deadline: Date { expiresAt ?? recheckAt }

    func valid(at date: Date = Date()) -> Bool { date < deadline }

    func waitForExpiry() async throws {
        while true {
            try Task.checkCancellation()
            let remaining = deadline.timeIntervalSinceNow
            guard remaining > 0 else { return }
            try await Task.sleep(for: .seconds(min(remaining, 86_400)), tolerance: .milliseconds(20))
        }
    }
}

enum TrackerTitle {
    static func valid(isSeries: Bool, season: Int?, episode: Int?) -> Bool {
        !isSeries || ((season ?? -1) >= 0 && (episode ?? 0) > 0)
    }
}

/// Exact playback intent after admission. A matching decision can route a provider operation,
/// but neither a decision nor an HTTP status is authority to update local history.
struct TrackerSample: Sendable {
    enum Event: String, Sendable { case start, pause, stop }
    struct Decision: Sendable {
        let watched: Bool
        let progress: Double
        let fromTrial: Bool
    }
    private static let watchedAtPermille = 900
    let event: Event
    let position: Double
    let duration: Double

    init(_ event: Event, position: Double, duration: Double) {
        self.event = event
        self.position = position
        self.duration = duration
    }

    var progress: Double {
        guard position.isFinite, duration.isFinite, duration > 0 else { return 0 }
        return min(max(position / duration * 100, 0), 100)
    }
    var watched: Bool { event == .stop && progress >= Double(Self.watchedAtPermille) / 10 }

    func decision(resolve: ([String: Any]) -> Data?) -> Decision {
        let host = Decision(watched: watched, progress: progress, fromTrial: false)
        func milliseconds(_ seconds: Double) -> UInt64? {
            guard seconds.isFinite, seconds >= 0,
                  let ms = UInt64(exactly: (seconds * 1_000).rounded(.down)), ms <= UInt64.max / 1_000 else { return nil }
            return ms
        }
        guard let positionMs = milliseconds(position), let durationMs = milliseconds(duration), durationMs > 0 else {
            return host
        }
        let permille = min(positionMs * 1_000 / durationMs, 1_000)
        // Never let clock rounding change whether a watch was completed.
        guard event != .stop || watched == (permille >= Self.watchedAtPermille),
              let data = resolve(["event": event.rawValue, "positionMs": positionMs, "durationMs": durationMs,
                                  "watchedAtPermille": Self.watchedAtPermille]),
              let reply = try? OwnerHistoryExactJSON.Object(data),
              reply.fields.count == (event == .stop ? 3 : 2),
              (try? reply.text("action")) == event.rawValue,
              reply["progressPermille"] == Data(String(permille).utf8)
        else { return host }
        if event == .stop, reply["watched"] != Data(String(watched).utf8) { return host }
        // Keep the exact percentage for the wire. Rounding a seek to a permille can change its meaning.
        return Decision(watched: reply["watched"] == Data("true".utf8), progress: progress, fromTrial: true)
    }
}
