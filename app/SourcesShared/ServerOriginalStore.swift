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
        self.selected = { [weak source] in
            owner.allows(hit.serverId) && source?.originalHit(stream, for: target) == hit &&
                MediaServerStore.shared.configs().filter { $0.id == hit.serverId } == [config]
        }
    }
}

/// A foreground save needs fresh permission. Neither a pending operation nor its credentials survive restart.
@MainActor final class ServerOriginalStore: ObservableObject {
    static let shared = ServerOriginalStore()
    private let archive: ServerOriginalArchive?
    private var task: Task<Void, Never>?
    @Published private var saved: [ServerSavedOriginal] = []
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

    func refresh() {
        guard let viewer, let archive else { saved = []; return }
        saved = archive.copies(viewer: viewer)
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

    func save(_ offer: ServerOriginalOffer) {
        let copy = offer.copy
        guard let archive, viewer == copy.viewer, offer.selected() else {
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
        received = 0
        outcome = nil
        let owner = offer.owner, server = offer.server, file = offer.file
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
                guard current(), !Task.isCancelled else { throw CancellationError() }
                let path = try archive.staging(copy)
                defer { try? FileManager.default.removeItem(at: path) }
                try await file.transfer(to: path, current: current) { [weak self] done in
                    guard let self, current(), done >= self.received else { return }
                    self.received = done
                }
                guard current(), !Task.isCancelled else { throw CancellationError() }
                _ = try archive.commit(copy, staging: path)
                message = String(localized: "Saved in Downloads.")
            } catch is CancellationError {
                message = String(localized: "Download stopped. Choose the version again to restart.")
            } catch ServerOriginalFailure.expired {
                owner.expired(server)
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
