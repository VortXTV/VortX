import Foundation
import CryptoKit

/// A chooser can retain the opaque route. Each decoder opens its own short-lived
/// local file and only that file can request bytes from its pinned server.
@MainActor
final class PlexMultipartGrant {
    private static var routes: [URL: PlexMultipartGrant] = [:]
    private struct Version: Hashable {
        let server: UUID
        let key: String
        let owner: MediaServerOwner
    }
    private static var issued: UInt64 = 0
    private static var active: Set<UInt64> = []
    private static var newest: [Version: UInt64] = [:]

    /// Keep ordering receipts only while an earlier metadata or DNS lookup could still return.
    static func beginLookup() -> UInt64 {
        issued &+= 1
        active.insert(issued)
        return issued
    }

    static func finishLookup(_ serial: UInt64) {
        active.remove(serial)
        if let first = active.min() { newest = newest.filter { $0.value >= first } }
        else { newest.removeAll() }
    }

    /// A later single, incomplete or contradictory declaration also supersedes a split.
    static func observe(_ result: MediaServerMatches, server: UUID, owner: MediaServerOwner, serial: UInt64) {
        for (item, versions) in result.declarations {
            for media in versions.keys {
                let key = "plex|\(item)|\(media)"
                let version = Version(server: server, key: key, owner: owner)
                guard (newest[version] ?? 0) <= serial else { continue }
                newest[version] = serial
                let digest = result.hits.first { $0.editionKey == key }?.multipart?.digest
                for old in routes.values where old.server == server && old.owner == owner && old.editionKey == key {
                    if old.edition.digest != digest { old.retired = true }
                }
            }
        }
    }

    static func accepts(_ hit: MediaServerHit, owner: MediaServerOwner, serial: UInt64) -> Bool {
        hit.kind != .plex || newest[Version(server: hit.serverId, key: hit.editionKey, owner: owner)] == serial
    }

    let edition: PlexMultipart
    private let server: UUID
    private let editionKey: String
    private let owner: MediaServerOwner
    private let login: SHA256.Digest
    private let files: [PinnedHTTPClient.LinkedServerFile]
    private let expires = Date().addingTimeInterval(6 * 3600)
    private var retired = false
    private var validators: [Int: String] = [:]

    private init(_ edition: PlexMultipart, key: String, config: MediaServerConfig,
                 owner: MediaServerOwner, files: [PinnedHTTPClient.LinkedServerFile]) {
        self.edition = edition
        self.editionKey = key
        self.files = files
        self.owner = owner
        self.server = config.id
        self.login = SHA256.hash(data: Data(config.apiKey.utf8))
    }

    static func register(_ hit: MediaServerHit, config: MediaServerConfig, owner: MediaServerOwner, serial: UInt64) async -> URL? {
        guard accepts(hit, owner: owner, serial: serial), let edition = hit.multipart, hit.kind == .plex, config.kind == .plex, hit.serverId == config.id,
              hit.editionDigest == edition.digest, hit.streamURL.scheme == "vortx-plex", owner.allows(config.id),
              config.urls.compactMap(MediaServerResolve.normalizedBase).contains(edition.base),
              let files = try? await PinnedHTTPClient.plexFiles(base: edition.base, keys: edition.segments.map(\.key)),
              owner.allows(config.id), !Task.isCancelled,
              (try? await CommunityStreamGateway.shared.prepareLinkedFile()) != nil else { return nil }
        let grant = PlexMultipartGrant(edition, key: hit.editionKey, config: config, owner: owner, files: files)
        guard grant.credential != nil, !Task.isCancelled, accepts(hit, owner: owner, serial: serial) else { return nil }
        routes = routes.filter { !$0.value.retired && $0.value.owner == owner && $0.value.expires > Date() }
        if routes.count >= 128, let oldest = routes.min(by: { $0.value.expires < $1.value.expires }) {
            oldest.value.retired = true
            routes.removeValue(forKey: oldest.key)
        }
        routes[hit.streamURL] = grant
        return hit.streamURL
    }

    static func resolve(_ route: URL) -> PlexMultipartGrant? {
        guard let grant = routes[route], grant.current else { return nil }
        return grant
    }

    static func admits(_ route: URL, server: UUID, digest: String?) -> Bool {
        guard route.scheme == "vortx-plex" else { return CommunityStreamGateway.shared.isCurrentJellyfinRoute(route) }
        guard let grant = resolve(route) else { return false }
        return grant.server == server && grant.edition.digest == digest
    }

    private var credential: String? {
        guard current, let token = MediaServerStore.shared.token(for: server),
              SHA256.hash(data: Data(token.utf8)) == login else { retired = true; return nil }
        return token
    }
    // Credential changes rotate the owner's revision. Consult Keychain at file and request
    // admission, then check that revision at each response block without a disk read per packet.
    var current: Bool { !retired && Date() < expires && owner.allows(server) }

    func open(_ index: Int) -> Lease? {
        guard credential != nil, files.indices.contains(index), !Task.isCancelled else { return nil }
        return Lease(grant: self, file: files[index], index: index)
    }

    private func validate(_ head: PinnedHTTPClient.ResponseHead, range: String?, index: Int) throws -> PinnedHTTPClient.ResponseHead {
        let total = edition.segments[index].bytes
        let fields = head.headers
        let type = (fields["content-type"] ?? "application/octet-stream").lowercased()
            .split(separator: ";").first.map(String.init) ?? ""
        let marker = fields["etag"] ?? ""
        guard Self.matches(status: head.statusCode, fields: fields, range: range, total: total),
              type == "application/octet-stream" || type.range(of: #"\Avideo/[a-z0-9.+-]+\z"#, options: .regularExpression) != nil,
              fields["content-encoding"]?.lowercased() ?? "identity" == "identity",
              validators[index].map({ $0 == marker }) ?? true else {
            retired = true
            if head.statusCode == 401 { owner.expired(server) }
            throw CommunityStreamGateway.Failure.invalidStream
        }
        validators[index] = marker
        var safe = fields.filter { ["content-length", "content-range", "accept-ranges"].contains($0.key) }
        safe["content-type"] = type
        safe["cache-control"] = "no-store"
        return .init(statusCode: head.statusCode, headers: safe)
    }

    static func matches(status: Int, fields: [String: String], range: String?, total: Int64) -> Bool {
        guard total > 0, let length = fields["content-length"].flatMap(Int64.init), length > 0 else { return false }
        guard let range else { return status == 200 && fields["content-range"] == nil && length == total }
        let bounds = range.dropFirst(6).split(separator: "-", omittingEmptySubsequences: false)
        guard status == 206, range.hasPrefix("bytes="), bounds.count == 2 else { return false }
        let start: Int64, end: Int64
        if bounds[0].isEmpty {
            guard let suffix = Int64(bounds[1]), suffix > 0 else { return false }
            start = total - min(suffix, total)
            end = total - 1
        } else {
            guard let first = Int64(bounds[0]), first >= 0, first < total,
                  let last = bounds[1].isEmpty ? total - 1 : Int64(bounds[1]), last >= first else { return false }
            start = first
            end = min(last, total - 1)
        }
        return length == end - start + 1 && fields["content-range"] == "bytes \(start)-\(end)/\(total)"
    }

    @MainActor
    final class Lease {
        private let grant: PlexMultipartGrant
        private(set) var url: URL?
        private var closed = false

        fileprivate init?(grant: PlexMultipartGrant, file: PinnedHTTPClient.LinkedServerFile, index: Int) {
            self.grant = grant
            let reader = CommunityStreamGateway.BufferedFile { [weak self] live in
                { [weak self] request, onHead, onBody in
                    let valid: @Sendable () async -> Bool = { [weak self] in
                        guard live(), !Task.isCancelled else { return false }
                        return await self?.current == true
                    }
                    guard await valid(), let token = await self?.grant.credential else { throw CommunityStreamGateway.Failure.expired }
                    let range = request.headers["Range"]
                    try await file.stream(method: request.method, range: range, authorization: token, current: valid) { head in
                        guard await valid() else { throw CommunityStreamGateway.Failure.expired }
                        let safe = try await grant.validate(head, range: range, index: index)
                        guard await valid() else { throw CommunityStreamGateway.Failure.expired }
                        try await onHead(safe)
                    } onBody: { bytes in
                        guard await valid() else { throw CommunityStreamGateway.Failure.expired }
                        if request.method != "HEAD" { try await onBody(bytes) }
                    }
                }
            }
            url = try? CommunityStreamGateway.shared.registerBufferedFile(upstream: file.url, file: reader)
            if url == nil { return nil }
        }

        var current: Bool { !closed && grant.current }

        func close() {
            closed = true
            if let url { CommunityStreamGateway.shared.retireBufferedFile(url) }
            url = nil
        }

        deinit {
            if let url { CommunityStreamGateway.shared.retireBufferedFile(url) }
        }
    }
}
