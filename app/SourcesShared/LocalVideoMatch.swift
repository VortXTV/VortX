import CryptoKit
import Darwin
import Foundation

/// A per-viewer correction is a sidecar. It carries no file address, bookmark, download ID,
/// catalog ID, poster, source fields, progress or permission to reopen a video.
enum LocalVideoMatch {
    enum Failure: Error { case changed, storage }
    enum State { case ready, unavailable, replaced, retired, unknown }
    enum Kind: String, Codable { case download, player, picked }

    private static func digest(_ parts: String...) -> String {
        let key = parts.map { "\($0.utf8.count):\($0)" }.joined()
        return SHA256.hash(data: Data(key.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private static func validDigest(_ value: String) -> Bool {
        value.utf8.count == 64 && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    struct Target: Codable, Identifiable, Hashable {
        let id: String
        let title: String
        let season: Int?
        let episode: Int?

        init?(_ meta: PlaybackMeta) {
            guard OfflineSource.permits(meta) else { return nil }
            id = digest(meta.type, meta.libraryId, meta.videoId)
            title = meta.name.trimmingCharacters(in: .whitespacesAndNewlines)
            season = meta.season
            episode = meta.episode
            guard valid, title != meta.libraryId, title != meta.videoId else { return nil }
        }

        var valid: Bool {
            guard validDigest(id), OfflineSource.safeTitle(title), DownloadDisk.title(title) == title,
                  UUID(uuidString: title) == nil, UUID(uuidString: (title as NSString).deletingPathExtension) == nil
            else { return false }
            if let season, let episode { return season >= 0 && episode > 0 }
            return season == nil && episode == nil
        }

        var label: String {
            guard let season, let episode else { return title }
            return "\(title) · S\(season)E\(episode)"
        }
    }

    /// A reused catalog ID with conflicting names needs fresh metadata. Never merge editions
    /// by a title, or infer a numbered episode from a series-level entry.
    static func choices(_ targets: [Target]) -> [Target] {
        let grouped = Dictionary(grouping: Set(targets), by: \.id)
        let unique = grouped.values.compactMap { $0.count == 1 ? $0.first : nil }
        let labels = Dictionary(grouping: unique) { $0.label.lowercased() }
        return labels.values.compactMap { $0.count == 1 ? $0.first : nil }.sorted {
            let order = $0.label.localizedStandardCompare($1.label)
            return order == .orderedSame ? $0.id < $1.id : order == .orderedAscending
        }
    }

    /// Only an exact, unique stem merits a hint. Even a hint requires explicit confirmation.
    static func suggestion(_ stem: String, in targets: [Target]) -> Target? {
        guard stem.utf8.count <= 512 else { return nil }
        func normal(_ value: String) -> String {
            value.lowercased().split(whereSeparator: { $0 == "." || $0 == "_" || $0 == " " }).joined(separator: " ")
        }
        let query = normal(stem)
        let found = targets.filter { item in
            var value = normal(item.title)
            if let season = item.season, let episode = item.episode {
                value += String(format: " s%02llde%02lld", Int64(season), Int64(episode))
            }
            return value == query
        }
        return found.count == 1 ? found.first : nil
    }

    struct Pin: Codable, Identifiable, Equatable {
        let id: String
        let kind: Kind
        let fingerprint: String
        let bytes: Int64

        private static func signature(_ file: DownloadDisk.Identity) -> String {
            digest(String(file.device), String(file.inode), String(file.created), String(file.birthNanos),
                   String(file.modified), String(file.nanos), String(file.bytes))
        }

        init(picked handle: DownloadDisk.Local) {
            let file = DownloadDisk.Identity(handle.info)
            fingerprint = Self.signature(file)
            kind = .picked
            id = digest(kind.rawValue, fingerprint)
            bytes = file.bytes
        }

        static func key(_ row: DownloadRecord, player: Bool) -> String {
            digest((player ? Kind.player : .download).rawValue, row.id.uuidString)
        }

        init(record row: DownloadRecord, player: Bool, identity: DownloadDisk.Identity) {
            id = Self.key(row, player: player)
            kind = player ? .player : .download
            fingerprint = digest(Self.signature(identity), row.contentId, row.videoId, row.type, row.name,
                                 String(row.season ?? -1), String(row.episode ?? -1),
                                 row.localFilename, row.macDownloadLocationID?.uuidString ?? "",
                                 String(row.addedAt.timeIntervalSinceReferenceDate.bitPattern))
            bytes = identity.bytes
        }
    }

    struct Link: Codable, Equatable {
        let pin: Pin
        let target: Target
        let previous: Target?
    }

    static func state(saved: Link?, live: Pin?, removed: Bool, known: [Target]) -> State {
        if removed { return .retired }
        guard let live else { return .unavailable }
        guard let saved else { return .ready }
        guard saved.pin == live else { return .replaced }
        return known.contains(saved.target) ? .ready : .unknown
    }

    struct Book: Codable, Equatable {
        let viewer: String
        private(set) var revision: UUID?
        private(set) var links = [String: Link]()

        var valid: Bool {
            validDigest(viewer) && links.count <= 512 && links.allSatisfy { key, link in
                validDigest(key) && key == link.pin.id && validDigest(link.pin.fingerprint) && link.pin.bytes > 0
                    && link.target.valid && link.previous?.valid != false
            }
        }

        func setting(_ target: Target, on file: Pin, in known: [Target]) throws -> Self {
            let old = links[file.id]
            guard old == nil || old?.pin == file, known.contains(target),
                  old?.target != target else { throw Failure.changed }
            var next = self
            next.revision = UUID()
            next.links[file.id] = Link(pin: file, target: target, previous: old?.target)
            guard next.valid else { throw Failure.storage }
            return next
        }

        func undoing(_ file: Pin, in known: [Target]) throws -> Self {
            guard let old = links[file.id], old.pin == file else { throw Failure.changed }
            var next = forgetting(old)
            if let previous = old.previous {
                guard known.contains(previous) else { throw Failure.changed }
                next.links[file.id] = Link(pin: file, target: previous, previous: nil)
            }
            return next
        }

        func forgetting(_ link: Link) -> Self {
            guard links[link.pin.id] == link else { return self }
            var next = self
            next.links[link.pin.id] = nil
            next.revision = UUID()
            return next
        }
    }

    /// The caller supplies a viewer-specific private archive directory excluded from backup.
    /// Serialise writers on the main actor and reject stale editors, including after an undo.
    @MainActor struct Store {
        let directory: URL
        let viewer: String
        private var file: URL { directory.appendingPathComponent("matches-v1.local") }
        private static let limit = 2_097_152

        func read() throws -> Book {
            let root = try DownloadDisk.Local(directory, directory: true)
            guard validDigest(viewer) else { throw Failure.changed }
            guard let stamp = try root.identity(of: file.lastPathComponent) else {
                return Book(viewer: viewer)
            }
            let input = try DownloadDisk.Local(file, directory: false)
            guard stamp.bytes <= Self.limit, DownloadDisk.Identity(input.info) == stamp,
                  let data = try FileHandle(fileDescriptor: input.fd, closeOnDealloc: false).read(upToCount: Self.limit + 1),
                  data.count == stamp.bytes, input.current, root.current else { throw Failure.storage }
            let book = try JSONDecoder().decode(Book.self, from: data)
            guard book.viewer == viewer, book.revision != nil, book.valid else { throw Failure.changed }
            return book
        }

        func commit(_ next: Book, replacing old: Book, current: () -> Bool) throws {
            guard !Task.isCancelled, current(), next.viewer == viewer, next.valid,
                  next.revision != nil, next.revision != old.revision, try read() == old else { throw Failure.changed }
            let data = try JSONEncoder().encode(next)
            guard data.count <= Self.limit, !Task.isCancelled, current() else { throw Failure.storage }
            try data.write(to: file, options: .atomic)
        }
    }
}
