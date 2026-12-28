import Foundation
import SwiftUI
#if os(iOS)
import AVFoundation
#endif

/// Device-local persistence for offline downloads. The index is a JSON file at
/// `Application Support/Downloads/index.json`; the media files sit alongside it at
/// `Application Support/Downloads/<id>.<ext>`. The directory is marked excluded-from-iCloud-backup
/// (downloaded media is large + re-downloadable, and the OS would otherwise back it up / purge it under
/// pressure in surprising ways).
///
/// This store is intentionally NOT synced (no VortX-account / E2E write): a download is a physical file
/// on one device, and syncing the LIST to a device that lacks the file is misleading. It also NEVER
/// touches `libraryItem` documents; a download is a local file plus this local index, nothing more.
@MainActor
final class DownloadStore: ObservableObject {
    static let shared = DownloadStore()

    /// Newest-first, for direct binding into the SwiftUI list.
    @Published private(set) var records: [DownloadRecord] = []
    @Published private(set) var recentlyRemoved: [DownloadRecord] = []
    private(set) var diskOperation: UUID?
    private var diskReservation: (volume: Int32, bytes: Int64)?

    private let fileManager = FileManager.default
    /// Bare progress callbacks are coalesced across every active download. Publishing one array snapshot at
    /// most twice per second prevents unrelated rows from re-rendering for each delegate callback.
    private var pendingProgressRecords: [UUID: DownloadRecord] = [:]
    private var progressPublishTask: Task<Void, Never>?
    private var seasonBoundaryRequests: Set<UUID> = []

    init() {
        ensureDirectory()
        load()
    }

    // MARK: Locations

    /// `Application Support/Downloads`, created on demand and excluded from backup. `nonisolated static`
    /// so the background URLSession's off-main `didFinishDownloadingTo` delegate can resolve the same
    /// directory WITHOUT hopping to the main actor (pure FileManager path math, no shared mutable state).
    /// The instance `directory` below delegates to it so there is a single source of truth.
    nonisolated static var downloadsDirectory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Downloads", isDirectory: true)
    }

    private var directory: URL { Self.downloadsDirectory }

    private var indexURL: URL { directory.appendingPathComponent("index.json") }

    /// Absolute file URL for a record's media, rebuilt from the CURRENT container path so a relocated
    /// app container never strands a stored absolute path.
    func fileURL(for record: DownloadRecord) -> URL {
        // A completed HLS offline download lives in a system-managed .movpkg whose path we persist RELATIVE
        // to the home dir (the container UUID can change between launches); rebuild it against the CURRENT
        // home dir. Progressive/torrent downloads live flat in the Downloads dir by filename.
        if let rel = record.hlsRelativePath {
            return URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(rel)
        }
        return directory.appendingPathComponent(record.localFilename)
    }

    /// Resolve the recorded media location. A missing chosen drive never redirects a file to the default.
    func storedFileURL(for record: DownloadRecord) -> URL? {
        guard let location = record.macDownloadLocationID else { return fileURL(for: record) }
        #if os(macOS)
        guard record.hlsRelativePath == nil,
              DownloadRecord.isManagedProgressiveFilename(record.localFilename, id: record.id),
              let root = MacDownloadLocations.shared.directory(for: location) else { return nil }
        return root.appendingPathComponent(record.macDownloadFilename ?? record.localFilename)
        #else
        return nil
        #endif
    }

    /// Off-main destination resolver for a known media filename (`<id>.<ext>`). Lets the background
    /// URLSession delegate recover a download's destination after an app relaunch wiped the in-memory
    /// task->destination map. Pure path math, so it is `nonisolated`.
    nonisolated static func fileURL(forFilename filename: String) -> URL {
        downloadsDirectory.appendingPathComponent(filename)
    }

    /// Ensure the CURRENT-container Downloads directory exists, then mark it excluded from backup. THROWS on a
    /// real create failure (unlike the private instance `ensureDirectory()`, which logs + swallows) so the
    /// background URLSession delegate can surface a directory-creation fault at the move step instead of a
    /// later opaque -3000 "cannot create file". `nonisolated static` so the off-main delegate can call it with
    /// no main-actor hop. Downloads save FLAT into this root (see `fileURL(forFilename:)`), so creating the
    /// root is the correct target. H20-FIX contributed by a VortX subreddit user (credited in the changelog).
    nonisolated static func ensureDownloadsDirectoryExists() throws {
        let dir = downloadsDirectory
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var mutable = dir
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? mutable.setResourceValues(values)
        #if os(iOS)
        // A background download can COMPLETE while the device is LOCKED (a backgrounded or overnight transfer).
        // Under the default file-protection class, creating/writing the file while locked fails with
        // NSURLErrorCannotCreateFile (-3000) even with ample free space, which is one cause of the reported
        // iPhone/iPad download failure. Downgrade the Downloads dir to CompleteUntilFirstUserAuthentication:
        // still protected before the first unlock, but writable while locked afterwards, which suits
        // non-sensitive media and lets a locked-device download land. New files inherit the dir's class.
        try? FileManager.default.setAttributes(
            [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication], ofItemAtPath: dir.path)
        #endif
    }

    /// True when the media file for a completed record actually exists on disk (guards play-from-local
    /// against a row whose file was purged out from under us).
    func fileExists(for record: DownloadRecord) -> Bool {
        if record.remoteURL == "vortx-offline://server" {
            return ServerOriginalStore.shared.playback(id: record.id, expected: record.playbackMeta)?.record == record
        }
        if record.macDownloadLocationID != nil { return validatedPlaybackURL(for: record) != nil }
        return fileManager.fileExists(atPath: fileURL(for: record).path)
    }

    private func ensureDirectory() {
        let dir = directory
        // Do NOT swallow this: on iOS the Application Support dir is NOT auto-created, and a silent failure
        // here was the opaque "cannot create file" the owner hit (the directory simply never existed when
        // the background delegate moved the temp file in). Route through the shared helper so the
        // CompleteUntilFirstUserAuthentication protection class is applied from init onward (a locked-device
        // completion otherwise trips -3000); log a real create fault so it is diagnosable instead of vanishing.
        do { try Self.ensureDownloadsDirectoryExists() }
        catch { NSLog("%@", "[downloads] could not create Downloads dir at \(dir.path): \(error.localizedDescription)") }
    }

    /// Mark the directory excluded from iCloud/iTunes backup. Best-effort; a failure here is non-fatal
    /// (the feature still works, the files just aren't flagged).
    private func excludeFromBackup(_ url: URL) {
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        var mutable = url
        try? mutable.setResourceValues(values)
    }

    // MARK: Persistence

    private func load() {
        guard let data = try? Data(contentsOf: indexURL),
              let decoded = try? JSONDecoder.downloads.decode([DownloadRecord].self, from: data) else { return }
        let clean = decoded.map(\.forLocalIndex)
        recentlyRemoved = clean.filter { $0.diskRemoval != nil }
        records = clean.filter { $0.diskRemoval == nil }.map { record in
            guard record.isHLSPackage else { return record }
            var migrated = record
            migrated.setHLSProgress(record.fractionComplete)
            // Some older callbacks supplied an absolute URL without a base. Only adopt a package
            // whose location can still be proved to be inside this app's current container.
            #if os(iOS)
            if record.state == .completed, record.localFilename == "\(record.id.uuidString).movpkg",
               let path = record.hlsRelativePath, path.hasPrefix("/"),
               let relative = DownloadPackageSize.relativePath(for: URL(fileURLWithPath: path)) {
                migrated.hlsRelativePath = relative
            }
            #endif
            return migrated
        }.sorted { $0.addedAt > $1.addedAt }
        if clean != decoded { persist() }
        for record in records + recentlyRemoved where record.isHLSOffline { measureInstalledPackage(record) }
    }

    private func persist() {
        try? writeIndex(records)
    }

    private func writeIndex(_ snapshot: [DownloadRecord], removed: [DownloadRecord]? = nil) throws {
        let all = snapshot + (removed ?? recentlyRemoved)
        try JSONEncoder.downloads.encode(all).write(to: indexURL, options: .atomic)
    }

    /// Commit the full index before exposing an installed file or starting an external-volume attempt.
    func commitTransfer(id: UUID, _ change: (inout DownloadRecord) -> Void) throws {
        guard let index = records.firstIndex(where: { $0.id == id }) else {
            throw CocoaError(.fileNoSuchFile)
        }
        var next = records
        if let pending = pendingProgressRecords[id] { next[index] = pending }
        change(&next[index])
        next[index] = next[index].forLocalIndex
        try writeIndex(next)
        pendingProgressRecords.removeValue(forKey: id)
        records = next
    }

    // MARK: CRUD

    func record(id: UUID) -> DownloadRecord? { records.first { $0.id == id } }

    /// Scheduling cannot wait for the next coalesced UI publication to see a new response length.
    func progressRecord(id: UUID) -> DownloadRecord? {
        pendingProgressRecords[id] ?? record(id: id)
    }

    var permitsLibrary: Bool {
        let profiles = ProfileStore.shared
        return DownloadLibraryAccess.permits(isKids: profiles.active?.isKids, needsPicker: profiles.needsPicker)
    }

    func detailStatus(libraryID: String, videoID: String) -> DownloadLibraryAccess.Detail {
        DownloadLibraryAccess.detail(permitted: permitsLibrary, libraryID: libraryID, videoID: videoID) { records }
    }

    func playableDownload(id: UUID, expected: PlaybackMeta) -> AppleDownloadedPlayback? {
        guard permitsLibrary else { return nil }
        guard let current = record(id: id) else {
            return ServerOriginalStore.shared.playback(id: id, expected: expected)
        }
        guard current.state == .completed,
              current.playbackMeta == expected, let url = validatedPlaybackURL(for: current) else { return nil }
        return AppleDownloadedPlayback(record: current, url: url)
    }

    // The index cannot reconstruct the source facts required by the Kids stream filters.
    func playableDownload(for target: PlaybackMeta) -> AppleDownloadedPlayback? {
        guard permitsLibrary else { return nil }
        return DownloadRecord.playableCopy(of: target, in: records, fileExists: hasValidPlaybackFile)
            .flatMap { playableDownload(id: $0.id, expected: $0.playbackMeta) }
    }

    func rememberedPlayableDownload(
        for target: PlaybackMeta, cardVideoID: String?, file: URL
    ) -> AppleDownloadedPlayback? {
        guard permitsLibrary else { return nil }
        let episode = EpisodePlaybackIdentity.isEpisodicContext(
            type: target.type, season: target.season, episode: target.episode, videoID: target.videoId
        )
        if episode || cardVideoID != nil {
            guard cardVideoID == target.videoId else { return nil }
        }
        return DownloadRecord.rememberedPlayableCopy(
            of: target, rememberedFile: file, in: records, externalURL: validatedPlaybackURL(for:),
            fileExists: hasValidPlaybackFile
        ).flatMap { playableDownload(id: $0.id, expected: $0.playbackMeta) }
    }

    func offlineContinueWatchingDownload(for target: DownloadedContinueWatchingTarget) -> AppleDownloadedPlayback? {
        guard permitsLibrary else { return nil }
        return DownloadRecord.offlineContinueWatchingCopy(for: target, in: records, fileExists: hasValidPlaybackFile)
            .flatMap { playableDownload(id: $0.id, expected: $0.playbackMeta) }
    }

    func playableDownloads(libraryID: String, type: String) -> [AppleDownloadedPlayback] {
        guard permitsLibrary else { return [] }
        var seen = Set<String>()
        return records.filter {
            $0.contentId == libraryID && $0.type == type && $0.state == .completed
                && ($0.usesSeriesLifecycle || $0.videoId == libraryID) && hasValidPlaybackFile($0)
                && seen.insert($0.videoId).inserted
        }.sorted(by: DownloadRecord.episodeOrder)
            .compactMap { playableDownload(id: $0.id, expected: $0.playbackMeta) }
    }

    func nextPlayableDownload(after current: DownloadRecord) -> AppleDownloadedPlayback? {
        guard current.remoteURL != "vortx-offline://server" else { return nil }
        guard permitsLibrary else { return nil }
        let saved = record(id: current.id)
        let boundary = saved.flatMap {
            $0.state == .completed && $0.playbackMeta == current.playbackMeta ? $0.seasonBoundary : nil
        }
        guard let next = DownloadRecord.playableSuccessor(after: current.playbackMeta, seasonBoundary: boundary,
                                                           in: records, fileExists: hasValidPlaybackFile),
              var admitted = playableDownload(id: next.id, expected: next.playbackMeta) else { return nil }
        if next.season != current.season {
            guard let boundary else { return nil }
            admitted.seasonRollover = DownloadSeasonRolloverWitness(originID: current.id, originMeta: current.playbackMeta,
                                                                     proof: boundary, successorID: next.id)
        }
        return admitted
    }

    fileprivate func stillAdmitsSeasonRollover(_ witness: DownloadSeasonRolloverWitness,
                                               candidate: DownloadRecord) -> Bool {
        witness.accepts(candidate, in: records, fileExists: hasValidPlaybackFile)
    }

    func refreshSeasonBoundaries(libraryID: String, type: String, owner: PlaybackMutationTarget,
                                 afterEnqueuing added: DownloadRecord? = nil,
                                 startingFrom launch: DownloadRecord? = nil) {
        guard EpisodePlaybackIdentity.usesSeriesLifecycle(type: type) else { return }
        var possibleFinales: [Int: DownloadRecord] = [:]
        var firstEpisodeSeasons: Set<Int> = []
        for candidate in records where candidate.contentId == libraryID && candidate.type == type {
            guard let season = candidate.season, season > 0, season < Int.max,
                  let episode = candidate.episode, episode > 0 else { continue }
            if episode == 1, candidate.state != .failed { firstEpisodeSeasons.insert(season) }
            if episode > (possibleFinales[season]?.episode ?? 0) { possibleFinales[season] = candidate }
        }
        let seasons = if let start = launch?.season {
            possibleFinales.keys.filter { $0 >= start }.sorted()
        } else {
            possibleFinales.keys.sorted(by: >)
        }
        for season in seasons {
            guard seasonBoundaryRequests.count < 2 else { return }
            guard firstEpisodeSeasons.contains(season + 1), let candidate = possibleFinales[season] else { continue }
            if let added, added.id != candidate.id,
               !(added.season == season + 1 && added.episode == 1) { continue }
            refreshSeasonBoundary(for: candidate, owner: owner, startingFrom: launch)
        }
        if let launch {
            refreshSeasonBoundary(for: launch, owner: owner, startingFrom: launch)
        } else if added == nil {
            for candidate in records where candidate.contentId == libraryID && candidate.type == type
                && candidate.seasonBoundary != nil {
                guard seasonBoundaryRequests.count < 2 else { return }
                refreshSeasonBoundary(for: candidate, owner: owner)
            }
        }
    }

    private func refreshSeasonBoundary(for candidate: DownloadRecord, owner: PlaybackMutationTarget,
                                       startingFrom launch: DownloadRecord? = nil) {
        guard seasonBoundaryRequests.count < 2, !seasonBoundaryRequests.contains(candidate.id),
              let original = record(id: candidate.id), original.playbackMeta == candidate.playbackMeta,
              let season = original.season, season > 0, season < Int.max,
              let episode = original.episode, episode > 0 else { return }
        let id = candidate.id
        let meta = original.playbackMeta
        let saved = original.seasonBoundary
        let stillCurrent: @MainActor @Sendable () -> Bool = { [weak self] in
            guard let self, !Task.isCancelled, ConnectivityMonitor.shared.launchOffline != nil,
                  !ConnectivityMonitor.shared.isOffline, ProfileStore.shared.active?.isKids != true,
                  owner.stillOwnsCurrentContext(core: CoreBridge.shared),
                  let current = self.record(id: id), current.state != .failed,
                  current.playbackMeta == meta, current.seasonBoundary == saved else { return false }
            if let launch {
                guard let origin = self.record(id: launch.id), origin.state == .completed,
                      origin.playbackMeta == launch.playbackMeta else { return false }
            }
            return true
        }
        let savedMatches = saved?.matches(meta, successorVideoID: "\(meta.libraryId):\(season + 1):1") == true
        guard stillCurrent(), savedMatches || DownloadRecord.seasonRolloverSuccessorID(after: meta, in: records) != nil
        else { return }
        seasonBoundaryRequests.insert(id)
        Task { @MainActor [weak self] in
            defer { self?.seasonBoundaryRequests.remove(id) }
            let result = await TMDBClient.downloadSeasonBoundary(
                libraryID: meta.libraryId, season: season, episode: episode, replacing: saved, stillCurrent: stillCurrent
            )
            guard stillCurrent(), let self else { return }
            let verified = result.replacement(for: saved)
            guard verified != saved else { return }
            // Changed canonical evidence retires the old proof even if the new pair cannot be installed.
            let replacement = verified.flatMap { boundary in
                DownloadRecord.seasonRolloverSuccessorID(after: meta, in: self.records).flatMap { successorID in
                    boundary.matches(meta, successorVideoID: successorID) ? boundary : nil
                }
            }
            guard replacement != saved else { return }
            self.update(id: id) { $0.seasonBoundary = replacement }
        }
    }

    private func hasValidPlaybackFile(_ record: DownloadRecord) -> Bool {
        validatedPlaybackURL(for: record) != nil
    }

    private func validatedPlaybackURL(for record: DownloadRecord) -> URL? {
        // A misplaced archive marker cannot confer ordinary device-wide file access.
        guard record.remoteURL != "vortx-offline://server" else { return nil }
        if let relative = record.hlsRelativePath {
            guard record.macDownloadLocationID == nil else { return nil }
            #if os(iOS)
            guard DownloadRecord.isSafeHLSPackageRelativePath(relative) else { return nil }
            let candidate = fileURL(for: record)
            guard DownloadPackageSize.relativePath(for: candidate) == relative,
                  fileManager.isReadableFile(atPath: candidate.path) else { return nil }
            return candidate.resolvingSymlinksInPath()
            #else
            return nil
            #endif
        }
        guard DownloadRecord.isManagedProgressiveFilename(record.localFilename, id: record.id) else { return nil }
        guard let candidate = storedFileURL(for: record) else { return nil }
        let resolved = candidate.resolvingSymlinksInPath()
        let managedDirectory = candidate.deletingLastPathComponent().resolvingSymlinksInPath()
        guard resolved.deletingLastPathComponent().path == managedDirectory.path,
              resolved.lastPathComponent == candidate.lastPathComponent,
              let attributes = try? candidate.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]),
              attributes.isRegularFile == true, attributes.isSymbolicLink == false,
              let size = attributes.fileSize, record.acceptsProgressivePlaybackSize(size),
              fileManager.isReadableFile(atPath: resolved.path) else { return nil }
        #if os(macOS)
        if record.macDownloadLocationID != nil, !hasInstalledMacTransfer(record) { return nil }
        #endif
        return resolved
    }

    #if os(macOS)
    func hasInstalledMacTransfer(_ record: DownloadRecord) -> Bool {
        guard let location = record.macDownloadLocationID,
              let expected = record.macDownloadStagedBytes, expected > 0,
              let expectedFileID = record.macDownloadStagedFileID,
              let filename = record.macDownloadFilename else { return false }
        return MacDownloadLocations.shared.matchesInstalledFile(location: location, filename: filename,
                                                                 fileID: expectedFileID, bytes: expected)
    }
    #endif

    /// True when a completed (or in-flight) download already exists for this exact video; drives the
    /// "Downloaded" / "Downloading" state on a source row so a user can't queue a title twice.
    func hasDownload(videoId: String) -> Bool {
        records.contains { $0.videoId == videoId && $0.state != .failed }
    }

    func upsert(_ record: DownloadRecord) {
        let record = record.forLocalIndex
        pendingProgressRecords.removeValue(forKey: record.id)
        var next = records
        if let idx = next.firstIndex(where: { $0.id == record.id }) {
            next[idx] = record
        } else {
            next.insert(record, at: 0)
        }
        for index in next.indices where record.contradictsSeasonBoundary(of: next[index]) {
            pendingProgressRecords[next[index].id]?.seasonBoundary = nil
            next[index].seasonBoundary = nil
        }
        records = next
        persist()
    }

    /// Mutate a record in place (progress / state transitions) and persist. No-op if the id is gone
    /// (e.g. the user deleted the row while a late delegate callback arrived).
    /// `persistIndex: false` is for high-frequency PROGRESS ticks (#24): they are coalesced across all active
    /// downloads and published as one array snapshot at most every 0.5s. State transitions remain immediate.
    func update(id: UUID, persistIndex: Bool = true, _ mutate: (inout DownloadRecord) -> Void) {
        guard let idx = records.firstIndex(where: { $0.id == id }) else { return }
        if !persistIndex {
            var copy = pendingProgressRecords[id] ?? records[idx]
            mutate(&copy)
            pendingProgressRecords[id] = copy.forLocalIndex
            scheduleProgressPublish()
            return
        }
        var copy = pendingProgressRecords.removeValue(forKey: id) ?? records[idx]
        mutate(&copy)
        records[idx] = copy.forLocalIndex
        persist()
    }

    /// Mutate several records and persist the index once: an account boundary changes many records at a
    /// time, and each single update writes the whole index. Ids that are gone are skipped.
    func update(ids: [UUID], _ mutate: (inout DownloadRecord) -> Void) {
        var next = records
        var changed = false
        for id in ids {
            guard let idx = next.firstIndex(where: { $0.id == id }) else { continue }
            var copy = pendingProgressRecords.removeValue(forKey: id) ?? next[idx]
            mutate(&copy)
            next[idx] = copy.forLocalIndex
            changed = true
        }
        guard changed else { return }
        records = next
        persist()
    }

    private func scheduleProgressPublish() {
        guard progressPublishTask == nil else { return }
        progressPublishTask = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .milliseconds(500)) }
            catch { return }
            self?.publishPendingProgress()
        }
    }

    private func publishPendingProgress() {
        defer { progressPublishTask = nil }
        guard !pendingProgressRecords.isEmpty else { return }
        var next = records
        for (id, pending) in pendingProgressRecords {
            if let idx = next.firstIndex(where: { $0.id == id }) { next[idx] = pending }
        }
        pendingProgressRecords.removeAll(keepingCapacity: true)
        records = next
    }

    /// Remove a record AND its on-disk file. The caller (DownloadManager) is responsible for cancelling
    /// any live URLSession task first.
    func remove(id: UUID) {
        remove(id: id, requiringFile: nil)
    }

    /// A confirmed deletion from Offline never drains the download queue. Keep the row on a
    /// storage failure and refuse stale or ambiguous file selections.
    func remove(id: UUID, requiringFile expected: URL?) {
        guard let idx = records.firstIndex(where: { $0.id == id }) else { return }
        if records[idx].state == .completed {
            guard diskOperation == nil, !FullscreenPlaybackGate.shared.playerActive,
                  !CoreBridge.shared.playerActive else { return }
        }
        let record = records[idx]
        if let expected {
            guard record.state == .completed, records.lastIndex(where: { $0.id == id }) == idx,
                  validatedPlaybackURL(for: record) == expected else { return }
        }
        if record.isHLSPackage {
            // An invalid index row can still be removed without unlinking an unowned asset.
            #if os(iOS)
            if record.state == .completed, record.localFilename == "\(id.uuidString).movpkg",
               let url = validatedPlaybackURL(for: record),
               !records.enumerated().contains(where: { offset, other in
                   offset != idx && other.isHLSOffline && fileURL(for: other).resolvingSymlinksInPath().path == url.path
               }) {
                try? fileManager.removeItem(at: url)
            }
            #endif
        } else {
            guard DownloadRecord.isManagedProgressiveFilename(record.localFilename, id: record.id),
                  let url = storedFileURL(for: record) else { return }
            #if os(macOS)
            if let location = record.macDownloadLocationID {
                let locations = MacDownloadLocations.shared
                if let filename = record.macDownloadFilename, let fileID = record.macDownloadStagedFileID,
                   !locations.removeOwnedFile(location: location, filename: filename, fileID: fileID,
                                              bytes: record.macDownloadStagedBytes) { return }
            } else {
                try? fileManager.removeItem(at: url)
            }
            #else
            try? fileManager.removeItem(at: url)
            #endif
        }
        if let expected, fileManager.fileExists(atPath: expected.path) { return }
        #if os(iOS) || os(macOS)
        DownloadSubtitleFile.removeDownload(id, in: DownloadSubtitleFile.applicationSupport)
        #endif
        pendingProgressRecords.removeValue(forKey: id)
        packageScans[id] = nil
        if packageSizes[id] != nil { packageSizes[id] = nil }
        records.remove(at: idx)
        persist()
    }

    // MARK: Storage review

    var hasReviewableRemovals: Bool {
        guard !recentlyRemoved.isEmpty, let access = DownloadDiskAccess() else { return false }
        return recentlyRemoved.contains(where: access.viewer.admits)
    }

    func beginDiskOperation(_ token: UUID, volume: Int32, bytes: Int64) throws {
        guard diskOperation == nil else { throw DownloadDisk.Failure.busy }
        diskOperation = token
        diskReservation = (volume, bytes)
    }

    func updateDiskReservation(_ token: UUID, remaining: Int64) {
        if diskOperation == token { diskReservation?.bytes = remaining }
    }

    func reservedCopyBytes(on directory: URL) -> Int64 {
        guard let reservation = diskReservation else { return 0 }
        if let root = try? DownloadDisk.Local(directory, directory: true),
           root.info.st_dev != reservation.volume { return 0 }
        return reservation.bytes
    }

    func endDiskOperation(_ token: UUID) {
        if diskOperation == token {
            diskOperation = nil
            diskReservation = nil
        }
    }

    func diskEntry(_ row: DownloadRecord, playable: Bool = false) -> DownloadDisk.Entry {
        if row.isHLSPackage {
            #if os(iOS)
            return DownloadDisk.package(row, home: URL(fileURLWithPath: NSHomeDirectory()), playable: playable,
                                        measured: packageBytes(row))
            #else
            return .init(record: row, state: .unavailable)
            #endif
        }
        guard DownloadDisk.managedName(row) != nil else { return .init(record: row, state: .unavailable) }
        return DownloadDisk.inspect(row, directory: storedFileURL(for: row)?.deletingLastPathComponent())
    }

    func acceptsDiskEntry(_ item: DownloadDisk.Entry, access: DownloadDiskAccess, token: UUID? = nil) -> Bool {
        let row = item.record
        guard diskOperation == token, permitsLibrary, access.current, access.viewer.admits(row),
              !FullscreenPlaybackGate.shared.playerActive, !CoreBridge.shared.playerActive,
              DownloadManager.shared.storageTransferIsIdle(row.id),
              row.state == .completed, row.taskIdentifier == nil, pendingProgressRecords[row.id] == nil,
              (item.removed ? recentlyRemoved : records).contains(row) else { return false }
        let all = records + recentlyRemoved
        guard all.filter({ $0.id == row.id }).count == 1 else { return false }
        if let relative = row.hlsRelativePath {
            guard !all.contains(where: { $0.id != row.id && $0.hlsRelativePath == relative }) else { return false }
        } else if let location = row.macDownloadLocationID {
            guard !all.contains(where: { $0.id != row.id && $0.macDownloadLocationID == location &&
                DownloadDisk.managedName($0) == DownloadDisk.managedName(row) }) else { return false }
        }
        let now = diskEntry(row, playable: item.state == .completed)
        return now.identity == item.identity && now.state == item.state && access.current
    }

    /// Only the active slice feeds playback, scheduling and account adoption. Keep both
    /// slices in one atomic index so an interrupted removal or restore cannot lose a row.
    func changeDiskEntry(_ item: DownloadDisk.Entry, action: DownloadDisk.Action, access: DownloadDiskAccess,
                         token: UUID? = nil) throws {
        let row = item.record
        guard acceptsDiskEntry(item, access: access, token: token),
              let index = try? DownloadDisk.Local(directory, directory: true),
              try index.identity(of: indexURL.lastPathComponent) != nil else { throw DownloadDisk.Failure.changed }
        var active = records, removed = recentlyRemoved
        switch action {
        case .remove:
            let hidden = try item.removing(for: access.viewer)
            active.removeAll { $0.id == row.id }
            removed.insert(hidden, at: 0)
        case .restore:
            let restored = try item.restoring(for: access.viewer)
            guard !active.contains(where: { $0.videoId == row.videoId && $0.state != .failed })
            else { throw DownloadDisk.Failure.duplicate }
            removed.removeAll { $0.id == row.id }
            active.append(restored)
            active.sort { $0.addedAt > $1.addedAt }
        case .delete:
            guard item.canDelete, access.current else { throw DownloadDisk.Failure.changed }
            if row.isHLSPackage {
                #if os(iOS)
                try item.deletePackage(home: URL(fileURLWithPath: NSHomeDirectory()), for: access.viewer)
                #else
                throw DownloadDisk.Failure.unavailable
                #endif
            } else {
                guard let root = storedFileURL(for: row)?.deletingLastPathComponent() else {
                    throw DownloadDisk.Failure.unavailable
                }
                try item.deleteFile(in: root, for: access.viewer)
            }
            removed.removeAll { $0.id == row.id }
        }
        do {
            guard index.current, access.current else { throw DownloadDisk.Failure.changed }
            try writeIndex(active, removed: removed)
        } catch {
            if action == .delete { throw DownloadDisk.Failure.receipt }
            throw error
        }
        recentlyRemoved = removed
        records = active
        if action == .delete {
            packageScans[row.id] = nil
            packageSizes[row.id] = nil
            #if os(iOS) || os(macOS)
            DownloadSubtitleFile.removeDownload(row.id, in: DownloadSubtitleFile.applicationSupport)
            #endif
        } else if action == .restore, row.isHLSPackage {
            measureInstalledPackage(row)
        }
    }

    // MARK: Storage usage

    private static let packageQueue = DispatchQueue(label: "VortX.DownloadPackageSize", qos: .utility)
    private var packageScans: [UUID: UUID] = [:]
    @Published private var packageSizes: [UUID: (path: String, addedAt: Date, size: DownloadPackageSize)] = [:]

    /// Queue one serial scan at install or index reconciliation. Published snapshots do not affect
    /// record equality, which is also used for playback and deletion ownership.
    func measureInstalledPackage(_ record: DownloadRecord) {
        let id = record.id
        packageScans[id] = nil
        if packageSizes[id] != nil { packageSizes[id] = nil }
        guard record.state == .completed, let path = record.hlsRelativePath,
              let package = validatedPlaybackURL(for: record) else { return }
        let scan = UUID()
        let addedAt = record.addedAt
        packageScans[id] = scan
        Self.packageQueue.async { [weak self] in
            let size = DownloadPackageSize.measure(package)
            Task { @MainActor [weak self] in
                guard let self, self.packageScans[id] == scan else { return }
                self.packageScans[id] = nil
                guard let size, let row = self.record(id: id) ?? self.recentlyRemoved.first(where: { $0.id == id }),
                      row.state == .completed, row.hlsRelativePath == path, row.addedAt == addedAt else { return }
                self.packageSizes[id] = (path, addedAt, size)
            }
        }
    }

    func packageBytes(_ record: DownloadRecord) -> Int64? {
        guard record.state == .completed, let item = packageSizes[record.id],
              item.addedAt == record.addedAt, item.path == record.hlsRelativePath else { return nil }
        return item.size.logicalBytes
    }

    private func storageBytes(of rows: [DownloadRecord], onDisk: Bool) -> Int64? {
        var sum: Int64 = 0
        for record in rows {
            let bytes: Int64
            if record.isHLSPackage {
                if record.hlsRelativePath == nil, record.state == .queued || record.state == .failed,
                   record.fractionComplete == 0 { continue }
                guard let measured = packageBytes(record) else { return nil }
                bytes = measured
            } else if onDisk {
                #if os(macOS)
                if record.macDownloadLocationID != nil,
                   record.state != .completed || !hasInstalledMacTransfer(record) { continue }
                #endif
                guard let url = storedFileURL(for: record),
                      let attrs = try? fileManager.attributesOfItem(atPath: url.path),
                      let size = (attrs[.size] as? NSNumber)?.int64Value else { continue }
                bytes = size
            } else {
                bytes = max(record.bytesDone, record.bytesTotal)
            }
            guard bytes >= 0, sum <= Int64.max - bytes else { return nil }
            sum += bytes
        }
        return sum
    }

    func formattedTotalSize() -> String {
        guard let bytes = storageBytes(of: records, onDisk: true) else { return "—" }
        return ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    /// A local media probe must be revalidated against the same row and selected volume.
    func tripDuration(_ row: DownloadRecord) async -> UInt64? {
        guard permitsLibrary, !row.isHLSPackage, row.state == .completed,
              record(id: row.id) == row, let url = validatedPlaybackURL(for: row) else { return nil }
        let measured = await DownloadTripDuration.read(url)
        guard !Task.isCancelled, permitsLibrary, record(id: row.id) == row,
              validatedPlaybackURL(for: row) == url else { return nil }
        return measured
    }

    /// Called only for the exact verified inventory. Never use progress or a transfer estimate
    /// to establish the size of a completed file, or fall back to another mounted directory.
    func tripBytes(_ row: DownloadRecord) -> Int64? {
        guard permitsLibrary, row.state == .completed, record(id: row.id) == row,
              let url = validatedPlaybackURL(for: row) else { return nil }
        if row.isHLSPackage { return packageBytes(row) }
        guard let count = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize, count > 0 else { return nil }
        return Int64(count)
    }

    /// Rows and groups read the in-memory index and measurements only.
    func recordedSize(of records: [DownloadRecord]) -> String {
        guard let bytes = storageBytes(of: records, onDisk: false) else { return "—" }
        return ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    // MARK: Grouping (per-show download folders)

    /// Directory existence alone cannot establish that AVFoundation still has the offline media.
    func isAvailableInReady(_ record: DownloadRecord) async -> Bool {
        guard record.state == .completed, let url = validatedPlaybackURL(for: record) else { return false }
        guard record.hlsRelativePath != nil else { return true }
        #if os(iOS)
        guard url.isFileURL else { return false }
        let playable = await Task.detached(priority: .utility) {
            AVURLAsset(url: url).assetCache?.isPlayableOffline == true
        }.value
        return playable && !Task.isCancelled && validatedPlaybackURL(for: record) == url
        #else
        return false
        #endif
    }

    func readyDownloads() async -> [DownloadGroup] {
        guard permitsLibrary else { return [] }
        let completed = records.filter { $0.state == .completed }
        var ready = Set<UUID>()
        for record in completed {
            // The store resolves security-scoped paths on the main actor. Yield between records.
            await Task.yield()
            guard !Task.isCancelled else { return [] }
            if await isAvailableInReady(record) { ready.insert(record.id) }
        }
        guard !Task.isCancelled, completed == records.filter({ $0.state == .completed }) else { return [] }
        return groupedDownloads(readyIDs: ready)
    }

    /// The device's downloads as per-show FOLDERS (one group per series) plus standalone movies, derived on
    /// demand from the flat `records` index. This is a pure DERIVATION: it adds no persisted state and does
    /// NOT change the on-disk layout (files stay flat under the Downloads dir / their system-managed
    /// `.movpkg`), so the relocated-container path rebuild + the off-main destination resolver keep working
    /// unchanged, and nothing here touches a `libraryItem` document.
    ///
    /// GROUP ORDER is newest-activity-first, matching the flat list (`records` is already `addedAt`-desc, so
    /// the first record of each key marks the group's newest activity). WITHIN a show folder the episodes are
    /// sorted by SEASON then EPISODE ascending, regardless of the order they were downloaded in, with any
    /// episode missing a season/episode number sinking to the end (tie-broken oldest-first) so the folder
    /// always reads S1E1, S1E2, S2E1 ... A movie (or a series record carrying no season/episode) forms its own
    /// single-item group and renders as a plain row. Exposed on the store so BOTH the Apple TV downloads
    /// screen and the iOS downloads screen can render the same folders from one source of truth.
    func groupedDownloads(readyIDs: Set<UUID>? = nil) -> [DownloadGroup] {
        guard permitsLibrary else { return [] }
        var order: [String] = []                       // group keys in newest-first encounter order
        var byKey: [String: [DownloadRecord]] = [:]
        for record in records {
            if let readyIDs, !readyIDs.contains(record.id) { continue }
            if record.remoteURL == "vortx-offline://server" { continue }
            let key = record.groupingKey
            if byKey[key] == nil { order.append(key) }
            byKey[key, default: []].append(record)
        }
        return order.compactMap { key -> DownloadGroup? in
            guard let items = byKey[key], let head = items.first else { return nil }
            let sorted = head.usesSeriesLifecycle ? items.sorted(by: DownloadRecord.episodeOrder) : items
            return DownloadGroup(id: key, title: head.name, poster: head.poster,
                                 type: head.type, records: sorted)
        }
    }

}

/// One admitted physical download. Paths are derived from the current store at each launch.
struct AppleDownloadedPlayback {
    let record: DownloadRecord
    let url: URL
    var consecutiveAutoAdvances = 0
    fileprivate var seasonRollover: DownloadSeasonRolloverWitness?
    var isSeasonRollover: Bool { seasonRollover != nil }
    var macWasFullScreenAtOpen: Bool?
    private let profileID: UUID?
    private let isKids: Bool
    private let owner: PlaybackMutationTarget
    private var offlineInitialMount: DownloadedContinueWatchingInitialMount?
    private(set) var offlineViewer: OfflineViewer?
    private var savedSource: ServerSavedOriginal?
    private var offlineFileStamp: OfflineFileStamp?

    @MainActor func forOfflineViewer(_ viewer: OfflineViewer, source: ServerSavedOriginal? = nil) -> Self {
        var copy = self
        copy.offlineViewer = viewer
        copy.savedSource = source
        if source == nil { copy.offlineFileStamp = OfflineFileStamp(url, record: record) }
        return copy
    }

    @MainActor init(record: DownloadRecord, url: URL) {
        self.record = record
        self.url = url
        profileID = ProfileStore.shared.activeID
        isKids = ProfileStore.shared.active?.isKids == true
        owner = PlaybackMutationTarget.capture(core: CoreBridge.shared)
    }

    @MainActor func ownsCurrentContext(core: CoreBridge) -> Bool {
        offlineViewer?.currentlyAdmitted != false && DownloadStore.shared.permitsLibrary && profileID == ProfileStore.shared.activeID
            && isKids == (ProfileStore.shared.active?.isKids == true)
            && owner.stillOwnsCurrentContext(core: core)
    }

    @MainActor func offlineSuccessor(_ next: Self?) -> Self? {
        guard let offlineViewer else { return next }
        guard offlineViewer.currentlyAdmitted, savedSource == nil, let next,
              offlineViewer.includes(next.record) else { return nil }
        return next.forOfflineViewer(offlineViewer)
    }

    @MainActor func requiringConfirmedOfflineAtInitialMount() -> Self {
        var copy = self
        copy.offlineInitialMount = DownloadedContinueWatchingInitialMount()
        return copy
    }

    @MainActor func permitsInitialMount(revalidated: Self) -> Bool {
        guard let offlineInitialMount else { return true }
        return offlineInitialMount.admit(
            confirmedOffline: ConnectivityMonitor.shared.hasConfirmedOfflinePath,
            exactCopy: record == revalidated.record && url == revalidated.url
        )
    }

    @MainActor func revalidated() -> Self? {
        guard ownsCurrentContext(core: CoreBridge.shared) else { return nil }
        if let savedSource {
            guard let offlineViewer, savedSource.offlineRecord == record,
                  OfflineLibrary.shared.open(savedSource, viewer: offlineViewer) == url else { return nil }
            return self
        }
        guard var current = DownloadStore.shared.playableDownload(id: record.id, expected: record.playbackMeta)
        else { return nil }
        if let offlineViewer {
            guard current.record == record, current.url == url,
                  let offlineFileStamp, OfflineFileStamp(url, record: record) == offlineFileStamp else { return nil }
            current.offlineViewer = offlineViewer
            current.offlineFileStamp = offlineFileStamp
        }
        if let seasonRollover {
            guard DownloadStore.shared.stillAdmitsSeasonRollover(seasonRollover, candidate: current.record) else { return nil }
            current.seasonRollover = seasonRollover
        }
        current.consecutiveAutoAdvances = consecutiveAutoAdvances
        current.macWasFullScreenAtOpen = macWasFullScreenAtOpen
        return current
    }

    @MainActor func prepareForPlayback(
        core: CoreBridge, displayedResume: Double? = nil, refreshSeasonBoundary: Bool = true
    ) async -> (copy: Self, resume: Double)? {
        guard !Task.isCancelled, let current = revalidated() else { return nil }
        // A saved server file cannot borrow a title's position or choose a different cut automatically.
        if current.record.remoteURL == "vortx-offline://server" { return (current, 0) }
        let meta = current.record.playbackMeta
        let resume: Double
        if let displayedResume, displayedResume.isFinite, displayedResume >= 0 {
            resume = displayedResume
        } else if let cached = core.engineResumeSecondsByLibraryId(for: meta), cached.isFinite, cached > 5 {
            resume = cached
        } else if core.usesNativeProfileState {
            resume = await core.nativeResumeSeconds(for: meta, target: current.owner)
        } else {
            resume = ProfileStore.shared.resumeOffset(for: meta)
        }
        guard !Task.isCancelled, let final = current.revalidated() else { return nil }
        if let duration = final.savedSource?.offlineDuration, resume >= duration { return (final, 0) }
        if refreshSeasonBoundary, final.offlineViewer == nil, let season = final.record.season, season > 0,
           let episode = final.record.episode, episode > 0 {
            // Warm the reachable season finale even when the viewer starts on an earlier episode.
            DownloadStore.shared.refreshSeasonBoundaries(libraryID: meta.libraryId, type: meta.type,
                                                         owner: final.owner, startingFrom: final.record)
        }
        return (final, resume.isFinite ? max(0, resume) : 0)
    }
}

/// An expired peer opens the ordinary source picker, with automatic selection disabled.
/// Retain the exact episode once found. Its own source list replaces the shared metadata slot.
struct PeerDownloadDestination: View {
    let selection: DownloadManager.PeerReturn
    @EnvironmentObject private var core: CoreBridge
    @ObservedObject private var profiles = ProfileStore.shared
    @ObservedObject private var store = DownloadStore.shared
    @ObservedObject private var manager = DownloadManager.shared
    @State private var retired = false
    @State private var lookup: Lookup = .waiting
    @State private var attempt = 0
    @State private var resolved: EpisodeRoute?

    private enum Lookup { case waiting, loading, unavailable }

    private struct EpisodeRoute {
        let meta: CoreMetaItem
        let video: CoreVideo
        let ordered: [CoreVideo]
    }

    var body: some View {
        Group {
            if !retired, let record = manager.peerTitle(for: selection) {
                if let episode = selection.episode {
                    if let resolved {
                        #if os(tvOS)
                        CoreEpisodeStreams(meta: resolved.meta, video: resolved.video, season: episode.season,
                                           episodes: resolved.ordered, suppressPreferenceAutoPlay: true,
                                           keepsDownloadEpisode: true)
                        #else
                        iOSEpisodeStreams(meta: resolved.meta, video: resolved.video, season: episode.season,
                                          seasonEpisodes: resolved.ordered, suppressPreferenceAutoPlay: true,
                                          keepsDownloadEpisode: true)
                        #endif
                    } else {
                        VStack(spacing: Theme.Space.md) {
                            if lookup != .unavailable {
                                ProgressView("Finding episode…")
                            } else {
                                Text("This episode could not be matched to your catalog.")
                                Button("Try again") { attempt += 1 }
                                    .buttonStyle(PrimaryActionStyle())
                            }
                        }
                        .task(id: attempt) {
                            guard !Task.isCancelled, !retired, manager.peerTitle(for: selection) != nil else { return }
                            lookup = .loading
                            core.loadMeta(type: "series", id: selection.titleID)
                            accept(core.metaDetails)
                            try? await Task.sleep(for: .seconds(15))
                            guard !Task.isCancelled else { return }
                            lookup = .unavailable
                        }
                        .onReceive(core.metaDetailsPublisher) { accept($0) }
                        #if os(macOS)
                        .macBackAffordance()
                        #endif
                    }
                } else {
                    #if os(tvOS)
                    DetailView(type: "movie", id: record.contentId, suppressPreferenceAutoPlay: true)
                    #else
                    iOSDetailView(id: record.contentId, type: "movie", title: record.name, autoPlayOnAppear: false)
                    #endif
                }
            } else {
                Text("This download is no longer available for this profile.")
                    #if os(macOS)
                    .macBackAffordance()
                    #endif
            }
        }
        .onReceive(profiles.$activeID) { if $0 != selection.profileID { retired = true } }
        .onReceive(profiles.$profiles) { profiles in
            if !profiles.contains(where: { $0.id == selection.profileID && !$0.isKids }) { retired = true }
        }
        .onReceive(profiles.$pickedThisLaunch.dropFirst()) { if !$0 { retired = true } }
        .onReceive(store.$records) { rows in
            if !rows.contains(where: { $0.id == selection.recordID }) { retired = true }
        }
    }

    private func accept(_ details: CoreMetaDetails?) {
        guard lookup == .loading, !retired, resolved == nil, manager.peerTitle(for: selection) != nil,
              let path = details?.selected?.metaPath, path.resource == "meta", path.type == "series",
              path.id == selection.titleID, let meta = details?.meta, let videos = meta.videos else { return }
        let rows = videos.map { VortXLink.EpisodeRow(id: $0.id, season: $0.season, episode: $0.episode) }
        guard let index = selection.episodeIndex(type: meta.type, id: meta.id, rows: rows) else { return }
        let ordered = videos.sorted {
            ($0.season ?? 0, $0.episode ?? 0, $0.id) < ($1.season ?? 0, $1.episode ?? 0, $1.id)
        }
        resolved = EpisodeRoute(meta: meta, video: videos[index], ordered: ordered)
    }
}

/// Offline entry choices when a title route exists but its catalog metadata cannot be loaded.
struct DownloadedTitleChoices: View {
    let copies: [AppleDownloadedPlayback]
    let onPlay: (AppleDownloadedPlayback) -> Void

    var body: some View {
        ScrollView(.horizontal) {
            LazyHStack(spacing: Theme.Space.sm) {
                ForEach(copies, id: \.record.id) { copy in
                    Button { onPlay(copy) } label: {
                        if let season = copy.record.season, let episode = copy.record.episode {
                            Label("Play download · S\(season)E\(episode)", systemImage: "play.fill")
                        } else {
                            Label("Play downloaded", systemImage: "play.fill")
                        }
                    }
                    .buttonStyle(ChipButtonStyle())
                }
            }
        }
    }
}

/// A virtual "folder" of downloads for one show (all episodes of a series) or a single movie, derived from
/// the flat download index by `DownloadStore.groupedDownloads()`. Purely a view model: it holds no state of
/// its own and drives a grouped SwiftUI list directly (Identifiable). See `groupedDownloads()` for the
/// grouping + season/episode ordering rules.
struct DownloadGroup: Identifiable {
    /// `series:<seriesId>` for a show folder, or `movie:<videoId>` for a standalone movie.
    let id: String
    /// The show title (or movie title). For a series every episode carries the series name, so any record's
    /// `name` is the show name.
    let title: String
    let poster: String?
    /// Original persisted catalog type from the group's first record. Folder rendering uses `isShow`.
    let type: String
    /// The group's downloads: for a series, episodes sorted season-then-episode; for a movie, the one record.
    let records: [DownloadRecord]

    /// True for a derived episode group. A movie group renders as a plain row instead of a folder.
    var isShow: Bool { records.first?.usesSeriesLifecycle ?? false }
    /// Number of downloads in the folder (episode count for a show).
    var count: Int { records.count }
}

private extension JSONEncoder {
    static let downloads: JSONEncoder = {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .iso8601
        return e
    }()
}

private extension JSONDecoder {
    static let downloads: JSONDecoder = {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }()
}
