import Combine
import Darwin
import Foundation

/// AVFoundation may change a package's contents. Pin its directory identity independently of
/// the offline playability check, and pin the bytes and modification time of a regular file.
enum OfflineFileStamp: Equatable {
    case file(ServerOriginalStamp)
    case package(device: Int32, inode: UInt64)

    init?(_ url: URL, record: DownloadRecord) {
        if record.isHLSPackage {
            var info = stat()
            guard lstat(url.path, &info) == 0, info.st_mode & mode_t(S_IFMT) == mode_t(S_IFDIR) else { return nil }
            self = .package(device: info.st_dev, inode: info.st_ino)
        } else {
            guard let stamp = ServerOriginalStamp(url), stamp.bytes > 0 else { return nil }
            self = .file(stamp)
        }
    }
}

/// The stable slot keeps a copy through relaunch. The in-process viewer and roster lease also
/// have to match, so an old button cannot act after a picker, account or profile round trip.
struct OfflineViewer: Hashable {
    private let viewer: RecommendationFeedback.Viewer
    private let lifetime: DownloadSubtitleLifetime
    let slot: String
    let key: String
    var target: PlaybackMutationTarget { viewer.target }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.viewer == rhs.viewer && lhs.key == rhs.key && lhs.lifetime === rhs.lifetime
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(target)
        hasher.combine(key)
        hasher.combine(ObjectIdentifier(lifetime))
    }

    @MainActor static var current: Self? {
        guard let viewer = RecommendationFeedback.shared.viewer, case .native(let member?) = viewer.target,
              let grant = SceneCareAccess.seasonBinding(for: viewer.target), grant.lifetime.isCurrent,
              CoreBridge.shared.captureNativePlaybackReadCapability(viewer.target)?.permitsSeasonSubtitles() == true
        else { return nil }
        return Self(viewer: viewer, lifetime: grant.lifetime,
                    slot: ServerEditionHistory.viewer(account: member.credential.namespace, profile: member.profileID.uuidString),
                    key: OfflineSource.viewer(roster: grant.roster, binding: grant.viewer))
    }

    var leaseActive: Bool { lifetime.isCurrent }
    @MainActor var currentlyAdmitted: Bool { leaseActive && self == Self.current }

    // The private Offline list may include the current account's ordinary adult Downloads.
    // Older copies of unknown origin remain exclusively in the existing Downloads manager.
    func includes(_ row: DownloadRecord) -> Bool {
        guard case .native(let member?) = target, row.state == .completed,
              row.ownerUnknown != true, row.heldForOwner != true, row.diskRemoval == nil,
              row.originProfileID == nil || row.originProfileID == member.profileID,
              row.originViewerStamp == nil || row.originViewerStamp == viewer.stamp,
              row.peerProfileID == nil || row.peerProfileID == member.profileID else { return false }
        switch member.credential.scope {
        case .account(let account):
            return row.ownerAccountID == account.uuidString.lowercased() && row.queuedSignedOut != true
        case .signedOutDevice:
            return row.ownerAccountID == nil && row.queuedSignedOut == true
        }
    }
}

extension ServerSavedOriginal {
    /// Unlike a server edition, a copy of the playing file uses the original playback identity.
    var offlineRecord: DownloadRecord {
        DownloadRecord(id: id, contentId: library, videoId: video, type: episode == nil ? "movie" : "series",
                       name: title, poster: nil, season: season, episode: episode, sourceName: nil,
                       qualityText: container.uppercased(), isTorrent: false, headers: nil, remoteURL: "",
                       localFilename: filename, bytesTotal: bytes, bytesDone: bytes, state: .completed, addedAt: saved)
    }

    var validPlayingCopy: Bool {
        guard let offlineDuration, offlineDuration.isFinite, offlineDuration > 0 else { return false }
        return ["mp4", "mov", "m4v"].contains(container) && OfflineSource.permits(offlineRecord.playbackMeta) &&
            edition == OfflineSource.viewer(roster: viewer, binding: id.uuidString)
    }
}

/// One explicit foreground transfer. No queued URL, provider, cookies or resume tokens survive
/// process exit. Only completed, verified files are offered for playback.
@MainActor final class OfflineLibrary: ObservableObject {
    static let shared = OfflineLibrary(root: DownloadSubtitleFile.applicationSupport
        .appendingPathComponent("OfflineVideos", isDirectory: true))

    struct Transfer {
        let id: UUID
        let viewer: OfflineViewer
        let session: String
        var total: Int64?
        var received: Int64 = 0
    }
    struct Outcome {
        let viewer: OfflineViewer
        let session: String
        let message: String
    }

    let completed = PassthroughSubject<Outcome, Never>()
    @Published private var active: Transfer?
    @Published private var last: Outcome?
    @Published private(set) var revision = UUID()
    private let storage: ServerOriginalArchive
    private var task: Task<Void, Never>?
    private var changes = Set<AnyCancellable>()

    init(root: URL) {
        storage = ServerOriginalArchive(root: root)
        let profiles = RecommendationFeedback.shared.$revision.dropFirst().map { _ in () }
        profiles.merge(with: NotificationCenter.default.publisher(for: SceneCareAccess.ownerChanged).map { _ in () })
            .sink { [weak self] in
                guard let self, let active = self.active, !active.viewer.currentlyAdmitted else { return }
                self.task?.cancel()
            }.store(in: &changes)
    }

    func transfer(for viewer: OfflineViewer) -> Transfer? {
        active?.viewer == viewer && viewer.currentlyAdmitted ? active : nil
    }

    func notice(for viewer: OfflineViewer) -> String? {
        last?.viewer == viewer && viewer.currentlyAdmitted ? last?.message : nil
    }

    /// Remove every binding belonging to this account and profile, including inactive viewers.
    func retire(profile: UUID, namespace: String) {
        let slot = ServerEditionHistory.viewer(account: namespace, profile: profile.uuidString)
        if active?.viewer.slot == slot { task?.cancel() }
        if last?.viewer.slot == slot { last = nil }
        if storage.removeScope(slot) { revision = UUID() }
    }

    /// Keep local matches under the same account/profile retirement boundary as player saves.
    func matchDirectory(for viewer: OfflineViewer) throws -> URL {
        guard viewer.currentlyAdmitted else { throw ServerOriginalFailure.denied }
        return try storage.scope(viewer.slot, create: true).scope(viewer.key, create: true).root
    }

    func copies(for viewer: OfflineViewer) -> [ServerSavedOriginal] {
        guard viewer.currentlyAdmitted, let archive = try? storage.scope(viewer.slot) else { return [] }
        return archive.copies(viewer: viewer.key).filter { $0.validPlayingCopy && $0.offlineRemoved != true }
    }

    func open(_ copy: ServerSavedOriginal, viewer: OfflineViewer) -> URL? {
        guard viewer.currentlyAdmitted, copy.viewer == viewer.key, copy.validPlayingCopy, copy.offlineRemoved != true,
              let archive = try? storage.scope(viewer.slot),
              let (accepted, url) = archive.playback(id: copy.id, viewer: viewer.key),
              accepted == copy, viewer.currentlyAdmitted else { return nil }
        return url
    }

    func reviewedCopies(for viewer: OfflineViewer) -> [ServerSavedOriginal] {
        guard viewer.currentlyAdmitted, let archive = try? storage.scope(viewer.slot) else { return [] }
        return archive.playerReceipts(viewer: viewer.key).filter(\.validPlayingCopy)
    }

    func reviewedFile(_ copy: ServerSavedOriginal, viewer: OfflineViewer) -> (file: URL, intact: Bool)? {
        guard viewer.currentlyAdmitted, copy.viewer == viewer.key, copy.validPlayingCopy,
              let archive = try? storage.scope(viewer.slot) else { return nil }
        return archive.playerFile(copy, viewer: viewer.key)
    }

    func changeReviewedCopy(_ copy: ServerSavedOriginal, viewer: OfflineViewer,
                            action: ServerOriginalArchive.PlayerChange) throws {
        guard !CoreBridge.shared.playerActive, !FullscreenPlaybackGate.shared.playerActive,
              active?.id != copy.id, reviewedFile(copy, viewer: viewer) != nil else { throw ServerOriginalFailure.changed }
        if action == .restore {
            guard !copies(for: viewer).contains(where: { $0.library == copy.library && $0.video == copy.video })
            else { throw ServerOriginalFailure.changed }
        }
        let archive = try storage.scope(viewer.slot)
        guard viewer.currentlyAdmitted else { throw ServerOriginalFailure.changed }
        try archive.changePlayerFile(copy, viewer: viewer.key, action: action)
        last = nil
        revision = UUID()
    }

    func remove(_ copy: ServerSavedOriginal, viewer: OfflineViewer) -> Bool {
        guard open(copy, viewer: viewer) != nil else { return false }
        do {
            try storage.scope(viewer.slot).remove(copy, viewer: viewer.key)
            last = nil
            revision = UUID()
            return true
        } catch { return false }
    }

    func interrupted(for viewer: OfflineViewer) -> ServerOriginalArchive.Interrupted? {
        guard active?.viewer.key != viewer.key, viewer.currentlyAdmitted else { return nil }
        return try? storage.scope(viewer.slot).interrupted(viewer: viewer.key, includeUnindexedVideos: true)
    }

    func clear(_ interrupted: ServerOriginalArchive.Interrupted, viewer: OfflineViewer) -> Bool {
        guard viewer.currentlyAdmitted, active?.viewer.key != viewer.key else { return false }
        do {
            try storage.scope(viewer.slot).clear(interrupted, viewer: viewer.key, includeUnindexedVideos: true)
            revision = UUID()
            return true
        } catch { return false }
    }

    func cancel(_ id: UUID, viewer: OfflineViewer) {
        guard transfer(for: viewer)?.id == id else { return }
        task?.cancel()
    }

    func stop(session: String) {
        if active?.session == session { task?.cancel() }
    }

    func start(_ source: OfflineSource, viewer: OfflineViewer, session: String,
               mounted: @escaping @MainActor @Sendable () -> Bool) -> UUID? {
        guard !Task.isCancelled, task == nil, viewer.currentlyAdmitted, mounted() else { return nil }
        let id = UUID()
        guard !copies(for: viewer).contains(where: source.matchesTitle) else { return nil }
        active = Transfer(id: id, viewer: viewer, session: session, total: source.estimatedBytes)
        last = nil
        let current: @MainActor @Sendable () -> Bool = { [weak self] in
            self?.active?.id == id && self?.task?.isCancelled == false && viewer.leaseActive && mounted()
        }
        task = Task { [self] in
            let message: String
            do {
                guard current(), viewer.currentlyAdmitted else { throw CancellationError() }
                let archive = try storage.scope(viewer.slot, create: true)
                let file = try archive.offlineStaging(viewer: viewer.key, id: id, estimate: source.estimatedBytes,
                                                      container: source.container)
                defer { try? FileManager.default.removeItem(at: file) }
                let (stamp, duration) = try await source.transfer(to: file, current: current, authorize: {
                    viewer.currentlyAdmitted
                }) { [weak self] received, total in
                    guard current(), let self, var update = active else { return }
                    if let total { update.total = total }
                    update.received = max(received, update.received)
                    active = update
                }
                guard current(), viewer.currentlyAdmitted else { throw CancellationError() }
                let copy = source.receipt(viewer: viewer.key, id: id, bytes: stamp.bytes, duration: duration)
                _ = try archive.commit(copy, staging: file, expected: stamp)
                message = String(localized: "Saved in Library → Offline.")
            } catch is CancellationError {
                message = String(localized: "Offline save cancelled.")
            } catch ServerOriginalFailure.storage {
                message = String(localized: "Couldn’t save this video. Check free space and try again.")
            } catch {
                message = String(localized: "Couldn’t verify a complete, playable copy of this source.")
            }
            active = nil
            task = nil
            revision = UUID()
            if viewer.currentlyAdmitted {
                let result = Outcome(viewer: viewer, session: session, message: message)
                last = result
                completed.send(result)
            }
        }
        return id
    }
}
