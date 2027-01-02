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
        case sameFile, ownServer, teamInGroup, team, release, group, any

        var namesTeam: Bool { self == .teamInGroup || self == .team }

        /// Whether files at the watched height go before higher ones. The language counts more than the height.
        var heights: [Bool] { namesTeam || self == .group ? [true, false] : [false] }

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
    private let show: String?
    private let title: String?
    private var watchedWords: [String]?
    /// The name of the watched episode. Only a copy takes it from the add-on's text when there is no file name.
    private var watchedName: String?
    private let saved: LastStreamStore.Entry?
    private let viewerLanguages: [String]
    /// The watched file is labelled with another language than the viewer's own, or nothing is known of its name.
    private let watchedInOtherLanguage: Bool
    /// A copy takes over a file that is already on the screen, so it may not turn into something else there.
    private var isCopy = false
    /// The played film is gone from its add-on. Nobody picks the next file by hand, so its name has to say the same film.
    var provesFilm = false
    /// The watched file names the language that is heard, or says that it has several. A copy that does so too then
    /// goes before any other. Otherwise a label with several languages is no reason to prefer a file.
    private var keepsNamedLanguage = false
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
        count = .init(episode: episode, saved: saved, watchedName: saved?.sourceRow?.filename, resumes: resumes,
                      show: watched.titles.first)
        namedLikeClip = watched.titles.contains {
            $0.range(of: CWInstalledSource.clipWords, options: .regularExpression) != nil
        }
        title = watched.titles.first
        show = episode == nil ? nil : watched.titles.first
        watchedName = saved?.sourceRow?.filename
        watchedWords = CWPlayedRelease.seriesWords(in: saved?.sourceRow?.filename)
        self.saved = saved
        let languages = TrackPreferences.current.audioLanguages
        viewerLanguages = languages
        watchedInOtherLanguage = saved?.sourceRow?.stream(["url": "https://watched.invalid/"]).map {
            Self.namesOnlyOther(than: languages, $0, watched)
        } ?? true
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
        if let row = await best(of: rows, pinned: pinned, waits: offer.waits) { return row }
        // Nothing else is left and nobody else answers. The list's winner may ask a service for the file. When it is
        // another episode or did not open, the other links it came with may do the same. With nothing remembered, no
        // add-on is worth more waiting, but what only asks the service to fetch the file still is.
        guard let winner = offer.winner, offer.isComplete || (!remembers && !offer.waits) else { return nil }
        let asking = [winner].filter { offer.permits($0) && meetsFloor($0, twins: twins) }
        for found in [asking, links(beside: winner, in: offer, twins: twins)] {
            let rows = (offer.isComplete ? found : found.filter {
                $0.url != nil && !$0.isTorrent && !$0.isUsenet && !StreamRanking.deniesInstant($0, StreamRanking.signature($0))
            }).map { Entry(row: $0, key: Self.key($0), isInGroup: isInGroup($0, twins: twins)) }
            if let row = await best(of: rows, pinned: pinned, waits: offer.waits) { return row }
        }
        return nil
    }

    private mutating func best(of rows: [Entry], pinned: Set<String>, waits: Bool) async -> CoreStream? {
        let largest = rows.map { $0.row.behaviorHints?.videoSize ?? 0 }.max() ?? 0
        let sortsLanguages = watched.language != nil && (keepsNamedLanguage || pin == nil && !SourcePreferences.reading.useAddonOrder)
        let order = rounds
        for tier in Tier.allCases where !(tier == .pinned && pinned.isEmpty) && !(tier == .unsure && waits) {
            let rows = tier == .pinned ? rows.filter { pinned.contains($0.key) } : rows
            let wanted = tier == .unsure ? Standing.unsure : .sure
            for (step, language, atHeight) in order where (language == 0 || sortsLanguages) && (!atHeight || floor > 0) {
                let rows = atHeight ? rows.filter { isAtFloor($0.row) } : rows
                let row = await first(in: rows, step, language: language) { choice, entry in
                    choice.standing(of: entry.row, largest: largest) == wanted
                        && (step == .sameFile || !choice.isForeign(entry.row))
                }
                if let row { return row }
            }
            guard tier != .pinned, !waits else { continue }
            let foreign = rows.filter { permitsForeign($0.row) }
            // A press takes every step as it comes. A copy keeps to the watched height among these files too.
            for (step, _, atHeight) in isCopy ? order.filter({ $0.language == 0 }) : Step.allCases.map({ ($0, 0, false) })
            where !atHeight || floor > 0 {
                let rows = atHeight ? foreign.filter { isAtFloor($0.row) } : foreign
                let last = await first(in: rows, step, language: 0) { choice, entry in
                    choice.standing(of: entry.row, largest: largest) == wanted
                }
                if let last { return last }
            }
        }
        return nil
    }

    /// What is looked for, in this order. A copy takes over on a line that carried the watched height, so a larger one
    /// waits. The watched team goes first in any case. After it a copy keeps the language that the watched file names,
    /// and when it names none the height counts more than a label.
    private var rounds: [(step: Step, language: Int, atHeight: Bool)] {
        typealias Round = (step: Step, language: Int, atHeight: Bool)
        func each(_ step: Step, _ languages: [Int], _ heights: [Bool]) -> [Round] {
            languages.flatMap { language in heights.map { (step, language, $0) } }
        }
        guard isCopy else { return Step.allCases.flatMap { each($0, $0.languages, $0.heights) } }
        let both = [true, false], own: [Step] = [.teamInGroup, .team], others: [Step] = [.release, .group, .any]
        if keepsNamedLanguage {
            return each(.sameFile, [0], both) + [own, others].flatMap { steps in
                [2, 1, 0].flatMap { language in steps.flatMap { each($0, [language], both) } }
            }
        }
        return ([.sameFile, .ownServer] + own).flatMap { each($0, $0.languages, both) }
            + both.flatMap { atHeight in others.flatMap { each($0, $0.languages, [atHeight]) } }
    }

    /// Whether a file has the watched height. For a copy the label tells when the file name says none.
    private func isAtFloor(_ row: CoreStream) -> Bool {
        let named = StreamRanking.episodeFile(row).height
        guard isCopy, named == nil else { return named == floor }
        let label = StreamRanking.knownResolution(StreamRanking.signature(row))
        return (label == 4000 ? 2160 : label) == floor
    }

    /// The links that the list's winner came with, from the same add-on and group, best first.
    private func links(beside winner: CoreStream, in offer: Offer, twins: Set<String>) -> [CoreStream] {
        let key = Self.key(winner), release = winner.behaviorHints?.bingeGroup
        return StreamRanking.rankedCandidates(offer.groups.compactMap { group in
            guard group.streams.contains(where: { Self.key($0) == key }) else { return nil }
            return CoreStreamSourceGroup(id: group.id, addon: group.addon, streams: group.streams.filter {
                $0.url != nil && !$0.isTorrent && !$0.isUsenet && $0.behaviorHints?.bingeGroup == release
                    && offer.permits($0) && meetsFloor($0, twins: twins)
            })
        }, continuity: quality, pin: pin, debridCachedHashes: offer.cached)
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
            // Without a team and a group the ending of a name alone is no proof.
            return StreamRanking.isCachedSource(row)
                || (watched.team != nil || isInGroup(row, twins: twins)) && isOwn(row)
                    && !StreamRanking.deniesInstant(row, StreamRanking.signature(row))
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

    func isSameFile(_ row: CoreStream) -> Bool {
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
        remembers && (teams[Self.key(row)] ?? (watched.isWatchedTeam(row, after: watchedFile) || isTeamWithoutGrade(row)))
    }

    /// Files with a running number often say no source, so the same team has to do.
    private func isTeamWithoutGrade(_ row: CoreStream) -> Bool {
        guard let team = watched.team, watched.grade == nil else { return false }
        let file = StreamRanking.episodeFile(row)
        return file.teamKey == team && file.grade == nil
    }

    private func isOwn(_ row: CoreStream) -> Bool {
        remembers && (isTeam(row) || watched.isWatchedRelease(row))
    }

    private func belongs(_ entry: Entry, to step: Step) -> Bool {
        switch step {
        case .sameFile: return isSameFile(entry.row)
        case .ownServer: return entry.row.mediaServerSelectionID != nil && entry.isInGroup
        case .teamInGroup: return entry.isInGroup && isTeam(entry.row)
        case .team: return isTeam(entry.row)
        case .release: return remembers && watched.isWatchedRelease(entry.row)
        case .group: return entry.isInGroup
        case .any: return true
        }
    }

    private func language(of row: CoreStream) -> Int {
        guard let heard = watched.language else { return 0 }
        return StreamRanking.episodeAudioPriority(row, desired: heard) > 0 ? 2
            : StreamRanking.advertisesAudio(row, language: heard) || StreamRanking.labelsEpisodeAudio(row, language: heard)
                || keepsNamedLanguage && StreamRanking.labelsSeveralLanguages(row) ? 1 : 0
    }

    private func verdict(on row: CoreStream) -> Verdict {
        if let known = verdicts[Self.key(row)] { return known }
        let standing = read(row)
        return Verdict(standing: standing, isForeign: standing != .wrong && namesAnotherLanguage(row))
    }

    /// What was watched is measured by the language that was heard. When that is unknown, a label in another language
    /// than the viewer's own counts against a file unless the watched file had one too.
    private func namesAnotherLanguage(_ row: CoreStream) -> Bool {
        watched.language != nil ? watched.namesAnotherLanguage(row)
            : !(watchedInOtherLanguage && isOwn(row)) && Self.namesOnlyOther(than: viewerLanguages, row, watched)
    }

    private static func namesOnlyOther(than languages: [String], _ row: CoreStream, _ watched: CWInstalledSource.Continuity) -> Bool {
        !languages.isEmpty && languages.allSatisfy {
            var heard = watched
            heard.language = $0
            return heard.namesAnotherLanguage(row)
        }
    }

    func isForeign(_ row: CoreStream) -> Bool { verdict(on: row).isForeign }

    /// Another team in another language stays refused as long as the heard language is known.
    private func permitsForeign(_ row: CoreStream) -> Bool {
        !remembers || watched.language == nil || watched.isWatchedRelease(row) || isTeamWithoutGrade(row)
    }

    /// Whether the file is named like the show or like the file that was watched. Another show, or a remake from another
    /// year, can come from the same team with the same episode number. A name without a label for the episode says nothing.
    private func namesShow(_ row: CoreStream) -> Bool {
        let name = isCopy ? Self.episodeName(row) : row.behaviorHints?.filename
        guard let show, let words = CWPlayedRelease.seriesWords(in: name),
              words != watchedWords, !isSameFile(row) else { return true }
        var text = LastStreamStore.Entry.SourceRow(row)
        text.name = nil
        text.description = row.behaviorHints?.filename == nil ? name : nil
        return text.stream(["url": "https://name.invalid/"]).map {
            StreamRanking.perFileSeries($0, title: show, required: false, watchedYear: CWInstalledSource.seriesYear(watchedName))
        } != false || CWInstalledSource.spellsSeries(row, as: saved, installation: "")
    }

    /// Whether a file is a clip that comes with an episode. For a copy the add-on's text tells it when there is no file name.
    private func isClip(_ row: CoreStream) -> Bool {
        var named = row
        if isCopy, row.behaviorHints?.filename == nil, let name = Self.episodeName(row) {
            var text = LastStreamStore.Entry.SourceRow(row)
            text.filename = name
            named = text.stream(["url": "https://name.invalid/"]) ?? row
        }
        return StreamRanking.isEpisodeSupplement(named, watched: size > 0 ? size : .max)
    }

    /// The file name, or the last line of the add-on's text that carries an episode number. A pack is named before its file.
    private static func episodeName(_ row: CoreStream) -> String? {
        row.behaviorHints?.filename ?? [row.name, row.description].compactMap { $0 }
            .flatMap { $0.split(whereSeparator: \.isNewline).map(String.init) }
            .last { CWPlayedRelease.seriesWords(in: $0) != nil }
    }

    /// Whether the watched file is named after the catalogue's title. Then a file with another name is another show.
    private var watchedSpellsShow: Bool {
        guard let show, watchedWords != nil, let row = saved?.sourceRow?.stream(["url": "https://name.invalid/"]) else { return false }
        return StreamRanking.perFileSeries(row, title: show, required: true, watchedYear: CWInstalledSource.seriesYear(watchedName))
    }

    /// Words of a clip that comes with a film, unless the film or the watched file is called that.
    private static let filmExtra = CWInstalledSource.clipWords
        + #"|(?i)(?<![a-z0-9])(?:extras?|bonus|interviews?|gag[ ._-]+reels?|music[ ._-]+videos?)(?![a-z0-9])"#

    /// Whether a file is the watched film. An add-on can list another part, another film or a clip of the same team.
    private func standing(ofFilm row: CoreStream) -> Standing {
        func leaf(_ name: String?) -> String? { name?.split(whereSeparator: { $0 == "/" || $0 == "\\" }).last.map(String.init) }
        let own = leaf(watchedFile), name = leaf(row.behaviorHints?.filename), known = title.map(Self.titleWords) ?? []
        // Without a file name the add-on writes its own text, and then the one of the watched row counts as well.
        let text = name.map { [$0] } ?? [row.name, row.description].compactMap { $0 }
        let before = name != nil ? [own] : [own, saved?.sourceRow?.name, saved?.sourceRow?.description]
        // "The Interview" has such a word of its own. Its trailer has another one, and a talk with the cast has it twice.
        let usual = Self.clipWords(in: (before + [title]).compactMap { $0 })
        let extra = Self.clipWords(in: text).filter { $0.value > usual[$0.key, default: 0] }
        // A name can carry the title in two languages, and then its word stands there twice before the year. That goes
        // last. "Interview - The Interview (2014)" has nothing but the title and is a clip after all.
        if !extra.isEmpty {
            let behind = Self.clipWords(in: text.flatMap { $0.split(whereSeparator: \.isNewline) }.map(Self.afterYear))
            if extra.keys.contains(where: { usual[$0] == nil || behind[$0] != nil }) { return .wrong }
        }
        if let name, name.lowercased() == own?.lowercased() { return .sure }
        let played = Self.film(own, [saved?.sourceRow?.name, saved?.sourceRow?.description], known: known)
        guard let film = Self.film(name, [row.name, row.description], known: known) else {
            // Nothing tells which film this is. That is usual where the watched row did not say it either. A child gets
            // no file with a title, a year and a height that could be those of another film.
            if ProfileStore.activeIsKids(), Self.films([row.name, row.description], known: known).contains(where: \.film.isRelease) {
                return .wrong
            }
            return played == nil ? .sure : .unsure
        }
        // A new edition names its own year after that of the film, and a remake can be from that very year.
        let isOtherYear = film.year.flatMap { year in played?.year.map { abs(year - $0) > 1 } } ?? false
        // The watched file can carry a translated title, so either one will do.
        if !isOtherYear, film.title == known || film.title == played?.title { return extra.isEmpty ? .sure : .wrong }
        // Further words can be an edition. Without the title, which the watched file did have, it is another film. A name
        // that carries no year and no technical word is often no name at all, so it only goes last.
        let isOther = isOtherYear || film.isTold && played?.isTold == true
            && played?.title.isSuperset(of: known) == true && !film.title.isSuperset(of: known)
        return isOther || ProfileStore.activeIsKids() ? .wrong : .unsure
    }

    /// How often each such word stands in one line at most. Another line can name the film once more.
    private static func clipWords(in texts: [String]) -> [String: Int] {
        texts.flatMap { $0.split(whereSeparator: \.isNewline) }.reduce(into: [:]) { most, line in
            var words: [String: Int] = [:], rest = line
            while let hit = rest.range(of: filmExtra, options: .regularExpression) {
                words[SourceTitleMatch.normalized(String(rest[hit])), default: 0] += 1
                rest = rest[hit.upperBound...]
            }
            most.merge(words, uniquingKeysWith: max)
        }
    }

    /// What a line says behind its year, or the whole line when it has none.
    private static func afterYear(_ line: Substring) -> String {
        let year = line.range(of: #"(?<![0-9])(?:19|20)[0-9]{2}(?![0-9p])"#, options: .regularExpression)
        return String(year.map { line[$0.upperBound...] } ?? line)
    }

    private typealias Film = (title: Set<String>, year: Int?, isTold: Bool, isRelease: Bool)

    /// The name of a file in a line of text: without a space, with the year in brackets, or with a team at the end.
    /// "Added 2024 1080p WEB-DL" has a year and a height too, but names nothing.
    private static let releaseLine = #"^\S+$|[\[(](?:19|20)[0-9]{2}[\])]|-(?!(?i:dl|rip|ray)\b)[A-Za-z0-9]+(?:\.[a-z0-9]{2,4})?$"#

    /// The film that a file is named after. Without a file name it is the line of the add-on's text that has the title
    /// and tells the most, or one that reads like the name of a release.
    private static func film(_ name: String?, _ texts: [String?], known: Set<String>) -> Film? {
        if let name { return film(name, known: known) }
        let lines = films(texts, known: known)
        let named = lines.map(\.film).filter { $0.title.isSuperset(of: known) }
        return named.first(where: \.isRelease) ?? named.first { $0.year != nil } ?? named.first
            ?? lines.first { $0.film.isRelease && $0.text.range(of: releaseLine, options: .regularExpression) != nil }?.film
    }

    private static func films(_ texts: [String?], known: Set<String>) -> [(text: String, film: Film)] {
        texts.compactMap { $0 }.flatMap { $0.split(whereSeparator: \.isNewline) }
            .map { $0.trimmingCharacters(in: .whitespaces) }.map { ($0, film($0, known: known)) }
    }

    /// What stands before the first year or technical word, and that year. Words of the title are neither. Without any
    /// of them the whole name stands for the title, and `isTold` is false. The name of a release has both of them.
    private static func film(_ name: String, known: Set<String>) -> Film {
        let stem = name.replacingOccurrences(of: #"(?i)\.(?:mkv|mp4|m4v|avi|mov|webm|ts|m2ts|wmv)$"#, with: "", options: .regularExpression)
        let words = SourceTitleMatch.normalized(stem).split(separator: " ").map(String.init)
        let tags = #"^(?:[0-9]{3,4}[pi]|4k|uhd|blu|bluray|web|webrip|webdl|hdtv|dvdrip|remux)$"#
        let end = words.firstIndex { !known.contains($0) && $0.range(of: tags, options: .regularExpression) != nil } ?? words.endIndex
        let year = words[..<end].indices.first {
            $0 > 0 && words[$0].count == 4 && Int(words[$0]).map((1900...2099).contains) == true && !known.contains(words[$0])
        }
        let cut = year ?? (end > 0 ? end : words.endIndex)
        return (titleWords(words[..<cut].joined(separator: " ")), year.flatMap { Int(words[$0]) }, cut < words.endIndex,
                year != nil && end < words.endIndex)
    }

    private static func titleWords(_ title: String) -> Set<String> {
        let words = Set(SourceTitleMatch.normalized(title).split(separator: " ").map(String.init))
        let telling = words.subtracting(["the", "a", "an", "and", "of"])
        return telling.isEmpty ? words : telling
    }

    private func standing(of row: CoreStream, largest: Int64) -> Standing {
        let answer = verdict(on: row).standing
        guard answer == .sure, episode != nil || isCopy else { return answer }
        // A very small file next to a full one is a sample as often as not.
        let own = row.behaviorHints?.videoSize ?? 0
        return own > 0 && own < 100_000_000 && own < largest / 4 && (size == 0 || own <= size / 4) ? .unsure : .sure
    }

    private func read(_ row: CoreStream) -> Standing {
        guard count.accepts(row) else { return .wrong }
        guard let episode else { return isCopy || provesFilm ? standing(ofFilm: row) : .sure }
        if !namedLikeClip, isClip(row) || isFilm(row) { return .wrong }
        if dropsPartOfName(row) { return .wrong }
        // Its own numbers prove the episode only for the same show. "Other Example S01E144" counts another one.
        if count.isOwnLabel(row) { return namesShow(row) ? .sure : .wrong }
        guard count.continues(row, offersOwnNumber: { false },
                              startsSeason: { CWInstalledSource.isFiled($0, underSeason: $1) }) else { return .wrong }
        // "Example - 02" from the team that writes "Example S2 - 01" belongs to the first season.
        let filed = CWInstalledSource.isFiled(row, underSeason: episode.season)
        if !filed, count.dropsSeason(row), isTeam(row) { return .wrong }
        if isCopy, !namesShow(row), ProfileStore.activeIsKids() || watchedSpellsShow { return .wrong }
        return !filed && (count.dropsSeason(row) || count.leavesSeasonOpen(row)) || count.isInOtherSeason(row)
            || count.isUnclear(row) || count.isGuess(row) || !namesShow(row)
            || count.breaksOwnLabel(row) && isTeam(row) ? .unsure : .sure
    }

    /// The film of a show is no episode of it.
    private func isFilm(_ row: CoreStream) -> Bool {
        guard let name = row.behaviorHints?.filename, CWInstalledSource.label(name) == nil,
              CWInstalledSource.runningNumber(name) == nil, CWInstalledSource.plainNumber(name, of: show) == nil,
              CWPlayedRelease.seriesWords(in: name) == nil else { return false }
        let film = #"(?i)(?<![a-z0-9])(?:the[ ._-]+movie|movie|film)(?![a-z0-9])"#
        return name.range(of: film, options: .regularExpression) != nil
            && !watched.titles.contains { $0.range(of: film, options: .regularExpression) != nil }
    }

    /// The watched file spelled the whole name of the show and this one only a part of it: "Example - 144" after
    /// "Example Chronicles - 143" is the earlier show.
    private func dropsPartOfName(_ row: CoreStream) -> Bool {
        guard let show, let own = CWInstalledSource.numberedLead(row.behaviorHints?.filename), !own.isEmpty,
              let before = CWInstalledSource.numberedLead(watchedFile) else { return false }
        let title = Self.titleWords(show)
        return own.isStrictSubset(of: before) && title.isSubset(of: before) && !title.isSubset(of: own)
    }

    /// By which season and number a chosen row has to be checked after the choice. See `EpisodeCount.reading`.
    func continuesWatchedCount(_ row: CoreStream) -> Bool {
        guard count.followsCount(row) else { return false }
        if isTeam(row) { return true }
        // A broad binge group may contain several releases. It is enough on its
        // own only for plain numbered names without release details.
        return watched.team == nil && watchedFile.flatMap(CWInstalledSource.technicalEnding) == nil
            && row.behaviorHints?.filename.flatMap(CWInstalledSource.technicalEnding) == nil
            && watched.isWatchedRelease(row)
    }

    func reading(of row: CoreStream) -> AppleCWSeriesEpisode? { count.reading(of: row) }
    func accepts(_ row: CoreStream) -> Bool { count.accepts(row) }
}

extension AppleCWSourceChoice {
    /// The file that cannot go on, as the player knows it.
    struct Ended {
        let row: CoreStream
        let title: String
        let episodeTitle: String?
        let episode: AppleCWSeriesEpisode?
        let profile: String
        let installation: String
        /// The language that was playing, or the remembered one.
        let language: String?
        /// The lines of the picture, for a file whose label names no height.
        let height: Int
        let pin: ResolvedPin?
    }

    /// The last try for a file that ended too early and has no proven copy. Its own add-on may still list the file, or
    /// another one of the same height, under a label that is no proof. It is chosen as for a Continue Watching press,
    /// and only among links that open at once. Nothing is asked of a service, and no other add-on takes over.
    @MainActor
    static func copy(of ended: Ended, in groups: [CoreStreamSourceGroup], opens: (CoreStream) -> Bool) async
        -> (row: CoreStream, base: String)? {
        let file = StreamRanking.episodeFile(ended.row), label = StreamRanking.knownResolution(StreamRanking.signature(ended.row))
        let quality = [ended.row.name, ended.row.description, ended.row.behaviorHints?.filename].compactMap { $0 }.joined(separator: " ")
        var saved = LastStreamStore.Entry(
            videoId: ended.episode?.id ?? "", url: ended.row.url ?? "", title: ended.title, season: ended.episode?.season,
            episode: ended.episode?.episode, name: ended.title, type: ended.episode == nil ? "movie" : "series",
            qualityText: quality, bingeGroup: ended.row.behaviorHints?.bingeGroup, savedAt: Date())
        saved.sourceRow = .init(ended.row)
        let watched = CWInstalledSource.Continuity(
            release: ended.row.behaviorHints?.bingeGroup, language: ended.language, team: file.teamKey,
            grade: file.grade?.rawValue, titles: [ended.title, ended.episodeTitle].compactMap { $0 })
        var choice = AppleCWSourceChoice(
            episode: ended.episode, resumes: true, saved: saved, watched: watched, remembers: true,
            floor: label == nil && file.height == nil ? ended.height
                : AppleCWCard.minimumHeight(savedRank: label, chosenRank: nil, measuredHeight: file.height),
            pin: ended.pin)
        choice.isCopy = true
        choice.watchedName = episodeName(ended.row)
        choice.watchedWords = CWPlayedRelease.seriesWords(in: choice.watchedName)
        choice.keepsNamedLanguage = ended.language != nil
            && (choice.language(of: ended.row) > 0 || StreamRanking.labelsSeveralLanguages(ended.row))
        let listed = groups.filter { PlaybackInstallation.token(for: $0.id, profile: ended.profile) == ended.installation }.map { group in
            CoreStreamSourceGroup(id: group.id, addon: group.addon, streams: group.streams.filter {
                $0.url != nil && !$0.isTorrent && !$0.isUsenet && $0.mediaServerSelectionID == nil && opens($0)
            })
        }
        guard listed.contains(where: { !$0.streams.isEmpty }) else { return nil }
        let own = await choice.copies(of: ended.row, in: listed, isKids: ProfileStore.activeIsKids())
        guard let row = await reading(choice, .init(groups: own, isComplete: true, waits: false, opensTorrents: false)).pick,
              let base = own.first(where: { $0.streams.contains(row) })?.id else { return nil }
        return (row, base)
    }

    /// The short name of a service that a label begins with, in a spelling that is not known otherwise, as in "TB 1080p".
    nonisolated private static func shortService(of row: CoreStream) -> String? {
        let start = #"^[^\p{L}\p{N}]*(?:RD|AD|PM|TB|TRB|DL|OC|ED|PP|PKP)(?![\p{L}\p{N}])"#
        return row.name.flatMap { name in name.range(of: start, options: .regularExpression).map { name[$0].filter(\.isLetter) } }
    }

    /// The rows that may take over. Reading a long list takes a moment, so it happens away from the main actor.
    nonisolated private func copies(of ended: CoreStream, in groups: [CoreStreamSourceGroup], isKids: Bool) async -> [CoreStreamSourceGroup] {
        let host = ended.url.flatMap(URL.init(string:))?.host
        return groups.map { group in
            let service = StreamRanking.perFileService(ended, addon: group.addon), short = Self.shortService(of: ended)
            return .init(id: group.id, addon: group.addon, streams: group.streams.filter { row in
                let isSame = isSameFile(row), isMarked = StreamRanking.advertisesCache(StreamRanking.signature(row))
                // A row can say two heights, and then the lower one is the picture as often as not.
                let text = [row.name, row.description, row.behaviorHints?.filename].compactMap { $0 }.joined(separator: " ")
                if !isSame, let height = StreamRanking.minimumEpisodeHeight(text.lowercased()), height < floor { return false }
                // For a child another team may not bring in another host.
                if isKids, !isSame, row.url.flatMap(URL.init(string:))?.host != host, !isTeam(row) { return false }
                // Another service may not hold the file yet. Only its own mark says that it opens without adding anything.
                guard !isMarked else { return true }
                let other = StreamRanking.perFileService(row, addon: group.addon)
                guard other == .unlabelled else { return other == service }
                // A file that names no service at all is no other service, at least for the watched team.
                let name = Self.shortService(of: row)
                return service == .unlabelled ? name == nil || name == short : name == nil && (isSame || isTeam(row))
            })
        }
    }
}

extension AppleCWSourceChoice {
    /// A fresh episode reply may supply an immediate link, never a new provider job.
    nonisolated func next(after playing: CoreStream, in group: CoreStreamSourceGroup, isKids: Bool) async -> CoreStream? {
        let listed = await copies(of: playing, in: [group], isKids: isKids)
        return await Self.reading(self, .init(groups: listed, isComplete: false, waits: false, opensTorrents: false)).pick
    }
}
