import Combine
import Foundation

/// One read-only visit to Watch Stats. Bind the destination to the viewer
/// who opened it, including local profiles. A return to the same profile or a
/// replacement of its underlying source must never revive a previous result.
@MainActor struct WatchStatsModel {
    struct Visit: Equatable {
        let viewer: RecommendationFeedback.Viewer
        private let epoch: UUID

        @MainActor static var current: Self? {
            // This viewer is installed only after the acknowledged account,
            // parental limits and profile selection have all been checked.
            guard let epoch = LegacyWatchOwnership.captureApplicationEpoch(),
                  let viewer = RecommendationFeedback.shared.viewer,
                  LegacyWatchOwnership.applicationEpochIsCurrent(epoch) else { return nil }
            return Self(viewer: viewer, epoch: epoch)
        }

        @MainActor var isCurrent: Bool { self == Self.current }
    }

    private let visit: Visit
    private let reader: CoreBridge.NativePlaybackReadCapability
    private let calendar: WatchHistoryCalendar

    var current: WatchHistoryCalendar? {
        guard visit.isCurrent, reader.isCurrent() else { return nil }
        return calendar
    }

    /// Keep the history, active positions and deletion clocks at one accepted
    /// revision. Neither live service rails nor an earlier account's files qualify.
    static func load(for visit: Visit) async -> Self? {
        let core = CoreBridge.shared
        guard !Task.isCancelled, visit.isCurrent,
              let reader = core.captureNativePlaybackReadCapability(visit.viewer.target),
              let snapshot = core.historyFileSnapshot(for: reader),
              reader.isCurrent(), visit.isCurrent else { return nil }
        let now = UInt64(max(0, Date().timeIntervalSince1970))
        let calendar = await withTaskGroup(of: WatchHistoryCalendar?.self) { group in
            group.addTask(priority: .userInitiated) {
                try? WatchHistoryCalendar(playback: snapshot.playback, library: snapshot.library, now: now)
            }
            return await group.next() ?? nil
        }
        guard let calendar, !Task.isCancelled, visit.isCurrent, reader.isCurrent() else { return nil }
        return Self(visit: visit, reader: reader, calendar: calendar)
    }
}

/// A history change can be invisible to both Library and Continue Watching.
/// Retire synchronously before telling observers, even during a same-owner read.
@MainActor final class WatchStatsSession: ObservableObject {
    let visit: WatchStatsModel.Visit
    private var publication: AnyCancellable?
    private var request: UUID?
    private var result: WatchStatsModel?
    private var unavailable = false
    @Published private(set) var revision = UUID()

    init(visit: WatchStatsModel.Visit) {
        self.visit = visit
        publication = CoreBridge.shared.homeHistoryPublished.sink { [weak self] target in
            if target == visit.viewer.target { self?.retire() }
        }
    }

    var current: WatchHistoryCalendar? { result?.current }
    var failed: Bool { unavailable || (result != nil && current == nil) }

    func retire() {
        request = nil
        result = nil
        unavailable = false
        revision = UUID()
    }

    func load() async {
        guard visit.isCurrent, !Task.isCancelled else { return }
        let original = UUID()
        request = original
        let next = await WatchStatsModel.load(for: visit)
        guard request == original, visit.isCurrent, !Task.isCancelled else { return }
        request = nil
        result = next
        unavailable = next == nil
        objectWillChange.send()
    }
}
