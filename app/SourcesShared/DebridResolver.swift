import Foundation
import CryptoKit

/// Verbose source-resolve diagnostic probe: every resolve decision logs `[src-probe]` so the debrid
/// resolve, cache-gate, and fail path are traceable end to end. Gated on `VXProbe.enabled`, the same
/// "Diagnostic logging" toggle the rest of VXProbe honors, so a release build with diagnostics off stays
/// silent on the playback hot path (these lines carry infoHash prefixes) and pays nothing.
enum DebridProbe {
    static func log(_ category: String, _ message: String) {
        guard VXProbe.enabled else { return }
        if category.hasPrefix("usenet-") {
            // These producers use fixed outcomes and timings only. Include them in the export the
            // user can share; the historical torrent probes keep their existing console behavior.
            VXProbe.log("usenet", "\(category): \(message)")
        } else {
            NSLog("[src-probe] %@: %@", category, message)
        }
    }
    static func h8(_ s: String) -> String { String(s.prefix(8)) }
    static func since(_ start: Date) -> Int { Int(Date().timeIntervalSince(start) * 1000) }
    static func ms(_ d: Duration) -> Int { Int(d.components.seconds) * 1000 }
    static func usenetFailure(_ error: Error) -> String {
        if let error = error as? DebridError {
            switch error {
            case .noKey: return "no_key"
            case .sessionChanged: return "owner_changed"
            case .invalidKey: return "invalid_key"
            case .notCached: return "not_cached"
            case .noMatchingFile: return "no_matching_file"
            case .notReady: return "pending"
            case .providerError(let message):
                if message.hasPrefix("HTTP "), let status = Int(message.dropFirst(5)), (100...599).contains(status) {
                    return "http_\(status)"
                }
                return "provider_error"
            }
        }
        return UsenetNodeClient.failureReason(error)
    }
}

/// Native in-client debrid resolution: turn a torrent (infohash / magnet) into a DIRECT, streamable
/// HTTPS URL through the user's own debrid account, so cached torrents play instantly without a debrid
/// add-on. The keys live in `DebridKeys.shared`; this is the resolver layer that finally USES them
/// (task #12). Provider-agnostic via `DebridResolving`; TorBox is implemented first (most popular, the
/// only one of the four that also does usenet, and, unlike Real-Debrid, it kept its instant cache-check).
///
/// This file is the resolver ENGINE only: it takes hashes/magnets and returns files/URLs. Wiring it into
/// the source list (badge + rank cached results to the top) and the play path (cached -> instant direct
/// link, fail soft to the torrent engine) is a separate step. Full API specs: Brain
/// `wiki/projects/stremiox/vortx-debrid-implementation.md`.

// MARK: - Query encoding

/// Percent-encoding for query-string VALUES. `CharacterSet.urlQueryAllowed` is the wrong set for a value: it
/// leaves the sub-delimiters `&`, `=`, `+` and `,` intact, so an unescaped value can inject extra params.
/// `valueAllowed` strips those so a joined hash list stays inside its `hash=` parameter.
enum DebridQuery {
    static let valueAllowed: CharacterSet = {
        var set = CharacterSet.urlQueryAllowed
        set.remove(charactersIn: "&=+,")
        return set
    }()
}

// MARK: - Value types

/// One file inside a debrid torrent. `id` is the provider's file id used to request the stream link.
struct DebridFile: Sendable, Equatable {
    let id: Int
    let name: String       // full path within the torrent
    let shortName: String   // filename only (cleaner to parse for SxEy)
    let size: Int64
    let mimetype: String?

    var isVideo: Bool {
        if let m = mimetype?.lowercased(), m.hasPrefix("video/") { return true }
        let candidate = shortName.isEmpty ? name : shortName
        let ext = (candidate as NSString).pathExtension.lowercased()
        return ["mkv", "mp4", "avi", "mov", "ts", "m2ts", "webm", "wmv", "flv", "m4v"].contains(ext)
    }
}

/// A series episode target, for picking the right file in a season pack. Nil for movies.
struct DebridEpisode: Sendable, Equatable {
    let season: Int
    let episode: Int
    let sourceFilename: String?

    init(season: Int, episode: Int, sourceFilename: String? = nil) {
        self.season = season
        self.episode = episode
        self.sourceFilename = sourceFilename
    }
}

enum DebridError: Error, Equatable {
    case noKey
    case sessionChanged
    case invalidKey
    case notCached
    case noMatchingFile
    case notReady          // added but still downloading past the streaming timeout
    case providerError(String)
}

/// The provenance of a natively-resolved debrid link: enough to regenerate a FRESH stream link straight
/// from the provider (skip the add step) when the minted URL has expired. Carried from the resolve site to
/// the play-record so a Continue-Watching resume can `DebridCoordinator.reresolve(...)`. All fields but the
/// URL are the reresolve inputs; `torrentId`/`fileId` are exact provider ids that avoid a re-add. `infoHash`
/// enables a re-add, while `fileIdx` remains source provenance and never indexes provider arrays. Episodic
/// re-add also requires a semantic target. Value type, `Sendable`.
struct DebridPlaybackRef: Sendable, Equatable {
    let url: URL
    let service: DebridService
    let infoHash: String
    let torrentId: Int?
    let fileId: Int?
    let fileIdx: Int?
    /// Usenet provenance for one-shot playback recovery. Nil preserves legacy/direct/torrent references.
    let usenetRoute: DebridUsenetRoute?
    /// Process-local only. Never persisted in history, sent to a provider, or shared with a successor owner.
    let nativeUsenetLease: UsenetNodeClient.OperationLease?

    init(url: URL, service: DebridService, infoHash: String, torrentId: Int?, fileId: Int?, fileIdx: Int?,
         usenetRoute: DebridUsenetRoute? = nil, nativeUsenetLease: UsenetNodeClient.OperationLease? = nil) {
        self.url = url
        self.service = service
        self.infoHash = infoHash
        self.torrentId = torrentId
        self.fileId = fileId
        self.fileIdx = fileIdx
        self.usenetRoute = usenetRoute
        self.nativeUsenetLease = nativeUsenetLease
    }
}

/// One item ALREADY in the user's debrid cloud (a finished torrent / stored file), surfaced by the
/// browsable-library feature so it can be listed and played straight from the account (no add-on, no
/// re-download). `Sendable` value type: it crosses from the resolver actor to the browse UI and back to
/// the same provider's resolver for the on-demand direct-link resolve. The resolution fields are opaque
/// to the UI and interpreted ONLY by the owning provider's resolver (`resolveLibraryItem`): each provider
/// stores what its own resolve leg needs (a torrent+file id, a link to unlock, or an already-direct link).
struct DebridLibraryItem: Sendable, Identifiable, Equatable {
    /// Stable, provider-scoped id for SwiftUI: "<service.rawValue>:<providerId>".
    let id: String
    let service: DebridService
    let name: String
    /// Total bytes, or 0 when the provider omitted a size.
    let size: Int64
    /// When it was added to the cloud, or nil when the provider omitted / an unparseable timestamp.
    let added: Date?
    /// The provider's own item id (torrent / magnet / file id) in string form, for the resolve leg.
    let providerId: String
    /// A chosen file id inside the item, when the list step already picked one (TorBox).
    let fileId: Int?
    /// A restricted link the provider must unlock/unrestrict to a direct URL (AllDebrid).
    let restrictedLink: String?
    /// An already-direct, immediately playable link (Premiumize stream link).
    let directLink: String?
}

// MARK: - Protocol

/// A single debrid provider's resolver. Actor-isolated: each owns its own URLSession and serial work.
protocol DebridResolving: Actor {
    // `service` is a constant identity (every conformer declares it `nonisolated let`), so the requirement is
    // nonisolated too - lets the coordinator read `resolver.service` synchronously (e.g. resolveWithIds).
    nonisolated var service: DebridService { get }

    /// Batch cache-availability. Returns hash -> files for the hashes that are cached (absent / empty = not).
    func checkCache(hashes: [String]) async throws -> [String: [DebridFile]]

    /// Resolve a torrent to a direct streamable URL: add the magnet (idempotent), wait until ready
    /// (near-instant for cached), pick the episode/movie file, and return its stream URL.
    func resolve(infoHash: String, magnet: String, fileIdx: Int?, episode: DebridEpisode?) async throws -> URL

    /// Resolve, but also surface the provider ids needed to LATER regenerate a fresh link without re-adding
    /// (see `reresolveLink`). Default impl calls `resolve` and returns nil ids (so a later reresolve re-adds
    /// from scratch); a provider with stable ids (TorBox) overrides to carry them. `torrentId`/`fileId` are
    /// the reresolve inputs.
    func resolveWithIds(infoHash: String, magnet: String, fileIdx: Int?, episode: DebridEpisode?)
        async throws -> (url: URL, torrentId: Int?, fileId: Int?)

    /// Regenerate a FRESH direct link for an already-resolved file, skipping the add step where possible.
    /// `torrentId`+`fileId` (when present) take the exact provider-native path. Full re-add is allowed for a
    /// movie or a semantic episode selector, never from raw `fileIdx` alone.
    func reresolveLink(infoHash: String, torrentId: Int?, fileId: Int?, fileIdx: Int?,
                       episode: DebridEpisode?, requiresSemanticSelection: Bool) async throws -> URL

    /// List what is ALREADY in this provider's cloud (finished torrents / stored files), each carrying
    /// enough to resolve to a direct URL on demand. Powers the browsable debrid library. Default: none.
    func listCloudLibrary() async throws -> [DebridLibraryItem]

    /// Resolve one previously-listed `DebridLibraryItem` to a direct, streamable URL through this provider.
    /// Default: unsupported (throws), so a provider that has not implemented browsing stays inert.
    func resolveLibraryItem(_ item: DebridLibraryItem) async throws -> URL
}

extension DebridResolving {
    func resolveWithIds(infoHash: String, magnet: String, fileIdx: Int?, episode: DebridEpisode?)
        async throws -> (url: URL, torrentId: Int?, fileId: Int?) {
        let url = try await resolve(infoHash: infoHash, magnet: magnet, fileIdx: fileIdx, episode: episode)
        return (url, nil, nil)
    }

    /// Default reresolve: providers without stable ids may re-add from the infohash only when an episodic
    /// request still has semantic identity. RD/AD/PM use this path. Raw fileIdx never authorizes the re-add.
    func reresolveLink(infoHash: String, torrentId: Int?, fileId: Int?, fileIdx: Int?,
                       episode: DebridEpisode?, requiresSemanticSelection: Bool) async throws -> URL {
        guard EpisodePlaybackIdentity.providerArrayFallbackAllowed(
            requiresSemanticSelection: requiresSemanticSelection,
            season: episode?.season, episode: episode?.episode,
            sourceFilename: episode?.sourceFilename
        ) else { throw DebridError.noMatchingFile }
        let magnet = DebridResolve.magnet(forHash: infoHash)
        return try await resolve(infoHash: infoHash, magnet: magnet, fileIdx: fileIdx, episode: episode)
    }

    /// Default: a provider that has not implemented cloud browsing surfaces nothing (never throws, so the
    /// coordinator's fail-soft aggregate simply skips it).
    func listCloudLibrary() async throws -> [DebridLibraryItem] { [] }

    /// Default: browsing not supported for this provider.
    func resolveLibraryItem(_ item: DebridLibraryItem) async throws -> URL { throw DebridError.noMatchingFile }
}

/// Cross-provider timestamp parsing for the browsable library: RD/TorBox emit ISO-8601 strings (with or
/// without fractional seconds), AllDebrid/Premiumize emit Unix seconds (handled at their call sites). Any
/// unparseable value yields nil so the row simply omits the "added" line rather than showing a wrong date.
enum DebridDate {
    static func parse(iso: String?) -> Date? {
        guard let iso, !iso.isEmpty else { return nil }
        let withFraction = ISO8601DateFormatter()
        withFraction.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = withFraction.date(from: iso) { return d }
        let plain = ISO8601DateFormatter()
        plain.formatOptions = [.withInternetDateTime]
        return plain.date(from: iso)
    }
}

// MARK: - Shared helpers

enum DebridResolve {
    /// Build a minimal magnet from an infohash (+ optional name / trackers). The `xt=urn:btih:` alone is
    /// enough for every provider's add/cache-check.
    static func magnet(forHash hash: String, name: String? = nil, trackers: [String] = []) -> String {
        var s = "magnet:?xt=urn:btih:\(hash)"
        if let name, let enc = name.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) {
            s += "&dn=\(enc)"
        }
        for tr in trackers {
            if let enc = tr.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) { s += "&tr=\(enc)" }
        }
        return s
    }

    /// Pick by semantic provider data only. The raw torrent fileIdx is provenance and never indexes these
    /// provider arrays because their ordering and ids are provider-local.
    static func pickFile(_ files: [DebridFile], episode: DebridEpisode?) -> DebridFile? {
        let candidates = files.enumerated().map { offset, file in
            EpisodePlaybackIdentity.FileCandidate(
                offset: offset,
                name: file.name.isEmpty ? file.shortName : file.name,
                size: file.size,
                isVideo: file.isVideo
            )
        }
        guard let offset = EpisodePlaybackIdentity.pickFileOffset(
            candidates,
            season: episode?.season,
            episode: episode?.episode,
            sourceFilename: episode?.sourceFilename
        ), files.indices.contains(offset) else { return nil }
        return files[offset]
    }
}

// MARK: - TorBox resolver (torrents)

/// TorBox native resolver. Base `https://api.torbox.app/v1/api/torrents`, Bearer auth. Flow (cached):
/// checkcached -> createtorrent (idempotent) -> requestdl. Usenet is a separate backend (next step).
actor TorBoxResolver: DebridResolving {
    nonisolated let service: DebridService = .torBox
    private let apiKey: String
    private let session: URLSession
    private static let base = "https://api.torbox.app/v1/api/torrents"
    /// Percent-encode a query VALUE (drops the sub-delimiters `&`/`=`/`+`/`,` that `.urlQueryAllowed` leaves
    /// intact) so a joined hash list can never break out of the `hash=` parameter.
    fileprivate static let queryValueAllowed = DebridQuery.valueAllowed

    init(apiKey: String) {
        self.apiKey = apiKey
        self.session = DebridHTTPSession.make()
    }

    // Generic envelope: { success, error, detail, data }
    private struct Envelope<T: Decodable>: Decodable { let success: Bool; let data: T? }
    private struct Cached: Decodable {
        let hash: String
        let files: [File]?
        struct File: Decodable {
            let id: Int; let name: String?; let size: Int64?; let mimetype: String?
            let shortName: String?
            enum CodingKeys: String, CodingKey { case id, name, size, mimetype; case shortName = "short_name" }
        }
    }
    private struct Created: Decodable {
        let torrentId: Int?
        enum CodingKeys: String, CodingKey { case torrentId = "torrent_id" }
    }
    private struct Item: Decodable {
        let id: Int; let hash: String?; let downloadFinished: Bool?; let downloadPresent: Bool?; let downloadState: String?
        let files: [Cached.File]?
        enum CodingKeys: String, CodingKey {
            case id, hash, files
            case downloadFinished = "download_finished", downloadPresent = "download_present"
            case downloadState = "download_state"
        }
        var ready: Bool {
            (downloadFinished == true && downloadPresent == true)
                || downloadState == "cached" || downloadState == "completed"
        }
    }

    private func file(from f: Cached.File) -> DebridFile {
        DebridFile(id: f.id, name: f.name ?? f.shortName ?? "", shortName: f.shortName ?? f.name ?? "",
                   size: f.size ?? 0, mimetype: f.mimetype)
    }

    func checkCache(hashes: [String]) async throws -> [String: [DebridFile]] {
        guard !hashes.isEmpty else { return [:] }
        var out: [String: [DebridFile]] = [:]
        // Up to 100 hashes per call.
        for chunk in hashes.chunked(into: 100) {
            let joined = chunk.joined(separator: ",")
            let encoded = joined.addingPercentEncoding(withAllowedCharacters: Self.queryValueAllowed) ?? joined
            guard let url = URL(string: "\(Self.base)/checkcached?hash=\(encoded)&format=list&list_files=true") else { continue }
            let env: Envelope<[Cached]> = try await get(url)
            for c in env.data ?? [] {
                out[c.hash.lowercased()] = (c.files ?? []).map(file(from:))
            }
        }
        return out
    }

    func resolve(infoHash: String, magnet: String, fileIdx: Int?, episode: DebridEpisode?) async throws -> URL {
        try await resolveWithIds(infoHash: infoHash, magnet: magnet, fileIdx: fileIdx, episode: episode).url
    }

    /// TorBox carries stable `torrent_id`+`file_id`, so surface them: a later resume can hit `requestdl`
    /// directly (no re-add) to mint a fresh link (see `reresolveLink`).
    func resolveWithIds(infoHash: String, magnet: String, fileIdx: Int?, episode: DebridEpisode?)
        async throws -> (url: URL, torrentId: Int?, fileId: Int?) {
        let srcProbeStart = Date()
        DebridProbe.log("resolve.torbox", "infoHash=\(DebridProbe.h8(infoHash)) createtorrent + resolve begin")
        // 1. Add the magnet (idempotent; returns the existing torrent_id if already in the library).
        let created: Envelope<Created> = try await postMultipart("\(Self.base)/createtorrent", fields: ["magnet": magnet])
        var torrentId = created.data?.torrentId

        // 2. If it wasn't immediately cached, poll mylist by hash until a torrent_id appears + it's ready.
        var files: [DebridFile] = []
        if let id = torrentId, let item = try? await fetchItem(id: id), item.ready {
            files = (item.files ?? []).map(file(from:))
        } else {
            files = try await pollByHash(infoHash.lowercased(), into: &torrentId)
        }
        guard let id = torrentId else {
            DebridProbe.log("resolve.torbox", "infoHash=\(DebridProbe.h8(infoHash)) -> notReady (no torrentId after poll) elapsed=\(DebridProbe.since(srcProbeStart))ms")
            throw DebridError.notReady
        }
        guard let pick = DebridResolve.pickFile(files, episode: episode) else {
            DebridProbe.log("resolve.torbox", "infoHash=\(DebridProbe.h8(infoHash)) -> noMatchingFile (files=\(files.count)) elapsed=\(DebridProbe.since(srcProbeStart))ms")
            throw DebridError.noMatchingFile
        }
        // 3. Request the direct stream URL.
        let url = try await requestDL(torrentId: id, fileId: pick.id)
        DebridProbe.log("resolve.torbox", "infoHash=\(DebridProbe.h8(infoHash)) -> OK torrentId=\(id) fileId=\(pick.id) elapsed=\(DebridProbe.since(srcProbeStart))ms")
        return (url, id, pick.id)
    }

    /// Regenerate a fresh link from the stored ids. When `torrentId`+`fileId` are present, this is a single
    /// `requestdl` (no add step), the exact fast path a debrid resume wants. A failed fast path may re-add
    /// only when a movie or semantic episode selector makes provider-array selection safe.
    func reresolveLink(infoHash: String, torrentId: Int?, fileId: Int?, fileIdx: Int?,
                       episode: DebridEpisode?, requiresSemanticSelection: Bool) async throws -> URL {
        // [src-probe] CW-resume fast path: mint a fresh link from the stored torrentId+fileId (no re-add). A
        // fall-through here means the stored ids were stale/evicted and we drop to a full re-add.
        DebridProbe.log("reresolve.torbox", "infoHash=\(DebridProbe.h8(infoHash)) fast-path ids torrentId=\(torrentId.map(String.init) ?? "nil") fileId=\(fileId.map(String.init) ?? "nil")")
        if let tid = torrentId, let fid = fileId {
            // Any provider-side failure on this fast path (evicted file -> .notCached, non-2xx -> .providerError,
            // a transient 401/403 during a key refresh -> .invalidKey, or a not-yet-ready blip -> .notReady) is
            // recoverable by the full re-add below, so fall through on all of them rather than aborting.
            do {
                let u = try await requestDL(torrentId: tid, fileId: fid)
                DebridProbe.log("reresolve.torbox", "infoHash=\(DebridProbe.h8(infoHash)) fast-path requestdl OK")
                return u
            }
            catch DebridError.notCached { DebridProbe.log("reresolve.torbox", "infoHash=\(DebridProbe.h8(infoHash)) fast-path notCached (file evicted) -> re-add") }
            catch DebridError.providerError { DebridProbe.log("reresolve.torbox", "infoHash=\(DebridProbe.h8(infoHash)) fast-path providerError -> re-add") }
            catch DebridError.invalidKey { DebridProbe.log("reresolve.torbox", "infoHash=\(DebridProbe.h8(infoHash)) fast-path invalidKey (auth blip) -> re-add") }
            catch DebridError.notReady { DebridProbe.log("reresolve.torbox", "infoHash=\(DebridProbe.h8(infoHash)) fast-path notReady -> re-add") }
        }
        guard EpisodePlaybackIdentity.providerArrayFallbackAllowed(
            requiresSemanticSelection: requiresSemanticSelection,
            season: episode?.season, episode: episode?.episode,
            sourceFilename: episode?.sourceFilename
        ) else { throw DebridError.noMatchingFile }
        let magnet = DebridResolve.magnet(forHash: infoHash)
        return try await resolve(infoHash: infoHash, magnet: magnet, fileIdx: fileIdx, episode: episode)
    }

    /// The `requestdl` leg: mint a direct stream URL for a known torrent_id+file_id. A missing file surfaces
    /// as `.notCached` (a 404/"not found" from TorBox) so the caller can re-add.
    private func requestDL(torrentId: Int, fileId: Int) async throws -> URL {
        // Auth rides the Authorization: Bearer header set by `get`; do NOT also put the key in the query string
        // (it would leak into URL logs/caches). token= is intentionally omitted.
        guard let url = URL(string: "\(Self.base)/requestdl?torrent_id=\(torrentId)&file_id=\(fileId)&redirect=false") else {
            throw DebridError.providerError("bad requestdl url")
        }
        let link: Envelope<String> = try await get(url)
        guard let s = link.data else { throw DebridError.notCached }
        return try await DebridPublicURLPolicy.playbackURL(from: s, failure: DebridError.notCached)
    }

    /// Fetch one torrent by numeric id.
    private func fetchItem(id: Int) async throws -> Item? {
        guard let url = URL(string: "\(Self.base)/mylist?id=\(id)&bypass_cache=true") else { return nil }
        let env: Envelope<Item> = try await get(url)
        return env.data
    }

    /// Poll the library by infohash until the torrent is ready (a CONFIRMED-cached torrent should be ready on
    /// the first poll or two). Fast-fails an uncached add as `.notReady` for the caller to fall back to the
    /// engine, mirroring the RealDebrid active-download early-out: a genuinely-cached torrent reports ready
    /// almost immediately, so if THIS hash surfaces in the list but is NOT ready after one grace poll it is
    /// actively downloading (was not cached) and will never finish inside the play-time budget: bail now
    /// instead of looping ~30s. A hash that never surfaces still gets the full poll window (it may be settling
    /// into the list).
    private func pollByHash(_ hash: String, into torrentId: inout Int?) async throws -> [DebridFile] {
        for attempt in 0..<10 {
            try Task.checkCancellation()   // a losing leg of the parallel cached-race (or the resolve bound) cancels the group: stop polling promptly, don't keep hitting the provider
            if attempt > 0 { try? await Task.sleep(nanoseconds: 3_000_000_000) }   // 3s between polls
            guard let url = URL(string: "\(Self.base)/mylist?bypass_cache=true") else { break }
            let env: Envelope<[Item]> = try await get(url)
            // Match the torrent for THIS hash (newly added or promoted from the queue); ready when cached/
            // completed with files present.
            let mineForHash = (env.data ?? []).first(where: { $0.hash?.lowercased() == hash })
            if let mine = mineForHash, mine.ready, !(mine.files ?? []).isEmpty {
                torrentId = mine.id
                return (mine.files ?? []).map(file(from:))
            }
            // NOT-CACHED FAST-FAIL: the hash is in the account but not ready after one grace poll = an active,
            // uncached download. Stop here so a false-cached tap reaches a truly-cached source in ~1s instead
            // of hanging the poll loop.
            if attempt >= 1, mineForHash != nil { throw DebridError.notReady }
        }
        throw DebridError.notReady
    }

    // MARK: HTTP

    private func get<T: Decodable>(_ url: URL) async throws -> T {
        var req = URLRequest(url: url)
        req.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        return try await send(req)
    }

    private func postMultipart<T: Decodable>(_ urlString: String, fields: [String: String]) async throws -> T {
        guard let url = URL(string: urlString) else { throw DebridError.providerError("bad url") }
        let boundary = "vortx-\(UUID().uuidString)"
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        req.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        var body = Data()
        for (k, v) in fields {
            body.append("--\(boundary)\r\n".data(using: .utf8)!)
            body.append("Content-Disposition: form-data; name=\"\(k)\"\r\n\r\n".data(using: .utf8)!)
            body.append("\(v)\r\n".data(using: .utf8)!)
        }
        body.append("--\(boundary)--\r\n".data(using: .utf8)!)
        req.httpBody = body
        return try await send(req)
    }

    private func send<T: Decodable>(_ req: URLRequest) async throws -> T {
        let (data, response) = try await session.data(for: req)
        let code = (response as? HTTPURLResponse)?.statusCode ?? 0
        if code == 401 || code == 403 { throw DebridError.invalidKey }
        guard (200...299).contains(code) else { throw DebridError.providerError("HTTP \(code)") }
        do { return try JSONDecoder().decode(T.self, from: data) }
        catch { throw DebridError.providerError("decode: \(error.localizedDescription)") }
    }
}

private extension Array {
    func chunked(into size: Int) -> [[Element]] {
        guard size > 0 else { return [self] }
        return stride(from: 0, to: count, by: size).map { Array(self[$0..<Swift.min($0 + size, count)]) }
    }
}

// MARK: - TorBox usenet resolver

/// Cache-check snapshots are a cold-path admission gate, not authority to discard an already-owned
/// TorBox job. That job is scoped to the same resolver/account and NZB key and can be resumed safely.
enum TorBoxUsenetCacheGate {
    static func permitsResolve(nzbURL: String, confirmedUsenetURLs: Set<String>?,
                               hasAcknowledgedJob: Bool) -> Bool {
        hasAcknowledgedJob || (confirmedUsenetURLs?.contains(nzbURL) ?? true)
    }

    /// Whether TorBox already has this NZB: account-confirmed (`confirmed`, which also gates cold creates) or
    /// marked cached on the row the viewer tapped (`marked`, which never blocks an uncached row's routes).
    static func isCached(_ nzbURL: String, confirmed: Set<String>?, marked: Set<String>?) -> Bool {
        confirmed?.contains(nzbURL) == true || marked?.contains(nzbURL) == true
    }

    /// The mirror a resolve uses: the first one TorBox has, else the first.
    static func preferredNZB(_ urls: [String], confirmed: Set<String>?, marked: Set<String>?) -> String? {
        urls.first { isCached($0, confirmed: confirmed, marked: marked) } ?? urls.first
    }
}

/// One TorBox account's Usenet job memory, kept across resolver rebuilds. The coordinator rebuilds the resolver
/// on every credential revision and hands this ledger to the replacement only for the same API key, so an
/// acknowledged job ID survives (Retry polls the same download) and so does the one fallback download per NZB
/// allowed when the viewer's own providers fail. Process memory only: never persisted, synced or logged.
final class TorBoxUsenetJobLedger: @unchecked Sendable {
    struct Job: Sendable { var id: Int?; var waiting: Bool; var ready: Bool }
    private let lock = NSLock()
    private var jobs: [String: Job] = [:]
    /// Claimed fallback downloads, whether or not TorBox has acknowledged their create yet.
    private var fallbackCreates: Set<String> = []
    /// Claims an acknowledged create used up. Only these stay claimed for good.
    private var spentFallbackCreates: Set<String> = []

    func job(_ key: String) -> Job? { lock.withLock { jobs[key] } }
    func setJob(_ key: String, _ job: Job?) { lock.withLock { jobs[key] = job } }
    func markNotWaiting(_ key: String) { lock.withLock { jobs[key]?.waiting = false } }
    /// True exactly once per NZB key: the first caller may start one TorBox download for it.
    func claimFallbackCreate(_ key: String) -> Bool { lock.withLock { fallbackCreates.insert(key).inserted } }
    /// TorBox acknowledged a create for this key, so a claim on it is used up.
    func spendFallbackCreate(_ key: String) {
        lock.withLock { if fallbackCreates.contains(key) { spentFallbackCreates.insert(key) } }
    }
    /// Gives back a claim no acknowledged create used (the create failed, was refused, or never ran).
    func releaseFallbackCreate(_ key: String) {
        lock.withLock { if !spentFallbackCreates.contains(key) { fallbackCreates.remove(key) } }
    }
}

/// TorBox USENET resolver. A DROP-IN TWIN of `TorBoxResolver`, pointed at TorBox's `/usenet/*` backend
/// (base `https://api.torbox.app/v1/api/usenet`, same Bearer auth). A usenet stream carries an `.nzb`
/// link (`CoreStream.nzbUrl`) instead of an infohash; the resolver adds the nzb, waits until TorBox has
/// it present, picks the video file, and mints a direct HTTPS URL the player opens as a plain direct
/// stream (NOT a torrent, no `/create`, no warm-up, no torrent teardown). The identifier is the md5 of
/// the nzb link (TorBox's usenet cache key). Fail-soft: any failure throws a `DebridError`, which the
/// coordinator's bounded resolve collapses to `nil`.
actor TorBoxUsenetResolver {
    private let apiKey: String
    private let session: URLSession
    private static let base = "https://api.torbox.app/v1/api/usenet"
    fileprivate static let queryValueAllowed = DebridQuery.valueAllowed
    private let pollInterval: Duration
    private let pollAttempts: Int
    // This resolver is replaced on every credential revision. IDs never cross an account boundary: the job
    // ledger moves to a replacement only for the same API key (`ledgerForReplacement`).
    // Keep acknowledged creates after timeout/cancellation: TorBox continues that exact cloud job.
    private typealias Job = TorBoxUsenetJobLedger.Job
    nonisolated private let jobs: TorBoxUsenetJobLedger
    private var creating: Set<String> = []

    init(apiKey: String, session: URLSession? = nil,
         pollInterval: Duration = .seconds(3), pollAttempts: Int = 11,
         jobLedger: TorBoxUsenetJobLedger? = nil) {
        self.apiKey = apiKey
        self.session = session ?? TorBoxUsenetWire.makeSession()
        self.pollInterval = pollInterval
        self.pollAttempts = max(1, pollAttempts)
        self.jobs = jobLedger ?? TorBoxUsenetJobLedger()
    }

    /// This account's job ledger for a rebuilt resolver, or nil when the replacement uses another API key.
    nonisolated func ledgerForReplacement(apiKey replacementKey: String) -> TorBoxUsenetJobLedger? {
        replacementKey == apiKey ? jobs : nil
    }

    private static func jobKey(nzbURL: String, knownHash: String?) -> String {
        TorBoxUsenetWait.key(nzbURL: nzbURL, knownHash: knownHash)
    }

    func hasJob(nzbURL: String, knownHash: String?) -> Bool {
        guard let job = jobs.job(Self.jobKey(nzbURL: nzbURL, knownHash: knownHash)) else { return false }
        // Only a live pending job or a confirmed-ready job may resume past a cold negative cache snapshot.
        // Terminal provider failures are retired and must not turn a later tap into an implicit retry.
        return job.waiting || job.ready
    }

    func isWaiting(nzbURL: String, knownHash: String?) -> Bool {
        jobs.job(Self.jobKey(nzbURL: nzbURL, knownHash: knownHash))?.waiting == true
    }

    /// The one TorBox download this account may start for an NZB after the viewer's own providers failed in a
    /// way TorBox can fix. True only for the first caller, across resolver rebuilds for the same account.
    func claimFallbackCreate(nzbURL: String, knownHash: String?) -> Bool {
        jobs.claimFallbackCreate(Self.jobKey(nzbURL: nzbURL, knownHash: knownHash))
    }

    /// Gives back a claim from `claimFallbackCreate` unless a create TorBox acknowledged used it. The coordinator
    /// calls this once the cloud leg ends, so a failed or refused create never uses up the one download.
    func releaseFallbackCreate(nzbURL: String, knownHash: String?) {
        jobs.releaseFallbackCreate(Self.jobKey(nzbURL: nzbURL, knownHash: knownHash))
    }

    /// md5 of an nzb link, TorBox's usenet cache identifier (the usenet twin of the torrent infohash).
    static func identifier(forNzbURL nzbUrl: String) -> String {
        let digest = Insecure.MD5.hash(data: Data(nzbUrl.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    // Reuse the torrent envelope + file shapes; the /usenet/* JSON is the same structure.
    private struct Envelope<T: Decodable>: Decodable { let success: Bool; let data: T? }
    private struct Cached: Decodable {
        let hash: String
        let files: [File]?
        struct File: Decodable {
            let id: Int; let name: String?; let size: Int64?; let mimetype: String?
            let shortName: String?
            enum CodingKeys: String, CodingKey { case id, name, size, mimetype; case shortName = "short_name" }
        }
    }
    private typealias Created = TorBoxUsenetWire.Created
    private struct Item: Decodable {
        let id: Int; let hash: String?; let downloadFinished: Bool?; let downloadPresent: Bool?; let downloadState: String?
        let files: [Cached.File]?
        /// From 0 to 1, and seconds left. Read leniently: an odd value never fails the job read.
        let progress: TorBoxUsenetWire.LenientNumber?
        let eta: TorBoxUsenetWire.LenientNumber?
        enum CodingKeys: String, CodingKey {
            case id, hash, files, progress, eta
            case downloadFinished = "download_finished", downloadPresent = "download_present"
            case downloadState = "download_state"
        }
        var ready: Bool {
            (downloadFinished == true && downloadPresent == true)
                || downloadState == "cached" || downloadState == "completed"
        }
    }

    private func file(from f: Cached.File) -> DebridFile {
        DebridFile(id: f.id, name: f.name ?? f.shortName ?? "", shortName: f.shortName ?? f.name ?? "",
                   size: f.size ?? 0, mimetype: f.mimetype)
    }

    /// Which nzb md5s the user's usenet account has cached (drives the ⚡). Batched like the torrent side.
    func checkCache(hashes: [String]) async throws -> [String: [DebridFile]] {
        guard !hashes.isEmpty else { return [:] }
        var out: [String: [DebridFile]] = [:]
        for chunk in hashes.chunked(into: 100) {
            let joined = chunk.joined(separator: ",")
            let encoded = joined.addingPercentEncoding(withAllowedCharacters: Self.queryValueAllowed) ?? joined
            guard let url = URL(string: "\(Self.base)/checkcached?hash=\(encoded)&format=list&list_files=true") else { continue }
            let env: Envelope<[Cached]> = try await get(url)
            for c in env.data ?? [] {
                out[c.hash.lowercased()] = (c.files ?? []).map(file(from:))
            }
        }
        return out
    }

    /// Resolve one usenet stream (nzb link) to a direct HTTPS URL. Mirrors the torrent resolve flow:
    /// createusenetdownload -> poll mylist until present -> pick the file -> requestdl. `fileMustInclude`
    /// (a regex) filters provider files first; otherwise the shared semantic picker runs. `fileIdx` remains
    /// source provenance and never indexes the provider list.
    /// `knownHash` is the source's authoritative NZB md5 when the emitter had one (TorBox search results
    /// carry it); the md5-of-the-link fallback only matches when TorBox derived its key the same way.
    /// `wait` is a viewer waiting for an uncached NZB: the resolve then follows the job up to the wait's limit,
    /// publishing TorBox's progress, instead of the short bounded check. Its token stops the wait (Back) and
    /// keeps the job, so the next play of the same release continues it.
    func resolve(nzbUrl: String, knownHash: String? = nil, fileMustInclude: String?, fileIdx: Int?, episode: DebridEpisode?,
                 allowCreate: Bool = true,
                 ownerIsCurrent: @escaping @Sendable () async -> Bool = { true },
                 wait: TorBoxUsenetWait? = nil) async throws -> URL {
        try Task.checkCancellation()
        if wait?.token.isStopped == true { throw CancellationError() }
        // Pure local validation cannot retire another caller's healthy pending cloud job.
        // Keep this outside the catch that clears admission after a real provider/selection failure.
        let selector: NSRegularExpression?
        do { selector = try usenetFileSelector(fileMustInclude) } catch { wait?.onUpdate(.ended); throw error }
        let key = Self.jobKey(nzbURL: nzbUrl, knownHash: knownHash)
        do {
            return try await resolveJob(nzbURL: nzbUrl, key: key, selector: selector,
                                        fileIdx: fileIdx, episode: episode, allowCreate: allowCreate,
                                        ownerIsCurrent: ownerIsCurrent, wait: wait)
        } catch {
            // Back ends the wait as a cancellation and keeps the job waiting for the next play.
            if wait?.token.isStopped == true { throw CancellationError() }
            let pending = (error as? DebridError) == .notReady
            // A real status/auth/selection failure must not leave a stale "still preparing" message.
            // Cancellation at the outer deadline retains a last-known pending job for same-ID Retry.
            if !pending, !(error is CancellationError), !Task.isCancelled {
                jobs.markNotWaiting(key)
            }
            // Still preparing has said so already. Otherwise the wait ends with TorBox's own verdict, or with none
            // (TorBox never asked or unreachable, no matching file, the account changed, the play cancelled).
            if !pending { wait?.onUpdate(Self.isTorBoxVerdict(error) ? .failed : .ended) }
            throw error
        }
    }

    private static let jobFailed = "TorBox Usenet job failed"
    private static let jobMissing = "TorBox Usenet job missing"
    private static let createRefused = "TorBox rejected the Usenet create request"

    /// TorBox's own verdict: a refused key, a failed or vanished job, or a refused request (a 4xx other than 429).
    /// Not a dropped connection, a busy or failing TorBox, an unreadable reply, no matching file, TorBox never
    /// asked, or the account changing under the wait.
    private static func isTorBoxVerdict(_ error: Error) -> Bool {
        switch error as? DebridError {
        case .invalidKey:
            return true
        case .providerError(let detail):
            if [jobFailed, jobMissing, createRefused].contains(detail) { return true }
            guard detail.hasPrefix("HTTP "), let status = Int(detail.dropFirst("HTTP ".count)) else { return false }
            return (400...499).contains(status) && status != 429
        default:
            return false
        }
    }

    private func resolveJob(nzbURL: String, key: String, selector: NSRegularExpression?, fileIdx: Int?,
                            episode: DebridEpisode?, allowCreate: Bool,
                            ownerIsCurrent: @escaping @Sendable () async -> Bool,
                            wait: TorBoxUsenetWait?) async throws -> URL {
        let started = Date()
        // 1. Adopt an existing job before creating one. Concurrent callers serialize only this step;
        // each caller keeps its own cancellation and file selector while polling the shared provider ID.
        let existing = try await ensureJob(nzbURL: nzbURL, key: key, allowCreate: allowCreate,
                                           ownerIsCurrent: ownerIsCurrent)
        // 2. Poll the SAME ID, including on Retry after the first playback budget elapsed. A waiting viewer
        // follows it with progress up to the wait's limit; everyone else gets the short bounded check.
        let id: Int
        let files: [DebridFile]
        if let existing, existing.ready, !(existing.files ?? []).isEmpty {
            id = existing.id
            files = (existing.files ?? []).map(file(from:))
            wait?.onUpdate(.progress(TorBoxUsenetProgress.observe(state: existing.downloadState, progress: nil,
                                                                  eta: nil, ready: true)))
        } else if let wait {
            (id, files) = try await waitForJob(key: key, wait: wait, ownerIsCurrent: ownerIsCurrent)
        } else {
            (id, files) = try await pollJob(key: key, ownerIsCurrent: ownerIsCurrent)
        }

        // 3. Pick the file, applying fileMustInclude first, then the shared semantic episode/movie heuristic.
        guard let pick = pickUsenetFile(files, selector: selector, fileIdx: fileIdx, episode: episode) else {
            throw DebridError.noMatchingFile
        }

        // 4. Request the direct stream URL.
        try await validateOwner(ownerIsCurrent)
        let url = try await requestDL(usenetId: id, fileId: pick.id)
        try await validateOwner(ownerIsCurrent)
        DebridProbe.log("usenet-cloud", "ready elapsed=\(DebridProbe.since(started))ms")
        // The ready callback: the play link exists, so the screen can play now or offer to.
        wait?.onUpdate(.ready)
        return url
    }

    private func validateOwner(_ ownerIsCurrent: @Sendable () async -> Bool) async throws {
        guard !Task.isCancelled, await ownerIsCurrent(), !Task.isCancelled else { throw CancellationError() }
    }

    private func ensureJob(nzbURL: String, key: String, allowCreate: Bool,
                           ownerIsCurrent: @escaping @Sendable () async -> Bool) async throws -> Item? {
        while true {
            try await validateOwner(ownerIsCurrent)
            if !creating.contains(key) { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        if jobs.job(key) != nil {
            DebridProbe.log("usenet-cloud", "resume existing job")
            return nil
        }
        creating.insert(key)
        defer { creating.remove(key) }
        // An authoritative NZB hash also finds a completed job after the app/resolver restarted.
        // A lookup failure is not permission to submit another download.
        if let item = try await fetchItem(hash: key) {
            try await validateOwner(ownerIsCurrent)
            let ready = item.ready && !(item.files ?? []).isEmpty
            if TorBoxUsenetProgress.isTerminalFailure(item.downloadState) {
                throw DebridError.providerError(Self.jobFailed)
            }
            jobs.setJob(key, Job(id: item.id, waiting: !ready, ready: ready))
            DebridProbe.log("usenet-cloud", "adopt existing job ready=\(item.ready)")
            return item
        }
        try await validateOwner(ownerIsCurrent)
        // A user with their own NNTP providers plays NZBs through them; a tap never starts another TorBox
        // download behind their back (an existing or already-finished TorBox job above is still used).
        guard allowCreate else {
            DebridProbe.log("usenet-cloud", "no existing job; new download withheld (own providers configured)")
            throw DebridError.notCached
        }
        guard let request = TorBoxUsenetWire.createRequest(base: Self.base, apiKey: apiKey, nzbURL: nzbURL) else {
            throw DebridError.providerError("Invalid Usenet create request")
        }
        let created: Envelope<Created> = try await send(request)
        guard created.success else { throw DebridError.providerError(Self.createRefused) }
        jobs.setJob(key, Job(id: created.data?.usenetId, waiting: true, ready: false))
        // Only an acknowledged create uses up the one fallback download; a failed or refused one gives it back.
        jobs.spendFallbackCreate(key)
        DebridProbe.log("usenet-cloud", "created job hasID=\(created.data?.usenetId != nil)")
        try await validateOwner(ownerIsCurrent)
        return nil
    }

    /// Match the native route's bare-or-js-ims selector syntax, including delimiter escapes.
    /// A supplied selector is a constraint, not permission to choose a different, larger video.
    private func usenetFileSelector(_ input: String?) throws -> NSRegularExpression? {
        guard let input else { return nil }
        guard !input.isEmpty, input.utf8.count <= 512 else { throw DebridError.noMatchingFile }
        let pattern: String
        let flags: String
        if input.hasPrefix("/") {
            let remainder = input.dropFirst()
            guard let delimiter = remainder.lastIndex(of: "/") else { throw DebridError.noMatchingFile }
            pattern = String(remainder[..<delimiter])
            flags = String(remainder[remainder.index(after: delimiter)...])
        } else {
            pattern = input
            flags = ""
        }
        guard !pattern.isEmpty else { throw DebridError.noMatchingFile }
        var seen = Set<Character>()
        var options: NSRegularExpression.Options = []
        for flag in flags {
            guard seen.insert(flag).inserted else { throw DebridError.noMatchingFile }
            switch flag {
            case "i": options.insert(.caseInsensitive)
            case "m": options.insert(.anchorsMatchLines)
            case "s": options.insert(.dotMatchesLineSeparators)
            default: throw DebridError.noMatchingFile
            }
        }
        var normalized = ""
        var characters = pattern.makeIterator()
        while let character = characters.next() {
            if character == "\\", let next = characters.next() {
                if next != "/" { normalized.append(character) }
                normalized.append(next)
            } else {
                normalized.append(character)
            }
        }
        guard let expression = try? NSRegularExpression(pattern: normalized, options: options) else {
            throw DebridError.noMatchingFile
        }
        return expression
    }

    /// Raw fileIdx remains provenance: provider IDs/order are independent of the source NZB.
    private func pickUsenetFile(_ files: [DebridFile], selector: NSRegularExpression?,
                                fileIdx: Int?, episode: DebridEpisode?) -> DebridFile? {
        if let selector {
            // Providers may include a containing folder only in name, or expose just short_name.
            let named = files.filter { f in
                f.isVideo && [f.name, f.shortName].contains { name in
                    !name.isEmpty && selector.firstMatch(in: name, range: NSRange(name.startIndex..., in: name)) != nil
                }
            }
            let matched = named.filter { usenetEpisodeMatches($0, episode: episode) }
            if let strict = DebridResolve.pickFile(matched, episode: episode) { return strict }
            // Strict found nothing: follow the add-on's own episode mapping when its pattern names exactly
            // one video, the Stremio contract for `fileMustInclude`. Anime packs number episodes differently
            // from the catalogue (catalogue S2 E53 can be a file named S04E36), and the add-on maps them.
            // A pattern naming several videos stays fail-closed rather than guessing.
            return named.count == 1 ? named[0] : nil
        }
        return DebridResolve.pickFile(files, episode: episode)
    }

    /// An explicit regex may establish an opaque/absolute anime filename, but never override a
    /// recognizable contradictory or combined episode. The shared picker permits a sole-file
    /// fallback; constrain that fallback here without changing other providers' established routing.
    private func usenetEpisodeMatches(_ file: DebridFile, episode: DebridEpisode?) -> Bool {
        guard let episode else { return true }
        guard let expected = EpisodePlaybackIdentity.provenEpisodeNumbers(
            season: episode.season, episode: episode.episode
        ) else { return false }
        let pattern = #"(?i)(?:^|[^a-z0-9])(?:s([0-9]{1,4})e([0-9]{1,4})|([0-9]{1,4})x([0-9]{1,4})|season[ ._-]+([0-9]{1,4})[ ._-]+episode[ ._-]+([0-9]{1,4}))"#
        let continuation = #"(?i)^(?:[\s._+&\p{Pd}]*(?:e(?:p(?:isode)?)?|x)[\s._\p{Pd}]*[0-9]{1,4}|[\s._]*[\p{Pd}+&][\s._]*[0-9]{1,4}|[\s._\p{Pd}]*(?:and|to)[\s._\p{Pd}]+(?:e)?[0-9]{1,4})(?:[^a-z0-9]|$)"#
        guard let expression = try? NSRegularExpression(pattern: pattern) else { return false }
        func matchesRecognizableEpisode(in name: String) -> Bool? {
            let text = name as NSString
            let matches = expression.matches(in: name, range: NSRange(location: 0, length: text.length))
            guard matches.count <= 1 else { return false }
            guard let match = matches.first else { return nil }
            let suffix = text.substring(from: NSMaxRange(match.range))
            if let first = suffix.utf8.first,
               (48...57).contains(first) || (65...90).contains(first) || (97...122).contains(first) {
                return false
            }
            guard suffix.range(of: continuation, options: .regularExpression) == nil else { return false }
            let group = [1, 3, 5].first { match.range(at: $0).location != NSNotFound }!
            guard Int(text.substring(with: match.range(at: group))) == expected.season,
                  Int(text.substring(with: match.range(at: group + 1))) == expected.episode else { return false }
            return true
        }
        // Provider name can contain a season-pack folder. The actual basename owns episode identity;
        // repeating an identical token in a parent folder does not create a combined episode.
        let paths = Set([file.name, file.shortName].map { $0.replacingOccurrences(of: "\\", with: "/") })
        var recognizedBasename = false
        for path in paths where !path.isEmpty {
            let basename = (path as NSString).lastPathComponent
            if let matches = matchesRecognizableEpisode(in: basename) {
                guard matches else { return false }
                recognizedBasename = true
            }
        }
        if recognizedBasename { return true }
        // An opaque explicit filename remains usable; only a contradictory recognizable directory
        // token can disprove it when neither provider basename carries an episode identity.
        for path in paths {
            for directory in path.split(separator: "/").dropLast() {
                if let matches = matchesRecognizableEpisode(in: String(directory)), !matches { return false }
            }
        }
        return true
    }

    /// The `requestdl` leg: mint a direct stream URL for a known usenet_id+file_id.
    private func requestDL(usenetId: Int, fileId: Int) async throws -> URL {
        guard let request = TorBoxUsenetWire.downloadRequest(
            base: Self.base, apiKey: apiKey, usenetID: usenetId, fileID: fileId
        ) else {
            throw DebridError.providerError("bad requestdl url")
        }
        let link: Envelope<String> = try await send(request)
        guard link.success, let s = link.data else { throw DebridError.notCached }
        return try await DebridPublicURLPolicy.playbackURL(from: s, failure: DebridError.notCached)
    }

    private func fetchItem(id: Int) async throws -> Item? {
        guard let url = URL(string: "\(Self.base)/mylist?id=\(id)&bypass_cache=true") else { return nil }
        let env: Envelope<Item> = try await get(url)
        guard env.success else { throw DebridError.providerError("TorBox rejected the Usenet status request") }
        guard env.data == nil || env.data?.id == id else { throw DebridError.providerError("Unexpected Usenet job") }
        return env.data
    }

    private func fetchItem(hash: String) async throws -> Item? {
        guard let url = URL(string: "\(Self.base)/mylist?bypass_cache=true") else { return nil }
        let env: Envelope<[Item]> = try await get(url)
        guard env.success else { throw DebridError.providerError("TorBox rejected the Usenet status request") }
        return (env.data ?? []).first { $0.hash?.lowercased() == hash }
    }

    /// Eleven observations include the 30-second wait boundary (plus request time), while the existing
    /// 35-second coordinator deadline remains authoritative. The old loop exhausted its waits at 27s.
    private func pollJob(key: String, ownerIsCurrent: @escaping @Sendable () async -> Bool) async throws -> (Int, [DebridFile]) {
        for attempt in 0..<pollAttempts {
            if attempt > 0 { try await Task.sleep(for: pollInterval) }
            if let found = try await lookAtJob(key: key, ownerIsCurrent: ownerIsCurrent),
               let files = found.files { return (found.item.id, files) }
        }
        DebridProbe.log("usenet-cloud", "pending after bounded poll; job retained for Retry")
        throw DebridError.notReady
    }

    /// Looks a job that cannot be found up this many times in a row (about half a minute) before the wait gives
    /// up on it: TorBox lists a new job within seconds, so a longer absence means it was removed.
    private static let missingLooksBeforeGivingUp = 10
    /// A busy TorBox (429), a TorBox server error, or a dropped connection: worth another look within the
    /// schedule's offline grace. A refused key, a failed job, an owner change or a cancellation never is.
    private static func isBlip(_ error: Error) -> Bool {
        if error is CancellationError || Task.isCancelled { return false }
        if let urlError = error as? URLError { return urlError.code != .cancelled }
        guard case .providerError(let detail) = error as? DebridError, detail.hasPrefix("HTTP "),
              let status = Int(detail.dropFirst("HTTP ".count)) else { return false }
        return status == 429 || (500...599).contains(status)
    }

    /// Follows the job while a viewer waits: TorBox's progress on every look, an immediate stop on Back (the job
    /// stays in the account and in the ledger), and the job kept when the wait's limit passes. The looks run in a
    /// child task so Back ends a pause between looks at once rather than after it.
    private func waitForJob(key: String, wait: TorBoxUsenetWait,
                            ownerIsCurrent: @escaping @Sendable () async -> Bool) async throws -> (Int, [DebridFile]) {
        let looking = Task { try await self.followJob(key: key, wait: wait, ownerIsCurrent: ownerIsCurrent) }
        let handler = wait.token.onStop { looking.cancel() }
        defer { wait.token.removeHandler(handler) }
        do {
            return try await withTaskCancellationHandler {
                try await looking.value
            } onCancel: {
                looking.cancel()
            }
        } catch {
            if wait.token.isStopped { throw CancellationError() }
            throw error
        }
    }

    private func followJob(key: String, wait: TorBoxUsenetWait,
                           ownerIsCurrent: @escaping @Sendable () async -> Bool) async throws -> (Int, [DebridFile]) {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: wait.limit)
        var looks = 0
        var missing = 0
        // When the current run of failed looks began. A spell offline or a busy TorBox is ridden out for the
        // schedule's grace, however many looks fail in it; the job is never given up for it.
        var offlineSince: ContinuousClock.Instant?
        var last: TorBoxUsenetProgress?
        repeat {
            if looks > 0 {
                let remaining = clock.now.duration(to: deadline)
                guard remaining > .zero else { break }
                try await Task.sleep(for: Swift.min(wait.schedule.pause(after: looks), remaining))
            }
            let found: (item: Item, progress: TorBoxUsenetProgress, files: [DebridFile]?)?
            do {
                found = try await lookAtJob(key: key, ownerIsCurrent: ownerIsCurrent)
                offlineSince = nil
            } catch let error where Self.isBlip(error) {
                looks += 1
                let since = offlineSince ?? clock.now
                offlineSince = since
                DebridProbe.log("usenet-cloud", "look \(looks) unanswered reason=\(DebridProbe.usenetFailure(error))")
                // Still unanswered after the grace: TorBox keeps the job, so this ends as still preparing, never
                // as a TorBox failure, and the next play continues the same job.
                if since.duration(to: clock.now) >= wait.schedule.offlineGrace {
                    DebridProbe.log("usenet-cloud", "unanswered for the offline grace after \(looks) looks; job retained")
                    wait.onUpdate(.stillPreparing(last))
                    throw DebridError.notReady
                }
                continue
            }
            looks += 1
            guard let found else {
                missing += 1
                if missing >= Self.missingLooksBeforeGivingUp {
                    jobs.setJob(key, nil)
                    DebridProbe.log("usenet-cloud", "job not found after \(looks) looks")
                    throw DebridError.providerError(Self.jobMissing)
                }
                continue
            }
            missing = 0
            last = found.progress
            wait.onUpdate(.progress(found.progress))
            if let files = found.files { return (found.item.id, files) }
        } while clock.now < deadline
        DebridProbe.log("usenet-cloud", "pending at the wait limit after \(looks) looks; job retained")
        wait.onUpdate(.stillPreparing(last))
        throw DebridError.notReady
    }

    /// One look at the job, by its acknowledged ID or else by hash. Records it in the ledger, retires a failed or
    /// vanished job, and returns the files once it is ready to play. Nil when TorBox does not list it.
    private func lookAtJob(key: String, ownerIsCurrent: @escaping @Sendable () async -> Bool) async throws
        -> (item: Item, progress: TorBoxUsenetProgress, files: [DebridFile]?)? {
        try await validateOwner(ownerIsCurrent)
        let item: Item?
        if let id = jobs.job(key)?.id {
            item = try await fetchItem(id: id)
        } else {
            item = try await fetchItem(hash: key)
        }
        try await validateOwner(ownerIsCurrent)
        guard let item else {
            // A previously acknowledged ID that has disappeared is no longer resumable.
            if jobs.job(key)?.id != nil { jobs.setJob(key, nil) }
            return nil
        }
        let ready = item.ready && !(item.files ?? []).isEmpty
        jobs.setJob(key, Job(id: item.id, waiting: !ready, ready: ready))
        let progress = TorBoxUsenetProgress.observe(state: item.downloadState, progress: item.progress?.value,
                                                    eta: item.eta?.value, ready: ready)
        if ready { return (item, progress, (item.files ?? []).map(file(from:))) }
        if progress.stage == .failed {
            jobs.setJob(key, nil)
            throw DebridError.providerError(Self.jobFailed)
        }
        return (item, progress, nil)
    }

    // MARK: HTTP (Bearer auth, same contract as TorBoxResolver.send)

    private func get<T: Decodable>(_ url: URL) async throws -> T {
        var req = URLRequest(url: url)
        req.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        return try await send(req)
    }

    private func send<T: Decodable>(_ req: URLRequest) async throws -> T {
        let (data, response) = try await session.data(for: req)
        let code = (response as? HTTPURLResponse)?.statusCode ?? 0
        if code == 401 || code == 403 { throw DebridError.invalidKey }
        guard (200...299).contains(code) else { throw DebridError.providerError("HTTP \(code)") }
        do { return try JSONDecoder().decode(T.self, from: data) }
        catch { throw DebridError.providerError("decode: \(error.localizedDescription)") }
    }
}

// MARK: - Real-Debrid resolver (torrents)

/// Real-Debrid native resolver. Base `https://api.real-debrid.com/rest/1.0`, Bearer auth. Real-Debrid REMOVED
/// its instant cache-check (the old `/torrents/instantAvailability` now returns empty), so `checkCache` is a
/// no-op and cached torrents resolve through the add-then-poll flow instead (near-instant when cached).
/// Flow: addMagnet -> selectFiles(all) -> poll info until `downloaded` -> pick the file -> unrestrict its link.
/// NOTE: the API flow follows the Brain spec (vortx-debrid-implementation.md); it is compile-verified but not
/// yet live-verified (needs a real key), and stays inert until the source-list/play-path wiring calls it.
actor RealDebridResolver: DebridResolving {
    nonisolated let service: DebridService = .realDebrid
    private let apiKey: String
    private let session: URLSession
    private static let base = "https://api.real-debrid.com/rest/1.0"

    init(apiKey: String) {
        self.apiKey = apiKey
        self.session = DebridHTTPSession.make()
    }

    func checkCache(hashes: [String]) async throws -> [String: [DebridFile]] { [:] }   // removed upstream

    private struct AddResp: Decodable { let id: String }
    private struct Info: Decodable {
        let status: String
        let files: [F]?
        let links: [String]?
        struct F: Decodable { let id: Int; let path: String; let bytes: Int64; let selected: Int }
    }
    private struct Unrestrict: Decodable { let download: String }

    func resolve(infoHash: String, magnet: String, fileIdx: Int?, episode: DebridEpisode?) async throws -> URL {
        let srcProbeStart = Date()
        DebridProbe.log("resolve.rd", "infoHash=\(DebridProbe.h8(infoHash)) addMagnet + resolve begin")
        let add: AddResp = try await form("\(Self.base)/torrents/addMagnet", ["magnet": magnet])
        let id = add.id
        // Wait for RD to parse the magnet into its file list (magnet_conversion -> waiting_files_selection).
        var fileList: [Info.F] = []
        for attempt in 0..<12 {
            if attempt > 0 { try await Task.sleep(nanoseconds: 2_000_000_000) }
            try Task.checkCancellation()
            let i: Info = try await get("\(Self.base)/torrents/info/\(id)")
            if ["magnet_error", "error", "virus", "dead"].contains(i.status) { throw DebridError.providerError("status \(i.status)") }
            if let fs = i.files, !fs.isEmpty { fileList = fs; break }
        }
        guard !fileList.isEmpty else { throw DebridError.notReady }
        // Pick the ONE target file (DebridFile.id = RD's own file id) by the episode/size heuristic over the
        // full list, then select ONLY it. This is the verified-against-live-API path: RD packs a MULTI-file
        // selection into a single RAR link (unstreamable), and selectFiles is a no-op once the torrent has
        // downloaded, so selecting the wanted file alone, before download, is the only way to get one
        // streamable link. `links.first` is then that file's restricted link.
        let dfiles = fileList.map { f -> DebridFile in
            DebridFile(id: f.id, name: f.path, shortName: (f.path as NSString).lastPathComponent, size: f.bytes, mimetype: nil)
        }
        guard let pick = DebridResolve.pickFile(dfiles, episode: episode) else {
            throw DebridError.noMatchingFile
        }
        try await formVoid("\(Self.base)/torrents/selectFiles/\(id)", ["files": String(pick.id)])
        var link: String?
        for attempt in 0..<12 {
            if attempt > 0 { try await Task.sleep(nanoseconds: 2_000_000_000) }
            try Task.checkCancellation()
            let i: Info = try await get("\(Self.base)/torrents/info/\(id)")
            if ["magnet_error", "error", "virus", "dead"].contains(i.status) { throw DebridError.providerError("status \(i.status)") }
            if i.status == "downloaded", let first = i.links?.first { link = first; break }
            // NOT-CACHED FAST-FAIL. RD retired /torrents/instantAvailability, so the ⚡ "cached" badge on an
            // RD row is the ADD-ON's claim, not a check against THIS account. A genuinely cached torrent
            // reports "downloaded" within the first poll or two; an ACTIVE-download status means RD is
            // pulling it from peers now = it was NOT cached, and it will never finish inside the play-time
            // budget. Bail immediately (after one grace poll for the status to settle) so the user reaches a
            // truly-cached source in a couple of seconds instead of hanging out the 15s play-resolve timeout
            // on every false-cached tap (the "first 5 Cached sources timed out" report).
            if attempt >= 1, ["downloading", "queued", "compressing", "uploading"].contains(i.status) {
                DebridProbe.log("resolve.rd", "infoHash=\(DebridProbe.h8(infoHash)) NOT-CACHED fast-fail (status=\(i.status), active download) elapsed=\(DebridProbe.since(srcProbeStart))ms")
                throw DebridError.notReady
            }
        }
        guard let link else {
            DebridProbe.log("resolve.rd", "infoHash=\(DebridProbe.h8(infoHash)) -> notReady (never reached 'downloaded') elapsed=\(DebridProbe.since(srcProbeStart))ms")
            throw DebridError.notReady
        }
        let un: Unrestrict = try await form("\(Self.base)/unrestrict/link", ["link": link])
        let u = try await DebridPublicURLPolicy.playbackURL(from: un.download, failure: DebridError.providerError("no download url"))
        DebridProbe.log("resolve.rd", "infoHash=\(DebridProbe.h8(infoHash)) -> OK unrestricted link elapsed=\(DebridProbe.since(srcProbeStart))ms")
        return u
    }

    private func get<T: Decodable>(_ urlString: String) async throws -> T {
        guard let url = URL(string: urlString) else { throw DebridError.providerError("bad url") }
        var req = URLRequest(url: url)
        req.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        return try await send(req)
    }
    private func form<T: Decodable>(_ urlString: String, _ fields: [String: String]) async throws -> T {
        try await send(formRequest(urlString, fields))
    }
    private func formVoid(_ urlString: String, _ fields: [String: String]) async throws {
        let (_, resp) = try await session.data(for: formRequest(urlString, fields))   // selectFiles is 204, no body
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        if code == 401 || code == 403 { throw DebridError.invalidKey }
        guard (200...299).contains(code) else { throw DebridError.providerError("HTTP \(code)") }
    }
    private func formRequest(_ urlString: String, _ fields: [String: String]) -> URLRequest {
        var req = URLRequest(url: URL(string: urlString) ?? Self.fallbackURL)
        req.httpMethod = "POST"
        req.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        req.httpBody = DebridForm.encode(fields)
        return req
    }
    private static let fallbackURL = URL(string: "https://api.real-debrid.com")!
    private func send<T: Decodable>(_ req: URLRequest) async throws -> T { try await DebridHTTP.decode(session, req) }
}

// MARK: - AllDebrid resolver (torrents)

/// AllDebrid native resolver. Base `https://api.alldebrid.com/v4`, auth via `agent` + `apikey` query params.
/// Flow: `/magnet/upload` -> poll `/magnet/status` until statusCode 4 (Ready) -> pick the file from the link
/// list -> `/link/unlock` for the direct URL. `checkCache` is deferred to the wiring tick (resolve is fast for
/// cached). Spec-derived, compile-verified, not yet live-verified; inert until wired.
actor AllDebridResolver: DebridResolving {
    nonisolated let service: DebridService = .allDebrid
    private let apiKey: String
    private let session: URLSession
    private static let base = "https://api.alldebrid.com/v4"

    init(apiKey: String) {
        self.apiKey = apiKey
        self.session = DebridHTTPSession.make()
    }

    /// `GET /magnet/instant`, `magnets[]` = infohashes. AllDebrid still ships this in 2026 (only Real-Debrid
    /// removed its cache-check), but it is known to be flaky, so a failed/empty chunk simply yields no
    /// confirmations for those hashes and the resolve path still works. Batch ~40.
    func checkCache(hashes: [String]) async throws -> [String: [DebridFile]] {
        guard !hashes.isEmpty else { return [:] }
        var out: [String: [DebridFile]] = [:]
        for chunk in hashes.chunked(into: 40) {
            let items = chunk.map { URLQueryItem(name: "magnets[]", value: $0) }
            guard let env: Env<InstantData> = try? await get(authed("/magnet/instant", items)),
                  env.status == "success", let magnets = env.data?.magnets else { continue }
            for m in magnets where (m.instant ?? false) {
                let files = (m.files ?? []).compactMap { f -> DebridFile? in
                    guard let n = f.n else { return nil }
                    return DebridFile(id: 0, name: n, shortName: (n as NSString).lastPathComponent, size: f.s ?? 0, mimetype: nil)
                }
                // A cached hash MUST map to a non-empty file list to enter the confirmed-cached set; if the
                // instant tree was omitted, a placeholder keeps the hash confirmed (resolve picks the file).
                out[m.hash.lowercased()] = files.isEmpty ? [DebridFile(id: 0, name: m.hash, shortName: m.hash, size: 0, mimetype: nil)] : files
            }
        }
        return out
    }

    private struct Env<T: Decodable>: Decodable { let status: String; let data: T? }
    private struct InstantData: Decodable {
        let magnets: [InstantMagnet]?
        struct InstantMagnet: Decodable {
            let hash: String
            let instant: Bool?
            let files: [IFile]?
            struct IFile: Decodable { let n: String?; let s: Int64? }
        }
    }
    private struct UploadData: Decodable { let magnets: [UpMagnet]?; struct UpMagnet: Decodable { let id: Int? } }
    private struct StatusData: Decodable {
        let magnets: StatusMagnet?
        struct StatusMagnet: Decodable {
            let statusCode: Int?
            let links: [Link]?
            enum CodingKeys: String, CodingKey { case statusCode, links }
        }
        struct Link: Decodable { let link: String; let filename: String?; let size: Int64? }
    }
    private struct UnlockData: Decodable { let link: String? }

    func resolve(infoHash: String, magnet: String, fileIdx: Int?, episode: DebridEpisode?) async throws -> URL {
        let upEnv: Env<UploadData> = try await get(authed("/magnet/upload", [URLQueryItem(name: "magnets[]", value: magnet)]))
        guard let id = upEnv.data?.magnets?.first?.id else { throw DebridError.providerError("upload") }
        var links: [StatusData.Link] = []
        for attempt in 0..<12 {
            if attempt > 0 { try await Task.sleep(nanoseconds: 3_000_000_000) }
            try Task.checkCancellation()
            let st: Env<StatusData> = try await get(authed("/magnet/status", [URLQueryItem(name: "id", value: String(id))]))
            guard let m = st.data?.magnets else { continue }
            if m.statusCode == 4, let ls = m.links, !ls.isEmpty { links = ls; break }   // 4 = Ready
            if let sc = m.statusCode, sc >= 5 { throw DebridError.providerError("status \(sc)") }   // 5+ = error/expired
        }
        guard !links.isEmpty else { throw DebridError.notReady }
        let dfiles = links.enumerated().map { idx, l -> DebridFile in
            let name = l.filename ?? ""
            return DebridFile(id: idx, name: name, shortName: (name as NSString).lastPathComponent, size: l.size ?? 0, mimetype: nil)
        }
        // fileIdx is torrent-wide; AD's link list may differ in order/count, so pick by the filename/size
        // heuristic (which keeps `links[pick.id]` aligned), not by the raw torrent index.
        guard let pick = DebridResolve.pickFile(dfiles, episode: episode),
              links.indices.contains(pick.id) else { throw DebridError.noMatchingFile }
        let un: Env<UnlockData> = try await get(authed("/link/unlock", [URLQueryItem(name: "link", value: links[pick.id].link)]))
        guard let s = un.data?.link else { throw DebridError.providerError("unlock") }
        return try await DebridPublicURLPolicy.playbackURL(from: s, failure: DebridError.providerError("unlock"))
    }

    private func authed(_ path: String, _ extra: [URLQueryItem]) -> URL {
        var c = URLComponents(string: Self.base + path)
        c?.queryItems = [URLQueryItem(name: "agent", value: "vortx"), URLQueryItem(name: "apikey", value: apiKey)] + extra
        return c?.url ?? URL(string: Self.base)!
    }
    private func get<T: Decodable>(_ url: URL) async throws -> T { try await DebridHTTP.decode(session, URLRequest(url: url)) }
}

// MARK: - Premiumize resolver (torrents)

/// Premiumize native resolver. Base `https://www.premiumize.me/api`, auth via `apikey` query param. One call
/// does it: `POST /transfer/directdl` with the magnet returns the file list WITH direct links (instant for
/// cached, so there is no separate unrestrict step). `checkCache` is deferred to the wiring tick. Spec-derived,
/// compile-verified, not yet live-verified; inert until wired.
actor PremiumizeResolver: DebridResolving {
    nonisolated let service: DebridService = .premiumize
    private let apiKey: String
    private let session: URLSession
    private static let base = "https://www.premiumize.me/api"

    init(apiKey: String) {
        self.apiKey = apiKey
        self.session = DebridHTTPSession.make()
    }

    /// `POST /api/cache/check` with `items[]` = bare infohashes. The response arrays are positionally aligned
    /// with `items[]`; a `true` in `response` means `transfer/directdl` will succeed instantly for that hash.
    /// It does not consume fair-use quota. Premiumize still ships this in 2026 (only Real-Debrid removed its
    /// cache-check). Any failure yields no confirmations for that chunk (resolve still works); batch ~80.
    func checkCache(hashes: [String]) async throws -> [String: [DebridFile]] {
        guard !hashes.isEmpty else { return [:] }
        var out: [String: [DebridFile]] = [:]
        for chunk in hashes.chunked(into: 80) {
            guard let r: CacheCheck = try? await formItems("/cache/check", chunk.map { ("items[]", $0) }),
                  r.status == "success", let flags = r.response else { continue }
            for (i, hash) in chunk.enumerated() where i < flags.count && flags[i] {
                let name = (r.filename.flatMap { i < $0.count ? $0[i] : nil } ?? nil) ?? hash
                let size = r.filesize.flatMap { i < $0.count ? $0[i].value : nil } ?? 0
                out[hash.lowercased()] = [DebridFile(id: 0, name: name, shortName: (name as NSString).lastPathComponent, size: size, mimetype: nil)]
            }
        }
        return out
    }

    private struct CacheCheck: Decodable {
        let status: String
        let response: [Bool]?
        let filename: [String?]?
        let filesize: [PMSize]?
    }
    /// Premiumize returns `filesize` as a base-10 STRING on a hit and the integer `0` on a miss; decode both.
    private struct PMSize: Decodable {
        let value: Int64
        init(from decoder: Decoder) throws {
            let c = try decoder.singleValueContainer()
            if let s = try? c.decode(String.self) { value = Int64(s) ?? 0 }
            else { value = (try? c.decode(Int64.self)) ?? 0 }
        }
    }

    private struct DirectDL: Decodable {
        let status: String
        let content: [Item]?
        struct Item: Decodable {
            let path: String?; let size: Int64?; let link: String?; let streamLink: String?
            enum CodingKeys: String, CodingKey { case path, size, link; case streamLink = "stream_link" }
        }
    }

    func resolve(infoHash: String, magnet: String, fileIdx: Int?, episode: DebridEpisode?) async throws -> URL {
        let dl: DirectDL = try await form("/transfer/directdl", ["src": magnet])
        guard dl.status == "success" else { throw DebridError.providerError("directdl \(dl.status)") }
        guard let content = dl.content, !content.isEmpty else { throw DebridError.notReady }
        let dfiles = content.enumerated().map { idx, c -> DebridFile in
            let name = c.path ?? ""
            return DebridFile(id: idx, name: name, shortName: (name as NSString).lastPathComponent, size: c.size ?? 0, mimetype: nil)
        }
        // fileIdx is torrent-wide; PM's directdl content order may differ, so pick by the filename/size
        // heuristic (which keeps `content[pick.id]` aligned), not by the raw torrent index.
        guard let pick = DebridResolve.pickFile(dfiles, episode: episode),
              content.indices.contains(pick.id) else { throw DebridError.noMatchingFile }
        let item = content[pick.id]
        guard let s = item.streamLink ?? item.link else { throw DebridError.providerError("no link") }
        return try await DebridPublicURLPolicy.playbackURL(from: s, failure: DebridError.providerError("no link"))
    }

    private func form<T: Decodable>(_ path: String, _ fields: [String: String]) async throws -> T {
        var c = URLComponents(string: Self.base + path)
        c?.queryItems = [URLQueryItem(name: "apikey", value: apiKey)]
        var req = URLRequest(url: c?.url ?? URL(string: Self.base)!)
        req.httpMethod = "POST"
        req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        req.httpBody = DebridForm.encode(fields)
        return try await DebridHTTP.decode(session, req)
    }

    /// POST with REPEATED form keys (the `[String: String]` `form` above collapses duplicate keys, but
    /// `/cache/check` needs many `items[]=...`). `apikey` rides the query, matching `form`.
    private func formItems<T: Decodable>(_ path: String, _ pairs: [(String, String)]) async throws -> T {
        var c = URLComponents(string: Self.base + path)
        c?.queryItems = [URLQueryItem(name: "apikey", value: apiKey)]
        var req = URLRequest(url: c?.url ?? URL(string: Self.base)!)
        req.httpMethod = "POST"
        req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        req.httpBody = DebridForm.encode(pairs)
        return try await DebridHTTP.decode(session, req)
    }
}

// MARK: - Shared HTTP helpers (for the query/Bearer-auth resolvers above)

enum DebridForm {
    /// `application/x-www-form-urlencoded` body from string fields.
    static func encode(_ fields: [String: String]) -> Data {
        encode(fields.map { ($0.key, $0.value) })
    }

    /// Repeated-key variant for provider endpoints such as `items[]=...`.
    static func encode(_ fields: [(String, String)]) -> Data {
        Data(fields.map { "\(encodeComponent($0.0))=\(encodeComponent($0.1))" }
            .joined(separator: "&").utf8)
    }

    /// WHATWG-style form component encoding. A literal `+` must be `%2B`, while a space becomes `+`.
    /// Encoding the UTF-8 bytes directly keeps `&` and `=` inside magnet links from becoming form separators.
    private static func encodeComponent(_ value: String) -> String {
        var encoded = ""
        encoded.reserveCapacity(value.utf8.count)
        for byte in value.utf8 {
            switch byte {
            case 0x41...0x5A, 0x61...0x7A, 0x30...0x39, 0x2D, 0x2E, 0x5F, 0x7E:
                encoded.unicodeScalars.append(UnicodeScalar(byte))
            case 0x20:
                encoded.append("+")
            default:
                encoded.append(String(format: "%%%02X", byte))
            }
        }
        return encoded
    }
}

enum DebridHTTP {
    /// Send a request and decode JSON, mapping 401/403 to `.invalidKey`, other non-2xx to `.providerError`,
    /// and decode failures to `.providerError`, the same contract `TorBoxResolver.send` uses.
    // The provider's original resolver actor owns its response model's Decodable conformance.
    // Inherit that executor across the URLSession suspension rather than transferring a possibly
    // actor-isolated conformance to the generic executor. The caller remains off the UI actor.
    static func decode<T: Decodable>(_ session: URLSession, _ req: URLRequest,
                                     isolation: isolated (any Actor)? = #isolation) async throws -> T {
        let (data, response) = try await session.data(for: req)
        let code = (response as? HTTPURLResponse)?.statusCode ?? 0
        if code == 401 || code == 403 { throw DebridError.invalidKey }
        guard (200...299).contains(code) else { throw DebridError.providerError("HTTP \(code)") }
        do { return try JSONDecoder().decode(T.self, from: data) }
        catch { throw DebridError.providerError("decode: \(error.localizedDescription)") }
    }
}

// MARK: - Coordinator

/// Builds resolvers from the user's stored keys and drives cache-check + playback resolution. TorBox is
/// wired now; Real-Debrid (add-then-poll, no instant cache-check), AllDebrid, and Premiumize slot in as
/// further `DebridResolving` conformers. Owned by the stream/play layer; reads `DebridKeys.shared`.
///
/// ISOLATION: this is an `actor`, NOT `@MainActor`. Its only state (`resolvers`, `torboxUsenet`) is mutated
/// in `reload(snapshot:)` / `warmIfNeeded()` and read in the async resolve/cache-check methods, so the actor's own serial executor keeps
/// those accesses race-free WITHOUT pinning them to the main thread. This matters for `cacheCheck`: the
/// per-provider probes are already off-main (the resolvers are actors), but under the old `@MainActor` the
/// O(services x hashes) merge loop AND every `await` continuation resumed on the main actor, so a cacheCheck
/// over a large source list (thousands of hashes) hitched the UI thread. As an actor the merge and the
/// resumptions run on a background executor; nothing here is UI state, so nothing needs the main actor.
enum DebridCacheCheckResult: Sendable {
    case success([String: (service: DebridService, files: [DebridFile])])
    case failure
}

enum DebridUsenetCacheCheckResult: Sendable {
    case success(Set<String>)
    case failure
}

/// Best-effort classification of a thrown provider error into a `ProviderCircuitBreaker` reason. Every
/// actor's private `send()` (TorBoxResolver, RealDebridResolver, AllDebridResolver, PremiumizeResolver)
/// throws the raw `"HTTP \(code)"` string inside `DebridError.providerError` on a non-2xx response, so a
/// numeric suffix there is parsed back into a real status code; anything else (a raw `URLError` from a
/// transport failure, `.invalidKey`, `.notReady`, `.noMatchingFile`, `.notCached`, a decode failure, ...)
/// falls back to a best-effort text bucket. Pure and total: this never throws and always returns SOME
/// reason, so an error it cannot finely classify still trips the breaker via `.other` rather than being lost.
private func breakerReason(for error: Error) -> ProviderCircuitBreaker.FailureReason {
    if let urlError = error as? URLError { return .network(urlError.code) }
    if let debridError = error as? DebridError,
       case let .providerError(message) = debridError,
       message.hasPrefix("HTTP "),
       let code = Int(message.dropFirst("HTTP ".count)) {
        return .httpStatus(code)
    }
    return .other(String(describing: error))
}

actor DebridCoordinator {
    static let shared = DebridCoordinator()

    /// Testable production seam: the app uses the concrete providers below, while strict executable
    /// harnesses can supply an actor-backed provider that suspends at a real await and observes cancellation.
    /// The factory is never consulted by the singleton.
    typealias ResolverFactory = @Sendable (DebridCredentialSnapshot) -> [DebridService: any DebridResolving]

    private let resolverFactory: ResolverFactory?
    private let taskRegistry = DebridProviderTaskRegistry()

    private var resolvers: [DebridService: any DebridResolving] = [:]
    /// The TorBox usenet resolver, built only when a TorBox key is configured (usenet is a TorBox-only
    /// backend among the four services). Separate from `resolvers` because usenet resolves off an nzb link,
    /// not the infohash/magnet the `DebridResolving` protocol takes. nil = no TorBox key = usenet inert.
    private var torboxUsenet: TorBoxUsenetResolver?
    /// The last on-device NNTP failure reason per NZB, so an explicit play can say what actually went
    /// wrong (provider timeout, episode not found in the release, NZB unavailable) instead of a generic error.
    private var lastLocalUsenetFailure: [String: String] = [:]
    /// NZBs whose latest attempt did not ask TorBox to download them because the viewer's own providers are
    /// configured, so the explicit failure can say TorBox wasn't tried.
    private var usenetCloudCreateWithheld: Set<String> = []

    /// Whether the resolvers have been built at least once (from `reload(snapshot:)` or the lazy warm). A no-key
    /// user leaves `resolvers` empty, so `resolvers.isEmpty` alone cannot tell "never warmed" from "warmed,
    /// no keys" and would re-hop to the main actor on every resolve. This flag makes the lazy warm hop AT
    /// MOST ONCE until a key change explicitly reloads, preserving the cheap no-key fast path.
    private var didWarm = false
    /// High-water mark for the immutable credential snapshots that built the current resolver set.
    /// A delayed reload from an older owner is ignored, and every async result is checked against this
    /// revision before it is returned to a caller.
    private var latestCredentialRevision: UInt64 = 0
    private var currentCredentialOwner: CredentialScope = .signedOutDevice
    private var currentCredentialCapture: CredentialScopeRegistry.Capture?

    init(resolverFactory: ResolverFactory? = nil) {
        self.resolverFactory = resolverFactory
    }

    /// (Re)build resolvers from a Sendable key SNAPSHOT. Call after a key changes.
    ///
    /// RACE-SAFETY: takes a `[DebridService: String]` value, NOT the `DebridKeys` reference. `DebridKeys.keys`
    /// is a plain `@Published` dictionary mutated on the MAIN actor (per-keystroke `setKey`, and the
    /// sync-apply path). Reading that dictionary from THIS actor's background executor while main mutates it
    /// is a concurrent Dictionary read/write == undefined behavior. So every caller captures a snapshot on
    /// the main actor and hands us the value; we only ever touch the immutable copy.
    func reload(snapshot: DebridCredentialSnapshot) async {
        // A queued reload is not authority. Reject it unless the registry still proves the exact owner
        // capture that produced this snapshot; this closes the window before a newer reload reaches the actor.
        guard snapshot.owner == snapshot.authorityCapture.scope,
              CredentialScopeRegistry.shared.isCurrent(snapshot.authorityCapture) else { return }
        let incomingRevision = snapshot.revision
        // Revision zero is the legitimate first snapshot on a fresh signed-out device. Once a snapshot has
        // been accepted, only a strictly newer revision may replace it; this is the latest-only resolver
        // rule that fences delayed reloads from an older owner/session.
        guard !didWarm || incomingRevision > latestCredentialRevision else { return }

        // Resolver references are not task cancellation. Physically cancel and await every provider task
        // from the previous owner/revision before publishing this snapshot. While this await is in flight,
        // the registry rejects new provider admissions, so a new owner fails fast rather than waiting behind
        // old network work.
        let transition = await taskRegistry.beginTransition()
        guard snapshot.owner == snapshot.authorityCapture.scope,
              CredentialScopeRegistry.shared.isCurrent(snapshot.authorityCapture),
              !didWarm || incomingRevision > latestCredentialRevision else {
            await taskRegistry.finishTransition(transition)
            return
        }

        // The same owner and TorBox key keep that account's Usenet job ledger across this rebuild.
        let previousUsenet = currentCredentialOwner == snapshot.owner ? torboxUsenet : nil
        latestCredentialRevision = incomingRevision
        currentCredentialOwner = snapshot.owner
        currentCredentialCapture = snapshot.authorityCapture
        resolvers.removeAll()
        torboxUsenet = nil
        func keyFor(_ s: DebridService) -> String? {
            guard let k = snapshot.keys[s], !k.isEmpty else { return nil }
            return k
        }
        if let resolverFactory {
            resolvers = resolverFactory(snapshot)
        } else {
            if let k = keyFor(.torBox) {
                resolvers[.torBox] = TorBoxResolver(apiKey: k)
                torboxUsenet = TorBoxUsenetResolver(apiKey: k,
                                                    jobLedger: previousUsenet?.ledgerForReplacement(apiKey: k))
            }
            if let k = keyFor(.realDebrid) { resolvers[.realDebrid] = RealDebridResolver(apiKey: k) }
            if let k = keyFor(.allDebrid) { resolvers[.allDebrid] = AllDebridResolver(apiKey: k) }
            if let k = keyFor(.premiumize) { resolvers[.premiumize] = PremiumizeResolver(apiKey: k) }
        }
        didWarm = true
        await taskRegistry.finishTransition(
            transition,
            owner: snapshot.owner,
            capture: snapshot.authorityCapture,
            revision: incomingRevision
        )
    }

    /// Lazy first-use warm: build the resolvers from a fresh main-actor snapshot IF they have not been built
    /// yet. Replaces the old synchronous `if resolvers.isEmpty { reload() }` warm, which read `DebridKeys`
    /// off-main (the race). Hopping to the main actor for the snapshot keeps the read serialized with the
    /// key writers; the `reload` that follows only touches actor-isolated state on this executor.
    private func warmIfNeeded() async {
        guard !didWarm else { return }
        let capture = CredentialScopeRegistry.shared.capture()
        let snapshot = await MainActor.run { DebridKeys.shared.credentialSnapshot }
        // Re-check under the actor: a concurrent warm (or an explicit reload) may have run across the await.
        guard !didWarm,
              snapshot.owner == capture.scope,
              snapshot.authorityCapture == capture,
              CredentialScopeRegistry.shared.isCurrent(capture) else { return }
        await reload(snapshot: snapshot)
    }

    private func currentAuthorityCapture() -> CredentialScopeRegistry.Capture? {
        let capture = CredentialScopeRegistry.shared.capture()
        guard currentCredentialOwner == capture.scope,
              currentCredentialCapture == capture,
              CredentialScopeRegistry.shared.isCurrent(capture) else { return nil }
        return capture
    }

    private func isCurrent(_ capture: CredentialScopeRegistry.Capture, revision: UInt64) -> Bool {
        currentCredentialCapture == capture
            && currentCredentialOwner == capture.scope
            && latestCredentialRevision == revision
            && CredentialScopeRegistry.shared.isCurrent(capture)
    }

    /// Run one heterogeneous provider operation behind an exact owner/revision lease. The detached task is
    /// the physical provider boundary that reload cancels and awaits; the coordinator's post-await fences
    /// remain defense in depth for a provider that returns a value at the same instant as cancellation.
    private func runProvider<Value: Sendable>(
        capture: CredentialScopeRegistry.Capture,
        revision: UInt64,
        operation: @escaping @Sendable () async throws -> Value
    ) async throws -> Value {
        guard let started = await taskRegistry.start(
            owner: capture.scope,
            capture: capture,
            revision: revision,
            operation: operation
        ) else { throw DebridError.sessionChanged }
        let lease = started.lease
        let providerTask = started.task
        do {
            try Task.checkCancellation()
            let value = try await withTaskCancellationHandler {
                try await providerTask.value
            } onCancel: {
                providerTask.cancel()
            }
            try Task.checkCancellation()
            await taskRegistry.finish(lease)
            return value
        } catch {
            providerTask.cancel()
            _ = await providerTask.result
            await taskRegistry.finish(lease)
            throw error
        }
    }

    /// True when a usenet resolve is possible (a TorBox key is configured). Gates both the usenet play
    /// path and the usenet cache-check; with no TorBox key everything usenet behaves exactly as before.
    var hasUsenetResolver: Bool {
        get async {
            await warmIfNeeded()
            guard currentAuthorityCapture() != nil else { return false }
            return torboxUsenet != nil
        }
    }

    var hasAnyResolver: Bool {
        get async {
            await warmIfNeeded()
            guard currentAuthorityCapture() != nil else { return false }
            return !resolvers.isEmpty
        }
    }

    /// Which provider has each hash cached (first configured provider that reports it), with the files.
    /// Queries every configured provider CONCURRENTLY (resolvers are actors, so the captures are Sendable),
    /// then merges in a deterministic `DebridService.allCases` priority order so the chosen provider for a
    /// hash is stable. An empty successful provider response is distinct from a failed provider round, so
    /// cache awareness can retry transient failures instead of deduping them as an empty cache.
    func cacheCheck(hashes: [String]) async -> DebridCacheCheckResult {
        await warmIfNeeded()
        guard let capture = currentAuthorityCapture() else { return .failure }
        guard !resolvers.isEmpty, !hashes.isEmpty else { return .success([:]) }
        let revision = latestCredentialRevision
        let rounds: [(service: DebridService, map: [String: [DebridFile]], succeeded: Bool)] = await withTaskGroup(
            of: (service: DebridService, map: [String: [DebridFile]], succeeded: Bool).self
        ) { group in
            for (service, resolver) in resolvers {
                group.addTask {
                    do {
                        let map = try await self.runProvider(
                            capture: capture,
                            revision: revision
                        ) {
                            try await resolver.checkCache(hashes: hashes)
                        }
                        return (service, map, true)
                    } catch {
                        return (service, [:], false)
                    }
                }
            }
            var collected: [(service: DebridService, map: [String: [DebridFile]], succeeded: Bool)] = []
            for await round in group { collected.append(round) }
            return collected
        }
        guard isCurrent(capture, revision: revision) else { return .failure }
        guard rounds.allSatisfy({ $0.succeeded }) else { return .failure }
        var out: [String: (service: DebridService, files: [DebridFile])] = [:]
        for service in DebridService.allCases {
            guard let map = rounds.first(where: { $0.service == service })?.map else { continue }
            for (hash, files) in map where !files.isEmpty && out[hash] == nil {
                out[hash] = (service, files)
            }
        }
        return .success(out)
    }

    /// Resolve a torrent to a direct stream URL via the given (or first available) provider.
    func resolve(service: DebridService? = nil, infoHash: String, magnet: String,
                 fileIdx: Int?, episode: DebridEpisode?) async throws -> URL {
        await warmIfNeeded()
        guard let capture = currentAuthorityCapture() else { throw DebridError.sessionChanged }
        let revision = latestCredentialRevision
        let resolver = pick(service)
        guard let resolver else { throw DebridError.noKey }
        let breakerProvider = resolver.service.rawValue
        let breakerSource = infoHash.lowercased()
        // A provider/source pair that has been failing has a shared, cross-view memory of that now (see
        // `ProviderCircuitBreaker`); this fails fast with no network instead of re-hammering a provider some
        // OTHER caller (a different view, a different player instance) already learned is down for this hash.
        guard await ProviderCircuitBreaker.shared.shouldAttempt(
            provider: breakerProvider, sourceID: breakerSource
        ) else { throw DebridError.providerError("circuit open, backing off \(breakerProvider)") }
        let result: URL
        do {
            result = try await runProvider(capture: capture, revision: revision) {
                try await resolver.resolve(infoHash: infoHash, magnet: magnet, fileIdx: fileIdx, episode: episode)
            }
        } catch {
            await recordBreakerFailure(error, provider: breakerProvider, sourceID: breakerSource, phase: .resolve)
            throw error
        }
        guard isCurrent(capture, revision: revision) else { throw DebridError.sessionChanged }
        await ProviderCircuitBreaker.shared.recordSuccess(provider: breakerProvider, sourceID: breakerSource)
        return result
    }

    /// Resolve, surfacing the provider + ids (for a later `reresolve`). Chooses the given service or the
    /// first configured resolver (the same choice `resolve` makes).
    func resolveWithIds(service: DebridService? = nil, infoHash: String, magnet: String,
                        fileIdx: Int?, episode: DebridEpisode?)
        async throws -> (result: (url: URL, torrentId: Int?, fileId: Int?), service: DebridService) {
        await warmIfNeeded()
        guard let capture = currentAuthorityCapture() else { throw DebridError.sessionChanged }
        let revision = latestCredentialRevision
        guard let resolver = pick(service) else { throw DebridError.noKey }
        let breakerProvider = resolver.service.rawValue
        let breakerSource = infoHash.lowercased()
        guard await ProviderCircuitBreaker.shared.shouldAttempt(
            provider: breakerProvider, sourceID: breakerSource
        ) else { throw DebridError.providerError("circuit open, backing off \(breakerProvider)") }
        let r: (url: URL, torrentId: Int?, fileId: Int?)
        do {
            r = try await runProvider(capture: capture, revision: revision) {
                try await resolver.resolveWithIds(infoHash: infoHash, magnet: magnet, fileIdx: fileIdx, episode: episode)
            }
        } catch {
            await recordBreakerFailure(error, provider: breakerProvider, sourceID: breakerSource, phase: .resolve)
            throw error
        }
        guard isCurrent(capture, revision: revision) else { throw DebridError.sessionChanged }
        await ProviderCircuitBreaker.shared.recordSuccess(provider: breakerProvider, sourceID: breakerSource)
        return (r, resolver.service)
    }

    /// Regenerate a fresh direct link for a previously-resolved file through the SAME provider, skipping the
    /// add step where the provider supports it. Throws `.noKey` when that provider is no longer configured,
    /// `.notCached`/`.providerError` when the file is gone. Used by the Continue-Watching resume path to
    /// refresh an expired debrid link without the slow full add-on re-resolve.
    func reresolve(service: DebridService, infoHash: String, torrentId: Int?, fileId: Int?, fileIdx: Int?,
                   episode: DebridEpisode? = nil, requiresSemanticSelection: Bool)
        async throws -> URL {
        await warmIfNeeded()
        guard let capture = currentAuthorityCapture() else { throw DebridError.sessionChanged }
        let revision = latestCredentialRevision
        guard let resolver = resolvers[service] else { throw DebridError.noKey }
        let breakerProvider = service.rawValue
        let breakerSource = infoHash.lowercased()
        guard await ProviderCircuitBreaker.shared.shouldAttempt(
            provider: breakerProvider, sourceID: breakerSource
        ) else { throw DebridError.providerError("circuit open, backing off \(breakerProvider)") }
        let result: URL
        do {
            result = try await runProvider(capture: capture, revision: revision) {
                try await resolver.reresolveLink(
                    infoHash: infoHash, torrentId: torrentId, fileId: fileId, fileIdx: fileIdx,
                    episode: episode, requiresSemanticSelection: requiresSemanticSelection
                )
            }
        } catch {
            await recordBreakerFailure(error, provider: breakerProvider, sourceID: breakerSource, phase: .download)
            throw error
        }
        guard isCurrent(capture, revision: revision) else { throw DebridError.sessionChanged }
        await ProviderCircuitBreaker.shared.recordSuccess(provider: breakerProvider, sourceID: breakerSource)
        return result
    }

    private func pick(_ service: DebridService?) -> (any DebridResolving)? {
        if let service { return resolvers[service] }
        return resolvers.values.first
    }

    /// Record a real provider failure into the shared circuit breaker, skipping the two app-side races that
    /// are not the provider's fault: a cancelled resolve (the caller moved on, e.g. the user backed out or a
    /// faster candidate already won) and a session/capture change (`.sessionChanged`, a different account or
    /// profile became current mid-request). Neither should count against a provider's failure streak.
    private func recordBreakerFailure(
        _ error: Error, provider: String, sourceID: String, phase: ProviderCircuitBreaker.Phase
    ) async {
        guard !(error is CancellationError), (error as? DebridError) != .sessionChanged else { return }
        await ProviderCircuitBreaker.shared.recordFailure(
            provider: provider, sourceID: sourceID, phase: phase, reason: breakerReason(for: error)
        )
    }

    // MARK: Usenet (TorBox-only)

    /// Resolve a usenet stream (nzb link) to a direct HTTPS URL via the TorBox usenet backend. Throws
    /// `.noKey` when no TorBox key is configured, so the bounded resolve below collapses it to `nil`.
    /// `knownHash` = the stream's authoritative NZB md5 when its emitter carried one (nil otherwise).
    /// `wait` = a viewer waiting for an uncached NZB (an explicit play only); nil keeps the bounded check.
    func resolveUsenet(nzbUrl: String, knownHash: String? = nil, fileMustInclude: String?, fileIdx: Int?, episode: DebridEpisode?,
                       allowCreate: Bool = true,
                       expectedCapture: CredentialScopeRegistry.Capture, expectedRevision: UInt64,
                       inheritedNativeOwner: UsenetLocalResolver.NativeOwner? = nil,
                       wait: TorBoxUsenetWait? = nil) async throws -> URL {
        // The log names the owner check that stopped the cloud leg (fixed labels only).
        let nativeOwnerFailure: @Sendable () async -> String? = {
            guard let failed = await inheritedNativeOwner?.failedCheck() else { return nil }
            DebridProbe.log("usenet-cloud", "owner check failed check=native_\(failed)")
            return failed
        }
        let validateNativeOwner: @Sendable () async throws -> Void = {
            guard inheritedNativeOwner != nil else { return }
            guard !Task.isCancelled, await nativeOwnerFailure() == nil, !Task.isCancelled else { throw CancellationError() }
        }
        try await validateNativeOwner()
        await warmIfNeeded()
        try await validateNativeOwner()
        guard let capture = currentAuthorityCapture(), capture == expectedCapture,
              latestCredentialRevision == expectedRevision else { throw DebridError.sessionChanged }
        guard inheritedNativeOwner == nil || inheritedNativeOwner?.credential == capture else { throw DebridError.sessionChanged }
        let revision = expectedRevision
        guard let usenet = torboxUsenet else { throw DebridError.noKey }
        let breakerProvider = DebridService.torBox.rawValue
        let breakerSource = knownHash ?? nzbUrl
        guard await ProviderCircuitBreaker.shared.shouldAttempt(
            provider: breakerProvider, sourceID: breakerSource
        ) else { throw DebridError.providerError("circuit open, backing off \(breakerProvider)") }
        guard isCurrent(expectedCapture, revision: expectedRevision) else { throw DebridError.sessionChanged }
        try await validateNativeOwner()
        let result: URL
        do {
            result = try await runProvider(capture: capture, revision: revision) {
                try await validateNativeOwner()
                return try await usenet.resolve(
                    nzbUrl: nzbUrl, knownHash: knownHash, fileMustInclude: fileMustInclude,
                    fileIdx: fileIdx, episode: episode, allowCreate: allowCreate,
                    ownerIsCurrent: {
                        guard await self.isCurrent(expectedCapture, revision: expectedRevision) else {
                            DebridProbe.log("usenet-cloud", "owner check failed check=credential_revision")
                            return false
                        }
                        return await nativeOwnerFailure() == nil
                    },
                    wait: wait
                )
            }
        } catch {
            // A queued/download-running job is healthy provider work, not a circuit-breaker failure.
            if (error as? DebridError) != .notReady {
                await recordBreakerFailure(error, provider: breakerProvider, sourceID: breakerSource, phase: .resolve)
            }
            throw error
        }
        guard isCurrent(capture, revision: revision) else { throw DebridError.sessionChanged }
        try await validateNativeOwner()
        await ProviderCircuitBreaker.shared.recordSuccess(provider: breakerProvider, sourceID: breakerSource)
        try await validateNativeOwner()
        return result
    }

    /// Which nzb md5s the user's TorBox usenet account has cached (drives the ⚡ on usenet rows). Empty (a
    /// successful no-op) when no TorBox key is configured. Provider failure remains distinct so a transient
    /// outage does not poison cache-awareness deduplication. Keys are the lowercased md5 identifiers, matching
    /// `TorBoxUsenetResolver.identifier(forNzbURL:)`.
    func usenetCacheCheck(nzbMD5s: [String]) async -> DebridUsenetCacheCheckResult {
        await warmIfNeeded()
        guard let capture = currentAuthorityCapture() else { return .failure }
        let revision = latestCredentialRevision
        guard let usenet = torboxUsenet, !nzbMD5s.isEmpty else { return .success([]) }
        do {
            let map = try await runProvider(capture: capture, revision: revision) {
                try await usenet.checkCache(hashes: nzbMD5s)
            }
            guard isCurrent(capture, revision: revision) else { return .failure }
            return .success(Set(map.filter { !$0.value.isEmpty }.keys))
        } catch {
            return .failure
        }
    }
}

// MARK: - Play-path bridge (cached debrid → direct link)

extension CoreStream {
    /// The authoritative NZB md5 a usenet stream's emitter attached via a `usenethash:` marker in
    /// `sources` (TorBox search results carry TorBox's own cache key there). nil when absent; the
    /// cache-check / resolve poll then falls back to md5-of-the-link.
    var usenetKnownHash: String? {
        sources?.first(where: { $0.hasPrefix("usenethash:") })
            .map { String($0.dropFirst("usenethash:".count)).lowercased() }
    }
}

extension DebridCoordinator {
    /// Manual NZB playback gets a typed terminal outcome.  Auto-pick continues using the optional resolver
    /// below so it can skip an unavailable row without spending time downloading every NZB candidate.
    enum ExplicitUsenetResolution: Sendable, Equatable {
        case ready(DebridPlaybackRef)
        case unsupported(String)
        case failed(String)
    }

    /// Resolve a user-selected NZB without the cache gate that intentionally keeps unattended candidate
    /// selection fast.  Messages are stable and actionable, and deliberately contain no host, URL, or
    /// credential material. `titleID` is the source list's title, so an indexer refusal can demote that
    /// indexer's rows for it; `torBoxCachedUsenetURLs` is the source list's TorBox cached marker. `wait` lets the
    /// viewer wait for an uncached NZB on TorBox with live progress (`TorBoxUsenetWaitBoard.begin`); without it
    /// TorBox gets the short bounded check.
    func resolveExplicitUsenetPlayback(for stream: CoreStream,
                                       episode: DebridEpisode? = nil,
                                       titleID: String? = nil,
                                       torBoxCachedUsenetURLs: Set<String>? = nil,
                                       wait: TorBoxUsenetWait? = nil) async -> ExplicitUsenetResolution {
        // Every way out ends the wait, so no row keeps showing it: the viewer's own providers played it, TorBox was
        // never asked, the account changed. The board keeps a final word TorBox already gave.
        defer { wait?.onUpdate(.ended) }
        guard stream.isUsenet else {
            return .unsupported("This source is not an NZB stream.")
        }
        let remoteAvailable = DebridPlaybackAvailability.shared.canResolveUsenetRemotely
        // The selected local transport may still be starting. Resolution performs a bounded wait
        // before trying the user's configured cloud route. Lite has no local transport.
        #if VORTX_NO_EMBEDDED_SERVER
        let localAvailable = false
        #else
        let localAvailable = UsenetProviderStore.isConfigured || !stream.usenetServers.isEmpty
        #endif
        guard remoteAvailable || localAvailable else {
            #if VORTX_NO_EMBEDDED_SERVER
            return .unsupported("This build cannot play NZB streams locally. Configure a TorBox account or use another source.")
            #else
            return .unsupported("NZB playback needs an encrypted Usenet login, a supported add-on or a TorBox account. Edit paused logins in Usenet settings.")
            #endif
        }
        // One owner for the whole tap, so the own-provider retry below never runs under a later owner.
        let nativeOwner = await UsenetLocalResolver.captureNativeOwner()
        // The tapped row's TorBox cached marker sends it straight to TorBox. It is not a cache gate
        // (`confirmedUsenetURLs` stays nil), so an uncached row keeps every route, and a failure TorBox can
        // fix may start one TorBox download for this NZB.
        if let ref = await resolvePlaybackRef(for: stream, episode: episode,
                                              confirmedCachedHashes: nil,
                                              confirmedUsenetURLs: nil,
                                              torBoxCachedUsenetURLs: torBoxCachedUsenetURLs,
                                              waitForLocalUsenetNode: true,
                                              usenetResolveTimeout: .seconds(35),
                                              nativeOwner: nativeOwner,
                                              permitsUsenetFallbackCreate: true,
                                              usenetWait: wait) {
            return .ready(ref)
        }
        guard !Task.isCancelled else { return .failed("NZB playback was cancelled.") }
        let nzb = TorBoxUsenetCacheGate.preferredNZB(stream.usenetURLs, confirmed: nil, marked: torBoxCachedUsenetURLs)
        // Back while waiting: nothing else is tried. Only a job TorBox holds carries on in the account.
        if wait?.token.isStopped == true {
            let held: Bool
            if let nzb { held = await torboxUsenet?.hasJob(nzbURL: nzb, knownHash: stream.usenetKnownHash) == true }
            else { held = false }
            return .failed(held ? TorBoxUsenetWait.stoppedMessage : TorBoxUsenetWait.stoppedBeforeJobMessage)
        }
        // The NZB the own providers last tried, which keys their failure reason.
        let localNZB: String?
        #if VORTX_NO_EMBEDDED_SERVER
        localNZB = nzb
        #else
        // TorBox could not play a row it marked cached (an error, a stale marker still preparing, the deadline).
        // The viewer's own providers still get one try, with TorBox excluded so it is never asked twice.
        if localAvailable, let nzb, TorBoxUsenetCacheGate.isCached(nzb, confirmed: nil, marked: torBoxCachedUsenetURLs) {
            DebridProbe.log("resolve", "usenet nzb=\(DebridProbe.h8(nzb)) TorBox cached marker did not play -> trying own providers")
            if let ref = await resolvePlaybackRef(for: stream, episode: episode,
                                                  confirmedCachedHashes: nil,
                                                  confirmedUsenetURLs: nil,
                                                  waitForLocalUsenetNode: true,
                                                  usenetResolveTimeout: .seconds(35),
                                                  excludingUsenetRoutes: [.torBoxCloud],
                                                  nativeOwner: nativeOwner) {
                return .ready(ref)
            }
            guard !Task.isCancelled else { return .failed("NZB playback was cancelled.") }
            localNZB = TorBoxUsenetCacheGate.preferredNZB(stream.usenetURLs, confirmed: nil, marked: nil)
        } else {
            localNZB = nzb
        }
        #endif
        if let capture = currentAuthorityCapture(), let nzb {
            let revision = latestCredentialRevision
            let waiting = await torboxUsenet?.isWaiting(nzbURL: nzb, knownHash: stream.usenetKnownHash) == true
            if waiting, !Task.isCancelled, isCurrent(capture, revision: revision) {
                if wait != nil { return .failed(TorBoxUsenetWait.stillPreparingMessage) }
                return .failed("TorBox is still preparing this NZB. Select this source again to check the same download without starting it over.")
            }
        }
        let reason = localNZB.flatMap { lastLocalUsenetFailure[$0] }
        // TorBox would fetch the same refused link, so an indexer refusal never mentions TorBox.
        let withheld = nzb.map { usenetCloudCreateWithheld.contains($0) } ?? false
        let refused = reason.map(UsenetLocalFailure.isIndexerRefusal) ?? false
        let torBoxNote = withheld && !refused ? " " + UsenetFailureMessage.torBoxNotTried : ""
        // Other indexers' rows for this title rank first for the rest of the day.
        if refused, let localNZB, let titleID { UsenetIndexerRefusals.shared.noteRefusal(nzbURL: localNZB, titleID: titleID) }
        if let message = reason.flatMap(UsenetFailureMessage.forLocalReason) {
            return .failed(message + torBoxNote)
        }
        if !remoteAvailable {
            return .failed("This NZB could not be started with the configured providers. Native playback supports raw video, stored RAR and COPY 7z archives. Compressed, encrypted or repair-required sources need a supported TorBox route or another source.")
        }
        return .failed("This NZB source could not be started. Check that the provider is available and try another source." + torBoxNote)
    }

    /// Mint one replacement URL after a player has proved that the previous Usenet route failed. Recovery is
    /// intentionally monotonic: an add-on route can advance to saved NNTP/cloud, a saved route can advance to
    /// cloud, and cloud (or a legacy ref with no provenance) never starts a new cycle.  The raw NZB descriptor
    /// remains inside this coordinator; the player only receives a fresh opaque playback reference.
    @MainActor func recoverUsenetPlayback(for stream: CoreStream, previous: DebridPlaybackRef,
                               episode: DebridEpisode? = nil) async throws -> DebridPlaybackRef? {
        let nativeOwner = UsenetLocalResolver.captureNativeOwner()
        try Task.checkCancellation()
        guard stream.isUsenet, stream.url == nil, let previousRoute = previous.usenetRoute else { return nil }
        guard await nativeOwner.permitsRecovery(from: previous.nativeUsenetLease) else { throw CancellationError() }
        let excluded: Set<DebridUsenetRoute>
        switch previousRoute {
        case .addonNNTP:
            excluded = [.addonNNTP]
        case .savedNNTP:
            // Replaying add-on here would restart the route that necessarily failed before saved NNTP won.
            excluded = [.addonNNTP, .savedNNTP]
        case .torBoxCloud:
            // We do not retain a multi-hop route history in a persisted ref; a cloud failure must not guess
            // that a local route has not already failed, so stop rather than cycling paid/provider attempts.
            return nil
        }
        let result = await resolvePlaybackRef(for: stream, episode: episode,
                                               confirmedCachedHashes: nil, confirmedUsenetURLs: nil,
                                               waitForLocalUsenetNode: true,
                                               usenetResolveTimeout: .seconds(35),
                                               excludingUsenetRoutes: excluded, nativeOwner: nativeOwner)
        try Task.checkCancellation()
        return result
    }

    /// Streaming-settle ceiling for an in-line resolve. A CONFIRMED-cached torrent resolves in ~1 round trip,
    /// so 5s comfortably covers it while bounding a stall (a flaky provider, a hung network) so the play action
    /// never hangs the UI. On timeout the resolve Task is cancelled and the caller falls soft to the local
    /// engine. Kept tight (was 15s) because the manual play path now only resolves CONFIRMED-cached picks (a
    /// not-confirmed pick returns nil with zero network and falls straight through), so nothing here should ever
    /// need an add-then-poll window; a resolve that has not produced a link in 5s is a stall, not a slow cache.
    private static let resolveTimeout: Duration = .seconds(5)

    /// The single bridge from a tapped/auto-picked RAW TORRENT to a debrid DIRECT link for playback.
    ///
    /// Returns a remote HTTPS URL the player can open as a plain direct stream (NOT a torrent; it does not
    /// match the `{server}:11470/{40-hex}/{idx}` shape the player keys torrent behaviour off, so it gets no
    /// `/create`, no warm-up, and no `closeTorrent` teardown), or `nil` when the caller should use today's
    /// path unchanged. It is FAIL-SOFT by construction: every non-success (no key, not a raw torrent, any
    /// `DebridError`, a throw, or the timeout) returns `nil`, so the user is never left unable to play.
    ///
    /// NO-KEY GUARANTEE: with no resolver configured (`hasAnyResolver == false`) this returns `nil`
    /// immediately with no network and no provider contact (only the at-most-once lazy warm hop), so the
    /// caller runs exactly the code it ran before this feature existed. The same immediate `nil` applies to
    /// any non-raw-torrent stream (direct URL, YouTube, externalUrl), so direct/trailer playback is also untouched.
    ///
    /// - Parameters:
    ///   - stream: the stream the user is about to play.
    ///   - episode: the SxEy target for a series, so a season-pack resolves the right file. `nil` for movies.
    ///   - confirmedCachedHashes: when non-nil, a raw torrent only resolves if its infoHash is in this set (an
    ///     account-confirmed `DebridCacheAwareness.cachedHashes`); a not-confirmed pick returns nil with ZERO
    ///     network so the caller falls through to the instant embedded path. Pass this on the MANUAL/single
    ///     play paths to keep a tap instant. nil (the default) keeps the pre-gate behaviour for callers that
    ///     already pre-filter to cached candidates (`resolveFirstPlayable`) or want an unconditional resolve.
    ///   - confirmedUsenetURLs: the usenet parallel of `confirmedCachedHashes` (account-confirmed nzb links).
    func resolvedPlaybackURL(for stream: CoreStream, episode: DebridEpisode? = nil,
                             confirmedCachedHashes: Set<String>? = nil,
                             confirmedUsenetURLs: Set<String>? = nil) async -> URL? {
        await resolvedPlaybackRef(for: stream, episode: episode,
                                  confirmedCachedHashes: confirmedCachedHashes,
                                  confirmedUsenetURLs: confirmedUsenetURLs)?.url
    }

    /// The same bounded, fail-soft resolve as `resolvedPlaybackURL`, but returning the full
    /// `DebridPlaybackRef` (URL + provider + reresolve ids) so the play-record can persist enough to
    /// later refresh an expired link. `resolvedPlaybackURL` is a thin `?.url` wrapper over this, so every
    /// guarantee (raw-torrent-only, no-key immediate nil (no network, only the at-most-once lazy warm hop),
    /// timeout → nil) is identical.
    ///   - torBoxCachedUsenetURLs: NZB links whose rows show TorBox's cached marker. A marked link goes
    ///     straight to TorBox; unlike `confirmedUsenetURLs` it never blocks an unmarked link's routes.
    ///   - permitsUsenetFallbackCreate: an explicit tap only. When the viewer's own providers fail in a way
    ///     TorBox can fix, TorBox may start one download for this NZB (once per account, never for an
    ///     indexer refusal). Unattended picks and recovery never start one.
    ///   - usenetWait: an explicit tap only. A viewer waiting for an uncached NZB on TorBox, which gives the
    ///     TorBox leg the wait's own limit instead of `usenetResolveTimeout`. Unattended picks never pass one.
    @MainActor func resolvedPlaybackRef(for stream: CoreStream, episode: DebridEpisode? = nil,
                             confirmedCachedHashes: Set<String>? = nil,
                             confirmedUsenetURLs: Set<String>? = nil,
                             torBoxCachedUsenetURLs: Set<String>? = nil,
                             waitForLocalUsenetNode: Bool = false,
                             usenetResolveTimeout: Duration = DebridCoordinator.resolveTimeout,
                             excludingUsenetRoutes: Set<DebridUsenetRoute> = [],
                             permitsUsenetFallbackCreate: Bool = false,
                             usenetWait: TorBoxUsenetWait? = nil) async -> DebridPlaybackRef? {
        let nativeOwner = UsenetLocalResolver.captureNativeOwner()
        return await resolvePlaybackRef(for: stream, episode: episode,
            confirmedCachedHashes: confirmedCachedHashes, confirmedUsenetURLs: confirmedUsenetURLs,
            torBoxCachedUsenetURLs: torBoxCachedUsenetURLs,
            waitForLocalUsenetNode: waitForLocalUsenetNode, usenetResolveTimeout: usenetResolveTimeout,
            excludingUsenetRoutes: excludingUsenetRoutes, nativeOwner: nativeOwner,
            permitsUsenetFallbackCreate: permitsUsenetFallbackCreate, usenetWait: usenetWait)
    }

    /// Provider/cache work stays on this actor. Only immutable authority crosses from the entry.
    private func resolvePlaybackRef(for stream: CoreStream, episode: DebridEpisode? = nil,
                             confirmedCachedHashes: Set<String>? = nil,
                             confirmedUsenetURLs: Set<String>? = nil,
                             torBoxCachedUsenetURLs: Set<String>? = nil,
                             waitForLocalUsenetNode: Bool = false,
                             usenetResolveTimeout: Duration = DebridCoordinator.resolveTimeout,
                             excludingUsenetRoutes: Set<DebridUsenetRoute> = [],
                             nativeOwner: UsenetLocalResolver.NativeOwner,
                             permitsUsenetFallbackCreate: Bool = false,
                             usenetWait: TorBoxUsenetWait? = nil) async -> DebridPlaybackRef? {
        let selectionEpisode = episode.map {
            DebridEpisode(
                season: $0.season, episode: $0.episode,
                sourceFilename: $0.sourceFilename ?? stream.behaviorHints?.filename
            )
        }
        // USENET first: a stream with an `.nzb` link (and no direct `url`) resolves through the TorBox
        // usenet backend, gated on a TorBox key. With no TorBox key `hasUsenetResolver` is false, so this
        // returns nil here with no network (only the at-most-once lazy warm hop), so a usenet row behaves
        // exactly as today (no playable link). NOT a torrent: the minted URL is a plain direct stream (no
        // infoHash carried).
        if stream.url == nil,
           let nzb = TorBoxUsenetCacheGate.preferredNZB(stream.usenetURLs, confirmed: confirmedUsenetURLs,
                                                        marked: torBoxCachedUsenetURLs) {
            var nativeFallbackOwner: UsenetLocalResolver.NativeOwner?
            #if !VORTX_NO_EMBEDDED_SERVER
            let ownsNativeAttempt = !TorBoxUsenetCacheGate.isCached(nzb, confirmed: confirmedUsenetURLs, marked: torBoxCachedUsenetURLs)
            if ownsNativeAttempt {
                guard await warmNativeUsenet(owner: nativeOwner) else { return nil }
            } else {
                await warmIfNeeded()
            }
            #else
            await warmIfNeeded()
            #endif
            guard !Task.isCancelled, let usenetCapture = currentAuthorityCapture() else { return nil }
            #if !VORTX_NO_EMBEDDED_SERVER
            guard !ownsNativeAttempt || nativeOwner.credential == usenetCapture else { return nil }
            #endif
            let usenetRevision = latestCredentialRevision
            // Retry continues a cloud job already chosen for this source. Repeating failed native
            // probes would delay an already-completed cloud download and restart the route sequence.
            let resolverAtCapture = torboxUsenet
            let hasCloudJob = await resolverAtCapture?.hasJob(nzbURL: nzb, knownHash: stream.usenetKnownHash) == true
            // With TorBox excluded (the own-provider retry after a marked row) there is no cloud job to continue.
            let resumingCloudJob = hasCloudJob && !excludingUsenetRoutes.contains(.torBoxCloud)
            guard !Task.isCancelled, isCurrent(usenetCapture, revision: usenetRevision) else { return nil }
            // With their own providers configured, a play never starts a new TorBox download; an existing
            // or already-finished TorBox job for this NZB is still used. TorBox-only users are unchanged.
            var allowCloudCreate = !UsenetStreamValidation.hasPlainLogin(stream.servers)
            if resumingCloudJob { nativeFallbackOwner = nativeOwner }
            // BUILT-IN NNTP (full targets only): when the user configured their OWN usenet providers, resolve
            // the nzb on device through the embedded server's dormant NNTP engine (no debrid). Preferred over
            // TorBox EXCEPT when TorBox already has this source confirmed-cached (an instant direct link that
            // should win the auto-pick race), so a dual-configured user still plays a cached TorBox usenet
            // source instantly. Fail-soft: any failure falls through to the TorBox usenet path below, so a
            // user with only TorBox is byte-for-byte unaffected and a user with neither still gets the honest
            // "no resolver" nil. Compiled out on Lite (no embedded server), which stays TorBox-only.
            #if !VORTX_NO_EMBEDDED_SERVER
            let torBoxHasItCached = TorBoxUsenetCacheGate.isCached(nzb, confirmed: confirmedUsenetURLs, marked: torBoxCachedUsenetURLs)
            // A new attempt never reports an earlier attempt's failure.
            lastLocalUsenetFailure[nzb] = nil
            usenetCloudCreateWithheld.remove(nzb)
            var localFailureReason: String?
            // ONE synchronous owner-scoped snapshot of EVERY enabled server (priority order), taken before
            // any await: the resolver routes through all of them and never reads the account/Keychain again
            // inside the network awaits below.
            let providerSnapshot = UsenetProviderStore.loadEnabledServers(ownerCapture: usenetCapture)
            let usenetSavedServers = providerSnapshot ?? []
            let loginBlocked = providerSnapshot == nil || usenetSavedServers.contains { !$0.canConnect }
                || UsenetStreamValidation.hasPlainLogin(stream.servers)
            // A cache hint permits a lookup. Only a real existing job can be reused after a login is blocked.
            allowCloudCreate = !loginBlocked && (torBoxHasItCached || usenetSavedServers.isEmpty)
            if loginBlocked {
                lastLocalUsenetFailure[nzb] = providerSnapshot == nil ? "provider_store_unavailable" : "secure_login_required"
            }
            if !torBoxHasItCached, !resumingCloudJob, (!stream.usenetServers.isEmpty || !usenetSavedServers.isEmpty) {
                nativeFallbackOwner = nativeOwner
                do {
                    let nativeOwnerIsCurrent = nativeOwner.isCurrent
                    // The resident title's episode list gives the absolute number for the anime retry.
                    let absoluteEpisode = await MainActor.run {
                        selectionEpisode.flatMap { requested in
                            UsenetNodeClient.Selection.absoluteEpisode(season: requested.season, episode: requested.episode,
                                                                       in: UsenetNodeClient.Selection.residentEpisodeNumbers())
                        }
                    }
                    let local = try await runProvider(capture: usenetCapture, revision: usenetRevision) {
                        try await UsenetLocalResolver.resolveRouted(
                            nzbURLs: stream.usenetURLs, servers: stream.usenetServers,
                            savedServers: usenetSavedServers,
                            waitForNode: waitForLocalUsenetNode, excluding: excludingUsenetRoutes,
                            selection: .init(fileIdx: stream.fileIdx, fileMustInclude: stream.fileMustInclude,
                                             episode: selectionEpisode.map { .init(season: $0.season, episode: $0.episode) },
                                             absoluteEpisode: absoluteEpisode),
                            onAttempt: { route, outcome, elapsed in
                                DebridProbe.log("usenet-local", "route=\(route.rawValue) outcome=\(outcome) elapsed=\(elapsed)ms")
                            },
                            ownerIsCurrent: nativeOwnerIsCurrent
                        )
                    }
                    guard await nativeOwnerIsCurrent(), isCurrent(usenetCapture, revision: usenetRevision) else {
                        local?.nativeLease?.close()
                        return nil
                    }
                    if let local {
                        DebridProbe.log("resolve", "usenet nzb=\(DebridProbe.h8(nzb)) BUILT-IN NNTP -> local stream ready")
                    // A loopback stream: no infoHash / torrentId to carry (no reresolve fast path), and the
                    // service tag is inert here (the url alone drives playback), matching the usenet ref shape.
                    return DebridPlaybackRef(url: local.url, service: .torBox, infoHash: "",
                                             torrentId: nil, fileId: nil, fileIdx: stream.fileIdx,
                                             usenetRoute: local.route, nativeUsenetLease: local.nativeLease)
                    }
                } catch is CancellationError {
                    DebridProbe.log("usenet-local", "cancelled")
                    return nil
                } catch {
                    let reason: String
                    if case UsenetLocalResolver.ResolveError.attemptsFailed(let last) = error { reason = last }
                    else { reason = DebridProbe.usenetFailure(error) }
                    // An incomplete set cannot prove absence everywhere. Preserve unrelated errors such
                    // as an indexer refusal so the viewer can act on the actual failure.
                    let failure = UsenetLocalFailure(reason: reason)
                    if !loginBlocked || (failure != .missingOnEveryProvider && failure != .other) {
                        lastLocalUsenetFailure[nzb] = reason
                    }
                    localFailureReason = reason
                    DebridProbe.log("usenet-local", "unavailable reason=\(reason)")
                    if let nativeFallbackOwner, !(await nativeFallbackOwner.isCurrent()) { return nil }
                    guard !Task.isCancelled, isCurrent(usenetCapture, revision: usenetRevision),
                          (error as? DebridError) != .sessionChanged else { return nil }
                }
                DebridProbe.log("resolve", "usenet nzb=\(DebridProbe.h8(nzb)) BUILT-IN NNTP unavailable -> trying TorBox usenet path")
            }
            #endif
            guard !Task.isCancelled, isCurrent(usenetCapture, revision: usenetRevision),
                  !excludingUsenetRoutes.contains(.torBoxCloud) else { return nil }
            let hasCloudUsenet = await hasUsenetResolver
            guard !Task.isCancelled, isCurrent(usenetCapture, revision: usenetRevision),
                  !excludingUsenetRoutes.contains(.torBoxCloud), hasCloudUsenet else { return nil }
            // CACHE-GATE (instant first-play): a nonnil negative cache snapshot still blocks a cold create
            // with ZERO network. Once this exact resolver already owns the source's acknowledged cloud job,
            // the snapshot cannot invalidate that job; allow the caller to poll its same ID after Retry.
            // nil set = pre-gate behaviour.
            if !TorBoxUsenetCacheGate.permitsResolve(nzbURL: nzb,
                                                     confirmedUsenetURLs: confirmedUsenetURLs,
                                                     hasAcknowledgedJob: resumingCloudJob) {
                DebridProbe.log("resolve", "usenet nzb=\(DebridProbe.h8(nzb)) gate=NOT-CONFIRMED (confirmedSet=\(confirmedUsenetURLs?.count ?? 0)) -> nil ZERO-NETWORK, embedded path")
                return nil
            }
            let gateReason = resumingCloudJob ? "RESUME-OWNED-JOB"
                : (confirmedUsenetURLs == nil ? "OPEN(no set)" : "CONFIRMED-CACHED")
            DebridProbe.log("resolve", "usenet nzb=\(DebridProbe.h8(nzb)) gate=\(gateReason) -> running blocking usenet resolve")
            let mustInclude = stream.fileMustInclude
            let fileIdx = stream.fileIdx
            let knownHash = stream.usenetKnownHash
            #if !VORTX_NO_EMBEDDED_SERVER
            // Own providers failed in a way TorBox can fix (timeout, incomplete or damaged NZB, unsupported
            // archive): an explicit tap may start ONE TorBox download for this NZB, never for an indexer refusal.
            // Only a create TorBox acknowledges uses it up; the claim is handed back below otherwise.
            var claimedFallbackCreate = false
            if !allowCloudCreate, !loginBlocked, permitsUsenetFallbackCreate, !resumingCloudJob,
               let localFailureReason, UsenetLocalFailure.cloudCanRecover(localFailureReason),
               await resolverAtCapture?.claimFallbackCreate(nzbURL: nzb, knownHash: stream.usenetKnownHash) == true {
                allowCloudCreate = true
                claimedFallbackCreate = true
                DebridProbe.log("usenet-cloud", "one download allowed after local reason=\(localFailureReason)")
            }
            guard !Task.isCancelled, isCurrent(usenetCapture, revision: usenetRevision) else {
                if claimedFallbackCreate {
                    await resolverAtCapture?.releaseFallbackCreate(nzbURL: nzb, knownHash: stream.usenetKnownHash)
                }
                return nil
            }
            if !allowCloudCreate, !resumingCloudJob { usenetCloudCreateWithheld.insert(nzb) }
            #endif
            let allowCreate = allowCloudCreate
            let fallbackOwner = nativeFallbackOwner
            // A waiting viewer gets the wait's own limit (TorBox's job keeps the authority on progress), plus room
            // to mint the link once it is ready. Everyone else keeps the caller's bounded deadline.
            let cloudDeadline = usenetWait.map { Swift.max(usenetResolveTimeout, $0.limit + .seconds(30)) } ?? usenetResolveTimeout
            let started = Date()
            let result = await withTaskGroup(of: DebridPlaybackRef?.self) { group in
                group.addTask {
                    do {
                        let url = try await DebridCoordinator.shared.resolveUsenet(
                            nzbUrl: nzb, knownHash: knownHash, fileMustInclude: mustInclude,
                            fileIdx: fileIdx, episode: selectionEpisode, allowCreate: allowCreate,
                            expectedCapture: usenetCapture, expectedRevision: usenetRevision,
                            inheritedNativeOwner: fallbackOwner, wait: usenetWait
                        )
                    // Usenet is a plain direct link: no infoHash / torrentId to carry (no reresolve fast
                    // path), so the ref's torrent fields are nil. The `url` alone lets the player open it.
                        return DebridPlaybackRef(url: url, service: .torBox, infoHash: "",
                                                 torrentId: nil, fileId: nil, fileIdx: fileIdx,
                                                 usenetRoute: .torBoxCloud)
                    } catch {
                        DebridProbe.log("usenet-cloud", "resolve failed reason=\(DebridProbe.usenetFailure(error)) elapsed=\(DebridProbe.since(started))ms")
                        return nil
                    }
                }
                group.addTask {
                    do { try await Task.sleep(for: cloudDeadline) } catch { return nil }
                    DebridProbe.log("usenet-cloud", "resolve deadline elapsed=\(DebridProbe.since(started))ms")
                    return nil   // timeout sentinel
                }
                let first = await group.next() ?? nil
                group.cancelAll()
                return first
            }
            #if !VORTX_NO_EMBEDDED_SERVER
            // The cloud leg has ended. A claim no acknowledged create used (refused, failed, or never sent) goes back.
            if claimedFallbackCreate {
                await resolverAtCapture?.releaseFallbackCreate(nzbURL: nzb, knownHash: stream.usenetKnownHash)
            }
            #endif
            guard !Task.isCancelled, isCurrent(usenetCapture, revision: usenetRevision) else { return nil }
            if let fallbackOwner, !(await fallbackOwner.isCurrent()) { return nil }
            return result
        }
        // Raw torrent only: a stream WITH a `url` is already a direct/debrid link; one with neither url nor
        // infoHash (YouTube / external) isn't ours to resolve. Branch out before any provider work.
        guard stream.url == nil, let hash = stream.infoHash?.lowercased(), !hash.isEmpty else { return nil }
        // No-key fast path: no network, zero behaviour change (only the at-most-once lazy warm hop). This is
        // the byte-identical guarantee.
        guard await hasAnyResolver else {
            DebridProbe.log("resolve", "infoHash=\(DebridProbe.h8(hash)) NO-KEY (no resolver configured) -> nil, embedded path")
            return nil
        }
        // CACHE-GATE (instant first-play, restores pre-511c973 snap): when the caller passed a confirmed-cached
        // set, only a pick whose infoHash is account-confirmed cached runs the blocking resolve (~1 round trip
        // to the instant direct link). A NOT-confirmed pick returns nil here with ZERO network, no createtorrent,
        // no pollByHash, no timeout burn, so the caller falls straight through to the pre-regression embedded
        // path (the row's own playableURL + prepareTorrent) and plays in a snap. nil set (the default) keeps the
        // pre-gate behaviour for `resolveFirstPlayable`'s already-cached-filtered legs and any unconditional caller.
        // [src-probe] CACHE-GATE decision: on CW resume this is the crux. A `gate=NOT-CONFIRMED` return means the
        // pick's infoHash was NOT in the account-confirmed cached set, so this returns nil with ZERO network and
        // the caller falls to the embedded/torrent path; if the confirmed set had not populated yet (cache-check
        // in flight), a genuinely-cached source is treated as uncached and skipped.
        if let confirmed = confirmedCachedHashes, !confirmed.contains(hash) {
            DebridProbe.log("resolve", "infoHash=\(DebridProbe.h8(hash)) gate=NOT-CONFIRMED (confirmedSet=\(confirmed.count) hashes) -> nil ZERO-NETWORK, caller uses embedded path")
            return nil
        }
        DebridProbe.log("resolve", "infoHash=\(DebridProbe.h8(hash)) gate=\(confirmedCachedHashes == nil ? "OPEN(no set)" : "CONFIRMED-CACHED") -> running blocking resolve (\(DebridProbe.ms(DebridCoordinator.resolveTimeout))ms budget)")

        // Build the magnet from the infohash plus the add-on trackers. fileIdx remains source provenance only;
        // provider arrays are selected by episode/name semantics and never by that torrent-wide position.
        let trackers = (stream.sources ?? []).filter { $0.hasPrefix("tracker:") }.map { String($0.dropFirst("tracker:".count)) }
        let magnet = DebridResolve.magnet(forHash: hash, name: stream.behaviorHints?.filename, trackers: trackers)
        let fileIdx = stream.fileIdx   // hoist the value so the @Sendable task captures an Int?, not CoreStream

        // Bounded resolve: race the provider resolve against a timeout sleep; whichever finishes first wins and
        // the loser is cancelled. Any throw / timeout collapses to `nil` → the caller falls soft.
        let srcProbeStart = Date()
        let result = await withTaskGroup(of: DebridPlaybackRef?.self) { group in
            group.addTask {
                guard let (r, service) = try? await DebridCoordinator.shared.resolveWithIds(
                    infoHash: hash, magnet: magnet, fileIdx: fileIdx,
                    episode: selectionEpisode
                ) else { return nil }
                return DebridPlaybackRef(url: r.url, service: service, infoHash: hash,
                                         torrentId: r.torrentId, fileId: r.fileId, fileIdx: fileIdx)
            }
            group.addTask {
                try? await Task.sleep(for: DebridCoordinator.resolveTimeout)
                return nil   // timeout sentinel
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
        // [src-probe] Blocking-resolve outcome. url=nil = the resolve threw (dead/evicted/uncached link) OR the
        // 5s timeout sentinel won the race (a stall). Either way the caller falls soft to the embedded path.
        DebridProbe.log("resolve", "infoHash=\(DebridProbe.h8(hash)) blocking-resolve RESULT -> \(result.map { "\($0.service) url ok" } ?? "nil (throw or 5s timeout)") elapsed=\(DebridProbe.since(srcProbeStart))ms")
        return result
    }

    private func warmNativeUsenet(owner: UsenetLocalResolver.NativeOwner) async -> Bool {
        guard !Task.isCancelled, await owner.isCurrent() else { return false }
        await warmIfNeeded()
        guard !Task.isCancelled else { return false }
        return await owner.isCurrent()
    }

    /// PARALLEL cached-source race for the AUTO-PICK play path: resolve up to the top `max` CACHED
    /// candidates CONCURRENTLY and return the FIRST that produces a real link, cancelling the losers. This
    /// is what makes "Watch Now" reach a genuinely-cached source fast instead of the user tapping dead rows
    /// one by one: some candidates are truly cached (resolve in ~1 round trip) while others fail fast (the RD
    /// not-cached fast-fail, a missing file, an expired link), so a small group settles in ~2-4s on the
    /// winner rather than serially timing out the false-cached ones.
    ///
    /// Ordering IS the caller's ranking: `candidates` must arrive already StreamRanking-ordered (continuity /
    /// binge / pin preserved), and the first `max` that are resolvable-cached are raced. A candidate is
    /// resolvable-cached when it is a raw torrent whose lowercased infoHash is in `cachedHashes`, OR a usenet
    /// stream whose nzb link is in `cachedUsenetURLs`, i.e. the same account-confirmed sets the source list
    /// badges. A stream already carrying a direct `url` is skipped (nothing to resolve; the caller plays it
    /// directly). Anything not confirmed cached is left out so we never kick off an uncached add-then-download.
    ///
    /// Each leg reuses `resolvedPlaybackRef` verbatim, so every per-leg guarantee holds: the existing
    /// `DebridCoordinator.resolveTimeout` bound, the RealDebrid active-download fast-fail, the season-pack
    /// file pick, and the fail-soft nil. The whole group is therefore bounded by that same
    /// `resolveTimeout` per leg, and settles as soon as ONE leg wins.
    ///
    /// FAIL-SOFT: returns `nil` when nothing is confirmed-cached to race (e.g. no key, or no cached row) or
    /// when every raced leg fails, the caller then falls back to today's single-resolve / local-engine path,
    /// so behaviour with no debrid key is byte-identical (this returns `nil` before any `await`).
    ///
    /// - Parameters:
    ///   - candidates: streams in the caller's rank order (continuity/binge/pin already applied).
    ///   - episode: the SxEy target for a series season-pack pick. `nil` for movies.
    ///   - cachedHashes: lowercased infoHashes the user's debrid account confirmed cached (`DebridCacheAwareness`).
    ///   - cachedUsenetURLs: nzb links the user's TorBox usenet account confirmed cached (`DebridCacheAwareness`).
    ///   - max: concurrency cap (<= 4 enforced) so we never hammer the provider; the losers are cancelled.
    /// Returns the winning `ref` (URL + provider + reresolve ids, for the play-record) PAIRED with the source
    /// `stream` it resolved from, so the caller can wire the engine / headers / quality signature off the
    /// exact winning row (`DebridPlaybackRef` itself is a persisted value type and deliberately carries no
    /// `CoreStream`).
    /// - Parameter labeledBest: the exact stream the "Watch Now" label was composed from (`StreamRanking.best`),
    ///   so the race can keep its promise. When supplied AND the labeled best is itself confirmed-cached (so it
    ///   is guaranteed to resolve), the race REFUSES any winner of a lower resolution than the label: a faster
    ///   lower-quality leg can no longer silently override the promised quality (the device-verified "button
    ///   says 4K DV, plays 1080p" divergence). Such a race returns `nil`, so the caller single-resolves the
    ///   labeled best and the played quality matches the button. When the labeled best is NOT confirmed-cached
    ///   (a false add-on ⚡ this account does not hold, which would time out serially), the completion-order race
    ///   is kept as-is so the user still reaches a genuinely-cached source fast. `nil` (the default) preserves
    ///   the pre-cap completion-order behaviour for every non-Watch-Now caller.
    func resolveFirstPlayable(candidates: [CoreStream], episode: DebridEpisode? = nil,
                              cachedHashes: Set<String>, cachedUsenetURLs: Set<String> = [],
                              labeledBest: CoreStream? = nil,
                              max: Int = 4) async -> (ref: DebridPlaybackRef, stream: CoreStream)? {
        // No-key / nothing-to-race guarantee: with no resolver (or no confirmed-cached row) this returns nil
        // before any provider contact (only the at-most-once lazy warm hop), so the caller's fallback runs
        // its unchanged path. Evaluate both awaited flags first: `await` cannot live in `||`'s autoclosure,
        // and both are cheap (idempotent warm), so eager evaluation is fine.
        let hasTorrentResolver = await hasAnyResolver
        let hasUsenet = await hasUsenetResolver
        guard hasTorrentResolver || hasUsenet else { return nil }
        guard !cachedHashes.isEmpty || !cachedUsenetURLs.isEmpty else { return nil }

        // Keep only the confirmed-cached, resolvable candidates, in the caller's rank order. A raw torrent
        // (url == nil) qualifies when its infoHash is in cachedHashes; a usenet stream (url == nil, nzbUrl set)
        // qualifies when its nzb link is in cachedUsenetURLs. Everything else is dropped so we never start an
        // uncached add-then-download in the race.
        let cached = candidates.filter { s in
            guard s.url == nil else { return false }
            if let h = s.infoHash?.lowercased(), !h.isEmpty, cachedHashes.contains(h) { return true }
            if s.usenetURLs.contains(where: cachedUsenetURLs.contains) { return true }
            return false
        }
        guard !cached.isEmpty else { return nil }

        // Bound concurrency to <= 4 (and >= 1) so a group never hammers the provider with more than a handful
        // of parallel resolves; the losers are cancelled the moment one wins.
        let cap = Swift.min(Swift.max(max, 1), 4)
        // GLOBAL RANK-SORT BEFORE THE TOP-4 RACE SLICE (Beta 26 A1). The caller's flattened candidate order is
        // best-first for the label, but the race slice must be the globally best-resolution confirmed-cached
        // candidates so a lower-tier source never displaces a higher-tier confirmed-cached one. Swift's sort is
        // stable, so equal-resolution rows keep the caller's group/order; the label-authoritative gate below still
        // refuses any winner below a confirmed-cached label.
        let raceRanked = cached.sorted {
            StreamRanking.resolutionRank($0) > StreamRanking.resolutionRank($1)
        }
        let racing = Array(raceRanked.prefix(cap))

        // LABEL-AUTHORITATIVE GATE. The Watch-Now label is composed from `labeledBest`; the played source must
        // not be a LOWER resolution than that promise. We can only hold the promise when the labeled best is
        // itself guaranteed to resolve, i.e. it is confirmed-cached (a raw torrent whose hash is in
        // `cachedHashes`, a usenet nzb in `cachedUsenetURLs`, or a url-bearing direct/debrid row). In that case
        // we REFUSE any race winner whose resolution is below the label and let the caller single-resolve the
        // labeled best instead. When the labeled best is NOT confirmed-cached (a false add-on ⚡ that would time
        // out serially), we keep the completion-order race exactly as before so the user still reaches a real
        // cached source fast. With no `labeledBest` the gate is inert (accept anything).
        let bestRank = labeledBest.map(StreamRanking.resolutionRank)
        let bestConfirmedCached: Bool = {
            guard let best = labeledBest else { return false }
            if best.url != nil { return true }   // direct / debrid link resolves without an add-then-download
            if let h = best.infoHash?.lowercased(), !h.isEmpty, cachedHashes.contains(h) { return true }
            if best.usenetURLs.contains(where: cachedUsenetURLs.contains) { return true }
            return false
        }()
        // A winner is acceptable unless the label is a confirmed-cached HIGHER resolution than it (which we can
        // and must deliver instead). Equal-or-higher-resolution winners always pass, so a same-tier faster leg
        // (e.g. two 4K sources) still wins the race.
        func acceptable(_ s: CoreStream) -> Bool {
            guard bestConfirmedCached, let br = bestRank else { return true }
            return StreamRanking.resolutionRank(s) >= br
        }

        // INSTANT-URL SHORT-CIRCUIT (Beta 26 A1). When the labeled best is already a resolvable direct/debrid
        // link (url != nil) it needs no add-then-download, so racing a batch of raw torrents only adds latency
        // before presenting exactly what the button promised. `acceptable` accepts a candidate at its own tier,
        // so the label itself always qualifies; single-resolve it and return before the race starts.
        if let best = labeledBest, best.url != nil, acceptable(best) {
            guard let ref = await resolvedPlaybackRef(for: best, episode: episode,
                                                      confirmedCachedHashes: cachedHashes,
                                                      confirmedUsenetURLs: cachedUsenetURLs) else { return nil }
            return (ref, best)
        }

        // A single confirmed-cached candidate is just the existing single resolve (no group overhead). Still
        // honour the gate: a lone winner below a confirmed-cached label is refused so the caller resolves the
        // labeled best instead.
        if racing.count == 1 {
            guard acceptable(racing[0]) else { return nil }
            // Re-assert the confirmed-cached gate at resolve time: a candidate evicted between the cache check
            // and this call returns nil with ZERO network instead of starting an add-then-download.
            guard let ref = await resolvedPlaybackRef(for: racing[0], episode: episode,
                                                      confirmedCachedHashes: cachedHashes,
                                                      confirmedUsenetURLs: cachedUsenetURLs) else { return nil }
            return (ref, racing[0])
        }

        return await withTaskGroup(of: (ref: DebridPlaybackRef, stream: CoreStream)?.self) { group in
            for stream in racing {
                group.addTask {
                    // Each leg carries its own `DebridCoordinator.resolveTimeout` bound + RD fast-fail (it is a full resolvedPlaybackRef).
                    // Pass the confirmed-cached sets so a candidate evicted between the cache check and this
                    // leg returns nil with ZERO network rather than kicking off an add-then-download.
                    guard let ref = await DebridCoordinator.shared.resolvedPlaybackRef(for: stream, episode: episode,
                                                                                       confirmedCachedHashes: cachedHashes,
                                                                                       confirmedUsenetURLs: cachedUsenetURLs)
                    else { return nil }
                    return (ref, stream)
                }
            }
            // First leg to produce a real ref that PASSES the label-authoritative gate wins. A leg that
            // fails/fast-fails returns nil, and a leg that resolves but is a lower resolution than a
            // confirmed-cached label is skipped (not accepted as a silent lower-quality substitute); we keep
            // draining until an acceptable ref appears or every leg has reported. Then cancel the remaining
            // (in-flight) legs. When every resolved leg is below a confirmed-cached label the winner stays nil
            // and the caller single-resolves the labeled best, so the played quality matches the button.
            var winner: (ref: DebridPlaybackRef, stream: CoreStream)?
            for await result in group {
                if let result, acceptable(result.stream) { winner = result; break }
            }
            group.cancelAll()
            return winner
        }
    }
}

// MARK: - Detail-view cache awareness

/// Publishes the set of raw-torrent infoHashes a detail page's title has CACHED in the user's debrid
/// account, so the source list can badge + rank them up (`StreamRanking(debridCachedHashes:)`). It is a
/// per-view `@StateObject`: a detail view holds one, calls `refresh(from:)` once the title's stream
/// groups have loaded, and reads `cachedHashes` for the badge + ranking. With NO debrid key configured
/// `DebridCoordinator.cacheCheck` returns a successful empty result, so `cachedHashes` stays empty and nothing
/// changes; a provider failure is not treated as that successful empty result.
///
/// Awareness only: this never resolves a direct link or touches the play path. It de-dups by the set of
/// hashes it last queried, so a re-render with the same torrents does not re-hit the provider.
@MainActor
final class DebridCacheAwareness: ObservableObject {
    /// Lowercased infoHashes confirmed cached. Empty until a check completes (and always, with no key).
    @Published private(set) var cachedHashes: Set<String> = []
    /// Lowercased infoHash -> the Singularity provider tag (rd/tb/pm/ad) of the debrid service that confirmed
    /// it cached, so the HOARD path can contribute the FACT "provider X has hash H cached". Parallel to
    /// `cachedHashes`; empty with no key. A media fact derived from the user's OWN cache-check, never a user id.
    @Published private(set) var cachedProviderByHash: [String: String] = [:]
    /// nzb links whose TorBox usenet download is confirmed cached, so a usenet row can show the ⚡. Keyed
    /// by the raw `nzbUrl` string (not its md5) so the row check is a plain set lookup. Empty until a
    /// usenet check completes and always with no TorBox key. Parallel to `cachedHashes` for torrents.
    @Published private(set) var cachedUsenetURLs: Set<String> = []

    /// The hash set most recently queried, so an identical set (same title, same torrents) is a no-op.
    private var lastQueried: Set<String> = []
    private var lastQueriedCapture: CredentialScopeRegistry.Capture?
    private var lastUsenetQueried: Set<String> = []
    private var lastUsenetQueriedCapture: CredentialScopeRegistry.Capture?
    /// Monotonic request fences: cancellation is advisory, so an older provider result must also prove that
    /// it belongs to the newest torrent/usenet refresh before it may publish cache state.
    private var cacheGeneration: UInt64 = 0
    private var usenetGeneration: UInt64 = 0
    private var task: Task<Void, Never>?
    private var usenetTask: Task<Void, Never>?

    /// Read-only facts from each last successful check, valid only in the credential epoch that
    /// produced them. Reading this never refreshes a provider or promises present availability.
    var confirmedCacheSnapshot: (capture: CredentialScopeRegistry.Capture, hashes: Set<String>, usenetURLs: Set<String>) {
        let capture = CredentialScopeRegistry.shared.capture()
        guard CredentialScopeRegistry.shared.isCurrent(capture) else { return (capture, [], []) }
        return (capture, lastQueriedCapture == capture ? cachedHashes : [],
                lastUsenetQueriedCapture == capture ? cachedUsenetURLs : [])
    }

    /// Collect the RAW-torrent infoHashes in `groups` (a raw torrent is `url == nil`, `infoHash != nil`)
    /// and, if that set changed since the last query, ask the coordinator which are cached. Cheap and
    /// debounced: identical input returns immediately, and an empty input or no-key path clears nothing
    /// it didn't set. Safe to call on every `groups` change / `.task`. Also fires a parallel usenet check.
    func refresh(from groups: [CoreStreamSourceGroup]) {
        let capture = CredentialScopeRegistry.shared.capture()
        cacheGeneration &+= 1
        let generation = cacheGeneration
        task?.cancel()
        if let lastQueriedCapture, lastQueriedCapture != capture {
            lastQueried.removeAll()
            self.lastQueriedCapture = nil
            cachedHashes.removeAll()
            cachedProviderByHash.removeAll()
        }
        refreshUsenet(from: groups, capture: capture)
        var hashes: Set<String> = []
        for group in groups {
            for stream in group.streams where stream.url == nil {
                if let h = stream.infoHash?.lowercased(), !h.isEmpty { hashes.insert(h) }
            }
        }
        guard !hashes.isEmpty else { return }          // nothing to check; leave any prior result intact
        guard hashes != lastQueried || lastQueriedCapture != capture else { return } // same owner + torrents: no re-hit
        task = Task { [weak self] in
            let outcome = await DebridCoordinator.shared.cacheCheck(hashes: Array(hashes))
            guard !Task.isCancelled, let self,
                  self.cacheGeneration == generation,
                  CredentialScopeRegistry.shared.isCurrent(capture) else { return }
            guard case let .success(result) = outcome else { return }
            // Commit the queried set ONLY after a real result, so a failed/cancelled check leaves
            // lastQueried untouched and the next refresh re-hits the provider instead of being deduped away.
            self.lastQueried = hashes
            self.lastQueriedCapture = capture
            // result keys are already lowercased infoHashes (see TorBoxResolver.checkCache).
            self.cachedHashes = Set(result.keys)
            // Keep the provider that confirmed each hash cached (the deterministic first-by-priority provider
            // cacheCheck chose), so HOARD can tag the pooled torrent fact with it.
            self.cachedProviderByHash = result.mapValues { $0.service.poolProviderTag }
        }
    }

    /// The usenet twin of the torrent cache check: collect the usenet nzb links in `groups`, key each by
    /// its NZB md5, and ask TorBox which are cached, mapping the cached md5s back to their nzb urls. The
    /// key is the stream's authoritative `usenethash:` marker when its emitter carried one (TorBox search
    /// results do); md5-of-the-link is the fallback for plain add-on usenet streams. No-op (leaves state
    /// intact) with no usenet stream present or no TorBox key. Debounced by the nzb-url set.
    private func refreshUsenet(from groups: [CoreStreamSourceGroup], capture: CredentialScopeRegistry.Capture) {
        usenetGeneration &+= 1
        let generation = usenetGeneration
        usenetTask?.cancel()
        if let lastUsenetQueriedCapture, lastUsenetQueriedCapture != capture {
            lastUsenetQueried.removeAll()
            self.lastUsenetQueriedCapture = nil
            cachedUsenetURLs.removeAll()
        }
        var byMD5: [String: String] = [:]   // md5 -> nzbUrl, so a cached md5 maps back to the row's raw link
        for group in groups {
            for stream in group.streams where stream.isUsenet {
                if let knownHash = stream.usenetKnownHash, let first = stream.usenetURLs.first {
                    byMD5[knownHash] = first
                }
                for nzb in stream.usenetURLs {
                    byMD5[TorBoxUsenetResolver.identifier(forNzbURL: nzb)] = nzb
                }
            }
        }
        guard !byMD5.isEmpty else { return }
        let urls = Set(byMD5.values)
        guard urls != lastUsenetQueried || lastUsenetQueriedCapture != capture else { return }
        usenetTask = Task { [weak self] in
            let outcome = await DebridCoordinator.shared.usenetCacheCheck(nzbMD5s: Array(byMD5.keys))
            guard !Task.isCancelled, let self,
                  self.usenetGeneration == generation,
                  CredentialScopeRegistry.shared.isCurrent(capture) else { return }
            guard case let .success(cachedMD5s) = outcome else { return }
            self.lastUsenetQueried = urls
            self.lastUsenetQueriedCapture = capture
            self.cachedUsenetURLs = Set(cachedMD5s.compactMap { byMD5[$0] })
        }
    }
}

// MARK: - Browsable cloud library (list + resolve, per provider)
//
// Each provider lists what is ALREADY in the user's account and resolves a chosen item to a direct URL,
// reusing that provider's existing private HTTP + decode helpers (same-file extensions can touch them).
// A short throwaway `DebridFile` reuses `DebridResolve.pickFile` (largest-video heuristic) so the same
// file-pick logic that powers streaming also picks the playable file inside a browsed torrent.

extension TorBoxResolver {
    /// A `/torrents/mylist` row, richer than the resolve-path `Item` (adds name / size / created_at).
    private struct LibraryRow: Decodable {
        let id: Int
        let name: String?
        let size: Int64?
        let createdAt: String?
        let downloadFinished: Bool?
        let downloadPresent: Bool?
        let downloadState: String?
        let files: [Cached.File]?
        enum CodingKeys: String, CodingKey {
            case id, name, size, files
            case createdAt = "created_at"
            case downloadFinished = "download_finished", downloadPresent = "download_present"
            case downloadState = "download_state"
        }
        var ready: Bool {
            (downloadFinished == true && downloadPresent == true)
                || downloadState == "cached" || downloadState == "completed"
        }
    }

    func listCloudLibrary() async throws -> [DebridLibraryItem] {
        guard let url = URL(string: "\(Self.base)/mylist?bypass_cache=true") else { return [] }
        let env: Envelope<[LibraryRow]> = try await get(url)
        return (env.data ?? []).compactMap { row -> DebridLibraryItem? in
            guard row.ready else { return nil }
            let files = (row.files ?? []).map(file(from:))
            // Pick the file that would stream (largest video; no episode target for a bare library browse).
            guard let pick = DebridResolve.pickFile(files, episode: nil) else { return nil }
            let name = (row.name?.isEmpty == false) ? row.name! : pick.shortName
            return DebridLibraryItem(
                id: "\(service.rawValue):\(row.id)",
                service: service,
                name: name.isEmpty ? "Untitled" : name,
                size: row.size ?? files.reduce(Int64(0)) { $0 + $1.size },
                added: DebridDate.parse(iso: row.createdAt),
                providerId: String(row.id),
                fileId: pick.id,
                restrictedLink: nil,
                directLink: nil)
        }
    }

    func resolveLibraryItem(_ item: DebridLibraryItem) async throws -> URL {
        guard let tid = Int(item.providerId) else { throw DebridError.providerError("bad torrent id") }
        if let fid = item.fileId {
            return try await requestDL(torrentId: tid, fileId: fid)
        }
        // No stored file id (defensive): fetch the item and pick the largest video before minting the link.
        guard let row = try await fetchItem(id: tid) else { throw DebridError.notCached }
        let files = (row.files ?? []).map(file(from:))
        guard let pick = DebridResolve.pickFile(files, episode: nil) else { throw DebridError.noMatchingFile }
        return try await requestDL(torrentId: tid, fileId: pick.id)
    }
}

extension RealDebridResolver {
    /// A `/torrents` list row (the account's torrent cloud). `status == "downloaded"` == finished + playable.
    private struct TorrentRow: Decodable {
        let id: String
        let filename: String?
        let bytes: Int64?
        let status: String?
        let added: String?
    }

    func listCloudLibrary() async throws -> [DebridLibraryItem] {
        let rows: [TorrentRow] = try await get("\(Self.base)/torrents?limit=200")
        return rows.compactMap { r -> DebridLibraryItem? in
            guard (r.status ?? "") == "downloaded" else { return nil }
            return DebridLibraryItem(
                id: "\(service.rawValue):\(r.id)",
                service: service,
                name: (r.filename?.isEmpty == false) ? r.filename! : "Untitled",
                size: r.bytes ?? 0,
                added: DebridDate.parse(iso: r.added),
                providerId: r.id,
                fileId: nil,
                restrictedLink: nil,
                directLink: nil)
        }
    }

    func resolveLibraryItem(_ item: DebridLibraryItem) async throws -> URL {
        // `/torrents/info/{id}`: `links` align 1:1 with the SELECTED files, in file order, so pick the
        // largest video among the selected files and unrestrict its aligned link.
        let info: Info = try await get("\(Self.base)/torrents/info/\(item.providerId)")
        guard let links = info.links, !links.isEmpty else { throw DebridError.notReady }
        let selected = (info.files ?? []).filter { $0.selected == 1 }
        let dfiles = selected.enumerated().map { idx, f -> DebridFile in
            DebridFile(id: idx, name: f.path, shortName: (f.path as NSString).lastPathComponent, size: f.bytes, mimetype: nil)
        }
        guard let pick = DebridResolve.pickFile(dfiles, episode: nil), links.indices.contains(pick.id) else {
            throw DebridError.noMatchingFile
        }
        let un: Unrestrict = try await form("\(Self.base)/unrestrict/link", ["link": links[pick.id]])
        return try await DebridPublicURLPolicy.playbackURL(from: un.download, failure: DebridError.providerError("no download url"))
    }
}

extension AllDebridResolver {
    /// The list form of `/magnet/status`: `magnets` is an ARRAY (the id-specific call returns one object).
    private struct StatusListEnv: Decodable {
        let status: String
        let data: D?
        struct D: Decodable {
            let magnets: [Magnet]?
            struct Magnet: Decodable {
                let id: Int?
                let filename: String?
                let size: Int64?
                let statusCode: Int?
                let uploadDate: Int?
                let links: [L]?
                struct L: Decodable { let link: String; let filename: String?; let size: Int64? }
            }
        }
    }

    func listCloudLibrary() async throws -> [DebridLibraryItem] {
        let env: StatusListEnv = try await get(authed("/magnet/status", []))
        guard env.status == "success" else { return [] }
        return (env.data?.magnets ?? []).compactMap { m -> DebridLibraryItem? in
            guard m.statusCode == 4 else { return nil }   // 4 = Ready
            let links = m.links ?? []
            let dfiles = links.enumerated().map { idx, l -> DebridFile in
                let n = l.filename ?? ""
                return DebridFile(id: idx, name: n, shortName: (n as NSString).lastPathComponent, size: l.size ?? 0, mimetype: nil)
            }
            guard let pick = DebridResolve.pickFile(dfiles, episode: nil), links.indices.contains(pick.id) else { return nil }
            let name = (m.filename?.isEmpty == false) ? m.filename!
                : (pick.shortName.isEmpty ? "Untitled" : pick.shortName)
            return DebridLibraryItem(
                id: "\(service.rawValue):\(m.id ?? 0)",
                service: service,
                name: name,
                size: m.size ?? links.reduce(Int64(0)) { $0 + ($1.size ?? 0) },
                added: m.uploadDate.map { Date(timeIntervalSince1970: TimeInterval($0)) },
                providerId: String(m.id ?? 0),
                fileId: nil,
                restrictedLink: links[pick.id].link,
                directLink: nil)
        }
    }

    func resolveLibraryItem(_ item: DebridLibraryItem) async throws -> URL {
        guard let restricted = item.restrictedLink else { throw DebridError.noMatchingFile }
        let un: Env<UnlockData> = try await get(authed("/link/unlock", [URLQueryItem(name: "link", value: restricted)]))
        guard let s = un.data?.link else { throw DebridError.providerError("unlock") }
        return try await DebridPublicURLPolicy.playbackURL(from: s, failure: DebridError.providerError("unlock"))
    }
}

extension PremiumizeResolver {
    /// `/folder/list` (root): the cloud files, each already carrying a direct `stream_link` / `link`.
    private struct FolderList: Decodable {
        let status: String
        let content: [Entry]?
        struct Entry: Decodable {
            let id: String?
            let name: String?
            let type: String?
            let size: Int64?
            let createdAt: Int?
            let link: String?
            let streamLink: String?
            enum CodingKeys: String, CodingKey {
                case id, name, type, size, link
                case createdAt = "created_at"
                case streamLink = "stream_link"
            }
        }
    }

    func listCloudLibrary() async throws -> [DebridLibraryItem] {
        let list: FolderList = try await getFolderList("/folder/list")
        guard list.status == "success" else { return [] }
        return (list.content ?? []).compactMap { e -> DebridLibraryItem? in
            guard (e.type ?? "") == "file" else { return nil }   // skip subfolders (root browse only)
            guard let direct = e.streamLink ?? e.link, !direct.isEmpty else { return nil }
            let name = (e.name?.isEmpty == false) ? e.name! : "Untitled"
            // Video files only: reuse DebridFile.isVideo (extension / mimetype heuristic).
            let looksVideo = DebridFile(id: 0, name: name, shortName: (name as NSString).lastPathComponent,
                                        size: 0, mimetype: nil).isVideo
            guard looksVideo || e.streamLink != nil else { return nil }
            return DebridLibraryItem(
                id: "\(service.rawValue):\(e.id ?? direct)",
                service: service,
                name: name,
                size: e.size ?? 0,
                added: e.createdAt.map { Date(timeIntervalSince1970: TimeInterval($0)) },
                providerId: e.id ?? "",
                fileId: nil,
                restrictedLink: nil,
                directLink: direct)
        }
    }

    func resolveLibraryItem(_ item: DebridLibraryItem) async throws -> URL {
        guard let s = item.directLink else { throw DebridError.providerError("no link") }
        return try await DebridPublicURLPolicy.playbackURL(from: s, failure: DebridError.providerError("no link"))
    }

    /// GET with the apikey query (folder/list is a GET), reusing the shared decode contract.
    private func getFolderList<T: Decodable>(_ path: String) async throws -> T {
        var c = URLComponents(string: Self.base + path)
        c?.queryItems = [URLQueryItem(name: "apikey", value: apiKey)]
        return try await DebridHTTP.decode(session, URLRequest(url: c?.url ?? URL(string: Self.base)!))
    }
}

// MARK: - Coordinator: cloud library aggregate

extension DebridCoordinator {
    /// Every configured provider's cloud library, keyed by service, queried CONCURRENTLY (the resolvers are
    /// actors). FAIL-SOFT: with no key the map is empty; a provider that errors or is empty simply does not
    /// appear (its `try?` collapses to no entry), so the browse UI hides that section rather than erroring.
    func cloudLibrary() async -> [DebridService: [DebridLibraryItem]] {
        await warmIfNeeded()
        guard let capture = currentAuthorityCapture(), !resolvers.isEmpty else { return [:] }
        let revision = latestCredentialRevision
        let result = await withTaskGroup(of: (DebridService, [DebridLibraryItem]).self) { group in
            for (service, resolver) in resolvers {
                group.addTask {
                    let items = (try? await self.runProvider(
                        capture: capture,
                        revision: revision
                    ) {
                        try await resolver.listCloudLibrary()
                    }) ?? []
                    return (service, items)
                }
            }
            var out: [DebridService: [DebridLibraryItem]] = [:]
            for await (service, items) in group where !items.isEmpty { out[service] = items }
            return out
        }
        return isCurrent(capture, revision: revision) ? result : [:]
    }

    /// Resolve a chosen library item to a direct, streamable URL through its own provider's resolver.
    /// Throws `.noKey` when that provider is no longer configured; other `DebridError`s when the file is gone.
    func resolveLibraryItem(_ item: DebridLibraryItem) async throws -> URL {
        await warmIfNeeded()
        guard let capture = currentAuthorityCapture() else { throw DebridError.sessionChanged }
        let revision = latestCredentialRevision
        guard let resolver = resolvers[item.service] else { throw DebridError.noKey }
        let result = try await runProvider(capture: capture, revision: revision) {
            try await resolver.resolveLibraryItem(item)
        }
        guard isCurrent(capture, revision: revision) else { throw DebridError.sessionChanged }
        return result
    }
}
