import Foundation

/// One Sources request belongs to a single playback, including a pending episode switch.
enum TVSourcePanelPolicy {
    /// SwiftUI aligns the same fraction of a row and its viewport. Page oversized rows
    /// with some overlap before the next remote press moves to an adjacent source.
    struct Reading: Equatable, Sendable {
        let id: String
        let index: Int
        let height: CGFloat
        let viewport: CGFloat
        private(set) var offset: CGFloat = 0
        private var travel: CGFloat { viewport > 0 ? max(0, height - viewport) : 0 }
        var anchor: CGFloat { travel > 0 ? offset / travel : 0.5 }

        mutating func advance(_ direction: Int, for identity: String) -> Bool {
            guard id == identity, travel > 0 else { return false }
            let next = min(travel, max(0, offset + CGFloat(direction) * viewport * 0.8))
            guard next != offset else { return false }
            offset = next
            return true
        }
    }

    enum FailureAction: String {
        case sources, episodeSources, refind, retry, leave, back

        var id: String { "failure." + rawValue }

        static func primary(failedEpisode: Bool, exhausted: @autoclosure () -> Bool,
                            hasGroups: @autoclosure () -> Bool) -> Self {
            if failedEpisode { return .leave }
            if exhausted() { return .refind }
            return hasGroups() ? .sources : .retry
        }

        var options: [Self] {
            switch self {
            case .sources, .episodeSources, .refind: [self, .retry, .back]
            case .retry: [.retry, .back]
            case .leave: [.leave, .retry]
            case .back: [.back]
            }
        }
    }

    /// Only an explicit row can take over the pending episode's resolver. An unrelated
    /// episode keeps its current task, generation and deadline when a panel is dismissed.
    static func cancelSelection(_ selection: inout Task<Void, Never>?, episode: Task<Void, Never>?) -> Bool {
        guard let task = selection else { return false }
        selection = nil
        task.cancel()
        return task == episode
    }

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
