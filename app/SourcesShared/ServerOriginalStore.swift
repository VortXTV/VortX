import Foundation
import Combine

extension ServerSavedOriginal {
    var downloadRecord: DownloadRecord {
        DownloadRecord(id: id, contentId: library, videoId: video, type: episode == nil ? "movie" : "series",
                       name: title, poster: nil, season: season, episode: episode, sourceName: "Server original",
                       qualityText: quality, isTorrent: false, headers: nil, remoteURL: "vortx-offline://server",
                       localFilename: filename, bytesTotal: bytes, bytesDone: bytes, state: .completed, addedAt: saved)
    }
}

@MainActor struct ServerOriginalOffer {
    let file: ServerOriginal
    let copy: ServerSavedOriginal
    let owner: MediaServerOwner
    let server: UUID
    let authorized: @MainActor @Sendable () -> Bool
    let selected: @MainActor () -> Bool

    init?(source: MediaServerSource, stream: CoreStream, target: SourceIndexIdentity.MediaServerTarget?,
          meta: PlaybackMeta?) {
        guard let meta, !meta.libraryId.isEmpty, !meta.videoId.isEmpty,
              let owner = MediaServerOwner.current, let viewer = ServerOriginalStore.viewer(for: owner),
              let hit = source.originalHit(stream, for: target), owner.allows(hit.serverId),
              let group = source.groups.first(where: { $0.streams.contains(stream) }),
              let index = group.streams.firstIndex(of: stream) else { return nil }
        let matches = MediaServerStore.shared.configs().filter { $0.id == hit.serverId }
        guard matches.count == 1, let config = matches.first,
              !meta.libraryId.contains(config.apiKey), !meta.videoId.contains(config.apiKey),
              !meta.libraryId.contains("://"), !meta.videoId.contains("://"),
              let file = ServerOriginal(hit: hit, config: config, season: meta.season, episode: meta.episode),
              owner.allows(hit.serverId) else { return nil }
        self.file = file
        self.owner = owner
        self.server = hit.serverId
        let title = MediaServerAuth.safeLabel(meta.name, token: config.apiKey) ?? "Server original"
        self.copy = ServerSavedOriginal(id: UUID(), viewer: viewer, edition: file.edition, library: meta.libraryId,
            video: meta.videoId, title: String(title.prefix(500)), container: file.container, season: meta.season,
            episode: meta.episode, resolution: hit.resolution, version: group.streams.count > 1 ? index + 1 : nil,
            bytes: file.bytes, saved: Date())
        // A saved token can change before the corresponding settings write settles.
        // Check the live config at request and publication boundaries, never per chunk.
        let authorized: @MainActor @Sendable () -> Bool = {
            owner.allows(config.id) && MediaServerStore.shared.configs().filter { $0.id == config.id } == [config]
        }
        self.authorized = authorized
        self.selected = { [weak source] in
            authorized() && source?.originalHit(stream, for: target) == hit
        }
    }
}

/// Keep display data only. The user must confirm a fresh offer for the same viewer and file.
@MainActor struct ServerOriginalConfirmation {
    let copy: ServerSavedOriginal
    let previous: ServerOriginalPartial?
    private let revision: UUID
    private let server: UUID

    init(_ offer: ServerOriginalOffer, previous: ServerOriginalPartial?) {
        copy = offer.copy
        self.previous = previous
        revision = offer.owner.revision
        server = offer.server
    }

    var isCurrent: Bool {
        guard let owner = MediaServerOwner.current else { return false }
        return revision == owner.revision && owner.allows(server) && ServerOriginalStore.viewer(for: owner) == copy.viewer
    }

    func matches(_ offer: ServerOriginalOffer) -> Bool {
        let fresh = offer.copy
        return isCurrent && server == offer.server && fresh.viewer == copy.viewer && fresh.edition == copy.edition &&
            fresh.bytes == copy.bytes && fresh.library == copy.library && fresh.video == copy.video &&
            fresh.season == copy.season && fresh.episode == copy.episode && fresh.container == copy.container &&
            fresh.title == copy.title && fresh.quality == copy.quality
    }
}

/// A foreground save needs fresh permission. Neither a pending operation nor its credentials survive restart.
@MainActor final class ServerOriginalStore: ObservableObject {
    static let shared = ServerOriginalStore()
    private let archive: ServerOriginalArchive?
    private var task: Task<Void, Never>?
    @Published private var saved: [ServerSavedOriginal] = []
    @Published private var abandoned: ServerOriginalArchive.Interrupted?
    @Published private var active: ServerSavedOriginal?
    @Published private(set) var received: Int64 = 0
    @Published private var outcome: (String, String, String)?

    init(archive override: ServerOriginalArchive? = nil) {
        if let override { archive = override; return }
        #if os(tvOS)
        let location = FileManager.SearchPathDirectory.cachesDirectory
        #else
        let location = FileManager.SearchPathDirectory.applicationSupportDirectory
        #endif
        archive = FileManager.default.urls(for: location, in: .userDomainMask).first.map {
            ServerOriginalArchive(root: $0.appendingPathComponent("ServerOriginals", isDirectory: true))
        }
    }

    static func viewer(for owner: MediaServerOwner) -> String? {
        guard case .native(let binding?) = owner.target else { return nil }
        return ServerEditionHistory.viewer(account: binding.credential.namespace, profile: binding.profileID.uuidString)
    }

    var viewer: String? { MediaServerOwner.current.flatMap { Self.viewer(for: $0) } }
    var copies: [ServerSavedOriginal] {
        guard let viewer else { return [] }
        return saved.filter { $0.viewer == viewer }
    }
    var transfer: ServerSavedOriginal? { active?.viewer == viewer ? active : nil }
    var notice: String? { outcome?.0 == viewer ? outcome?.2 : nil }
    func notice(for edition: String?) -> String? { outcome?.1 == edition ? notice : nil }

    var interrupted: ServerOriginalArchive.Interrupted? {
        task == nil && abandoned?.viewer == viewer ? abandoned : nil
    }

    func refresh() {
        guard let viewer, let archive else { saved = []; abandoned = nil; return }
        saved = archive.copies(viewer: viewer)
        abandoned = archive.interrupted(viewer: viewer)
    }

    func clearInterrupted(_ expected: ServerOriginalArchive.Interrupted) {
        guard let viewer, expected.viewer == viewer, expected == interrupted, let archive else { return }
        defer { refresh() }
        do {
            try archive.clear(expected, viewer: viewer)
            outcome = nil
        } catch {
            outcome = (viewer, "", String(localized: "The interrupted downloads changed. Check Downloads again."))
        }
    }

    func playback(id: UUID, expected: PlaybackMeta) -> AppleDownloadedPlayback? {
        guard let viewer, let (receipt, url) = archive?.playback(id: id, viewer: viewer),
              receipt.downloadRecord.playbackMeta == expected, viewer == self.viewer else { return nil }
        return AppleDownloadedPlayback(record: receipt.downloadRecord, url: url)
    }

    func remove(_ copy: ServerSavedOriginal) {
        guard let viewer, viewer == copy.viewer, let archive else { return }
        do {
            try archive.remove(copy, viewer: viewer)
            if outcome?.1 == copy.edition { outcome = nil }
        } catch {
            outcome = (viewer, copy.edition, String(localized: "This saved copy is no longer available."))
        }
        refresh()
    }

    func cancel(_ copy: ServerSavedOriginal) {
        guard transfer?.id == copy.id else { return }
        task?.cancel()
    }

    func partial(for offer: ServerOriginalOffer) -> ServerOriginalPartial? {
        guard offer.file.supportsResume, viewer == offer.copy.viewer, offer.selected() else { return nil }
        return archive?.partial(for: offer.copy)
    }

    func save(_ offer: ServerOriginalOffer, previous: ServerOriginalPartial? = nil, resume: Bool = false) {
        let copy = offer.copy
        guard let archive, viewer == copy.viewer, offer.selected(),
              !resume || (previous != nil && offer.file.supportsResume),
              archive.partial(for: copy) == previous, previous?.id != copy.id else {
            outcome = (copy.viewer, copy.edition, MediaServerSource.staleSelectionMessage)
            return
        }
        guard task == nil else {
            outcome = (copy.viewer, copy.edition, String(localized: "Wait for the current server download to finish."))
            return
        }
        refresh()
        guard !copies.contains(where: { $0.edition == copy.edition }) else {
            outcome = (copy.viewer, copy.edition, String(localized: "This version is already in Downloads."))
            return
        }
        active = copy
        received = resume ? previous?.received ?? 0 : 0
        outcome = nil
        let owner = offer.owner, server = offer.server, file = offer.file, authorized = offer.authorized
        let current: @MainActor @Sendable () -> Bool = { [weak self] in
            self?.active?.id == copy.id && owner.allows(server)
        }
        task = Task { [self] in
            defer {
                active = nil
                received = 0
                task = nil
                refresh()
            }
            let message: String
            do {
                guard current(), !Task.isCancelled, offer.selected() else { throw CancellationError() }
                let input = resume ? try previous.map { try archive.resume($0, for: copy) } : nil
                let path = try archive.staging(copy)
                defer { try? FileManager.default.removeItem(at: path) }
                do {
                    let stamp = try await file.transfer(to: path, resume: input, authorize: authorized, current: current) { [weak self] done in
                        guard let self, current(), done >= self.received else { return }
                        self.received = done
                    }
                    guard current(), !Task.isCancelled, authorized() else { throw CancellationError() }
                    guard archive.partial(for: copy) == previous else { throw ServerOriginalFailure.changed }
                    _ = try archive.commit(copy, staging: path, expected: stamp)
                    if let previous { archive.discard(previous, for: copy) }
                    message = String(localized: "Saved in Downloads.")
                } catch ServerOriginalFailure.interrupted(let proof) {
                    guard current(), !Task.isCancelled, authorized(), file.supportsResume else { throw CancellationError() }
                    try archive.park(copy, staging: path, proof: proof, replacing: previous)
                    message = String(localized: "Download interrupted. Select this version in Sources to resume.")
                }
            } catch is CancellationError {
                message = String(localized: "Download stopped. Choose the version again in Sources.")
            } catch ServerOriginalFailure.expired {
                if authorized() { owner.expired(server) }
                message = String(localized: "Sign in to this server again to save the file.")
            } catch ServerOriginalFailure.denied {
                message = String(localized: "This server does not allow the download.")
            } catch ServerOriginalFailure.storage {
                message = String(localized: "Check the available storage on this device and try again.")
            } catch ServerOriginalFailure.changed {
                message = String(localized: "The file or its download permission changed. Refresh Sources.")
            } catch {
                message = String(localized: "Couldn’t save this server file. Choose the version again to retry.")
            }
            outcome = (copy.viewer, copy.edition, message)
        }
    }
}
