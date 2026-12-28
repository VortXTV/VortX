import Foundation
import SwiftUI

/// Only the owner, cache and verdict seams are synthetic. Use the same rows, index,
/// projection and controls as detail, without starting a lookup or a player.
@MainActor private final class Cache {
    let confirmedCacheSnapshot = (capture: CredentialScopeRegistry.shared.capture(),
                                  usenetURLs: Set(["https://files.invalid/cache"]))
}
@MainActor private final class RefusalSource {
    func indexerRefusalScope(for title: String) -> Data? { title == "title" ? Data([1]) : nil }
}
enum UsenetReleaseMemory {
    struct Snapshot { let releaseOutcomes = true }
    enum Verdict { case played, opened, dead }
    static let shared = Snapshot()
}
extension UsenetReleaseMemory.Snapshot {
    func snapshot() -> Self { self }
}
enum StreamRanking {
    static func releaseVerdict(_ stream: CoreStream, in _: UsenetReleaseMemory.Snapshot) -> UsenetReleaseMemory.Verdict? {
        stream.name == "Played" ? .played : nil
    }
}
enum UsenetIndexerRefusals {
    static let shared = Snapshot()
    struct Snapshot {
        func snapshot(for _: Data) -> Self { self }
        func penalizes(_ stream: CoreStream) -> Bool { stream.name == "Refused" }
    }
}

@MainActor final class SourceListModel: ObservableObject {
    fileprivate var core: RefusalSource? = RefusalSource()
    fileprivate var debridCache: Cache? = Cache()
    var context = (isKids: false, metaId: "title")
    var quickFilterSession = SourceQuickFilterPolicy.Session()
    var quickFilterProfileID: UUID? = UserProfile.ownerID
    var quickFilterCacheCapture: CredentialScopeRegistry.Capture? = CredentialScopeRegistry.shared.capture()
    var orderedIndexerRows: [SourceQuickFilterPolicy.Group]?
    @Published var nzbOrder = NZBDisplayOrder.original { didSet { orderedIndexerRows = nil } }
    // ORDER_PROJECTION
}

@main @MainActor private enum AppleIndexerOrderTests {
    static func main() throws {
        var failures = 0
        func check(_ ok: Bool, _ label: String) {
            if !ok { failures += 1 }
            print(ok ? "PASS" : "FAIL", label)
        }
        func stream(_ title: String, _ path: String, _ size: Int64?, _ scope: UInt8 = 1) throws -> CoreStream {
            let data = try JSONEncoder().encode(["name": title, "nzbUrl": "https://files.invalid/" + path])
            var value = try JSONDecoder().decode(CoreStream.self, from: data)
            value.indexerEvidence = .init(scope: Data([scope]), provider: Data([8]), link: Data(path.utf8), bytes: size)
            return value
        }
        ProfileStore.shared.activeID = UserProfile.ownerID
        let provider = try [stream("Unknown", "a", nil), stream("Refused", "b", 30),
                            stream("Played", "c", 100), stream("Cached", "cache", 30)]
        let groups = SourceQuickFilterPolicy.Index(groups: [
            .init(id: "addon", addon: "A", streams: provider),
            .init(id: "nzbindexer:saved", addon: "B", streams: provider),
            .init(id: "nzbindexer:stale", addon: "C", streams: [try stream("Old", "old", 1, 2), provider[2]])
        ], reportedTags: { _ in [] }).groups
        let model = SourceListModel()
        func projected(_ mode: NZBDisplayOrder) -> [SourceQuickFilterPolicy.Group] {
            model.nzbOrder = mode
            return model.applyingIndexerOrder(to: groups)
        }
        check(projected(.original) == groups, "opening detail keeps the current add-on list")
        let ordered = projected(.largest)
        check(ordered.map(\.id) == groups.map(\.id) && ordered.map(\.rows) == groups.map(\.rows)
              && ordered.map(\.group) == groups.map(\.group), "provider slots, Watch candidates and ranked rows unchanged")
        check(ordered[0] == groups[0] && ordered[2] == groups[2], "non-indexer and old-account groups remain untouched")
        let ids = groups[1].addonRows.map(\.id)
        check(ordered[1].addonRows.map(\.id) == [ids[2], ids[1], ids[3], ids[0]], "stable occurrences within the current direct provider")
        check(projected(.availability)[1].addonRows.map(\.id) == [ids[3], ids[0], ids[2], ids[1]],
              "only confirmed cache moves first and provider refusal moves last")
        check(projected(.status)[1].addonRows.map(\.id) == [ids[2], ids[0], ids[3], ids[1]], "local verdicts determine status")
        model.context.isKids = true
        check(model.applyingIndexerOrder(to: groups) == groups, "kids cannot reuse the adult projection")
        model.context.isKids = false
        CredentialScopeRegistry.shared.generation += 1
        check(model.applyingIndexerOrder(to: groups) == groups, "a changed owner cannot reuse the prior cache")
        if failures != 0 { exit(1) }
    }
}
