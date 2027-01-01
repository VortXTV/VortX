import Foundation

/// What a Continue Watching press starts from the whole list, when the add-on that played the last file cannot answer.
/// The same file comes first, then the watched team, its group, any other file in the heard language, and last one
/// without a label. Another language plays only at the end, and with something remembered only from the watched release.
struct AppleCWSourceChoice: Sendable {
    struct Offer: Sendable {
        var groups: [CoreStreamSourceGroup]
        /// The list's own winner, and whether this press can open it now.
        var winner: CoreStream?
        var winnerOpens = false
        /// Every add-on answered.
        var isComplete = false
        /// A better file can still arrive before the press ends.
        var waits: Bool
        var cached: Set<String> = []
        /// Add-ons whose last link failed a moment ago, in lower case.
        var failing: Set<String> = []
        /// What did not open during this press, by `request`.
        var refused: Set<String> = []
        /// A torrent opens only from the viewer's own account. After two that did not, only links are tried.
        var opensTorrents = true

        func permits(_ row: CoreStream) -> Bool {
            !refused.contains(AppleCWSourceChoice.request(row)) && (opensTorrents || !row.isTorrent)
        }
    }

    /// The start of the release name under which the viewer's own media server lists its files.
    static let serverGroup = "vortx-ms-"

    private enum Standing: Sendable { case sure, unsure, wrong }

    private struct Verdict: Sendable { let standing: Standing, isForeign: Bool }

    /// A row that can open, with its key and whether it belongs to the group that was watched.
    private struct Entry: Sendable { let row: CoreStream, key: String, isInGroup: Bool }

    private enum Tier: CaseIterable { case pinned, sure, unsure }

    private enum Step: CaseIterable {
        case sameFile, ownServer, teamInGroupAtHeight, teamInGroup, teamAtHeight, team, release, groupAtHeight, group, any

        var namesTeam: Bool { [.teamInGroupAtHeight, .teamInGroup, .teamAtHeight, .team].contains(self) }

        /// The languages to try, best first. Two stands for a file in the heard language alone, one for a file that has
        /// it among several, zero for every file.
        var languages: [Int] {
            switch self {
            case .sameFile, .ownServer: [0]
            case .any: [2, 1, 0]
            default: [2, 0]
            }
        }
    }

    private let episode: AppleCWSeriesEpisode?
    private let watched: CWInstalledSource.Continuity
    private let remembers: Bool
    private let floor: Int
    private let pin: ResolvedPin?
    private let quality: String?
    private let watchedFile: String?
    private let sameFile: String?
    private let size: Int64
    private let count: CWInstalledSource.EpisodeCount
    private let namedLikeClip: Bool
    // Reading the episode and the languages of every row of a long list takes seconds, so each answer is kept for the
    // whole press. An add-on that answers late only brings its own rows.
    private var teams: [String: Bool] = [:]
    private var languages: [String: Int] = [:]
    private var verdicts: [String: Verdict] = [:]

    init(episode: AppleCWSeriesEpisode?, resumes: Bool, saved: LastStreamStore.Entry?,
         watched: CWInstalledSource.Continuity, remembers: Bool, floor: Int, pin: ResolvedPin?) {
        self.episode = episode
        self.watched = watched.keepingTellingTitles()
        self.remembers = remembers
        self.floor = floor
        self.pin = pin
        quality = saved?.qualityText
        watchedFile = saved?.sourceRow?.filename
        sameFile = resumes ? saved?.sourceRow?.filename?.lowercased() : nil
        size = saved?.sourceRow?.videoSize ?? 0
        count = .init(episode: episode, saved: saved, watchedName: saved?.sourceRow?.filename, resumes: resumes)
        namedLikeClip = watched.titles.contains {
            $0.range(of: CWInstalledSource.clipWords, options: .regularExpression) != nil
        }
    }

    /// Answers away from the main actor, so that a long list never holds the screen.
    nonisolated static func reading(_ choice: Self, _ offer: Offer) async -> (choice: Self, pick: CoreStream?) {
        var choice = choice
        let pick = await choice.pick(from: offer)
        return (choice, pick)
    }

    static func key(_ row: CoreStream) -> String {
        [row.id, row.behaviorHints?.filename ?? "", row.behaviorHints?.bingeGroup ?? ""].joined(separator: "\u{0}")
    }

    /// What opening this row asks for. Two add-ons can list one address under different names, and a dead one is dead
    /// for both. A new address, other headers, another file of a torrent or another account is a new request.
    static func request(_ row: CoreStream) -> String {
        if row.mediaServerSelectionID != nil || row.isUsenet { return key(row) }
        if let hash = row.infoHash, row.isTorrent {
            return [hash.lowercased(), row.fileIdx.map(String.init) ?? row.behaviorHints?.filename ?? "",
                    row.installedServiceID?.uuidString ?? ""].joined(separator: "\u{0}")
        }
        guard let url = row.url else { return key(row) }
        let headers = (row.requestHeaders ?? [:]).map { $0.key.lowercased() + ":" + $0.value }.sorted()
        return ([url] + headers).joined(separator: "\u{0}")
    }

    mutating func pick(from offer: Offer) async -> CoreStream? {
        // Two add-ons can give one address, and ranking keeps one of them. The kept row still belongs to the group.
        let twins = watched.release.map { release in
            Set(offer.groups.flatMap(\.streams).lazy.filter { $0.behaviorHints?.bingeGroup == release }.compactMap(\.url))
        } ?? []
        let rows = await openable(in: offer, twins: twins).map {
            Entry(row: $0, key: Self.key($0), isInGroup: isInGroup($0, twins: twins))
        }
        let pinned = pin.map { pin in
            Set(offer.groups.flatMap { group in
                group.streams.lazy.filter { SourcePinStore.matches($0, addon: group.addon, groupID: group.id, pin: pin) }.map(Self.key)
            })
        } ?? []
        let largest = rows.map { $0.row.behaviorHints?.videoSize ?? 0 }.max() ?? 0
        let sortsLanguages = watched.language != nil && pin == nil && !SourcePreferences.reading.useAddonOrder

        for tier in Tier.allCases where !(tier == .pinned && pinned.isEmpty) && !(tier == .unsure && offer.waits) {
            let rows = tier == .pinned ? rows.filter { pinned.contains($0.key) } : rows
            let wanted = tier == .unsure ? Standing.unsure : .sure
            for step in Step.allCases {
                for language in step.languages where language == 0 || sortsLanguages {
                    let row = await first(in: rows, step, language: language) { choice, entry in
                        choice.standing(of: entry.row, largest: largest) == wanted
                            && (step == .sameFile || !choice.isForeign(entry.row))
                    }
                    if let row { return row }
                }
            }
            guard tier != .pinned, !offer.waits else { continue }
            let last = await first(in: rows.filter { permitsForeign($0.row) }, .any, language: 0) { choice, entry in
                choice.standing(of: entry.row, largest: largest) == wanted
            }
            if let last { return last }
        }
        // Nothing else is left and nobody else answers. The list's winner may ask a service for the file.
        guard offer.isComplete, let winner = offer.winner, offer.permits(winner),
              meetsFloor(winner, twins: twins), standing(of: winner, largest: largest) != .wrong,
              !isForeign(winner) || permitsForeign(winner) else { return nil }
        return winner
    }

    /// Whatever opens at once, best first: the winner, then links and server files, then torrents a service holds.
    private mutating func openable(in offer: Offer, twins: Set<String>) async -> [CoreStream] {
        // Only the watched release may come without a cache mark, and that takes reading its name.
        await read(offer.groups.flatMap(\.streams).filter {
            remembers && $0.url != nil && !$0.isTorrent && !$0.isUsenet && !StreamRanking.isCachedSource($0)
        }.map { Entry(row: $0, key: Self.key($0), isInGroup: false) }, into: \.teams) { $0.isTeam($1) }
        func opens(_ row: CoreStream) -> Bool {
            guard offer.permits(row) else { return false }
            if row.mediaServerSelectionID != nil { return true }
            if row.isTorrent {
                return row.infoHash.map { offer.cached.contains($0.lowercased()) } == true
            }
            guard row.url != nil, !row.isUsenet else { return false }
            return StreamRanking.isCachedSource(row)
                || (isOwn(row) && !StreamRanking.deniesInstant(row, StreamRanking.signature(row)))
        }
        let ranked = StreamRanking.rankedCandidates(offer.groups.map { group in
            CoreStreamSourceGroup(id: group.id, addon: group.addon, streams: group.streams.filter {
                opens($0) && meetsFloor($0, twins: twins)
            })
        }, continuity: quality, pin: pin, providerPenalty: { offer.failing.contains($0.lowercased()) },
           debridCachedHashes: offer.cached)
        let winner = offer.winner.flatMap { row in
            offer.winnerOpens && offer.permits(row) && meetsFloor(row, twins: twins) ? row : nil
        }
        return [winner].compactMap { $0 } + ranked.filter { !$0.isTorrent } + ranked.filter(\.isTorrent)
    }

    private func meetsFloor(_ row: CoreStream, twins: Set<String>) -> Bool {
        AppleCWCard.meetsHistoryFloor(row, floor: floor, remembered: isInGroup(row, twins: twins) || isSameFile(row))
    }

    private func isSameFile(_ row: CoreStream) -> Bool {
        sameFile.map { $0 == row.behaviorHints?.filename?.lowercased() } ?? false
    }

    private func isInGroup(_ row: CoreStream, twins: Set<String>) -> Bool {
        watched.release != nil && (row.behaviorHints?.bingeGroup == watched.release || row.url.map(twins.contains) == true)
    }

    /// The first row that fits. Rows are read side by side in growing blocks: mostly one of the first ones fits, and a
    /// list of two thousand rows in another language may not use up the time of the press.
    private mutating func first(in rows: [Entry], _ step: Step, language: Int, where fits: (Self, Entry) -> Bool) async -> CoreStream? {
        var start = 0, size = 16
        while start < rows.count, !Task.isCancelled {
            var block = Array(rows[start..<min(start + size, rows.count)])
            if step.namesTeam, remembers { await read(block, into: \.teams) { $0.isTeam($1) } }
            block = block.filter { belongs($0, to: step) }
            if language > 0 {
                await read(block, into: \.languages) { $0.language(of: $1) }
                block = block.filter { languages[$0.key, default: 0] >= language }
            }
            await read(block, into: \.verdicts) { $0.verdict(on: $1) }
            if let found = block.first(where: { fits(self, $0) }) { return found.row }
            start += size
            size = min(size * 2, 256)
        }
        return nil
    }

    /// Asks every row that has no answer yet, on as many cores as there are.
    private mutating func read<Answer: Sendable>(_ rows: [Entry], into answers: WritableKeyPath<Self, [String: Answer]>,
                                                 _ ask: @escaping @Sendable (Self, CoreStream) -> Answer) async {
        let reader = self, known = self[keyPath: answers]
        let new = rows.filter { known[$0.key] == nil }
        let share = max(4, new.count / ProcessInfo.processInfo.activeProcessorCount + 1)
        guard new.count > share else {
            for entry in new { self[keyPath: answers][entry.key] = ask(reader, entry.row) }
            return
        }
        await withTaskGroup(of: [(String, Answer)].self) { group in
            for start in stride(from: 0, to: new.count, by: share) {
                let part = Array(new[start..<min(start + share, new.count)])
                group.addTask { part.map { ($0.key, ask(reader, $0.row)) } }
            }
            for await part in group {
                for (key, answer) in part { self[keyPath: answers][key] = answer }
            }
        }
    }

    private func isTeam(_ row: CoreStream) -> Bool {
        remembers && (teams[Self.key(row)] ?? watched.isWatchedTeam(row, after: watchedFile))
    }

    private func isOwn(_ row: CoreStream) -> Bool {
        remembers && (isTeam(row) || watched.isWatchedRelease(row))
    }

    private func belongs(_ entry: Entry, to step: Step) -> Bool {
        func isAtHeight() -> Bool { floor > 0 && StreamRanking.episodeFile(entry.row).height == floor }
        switch step {
        case .sameFile: return isSameFile(entry.row)
        case .ownServer: return entry.row.mediaServerSelectionID != nil && entry.isInGroup
        case .teamInGroupAtHeight: return entry.isInGroup && isTeam(entry.row) && isAtHeight()
        case .teamInGroup: return entry.isInGroup && isTeam(entry.row)
        case .teamAtHeight: return isTeam(entry.row) && isAtHeight()
        case .team: return isTeam(entry.row)
        case .release: return remembers && watched.isWatchedRelease(entry.row)
        case .groupAtHeight: return entry.isInGroup && isAtHeight()
        case .group: return entry.isInGroup
        case .any: return true
        }
    }

    private func language(of row: CoreStream) -> Int {
        guard let heard = watched.language else { return 0 }
        return StreamRanking.episodeAudioPriority(row, desired: heard) > 0 ? 2
            : StreamRanking.advertisesAudio(row, language: heard) ? 1 : 0
    }

    private func verdict(on row: CoreStream) -> Verdict {
        if let known = verdicts[Self.key(row)] { return known }
        let standing = read(row)
        return Verdict(standing: standing, isForeign: standing != .wrong && namesAnotherLanguage(row))
    }

    /// What was watched is measured by the language that was heard. An unknown one refuses nothing of it.
    private func namesAnotherLanguage(_ row: CoreStream) -> Bool {
        watched.language != nil ? watched.namesAnotherLanguage(row)
            : !isOwn(row) && AppleCWCard.namesOnlyOtherLanguages(row, named: watched)
    }

    func isForeign(_ row: CoreStream) -> Bool { verdict(on: row).isForeign }

    /// Another team in another language stays refused as long as the heard language is known.
    private func permitsForeign(_ row: CoreStream) -> Bool {
        !remembers || watched.language == nil || watched.isWatchedRelease(row)
    }

    private func standing(of row: CoreStream, largest: Int64) -> Standing {
        let answer = verdict(on: row).standing
        guard answer == .sure, episode != nil else { return answer }
        // A very small file next to a full one is a sample as often as not.
        let own = row.behaviorHints?.videoSize ?? 0
        return own > 0 && own < 100_000_000 && own < largest / 4 && (size == 0 || own <= size / 4) ? .unsure : .sure
    }

    private func read(_ row: CoreStream) -> Standing {
        guard AppleCWCard.acceptsMedia(row, episode: episode) else { return .wrong }
        guard let episode else { return .sure }
        if !namedLikeClip, StreamRanking.isEpisodeSupplement(row, watched: size > 0 ? size : .max) { return .wrong }
        guard count.continues(row, offersOwnNumber: { false },
                              startsSeason: { CWInstalledSource.isFiled($0, underSeason: $1) }) else { return .wrong }
        // "Example - 02" from the team that writes "Example S2 - 01" belongs to the first season.
        let filed = CWInstalledSource.isFiled(row, underSeason: episode.season)
        if !filed, count.dropsSeason(row), isTeam(row) { return .wrong }
        return !filed && (count.dropsSeason(row) || count.leavesSeasonOpen(row)) || count.isInOtherSeason(row)
            || count.isUnclear(row) || count.isGuess(row) ? .unsure : .sure
    }
}
