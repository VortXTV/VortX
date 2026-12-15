import Foundation

enum Keychain {
    enum Result: Equatable { case success, failure }
    enum Read: Equatable { case missing, failure, value(String) }
    struct Confirmed { let result: Read }
    nonisolated(unsafe) static private var slots = [String: String]()
    private static let lock = NSLock()
    nonisolated(unsafe) static private var blocked = false
    static func deny(_ value: Bool) { lock.withLock { blocked = value } }
    static func reset() { lock.withLock { slots.removeAll(); blocked = false } }
    static func snapshot() -> [String: String] { lock.withLock { slots } }
    static func confirmedRead(_ account: String, isCurrentOwner: () -> Bool) -> Confirmed? {
        guard isCurrentOwner() else { return nil }
        return lock.withLock { blocked ? nil : Confirmed(result: slots[account].map(Read.value) ?? .missing) }
    }
    static func compareAndSetConfirmed(_ expected: Confirmed, with replacement: String?,
                                       for account: String, isCurrentOwner: () -> Bool) -> Result {
        guard isCurrentOwner() else { return .failure }
        return lock.withLock {
            guard !blocked, (slots[account].map(Read.value) ?? .missing) == expected.result else { return .failure }
            slots[account] = replacement
            return .success
        }
    }
}

typealias CredentialScope = String
struct CredentialScopeRegistry {
    struct Capture: Sendable, Equatable {
        let namespace: String
        var scope: CredentialScope { namespace }
        var generation: UInt64 = 1
    }
    static let shared = Self()
    func capture() -> Capture { .init(namespace: "fixture") }
    func isCurrent(_ capture: Capture) -> Bool { capture.generation == 1 }
}

@MainActor final class ProfileStore {
    static let shared = ProfileStore()
    var activeID: UUID? = UUID()
}
@MainActor final class CoreBridge {
    static let shared = CoreBridge()
    var session = UUID()
}
struct PlaybackMutationTarget: Equatable, Sendable {
    let session: UUID
    @MainActor static func capture(core: CoreBridge) -> Self { .init(session: core.session) }
    @MainActor func stillOwnsCurrentContext(core: CoreBridge) -> Bool { session == core.session }
}

enum DebridProbe {
    static func log(_ category: String, _ detail: String) {}
    static func h8(_ raw: String) -> String { "-" }
    static func since(_ start: Date) -> Int { 0 }
}

enum DebridService: String, Sendable { case torBox, realDebrid, allDebrid, premiumize, other }
@MainActor final class DebridKeys {
    static let shared = DebridKeys()
    var revision: UInt64 = 7
    var credentialSnapshot: UInt64 { revision }
}
enum DebridPublicURLPolicy {
    static func playbackURL(from raw: String, failure: Error) async throws -> URL {
        guard let url = URL(string: raw), url.host == "fixture.invalid" else { throw failure }
        return url
    }
}
enum DebridHTTPSession { static func make() -> FixtureTransport { FixtureTransport.shared } }

actor FixtureTransport {
    static let shared = FixtureTransport()
    enum Mode { case cloud, cloudMoved, cloudQueued, cloudCachedPartial, cloudNoState, cloudZeroID, cloudBadHash,
                     cloudDuplicateID, cloudRejected, cloudEdited, cloudZeroFile, cloudNoSize, cloudReordered,
                     cloudSubtitle, cloudArchive, cloudDuplicateRow, cloudOversize, cloudMissingFlag, cloudRemoved, cloudEmpty,
                     owned, empty, wrongID, wrongHash, missingFlag, partial, contradiction, noFile,
                duplicateLink, duplicateAlias, hiddenAlias, featureSample, editions, zeroID,
                     badFile, ambiguous, auth, throttle, dropped, invisible, queued, missingHash, duplicate,
                     wrongEpisode, joinedWrongEpisode, mixedEpisode, staleBeforeSelect, staleBeforeLink, mismatchedSelection, wrongTransfer }
    var mode: Mode = .owned
    private var beforeReturn: (@MainActor @Sendable () -> Void)?
    func retireOnResponse(_ action: @escaping @MainActor @Sendable () -> Void) { beforeReturn = action }
    var creates = 0
    var links = 0
    var edits: [String] = []
    var isCurrent = true
    var accepted = false
    var reads = 0

    func reset(_ mode: Mode) {
        self.mode = mode
        beforeReturn = nil
        isCurrent = true
        edits = []
        creates = 0
        links = 0
        reads = 0
        accepted = false
    }

    func count() -> (creates: Int, links: Int, reads: Int) { (creates, links, reads) }

    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        let url = request.url!
        var status = 200
        var data: Any
        if url.host != "api.torbox.app" {
            switch url.lastPathComponent {
            case "addMagnet":
                edits.append("add")
                data = ["id": "job"]
            case "job" where url.path.contains("selectFiles"):
                edits.append("select")
                data = [String: String]()
            case "job":
                reads += 1
                if mode == .staleBeforeSelect || (mode == .staleBeforeLink && reads == 2) { isCurrent = false }
                let file: [String: Any] = ["id": mode == .zeroID ? 0 : 4, "path": "Show.S01E02.mkv", "bytes": 900,
                                           "selected": reads == 2 && mode != .mismatchedSelection ? 1 : 0]
                data = ["id": mode == .wrongTransfer ? "other" : "job", "hash": "chosen",
                        "status": reads == 1 ? "waiting_files_selection" : "downloaded",
                        "files": [file], "links": ["opaque-link"]]
            case "link":
                edits.append("link")
                data = ["download": "https://fixture.invalid/movie"]
            case "upload":
                edits.append("add")
                data = ["status": "success", "data": ["magnets": [["id": 31]]]]
            case "status":
                if mode == .staleBeforeLink { isCurrent = false }
                let file: [String: Any] = ["filename": "Show.S01E02.mkv", "size": 900, "link": "opaque-link"]
                let sibling: [String: Any] = ["filename": "Show.S01E03.mkv", "size": 800, "link": "opaque-link"]
                let job: [String: Any] = ["id": mode == .wrongTransfer ? 32 : 31, "hash": "chosen",
                                          "statusCode": 4, "links": mode == .duplicateLink ? [file, sibling] : [file]]
                data = ["status": "success", "data": ["magnets": job]]
            case "directdl":
                edits.append("directdl")
                let link = "https://fixture.invalid/full"
                let stream = "https://fixture.invalid/stream"
                let file: [String: Any] = ["path": "Show.S01E02.mkv", "size": 900, "link": link, "stream_link": stream]
                let sibling: [String: Any] = ["path": "Show.S01E03.mkv", "size": 800,
                    "link": mode == .duplicateAlias ? stream : "https://fixture.invalid/other",
                    "stream_link": mode == .hiddenAlias ? link : "https://fixture.invalid/other-stream"]
                data = ["status": "success", "content": [file, sibling]]
            case "unlock":
                edits.append("link")
                data = ["status": "success", "data": ["link": "https://fixture.invalid/movie"]]
            default: fatalError("unexpected mutation")
            }
            return (try JSONSerialization.data(withJSONObject: data),
                    HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }
        switch url.lastPathComponent {
        case "createtorrent":
            creates += 1
            accepted = true
            if mode == .dropped || mode == .invisible { throw URLError(.networkConnectionLost) }
            data = mode == .queued ? ["queued_id": 89] : ["torrent_id": 31]
        case "mylist":
            reads += 1
            var item: [String: Any] = [
                "id": mode == .wrongID ? 32 : 31,
                "hash": mode == .wrongHash ? "other" : "chosen",
                "download_finished": true,
                "download_present": mode != .partial,
                "download_state": mode == .contradiction ? "downloading" : "completed",
                "files": [["id": mode == .badFile ? 5 : 4, "name": "Show.S01E02.mkv", "size": 900]]
            ]
            if mode == .wrongEpisode || mode == .joinedWrongEpisode || mode == .mixedEpisode {
                let name = mode == .joinedWrongEpisode ? "ShowS01E03.mkv" :
                    (mode == .wrongEpisode ? "Show.S01E03.mkv" : "Show.S01E02-E03.mkv")
                item["files"] = [["id": 4, "name": name, "size": 800]]
            }
            switch mode {
            case .cloud, .cloudMoved, .cloudQueued, .cloudCachedPartial, .cloudNoState, .cloudZeroID,
                 .cloudBadHash, .cloudDuplicateID, .cloudRejected, .cloudEdited, .cloudZeroFile, .cloudNoSize,
                 .cloudReordered, .cloudSubtitle, .cloudArchive, .cloudDuplicateRow, .cloudOversize, .cloudMissingFlag, .cloudRemoved, .cloudEmpty:
                item["hash"] = String(repeating: mode == .cloudMoved ? "b" : "a", count: 40)
                if mode == .cloudEmpty { item["files"] = [] }
                if mode == .cloudRemoved { item["files"] = [["id": 5, "name": "Show.S01E02.mkv", "size": 900]] }
                if mode == .cloudBadHash { item["hash"] = "bad" }
                if mode == .cloudSubtitle || mode == .cloudArchive {
                    item["files"] = [["id": 4, "name": mode == .cloudArchive ? "Show.rar" : "Show.srt", "size": 810]]
                }
                if mode == .cloudOversize {
                    item["files"] = [["id": 4, "name": "Film.mkv", "size": Int64.max],
                                     ["id": 5, "name": "Film.srt", "size": 80]]
                }
                if mode == .cloudMissingFlag { item["download_finished"] = nil }
                if mode == .cloudQueued { item["download_state"] = "queued" }
                if mode == .cloudNoState { item["download_state"] = nil }
                if mode == .cloudZeroID { item["id"] = 0 }
                if mode == .cloudCachedPartial {
                    item["download_present"] = false
                    item["download_state"] = "cached"
                }
                if mode == .cloudEdited {
                    item["files"] = [["id": 4, "name": "Show.S01E03.mkv", "size": 800]]
                }
                if mode == .cloudDuplicateID || mode == .cloudReordered {
                    item["files"] = [["id": mode == .cloudDuplicateID ? 4 : 5, "name": "Other.mkv", "size": 950],
                                     ["id": 4, "name": "Show.S01E02.mkv", "size": 900]]
                }
                if mode == .cloudZeroFile || mode == .cloudNoSize {
                    item["files"] = [["id": 0, "name": "Movie.mkv", "size": mode == .cloudNoSize ? 0 : 990]]
                }
            default: break
            }
            if mode == .missingHash { item["hash"] = nil }
            if mode == .missingFlag { item["download_finished"] = nil }
            if mode == .noFile { item["files"] = [] }
            if mode == .featureSample || mode == .editions {
                item["files"] = [["id": 4, "name": "Film.mkv", "size": 900],
                    ["id": 5, "name": mode == .featureSample ? "Film.sample.mkv" : "Film.cut.mkv", "size": 20]]
            }
            if mode == .ambiguous {
                item["files"] = [["id": 4, "name": "Show.S01E02.mkv", "size": 900],
                                 ["id": 5, "name": "Other.S01E02.mkv", "size": 850]]
            }
            let empty = mode == .invisible || ((mode == .empty || mode == .dropped || mode == .queued) && !accepted)
            if url.query?.contains("id=") == true { data = empty ? NSNull() as Any : item }
            else { data = empty ? [] : (mode == .duplicate || mode == .cloudDuplicateRow ? [item, item] : [item]) }
        case "requestdl":
            links += 1
            edits.append(url.query ?? "")
            data = "https://fixture.invalid/chosen.mkv"
        default: fatalError("unexpected provider operation")
        }
        if let action = beforeReturn {
            beforeReturn = nil
            await action()
        }
        if mode == .auth { status = 401 }
        if mode == .throttle { status = 429 }
        let result = try JSONSerialization.data(withJSONObject: ["success": status == 200 && mode != .cloudRejected, "data": data])
        return (result, HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!)
    }
}

actor DefaultResolver: DebridResolving {
    nonisolated let service: DebridService = .other
    private(set) var adds = 0
    func checkCache(hashes: [String]) async throws -> [String: [DebridFile]] { [:] }
    func resolve(infoHash: String, magnet: String, fileIdx: Int?, episode: DebridEpisode?) async throws -> URL {
        adds += 1
        throw URLError(.networkConnectionLost)
    }
}

enum DebridUsenetRoute { case torBoxCloud }
struct CoreStream: Sendable, Equatable {
    let infoHash: String?
    var url: String? = nil
    var usenetURLs: [String] = []
    var rank = 1080
}
struct FixtureLease: Sendable {
    @MainActor func close() { UsenetLocalResolver.releases += 1 }
}
enum LastStreamStore {
    struct Entry {
        let url = "https://fixture.invalid/saved.mkv"
        let type = "series"
        let videoId = "show:1:2"
        let debridService: String? = "torBox"
        let infoHash: String? = "chosen"
        let season: Int? = 1
        let episode: Int? = 2
        var fileIdx: Int? = nil
        var debridTorrentId: Int? = nil
        var debridFileId: Int? = nil
        var linkSavedAt: Date? = nil
    }
}
struct DebridPlaybackRef: Sendable {
    let url: URL
    var service: DebridService = .torBox
    var infoHash: String = ""
    var torrentId: Int? = nil
    var fileId: Int? = nil
    var fileIdx: Int? = nil
    var nativeUsenetLease: FixtureLease? = FixtureLease()
}
@MainActor enum UsenetLocalResolver {
    static var valid = true
    static var releases = 0
    static func retire() { valid = false }
    struct NativeOwner: Sendable {
        func forUsenet() -> Self { self }
        func isCurrent() async -> Bool { await UsenetLocalResolver.valid }
    }
    static func captureNativeOwner() -> NativeOwner { NativeOwner() }
}
enum StreamRanking { static func resolutionRank(_ stream: CoreStream) -> Int { stream.rank } }

actor DebridCoordinator {
    static let shared = DebridCoordinator()

    var latestCredentialRevision: UInt64 = 7
    var generation: UInt64 = 1
    let resolvers: [DebridService: any DebridResolving] = [.torBox: TorBoxResolver(apiKey: "fixture")]
    func changeOwner() { generation += 1 }
    func changeKey() { latestCredentialRevision += 1 }
    func warmIfNeeded() async {}
    func reload(snapshot: UInt64) async { latestCredentialRevision = max(snapshot, latestCredentialRevision) }
    func currentAuthorityCapture() -> CredentialScopeRegistry.Capture? {
        .init(namespace: "fixture", generation: generation)
    }
    func isCurrent(_ capture: CredentialScopeRegistry.Capture, revision: UInt64) -> Bool {
        currentAuthorityCapture() == capture && latestCredentialRevision == revision
    }
    func runProvider<Value: Sendable>(
        capture: CredentialScopeRegistry.Capture, revision: UInt64,
        operation: @escaping @Sendable () async throws -> Value
    ) async throws -> Value {
        guard isCurrent(capture, revision: revision) else { throw DebridError.sessionChanged }
        return try await operation()
    }
    func reresolveOwned(service: DebridService, infoHash: String, torrentId: Int?, fileId: Int?, fileIdx: Int?,
                        episode: DebridEpisode?, requiresSemanticSelection: Bool,
                        inheritedOwner owner: UsenetLocalResolver.NativeOwner,
                        expectedRevision: UInt64) async throws -> DebridPlaybackRef {
        guard service == .torBox, await owner.isCurrent(), await DebridKeys.shared.revision == expectedRevision else {
            throw DebridError.sessionChanged
        }
        return try await TorBoxResolver(apiKey: "fixture").reresolveLink(
            infoHash: infoHash, torrentId: torrentId, fileId: fileId, fileIdx: fileIdx,
            episode: episode, requiresSemanticSelection: requiresSemanticSelection)
    }
    var hasAnyResolver: Bool { get async { true } }
    var hasUsenetResolver: Bool { get async { true } }
    private(set) var dispatches: [String] = []
    var drop = false
    var retire = false
    func reset(drop: Bool, retire: Bool = false) {
        self.drop = drop
        self.retire = retire
        dispatches = []
    }
    func resolvePlaybackRef(for stream: CoreStream, episode: DebridEpisode?,
                            confirmedCachedHashes: Set<String>? = nil, confirmedUsenetURLs: Set<String>? = nil,
                            waitForLocalUsenetNode: Bool = false, excludingUsenetRoutes: Set<DebridUsenetRoute> = [],
                            nativeOwner: UsenetLocalResolver.NativeOwner, confirmedService: DebridService? = nil,
                            confirmedRevision: UInt64? = nil, permitsProviderCreate: Bool = false) async -> DebridPlaybackRef? {
        guard stream.url == nil else { return nil }
        if permitsProviderCreate { dispatches.append(stream.infoHash ?? "nzb") }
        if retire { await UsenetLocalResolver.retire() }
        return drop ? nil : DebridPlaybackRef(url: URL(string: "https://fixture.invalid/movie.mkv")!)
    }
}

@main
@MainActor
enum DebridPlayAuthorityTests {
    static var failed = 0
    static func check(_ ok: Bool, _ label: String) {
        if !ok { failed += 1 }
        print(ok ? "PASS" : "FAIL", label)
    }

    static func main() async {
        await DebridResolve.$submissionOwner.withValue({ true }) { await run() }
    }

    static func testPublishedRevision() async {
        let registry = DebridProviderTaskRegistry()
        let capture = CredentialScopeRegistry.shared.capture()
        guard let transition = await registry.beginTransition(to: 7) else {
            check(false, "first key change admitted")
            return
        }
        // Both cloud refresh and the settings observer can request the same change.
        let concurrent = Task { await registry.beginTransition(to: 7) }
        await registry.finishTransition(transition, owner: capture.scope, capture: capture, revision: 7)
        let duplicate = await concurrent.value
        check(duplicate == nil, "same credential change cannot open another drain")
        if let duplicate { await registry.finishTransition(duplicate) }
        let current = await registry.start(owner: capture.scope, capture: capture, revision: 7) { () }
        let stale = await registry.beginTransition(to: 6)
        let retained = await registry.contains(current?.lease)
        check(stale == nil && retained, "delayed key change preserves current library reads")
        if let stale { await registry.finishTransition(stale) }
        let next = await registry.beginTransition(to: 8)
        let retired = await registry.activeCount == 0
        check(next != nil && retired, "newer revision still drains old reads")
        if let next { await registry.finishTransition(next) }
    }

    static func testCloudLibrary() async {
        await testPublishedRevision()
        defer { DebridKeys.shared.revision = 7 }
        let transport = FixtureTransport.shared
        let coordinator = DebridCoordinator()
        for mode in [FixtureTransport.Mode.cloudQueued, .cloudCachedPartial, .cloudBadHash,
                     .cloudZeroID, .cloudDuplicateID, .cloudRejected, .cloudNoSize, .cloudSubtitle,
                     .cloudArchive, .cloudDuplicateRow, .cloudMissingFlag] {
            await transport.reset(mode)
            let rows = await coordinator.cloudLibrary()
            let stats = await transport.count()
            check(rows.isEmpty && stats.reads == 1 && stats.links == 0 && stats.creates == 0,
                  "cloud hides unusable entries and never redeems during browse \(mode)")
        }
        await transport.reset(.cloudOversize)
        let large = await coordinator.cloudLibrary()[.torBox]?.first
        check(large?.size == 0, "cloud omits an unrepresentable transfer total")
        for mode in [FixtureTransport.Mode.cloud, .cloudNoState, .cloudZeroFile] {
            await transport.reset(mode)
            guard let item = await coordinator.cloudLibrary()[.torBox]?.first else {
                check(false, "missing ready cloud row \(mode)")
                continue
            }
            let result = try? await coordinator.resolveLibraryItem(item)
            let stats = await transport.count()
            check(result != nil && stats.reads == 2 && stats.links == 1 && stats.creates == 0,
                  "cloud confirms the selected transfer at play \(mode)")
        }
        await transport.reset(.cloud)
        guard let item = await coordinator.cloudLibrary()[.torBox]?.first else {
            check(false, "missing selected cloud row")
            return
        }
        for mode in [FixtureTransport.Mode.cloudQueued, .cloudCachedPartial, .cloudMoved, .cloudEdited,
                     .cloudDuplicateID, .wrongID, .missingHash, .cloudEmpty, .cloudRemoved, .invisible, .auth, .throttle] {
            await transport.reset(mode)
            let result = try? await coordinator.resolveLibraryItem(item)
            let stats = await transport.count()
            check(result == nil && stats.reads == 1 && stats.links == 0 && stats.creates == 0,
                  "cloud rejects a stale selection without redeeming or adding a transfer \(mode)")
        }
        await transport.reset(.cloudReordered)
        let reordered = try? await coordinator.resolveLibraryItem(item)
        let queries = await transport.edits
        check(reordered != nil && queries.count == 1 && queries.first?.contains("file_id=4&") == true,
              "cloud never substitutes a larger file after the provider reorders a pack")
        for change in ["viewer", "session", "key", "viewer during lookup", "key during lookup"] {
            await transport.reset(.cloud)
            let context = DebridCoordinator()
            guard let active = await context.cloudLibrary()[.torBox]?.first else {
                check(false, "missing listing before change")
                continue
            }
            let retire: @MainActor @Sendable () -> Void = {
                if change.hasPrefix("key") { DebridKeys.shared.revision += 1 }
                else if change == "session" { CoreBridge.shared.session = UUID() }
                else { ProfileStore.shared.activeID = UUID() }
            }
            let during = change.contains("during")
            if during { await transport.retireOnResponse(retire) } else { retire() }
            let next = try? await context.resolveLibraryItem(active)
            let counts = await transport.count()
            check(next == nil && counts.reads == (during ? 2 : 1) && counts.links == 0 && counts.creates == 0,
                  "cloud rejects stale \(change) before redemption")
            DebridKeys.shared.revision = 7
        }
        await transport.reset(.cloud)
        await transport.retireOnResponse { ProfileStore.shared.activeID = UUID() }
        let stale = await coordinator.cloudLibrary()
        check(stale.isEmpty, "cloud does not publish after the viewer changes")
        await transport.reset(.cloud)
        let lagging = DebridCoordinator()
        DebridKeys.shared.revision += 1
        let fresh = await lagging.cloudLibrary()
        check(fresh[.torBox]?.count == 1, "an immediate reload after changing keys does not cache an empty cloud")
        DebridKeys.shared.revision = 7
        await transport.reset(.cloud)
        guard let current = await coordinator.cloudLibrary()[.torBox]?.first else {
            check(false, "missing cloud row before cancellation")
            return
        }
        await transport.reset(.cloud)
        let cancelled = Task { @MainActor in try? await coordinator.resolveLibraryItem(current) }
        cancelled.cancel()
        let afterCancel = await cancelled.value
        let cancelledCounts = await transport.count()
        check(afterCancel == nil && cancelledCounts.reads == 0 && cancelledCounts.links == 0,
              "dismissal before selection does not make another request")
        for keyChange in [true, false] {
            await transport.reset(.cloud)
            guard let active = await coordinator.cloudLibrary()[.torBox]?.first else {
                check(false, "missing cloud row before change")
                continue
            }
            if keyChange { await coordinator.changeKey() } else { await coordinator.changeOwner() }
            let result = try? await coordinator.resolveLibraryItem(active)
            if keyChange { DebridKeys.shared.revision += 1 }
            let stats = await transport.count()
            check(result == nil && stats.reads == 1 && stats.links == 0 && stats.creates == 0,
                  "cloud selections expire before any request on \(keyChange ? "key" : "owner") change")
        }
    }

    static func run() async {
        await testCloudLibrary()
        let ordinary = DefaultResolver()
        for _ in 0..<10 {
            _ = try? await ordinary.reresolveLink(infoHash: "chosen", torrentId: nil, fileId: nil,
                fileIdx: nil, episode: nil, requiresSemanticSelection: false)
        }
        let adds = await ordinary.adds
        check(adds == 0, "ten protocol refreshes never submit (observed \(adds))")

        let transport = FixtureTransport.shared
        let resolver = TorBoxResolver(apiKey: "fixture")
        let episode = DebridEpisode(season: 1, episode: 2)
        for (file, allow) in [(nil as String?, true), ("Show.S01E02.mkv", true), ("Other.S01E02.mkv", false)] {
            await transport.reset(.ambiguous)
            let requested = DebridEpisode(season: 1, episode: 2, sourceFilename: file)
            let renewed = try? await resolver.reresolveLink(infoHash: "chosen", torrentId: 31, fileId: 4, fileIdx: nil,
                episode: requested, requiresSemanticSelection: true)
            let count = await transport.count()
            check((renewed?.fileId == 4) == allow && count.links == (allow ? 1 : 0) && count.creates == 0,
                "verified file ID disambiguates the saved cut without disregarding a conflicting filename \(file ?? "none")")
        }
        await transport.reset(.owned)
        let legacy = await CWResume.resolvedURL(for: .init())
        check(legacy.refreshed && legacy.torrentId == 31 && legacy.fileId == 4,
            "cold legacy resume returns the verified transfer and file with the fresh link")
        await transport.reset(.wrongID)
        let rebound = try? await resolver.reresolveLink(infoHash: "chosen", torrentId: legacy.torrentId, fileId: legacy.fileId,
            fileIdx: nil, episode: episode, requiresSemanticSelection: true)
        let replaced = await transport.count()
        check(rebound == nil && replaced.links == 0 && replaced.creates == 0,
            "a replacement transfer sharing the legacy hash cannot take over active playback")
        await transport.reset(.owned)
        let instant = await CWResume.resolvedURL(for: .init(debridTorrentId: 31, debridFileId: 4, linkSavedAt: Date()))
        let instantStats = await transport.count()
        check(instant.refreshed && instant.torrentId == 31 && instant.fileId == 4 &&
              instantStats.reads == 0 && instantStats.links == 0,
            "fresh stored resume keeps exact IDs without a provider lookup")
        let absolute = DebridEpisode(season: 2, episode: 3, sourceFilename: "Show - 27.mkv")
        let dualName = "Show.S02E03 - 27.mkv"
        let dual = DebridFile(id: 1, name: dualName, shortName: dualName, size: 800, mimetype: nil)
        check(DebridResolve.verifiedFile([dual], episode: absolute) != nil &&
              DebridResolve.verifiedFile([dual], episode: DebridEpisode(season: 2, episode: 3)) == nil,
              "only independently supplied absolute numbering can disambiguate a spaced dual label")
        for number in [27, 28] {
            let filename = "Show - \(number).mkv"
            let row = DebridFile(id: 0, name: filename, shortName: filename, size: 900, mimetype: nil)
            check((DebridResolve.verifiedFile([row], episode: absolute) != nil) == (number == 27),
                "absolute source identity versus file number \(number)")
        }
        await transport.reset(.owned)
        let orphan = try? await resolver.reresolveLink(infoHash: "chosen", torrentId: nil, fileId: 4,
            fileIdx: nil, episode: episode, requiresSemanticSelection: true)
        let orphanStats = await transport.count()
        check(orphan == nil && orphanStats.links == 0 && orphanStats.reads == 0,
            "orphan provider file id never migrates to another transfer")
        for (path, shortName, allowed) in [
            ("Show.S01E02/Show.S01E02.mkv", "Show.S01E02.mkv", true),
            ("Show.S01E02.1920x1080.mkv", "Show.S01E02.1920x1080.mkv", true),
            ("Show.S01E01-E40/Show.S01E02.mkv", "Show.S01E02.mkv", true),
            ("Show.S01E03-E40/Show.S01E02.mkv", "Show.S01E02.mkv", false),
            ("Show.S01E02/Show.S01E03.mkv", "Show.S01E03.mkv", false),
            ("Show.S01E03/Show.S01E02.mkv", "Show.S01E02.mkv", false),
            ("Show.S01E02.S01E03.mkv", "Show.S01E02.S01E03.mkv", false),
            ("Show.S01E02.mkv", "Show.S01E03.mkv", false),
            ("Show.S01E02.rar", "Show.S01E02.mkv", false)
        ] {
            let row = DebridFile(id: 0, name: path, shortName: shortName, size: 900, mimetype: "video/mp4")
            check((DebridResolve.verifiedFile([row], episode: episode) != nil) == allowed,
                "file proof for provider names \(path) and \(shortName)")
        }
        for mode: FixtureTransport.Mode in [.featureSample, .editions] {
            await transport.reset(mode)
            let result = try? await resolver.resolveWithIds(infoHash: "chosen", magnet: "fixture", fileIdx: nil, episode: nil)
            let fresh = await transport.count()
            let renewal = try? await resolver.reresolveLink(infoHash: "chosen", torrentId: nil, fileId: nil,
                fileIdx: nil, episode: nil, requiresSemanticSelection: false)
            check((result?.fileId == 4) == (mode == .featureSample) && fresh.links == (mode == .featureSample ? 1 : 0)
                && renewal == nil, "only deliberate Play may distinguish a feature from a sample: \(mode)")
        }
        for mode: FixtureTransport.Mode in [.owned, .wrongHash, .wrongID, .missingFlag, .partial,
                                             .contradiction, .noFile, .badFile, .auth, .throttle, .empty] {
            await transport.reset(mode)
            let refreshed = try? await resolver.reresolveLink(infoHash: "chosen", torrentId: 31, fileId: 4,
                fileIdx: nil, episode: episode, requiresSemanticSelection: true)
            let stats = await transport.count()
            check(stats.creates == 0 && (refreshed != nil) == (mode == .owned)
                  && stats.links == (mode == .owned ? 1 : 0),
                  "renewal \(mode) requires a verified job and file, zero creates (\(stats))")
        }
        await transport.reset(.owned)
        let owned = try? await resolver.resolveWithIds(infoHash: "chosen", magnet: "fixture", fileIdx: nil, episode: episode)
        let reused = await transport.count()
        check(owned?.fileId == 4 && reused.creates == 0 && reused.links == 1, "Play reuses an existing transfer")
        await transport.reset(.empty)
        let created = try? await resolver.resolveWithIds(infoHash: "chosen", magnet: "fixture", fileIdx: nil, episode: episode)
        let first = await transport.count()
        check(created?.fileId == 4 && first.creates == 1 && first.links == 1, "deliberate Play may submit once and open the exact file")

        await transport.reset(.dropped)
        _ = try? await resolver.resolveWithIds(infoHash: "chosen", magnet: "fixture", fileIdx: nil, episode: episode)
        for _ in 0..<10 {
            let verified = try? await resolver.reresolveLink(infoHash: "chosen", torrentId: nil, fileId: nil,
                fileIdx: nil, episode: episode, requiresSemanticSelection: true)
            check(verified?.torrentId == 31 && verified?.fileId == 4 && verified?.infoHash == "chosen",
                "post-acceptance lookup returns stable identifiers")
        }
        let replay = await transport.count()
        check(replay.creates == 1 && replay.links == 10, "dropped acceptance reconciles by hash across ten reads (\(replay))")

        for mode: FixtureTransport.Mode in [.wrongEpisode, .joinedWrongEpisode, .mixedEpisode, .ambiguous] {
            await transport.reset(mode)
            let selected = try? await resolver.reresolveLink(infoHash: "chosen", torrentId: 31,
                fileId: mode == .ambiguous ? nil : 4, fileIdx: nil,
                episode: mode == .ambiguous ? nil : episode, requiresSemanticSelection: mode != .ambiguous)
            let stats = await transport.count()
            check(selected == nil && stats.links == 0, "ambiguous movie or conflicting episode rejected: \(mode)")
        }
        for mode: FixtureTransport.Mode in [.owned, .zeroID, .staleBeforeSelect, .staleBeforeLink, .mismatchedSelection, .wrongTransfer] {
            await transport.reset(mode)
            let rd = RealDebridResolver(apiKey: "fixture")
            let link = try? await DebridResolve.$continuingOwner.withValue({ await transport.isCurrent }) {
                try await rd.resolve(infoHash: "chosen", magnet: "fixture", fileIdx: nil, episode: episode)
            }
            let edits = await transport.edits
            let expected = mode == .owned ? ["add", "select", "link"]
                : (mode == .staleBeforeSelect || mode == .wrongTransfer || mode == .zeroID ? ["add"] : ["add", "select"])
            check(edits == expected && (link != nil) == (mode == .owned), "RD checks owner, transfer and selected file: \(mode)")
        }
        for mode: FixtureTransport.Mode in [.owned, .duplicateLink, .staleBeforeLink, .wrongTransfer] {
            await transport.reset(mode)
            let ad = AllDebridResolver(apiKey: "fixture")
            let link = try? await DebridResolve.$continuingOwner.withValue({ await transport.isCurrent }) {
                try await ad.resolve(infoHash: "chosen", magnet: "fixture", fileIdx: nil, episode: episode)
            }
            let edits = await transport.edits
            check(edits == (mode == .owned ? ["add", "link"] : ["add"]) && (link != nil) == (mode == .owned),
                  "AllDebrid checks owner and transfer before unlock: \(mode)")
        }
        for mode: FixtureTransport.Mode in [.owned, .duplicateAlias, .hiddenAlias] {
            await transport.reset(mode)
            let pm = PremiumizeResolver(apiKey: "fixture")
            let link = try? await DebridResolve.$continuingOwner.withValue({ await transport.isCurrent }) {
                try await pm.resolve(infoHash: "chosen", magnet: "fixture", fileIdx: nil, episode: episode)
            }
            let edits = await transport.edits
            check(edits == ["directdl"] && (link != nil) == (mode == .owned),
                "Premiumize verifies every alias for the selected file: \(mode)")
        }
        await transport.reset(.queued)
        let queued = try? await resolver.resolveWithIds(infoHash: "chosen", magnet: "fixture", fileIdx: nil, episode: episode)
        let promoted = await transport.count()
        check(queued?.torrentId == 31 && promoted.creates == 1 && promoted.links == 1, "queued id is not used as transfer id")
        for mode: FixtureTransport.Mode in [.ambiguous, .missingHash, .duplicate] {
            await transport.reset(mode)
            _ = try? await resolver.resolveWithIds(infoHash: "chosen", magnet: "fixture", fileIdx: nil, episode: episode)
            let stats = await transport.count()
            check(stats.creates == 0 && stats.links == 0, "ambiguous transfer evidence cannot open or submit: \(mode)")
        }
        await transport.reset(.invisible)
        _ = try? await DebridResolve.$submissionOwner.withValue(nil) {
            try await resolver.resolveWithIds(infoHash: "chosen", magnet: "fixture", fileIdx: nil, episode: episode)
        }
        let ownerless = await transport.count()
        check(ownerless.creates == 0, "no implicit submission outside a deliberate action")
        await transport.reset(.invisible)
        let profile = UUID()
        let owner = CredentialScopeRegistry.Capture(namespace: "current-owner")
        let request = ["torrent", "chosen", "S01E02", "file=4"]
        for replay in 0...10 {
            let rebuilt = TorBoxResolver(apiKey: "fixture")
            _ = try? await DebridResolve.$submissionOwner.withValue({
                DebridSubmissionReceipt.claim(owner: owner, profile: profile, service: .torBox,
                                              request: request, now: 1_000 + Double(replay))
            }) {
                try await rebuilt.resolveWithIds(infoHash: "chosen", magnet: "fixture", fileIdx: nil, episode: episode)
            }
        }
        let invisible = await transport.count()
        check(invisible.creates == 1 && invisible.links == 0, "unlisted acceptance suppresses ten retries across rebuilds (\(invisible))")
        let stored = String(describing: Keychain.snapshot())
        check(!Keychain.snapshot().isEmpty && !["fixture", "current-owner", "chosen", "S01E02", profile.uuidString].contains(where: stored.contains),
              "protected receipt retains no request, owner or credential text")
        func claim(_ scope: CredentialScopeRegistry.Capture, _ identity: UUID?, _ revision: UInt64,
                   _ provider: DebridService, _ row: [String?], time: Double = 1_011) -> Bool {
            DebridKeys.shared.revision = revision
            return DebridSubmissionReceipt.claim(owner: scope, profile: identity, service: provider,
                                          request: row, now: time)
        }
        check(!claim(owner, nil, 7, .torBox, request), "absent profile cannot claim")
        check(!claim(.init(namespace: "retired", generation: 2), profile, 7, .torBox, request),
              "retired credential cannot claim")
        check(claim(.init(namespace: "new-owner"), profile, 7, .torBox, request) &&
              claim(owner, UUID(), 7, .torBox, request) &&
              claim(owner, profile, 7, .other, request) && claim(owner, profile, 7, .torBox, request + ["other-file"]),
              "owner, profile, provider and exact file have independent receipts")
        check(!claim(owner, profile, 0, .torBox, request) && !claim(owner, profile, 8, .torBox, request),
              "restart and credential reload cannot reset a pending receipt")
        check(claim(owner, profile, 7, .torBox, request, time: 2_000) &&
              !claim(owner, profile, 7, .torBox, request, time: 2_001),
              "expired receipt permits one new deliberate claim")
        Keychain.deny(true)
        check(!claim(owner, profile, 9, .torBox, request), "unavailable secure storage cannot authorise a write")
        Keychain.reset()
        let coordinator = DebridCoordinator.shared
        let rows = ["chosen", "second", "third", "fourth"].map { CoreStream(infoHash: $0) }
        let cached = Set(rows.compactMap(\.infoHash))
        for count in [1, 4] {
            for drop in [false, true] {
                await coordinator.reset(drop: drop)
                let selection = await coordinator.resolveFirstPlayable(candidates: Array(rows.prefix(count)),
                    cachedHashes: cached, labeledBest: rows[0], confirmedService: .torBox, permitsProviderCreate: true)
                if selection.permitsFallback {
                    _ = await coordinator.resolvePlaybackRef(for: rows[0], episode: nil,
                        confirmedCachedHashes: cached, confirmedUsenetURLs: [],
                        nativeOwner: UsenetLocalResolver.captureNativeOwner(), permitsProviderCreate: true)
                }
                check((selection.winner?.stream == rows[0]) == !drop, "Watch cannot replace a failed source")
                let writes = await coordinator.dispatches
                check(writes == ["chosen"], "\(count) contenders, dropped=\(drop), one winning dispatch (observed \(writes.count))")
            }
        }
        await coordinator.reset(drop: false)
        let direct = CoreStream(infoHash: nil, url: "https://fixture.invalid/movie")
        let directSelection = await coordinator.resolveFirstPlayable(candidates: [direct] + rows, cachedHashes: cached,
            labeledBest: direct, confirmedService: nil, permitsProviderCreate: true)
        let gone = await coordinator.resolveFirstPlayable(candidates: Array(rows.dropFirst()), cachedHashes: cached,
            labeledBest: rows[0], confirmedService: .torBox, permitsProviderCreate: true)
        let automatic = await coordinator.resolveFirstPlayable(candidates: rows, cachedHashes: cached,
            labeledBest: rows[0], confirmedService: .torBox, permitsProviderCreate: false)
        let unbound = await coordinator.resolveFirstPlayable(candidates: rows, cachedHashes: cached,
            labeledBest: rows[0], confirmedService: nil, permitsProviderCreate: true)
        check(!unbound.permitsFallback && unbound.winner == nil, "missing provider attribution cannot spend the action")
        let never = await coordinator.dispatches
        check(never.isEmpty && directSelection.permitsFallback && !gone.permitsFallback &&
              automatic.winner?.stream == rows[0], "direct, uninstalled and automatic selection cannot submit")
        UsenetLocalResolver.valid = false
        let missing = await coordinator.resolveFirstPlayable(candidates: rows, cachedHashes: cached,
            labeledBest: rows[0], confirmedService: .torBox, permitsProviderCreate: true)
        let denied = await coordinator.dispatches
        check(denied.isEmpty && missing.winner == nil && !missing.permitsFallback, "missing owner cannot dispatch")
        UsenetLocalResolver.valid = true
        await coordinator.reset(drop: false, retire: true)
        let stale = await coordinator.resolveFirstPlayable(candidates: rows, cachedHashes: cached,
            labeledBest: rows[0], confirmedService: .torBox, permitsProviderCreate: true)
        check(stale.winner == nil && !stale.permitsFallback && UsenetLocalResolver.releases == 1,
              "owner retired during dispatch cannot present or fall through and releases its lease once")
        await transport.reset(.empty)
        _ = try? await DebridResolve.$submissionOwner.withValue({ false }) {
            try await resolver.resolveWithIds(infoHash: "chosen", magnet: "fixture", fileIdx: nil, episode: episode)
        }
        let retired = await transport.count()
        check(retired.creates == 0 && retired.links == 0, "owner retired during provider lookup prevents the create")
        for (path, expected) in [("app/SourcesiOS/iOSDetailView.swift", 2), ("app/SourcesTV/DetailView.swift", 1)] {
            let caller = (try? String(contentsOfFile: path, encoding: .utf8)) ?? ""
            let sites = caller.components(separatedBy: "DebridCoordinator.shared.resolveFirstPlayable(").dropFirst()
            check(sites.count == expected && sites.allSatisfy { block in
                guard let gate = block.range(of: "guard selection.permitsFallback else") else { return false }
                let before = block[..<gate.lowerBound]
                return before.contains("permitsProviderCreate: explicitSourceChoice") && before.contains("if let win = selection.winner") &&
                    !before.contains("await playResolving(") && !before.contains("await DebridCoordinator.shared.resolvedPlaybackRef(") &&
                    !before.contains("episodePlaybackFallback(")
            }, "all Watch fallback sites consume attempted dispatches in " + path)
        }
        func source(_ path: String) -> String {
            (try? String(contentsOfFile: path, encoding: .utf8)) ?? ""
        }
        let ios = source("app/SourcesiOS/iOSDetailView.swift")
        let tv = source("app/SourcesTV/DetailView.swift")
        let player = source("app/SourcesTV/TVPlayerView.swift")
        let sharedPlayer = source("app/Sources/PlayerScreen.swift")
        let picker = source("app/SourcesiOS/DownloadQualityPickerView.swift")
        let batch = source("app/SourcesiOS/iOSBatchDownloadCoordinator.swift")
        let root = source("app/SourcesTV/RootTabView.swift")
        let resolverSource = source("app/SourcesShared/DebridResolver.swift")
        for surface in [ios, tv, source("app/SourcesTV/HomeView.swift"), source("app/SourcesiOS/iOSRootView.swift")] {
            check(surface.contains("CWResume.resolvedURL(for: entry)") &&
                  surface.contains("torrentId: verifiedTorrentId") && surface.contains("fileId: verifiedFileId") &&
                  !surface.contains("torrentId: entry.debridTorrentId") && !surface.contains("fileId: entry.debridFileId"),
                  "resume caller hands verified identifiers to the player")
        }
        check(resolverSource.contains("inheritedOwner: nativeOwner, expectedRevision: revision") &&
            [sharedPlayer, player].allSatisfy { $0.contains("inheritedOwner: retryOwner, expectedRevision: retryRevision") },
            "owned-only attempts inherit their caller's identity through provider lookup")
        check(resolverSource.contains("return try? await self.reresolveOwned(") &&
            player.contains("resolvedRef = try? await DebridCoordinator.shared.reresolveOwned(") &&
            sharedPlayer.contains("resolvedRef = try? await DebridCoordinator.shared.reresolveOwned("),
            "owned reuse and both retry players retain verified transfer and file ids")
        let load = ios.components(separatedBy: "private func loadEpisodeStream(").last ?? ""
        check(load.contains("let providers = debridCache.providerSnapshot") &&
            load.contains("debridCachedHashes: providers.hashes") &&
            load.contains("candidates, episode: episodeHint, providers: providers"),
            "episode ranking and dispatch retain the same provider facts")
        check(tv.components(separatedBy: "debridProviders: providers").count == 5 &&
            root.contains("debridProviders: req.debridProviders") &&
            player.contains("providerEvidence: debridProviders?.evidence(for: stream)") &&
            player.contains("let evidence = debridProviders?.evidence(for: candidate)") &&
            player.contains("providerEvidence: evidence"),
            "TV retains provider facts from selection through episode and source changes")
        check(ios.components(separatedBy: "providers: debridCache.providerSnapshot").count >= 4 &&
            picker.contains("providers: request.providers") && picker.contains("providers: chain.providers") &&
            picker.contains("let evidence = providers.evidence(for: head)") &&
            picker.contains("providerEvidence: evidence") &&
            picker.contains("guard ref != nil || evidence == nil else { continue }"),
            "picker and its retry chain keep provider facts and refuse peer downgrade")
        check(batch.contains("downloadCandidates, episode: ep, providers: job.providers") &&
            batch.contains("evidence: job.providers.evidence(for: alternate)") &&
            batch.contains("providerEvidence: plan.evidence") &&
            batch.contains("guard ref != nil || plan.evidence == nil else { return }"),
            "batch and one-shot replacement retain matching provider facts")
        for (surface, count) in [(ios, 3), (tv, 1)] {
            check(surface.components(separatedBy: "providerEvidence: evidence").count > count &&
                  surface.components(separatedBy: "ref != nil || evidence == nil").count > count,
                  "manual taps retain provider attribution and stop before peer fallback")
        }
        let panel = source("app/SourcesTV/TVSourcePanelPolicy.swift")
        let lines = player.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        let advances = lines.components(separatedBy: "sourceSwitchGeneration &+= 1")
        let cancellation = "sourceResolutionTask?.cancel() sourceResolutionTask = nil "
        check(advances.count > 1 && advances.dropLast().allSatisfy { $0.hasSuffix(cancellation) } &&
              lines.components(separatedBy: "sourceResolutionTask?.cancel()").count == advances.count &&
              lines.contains("sourceResolutionTask = resolutionTask"),
              "every source generation retires its previous resolution task")
        check(lines.contains("return .init(titleID: target.libraryId, videoID: target.videoId,") &&
              lines.contains("!leftPlayback && row.admits(current: sourcePanelTarget, revision: DebridKeys.shared.revision, claimedGeneration: claimedGeneration, groups: sourcePanelGroups)") &&
              panel.contains("current.videoID == target.videoID") &&
              panel.contains("current.episodeGeneration == target.episodeGeneration") &&
              panel.contains("current.sourceGeneration == (claimedGeneration ?? target.sourceGeneration)") &&
              panel.contains("self.revision == revision, owner.isCurrent"),
              "the selected row must still belong to the same episode, generation and viewer")
        let admit = "guard !Task.isCancelled, admitsSourcePanelRow(row, claimedGeneration: generation) else"
        let resolve = "let ref = await resolvedEpisodeRef(for: stream, userInitiated: true, meta: target)"
        check(lines.contains("\(admit) { return } \(resolve) \(admit) { ref?.nativeUsenetLease?.close() return }") &&
              lines.contains("sourceGenerationAlreadyClaimed: true, addon: row.origin.addon, selectedBase: row.origin.id ) { ref?.nativeUsenetLease?.close() }"),
              "late source changes cancel earlier tasks and release rejected leases")
        check(player.contains("permitsProviderCreate: resolutionBudget.origin == .manual && index == 0") &&
              player.contains("play(episode: target, origin: .retry)") &&
              sharedPlayer.contains("goToEpisode(target, origin: .retry)") &&
              sharedPlayer.contains("goToEpisode(target, origin: .languageRecovery)"),
              "manual episode, language and retry paths carry distinct intent")
        exit(failed == 0 ? 0 : 1)
    }
}
