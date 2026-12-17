import CryptoKit
import Foundation

/// A device-only opt-in. Each record is a witness for a native progress point, never authority to play a URL.
@MainActor
final class ServerEditionHistory {
    struct Point: Codable, Equatable, Sendable {
        let offset, duration, updated: UInt64
        var valid: Bool { offset > 0 && offset < duration && updated > 0 }
    }

    struct Ticket: Equatable, Sendable {
        let viewer, video, edition: String
        let grant: UUID
    }

    enum Preference: Equatable { case none, match(Int), unavailable }

    private struct Receipt: Codable {
        let key, edition: String
        let point: Point
    }

    private struct State: Codable {
        let grant: UUID
        var receipts: [Receipt]
    }

    private let directory: URL
    private var cache: [String: State] = [:]

    init(directory: URL) { self.directory = directory }

    static func viewer(account: String, profile: String) -> String {
        digest(["viewer-v1", account, profile])
    }

    static func video(type: String, library: String, id: String, season: Int?, episode: Int?) -> String {
        digest(["video-v1", type, library, id, season.map(String.init) ?? "", episode.map(String.init) ?? ""])
    }

    private static func digest(_ fields: [String]) -> String {
        var hash = SHA256()
        for value in fields { hash.update(data: Data("\(value.utf8.count):\(value)".utf8)) }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private static func valid(_ digest: String) -> Bool {
        digest.utf8.count == 64 && digest.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    private func state(_ viewer: String) -> State? {
        if let cached = cache[viewer] { return cached }
        guard Self.valid(viewer) else { return nil }
        let url = directory.appendingPathComponent(viewer)
        guard let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize, size <= 32768,
              let data = try? Data(contentsOf: url), let value = try? JSONDecoder().decode(State.self, from: data),
              value.receipts.count <= 64, Set(value.receipts.map(\.key)).count == value.receipts.count,
              value.receipts.allSatisfy({ Self.valid($0.key) && Self.valid($0.edition) && $0.point.valid })
        else { return nil }
        cache[viewer] = value
        return value
    }

    private func write(_ state: State?, viewer: String) -> Bool {
        guard Self.valid(viewer) else { return false }
        let url = directory.appendingPathComponent(viewer)
        do {
            if let state {
                var local = directory
                try FileManager.default.createDirectory(at: local, withIntermediateDirectories: true)
                var attributes = URLResourceValues()
                attributes.isExcludedFromBackup = true
                try local.setResourceValues(attributes)
                try JSONEncoder().encode(state).write(to: url, options: .atomic)
            } else if FileManager.default.fileExists(atPath: url.path) {
                try FileManager.default.removeItem(at: url)
            }
            cache[viewer] = state
            return true
        } catch { return false }
    }

    func grant(for viewer: String) -> UUID? { state(viewer)?.grant }

    func setEnabled(_ enabled: Bool, for viewer: String) -> Bool {
        write(enabled ? State(grant: UUID(), receipts: []) : nil, viewer: viewer)
    }

    func ticket(viewer: String, video: String, file: String) -> Ticket? {
        guard Self.valid(video), Self.valid(file), let grant = grant(for: viewer) else { return nil }
        let edition = Self.digest(["edition-v1", viewer, video, grant.uuidString, file])
        return Ticket(viewer: viewer, video: video, edition: edition, grant: grant)
    }

    func preferred(viewer: String, video: String, files: [String?]) -> Preference {
        guard let previous = state(viewer)?.receipts.first(where: { $0.key == video }) else { return .none }
        let indices = files.indices.filter { index in
            guard let file = files[index] else { return false }
            return ticket(viewer: viewer, video: video, file: file)?.edition == previous.edition
        }
        return indices.count == 1 ? .match(indices[0]) : .unavailable
    }

    func saved(_ ticket: Ticket) -> Point? {
        guard let value = state(ticket.viewer), value.grant == ticket.grant else { return nil }
        return value.receipts.first { $0.key == ticket.video && $0.edition == ticket.edition }?.point
    }

    /// Only a newer native publication for this tick can replace the prior file.
    @discardableResult
    func record(_ ticket: Ticket, position: UInt64, duration: UInt64, before: UInt64, point: Point?) -> Bool {
        guard var value = state(ticket.viewer), value.grant == ticket.grant else { return false }
        let prior = value.receipts.first { $0.key == ticket.video }?.point.updated ?? 0
        if let point {
            guard point.valid, point.updated > before, point.updated > prior,
                  point.offset == position, point.duration == duration else { return false }
            value.receipts.removeAll { $0.key == ticket.video }
            value.receipts.insert(Receipt(key: ticket.video, edition: ticket.edition, point: point), at: 0)
            value.receipts = Array(value.receipts.prefix(64))
            return write(value, viewer: ticket.viewer)
        }
        if prior > 0 && prior <= before {
            value.receipts.removeAll { $0.key == ticket.video }
            _ = write(value, viewer: ticket.viewer)
        }
        return false
    }
}
