import AVFoundation
import Combine
import Foundation

/// Admission is tied to the current visit. Reconnecting a file never restores a grant or
/// creates a download, and a correction never changes the identity used by normal playback.
@MainActor final class LocalVideoRepairSession: ObservableObject {
    typealias Match = LocalVideoMatch
    enum Change { case match(Match.Target), undo, forget }
    enum Source {
        case download(DownloadRecord)
        case player(ServerSavedOriginal)
        case picked(DownloadDisk.Local)
        case absent

        var record: DownloadRecord? {
            switch self {
            case .download(let record): return record
            case .player(let copy): return copy.offlineRecord
            default: return nil
            }
        }
    }

    struct Row: Identifiable {
        let id: String
        let source: Source
        let pin: Match.Pin?
        let link: Match.Link?
        let state: Match.State
        let revision: UUID
        var original: Match.Target? { source.record.flatMap { Match.Target($0.playbackMeta) } }
        var kind: Match.Kind? { pin?.kind ?? link?.pin.kind }
        var canMatch: Bool { pin != nil && (state == .ready || state == .unknown) }
    }

    private let viewer: OfflineViewer
    private let access: DownloadDiskAccess?
    private let store = DownloadStore.shared
    private let offline = OfflineLibrary.shared
    private var retired = false
    private var snapshot: Match.Book?
    private var evidence = Set<PlaybackMeta>()
    private var selected: DownloadDisk.Local?
    private var reconnecting: String?
    @Published private(set) var rows = [Row]()
    @Published private(set) var choices = [Match.Target]()
    @Published private(set) var revision = UUID()
    @Published private(set) var notice: String?
    @Published private(set) var checking = false

    init(viewer: OfflineViewer) {
        self.viewer = viewer
        access = DownloadDiskAccess()
    }

    var current: Bool {
        !retired && viewer.currentlyAdmitted && access?.current == true && store.permitsLibrary
            && !SceneCareAccess.sharedDisplay
    }

    private func clear() {
        revision = UUID()
        rows = []
        choices = []
        snapshot = nil
        evidence.removeAll()
        checking = false
    }

    func retire() {
        guard !retired else { return }
        retired = true
        suspend()
    }

    func suspend() {
        selected = nil
        reconnecting = nil
        notice = nil
        clear()
    }

    func refresh() {
        notice = nil
        reconnecting = nil
        clear()
    }

    func reconnect(_ row: Row) {
        guard current, !checking, row.revision == revision, row.state == .unavailable, row.kind != .picked else { return }
        reconnecting = row.id
        notice = nil
        clear()
    }

    private var inventory: [DownloadRecord] {
        store.records.filter { $0.state == .completed } + store.recentlyRemoved
    }

    private func index() throws -> Match.Store {
        guard current else { throw Match.Failure.changed }
        return Match.Store(directory: try offline.matchDirectory(for: viewer), viewer: viewer.key)
    }

    private func permits(_ row: DownloadRecord) -> Bool {
        row.state == .completed && row.taskIdentifier == nil && access?.viewer.admits(row) == true
            && DownloadDisk.managedName(row) != nil
    }

    /// Re-read the admitted catalog and exact episode IDs at confirmation. No title search,
    /// history fetch or metadata dispatch is necessary, even when the device is offline.
    private func metadata(_ copies: [ServerSavedOriginal]) -> Set<PlaybackMeta> {
        let core = CoreBridge.shared
        var found = Set<PlaybackMeta>()
        func add(_ id: String, _ name: String, _ type: String, _ video: String, _ season: Int?, _ episode: Int?) {
            found.insert(PlaybackMeta(libraryId: id, videoId: video, type: type, name: name, poster: nil,
                                      season: season, episode: episode))
        }
        for row in store.records where permits(row) && viewer.includes(row) {
            add(row.contentId, row.name, row.type, row.videoId, row.season, row.episode)
        }
        for copy in copies where copy.offlineRemoved != true {
            let row = copy.offlineRecord
            add(row.contentId, row.name, row.type, row.videoId, row.season, row.episode)
        }
        for item in core.library?.catalog ?? [] where !item.indicatesLive && item.removed != true
            && item.temp != true && item.previouslyWatched != true {
            if item.type == "movie", item.behaviorHints?.defaultVideoId.map({ $0 == item.id }) != false {
                add(item.id, item.name, item.type, item.id, nil, nil)
            } else if item.type == "series", let video = item.state.videoId, video.hasPrefix(item.id + ":") {
                let pair = video.dropFirst(item.id.count + 1).split(separator: ":")
                if pair.count == 2 { add(item.id, item.name, item.type, video, Int(pair[0]), Int(pair[1])) }
            }
        }
        if let meta = core.metaDetails?.advisoryMetadata {
            // A loaded title may describe only one season. Keep unmentioned siblings, but a
            // conflicting parent, address or episode slot must veto all earlier saved evidence.
            func sameTitle(_ item: PlaybackMeta) -> Bool {
                item.type == meta.type && item.libraryId == meta.id
            }
            let title = meta.name.trimmingCharacters(in: .whitespacesAndNewlines)
            if found.contains(where: { sameTitle($0) && $0.name.trimmingCharacters(in: .whitespacesAndNewlines) != title }) {
                return found.filter { !sameTitle($0) }
            }
            let videos = meta.videos ?? []
            if meta.type == "movie" {
                guard meta.behaviorHints?.defaultVideoId.map({ $0 == meta.id }) != false,
                      videos.count <= 1, videos.allSatisfy({
                          $0.id == meta.id && $0.season == nil && $0.episode == nil && $0.labelScope.allows(meta.id)
                      }) else { return found.filter { !sameTitle($0) } }
                add(meta.id, meta.name, meta.type, meta.id, nil, nil)
            }
            if meta.type == "series" {
                let ids = Dictionary(grouping: videos, by: \.id)
                let episodes = Dictionary(grouping: videos) { [$0.season, $0.episode] }
                func unambiguous(_ video: CoreVideo) -> Bool {
                    !video.indicatesLive && video.labelScope.allows(meta.id) && ids[video.id]?.count == 1
                        && episodes[[video.season, video.episode]]?.count == 1
                }
                found = found.filter { saved in
                    guard sameTitle(saved) else { return true }
                    guard let video = ids[saved.videoId]?.first else {
                        return episodes[[saved.season, saved.episode]] == nil
                    }
                    return unambiguous(video) && video.season == saved.season && video.episode == saved.episode
                }
                for video in videos where unambiguous(video) {
                    add(meta.id, meta.name, meta.type, video.id, video.season, video.episode)
                }
            }
        }
        return found
    }

    /// File handles for the inventory are short-lived. Only the selected document and actual
    /// private playback hold an open descriptor. Mounted drive rights stay with the store.
    private func open(_ source: Source) -> (Match.Pin, DownloadDisk.Local)? {
        let url: URL
        let row: DownloadRecord
        let player: Bool
        switch source {
        case .absent: return nil
        case .picked(let handle):
            guard handle.current else { return nil }
            return (Match.Pin(picked: handle), handle)
        case .player(let copy):
            guard !store.records.contains(where: { $0.id == copy.id }),
                  !store.recentlyRemoved.contains(where: { $0.id == copy.id }),
                  let admitted = offline.open(copy, viewer: viewer) else { return nil }
            row = copy.offlineRecord
            url = admitted
            player = true
        case .download(let record):
            guard permits(record), viewer.includes(record), store.diskOperation == nil,
                  store.records.filter({ $0.id == record.id }).count == 1,
                  !store.recentlyRemoved.contains(where: { $0.id == record.id }),
                  let copy = store.playableDownload(id: record.id, expected: record.playbackMeta),
                  copy.record == record else { return nil }
            row = record
            url = copy.url
            player = false
        }
        guard let handle = try? DownloadDisk.Local(url, directory: false), handle.current else { return nil }
        let identity = DownloadDisk.Identity(handle.info)
        if !player {
            let entry = store.diskEntry(row)
            guard entry.state == .completed, entry.identity == identity else { return nil }
        }
        return (Match.Pin(record: row, player: player, identity: identity), handle)
    }

    func review() async {
        guard !Task.isCancelled else { return }
        guard current else { retire(); return }
        let request = revision
        checking = true
        defer { if request == revision { checking = false } }
        do {
            let book = try index().read()
            let copies = offline.reviewedCopies(for: viewer)
            let all = inventory
            let input = metadata(copies)
            // Keep formatting, hashing and sorting a large saved library off the UI thread.
            let worker = Task.detached(priority: .userInitiated) {
                var found = [Match.Target]()
                for meta in input {
                    try Task.checkCancellation()
                    if let target = Match.Target(meta) { found.append(target) }
                }
                return Match.choices(found)
            }
            let targets = try await withTaskCancellationHandler { try await worker.value } onCancel: { worker.cancel() }
            guard !Task.isCancelled, request == revision, current else { return }
            let counts = Dictionary(grouping: all.map(\.id) + copies.map(\.id), by: { $0 })
            var result = [Row]()
            var seen = Set<String>()
            func append(_ source: Source, id: String, removed: Bool, changed: Bool = false) {
                guard seen.insert(id).inserted else { return }
                let live = removed || changed ? nil : open(source)?.0
                let link = book.links[id]
                let state = changed ? Match.State.replaced
                    : Match.state(saved: link, live: live, removed: removed, known: targets)
                result.append(Row(id: id, source: source, pin: live, link: link, state: state, revision: request))
            }
            if let selected {
                append(.picked(selected), id: Match.Pin(picked: selected).id, removed: false, changed: !selected.current)
            }
            for row in all where permits(row) && counts[row.id]?.count == 1 {
                await Task.yield()
                guard !Task.isCancelled, request == revision, current else { return }
                let disk = store.diskEntry(row)
                append(.download(row), id: Match.Pin.key(row, player: false), removed: disk.removed,
                       changed: !disk.removed && (disk.state == .changed || disk.state == .partial))
            }
            for copy in copies where counts[copy.id]?.count == 1 {
                await Task.yield()
                guard !Task.isCancelled, request == revision, current else { return }
                let checked = offline.reviewedFile(copy, viewer: viewer)
                let changed = checked.map { !$0.intact && FileManager.default.fileExists(atPath: $0.file.path) } ?? false
                append(.player(copy), id: Match.Pin.key(copy.offlineRecord, player: true),
                       removed: copy.offlineRemoved == true, changed: copy.offlineRemoved != true && changed)
            }
            for link in book.links.values.sorted(by: { $0.pin.id < $1.pin.id }) where !seen.contains(link.pin.id) {
                append(.absent, id: link.pin.id, removed: link.pin.kind != .picked)
            }
            guard !Task.isCancelled, request == revision, current else { return }
            guard all == inventory, metadata(offline.reviewedCopies(for: viewer)) == input,
                  try index().read() == book else { clear(); return }
            evidence = input
            snapshot = book
            choices = targets
            rows = result
            if let reconnecting {
                notice = result.first(where: { $0.id == reconnecting })?.state == .ready
                    ? String(localized: "The original video is available again.")
                    : String(localized: "Couldn’t reconnect this copy. Check its file and title.")
                self.reconnecting = nil
            }
        } catch {
            if !Task.isCancelled, current, request == revision {
                rows = []
                snapshot = nil
                evidence.removeAll()
                reconnecting = nil
                choices = []
                notice = String(localized: "Couldn’t read local matches. Check storage and try again.")
            }
        }
    }

    func apply(_ action: Change, to row: Row) {
        guard current, !Task.isCancelled, !checking, row.revision == revision, let snapshot else { return }
        do {
            let next: Match.Book
            switch action {
            case .forget:
                guard let link = row.link else { throw Match.Failure.changed }
                next = snapshot.forgetting(link)
            case .match, .undo:
                guard row.canMatch, let pin = row.pin, open(row.source)?.0 == pin else { throw Match.Failure.changed }
                guard metadata(offline.reviewedCopies(for: viewer)) == evidence else { throw Match.Failure.changed }
                if case .match(let target) = action {
                    next = try snapshot.setting(target, on: pin, in: choices)
                } else {
                    next = try snapshot.undoing(pin, in: choices)
                }
            }
            try index().commit(next, replacing: snapshot) {
                guard current, row.revision == revision else { return false }
                if case .forget = action { return true }
                return open(row.source)?.0 == row.pin
            }
            if case .forget = action, row.kind == .picked, selected.map({ Match.Pin(picked: $0).id }) == row.id {
                selected = nil
            }
            notice = String(localized: "Local match updated. The original is unchanged.")
        } catch Match.Failure.changed {
            notice = String(localized: "The file or title changed. Review the current details before matching again.")
        } catch {
            notice = String(localized: "Couldn’t save this local match. Check storage or remove an old match.")
        }
        clear()
    }

    #if !os(tvOS)
    func pick(_ url: URL, reconnecting row: Row?) async {
        let request = revision
        guard current, !Task.isCancelled, !checking, row == nil || row?.revision == request else { return }
        checking = true
        defer { if request == revision { checking = false } }
        do {
            guard ["mp4", "m4v", "mov"].contains(url.pathExtension.lowercased()),
                  DownloadDiskCopy.isOutsideLibrary(url, support: DownloadStore.downloadsDirectory.deletingLastPathComponent())
            else { throw Match.Failure.changed }
            let source = try DownloadDiskCopy.Source(url)
            let pin = Match.Pin(picked: source.handle)
            if let row, row.link?.pin != pin { throw Match.Failure.changed }
            let asset = AVURLAsset(url: url, options: [AVURLAssetReferenceRestrictionsKey: AVAssetReferenceRestrictions.forbidAll.rawValue])
            let (playable, protected, duration) = try await asset.load(.isPlayable, .hasProtectedContent, .duration)
            guard current, !Task.isCancelled, request == revision else { return }
            guard playable, !protected, duration.seconds.isFinite, duration.seconds > 0, source.handle.current,
                  try await !asset.loadTracks(withMediaType: .video).isEmpty, source.handle.current
            else { throw Match.Failure.changed }
            guard current, !Task.isCancelled, request == revision else { return }
            selected = source.handle
            notice = row == nil ? nil : String(localized: "Reconnected for this visit.")
        } catch {
            guard current, !Task.isCancelled, request == revision else { return }
            notice = row == nil ? String(localized: "Choose an unprotected MP4, M4V or MOV on a local drive outside app storage.")
                : String(localized: "This isn’t the same available video. Choose the original file.")
        }
        clear()
    }

    func cancelPick() {
        if let selected, snapshot?.links[Match.Pin(picked: selected).id] == nil { self.selected = nil }
        refresh()
    }
    #endif

    func play(_ row: Row) -> PrivatePlaybackSession? {
        guard current, !Task.isCancelled, !checking, row.revision == revision, row.state == .ready,
              let snapshot, (try? index().read()) == snapshot,
              let (pin, handle) = open(row.source), pin == row.pin else { return nil }
        if let link = row.link {
            guard link.pin == pin, metadata(offline.reviewedCopies(for: viewer)) == evidence,
                  choices.contains(link.target) else { return nil }
        }
        let session = PrivatePlaybackSession(localFile: handle.url) { [viewer, store, offline] in
            #if os(iOS) && !CINEMA_UI_SMOKE_RENDERER
            let cast = GoogleCastManager.shared.state
            guard !cast.owned, !cast.connecting, !cast.suspended else { return false }
            #endif
            guard handle.current, viewer.currentlyAdmitted, store.permitsLibrary,
                  !WatchPartyLobby.shared.connected, !SceneCareAccess.sharedDisplay else { return false }
            switch row.source {
            case .download(let record):
                return viewer.includes(record) && store.record(id: record.id) == record
                    && store.playableDownload(id: record.id, expected: record.playbackMeta)?.url == handle.url
            case .player(let copy): return offline.open(copy, viewer: viewer) == handle.url
            case .picked: return true
            case .absent: return false
            }
        }
        guard let session, session.claim(routeCurrent: current) else { return nil }
        return session
    }
}
