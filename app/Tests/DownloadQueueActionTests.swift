import Foundation

// Exercise the real grouping implementation with synthetic inventory and a missing local file.
struct DownloadRecord: Equatable {
    let id = UUID()
    var remoteURL = ""
    var isTorrent = false
    var heldForOwner: Bool?
    var macDownloadLocationID: UUID?
    var bytesDone: Int64 = 200
    var hlsProgress: Double?
    var hlsRelativePath: String?
    let groupingKey: String
    let name: String
    let state: DownloadState
    let poster: String? = nil
    let type = "series"
    let usesSeriesLifecycle = true
    static func episodeOrder(_ a: Self, _ b: Self) -> Bool { a.name < b.name }
}
struct DownloadGroup {
    let id, title: String
    let poster: String?
    let type: String
    let records: [DownloadRecord]
}
struct Inventory {
    let records: [DownloadRecord]
    var permitsLibrary = true
    func validatedPlaybackURL(for record: DownloadRecord) -> URL? {
        record.name == "missing" ? nil : URL(fileURLWithPath: "/" + record.name)
    }
}
struct AVURLAsset {
    let url: URL
    struct Cache { let isPlayableOffline: Bool }
    var assetCache: Cache? {
        if url.lastPathComponent == "empty.movpkg" { return nil }
        return Cache(isPlayableOffline: url.lastPathComponent == "saved.movpkg")
    }
}

// Real button admission against a simulated table, a late pause callback and an expired lease.
final class ButtonHost {
    struct Source {
        struct Lease { let isClosed: Bool }
        struct Owner {
            let isCurrent: Bool
            func ownsPeer(_ url: URL) -> Bool { isCurrent }
        }
        let url: URL
        let lease: Lease?
        let owner: Owner
    }
    static let nativeSourceMarker = "native"
    static let peerSourceMarker = "peer"
    var store: ButtonHost { self }
    var current: DownloadRecord?
    var resumeData: [UUID: Data] = [:]
    var nativeSources: [UUID: Source] = [:]
    var attempts: [UUID] = []
    var retirements: [UUID] = []
    func peerReturn(for record: DownloadRecord) -> UUID? {
        viewerMayTransfer && record.remoteURL == Self.peerSourceMarker && nativeSources[record.id] == nil ? record.id : nil
    }
    func failNativeSource(id: UUID) { retirements.append(id) }
    enum Mode { case byte, hls }
    struct AssetTask {
        enum State { case suspended, completed }
        let state: State
    }
    var viewerMayTransfer = true
    func mayTransfer(_ record: DownloadRecord) -> Bool { viewerMayTransfer }
    var mode: Mode = .byte
    var assetTaskForRecord: [UUID: AssetTask] = [:]
    func transport(for record: DownloadRecord) -> Mode { mode }
    func record(id: UUID) -> DownloadRecord? { current?.id == id ? current : nil }
    func resume(id: UUID) { attempts.append(id) }
}

struct Viewer {
    let id: UUID
    var isKids = false
}
struct ProfileStore {
    var active: Viewer?
    var activeID: UUID? { active?.id }
    var needsPicker = false
}
struct CoreBridge {
    var generation = 1
    var current = true
}
struct PlaybackMutationTarget: Hashable {
    let generation: Int
    static func capture(core: CoreBridge) -> Self { Self(generation: core.generation) }
    func stillOwnsCurrentContext(core: CoreBridge) -> Bool { core.current && generation == core.generation }
}

@main
enum DownloadQueueActionTests {
    @MainActor static func main() async throws {
        func action(_ state: DownloadState = .paused, bytes: Int64 = 200, data: Bool = false,
                    external: Bool = false, held: Bool = false) -> DownloadRetryAction? {
            DownloadRetryAction.forTransfer(state: state, bytesDone: bytes, canResume: data,
                                            external: external, held: held)
        }
        precondition(action() == .restart)
        precondition(action(.failed) == .restart)
        precondition(action(bytes: 0) == .start)
        precondition(action(.failed, bytes: 0) == .retry)
        precondition(action(data: true) == .resume)
        precondition(action(bytes: 0, data: true, external: true) == .restart)
        precondition(action(held: true) == nil)
        precondition(action(.failed, held: true) == nil)
        precondition(action(.downloading) == nil && action(.queued) == nil && action(.completed) == nil)
        precondition(DownloadRetryAction.restart.note?.contains("whole file") == true)
        precondition(DownloadRetryAction.resume.note?.contains("may") == true)
        let host = ButtonHost()
        var row = DownloadRecord(groupingKey: "series", name: "01", state: .paused)
        host.current = row
        precondition(host.retryAction(for: row) == .restart)
        host.resumeData[row.id] = Data([1])
        host.perform(.restart, for: row)
        precondition(host.attempts.isEmpty && host.retryAction(for: row) == .resume)
        host.current?.heldForOwner = true
        host.perform(.resume, for: row)
        precondition(host.attempts.isEmpty)
        host.current = row
        host.perform(.resume, for: row)
        precondition(host.attempts == [row.id])
        for url in ["http://127.0.0.1:18181/jellyfin/fixture",
                    "https://example.invalid/library/parts/1/file?X-Plex-Token=fixture",
                    "https://example.invalid/Videos/123/stream?Static=true&api_key=fixture"] {
            row.remoteURL = url
            host.current = row
            precondition(host.retryAction(for: row) == nil)
            host.perform(.resume, for: row)
            precondition(host.attempts == [row.id])
        }
        row.remoteURL = "https://example.invalid/ordinary.mp4?api_key=fixture"
        host.current = row
        precondition(host.retryAction(for: row) == .resume)
        row.remoteURL = ButtonHost.nativeSourceMarker
        host.current = row
        host.perform(.resume, for: row)
        precondition(host.attempts == [row.id] && host.retryAction(for: row) == nil)
        row.remoteURL = ButtonHost.peerSourceMarker
        host.current = row
        host.perform(.resume, for: row)
        precondition(host.retirements == [row.id] && host.attempts == [row.id])
        print("PASS no stale, held or expired-source retry and one deliberate action")
        host.viewerMayTransfer = false
        row.remoteURL = "byte"
        host.current = row
        let wrongOwner = host.retryAction(for: row) != nil
        host.perform(.resume, for: row)
        host.viewerMayTransfer = true
        if wrongOwner || host.attempts.count != 1 { print("FAIL unheld paused row allowed after sign-out") }
        host.mode = .hls
        row.remoteURL = "asset"
        host.current = row
        // Misleading byte resume data cannot resume AVFoundation's separate transfer.
        #if TEST_IOS
        guard host.retryAction(for: row) == .restart else {
            print("FAIL cold HLS is incorrectly labelled Resume")
            exit(1)
        }
        host.assetTaskForRecord[row.id] = .init(state: .suspended)
        precondition(host.retryAction(for: row) == .resume)
        host.assetTaskForRecord[row.id] = .init(state: .completed)
        host.perform(.resume, for: row)
        precondition(host.attempts.count == 1)
        precondition(host.retryAction(for: row) == nil)
        host.perform(.restart, for: row)
        row.bytesDone = 0
        host.current = row
        precondition(host.retryAction(for: row) == nil)
        host.perform(.start, for: row)
        precondition(host.attempts.count == 1)
        host.assetTaskForRecord[row.id] = nil
        precondition(host.retryAction(for: row) == .start)
        row.hlsProgress = 0.25
        host.current = row
        guard host.retryAction(for: row) == .restart else {
            print("FAIL time-only HLS progress loses the restart warning")
            exit(1)
        }
        host.assetTaskForRecord[row.id] = .init(state: .suspended)
        precondition(host.retryAction(for: row) == .resume)
        host.assetTaskForRecord[row.id] = nil
        var failed = DownloadRecord(groupingKey: "series", name: "02", state: .failed)
        precondition(host.retryAction(for: failed) == .restart)
        failed.bytesDone = 0
        failed.hlsProgress = 0.25
        precondition(host.retryAction(for: failed) == .restart)
        failed.hlsProgress = 0
        precondition(host.retryAction(for: failed) == .retry)
        print("PASS cold and suspended HLS retries retain time coverage warnings")
        #else
        guard host.retryAction(for: row) == nil else {
            print("FAIL unsupported HLS has a retry button")
            exit(1)
        }
        #endif
        precondition(!wrongOwner && host.attempts.count == 1)
        print("PASS HLS buttons require platform support and a suspended task to promise Resume")
        let inventory = Inventory(records: [
            .init(groupingKey: "series", name: "03", state: .completed),
            .init(groupingKey: "series", name: "01", state: .downloading),
            .init(groupingKey: "other", name: "missing", state: .completed),
            .init(groupingKey: "series", name: "02", state: .completed),
        ])
        var hidden = inventory
        hidden.permitsLibrary = false
        precondition(hidden.groupedDownloads().isEmpty)
        let hiddenReady = await hidden.readyDownloads()
        precondition(hiddenReady.isEmpty)
        precondition(inventory.groupedDownloads().count == 2)
        let ready = await inventory.readyDownloads()
        precondition(ready.count == 1 && ready[0].records.map(\.name) == ["02", "03"])
        let empty = await Inventory(records: []).readyDownloads()
        precondition(empty.isEmpty)
        var misplaced = DownloadRecord(groupingKey: "server", name: "Restricted", state: .completed)
        misplaced.remoteURL = "vortx-offline://server"
        let detached = Inventory(records: [misplaced])
        let detachedReady = await detached.readyDownloads()
        precondition(detached.groupedDownloads().isEmpty && detachedReady.isEmpty,
                     "only the owner-checked archive can display a server copy")
        let packages = ["empty.movpkg", "purged.movpkg", "saved.movpkg"].map { name in
            DownloadRecord(hlsRelativePath: name, groupingKey: "hls", name: name, state: .completed)
        }
        let packagesStore = Inventory(records: packages)
        let available = await packagesStore.readyDownloads()
        #if TEST_IOS
        precondition(available.first?.records == [packages[2]])
        #else
        precondition(available.isEmpty)
        #endif
        print("PASS Ready requires an offline-playable local HLS package")
        var profiles = ProfileStore(active: .init(id: UUID()))
        var core = CoreBridge()
        let viewer = ReadyDownloadsViewer.capture(profiles: profiles, core: core)
        precondition(viewer != nil)
        let active = profiles.activeID
        var retired = false
        for selected in [active, UUID(), active] {
            if viewer?.accepts(profileID: selected, kids: false, needsPicker: false) != true { retired = true }
        }
        precondition(retired)
        precondition(viewer?.accepts(profileID: active, kids: true, needsPicker: false) == false)
        precondition(viewer?.accepts(profileID: active, kids: false, needsPicker: true) == false)
        profiles.active?.isKids = true
        precondition(ReadyDownloadsViewer.capture(profiles: profiles, core: core) == nil)
        profiles.active?.isKids = false
        profiles.needsPicker = true
        precondition(ReadyDownloadsViewer.capture(profiles: profiles, core: core) == nil)
        profiles.needsPicker = false
        core.current = false
        precondition(ReadyDownloadsViewer.capture(profiles: profiles, core: core) == nil)
        core.current = true
        core.generation += 1
        precondition(viewer != ReadyDownloadsViewer.capture(profiles: profiles, core: core))
        profiles.active = nil
        precondition(ReadyDownloadsViewer.capture(profiles: profiles, core: core) == nil)
        print("PASS Ready rejects Kids, picker, missing viewer and replaced owner")
        let root = try String(contentsOfFile: "app/SourcesiOS/iOSRootView.swift", encoding: .utf8)
        let queue = try String(contentsOfFile: "app/SourcesiOS/DownloadQueueView.swift", encoding: .utf8)
        precondition(queue.contains("NavigationLink(value: iOSLibraryView.LibraryRoute.readyDownloads(viewer))"))
        precondition(root.contains("case .readyDownloads(let viewer): iOSDownloadsScreen(readyViewer: viewer)"))
        precondition(root.contains("DownloadsView(onPlay: playDownload, readyOnly: true)"))
        precondition(root.contains("if readyViewerIsCurrent {"))
        let presenter = root.components(separatedBy: "struct iOSDownloadsScreen: View {")[1]
        precondition(presenter.contains(".onReceive(profiles.$activeID)"))
        precondition(presenter.contains(".onReceive(profiles.$profiles)"))
        var failures = 0
        func require(_ condition: Bool, _ message: String) {
            if !condition { failures += 1; print("FAIL " + message) }
        }
        require(presenter.contains(".onReceive(profiles.$pickedThisLaunch.dropFirst())") &&
                presenter.contains("needsPicker: !picked)"), "manual picker publication did not retire Ready")
        precondition(presenter.contains("readyRetired = true"))
        precondition(root.components(separatedBy: "readyViewerIsCurrent, ProfileStore.shared.activeID == activeProfileID").count == 3)
        require(root.contains("let available = await store.readyDownloads()\n            guard !Task.isCancelled else { return }\n            readyGroups = available"),
                "a cancelled earlier enumeration can overwrite the next one")
        precondition(root.contains("await readyFileIsCurrent(candidate)"))
        precondition(root.contains("await readyFileIsCurrent(prepared.copy)"))
        precondition(root.contains("if readyOnly {\n                iconButton(\"play.fill\", \"Play\") { onPlay(record) }"))
        precondition(root.contains("if !readyOnly {\n                    MacDownloadFolderButton()"))
        let tv = try String(contentsOfFile: "app/SourcesTV/TVDownloadsView.swift", encoding: .utf8)
        let storeSource = try String(contentsOfFile: "app/SourcesShared/DownloadStore.swift", encoding: .utf8)
        let tvDetails = try String(contentsOfFile: "app/SourcesTV/DetailView.swift", encoding: .utf8)
        require([root, queue, tv].allSatisfy { $0.contains("manager.peerReturn(for: record)") },
                "the expired peer action is missing from a download surface")
        require(root.contains("case .peerSource(let selection): PeerDownloadDestination(selection: selection)") &&
                queue.contains("NavigationLink(value: iOSLibraryView.LibraryRoute.peerSource(selection))") &&
                tv.contains("PeerDownloadDestination(selection: selection)"), "a peer return bypasses the current navigation stack")
        let destination = storeSource.components(separatedBy: "struct PeerDownloadDestination: View {").last ?? ""
        require(destination.contains("manager.peerTitle(for: selection)") && destination.contains("selection.episodeIndex(") &&
                destination.contains("CoreEpisodeStreams(") && destination.contains("iOSEpisodeStreams(") &&
                destination.components(separatedBy: "keepsDownloadEpisode: true").count == 3 &&
                destination.components(separatedBy: "suppressPreferenceAutoPlay: true").count >= 4 &&
                tvDetails.contains("suppressPreferenceAutoPlay: suppressPreferenceAutoPlay || randomPlayIntent != nil"),
                "a fresh selection could choose an unrelated episode or auto-play")
        require(tv.contains("Label(\"Unavailable\", systemImage: \"lock.fill\")") &&
                tv.contains(".focused($retryFocus, equals: .unavailable(record.id))") &&
                tv.contains("retryFocus = .unavailable(record.id)"), "revoking a focused retry can land on Delete")
        if failures > 0 { exit(1) }
        for hostSource in [root, queue, tv] {
            precondition(hostSource.contains("manager.retryAction(for: record)?.note"))
            precondition(hostSource.contains("manager.perform(action, for: record)"))
        }
        print("PASS Apple grouped ready rows omit active and missing files without affecting the full list")
        print("PASS Apple download labels for cold, paused, failed, resumable, external and held transfers")
    }
}
