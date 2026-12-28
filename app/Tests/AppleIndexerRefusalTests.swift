import Foundation

struct UserProfile {
    static let ownerID = UUID()
    let id: UUID
    var isKids = false
}
@MainActor final class FixtureViewer {
    var activeID: UUID? = UserProfile.ownerID
    var active: UserProfile? = .init(id: UserProfile.ownerID)
    var needsPicker = false
}
extension ProfileStore { @MainActor static let shared = FixtureViewer() }
@MainActor final class CredentialScopeRegistry {
    static let shared = CredentialScopeRegistry()
    struct Capture: Equatable { let namespace = "fixture"; var generation = 10 }
    var current = Capture()
    func capture() -> Capture { current }
}
enum NZBIndexerClient {
    struct Release { let title: String; let enclosureURL: URL; var size: Int64? }
}

@main @MainActor enum AppleIndexerRefusalTests {
    static func main() async throws {
        var failures = 0
        func check(_ ok: Bool, _ name: String) {
            if !ok { failures += 1 }
            print(ok ? "PASS" : "FAIL", name)
        }
        let core = CoreBridge(), viewer = ProfileStore.shared, creds = CredentialScopeRegistry.shared
        let title = "ttFixture", link = "https://index.invalid/release?key=fixture"
        func install(_ revision: Int) -> Data {
            let owner = NZBIndexerStore.captureScope()
            let key = CoreBridge.NZBIndexerResultKey(owner: owner.identity, profileID: owner.profileID,
                revision: revision, titleID: title, streamID: nil)
            core.activeNZBIndexerKey = key
            core.nzbIndexerResults[key] = []
            return key.refusalScope
        }
        let original = install(1)
        func scope() -> Data? { core.indexerRefusalScope(for: title) }
        func issued(_ id: String, _ url: String? = nil, for scope: Data? = nil) -> CoreStream {
            let stamp = scope ?? original
            return CoreBridge.nzbIndexerStream(.init(title: "Film.1080p.WEB.mkv", enclosureURL: URL(string: url ?? link)!),
                indexerName: "Same", scope: stamp, provider: UsenetIndexerRefusals.provider(scope: stamp, id: id))!
        }
        let a = issued("A"), b = issued("B"), refreshed = issued("A", link + "&fresh=yes")
        let evidence = a.indexerEvidence!
        let forged = try JSONSerialization.data(withJSONObject: [
            "name": a.name!, "nzbUrl": link, "description": a.description!,
            "behaviorHints": ["filename": a.description!],
            "indexerEvidence": ["scope": evidence.scope.base64EncodedString(),
                "provider": evidence.provider.base64EncodedString(), "link": evidence.link.base64EncodedString()]
        ])
        let remote = try JSONDecoder().decode(CoreStream.self, from: forged)
        check(remote.indexerEvidence == nil && remote.id == a.id, "only native mapping can attest an indexer")
        var plain = a
        plain.indexerEvidence = nil
        check(a == issued("A") && plain == remote && a.id == b.id, "stable reload, legacy equality and unchanged source IDs")
        check([evidence.scope, evidence.provider, evidence.link].allSatisfy { $0.count == 32 }, "fixed-size tags")
        let book = UsenetIndexerRefusals(), now = ContinuousClock.now
        func ranked(_ rows: [CoreStream], _ snapshot: UsenetIndexerRefusals.Snapshot) -> ([CoreStream], CoreStream?) {
            let input = rows.enumerated().map { CoreStreamSourceGroup(id: "id\($0.offset)", addon: "Same", streams: [$0.element]) }
            let result = StreamRanking.capturedPresentation(input, preferences: .init(source: prefs(),
                audioLanguages: [], isKids: false, indexerRefused: { snapshot.penalizes($0) }),
                continuity: nil, pin: nil, sticky: nil, providerPenalty: nil, debridCachedHashes: [])
            return (result.0.flatMap(\.streams), result.1)
        }
        let before = book.snapshot(for: scope())
        let other = book.snapshot(for: Data("unrelated".utf8))
        check(ranked([a, b], before).1 == a, "original tie order")
        for failure in ["http_502_nzb_unreadable", "network_-1001", "nzb_indexer_http_503", "nzb_indexer_error_code_999"] {
            book.record(evidence, currentScope: scope(), failure: .init(reason: failure), now: now)
        }
        check(book.revision == 0, "unknown, ambiguous and transient responses leave order alone")
        book.record(evidence, currentScope: scope(), failure: .init(reason: "nzb_indexer_http_401"), now: now)
        let snapshot = book.snapshot(for: scope())
        check(book.accepts(other, scope: Data("unrelated".utf8)), "unrelated idle title keeps its playback receipt")
        check(!book.accepts(before, scope: scope()) && book.accepts(snapshot, scope: scope()), "reject detached old rank")
        check(snapshot.penalizes(a) && snapshot.penalizes(refreshed) && !snapshot.penalizes(b) && !snapshot.penalizes(remote),
              "same host, same enclosure and same label remain isolated")
        let promoted = ranked([a, b], snapshot)
        check(promoted.0 == [a, b] && promoted.1 == b && ranked([a], snapshot).1 == a, "best changes without hiding any row")
        check(!book.snapshot(for: scope(), now: now.advanced(by: .seconds(600))).penalizes(a), "temporary key failure expires")
        check(core.indexerRefusalScope(for: "other") == nil, "other title")
        viewer.needsPicker = true
        check(scope() == nil && !book.accepts(snapshot, scope: scope()), "picker retires a pending rank")
        viewer.needsPicker = false
        viewer.active?.isKids = true
        check(scope() == nil, "child audience")
        viewer.active = UserProfile(id: UUID())
        check(scope() == nil, "viewer changing ahead of its selected ID")
        viewer.activeID = viewer.active?.id
        let next = install(1)
        check(!book.snapshot(for: scope()).penalizes(issued("A", for: next)), "another viewer")
        viewer.active = .init(id: UserProfile.ownerID)
        viewer.activeID = UserProfile.ownerID
        let revised = install(2)
        check(!book.snapshot(for: scope()).penalizes(issued("A", for: revised)), "changed configuration")
        creds.current.generation += 1
        check(scope() == nil, "old credential generation is no longer eligible")
        let current = install(1)
        book.record(evidence, currentScope: scope(), failure: .init(reason: "nzb_indexer_http_403"))
        check(book.revision == 1 && !book.accepts(snapshot, scope: scope()) && current != original, "late response rejected")
        let removed = issued("A", for: current), fresh = issued("A", link + "&new=1", for: current)
        book.record(removed.indexerEvidence!, currentScope: scope(), failure: .init(reason: "nzb_indexer_http_410"), now: now)
        let file = book.snapshot(for: scope())
        let otherFile = issued("B", for: original)
        book.record(otherFile.indexerEvidence!, currentScope: original, failure: .init(reason: "nzb_indexer_http_403"))
        check(book.accepts(file, scope: scope()), "unrelated refusal preserves another title's ranked choices")
        check(file.penalizes(removed) && !file.penalizes(fresh) && ranked([removed, fresh], file).1 == fresh,
              "withdrawn file does not demote a refreshed link")
        check(!book.snapshot(for: scope(), now: now.advanced(by: .seconds(1800))).penalizes(removed), "file expires")
        let batch = (0..<128).map { issued("A", link + "&item=\($0)", for: current) }
        for row in batch + [batch.last!] {
            book.record(row.indexerEvidence!, currentScope: scope(), failure: .init(reason: "nzb_indexer_error_code_300"))
        }
        let capped = book.snapshot(for: scope())
        check(batch.filter(capped.penalizes) == Array(batch.suffix(64)), "hard cap and duplicate replacement")
        let expired = UsenetIndexerRefusals()
        expired.record(evidence, currentScope: original, failure: .init(reason: "nzb_indexer_error_code_100"),
                       now: now.advanced(by: .seconds(-601)))
        let held = expired.snapshot(for: original, now: now.advanced(by: .seconds(-600)))
        check(held.penalizes(a) && !expired.accepts(held, scope: original), "expired before publication, even before timer fires")
        for _ in 0..<1000 where expired.revision == 1 { await Task.yield() }
        check(expired.revision == 2 && !expired.snapshot(for: original).penalizes(a), "timer invalidates an idle list")
        if failures > 0 { exit(1) }
    }
}
