import Foundation
import AVFoundation
import Combine
#if canImport(UIKit)
import UIKit
#elseif os(macOS)
import AppKit
#endif

enum DownloadStartDisposition: Equatable {
    case started
    case rejected
    case deferred
}

struct DownloadSchedulerCoordinator {
    enum Transport: Equatable {
        case byte
        case hls

        var weight: Int { 1 }
    }

    private(set) var pendingReconciliationCallbacks = 0
    private(set) var drainInProgress = false
    private(set) var drainRequested = false

    var admissionAllowed: Bool { pendingReconciliationCallbacks == 0 && !drainInProgress }

    mutating func beginDrain() -> Bool {
        guard admissionAllowed else {
            drainRequested = true
            return false
        }
        drainInProgress = true
        drainRequested = false
        return true
    }

    /// Releases the active drain and reports whether one coalesced pass should run after release.
    mutating func finishDrain() -> Bool {
        guard drainInProgress else { return false }
        drainInProgress = false
        return drainRequested && pendingReconciliationCallbacks == 0
    }

    mutating func beginReconciliation(callbackCount: Int) {
        guard callbackCount > 0 else { return }
        pendingReconciliationCallbacks += callbackCount
    }

    /// Returns true only when this callback drains the final outstanding reconciliation claim.
    mutating func completeReconciliationCallback() -> Bool {
        guard pendingReconciliationCallbacks > 0 else { return false }
        pendingReconciliationCallbacks -= 1
        return pendingReconciliationCallbacks == 0
    }

    @discardableResult
    static func drain<Item>(
        limit: Int,
        activeWeight: inout Int,
        queued: [Item],
        transport: (Item) -> Transport,
        start: (Item) -> DownloadStartDisposition
    ) -> [DownloadStartDisposition] {
        var dispositions: [DownloadStartDisposition] = []
        for item in queued {
            let weight = transport(item).weight
            guard activeWeight + weight <= limit else { continue }
            let disposition = start(item)
            dispositions.append(disposition)
            if disposition == .started { activeWeight += weight }
        }
        return dispositions
    }

    static func postMutationValue<Value>(_ fallback: Value, current: () -> Value?) -> Value {
        current() ?? fallback
    }
}

enum DownloadSourceClassification: Equatable {
    case byte
    case hls
}

enum DownloadSourceClassifier {
    static func classify(url: URL, hintedFilename: String?) -> DownloadSourceClassification {
        if url.pathExtension.lowercased() == "m3u8" { return .hls }
        if let hintedFilename,
           URL(fileURLWithPath: hintedFilename).pathExtension.lowercased() == "m3u8" { return .hls }
        return .byte
    }
}

/// Resolution/fallback intent belongs to the caller that requested the download, including retries
/// after its view disappeared. It must not acquire a successor profile's native NNTP authority, and what
/// it resolves belongs to the account owner of the device when it was requested: once another owner takes
/// the device (a sign-out, or another account), the request resolves and queues nothing more.
@MainActor
struct NativeDownloadOwner {
    private let target = PlaybackMutationTarget.capture(core: CoreBridge.shared)
    private let peerPublication = currentPeerPublication
    private let originalViewer = RecommendationFeedback.shared.viewer

    var tripStamp: String? {
        guard let originalViewer, originalViewer.target == target, isCurrent, ownsDevice,
              originalViewer == RecommendationFeedback.shared.viewer else { return nil }
        return originalViewer.stamp
    }
    private static var currentPeerPublication: UUID? {
        #if VORTX_NO_EMBEDDED_SERVER
        return nil
        #elseif os(macOS)
        return NodeServer.nativeDownloadPublication
        #else
        return VortxNativeServer.nativeDownloadPublication
        #endif
    }

    /// Local peer URLs are short-lived capabilities, including old rows from before the marker.
    /// A remote debrid resolution can also carry isTorrent. Leave that and custom LAN hosts alone.
    nonisolated static func isLocalPeer(_ raw: String, isTorrent: Bool) -> Bool {
        guard let parts = URLComponents(string: raw), let host = parts.host?.lowercased(),
              host == "127.0.0.1" || host == "localhost" || host == "[::1]" || host == "::1" else { return false }
        return isTorrent || parts.path.range(of: #"^/[a-fA-F0-9]{40}/[0-9]+$"#, options: .regularExpression) != nil
    }

    func ownsPeer(_ url: URL) -> Bool {
        guard isCurrent, ownsDevice, let peerPublication, !PlaybackSettings.torrentsDisabled,
              !StremioServer.isCustom, let port = url.port, (1...65535).contains(port),
              StremioServer.embedded == "http://127.0.0.1:\(port)" else { return false }
        return peerPublication == Self.currentPeerPublication
    }

    func allowsPeer(_ stream: CoreStream, url: URL) -> Bool {
        // Even a movie can be a pack. Playback's implicit file zero is not an offline selection.
        guard stream.isTorrent, let hash = stream.infoHash?.lowercased(),
              hash.utf8.count == 40, hash.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }),
              let index = stream.fileIdx,
              UInt32(exactly: index) != nil, url.absoluteString == "\(StremioServer.embedded)/\(hash)/\(index)"
        else { return false }
        return ownsPeer(url)
    }
    /// The owner of the device when the download was requested: an account, or the signed-out device, in
    /// that one stay on the device.
    let deviceOwner = CredentialScopeRegistry.shared.ownerMark()

    var isCurrent: Bool {
        return !Task.isCancelled && target.stillOwnsCurrentContext(core: CoreBridge.shared)
    }

    var peerProfileID: UUID? {
        guard case .native(let binding?) = target, isCurrent else { return nil }
        return binding.profileID
    }

    /// True while the owner that made the request still owns the device. The owner, not one binding of its
    /// credentials: the same account bound again with nobody in between (a restore bind that lands late, or
    /// the same account signing in again over itself) still owns what it requested. A sign-out or another
    /// account does not, and neither does the same owner once it left the device and came back.
    var ownsDevice: Bool {
        CredentialScopeRegistry.shared.isSameOwner(deviceOwner)
    }

    /// The account the request was made under, nil on a signed-out device.
    var accountID: String? {
        guard case .account(let id) = deviceOwner.scope else { return nil }
        return id.uuidString.lowercased()
    }

    /// Old queued rows predate the native-only playback field. Match just the
    /// linked-server routes, never a generic add-on with a signed query.
    nonisolated static func isPersonalFile(_ raw: String) -> Bool {
        guard let parts = URLComponents(string: raw) else { return false }
        let path = parts.path.lowercased()
        if parts.host == "127.0.0.1", path.hasPrefix("/jellyfin/") { return true }
        let fields = parts.queryItems ?? []
        if path.contains("/library/parts/"), fields.contains(where: { $0.name.lowercased() == "x-plex-token" }) { return true }
        return path.range(of: #"/videos/[^/]+/stream$"#, options: .regularExpression) != nil &&
            fields.contains { $0.name.lowercased() == "static" && $0.value?.lowercased() == "true" } &&
            fields.contains { ["api_key", "apikey"].contains($0.name.lowercased()) }
    }

    func allows(_ stream: CoreStream) -> Bool {
        ownsDevice && (!stream.isUsenet || isCurrent) && stream.mediaServerPlaybackURL == nil
    }
}

/// The file-writing core for offline downloads. ONE download = GET an http(s) URL to a local file. There
/// are TWO transport MODES, picked by `stream.isTorrent`, sharing this one core:
///
///  * **debrid / direct / HTTP** (`isTorrent == false`): a true `.background` `URLSession`, so the
///    transfer continues while the app is suspended / backgrounded.
///  * **torrent-to-disk** (`isTorrent == true`): the playable URL IS the loopback streaming-server URL
///    (`127.0.0.1:11470/{infoHash}/{fileIdx}`). The in-app node server fetches pieces as we read, so the
///    server MUST stay alive; a background `URLSession` can't keep it running. So torrents download over
///    a `.default` session while the app is ACTIVE, wrapped in a `UIApplication` background-task assertion
///    that buys a grace window if the user backgrounds the app. If the server dies the transfer simply
///    fails (fail-soft) and the record goes to `.failed` with resume data kept where the OS provides it.
///
/// All state writes go through `DownloadStore` (the local index) on the main actor. Nothing here writes
/// a `libraryItem` document or syncs the list.
@MainActor
final class DownloadManager: NSObject, ObservableObject {
    static let shared = DownloadManager()
    nonisolated static let backgroundSessionIdentifier = "tv.vortx.downloads.background"
    #if os(iOS)
    nonisolated static let hlsSessionIdentifier = "tv.vortx.downloads.hls"
    #endif

    private let store = DownloadStore.shared

    /// Most downloads we run at once. Beyond this, new downloads are created `.queued` and start
    /// automatically as running ones finish / fail / are cancelled / are paused (start-next-on-finish).
    /// Kept small BY DEFAULT: each transfer is a multi-GB media file, and torrent transfers also pin the
    /// loopback node server, so a low cap avoids thrashing bandwidth + disk + (for torrents) the server.
    /// Now USER-CONFIGURABLE from the download queue manager (persisted). RAISING the cap fills the freed
    /// slots immediately; LOWERING it NEVER stops an in-flight transfer (that could corrupt a partial
    /// file), it only applies to future starts. Published so the queue view's stepper reflects it live.
    @Published private(set) var maxConcurrentDownloads: Int = DownloadManager.defaultMaxConcurrent

    /// UserDefaults key + bounds for the user-set concurrency cap. The range stays deliberately small for
    /// the same bandwidth / disk / loopback-server reasons the default is 2.
    static let maxConcurrentDefaultsKey = "vortx.downloads.maxConcurrent"
    static let concurrencyRange = 1...5
    private static let defaultMaxConcurrent = 2

    /// Explicit drain order for `.queued` downloads (queue manager reorder). The queue otherwise drains
    /// oldest-first by `addedAt`; this list lets the user move a pending item up or down. Persisted so a
    /// reorder survives relaunch, and Published so the queue view renders the SAME order the drainer starts
    /// in. May hold ids that are momentarily not `.queued` (harmless: the ordering read filters to live
    /// queued rows) and is pruned of removed ids on the next terminal transition.
    @Published private(set) var queueOrder: [UUID] = []
    static let queueOrderDefaultsKey = "vortx.downloads.queueOrder"

    /// Existing portable policy. Local, viewer-specific confirmation is also required on this device.
    static let autoDeleteWatchedDefaultsKey = "vortx.downloads.autoDeleteWatched"

    private var watchedCancellable: AnyCancellable?

    /// Maps a live URLSession task to the record it's filling, both ways, so a delegate callback (which
    /// arrives with only a task) resolves to a record id, and a pause/cancel(id:) resolves to its task.
    private var taskForRecord: [UUID: URLSessionDownloadTask] = [:]
    private var recordForTask: [String: UUID] = [:]
    #if os(macOS)
    private struct MacExternalTask {
        let attempt: UUID
        let transfer: MacExternalDownloadTransfer
        var removeWhenClosed = false
    }
    private var macExternalTasks: [UUID: MacExternalTask] = [:]
    #endif

    /// Native NZB and local peer URLs are process-local resources, owned by one accepted row.
    /// Queueing/pausing keeps them alive; terminal transitions explicitly retire that exact operation.
    private struct NativeSource {
        let url: URL
        let lease: UsenetNodeClient.OperationLease?
        let owner: NativeDownloadOwner
        var createRequest: URLRequest?
        var prime: Task<Void, Never>?

        static func createRequest(for stream: CoreStream, selected url: URL) -> URLRequest? {
            #if os(tvOS)
            // Keep tvOS on its existing path, without a second create for downloads.
            return nil
            #else
            guard let hash = stream.infoHash?.lowercased() else { return nil }
            let sources = TorrentTrackers.sources(forHash: hash, streamSources: stream.sources)
            let body: [String: Any] = ["torrent": ["infoHash": hash],
                                       "peerSearch": ["sources": sources, "min": 40, "max": 150]]
            var request = URLRequest(url: url.deletingLastPathComponent().appendingPathComponent("create"),
                                     cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 5)
            request.httpMethod = "POST"
            request.httpShouldHandleCookies = false
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try? JSONSerialization.data(withJSONObject: body)
            return request.httpBody == nil ? nil : request
            #endif
        }

        /// URLSession reports HTTP errors through the ordinary download completion callback too.
        /// For a resumed task the on-disk object must include both the prefix and the full suffix.
        func acceptsPeerFile(_ response: URLResponse?, bytes: Int) -> Bool {
            guard let http = response as? HTTPURLResponse, http.url == url, bytes > 0,
                  http.value(forHTTPHeaderField: "Content-Encoding")?.lowercased() ?? "identity" == "identity" else { return false }
            if let mime = http.mimeType?.lowercased(),
               !mime.hasPrefix("video/") && !mime.hasPrefix("audio/") && mime != "application/octet-stream" { return false }
            let range = http.value(forHTTPHeaderField: "Content-Range")
            let length = http.value(forHTTPHeaderField: "Content-Length")
            if http.statusCode == 200 {
                return range == nil && (length == nil || length == String(bytes))
            }
            guard http.statusCode == 206, let range, range.hasPrefix("bytes "),
                  let start = Int(range.dropFirst(6).prefix(while: { $0.isNumber })), start >= 0, start < bytes,
                  range == "bytes \(start)-\(bytes - 1)/\(bytes)" else { return false }
            return length == nil || length == String(bytes - start)
        }
    }
    private var nativeSources: [UUID: NativeSource] = [:]

    /// Only an admitted task can start peer discovery. No independent retry loop may outlive it.
    private func primePeer(id: UUID) {
        guard let request = nativeSources[id]?.createRequest else { return }
        nativeSources[id]?.prime?.cancel()
        nativeSources[id]?.prime = Task { @MainActor [weak self] in
            for attempt in 0..<5 {
                guard !Task.isCancelled, let self, let row = self.store.record(id: id),
                      row.state == .downloading, self.mayTransfer(row), !self.sourceExpired(for: row) else { return }
                if await StreamingServerConnectionPolicy.read(request, limit: 64 * 1024,
                                                              isolation: MainActor.shared) != nil { return }
                guard attempt < 4, !self.sourceExpired(for: row) else { return }
                try? await Task.sleep(for: .seconds(attempt + 1))
            }
        }
    }
    /// Whether the owner the saved session named at launch is applied, or replaced by a later boundary.
    /// Nothing in this process starts, resumes or reconnects a transfer before it is.
    private var launchBoundarySettled = false
    /// The owner the last account boundary named. Only a transfer it may run starts or resumes. Nil before
    /// any boundary, and after a launch that could not read the saved session: that proves nothing about
    /// who owns the device, so only what the signed-out device queued runs until a boundary names the owner.
    private var boundaryOwner: DownloadAccountBoundary.Owner?
    /// While a boundary applies, a slot it frees starts nothing. It admits once when it is done, and only
    /// after the reconnection pass adopted any transfer the system kept running, so the cap counts those.
    private var boundaryHoldsAdmission = false
    private var boundaryDeferredAdmission = false
    static let nativeSourceMarker = "vortx-native-usenet:reselect-required"
    static let peerSourceMarker = "vortx-native-peer:reselect-required"
    private static let peerSourceExpired = String(localized: "The local streaming session ended. Choose a source again to download this title.")

    /// A local navigation request. No saved stream, provider, file index or transport is carried.
    struct PeerReturn: Hashable {
        let recordID: UUID
        let profileID: UUID
        let owner: PlaybackMutationTarget
        let titleID: String
        let episode: VortXLink.Episode?

        /// A duplicate coordinate or a changed video ID must never pick a neighbouring episode.
        func episodeIndex(type: String, id: String, rows: [VortXLink.EpisodeRow]) -> Int? {
            guard type == "series", id == titleID, let episode else { return nil }
            let videoID = "\(titleID):\(episode.season):\(episode.episode)"
            var match: Int?
            for (index, row) in rows.enumerated() {
                let coordinate = row.season == episode.season && row.episode == episode.episode
                if coordinate || row.id == videoID {
                    guard coordinate, row.id == videoID, match == nil else { return nil }
                    match = index
                }
            }
            return match
        }
    }

    func peerReturn(for record: DownloadRecord) -> PeerReturn? {
        guard record.remoteURL == Self.peerSourceMarker, record.isTorrent, record.headers == nil,
              record.state == .failed || record.state == .paused, sourceExpired(for: record),
              record.ownerUnknown != true, record.heldForOwner != true,
              record.ownerAccountID != nil || record.queuedSignedOut == true, mayTransfer(record),
              store.record(id: record.id) == record, let profileID = record.peerProfileID,
              !ProfileStore.shared.needsPicker, let profile = ProfileStore.shared.active,
              profile.id == profileID, !profile.isKids,
              VortXLink.titleShareURL(type: record.type, id: record.contentId) != nil else { return nil }
        let episode: VortXLink.Episode?
        switch record.type {
        case "movie":
            guard record.videoId == record.contentId, record.season == nil, record.episode == nil else { return nil }
            episode = nil
        case "series":
            guard let season = record.season, (0...VortXLink.maxSeason).contains(season),
                  let number = record.episode, (1...VortXLink.maxEpisode).contains(number),
                  record.videoId == "\(record.contentId):\(season):\(number)" else { return nil }
            episode = .init(season: season, episode: number)
        default: return nil
        }
        let owner = PlaybackMutationTarget.capture(core: CoreBridge.shared)
        guard case .native(let binding?) = owner, binding.profileID == profileID,
              owner.stillOwnsCurrentContext(core: CoreBridge.shared) else { return nil }
        return .init(recordID: record.id, profileID: profileID, owner: owner,
                     titleID: record.contentId, episode: episode)
    }

    func peerTitle(for selection: PeerReturn) -> DownloadRecord? {
        guard let row = store.record(id: selection.recordID), peerReturn(for: row) == selection else { return nil }
        return row
    }

    private func sourceExpired(for record: DownloadRecord) -> Bool {
        let source = nativeSources[record.id]
        if record.remoteURL == Self.peerSourceMarker {
            guard let source, source.lease == nil, record.isTorrent else { return true }
            return !source.owner.ownsPeer(source.url)
        }
        if record.remoteURL == Self.nativeSourceMarker {
            return source?.lease?.isClosed != false || source?.owner.isCurrent != true
        }
        return source != nil || NativeDownloadOwner.isLocalPeer(record.remoteURL, isTorrent: record.isTorrent)
    }

    private static func retirePeer(_ row: inout DownloadRecord) {
        row.headers = nil
        row.remoteURL = Self.peerSourceMarker
        if row.state != .completed {
            row.state = .failed
            row.taskIdentifier = nil
            row.errorText = Self.peerSourceExpired
        }
    }

    private func retireDetachedPeers() {
        let detached = store.records.filter {
            ($0.remoteURL == Self.peerSourceMarker && nativeSources[$0.id] == nil && $0.state != .completed)
                || NativeDownloadOwner.isLocalPeer($0.remoteURL, isTorrent: $0.isTorrent)
        }
        if !detached.isEmpty { store.update(ids: detached.map(\.id)) { Self.retirePeer(&$0) } }
    }
    private static let nativeSourceExpired = "This native download source is no longer available. Select the source again to download."
    private static let requestOwnerLeft = "The account that asked for this download is no longer signed in here."
    /// The row line of a transfer held for the account that started it while that account is away.
    static let heldForAccountNote = String(localized: "Paused until the account that started it signs in again.")

    /// A session-namespaced task key. The foreground (torrent) and background (debrid) byte sessions both start
    /// taskIdentifiers at 1, so a bare-Int `recordForTask` / `destinations` collided: a CONCURRENT torrent +
    /// debrid download with equal identifiers mis-routed progress ticks AND moved a finished temp file into the
    /// wrong record's destination (silent download corruption; both sessions start at 1, so it was easy to hit).
    /// The config identifier ("tv.vortx.downloads.background" vs nil for the default foreground session) is
    /// stable and readable off the delegate's `session` with no main-actor hop, so it namespaces the key.
    private nonisolated static func taskKey(_ session: URLSession, _ taskIdentifier: Int) -> String {
        "\(session.configuration.identifier ?? "fg"):\(taskIdentifier)"
    }
    /// Resume data captured on pause / recoverable failure, so resume() can continue instead of restart.
    @Published private var resumeData: [UUID: Data] = [:]
    private var pauseGenerations: [UUID: UUID] = [:]

    /// Admission remains closed while any selected background-session reconciliation callback is outstanding.
    /// The pure coordinator combines overlapping reconnect calls into one counter and opens only at zero.
    private var schedulerCoordinator = DownloadSchedulerCoordinator()

    /// Per-record count of UNLOCKED, non-ENOSPC NSURLErrorCannotCreateFile (-3000) save failures. Drives the
    /// BOUNDED unlocked-retry policy (`DownloadFailureClassifier`): a transient staging failure self-heals and
    /// parks, but a genuinely terminal -3000 hard-fails once the count passes `maxUnlockedSaveFailures` instead
    /// of re-downloading gigabytes forever on every foreground. Deliberately NOT reset by `clearTask` (only by
    /// success / cancel / the hard-fail), so the cap actually accrues across the restart/park cycle rather than
    /// resetting to zero each attempt, which was what made the old loop unbounded. A LOCKED -3000 never
    /// increments it (a lock is not a defect; that wait is unbounded and free).
    private var unlockedSaveFailures: [UUID: Int] = [:]

    /// Records parked after a completed-while-LOCKED background transfer failed to save with -3000: the device
    /// was locked when nsurlsessiond finalized the file, so creating it under the default (Complete) protection
    /// class failed. Restarting immediately would just re-download and fail again while still locked, so these
    /// are held `.paused` and auto-resumed on `protectedDataDidBecomeAvailable` (device unlock). In memory only:
    /// a cold relaunch leaves the record `.paused` (resumable by hand), never a dead `.failed`.
    private var awaitingUnlockRetry: Set<UUID> = []

    /// Last progress tick forwarded to the store per record (#24). The OS delivers `didWriteData` many
    /// times per second per active download; unthrottled, each tick was a main-thread `records` publish
    /// PLUS a synchronous JSON re-encode + atomic index write. Ticks are forwarded at most every ~0.5s /
    /// ~8 MB per record.
    private var lastProgressPush: [UUID: (bytes: Int64, at: TimeInterval)] = [:]

    /// `taskIdentifier -> final destination file URL`, captured at task-creation time and read from the
    /// `didFinishDownloadingTo` delegate callback. That callback runs on the session's BACKGROUND
    /// delegate queue, where the temp file must be moved synchronously before it's deleted, so the
    /// destination must be resolvable WITHOUT hopping to the main actor. The box is its own thread-safe
    /// (`NSLock`-guarded) `Sendable` type, so it's safe to read from either thread.
    nonisolated let destinations = DownloadDestinationMap()

    #if os(iOS)
    /// HLS callback state lives outside the main actor because AVFoundation delivers finish callbacks on its
    /// serial background delegate queue. The ledger makes cancellation, duplicate callbacks, and deferred
    /// finalization deterministic without ever moving a system-managed `.movpkg` off that queue.
    nonisolated let hlsAssetLifecycle = HLSAssetLifecycleLedger()
    #endif

    /// Completion handlers are joined to the exact background session that UIKit relaunched. Reconnection work
    /// and HLS finalizers increment the matching barrier before hopping to the main actor, so
    /// `urlSessionDidFinishEvents` cannot release UIApplication until all session reconciliation has completed.
    nonisolated let backgroundEventBarriers = HLSBackgroundEventBarrierRegistry()

    #if canImport(UIKit)
    /// Background-task assertion for the torrent (foreground) session, so a brief backgrounding doesn't
    /// instantly suspend the app and kill the node server mid-transfer.
    private var bgTask: UIBackgroundTaskIdentifier = .invalid
    #endif

    /// Register for device-unlock so a download parked after a -3000 save failure auto-resumes instead of
    /// dead-ending. Three triggers, all routed to `retryDownloadsAwaitingUnlock` (which no-ops when nothing
    /// is parked or the device is still locked): `protectedDataDidBecomeAvailable` (the unlock itself),
    /// `didBecomeActive`, and `willEnterForeground`; the last two are belt-and-braces flushes for an unlock
    /// that happened while the app was suspended (that notification would have been missed) AND for the
    /// unlocked-but-parked fallback below, which recovers on the next foreground. The singleton lives for the
    /// process, so the observers never need removing.
    override init() {
        super.init()
        // Restore the queue manager's settings (fail-soft): a missing / out-of-range cap falls back to the
        // default, missing / garbage order data falls back to an empty order (plain addedAt draining).
        if let stored = UserDefaults.standard.object(forKey: Self.maxConcurrentDefaultsKey) as? Int {
            maxConcurrentDownloads = Self.clampConcurrency(stored)
        }
        queueOrder = (UserDefaults.standard.array(forKey: Self.queueOrderDefaultsKey) as? [String])?
            .compactMap(UUID.init) ?? []
        // A transfer waits while the credential owner is not the owner the last boundary named. Every change of
        // credential owner is announced, so what waited starts once they agree again. Handled on a later main
        // turn: the session manager announces one while it initializes, and admitting reads it, so that waits
        // until it has.
        NotificationCenter.default.addObserver(forName: VortXSyncManager.credentialScopeDidChangeNote,
                                               object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.credentialOwnerDidChange() }
        }
        #if canImport(UIKit)
        let center = NotificationCenter.default
        center.addObserver(forName: UIApplication.protectedDataDidBecomeAvailableNotification,
                           object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.retryDownloadsAwaitingUnlock() }
        }
        center.addObserver(forName: UIApplication.didBecomeActiveNotification,
                           object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.retryDownloadsAwaitingUnlock() }
        }
        center.addObserver(forName: UIApplication.willEnterForegroundNotification,
                           object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.retryDownloadsAwaitingUnlock() }
        }
        #endif
        // An episode mark need not change the series badge. Re-read only the acknowledged
        // watch snapshot, after player dismissal or foregrounding as well as native changes.
        #if os(macOS)
        let foreground = NSApplication.didBecomeActiveNotification
        #else
        let foreground = UIApplication.didBecomeActiveNotification
        #endif
        let core = CoreBridge.shared
        watchedCancellable = Publishers.Merge3(
            core.$revision.filter { _ in
                !core.changedFields.isDisjoint(with: ["native_playback", "native_history"])
            }.map { _ in () },
            core.$playerActive.filter { !$0 }.map { _ in () },
            NotificationCenter.default.publisher(for: foreground).map { _ in () }
        )
        .debounce(for: .milliseconds(400), scheduler: DispatchQueue.main)
        .sink { [weak self] _ in Task { @MainActor in self?.autoDeleteFinishedWatchedIfEnabled() } }
    }

    // MARK: Sessions

    /// Survives app suspension: debrid / direct / HTTP.
    private lazy var backgroundSession: URLSession = {
        let config = URLSessionConfiguration.background(withIdentifier: Self.backgroundSessionIdentifier)
        config.isDiscretionary = false
        config.sessionSendsLaunchEvents = true
        config.allowsCellularAccess = true
        return URLSession(configuration: config, delegate: self, delegateQueue: nil)
    }()

    /// Active-app only: the loopback torrent URL (server must stay alive).
    private lazy var foregroundSession: URLSession = {
        let config = URLSessionConfiguration.default
        config.allowsCellularAccess = true
        return URLSession(configuration: config, delegate: self, delegateQueue: nil)
    }()

    #if os(iOS)
    /// Offline HLS (.m3u8) downloads: AVFoundation fetches the media into a system-managed `.movpkg` bundle we
    /// play back through AVPlayer (libmpv can't open a `.movpkg`). Background config so it survives suspension.
    /// iOS only: `AVAssetDownloadURLSession` is unavailable on tvOS and native macOS (there the source fails soft).
    private lazy var hlsAssetSession: AVAssetDownloadURLSession = {
        let config = URLSessionConfiguration.background(withIdentifier: Self.hlsSessionIdentifier)
        config.sessionSendsLaunchEvents = true
        config.allowsCellularAccess = true
        return AVAssetDownloadURLSession(configuration: config, assetDownloadDelegate: self, delegateQueue: nil)
    }()

    /// Live HLS asset-download tasks, both ways (an `AVAssetDownloadTask` is a `URLSessionTask` but NOT a
    /// `URLSessionDownloadTask`, so it cannot live in `taskForRecord`). Keyed like the byte-download maps.
    private var assetTaskForRecord: [UUID: AVAssetDownloadTask] = [:]
    private var recordForAssetTask: [Int: UUID] = [:]
    #endif

    // MARK: Public API

    /// Begin downloading `stream` for `meta`, fetching the already-resolved `resolvedURL` (the SAME URL
    /// the player would have used, debrid/direct https, or the loopback torrent URL). Returns the new
    /// record. No-ops to the existing record if this exact video is already downloaded / downloading.
    @discardableResult
    func download(stream: CoreStream, meta: PlaybackMeta, resolvedURL: URL,
                  sourceName: String?, qualityText: String?,
                  nativeUsenetLease: UsenetNodeClient.OperationLease? = nil,
                  nativeOwner: NativeDownloadOwner,
                  requiresNativeOwner: Bool = false,
                  replacingDownloadID: UUID? = nil,
                  episodeReleaseDate: Date? = nil) async -> DownloadRecord {
        let seasonBoundaryOwner = meta.usesSeriesLifecycle ? PlaybackMutationTarget.capture(core: CoreBridge.shared) : nil
        var nativeAdmissionFailed = requiresNativeOwner && !nativeOwner.isCurrent
        if let nativeUsenetLease {
            do { try await nativeUsenetLease.validateOwner() }
            catch { nativeAdmissionFailed = true }
            // Recheck the original caller synchronously after the async lease validation hop.
            if !nativeOwner.isCurrent { nativeUsenetLease.close(); nativeAdmissionFailed = true }
        }
        // The caller resolved this address for the account owner that requested it. If another owner took
        // the device since, nothing is queued or resumed for it: no row, no address, no request.
        guard nativeOwner.ownsDevice else {
            if let nativeUsenetLease, !nativeSources.values.contains(where: { $0.lease === nativeUsenetLease }) {
                nativeUsenetLease.close()
            }
            return DownloadRecord(
                contentId: meta.libraryId, videoId: meta.videoId, type: meta.type, name: meta.name,
                poster: meta.poster, season: meta.season, episode: meta.episode, sourceName: sourceName,
                qualityText: qualityText, isTorrent: stream.isTorrent, headers: nil, remoteURL: "",
                localFilename: "", state: .failed, errorText: Self.requestOwnerLeft)
        }
        // A server playback ticket grants no offline rights. Reject a detached
        // loopback URL too, before it could be written to the resume store.
        guard stream.mediaServerPlaybackURL == nil,
              !NativeDownloadOwner.isPersonalFile(resolvedURL.absoluteString) else {
            if let nativeUsenetLease, !nativeSources.values.contains(where: { $0.lease === nativeUsenetLease }) {
                nativeUsenetLease.close()
            }
            return DownloadRecord(
                contentId: meta.libraryId, videoId: meta.videoId, type: meta.type, name: meta.name,
                poster: meta.poster, season: meta.season, episode: meta.episode, sourceName: sourceName,
                qualityText: qualityText, isTorrent: stream.isTorrent, headers: nil, remoteURL: "",
                localFilename: "", state: .failed,
                errorText: String(localized: "Server download permission could not be verified."))
        }
        settleLaunchBoundary()
        let localPeer = nativeUsenetLease == nil &&
            NativeDownloadOwner.isLocalPeer(resolvedURL.absoluteString, isTorrent: stream.isTorrent)
        if localPeer && (replacingDownloadID != nil || !nativeOwner.allowsPeer(stream, url: resolvedURL)) {
            nativeAdmissionFailed = true
        }
        let initialClassification: DownloadSourceClassification = stream.isTorrent || nativeUsenetLease != nil
            ? .byte
            : DownloadSourceClassifier.classify(
                url: resolvedURL,
                hintedFilename: stream.behaviorHints?.filename)
        if let existing = store.records.first(where: { row in
            guard row.videoId == meta.videoId, row.state != .failed else { return false }
            // Choosing a fresh file or CDN must never silently resume another peer (or vice versa).
            guard row.state == .paused, localPeer || row.remoteURL == Self.peerSourceMarker else { return true }
            return localPeer && !nativeAdmissionFailed && row.remoteURL == Self.peerSourceMarker &&
                row.matchesPlayback(meta) && nativeSources[row.id]?.url == resolvedURL && !sourceExpired(for: row)
        }) {
            // A repeated tap resolves a fresh operation. Never close the already accepted operation if
            // a caller happens to hand the same reference back, and never replace its owner with this tap.
            if nativeSources[existing.id]?.lease !== nativeUsenetLease { nativeUsenetLease?.close() }
            // Only the exact transport, identity and request may reuse an active row. The
            // manager and store remain on MainActor from this comparison through resume.
            let sameSource: Bool
            if localPeer || nativeUsenetLease != nil {
                sameSource = existing.remoteURL == (localPeer ? Self.peerSourceMarker : Self.nativeSourceMarker)
                    && nativeSources[existing.id]?.url.absoluteString == resolvedURL.absoluteString
                    && !sourceExpired(for: existing)
            } else {
                sameSource = existing.remoteURL == resolvedURL.absoluteString
                    && (existing.headers ?? [:]) == (stream.requestHeaders ?? [:])
                    && existing.isHLSPackage == (initialClassification == .hls)
            }
            guard !nativeAdmissionFailed, replacingDownloadID == nil, sameSource,
                  existing.matchesPlayback(meta), existing.isTorrent == stream.isTorrent,
                  existing.ownerAccountID == nativeOwner.accountID,
                  existing.ownerAccountID != nil || existing.queuedSignedOut == true,
                  existing.ownerUnknown != true, existing.heldForOwner != true else {
                return DownloadRecord(
                    contentId: meta.libraryId, videoId: meta.videoId, type: meta.type, name: meta.name,
                    poster: meta.poster, season: meta.season, episode: meta.episode, sourceName: sourceName,
                    qualityText: qualityText, isTorrent: stream.isTorrent, headers: nil, remoteURL: "",
                    localFilename: "", state: .failed,
                    errorText: String(localized: "A download already exists for this video. Check Downloads to manage it."))
            }
            if let episodeReleaseDate, episodeReleaseDate > (existing.episodeReleaseDate ?? .distantPast) {
                // A restart must see the same eligibility as the transfer we are about to resume.
                do {
                    try store.commitTransfer(id: existing.id) { $0.episodeReleaseDate = episodeReleaseDate }
                } catch {
                    return DownloadRecord(
                        contentId: meta.libraryId, videoId: meta.videoId, type: meta.type, name: meta.name,
                        poster: meta.poster, season: meta.season, episode: meta.episode, sourceName: sourceName,
                        qualityText: qualityText, isTorrent: stream.isTorrent, headers: nil, remoteURL: "",
                        localFilename: "", state: .failed,
                        errorText: String(localized: "Could not save the download index. Free up space and try again."))
                }
            }
            if existing.state == .paused { resume(id: existing.id) }
            return DownloadSchedulerCoordinator.postMutationValue(existing) { self.store.record(id: existing.id) }
        }

        let id = UUID()
        let localFilename: String
        switch initialClassification {
        case .byte: localFilename = "\(id.uuidString).\(fileExtension(for: resolvedURL))"
        case .hls: localFilename = "\(id.uuidString).movpkg"
        }
        let replaced = replacingDownloadID.flatMap { store.record(id: $0) }.flatMap { previous in
            previous.state == .failed && previous.matchesPlayback(meta) ? previous : nil
        }
        #if os(macOS)
        let location = if let replaced { replaced.macDownloadLocationID } else { MacDownloadLocations.shared.selectedLocationID }
        #else
        let location: UUID? = nil
        #endif
        var record = DownloadRecord(
            id: id, contentId: meta.libraryId, videoId: meta.videoId, type: meta.type,
            name: meta.name, poster: meta.poster, season: meta.season, episode: meta.episode,
            sourceName: sourceName, qualityText: qualityText, isTorrent: stream.isTorrent,
            headers: nativeUsenetLease == nil && !localPeer ? stream.requestHeaders : nil,
            remoteURL: localPeer ? Self.peerSourceMarker : (nativeUsenetLease == nil ? resolvedURL.absoluteString : Self.nativeSourceMarker),
            localFilename: localFilename,
            state: nativeAdmissionFailed ? .failed : .queued,
            errorText: nativeAdmissionFailed ? Self.nativeSourceExpired : nil,
            macDownloadLocationID: location)
        record.episodeReleaseDate = [episodeReleaseDate, replaced?.episodeReleaseDate].compactMap { $0 }.max()
        if let account = nativeOwner.accountID { record.ownerAccountID = account } else { record.queuedSignedOut = true }
        if let stamp = nativeOwner.tripStamp {
            record.originProfileID = nativeOwner.peerProfileID
            record.originViewerStamp = stamp
        }
        if localPeer, !nativeAdmissionFailed {
            record.peerProfileID = nativeOwner.peerProfileID
            nativeSources[id] = NativeSource(url: resolvedURL, lease: nil, owner: nativeOwner,
                                             createRequest: NativeSource.createRequest(for: stream, selected: resolvedURL))
        } else if let nativeUsenetLease, !nativeAdmissionFailed {
            nativeSources[id] = NativeSource(url: resolvedURL, lease: nativeUsenetLease, owner: nativeOwner)
            nativeUsenetLease.onClose { [weak self] in
                Task { @MainActor [weak self] in self?.nativeSourceDidClose(id: id) }
            }
        }
        store.upsert(record)
        if nativeAdmissionFailed || nativeUsenetLease?.isClosed == true {
            failNativeSource(id: id)
            return store.record(id: id) ?? record
        }
        appendToQueueOrder(record.id)
        if let seasonBoundaryOwner {
            store.refreshSeasonBoundaries(libraryID: meta.libraryId, type: meta.type, owner: seasonBoundaryOwner,
                                          afterEnqueuing: record)
        }

        // Defensive: iOS does not auto-create Application Support. Create the destination before any
        // background daemon stages bytes, while leaving index durability behavior unchanged for Wave 3.
        try? DownloadStore.ensureDownloadsDirectoryExists()
        fillAvailableSlots()
        return DownloadSchedulerCoordinator.postMutationValue(record) { self.store.record(id: record.id) }
    }

    /// The launch boundary. The session manager reads the saved session while it initializes, where this
    /// manager must not be created, and keeps the owner it read. That owner is applied here once: before this
    /// process first starts, resumes or reconnects a transfer, or on the next main turn after launch when
    /// nothing did. A boundary applied since the launch replaced it, and an unreadable saved session named
    /// no owner, so neither applies anything here.
    func settleLaunchBoundary() {
        guard !launchBoundarySettled else { return }
        guard let owner = VortXSyncManager.shared.launchDownloadOwner else {
            launchBoundarySettled = true
            retireDetachedPeers()
            return
        }
        applyAccountBoundary(owner)
    }

    /// An account boundary, applied by the session manager where the owner of this device changes or is
    /// read back at launch. Unfinished transfers another account queued go through the same removal as the
    /// remove control. A signed-out device holds what its account left running or waiting, and that account
    /// coming back starts it again. Finished downloads stay and only forget their address and headers. Only
    /// the owner the launch read from the saved session settles what a build that recorded no owners left.
    /// After a launch that could not read it, the account that signs in takes none of those transfers.
    func applyAccountBoundary(_ owner: DownloadAccountBoundary.Owner) {
        // The owner this boundary names replaces whatever the saved session named at launch, and from here
        // on decides which transfer may start or resume.
        let firstBoundary = !launchBoundarySettled
        launchBoundarySettled = true
        let plan = boundaryPlan(for: owner)
        // A new owner may run what the last one could not: an account's transfer that waited because the
        // launch could not read the saved session. That alone asks for the free slots to be filled.
        let ownerChanged = boundaryOwner != owner
        if ownerChanged { objectWillChange.send() }
        boundaryOwner = owner
        // The process can stop after any write below. What a build that recorded no owners left and this
        // boundary ends is recorded as owned by nobody known, with no address, before anything else, so a
        // later launch ends it too instead of giving it to the account it reads.
        disown(plan.disown)
        if firstBoundary { retireDetachedPeers() }
        guard !plan.isEmpty else {
            if ownerChanged { admitAfterBoundary(leavesSystemTask: false, admissionAsked: true) }
            return
        }
        // Each removal, pause and restart below asks for a free slot to be filled. None is filled while the
        // boundary applies: a transfer the system kept running from before a relaunch is not counted until
        // the reconnection pass adopts it, so filling here could start more than the cap allows.
        boundaryHoldsAdmission = true
        // A transfer the system kept running across a relaunch has no task in this process yet, so
        // removing its record leaves the task to be found and cancelled by the reconnection pass.
        var leavesSystemTask = plan.retire.contains { id in
            store.record(id: id).map(awaitsReconnection) == true
        }
        // Every transfer this boundary ends or holds is taken out of the queue first, so its address is
        // not requested again here. Each kind of change below writes the index once for all its records.
        store.update(ids: (plan.retire + plan.hold).filter { store.record(id: $0)?.state == .queued }) {
            $0.state = .paused; $0.taskIdentifier = nil
        }
        // Held like a pause: the address, headers and partial bytes stay for the account that queued it.
        store.update(ids: plan.hold) { $0.heldForOwner = true }
        for id in plan.hold {
            pause(id: id)
            if store.record(id: id)?.state == .downloading {
                // The system runs it outside this process. The reconnection pass keeps a task only for a
                // record that is downloading, so it cancels this one.
                store.update(id: id) { $0.state = .paused; $0.taskIdentifier = nil }
                leavesSystemTask = true
            }
        }
        for id in plan.retire { cancel(id: id) }
        // A record whose removal is still pending, or was refused, must not be resumable meanwhile.
        forgetAddress(ids: plan.retire + plan.forgetAddress)
        if case .account(let account) = owner {
            store.update(ids: plan.claim) {
                $0.ownerAccountID = account
                $0.queuedSignedOut = nil
                // Taking over the bytes grants no authority to delete or re-plan the original viewer's copy.
                $0.originProfileID = nil
                $0.originViewerStamp = nil
            }
        }
        store.update(ids: plan.keepUnknown) { $0.ownerUnknown = true }
        // A held transfer starts again only with its account's credentials bound, as when a restored session's
        // bind waits for a retry. Until then it stays held, with its line, and the bind starts it again.
        if DownloadAccountBoundary.isCredentialOwner(owner, credentialAccountID: credentialOwnerAccountID) {
            resumeHeld(plan.resumeHeld)
        }
        boundaryHoldsAdmission = false
        let admissionAsked = boundaryDeferredAdmission || ownerChanged
        boundaryDeferredAdmission = false
        admitAfterBoundary(leavesSystemTask: leavesSystemTask, admissionAsked: admissionAsked)
    }

    /// The step ahead of the durable save of an account adopting the device. The boundary for that account
    /// applies only after the save, and the process can stop in between, when the next launch reads the
    /// adopting account. So what that boundary will end of what a build that recorded no owners left is
    /// recorded as owned by nobody known first, with no address, and that launch ends it too. Everything else
    /// waits for the boundary.
    func prepareAccountBoundary(_ owner: DownloadAccountBoundary.Owner) {
        disown(boundaryPlan(for: owner).disown)
    }

    /// What a boundary naming `owner` does to the downloads now. Only the first owner this process learns,
    /// the one the launch read from the saved session, settles what a build that recorded no owners left.
    private func boundaryPlan(for owner: DownloadAccountBoundary.Owner) -> DownloadAccountBoundary.Plan {
        let firstOwner = DownloadAccountBoundary.isFirstOwner(
            owner, previous: boundaryOwner, launchOwner: VortXSyncManager.shared.launchDownloadOwner)
        return DownloadAccountBoundary.plan(for: owner, items: store.records.map { boundaryItem($0) }, firstOwner: firstOwner)
    }

    /// Records unfinished transfers a build that recorded no owners left as owned by nobody known, in one
    /// write, and forgets their address and headers: no boundary or launch after this gives one to an account.
    private func disown(_ ids: [UUID]) {
        store.update(ids: ids) {
            $0.ownerUnknown = true
            $0.headers = nil
            if $0.remoteURL != Self.nativeSourceMarker { $0.remoteURL = "" }
        }
    }

    /// The one admission after a boundary. It waits for the transfers the system kept running to be adopted
    /// and counted against the cap, so a slot the boundary freed never starts more than the cap allows.
    private func admitAfterBoundary(leavesSystemTask: Bool, admissionAsked: Bool) {
        if schedulerCoordinator.pendingReconciliationCallbacks > 0 {
            // A reconnection pass is under way. It adopts or cancels what the system runs, then admits once.
        } else if leavesSystemTask || (admissionAsked && store.records.contains(where: awaitsReconnection)) {
            // Adopt what the system kept running first, so the one admission after it counts those transfers.
            reconnectInFlightDownloads(for: nil, hasInFlightRecords: true)
        } else if admissionAsked {
            fillAvailableSlots()
        }
    }

    /// A record the system marks as running that has no task in this process: a transfer from before a
    /// relaunch that the reconnection pass has not adopted yet.
    private func awaitsReconnection(_ record: DownloadRecord) -> Bool {
        guard record.state == .downloading, taskForRecord[record.id] == nil else { return false }
        #if os(iOS)
        if assetTaskForRecord[record.id] != nil { return false }
        #endif
        #if os(macOS)
        if macExternalTasks[record.id] != nil { return false }
        #endif
        return true
    }

    /// Whether this record was queued by an account other than the one the last boundary named.
    /// Delete a finished transfer's file when no record holds it: its record was removed while the system
    /// finished the transfer outside this process.
    private func discardUnrecordedFile(_ file: URL) {
        guard !store.records.contains(where: {
            $0.macDownloadLocationID == nil && $0.localFilename == file.lastPathComponent
        }), !store.recentlyRemoved.contains(where: {
            $0.macDownloadLocationID == nil && $0.localFilename == file.lastPathComponent
        }) else { return }
        try? FileManager.default.removeItem(at: file)
    }

    private func boundaryItem(_ record: DownloadRecord) -> DownloadAccountBoundary.Item {
        DownloadAccountBoundary.Item(
            id: record.id, ownerAccountID: record.ownerAccountID, queuedSignedOut: record.queuedSignedOut == true,
            ownerUnknown: record.ownerUnknown == true, isFinished: record.state == .completed,
            isActive: record.state == .queued || record.state == .downloading,
            isHeld: record.heldForOwner == true,
            holdsAddress: record.state == .completed
                ? record.forLocalIndex != record
                : record.headers != nil || !(record.remoteURL.isEmpty || record.remoteURL == Self.nativeSourceMarker))
    }

    /// Whether this record's transfer may start or resume while the device has the owner the last boundary
    /// named. Another account's transfer, and one held while its account is away, may not. While that owner
    /// is not the one whose credentials are bound, between a change of credential owner and the boundary for
    /// it, and after an adoption that stopped in between, everything waits as it is, except the signed-out
    /// device's own transfer on its own credentials, as when a saved account's credentials never bind.
    private func mayTransfer(_ record: DownloadRecord) -> Bool {
        DownloadAccountBoundary.mayTransfer(boundaryItem(record), under: boundaryOwner, credentialAccountID: credentialOwnerAccountID)
    }

    /// The account whose credentials are bound now, as a boundary names it; nil for the signed-out device.
    private var credentialOwnerAccountID: String? {
        switch CredentialScopeRegistry.shared.capture().scope {
        case .signedOutDevice: return nil
        case .account(let id): return id.uuidString.lowercased()
        }
    }

    /// The credential owner changed. Once it is the owner the last boundary named again, as when a restored
    /// session's credentials bind on a retry after the launch boundary named that account, what waited for it
    /// starts: what that boundary left held for the account, the retry after an unlock, and the queue. Before
    /// that, nothing changes.
    private func credentialOwnerDidChange() {
        // A manually paused row can gain or lose its action without a persisted state change.
        objectWillChange.send()
        guard DownloadAccountBoundary.isCredentialOwner(boundaryOwner, credentialAccountID: credentialOwnerAccountID) else { return }
        if let boundaryOwner {
            // Restarted like at the boundary: no slot is filled until the one admission below.
            boundaryHoldsAdmission = true
            resumeHeld(boundaryPlan(for: boundaryOwner).resumeHeld)
            boundaryHoldsAdmission = false
            boundaryDeferredAdmission = false
        }
        retryDownloadsAwaitingUnlock()
        admitAfterBoundary(leavesSystemTask: false, admissionAsked: true)
    }

    /// What a boundary held for the account that owns the device again starts again: the held mark goes, and
    /// each one still paused resumes. One that failed while held (a native source that closed) keeps its own
    /// retry state.
    private func resumeHeld(_ ids: [UUID]) {
        store.update(ids: ids) { $0.heldForOwner = nil }
        for id in ids where store.record(id: id)?.state == .paused { resume(id: id) }
    }

    private func forgetAddress(ids: [UUID]) {
        store.update(ids: ids) {
            if $0.state == .completed {
                $0 = $0.forLocalIndex
                return
            }
            $0.headers = nil
            if $0.remoteURL != Self.nativeSourceMarker { $0.remoteURL = "" }
        }
    }

    func pause(id: UUID) {
        nativeSources[id]?.prime?.cancel()
        #if os(macOS)
        if let task = macExternalTasks[id] {
            guard !task.removeWhenClosed else { return }
            store.update(id: id) {
                $0.state = .paused
                $0.bytesDone = 0
                $0.errorText = String(localized: "Paused")
            }
            task.transfer.cancel()
            return
        }
        #endif
        #if os(iOS)
        // HLS asset downloads pause by suspending the live task (no resume-data mechanism). Clear the
        // persisted identifier: a paused record must never be reconnected as in-flight (resume re-creates the
        // asset task, and AVFoundation auto-resumes the partial .movpkg).
        if let assetTask = assetTaskForRecord[id] {
            assetTask.suspend()
            store.update(id: id) { $0.state = .paused; $0.taskIdentifier = nil }
            fillAvailableSlots()
            return
        }
        #endif
        // A queued item has no live task yet: just mark it paused so it stops being eligible to start.
        guard let task = taskForRecord[id] else {
            if store.record(id: id)?.state == .queued {
                store.update(id: id) { $0.state = .paused; $0.taskIdentifier = nil }
                fillAvailableSlots()
            }
            return
        }
        let pauseGeneration = UUID()
        pauseGenerations[id] = pauseGeneration
        store.update(id: id) { $0.state = .paused; $0.taskIdentifier = nil }
        task.cancel(byProducingResumeData: { [weak self] data in
            Task { @MainActor in
                guard let self, self.pauseGenerations[id] == pauseGeneration,
                      self.store.record(id: id)?.state == .paused else { return }
                self.pauseGenerations[id] = nil
                if let data { self.resumeData[id] = data }
            }
        })
        clearTask(id: id)
    }

    func retryAction(for record: DownloadRecord) -> DownloadRetryAction? {
        guard record.state == .paused || record.state == .failed, mayTransfer(record),
              !NativeDownloadOwner.isPersonalFile(record.remoteURL) else { return nil }
        guard !sourceExpired(for: record) else { return nil }
        let canResume: Bool
        if transport(for: record) == .hls {
            #if os(iOS)
            if let task = assetTaskForRecord[record.id] {
                // The scheduler can reuse only this handle until the old task retires.
                guard record.state == .paused, task.state == .suspended else { return nil }
                canResume = true
            } else {
                canResume = false
            }
            #else
            return nil
            #endif
        } else {
            canResume = resumeData[record.id]?.isEmpty == false
        }
        return DownloadRetryAction.forTransfer(
            state: record.state, bytesDone: record.bytesDone, canResume: canResume,
            external: record.macDownloadLocationID != nil, held: record.heldForOwner == true,
            hasTimeCoverage: (record.hlsProgress ?? 0) > 0)
    }

    /// A stale button must not requeue a replacement or turn a displayed Resume into a known restart.
    func perform(_ action: DownloadRetryAction, for record: DownloadRecord) {
        guard !Task.isCancelled, store.record(id: record.id) == record else { return }
        // The listener may retire without publishing a row change. Reveal the replacement action
        // for this viewer, without interpreting the old tap as consent to choose a new source.
        if record.state == .paused, peerReturn(for: record) != nil {
            failNativeSource(id: record.id)
            return
        }
        guard retryAction(for: record) == action else { return }
        resume(id: record.id)
    }

    func resume(id: UUID) {
        settleLaunchBoundary()
        guard let record = store.record(id: id), mayTransfer(record) else { return }
        guard record.state == .paused || record.state == .failed else { return }
        guard !sourceExpired(for: record) else { failNativeSource(id: id); return }
        guard !NativeDownloadOwner.isPersonalFile(record.remoteURL) else {
            store.update(id: id) { $0.state = .failed; $0.errorText = String(localized: "Server download permission could not be verified.") }
            return
        }
        #if os(macOS)
        guard macExternalTasks[id]?.removeWhenClosed != true else { return }
        #endif
        pauseGenerations[id] = nil
        store.update(id: id) { $0.state = .queued; $0.errorText = nil; $0.taskIdentifier = nil }
        appendToQueueOrder(id)
        fillAvailableSlots()
    }

    /// Cancel and remove the download entirely (task + record + on-disk file).
    func cancel(id: UUID) {
        #if os(macOS)
        if var task = macExternalTasks[id] {
            task.removeWhenClosed = true
            macExternalTasks[id] = task
            parkMacDownload(id, message: String(localized: "This download was interrupted."))
            task.transfer.cancel()
            return
        }
        #endif
        taskForRecord[id]?.cancel()
        #if os(iOS)
        cancelAssetTask(id: id)
        #endif
        clearTask(id: id, drainQueue: false)
        releaseNativeSource(id: id)
        pauseGenerations[id] = nil
        resumeData[id] = nil
        unlockedSaveFailures[id] = nil
        awaitingUnlockRetry.remove(id)
        store.remove(id: id)
        #if os(macOS)
        if let record = store.record(id: id), record.macDownloadLocationID != nil,
           record.state != .completed {
            store.update(id: id) {
                $0.state = .paused
                $0.errorText = MacDownloadLocations.LocationError.unavailable.errorDescription
            }
        }
        #endif
        pruneQueueOrder()
        fillAvailableSlots()
    }

    /// A delayed queue gesture cannot permanently delete a file that finished
    /// between rendering the pending action and receiving the tap.
    func cancelPending(_ shown: DownloadRecord) {
        guard shown.state != .completed, let current = store.record(id: shown.id),
              current.state == shown.state, current.taskIdentifier == shown.taskIdentifier,
              current.ownerAccountID == shown.ownerAccountID, current.queuedSignedOut == shown.queuedSignedOut,
              current.originProfileID == shown.originProfileID, current.originViewerStamp == shown.originViewerStamp,
              current.macDownloadAttemptID == shown.macDownloadAttemptID else { return }
        cancel(id: shown.id)
    }

    /// A completion callback can still hold its file briefly after publishing the row.
    func storageTransferIsIdle(_ id: UUID) -> Bool {
        guard taskForRecord[id] == nil, nativeSources[id] == nil else { return false }
        #if os(macOS)
        guard macExternalTasks[id] == nil else { return false }
        #elseif os(iOS)
        guard assetTaskForRecord[id] == nil else { return false }
        #endif
        return true
    }

    // MARK: Queue manager (concurrency cap + reorder)

    private static func clampConcurrency(_ value: Int) -> Int {
        min(max(value, concurrencyRange.lowerBound), concurrencyRange.upperBound)
    }

    /// Set the max-concurrent-downloads cap (queue manager). Clamped to `concurrencyRange` and persisted.
    /// RAISING the cap pulls queued items into the newly-freed slots right away; LOWERING it leaves every
    /// running transfer alone (stopping one could corrupt a partial file) and simply gates future starts.
    func setMaxConcurrentDownloads(_ value: Int) {
        let clamped = Self.clampConcurrency(value)
        guard clamped != maxConcurrentDownloads else { return }
        maxConcurrentDownloads = clamped
        UserDefaults.standard.set(clamped, forKey: Self.maxConcurrentDefaultsKey)
        fillAvailableSlots()   // no-op when the cap dropped and activeWeight already meets it
    }

    /// `.queued` records in the exact order they will start: explicit `queueOrder` first, then `addedAt`
    /// for any id not yet in the order list. The queue view and the drainer both read THIS, so what the
    /// user sees is what starts next.
    func orderedQueuedRecords() -> [DownloadRecord] {
        let rank = Dictionary(queueOrder.enumerated().map { ($1, $0) }, uniquingKeysWith: { first, _ in first })
        return store.records
            .filter { $0.state == .queued }
            .sorted { a, b in
                switch (rank[a.id], rank[b.id]) {
                case let (x?, y?): return x < y
                case (_?, nil):    return true            // an ordered item precedes an unordered one
                case (nil, _?):    return false
                case (nil, nil):   return a.addedAt < b.addedAt
                }
            }
    }

    /// Move a pending (`.queued`) download one place earlier / later in the drain order. A no-op when the
    /// item is already at that end, or is no longer queued (it started or was paused between taps).
    func moveQueuedEarlier(id: UUID) { reorderQueued(id: id, by: -1) }
    func moveQueuedLater(id: UUID)   { reorderQueued(id: id, by: +1) }

    private func reorderQueued(id: UUID, by delta: Int) {
        var ids = orderedQueuedRecords().map(\.id)
        guard let from = ids.firstIndex(of: id) else { return }
        let to = from + delta
        guard ids.indices.contains(to) else { return }   // already first / last: nothing to do
        ids.swapAt(from, to)
        // Persist this queued ordering as authoritative; the drainer reads it on the next free slot.
        queueOrder = ids
        UserDefaults.standard.set(ids.map(\.uuidString), forKey: Self.queueOrderDefaultsKey)
    }

    /// Append a freshly-queued download to the tail of the drain order. Idempotent, so a re-queue (e.g. a
    /// paused item resumed while every slot is busy) never duplicates the id.
    private func appendToQueueOrder(_ id: UUID) {
        guard !queueOrder.contains(id) else { return }
        queueOrder.append(id)
        UserDefaults.standard.set(queueOrder.map(\.uuidString), forKey: Self.queueOrderDefaultsKey)
    }

    private func prependToQueueOrder(_ id: UUID) {
        queueOrder.removeAll { $0 == id }
        queueOrder.insert(id, at: 0)
        UserDefaults.standard.set(queueOrder.map(\.uuidString), forKey: Self.queueOrderDefaultsKey)
    }

    /// Drop ids whose record is gone (cancelled / auto-deleted). State flips (queued <-> downloading <->
    /// paused) are left in place so a paused item keeps its position when it re-queues. Persists only on a
    /// real change, so an ordinary terminal transition with a clean order pays nothing.
    private func pruneQueueOrder() {
        let filtered = queueOrder.filter { store.record(id: $0) != nil }
        guard filtered != queueOrder else { return }
        queueOrder = filtered
        UserDefaults.standard.set(filtered.map(\.uuidString), forKey: Self.queueOrderDefaultsKey)
    }

    /// The sole media-task starter. One ordered pass starts every item admitted by the aggregate weighted cap.
    /// Rejected and deferred records do not stop later queued work from using an available slot.
    private func fillAvailableSlots() {
        settleLaunchBoundary()
        guard !boundaryHoldsAdmission else {
            boundaryDeferredAdmission = true
            return
        }
        guard schedulerCoordinator.beginDrain() else { return }
        defer {
            if schedulerCoordinator.finishDrain() {
                fillAvailableSlots()
            }
        }
        var projectedWeight = activeWeight
        DownloadSchedulerCoordinator.drain(
            limit: maxConcurrentDownloads,
            activeWeight: &projectedWeight,
            queued: orderedQueuedRecords(),
            transport: { self.transport(for: $0) },
            start: { self.startQueued($0) })
    }

    // MARK: Task lifecycle

    private func freeSpace(at directory: URL) -> Int64? {
        #if os(iOS)
        // Include caches that iOS can purge for a user-initiated download. tvOS lacks this key.
        return (try? directory.resourceValues(
            forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?.volumeAvailableCapacityForImportantUsage
        #else
        return (try? directory.resourceValues(
            forKeys: [.volumeAvailableCapacityKey]))?.volumeAvailableCapacity.map(Int64.init)
        #endif
    }

    private func sameVolume(_ lhs: URL, _ rhs: URL) -> Bool {
        if lhs == rhs { return true }
        #if os(macOS)
        // Two different selected folders can share a volume. Use the current mount, never its display name.
        let fm = FileManager.default
        guard let left = try? fm.attributesOfItem(atPath: lhs.path)[.systemNumber] as? NSNumber,
              let right = try? fm.attributesOfItem(atPath: rhs.path)[.systemNumber] as? NSNumber else { return true }
        return left == right
        #else
        return true
        #endif
    }

    /// Re-evaluate every selected destination with all live commitments on that volume.
    /// A paused request may have to restart, so a plan reserves its full size.
    func tripSpace(for rows: [DownloadRecord]) -> Set<UUID> {
        var result = Set<UUID>()
        let pending = store.records.filter { $0.state == .queued || $0.state == .downloading || $0.state == .paused }
        var checked = [URL: Bool]()
        for row in rows {
            guard row.state != .completed, row.state != .failed, mayTransfer(row),
                  let directory = store.storedFileURL(for: row)?.deletingLastPathComponent() else { continue }
            if checked[directory] == nil {
                var claims: [(Int64, Int64)] = pending.compactMap { pending in
                    guard let folder = store.storedFileURL(for: pending)?.deletingLastPathComponent(),
                          sameVolume(directory, folder) else { return nil }
                    return (pending.isHLSPackage ? 0 : pending.bytesTotal,
                            pending.state == .downloading ? pending.bytesDone : 0)
                }
                let copying = store.reservedCopyBytes(on: directory)
                if copying > 0 { claims.append((copying, 0)) }
                checked[directory] = DownloadTrip.space(free: freeSpace(at: directory), pending: claims)
            }
            if checked[directory] == true { result.insert(row.id) }
        }
        return result
    }

    /// Rebuild on the main actor from the live ownership maps. Releasing a task releases its claim,
    /// even when a cancelled worker later sends another delegate callback.
    private func storageShortfall(for record: DownloadRecord) -> Bool {
        guard let directory = store.storedFileURL(for: record)?.deletingLastPathComponent(),
              let free = freeSpace(at: directory) else { return false }
        var budget = DownloadStorageBudget(freeBytes: free)
        let copying = store.reservedCopyBytes(on: directory)
        if copying > 0, !budget.reserve(total: copying, done: 0) { return true }
        guard budget.reserve(total: record.bytesTotal, done: record.bytesDone) else { return true }
        #if os(macOS)
        let active = Set(taskForRecord.keys).union(macExternalTasks.keys)
        #else
        let active = taskForRecord.keys
        #endif
        for id in active where id != record.id {
            guard let row = store.progressRecord(id: id), row.state == .downloading else { continue }
            #if os(macOS)
            if let external = macExternalTasks[id] {
                guard row.macDownloadAttemptID == external.attempt else { continue }
            } else {
                guard let task = taskForRecord[id], task.taskIdentifier == row.taskIdentifier else { continue }
            }
            #else
            guard let task = taskForRecord[id], task.taskIdentifier == row.taskIdentifier else { continue }
            #endif
            guard let folder = store.storedFileURL(for: row)?.deletingLastPathComponent(),
                  sameVolume(directory, folder) else { continue }
            guard budget.reserve(total: row.bytesTotal, done: row.bytesDone) else { return true }
        }
        return false
    }

    private func startTask(for record: DownloadRecord, url: URL) -> DownloadStartDisposition {
        var start = record
        // Only a genuine resume can claim credit for the previous prefix.
        if resumeData[record.id]?.isEmpty == true { resumeData[record.id] = nil }
        if resumeData[record.id] == nil { start.bytesDone = 0 }
        if storageShortfall(for: start) {
            store.update(id: record.id) {
                $0.state = .failed
                $0.errorText = "Not enough storage to save this download. Free up space and try again."
            }
            releaseNativeSource(id: record.id)
            return .rejected
        }
        let foreground = record.isTorrent || nativeSources[record.id] != nil
        let session = foreground ? foregroundSession : backgroundSession
        let task: URLSessionDownloadTask
        if let data = resumeData[record.id] {
            task = session.downloadTask(withResumeData: data)
            resumeData[record.id] = nil
        } else {
            task = makeTask(on: session, url: url, headers: nativeSources[record.id] == nil ? record.headers : nil)
        }
        store.update(id: record.id) {
            $0.state = .downloading
            $0.bytesDone = start.bytesDone
            $0.errorText = nil
        }
        bind(task: task, to: record.id, on: session)
        // Persist the destination filename on the task (survives relaunch via the background session). See
        // the matching note in resume(): this is how the off-main delegate recovers the destination after a
        // relaunch empties the in-memory maps.
        task.taskDescription = record.localFilename
        let destination = store.fileURL(for: record)
        // A cancelled native delegate may already be moving its temp file off-main. Give that exact
        // task a staging path; only its still-current MainActor finalizer may install the canonical file.
        let taskDestination = nativeSources[record.id] == nil ? destination
            : destination.deletingLastPathComponent()
                .appendingPathComponent(".native-\(record.id.uuidString)-\(task.taskIdentifier).partial")
        destinations.set(taskDestination, for: Self.taskKey(session, task.taskIdentifier))
        // Apply the CompleteUntilFirstUserAuthentication protection class to the Downloads dir BEFORE the
        // background daemon stages its temp file. Without this, a transfer that COMPLETES while the device is
        // locked (an overnight / backgrounded multi-GB download) cannot create the file and fails with -3000
        // even with ample free space. The completion-move also ensures this, but that is too late for the
        // staging write; doing it here also makes the -3000 self-heal restart path productive.
        try? DownloadStore.ensureDownloadsDirectoryExists()
        beginForegroundAssertionIfNeeded(for: record)
        // Breadcrumb into the EXPORTABLE diagnostic log so a user report shows the download's whole life
        // (START here, then either the save outcome in didFinishDownloadingTo or the -3000 branch in
        // didCompleteWithError). Before this the download subsystem logged only via NSLog, invisible in the
        // log users actually attach, which is why #132 could not be diagnosed from two rounds of reports.
        if record.remoteURL == Self.peerSourceMarker {
            guard taskForRecord[record.id] === task, let current = store.record(id: record.id),
                  current.state == .downloading, mayTransfer(current), !sourceExpired(for: current) else {
                task.cancel()
                if taskForRecord[record.id] === task { failNativeSource(id: record.id) }
                return .rejected
            }
        }
        logDownload("START id=\(record.id.uuidString) host=\(url.host ?? "?") torrent=\(record.isTorrent) session=\(foreground ? "fg" : "bg")")
        primePeer(id: record.id)
        task.resume()
        return .started
    }

    #if os(iOS)
    // MARK: HLS offline (AVAssetDownloadTask -> .movpkg)

    /// Create or resume the HLS task after the shared scheduler admits its aggregate weight.
    private func beginHLSAssetTask(for record: DownloadRecord) -> DownloadStartDisposition {
        if let task = assetTaskForRecord[record.id] {
            store.update(id: record.id) { $0.state = .downloading; $0.errorText = nil }
            task.resume()
            return .started
        }
        guard let url = URL(string: record.remoteURL) else {
            store.update(id: record.id) { $0.state = .failed; $0.errorText = String(localized: "Invalid source URL") }
            return .rejected
        }
        let options: [String: Any]? = (record.headers?.isEmpty ?? true) ? nil : ["AVURLAssetHTTPHeaderFieldsKey": record.headers!]
        let asset = AVURLAsset(url: url, options: options)
        guard let task = hlsAssetSession.makeAssetDownloadTask(asset: asset, assetTitle: record.displayTitle,
                                                               assetArtworkData: nil, options: nil) else {
            store.update(id: record.id) { $0.state = .failed; $0.errorText = String(localized: "This HLS source can't be downloaded (it may be protected or unavailable).") }
            return .rejected
        }
        store.update(id: record.id) {
            $0.state = .downloading
            $0.errorText = nil
            $0.setHLSProgress(0)
        }
        task.taskDescription = record.id.uuidString
        assetTaskForRecord[record.id] = task
        recordForAssetTask[task.taskIdentifier] = record.id
        // Persist the asset task's identifier so a relaunch can re-wire pause/cancel to the live task (the
        // uuid in taskDescription still serves as the fallback match). Cosmetic field.
        store.update(id: record.id) { $0.taskIdentifier = task.taskIdentifier }
        task.resume()
        return .started
    }

    /// Record id for an asset task, recovering across a relaunch (in-memory map empty) via the uuid stored in
    /// `taskDescription`, and re-binding so later callbacks resolve fast.
    private func assetRecordID(for task: AVAssetDownloadTask) -> UUID? {
        if let id = recordForAssetTask[task.taskIdentifier], let record = store.record(id: id),
           HLSBackgroundRecoveryPolicy.accepts(recoveryCandidate(for: record), for: .hlsAsset) { return id }
        guard let desc = task.taskDescription, let id = UUID(uuidString: desc),
              let record = store.record(id: id),
              HLSBackgroundRecoveryPolicy.accepts(recoveryCandidate(for: record), for: .hlsAsset),
              (record.taskIdentifier == nil || record.taskIdentifier == task.taskIdentifier) else { return nil }
        recordForAssetTask[task.taskIdentifier] = id
        return id
    }

    /// Cancel + forget a live HLS asset task (its partial `.movpkg` is discarded by AVFoundation on cancel).
    private func cancelAssetTask(id: UUID) {
        guard let record = store.record(id: id), isHLSRecord(record) else {
            assetTaskForRecord[id] = nil
            return
        }
        let task = assetTaskForRecord[id]
        let taskIdentifier = task?.taskIdentifier ?? record.taskIdentifier
        if let taskIdentifier {
            if let location = hlsAssetLifecycle.cancel(taskIdentifier: taskIdentifier) {
                cleanupHLSAsset(at: location, taskIdentifier: taskIdentifier)
            }
            recordForAssetTask[taskIdentifier] = nil
            task?.cancel()
        }
        assetTaskForRecord[id] = nil
    }

    private func cleanupHLSAsset(at location: URL, taskIdentifier: Int) {
        // The callback ledger is process-local. A duplicate after relaunch can
        // name a package already committed to the active or recoverable index.
        let indexed = DownloadPackageSize.relativePath(for: location).map { path in
            store.records.contains { $0.hlsRelativePath?.caseInsensitiveCompare(path) == .orderedSame } ||
                store.recentlyRemoved.contains { $0.hlsRelativePath?.caseInsensitiveCompare(path) == .orderedSame }
        } ?? false
        let succeeded = indexed || Self.removeHLSAsset(at: location)
        hlsAssetLifecycle.finishCleanup(
            taskIdentifier: taskIdentifier,
            location: location,
            succeeded: succeeded)
    }

    private nonisolated static func removeHLSAsset(at location: URL) -> Bool {
        guard DownloadPackageSize.relativePath(for: location) != nil else {
            return !FileManager.default.fileExists(atPath: location.path)
        }
        guard let error = HLSAssetCleanupPolicy.remove(
            using: { try FileManager.default.removeItem(at: location) },
            isAbsent: { !FileManager.default.fileExists(atPath: location.path) }) else {
            return true
        }
        let message = "HLS cleanup failed path=\(location.path) attempts=\(HLSAssetCleanupPolicy.maxAttempts) error=\(error)"
        NSLog("[downloads] %@", message)
        DiagnosticsLog.log("downloads", message)
        return false
    }

    private func isHLSRecord(_ record: DownloadRecord) -> Bool {
        if record.isHLSOffline || record.localFilename.hasSuffix(".movpkg") { return true }
        guard let url = URL(string: record.remoteURL) else { return false }
        return DownloadSourceClassifier.classify(url: url, hintedFilename: nil) == .hls
    }
    #endif

    private func makeTask(on session: URLSession, url: URL, headers: [String: String]?) -> URLSessionDownloadTask {
        var request = URLRequest(url: url)
        if NativeDownloadOwner.isLocalPeer(url.absoluteString, isTorrent: false) {
            request.httpShouldHandleCookies = false
            request.cachePolicy = .reloadIgnoringLocalCacheData
            request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        }
        // Apply the add-on's declared request headers (behaviorHints.proxyHeaders): a CDN behind a
        // header-gated add-on rejects a request without the right Referer / User-Agent.
        for (name, value) in headers ?? [:] { request.setValue(value, forHTTPHeaderField: name) }
        return session.downloadTask(with: request)
    }

    private func bind(task: URLSessionDownloadTask, to id: UUID, on session: URLSession) {
        taskForRecord[id] = task
        recordForTask[Self.taskKey(session, task.taskIdentifier)] = id
        // Persist the task identifier so a relaunch can map this still-running background task back to its
        // record and re-wire pause/cancel. A cosmetic-only field, so a bare progress write is fine (do not
        // force an index rewrite here beyond the store's default).
        store.update(id: id) { $0.taskIdentifier = task.taskIdentifier }
    }

    private func clearTask(id: UUID, drainQueue: Bool = true) {
        // Identical task identifiers exist in both sessions. Clear only this record's exact bindings.
        for key in recordForTask.compactMap({ $0.value == id ? $0.key : nil }) {
            recordForTask[key] = nil
            destinations.remove(key)
        }
        taskForRecord[id] = nil
        lastProgressPush[id] = nil
        if store.record(id: id) != nil { store.update(id: id) { $0.taskIdentifier = nil } }
        endForegroundAssertionIfIdle()
        pruneQueueOrder()
        if drainQueue { fillAvailableSlots() }
    }

    private func releaseNativeSource(id: UUID) {
        let source = nativeSources.removeValue(forKey: id)
        source?.prime?.cancel()
        if source != nil { resumeData[id] = nil }
        source?.lease?.close()
    }

    private func nativeSourceDidClose(id: UUID) {
        guard nativeSources[id]?.lease?.isClosed == true else { return }
        failNativeSource(id: id)
        fillAvailableSlots()
    }

    private func failNativeSource(id: UUID) {
        #if os(macOS)
        macExternalTasks[id]?.transfer.cancel()
        #endif
        taskForRecord[id]?.cancel()
        clearTask(id: id, drainQueue: false)
        releaseNativeSource(id: id)
        pauseGenerations[id] = nil
        resumeData[id] = nil
        awaitingUnlockRetry.remove(id)
        unlockedSaveFailures[id] = nil
        store.update(id: id) {
            if $0.remoteURL == Self.peerSourceMarker || NativeDownloadOwner.isLocalPeer($0.remoteURL, isTorrent: $0.isTorrent) {
                Self.retirePeer(&$0)
            } else {
                $0.state = .failed
                $0.errorText = Self.nativeSourceExpired
            }
        }
    }

    // MARK: Concurrency queue

    private var activeWeight: Int {
        var weight = taskForRecord.count
        #if os(macOS)
        weight += macExternalTasks.count
        #endif
        #if os(iOS)
        weight += assetTaskForRecord.keys.reduce(into: 0) { total, id in
            if store.record(id: id)?.state == .downloading { total += DownloadSchedulerCoordinator.Transport.hls.weight }
        }
        #endif
        return weight
    }

    private func transport(for record: DownloadRecord) -> DownloadSchedulerCoordinator.Transport {
        #if os(iOS)
        if isHLSRecord(record) { return .hls }
        #else
        if record.localFilename.hasSuffix(".movpkg") { return .hls }
        #endif
        return .byte
    }

    private func startQueued(_ record: DownloadRecord) -> DownloadStartDisposition {
        guard record.state == .queued else { return .deferred }
        // Only the owner of the device may request a transfer's address.
        guard mayTransfer(record) else { return .deferred }
        guard !NativeDownloadOwner.isPersonalFile(record.remoteURL) else {
            store.update(id: record.id) { $0.state = .failed; $0.errorText = String(localized: "Server download permission could not be verified.") }
            return .rejected
        }
        if sourceExpired(for: record) {
            failNativeSource(id: record.id)
            return .rejected
        }
        guard let url = nativeSources[record.id]?.url ?? URL(string: record.remoteURL) else {
            store.update(id: record.id) { $0.state = .failed; $0.errorText = "Invalid source URL" }
            releaseNativeSource(id: record.id)
            return .rejected
        }
        if transport(for: record) == .hls {
            #if os(iOS)
            return beginHLSAssetTask(for: record)
            #else
            store.update(id: record.id) {
                $0.state = .failed
                $0.errorText = String(localized: "This source streams in segments (HLS), which can't be saved for offline on this device yet. Download it on iPhone or iPad.")
            }
            return .rejected
            #endif
        }
        #if os(macOS)
        if record.macDownloadLocationID != nil {
            return startMacExternalTask(for: record, url: url)
        }
        #endif
        return startTask(for: record, url: url)
    }

    #if os(macOS)
    private func startMacExternalTask(for record: DownloadRecord, url: URL) -> DownloadStartDisposition {
        let id = record.id
        // The prior attempt still owns its worker and queue slot until cancellation has closed its file.
        guard macExternalTasks[id] == nil else { return .deferred }
        guard let location = record.macDownloadLocationID,
              let destination = store.storedFileURL(for: record) else {
            parkMacDownload(id, message: MacDownloadLocations.LocationError.unavailable.errorDescription)
            return .rejected
        }
        if let filename = record.macDownloadFilename, let fileID = record.macDownloadStagedFileID,
           !MacDownloadLocations.shared.removeOwnedFile(location: location, filename: filename, fileID: fileID) {
            parkMacDownload(id, message: String(localized: "VortX couldn’t remove the previous partial download. Check the drive and try again."))
            return .rejected
        }
        let directory = destination.deletingLastPathComponent()
        var start = record
        start.bytesDone = 0
        if storageShortfall(for: start) {
            parkMacDownload(id, message: String(localized: "Free up space on the selected download drive and try again."))
            return .rejected
        }
        let attempt = UUID()
        guard let filename = record.macDownloadFilename(for: attempt) else { return .rejected }
        do {
            try store.commitTransfer(id: id) {
                $0.macDownloadAttemptID = attempt
                $0.macDownloadStagedBytes = nil
                $0.macDownloadStagedFileID = nil
                $0.state = .downloading
                $0.bytesDone = 0
                $0.errorText = nil
                $0.taskIdentifier = nil
            }
        } catch {
            parkMacDownload(id, message: String(localized: "VortX couldn’t save the download queue. Free up a little space on this Mac and try again."))
            return .rejected
        }
        var request = URLRequest(url: url)
        let localPeer = record.remoteURL == Self.peerSourceMarker
        if localPeer { request.httpShouldHandleCookies = false }
        if nativeSources[id] == nil {
            for (name, value) in record.headers ?? [:] { request.setValue(value, forHTTPHeaderField: name) }
        }
        let admitsPeer: (@MainActor @Sendable () -> Bool)?
        if localPeer {
            admitsPeer = { [weak self] in
                guard let self, self.macExternalTasks[id]?.attempt == attempt,
                      let row = self.store.record(id: id), row.macDownloadAttemptID == attempt,
                      row.state == .downloading else { return false }
                guard self.mayTransfer(row), !self.sourceExpired(for: row) else {
                    self.failNativeSource(id: id)
                    return false
                }
                return true
            }
        } else { admitsPeer = nil }
        let transfer = MacExternalDownloadTransfer(request: request, directory: directory, locationID: location, filename: filename,
            admitsPeer: admitsPeer,
            reserveLength: { [weak self] total in
                guard let self, self.macExternalTasks[id]?.attempt == attempt,
                      var row = self.store.progressRecord(id: id), row.macDownloadAttemptID == attempt,
                      row.state == .downloading, self.mayTransfer(row), !self.sourceExpired(for: row),
                      self.store.storedFileURL(for: row)?.deletingLastPathComponent() == directory else { return false }
                row.bytesDone = 0
                row.bytesTotal = total
                guard !self.storageShortfall(for: row) else { return false }
                self.store.update(id: id, persistIndex: false) { $0.bytesTotal = total }
                return true
            },
            progress: { [weak self] done, total in
                Task { @MainActor in
                    guard let self, self.macExternalTasks[id]?.attempt == attempt,
                          var row = self.store.progressRecord(id: id), row.macDownloadAttemptID == attempt,
                          row.state == .downloading else { return }
                    if localPeer, self.sourceExpired(for: row) { self.failNativeSource(id: id); return }
                    row.bytesDone = done
                    if total <= 0, self.storageShortfall(for: row) {
                        self.parkMacDownload(id, message: String(localized: "Free up space on the selected download drive and try again."))
                        self.macExternalTasks[id]?.transfer.cancel()
                        return
                    }
                    self.store.update(id: id, persistIndex: false) {
                        $0.bytesDone = done
                        if total > 0 { $0.bytesTotal = total }
                    }
                }
            }, completion: { [weak self] result in
                Task { @MainActor in self?.finishMacExternalTask(id, attempt: attempt, result: result) }
            })
        macExternalTasks[id] = MacExternalTask(attempt: attempt, transfer: transfer)
        transfer.start { @MainActor [weak self] fileID in
            guard let self, self.macExternalTasks[id]?.attempt == attempt,
                  let record = self.store.record(id: id), record.macDownloadAttemptID == attempt,
                  record.state == .downloading else { return false }
            if self.sourceExpired(for: record) {
                self.failNativeSource(id: id)
                return false
            }
            do {
                try self.store.commitTransfer(id: id) { $0.macDownloadStagedFileID = fileID }
                self.primePeer(id: id)
                return true
            } catch {
                self.parkMacDownload(id, message: String(localized: "VortX couldn’t save the download queue. Free up a little space on this Mac and try again."))
                return false
            }
        }
        return .started
    }

    private func parkMacDownload(_ id: UUID, message: String?) {
        store.update(id: id) {
            $0.state = .paused
            $0.bytesDone = 0
            $0.errorText = message
            $0.taskIdentifier = nil
        }
    }

    private func finishMacExternalTask(
        _ id: UUID, attempt: UUID,
        result: Result<MacExternalDownloadTransfer.StagedFile, MacExternalDownloadTransfer.Failure>
    ) {
        guard let task = macExternalTasks[id], task.attempt == attempt else { return }
        macExternalTasks[id] = nil
        if task.removeWhenClosed {
            if case .success(let staged) = result { staged.discard() }
            cancel(id: id)
            return
        }
        defer {
            pruneQueueOrder()
            fillAvailableSlots()
        }
        guard let record = store.record(id: id), record.macDownloadAttemptID == attempt,
              record.state == .downloading else { return }
        if sourceExpired(for: record) {
            if case .success(let staged) = result { staged.discard() }
            failNativeSource(id: id)
            return
        }
        guard let destination = store.storedFileURL(for: record) else {
            parkMacDownload(id, message: MacDownloadLocations.LocationError.unavailable.errorDescription)
            return
        }
        switch result {
        case .success(let staged):
            guard record.macDownloadStagedFileID == staged.fileIdentity else {
                staged.discard()
                parkMacDownload(id, message: MacDownloadLocations.LocationError.unavailable.errorDescription)
                return
            }
            do {
                try staged.verify(at: destination)
                let bytes = staged.bytes
                try store.commitTransfer(id: id) {
                    $0.macDownloadStagedBytes = bytes
                    $0.bytesDone = bytes
                    $0.bytesTotal = bytes
                    $0.state = .completed
                    $0.errorText = nil
                }
                staged.keep()
                releaseNativeSource(id: id)
            } catch let failure as MacExternalDownloadTransfer.Failure {
                staged.discard()
                parkMacDownload(id, message: failure.message)
            } catch {
                staged.discard()
                parkMacDownload(id, message: String(localized: "VortX couldn’t save the download queue. Free up a little space on this Mac and try again."))
            }
        case .failure(let failure):
            switch failure {
            case .invalidResponse, .httpStatus, .incompleteResponse, .notMedia, .network:
                store.update(id: id) {
                    $0.state = .failed
                    $0.bytesDone = 0
                    $0.errorText = failure.message
                }
                releaseNativeSource(id: id)
            default:
                parkMacDownload(id, message: failure.message)
            }
        }
    }
    #endif

    private func recordID(for task: URLSessionTask, on session: URLSession) -> UUID? { recordForTask[Self.taskKey(session, task.taskIdentifier)] }

    private func recoveryCandidate(for record: DownloadRecord) -> HLSBackgroundRecoveryPolicy.Candidate {
        #if os(iOS)
        let isHLS = isHLSRecord(record)
        #else
        let isHLS = false
        #endif
        return HLSBackgroundRecoveryPolicy.Candidate(
            id: record.id.uuidString,
            taskIdentifier: record.taskIdentifier,
            isHLS: isHLS,
            isTorrent: record.isTorrent,
            playbackOnly: NativeDownloadOwner.isPersonalFile(record.remoteURL) || sourceExpired(for: record),
            downloading: record.state == .downloading)
    }

    /// Adopt a background-relaunch completion handler. The app delegate retains it until this main-actor method
    /// runs, then the exact session barrier retains it until that session drains its delegate events AND all HLS
    /// finalizers have joined. The identifier-specific reconnect deliberately materializes the session even when
    /// the store has zero `.downloading` records, because UIKit can relaunch for queued events after the record
    /// was already reconciled or removed. Adoption rotates away from an unadopted finished generation so a prior
    /// drain cannot release this handler before the current generation's finish callback.
    func adoptBackgroundEvents(for identifier: String, completionHandler: @escaping () -> Void) {
        let barrier = backgroundEventBarriers.beginAdoption(for: identifier)
        guard !barrier.addCompletion(completionHandler) else {
            completionHandler()
            return
        }
        barrier.beginFinalization()
        reconnectInFlightDownloads(for: identifier, hasInFlightRecords: true, barrier: barrier)
    }

    /// Reconnect after an app relaunch so pause/cancel operate on the real, still-running transfers again.
    ///
    /// A `.background` URLSession (and an `AVAssetDownloadURLSession`) keeps its tasks RUNNING while the app
    /// is killed, but the new process starts with EMPTY in-memory maps: `taskForRecord` / `recordForTask`
    /// (byte downloads) and `assetTaskForRecord` / `recordForAssetTask` (HLS). Until we re-adopt those tasks,
    /// a download shows as `.downloading` yet pause/cancel find no live task and silently no-op. So here we:
    ///
    ///  1. Re-CREATE each background session with its SAME identifier + delegate (a background session must be
    ///     recreated in the new process to receive its running tasks), done by touching the lazy sessions.
    ///  2. `getAllTasks` and RECONCILE: map each live task back to its record (persisted `taskIdentifier`
    ///     first, then the filename/uuid we serialized on `taskDescription`), so its pause/cancel controls
    ///     drive the real task again. An ORPHAN task with no matching store record is cancelled. Any store
    ///     record still marked `.downloading` with NO live task is reconciled to `.paused` (resumable),
    ///     never deleted, since its bytes-on-disk / partial asset are intact.
    ///
    /// Idempotent + fail-soft: safe to call at launch AND from the background-relaunch handler; a
    /// reconnection miss reconciles to `.paused` rather than crashing or dropping a good download. A normal
    /// launch with no in-flight records remains a no-op; an identifier-specific relaunch still materializes
    /// exactly the named session so its queued events reach this delegate.
    func reconnectInFlightDownloads() {
        let inFlight = store.records.filter { $0.state == .downloading }
        reconnectInFlightDownloads(for: nil, hasInFlightRecords: !inFlight.isEmpty)
    }

    private func reconnectInFlightDownloads(
        for identifier: String?,
        hasInFlightRecords: Bool? = nil,
        barrier: HLSBackgroundEventBarrier? = nil
    ) {
        #if os(iOS)
        let hlsIdentifier = Self.hlsSessionIdentifier
        #else
        let hlsIdentifier = ""
        #endif
        let hasInFlight = hasInFlightRecords ?? store.records.contains { $0.state == .downloading }
        let sessions = HLSBackgroundRecoveryPolicy.sessionsToMaterialize(
            for: identifier,
            backgroundIdentifier: Self.backgroundSessionIdentifier,
            hlsIdentifier: hlsIdentifier,
            hasInFlightRecords: hasInFlight)
        guard !sessions.isEmpty else {
            fillAvailableSlots()
            Self.finishBackgroundEventWork(barrier)
            return
        }
        // Admission closes before the launch boundary applies, so a slot that boundary frees starts nothing
        // until this pass adopted the transfers the system kept running and counts them against the cap.
        // A record another owner left still reads as in flight above, so its system task is found and
        // cancelled by this pass.
        schedulerCoordinator.beginReconciliation(callbackCount: sessions.count)
        settleLaunchBoundary()
        for session in sessions { reconnect(session: session, barrier: barrier) }
    }

    private func reconnect(
        session: HLSBackgroundRecoveryPolicy.SessionKind,
        barrier: HLSBackgroundEventBarrier?
    ) {
        switch session {
        case .byteBackground:
            // Force the lazy background byte-download session to materialize, then re-adopt its tasks.
            let byteSession = backgroundSession
            byteSession.getAllTasks { tasks in
                let downloadTasks = tasks.compactMap { $0 as? URLSessionDownloadTask }
                Task { @MainActor [self] in
                    defer { self.finishReconciliationCallback(barrier: barrier) }
                    self.reconcileByteTasks(downloadTasks)
                }
            }
        case .hlsAsset:
            #if os(iOS)
            // Force the lazy HLS asset session to materialize, including the zero-record relaunch case.
            let assetSession = hlsAssetSession
            assetSession.getAllTasks { tasks in
                let assetTasks = tasks.compactMap { $0 as? AVAssetDownloadTask }
                Task { @MainActor [self] in
                    defer { self.finishReconciliationCallback(barrier: barrier) }
                    self.reconcileAssetTasks(assetTasks)
                }
            }
            #else
            finishReconciliationCallback(barrier: barrier)
            #endif
        }
    }

    private func finishReconciliationCallback(barrier: HLSBackgroundEventBarrier?) {
        Self.finishBackgroundEventWork(barrier)
        if schedulerCoordinator.completeReconciliationCallback() {
            fillAvailableSlots()
        }
    }

    /// (2) for byte downloads. Re-adopt each live task into the in-memory maps, then reconcile any record
    /// that CLAIMS to be downloading but has no live task down to `.paused`.
    private func reconcileByteTasks(_ tasks: [URLSessionDownloadTask]) {
        var adopted = Set<UUID>()
        for task in tasks {
            guard let id = reconnectRecordID(for: task, filename: task.taskDescription) else {
                // Orphan: a live task with no matching store record (record was deleted while suspended, or
                // is a stale duplicate). Cancel it so it stops consuming bandwidth; nothing to reconcile.
                task.cancel()
                continue
            }
            // Re-wire both maps + the destination the off-main finish callback needs, exactly as bind()/
            // startTask() would have. Do NOT call bind() (it re-persists taskIdentifier via a store write we
            // already have); wire the maps directly.
            taskForRecord[id] = task
            // Reconciled byte tasks come only from backgroundSession.getAllTasks (the default foreground/torrent
            // session does not survive a relaunch), so they are always background-session tasks.
            recordForTask[Self.taskKey(backgroundSession, task.taskIdentifier)] = id
            if let record = store.record(id: id) {
                destinations.set(store.fileURL(for: record), for: Self.taskKey(backgroundSession, task.taskIdentifier))
                store.update(id: id) { $0.taskIdentifier = task.taskIdentifier }
                beginForegroundAssertionIfNeeded(for: record)
            }
            adopted.insert(id)
        }
        reconcileStuckDownloading(excluding: adopted, hlsOnly: false)
    }

    #if os(iOS)
    /// (2) for HLS asset downloads. Mirror of `reconcileByteTasks` for the asset session's live tasks.
    private func reconcileAssetTasks(_ tasks: [AVAssetDownloadTask]) {
        var adopted = Set<UUID>()
        for task in tasks {
            guard let id = reconnectAssetRecordID(for: task) else {
                task.cancel()   // orphan asset task: no record to fill, discard its partial .movpkg
                continue
            }
            if let existing = assetTaskForRecord[id], existing.taskIdentifier != task.taskIdentifier {
                task.cancel()   // stale duplicate: one record may have exactly one live HLS task
                continue
            }
            assetTaskForRecord[id] = task
            recordForAssetTask[task.taskIdentifier] = id
            store.update(id: id) { $0.taskIdentifier = task.taskIdentifier }
            adopted.insert(id)
        }
        reconcileStuckDownloading(excluding: adopted, hlsOnly: true)
    }
    #endif

    /// Any record still marked `.downloading` after reconnection but with NO reconnected live task is
    /// stranded (its session/task did not survive, e.g. a torrent foreground transfer whose server died
    /// while suspended, or a task the OS dropped). Reconcile it to `.paused` so its controls make sense and
    /// the user can resume; never delete it, the partial bytes / asset are still on disk. `hlsOnly` scopes
    /// the sweep to the matching transport so the byte pass doesn't touch HLS records still awaiting the
    /// asset-session callback and vice-versa.
    private func reconcileStuckDownloading(excluding adopted: Set<UUID>, hlsOnly: Bool) {
        for record in store.records where record.state == .downloading {
            guard !adopted.contains(record.id) else { continue }
            #if os(iOS)
            let recordIsHLS = isHLSRecord(record)
            #else
            let recordIsHLS = false
            #endif
            if hlsOnly != recordIsHLS { continue }
            #if os(macOS)
            if record.macDownloadLocationID != nil {
                if macExternalTasks[record.id] != nil { continue }
                parkMacDownload(record.id, message: String(localized: "This download stopped when VortX closed."))
                continue
            }
            #endif
            // Still has a live task from THIS process (never lost); leave it alone.
            if taskForRecord[record.id] != nil { continue }
            #if os(iOS)
            if assetTaskForRecord[record.id] != nil { continue }
            #endif
            store.update(id: record.id) {
                $0.state = .paused
                $0.taskIdentifier = nil
            }
        }
    }

    /// Byte-download record id for a live task during reconnection: persisted `taskIdentifier` first (exact),
    /// then the filename we serialized on `taskDescription` matched against `localFilename`. Both survive a
    /// relaunch; the pair makes a stale identifier fall back to the filename rather than orphaning a task.
    private func reconnectRecordID(for task: URLSessionTask, filename: String?) -> UUID? {
        let candidates = store.records.filter { $0.macDownloadLocationID == nil }.map(recoveryCandidate(for:))
        if let id = HLSBackgroundRecoveryPolicy.matchingID(
            taskIdentifier: task.taskIdentifier, session: .byteBackground, records: candidates),
           let uuid = UUID(uuidString: id) {
            return uuid
        }
        guard let filename else { return nil }
        return store.records.first {
            $0.macDownloadLocationID == nil && $0.localFilename == filename
                && HLSBackgroundRecoveryPolicy.accepts(recoveryCandidate(for: $0), for: .byteBackground)
        }?.id
    }

    #if os(iOS)
    /// HLS asset-download record id for a live task during reconnection: persisted `taskIdentifier` first,
    /// then the record uuid we serialized on `taskDescription`.
    private func reconnectAssetRecordID(for task: AVAssetDownloadTask) -> UUID? {
        let candidates = store.records.map(recoveryCandidate(for:))
        if let id = HLSBackgroundRecoveryPolicy.matchingID(
            taskIdentifier: task.taskIdentifier, session: .hlsAsset, records: candidates),
           let uuid = UUID(uuidString: id) {
            return uuid
        }
        guard let desc = task.taskDescription, let id = UUID(uuidString: desc),
              let record = store.record(id: id),
              HLSBackgroundRecoveryPolicy.accepts(recoveryCandidate(for: record), for: .hlsAsset),
              (record.taskIdentifier == nil || record.taskIdentifier == task.taskIdentifier) else { return nil }
        return id
    }
    #endif

    /// Record id for a finished task, recovering across an app relaunch. The in-memory `recordForTask`
    /// is empty in the relaunched process, so fall back to matching the filename we persisted on the task
    /// (`taskDescription`) against the stored records' `localFilename`. Without this, a download that
    /// completed while the app was suspended saved its file but its row stayed stuck on "Downloading".
    private func recoverRecordID(for task: URLSessionTask, on session: URLSession, filename: String?) -> UUID? {
        if let id = recordForTask[Self.taskKey(session, task.taskIdentifier)], taskForRecord[id] === task { return id }
        // Foreground tasks cannot survive relaunch. A filename fallback here would revive a cancelled
        // native/torrent task and let its late callback corrupt a resumed task with the same record id.
        guard session.configuration.identifier == Self.backgroundSessionIdentifier else { return nil }
        guard let filename else { return nil }
        // A pre-upgrade transfer may finish before reconciliation sees it. A delayed callback
        // after a storage refusal must never promote the failed row by filename.
        return store.records.first {
            $0.macDownloadLocationID == nil && $0.localFilename == filename &&
            $0.state != .completed && $0.state != .failed &&
                ($0.taskIdentifier == nil || $0.taskIdentifier == task.taskIdentifier) &&
                (taskForRecord[$0.id] == nil || taskForRecord[$0.id] === task) &&
                !NativeDownloadOwner.isPersonalFile($0.remoteURL) && !$0.isTorrent && !sourceExpired(for: $0)
        }?.id
    }

    // MARK: Foreground assertion (torrent mode only)

    private func beginForegroundAssertionIfNeeded(for record: DownloadRecord) {
        guard record.isTorrent || nativeSources[record.id] != nil else { return }
        #if canImport(UIKit)
        guard bgTask == .invalid else { return }
        bgTask = UIApplication.shared.beginBackgroundTask(withName: "vortx.download.torrent") { [weak self] in
            // Expiration: the OS is about to suspend us; we can't keep the node server alive, so end the
            // assertion. The transfer will fail-soft if the server stops; the record stays resumable.
            self?.endForegroundAssertion()
        }
        #endif
    }

    /// End the assertion once no torrent download is still active.
    private func endForegroundAssertionIfIdle() {
        let torrentActive = taskForRecord.keys.contains { id in
            store.record(id: id)?.isTorrent == true || nativeSources[id] != nil
        }
        if !torrentActive { endForegroundAssertion() }
    }

    private func endForegroundAssertion() {
        #if canImport(UIKit)
        guard bgTask != .invalid else { return }
        UIApplication.shared.endBackgroundTask(bgTask)
        bgTask = .invalid
        #endif
    }

    /// Finish one background-relaunch work item and invoke any completion handlers that became releasable.
    /// This is deliberately callable when `self` has already gone away: the barrier owns the completion
    /// handlers, and a weak-self reconciliation exit must not strand UIKit's launch transaction.
    private static func finishBackgroundEventWork(_ barrier: HLSBackgroundEventBarrier?) {
        barrier?.completeFinalization().forEach { $0() }
    }

    /// Begin one asynchronous byte-download finalizer only for this manager's named background session. The
    /// foreground torrent session is unnamed, and HLS uses its own delegate path and session barrier.
    private nonisolated func beginByteBackgroundEventWork(for session: URLSession) -> HLSBackgroundEventBarrier? {
        guard session.configuration.identifier == Self.backgroundSessionIdentifier else { return nil }
        let barrier = backgroundEventBarriers.beginWork(for: Self.backgroundSessionIdentifier)
        return barrier
    }

    // MARK: Helpers

    /// A reasonable media extension from the URL path, defaulting to mp4 (the loopback torrent URL and
    /// many debrid links carry no extension). Only used to name the local file.
    private func fileExtension(for url: URL) -> String {
        let ext = url.pathExtension.lowercased()
        let known: Set<String> = ["mp4", "mkv", "avi", "mov", "m4v", "webm", "ts", "flv", "wmv"]
        return known.contains(ext) ? ext : "mp4"
    }

    /// Mirror one `[downloads]` breadcrumb into BOTH log sinks: `NSLog` (the unified log, pulled off-device
    /// via devicectl/Console) AND `DiagnosticsLog` (the app's EXPORTABLE diagnostic trail, `vortx-diag.log`,
    /// the file users actually attach to a report). The download subsystem historically logged only via
    /// `NSLog`, so every -3000 branch and the full failure detail were INVISIBLE in exported logs, which is
    /// why #132 could not be diagnosed from user reports (their trail carried [poster]/[engine]/[server] but
    /// nothing from downloads). Route every downloads event through here. `nonisolated` + thread-safe on both
    /// sinks, so it is callable from the @MainActor body and the off-main delegate Tasks alike.
    private nonisolated func logDownload(_ message: String) {
        NSLog("[downloads] %@", message)
        DiagnosticsLog.log("downloads", message)
    }

    /// True when files under the default (Complete) protection class are creatable right now, i.e. the device
    /// has been unlocked since boot and is not currently locked. On platforms without UIKit (native macOS)
    /// there is no such gate, so writes are always permitted and a download never parks for unlock.
    private var isProtectedDataAvailable: Bool {
        #if canImport(UIKit)
        return UIApplication.shared.isProtectedDataAvailable
        #else
        return true
        #endif
    }

    /// Resume every download parked by a completed-while-locked -3000 save failure, once the device is
    /// unlocked again. Each still-`.paused` record goes back through `resume()` (which continues from stashed
    /// resume data if the OS provided any, else restarts from the source) and its holding message is cleared.
    /// A record the user cancelled or that changed state is skipped. No-op when nothing is parked (the common
    /// case), so an ordinary unlock / foreground pays nothing. A transfer the owner of the device may not run
    /// (its account is away, or no boundary named the owner yet) keeps its message and waits for a later retry,
    /// so its account still gets the retry once it owns the device again.
    private func retryDownloadsAwaitingUnlock() {
        guard isProtectedDataAvailable, !awaitingUnlockRetry.isEmpty else { return }
        let ids = awaitingUnlockRetry
        awaitingUnlockRetry.removeAll()
        for id in ids {
            guard let record = store.record(id: id), record.state == .paused else { continue }
            guard mayTransfer(record) else {
                awaitingUnlockRetry.insert(id)
                continue
            }
            store.update(id: id) { $0.errorText = nil }
            resume(id: id)
        }
    }

    /// Sniff a finished download's first bytes: an HLS playlist (#EXTM3U) or an HTML embed page (from an
    /// add-on that hands back a web page rather than a media file, e.g. ok.ru) is NOT a real media download.
    /// Real media starts with binary magic (mp4 ftyp box, mkv EBML, MPEG-TS 0x47), which never decodes to
    /// these text markers, so there are no false positives on genuine media. An empty file counts as non-media.
    /// `nonisolated` (pure file read) so the off-main `didFinishDownloadingTo` delegate can call it.
    nonisolated private static func looksLikeNonMedia(_ url: URL) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        let head = (try? handle.read(upToCount: 64)) ?? Data()
        if head.isEmpty { return true }
        guard let text = String(data: head, encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines).lowercased() else { return false }
        return text.hasPrefix("#extm3u") || text.hasPrefix("#ext-x-")
            || text.hasPrefix("<!doctype") || text.hasPrefix("<html") || text.hasPrefix("<?xml") || text.hasPrefix("<head")
    }

    // MARK: Auto-delete watched downloads (opt-in)

    private func autoDeleteFinishedWatchedIfEnabled() {
        #if os(macOS)
        guard NSApplication.shared.isActive else { return }
        #else
        guard UIApplication.shared.applicationState == .active else { return }
        #endif
        guard UserDefaults.standard.bool(forKey: Self.autoDeleteWatchedDefaultsKey),
              let viewer = DownloadTripViewer.current,
              let consent = DownloadTripSettings.shared.read(viewer)?.preferences.consent,
              let snapshot = viewer.snapshot() else { return }
        let now = Date()
        for record in store.records {
            guard !record.isHLSPackage, record.taskIdentifier == nil, taskForRecord[record.id] == nil,
                  snapshot.history.mayDelete(record, owner: viewer.owner, consent: consent, now: now),
                  store.tripBytes(record) != nil else { continue }
            #if os(macOS)
            guard macExternalTasks[record.id] == nil else { continue }
            #elseif os(iOS)
            guard assetTaskForRecord[record.id] == nil else { continue }
            #endif
            guard viewer.isCurrent, mayTransfer(record),
                  DownloadTripSettings.shared.read(viewer)?.preferences.consent == consent,
                  UserDefaults.standard.bool(forKey: Self.autoDeleteWatchedDefaultsKey) else { return }
            store.remove(id: record.id)
        }
    }

}

// MARK: - URLSessionDownloadDelegate

extension DownloadManager: URLSessionDownloadDelegate {
    /// Progress. Delegate callbacks arrive off the main thread; hop to the main actor for store writes.
    /// THROTTLED (#24): forward a tick at most every ~0.5s AND ~8 MB per record, and never persist the
    /// index for a bare progress tick (state transitions still persist; a crash mid-download only loses
    /// a cosmetic byte count, the transfer itself resumes from the session's own resume data).
    nonisolated func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                                didWriteData bytesWritten: Int64, totalBytesWritten: Int64,
                                totalBytesExpectedToWrite: Int64) {
        Task { @MainActor [weak self] in
            guard let self, let id = self.recordID(for: downloadTask, on: session),
                  self.taskForRecord[id] === downloadTask,
                  let row = self.store.progressRecord(id: id), row.state == .downloading else { return }
            let now = ProcessInfo.processInfo.systemUptime
            let changed = totalBytesExpectedToWrite > row.bytesTotal || totalBytesWritten < row.bytesDone
            if !changed, let last = self.lastProgressPush[id],
               totalBytesWritten - last.bytes < DownloadStorageBudget.progressWindow, now - last.at < 0.5 {
                return
            }
            if row.remoteURL == Self.peerSourceMarker, self.sourceExpired(for: row) {
                self.failNativeSource(id: id)
                self.fillAvailableSlots()
                return
            }
            var current = row
            current.bytesDone = totalBytesWritten
            current.bytesTotal = max(0, totalBytesExpectedToWrite)
            if (changed || self.lastProgressPush[id] == nil || current.bytesTotal == 0),
               self.storageShortfall(for: current) {
                downloadTask.taskDescription = nil
                downloadTask.cancel()
                self.store.update(id: id) {
                    $0.state = .failed
                    $0.bytesDone = 0
                    $0.bytesTotal = current.bytesTotal
                    $0.errorText = "Not enough storage to save this download. Free up space and try again."
                }
                self.releaseNativeSource(id: id)
                self.clearTask(id: id)
                return
            }
            self.lastProgressPush[id] = (bytes: totalBytesWritten, at: now)
            self.store.update(id: id, persistIndex: false) {
                $0.bytesDone = current.bytesDone
                $0.bytesTotal = current.bytesTotal
            }
        }
    }

    /// The embedded peer serves one exact file. A redirect is never a substitute for that selection.
    nonisolated func urlSession(_ session: URLSession, task: URLSessionTask,
                                willPerformHTTPRedirection response: HTTPURLResponse,
                                newRequest request: URLRequest,
                                completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        if let original = task.originalRequest?.url,
           NativeDownloadOwner.isLocalPeer(original.absoluteString, isTorrent: false) {
            task.cancel()
            completionHandler(nil)
            return
        }
        completionHandler(request)
    }

    /// Finished: the temp file is only valid for the duration of THIS synchronous callback (the OS
    /// deletes it on return), so move it now, on this (background) delegate-queue thread, into the
    /// Downloads dir. Media files are gigabytes, so a `FileManager.moveItem` (an inode relink within the
    /// same container) is the only safe option; never read the bytes into memory. The destination was
    /// captured at task-creation time into a lock-guarded map, so it's resolvable here without hopping to
    /// the main actor (which `assumeIsolated` would crash on, since this runs off-main).
    nonisolated func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                                didFinishDownloadingTo location: URL) {
        // A pre-upgrade playback URL never grants an offline copy. Leave
        // the temporary file to URLSession and do not touch the destination.
        if let original = downloadTask.originalRequest?.url,
           NativeDownloadOwner.isPersonalFile(original.absoluteString) { return }
        let barrier = beginByteBackgroundEventWork(for: session)
        let mapped = destinations.url(for: Self.taskKey(session, downloadTask.taskIdentifier))
        // After relaunch even the original request can be missing. A filename
        // alone must not replace a completed file or a newer transfer. Keep
        // the bytes separate until the main actor verifies the current row.
        let recovering = mapped == nil && session.configuration.identifier == Self.backgroundSessionIdentifier
            && downloadTask.taskDescription != nil
        let dest = mapped ?? (recovering ? DownloadStore.fileURL(forFilename: ".recovered-\(UUID().uuidString).partial") : nil)
        // The source size BEFORE any move (the temp is gone after a successful move). 0 bytes here means the
        // SOURCE returned nothing - usually a torrent with no running server / no debrid, or a dead link - not
        // a save bug. Captured so a "cannot create file" is actually diagnosable.
        let srcBytes = ((try? FileManager.default.attributesOfItem(atPath: location.path))?[.size] as? Int) ?? -1
        var moveError: Error?
        if let dest {
            try? FileManager.default.removeItem(at: dest)
            // Ensure the CANONICAL current-container Downloads dir exists before the move/copy - creating the
            // real root (+ backup-exclude) rather than a possibly-stale dest-derived parent - and surface a
            // create failure instead of swallowing it into an opaque -3000. Helper contributed by a VortX
            // subreddit user (H20-FIX).
            do { try DownloadStore.ensureDownloadsDirectoryExists() }
            catch { moveError = error }
            if moveError == nil {
                do { try FileManager.default.moveItem(at: location, to: dest) }
                catch {
                    // A cross-volume move can fail with EXDEV; fall back to a copy.
                    do { try FileManager.default.copyItem(at: location, to: dest) } catch { moveError = error }
                }
            }
        }
        var failed = (dest == nil) || (moveError != nil)
        let nativeSave = dest?.lastPathComponent.hasPrefix(".native-") == true
        var failureText: String? = failed
            ? (moveError.map { "\(String(localized: "Save failed:")) \(nativeSave ? Self.nativeDownloadFailureDetail($0) : Self.downloadFailureDetail($0)) [src \(srcBytes)B]" }
               ?? String(localized: "Could not save the download: no destination for the file"))
            : nil
        // Content sniff: an add-on that hands back an HLS playlist or a web embed page (e.g. ok.ru) yields a
        // few-KB non-media "download". Reject it with an honest message instead of "completing" with garbage,
        // and delete the bogus file so it never shows up as a playable offline title.
        if !failed, let dest, Self.looksLikeNonMedia(dest) {
            try? FileManager.default.removeItem(at: dest)
            failed = true
            failureText = String(localized: "This source isn't a downloadable file (it streams or resolves through a web page). Downloads work with direct and debrid file sources.")
        }
        // Capture the persisted filename so the main-actor block can recover the record after a relaunch
        // (where `recordForTask` is empty), by matching it against the stored `localFilename`.
        let taskFilename = downloadTask.taskDescription
        Task { @MainActor [weak self] in
            defer { Self.finishBackgroundEventWork(barrier) }
            let nativeStaging = dest?.lastPathComponent.hasPrefix(".native-") == true ? dest : nil
            let staging = nativeStaging ?? (recovering ? dest : nil)
            defer { if let staging { try? FileManager.default.removeItem(at: staging) } }
            guard let self else { return }
            guard let id = self.recoverRecordID(for: downloadTask, on: session, filename: taskFilename) else {
                // The system finished a transfer whose record is gone: removed, or ended by an account
                // boundary, while it ran outside this process. Nothing keeps its file.
                if let dest, nativeStaging == nil { self.discardUnrecordedFile(dest) }
                return
            }
            if let record = self.store.record(id: id) {
                switch DownloadAccountBoundary.finish(self.boundaryItem(record), under: self.boundaryOwner) {
                case .complete:
                    break
                case .retire:
                    // Found again by its file name, but the owner of the device may not keep it: another
                    // account queued it, or nobody can say who did. It ends here, file included.
                    self.cancel(id: id)
                    if let dest, nativeStaging == nil { self.discardUnrecordedFile(dest) }
                    return
                case .hold:
                    // Its account is away: no bytes are kept on the device, and the record stays held for that
                    // account, which starts it again when it signs in.
                    if let dest, nativeStaging == nil { try? FileManager.default.removeItem(at: dest) }
                    self.store.update(id: id) { $0.state = .paused; $0.heldForOwner = true }
                    self.releaseNativeSource(id: id)
                    self.clearTask(id: id)
                    return
                case .pause:
                    // The launch could not read who owns the device, and nobody named this transfer: no bytes
                    // are kept, and it waits, paused with its address, for the boundary that names the owner.
                    if let dest, nativeStaging == nil { try? FileManager.default.removeItem(at: dest) }
                    self.store.update(id: id) { $0.state = .paused }
                    self.releaseNativeSource(id: id)
                    self.clearTask(id: id)
                    return
                }
            }
            if let record = self.store.record(id: id), self.sourceExpired(for: record) {
                self.failNativeSource(id: id)
                self.fillAvailableSlots()
                return
            }
            var finalFailed = failed
            var finalFailureText = failureText
            if !finalFailed, let source = self.nativeSources[id], source.lease == nil,
               !source.acceptsPeerFile(downloadTask.response, bytes: srcBytes) {
                finalFailed = true
                finalFailureText = String(localized: "The local server did not return the complete file. Choose a source again.")
            }
            if let staging, !finalFailed, let record = self.store.record(id: id) {
                let canonical = self.store.fileURL(for: record)
                do {
                    try? FileManager.default.removeItem(at: canonical)
                    try FileManager.default.moveItem(at: staging, to: canonical)
                } catch {
                    finalFailed = true
                    finalFailureText = "\(String(localized: "Save failed:")) \(Self.nativeDownloadFailureDetail(error))"
                }
            }
            var installedBytes: Int64?
            if !finalFailed {
                do {
                    try self.store.commitTransfer(id: id) {
                        $0.state = .completed
                        // The installed file is authoritative, even if its last progress tick was
                        // coalesced or a background completion arrived before reconnection.
                        if srcBytes > 0 {
                            $0.bytesDone = Int64(srcBytes)
                            $0.bytesTotal = Int64(srcBytes)
                        } else {
                            $0.bytesDone = max($0.bytesDone, $0.bytesTotal)
                        }
                        $0.errorText = nil
                        $0.taskIdentifier = nil
                    }
                } catch {
                    // A failed index write must not make an installed file eligible for a zero-byte mirror retry.
                    if srcBytes > 0 { installedBytes = Int64(srcBytes) }
                    finalFailed = true
                    finalFailureText = String(localized: "Could not save the download index. Free up space and try again.")
                }
            }
            if finalFailed {
                self.store.update(id: id) {
                    if let installedBytes { $0.bytesDone = installedBytes; $0.bytesTotal = installedBytes }
                    $0.state = .failed
                    $0.errorText = finalFailureText ?? String(localized: "Could not save downloaded file")
                }
            }
            self.logDownload(finalFailed
                ? "save FAILED id=\(id.uuidString) \(finalFailureText ?? "no destination")"
                : "save OK id=\(id.uuidString) bytes=\(srcBytes)")
            self.unlockedSaveFailures[id] = nil   // terminal outcome: drop the -3000 retry tally
            self.releaseNativeSource(id: id)
            self.clearTask(id: id)
        }
    }

    /// Error path: a recoverable failure carries resume data; keep it so resume() continues. A user
    /// pause produces a `.cancelled` error which we deliberately ignore (pause already set the state).
    nonisolated func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        #if os(iOS)
        // HLS asset downloads finalize here for BOTH success and failure (their success has no move step);
        // route them out of the byte-download path, which returns early on a nil error.
        if let assetTask = task as? AVAssetDownloadTask {
            handleAssetTaskCompletion(assetTask, error: error)
            return
        }
        #endif
        guard let error else { return }
        let barrier = beginByteBackgroundEventWork(for: session)
        let resume = (error as NSError).userInfo[NSURLSessionDownloadTaskResumeData] as? Data
        let taskFilename = task.taskDescription
        Task { @MainActor [weak self] in
            defer { Self.finishBackgroundEventWork(barrier) }
            guard let self, let id = self.recoverRecordID(for: task, on: session, filename: taskFilename) else { return }
            // A deliberate pause cancels the task; pause() already recorded `.paused` + resume data.
            if (error as NSError).code == NSURLErrorCancelled, self.nativeSources[id] == nil { return }
            if let resume { self.resumeData[id] = resume }
            let ns = error as NSError
            let nativeFailure = self.nativeSources[id] != nil
            let detail = nativeFailure ? Self.nativeDownloadFailureDetail(error) : Self.downloadFailureDetail(error)
            // NSURLErrorCannotCreateFile (-3000) on a byte download: the finished file could not be created.
            // With ample free space this is NOT out-of-space. It is handled under a BOUNDED recovery policy
            // (DownloadFailureClassifier), so #132's "100% then couldn't save" recovers instead of dead-ending,
            // WITHOUT the old unbounded loop that re-downloaded gigabytes forever on a genuinely terminal -3000:
            //  * LOCKED device -> nsurlsessiond could not create the completed file under its data-protection
            //    class while locked (the error carries the source host, not a filesystem path: the daemon's own
            //    create failure, not our move). Park `.paused` + `awaitingUnlockRetry` and auto-resume on unlock.
            //    Keep any OS resume data (stashed above) so the retry continues. Does NOT increment the tally:
            //    a lock is not a defect, and the wait is unbounded and free (retryDownloadsAwaitingUnlock only
            //    fires once actually unlocked, never re-downloading while still locked).
            //  * UNLOCKED device -> usually a transient background-daemon staging hiccup. The FIRST unlocked
            //    failure self-heals by restarting once from scratch; the next few park for the next unlock /
            //    foreground. But the unlocked attempts are CAPPED at maxUnlockedSaveFailures: past that a
            //    terminal -3000 hard-fails with the full diagnostic (below) rather than looping. Genuine
            //    out-of-space (ENOSPC) hard-fails immediately.
            // The tally is deliberately NOT reset by clearTask, so the cap accrues across restart/park cycles.
            if ns.code == NSURLErrorCannotCreateFile,
               let record = self.store.record(id: id), !record.isTorrent,
               URL(string: record.remoteURL) != nil {
                let unlocked = self.isProtectedDataAvailable
                let outOfSpace = DownloadFailureClassifier.isOutOfSpace(error)
                if unlocked && !outOfSpace { self.unlockedSaveFailures[id, default: 0] += 1 }
                let attempts = self.unlockedSaveFailures[id, default: 0]
                let decision = DownloadFailureClassifier.classifyCannotCreateFile(
                    protectedDataAvailable: unlocked, outOfSpace: outOfSpace,
                    unlockedSaveFailures: attempts,
                    maxUnlockedSaveFailures: DownloadFailureClassifier.maxUnlockedSaveFailures)
                switch decision {
                case .parkForUnlock:
                    self.awaitingUnlockRetry.insert(id)
                    self.clearTask(id: id)   // does NOT reset unlockedSaveFailures, so the cap keeps accruing
                    self.store.update(id: id) {
                        $0.state = .paused
                        $0.errorText = String(localized: "Waiting to finish saving. It will retry automatically when you unlock your device or reopen the app.")
                    }
                    self.logDownload("-3000 parked for unlock/foreground retry id=\(id.uuidString) unlocked=\(unlocked) attempts=\(attempts) detail=\(detail)")
                    return
                case .selfHealRestart:
                    self.resumeData[id] = nil
                    self.clearTask(id: id, drainQueue: false)
                    self.logDownload("-3000 self-heal requeued id=\(id.uuidString) attempts=\(attempts) detail=\(detail)")
                    self.store.update(id: id) { $0.state = .queued; $0.errorText = nil }
                    self.prependToQueueOrder(id)
                    self.fillAvailableSlots()
                    return
                case .hardFail:
                    // Out of space, or the unlocked-retry cap is exhausted: stop retrying and surface the real
                    // error below (full domain/code/underlying-posix detail) instead of an endless "waiting".
                    break
                }
            }
            // DIAGNOSTIC: the owner hit NSURLErrorCannotCreateFile (-3000) with ~200 GB free and a ~1 GB file,
            // so this is NOT out of space. Log the FULL error (domain/code/userInfo) so the true cause is
            // visible on-device, and surface the real domain/code instead of a wrong "storage" message.
            if nativeFailure {
                // NSError descriptions/userInfo may embed the operation URL capability or resume data.
                self.logDownload("native task FAILED id=\(id.uuidString) detail=\(detail)")
            } else {
                self.logDownload("task FAILED id=\(id.uuidString) code=\(ns.code) domain=\(ns.domain) desc=\(ns.localizedDescription) detail=\(detail) userInfo=\(ns.userInfo)")
            }
            self.store.update(id: id) {
                $0.state = .failed
                // Localize only the human prefix; the posix/path detail after it stays as-is (diagnostic).
                $0.errorText = "\(String(localized: "Couldn't save this download:")) \(detail)"
            }
            self.unlockedSaveFailures[id] = nil   // terminal outcome: drop the -3000 retry tally
            self.releaseNativeSource(id: id)
            self.clearTask(id: id)
        }
    }

    #if os(iOS)
    /// Finalize an HLS asset download. On success (`error == nil`) the `.movpkg` location has already been
    /// stored by `assetDownloadTask:didFinishDownloadingTo:` (it fires first), so flip the record to
    /// `.completed`; on a real error mark it `.failed`. A deliberate pause/cancel arrives as `.cancelled` and
    /// is ignored (pause already set `.paused`; cancel already removed the record).
    nonisolated func handleAssetTaskCompletion(_ task: AVAssetDownloadTask, error: Error?) {
        let taskId = task.taskIdentifier
        let taskDesc = task.taskDescription
        if let ns = error as NSError?, ns.code == NSURLErrorCancelled {
            // Claim background work synchronously before finishEvents can observe this cancellation as drained.
            // Cleanup and map mutation run together on MainActor; defer releases the claim even if the manager
            // disappears while the task is queued.
            let barrier = self.backgroundEventBarriers.beginWork(for: Self.hlsSessionIdentifier)
            let cleanupLocation = self.hlsAssetLifecycle.cancel(taskIdentifier: taskId)
            Task { @MainActor [weak self] in
                defer { barrier.completeFinalization().forEach { $0() } }
                guard let self else { return }
                if let cleanupLocation {
                    self.cleanupHLSAsset(at: cleanupLocation, taskIdentifier: taskId)
                }
                let id = self.recordForAssetTask[taskId] ?? taskDesc.flatMap { UUID(uuidString: $0) }
                self.recordForAssetTask[taskId] = nil
                if let id, self.assetTaskForRecord[id]?.taskIdentifier == taskId {
                    self.assetTaskForRecord[id] = nil
                    self.lastProgressPush[id] = nil
                }
                self.fillAvailableSlots()
            }
            return
        }
        guard case let .accepted(finishedLocation) = self.hlsAssetLifecycle.beginFinalization(taskIdentifier: taskId) else {
            return
        }
        let barrier = self.backgroundEventBarriers.beginWork(for: Self.hlsSessionIdentifier)
        let failureText = error.map { "\(String(localized: "Couldn't save this download:")) \(Self.downloadFailureDetail($0))" }
        let relativePath = finishedLocation.flatMap { DownloadPackageSize.relativePath(for: $0) }
        var canonicalLocation: URL?
        Task { @MainActor [weak self] in
            defer {
                if let self {
                    self.hlsAssetLifecycle.complete(taskIdentifier: taskId, canonicalLocation: canonicalLocation)
                }
                barrier.completeFinalization().forEach { $0() }
            }
            guard let self else { return }
            guard let id = self.recordForAssetTask[taskId] ?? taskDesc.flatMap({ UUID(uuidString: $0) }),
                  let record = self.store.record(id: id),
                  HLSBackgroundRecoveryPolicy.accepts(self.recoveryCandidate(for: record), for: .hlsAsset),
                  (self.assetTaskForRecord[id]?.taskIdentifier ?? taskId) == taskId,
                  (record.taskIdentifier == nil || record.taskIdentifier == taskId) else {
                self.recordForAssetTask[taskId] = nil
                if let location = self.hlsAssetLifecycle.discard(taskIdentifier: taskId) {
                    self.cleanupHLSAsset(at: location, taskIdentifier: taskId)
                }
                return
            }
            if error == nil, let rel = relativePath {
                do {
                    try self.store.commitTransfer(id: id) {
                        $0.state = .completed
                        $0.hlsRelativePath = rel
                        $0.setHLSProgress(1)
                        $0.errorText = nil
                    }
                    canonicalLocation = finishedLocation
                } catch {
                    self.store.update(id: id) {
                        $0.state = .failed
                        $0.hlsRelativePath = nil
                        $0.errorText = String(localized: "Could not save the download index. Free up space and try again.")
                    }
                }
            } else {
                self.store.update(id: id) {
                    $0.state = .failed
                    $0.errorText = failureText ?? String(localized: "The HLS download didn't complete.")
                }
            }
            if canonicalLocation != nil, let installed = self.store.record(id: id) {
                self.store.measureInstalledPackage(installed)
            }
            if canonicalLocation == nil,
               let location = self.hlsAssetLifecycle.discard(taskIdentifier: taskId) {
                self.cleanupHLSAsset(at: location, taskIdentifier: taskId)
            }
            self.recordForAssetTask[taskId] = nil
            self.assetTaskForRecord[id] = nil
            self.lastProgressPush[id] = nil
            self.fillAvailableSlots()
        }
    }
    #endif

    /// A compact, self-diagnosing cause for a failed download. Digs PAST the top NSError into the underlying
    /// POSIX error + the offending file path, so a "cannot create file (-3000)" is legible from a screenshot
    /// alone (no Console log needed): it names the real reason (a permission/path problem, a read-only or
    /// missing container, an out-of-space volume, a background-daemon staging failure) instead of an opaque
    /// code. `-3000` is NSURLErrorCannotCreateFile: the file could not be created at its destination, which is
    /// NOT the same as out-of-space.
    nonisolated static func downloadFailureDetail(_ error: Error) -> String {
        let ns = error as NSError
        var parts = ["\(ns.domain) \(ns.code)"]
        if let path = ns.userInfo[NSFilePathErrorKey] as? String { parts.append("path=\(path)") }
        if let url = ns.userInfo[NSURLErrorFailingURLErrorKey] as? URL {
            parts.append("host=\(url.host ?? "?")")
        }
        if let under = ns.userInfo[NSUnderlyingErrorKey] as? NSError {
            parts.append("under=\(under.domain) \(under.code)")
            if under.domain == NSPOSIXErrorDomain {
                parts.append("posix=\(String(cString: strerror(Int32(under.code))))")
            }
            if let upath = under.userInfo[NSFilePathErrorKey] as? String { parts.append("upath=\(upath)") }
        }
        return parts.joined(separator: " | ")
    }

    /// Native operation URLs are transient capabilities. Keep their error metadata out of the index
    /// and both diagnostic sinks, including descriptions, paths, resume data, and nested error URLs.
    nonisolated static func nativeDownloadFailureDetail(_ error: Error) -> String {
        let ns = error as NSError
        let knownDomains = [NSURLErrorDomain, NSCocoaErrorDomain, NSPOSIXErrorDomain]
        let domain = knownDomains.contains(ns.domain) ? ns.domain : "download"
        var detail = "\(domain) \(ns.code)"
        if let underlying = ns.userInfo[NSUnderlyingErrorKey] as? NSError,
           underlying.domain == NSPOSIXErrorDomain {
            detail += " | posix \(underlying.code)"
        }
        return detail
    }

    /// iOS has finished delivering every queued event for this background session (after relaunching the
    /// app to do so). Call the stored UIKit completion handler now so the system stops waiting on us and
    /// keeps future background transfers eligible. Required for background downloads that finish while the
    /// app is suspended; without it iOS progressively throttles the session.
    nonisolated func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        guard let identifier = session.configuration.identifier else { return }
        let barrier = backgroundEventBarriers.barrier(for: identifier)
        Task { @MainActor in
            let handlers = barrier.finishEvents()
            handlers.forEach { $0() }
        }
    }
}

#if os(iOS)
// MARK: - AVAssetDownloadDelegate (offline HLS)

extension DownloadManager: AVAssetDownloadDelegate {
    /// AVFoundation measures media time. Keep it independent of the installed file size.
    nonisolated func urlSession(_ session: URLSession, assetDownloadTask: AVAssetDownloadTask,
                                didLoad timeRange: CMTimeRange, totalTimeRangesLoaded loadedTimeRanges: [NSValue],
                                timeRangeExpectedToLoad: CMTimeRange) {
        var loaded = 0.0
        for value in loadedTimeRanges { loaded += value.timeRangeValue.duration.seconds }
        let total = timeRangeExpectedToLoad.duration.seconds
        let fraction = total > 0 && total.isFinite ? loaded / total : 0
        let taskId = assetDownloadTask.taskIdentifier
        Task { @MainActor [weak self] in
            guard let self, let id = self.recordForAssetTask[taskId],
                  self.assetTaskForRecord[id]?.taskIdentifier == taskId else { return }
            let now = ProcessInfo.processInfo.systemUptime
            if let last = self.lastProgressPush[id], now - last.at < 0.5 { return }
            self.lastProgressPush[id] = (bytes: 0, at: now)
            self.store.update(id: id, persistIndex: false) { $0.setHLSProgress(fraction) }
        }
    }

    /// The finished `.movpkg` location is system-managed, so we do NOT move it. Capture it for the completion
    /// callback, which persists its path RELATIVE to the home dir (the container UUID can change between launches)
    /// and flips the record to `.completed`. Fires BEFORE `didCompleteWithError`.
    nonisolated func urlSession(_ session: URLSession, assetDownloadTask: AVAssetDownloadTask,
                                didFinishDownloadingTo location: URL) {
        let taskId = assetDownloadTask.taskIdentifier
        // Record the finished location SYNCHRONOUSLY on the delegate queue so handleAssetTaskCompletion (which
        // runs next on the same serial queue) sees it without depending on a separately-hopped main-actor task.
        // A stale duplicate or a cancellation may return a cleanup attempt for this system path; the ledger
        // commits it only after the filesystem deletion succeeds.
        if let cleanup = self.hlsAssetLifecycle.recordFinishedLocation(taskIdentifier: taskId, location: location) {
            let barrier = self.backgroundEventBarriers.beginWork(for: Self.hlsSessionIdentifier)
            Task { @MainActor [weak self] in
                defer { barrier.completeFinalization().forEach { $0() } }
                self?.cleanupHLSAsset(at: cleanup, taskIdentifier: taskId)
            }
        }
    }
}
#endif

enum HLSBackgroundRecoveryPolicy {
    enum SessionKind: Equatable {
        case byteBackground
        case hlsAsset
    }

    struct Candidate: Equatable {
        let id: String
        let taskIdentifier: Int?
        let isHLS: Bool
        let isTorrent: Bool
        var playbackOnly = false
        let downloading: Bool
    }

    static func accepts(_ candidate: Candidate, for session: SessionKind) -> Bool {
        guard candidate.downloading, !candidate.isTorrent else { return false }
        guard !candidate.playbackOnly else { return false }
        switch session {
        case .byteBackground: return !candidate.isHLS
        case .hlsAsset: return candidate.isHLS
        }
    }

    static func matchingID(
        taskIdentifier: Int,
        session: SessionKind,
        records: [Candidate]
    ) -> String? {
        records.first {
            $0.taskIdentifier == taskIdentifier && accepts($0, for: session)
        }?.id
    }

    static func sessionsToMaterialize(
        for identifier: String?,
        backgroundIdentifier: String,
        hlsIdentifier: String,
        hasInFlightRecords: Bool
    ) -> [SessionKind] {
        if let identifier {
            if identifier == backgroundIdentifier { return [.byteBackground] }
            if !hlsIdentifier.isEmpty, identifier == hlsIdentifier { return [.hlsAsset] }
            return []
        }
        return hasInFlightRecords ? [.byteBackground, .hlsAsset] : []
    }
}

final class HLSBackgroundEventBarrier: @unchecked Sendable {
    let generation: UInt64
    private let lock = NSLock()
    private var pendingFinalizations = 0
    private var eventsFinished = false
    private var completionAdopted = false
    private var released = false
    private var handlers: [() -> Void] = []

    init(generation: UInt64 = 0) {
        self.generation = generation
    }

    var isReleased: Bool {
        lock.lock(); defer { lock.unlock() }
        return released
    }

    private var hasUnadoptedFinishedEventsLocked: Bool {
        eventsFinished && !completionAdopted && pendingFinalizations == 0
    }

    var hasUnadoptedFinishedEvents: Bool {
        lock.lock(); defer { lock.unlock() }
        return hasUnadoptedFinishedEventsLocked
    }

    func canAdoptCurrentGeneration() -> Bool {
        lock.lock(); defer { lock.unlock() }
        return !released && !hasUnadoptedFinishedEventsLocked
    }

    /// Returns true when the caller must invoke the handler immediately because this barrier already released.
    @discardableResult
    func addCompletion(_ handler: @escaping () -> Void) -> Bool {
        lock.lock(); defer { lock.unlock() }
        if released { return true }
        completionAdopted = true
        handlers.append(handler)
        return false
    }

    /// Atomically claim one outstanding delegate finalizer. Separate adoption/reconnection work uses
    /// beginFinalization directly.
    @discardableResult
    func beginWork() -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard !released, !hasUnadoptedFinishedEventsLocked else { return false }
        pendingFinalizations += 1
        return true
    }

    func beginFinalization() {
        lock.lock(); defer { lock.unlock() }
        pendingFinalizations += 1
    }

    func completeFinalization() -> [() -> Void] {
        lock.lock(); defer { lock.unlock() }
        if pendingFinalizations > 0 {
            pendingFinalizations -= 1
        }
        return releaseIfReadyLocked()
    }

    func finishEvents() -> [() -> Void] {
        lock.lock(); defer { lock.unlock() }
        eventsFinished = true
        return releaseIfReadyLocked()
    }

    private func releaseIfReadyLocked() -> [() -> Void] {
        guard completionAdopted, eventsFinished, pendingFinalizations == 0, !released else { return [] }
        released = true
        let pending = handlers
        handlers.removeAll()
        return pending
    }
}

final class HLSBackgroundEventBarrierRegistry: @unchecked Sendable {
    private let lock = NSLock()
    private var barriers: [String: HLSBackgroundEventBarrier] = [:]
    private var nextGeneration: UInt64 = 0

    func barrier(for identifier: String) -> HLSBackgroundEventBarrier {
        lock.lock(); defer { lock.unlock() }
        if let current = barriers[identifier], !current.isReleased { return current }
        let new = makeBarrierLocked()
        barriers[identifier] = new
        return new
    }

    /// Start or continue the generation that owns a newly adopted UIKit completion handler. A prior generation
    /// that finished without adoption is never reused, because its `eventsFinished` bit describes an old drain.
    func beginAdoption(for identifier: String) -> HLSBackgroundEventBarrier {
        lock.lock(); defer { lock.unlock() }
        if let current = barriers[identifier], current.canAdoptCurrentGeneration() {
            return current
        }
        let new = makeBarrierLocked()
        barriers[identifier] = new
        return new
    }

    /// Atomically claim the current generation for asynchronous delegate work. A released barrier or an old
    /// finish-without-adoption state is replaced before the claim, so a queued adoption reuses this generation.
    func beginWork(for identifier: String) -> HLSBackgroundEventBarrier {
        lock.lock(); defer { lock.unlock() }
        if let current = barriers[identifier], current.beginWork() {
            return current
        }
        let new = makeBarrierLocked()
        _ = new.beginWork()
        barriers[identifier] = new
        return new
    }

    private func makeBarrierLocked() -> HLSBackgroundEventBarrier {
        nextGeneration += 1
        return HLSBackgroundEventBarrier(generation: nextGeneration)
    }
}

enum HLSAssetCleanupPolicy {
    static let maxAttempts = 3

    /// Try a cleanup a bounded number of times. A path that is already absent is success, while a persistent
    /// failure is returned to the caller for visible diagnostics. The injected closures keep this policy
    /// executable in a dependency-free hostile test without touching a real `.movpkg`.
    static func remove(using remover: () throws -> Void, isAbsent: () -> Bool) -> Error? {
        var lastError: Error?
        for _ in 0..<maxAttempts {
            do {
                try remover()
                return nil
            } catch {
                if isAbsent() { return nil }
                lastError = error
            }
        }
        return lastError
    }
}

enum HLSAssetFinalizationDecision: Equatable {
    case accepted(URL?)
    case ignored
}

final class HLSAssetLifecycleLedger: @unchecked Sendable {
    private struct Entry {
        var cancelled = false
        var finalizing = false
        var terminal = false
        var location: URL?
        var canonicalPath: String?
        var cleanedPaths: Set<String> = []
        var cleanupInFlight: Set<String> = []
    }

    private let lock = NSLock()
    private var entries: [Int: Entry] = [:]

    /// Returns a URL only when this callback owns one cleanup attempt for that system path. The caller must
    /// report the deletion result through `finishCleanup`; failed deletion remains retryable.
    func recordFinishedLocation(taskIdentifier: Int, location: URL) -> URL? {
        lock.lock(); defer { lock.unlock() }
        var entry = entries[taskIdentifier] ?? Entry()
        let path = location.standardizedFileURL.path
        if entry.terminal {
            let cleanup = entry.canonicalPath == path ? nil : claimCleanupLocked(location, entry: &entry)
            entries[taskIdentifier] = entry
            return cleanup
        }
        if entry.finalizing, entry.location?.standardizedFileURL.path == path {
            return nil
        }
        if entry.cancelled || entry.finalizing {
            let cleanup = claimCleanupLocked(location, entry: &entry)
            entries[taskIdentifier] = entry
            return cleanup
        }
        if let current = entry.location {
            guard current.standardizedFileURL.path != path else { return nil }
            let cleanup = claimCleanupLocked(location, entry: &entry)
            entries[taskIdentifier] = entry
            return cleanup
        }
        entry.location = location
        entries[taskIdentifier] = entry
        return nil
    }

    func beginFinalization(taskIdentifier: Int) -> HLSAssetFinalizationDecision {
        lock.lock(); defer { lock.unlock() }
        var entry = entries[taskIdentifier] ?? Entry()
        guard !entry.cancelled, !entry.finalizing, !entry.terminal else {
            entries[taskIdentifier] = entry
            return .ignored
        }
        entry.finalizing = true
        entries[taskIdentifier] = entry
        return .accepted(entry.location)
    }

    /// Marks cancellation and returns the one pending system path that must be removed, if any.
    func cancel(taskIdentifier: Int) -> URL? {
        lock.lock(); defer { lock.unlock() }
        var entry = entries[taskIdentifier] ?? Entry()
        entry.cancelled = true
        let location = entry.location
        let cleanup = location.flatMap { claimCleanupLocked($0, entry: &entry) }
        entries[taskIdentifier] = entry
        return cleanup
    }

    /// Claims a failed or stale path for cleanup. Successful canonical paths are never returned here.
    func discard(taskIdentifier: Int) -> URL? {
        lock.lock(); defer { lock.unlock() }
        var entry = entries[taskIdentifier] ?? Entry()
        let location = entry.location
        let cleanup = location.flatMap { claimCleanupLocked($0, entry: &entry) }
        entries[taskIdentifier] = entry
        return cleanup
    }

    /// Commits a cleanup claim only after the filesystem operation has completed. A failed operation clears
    /// its in-flight claim so a later duplicate/cancellation callback can retry it.
    func finishCleanup(taskIdentifier: Int, location: URL, succeeded: Bool) {
        lock.lock(); defer { lock.unlock() }
        var entry = entries[taskIdentifier] ?? Entry()
        let path = location.standardizedFileURL.path
        entry.cleanupInFlight.remove(path)
        if succeeded {
            entry.cleanedPaths.insert(path)
            if entry.location?.standardizedFileURL.path == path { entry.location = nil }
        }
        entries[taskIdentifier] = entry
    }

    func complete(taskIdentifier: Int, canonicalLocation: URL?) {
        lock.lock(); defer { lock.unlock() }
        var entry = entries[taskIdentifier] ?? Entry()
        entry.terminal = true
        entry.finalizing = false
        if let canonicalLocation {
            entry.location = nil
            entry.canonicalPath = entry.cancelled ? nil : canonicalLocation.standardizedFileURL.path
        } else {
            // Keep a failed cleanup location so a later duplicate callback can retry it. Successful cleanup
            // has already cleared `location` in `finishCleanup`.
            entry.canonicalPath = nil
        }
        entries[taskIdentifier] = entry
    }

    func isCancelled(taskIdentifier: Int) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return entries[taskIdentifier]?.cancelled ?? false
    }

    private func claimCleanupLocked(_ location: URL, entry: inout Entry) -> URL? {
        let path = location.standardizedFileURL.path
        guard !entry.cleanedPaths.contains(path), entry.cleanupInFlight.insert(path).inserted else { return nil }
        return location
    }
}

// END HLS background policy state

/// A tiny lock-guarded `taskIdentifier -> destination URL` map. It exists OUTSIDE the `@MainActor`
/// isolation of `DownloadManager` so the `didFinishDownloadingTo` delegate callback (which runs on the
/// URLSession background delegate queue and must move the temp file synchronously, before the OS deletes
/// it) can resolve the destination without hopping to the main actor. `@unchecked Sendable` is sound here
/// because every access goes through the lock.
final class DownloadDestinationMap: @unchecked Sendable {
    private var map: [String: URL] = [:]   // session-namespaced key (see DownloadManager.taskKey) so two sessions' equal taskIdentifiers never collide
    private let lock = NSLock()

    func set(_ url: URL, for key: String) {
        lock.lock(); defer { lock.unlock() }
        map[key] = url
    }

    func url(for key: String) -> URL? {
        lock.lock(); defer { lock.unlock() }
        return map[key]
    }

    func remove(_ key: String) {
        lock.lock(); defer { lock.unlock() }
        map[key] = nil
    }
}
