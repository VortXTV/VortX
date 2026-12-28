import Foundation
import Combine

/// DIRECT NZB INDEXERS (Apple) — saved Newznab endpoint configurations.
///
/// NZBGeek (or any Newznab-compatible indexer) is queried DIRECTLY from the device and its results are
/// merged into the ordinary movie/episode source list (and auto-next), never into a separate download
/// flow. Playback reuses the existing `CoreStream` usenet resolution (nzbUrl → DebridResolver /
/// built-in usenet engine) unchanged.
///
/// SECURITY MODEL
///   * The whole configuration (version + id + name + endpoint + enabled) lives ONLY in the Keychain
///     (`Keychain.string` / `Keychain.set`, the platform secure backend). It is never written to
///     UserDefaults, so `SettingsBackup` (which captures only the UserDefaults domain) can never sync
///     or export it — same construction as the debrid keys.
///   * Configuration and API keys are committed together in one secure document, never in backups.
///   * Scope includes the VortX credential owner and a captured profile identity. A delayed editor or
///     search cannot switch its destination when the active profile changes.
///   * The stored document is versioned (`version` field); an unknown future version decodes to nil
///     rather than being misinterpreted.

// MARK: - Model

enum NZBSearchMode: String, Codable, CaseIterable, Sendable {
    case auto, id, title, both
}

/// Only the operations explicitly advertised by this indexer's successful connection test.
struct NZBSearchSupport: Codable, Equatable, Sendable {
    var title = false
    var movieID = false
    var episodeID = false

    func permits(_ mode: NZBSearchMode) -> Bool {
        switch mode {
        case .auto: true
        case .id: movieID || episodeID
        case .title: title
        case .both: title && (movieID || episodeID)
        }
    }
}

struct NZBSearchPlan: Codable, Equatable, Sendable {
    let mode: NZBSearchMode
    let support: NZBSearchSupport
}

/// Public metadata for one saved Newznab indexer; API keys are held separately inside the secure blob.
struct NZBIndexerConfig: Identifiable, Equatable, Sendable, Codable {
    /// Opaque stable id (UUID string). Used as the stream-group identity (`nzbindexer:<id>`) so the
    /// source list NEVER keys a group by its credential-bearing endpoint URL.
    let id: String
    var name: String
    /// HTTPS Newznab endpoint base, e.g. `https://api.nzbgeek.info/api`. Validated by
    /// `NZBIndexerEndpointPolicy` before it can be saved.
    var endpoint: String
    var enabled: Bool
    // Missing in older documents. Auto always keeps the original per-platform search policy.
    var searchPlan: NZBSearchPlan?

    init(id: String = UUID().uuidString, name: String, endpoint: String, enabled: Bool = true) {
        self.id = id
        self.name = name
        self.endpoint = endpoint
        self.enabled = enabled
    }

    /// Log/diagnostic-safe rendering: endpoint HOST only, never the full URL (query strings on a
    /// Newznab endpoint can carry credentials) and never the API key.
    var redactedDescription: String { "NZBIndexer(\(id)) name=\(name) host=\(NZBIndexerEndpointPolicy.hostOnly(endpoint) ?? "?") enabled=\(enabled)" }
}

// MARK: - Endpoint policy

/// Endpoint validation: HTTPS only, no userinfo, no fragment, real host. These are the only endpoints
/// whose responses we hand to the usenet resolver, so the transport must be TLS and unambiguous.
enum NZBIndexerEndpointPolicy {
    enum EndpointError: Equatable, Error {
        case notHTTPS
        case hasUserInfo
        case hasFragment
        case missingHost
        case malformed
    }

    /// Accepts what an indexer's own site shows: a bare address (`drunkenslug.com`) gains `https://`.
    static func validate(_ raw: String) -> Result<URL, EndpointError> {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let withScheme = trimmed.contains("://") ? trimmed : "https://" + trimmed
        guard let url = URL(string: withScheme) else {
            return .failure(.malformed)
        }
        return validate(url)
    }

    /// The success value is the Newznab API URL itself: a site address with no path gets the standard
    /// `/api` path every Newznab indexer serves (the default Sonarr/Prowlarr/AIOStreams apply). Without it
    /// `https://drunkenslug.com` queried the indexer's homepage and silently returned no results.
    static func validate(_ url: URL) -> Result<URL, EndpointError> {
        guard url.scheme?.lowercased() == "https" else { return .failure(.notHTTPS) }
        guard url.user == nil, url.password == nil else { return .failure(.hasUserInfo) }
        guard url.fragment == nil else { return .failure(.hasFragment) }
        guard let host = url.host(percentEncoded: false)?.lowercased(), !host.isEmpty else {
            return .failure(.missingHost)
        }
        guard url.path.isEmpty || url.path == "/",
              var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return .success(url) }
        components.path = "/api"
        return .success(components.url ?? url)
    }

    /// Host-only rendering for logs. nil when unparseable.
    static func hostOnly(_ raw: String) -> String? {
        URLComponents(string: raw)?.host
    }
}

// MARK: - Keychain document

/// The persisted, versioned, Keychain-only metadata document (NO API KEYS).
struct NZBIndexerStoreDocument: Codable, Equatable, Sendable {
    static let currentVersion = 1

    let version: Int
    var revision: Int          // bumps on every mutation; keys the search-result cache
    var indexers: [NZBIndexerConfig]

    init(version: Int = NZBIndexerStoreDocument.currentVersion, revision: Int = 1, indexers: [NZBIndexerConfig] = []) {
        self.version = version
        self.revision = revision
        self.indexers = indexers
    }

    var enabled: [NZBIndexerConfig] { indexers.filter(\.enabled) }
}

private struct NZBIndexerSecureDocument: Codable, Sendable {
    let document: NZBIndexerStoreDocument
    var keys: [String: String]
}

// MARK: - Store (Keychain-only, owner-scoped)

/// One atomic Keychain document per captured VortX owner and profile, outside backup/sync defaults.
@MainActor enum NZBIndexerStore {
    static let metadataAccountPrefix = "vortx.nzbindexer.v1."
    struct Scope: Sendable, Equatable {
        let capture: CredentialScopeRegistry.Capture
        let profileID: UUID
        var identity: String { capture.namespace + "." + String(capture.generation) + "." + profileID.uuidString }
    }
    static func captureScope() -> Scope {
        Scope(capture: CredentialScopeRegistry.shared.capture(),
              profileID: ProfileStore.shared.activeID ?? UserProfile.ownerID)
    }
    static func isCurrent(_ scope: Scope) -> Bool {
        CredentialScopeRegistry.shared.isCurrent(scope.capture)
            && scope.profileID == (ProfileStore.shared.activeID ?? UserProfile.ownerID)
    }
    static func metadataAccount(_ scope: Scope) -> String {
        metadataAccountPrefix + scope.capture.namespace + "." + scope.profileID.uuidString
    }

    private enum ReadError: Error { case unavailable, invalid, stale }
    private static func validText(_ value: String, maximum: Int) -> Bool {
        !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && value.utf8.count <= maximum && value.rangeOfCharacter(from: .controlCharacters) == nil
    }
    private static func valid(_ secure: NZBIndexerSecureDocument) -> Bool {
        let doc = secure.document
        return doc.version == NZBIndexerStoreDocument.currentVersion && doc.revision > 0
            && doc.revision < Int.max && doc.indexers.count <= 8
            && Set(doc.indexers.map(\.id)).count == doc.indexers.count
            && doc.indexers.allSatisfy {
                validText($0.id, maximum: 128) && validText($0.name, maximum: 100)
                && $0.endpoint.utf8.count <= 4096
                && ($0.searchPlan.map { $0.support.permits($0.mode) } ?? true)
                && (try? NZBIndexerEndpointPolicy.validate($0.endpoint).get()) != nil
                && secure.keys[$0.id].map { validText($0, maximum: 4096) } == true
            }
    }
    private static func read(_ scope: Scope) throws -> NZBIndexerSecureDocument {
        guard isCurrent(scope) else { throw ReadError.stale }
        switch Keychain.confirmedString(metadataAccount(scope)) {
        case .missing: return NZBIndexerSecureDocument(document: .init(), keys: [:])
        case .failure: throw ReadError.unavailable
        case .value(let raw):
            guard raw.utf8.count <= 128 * 1024,
                  let secure = try? JSONDecoder().decode(NZBIndexerSecureDocument.self, from: Data(raw.utf8)),
                  valid(secure) else { throw ReadError.invalid }
            return secure
        }
    }

    // Display may show an empty list with readError, but mutations always read throwing and never
    // replace a corrupt/unknown-version/unavailable document with a manufactured empty document.
    static func load(scope: Scope? = nil) -> NZBIndexerStoreDocument {
        (try? read(scope ?? captureScope()).document) ?? .init()
    }
    static func readError(scope: Scope? = nil) -> String? {
        do { _ = try read(scope ?? captureScope()); return nil }
        catch ReadError.stale { return "The active account or profile changed. Reopen this page." }
        catch ReadError.invalid { return "Saved indexer settings could not be read. They have not been replaced." }
        catch { return "Secure storage is unavailable. Your saved indexers have not been changed." }
    }
    static func isCurrent(_ scope: Scope, revision: Int) -> Bool {
        (try? read(scope).document.revision) == revision && isCurrent(scope)
    }
    static func apiKey(for indexerID: String, scope: Scope? = nil, expectedRevision: Int? = nil) -> String? {
        guard let secure = try? read(scope ?? captureScope()),
              expectedRevision == nil || secure.document.revision == expectedRevision else { return nil }
        return secure.keys[indexerID]
    }
    @discardableResult
    static func save(_ config: NZBIndexerConfig, apiKey: String?, scope: Scope? = nil, expectedRevision: Int? = nil) -> NZBIndexerStoreDocument? {
        let scope = scope ?? captureScope()
        guard var secure = try? read(scope),
              expectedRevision == nil || secure.document.revision == expectedRevision,
              let endpoint = try? NZBIndexerEndpointPolicy.validate(config.endpoint).get(),
              validText(config.id, maximum: 128), validText(config.name, maximum: 100) else { return nil }
        var next = config
        next.name = next.name.trimmingCharacters(in: .whitespacesAndNewlines)
        next.endpoint = endpoint.absoluteString
        var doc = secure.document
        if let old = doc.indexers.first(where: { $0.id == next.id }),
           (apiKey ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            guard let saved = try? NZBIndexerEndpointPolicy.validate(old.endpoint).get(),
                  saved.host?.lowercased() == endpoint.host?.lowercased(),
                  (saved.port ?? 443) == (endpoint.port ?? 443) else { return nil }
        }
        if let i = doc.indexers.firstIndex(where: { $0.id == next.id }) { doc.indexers[i] = next }
        else { guard doc.indexers.count < 8 else { return nil }; doc.indexers.append(next) }
        // Blank on edit retains the key; a new indexer cannot be saved without one.
        if let key = apiKey?.trimmingCharacters(in: .whitespacesAndNewlines), !key.isEmpty {
            secure.keys[next.id] = key
        }
        guard doc.revision < Int.max - 1 else { return nil }
        doc.revision += 1
        return persist(doc, keys: secure.keys, scope: scope) ? doc : nil
    }
    @discardableResult
    static func remove(indexerID: String, scope: Scope? = nil, expectedRevision: Int? = nil) -> NZBIndexerStoreDocument? {
        let scope = scope ?? captureScope()
        guard var secure = try? read(scope),
              expectedRevision == nil || secure.document.revision == expectedRevision else { return nil }
        var doc = secure.document
        guard doc.indexers.contains(where: { $0.id == indexerID }) else { return doc }
        doc.indexers.removeAll { $0.id == indexerID }; secure.keys.removeValue(forKey: indexerID)
        guard doc.revision < Int.max - 1 else { return nil }
        doc.revision += 1
        return persist(doc, keys: secure.keys, scope: scope) ? doc : nil
    }
    private static func persist(_ doc: NZBIndexerStoreDocument, keys: [String: String], scope: Scope) -> Bool {
        let secure = NZBIndexerSecureDocument(document: doc, keys: keys)
        guard valid(secure), isCurrent(scope), let data = try? JSONEncoder().encode(secure) else { return false }
        return Keychain.set(String(decoding: data, as: UTF8.self), for: metadataAccount(scope)) == .success
    }
}

/// Only closed, numeric facts from an answer already received. Unsupported or ambiguous
/// headers stay absent. A retry time is advice, not evidence that an allowance resets then.
struct NZBQuota: Equatable, Sendable {
    let observed: Date
    let remaining: Int?
    let limit: Int?
    let reset: Date?
    let retryAfter: Date?
    let limited: Bool

    init?(response: HTTPURLResponse, at now: Date = Date()) {
        func field(_ name: String) -> String? {
            guard let value = response.value(forHTTPHeaderField: name), value.utf8.count <= 64 else { return nil }
            return value.trimmingCharacters(in: .whitespaces)
        }
        func number(_ name: String) -> Int? {
            guard let text = field(name), (1...10).contains(text.utf8.count),
                  text.utf8.allSatisfy({ (48...57).contains($0) }) else { return nil }
            return Int(text)
        }
        func validDate(_ date: Date) -> Date? {
            (0...31_622_400).contains(date.timeIntervalSince(now)) ? date : nil
        }
        // Never combine counters with a different header family's window or units.
        let relative = field("RateLimit-Remaining") != nil || field("RateLimit-Reset") != nil ||
            field("RateLimit-Limit") != nil
        let prefix = relative ? "RateLimit-" : "X-RateLimit-"
        let left = number(prefix + "Remaining")
        let total = number(prefix + "Limit").flatMap { $0 > 0 ? $0 : nil }
        let consistent = left.map { $0 <= (total ?? Int.max) } ?? true
        remaining = consistent ? left : nil
        limit = consistent ? total : nil
        reset = number(prefix + "Reset").flatMap { seconds in
            validDate(relative ? now.addingTimeInterval(Double(seconds)) : Date(timeIntervalSince1970: Double(seconds)))
        }
        limited = response.statusCode == 429
        if limited, let raw = field("Retry-After") {
            if let seconds = number("Retry-After") {
                retryAfter = validDate(now.addingTimeInterval(Double(seconds)))
            } else {
                let format = DateFormatter()
                format.locale = Locale(identifier: "en_US_POSIX")
                format.timeZone = TimeZone(secondsFromGMT: 0)
                format.dateFormat = "EEE, dd MMM yyyy HH:mm:ss 'GMT'"
                retryAfter = format.date(from: raw).flatMap(validDate)
            }
        } else { retryAfter = nil }
        observed = now
        guard limited || remaining != nil || limit != nil || reset != nil else { return nil }
    }
}

/// Preview-only field selection. No saved config, title history, or real release is an input.
struct NZBFormatPreview {
    var provider = true
    var title = true
    var description = true

    var lines: [String] {
        var result: [String] = []
        if provider { result.append(String(localized: "Example indexer")) }
        if title { result.append(String(localized: "Harbour Lights · S01E02")) }
        if description { result.append(String(localized: "1080p · HEVC · 4.2 GB")) }
        return result
    }
}

// MARK: - Automatic search activity

/// Count one logical search after fallback and deduplication. Keep only counters and the
/// original credential generation, profile, document revision and opaque saved indexer ID.
@MainActor final class NZBIndexerActivity: ObservableObject {
    static let session = NZBIndexerActivity()

    struct Counts: Equatable {
        var completed = 0
        var results = 0
        var failures = 0
        var quota: NZBQuota?

        mutating func observe(_ value: NZBQuota?) {
            guard let value, quota.map({ $0.observed <= value.observed }) ?? true else { return }
            quota = value
        }
    }
    private struct Entry {
        let scope: NZBIndexerStore.Scope
        let revision: Int
        let id: String
        var counts = Counts()
    }
    @Published private var entries: [Entry] = []

    // The store can resolve a missing selection to the device owner. Activity always needs
    // an explicit adult viewer and the account bound to this credential generation.
    static func permits(_ scope: NZBIndexerStore.Scope) -> Bool {
        let profiles = ProfileStore.shared
        let sync = VortXSyncManager.shared
        guard profiles.activeID == scope.profileID, let viewer = profiles.active, viewer.id == scope.profileID,
              !viewer.isKids, !profiles.needsPicker, profiles.pickerPresentation().pinChallenge == nil,
              sync.accountRestoreState != .restoring, sync.accountRestoreState != .failed,
              NZBIndexerStore.isCurrent(scope) else { return false }
        switch scope.capture.scope {
        case .signedOutDevice: return !sync.isSignedIn && sync.account == nil
        case .account(let id): return sync.isSignedIn && sync.account?.id == id.uuidString.lowercased()
        }
    }

    func snapshot(scope: NZBIndexerStore.Scope, revision: Int) -> [String: Counts] {
        guard Self.permits(scope) else { return [:] }
        let rows = entries.filter { $0.scope == scope && $0.revision == revision }
        guard !rows.isEmpty, NZBIndexerStore.isCurrent(scope, revision: revision) else { return [:] }
        return Dictionary(uniqueKeysWithValues: rows.map { ($0.id, $0.counts) })
    }

    func record(scope: NZBIndexerStore.Scope, revision: Int, id: String, results: Int?,
                isCurrent: @MainActor @Sendable () -> Bool, quota: NZBQuota? = nil) {
        update(scope: scope, revision: revision, id: id, isCurrent: isCurrent) { counts in
            counts.observe(quota)
            if let results {
                counts.completed += 1
                counts.results += results
            } else {
                counts.failures += 1
            }
        }
    }

    func observe(_ quota: NZBQuota?, scope: NZBIndexerStore.Scope, revision: Int, id: String,
                 isCurrent: @MainActor @Sendable () -> Bool) {
        guard let quota else { return }
        update(scope: scope, revision: revision, id: id, isCurrent: isCurrent) { counts in
            counts.observe(quota)
        }
    }

    private func update(scope: NZBIndexerStore.Scope, revision: Int, id: String,
                        isCurrent: @MainActor @Sendable () -> Bool, change: (inout Counts) -> Void) {
        // This is the original search's lifecycle and document check, run again after the response.
        guard !Task.isCancelled, isCurrent(), Self.permits(scope) else { return }
        var updated = entries
        var entry: Entry
        if let i = updated.firstIndex(where: { $0.scope == scope && $0.revision == revision && $0.id == id }) {
            entry = updated.remove(at: i)
        } else {
            entry = Entry(scope: scope, revision: revision, id: id)
        }
        change(&entry.counts)
        if updated.count >= 128 { updated.removeFirst() }
        updated.append(entry)
        entries = updated
    }
}
