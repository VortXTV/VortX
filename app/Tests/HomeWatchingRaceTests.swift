import Foundation

/// Exercise the production tvOS offline and detail actions with a presenter whose replies
/// can be released in either order. Each mounted row owns its own request and destination.
@MainActor enum HomeWatchingRaceTests {
    typealias CoreCWItem = HomeWatchingTests.Card
    struct DownloadedContinueWatchingTarget {
        let id: String
        let resumeSeconds: Double = 1
        func ownsCurrentContext(core: CoreBridge) -> Bool { true }
    }
    enum LastStreamStore {
        typealias Entry = String
        static func entry(for: String, videoID: String? = nil, profileID: UUID?) -> Entry? { nil }
    }
    struct DownloadStore {
        static let shared = Self()
        func offlineContinueWatchingDownload(for target: DownloadedContinueWatchingTarget) -> DownloadedContinueWatchingTarget? {
            target
        }
    }
    @MainActor final class ConnectivityMonitor {
        static let shared = ConnectivityMonitor()
        var hasConfirmedOfflinePath = true
    }
    enum TraktAuth { static let storedSessionID: UUID? = nil }
    struct Intent {
        enum Source { case local }
        let source = Source.local
        func isCurrent(core: CoreBridge, profiles: ProfileStore) -> Bool { true }
        func unavailableReason(id: String, type: String, videoID: String?) -> String? { nil }
    }
    struct CWDetailTarget {
        let id, type: String
        let resumeSeconds: Double
        let videoID: String?
        let traktSessionID: UUID?
        let intent: Intent?
    }
    @MainActor final class Presenter {
        var request: String?
        var replies: [String: @MainActor (Bool) -> Void] = [:]
        func presentDownloaded(_ candidate: DownloadedContinueWatchingTarget, core: CoreBridge,
                               displayedResume: Double, requiresConfirmedOffline: Bool,
                               onUnavailable: @escaping @MainActor () -> Void,
                               stillCurrent: @escaping @MainActor () -> Bool) {
            precondition(requiresConfirmedOffline && stillCurrent())
            replies[candidate.id] = { [weak self] available in
                guard stillCurrent() else { return }
                if available { self?.request = candidate.id } else { onUnavailable() }
            }
        }
        func reply(_ id: String, available: Bool = true) {
            replies.removeValue(forKey: id)!(available)
        }
    }
    @propertyWrapper final class State<Value> {
        var wrappedValue: Value
        init(wrappedValue: Value) { self.wrappedValue = wrappedValue }
    }
    @MainActor struct Row {
        let core = CoreBridge.shared, profiles = ProfileStore.shared
        let presenter: Presenter
        init(_ presenter: Presenter) { self.presenter = presenter }
        let isActive = true
        let intent: Intent? = Intent()
        let traktSessionID: UUID? = nil
        @State var detailTarget: CWDetailTarget?
        @State var unavailableContinueWatching: String?
        @State var continueWatchingRequestID: UUID?
        @State var resumeHoardTask: Task<Void, Never>?
        @State var homeSurpriseRoute: String?
        // The isolated runner inserts the shipping actions here.
        func openRecentTV() {
            let route = "recent"
            // Insert the tvOS Recent handoff.
        }
        func openRecentPhone() {
            let route = "recent"
            // Insert the iOS and Mac Recent handoff.
        }
        func isCurrentLocalDownloadTarget(_ target: DownloadedContinueWatchingTarget) -> Bool { true }
        func rememberedDirectResume(_ item: CoreCWItem) -> (() -> Void)? { nil }
        func resolveResume(_ item: CoreCWItem) {
            if ConnectivityMonitor.shared.hasConfirmedOfflinePath { openDetails(item) }
            else { presenter.request = "lookup-" + item.id }
        }
        func tap(_ item: CoreCWItem) {
            resumeOfflineDownload(item, target: .init(id: item.id), profileID: profiles.activeID, remembered: nil)
        }
    }

    static func run() throws {
        let tv = try String(contentsOfFile: "app/SourcesTV/HomeView.swift", encoding: .utf8)
        let shell = tv.components(separatedBy: "private var homeShell: some View {")[1]
            .components(separatedBy: "if let status = renderedContinueWatching.selection.status")[0]
        let owner = tv.components(separatedBy: "struct CoreContinueWatchingRow: View {")[1]
            .components(separatedBy: "private func openDetails(")[0]
        let movie = CoreCWItem("movie", "a"), series = CoreCWItem("series", "b")
        for reconnect in [true, false] {
            let player = Presenter(), row = Row(player)
            row.tap(movie)
            ConnectivityMonitor.shared.hasConfirmedOfflinePath = !reconnect
            player.reply(movie.id, available: false)
            precondition(player.request == (reconnect ? "lookup-" + movie.id : nil))
            precondition(row.detailTarget?.id == (reconnect ? nil : movie.id))
            ConnectivityMonitor.shared.hasConfirmedOfflinePath = true
        }
        for tv in [true, false] {
            let player = Presenter(), row = Row(player)
            row.tap(movie)
            if tv { row.openRecentTV() } else { row.openRecentPhone() }
            player.reply(movie.id)
            precondition(player.request == nil && row.homeSurpriseRoute == "recent",
                         "Recent detail accepted a stale Continue Watching reply")
        }
        for split in [true, false] {
            for action in ["resume", "details", "fallback"] {
                let player = Presenter(), shared = Row(player)
                var slots: [String: Row] = [:]
                // Reproduce the state lifetime of ForEach outside vs inside the action-owning view.
                let perGroup = shell.contains("ForEach(HomeContinueSection.sections(")
                for group in HomeContinueSection.sections(items: [movie, series], split: split) {
                    let row = perGroup ? Row(player) : shared
                    for item in group.items { slots[item.id] = row }
                }
                let first = slots[movie.id]!, second = slots[series.id]!
                first.tap(movie)
                let earlierWork = Task { @MainActor in await Task.yield() }
                first.resumeHoardTask = earlierWork
                if action == "details" { second.openDetails(series) } else { second.tap(series) }
                precondition(earlierWork.isCancelled, "previous resume work survived a different selection")
                player.reply(movie.id, available: action != "fallback")
                precondition(player.request == nil && first.detailTarget?.id != movie.id,
                             "a stale movie reply won after a newer series action")
                if action == "details" { precondition(second.detailTarget?.id == series.id) }
                else {
                    player.reply(series.id)
                    precondition(player.request == series.id)
                }
            }
        }
        precondition(shell.contains("items: renderedContinueWatching.selection.items"))
        precondition(owner.contains("ForEach(HomeContinueSection.sections("))
        precondition(shell.contains("continueWatchingRequestID: $continueWatchingRequestID"))
        precondition(owner.contains("@Binding var continueWatchingRequestID: UUID?"))
        let ios = try String(contentsOfFile: "app/SourcesiOS/iOSRootView.swift", encoding: .utf8)
        let home = ios.components(separatedBy: "struct iOSHomeView: View {")[1]
            .components(separatedBy: "private func cwDetailTarget(")[0]
        precondition(home.components(separatedBy: "@State private var continueWatchingRequestID: UUID?").count == 2)
        precondition(home.contains("HomeContinueSection.sections(items: renderedContinueWatching.items"))
        precondition(home.contains("handleContinueWatchingTap(") && home.contains("guard stillCurrent() else { return }"))
        print("PASS split and combined resume, detail and unavailable replies respect the latest action")
    }
}

extension HomeWatchingTests.Card {
    var name: String { id }
    var state: Self { self }
    var videoId: String? { id }
    var resumeSeconds: Double { 1 }
}

extension ProfileStore {
    var activeID: UUID? { active?.id }
}
