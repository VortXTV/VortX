import Foundation

// Compile alongside the complete model. No app storage or live service is consulted.
extension WatchStatsModel {
    static func fixtureRun() async {
        let admission = RecommendationFeedback.shared, core = CoreBridge.shared
        let owner = admission.viewer!
        admission.viewer = nil
        precondition(WatchStatsModel.Visit.current == nil && core.reads == 0)
        admission.viewer = owner
        let visit = WatchStatsModel.Visit.current!
        let index = await WatchStatsModel.load(for: visit)
        precondition(index?.current?.rows.count == 1 && core.reads == 1)
        admission.viewer = .init()
        precondition(index?.current == nil)
        let stale = await WatchStatsModel.load(for: visit)
        precondition(stale == nil && core.reads == 1)
        LegacyWatchOwnership.invalidateSession()
        admission.viewer = owner
        precondition(index?.current == nil && !visit.isCurrent)
        LegacyWatchOwnership.beginProfileMutation(retire: false)
        precondition(WatchStatsModel.Visit.current == nil)
        LegacyWatchOwnership.endProfileMutation()
        let active = WatchStatsModel.Visit.current!
        let current = await WatchStatsModel.load(for: active)
        core.changeOnRead = true
        let rejected = await WatchStatsModel.load(for: active)
        precondition(rejected == nil && current?.current == nil)
        core.changeOnRead = false
        core.erase = true
        let erased = await WatchStatsModel.load(for: active)
        precondition(erased?.current?.rows.isEmpty == true)
        let reads = core.reads
        let task = Task { @MainActor in
            withUnsafeCurrentTask { $0?.cancel() }
            return await WatchStatsModel.load(for: active)
        }
        let cancelled = await task.value
        precondition(cancelled == nil && core.reads == reads)
        core.erase = false
        let session = WatchStatsSession(visit: active)
        await session.load()
        precondition(session.current?.rows.count == 1)
        let first = session.revision
        core.homeHistoryPublished.send(UUID())
        precondition(session.current?.rows.count == 1 && session.revision == first)
        core.homeHistoryPublished.send(owner.target)
        precondition(session.current == nil && session.revision != first)
        // Retire after the old snapshot was captured but before its worker returns.
        core.onRead = {
            core.onRead = nil
            core.erase = true
            core.homeHistoryPublished.send(owner.target)
        }
        await session.load()
        precondition(session.current == nil && !session.failed)
        await session.load()
        precondition(session.current?.rows.isEmpty == true)
        // A new profile and a return must both reject a retained old report.
        admission.viewer = .init()
        precondition(session.current == nil)
        LegacyWatchOwnership.invalidateSession()
        admission.viewer = owner
        precondition(session.current == nil)
    }
}
