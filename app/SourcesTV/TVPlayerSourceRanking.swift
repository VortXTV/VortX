import Foundation

/// The TV player's remote and accessibility actions only consume a completed projection.
/// Eligibility stays on the player actor: checking a community URL can register a local route.
/// The detached task sees no gateway, key store, view, account or playback controller.
@MainActor
final class TVPlayerSourceRanking {
    /// Preserve the previous semantic action across a transient waiting row. A user
    /// navigating with the D-pad or VoiceOver takes precedence over deferred seeding.
    struct Focus {
        private enum Pending { case selected, row(String) }
        private var pending: Pending?

        mutating func clear() { pending = nil }
        mutating func open(preparing: Bool, preferredID: String?) {
            pending = preparing ? (preferredID.map(Pending.row) ?? .selected) : nil
        }

        mutating func refresh(previousID: String?, preparing: Bool, wasPreparing: Bool,
                              selectedID: String?) -> String? {
            if preparing {
                if !wasPreparing { pending = previousID.map(Pending.row) }
                return previousID
            }
            defer { clear() }
            switch pending {
            case .selected: return selectedID
            case let .row(id): return id
            case nil: return previousID
            }
        }
    }

    struct Request: Equatable, Sendable {
        private struct Eligibility: Equatable, Sendable {
            let source: Bool
            let quality: Bool
        }

        let target: TVSourcePanelPolicy.Target
        let revision: UInt64
        let groups: [CoreStreamSourceGroup]
        let scoring: StreamRanking.PanelScoring
        private let eligible: [[Eligibility]]
        let playableCount: Int
        let earlyQualityPair: [CoreStream]

        @MainActor
        init(target: TVSourcePanelPolicy.Target, revision: UInt64, groups: [CoreStreamSourceGroup],
             scoring: StreamRanking.PanelScoring, sourcePlayable: (CoreStream) -> Bool) {
            self.target = target
            self.revision = revision
            self.groups = groups
            self.scoring = scoring

            // Most lists advertise more than one resolution in the first few rows. Bound
            // cold label parsing here; the worker answers the long single-label case.
            var inspected = 0, first: (label: String, stream: CoreStream)?, pair: [CoreStream] = [], count = 0
            eligible = groups.map { group in
                group.streams.map { stream in
                    let source = sourcePlayable(stream)
                    if source { count += 1 }
                    let quality = (stream.playableURL != nil || (source && stream.needsMovieFile)) && !stream.isYouTubeTrailer
                    if quality && pair.isEmpty && inspected < 16 {
                        inspected += 1
                        let label = StreamRanking.qualityLabel(stream)
                        if let first {
                            if label != first.label { pair = [first.stream, stream] }
                        } else { first = (label, stream) }
                    }
                    return Eligibility(source: source, quality: quality)
                }
            }
            playableCount = count
            earlyQualityPair = pair
        }

        func admitsQuality(_ stream: CoreStream) -> Bool {
            for (i, group) in groups.enumerated() {
                for (j, candidate) in group.streams.enumerated() where eligible[i][j].quality && candidate == stream {
                    return true
                }
            }
            return false
        }

        /// Match the former stable sort and prefix exactly, keeping at most five
        /// candidates per provider. Equal scores never displace an earlier row.
        func prepare() -> Prepared? {
            let perAddon = 5, limit = 60
            var count = 0, sources: [CoreStreamSourceGroup] = []
            var winners: [String: (stream: CoreStream, rank: Int)] = [:]
            for (i, group) in groups.enumerated() {
                var best: [(stream: CoreStream, rank: Int)] = []
                for (index, stream) in group.streams.enumerated() {
                    guard !Task.isCancelled else { return nil }
                    let member = eligible[i][index]
                    let qualityRank = member.quality ? scoring.rank(stream, quality: true) : nil
                    if let rank = qualityRank {
                        let label = StreamRanking.qualityLabel(stream)
                        if winners[label].map({ $0.rank < rank }) ?? true { winners[label] = (stream, rank) }
                    }
                    if member.source && count < limit {
                        let reuse = scoring.sameAudio ? qualityRank : nil
                        let rank = reuse ?? scoring.rank(stream, quality: false)
                        let index = best.firstIndex { $0.rank < rank } ?? best.count
                        guard index < perAddon else { continue }
                        if best.count == perAddon { best.removeLast() }
                        best.insert((stream, rank), at: index)
                    }
                }
                guard !best.isEmpty else { continue }
                let picks = best.prefix(limit - count).map(\.stream)
                sources.append(.init(id: group.id, addon: group.addon, streams: picks))
                count += picks.count
            }
            let quality = winners.sorted { $0.value.rank > $1.value.rank }
                .map { (label: $0.key, stream: $0.value.stream) }
            return Prepared(sources: sources, quality: quality)
        }
    }

    struct Prepared: Sendable {
        let sources: [CoreStreamSourceGroup]
        let quality: [(label: String, stream: CoreStream)]
    }

    private var input: Request?
    private var owner: EpisodeSourceOwner?
    private var result: Prepared?
    private var ticket = UUID()
    private var work: Task<Void, Never>?

    private var qualityPair: [CoreStream] = []
    var offersQuality: Bool { qualityPair.count == 2 }
    var isPreparing: Bool { work != nil }
    var ownerExpired: Bool { owner?.isCurrent == false }

    deinit { work?.cancel() }

    func retire() {
        work?.cancel()
        work = nil
        ticket = UUID()
        input = nil
        result = nil
        owner = nil
        qualityPair = []
    }

    func prepared(for groups: [CoreStreamSourceGroup], target: TVSourcePanelPolicy.Target?,
                  revision: UInt64) -> Prepared? {
        guard let result, let input, target == input.target, revision == input.revision,
              groups == input.groups, owner?.isCurrent == true else { return nil }
        return result
    }

    func update(_ request: Request, owner capture: @autoclosure () -> EpisodeSourceOwner,
                refresh: @escaping @MainActor @Sendable (_ ready: Bool) -> Void) -> Bool {
        let sameScope = input?.target == request.target && input?.revision == request.revision && owner?.isCurrent == true
        if sameScope, input == request { return true }
        // Keep the button through successive late add-ons if two exact rows with
        // distinct resolutions still qualify. Never reuse the old order or actions.
        var pair = request.earlyQualityPair
        if sameScope, pair.isEmpty, offersQuality, qualityPair.allSatisfy(request.admitsQuality) {
            pair = qualityPair
        }
        retire()
        let current = capture()
        guard current.isCurrent else { return false }
        input = request
        owner = current
        qualityPair = pair
        let id = ticket
        work = Task.detached(priority: .userInitiated) { [weak self] in
            guard let prepared = request.prepare(), !Task.isCancelled else { return }
            await self?.finish(prepared, id: id, refresh: refresh)
        }
        return true
    }

    private func finish(_ prepared: Prepared, id: UUID, refresh: @MainActor (Bool) -> Void) {
        guard id == ticket, !Task.isCancelled else { return }
        work = nil
        guard owner?.isCurrent == true else {
            // End an open panel's pending state without requesting this viewer's choices
            // again under a different owner. Superseded tickets never notify the host.
            retire()
            refresh(false)
            return
        }
        result = prepared
        qualityPair = prepared.quality.prefix(2).map(\.stream)
        // Re-read the current target, eligibility, score preferences and membership before display.
        refresh(true)
    }
}
