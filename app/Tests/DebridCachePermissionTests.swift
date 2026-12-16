import Foundation

// Only provider I/O and surrounding app state are fixtures. The installed selections,
// effective permission intersection, digest and observable cache are production code.
enum DebridService: String, CaseIterable { case torBox, premiumize; var poolProviderTag: String { rawValue } }
struct CoreStream {
    let installedServiceID: UUID
    var infoHash: String?
    var usenetURLs: [String] = []
    var usenetKnownHash: String?
    var isTorrent: Bool { infoHash != nil }
    var isUsenet: Bool { !usenetURLs.isEmpty }
}
struct CoreStreamSourceGroup { let streams: [CoreStream] }
@MainActor enum FixtureSettings { static var slots = ["a": ["torBox"], "b": ["premiumize"]] }
@MainActor struct CredentialScopeRegistry {
    typealias Capture = Int
    static let shared = Self()
    func capture() -> Int { 1 }
    func isCurrent(_ value: Int) -> Bool { value == 1 }
}
struct DebridProviderEvidence {}
struct UsenetLocalResolver {
    let credential = 1
    static func captureNativeOwner() -> Self { Self() }
}
struct DebridProviderSnapshot {
    let hashes: Set<String>
    let tags: [String: String]
    let revision: UInt64
    let owner: UsenetLocalResolver
    func evidence(for stream: CoreStream) -> DebridProviderEvidence? { nil }
}
@MainActor struct DebridKeys { static let shared = Self(); let revision: UInt64 = 1 }
@MainActor final class DebridCoordinator {
    static let shared = DebridCoordinator()
    typealias Hit = (service: DebridService, files: [DebridFile])
    enum Result<T> { case success(T), failure }
    var fails = false
    var torrent: [Set<String>] = []
    var usenet: [Set<String>] = []
    func cacheCheck(permissions: InstalledServiceBatch) async -> Result<[String: Hit]> {
        let requested = permissions.hashes(for: .torBox)
        torrent.append(requested)
        let movie = DebridFile(id: 1, name: "file.mkv", shortName: "file.mkv", size: 10, mimetype: nil)
        return fails ? .failure : .success(Dictionary(uniqueKeysWithValues: requested.map {
            ($0, (service: .torBox, files: [movie]))
        }))
    }
    func usenetCacheCheck(permissions: InstalledServiceBatch) async -> Result<Set<String>> {
        let requested = permissions.hashes(for: .torBox)
        usenet.append(requested)
        return fails ? .failure : .success(requested)
    }
}

@main @MainActor enum DebridCachePermissionTests {
    static var failures = 0
    static func check(_ ok: Bool, _ name: String) {
        print("\(ok ? "PASS" : "FAIL") \(name)")
        if !ok { failures += 1 }
    }
    static func main() async {
        let originA = InstalledDebridAccess.shared.bind(slot: "a", current: { true }).id
        let originB = InstalledDebridAccess.shared.bind(slot: "b", current: { true }).id
        let x = String(repeating: "a", count: 40), y = String(repeating: "b", count: 40)
        let kept = String(repeating: "c", count: 40)
        let known = String(repeating: "d", count: 32)
        let url = "https://example.invalid/x", other = "https://example.invalid/y"
        let stable = "https://example.invalid/stable"
        let base = [
            CoreStream(installedServiceID: originA, infoHash: x),
            CoreStream(installedServiceID: originB, infoHash: y),
            CoreStream(installedServiceID: originA, infoHash: kept),
            CoreStream(installedServiceID: originA, usenetURLs: [url], usenetKnownHash: known),
            CoreStream(installedServiceID: originB, usenetURLs: [other]),
            CoreStream(installedServiceID: originA, usenetURLs: [stable])
        ]
        let cache = DebridCacheAwareness(), io = DebridCoordinator.shared
        func settle() async {
            for _ in 0..<15 { await Task.yield() }
        }
        func refresh(_ streams: [CoreStream]) { cache.refresh(from: [.init(streams: streams)]) }
        var observations = [Set<String>]()
        cache.observeFileHits = { hits in
            observations.append(Set(hits.keys))
            check(hits.values.allSatisfy { $0.service == .torBox && $0.files.count == 1 && $0.files.first?.isVideo == true },
                  "the cache forwards the service and file supplied by the fixture")
        }
        refresh(base); await settle()
        check(observations == [[x, kept]], "only the two admitted hashes reach the file observer")
        check(cache.cachedHashes == [x, kept] && cache.cachedUsenetURLs == [url, stable], "initial owner-bound hits")
        check(cache.confirmedService(for: CoreStream(installedServiceID: originB, infoHash: x)) == nil
              && cache.confirmedService(for: CoreStream(installedServiceID: originB, usenetURLs: [url])) == nil,
              "a new row cannot borrow a cached service before its partial page refreshes")
        io.fails = true
        refresh(base + [CoreStream(installedServiceID: originB, infoHash: x),
                        CoreStream(installedServiceID: originB, usenetURLs: [url])])
        check(cache.cachedHashes == [kept] && cache.cachedProviderByHash.keys.sorted() == [kept]
              && cache.cachedUsenetURLs == [stable], "narrowed rows clear before the provider call, preserving unrelated hits")
        await settle()
        let stableDigest = TorBoxUsenetResolver.identifier(forNzbURL: stable)
        check(io.torrent.last == [kept] && io.usenet.last == [stableDigest],
              "a conflicting link cannot use its provider digest as an alternate permission")
        check(cache.confirmedService(for: base[0]) == nil && cache.confirmedService(for: base[3]) == nil
              && cache.providerSnapshot.tags[x] == nil, "failed retry leaves both restricted rows unpublished")
        check(observations == [[x, kept]], "a failed retry cannot publish file evidence")
        refresh(base)
        check(cache.cachedHashes == [kept] && cache.cachedUsenetURLs == [stable],
              "reverting a page cannot resurrect old hits without new confirmation")
        io.fails = false
        await settle()
        check(io.usenet.count == 3 && io.torrent.count == 3 && cache.cachedHashes == [x, kept]
              && cache.cachedUsenetURLs == [url, stable], "reverted shape gets a fresh check after failure")
        refresh(base + [CoreStream(installedServiceID: originB, usenetURLs: [other], usenetKnownHash: known)])
        await settle()
        check(io.usenet.last == [stableDigest] && cache.cachedUsenetURLs == [stable],
              "a conflicting provider digest cannot escape through its URL-derived alias")
        if failures > 0 { exit(1) }
    }
}
