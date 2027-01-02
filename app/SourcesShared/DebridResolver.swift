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

    /// Count every row, including non-video files. A repeated provider basename is already
    /// included in the path. A distinct alias consumes its own share of the inventory.
    struct InventoryBudget {
        static let maximumRows = 16_384
        private var remaining = 8 * 1024 * 1024

        mutating func admit(_ name: String?, _ shortName: String?) -> Bool {
            let path = name ?? "", alias = shortName ?? ""
            let count = path.utf8.count, extra = alias.utf8.count
            guard count <= 4096, extra <= 4096 else { return false }
            remaining -= count
            if extra > 0, !alias.utf8.elementsEqual(path.utf8) {
                let leaf = path.utf8.lastIndex { $0 == 47 || $0 == 92 }.map { path.utf8.index(after: $0) } ?? path.startIndex
                if !alias.utf8.elementsEqual(path.utf8[leaf...]) { remaining -= extra }
            }
            return remaining >= 0
        }
    }

    static func withinBudget(_ files: [DebridFile]) -> Bool {
        var budget = InventoryBudget()
        return files.count <= InventoryBudget.maximumRows && files.allSatisfy { budget.admit($0.name, $0.shortName) }
    }

    /// Parse the independent add-on hint once for the entire provider inventory. A shared
    /// leading year, resolution or other title prefix is not absolute episode evidence.
    struct EpisodeHint {
        let filename: String?
        let absolute: Int?

        init?(_ raw: String?) {
            guard (raw?.utf8.count ?? 0) <= 4096 else { return nil }
            filename = raw?.trimmingCharacters(in: .whitespacesAndNewlines)
            absolute = filename.flatMap { path in
                let leaf = (path.removingPercentEncoding ?? path).split { $0 == "/" || $0 == "\\" }.last
                return leaf.flatMap { Self.absoluteNumber(String($0)) }
            }
        }

        static func absoluteNumber(_ leaf: String) -> Int? {
            // The number must finish the label on both sides of the match. Only a revision,
            // bracketed release tags and the actual video extension can follow it.
            let pattern = #"(?i)(?:^|\s\p{Pd}\s+)[0-9]{1,4}(?=(?:v[0-9]{1,2})?(?:[ ._]*\[[^\[\]\r\n]+\])*(?:\.(?:mkv|mp4|avi|mov|ts|m2ts|webm|wmv|flv|m4v))?$)"#
            guard let range = leaf.range(of: pattern, options: .regularExpression),
                  let number = Int(leaf[range].filter(\.isNumber)), number > 0 else { return nil }
            // Common picture sizes and release years need explicit episode evidence.
            switch number {
            case 144, 240, 360, 480, 540, 576, 720, 768, 1080, 1280, 1440, 1900...2099, 2160, 2560, 3840, 4320:
                return nil
            default: return number
            }
        }
    }

    private static let firstSeason = try? NSRegularExpression(
        pattern: #"(?i)(?<![a-z0-9])(?:s(?:easons?)?[ ._-]*([0-9]{1,4})|([0-9]{1,4})(?:st|nd|rd|th)(?:[ ._-]+season|(?=[ ._-]*(?:to[ ._-]+)?[0-9]{1,4}(?:st|nd|rd|th)[ ._-]+season)))(?![a-z0-9])"#)
    private static let nextSeason = try? NSRegularExpression(
        pattern: #"(?i)[ ._]*(?:(\p{Pd}+|[−~→>]|to|thr(?:ough|u)|till|bis|al|[aà])|(?:,[ ._]*)?(?:and|[+&])|[,;])[ ._]*(?:s(?:easons?)?[ ._-]*|(?![0-9]{1,4}[ ._-]*ep(?:isode)?s?(?![a-z0-9])))([0-9]{1,4})(?:st|nd|rd|th)?(?![a-z0-9]|\.[0-9](?:[ ._]|$))"#)
    private static let listedSeason = try? NSRegularExpression(
        pattern: #"(?i)[ ._]+([0-9]{1,2})(?![a-z0-9]|\.[0-9](?:[ ._]|$)|[ ._-]*ep(?:isode)?s?(?![a-z0-9]))"#)

    // A sequence such as "Seasons.1.2.3.4.5" is longer than a speaker
    // layout. For shorter runs avoid treating "5.1" or "7.1.4" as seasons.
    private static let dottedSeasons = try? NSRegularExpression(
        pattern: #"^\.(?:[0-9]{1,2}\.){3,}[0-9]{1,2}(?![a-z0-9])"#, options: .caseInsensitive)

    /// A directory can rule a season out, but can never identify an episode.
    /// Read explicit lists and ranges first. If a different season is named
    /// beyond a qualifier or unfamiliar separator, defer to the member.
    static func permitsSeason(_ season: Int, in directory: String) -> Bool {
        let text = directory as NSString
        var remaining = NSRange(location: 0, length: text.length)
        func seasonNumber(_ match: NSTextCheckingResult) -> Int? {
            let field = match.range(at: 1).location == NSNotFound ? 2 : 1
            return Int(text.substring(with: match.range(at: field)))
        }
        guard let first = firstSeason?.firstMatch(in: directory, range: remaining),
              var previous = seasonNumber(first) else { return true }
        if previous == season { return true }
        var start = NSMaxRange(first.range)
        while start < text.length {
            remaining = NSRange(location: start, length: text.length - start)
            let explicit = nextSeason?.firstMatch(in: directory, options: .anchored, range: remaining)
            guard let next = explicit ?? listedSeason?.firstMatch(in: directory, options: .anchored, range: remaining),
                  let number = Int(text.substring(with: next.range(at: explicit == nil ? 1 : 2))),
                  !(1900...2099).contains(number) else {
                // For example, "S01 (2008) - S05 (2013)" or "S01_S05".
                if let list = dottedSeasons?.firstMatch(in: directory, options: .anchored, range: remaining),
                   text.substring(with: list.range).split(separator: ".").contains(where: { Int($0) == season }) {
                    return true
                }
                while let other = firstSeason?.firstMatch(in: directory, range: remaining) {
                    if seasonNumber(other) != previous { return true }
                    start = NSMaxRange(other.range)
                    remaining = NSRange(location: start, length: text.length - start)
                }
                return false
            }
            if season == number || (explicit != nil && next.range(at: 1).location != NSNotFound && previous < season && season < number) {
                return true
            }
            previous = number
            start = NSMaxRange(next.range)
        }
        return false
    }

    private static let followingNumber = try? NSRegularExpression(
        pattern: #"(?i)^(?:[ ._]+(0[0-9]{1,2})|[ ._]*\(\s*ep?[ ._-]*([0-9]{1,4})\s*\)|[ ._]*(?:[,~][ ._]*|\(\s*)ep?[ ._-]*[0-9]{1,4})(?![a-z0-9])"#)

    /// A numbered file can repeat its episode, give a running number, or
    /// start the title with a calendar date or clock. Don't treat adjacent
    /// episodes or explicit range punctuation as any of those.
    static func hasSecondEpisode(_ suffix: String, after episode: Int) -> Bool {
        let text = suffix as NSString
        guard let label = followingNumber?.firstMatch(in: suffix, range: NSRange(location: 0, length: text.length))
        else { return false }
        if label.range(at: 2).location != NSNotFound, let absolute = Int(text.substring(with: label.range(at: 2))) {
            return absolute != episode && absolute <= episode + 1
        }
        guard label.range(at: 1).location != NSNotFound else { return true }
        let token = text.substring(with: label.range(at: 1))
        guard let value = Int(token), value != episode else { return false }
        if token.count == 3 && value > episode + 1 { return false }
        return suffix.range(of: #"(?i)^[ ._]+(?:0[1-9][. -](?:0[1-9]|[12][0-9]|3[01])[. -](?:19|20)[0-9]{2}|0[0-9][.:][0-5][0-9][ ._]*[ap]\.?m)(?![a-z0-9])"#,
                            options: .regularExpression) == nil
    }

    // A season range describes the containing pack, never a playable member.
    // Use the same separators as episodeExpression, including "S01 EP02".
    static let packExpression = try? NSRegularExpression(
        pattern: #"(?i)(?<![a-z0-9])s([0-9]{1,4})[ ._-]?(?:\(?ep?|ep?[ \t]*\()([0-9]{1,4})(?:(?:[ \t]*\p{Pd}[ \t]*|[ \t]+to[ \t]+)(?:s([0-9]{1,4})[ ._-]?)?ep?|\p{Pd})([0-9]{1,4})(?![a-z0-9])(?:[ \t]*\+[ \t]*ep?([0-9]{1,4})\p{Pd}ep?([0-9]{1,4})(?![a-z0-9]))?"#)

    static func packCovers(_ text: String, season: Int, episode: Int, displayOnly: Bool = false) -> Bool {
        guard let match = packExpression?.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              let span = Range(match.range, in: text) else { return false }
        func number(_ index: Int) -> Int? {
            Range(match.range(at: index), in: text).flatMap { Int(text[$0]) }
        }
        guard number(1) == season, (number(3) ?? season) == season,
              let first = number(2), let last = number(4), first < last else { return false }
        // A split season folder can name two runs. An episode in the gap is still absent.
        var covered = (first...last).contains(episode)
        if let start = number(5), let end = number(6) {
            guard !displayOnly, last < start, start < end else { return false }
            covered = covered || (start...end).contains(episode)
        }
        guard covered else { return false }
        // A bare pair like "E02-03" may describe a double episode, not a folder.
        if displayOnly, last == first + 1, let end = Range(match.range(at: 4), in: text),
           text[text.index(before: end.lowerBound)].isPunctuation { return false }
        // Removing the range must not hide another season, episode or range endpoint.
        let rest = text.replacingCharacters(in: span, with: " ")
        return episodeExpression?.firstMatch(in: rest, range: NSRange(rest.startIndex..., in: rest)) == nil
            && rest.range(of: #"(?i)(?<![a-z0-9])(?:s(?:eason)?|e(?:p(?:isode)?)?)[ ._-]*[0-9]{1,4}(?![a-z0-9])"#, options: .regularExpression) == nil
            && text[span.upperBound...].range(of: #"^[ \t]*[\p{Pd}+&/\\][ \t]*[0-9]{1,4}(?![a-zA-Z0-9])"#, options: .regularExpression) == nil
    }

    fileprivate static let episodeExpression = try? NSRegularExpression(
        pattern: #"(?i)(?<![0-9])(?:s([0-9]{1,4})[ ._-]?ep?([0-9]{1,4})|(?!(?:[0-9]{3,5})x[0-9]{3,5}(?![0-9]))([0-9]{1,4})x([0-9]{1,4})|season[ ._-]+([0-9]{1,4})[ ._-]+episode[ ._-]+([0-9]{1,4}))"#
    )
    private static let sample = try? NSRegularExpression(
        pattern: #"(?i)(?:^|[^\p{L}\p{N}]|[0-9][pik]?)sample(?:s|clip)?(?:[0-9]+[pik]?)?(?=$|[^\p{L}\p{N}])"#
    )

    var isSample: Bool {
        guard let pattern = Self.sample else { return true }
        return [name, shortName].contains { raw in
            let path = raw.removingPercentEncoding ?? raw
            guard let leaf = path.split(whereSeparator: { $0 == "/" || $0 == "\\" }).last else { return false }
            let label = String(leaf)
            return pattern.firstMatch(in: label, range: NSRange(label.startIndex..., in: label)) != nil
        }
    }

    /// A second record for the same hash cannot overwrite conflicting evidence.
    /// Keep an empty entry so further duplicates stay unconfirmed for this round.
    static func recordCacheHit(_ files: [DebridFile], hash: String, requested: Set<String>,
                               in hits: inout [String: [DebridFile]]) {
        let key = hash.lowercased()
        guard !key.isEmpty, requested.contains(key) else { return }
        var ids = Set<Int>()
        let valid = hits[key] == nil && withinBudget(files) && files.allSatisfy { $0.id >= 0 && $0.size >= 0 && ids.insert($0.id).inserted }
        hits[key] = valid ? files : []
    }

    var isVideo: Bool {
        let archives = ["rar", "zip", "7z", "tar", "gz", "bz2", "xz", "iso", "nzb"]
        guard ![name, shortName].contains(where: { archives.contains(($0 as NSString).pathExtension.lowercased()) }) else {
            return false
        }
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
    var installedServiceID: UUID?

    init(url: URL, service: DebridService, infoHash: String, torrentId: Int?, fileId: Int?, fileIdx: Int?,
         usenetRoute: DebridUsenetRoute? = nil, nativeUsenetLease: UsenetNodeClient.OperationLease? = nil,
         installedServiceID: UUID? = nil) {
        self.installedServiceID = installedServiceID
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
    /// Stable, provider-scoped row identity. Keep direct links out of UI identifiers.
    let id: String
    let service: DebridService
    let name: String
    /// Total bytes, or 0 when the provider omitted a size.
    let size: Int64
    /// When it was added to the cloud, or nil when the provider omitted / an unparseable timestamp.
    let added: Date?
    /// The provider's own item id (torrent / magnet / file id) in string form, for the resolve leg.
    let providerId: String
    /// In-memory proof of the selection. An account change invalidates even a matching provider ID.
    struct Listing: Sendable, Equatable {
        let owner: CredentialScopeRegistry.Capture
        let revision: UInt64
        let profile: UUID?
        let target: PlaybackMutationTarget

        @MainActor static func capture() -> Self {
            .init(owner: CredentialScopeRegistry.shared.capture(), revision: DebridKeys.shared.revision,
                  profile: ProfileStore.shared.activeID, target: .capture(core: CoreBridge.shared))
        }

        @MainActor var isCurrent: Bool {
            !Task.isCancelled && CredentialScopeRegistry.shared.isCurrent(owner) &&
            DebridKeys.shared.revision == revision && profile == ProfileStore.shared.activeID &&
            target.stillOwnsCurrentContext(core: CoreBridge.shared)
        }
    }
    struct Folder: Identifiable, Sendable, Equatable {
        let id: String
        let name: String
    }

    /// One read-only provider reply. The transfer ids include unfinished jobs.
    struct Batch: Sendable {
        let items: [DebridLibraryItem]
        let rawCount: Int
        var transferIDs: [String] = []
        var more = false
        var folders: [Folder] = []
        var folderID: String?
    }

    enum Step: Sendable, Equatable { case start, next, enter(Folder), parent }

    struct Page: Sendable, Identifiable {
        enum Problem: Sendable { case interrupted, signIn, incomplete }
        let service: DebridService
        let listing: Listing
        var id: String { service.rawValue }
        private(set) var items: [DebridLibraryItem] = []
        private(set) var folders: [Folder] = []
        private(set) var path: [Folder] = []
        private(set) var rawCount = 0
        private(set) var more = false
        private(set) var problem: Problem?
        private(set) var retry: Step?
        private var root: String?
        private var seen = Set<String>()
        private var budget = DebridFile.InventoryBudget()

        init(service: DebridService, listing: Listing) {
            self.service = service
            self.listing = listing
        }

        enum Anchor: Hashable {
            case reload, parent, folder(String), file(String), footer(DebridService)
        }

        /// A provider can repeat the last transfer, or return an empty final batch.
        /// Choose from the confirmed rows, never the server's raw offset.
        func landing(from previous: Self, after step: Step) -> Anchor {
            if retry != nil { return .footer(service) }
            if step == .next {
                if items.count > previous.items.count { return .file(items[previous.items.count].id) }
                if more { return .footer(service) }
                if let last = items.last { return .file(last.id) }
            }
            if step == .parent, let child = previous.path.last,
               folders.contains(where: { $0.id == child.id }) {
                return .folder(child.id)
            }
            if let first = folders.first { return .folder(first.id) }
            if let first = items.first { return .file(first.id) }
            if more { return .footer(service) }
            return path.isEmpty ? .reload : .parent
        }

        /// Validate the requested navigation against the current listing before any network work.
        func destination(_ step: Step) -> [Folder]? {
            switch step {
            case .start: return rawCount == 0 && path.isEmpty ? [] : nil
            case .next: return service == .realDebrid && more ? [] : nil
            case .enter(let folder):
                guard service == .premiumize, folders.contains(folder) else { return nil }
                return path + [folder]
            case .parent: return path.isEmpty ? nil : Array(path.dropLast())
            }
        }

        func failed(_ step: Step, error: Error) -> Self {
            var page = self
            page.problem = (error as? DebridError) == .invalidKey ? .signIn : .interrupted
            if page.problem == .signIn { page.more = false }
            page.retry = page.problem == .signIn ? nil : step
            return page
        }

        /// Append only on a successful continuation. Folder navigation replaces one section.
        func applying(_ batch: Batch, at destination: [Folder], append: Bool) -> Self {
            var page = append ? self : Self(service: service, listing: listing)
            page.path = destination
            page.root = destination.isEmpty ? batch.folderID : root
            page.retry = nil
            page.problem = nil
            let limit = DebridFile.InventoryBudget.maximumRows
            guard batch.rawCount <= limit - page.rawCount,
                  !batch.more || batch.rawCount > 0 else { return incomplete() }
            if service == .realDebrid {
                let count = page.seen.count
                page.seen.formUnion(batch.transferIDs)
                if append && batch.rawCount > 0 && page.seen.count == count { return incomplete() }
            }
            page.rawCount += batch.rawCount
            page.more = batch.more && page.rawCount < limit
            if batch.more && !page.more { page.problem = .incomplete }
            for folder in batch.folders {
                guard folder.id != page.root, destination.count < 32,
                      !destination.contains(where: { $0.id == folder.id }) else {
                    page.problem = .incomplete
                    continue
                }
                guard page.budget.admit(folder.name, folder.id) else { return incomplete() }
                page.folders.append(folder)
            }
            var shown = Set(page.items.map(\.id))
            for var row in batch.items where shown.insert(row.id).inserted {
                guard page.budget.admit(row.name, row.providerId) else { return incomplete() }
                row.listing = listing
                page.items.append(row)
            }
            return page
        }

        private func incomplete() -> Self {
            var page = self
            page.problem = .incomplete
            page.more = false
            page.retry = nil
            return page
        }
    }

    var listing: Listing?
    struct TorrentSelection: Sendable, Equatable {
        let hash: String
        let file: DebridFile
    }
    let torrent: TorrentSelection?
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

    /// A deliberate Play can create a job. Providers with stable identifiers
    /// return them so later renewal can verify and use precisely that job.
    func resolveWithIds(infoHash: String, magnet: String, fileIdx: Int?, episode: DebridEpisode?)
        async throws -> (url: URL, torrentId: Int?, fileId: Int?)

    /// Renew an existing link without submitting a new provider job.
    func reresolveLink(infoHash: String, torrentId: Int?, fileId: Int?, fileIdx: Int?,
                       episode: DebridEpisode?, requiresSemanticSelection: Bool) async throws -> DebridPlaybackRef

    /// List what is ALREADY in this provider's cloud (finished torrents / stored files), each carrying
    /// enough to resolve to a direct URL on demand. Powers the browsable debrid library. Default: none.
    func listCloudLibrary(offset: Int, folder: String?) async throws -> DebridLibraryItem.Batch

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

    /// A resolver without a read-only renewal route must stop here.
    func reresolveLink(infoHash: String, torrentId: Int?, fileId: Int?, fileIdx: Int?,
                       episode: DebridEpisode?, requiresSemanticSelection: Bool) async throws -> DebridPlaybackRef {
        throw DebridError.notCached
    }

    /// Default: a provider that has not implemented cloud browsing surfaces nothing (never throws, so the
    /// coordinator's fail-soft aggregate simply skips it).
    func listCloudLibrary(offset: Int, folder: String?) async throws -> DebridLibraryItem.Batch { .init(items: [], rawCount: 0) }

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

/// A cached row stays bound to the provider that confirmed it. A missing service means the
/// row is stale, not permission to use the first provider or start peer playback.
struct DebridProviderEvidence: Sendable {
    let hash: String
    let service: DebridService?
    let revision: UInt64
    let owner: UsenetLocalResolver.NativeOwner

    @MainActor func admits(_ stream: CoreStream, revision current: UInt64) -> Bool {
        guard let service else { return false }
        return stream.isTorrent && stream.infoHash?.lowercased() == hash && revision == current
            && InstalledDebridAccess.shared.permits(stream.installedServiceID, service)
    }
}

/// Capture once for an ordered list. Only a matching positive hash constrains another episode.
struct DebridProviderSnapshot: Sendable {
    let hashes: Set<String>
    let tags: [String: String]
    let revision: UInt64
    let owner: UsenetLocalResolver.NativeOwner

    func evidence(for stream: CoreStream) -> DebridProviderEvidence? {
        guard stream.isTorrent, let hash = stream.infoHash?.lowercased(), hashes.contains(hash) else { return nil }
        let service = tags[hash].flatMap { tag in DebridService.allCases.first { $0.poolProviderTag == tag } }
        return DebridProviderEvidence(hash: hash, service: service, revision: revision, owner: owner)
    }
}

/// A pending receipt can only veto another write. Transfers must still be read and verified by the
/// signed-in provider. The protected store sees digests and expiry times, never a URL or credential.
enum DebridSubmissionReceipt {
    static func claim(owner: CredentialScopeRegistry.Capture, profile: UUID?,
                      service: DebridService, request: [String?],
                      now: TimeInterval = Date.timeIntervalSinceReferenceDate) -> Bool {
        guard let profile, now.isFinite, !request.isEmpty else { return false }
        // Credential revision restarts at launch. The same profile, provider and exact request
        // retain their short veto across that boundary, even if the credential was replaced.
        let context = [owner.namespace, profile.uuidString, service.rawValue]
        guard let data = try? JSONEncoder().encode(context.map(Optional.some) + request) else { return false }
        let target = Data(SHA256.hash(data: data)).base64EncodedString()
        let slot = "vortx.pending-play.v1." + Data(SHA256.hash(data: Data(owner.namespace.utf8))).base64EncodedString()
        let current = { !Task.isCancelled && CredentialScopeRegistry.shared.isCurrent(owner) }
        guard let read = Keychain.confirmedRead(slot, isCurrentOwner: current) else { return false }
        var receipts: [String: TimeInterval]
        switch read.result {
        case .failure: return false
        case .missing: receipts = [:]
        case .value(let text):
            guard let saved = try? JSONDecoder().decode([String: TimeInterval].self, from: Data(text.utf8)) else { return false }
            receipts = saved.filter { $0.value > now }
        }
        #if canImport(VortxEngine)
        if SourceDecisions.creationEnabled {
            // A grant is installed only for a deliberate play, after the existing-job route.
            guard SourceDecisions.create(current: current(), explicit: DebridResolve.submissionOwner != nil,
                                         pending: receipts[target] != nil, owned: false) else { return false }
        }
        #endif
        guard receipts[target] == nil else { return false }
        receipts[target] = now + 5 * 60
        guard let data = try? JSONEncoder().encode(receipts) else { return false }
        return Keychain.compareAndSetConfirmed(read, with: String(decoding: data, as: UTF8.self),
                                               for: slot, isCurrentOwner: current) == .success
    }
}

enum DebridResolve {
    @TaskLocal static var submissionOwner: (@Sendable () async -> Bool)?
    @TaskLocal static var continuingOwner: (@Sendable () async -> Bool)?

    static func validateContinuation() async throws {
        try Task.checkCancellation()
        guard let continuingOwner, await continuingOwner() else { throw DebridError.sessionChanged }
        try Task.checkCancellation()
    }

    static func validateSubmission() async throws {
        try Task.checkCancellation()
        guard let submissionOwner, await submissionOwner() else { throw DebridError.notReady }
        try Task.checkCancellation()
    }

    protocol InventoryRow: Decodable {
        var inventoryNames: (String?, String?) { get }
    }

    /// Reject a whole inventory rather than turning a partial prefix into a unique match.
    struct Inventory<Row: InventoryRow>: Decodable {
        let rows: [Row]

        init(from decoder: Decoder) throws {
            var list = try decoder.unkeyedContainer()
            let limit = DebridFile.InventoryBudget.maximumRows
            guard (list.count ?? 0) <= limit else { throw DebridError.noMatchingFile }
            var budget = DebridFile.InventoryBudget()
            var decoded: [Row] = []
            while !list.isAtEnd {
                guard decoded.count < limit else { throw DebridError.noMatchingFile }
                let row = try list.decode(Row.self)
                let (path, alias) = row.inventoryNames
                guard budget.admit(path, alias) else { throw DebridError.noMatchingFile }
                decoded.append(row)
            }
            rows = decoded
        }
    }

    /// Allow room for the file metadata and JSON framing in addition to the path budget.
    /// Content-Length can be absent or describe compressed bytes. Bound the delivered bytes too.
    static func decodeProvider<T: Decodable>(_ session: URLSession, _ req: URLRequest,
                                              isolation: isolated (any Actor)? = #isolation) async throws -> T {
        let result: (T, Int?) = try await decodePage(session, req, emptyArrayOn204: false, isolation: isolation)
        return result.0
    }

    static func decodePage<T: Decodable>(_ session: URLSession, _ req: URLRequest, emptyArrayOn204: Bool,
                                         isolation: isolated (any Actor)? = #isolation) async throws -> (T, Int?) {
        try await InstalledServiceRequest.check()
        let (bytes, response) = try await ServiceHealthHistory.shared.debridResponse(host: req.url?.host) {
            try await session.bytes(for: req, delegate: nil)
        }
        let code = (response as? HTTPURLResponse)?.statusCode ?? 0
        let limit = 16 * 1024 * 1024
        var data = Data()
        do {
            if code == 401 || code == 403 { throw DebridError.invalidKey }
            guard (200...299).contains(code) else { throw DebridError.providerError("HTTP \(code)") }
            guard response.expectedContentLength <= limit else { throw DebridError.noMatchingFile }
            for try await byte in bytes {
                guard data.count < limit else { throw DebridError.noMatchingFile }
                if data.count.isMultiple(of: 4096) { try Task.checkCancellation() }
                data.append(byte)
            }
            try Task.checkCancellation()
        } catch {
            bytes.task.cancel()
            throw error
        }
        if code == 204 && data.isEmpty && emptyArrayOn204 { data = Data("[]".utf8) }
        let total = (response as? HTTPURLResponse)?.value(forHTTPHeaderField: "X-Total-Count").flatMap(Int.init)
        do { return (try JSONDecoder().decode(T.self, from: data), total) }
        catch let error as DebridError { throw error }
        catch { throw DebridError.providerError("decode: \(error.localizedDescription)") }
    }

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
    /// Provider arrays can contain subtitles, samples and several movies. Never turn a conflicting
    /// episode or an ambiguous movie pack into a winner by size or a source-array index.
    static func verifiedFile(_ files: [DebridFile], episode: DebridEpisode?, fileID: Int? = nil,
                             deliberatePlay: Bool = false) -> DebridFile? {
        guard let hint = DebridFile.EpisodeHint(episode?.sourceFilename), DebridFile.withinBudget(files) else { return nil }
        let videos = files.filter { $0.isVideo && $0.size > 0 && $0.id >= 0 }
        let selected: DebridFile?
        if let fileID {
            // The saved provider ID identifies a particular cut. A second valid cut of the same
            // episode is not grounds to reject or switch it. Conflicting provenance still vetoes.
            guard let pinned = videos.first(where: { $0.id == fileID }) else { return nil }
            if let source = hint.filename, !source.isEmpty {
                let expected = fileComponents(source.lowercased())
                let actual = fileComponents((pinned.name.isEmpty ? pinned.shortName : pinned.name).lowercased())
                guard !expected.isEmpty, expected.last == actual.last,
                      expected.count == 1 || actual.count == 1 || expected == actual else { return nil }
            }
            selected = pinned
        } else if episode == nil && videos.count > 1 {
            // A clearly labelled sample or extra is not a second edition. An unlabelled smaller
            // video remains ambiguous, and link renewal needs exact IDs for multi-file movies.
            guard deliberatePlay else { return nil }
            let features = videos.filter { file in
                !file.isSample && ![file.name, file.shortName].contains { name in
                    name.range(of: #"(?i)(?:^|[\\/._ -])extras?(?=$|[\\/._ -])"#,
                               options: .regularExpression) != nil
                }
            }
            guard features.count == 1, let feature = features.first,
                  videos.allSatisfy({ $0.id == feature.id || $0.size < feature.size }) else { return nil }
            selected = feature
        } else {
            selected = pickFile(videos, episode: episode, preparedHint: hint)
        }
        guard let selected, !selected.isSample, files.filter({ $0.id == selected.id }).count == 1,
              episodeMatches(selected, episode: episode, preparedHint: hint) else { return nil }
        return selected
    }

    private static func fileComponents(_ name: String) -> [String] {
        (name.removingPercentEncoding ?? name).replacingOccurrences(of: "\\", with: "/")
            .split(separator: "/").map(String.init).filter { $0 != "." }
    }

    static func episodeMatches(_ file: DebridFile, episode: DebridEpisode?, directRow: Bool = false,
                               preparedHint: DebridFile.EpisodeHint? = nil) -> Bool {
        guard let episode else { return true }
        guard let hint = preparedHint ?? DebridFile.EpisodeHint(episode.sourceFilename) else { return false }
        guard let expected = EpisodePlaybackIdentity.provenEpisodeNumbers(
            season: episode.season, episode: episode.episode
        ) else { return false }
        let continuation = #"(?i)^(?:[\s._+&\p{Pd}]*(?:e(?:p(?:isode)?)?|x)[\s._\p{Pd}]*[0-9]{1,4}|[\s._]*[\p{Pd}+&][\s._]*[0-9]{1,4}|[\s._\p{Pd}]*(?:and|to)[\s._\p{Pd}]+(?:e)?[0-9]{1,4})(?:v[0-9]{1,2})?(?:[^a-z0-9]|$)"#
        guard let expression = DebridFile.episodeExpression else { return false }
        func matchesRecognizableEpisode(in name: String) -> Bool? {
            let text = name as NSString
            let matches = expression.matches(in: name, range: NSRange(location: 0, length: text.length))
            guard !matches.isEmpty else { return nil }
            // A heading, filename and summary may repeat the same episode. Check
            // each label and its own suffix, including ranges before the last label.
            var end = text.length
            for match in matches.reversed() {
                let start = NSMaxRange(match.range)
                guard start < end || end == text.length else { return false }
                var suffix = text.substring(with: NSRange(location: start, length: end - start))
                end = match.range.location
                // Strip only a bounded revision and a separated encoder token. Keep
                // inspecting the rest of the suffix for ranges and second episodes.
                if let tag = suffix.range(of: #"(?i)^v[0-9]{1,2}(?![a-z0-9])"#, options: .regularExpression) {
                    suffix.removeSubrange(tag)
                }
                if let tag = suffix.range(of: #"(?i)^[ ._]+x26[45](?![a-z0-9])"#, options: .regularExpression) {
                    suffix.removeSubrange(tag)
                }
                // Many series name an episode after its own number, as in S02E04.Episode.4. Any other number stays a claim.
                if let title = suffix.range(of: #"(?i)^[ ._\p{Pd}]+ep(?:isode)?[ ._]*0*\#(expected.episode)(?:[ ._]+x26[45])?(?=[ex][0-9]|[^a-z0-9]|$)"#,
                                            options: .regularExpression) {
                    suffix.removeSubrange(title)
                }
                if let first = suffix.utf8.first,
                   (48...57).contains(first) || (65...90).contains(first) || (97...122).contains(first) {
                    return false
                }
                if file.isVideo && DebridFile.hasSecondEpisode(suffix, after: expected.episode) { return false }
                if suffix.range(of: continuation, options: .regularExpression) != nil {
                    // An add-on can name both the catalogue episode and an independently supplied
                    // absolute episode. Do not infer an absolute number from an ambiguous range.
                    // On direct rows the same add-on supplies both fields. An adjacent end
                    // point can be the end of a range even when the filename repeats it.
                    guard let absolute = hint.absolute,
                          !directRow || absolute - 1 > expected.episode,
                          let dual = suffix.range(of: #"^\s+\p{Pd}\s+0*\#(absolute)(?=[ ._\[]|$)"#,
                                                  options: .regularExpression),
                          suffix[dual.upperBound...].range(of: continuation, options: .regularExpression) == nil else { return false }
                }
                let group = [1, 3, 5].first { match.range(at: $0).location != NSNotFound }!
                guard Int(text.substring(with: match.range(at: group))) == expected.season,
                      Int(text.substring(with: match.range(at: group + 1))) == expected.episode else { return false }
            }
            return true
        }

        // In a displayed label "S01E02/03" is a second episode. Check it
        // before path parsing could hide the bare number as a new component.
        if directRow {
            for label in [file.name, file.shortName] where label.contains("/") || label.contains("%") || label.contains("\\") {
                let decoded = label.removingPercentEncoding ?? label
                if decoded.range(of: #"(?i)(?<![a-z0-9])(?:s(?:eason)?[ ._-]*[0-9]{1,4}[ ._-]*e(?:p(?:isode)?)?[ ._-]*|[0-9]{1,4}x)[0-9]{1,4}(?:v[0-9]{1,2})?[ \t]*[/\\][ \t]*[0-9]{1,4}(?:v[0-9]{1,2})?(?![a-z0-9]|(?:[.,][0-9]+)?[ \t]*[kmgt]i?b\b)"#, options: .regularExpression) != nil {
                    return false
                }
            }
        }
        let paths = [file.name, file.shortName].map(fileComponents)
        var recognizedBasename = false
        for path in paths {
            guard let basename = path.last else { continue }
            if let matches = matchesRecognizableEpisode(in: basename) {
                guard matches else { return false }
                recognizedBasename = true
            }
            if let absolute = hint.absolute, let actual = DebridFile.EpisodeHint.absoluteNumber(basename) {
                guard absolute == actual else { return false }
                recognizedBasename = true
            }
        }
        // Check each directory independently. A season pack may enclose a proven member, but a
        // single conflicting parent or an out-of-range pack cannot confirm the same file.
        for directory in Set(paths.flatMap({ $0.dropLast() })) {
            guard DebridFile.permitsSeason(expected.season, in: directory) else { return false }
            let pack = DebridFile.packExpression?.firstMatch(in: directory, range: NSRange(directory.startIndex..., in: directory))
            guard pack != nil || matchesRecognizableEpisode(in: directory) == false else { continue }
            guard recognizedBasename, DebridFile.packCovers(directory, season: expected.season, episode: expected.episode)
            else { return false }
        }
        // A direct stream is already tied to the episode. Its optional label is a veto only.
        // For a provider inventory, neither a directory nor a sole file is positive proof.
        return directRow || recognizedBasename
    }

    static func pickFile(_ files: [DebridFile], episode: DebridEpisode?,
                         preparedHint: DebridFile.EpisodeHint? = nil) -> DebridFile? {
        guard let hint = preparedHint ?? DebridFile.EpisodeHint(episode?.sourceFilename),
              DebridFile.withinBudget(files) else { return nil }
        let candidates = files.enumerated().compactMap { offset, file -> EpisodePlaybackIdentity.FileCandidate? in
            guard file.isVideo, !file.isSample, episodeMatches(file, episode: episode, preparedHint: hint) else { return nil }
            return EpisodePlaybackIdentity.FileCandidate(
                offset: offset,
                name: file.name.isEmpty ? file.shortName : file.name,
                size: file.size,
                isVideo: true
            )
        }
        // Every remaining edition proved the episode. Only an exact file hint may break a tie.
        if episode != nil, candidates.count > 1, hint.filename?.isEmpty != false { return nil }
        guard let offset = EpisodePlaybackIdentity.pickFileOffset(
            candidates, season: nil, episode: nil,
            sourceFilename: hint.filename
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
        let files: DebridResolve.Inventory<File>?
        struct File: DebridResolve.InventoryRow {
            var inventoryNames: (String?, String?) { (name, shortName) }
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
        let files: DebridResolve.Inventory<Cached.File>?
        enum CodingKeys: String, CodingKey {
            case id, hash, files
            case downloadFinished = "download_finished", downloadPresent = "download_present"
            case downloadState = "download_state"
        }
        var ready: Bool {
            guard downloadFinished == true, downloadPresent == true else { return false }
            guard let state = downloadState?.lowercased() else { return true }
            return ["cached", "completed", "finished", "seeding", "uploading", "downloaded"].contains(state)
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
            guard env.success, let rows = env.data else { throw DebridError.providerError("Invalid cache response") }
            let requested = Set(chunk.map { $0.lowercased() })
            for row in rows {
                DebridFile.recordCacheHit((row.files?.rows ?? []).map(file(from:)), hash: row.hash, requested: requested, in: &out)
            }
        }
        return out
    }

    func resolve(infoHash: String, magnet: String, fileIdx: Int?, episode: DebridEpisode?) async throws -> URL {
        try await resolveWithIds(infoHash: infoHash, magnet: magnet, fileIdx: fileIdx, episode: episode).url
    }

    /// Check this account before creating. Ambiguous or incomplete evidence is
    /// never permission to submit another copy of the same transfer.
    func resolveWithIds(infoHash: String, magnet: String, fileIdx: Int?, episode: DebridEpisode?)
        async throws -> (url: URL, torrentId: Int?, fileId: Int?) {
        let hash = infoHash.lowercased()
        guard !hash.isEmpty else { throw DebridError.noMatchingFile }
        if let existing = try await ownedItem(hash: hash) {
            return try await playback(item: existing, hash: hash, fileID: nil, episode: episode, deliberatePlay: true)
        }
        try await DebridResolve.validateSubmission()
        let created: Envelope<Created> = try await postMultipart("\(Self.base)/createtorrent", fields: ["magnet": magnet])
        guard created.success else { throw DebridError.notReady }
        let item = try await waitForTransfer(hash: hash, id: created.data?.torrentId)
        return try await playback(item: item, hash: hash, fileID: nil, episode: episode, deliberatePlay: true)
    }

    func reresolveLink(infoHash: String, torrentId: Int?, fileId: Int?, fileIdx: Int?,
                       episode: DebridEpisode?, requiresSemanticSelection: Bool) async throws -> DebridPlaybackRef {
        let hash = infoHash.lowercased()
        guard !hash.isEmpty, fileId == nil || torrentId != nil else { throw DebridError.noMatchingFile }
        let item: Item?
        if let torrentId {
            item = try await fetchItem(id: torrentId)
        } else {
            item = try await ownedItem(hash: hash)
        }
        guard let item else { throw DebridError.notCached }
        guard (torrentId != nil && fileId != nil) || EpisodePlaybackIdentity.providerArrayFallbackAllowed(
            requiresSemanticSelection: requiresSemanticSelection,
            season: episode?.season, episode: episode?.episode,
            sourceFilename: episode?.sourceFilename
        ) else { throw DebridError.noMatchingFile }
        let verified = try await playback(item: item, hash: hash, fileID: fileId, episode: episode)
        return DebridPlaybackRef(url: verified.url, service: service, infoHash: hash,
                                 torrentId: verified.torrentId, fileId: verified.fileId, fileIdx: fileIdx)
    }

    private func playback(item: Item, hash: String, fileID: Int?, episode: DebridEpisode?,
                          deliberatePlay: Bool = false, listedFile: DebridFile? = nil)
        async throws -> (url: URL, torrentId: Int?, fileId: Int?) {
        guard item.id > 0, item.hash?.lowercased() == hash, item.ready else { throw DebridError.notReady }
        let files = (item.files?.rows ?? []).map(file(from:))
        guard let pick = DebridResolve.verifiedFile(files, episode: episode, fileID: fileID, deliberatePlay: deliberatePlay) else {
            throw DebridError.noMatchingFile
        }
        if let listedFile, pick.name != listedFile.name || pick.size != listedFile.size {
            throw DebridError.noMatchingFile
        }
        try Task.checkCancellation()
        if DebridResolve.continuingOwner != nil { try await DebridResolve.validateContinuation() }
        let url = try await requestDL(torrentId: item.id, fileId: pick.id)
        return (url, item.id, pick.id)
    }

    private func requestDL(torrentId: Int, fileId: Int) async throws -> URL {
        // Auth rides the Authorization: Bearer header set by `get`; do NOT also put the key in the query string
        // (it would leak into URL logs/caches). token= is intentionally omitted.
        guard let url = URL(string: "\(Self.base)/requestdl?torrent_id=\(torrentId)&file_id=\(fileId)&redirect=false") else {
            throw DebridError.providerError("bad requestdl url")
        }
        let link: Envelope<String> = try await get(url)
        guard link.success, let s = link.data else { throw DebridError.notCached }
        return try await DebridPublicURLPolicy.playbackURL(from: s, failure: DebridError.notCached)
    }

    /// Fetch one torrent by numeric id.
    private func fetchItem(id: Int) async throws -> Item? {
        guard let url = URL(string: "\(Self.base)/mylist?id=\(id)&bypass_cache=true") else { return nil }
        let env: Envelope<Item> = try await get(url)
        guard env.success, env.data?.id == id else { throw DebridError.notCached }
        return env.data
    }

    private func ownedItem(hash: String) async throws -> Item? {
        guard let url = URL(string: "\(Self.base)/mylist?bypass_cache=true") else { throw DebridError.notReady }
        let env: Envelope<[Item]> = try await get(url)
        guard env.success, let rows = env.data else { throw DebridError.notReady }
        let matches = rows.filter { $0.hash?.lowercased() == hash }
        guard !matches.isEmpty || rows.allSatisfy({ $0.hash?.isEmpty == false }) else { throw DebridError.notReady }
        guard matches.count <= 1 else { throw DebridError.noMatchingFile }
        return matches.first
    }

    /// A queued response may have no transfer ID. Only the actual library
    /// record for this hash can promote it. Never use a queue ID for a link.
    private func waitForTransfer(hash: String, id: Int?) async throws -> Item {
        for attempt in 0..<10 {
            try Task.checkCancellation()
            if attempt > 0 { try await Task.sleep(for: .seconds(3)) }
            let item: Item?
            if let id {
                item = try await fetchItem(id: id)
            } else {
                item = try await ownedItem(hash: hash)
            }
            guard let item else { continue }
            guard item.hash?.lowercased() == hash else { throw DebridError.noMatchingFile }
            if item.ready { return item }
            if attempt > 0 { throw DebridError.notReady }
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
        try await DebridResolve.decodeProvider(session, req)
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
    struct Job: Sendable {
        var id: Int?
        var waiting: Bool
        var ready: Bool
        var authoritativeHash: String?
    }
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
        let files: DebridResolve.Inventory<File>?
        struct File: DebridResolve.InventoryRow {
            var inventoryNames: (String?, String?) { (name, shortName) }
            let id: Int; let name: String?; let size: Int64?; let mimetype: String?
            let shortName: String?
            enum CodingKeys: String, CodingKey { case id, name, size, mimetype; case shortName = "short_name" }
        }
    }
    private typealias Created = TorBoxUsenetWire.Created
    private struct Item: Decodable {
        let id: Int; let hash: String?; let downloadFinished: Bool?; let downloadPresent: Bool?; let downloadState: String?
        let files: DebridResolve.Inventory<Cached.File>?
        /// From 0 to 1, and seconds left. Read leniently: an odd value never fails the job read.
        let progress: TorBoxUsenetWire.LenientNumber?
        let eta: TorBoxUsenetWire.LenientNumber?
        enum CodingKeys: String, CodingKey {
            case id, hash, files, progress, eta
            case downloadFinished = "download_finished", downloadPresent = "download_present"
            case downloadState = "download_state"
        }
        var ready: Bool {
            guard downloadFinished == true, downloadPresent == true else { return false }
            guard let state = downloadState?.lowercased() else { return true }
            return ["cached", "completed", "finished", "downloaded"].contains(state)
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
            guard env.success, let rows = env.data else { throw DebridError.providerError("Invalid cache response") }
            let requested = Set(chunk.map { $0.lowercased() })
            for row in rows {
                DebridFile.recordCacheHit((row.files?.rows ?? []).map(file(from:)), hash: row.hash, requested: requested, in: &out)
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
            let stillWanted: @Sendable () async -> Bool = {
                guard wait?.token.isStopped != true, await ownerIsCurrent() else { return false }
                return wait?.token.isStopped != true
            }
            return try await resolveJob(nzbURL: nzbUrl, key: key, selector: selector,
                                        fileIdx: fileIdx, episode: episode, allowCreate: allowCreate,
                                        authoritativeHash: knownHash?.isEmpty == false ? key : nil,
                                        ownerIsCurrent: stillWanted, wait: wait)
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
                            episode: DebridEpisode?, allowCreate: Bool, authoritativeHash: String?,
                            ownerIsCurrent: @escaping @Sendable () async -> Bool,
                            wait: TorBoxUsenetWait?) async throws -> URL {
        let started = Date()
        // 1. Adopt an existing job before creating one. Concurrent callers serialize only this step;
        // each caller keeps its own cancellation and file selector while polling the shared provider ID.
        let existing = try await ensureJob(nzbURL: nzbURL, key: key, allowCreate: allowCreate, authoritativeHash: authoritativeHash,
                                           ownerIsCurrent: ownerIsCurrent)
        // 2. Poll the SAME ID, including on Retry after the first playback budget elapsed. A waiting viewer
        // follows it with progress up to the wait's limit; everyone else gets the short bounded check.
        let id: Int
        let files: [DebridFile]
        if let existing, existing.ready, !(existing.files?.rows ?? []).isEmpty {
            id = existing.id
            files = (existing.files?.rows ?? []).map(file(from:))
            wait?.onUpdate(.progress(TorBoxUsenetProgress.observe(state: existing.downloadState, progress: nil,
                                                                  eta: nil, ready: true)))
        } else if let wait {
            (id, files) = try await waitForJob(key: key, wait: wait, ownerIsCurrent: ownerIsCurrent)
        } else {
            (id, files) = try await pollJob(key: key, ownerIsCurrent: ownerIsCurrent)
        }

        // 3. Pick the file, applying fileMustInclude first, then the shared semantic episode/movie heuristic.
        guard id > 0, let pick = pickUsenetFile(files, selector: selector, fileIdx: fileIdx, episode: episode),
              pick.isVideo, pick.id >= 0, pick.size > 0, files.filter({ $0.id == pick.id }).count == 1,
              selector != nil || DebridResolve.episodeMatches(pick, episode: episode) else {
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

    private func ensureJob(nzbURL: String, key: String, allowCreate: Bool, authoritativeHash: String?,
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
            let ready = item.ready && !(item.files?.rows ?? []).isEmpty
            if TorBoxUsenetProgress.isTerminalFailure(item.downloadState) {
                throw DebridError.providerError(Self.jobFailed)
            }
            jobs.setJob(key, Job(id: item.id, waiting: !ready, ready: ready, authoritativeHash: authoritativeHash))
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
        try await DebridResolve.validateSubmission()
        try await validateOwner(ownerIsCurrent)
        let created: Envelope<Created> = try await send(request)
        guard created.success else { throw DebridError.providerError(Self.createRefused) }
        jobs.setJob(key, Job(id: created.data?.usenetId, waiting: true, ready: false, authoritativeHash: authoritativeHash))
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
            guard let hint = DebridFile.EpisodeHint(episode?.sourceFilename),
                  DebridFile.withinBudget(files) else { return nil }
            // Providers may include a containing folder only in name, or expose just short_name.
            let named = files.filter { f in
                f.isVideo && [f.name, f.shortName].contains { name in
                    !name.isEmpty && selector.firstMatch(in: name, range: NSRange(name.startIndex..., in: name)) != nil
                }
            }
            if let episode, let strict = DebridResolve.pickFile(named, episode: episode, preparedHint: hint) { return strict }
            // Strict found nothing: follow the add-on's own episode mapping when its pattern names exactly
            // one video, the Stremio contract for `fileMustInclude`. Anime packs number episodes differently
            // from the catalogue (catalogue S2 E53 can be a file named S04E36), and the add-on maps them.
            // A pattern naming several videos stays fail-closed rather than guessing.
            guard named.count == 1, let only = named.first, !only.isSample else { return nil }
            // A remap can span a directory and its file, but matching just the container
            // cannot make an unlabelled member the requested episode.
            guard episode == nil || [only.name, only.shortName].contains(where: { name in
                let start = ["/", "\\", "%2f", "%5c"].compactMap {
                    name.range(of: $0, options: [.backwards, .caseInsensitive])?.upperBound
                }.max() ?? name.startIndex
                let leaf = NSRange(start..., in: name)
                return selector.matches(in: name, range: NSRange(name.startIndex..., in: name)).contains {
                    NSIntersectionRange($0.range, leaf).length > 0
                }
            }) else { return nil }
            return only
        }
        return DebridResolve.verifiedFile(files, episode: episode, deliberatePlay: true)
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
        guard let rows = env.data else { throw DebridError.notReady }
        let matches = rows.filter { $0.hash?.lowercased() == hash }
        guard !matches.isEmpty || rows.allSatisfy({ $0.hash?.isEmpty == false }) else { throw DebridError.notReady }
        guard matches.count <= 1, matches.first.map({ $0.id > 0 }) != false else { throw DebridError.noMatchingFile }
        return matches.first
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
        let authoritativeHash = jobs.job(key)?.authoritativeHash
        guard item.id > 0, authoritativeHash == nil || item.hash?.lowercased() == authoritativeHash else {
            throw DebridError.noMatchingFile
        }
        let ready = item.ready && !(item.files?.rows ?? []).isEmpty
        jobs.setJob(key, Job(id: item.id, waiting: !ready, ready: ready, authoritativeHash: authoritativeHash))
        let progress = TorBoxUsenetProgress.observe(state: item.downloadState, progress: item.progress?.value,
                                                    eta: item.eta?.value, ready: ready)
        if ready { return (item, progress, (item.files?.rows ?? []).map(file(from:))) }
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
        try await DebridResolve.decodeProvider(session, req)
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
        let id: String
        let hash: String
        let status: String
        let files: DebridResolve.Inventory<F>?
        let links: [String]?
        struct F: DebridResolve.InventoryRow {
            let id: Int; let path: String; let bytes: Int64; let selected: Int
            var inventoryNames: (String?, String?) { (path, nil) }
        }
    }
    private struct Unrestrict: Decodable { let download: String }

    func resolve(infoHash: String, magnet: String, fileIdx: Int?, episode: DebridEpisode?) async throws -> URL {
        let srcProbeStart = Date()
        DebridProbe.log("resolve.rd", "infoHash=\(DebridProbe.h8(infoHash)) addMagnet + resolve begin")
        try await DebridResolve.validateSubmission()
        let add: AddResp = try await form("\(Self.base)/torrents/addMagnet", ["magnet": magnet])
        let id = add.id
        // Wait for RD to parse the magnet into its file list (magnet_conversion -> waiting_files_selection).
        var fileList: [Info.F] = []
        for attempt in 0..<12 {
            if attempt > 0 { try await Task.sleep(nanoseconds: 2_000_000_000) }
            try Task.checkCancellation()
            let i: Info = try await get("\(Self.base)/torrents/info/\(id)")
            guard i.id == id, i.hash.lowercased() == infoHash.lowercased() else { throw DebridError.noMatchingFile }
            if ["magnet_error", "error", "virus", "dead"].contains(i.status) { throw DebridError.providerError("status \(i.status)") }
            if let fs = i.files?.rows, !fs.isEmpty { fileList = fs; break }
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
        guard let pick = DebridResolve.verifiedFile(dfiles, episode: episode, deliberatePlay: true), pick.id > 0 else {
            throw DebridError.noMatchingFile
        }
        try await DebridResolve.validateContinuation()
        try await formVoid("\(Self.base)/torrents/selectFiles/\(id)", ["files": String(pick.id)])
        var link: String?
        for attempt in 0..<12 {
            if attempt > 0 { try await Task.sleep(nanoseconds: 2_000_000_000) }
            try Task.checkCancellation()
            let i: Info = try await get("\(Self.base)/torrents/info/\(id)")
            guard i.id == id, i.hash.lowercased() == infoHash.lowercased() else { throw DebridError.noMatchingFile }
            if ["magnet_error", "error", "virus", "dead"].contains(i.status) { throw DebridError.providerError("status \(i.status)") }
            if i.status == "downloaded" {
                let selected = (i.files?.rows ?? []).filter { $0.selected == 1 }
                guard selected.count == 1, let file = selected.first, file.id == pick.id,
                      i.files?.rows.filter({ $0.id == pick.id }).count == 1,
                      file.path == pick.name, file.bytes == pick.size,
                      i.links?.count == 1, let only = i.links?.first, !only.isEmpty else {
                    throw DebridError.noMatchingFile
                }
                link = only
                break
            }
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
        try await DebridResolve.validateContinuation()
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
        try await InstalledServiceRequest.check()
        let request = formRequest(urlString, fields)
        let (_, resp) = try await ServiceHealthHistory.shared.debridResponse(host: request.url?.host) { [session] in
            try await session.data(for: request)
        }   // selectFiles is 204, no body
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
                let files = (m.files?.rows ?? []).compactMap { f -> DebridFile? in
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
            let files: DebridResolve.Inventory<IFile>?
            struct IFile: DebridResolve.InventoryRow {
                let n: String?; let s: Int64?
                var inventoryNames: (String?, String?) { (n, nil) }
            }
        }
    }
    private struct UploadData: Decodable { let magnets: [UpMagnet]?; struct UpMagnet: Decodable { let id: Int? } }
    private struct StatusData: Decodable {
        let magnets: StatusMagnet?
        struct StatusMagnet: Decodable {
            let id: Int
            let hash: String
            let statusCode: Int?
            let links: DebridResolve.Inventory<Link>?
            enum CodingKeys: String, CodingKey { case id, hash, statusCode, links }
        }
        struct Link: DebridResolve.InventoryRow {
            let link: String; let filename: String?; let size: Int64?
            var inventoryNames: (String?, String?) { (filename, nil) }
        }
    }
    private struct UnlockData: Decodable { let link: String? }

    func resolve(infoHash: String, magnet: String, fileIdx: Int?, episode: DebridEpisode?) async throws -> URL {
        try await DebridResolve.validateSubmission()
        let upEnv: Env<UploadData> = try await get(authed("/magnet/upload", [URLQueryItem(name: "magnets[]", value: magnet)]))
        guard upEnv.status == "success", upEnv.data?.magnets?.count == 1, let id = upEnv.data?.magnets?.first?.id, id > 0 else { throw DebridError.providerError("upload") }
        var links: [StatusData.Link] = []
        for attempt in 0..<12 {
            if attempt > 0 { try await Task.sleep(nanoseconds: 3_000_000_000) }
            try Task.checkCancellation()
            let st: Env<StatusData> = try await get(authed("/magnet/status", [URLQueryItem(name: "id", value: String(id))]))
            guard st.status == "success", let m = st.data?.magnets,
                  m.id == id, m.hash.lowercased() == infoHash.lowercased() else { throw DebridError.noMatchingFile }
            if m.statusCode == 4, let ls = m.links?.rows, !ls.isEmpty { links = ls; break }   // 4 = Ready
            if let sc = m.statusCode, sc >= 5 { throw DebridError.providerError("status \(sc)") }   // 5+ = error/expired
        }
        guard !links.isEmpty else { throw DebridError.notReady }
        let dfiles = links.enumerated().map { idx, l -> DebridFile in
            let name = l.filename ?? ""
            return DebridFile(id: idx, name: name, shortName: (name as NSString).lastPathComponent, size: l.size ?? 0, mimetype: nil)
        }
        // fileIdx is torrent-wide; AD's link list may differ in order/count, so pick by the filename/size
        // heuristic (which keeps `links[pick.id]` aligned), not by the raw torrent index.
        guard let pick = DebridResolve.verifiedFile(dfiles, episode: episode, deliberatePlay: true),
              links.indices.contains(pick.id),
              !links[pick.id].link.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              links.filter({ $0.link == links[pick.id].link }).count == 1 else { throw DebridError.noMatchingFile }
        try await DebridResolve.validateContinuation()
        let un: Env<UnlockData> = try await get(authed("/link/unlock", [URLQueryItem(name: "link", value: links[pick.id].link)]))
        guard un.status == "success", let s = un.data?.link else { throw DebridError.providerError("unlock") }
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
        let content: DebridResolve.Inventory<Item>?
        struct Item: DebridResolve.InventoryRow {
            var inventoryNames: (String?, String?) { (path, nil) }
            let path: String?; let size: Int64?; let link: String?; let streamLink: String?
            enum CodingKeys: String, CodingKey { case path, size, link; case streamLink = "stream_link" }
        }
    }

    func resolve(infoHash: String, magnet: String, fileIdx: Int?, episode: DebridEpisode?) async throws -> URL {
        try await DebridResolve.validateSubmission()
        let dl: DirectDL = try await form("/transfer/directdl", ["src": magnet])
        guard dl.status == "success" else { throw DebridError.providerError("directdl \(dl.status)") }
        guard let content = dl.content?.rows, !content.isEmpty else { throw DebridError.notReady }
        let dfiles = content.enumerated().map { idx, c -> DebridFile in
            let name = c.path ?? ""
            return DebridFile(id: idx, name: name, shortName: (name as NSString).lastPathComponent, size: c.size ?? 0, mimetype: nil)
        }
        // fileIdx is torrent-wide; PM's directdl content order may differ, so pick by the filename/size
        // heuristic (which keeps `content[pick.id]` aligned), not by the raw torrent index.
        guard let pick = DebridResolve.verifiedFile(dfiles, episode: episode, deliberatePlay: true),
              content.indices.contains(pick.id) else { throw DebridError.noMatchingFile }
        let item = content[pick.id]
        let aliases = Set([item.streamLink, item.link].compactMap { $0 }.filter { !$0.isEmpty })
        guard let s = item.streamLink ?? item.link, !s.isEmpty,
              content.enumerated().allSatisfy({ index, other in
                  index == pick.id || aliases.isDisjoint(with: [other.streamLink, other.link].compactMap { $0 })
              }) else { throw DebridError.noMatchingFile }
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
        try await DebridResolve.decodeProvider(session, req, isolation: isolation)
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
    private var confirmedProviders: [String: DebridService] = [:]
    /// The TorBox usenet resolver, built only when a TorBox key is configured (usenet is a TorBox-only
    /// backend among the four services). Separate from `resolvers` because usenet resolves off an nzb link,
    /// not the infohash/magnet the `DebridResolving` protocol takes. nil = no TorBox key = usenet inert.
    private var torboxUsenet: TorBoxUsenetResolver?
    /// Owned by one explicit tap. Another tap for the same enclosure cannot overwrite its
    /// outcome, and the coordinator never needs to keep a credential-bearing URL as a key.
    private final class UsenetAttempt {
        var onProgress: (@Sendable (PlaybackPreparationState.Step) -> Void)?
        var reason: String?
        var cloudWithheld = false
    }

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
        guard let transition = await taskRegistry.beginTransition(to: incomingRevision) else { return }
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
        confirmedProviders.removeAll()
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
        installedServiceID: UUID? = nil,
        operation: @escaping @Sendable () async throws -> Value
    ) async throws -> Value {
        let health = ServiceHealthHistory.shared.debridPermit(revision: revision)
        let origins = InstalledServiceRequest.origins.union([installedServiceID].compactMap { $0 })
        guard let started = await taskRegistry.start(
            owner: capture.scope,
            capture: capture,
            revision: revision,
            operation: {
                try await InstalledServiceRequest.$origins.withValue(origins) {
                    try await InstalledServiceRequest.check()
                    let result = try await ServiceHealthHistory.$debrid.withValue(health) { try await operation() }
                    try await InstalledServiceRequest.check()
                    return result
                }
            }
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
    func cacheCheck(permissions: InstalledServiceBatch) async -> DebridCacheCheckResult {
        await warmIfNeeded()
        guard let capture = currentAuthorityCapture(), await permissions.isCurrent else { return .failure }
        guard !resolvers.isEmpty, !permissions.allowed.isEmpty else { return .success([:]) }
        let revision = latestCredentialRevision
        let rounds: [(service: DebridService, map: [String: [DebridFile]], succeeded: Bool)] = await withTaskGroup(
            of: (service: DebridService, map: [String: [DebridFile]], succeeded: Bool).self
        ) { group in
            for (service, resolver) in resolvers {
                let permitted = permissions.hashes(for: service)
                guard !permitted.isEmpty else { continue }
                group.addTask {
                    do {
                        let map = try await InstalledServiceRequest.$origins.withValue(permissions.origins) {
                            try await self.runProvider(capture: capture, revision: revision) {
                                try await resolver.checkCache(hashes: Array(permitted))
                            }
                        }
                        return (service, map.filter { permitted.contains($0.key) }, true)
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
        guard await permissions.isCurrent, rounds.allSatisfy({ $0.succeeded }) else { return .failure }
        var out: [String: (service: DebridService, files: [DebridFile])] = [:]
        for service in DebridService.allCases {
            guard let map = rounds.first(where: { $0.service == service })?.map else { continue }
            for (hash, files) in map where !files.isEmpty && out[hash] == nil {
                out[hash] = (service, files)
            }
        }
        confirmedProviders = out.mapValues { $0.service }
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

    /// Only a live deliberate action can consume the exact provider request.
    private func claimSubmission(owner: UsenetLocalResolver.NativeOwner?, revision: UInt64,
                                 service: DebridService, request: [String?]) async -> Bool {
        guard let owner, await continuingOwner(owner, revision: revision),
              (try? await InstalledServiceRequest.check()) != nil else { return false }
        let profile = await ProfileStore.shared.activeID
        guard await continuingOwner(owner, revision: revision),
              DebridSubmissionReceipt.claim(owner: owner.credential, profile: profile,
                                             service: service, request: request) else { return false }
        return await continuingOwner(owner, revision: revision)
    }

    private func continuingOwner(_ owner: UsenetLocalResolver.NativeOwner, revision: UInt64) async -> Bool {
        guard !Task.isCancelled, await owner.isCurrent(),
              await DebridKeys.shared.revision == revision else { return false }
        return !Task.isCancelled && isCurrent(owner.credential, revision: revision)
    }

    private func resolveWithIds(service: DebridService, nativeOwner: UsenetLocalResolver.NativeOwner, expectedRevision: UInt64,
                        infoHash: String, magnet: String,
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
        guard capture == nativeOwner.credential, revision == expectedRevision else { throw DebridError.sessionChanged }
        let r: (url: URL, torrentId: Int?, fileId: Int?)
        do {
            r = try await runProvider(capture: capture, revision: revision) {
                try await DebridResolve.$submissionOwner.withValue({
                    await self.claimSubmission(owner: nativeOwner, revision: revision, service: service,
                                               request: ["torrent", breakerSource, fileIdx.map(String.init),
                                                         episode?.season.description, episode?.episode.description,
                                                         episode?.sourceFilename])
                }) {
                    try await DebridResolve.$continuingOwner.withValue({
                        await self.continuingOwner(nativeOwner, revision: revision)
                    }) {
                        try await resolver.resolveWithIds(infoHash: infoHash, magnet: magnet, fileIdx: fileIdx, episode: episode)
                    }
                }
            }
        } catch {
            if (error as? DebridError) != .notReady {
                await recordBreakerFailure(error, provider: breakerProvider, sourceID: breakerSource, phase: .resolve)
            }
            throw error
        }
        guard isCurrent(capture, revision: revision) else { throw DebridError.sessionChanged }
        await ProviderCircuitBreaker.shared.recordSuccess(provider: breakerProvider, sourceID: breakerSource)
        guard await nativeOwner.isCurrent(), isCurrent(capture, revision: revision) else { throw DebridError.sessionChanged }
        return (r, resolver.service)
    }

    /// Regenerate a link through the original provider without a new submission. Throws `.noKey` when that provider is no longer configured,
    /// `.notCached`/`.providerError` when the file is gone. Used by the Continue-Watching resume path to
    /// refresh an expired debrid link without the slow full add-on re-resolve.
    func reresolve(service: DebridService, infoHash: String, torrentId: Int?, fileId: Int?, fileIdx: Int?,
                   episode: DebridEpisode? = nil, requiresSemanticSelection: Bool, installedServiceID: UUID? = nil)
        async throws -> (url: URL, torrentId: Int?, fileId: Int?) {
        let (owner, revision) = await MainActor.run {
            (UsenetLocalResolver.captureNativeOwner(), DebridKeys.shared.revision)
        }
        let ref = try await reresolveOwned(service: service, infoHash: infoHash, torrentId: torrentId, fileId: fileId,
                                        fileIdx: fileIdx, episode: episode, requiresSemanticSelection: requiresSemanticSelection,
                                        inheritedOwner: owner, expectedRevision: revision, installedServiceID: installedServiceID)
        return (ref.url, ref.torrentId, ref.fileId)
    }

    func reresolveOwned(service: DebridService, infoHash: String, torrentId: Int?, fileId: Int?, fileIdx: Int?,
                        episode: DebridEpisode?, requiresSemanticSelection: Bool,
                        inheritedOwner owner: UsenetLocalResolver.NativeOwner,
                        expectedRevision: UInt64, installedServiceID: UUID? = nil) async throws -> DebridPlaybackRef {
        guard await InstalledDebridAccess.shared.permits(installedServiceID, service) else {
            throw DebridError.sessionChanged
        }
        await warmIfNeeded()
        guard !Task.isCancelled, await owner.isCurrent(),
              let capture = currentAuthorityCapture(), owner.credential == capture else { throw DebridError.sessionChanged }
        let revision = latestCredentialRevision
        guard revision == expectedRevision else { throw DebridError.sessionChanged }
        guard let resolver = resolvers[service] else { throw DebridError.noKey }
        let breakerProvider = service.rawValue
        let breakerSource = infoHash.lowercased()
        #if canImport(VortxEngine)
        // Local denials must not count against the provider's health.
        if SourceDecisions.repairEnabled, service == .torBox, let torrentId, let fileId {
            guard SourceDecisions.renew(current: !Task.isCancelled, transfer: torrentId, file: fileId,
                                        sameSource: resolver.service == service && !breakerSource.isEmpty)
            else { throw DebridError.notCached }
            guard await continuingOwner(owner, revision: revision) else { throw DebridError.sessionChanged }
        }
        #endif
        guard await ProviderCircuitBreaker.shared.shouldAttempt(
            provider: breakerProvider, sourceID: breakerSource
        ) else { throw DebridError.providerError("circuit open, backing off \(breakerProvider)") }
        var result: DebridPlaybackRef
        do {
            result = try await runProvider(capture: capture, revision: revision, installedServiceID: installedServiceID) {
                guard await self.continuingOwner(owner, revision: revision) else { throw DebridError.sessionChanged }
                return try await DebridResolve.$continuingOwner.withValue({
                    await self.continuingOwner(owner, revision: revision)
                }) {
                    try await resolver.reresolveLink(
                        infoHash: infoHash, torrentId: torrentId, fileId: fileId, fileIdx: fileIdx,
                        episode: episode, requiresSemanticSelection: requiresSemanticSelection
                    )
                }
            }
        } catch {
            await recordBreakerFailure(error, provider: breakerProvider, sourceID: breakerSource, phase: .download)
            throw error
        }
        guard isCurrent(capture, revision: revision) else { throw DebridError.sessionChanged }
        await ProviderCircuitBreaker.shared.recordSuccess(provider: breakerProvider, sourceID: breakerSource)
        guard await continuingOwner(owner, revision: revision),
              await InstalledDebridAccess.shared.permits(installedServiceID, service) else {
            throw DebridError.sessionChanged
        }
        result.installedServiceID = installedServiceID
        return result
    }

    private func pick(_ service: DebridService?) -> (any DebridResolving)? {
        if let service { return resolvers[service] }
        return DebridService.allCases.compactMap { resolvers[$0] }.first
    }

    static func shouldRecordProviderFailure(_ error: Error) -> Bool {
        !Task.isCancelled && !(error is CancellationError) && (error as? URLError)?.code != .cancelled
            && (error as? DebridError) != .sessionChanged
    }

    /// Record a real provider failure into the shared circuit breaker, skipping the two app-side races that
    /// are not the provider's fault: a cancelled resolve (the caller moved on, e.g. the user backed out or a
    /// faster candidate already won) and a session/capture change (`.sessionChanged`, a different account or
    /// profile became current mid-request). Neither should count against a provider's failure streak.
    private func recordBreakerFailure(
        _ error: Error, provider: String, sourceID: String, phase: ProviderCircuitBreaker.Phase
    ) async {
        guard Self.shouldRecordProviderFailure(error) else { return }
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
                       allowCreate: Bool = false,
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
                return try await DebridResolve.$submissionOwner.withValue({
                    guard allowCreate else { return false }
                    return await self.claimSubmission(owner: inheritedNativeOwner, revision: revision, service: .torBox,
                                                      request: ["usenet", breakerSource, fileIdx.map(String.init),
                                                                episode?.season.description, episode?.episode.description,
                                                                fileMustInclude])
                }) {
                    try await usenet.resolve(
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
    func usenetCacheCheck(permissions: InstalledServiceBatch) async -> DebridUsenetCacheCheckResult {
        let nzbMD5s = permissions.hashes(for: .torBox)
        await warmIfNeeded()
        guard let capture = currentAuthorityCapture() else { return .failure }
        let revision = latestCredentialRevision
        guard let usenet = torboxUsenet, !nzbMD5s.isEmpty else { return .success([]) }
        do {
            let map = try await InstalledServiceRequest.$origins.withValue(permissions.origins) {
                try await runProvider(capture: capture, revision: revision) {
                    try await usenet.checkCache(hashes: Array(nzbMD5s))
                }
            }
            guard isCurrent(capture, revision: revision), await permissions.isCurrent else { return .failure }
            return .success(Set(map.filter { nzbMD5s.contains($0.key) && !$0.value.isEmpty }.keys))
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
                                       wait: TorBoxUsenetWait? = nil,
                                       tapOwner: UsenetLocalResolver.NativeOwner? = nil,
                                       onProgress: (@Sendable (PlaybackPreparationState.Step) -> Void)? = nil) async -> ExplicitUsenetResolution {
        // Every way out ends the wait, so no row keeps showing it: the viewer's own providers played it, TorBox was
        // never asked, the account changed. The board keeps a final word TorBox already gave.
        defer { wait?.onUpdate(.ended) }
        guard stream.isUsenet else {
            return .unsupported("This source is not an NZB stream.")
        }
        let cloudAllowed = await InstalledDebridAccess.shared.permits(stream.installedServiceID, .torBox)
        let remoteAvailable = cloudAllowed && DebridPlaybackAvailability.shared.canResolveUsenetRemotely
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
        // A queued Watch may run after SwiftUI has already switched accounts.
        let nativeOwner: UsenetLocalResolver.NativeOwner
        if let tapOwner {
            guard !Task.isCancelled, await tapOwner.forUsenet().isCurrent(), !Task.isCancelled else {
                return .failed("NZB playback was cancelled.")
            }
            nativeOwner = tapOwner
        } else {
            nativeOwner = await UsenetLocalResolver.captureNativeOwner()
        }
        let attempt = UsenetAttempt()
        attempt.onProgress = onProgress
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
                                              usenetWait: wait, attempt: attempt) {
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
        #if !VORTX_NO_EMBEDDED_SERVER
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
                                                  nativeOwner: nativeOwner, attempt: attempt) {
                return .ready(ref)
            }
            guard !Task.isCancelled else { return .failed("NZB playback was cancelled.") }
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
        let reason = attempt.reason
        // TorBox would fetch the same refused link, so an indexer refusal never mentions TorBox.
        let refused = reason.map(UsenetLocalFailure.isIndexerRefusal) ?? false
        let torBoxNote = attempt.cloudWithheld && !refused ? " " + UsenetFailureMessage.torBoxNotTried : ""
        if refused, let reason, let evidence = stream.indexerEvidence, let titleID {
            let viewer = nativeOwner.forUsenet()
            await MainActor.run {
                guard !Task.isCancelled, viewer.displayCurrent?() == true else { return }
                UsenetIndexerRefusals.shared.record(evidence,
                    currentScope: CoreBridge.shared.indexerRefusalScope(for: titleID),
                    failure: UsenetLocalFailure(reason: reason))
            }
        }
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
                             providerEvidence: DebridProviderEvidence? = nil,
                             permitsProviderCreate: Bool = false,
                             permitsUsenetFallbackCreate: Bool = false,
                             usenetWait: TorBoxUsenetWait? = nil) async -> DebridPlaybackRef? {
        // Both resolver branches require a missing URL. A plain direct row needs no provider
        // owner or actor round trip. Keep bound sources and cancellation on the checked path.
        if stream.url != nil, stream.infoHash == nil, providerEvidence == nil,
           stream.installedServiceID == nil, stream.vortxProvider == nil, stream.communityPlaybackGrant == nil,
           stream.mediaServerSelectionID == nil, stream.mediaServerPlaybackURL == nil, stream.indexerEvidence == nil,
           !Task.isCancelled { return nil }
        let nativeOwner = providerEvidence?.owner ?? UsenetLocalResolver.captureNativeOwner()
        let revision = DebridKeys.shared.revision
        guard providerEvidence?.admits(stream, revision: revision) != false else { return nil }
        return await resolvePlaybackRef(for: stream, episode: episode,
            confirmedCachedHashes: confirmedCachedHashes, confirmedUsenetURLs: confirmedUsenetURLs,
            torBoxCachedUsenetURLs: torBoxCachedUsenetURLs,
            waitForLocalUsenetNode: waitForLocalUsenetNode, usenetResolveTimeout: usenetResolveTimeout,
            excludingUsenetRoutes: excludingUsenetRoutes, nativeOwner: nativeOwner,
            confirmedService: providerEvidence?.service, confirmedRevision: revision,
            permitsProviderCreate: permitsProviderCreate,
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
                             confirmedService: DebridService? = nil, confirmedRevision: UInt64? = nil,
                             permitsProviderCreate: Bool = false,
                             permitsUsenetFallbackCreate: Bool = false,
                             usenetWait: TorBoxUsenetWait? = nil,
                             attempt: UsenetAttempt? = nil) async -> DebridPlaybackRef? {
        let origin = stream.installedServiceID
        let permission = await MainActor.run { origin.flatMap { InstalledDebridAccess.shared.selection($0) } }
        guard origin == nil || permission != nil else { return nil }
        let services = permission?.services ?? Set(DebridService.allCases)
        return await InstalledServiceRequest.$origins.withValue(Set([origin].compactMap { $0 })) {
            var result = await resolveScopedPlaybackRef(
                for: stream, services: services, episode: episode, confirmedCachedHashes: confirmedCachedHashes,
                confirmedUsenetURLs: confirmedUsenetURLs, torBoxCachedUsenetURLs: torBoxCachedUsenetURLs,
                waitForLocalUsenetNode: waitForLocalUsenetNode, usenetResolveTimeout: usenetResolveTimeout,
                excludingUsenetRoutes: excludingUsenetRoutes, nativeOwner: nativeOwner,
                confirmedService: confirmedService, confirmedRevision: confirmedRevision,
                permitsProviderCreate: permitsProviderCreate, permitsUsenetFallbackCreate: permitsUsenetFallbackCreate,
                usenetWait: usenetWait, attempt: attempt)
            do { try await InstalledServiceRequest.check() }
            catch {
                await MainActor.run { [result] in result?.nativeUsenetLease?.close() }
                return nil
            }
            result?.installedServiceID = origin
            return result
        }
    }

    private func resolveScopedPlaybackRef(for stream: CoreStream, services: Set<DebridService>, episode: DebridEpisode? = nil,
                             confirmedCachedHashes: Set<String>? = nil,
                             confirmedUsenetURLs: Set<String>? = nil,
                             torBoxCachedUsenetURLs: Set<String>? = nil,
                             waitForLocalUsenetNode: Bool = false,
                             usenetResolveTimeout: Duration = DebridCoordinator.resolveTimeout,
                             excludingUsenetRoutes: Set<DebridUsenetRoute> = [],
                             nativeOwner: UsenetLocalResolver.NativeOwner,
                             confirmedService: DebridService? = nil, confirmedRevision: UInt64? = nil,
                             permitsProviderCreate: Bool = false,
                             permitsUsenetFallbackCreate: Bool = false,
                             usenetWait: TorBoxUsenetWait? = nil,
                             attempt: UsenetAttempt? = nil) async -> DebridPlaybackRef? {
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
            let ownsNativeAttempt = !services.contains(.torBox) || !TorBoxUsenetCacheGate.isCached(nzb, confirmed: confirmedUsenetURLs, marked: torBoxCachedUsenetURLs)
            let nativeOwner = nativeOwner.forUsenet()
            if ownsNativeAttempt {
                guard await warmNativeUsenet(owner: nativeOwner) else { return nil }
            } else {
                await warmIfNeeded()
            }
            #else
            await warmIfNeeded()
            #endif
            guard !Task.isCancelled, let usenetCapture = currentAuthorityCapture() else { return nil }
            guard nativeOwner.credential == usenetCapture, await nativeOwner.isCurrent() else { return nil }
            let usenetRevision = latestCredentialRevision
            guard confirmedRevision == nil || confirmedRevision == usenetRevision else { return nil }
            // Retry continues a cloud job already chosen for this source. Repeating failed native
            // probes would delay an already-completed cloud download and restart the route sequence.
            let resolverAtCapture = services.contains(.torBox) ? torboxUsenet : nil
            let hasCloudJob = await resolverAtCapture?.hasJob(nzbURL: nzb, knownHash: stream.usenetKnownHash) == true
            // With TorBox excluded (the own-provider retry after a marked row) there is no cloud job to continue.
            let resumingCloudJob = hasCloudJob && !excludingUsenetRoutes.contains(.torBoxCloud)
            guard !Task.isCancelled, isCurrent(usenetCapture, revision: usenetRevision) else { return nil }
            // With their own providers configured, a play never starts a new TorBox download; an existing
            // or already-finished TorBox job for this NZB is still used. TorBox-only users are unchanged.
            // Preserve original membership. A filtered add-on list, even an empty
            // one, cannot prove that the viewer chose cloud-only playback.
            var allowCloudCreate = stream.servers?.isEmpty != false
            if resumingCloudJob { nativeFallbackOwner = nativeOwner }
            // BUILT-IN NNTP (full targets only): when the user configured their OWN usenet providers, resolve
            // the nzb on device through the embedded server's dormant NNTP engine (no debrid). Preferred over
            // TorBox EXCEPT when TorBox already has this source confirmed-cached (an instant direct link that
            // should win the auto-pick race), so a dual-configured user still plays a cached TorBox usenet
            // source instantly. Fail-soft: any failure falls through to the TorBox usenet path below, so a
            // user with only TorBox is byte-for-byte unaffected and a user with neither still gets the honest
            // "no resolver" nil. Compiled out on Lite (no embedded server), which stays TorBox-only.
            #if !VORTX_NO_EMBEDDED_SERVER
            let torBoxHasItCached = services.contains(.torBox) && TorBoxUsenetCacheGate.isCached(nzb, confirmed: confirmedUsenetURLs, marked: torBoxCachedUsenetURLs)
            attempt?.reason = nil
            attempt?.cloudWithheld = false
            var localFailureReason: String?
            // ONE synchronous owner-scoped snapshot of EVERY enabled server (priority order), taken before
            // any await: the resolver routes through all of them and never reads the account/Keychain again
            // inside the network awaits below.
            let providerSnapshot = UsenetProviderStore.loadEnabledServers(ownerCapture: usenetCapture)
            let usenetSavedServers = (providerSnapshot ?? []).filter(\.enabled)
            let loginBlocked = providerSnapshot == nil || usenetSavedServers.contains { !$0.canConnect }
                || UsenetStreamValidation.hasPlainLogin(stream.servers)
            // A cache marker allows checking for an existing job. It is not
            // evidence that any local provider was tried.
            allowCloudCreate = allowCloudCreate && providerSnapshot != nil && usenetSavedServers.isEmpty
            if loginBlocked {
                attempt?.reason = providerSnapshot == nil ? "provider_store_unavailable" : "secure_login_required"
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
                    attempt?.onProgress?(.usenet)
                    let local = try await runProvider(capture: usenetCapture, revision: usenetRevision) {
                        try await UsenetLocalResolver.resolveRouted(
                            nzbURLs: stream.usenetURLs, servers: stream.servers ?? [],
                            savedServers: providerSnapshot,
                            waitForNode: waitForLocalUsenetNode, excluding: excludingUsenetRoutes,
                            selection: .init(fileIdx: stream.fileIdx, fileMustInclude: stream.fileMustInclude,
                                             episode: selectionEpisode.map { .init(season: $0.season, episode: $0.episode) },
                                             absoluteEpisode: absoluteEpisode),
                            onAttempt: { route, outcome, elapsed in
                                DebridProbe.log("usenet-local", "route=\(route.rawValue) outcome=\(outcome) elapsed=\(elapsed)ms")
                            },
                            owner: nativeOwner, ownerIsCurrent: nativeOwnerIsCurrent
                        )
                    }
                    guard await nativeOwnerIsCurrent(), isCurrent(usenetCapture, revision: usenetRevision) else {
                        local?.nativeLease?.close()
                        return nil
                    }
                    if let local {
                        if UsenetLocalResolver.usesProtectedControl {
                            guard let lease = local.nativeLease else { return nil }
                            try await lease.validateOwner()
                        }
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
                    if let nativeFallbackOwner, !(await nativeFallbackOwner.isCurrent()) { return nil }
                    guard !Task.isCancelled, isCurrent(usenetCapture, revision: usenetRevision),
                          (error as? DebridError) != .sessionChanged else { return nil }
                    let reason: String
                    if case UsenetLocalResolver.ResolveError.attemptsFailed(let summary, let complete) = error {
                        reason = summary
                        if complete { localFailureReason = summary }
                    } else { reason = DebridProbe.usenetFailure(error) }
                    // An incomplete set cannot prove absence everywhere. Preserve unrelated errors such
                    // as an indexer refusal so the viewer can act on the actual failure.
                    let failure = UsenetLocalFailure(reason: reason)
                    if !loginBlocked || (failure != .missingOnEveryProvider && failure != .other) {
                        attempt?.reason = reason
                    }
                    DebridProbe.log("usenet-local", "unavailable reason=\(reason)")
                }
                // A protected refusal never grants a second provider or a new cloud job.
                // Already acknowledged cloud jobs bypass this local branch above.
                if UsenetLocalResolver.usesProtectedControl { return nil }
                DebridProbe.log("resolve", "usenet nzb=\(DebridProbe.h8(nzb)) BUILT-IN NNTP unavailable -> trying TorBox usenet path")
            }
            #endif
            guard !Task.isCancelled, isCurrent(usenetCapture, revision: usenetRevision),
                  services.contains(.torBox), !excludingUsenetRoutes.contains(.torBoxCloud) else { return nil }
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
            // Own providers failed in a way TorBox can fix (incomplete or damaged NZB, unsupported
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
            if !allowCloudCreate, !resumingCloudJob { attempt?.cloudWithheld = true }
            #endif
            // A cache badge or a job that vanished during recovery cannot authorise a new submission.
            let allowCreate = allowCloudCreate && !resumingCloudJob && (permitsProviderCreate || permitsUsenetFallbackCreate)
            let fallbackOwner = nativeFallbackOwner ?? nativeOwner
            // A waiting viewer gets the wait's own limit (TorBox's job keeps the authority on progress), plus room
            // to mint the link once it is ready. Everyone else keeps the caller's bounded deadline.
            attempt?.onProgress?(resumingCloudJob ? .existingDownload : .checkingTorBox)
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
            guard await fallbackOwner.isCurrent() else { return nil }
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
        guard !Task.isCancelled, await nativeOwner.isCurrent(),
              let capture = currentAuthorityCapture(), capture == nativeOwner.credential,
              confirmedRevision == nil || confirmedRevision == latestCredentialRevision else { return nil }
        let attributedService = confirmedService ?? confirmedProviders[hash].flatMap { services.contains($0) ? $0 : nil }
        let selectedService: DebridService
        if let attributedService {
            guard services.contains(attributedService), resolvers[attributedService] != nil else { return nil }
            selectedService = attributedService
        } else {
            guard confirmedCachedHashes?.contains(hash) != true,
                  let allowed = DebridService.allCases.first(where: { services.contains($0) && resolvers[$0] != nil })
            else { return nil }
            selectedService = allowed
        }
        let revision = latestCredentialRevision
        let srcProbeStart = Date()
        let result = await withTaskGroup(of: DebridPlaybackRef?.self) { group in
            group.addTask {
                guard !Task.isCancelled, await nativeOwner.isCurrent(),
                      await self.isCurrent(capture, revision: revision) else { return nil }
                if !permitsProviderCreate {
                    return try? await self.reresolveOwned(
                        service: selectedService, infoHash: hash, torrentId: nil, fileId: nil, fileIdx: fileIdx,
                        episode: selectionEpisode, requiresSemanticSelection: selectionEpisode != nil,
                        inheritedOwner: nativeOwner, expectedRevision: revision
                    )
                }
                guard let (r, service) = try? await self.resolveWithIds(
                    service: selectedService, nativeOwner: nativeOwner, expectedRevision: revision,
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
        guard !Task.isCancelled, await nativeOwner.isCurrent(), isCurrent(capture, revision: revision) else { return nil }
        DebridProbe.log("resolve", "infoHash=\(DebridProbe.h8(hash)) blocking-resolve RESULT -> \(result.map { "\($0.service) url ok" } ?? "nil (throw or 5s timeout)") elapsed=\(DebridProbe.since(srcProbeStart))ms")
        return result
    }

    private func warmNativeUsenet(owner: UsenetLocalResolver.NativeOwner) async -> Bool {
        guard !Task.isCancelled, await owner.isCurrent() else { return false }
        await warmIfNeeded()
        guard !Task.isCancelled else { return false }
        return await owner.isCurrent()
    }

    enum WatchResolution: Sendable {
        case unattempted
        case stopped
        case ready(DebridPlaybackRef, CoreStream)

        var permitsFallback: Bool {
            if case .unattempted = self { return true }
            return false
        }

        var winner: (ref: DebridPlaybackRef, stream: CoreStream)? {
            guard case .ready(let ref, let stream) = self else { return nil }
            return (ref, stream)
        }
    }

    /// Ranking and user preferences have already selected the labelled row. An ambiguous
    /// provider outcome consumes this attempt just as a success does.
    @MainActor
    func resolveFirstPlayable(candidates: [CoreStream], episode: DebridEpisode? = nil,
                              cachedHashes: Set<String>, cachedUsenetURLs: Set<String> = [],
                              labeledBest: CoreStream, confirmedService: DebridService?,
                              permitsProviderCreate: Bool,
                              tapOwner: UsenetLocalResolver.NativeOwner? = nil) async -> WatchResolution {
        guard !Task.isCancelled, candidates.contains(labeledBest) else { return .stopped }
        guard labeledBest.url == nil else { return .unattempted }
        let captured = tapOwner ?? UsenetLocalResolver.captureNativeOwner()
        let owner = labeledBest.usenetURLs.isEmpty ? captured : captured.forUsenet()
        if tapOwner != nil {
            guard await owner.isCurrent(), !Task.isCancelled else { return .stopped }
        }
        let revision = DebridKeys.shared.revision
        let available: Bool
        if !labeledBest.usenetURLs.isEmpty {
            guard labeledBest.usenetURLs.contains(where: cachedUsenetURLs.contains) else { return .unattempted }
            available = await hasUsenetResolver
        } else {
            guard let hash = labeledBest.infoHash?.lowercased(), !hash.isEmpty,
                  cachedHashes.contains(hash) else { return .unattempted }
            available = await hasAnyResolver
        }
        guard !Task.isCancelled, await owner.isCurrent(), !Task.isCancelled else { return .stopped }
        guard available, let confirmedService, revision == DebridKeys.shared.revision,
              labeledBest.usenetURLs.isEmpty || confirmedService == .torBox else { return .stopped }
        var resolved = await resolvePlaybackRef(for: labeledBest, episode: episode,
                                                confirmedCachedHashes: cachedHashes, confirmedUsenetURLs: cachedUsenetURLs,
                                                nativeOwner: owner, confirmedService: confirmedService,
                                                confirmedRevision: revision, permitsProviderCreate: permitsProviderCreate)
        #if !VORTX_NO_EMBEDDED_SERVER
        // A cache marker can be stale. Keep the same explicit Watch action on
        // the selected row, with no second cloud attempt or change of owner.
        if resolved == nil, permitsProviderCreate, !labeledBest.usenetURLs.isEmpty,
           !Task.isCancelled, await owner.isCurrent(), !Task.isCancelled, revision == DebridKeys.shared.revision {
            resolved = await resolvePlaybackRef(for: labeledBest, episode: episode,
                                                waitForLocalUsenetNode: true, excludingUsenetRoutes: [.torBoxCloud],
                                                nativeOwner: owner, confirmedRevision: revision)
        }
        #endif
        guard let ref = resolved else { return .stopped }
        guard !Task.isCancelled, await owner.isCurrent(), !Task.isCancelled, revision == DebridKeys.shared.revision else {
            ref.nativeUsenetLease?.close()
            return .stopped
        }
        return .ready(ref, labeledBest)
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
    private var lastTorrentAccess = InstalledServiceBatch()
    private var lastUsenetAccess = InstalledServiceBatch()
    private var lastUsenetAliases: [String: Set<String>] = [:]
    private var lastQueriedCapture: CredentialScopeRegistry.Capture?
    private var lastRefreshRevision: UInt64?
    private var lastUsenetQueried: Set<String> = []
    private var lastUsenetQueriedCapture: CredentialScopeRegistry.Capture?
    /// Monotonic request fences: cancellation is advisory, so an older provider result must also prove that
    /// it belongs to the newest torrent/usenet refresh before it may publish cache state.
    private var cacheGeneration: UInt64 = 0
    /// A transient sample for the current list. Never retain file names in the badge cache.
    var observeFileHits: (([String: (service: DebridService, files: [DebridFile])]) -> Void)?
    var fileHitGeneration: UInt64 { cacheGeneration }
    private var usenetGeneration: UInt64 = 0
    private var task: Task<Void, Never>?
    private var usenetTask: Task<Void, Never>?

    /// Read-only facts from each last successful check, valid only in the credential epoch that
    /// produced them. Reading this never refreshes a provider or promises present availability.
    var confirmedCacheSnapshot: (capture: CredentialScopeRegistry.Capture, hashes: Set<String>, usenetURLs: Set<String>) {
        let capture = CredentialScopeRegistry.shared.capture()
        guard CredentialScopeRegistry.shared.isCurrent(capture), lastRefreshRevision == DebridKeys.shared.revision else {
            return (capture, [], [])
        }
        return (capture, lastQueriedCapture == capture && lastTorrentAccess.isCurrent ? cachedHashes : [],
                lastUsenetQueriedCapture == capture && lastUsenetAccess.isCurrent ? cachedUsenetURLs : [])
    }

    var providerSnapshot: DebridProviderSnapshot {
        let facts = confirmedCacheSnapshot
        let owner = UsenetLocalResolver.captureNativeOwner()
        let valid = owner.credential == facts.capture && facts.hashes == cachedHashes
        return DebridProviderSnapshot(hashes: cachedHashes, tags: valid ? cachedProviderByHash : [:],
                                      revision: DebridKeys.shared.revision, owner: owner)
    }

    func providerEvidence(for stream: CoreStream) -> DebridProviderEvidence? {
        // Only a torrent can match DebridProviderSnapshot.evidence. Avoid capturing an unused owner.
        guard stream.isTorrent else { return nil }
        return providerSnapshot.evidence(for: stream)
    }

    func confirmedService(for stream: CoreStream) -> DebridService? {
        let facts = confirmedCacheSnapshot
        if !stream.usenetURLs.isEmpty {
            guard InstalledDebridAccess.shared.permits(stream.installedServiceID, .torBox) else { return nil }
            return stream.usenetURLs.contains(where: facts.usenetURLs.contains) ? .torBox : nil
        }
        guard let hash = stream.infoHash?.lowercased(), facts.hashes.contains(hash),
              let tag = cachedProviderByHash[hash],
              let service = DebridService.allCases.first(where: { $0.poolProviderTag == tag }),
              InstalledDebridAccess.shared.permits(stream.installedServiceID, service) else { return nil }
        return service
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
        let revision = DebridKeys.shared.revision
        if lastQueriedCapture != capture || lastRefreshRevision != revision {
            lastQueried.removeAll()
            self.lastQueriedCapture = nil
            cachedHashes.removeAll()
            cachedProviderByHash.removeAll()
        }
        refreshUsenet(from: groups, capture: capture)
        lastRefreshRevision = revision
        var permissions = InstalledServiceBatch()
        for group in groups {
            for stream in group.streams where stream.isTorrent {
                guard let hash = stream.infoHash?.lowercased(), hash.utf8.count == 40,
                      hash.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else { continue }
                permissions.insert(hash, origin: stream.installedServiceID)
            }
        }
        let hashes = Set(permissions.allowed.keys)
        if !lastTorrentAccess.isCurrent || lastTorrentAccess.origins != permissions.origins {
            cachedHashes.removeAll()
            cachedProviderByHash.removeAll()
            lastQueried.removeAll()
        } else if lastTorrentAccess.allowed != permissions.allowed {
            // A partial page can add a second origin to an existing hash without
            // changing either set. Withdraw the affected hit before starting I/O.
            let changed = cachedHashes.filter { lastTorrentAccess.allowed[$0] != permissions.allowed[$0] }
            if !changed.isEmpty {
                cachedProviderByHash = cachedProviderByHash.filter { !changed.contains($0.key) }
                cachedHashes.subtract(changed)
                lastQueried.removeAll() // A failed retry followed by a revert also needs fresh evidence.
            }
        }
        guard !hashes.isEmpty else { return }
        guard hashes != lastQueried || lastQueriedCapture != capture || lastTorrentAccess != permissions else { return }
        task = Task { [weak self] in
            let outcome = await DebridCoordinator.shared.cacheCheck(permissions: permissions)
            guard !Task.isCancelled, let self, permissions.isCurrent,
                  self.cacheGeneration == generation,
                  CredentialScopeRegistry.shared.isCurrent(capture) else { return }
            guard case let .success(result) = outcome else { return }
            if revision == DebridKeys.shared.revision, !result.isEmpty { self.observeFileHits?(result) }
            // Commit the queried set ONLY after a real result, so a failed/cancelled check leaves
            // lastQueried untouched and the next refresh re-hits the provider instead of being deduped away.
            self.lastTorrentAccess = permissions
            self.lastQueried = hashes
            self.lastQueriedCapture = capture
            // result keys are already lowercased infoHashes (see TorBoxResolver.checkCache).
            self.cachedHashes = Set(result.keys)
            // Keep the provider that confirmed each hash cached (the deterministic first-by-priority provider
            // cacheCheck chose), so HOARD can tag the pooled torrent fact with it.
            self.cachedProviderByHash = result.mapValues { $0.service.poolProviderTag }
        }
    }

    /// A Continue Watching press has no visible source list. Join this instance's own
    /// read-only checks so a cache miss in flight cannot turn a direct resume into P2P.
    func refreshForContinueWatching(from groups: [CoreStreamSourceGroup]) async {
        refresh(from: groups)
        let torrent = task, usenet = usenetTask
        await withTaskCancellationHandler {
            await torrent?.value
            await usenet?.value
        } onCancel: {
            torrent?.cancel()
            usenet?.cancel()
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
        if lastUsenetQueriedCapture != capture || lastRefreshRevision != DebridKeys.shared.revision {
            lastUsenetQueried.removeAll()
            self.lastUsenetQueriedCapture = nil
            lastUsenetAliases.removeAll()
            cachedUsenetURLs.removeAll()
        }
        var permissions = InstalledServiceBatch()
        var aliases: [String: Set<String>] = [:] // raw URL -> provider and URL-derived cache keys
        for group in groups {
            for stream in group.streams where stream.isUsenet {
                if let knownHash = stream.usenetKnownHash, let first = stream.usenetURLs.first {
                    permissions.insert(knownHash, origin: stream.installedServiceID)
                    aliases[first, default: []].insert(knownHash)
                }
                for nzb in stream.usenetURLs {
                    let hash = TorBoxUsenetResolver.identifier(forNzbURL: nzb)
                    permissions.insert(hash, origin: stream.installedServiceID)
                    aliases[nzb, default: []].insert(hash)
                }
            }
        }
        permissions.restrictUsenetAliases(aliases)
        if !lastUsenetAccess.isCurrent || lastUsenetAccess.origins != permissions.origins {
            lastUsenetQueried.removeAll()
            lastUsenetAliases.removeAll()
            cachedUsenetURLs.removeAll()
        } else if lastUsenetAccess.allowed != permissions.allowed || aliases != lastUsenetAliases {
            let changed = cachedUsenetURLs.filter { url in
                guard let keys = aliases[url], keys == lastUsenetAliases[url] else { return true }
                return keys.contains { lastUsenetAccess.allowed[$0] != permissions.allowed[$0] }
            }
            if !changed.isEmpty {
                cachedUsenetURLs.subtract(changed)
                lastUsenetQueried.removeAll()
            }
        }
        guard !aliases.isEmpty else { return }
        let urls = Set(aliases.keys)
        guard urls != lastUsenetQueried || lastUsenetQueriedCapture != capture
                || lastUsenetAccess != permissions || lastUsenetAliases != aliases else { return }
        usenetTask = Task { [weak self] in
            let outcome = await DebridCoordinator.shared.usenetCacheCheck(permissions: permissions)
            guard !Task.isCancelled, let self, permissions.isCurrent,
                  self.usenetGeneration == generation,
                  CredentialScopeRegistry.shared.isCurrent(capture) else { return }
            guard case let .success(cachedMD5s) = outcome else { return }
            self.lastUsenetAccess = permissions
            self.lastUsenetAliases = aliases
            self.lastUsenetQueried = urls
            self.lastUsenetQueriedCapture = capture
            self.cachedUsenetURLs = Set(aliases.compactMap { url, keys in
                keys.isDisjoint(with: cachedMD5s) ? nil : url
            })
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
    /// Decode the same transfer and readiness fields used for regular playback.
    private struct LibraryRow: Decodable {
        let transfer: Item
        let name: String?
        let size: Int64?
        let createdAt: String?

        enum CodingKeys: String, CodingKey {
            case name, size
            case createdAt = "created_at"
        }
        init(from decoder: Decoder) throws {
            transfer = try Item(from: decoder)
            let fields = try decoder.container(keyedBy: CodingKeys.self)
            name = try fields.decodeIfPresent(String.self, forKey: .name)
            size = try fields.decodeIfPresent(Int64.self, forKey: .size)
            createdAt = try fields.decodeIfPresent(String.self, forKey: .createdAt)
        }
    }

    private struct LibraryMatch: Equatable {
        let transfer: Int
        let id: Int
        let file: CloudSourceFile
    }

    private func libraryMatch(_ item: Item, episode: DebridEpisode?) -> LibraryMatch? {
        guard item.ready, item.id > 0, let hash = item.hash, let raw = item.files?.rows,
              (1...512).contains(raw.count) else { return nil }
        var ids = Set<Int>()
        var files: [DebridFile] = []
        for row in raw {
            guard row.id >= 0, ids.insert(row.id).inserted, let path = row.name, path.utf8.count <= 1024,
                  !path.contains("\\"), let leaf = path.split(separator: "/", omittingEmptySubsequences: false).last,
                  !leaf.isEmpty, row.shortName.map({ $0.utf8.elementsEqual(leaf.utf8) }) != false,
                  let size = row.size, size >= 0 else { return nil }
            files.append(DebridFile(id: row.id, name: path, shortName: String(leaf), size: size, mimetype: row.mimetype))
        }
        guard let pick = DebridResolve.verifiedFile(files, episode: episode, deliberatePlay: true),
              files.filter({ $0.shortName == pick.shortName }).count == 1,
              let file = CloudSourceFile(hash: hash, filename: pick.shortName, bytes: pick.size) else { return nil }
        return LibraryMatch(transfer: item.id, id: pick.id, file: file)
    }

    /// A comparison only reads mylist. No add-on metadata is sent and no playback link is minted.
    private func readLibrary<T: Decodable>(_ id: Int? = nil) async throws -> T {
        let suffix = id.map { "id=\($0)&" } ?? ""
        guard let url = URL(string: "\(Self.base)/mylist?\(suffix)bypass_cache=true") else { throw DebridError.notReady }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 8)
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        try Task.checkCancellation()
        let (bytes, response) = try await ServiceHealthHistory.shared.debridResponse(host: url.host) { [request, session] in
            try await session.bytes(for: request)
        }
        guard (response as? HTTPURLResponse)?.statusCode == 200,
              response.expectedContentLength <= 1_048_576 else { throw DebridError.notReady }
        var data = Data()
        for try await byte in bytes {
            guard data.count < 1_048_576 else { throw DebridError.notReady }
            data.append(byte)
        }
        try Task.checkCancellation()
        try VortxNativeBootstrapArchive.requireUnambiguousJSON(data)
        let envelope = try JSONDecoder().decode(Envelope<T>.self, from: data)
        guard envelope.success, let value = envelope.data else { throw DebridError.notReady }
        return value
    }

    func matchingLibraryFiles(_ requested: [CloudSourceFile], episode: DebridEpisode?,
                              current: @Sendable () async -> Bool) async throws -> Set<CloudSourceFile> {
        guard (1...CloudSourceOrder.rowLimit).contains(requested.count), await current() else {
            throw DebridError.sessionChanged
        }
        let list: [Item] = try await readLibrary()
        guard list.count <= 1000, await current() else { throw DebridError.notReady }
        let grouped = Dictionary(grouping: list) { $0.hash?.lowercased() }
        let counts = list.reduce(into: [Int: Int]()) { $0[$1.id, default: 0] += 1 }
        let targets = Set(requested)
        var checked = 0
        var seen = Set<String>()
        var matches = Set<CloudSourceFile>()
        for target in requested where seen.insert(target.hash).inserted {
            guard let rows = grouped[target.hash], rows.count == 1, let row = rows.first, counts[row.id] == 1,
                  let match = libraryMatch(row, episode: episode), targets.contains(match.file) else { continue }
            guard await current() else { throw DebridError.sessionChanged }
            let fresh: Item = try await readLibrary(match.transfer)
            guard await current() else { throw DebridError.sessionChanged }
            if libraryMatch(fresh, episode: episode) == match { matches.insert(match.file) }
            checked += 1
            if checked == CloudSourceOrder.fileLimit { break }
        }
        return matches
    }

    private static func librarySize(_ files: [DebridFile]) -> Int64 {
        var total: Int64 = 0
        for file in files {
            let (sum, overflow) = total.addingReportingOverflow(file.size)
            guard !overflow, file.size >= 0 else { return 0 }
            total = sum
        }
        return total
    }

    func listCloudLibrary(offset: Int, folder: String?) async throws -> DebridLibraryItem.Batch {
        guard let url = URL(string: "\(Self.base)/mylist?bypass_cache=true") else { throw DebridError.notReady }
        let env: Envelope<[LibraryRow]> = try await get(url)
        guard env.success, let rows = env.data else { throw DebridError.notReady }
        let counts = rows.reduce(into: [Int: Int]()) { $0[$1.transfer.id, default: 0] += 1 }
        let items = rows.compactMap { row -> DebridLibraryItem? in
            let transfer = row.transfer
            guard transfer.id > 0, counts[transfer.id] == 1, transfer.ready,
                  let hash = transfer.hash, hash.utf8.count == 40,
                  hash.allSatisfy({ $0.isASCII && $0.isHexDigit }) else { return nil }
            let files = (transfer.files?.rows ?? []).map(file(from:))
            guard let pick = DebridResolve.pickFile(files, episode: nil),
                  pick.isVideo, pick.id >= 0, pick.size > 0, files.filter({ $0.id == pick.id }).count == 1 else { return nil }
            let name = (row.name?.isEmpty == false) ? row.name! : pick.shortName
            return DebridLibraryItem(
                id: "\(service.rawValue):\(transfer.id)",
                service: service,
                name: name.isEmpty ? "Untitled" : name,
                size: row.size ?? Self.librarySize(files),
                added: DebridDate.parse(iso: row.createdAt),
                providerId: String(transfer.id),
                torrent: .init(hash: hash.lowercased(), file: pick),
                restrictedLink: nil,
                directLink: nil)
        }
        return .init(items: items, rawCount: rows.count)
    }

    func resolveLibraryItem(_ item: DebridLibraryItem) async throws -> URL {
        guard item.service == service, let tid = Int(item.providerId), tid > 0,
              let selected = item.torrent else { throw DebridError.noMatchingFile }
        try Task.checkCancellation()
        guard let current = try await fetchItem(id: tid) else { throw DebridError.notCached }
        return try await playback(item: current, hash: selected.hash, fileID: selected.file.id,
                                  episode: nil, listedFile: selected.file).url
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

    func listCloudLibrary(offset: Int, folder: String?) async throws -> DebridLibraryItem.Batch {
        let limit = min(200, DebridFile.InventoryBudget.maximumRows - offset)
        guard limit > 0, let url = URL(string: "\(Self.base)/torrents?limit=\(limit)&offset=\(offset)") else {
            throw DebridError.noMatchingFile
        }
        var request = URLRequest(url: url)
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        let (rows, total): ([TorrentRow], Int?) = try await DebridResolve.decodePage(session, request, emptyArrayOn204: true)
        guard rows.count <= limit, rows.allSatisfy({ row in
            (1...256).contains(row.id.utf8.count) && row.id.utf8.allSatisfy { byte in
                (48...57).contains(byte) || (65...90).contains(byte) || (97...122).contains(byte) || byte == 45 || byte == 95
            }
        }) else { throw DebridError.noMatchingFile }
        let items = rows.compactMap { r -> DebridLibraryItem? in
            guard (r.status ?? "") == "downloaded" else { return nil }
            return DebridLibraryItem(
                id: "\(service.rawValue):\(r.id)",
                service: service,
                name: (r.filename?.isEmpty == false) ? r.filename! : "Untitled",
                size: r.bytes ?? 0,
                added: DebridDate.parse(iso: r.added),
                providerId: r.id,
                torrent: nil,
                restrictedLink: nil,
                directLink: nil)
        }
        let more = total.map { offset + rows.count < $0 } ?? (rows.count == limit)
        return .init(items: items, rawCount: rows.count, transferIDs: rows.map(\.id), more: more)
    }

    func resolveLibraryItem(_ item: DebridLibraryItem) async throws -> URL {
        // A multi-file selection can yield just one archive. Redeem a file link only
        // when the selected members still align one-to-one with this transfer's links.
        guard item.service == service, !item.providerId.isEmpty else { throw DebridError.noMatchingFile }
        let info: Info = try await get("\(Self.base)/torrents/info/\(item.providerId)")
        guard let links = info.links, !links.isEmpty else { throw DebridError.notReady }
        let selected = (info.files?.rows ?? []).filter { $0.selected == 1 }
        guard info.id == item.providerId, info.status == "downloaded", links.count == selected.count,
              Set(links).count == links.count, links.allSatisfy({ !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty })
        else { throw DebridError.noMatchingFile }
        let dfiles = selected.enumerated().map { idx, f -> DebridFile in
            DebridFile(id: idx, name: f.path, shortName: (f.path as NSString).lastPathComponent, size: f.bytes, mimetype: nil)
        }
        guard let pick = DebridResolve.pickFile(dfiles, episode: nil), links.indices.contains(pick.id) else {
            throw DebridError.noMatchingFile
        }
        try await DebridResolve.validateContinuation()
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

    func listCloudLibrary(offset: Int, folder: String?) async throws -> DebridLibraryItem.Batch {
        let env: StatusListEnv = try await get(authed("/magnet/status", []))
        guard env.status == "success", let magnets = env.data?.magnets else { throw DebridError.notReady }
        let items = magnets.compactMap { m -> DebridLibraryItem? in
            guard m.statusCode == 4 else { return nil }   // 4 = Ready
            let links = m.links ?? []
            let dfiles = links.enumerated().map { idx, l -> DebridFile in
                let n = l.filename ?? ""
                return DebridFile(id: idx, name: n, shortName: (n as NSString).lastPathComponent, size: l.size ?? 0, mimetype: nil)
            }
            guard let pick = DebridResolve.pickFile(dfiles, episode: nil), links.indices.contains(pick.id) else { return nil }
            let name = (m.filename?.isEmpty == false) ? m.filename!
                : (pick.shortName.isEmpty ? "Untitled" : pick.shortName)
            // A provider can omit the aggregate or supply an unrepresentable sum.
            var total: Int64 = 0
            if m.size == nil {
                for link in links {
                    let bytes = link.size ?? 0
                    guard bytes >= 0, bytes <= Int64.max - total else { total = 0; break }
                    total += bytes
                }
            }
            let magnet = m.id.flatMap { $0 > 0 ? "magnet:\($0)" : nil }
            let id = magnet ?? "link:" + Data(SHA256.hash(data: Data(links[pick.id].link.utf8))).base64EncodedString()
            return DebridLibraryItem(
                id: "\(service.rawValue):\(id)",
                service: service,
                name: name,
                size: m.size ?? total,
                added: m.uploadDate.map { Date(timeIntervalSince1970: TimeInterval($0)) },
                providerId: String(m.id ?? 0),
                torrent: nil,
                restrictedLink: links[pick.id].link,
                directLink: nil)
        }
        return .init(items: items, rawCount: magnets.count)
    }

    func resolveLibraryItem(_ item: DebridLibraryItem) async throws -> URL {
        guard let restricted = item.restrictedLink else { throw DebridError.noMatchingFile }
        let un: Env<UnlockData> = try await get(authed("/link/unlock", [URLQueryItem(name: "link", value: restricted)]))
        guard let s = un.data?.link else { throw DebridError.providerError("unlock") }
        return try await DebridPublicURLPolicy.playbackURL(from: s, failure: DebridError.providerError("unlock"))
    }
}

extension PremiumizeResolver {
    /// `/folder/list` returns one directory with the cloud files, each already carrying a direct `stream_link` / `link`.
    private struct FolderList: Decodable {
        let status: String
        let folder_id: String?
        let content: [Entry]?
        struct Entry: Decodable {
            let id: String?
            let name: String?
            let type: String?
            let size: Int64?
            let createdAt: Int?
            let link: String?
            let streamLink: String?
            var keys: Set<String> {
                var keys = Set<String>()
                if let id, !id.isEmpty { keys.insert("id:" + id) }
                for value in [link, streamLink].compactMap({ $0 }) where !value.isEmpty {
                    keys.insert("url:" + value.prefix { $0 != "#" })
                }
                return keys
            }
            enum CodingKeys: String, CodingKey {
                case id, name, type, size, link
                case createdAt = "created_at"
                case streamLink = "stream_link"
            }
        }
    }

    func listCloudLibrary(offset: Int, folder: String?) async throws -> DebridLibraryItem.Batch {
        var components = URLComponents(string: Self.base + "/folder/list")
        var query = [URLQueryItem(name: "apikey", value: apiKey)]
        if let folder { query.append(.init(name: "id", value: folder)) }
        components?.queryItems = query
        let encoded = components?.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        components?.percentEncodedQuery = encoded
        guard let url = components?.url else { throw DebridError.noMatchingFile }
        let list: FolderList = try await DebridHTTP.decode(session, URLRequest(url: url))
        guard list.status == "success", let contents = list.content,
              contents.count <= DebridFile.InventoryBudget.maximumRows,
              folder == nil || list.folder_id == folder else { throw DebridError.noMatchingFile }
        var seen = Set<String>(), duplicates = Set<String>()
        for entry in contents {
            for key in entry.keys where !seen.insert(key).inserted { duplicates.insert(key) }
        }
        var folders: [DebridLibraryItem.Folder] = []
        let items = contents.compactMap { e -> DebridLibraryItem? in
            guard duplicates.isDisjoint(with: e.keys) else { return nil }
            let name = (e.name?.isEmpty == false) ? e.name! : "Untitled"
            if e.type == "folder" {
                if let id = e.id, !id.isEmpty { folders.append(.init(id: id, name: name)) }
                return nil
            }
            guard e.type == "file", let direct = e.streamLink ?? e.link, !direct.isEmpty else { return nil }
            // Video files only: reuse DebridFile.isVideo (extension / mimetype heuristic).
            let looksVideo = DebridFile(id: 0, name: name, shortName: (name as NSString).lastPathComponent,
                                        size: 0, mimetype: nil).isVideo
            guard looksVideo || e.streamLink != nil else { return nil }
            let id = e.id.flatMap { $0.isEmpty ? nil : "file:" + $0 }
                ?? "link:" + Data(SHA256.hash(data: Data(direct.utf8))).base64EncodedString()
            return DebridLibraryItem(
                id: "\(service.rawValue):\(id)",
                service: service,
                name: name,
                size: e.size ?? 0,
                added: e.createdAt.map { Date(timeIntervalSince1970: TimeInterval($0)) },
                providerId: e.id ?? "",
                torrent: nil,
                restrictedLink: nil,
                directLink: direct)
        }
        return .init(items: items, rawCount: contents.count, folders: folders, folderID: list.folder_id)
    }

    func resolveLibraryItem(_ item: DebridLibraryItem) async throws -> URL {
        guard let s = item.directLink else { throw DebridError.providerError("no link") }
        return try await DebridPublicURLPolicy.playbackURL(from: s, failure: DebridError.providerError("no link"))
    }
}

// MARK: - Coordinator: cloud library aggregate

extension DebridCoordinator {
    private func accepts(_ listing: DebridLibraryItem.Listing) async -> Bool {
        guard !Task.isCancelled, await listing.isCurrent else { return false }
        return !Task.isCancelled && isCurrent(listing.owner, revision: listing.revision)
    }

    /// Read-only comparison, explicitly requested from an open source list. A known attribution
    /// takes precedence over the default route exactly as it does for a manual source selection.
    func compareLibraryFiles(_ requested: [CloudSourceFile], attributed: Set<String>, episode: DebridEpisode?,
                             listing: DebridLibraryItem.Listing,
                             current: @escaping @Sendable () async -> Bool) async throws -> Set<CloudSourceFile> {
        guard (1...CloudSourceOrder.rowLimit).contains(requested.count),
              await current(), await listing.isCurrent else { throw DebridError.sessionChanged }
        await warmIfNeeded()
        if latestCredentialRevision < listing.revision, await listing.isCurrent {
            await reload(snapshot: DebridKeys.shared.credentialSnapshot)
        }
        guard await accepts(listing), let resolver = resolvers[.torBox] as? TorBoxResolver else {
            throw DebridError.sessionChanged
        }
        func eligible(_ file: CloudSourceFile) -> Bool {
            // A global cache check can replace confirmedProviders on behalf of another screen.
            // Without this list's attribution only a sole resolver gives a stable route.
            attributed.contains(file.hash) ||
                (resolvers.count == 1 && pick(confirmedProviders[file.hash])?.service == .torBox)
        }
        let inputs = requested.filter(eligible)
        guard !inputs.isEmpty else { return [] }
        let matches = try await runProvider(capture: listing.owner, revision: listing.revision) {
            try await resolver.matchingLibraryFiles(inputs, episode: episode) {
                guard await current() else { return false }
                return await self.accepts(listing)
            }
        }
        guard await current(), await accepts(listing) else { throw DebridError.sessionChanged }
        return matches.filter(eligible)
    }

    /// Load one page per configured service. A provider failure never hides the other listings.
    func cloudLibrary() async -> [DebridService: DebridLibraryItem.Page] {
        let listing = await DebridLibraryItem.Listing.capture()
        await warmIfNeeded()
        if latestCredentialRevision < listing.revision, await listing.isCurrent {
            await reload(snapshot: DebridKeys.shared.credentialSnapshot)
        }
        guard await accepts(listing), !resolvers.isEmpty else { return [:] }
        let result = await withTaskGroup(of: DebridLibraryItem.Page?.self) { group in
            for service in resolvers.keys {
                group.addTask {
                    await self.browseCloud(.init(service: service, listing: listing), .start)
                }
            }
            var out: [DebridService: DebridLibraryItem.Page] = [:]
            for await result in group {
                guard let page = result, page.more || page.problem != nil ||
                        !page.items.isEmpty || !page.folders.isEmpty else { continue }
                out[page.service] = page
            }
            return out
        }
        return await accepts(listing) ? result : [:]
    }

    func browseCloud(_ page: DebridLibraryItem.Page, _ step: DebridLibraryItem.Step) async -> DebridLibraryItem.Page? {
        let listing = page.listing
        guard let path = page.destination(step), await accepts(listing),
              let resolver = resolvers[page.service] else { return nil }
        let offset = step == .next ? page.rawCount : 0
        do {
            let result = try await runProvider(capture: listing.owner, revision: listing.revision) {
                guard await self.accepts(listing) else { throw DebridError.sessionChanged }
                let batch = try await resolver.listCloudLibrary(offset: offset, folder: path.last?.id)
                try Task.checkCancellation()
                return page.applying(batch, at: path, append: step == .next)
            }
            return await accepts(listing) ? result : nil
        } catch {
            return await accepts(listing) ? page.failed(step, error: error) : nil
        }
    }

    /// Resolve a chosen library item to a direct, streamable URL through its own provider's resolver.
    /// Throws `.noKey` when that provider is no longer configured; other `DebridError`s when the file is gone.
    func resolveLibraryItem(_ item: DebridLibraryItem) async throws -> URL {
        guard let listing = item.listing, await accepts(listing) else { throw DebridError.sessionChanged }
        guard let resolver = resolvers[item.service] else { throw DebridError.noKey }
        let result = try await runProvider(capture: listing.owner, revision: listing.revision) {
            guard await self.accepts(listing) else { throw DebridError.sessionChanged }
            return try await DebridResolve.$continuingOwner.withValue({
                await self.accepts(listing)
            }) {
                try await resolver.resolveLibraryItem(item)
            }
        }
        guard await accepts(listing) else { throw DebridError.sessionChanged }
        return result
    }
}
