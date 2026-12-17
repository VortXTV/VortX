import Foundation

/// One device-local observation. The only persisted values are the six bytes below.
/// A missing close can mean an interruption, a forced quit or an app still running.
@MainActor
final class RecentPlayback {
    static let shared = RecentPlayback()
    enum Event { case begin, load, started, failed, closed }

    struct Summary: Sendable, Equatable {
        enum Stage: UInt8, Sendable {
            case opening = 1, started, failedToStart, interrupted, closedDuringStart, closed
        }
        var stage: Stage = .opening
        // Quarter seconds, capped at one minute. Never record a position or watch duration.
        var first: UInt8?
        var latest: UInt8?
        var reloads: UInt8 = 0
        var failures: UInt8 = 0

        var description: String {
            let status: String
            switch stage {
            case .opening: status = "The last recorded step was loading."
            case .started: status = "Playback started. No closing event was recorded."
            case .failedToStart: status = "The last load failed before playback started."
            case .interrupted: status = "The player reported an error after playback started."
            case .closedDuringStart: status = "The player closed while loading."
            case .closed: status = "The player closed after playback started."
            }
            func seconds(_ value: UInt8) -> String {
                value == 240 ? "60 s or more" : String(format: "%.2f s", Double(value) / 4)
            }
            func count(_ value: UInt8) -> String { value == 9 ? "9+" : String(value) }
            var lines = [status]
            if let first { lines.append("Time to first playback  \(seconds(first))") }
            if let latest, first == nil || reloads > 0 { lines.append("Last load  \(seconds(latest))") }
            if reloads > 0 { lines.append("Additional loads  \(count(reloads))") }
            if failures > 0 { lines.append("Player errors  \(count(failures))") }
            return lines.joined(separator: "\n")
        }

        fileprivate var bytes: Data {
            Data([1, stage.rawValue, first ?? 255, latest ?? 255, reloads, failures])
        }
        fileprivate static func decode(_ data: Data) -> Self? {
            guard data.count == 6, data[0] == 1, let stage = Stage(rawValue: data[1]),
                  [data[2], data[3]].allSatisfy({ $0 <= 240 || $0 == 255 }),
                  data[4] <= 9, data[5] <= 9 else { return nil }
            return .init(stage: stage, first: data[2] == 255 ? nil : data[2],
                         latest: data[3] == 255 ? nil : data[3], reloads: data[4], failures: data[5])
        }
    }

    struct Snapshot: Sendable {
        let value: Summary
        fileprivate let revision: UInt64
        let expires: Date
    }

    private let queue = DispatchQueue(label: "tv.vortx.recent-playback", qos: .utility)
    private let file: URL?
    private var revision: UInt64 = 0
    private var retired = false
    private var owner: UUID?
    private var summary = Summary()
    private var began = 0.0
    private var opened = 0.0

    init(file: URL? = nil) { self.file = file }

    /// At a durable owner boundary, drain pending writes before the next account can claim the device.
    /// Playback milestones and Tools never need to wait synchronously for this queue.
    func retire() {
        revision &+= 1
        owner = nil
        retired = true
        queue.sync { [file] in
            if let url = Self.cache(file) { try? FileManager.default.removeItem(at: url) }
        }
    }

    /// Only fullscreen player milestones reach this method. Never called for clock ticks or seeks.
    func record(_ event: Event, screen: UUID, now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        guard now.isFinite, event == .begin || owner == screen else { return }
        func units(since start: TimeInterval) -> UInt8 {
            UInt8((min(60, max(0, now - start)) * 4).rounded())
        }
        switch event {
        case .begin:
            guard screen != owner else { return }
            retired = false
            owner = screen
            began = now
            opened = now
            summary = Summary()
        case .load:
            opened = now
            summary.stage = .opening
            summary.latest = nil
            summary.reloads = min(9, summary.reloads + 1)
        case .started:
            guard summary.stage != .started else { return }
            summary.stage = .started
            if summary.first == nil { summary.first = units(since: began) }
            summary.latest = units(since: opened)
        case .failed:
            guard summary.stage == .opening || summary.stage == .started else { return }
            summary.stage = summary.stage == .started ? .interrupted : .failedToStart
            if summary.latest == nil { summary.latest = units(since: opened) }
            summary.failures = min(9, summary.failures + 1)
        case .closed:
            owner = nil
            switch summary.stage {
            case .opening:
                summary.stage = .closedDuringStart
                summary.latest = units(since: opened)
            case .started: summary.stage = .closed
            default: return // Dismissing an error must not erase its reason.
            }
        }
        revision &+= 1
        queue.async { [file, summary] in
            guard let url = Self.cache(file) else { return }
            try? summary.bytes.write(to: url, options: .atomic)
        }
    }

    private nonisolated static func cache(_ file: URL?) -> URL? {
        if let file { return file }
        guard let app = Bundle.main.bundleIdentifier else { return nil }
        return FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first?
            .appendingPathComponent(app + ".recent-playback.bin")
    }

    /// Check file metadata on launch without decoding playback information before the user asks.
    func removeExpired() {
        queue.async { [file] in
            if let url = Self.cache(file) { _ = Self.expiry(of: url) }
        }
    }

    private nonisolated static func expiry(of url: URL) -> Date? {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              attributes[.type] as? FileAttributeType == .typeRegular else { return nil }
        let now = Date()
        guard (attributes[.size] as? NSNumber)?.intValue == 6,
              let date = attributes[.modificationDate] as? Date,
              date <= now, now.timeIntervalSince(date) < 86_400 else {
            try? FileManager.default.removeItem(at: url)
            return nil
        }
        return date.addingTimeInterval(86_400)
    }

    func read() async -> Snapshot? {
        let expected = revision
        let result: Snapshot? = await withCheckedContinuation { continuation in
            queue.async { [file] in
                guard let url = Self.cache(file), let expiry = Self.expiry(of: url) else {
                    continuation.resume(returning: nil)
                    return
                }
                guard let data = try? Data(contentsOf: url), let value = Summary.decode(data) else {
                    try? FileManager.default.removeItem(at: url)
                    continuation.resume(returning: nil)
                    return
                }
                continuation.resume(returning: Snapshot(value: value, revision: expected, expires: expiry))
            }
        }
        guard expected == revision, !retired, revision == 0 || result?.value == summary else { return nil }
        return result
    }

    /// A stale Tools card cannot erase a newer playback or a currently mounted session.
    func clear(_ snapshot: Snapshot) async -> Bool {
        guard owner == nil, snapshot.revision == revision else { return false }
        revision &+= 1
        return await withCheckedContinuation { continuation in
            queue.async { [file] in
                guard let url = Self.cache(file) else { continuation.resume(returning: false); return }
                do {
                    try FileManager.default.removeItem(at: url)
                    continuation.resume(returning: true)
                } catch { continuation.resume(returning: false) }
            }
        }
    }
}
