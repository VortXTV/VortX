import Foundation

@main @MainActor private enum SeasonSubtitleBatchTests {
    typealias Batch = SeasonSubtitleBatch
    typealias Episode = Batch.Episode

    static func main() async throws {
        var preferences = TrackPreferences(audioLanguages: ["en"], subtitleLanguages: ["en"], forcedPolicy: .always,
                                           rejectTerms: ["sdh"])
        let english = MPVTrack(id: 2, type: "audio", title: "", lang: "eng", selected: true)
        let embedded = MPVTrack(id: 3, type: "sub", title: "", lang: "en", selected: true)
        func permits(_ lang: String, remembered: Bool = false, picked: Bool = false, tracks: [MPVTrack] = []) -> Bool {
            Batch.shouldRestore(language: lang, preferences: preferences, audio: [english], subtitles: tracks,
                                viewerPicked: picked, seriesChoice: remembered)
        }
        precondition(permits("eng") && !permits("en", remembered: true) && !permits("en", picked: true))
        precondition(!permits("fr") && !permits("en", tracks: [embedded]))
        preferences.forcedPolicy = .off
        precondition(!permits("en"))
        preferences.forcedPolicy = .forced
        precondition(!permits("en"))
        print("PASS manual and series choices, Off, forced-only and embedded track priority")

        let first = Episode(id: "synthetic:2:1", season: 2, number: 1)!
        let second = Episode(id: "opaque-02", season: 2, number: 2)!
        let previous = Episode(id: "opaque-01", season: 1, number: 1)!
        let rows = [second, previous, first]
        let season = Batch.Season(series: "synthetic", current: first, episodes: rows)!
        precondition(season.episodes == [first, second])
        precondition(Episode(id: "", season: 2, number: 1) == nil && Episode(id: "a", season: nil, number: 1) == nil)
        precondition(Episode(id: "a", season: 0, number: 0) != nil)
        precondition(Batch.Season(series: "", current: first, episodes: rows) == nil)
        precondition(Batch.Season(series: "a", current: first, episodes: [second]) == nil)
        precondition(Batch.Season(series: "a", current: first, episodes: rows + [first]) == nil)
        let duplicate = Episode(id: "another", season: 2, number: 2)!
        let conflict = Episode(id: second.id, season: 1, number: 3)!
        for bad in [duplicate, conflict] {
            let reduced = Batch.Season(series: "synthetic", current: first, episodes: rows + [bad])!
            precondition(reduced.episodes == [first])
        }
        for (seriesID, otherID, filename) in [
            ("tt1111111", "tt2222222", "tt2222222"),
            ("tmdb:123", "tmdb:456", "tmdb-456"),
            ("tvdb:42", "tvdb:99", "tvdb.99"),
            ("kitsu:200", "kitsu:300", "kitsu_300")
        ] {
            let real = Episode(id: seriesID + ":2:1", season: 2, number: 1)!
            let foreign = Episode(id: otherID + ":2:1", season: 2, number: 1)!
            let listing = Batch.Season(series: seriesID, current: real, episodes: [real, second])!
            guard Batch.Season(series: seriesID, current: foreign, episodes: [foreign]) == nil,
                  listing.match(filename + ".S02E01.srt") == nil else {
                print("FAIL foreign series/video marker accepted")
                exit(1)
            }
            precondition(listing.match(seriesID + ".S02E01.srt") == real)
            precondition(listing.match(seriesID + ":2:1.srt") == real)
            precondition(listing.match(seriesID + ":2:1.S02E02.srt") == nil)
        }
        let imdbEpisode = Episode(id: "tt1111111:1:1", season: 1, number: 1)!
        let imdb = Batch.Season(series: "tt1111111", current: imdbEpisode, episodes: [imdbEpisode])!
        let ambiguous = ["S01E01~03.srt", "S01E01 thru 03.srt", "S01E01〜03.srt",
                         "TMDB-TV-76543.S01E01.srt", "TMDB:movie:76543.S01E01.srt"]
        let admitted = ambiguous.filter { imdb.match($0) != nil }
        guard admitted.isEmpty else {
            print("FAIL preassigned ambiguous filename(s) \(admitted)")
            exit(1)
        }
        print("PASS recognized series IDs, canonical episode filenames and conflicting markers")
        precondition(season.match("Show.S02E02.en.srt") == second)
        precondition(season.match("2x01.ass") == first)
        precondition(season.match("Show.S02E01.1080p.eng.srt") == first)
        let contradictory = Episode(id: "synthetic:2:3", season: 2, number: 1)!
        guard Batch.Season(series: "synthetic", current: contradictory, episodes: [contradictory]) == nil else {
            print("FAIL inconsistent canonical episode identity was proposed")
            exit(1)
        }
        for name in ["01.srt", "2026-02-01.srt", "2026.02.01.srt", "ep02.vtt", "S01E01.srt",
                     "S02E01E02.ass", "S02E01-02.ssa", "S02E01-E02.srt", "S02E01 S02E02.srt",
                     "S02E01.2x02.srt", "S02E0123.srt", "S02E01.zip", "S02E01.ts.srt/other.srt",
                     "s02e01.e02.srt", "s02e1x02.srt", "s02e01 & 02.srt", "02x01-02.srt", "S02E01 to 02.srt", "S02E01+E03.srt"] {
            precondition(season.match(name) == nil, name)
        }
        let allowed: Batch.Season.Row = (first.id, first.season, first.number, true)
        let blocked: Batch.Season.Row = (first.id, first.season, first.number, false)
        let otherRow: Batch.Season.Row = (second.id, second.season, second.number, true)
        func inventory(_ rows: [Batch.Season.Row], _ refresh: [Batch.Season.Row]? = nil) -> Batch.Season? {
            .init(series: "synthetic", current: first, launch: rows, refreshed: refresh, saved: true)
        }
        precondition(inventory([])?.episodes == [first] && inventory([blocked]) == nil)
        precondition(inventory([allowed, blocked]) == nil && inventory([allowed], [blocked]) == nil)
        precondition(inventory([blocked], [allowed, otherRow]) == nil && inventory([allowed], [allowed, allowed]) == nil)
        precondition(inventory([allowed, (first.id, nil, nil, false)]) == nil)
        precondition(inventory([allowed, ("ambiguous", first.season, first.number, false)]) == nil)
        precondition(inventory([allowed], [allowed, otherRow])?.episodes == [first, second])
        precondition(inventory([allowed, (second.id, second.season, second.number, false)])?.episodes == [first])
        print("PASS full identities, missing or conflicting episode metadata, date, range and multi-episode rejection")

        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let profile = UUID()
        let store = Batch.Store(root: root, namespace: "fixture-a", profile: profile, roster: "fixture-roster", viewer: "fixture-viewer", series: season.series)
        let firstSlot = store.slot(first), secondSlot = store.slot(second)
        func make(_ file: String, _ text: String) throws -> URL {
            let url = root.appendingPathComponent(file)
            try Data(text.utf8).write(to: url)
            return url
        }
        let other = try make("File.2x02.srt", "1\n00:00:00,000 --> 00:00:02,000\n<i>Two</i>\n")
        let one = try make("Secret.S02E01.vtt", "WEBVTT\n\n00:00:01.000 --> 00:00:03.000\nOne\n")
        let manual = try make("Date.2026-02-01.srt", "1\n00:00:00,000 --> 00:00:02,000\nManual\n")
        let archive = try make("S02E01.zip", "PK")
        let invalid = try make("S02E01.srt", "https://synthetic.invalid/")
        let link = root.appendingPathComponent("link.S02E02.srt")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: other)
        let revisions = store.revisions(season.episodes)
        guard Batch.admitsVolume(local: true, ubiquitous: false),
              !Batch.admitsVolume(local: nil, ubiquitous: false),
              !Batch.admitsVolume(local: false, ubiquitous: false),
              !Batch.admitsVolume(local: true, ubiquitous: true) else {
            print("FAIL unknown or non-local volume admitted")
            exit(1)
        }
        var batch = try Batch.read([other, manual, archive, one, invalid, link], season: season, permits: { true })
        precondition(batch.refused == 3 && batch.items.map(\.episode) == [second, nil, first])
        precondition(firstSlot.revision == nil && secondSlot.revision == nil)
        batch.items[1].episode = first
        precondition(!batch.canSave)
        batch.items[2].episode = previous
        precondition(!batch.canSave)
        batch.items[2].episode = nil
        precondition(batch.canSave)
        let pending = try batch.stage(in: store, language: "en", replacing: revisions, permits: { true })
        defer { pending.discard() }
        precondition(firstSlot.revision == nil && secondSlot.revision == nil)
        do {
            try pending.commit(isCurrent: { false })
            preconditionFailure("withdrawn viewer committed")
        } catch {}
        precondition(firstSlot.revision == nil && secondSlot.revision == nil)
        try pending.commit(isCurrent: { true })
        let saved = try firstSlot.load()!, another = try secondSlot.load()!
        precondition(String(decoding: saved.file.source.data, as: UTF8.self).contains("Manual"))
        precondition(String(decoding: another.file.source.data, as: UTF8.self).contains("\nTwo\n"))
        precondition(saved.language == "en" && saved.file.subtitleKey.hasPrefix("file:download:"))
        precondition(!saved.file.title.contains("Secret") && !saved.file.title.contains("2026"))
        precondition(!firstSlot.url.path.contains(first.id) && !secondSlot.url.path.contains(second.id))
        precondition(DownloadSubtitleFile.isPrivateCaption(firstSlot.url))
        precondition(tryRead(store.slot(previous)) == nil)
        precondition(tryRead(store.slot(Episode(id: "alternate", season: 2, number: 1)!)) == nil)
        precondition(tryRead(Batch.Store(root: root, namespace: "a", profile: profile, roster: "fixture-roster", viewer: "fixture-viewer", series: season.series).slot(first)) == nil)
        precondition(tryRead(Batch.Store(root: root, namespace: "fixture-a", profile: UUID(), roster: "fixture-roster", viewer: "fixture-viewer", series: season.series).slot(first)) == nil)
        precondition(tryRead(Batch.Store(root: root, namespace: "fixture-a", profile: profile, roster: "fixture-roster", viewer: "fixture-viewer", series: "other").slot(first)) == nil)
        print("PASS review before write, explicit correction, skipped rows, private storage and full playback identity")
        try await playback(root: root, profile: profile, first: first, second: second)
        var duplicateBatch = try Batch.read([one, one], season: season, permits: { true })
        precondition(!duplicateBatch.canSave)
        duplicateBatch.items[1].episode = nil
        precondition(duplicateBatch.canSave)
        let old = try duplicateBatch.stage(in: store, language: "en", replacing: revisions, permits: { true })
        defer { old.discard() }
        do {
            try old.commit(isCurrent: { true })
            preconditionFailure("a stale review replaced a newer choice")
        } catch {}
        precondition(saved.file.source.permitsUse())
        let replacement = try duplicateBatch.stage(in: store, language: "en", replacing: store.revisions(season.episodes),
                                                     permits: { true })
        defer { replacement.discard() }
        try replacement.commit(isCurrent: { true })
        precondition(!saved.file.source.permitsUse() && another.file.source.permitsUse())
        let latest = try firstSlot.load()!
        try firstSlot.remove(replacing: firstSlot.revision)
        precondition(!latest.file.source.permitsUse() && another.file.source.permitsUse())
        DownloadSubtitleFile.reconcileSeason(profile, namespace: "fixture-a", roster: "fixture-roster", viewer: nil, in: root)
        precondition(another.file.source.permitsUse())
        let offline = DownloadSubtitleFile(root: root, namespace: "fixture-a", profile: profile, download: UUID(), media: ["fixture"])
        let draft = try offline.stage(bytes: another.file.source.data, language: "en")
        defer { draft.discard() }
        try offline.commit(draft, replacing: nil, isCurrent: { true })
        DownloadSubtitleFile.reconcileSeason(profile, namespace: "fixture-a", roster: nil, viewer: nil, in: root)
        precondition(!another.file.source.permitsUse() && secondSlot.revision == nil && offline.revision != nil)
        DownloadSubtitleFile.removeProfile(profile, namespace: "fixture-a", in: root)
        precondition(offline.revision == nil)
        precondition(!another.file.source.permitsUse() && secondSlot.revision == nil)
        print("PASS stale replacement, overwrite, single removal and profile purge revoke only matching copies")
        let big = try make("S02E01.big.srt", String(repeating: "a", count: SubtitleTimingContract.VIEWER_FILE_MAX_BYTES + 1))
        let invalidBatch = try Batch.read([big, URL(string: "https://synthetic.invalid/S02E01.srt")!],
                                          season: season, permits: { true })
        precondition(invalidBatch.items.isEmpty && invalidBatch.refused == 2)
        for input in [Array(repeating: one, count: Batch.maxFiles + 1), [one]] {
            do {
                _ = try Batch.read(input, season: season, permits: { input.count > 1 })
                preconditionFailure("over-budget or cancelled read succeeded")
            } catch {}
        }
        var capped = Batch(season: season)
        let block = Data(repeating: 0x30, count: SubtitleTimingContract.VIEWER_FILE_MAX_BYTES)
        for _ in 0..<(Batch.maxBytes / block.count) {
            try capped.append(title: "Transfer", srt: block, episode: nil)
        }
        do {
            try capped.append(title: "Over budget", srt: Data([1]), episode: nil)
            preconditionFailure("cumulative limit was exceeded")
        } catch Batch.Failure.limit {}
        print("PASS per-file and batch limits, non-local sources, cancellation and unsafe file forms")
    }

    private static func playback(root: URL, profile: UUID, first: Episode, second: Episode) async throws {
        let player = SeasonPlayer(), target = PlaybackMutationTarget(profileID: profile)
        let profiles = ProfileStore.shared
        profiles.activeID = profile
        profiles.profiles = [.init(id: profile, isKids: true)]
        func media(_ episode: Episode) -> PlaybackMeta {
            .init(type: "series", libraryId: "synthetic", videoId: episode.id, season: 2, episode: episode.number)
        }
        func access(_ episode: Episode) -> SeasonSubtitleAccess? {
            SeasonSubtitleAccess(player: player, media: media(episode), target: target, root: root)
        }
        precondition(access(first) == nil)
        profiles.profiles[0].isKids = false
        profiles.needsPicker = true
        precondition(access(first) == nil)
        profiles.needsPicker = false
        SceneCareAccess.admitted = false
        precondition(access(first) == nil)
        SceneCareAccess.admitted = true
        let original = access(first)!
        let open = try original.slot.load(permitsUse: { original.permitted })!
        for parent in [false, true] {
            SceneCareAccess.lifetime.retire()
            SceneCareAccess.lifetime = DownloadSubtitleLifetime()
            if parent { SceneCareAccess.roster = "replacement" } else { SceneCareAccess.viewer = "replacement" }
            let replacement = access(first)!
            precondition(!original.permitted && !open.file.source.permitsUse())
            precondition(replacement.slot.url != original.slot.url && replacement.slot.revision == nil)
            SceneCareAccess.viewer = "fixture-viewer"
            SceneCareAccess.roster = "fixture-roster"
        }
        SceneCareAccess.lifetime.retire()
        SceneCareAccess.lifetime = DownloadSubtitleLifetime()
        let accessForDownload = access(first)!
        precondition(accessForDownload.slot == original.slot && !original.viewerCurrent)
        print("PASS verified roster, credential replacement and stale access after a round trip")
        let one = DownloadRecord(ownerAccountID: profile.uuidString.lowercased(), playbackMeta: media(first))
        let two = DownloadRecord(ownerAccountID: profile.uuidString.lowercased(), playbackMeta: media(second))
        var foreign = two
        foreign.ownerAccountID = UUID().uuidString.lowercased()
        var legacy = two
        legacy.ownerUnknown = true
        precondition(accessForDownload.downloadedEpisodes([one, legacy, foreign]) == [first])
        precondition(accessForDownload.downloadedEpisodes([one, two]) == [first, second])
        print("PASS download inventory excludes unverified and other-account copies")
        let native = MPVMetalViewController()
        let old = SeasonSubtitleAccess(player: native, media: media(first), target: target, root: root)!
        let previous = DownloadSubtitleSession(season: old, revision: old.slot.revision!, player: native)
        previous.file = try old.slot.load(permitsUse: { old.permitted })!.file
        precondition(previous.retainedFile(track: 4, on: native) != nil)
        native.load = .init(token: PlayerLoadToken())
        let owner = DownloadSubtitleOwner(capability: old.capability, slot: old.slot)
        let next = DownloadSubtitleSession(owner: owner, revision: old.slot.revision!, player: native, load: native.load.token)
        var active: DownloadSubtitleSession? = next
        previous.onRetire = { retired in if active === retired { active = nil } }
        previous.retire()
        guard previous.file == nil, native.withdrawals == 0, active === next else {
            print("FAIL previous load retained episode captions or withdrew its successor")
            exit(1)
        }
        let av = AVPlayerEngineController()
        let renderer = SeasonSubtitleAccess(player: av, media: media(first), target: target, root: root)!
        let session = DownloadSubtitleSession(season: renderer, revision: renderer.slot.revision!, player: av)
        session.file = try renderer.slot.load(permitsUse: { renderer.permitted })!.file
        av.externalLocalSubtitleID = session.file!.source.identityURL
        precondition(session.retainedFile(track: 5, on: av) != nil)
        active = session
        session.onRetire = { retired in if active === retired { active = nil } }
        session.retire()
        precondition(session.file == nil && av.withdrawals == 1 && !renderer.permitted && active == nil)
        print("PASS retiring private captions clears old bytes without withdrawing a successor")
        let playback = SeasonSubtitlePlayback()
        final class State {
            var active = true
            var selected: [ViewerSubtitleFile.Loaded] = []
            var failed = 0
        }
        let state = State()
        func start(_ episode: Episode, accepts: Bool, explicit: Bool = false) -> Bool {
            let owner = access(episode)!
            return playback.restore(owner, explicit: explicit, current: {
                state.active && owner.owns(player, media: media(episode), target: target)
            }, accepts: { accepts && $0 == "en" }, mount: { saved, _ in state.selected.append(saved.file); return true },
               failed: { state.failed += 1 })
        }
        func until(_ done: () -> Bool) async {
            let deadline = ContinuousClock.now + .seconds(5)
            while !done(), ContinuousClock.now < deadline { await Task.yield() }
            precondition(done())
        }
        precondition(start(first, accepts: true))
        state.active = false
        await until { !playback.isReading }
        precondition(state.selected.isEmpty)
        state.active = true
        player.load = .init(token: PlayerLoadToken())
        precondition(start(first, accepts: false))
        await until { state.failed == 1 }
        precondition(!start(first, accepts: true))
        precondition(start(first, accepts: false, explicit: true))
        await until { state.selected.count == 1 }
        precondition(String(decoding: state.selected[0].source.data, as: UTF8.self).contains("Manual"))
        // A requested re-read must not hide the still-mounted file from a late catalogue veto.
        precondition(start(first, accepts: true, explicit: true))
        precondition(playback.isReading && state.selected[0].source.permitsUse())
        playback.reconcileInventory { _ in nil }
        precondition(!playback.isReading && !state.selected[0].source.permitsUse())
        await Task.yield()
        precondition(state.selected.count == 1)
        print("PASS late catalogue conflict withdraws both the playing copy and its pending replacement")
        precondition(start(first, accepts: true, explicit: true))
        await until { state.selected.count == 2 }
        let prior = state.selected.removeLast()
        let rejected = access(first)!
        precondition(playback.restore(rejected, explicit: true, current: { true }, accepts: { _ in true },
                                       mount: { _, _ in false }, failed: { preconditionFailure() }))
        await until { !playback.isReading }
        precondition(prior.source.permitsUse() && !rejected.permitted)
        precondition(start(first, accepts: true, explicit: true))
        await until { state.selected.count == 2 }
        let replacement = state.selected.removeLast()
        precondition(!prior.source.permitsUse() && replacement.source.permitsUse())
        playback.cancel()
        precondition(!replacement.source.permitsUse())
        print("PASS failed handoff retains its predecessor and successful replacement retires it")
        let before = access(first)!
        precondition(!before.owns(player, media: media(second), target: target))
        player.load.lifetime.retire()
        player.load = .init(token: PlayerLoadToken())
        precondition(!state.selected[0].source.permitsUse() && !before.owns(player, media: media(first), target: target))
        precondition(start(second, accepts: true))
        await until { state.selected.count == 2 }
        precondition(String(decoding: state.selected[1].source.data, as: UTF8.self).contains("Two"))
        CoreBridge.shared.installation.retire()
        CoreBridge.shared.installation = DownloadSubtitleLifetime()
        precondition(!state.selected[1].source.permitsUse())
        precondition(start(first, accepts: true, explicit: true))
        playback.cancel()
        await Task.yield()
        precondition(!playback.isReading && state.selected.count == 2)
        print("PASS asynchronous pick precedence, episode transition, viewer retirement, cancellation and fallback")
    }

    private static func tryRead(_ slot: DownloadSubtitleFile) -> DownloadSubtitleFile.Saved? {
        try? slot.load()
    }
}
