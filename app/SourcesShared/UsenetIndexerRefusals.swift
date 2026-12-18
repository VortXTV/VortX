import CryptoKit
import Foundation

/// Only native search results carry an identity. Fixed-size, process-local tags let us
/// compare them without retaining an endpoint, key, enclosure, title or profile name.
@MainActor final class UsenetIndexerRefusals {
    static let shared = UsenetIndexerRefusals()
    static let didChange = Notification.Name("UsenetIndexerRefusals.didChange")

    /// Only for the existing playback diagnostic. History never keys entries by host.
    nonisolated static func host(ofNZB url: String) -> String? {
        guard let host = URL(string: url)?.host?.lowercased(), !host.isEmpty else { return nil }
        return host
    }

    private nonisolated static let key = SymmetricKey(size: .bits256)
    private nonisolated static func tag(_ parts: Data...) -> Data {
        var mac = HMAC<SHA256>(key: key)
        for part in parts {
            withUnsafeBytes(of: UInt64(part.count).bigEndian) { mac.update(data: Data($0)) }
            mac.update(data: part)
        }
        return Data(mac.finalize())
    }

    nonisolated static func scope(owner: String, profile: UUID, revision: Int, title: String) -> Data {
        tag(Data(owner.utf8), Data(profile.uuidString.utf8), Data(String(revision).utf8), Data(title.utf8))
    }
    nonisolated static func provider(scope: Data, id: String) -> Data {
        tag(scope, Data(id.utf8))
    }
    nonisolated static func evidence(scope: Data, provider: Data, link: String) -> CoreStream.IndexerEvidence {
        .init(scope: scope, provider: provider, link: tag(provider, Data(link.utf8)))
    }

    struct Snapshot: Sendable, Equatable {
        fileprivate var scope: Data?
        fileprivate var providers: Set<Data> = []
        fileprivate var links: Set<Data> = []
        func penalizes(_ stream: CoreStream) -> Bool {
            guard let row = stream.indexerEvidence, row.scope == scope else { return false }
            return providers.contains(row.provider) || links.contains(row.link)
        }
    }

    private struct Entry {
        let scope: Data
        let target: Data
        let linkOnly: Bool
        let until: ContinuousClock.Instant
    }
    private var entries: [Entry] = []
    private var expiry: Task<Void, Never>?
    private(set) var revision: UInt64 = 0

    /// A rejected key or a quota is temporary for this indexer and title. A withdrawn
    /// enclosure says nothing about a different release or a refreshed signed URL.
    func record(_ row: CoreStream.IndexerEvidence, currentScope: Data?, failure: UsenetLocalFailure,
                now: ContinuousClock.Instant = .now) {
        guard row.scope == currentScope, case .indexerRefused(let code, let status) = failure else { return }
        let linkOnly: Bool
        if [100, 101, 102, 500, 501, 910].contains(code) || [401, 403, 429].contains(status) {
            linkOnly = false
        } else if code == 300 || [404, 410].contains(status) {
            linkOnly = true
        } else {
            return
        }
        let target = linkOnly ? row.link : row.provider
        entries.removeAll { $0.until <= now || $0.target == target }
        if entries.count >= 64 { entries.removeFirst() }
        entries.append(Entry(scope: row.scope, target: target, linkOnly: linkOnly,
                             until: now.advanced(by: .seconds(linkOnly ? 1800 : 600))))
        changed()
    }

    func snapshot(for scope: @autoclosure () -> Data?, now: ContinuousClock.Instant = .now) -> Snapshot {
        var result = Snapshot()
        guard !entries.isEmpty, let current = scope() else { return result }
        for entry in entries where entry.scope == current && entry.until > now {
            result.scope = current
            if entry.linkOnly { result.links.insert(entry.target) } else { result.providers.insert(entry.target) }
        }
        return result
    }

    func accepts(_ snapshot: Snapshot, scope: @autoclosure () -> Data?) -> Bool {
        snapshot == self.snapshot(for: scope())
    }

    private func changed() {
        revision &+= 1
        expiry?.cancel()
        if let earliest = entries.map(\.until).min() {
            expiry = Task { [weak self] in
                do { try await Task.sleep(until: earliest, clock: .continuous) } catch { return }
                guard !Task.isCancelled, let self else { return }
                let now = ContinuousClock.now
                entries.removeAll { $0.until <= now }
                changed()
            }
        }
        NotificationCenter.default.post(name: Self.didChange, object: nil)
    }
}
