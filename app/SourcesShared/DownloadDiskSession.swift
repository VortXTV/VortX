import Foundation
import Combine

/// The picker, review, worker and final confirmation share this exact visit. The
/// publication epoch and profile stamp also revoke an A → B → A round trip.
@MainActor
struct DownloadDiskAccess {
    private let owner: RecommendationFeedback.Viewer
    private let read: CoreBridge.NativePlaybackReadCapability
    let viewer: DownloadDisk.Viewer

    init?() {
        guard let owner = RecommendationFeedback.shared.viewer,
              let read = CoreBridge.shared.captureNativePlaybackReadCapability(owner.target),
              PlayerAutomaticCaptionChoice.preferenceProfile(owner.target, core: .shared) == read.binding.profileID
        else { return nil }
        let account: String?
        switch read.binding.credential.scope {
        case .account(let id):
            guard CoreBridge.shared.isUnrestrictedActiveAdult(owner.target) else { return nil }
            account = id.uuidString.lowercased()
        case .signedOutDevice: account = nil
        }
        self.owner = owner
        self.read = read
        viewer = .init(profile: read.binding.profileID, account: account, stamp: owner.stamp)
        guard current else { return nil }
    }

    var current: Bool {
        !FullscreenPlaybackGate.shared.playerActive && !CoreBridge.shared.playerActive &&
            read.isCurrent() && RecommendationFeedback.shared.viewer == owner &&
            owner.target.stillOwnsCurrentContext(core: .shared)
    }
}

@MainActor
final class DownloadDiskSession: ObservableObject, Identifiable {
    let id = UUID()
    private let access: DownloadDiskAccess
    private let selectedID: UUID?
    private let offlineViewer: OfflineViewer?
    private var saved: [UUID: ServerSavedOriginal] = [:]
    private let store = DownloadStore.shared
    private var retired = false
    @Published private(set) var entries: [DownloadDisk.Entry] = []
    @Published private(set) var available: Int64?
    @Published private(set) var revision = UUID()
    @Published private(set) var checking = false
    @Published private(set) var notice: String?

    init?(record: DownloadRecord?, offlineViewer: OfflineViewer? = nil) {
        guard let access = DownloadDiskAccess(), store.permitsLibrary,
              offlineViewer?.currentlyAdmitted != false else { return nil }
        self.offlineViewer = offlineViewer ?? OfflineViewer.current
        if let record {
            if access.viewer.admits(record) {
                guard store.record(id: record.id) == record else { return nil }
            } else {
                guard let offlineViewer, store.record(id: record.id) == nil,
                      !store.recentlyRemoved.contains(where: { $0.id == record.id }),
                      OfflineLibrary.shared.copies(for: offlineViewer).contains(where: { $0.offlineRecord == record })
                else { return nil }
            }
        }
        selectedID = record?.id
        self.access = access
    }

    var current: Bool { !retired && access.current && store.permitsLibrary && offlineViewer?.currentlyAdmitted != false }
    var focused: Bool { selectedID != nil }

    func retire() {
        retired = true
        #if !os(tvOS)
        cancel()
        #endif
        notice = nil
        entries = []
        saved = [:]
    }

    func refresh() { revision = UUID() }

    func review() async {
        let generation = revision
        checking = true
        defer { if revision == generation { checking = false } }
        guard current else { retire(); return }
        let rows = (store.recentlyRemoved + store.records).filter { row in
            (selectedID == nil || selectedID == row.id) && access.viewer.admits(row)
        }
        var checked: [DownloadDisk.Entry] = []
        var seen = Set<UUID>()
        for row in rows where seen.insert(row.id).inserted {
            await Task.yield()
            guard !Task.isCancelled, revision == generation, current else { return }
            let playable = row.isHLSOffline ? await store.isAvailableInReady(row) : false
            guard !Task.isCancelled, revision == generation, current else { return }
            checked.append(store.diskEntry(row, playable: playable))
        }
        guard !Task.isCancelled, revision == generation, current else { return }
        var playerCopies: [UUID: ServerSavedOriginal] = [:]
        if let offlineViewer {
            let indexedIDs = Set((store.records + store.recentlyRemoved).map(\.id))
            for copy in OfflineLibrary.shared.reviewedCopies(for: offlineViewer) {
                guard selectedID == nil || selectedID == copy.id, !indexedIDs.contains(copy.id),
                      seen.insert(copy.id).inserted, let reviewed = playerEntry(copy, viewer: offlineViewer) else { continue }
                playerCopies[copy.id] = copy
                checked.append(reviewed)
            }
        }
        guard !Task.isCancelled, revision == generation, current else { return }
        available = try? DownloadDisk.Local(DownloadStore.downloadsDirectory, directory: true).available
        saved = playerCopies
        entries = checked.sorted { $0.record.addedAt > $1.record.addedAt }
    }

    func savedFromPlayer(_ entry: DownloadDisk.Entry) -> Bool { saved[entry.id] != nil }

    private func playerEntry(_ copy: ServerSavedOriginal, viewer: OfflineViewer) -> DownloadDisk.Entry? {
        guard let checked = OfflineLibrary.shared.reviewedFile(copy, viewer: viewer) else { return nil }
        let directory = checked.file.deletingLastPathComponent()
        var row = copy.offlineRecord
        let file = DownloadDisk.inspect(row, directory: directory)
        if copy.offlineRemoved == true {
            row.diskRemoval = .init(profile: access.viewer.profile, viewer: access.viewer.stamp, identity: file.identity)
        }
        guard checked.intact || file.state == .missing else { return .init(record: row, state: .changed) }
        return DownloadDisk.inspect(row, directory: directory)
    }

    private func accepts(_ entry: DownloadDisk.Entry, token: UUID? = nil) -> Bool {
        guard let copy = saved[entry.id] else {
            return store.acceptsDiskEntry(entry, access: access, token: token)
        }
        guard current, store.diskOperation == token, let offlineViewer,
              let live = playerEntry(copy, viewer: offlineViewer) else { return false }
        return live.record == entry.record && live.state == entry.state && live.identity == entry.identity
    }

    private func apply(_ entry: DownloadDisk.Entry, _ action: DownloadDisk.Action, token: UUID? = nil) throws {
        guard let copy = saved[entry.id] else {
            try store.changeDiskEntry(entry, action: action, access: access, token: token)
            return
        }
        guard let offlineViewer, accepts(entry, token: token) else { throw DownloadDisk.Failure.changed }
        let change: ServerOriginalArchive.PlayerChange
        switch action {
        case .remove where entry.canRemove: change = .remove
        case .restore where entry.canRestore: change = .restore
        case .delete where entry.canDelete: change = .delete
        default: throw DownloadDisk.Failure.changed
        }
        try OfflineLibrary.shared.changeReviewedCopy(copy, viewer: offlineViewer, action: change)
    }

    func change(_ entry: DownloadDisk.Entry, _ action: DownloadDisk.Action) {
        guard current else { retire(); return }
        do {
            try apply(entry, action)
            switch action {
            case .remove:
                notice = entry.identity == nil
                    ? String(localized: "The missing file’s entry is in Recently Removed. There’s no video to restore.")
                    : String(localized: "Moved to Recently Removed. You can still undo this.")
            case .restore: notice = String(localized: "Restored to Downloads.")
            case .delete: notice = String(localized: "Removed permanently from this device.")
            }
        } catch { failure(error) }
        refresh()
    }

    private func failure(_ error: Error) {
        switch error {
        case DownloadDisk.Failure.receipt:
            notice = String(localized: "The file is gone. Its entry remains in Recently Removed. Choose Delete permanently again to clear the entry.")
        case DownloadDisk.Failure.duplicate:
            notice = String(localized: "Another download of this video is already in the queue or library.")
        case DownloadDisk.Failure.busy:
            notice = String(localized: "Wait for the current copy to finish.")
        case DownloadDisk.Failure.noSpace:
            notice = String(localized: "Choose a folder with enough free space for this file, pending downloads and a 200 MiB reserve.")
        case DownloadDisk.Failure.verification:
            notice = String(localized: "The copy did not match the original. The original is unchanged.")
        case DownloadDisk.Failure.changed:
            notice = String(localized: "This file or its permissions changed. Refresh and try again.")
        default:
            notice = String(localized: "Couldn’t complete the storage change. Check access and free space on the device and drive.")
        }
    }

    #if !os(tvOS)
    private var worker: Task<Void, Never>?
    private var item: DownloadDisk.Entry?
    @Published private(set) var source: DownloadDiskCopy.Source?
    @Published private(set) var folder: DownloadDiskCopy.Folder?
    @Published private(set) var progress: Double?
    @Published private(set) var canFit = false
    var canMove: Bool { item != nil && canFit }
    var sourceName: String? {
        (item?.record.displayTitle ?? source?.handle.url.lastPathComponent).map(DownloadDisk.title)
    }

    func select(_ entry: DownloadDisk.Entry) {
        guard current, worker == nil else { return }
        cancel()
        do {
            guard entry.canCopy, let expected = entry.identity, accepts(entry) else { throw DownloadDisk.Failure.changed }
            let sourceURL: URL?
            if let copy = saved[entry.id], let offlineViewer {
                sourceURL = OfflineLibrary.shared.open(copy, viewer: offlineViewer)
            } else { sourceURL = store.storedFileURL(for: entry.record) }
            guard let url = sourceURL else { throw DownloadDisk.Failure.changed }
            source = try .init(url, expected: expected)
            item = entry
            notice = nil
        } catch { failure(error) }
    }

    /// An imported file is never treated as an indexed download or a way to
    /// sidestep the owner checks for media already managed by the application.
    func picked(_ result: Result<[URL], Error>, destination: Bool) {
        guard current, worker == nil else { return }
        do {
            let urls = try result.get()
            guard let url = urls.first, urls.count == 1 else { return }
            guard DownloadDiskCopy.isOutsideLibrary(url, support: DownloadStore.downloadsDirectory.deletingLastPathComponent())
            else { throw DownloadDisk.Failure.unavailable }
            if destination {
                guard let source else { return }
                let target = try DownloadDiskCopy.Folder(url)
                folder = target
                canFit = DownloadDisk.hasSpace(bytes: source.bytes, available: target.available,
                                                 reservations: reservations(target))
                if !canFit { failure(DownloadDisk.Failure.noSpace); return }
            } else {
                cancel()
                source = try .init(url)
            }
            notice = nil
        } catch {
            folder = nil
            canFit = false
            notice = String(localized: "Choose a regular video or writable folder on a local drive, outside app storage. Cloud, server and linked locations aren’t supported.")
        }
    }

    private func reservations(_ target: DownloadDiskCopy.Folder) -> [(Int64, Int64)] {
        store.records.compactMap { record in
            guard record.state == .queued || record.state == .downloading,
                  let row = store.progressRecord(id: record.id) else { return nil }
            if let root = store.storedFileURL(for: row)?.deletingLastPathComponent(),
               let directory = try? DownloadDisk.Local(root, directory: true),
               directory.info.st_dev != target.handle.info.st_dev { return nil }
            return (row.bytesTotal, row.bytesDone)
        }
    }

    func start(move: Bool) {
        guard current, let source, let folder, worker == nil, canFit,
              !move || item != nil else { return }
        let token = UUID()
        do {
            try store.beginDiskOperation(token, volume: folder.handle.info.st_dev, bytes: source.bytes)
        } catch { failure(error); return }
        progress = 0
        notice = nil
        let entry = item
        worker = Task { @MainActor in
            defer {
                store.endDiskOperation(token)
                worker = nil
                clearSelection()
                refresh()
            }
            do {
                if let entry, !accepts(entry, token: token) {
                    throw DownloadDisk.Failure.changed
                }
                let name = try await DownloadDiskCopy.copy(source, to: folder, reservations: reservations(folder),
                    current: { [self] in
                        guard current, store.diskOperation == token else { return false }
                        if let entry, let copy = saved[entry.id], let offlineViewer {
                            return OfflineLibrary.shared.open(copy, viewer: offlineViewer) == source.handle.url
                        }
                        return entry.map { store.record(id: $0.id) == $0.record } ?? true
                    }, progress: { [self] fraction in
                        guard current, !Task.isCancelled else { return }
                        store.updateDiskReservation(token, remaining: Int64(Double(source.bytes) * max(0, 1 - fraction * 2)))
                        if fraction >= (progress ?? 0) + 0.005 || fraction == 1 { progress = fraction }
                    }, published: { [self] in
                        guard current else { throw DownloadDisk.Failure.changed }
                        if let entry {
                            guard accepts(entry, token: token) else {
                                throw DownloadDisk.Failure.changed
                            }
                            if move { try apply(entry, .remove, token: token) }
                        }
                    })
                guard current else { return }
                notice = move ? String(localized: "Verified \(name). The original is in Recently Removed.")
                              : String(localized: "Verified \(name) byte for byte. The original is unchanged.")
            } catch {
                guard current else { return }
                if Task.isCancelled { notice = String(localized: "Copy cancelled. The original is unchanged.") }
                else { failure(error) }
            }
        }
    }

    func cancel() {
        worker?.cancel()
        if worker == nil { clearSelection() }
    }

    private func clearSelection() {
        item = nil
        source = nil
        folder = nil
        progress = nil
        canFit = false
    }
    #endif
}
