import Foundation

/// Per player. Keep the common, unannotated path on the existing cached navigation snapshot.
/// Rebuild the optional projection when any row changes, even at the same count and IDs.
@MainActor final class WholeEpisodePlayback<Row: Identifiable & Equatable> where Row.ID == String {
    private var session: WholeEpisodeStore.Snapshot?
    private var source: (title: String, ordered: [Row], launch: [Row], refreshed: [Row]?)?
    private var projection: WholeEpisodeIndex?
    private var dates: [String: String] = [:]
    private var last: (index: Int, current: PlaybackMeta, route: WholeEpisodeRoute)?

    func route(after index: Int, current: PlaybackMeta, snapshot: AppleEpisodeNavigationOrder<Row>.Snapshot,
               launch: [Row], refreshed: [Row]?, released: KeyPath<Row, String?>,
               permitsLabel: (Row, String) -> Bool,
               viewer: PlaybackMutationTarget, core: CoreBridge) -> WholeEpisodeRoute {
        let ordinary = WholeEpisodeRoute(after: index, rows: snapshot.navigation)
        guard let next = ordinary.next else { return ordinary }
        let store = WholeEpisodeStore.shared
        if session?.target != viewer || session?.revision != store.revision {
            session = store.snapshot(viewer, core: core)
            source = nil
            projection = nil
            dates = [:]
            last = nil
        }
        guard let session, let choices = session.choices, choices.filler.omit || choices.recap.omit,
              choices.hasMarks, store.key(viewer, core: core) == session.key else { return ordinary }

        if source?.title != current.libraryId || source?.ordered != snapshot.ordered ||
            source?.launch != launch || source?.refreshed != refreshed {
            source = (current.libraryId, snapshot.ordered, launch, refreshed)
            last = nil
            // A refresh may revoke a launch row even when its ID and date are unchanged.
            let observations = launch + (refreshed ?? snapshot.ordered)
            let excluded = Set(observations.compactMap { permitsLabel($0, current.libraryId) ? nil : $0.id })
            let index = WholeEpisodeIndex(series: current.libraryId, rows: snapshot.navigation, choices: choices,
                                          excluded: excluded)
            projection = index
            dates = [:]
            if !index.omitted.isEmpty {
                // A supplied refresh wins. A missing date in a refresh must retain any launch restriction.
                for row in observations {
                    if let date = row[keyPath: released], !date.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        dates[row.id] = date
                    }
                }
            }
        }
        guard let projection, projection.omitted.contains(snapshot.ids[next]) else { return ordinary }
        if let last, last.index == index, last.current == current { return last.route }
        let exact = AppleManualEpisodeNavigationCandidate(id: current.videoId, season: current.season, episode: current.episode)
        let now = Date()
        var unavailable = false
        let route = projection.route(after: index, current: exact, rows: snapshot.navigation) { id in
            if ReleaseAgenda.episodeHasAired(dates[id], now: now) { return true }
            unavailable = true
            return false
        }
        // A future date can become playable with no metadata change.
        if !unavailable { last = (index, current, route) }
        return route
    }
}
