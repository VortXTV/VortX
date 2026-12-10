import Foundation

/// After an indexer refuses to hand over an NZB (a download limit, an API key problem, a removed release), that
/// indexer's rows for the same title rank below other indexers' rows for the rest of the local day. A demotion,
/// never a filter: a refused indexer still plays when nothing else answers.
///
/// Process memory only: never persisted, synced, backed up or logged. Only the NZB link's host is kept, never
/// the link itself, which carries the indexer API key.
final class UsenetIndexerRefusals: @unchecked Sendable {
    static let shared = UsenetIndexerRefusals()
    /// Source-list group IDs of the viewer's own Newznab indexers (`CoreBridge` names them `nzbindexer:<id>`).
    static let indexerGroupPrefix = "nzbindexer:"
    private static let pruneThreshold = 64

    private struct Key: Hashable { let host: String; let titleID: String }
    private let lock = NSLock()
    private var refusals: [Key: Date] = [:]
    private let calendar: Calendar

    init(calendar: Calendar = .current) { self.calendar = calendar }

    /// The NZB link's host, lowercased. Never its path or query.
    static func host(ofNZB url: String) -> String? {
        guard let host = URL(string: url)?.host?.lowercased(), !host.isEmpty else { return nil }
        return host
    }

    func noteRefusal(nzbURL: String, titleID: String, now: Date = Date()) {
        guard !titleID.isEmpty, let host = Self.host(ofNZB: nzbURL) else { return }
        lock.withLock {
            refusals[Key(host: host, titleID: titleID)] = now
            if refusals.count > Self.pruneThreshold {
                refusals = refusals.filter { calendar.isDate($0.value, inSameDayAs: now) }
            }
        }
    }

    /// Indexer hosts that refused an NZB for this title earlier today.
    func refusedHosts(titleID: String, now: Date = Date()) -> Set<String> {
        lock.withLock {
            Set(refusals.filter { $0.key.titleID == titleID && calendar.isDate($0.value, inSameDayAs: now) }
                .map(\.key.host))
        }
    }

    /// Lowercased names of the viewer's own indexer groups whose NZB links point at a refused host. Add-on groups
    /// are never included, even when they serve links from the same host.
    static func refusedIndexerNames(in groups: [(id: String, addon: String, nzbURLs: [String])],
                                    refusedHosts: Set<String>) -> Set<String> {
        guard !refusedHosts.isEmpty else { return [] }
        return Set(groups.filter { group in
            group.id.hasPrefix(indexerGroupPrefix)
                && group.nzbURLs.contains { host(ofNZB: $0).map(refusedHosts.contains) == true }
        }.map { $0.addon.lowercased() })
    }
}
