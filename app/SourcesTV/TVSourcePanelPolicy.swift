import Foundation

/// One Sources request belongs to a single playback, including a pending episode switch.
enum TVSourcePanelPolicy {
    struct Target: Equatable {
        let titleID: String
        let videoID: String
        let sourceGeneration: Int
        let episodeGeneration: Int
    }

    /// Retain the displayed row through asynchronous resolution. A manual switch claims a new
    /// source generation, but never a different episode, provider, credential or stream record.
    @MainActor
    struct Row {
        let target: Target
        let owner: EpisodeSourceOwner
        let revision: UInt64
        let origin: SourceOrigin
        let stream: CoreStream

        func admits(current: Target?, revision: UInt64, claimedGeneration: Int? = nil,
                    groups: @autoclosure () -> [CoreStreamSourceGroup]) -> Bool {
            guard let current, current.titleID == target.titleID, current.videoID == target.videoID,
                  current.episodeGeneration == target.episodeGeneration,
                  current.sourceGeneration == (claimedGeneration ?? target.sourceGeneration),
                  self.revision == revision, owner.isCurrent else { return false }
            // The shared detail slot can briefly outlive removal. Network groups use either
            // the installed manifest URL or the same base without the manifest path.
            if let base = origin.engineBase, !owner.installed.contains(where: {
                if $0.base == base { return true }
                guard var parts = URLComponents(string: $0.base),
                      parts.percentEncodedPath.hasSuffix("/manifest.json") else { return false }
                parts.percentEncodedPath.removeLast("/manifest.json".count)
                return parts.string == base
            }) { return false }
            return SourceOrigin.current(for: stream, clicked: origin, groups: groups()) == origin
        }
    }

    static func canOpen(playable: Int, hasOnlineTitle: Bool) -> Bool {
        playable > 1 || hasOnlineTitle
    }

    /// A registered provider owns its result even when it has settled with no streams.
    static func needsLookup(target: Target, requested: Target?, hasGroups: Bool,
                            registered: Int, ownedByAdvance: Bool) -> Bool {
        target != requested && !hasGroups && registered == 0 && !ownedByAdvance
    }

    static func status(playable: Int, pending: Bool) -> String? {
        if pending { return playable == 0 ? "Finding sources…" : "Finding more sources…" }
        if playable == 0 { return "No playable sources found." }
        return playable == 1 ? "One playable source" : nil
    }
}
