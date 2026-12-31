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
    var needsPicker = false
    var disabled: Set<String> = []
    func isAddonDisabledForActive(base: String) -> Bool { disabled.contains(base) }
    struct Profile { let id: UUID; let isKids = false }
    var active: Profile? { activeID.map { Profile(id: $0) } }
}
@MainActor final class CoreBridge {
    static let shared = CoreBridge()
    var session = UUID()
    struct AddOn { let transportUrl: String; let providesStreams = true; let providesMeta = false }
    var addonsForManagement: [AddOn] = []
    struct Registry { let profileID: String; var generation = UUID() }
    struct Facade {
        var registryBinding: Registry?
        var viewerBinding: Registry? { registryBinding }
        var isCurrent = true
        func addonOrderIsCurrent(_ urls: [String], registry: Registry) -> Bool { isCurrent }
    }
    var nativeFacade: Facade?
    func captureNativePlaybackTarget() -> UUID { session }
    func nativePlaybackTargetIsCurrent(_ target: UUID) -> Bool { target == session }
    // A sync of the same viewer keeps this answer; the fixtures here have no sync running.
    func captureNativeViewerTarget() -> UUID { captureNativePlaybackTarget() }
    func nativeViewerTargetIsCurrent(_ target: UUID) -> Bool { nativePlaybackTargetIsCurrent(target) }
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

enum DebridService: String, Sendable, CaseIterable { case torBox, realDebrid, allDebrid, premiumize, other }
extension DebridService { var poolProviderTag: String { rawValue } }
@MainActor final class DebridKeys {
    var owner: CredentialScope { "fixture" }
    func isConfigured(_ service: DebridService) -> Bool { service == .torBox }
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
                     declaredBelow, declaredLimit, declaredOver, bytesBelow, bytesLimit, bytesOver,
                     countBeforeDecode, lengthBeforeTail,
                     combinedFiles, alignedFiles, moreLinks, repeatedLink, replacedListing,
                     owned, empty, wrongID, wrongHash, missingFlag, partial, contradiction, noFile,
                duplicateLink, duplicateAlias, hiddenAlias, featureSample, editions, zeroID,
                     badFile, ambiguous, auth, throttle, dropped, invisible, queued, missingHash, duplicate,
                     wrongEpisode, joinedWrongEpisode, mixedEpisode, staleBeforeSelect, staleBeforeLink, mismatchedSelection, wrongTransfer }
    var mode: Mode = .owned
    private var inventory: (offset: Int?, folder: String?, body: Data, status: Int, total: Int?)?
    func page(offset: Int? = nil, folder: String? = nil, body: String, status: Int = 200, total: Int? = nil) {
        inventory = (offset, folder, Data(body.utf8), status, total)
    }
    private var duplicateJSONKey = false
    func duplicateNextKey() { duplicateJSONKey = true }
    private var replaceAfterList = false
    func changeFileAfterList() { replaceAfterList = true }
    private var beforeReturn: (@MainActor @Sendable () -> Void)?
    func retireOnResponse(_ action: @escaping @MainActor @Sendable () -> Void) { beforeReturn = action }
    var lastUnrestricted: Data?
    var creates = 0
    var links = 0
    var edits: [String] = []
    var isCurrent = true
    var accepted = false
    var reads = 0

    func reset(_ mode: Mode) {
        self.mode = mode
        inventory = nil
        stop = Progress(totalUnitCount: 1)
        replaceAfterList = false
        duplicateJSONKey = false
        beforeReturn = nil
        isCurrent = true
        lastUnrestricted = nil
        edits = []
        creates = 0
        links = 0
        reads = 0
        accepted = false
    }

    func count() -> (creates: Int, links: Int, reads: Int) { (creates, links, reads) }

    // Yield one byte at a time without queuing an entire boundary-sized fixture in AsyncStream.
    struct ResponseBytes: AsyncSequence, Sendable {
        struct Iterator: AsyncIteratorProtocol {
            let data: Data
            var index = 0
            mutating func next() async -> UInt8? {
                guard index < data.count else { return nil }
                defer { index += 1 }
                return data[index]
            }
        }
        let data: Data
        let task: Progress
        func makeAsyncIterator() -> Iterator { Iterator(data: data) }
    }
    private var stop = Progress(totalUnitCount: 1)
    var streamCancelled: Bool { stop.isCancelled }

    func bytes(for request: URLRequest, delegate: URLSessionTaskDelegate?) async throws -> (ResponseBytes, URLResponse) {
        let (data, response) = try await self.data(for: request)
        return (ResponseBytes(data: data, task: stop), response)
    }

    func bytes(for request: URLRequest) async throws -> (AsyncStream<UInt8>, URLResponse) {
        guard request.httpMethod == "GET", request.url?.host == "api.torbox.app",
              request.url?.path == "/v1/api/torrents/mylist",
              request.url?.query?.range(of: #"^(id=[0-9]+&)?bypass_cache=true$"#, options: .regularExpression) != nil,
              request.httpBody == nil else { fatalError("unexpected comparison request") }
        let (raw, response) = try await self.data(for: request)
        let data = duplicateJSONKey ? Data(#"{"success":true,"#.utf8) + raw.dropFirst() : raw
        duplicateJSONKey = false
        return (AsyncStream { continuation in
            for byte in data { continuation.yield(byte) }
            continuation.finish()
        }, response)
    }

    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        let url = request.url!
        if let test = inventory {
            inventory = nil
            reads += 1
            precondition(request.httpMethod == "GET" && request.httpBody == nil)
            let query = URLComponents(url: url, resolvingAgainstBaseURL: false)!.queryItems!
            if let offset = test.offset {
                precondition(url.host == "api.real-debrid.com" && url.path == "/rest/1.0/torrents")
                precondition(request.value(forHTTPHeaderField: "Authorization") == "Bearer fixture")
                precondition(query.contains(.init(name: "limit", value: "200")))
                precondition(query.contains(.init(name: "offset", value: String(offset))) || (query.count == 1 && offset == 0))
            } else if url.host == "api.alldebrid.com" {
                precondition(url.path == "/v4/magnet/status")
            } else {
                precondition(url.host == "www.premiumize.me" && url.path == "/api/folder/list")
                precondition(query.contains(.init(name: "apikey", value: "fixture")))
                precondition(query.count == (test.folder == nil ? 1 : 2))
                precondition(query.first { $0.name == "id" }?.value == test.folder && url.query?.contains("+") != true)
            }
            if let action = beforeReturn {
                beforeReturn = nil
                await action()
            }
            let headers = test.total.map { ["X-Total-Count": String($0)] }
            return (test.body, HTTPURLResponse(url: url, statusCode: test.status, httpVersion: nil, headerFields: headers)!)
        }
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
                if let action = beforeReturn {
                    beforeReturn = nil
                    await action()
                }
                if [.combinedFiles, .alignedFiles, .moreLinks, .repeatedLink, .replacedListing].contains(mode) {
                    let selections: [[String: Any]] = [
                        ["id": 2, "path": "notes.txt", "bytes": 30, "selected": 0],
                        ["id": 4, "path": "Film.mkv", "bytes": 900, "selected": 1],
                        ["id": 9, "path": "Film.Sample.mkv", "bytes": 1000, "selected": 1]
                    ]
                    var links = ["feature", "sample"]
                    if mode == .combinedFiles { links = ["archive"] }
                    if mode == .moreLinks { links.append("other") }
                    if mode == .repeatedLink { links = ["feature", "feature"] }
                    data = ["id": mode == .replacedListing ? "other" : "job", "hash": "chosen",
                            "status": "downloaded", "files": selections, "links": links]
                    break
                }
                if mode == .staleBeforeSelect || (mode == .staleBeforeLink && reads == 2) { isCurrent = false }
                let file: [String: Any] = ["id": mode == .zeroID ? 0 : 4, "path": "Show.S01E02.mkv", "bytes": 900,
                                           "selected": reads == 2 && mode != .mismatchedSelection ? 1 : 0]
                data = ["id": mode == .wrongTransfer ? "other" : "job", "hash": "chosen",
                        "status": reads == 1 ? "waiting_files_selection" : "downloaded",
                        "files": [file], "links": ["opaque-link"]]
            case "link":
                edits.append("link")
                lastUnrestricted = request.httpBody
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
            if mode == .countBeforeDecode {
                // The count must be refused before examining even the first invalid member.
                item["files"] = Array(repeating: ["id": "invalid"], count: 16_385)
            }
            if mode == .lengthBeforeTail {
                item["files"] = [["id": 4, "name": "Show.S01E02.mkv", "short_name": String(repeating: "é", count: 2049)],
                                 ["id": "invalid"]]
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
        if replaceAfterList { mode = .cloudRemoved }
        if let action = beforeReturn {
            beforeReturn = nil
            await action()
        }
        if mode == .auth { status = 401 }
        if mode == .throttle { status = 429 }
        var result = try JSONSerialization.data(withJSONObject: ["success": status == 200 && mode != .cloudRejected, "data": data])
        var headers: [String: String]?
        if url.lastPathComponent == "mylist" {
            let ceiling = 16 * 1024 * 1024
            switch mode {
            case .declaredBelow, .declaredLimit, .declaredOver:
                let delta = mode == .declaredLimit ? 0 : (mode == .declaredBelow ? -1 : 1)
                headers = ["Content-Length": String(ceiling + delta)]
            case .bytesBelow, .bytesLimit, .bytesOver:
                let delta = mode == .bytesLimit ? 0 : (mode == .bytesBelow ? -1 : 1)
                result.append(Data(repeating: 32, count: ceiling + delta - result.count))
            default: break
            }
        }
        return (result, HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: headers)!)
    }
}

@MainActor enum FixtureSettings {
    static var slots = [String: Any]()
}

actor ProbeResolver: DebridResolving {
    nonisolated let service: DebridService
    private(set) var probes: [Set<String>] = []
    private(set) var origins: Set<UUID> = []
    init(_ service: DebridService) { self.service = service }
    func checkCache(hashes: [String]) async throws -> [String: [DebridFile]] {
        origins = InstalledServiceRequest.origins
        probes.append(Set(hashes))
        let file = DebridFile(id: 1, name: "A.mkv", shortName: "A.mkv", size: 1_000, mimetype: nil)
        // A surplus response for another provider's file must never acquire a badge.
        return Dictionary(uniqueKeysWithValues: Set(hashes + ["surplus"]).map { ($0, [file]) })
    }
    func resolve(infoHash: String, magnet: String, fileIdx: Int?, episode: DebridEpisode?) async throws -> URL {
        throw URLError(.unsupportedURL)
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
    var installedServiceID: UUID? = nil
    let infoHash: String?
    var url: String? = nil
    var usenetURLs: [String] = []
    var rank = 1080
    struct Hints: Sendable, Equatable { let filename: String?; let videoSize: Int64? }
    var behaviorHints: Hints?
    var externalUrl: String?, ytId: String?, vortxProvider: String?, nzbUrl: String?
    var mediaServerSelectionID: UUID?, mediaServerPlaybackURL: URL?, mediaServerLinkedFile: Bool?
    var nzbUrls: [String]?, servers: [String]?, fileMustInclude: String?, fileIdx: Int?
    var isTorrent: Bool { infoHash != nil && url == nil }
}
struct FixtureLease: Sendable {
    @MainActor func close() { UsenetLocalResolver.releases += 1 }
}
enum LastStreamStore {
    struct Entry {
        var url = "https://fixture.invalid/saved.mkv"
        let type = "series"
        let videoId = "show:1:2"
        let debridService: String? = "torBox"
        var debridOrigin: String? = nil
        var infoHash: String? = "chosen"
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
        let credential = CredentialScopeRegistry.shared.capture()
        func forUsenet() -> Self { self }
        func isCurrent() async -> Bool { await UsenetLocalResolver.valid }
    }
    static func captureNativeOwner() -> NativeOwner { NativeOwner() }
}
enum StreamRanking { static func resolutionRank(_ stream: CoreStream) -> Int { stream.rank } }

struct PlaybackMeta {
    let type = "series", libraryId = "show", videoId = "show:1:2"
    let season: Int? = 1, episode: Int? = 2
}
@MainActor final class DebridCacheAwareness {
    var cachedHashes = Set<String>()
    var cachedProviderByHash = [String: String]()
    var tagsCurrent = true
    var providerSnapshot: DebridProviderSnapshot {
        .init(hashes: cachedHashes, tags: tagsCurrent ? cachedProviderByHash : [:],
              revision: DebridKeys.shared.revision, owner: UsenetLocalResolver.captureNativeOwner())
    }
}
@MainActor final class SourceListModel {
    struct Context {
        let metaId = "show", streamId: String? = "show:1:2", pin: String? = nil
        let directLinksOnly = false, isKids = false
    }
    struct Row { let id: UUID; let stream: CoreStream }
    struct Group { let id: String; let rows: [Row] }
    struct PlaybackReceipt { let generation: Int, signature: Int }
    let context = Context()
    var generation = 1, quickFilters = 0, liveSignature = 1
    var publishedSignature: Int? = 1, pendingSignature: Int?
    var isSettled = true
    var quickFilterProfileID = ProfileStore.shared.activeID
    var quickFilterGroups: [Group] = []
    var debridCache: DebridCacheAwareness? = DebridCacheAwareness()
    func playbackReceipt(pin: String?) -> PlaybackReceipt? {
        guard isSettled, pendingSignature == nil, liveSignature == publishedSignature else { return nil }
        return .init(generation: generation, signature: liveSignature)
    }
    func playbackReceiptIsCurrent(_ receipt: PlaybackReceipt, pin: String?) -> Bool {
        receipt.generation == generation && playbackReceipt(pin: pin)?.signature == receipt.signature
    }
}

actor DebridCoordinator {
    static let shared = DebridCoordinator()

    var latestCredentialRevision: UInt64 = 7
    var generation: UInt64 = 1
    var resolvers: [DebridService: any DebridResolving] = [.torBox: TorBoxResolver(apiKey: "fixture")]
    func use(_ providers: [ProbeResolver]) {
        resolvers = Dictionary(uniqueKeysWithValues: providers.map { ($0.service, $0) })
    }
    func browse(_ service: DebridService) {
        if service == .realDebrid {
            resolvers = [service: RealDebridResolver(apiKey: "fixture")]
        } else if service == .allDebrid {
            resolvers = [service: AllDebridResolver(apiKey: "fixture")]
        } else {
            resolvers = [service: PremiumizeResolver(apiKey: "fixture")]
        }
    }
    func nominateTorBoxElsewhere(_ hash: String) {
        resolvers[.realDebrid] = RealDebridResolver(apiKey: "fixture")
        confirmedProviders[hash] = .torBox
    }
    var confirmedProviders: [String: DebridService] = [:]
    func selectOtherService(_ hash: String) { confirmedProviders[hash] = .realDebrid }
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
    let taskRegistry = DebridProviderTaskRegistry()
    func reresolveOwned(service: DebridService, infoHash: String, torrentId: Int?, fileId: Int?, fileIdx: Int?,
                        episode: DebridEpisode?, requiresSemanticSelection: Bool,
                        inheritedOwner owner: UsenetLocalResolver.NativeOwner,
                        expectedRevision: UInt64, installedServiceID: UUID? = nil) async throws -> DebridPlaybackRef {
        guard service == .torBox, await InstalledDebridAccess.shared.permits(installedServiceID, service), await owner.isCurrent(), await DebridKeys.shared.revision == expectedRevision else {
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

    static func testLibraryOrder() async {
        let first = UUID(), second = UUID(), cached = UUID(), sibling = UUID()
        let session = CloudSourceSession()
        let active = CloudSourceSession.Check(isCurrent: { DebridKeys.shared.revision == 7 },
            verify: { CloudSourceOrder(ids: [first]) })
        session.start(active)
        for _ in 0..<100 where session.state == .checking { try? await Task.sleep(for: .milliseconds(2)) }
        check(session.activeOrder?.ids == [first], "a manual check can promote verified source occurrences")
        DebridKeys.shared.revision += 1
        check(session.activeOrder == nil, "retired keys hide the order immediately")
        DebridKeys.shared.revision = 7
        session.start(active)
        session.clear()
        try? await Task.sleep(for: .milliseconds(10))
        check(session.state == .idle && session.activeOrder == nil, "a dismissed check cannot restore the order")
        let ranked = [cached, sibling, second, first, sibling, first]
        let order = CloudSourceOrder(ids: [first, second])
        check(order.promoted(ranked, id: { $0 }) == [second, first, first, cached, sibling, sibling],
              "library first keeps every occurrence and existing order within tiers")
        check(CloudSourceOrder(ids: []).promoted(ranked, id: { $0 }) == ranked && ranked.first == cached,
              "no proof leaves input untouched")
        let hash = String(repeating: "a", count: 40)
        var unverified = CoreStream(infoHash: hash)
        unverified.installedServiceID = UUID()
        let claim = DebridProviderEvidence(hash: hash, service: .torBox, revision: 7,
                                         owner: UsenetLocalResolver.captureNativeOwner())
        check(!claim.admits(unverified, revision: 7),
              "a hash badge cannot authorise an unknown installation")
        let filename = "Show.S01E02.mkv"
        let proof = CloudSourceFile(hash: hash.uppercased(), filename: filename, bytes: 900)!
        let other = CloudSourceFile(hash: hash, filename: filename, bytes: 901)!
        let siblingFile = CloudSourceFile(hash: hash, filename: "Show.S01E03.mkv", bytes: 900)!
        check(CloudSourceFile(hash: "bad", filename: filename, bytes: 900) == nil &&
              CloudSourceFile(hash: hash, filename: "show/film.mkv", bytes: 900) == nil &&
              CloudSourceFile(hash: hash, filename: "Movie.mkv", bytes: 0) == nil,
              "unverifiable source fields cannot qualify")
        var stream = CoreStream(infoHash: hash, behaviorHints: .init(filename: filename, videoSize: 900))
        check(CloudSourceFile(stream: stream) == proof, "source identity uses structured fields")
        stream.fileIdx = -1
        check(CloudSourceFile(stream: stream) == nil, "invalid torrent index is never a match")
        stream.fileIdx = 2
        stream.externalUrl = "https://fixture.invalid/film"
        check(CloudSourceFile(stream: stream) == nil, "a competing external route is not a cloud file")
        let provider = TorBoxResolver(apiKey: "fixture")
        let episode = DebridEpisode(season: 1, episode: 2)
        let transport = FixtureTransport.shared
        let model = SourceListModel()
        model.quickFilterGroups = [.init(id: "first", rows: [.init(id: first, stream: .init(infoHash: hash,
            behaviorHints: .init(filename: filename, videoSize: 900)))])]
        model.debridCache?.cachedHashes = [hash]
        model.debridCache?.cachedProviderByHash = [hash: DebridService.torBox.rawValue]
        await transport.reset(.cloud)
        let checkOrder = model.libraryCheck(meta: PlaybackMeta(), isEpisode: true, filter: nil)
        session.start(checkOrder)
        for _ in 0..<100 where session.state == .checking { try? await Task.sleep(for: .milliseconds(2)) }
        check(session.activeOrder?.ids == [first], "the displayed source list supplies a verified order")
        model.liveSignature += 1
        check(checkOrder?.isCurrent() == false && session.activeOrder == nil,
              "a live contributor or preference change hides order before coalesced republication")
        model.liveSignature -= 1
        model.debridCache?.tagsCurrent = false
        check(checkOrder?.isCurrent() == false && session.activeOrder == nil,
              "stale provider ownership hides order even when raw tags remain")
        session.clear()
        for mode in [FixtureTransport.Mode.cloud, .cloudReordered, .cloudEdited, .cloudCachedPartial,
                     .cloudDuplicateID, .cloudMissingFlag, .cloudDuplicateRow, .cloudArchive, .cloudQueued] {
            await transport.reset(mode)
            let matches = try? await provider.matchingLibraryFiles([proof, other, siblingFile],
                episode: episode, current: { true })
            let stats = await transport.count()
            let positive = mode == .cloud || mode == .cloudReordered
            check(matches == (positive ? [proof] : []) && stats.links == 0 && stats.creates == 0 &&
                  stats.reads == (positive ? 2 : 1), "compare verified file without linking or creating \(mode)")
        }
        await transport.reset(.cloud)
        await transport.retireOnResponse { DebridKeys.shared.revision += 1 }
        let expired = try? await provider.matchingLibraryFiles([proof], episode: episode,
            current: { await DebridKeys.shared.revision == 7 })
        let retiredReads = await transport.count()
        check(expired == nil && retiredReads.reads == 1, "a retired comparison cannot verify another file")
        DebridKeys.shared.revision = 7
        await transport.reset(.cloud)
        await transport.changeFileAfterList()
        let changed = try? await provider.matchingLibraryFiles([proof], episode: episode, current: { true })
        check(changed?.isEmpty == true, "a replaced transfer file cannot be promoted")
        await transport.reset(.cloud)
        let coordinator = DebridCoordinator()
        let listing = DebridLibraryItem.Listing.capture()
        let overflow = try? await provider.matchingLibraryFiles(Array(repeating: proof, count: 101),
            episode: episode, current: { true })
        let otherRoute = DebridCoordinator()
        await otherRoute.selectOtherService(proof.hash)
        let skipped = try? await otherRoute.compareLibraryFiles([proof], attributed: [], episode: episode,
            listing: listing, current: { true })
        let skippedStats = await transport.count()
        check(overflow == nil && skipped?.isEmpty == true && skippedStats.reads == 0,
              "oversized and differently routed batches cannot query the library")
        let multiple = DebridCoordinator()
        await multiple.nominateTorBoxElsewhere(proof.hash)
        let unrelated = try? await multiple.compareLibraryFiles([proof], attributed: [], episode: episode,
            listing: listing, current: { true })
        let unbound = await transport.count()
        check(unrelated?.isEmpty == true && unbound.reads == 0,
              "another screen's provider nomination cannot authorize a library order")
        await transport.reset(.cloud)
        let bound = try? await multiple.compareLibraryFiles([proof], attributed: [proof.hash], episode: episode,
            listing: listing, current: { true })
        check(bound == [proof], "the source list's own TorBox attribution still permits comparison")
        await transport.reset(.cloud)
        await transport.duplicateNextKey()
        let malformed = try? await provider.matchingLibraryFiles([proof], episode: episode, current: { true })
        let badStats = await transport.count()
        check(malformed == nil && badStats.reads == 1, "ambiguous library JSON prevents file requests")
        await transport.reset(.cloud)
        let retired = try? await coordinator.compareLibraryFiles([proof], attributed: [], episode: episode,
            listing: listing, current: { false })
        let before = await transport.count()
        check(retired == nil && before.reads == 0, "retired source scope cannot start a comparison")
        let verified = try? await coordinator.compareLibraryFiles([proof], attributed: [], episode: episode,
            listing: listing, current: { true })
        let after = await transport.count()
        check(verified == [proof] && after.reads == 2 && after.links == 0 && after.creates == 0,
              "coordinator checks library membership independently of the cache")
        await transport.reset(.cloud)
        await transport.retireOnResponse { DebridKeys.shared.revision += 1 }
        let rotated = try? await coordinator.compareLibraryFiles([proof], attributed: [], episode: episode,
            listing: listing, current: { true })
        let final = await transport.count()
        check(rotated == nil && final.reads == 1, "rotating a key during a comparison prevents the file request")
        DebridKeys.shared.revision = 7
    }

    static func testInventory() async {
        let transport = FixtureTransport.shared
        let coordinator = DebridCoordinator()
        await coordinator.browse(.allDebrid)
        await transport.page(body: """
        {"status":"success","data":{"magnets":[{"id":3,"statusCode":4,"links":[
            {"link":"one","filename":"Film.mkv","size":9223372036854775807},
            {"link":"two","filename":"Notes.txt","size":100}
        ]}]}}
        """)
        let unknownSize = await coordinator.cloudLibrary()[.allDebrid]
        check(unknownSize?.items.first?.size == 0, "an unrepresentable aggregate file size does not trap")
        await transport.page(body: """
        {"status":"success","data":{"magnets":[
            {"statusCode":4,"links":[{"link":"first","filename":"First.mkv","size":20}]},
            {"statusCode":4,"links":[{"link":"second","filename":"Second.mkv","size":30}]},
            {"id":4,"statusCode":4,"links":[{"link":"third","filename":"Third.mkv","size":40}]}
        ]}}
        """)
        let unnamed = await coordinator.cloudLibrary()[.allDebrid]
        check(unnamed?.items.map(\.name) == ["First.mkv", "Second.mkv", "Third.mkv"],
              "distinct restricted links without magnet ids do not collide")
        await transport.page(body: #"{"status":"error"}"#)
        let adError = await coordinator.cloudLibrary()[.allDebrid]
        check(adError?.items.isEmpty == true && adError?.problem == .interrupted, "a rejected list is not an empty library")
        await coordinator.browse(.realDebrid)
        await transport.reset(.cloud)
        await transport.page(offset: 0, body: #"[{"id":"job","status":"downloading"}]"#, total: 2)
        let filtered = await coordinator.cloudLibrary()
        check(filtered[.realDebrid] != nil, "a filtered first page still offers the remaining transfers")
        guard let first = filtered[.realDebrid], first.items.isEmpty, first.rawCount == 1, first.more else {
            check(false, "advance past an unfinished transfer")
            return
        }
        func jobs(_ ids: Range<Int>, status: String = "downloaded") -> String {
            "[" + ids.map { #"{"id":"t\#($0)","filename":"\#($0).mkv","status":"\#(status)"}"# }.joined(separator: ",") + "]"
        }
        await transport.page(offset: 1, body: jobs(2..<3), total: 2)
        let complete = await coordinator.browseCloud(first, .next)
        check(complete?.items.first?.providerId == "t2" && complete?.more == false, "page offset counts all jobs")

        await transport.page(offset: 0, body: jobs(0..<200))
        guard let page1 = await coordinator.cloudLibrary()[.realDebrid] else { check(false, "first 200"); return }
        await transport.page(offset: 200, body: jobs(0..<200))
        let repeated = await coordinator.browseCloud(page1, .next)
        check(repeated?.items.count == 200 && repeated?.problem == .incomplete && repeated?.more == false,
              "a repeated page cannot loop or erase known rows")
        await transport.page(offset: 200, body: "", status: 401)
        let expired = await coordinator.browseCloud(page1, .next)
        check(expired?.items.count == 200 && expired?.problem == .signIn && expired?.retry == nil && expired?.more == false,
              "a later 401 keeps the files and flags the provider")
        await transport.page(offset: 200, body: "", status: 503)
        guard let partial = await coordinator.browseCloud(page1, .next), let retry = partial.retry else {
            check(false, "offer retry")
            return
        }
        check(partial.items.count == 200 && partial.rawCount == 200 && partial.problem == .interrupted,
              "interruption leaves a retryable cursor and the previous rows")
        await transport.page(offset: 200, body: jobs(199..<399), total: 402)
        guard let page2 = await coordinator.browseCloud(partial, retry) else { check(false, "retry"); return }
        await transport.page(offset: 400, body: jobs(399..<401), total: 402)
        let last = await coordinator.browseCloud(page2, .next)
        check(last?.items.map(\.providerId) == (0..<401).map { "t\($0)" } && last?.rawCount == 402 &&
              last?.items.allSatisfy { $0.listing == page1.listing } == true && last?.more == false &&
              last?.problem == nil, "401 eligible transfers in order across three overlapping pages")
        await transport.page(offset: 200, body: "", status: 204)
        let end = await coordinator.browseCloud(page1, .next)
        check(end?.items.count == 200 && end?.problem == nil && end?.more == false, "204 ends an exact-sized list")
        await transport.page(offset: 200, body: jobs(200..<401))
        let oversized = await coordinator.browseCloud(page1, .next)
        check(oversized?.items.count == 200 && oversized?.problem == .interrupted, "reject oversized replies")
        let before = await transport.count()
        DebridKeys.shared.revision += 1
        let retired = await coordinator.browseCloud(page1, .next)
        DebridKeys.shared.revision -= 1
        let after = await transport.count()
        check(retired == nil && before.reads == after.reads, "no read through an expired cloud selection")
        await transport.page(offset: 200, body: jobs(200..<201))
        await transport.retireOnResponse { ProfileStore.shared.activeID = UUID() }
        let stale = await coordinator.browseCloud(page1, .next)
        check(stale == nil, "never append after switching viewer in flight")

        await transport.reset(.alignedFiles)
        await transport.page(offset: 0, body: #"[{"id":"job","status":"downloaded"}]"#)
        guard let item = await coordinator.cloudLibrary()[.realDebrid]?.items.first else {
            check(false, "select a ready item")
            return
        }
        await transport.retireOnResponse { DebridKeys.shared.revision += 1 }
        let result = try? await coordinator.resolveLibraryItem(item)
        let mutations = await transport.edits
        check(result == nil && mutations.isEmpty, "a key change during info prevents the next link request")
        DebridKeys.shared.revision = 7
        await transport.reset(.cloud)
        await coordinator.browse(.premiumize)
        await transport.page(body: #"{"status":"success","folder_id":"root","content":[{"type":"folder","id":"tv+&","name":"TV"}]}"#)
        let root = await coordinator.cloudLibrary()
        check(root[.premiumize] != nil, "a folder-only root is browsable")
        guard let directory = root[.premiumize], let folder = directory.folders.first else {
            check(false, "find a child folder")
            return
        }
        let pending = await transport.count()
        let outside = await coordinator.browseCloud(directory, .enter(.init(id: "other", name: "TV")))
        let invalidParent = await coordinator.browseCloud(directory, .parent)
        let unchanged = await transport.count()
        check(outside == nil && invalidParent == nil && pending.reads == unchanged.reads, "navigation stays inside this reply")
        await transport.page(folder: folder.id, body: #"{"status":"success","folder_id":"wrong","content":[]}"#)
        let wrong = await coordinator.browseCloud(directory, .enter(folder))
        check(wrong?.problem == .interrupted && wrong?.folders == directory.folders && wrong?.path == [],
              "a mismatched folder reply leaves the current folder intact")
        let nested = """
        {"status":"success","folder_id":"tv+&","content":[
          {"type":"folder","id":"root","name":"root"},
          {"type":"folder","id":"tv+&","name":"current"},
          {"type":"folder","id":"next","name":"Season 2"},
          {"type":"file","id":"v","name":"Feature.mkv","link":"https://fixture.invalid/v"},
          {"type":"file","id":"n","name":"One.mkv","link":"https://fixture.invalid/a"},
          {"type":"file","id":"m","name":"Two.mkv","stream_link":"https://fixture.invalid/a"}
        ]}
        """
        await transport.page(folder: folder.id, body: nested)
        guard let inside = await coordinator.browseCloud(directory, .enter(folder)), let next = inside.folders.first else {
            check(false, "enter a child")
            return
        }
        check(inside.path == [folder] && inside.items.map(\.providerId) == ["v"] &&
              inside.folders.map(\.id) == ["next"] && inside.problem == .incomplete,
              "folder navigation hides cycles and ambiguous links and keeps the valid siblings")
        await transport.page(folder: next.id, body: #"{"status":"success","folder_id":"next","content":[]}"#)
        guard let empty = await coordinator.browseCloud(inside, .enter(next)) else { check(false, "empty folder"); return }
        await transport.page(folder: folder.id, body: nested)
        let back = await coordinator.browseCloud(empty, .parent)
        check(empty.items.isEmpty && empty.path.count == 2 && back?.path == [folder] && back?.items == inside.items,
              "navigate back through an empty folder")
        await transport.page(body: #"{"status":"success","folder_id":"root","content":[]}"#)
        let atRoot = await coordinator.browseCloud(inside, .parent)
        check(expired?.landing(from: page1, after: .next) == .file(page1.items[199].id),
              "sign-in replaces the footer, so focus the final retained file")
        check(partial.landing(from: page1, after: .next) == .footer(.realDebrid),
              "remote stays on retry after an interruption")
        check(page2.items.count == 399 && page2.landing(from: partial, after: retry) == .file(page2.items[200].id) &&
              last.map { $0.items.count == 401 && $0.landing(from: page2, after: .next) == .file($0.items[399].id) } == true,
              "page overlap lands on the first new file, including the last batch")
        check(end?.landing(from: page1, after: .next) == .file(page1.items[199].id),
              "an empty final batch keeps the remote at the last visible file")
        check(inside.landing(from: directory, after: .enter(folder)) == .folder(next.id) &&
              empty.landing(from: inside, after: .enter(next)) == .parent &&
              back?.landing(from: empty, after: .parent) == .folder(next.id),
              "folder navigation keeps Back reachable and returns to the selected child")
        check(atRoot?.landing(from: inside, after: .parent) == .reload,
              "empty root returns the remote to Refresh")
        let reads = await transport.count()
        await transport.page(body: """
        {"status":"success","content":[
            {"type":"file","id":"","name":"First.mkv","link":"https://fixture.invalid/a"},
            {"type":"file","id":"","name":"Second.mkv","link":"https://fixture.invalid/b"},
            {"type":"file","id":"https://fixture.invalid/a","name":"Third.mkv","link":"https://fixture.invalid/c"},
            {"type":"file","id":"four","name":"Fourth.mkv","link":"https://fixture.invalid/d#begin"},
            {"type":"file","id":"five","name":"Fifth.mkv","stream_link":"https://fixture.invalid/d#end"}
        ]}
        """)
        let independent = await coordinator.cloudLibrary()[.premiumize]
        check(independent?.items.map(\.name) == ["First.mkv", "Second.mkv", "Third.mkv"],
              "blank ids use distinct keys and links differing only by fragment remain ambiguous")
        check(atRoot?.path == [] && reads.creates == 0 && reads.links == 0, "return to root without a link or upload request")
    }

    static func testCloudLibrary() async {
        await testInventory()
        await testLibraryOrder()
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
            let hidden = mode == .cloudRejected
                ? rows[.torBox]?.items.isEmpty == true && rows[.torBox]?.problem == .interrupted
                : rows.isEmpty
            check(hidden && stats.reads == 1 && stats.links == 0 && stats.creates == 0,
                  "cloud hides unusable entries and never redeems during browse \(mode)")
        }
        await transport.reset(.cloudOversize)
        let large = await coordinator.cloudLibrary()[.torBox]?.items.first
        check(large?.size == 0, "cloud omits an unrepresentable transfer total")
        for mode in [FixtureTransport.Mode.cloud, .cloudNoState, .cloudZeroFile] {
            await transport.reset(mode)
            guard let item = await coordinator.cloudLibrary()[.torBox]?.items.first else {
                check(false, "missing ready cloud row \(mode)")
                continue
            }
            let result = try? await coordinator.resolveLibraryItem(item)
            let stats = await transport.count()
            check(result != nil && stats.reads == 2 && stats.links == 1 && stats.creates == 0,
                  "cloud confirms the selected transfer at play \(mode)")
        }
        await transport.reset(.cloud)
        guard let item = await coordinator.cloudLibrary()[.torBox]?.items.first else {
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
            guard let active = await context.cloudLibrary()[.torBox]?.items.first else {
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
        check(fresh[.torBox]?.items.count == 1, "an immediate reload after changing keys does not cache an empty cloud")
        DebridKeys.shared.revision = 7
        await transport.reset(.cloud)
        guard let current = await coordinator.cloudLibrary()[.torBox]?.items.first else {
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
            guard let active = await coordinator.cloudLibrary()[.torBox]?.items.first else {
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

    static func testInstalledServices() async {
        let preferences = InstalledDebridAccess.shared
        let viewer = UUID()
        let anonymous = UUID()
        func key(_ address: String, _ profile: UUID, _ account: String = "one") -> String {
            InstalledDebridAccess.slot(namespace: account, profile: profile, transport: address)
        }
        let one = key("https://fixture.invalid/Key/manifest.json", viewer)
        let two = key("https://fixture.invalid/key/manifest.json", viewer)
        check(one != two && !one.contains("fixture.invalid") && !one.contains("Key") &&
              one != key("https://fixture.invalid/Key/manifest.json", anonymous) &&
              one != key("https://fixture.invalid/Key/manifest.json", viewer, "two"),
              "settings distinguish exact configuration, account and profile without storing transports")
        let first = preferences.bind(slot: one, current: { true })
        check(first.services == Set(DebridService.allCases) && preferences.save([.torBox], replacing: first),
              "unconfigured installations retain prior behavior until restricted")
        check(!preferences.save([.premiumize], replacing: first) && preferences.playbackSlot(for: first.id) == "",
              "a stale editor or playback record cannot recreate an unrestricted grant")
        let attached = FixtureViewer()
        let tor = preferences.bind(slot: one, current: { attached.isActive })
        let second = preferences.bind(slot: two, current: { true })
        check(tor.services == [.torBox] && second.services == Set(DebridService.allCases) &&
              preferences.save([.premiumize], replacing: second) && !preferences.permitsLegacy(one, service: .realDebrid),
              "changing one installation preserves the other and prevents an unattributed legacy override")
        let premium = preferences.bind(slot: two, current: { true })
        FixtureSettings.slots["damaged"] = ["torBox", "unknown"]
        let damaged = preferences.bind(slot: "damaged", current: { true })
        check(damaged.services.isEmpty && !preferences.permits(damaged.id, .torBox),
              "unknown saved services never broaden a restriction")
        var batch = InstalledServiceBatch()
        batch.insert("first", origin: tor.id)
        batch.insert("second", origin: premium.id)
        batch.insert("unknown", origin: UUID())
        batch.insert("damaged", origin: damaged.id)
        batch.insert("both", origin: tor.id)
        batch.insert("both", origin: premium.id)
        let relay = DebridCoordinator()
        let torBox = ProbeResolver(.torBox), premiumize = ProbeResolver(.premiumize)
        let denied = ProbeResolver(.realDebrid)
        await relay.use([torBox, premiumize, denied])
        let result = await relay.cacheCheck(permissions: batch)
        let torReads = await torBox.probes, premiumReads = await premiumize.probes, otherReads = await denied.probes
        let receipts = await torBox.origins
        check(!receipts.isEmpty && receipts == batch.origins,
              "an installation check survives the detached provider worker")
        check(torReads == [["first"]] && premiumReads == [["second"]] && otherReads.isEmpty,
              "cache probes disclose only permitted hashes and intersect duplicate installations")
        if case .success(let rows) = result {
            check(rows.mapValues(\.service) == ["first": .torBox, "second": .premiumize],
                  "cache replies cannot nominate an unrequested provider or hash")
        } else { check(false, "provider checks complete for restricted rows") }
        let bridge = CoreBridge.shared
        let profiles = ProfileStore.shared
        let profileID = profiles.activeID!
        let transport = "https://fixture.invalid/manifest.json"
        bridge.nativeFacade = .init(registryBinding: .init(profileID: profileID.uuidString))
        bridge.addonsForManagement = [.init(transportUrl: transport)]
        defer { bridge.addonsForManagement = [] }
        let installed = bridge.installedDebridChoice(for: transport)!
        let saved = LastStreamStore.Entry(debridOrigin: installed.slot, linkSavedAt: Date())
        check(saved.installedServiceID == installed.id && bridge.installedDebridChoice(for: "same name") == nil,
              "a saved source rebinds to the exact live transport and never to a manifest label")
        bridge.nativeFacade?.isCurrent = false
        check(bridge.installedDebridChoice(for: transport) == nil &&
              !preferences.permits(saved.installedServiceID, .torBox),
              "an outdated inventory cannot issue a new playback grant")
        bridge.nativeFacade?.isCurrent = true
        bridge.addonsForManagement.append(.init(transportUrl: transport))
        check(bridge.installedDebridChoice(for: transport) == nil &&
              !preferences.permits(saved.installedServiceID, .torBox), "ambiguous installation IDs cannot authorize playback")
        bridge.addonsForManagement.removeLast()
        profiles.activeID = UUID()
        check(!preferences.permits(saved.installedServiceID, .torBox), "another profile cannot inherit a service choice")
        profiles.activeID = profileID
        profiles.disabled.insert(transport)
        check(!preferences.permits(saved.installedServiceID, .torBox), "a disabled add-on cannot resurrect a saved link")
        profiles.disabled.removeAll()
        bridge.nativeFacade?.registryBinding?.generation = UUID()
        check(!preferences.permits(installed.id, .torBox) && saved.installedServiceID != installed.id,
              "a new registry retires the old process-local playback grant")
        let current = bridge.installedDebridChoice(for: transport)!
        check(preferences.save([.premiumize], replacing: current), "a replacement generation can tighten playback")
        let stale = await CWResume.resolvedURL(for: saved)
        let noHash = await CWResume.resolvedURL(for: .init(debridOrigin: current.slot, infoHash: "", linkSavedAt: Date()))
        let legacy = await CWResume.resolvedURL(for: .init(linkSavedAt: Date()))
        check(stale.url.isFileURL && !stale.refreshed && noHash.url.isFileURL && legacy.url.isFileURL,
              "a fresh, hashless or legacy link cannot bypass a changed permission")
        attached.isActive = false
        let cancelled = await InstalledServiceRequest.$origins.withValue([tor.id]) {
            do { try await InstalledServiceRequest.check(); return false }
            catch is CancellationError { return true }
            catch { return false }
        }
        let retired = await relay.cacheCheck(permissions: batch)
        let reads = await torBox.probes
        if case .failure = retired {
            check(cancelled && reads == torReads, "retiring an installation blocks both pending and later reads")
        } else { check(false, "an old batch cannot run under a replacement account") }
    }

    @MainActor final class FixtureViewer { var isActive = true }

    static func testProviderInventory() {
        let target = DebridEpisode(season: 1, episode: 2)
        func row(_ id: Int, _ name: String, _ short: String = "") -> DebridFile {
            DebridFile(id: id, name: name, shortName: short, size: 100 + Int64(id), mimetype: nil)
        }
        let fourth = DebridEpisode(season: 2, episode: 4)
        for title in [".Episode.4", ".Ep.04", ".Episode4", " - EPISODE 004", ".Episode.04.x265", " - Episode 4 -"] {
            let episode = row(4, "Show.S02E04\(title).1080p.mkv")
            check(DebridResolve.episodeMatches(episode, episode: fourth, directRow: true),
                  "the title repeats the requested episode number \(title)")
            check(DebridResolve.verifiedFile([episode], episode: fourth)?.id == 4,
                  "the same episode is eligible in a pack \(title)")
        }
        for claim in ["S02E05.Episode.4", "S02E04.Episode.5", "S02E04.Ep.41", "S02E04.Episode.4-5",
                      "S02E04.Episode.4-E05", "S02E04.Ep.4.and.5", "S02E04.Episode.4.Episode.5",
                      "S02E04.Episode.4E05", "S02E04.Episode.4x05", "S02E04.Episode.4.S03E04"] {
            let episode = row(5, "Show.\(claim).1080p.mkv")
            check(!DebridResolve.episodeMatches(episode, episode: fourth, directRow: true) &&
                  DebridResolve.verifiedFile([episode], episode: fourth) == nil,
                  "a numbered title cannot hide another episode \(claim)")
        }
        let third = DebridEpisode(season: 3, episode: 5)
        for folder in ["S01-S09", "Season 1-5", "S01, S02, S03", "S01 to S05", "S02 + S03",
                       "Seasons 1, 2, and 3", "S01, S02, & S03", "Season 1, + 3", "S01,_and_S03",
                       "Season 1 2 3 4 5", "Seasons 1 through 5", "S01 thru S05", "S01 ~ S05",
                       "S01_S05", "S01 bis S05", "S01 (2008) - S05 (2013)", "S01 y S02 y S03",
                       "Seasons.1.2.3.4.5", "S01 (2008-2013) S01-S05", "S01.02.03.04", "1st to 5th Season", "S1 - 2 - 3 - 4", "S1.1999.S3.2001",
                       "S01.S03", "S01-03", "S02 and 3", "S01 - S03 Episodes", "Season 1, 3", "S01 & 03", "S01 a S04",
                       "S01.to.S08", "S01 - S08", "S1–S3", "S01-S05.COMPLETE/S03", "S01-S02 + S03",
                       "S01-02, S03-S06", "S03", "Season 3 (2024)", "3rd Season"] {
            let label = "Show \(folder) 1080p BluRay x265"
            let file = row(7, "\(label)/Show.S03E05.mkv", "Show.S03E05.mkv")
            check(DebridResolve.verifiedFile([file], episode: third)?.id == 7 &&
                  DebridResolve.verifiedFile([file], episode: third, fileID: 7)?.id == 7,
                  "a pack containing season 3 permits its proven episode \(folder)")
            check(DebridResolve.episodeMatches(row(1, "\(label)\nShow.S03E05.mkv\nDTS-HD / AC3"),
                                               episode: third, directRow: true),
                  "a slash in the add-on display does not change the season \(folder)")
            check(DebridResolve.verifiedFile([row(1, "\(label)/opaque.mkv")], episode: third) == nil &&
                  DebridResolve.verifiedFile([row(1, "\(label)/Show.S03E06.mkv")], episode: third) == nil,
                  "the season range cannot choose the episode \(folder)")
        }
        for folder in ["S02", "Season 2 (2004)", "S01-S02", "S01-S08/Season 2", "S01-S02/Season 3",
                       "S01, S02, and 4", "Season 1, and 3 Episodes", "S01, and 3.1 audio",
                       "S01, S02, S04", "S01 and 4", "S01 5.1", "S01.5.1", "S01 - 2024",
                       "S01 - 8 Episodes", "S01.to.10.Eps", "S01 - 3 ep", "S1 - 03Episode", "S01 - 8-episodes",
                       "S01 03 Episodes", "S01 3-episodes", "S01 3.1", "S01 03.1", "Season 1 1080p",
                       "S01 (2008) S01", "Season 1 2 4 5", "S1 through 2", "S01 bis S02", "S01_S05/S02",
                       "S01 - 5.1", "S01 - 1080p", "S01-S02 + S04-S07", "2nd Season"] {
            let file = row(7, "Show \(folder)/Show.S03E05.mkv")
            check(DebridResolve.verifiedFile([file], episode: third) == nil &&
                  DebridResolve.verifiedFile([file], episode: third, fileID: 7) == nil,
                  "missing season or conflicting inner directory still blocks the file \(folder)")
        }
        for suffix in [".002.1080p", ".02.Mijo", " 02 of 10", ".013.1080p", " (E15)",
                       ".01.00.PM-02.00.PM", ".08.00.A.M.", ".03.10.2024", ".03-10-2024"] {
            let name = "Show.S01E02" + suffix + ".mkv"
            check(DebridResolve.verifiedFile([row(1, name)], episode: target)?.id == 1,
                  "a repeated number, running number, date or clock can follow an exact episode \(name)")
        }
        for suffix in [".03", "_03", " 03", " (E03)", ".03.1080p", ".03.10", ".03.25.1234",
                       " 03 of 10", " (E01)", " (E02-E05)", ".03.Old.Title", ",E03", "~E07"] {
            let name = "Show.S01E02" + suffix + ".mkv"
            check(DebridResolve.verifiedFile([row(1, name)], episode: target) == nil,
                  "an adjacent episode, malformed clock or second member cannot become a running number \(name)")
        }
        for marker in ["S01E02", "S01 E02", "S01EP02", "1x02", "Season 1 Episode 2", "S01E02v2.x265"] {
            let name = "Show \(marker).Show.S01E02.mkv"
            check(DebridResolve.verifiedFile([row(1, name)], episode: target)?.id == 1,
                  "a repeated coordinate still identifies a single member \(name)")
        }
        for marker in ["S01E03", "S02 E02", "1x03", "S01E02E03", "S01E02v2-03", "S01E02.x265-E03",
                       "S01E02junk", "S01E02+03", "S01E02-03", "S01E02-E03"] {
            for name in ["Show \(marker).Show.S01E02.mkv", "Show.S01E02.Show \(marker).mkv"] {
                check(DebridResolve.verifiedFile([row(1, name)], episode: target) == nil,
                      "a repeated label cannot conceal a second episode or range \(name)")
            }
        }
        for pack in ["S01 E01-E10", "S01.E01-E10", "S01 E01 - E10", "S01EP01-EP10",
                     "S01E01-E10", "S01E01-10", "S01E01-S01E10", "S01 E02–S01 E10", "S01E01-E02"] {
            let parent = "Show.\(pack).2160p"
            check(DebridResolve.verifiedFile([row(1, parent + "/Show.S01E02.mkv")], episode: target)?.id == 1,
                  "a pack includes the requested single episode \(pack)")
            for file in [parent + ".mkv", parent + "/Show.S01E03.mkv", parent + "/file.mkv"] {
                check(DebridResolve.verifiedFile([row(1, file)], episode: target) == nil,
                      "a range is not the member \(file)")
            }
        }
        for pack in ["S01 E05-E10", "S01E01-S02E10", "S01E02-S02E10", "S01E02-E10 E03",
                     "S01E01-E10 S01E03", "S01E01-10-E11", "S01E01-E10 E04", "S01E01-E10 S02"] {
            check(DebridResolve.verifiedFile([row(1, "Show.\(pack)/Show.S01E02.mkv")], episode: target) == nil,
                  "a conflicting pack vetoes even the right member \(pack)")
        }
        let real = row(1, "Sample Pack/Show.S01E02.mkv", "Show.S01E02.mkv")
        for name in ["Show.S01E02/opaque.mkv", "Show.S01E01-E40/opaque.mkv", "Season 2/Show.S01E02.mkv",
                     "Show.S01E02.sAmPlE.mkv", "Show.S01E02.sample02.mkv", "Show.S01E02.01sample.mkv",
                     "Show.S01E02.Samples.mkv", "Show.S01E02.SampleClip.mkv", "Show.S01E02.sample720p.mkv",
                     "Show.S01E02.4KSample.mkv", "Show.S01E02.Sample4K.mkv", "Show.S01E02.SampleClip01.mkv",
                     "Show.S01E02Sample.mkv", "Show.S01E02.1080pSample.mkv", "Show.S01E02.720iSaMpLe.mkv",
                     "Show.S01E02.%73ample.mkv", "Show.S01E02\\opaque.mkv", "opaque.mkv"] {
            let candidate = row(2, name)
            check(DebridResolve.verifiedFile([candidate], episode: target) == nil &&
                  DebridResolve.verifiedFile([candidate], episode: target, fileID: 2) == nil,
                  "an unproven leaf cannot authorize either automatic selection or ID renewal \(name)")
        }
        for name in ["Sample Pack/Show.S01E02.mkv", "Show.Resampled.S01E02.mkv", "The.Sampler.S01E02.mkv",
                     "Season 1/Show.S01E02.mkv", "Show.S01E01-E40\\Show.S01E02.mkv"] {
            check(DebridResolve.verifiedFile([row(1, name)], episode: target)?.id == 1,
                  "a complete episode remains selectable \(name)")
        }
        let alias = row(3, "Show.S01E02.mkv", "Show.S01E02.SAMPLE.mkv")
        check(DebridResolve.verifiedFile([alias], episode: target) == nil &&
              DebridResolve.verifiedFile([alias], episode: nil, deliberatePlay: true) == nil,
              "a sample in the provider alias cannot become an episode or a movie")
        for name in ["Show.S01E02Sample.mkv", "Show.S01E02.1080pSample.mkv", "Film.4KSample.mkv",
                     "Film.Sample4K.mkv", "Film.SampleClip01.mkv"] {
            check(DebridResolve.verifiedFile([row(1, name)], episode: nil, deliberatePlay: true) == nil,
                  "an attached sample suffix is not a movie \(name)")
        }
        let otherCut = row(4, "Other/Show.S01E02.mkv")
        let specified = DebridEpisode(season: 1, episode: 2, sourceFilename: real.name)
        check(DebridResolve.verifiedFile([real, otherCut], episode: target) == nil &&
              DebridResolve.verifiedFile([otherCut, real], episode: specified)?.id == real.id &&
              DebridResolve.verifiedFile([otherCut, real], episode: target, fileID: 4)?.id == 4,
              "two valid cuts require precise path or saved ID evidence")
        for prefix in ["2024", "1080", "720", "27"] {
            let hint = DebridEpisode(season: 1, episode: 2, sourceFilename: "\(prefix).Show.S01E02.mkv")
            let wrong = [row(1, "\(prefix).Bonus.mkv"), row(2, "Show.S01E03.mkv")]
            check(DebridResolve.verifiedFile(wrong, episode: hint) == nil &&
                  DebridResolve.verifiedFile(wrong, episode: hint, fileID: 1) == nil,
                  "a shared prefix cannot turn a bonus into a numbered episode \(prefix)")
        }
        for (source, bonus) in [
            ("Show - 1080.S01E02.mkv", "Bonus - 1080.Behind.The.Scenes.mkv"),
            ("Show.S01E02 - 2024.mkv", "Bonus - 2024.mkv"),
            ("Show - 2160.mkv", "Bonus - 2160.mkv"),
            ("Show - 27.Title.mkv", "Bonus - 27.mkv"),
            ("Show - 27.mkv", "Bonus - 27.Behind.The.Scenes.mkv")
        ] {
            let hint = DebridEpisode(season: 1, episode: 2, sourceFilename: source)
            let wrong = [row(1, bonus), row(2, "Show.S01E03.mkv")]
            check(DebridResolve.verifiedFile(wrong, episode: hint) == nil &&
                  DebridResolve.verifiedFile(wrong, episode: hint, fileID: 1) == nil,
                  "a dash year, resolution or title fragment cannot prove an episode \(source) / \(bonus)")
        }
        let numbered = DebridEpisode(season: 1, episode: 1080)
        check(DebridResolve.verifiedFile([row(4, "Show.S01E1080.mkv")], episode: numbered, fileID: 4)?.id == 4,
              "explicit episode and file IDs remain valid even when the number resembles a resolution")
        let tagged = DebridEpisode(season: 2, episode: 3, sourceFilename: "[Group] Show - 027v2 [2160p].mkv")
        check(DebridResolve.verifiedFile([row(4, "Show - 27.mkv")], episode: tagged)?.id == 4,
              "a revision and bracketed release tags preserve an independent absolute episode")
        let cut = DebridEpisode(season: 1, episode: 2, sourceFilename: "CutA/Show.S01E02.mkv")
        let cutB = row(3, "CutB/Show.S01E02.mkv")
        let cutC = row(2, "CutC/Alternate.S01E02.mkv")
        check(DebridResolve.verifiedFile([cutB, cutC], episode: cut) == nil &&
              DebridResolve.verifiedFile([cutB], episode: cut) == nil,
              "a different named folder cannot impersonate the requested cut")
        check(DebridResolve.verifiedFile([row(1, "Show.S01E02.mkv"), cutC], episode: cut)?.id == 1 &&
              DebridResolve.verifiedFile([row(1, "CutA\\Show.S01E02.mkv"), cutB], episode: cut)?.id == 1,
              "an exact normalized path or an unqualified provider name still identifies the cut")
        let qualified = EpisodePlaybackIdentity.FileCandidate(offset: 0, name: cutB.name, size: cutB.size, isVideo: true)
        check(EpisodePlaybackIdentity.pickFileOffset([qualified], season: 1, episode: 2, sourceFilename: cut.sourceFilename) == nil,
              "the generic episode scorer cannot override conflicting qualified paths")
        let absolute = DebridEpisode(season: 2, episode: 3, sourceFilename: "Show - 27.mkv")
        check(DebridResolve.verifiedFile([row(1, "027.mkv"), row(2, "Show - 28.mkv")], episode: absolute)?.id == 1,
              "a bare numeric episode can corroborate a separately supplied absolute number")
        for bytes in [4095, 4096, 4097] {
            let name = String(repeating: "é", count: 2000) + String(repeating: "a", count: bytes - 4001 - "Show.S01E02.mkv".utf8.count)
                + "/Show.S01E02.mkv"
            let hint = DebridEpisode(season: 1, episode: 2, sourceFilename: name)
            let plain = row(1, "Show.S01E02.mkv")
            check((DebridResolve.verifiedFile([plain], episode: hint) != nil) == (bytes <= 4096) &&
                  (DebridResolve.verifiedFile([plain], episode: hint, fileID: 1) != nil) == (bytes <= 4096),
                  "bound a supplied file hint to UTF-8 bytes \(bytes)")
        }
        let raw = ["Show.S01E02/opaque.mkv", "Show.S01E03.mkv"].enumerated().map {
            EpisodePlaybackIdentity.FileCandidate(offset: $0.offset, name: $0.element, size: 500, isVideo: true)
        }
        check(EpisodePlaybackIdentity.pickFileOffset(raw, season: 1, episode: 2) == nil,
              "semantic scoring does not read an episode from a directory")

        var files = [real, row(2, "Show.S01E02/opaque.mkv"), alias, row(5, "Show.S01E03.mkv"),
                     row(6, "Show.S01E02.sample01.mkv"), row(7, "Show.S01E02.srt"), row(8, "Show.S01E02-E03.mkv")]
        var seed: UInt64 = 1
        var orders = Set<[Int]>()
        var correct = 0, ambiguous = 0
        while orders.count < 100 {
            for i in stride(from: files.count - 1, through: 1, by: -1) {
                seed = seed &* 6364136223846793005 &+ 1
                files.swapAt(i, Int((seed >> 32) % UInt64(i + 1)))
            }
            guard orders.insert(files.map(\.id)).inserted else { continue }
            if DebridResolve.verifiedFile(files, episode: target)?.id == real.id { correct += 1 }
            if DebridResolve.verifiedFile(files + [otherCut], episode: target) == nil { ambiguous += 1 }
        }
        check(correct == 100, "the same verified file wins in 100 distinct permutations (\(correct)/100)")

        check(ambiguous == 100, "two verified editions never fall through to the largest in 100 orders (\(ambiguous)/100)")
        let leaf = "Show.S01E02.mkv"
        let sidecar = String(repeating: "x", count: 4092) + ".txt"
        for delta in -1...1 {
            let count = 16_384 + delta
            let many = [real] + (2...count).map { row($0, "notes.txt") }
            check((DebridResolve.verifiedFile(many, episode: target) != nil) == (delta <= 0),
                  "total provider file count \(count), including sidecars")
            let bytes = 4096 + delta
            let name = String(repeating: "é", count: 2000) + String(repeating: "a", count: bytes - 4001 - leaf.utf8.count) + "/" + leaf
            check(name.utf8.count == bytes &&
                  (DebridResolve.verifiedFile([row(1, name)], episode: target) != nil) == (delta <= 0),
                  "provider path UTF-8 byte count \(bytes)")
            let tail = String(sidecar.suffix(4096 + delta - leaf.utf8.count))
            let inventory = [row(1, leaf), row(2, tail)] + (3...2049).map { row($0, sidecar) }
            let total = inventory.reduce(0) { $0 + $1.name.utf8.count }
            check(total == 8 * 1024 * 1024 + delta &&
                  (DebridResolve.verifiedFile(inventory, episode: target) != nil) == (delta <= 0),
                  "aggregate provider path bytes \(total)")
            let prefix = String(sidecar.suffix(4096 + delta - leaf.utf8.count - 2))
            let aliases = [row(1, prefix + "\\" + leaf, leaf), row(2, sidecar, "a")] + (3...2048).map { row($0, sidecar) }
            check(DebridFile.withinBudget(aliases) == (delta <= 0),
                  "an independent alias is charged, a repeated basename is counted once at \(total) bytes")
        }
    }

    static func run() async {
        testProviderInventory()
        await testCloudLibrary()
        // The library tests deliberately switch viewers. Establish the replacement viewer's registry.
        await testInstalledServices()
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
        let libraryItem = DebridLibraryItem(id: "fixture", service: .realDebrid, name: "Film", size: 0,
            added: nil, providerId: "job", torrent: nil, restrictedLink: nil, directLink: nil)
        for mode: FixtureTransport.Mode in [.combinedFiles, .alignedFiles, .moreLinks, .repeatedLink, .replacedListing] {
            await transport.reset(mode)
            let rd = RealDebridResolver(apiKey: "fixture")
            let resolved = try? await DebridResolve.$continuingOwner.withValue({ true }) {
                try await rd.resolveLibraryItem(libraryItem)
            }
            let edits = await transport.edits
            let unrestrict = await transport.lastUnrestricted
            let allowed = mode == .alignedFiles
            let reads = await transport.reads
            check(reads == 1 && (resolved != nil) == allowed && edits == (allowed ? ["link"] : []) &&
                  unrestrict == (allowed ? Data("link=feature".utf8) : nil),
                  "library redemption requires one unique aligned link per selected file \(mode)")
        }
        for mode: FixtureTransport.Mode in [.declaredBelow, .declaredLimit, .declaredOver, .bytesBelow, .bytesLimit,
                                            .bytesOver, .countBeforeDecode, .lengthBeforeTail] {
            await transport.reset(mode)
            let oversized = mode == .declaredOver || mode == .bytesOver
            let deny = oversized || mode == .countBeforeDecode || mode == .lengthBeforeTail
            var valid = false
            do {
                let ref = try await resolver.reresolveLink(infoHash: "chosen", torrentId: 31, fileId: 4,
                    fileIdx: nil, episode: episode, requiresSemanticSelection: true)
                valid = !deny && ref.fileId == 4
            } catch { valid = deny && error as? DebridError == .noMatchingFile }
            let count = await transport.count()
            let stopped = await transport.streamCancelled
            check(valid && count.reads == 1 && count.creates == 0 && count.links == (deny ? 0 : 1) && stopped == oversized,
                  "bounded renewal refuses an invalid inventory before link creation \(mode)")
        }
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
        await transport.reset(.owned)
        let expired = await CWResume.resolvedURL(for: .init(url: "https://fixture.invalid/saved.mkv?expires=1",
            debridTorrentId: 31, debridFileId: 4, linkSavedAt: Date()))
        let renewedStats = await transport.count()
        check(expired.refreshed && expired.fileId == 4 && expired.url.query != "expires=1" &&
              renewedStats.links == 1 && renewedStats.creates == 0,
            "explicit expiry inside the replay window renews the original file without creating a transfer")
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
        let libraryControl = source("app/SourcesShared/CloudSourceOrderControl.swift")
        check(ios.components(separatedBy: "libraryModel: sourceList,").count == 3 &&
              [ios, tv].allSatisfy { $0.contains("CloudSourceOrderControl(session: cloudSession") } &&
              libraryControl.components(separatedBy: "session.start(sourceList.libraryCheck(").count == 2 &&
              libraryControl.contains(".onDisappear { session.clear() }") && !libraryControl.contains(".onAppear"),
              "only the movie and episode source controls start a manual library comparison")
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
            picker.contains("providers: request.providers") &&
            picker.contains("let evidence = providers.evidence(for: chosen)") &&
            picker.contains("for: chosen, episode: episode, providerEvidence: evidence, permitsProviderCreate: true") &&
            picker.contains("guard ref != nil || evidence == nil else { return false }") &&
            !picker.contains("replacingDownloadID:") && !picker.contains("DownloadStore.shared.$records"),
            "a single picker selection keeps its provider facts and never arms a replacement")
        let retry = batch.components(separatedBy: "private func performRetrySwap(").last ?? ""
        check(batch.contains("[first], episode: ep, providers: job.providers") &&
            batch.contains("BatchDownloadMirror.find(for: best") &&
            retry.contains("let fallback = BatchDownloadMirror.directURL(plan.alternate)") &&
            !retry.contains("resolvedPlaybackRef(") && !retry.contains("prepareTorrentStream("),
            "only the first batch row reaches the resolver and no retry can start new provider or peer work")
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
              lines.contains("sourceGenerationAlreadyClaimed: true, preparedMovie: prepared, addon: row.origin.addon, selectedBase: row.origin.id ) { ref?.nativeUsenetLease?.close() }"),
              "late source changes cancel earlier tasks and release rejected leases")
        check(lines.contains("permitsProviderCreate: resolutionBudget.origin == .manual && index == 0 && !continuePeer && heldService == nil") &&
              player.contains("play(episode: target, origin: .retry)") &&
              sharedPlayer.contains("goToEpisode(target, origin: .retry)") &&
              sharedPlayer.contains("goToEpisode(target, origin: .languageRecovery)"),
              "manual episode, language and retry paths carry distinct intent")
        exit(failed == 0 ? 0 : 1)
    }
}
