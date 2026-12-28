import AVFoundation
import SwiftUI

// The host supplies a fixed, revocable viewer and an explicit scratch directory. No
// credentials, live library, document providers, Application Support or real history.
@MainActor final class CoreBridge: ObservableObject {
    static let shared = CoreBridge()
    struct Library { var catalog: [CoreCWItem] }
    @Published var library: Library?
    @Published var metaDetails: CoreMetaDetails?
    var playerActive = false
}
@MainActor final class DownloadStore: ObservableObject {
    static let shared = DownloadStore()
    static var downloadsDirectory: URL { OfflineLibrary.shared.root.appendingPathComponent("managed") }
    @Published var records = [DownloadRecord]()
    @Published var recentlyRemoved = [DownloadRecord]()
    var permitsLibrary = true
    var diskOperation: UUID?
    func record(id: UUID) -> DownloadRecord? { records.first { $0.id == id } }
    func diskEntry(_ row: DownloadRecord) -> DownloadDisk.Entry { DownloadDisk.inspect(row, directory: Self.downloadsDirectory) }
    struct Copy { let record: DownloadRecord, url: URL }
    func playableDownload(id: UUID, expected: PlaybackMeta) -> Copy? {
        guard let row = record(id: id), row.playbackMeta == expected, diskEntry(row).state == .completed else { return nil }
        return Copy(record: row, url: Self.downloadsDirectory.appendingPathComponent(row.localFilename))
    }
}
struct ServerSavedOriginal: Equatable {
    var offlineRecord: DownloadRecord
    var id: UUID { offlineRecord.id }
    var offlineRemoved: Bool?
}
@MainActor final class OfflineLibrary: ObservableObject {
    static let shared = OfflineLibrary()
    var root: URL!
    var saved = [ServerSavedOriginal]()
    @Published var revision = UUID()
    func matchDirectory(for viewer: OfflineViewer) throws -> URL { root }
    func reviewedCopies(for viewer: OfflineViewer) -> [ServerSavedOriginal] { saved }
    func reviewedFile(_ copy: ServerSavedOriginal, viewer: OfflineViewer) -> (file: URL, intact: Bool)? {
        guard saved.contains(copy) else { return nil }
        return (root.appendingPathComponent(copy.offlineRecord.localFilename), true)
    }
    func open(_ copy: ServerSavedOriginal, viewer: OfflineViewer) -> URL? { reviewedFile(copy, viewer: viewer)?.file }
}
@MainActor struct DownloadDiskAccess {
    static var owner = DownloadDisk.Viewer(profile: UUID(), account: UUID().uuidString.lowercased())
    let viewer = Self.owner
    var current: Bool { Self.owner == viewer && !CoreBridge.shared.playerActive }
    init?() {}
}
@MainActor struct OfflineViewer {
    let owner = DownloadDiskAccess.owner
    let key = String(repeating: "a", count: 64)
    var currentlyAdmitted: Bool { owner == DownloadDiskAccess.owner }
    func includes(_ row: DownloadRecord) -> Bool { owner.admits(row) && row.diskRemoval == nil }
}
@MainActor enum SceneCareAccess {
    static var sharedDisplay = false
    static let ownerChanged = Notification.Name("viewer changed")
}
@MainActor final class WatchPartyLobby {
    static let shared = WatchPartyLobby()
    var connected = false
}

@MainActor enum RepairFixture {
    static func run(root: URL, row: DownloadRecord, bytes: Data) async throws {
        let storage = root.appendingPathComponent("app", isDirectory: true)
        OfflineLibrary.shared.root = storage
        let store = DownloadStore.shared
        let viewer = OfflineViewer()
        try FileManager.default.createDirectory(at: DownloadStore.downloadsDirectory, withIntermediateDirectories: true)
        let url = DownloadStore.downloadsDirectory.appendingPathComponent(row.localFilename)
        try bytes.write(to: url)
        var local = row
        local.ownerAccountID = viewer.owner.account
        local.originProfileID = viewer.owner.profile
        var another = local
        another.originProfileID = UUID()
        store.records = [another]
        let session = LocalVideoRepairSession(viewer: viewer)
        await session.review()
        precondition(session.rows.isEmpty)
        store.records = [local]
        let core = CoreBridge.shared
        func details(status: String = "Ready", requestType: String = "series", live: Bool = false, title: String = "Show",
                     videos: String = #"{"id":"tt4444444:2:4","season":2,"episode":4},{"id":"tt4444444:2:5","season":2,"episode":5}"#) throws -> CoreMetaDetails {
            let item = #"{"id":"tt4444444","type":"series","name":"\#(title)","videos":[\#(videos)]}"#
            let json = #"""
            {"selected":{"metaPath":{"resource":"meta","type":"series","id":"tt4444444"},
             "liveProvider":\#(live ? #""station""# : "null")},"metaItems":[
             {"request":{"base":"fixture","path":{"resource":"meta","type":"\#(requestType)","id":"tt4444444"}},
             "content":{"type":"\#(status)","content":\#(item)},
             "retainedWhileLoading":{"type":"Ready","content":\#(item)}}]}
            """#
            return try JSONDecoder().decode(CoreMetaDetails.self, from: Data(json.utf8))
        }
        for stale in try [details(status: "Loading"), details(requestType: "movie"), details(live: true)] {
            core.metaDetails = stale
            await session.review()
            guard session.choices.allSatisfy({ $0.episode == nil }) else {
                print("FAIL stale or mismatched metadata reached manual match")
                exit(1)
            }
        }
        let duplicate = #"{"id":"tt4444444:2:4","season":2,"episode":4},{"id":"other","season":2,"episode":4}"#
        core.metaDetails = try details(videos: duplicate)
        await session.review()
        guard !session.choices.contains(where: { $0.episode == 4 }) else {
            print("FAIL two different videos in the same episode slot reached manual match")
            exit(1)
        }
        print("PASS actual metadata decoder rejects retained, wrong type, live and duplicate episode evidence")
        let saved = CoreCWItem(id: "tt4444444", type: "series", name: "Show", poster: nil,
                               state: .init(timeOffset: 0, duration: 0, videoId: "tt4444444:2:4"))
        let duplicateID = UUID()
        var downloaded = DownloadRecord(id: duplicateID, contentId: saved.id, videoId: "tt4444444:2:4",
            type: saved.type, name: saved.name, poster: nil, season: 2, episode: 4, sourceName: nil,
            qualityText: nil, isTorrent: false, headers: nil, remoteURL: "",
            localFilename: duplicateID.uuidString + ".mp4", state: .completed)
        downloaded.ownerAccountID = viewer.owner.account
        downloaded.originProfileID = viewer.owner.profile
        let conflicts = [
            ("duplicate position", duplicate),
            ("wrong number", #"{"id":"tt4444444:2:4","season":2,"episode":5}"#),
            ("wrong address", #"{"id":"different","season":2,"episode":4}"#),
            ("wrong parent", #"{"id":"tt4444444:2:4","season":2,"episode":4,"seriesId":"wrong"}"#)
        ]
        var failures = 0
        for source in ["library", "download", "player"] {
            core.library = source == "library" ? .init(catalog: [saved]) : nil
            store.records = source == "download" ? [local, downloaded] : [local]
            OfflineLibrary.shared.saved = source == "player" ? [.init(offlineRecord: downloaded)] : []
            core.metaDetails = nil
            await session.review()
            precondition(session.choices.contains { $0.episode == 4 })
            core.metaDetails = try details(videos: #"{"id":"tt4444444:2:6","season":2,"episode":6}"#)
            await session.review()
            precondition(session.choices.contains { $0.episode == 4 } && session.choices.contains { $0.episode == 6 })
            core.metaDetails = try details(title: "Other", videos: #"{"id":"tt4444444:2:6","season":2,"episode":6}"#)
            await session.review()
            if session.choices.contains(where: { $0.episode == 4 }) {
                print("FAIL stale", source, "survived contradictory parent title")
                failures += 1
            }
            for (name, conflict) in conflicts {
                core.metaDetails = try details(videos: conflict)
                precondition(core.metaDetails?.advisoryMetadata != nil)
                await session.review()
                if session.choices.contains(where: { $0.season == 2 && $0.episode == 4 }) {
                    print("FAIL stale", source, "overrode", name)
                    failures += 1
                }
            }
        }
        let film = CoreCWItem(id: local.contentId, type: "movie", name: local.name, poster: nil,
                              state: .init(timeOffset: 0, duration: 0, videoId: nil))
        for source in ["library", "download", "player"] {
            core.library = source == "library" ? .init(catalog: [film]) : nil
            store.records = source == "download" ? [local] : []
            OfflineLibrary.shared.saved = source == "player" ? [.init(offlineRecord: local)] : []
            core.metaDetails = nil
            await session.review()
            precondition(session.choices.count == 1)
            for fields in [#""behaviorHints":{"defaultVideoId":"other"}"#, #""videos":[{"id":"other"}]"#] {
                let document = #"""
                {"selected":{"metaPath":{"resource":"meta","type":"movie","id":"\#(film.id)"}},
                "metaItems":[{"request":{"base":"fixture","path":{"resource":"meta","type":"movie","id":"\#(film.id)"}},
                "content":{"type":"Ready","content":{"id":"\#(film.id)","type":"movie","name":"\#(film.name)",\#(fields)}}}]}
                """#
                core.metaDetails = try JSONDecoder().decode(CoreMetaDetails.self, from: Data(document.utf8))
                precondition(core.metaDetails?.advisoryMetadata != nil)
                await session.review()
                if !session.choices.isEmpty {
                    print("FAIL stale", source, "overrode conflicting movie address", fields)
                    failures += 1
                }
            }
        }
        if failures > 0 { exit(1) }
        print("PASS active details veto contradictory addresses and parentage across all three saved sources, preserving unrelated episodes")
        print("PASS conflicting default and declared movie videos cannot fall back to earlier saved candidates")
        core.library = nil
        store.records = [local]
        OfflineLibrary.shared.saved = []
        core.metaDetails = try details()
        await session.review()
        precondition(session.rows.count == 1 && session.choices.count == 3)
        let item = session.rows[0]
        let chosen = session.choices.first { $0.episode == 4 }!
        core.metaDetails = nil
        session.apply(.match(chosen), to: item)
        await session.review()
        precondition(session.rows[0].link == nil)
        core.metaDetails = try details()
        await session.review()
        session.apply(.match(chosen), to: session.rows[0])
        let again = LocalVideoRepairSession(viewer: viewer)
        await again.review()
        precondition(again.rows[0].link?.target == chosen)
        precondition(again.play(again.rows[0])?.isCurrent == true)
        WatchPartyLobby.shared.connected = true
        precondition(again.play(again.rows[0]) == nil)
        WatchPartyLobby.shared.connected = false
        let detached = root.appendingPathComponent("detached.mp4")
        try FileManager.default.moveItem(at: url, to: detached)
        await again.review()
        precondition(again.rows[0].state == .unavailable && again.play(again.rows[0]) == nil)
        try FileManager.default.moveItem(at: detached, to: url)
        again.reconnect(again.rows[0])
        await again.review()
        precondition(again.rows[0].state == .ready && again.notice != nil)
        print("PASS recheck of the exact remounted file restores its local link")
        try bytes.write(to: url, options: .atomic)
        precondition(again.play(again.rows[0]) == nil)
        await again.review()
        precondition(again.rows[0].state == .replaced)
        store.records = []
        await again.review()
        precondition(again.rows[0].state == .retired)
        let previous = DownloadDiskAccess.owner
        DownloadDiskAccess.owner = .init(profile: UUID(), account: previous.account)
        precondition(!again.current)
        await again.review()
        precondition(again.rows.isEmpty)
        DownloadDiskAccess.owner = previous
        precondition(!again.current)
        let original = try Data(contentsOf: url)
        precondition(original == bytes)
        print("PASS loaded episodes, viewer change, retired inventory, fresh metadata and fresh private playback")
        #if os(macOS)
        let movie = try await SyntheticMovie.syntheticMovie(in: root)
        let input = root.appendingPathComponent("fixture.mp4")
        let second = root.appendingPathComponent("another.mp4")
        try movie.write(to: second)
        let visit = LocalVideoRepairSession(viewer: viewer)
        await visit.review()
        let cancelled = Task { @MainActor in await visit.pick(input, reconnecting: nil) }
        cancelled.cancel()
        await cancelled.value
        await visit.review()
        precondition(!visit.rows.contains { $0.kind == .picked })
        let inside = storage.appendingPathComponent("fixture.mp4")
        try movie.write(to: inside)
        await visit.pick(inside, reconnecting: nil)
        await visit.review()
        precondition(!visit.rows.contains { $0.kind == .picked })
        await visit.pick(input, reconnecting: nil)
        await visit.review()
        let chosenFile = visit.rows.first { $0.kind == .picked }!
        precondition(chosenFile.state == .ready && chosenFile.link == nil)
        visit.apply(.match(chosen), to: chosenFile)
        visit.suspend()
        let returned = LocalVideoRepairSession(viewer: viewer)
        await returned.review()
        let unavailable = returned.rows.first { $0.kind == .picked }!
        precondition(unavailable.state == .unavailable && returned.play(unavailable) == nil)
        await returned.pick(second, reconnecting: unavailable)
        await returned.review()
        let stillMissing = returned.rows.first { $0.kind == .picked }!
        precondition(stillMissing.state == .unavailable && returned.rows.filter { $0.kind == .picked }.count == 1)
        let moved = root.appendingPathComponent("moved.mp4")
        try FileManager.default.moveItem(at: input, to: moved)
        await returned.pick(moved, reconnecting: stillMissing)
        await returned.review()
        let available = returned.rows.first { $0.kind == .picked }!
        precondition(available.state == .ready && available.link?.target == chosen)
        let playing = returned.play(available)!
        precondition(playing.url == moved && playing.isCurrent && playing.headers == nil)
        store.permitsLibrary = false
        precondition(!playing.isCurrent)
        store.permitsLibrary = true
        precondition(!playing.isCurrent)
        returned.apply(.undo, to: available)
        await returned.review()
        precondition(!returned.rows.contains { $0.kind == .picked && $0.link != nil })
        returned.cancelPick()
        await returned.review()
        precondition(!returned.rows.contains { $0.kind == .picked })
        let final = try Data(contentsOf: moved)
        precondition(final == movie)
        print("PASS picker cancellation, app storage refusal, relaunch, wrong edition, moved original, undo and playback retirement")
        #endif
    }
}

// Narrow stand-ins for platform presentation. Compile the entire SwiftUI review in the fixture.
@MainActor final class RecommendationFeedback: ObservableObject {
    static let shared = RecommendationFeedback()
    @Published var revision = UUID()
}
struct ChipButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View { configuration.label }
}
enum Theme {
    enum Typography { static let body = Font.body, label = Font.caption, cardTitle = Font.headline }
    enum Palette { static let textPrimary = Color.primary, textSecondary = Color.secondary, canvas = Color.black }
    enum Space { static let lg: CGFloat = 32, md: CGFloat = 20, sm: CGFloat = 12, screenInset: CGFloat = 20 }
}
struct PlayerScreen: View {
    let url: URL, title: String, privatePlayback: PrivatePlaybackSession
    let startedFromExplicitPick: Bool
    let onClose: () -> Void
    var body: some View { EmptyView() }
}
extension View {
    func macBackAffordance() -> some View { self }
    func vortxSettingsCard() -> some View { self }
    func episodePlayerCover<Item: Identifiable, Player: View>(
        item: Binding<Item?>, @ViewBuilder player: @escaping (Item) -> Player
    ) -> some View { self }
}
#if os(tvOS)
@MainActor final class PlayerPresenter: ObservableObject {
    var request: PlaybackRequest?
}
struct PlaybackRequest: Identifiable {
    let id = UUID()
    let url: URL, title: String, wasExplicitPick: Bool, startFromZero: Bool
    let privatePlayback: PrivatePlaybackSession
}
#elseif os(iOS)
@MainActor final class GoogleCastManager {
    static let shared = GoogleCastManager()
    struct State { var owned = false, connecting = false, suspended = false }
    var state = State()
}
#endif
