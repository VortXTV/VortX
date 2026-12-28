import Foundation

struct WatchTimeInventory {
    var records: [DownloadRecord]
    var permitsLibrary = true
    var missing = Set<UUID>()
    func isAvailableInReady(_ row: DownloadRecord) async -> Bool { !missing.contains(row.id) }
}

// A synthetic viewer and a replaceable publication, driving the production capture and Ready query.
@MainActor final class ProfileStore {
    static let shared = ProfileStore()
    struct Profile { let id: UUID; var isKids = false }
    var active: Profile? = Profile(id: UUID())
    var activeID: UUID? { active?.id }
    var needsPicker = false
}

@MainActor final class CoreBridge {
    struct Row { let items: [CoreMeta] }
    struct Detail { let meta: CoreMetaItem? }
    var boardRows: [Row] = []
    var metaDetails: Detail?
    var playback: VortxJSON?
    var library: VortxJSON? = .object([:])
    var historyReads = 0
    func captureNativePlaybackReadCapability(_ owner: PlaybackMutationTarget) -> PlaybackMutationTarget? {
        owner.stillOwnsCurrentContext(core: self) ? owner : nil
    }
    func historyFileSnapshot(for owner: PlaybackMutationTarget) -> (playback: VortxJSON, library: VortxJSON)? {
        historyReads += 1
        guard owner.stillOwnsCurrentContext(core: self), let playback = nativePlaybackSnapshot(),
              let library else { return nil }
        return (playback, library)
    }
    var generation = UUID()
    var retireOnRead = false
    var reads = 0
    func nativePlaybackSnapshot() -> VortxJSON? {
        reads += 1
        if retireOnRead { generation = UUID() }
        return playback
    }
}

enum PlaybackMutationTarget: Equatable {
    struct Binding: Equatable { let profileID: UUID; let generation: UUID }
    case native(Binding?)
    @MainActor static func capture(core: CoreBridge) -> Self {
        .native(ProfileStore.shared.active.map { .init(profileID: $0.id, generation: core.generation) })
    }
    @MainActor func stillOwnsCurrentContext(core: CoreBridge) -> Bool { self == .capture(core: core) }
}

@MainActor final class DownloadStore {
    var records: [DownloadRecord] = []
    var permitsLibrary: Bool {
        DownloadLibraryAccess.permits(isKids: ProfileStore.shared.active?.isKids,
                                      needsPicker: ProfileStore.shared.needsPicker)
    }
}

@MainActor final class MacDownloadLocations {
    static let shared = MacDownloadLocations()
    var volumeRevision = 0
}

@main enum AppleWatchTimeTests {
    static func row(_ title: String, _ video: String, _ duration: UInt64, _ offset: UInt64,
                    type: String = "movie", watched: Bool = false) -> VortxJSON {
        .object(["metaId": .string(title), "videoId": .string(video), "type": .string(type),
                 "offsetMs": .unsigned(offset), "durationMs": .unsigned(duration), "watched": .bool(watched)])
    }

    static func state(_ current: [VortxJSON], history: [VortxJSON] = [],
                      points: [String: VortxJSON] = [:]) -> VortxJSON {
        .object(["continueWatching": .array(current), "history": .array(history), "resumeById": .object(points)])
    }

    static func download(_ title: String, video: String? = nil, episode: Int? = nil,
                         state: DownloadState = .completed) -> DownloadRecord {
        .init(contentId: title, videoId: video ?? title, type: episode == nil ? "movie" : "series",
              name: title, poster: nil, season: episode == nil ? nil : 1, episode: episode,
              sourceName: nil, qualityText: nil, isTorrent: false, headers: nil, remoteURL: "",
              localFilename: "fixture.mp4", bytesTotal: 10, bytesDone: 10, state: state)
    }

    static func preview(_ title: String, _ runtime: String, type: String = "movie") throws -> CoreMeta {
        let data = try JSONSerialization.data(withJSONObject: [
            "id": title, "type": type, "name": title, "links": [["category": "runtime", "name": runtime]]
        ])
        return try JSONDecoder().decode(CoreMeta.self, from: data)
    }

    @MainActor static func main() async throws {
        try testTrip()
        let movie = row("film", "film", 7_200_000, 5_400_000)
        let episode = row("film", "film:1:2", 3_600_000, 1_799_999, type: "series")
        let done = row("film", "film:1:1", 2_100_000, 0, type: "series", watched: true)
        let stateA = state([movie, episode], history: [done])
        let plan = WatchTimePlan(playback: stateA,
            previews: try [preview("unplayed", "1h 30m"), preview("bad", "99999999999999999999 hours"),
                           preview("garbage", "5 seconds"), preview("show", "22 min", type: "series")])
        let titles = [("mystery", "movie"), ("film", "series"), ("film", "movie"),
                      ("show", "series"), ("unplayed", "movie")]
        precondition(FinishWithin.allCases.map(\.rawValue) == [0, 30, 60, 120])
        let off = plan.library(titles, limit: .off, key: { $0 })
        precondition(off.matches.map(\.0) == titles.map(\.0) && off.unknown.isEmpty)
        let half = plan.library(titles, limit: .halfHour, key: { $0 })
        precondition(half.matches.map(\.1) == ["movie"] && half.unknown.map(\.0) == ["mystery", "show"])
        let hour = plan.library(titles, limit: .hour, key: { $0 })
        precondition(hour.matches.map(\.1) == ["series", "movie"])
        precondition(plan.library(titles, limit: .twoHours, key: { $0 }).matches.count == 3)
        precondition(plan.library(Array(titles.dropFirst(3)), limit: .hour, key: { $0 }).matches.isEmpty)
        precondition(plan.library([("bad", "movie"), ("garbage", "movie")], limit: .hour, key: { $0 }).unknown.count == 2)
        let fresh = WatchTimePlan(playback: state([]))
        precondition(fresh.library(titles, limit: .hour, key: { $0 }).unknown.count == titles.count)
        let retired = WatchTimePlan(playback: nil, previews: [try preview("film", "10 min")])
        precondition(retired.library(titles, limit: .hour, key: { $0 }).unknown.count == titles.count)
        print("PASS Library filter boundaries, units, original order, admitted rows, unknowns and retired viewer")

        let reset = WatchTimePlan(playback: state([movie], points: ["film": .null]))
        precondition(reset.library(titles, limit: .halfHour, key: { $0 }).matches.isEmpty)
        let replay = WatchTimePlan(playback: state([movie], history: [row("film", "film", 7_200_000, 0, watched: true)]))
        precondition(replay.library(titles, limit: .halfHour, key: { $0 }).matches.count == 1)
        let finished = WatchTimePlan(playback: state([], history: [row("film", "film", 7_200_000, 7_000_000, watched: true)]))
        precondition(finished.library(titles, limit: .halfHour, key: { $0 }).matches.isEmpty)
        let invalid = WatchTimePlan(playback: state([row("bad", "bad", .max, 1), row("empty", "empty", 0, 0),
                                                    row("mix", "mix:1:2", 10, 5), row("show", "show", 10, 5, type: "series")]))
        let bad = [("bad", "movie"), ("empty", "movie"), ("mix", "movie"), ("show", "series")]
        precondition(invalid.library(bad, limit: .twoHours, key: { $0 }).unknown.count == bad.count)
        print("PASS Exact playback units, completion, reset, rewatch and invalid duration handling")

        let first = download("film", video: "film:1:1", episode: 1)
        let second = download("film", video: "film:1:2", episode: 2)
        let third = download("film", video: "film:1:3", episode: 3)
        let film = download("film"), unavailable = download("unplayed")
        let active = download("progress", state: .downloading), failed = download("failed", state: .failed)
        let items = [film, third, second, first, unavailable, active, failed]
        var inventory = WatchTimeInventory(records: items, missing: [unavailable.id])
        let ready = await inventory.readyDownloads()
        let unchecked = plan.offline(ready: ready, serverCount: 1, checked: false)
        precondition(!unchecked.checked && unchecked.unknownCount == 0 && unchecked.readyIDs.isEmpty)
        let offline = plan.offline(ready: ready, serverCount: 1)
        precondition(offline.knownMS == 1_800_000 + 1_800_001 + 2_100_000 && offline.unknownCount == 2)
        precondition(offline.remaining[first.id] == 2_100_000 && offline.remaining[second.id] == 1_800_001)
        precondition(offline.remaining[third.id] == nil && offline.remaining[unavailable.id] == nil)
        let all = inventory.groupedDownloads()
        let filtered = offline.groups(all, limit: .halfHour)
        precondition(filtered.flatMap(\.records).map(\.id) == [film, third, unavailable, active, failed].map(\.id))
        precondition(offline.groups(ready, limit: .halfHour).flatMap(\.records).map(\.id) == [film.id, third.id])
        precondition(offline.groups(all, limit: .off).flatMap(\.records) == all.flatMap(\.records))
        let other = download("film", video: "other"), mismatch = download("film", video: "film:1:2", episode: 7)
        inventory.records = [third, other, mismatch]
        let edited = plan.offline(ready: await inventory.readyDownloads(), serverCount: 0)
        precondition(edited.knownMS == 0 && edited.unknownCount == 3)
        inventory.permitsLibrary = DownloadLibraryAccess.permits(isKids: true, needsPicker: false)
        let kids = plan.offline(ready: await inventory.readyDownloads(), serverCount: 0)
        precondition(kids.remaining.isEmpty && kids.unknownCount == 0 && kids.groups(inventory.groupedDownloads(), limit: .off).isEmpty)
        precondition(!DownloadLibraryAccess.permits(isKids: false, needsPicker: true))
        print("PASS Ready-only, exact episodes, physical availability, transfers, deletion, unknown editions and Kids")

        let profiles = ProfileStore.shared, core = CoreBridge(), store = DownloadStore()
        store.records = [first, active]
        core.playback = stateA
        func query() -> DownloadTimeQuery {
            .init(core: core, profiles: profiles, store: store, active: true)
        }
        let original = query()
        store.records[1].bytesDone = 15
        precondition(query() == original && original.completed == [first])
        store.records.removeFirst()
        precondition(query() != original)
        store.records = [first, active]
        profiles.active?.isKids = true
        precondition(!query().enabled && query().completed.isEmpty)
        profiles.active?.isKids = false
        profiles.needsPicker = true
        precondition(!query().enabled)
        func admitted(_ enabled: Bool = true) -> Int {
            WatchTimePlan.current(core: core, profiles: profiles, enabled: enabled)
                .library(titles, limit: .halfHour, key: { $0 }).matches.count
        }
        precondition(admitted() == 0 && core.reads == 0)
        profiles.needsPicker = false
        precondition(admitted(false) == 0 && core.reads == 0)
        precondition(admitted() == 1 && core.reads == 1)
        core.retireOnRead = true
        precondition(admitted() == 0 && query() != original)
        core.retireOnRead = false
        core.playback = state([])
        precondition(admitted() == 0)
        profiles.active = nil
        precondition(!query().enabled && admitted() == 0)
        print("PASS One current viewer read, profile retirement during capture, Kids, picker and live query mutations")

        let duplicateUnit = WatchTimePlan(playback: state([episode, row("film", "film:1:1", 2_100_000, 500_000, type: "series")],
                                                          history: [done]))
        let secondCopy = download("film", video: "film:1:1", episode: 1)
        let duplicated = WatchTimeInventory(records: [first, secondCopy])
        let unique = duplicateUnit.offline(ready: await duplicated.readyDownloads(), serverCount: 0)
        precondition(unique.remaining[first.id] == 1_600_000 && unique.remaining[secondCopy.id] == 1_600_000)
        precondition(unique.knownMS == 1_600_000)
        let colon = WatchTimePlan(playback: state([]), detail: CoreMetaItem(id: "film", type: "movie", runtime: "1:25:30"))
        precondition(colon.library(titles, limit: .twoHours, key: { $0 }).matches.count == 1)
        let disagreement = WatchTimePlan(playback: state([movie], points: ["film": .object([
            "offsetMs": .integer(5_400_000), "durationMs": .integer(8_000_000)])]))
        precondition(disagreement.library(titles, limit: .halfHour, key: { $0 }).matches.isEmpty)
        let partial = WatchTimePlan(playback: state([row("film", "film", 0, 3_600_000)],
            history: [row("film", "film", 7_200_000, 0, watched: true)]),
            previews: [try preview("film", "90 min")])
        precondition(partial.library(titles, limit: .halfHour, key: { $0 }).matches.count == 1,
                     "older historical durations cannot discard a live position and resident runtime")
        print("PASS Distinct copies, simultaneous episode rewatch, clock runtime and conflicting point")

        // A series can have multiple resumable downloads even though only one is current.
        let resume: VortxJSON = .object(["durationMs": .integer(5_400_000), "offsetMs": .integer(4_200_000),
                                         "updatedAt": .integer(100)])
        let standalone = download("standalone")
        let saved = [("standalone", "movie"), ("film", "series")]
        let resident = [try preview("standalone", "90 min")]
        let retainedState = state([episode], points: ["standalone": resume, "film:1:1": resume])
        let orphan = WatchTimePlan(playback: retainedState, previews: resident)
        let admittedMovies = orphan.library(saved, limit: .halfHour, key: { $0 })
        let copies = await WatchTimeInventory(records: [standalone, first, second]).readyDownloads()
        let times = orphan.offline(ready: copies, serverCount: 0)
        precondition(admittedMovies.matches.map(\.0) == ["standalone"] && admittedMovies.unknown.isEmpty,
                     "The admitted movie has 20 minutes left, and the current episode is still over 30 minutes")
        precondition(times.remaining[standalone.id] == 1_200_000 && times.remaining[first.id] == 1_200_000)
        precondition(times.remaining[second.id] == 1_800_001 && times.knownMS == 4_200_001)
        print("PASS Retained movie and sibling episode points are timed independently of the current episode")

        let playhead: VortxJSON = .object(["offsetMs": .integer(4_200_000), "updatedAt": .integer(100)])
        let opaque = download("film", video: "opaque", episode: 5)
        let unbound = download("film", video: "unbound", episode: 6)
        let otherShow = download("different", video: "opaque", episode: 5)
        let knownContext: VortxJSON = .object(["metaId": .string("film"), "videoId": .string("opaque"),
                                              "durationMs": .integer(5_400_000), "updatedAt": .integer(100)])
        let contextual = state([], points: ["standalone": playhead, "opaque": playhead, "unbound": resume])
        let records = await WatchTimeInventory(records: [standalone, opaque, unbound, otherShow]).readyDownloads()
        let contexts: VortxJSON = .object(["opaque": knownContext])
        let scoped = WatchTimePlan(playback: contextual, library: .object(["watchContexts": contexts]), previews: resident)
        let scopedOffline = scoped.offline(ready: records, serverCount: 0)
        precondition(scopedOffline.remaining[opaque.id] == 1_200_000 && scopedOffline.remaining[standalone.id] == 1_200_000)
        precondition(scopedOffline.unknownCount == 2 && scopedOffline.knownMS == 2_400_000)
        precondition(scoped.library([("film", "series")], limit: .hour, key: { $0 }).unknown.count == 1)
        for (key, event) in [("film", "removed_at"), ("opaque", "reset_at"), ("opaque", "watched_at")] {
            let stop: VortxJSON = .object([event: .integer(100)])
            let clock: VortxJSON = .object(["watchContexts": contexts, "watchLog": .object([key: stop, "standalone": stop])])
            let stopped = WatchTimePlan(playback: contextual, library: clock, previews: resident)
            let result = stopped.offline(ready: records, serverCount: 0)
            precondition(result.remaining[opaque.id] == nil && result.remaining[standalone.id] == 5_400_000)
        }
        for badPoint in [VortxJSON.object(["offsetMs": .integer(4_200_000)]),
                         .object(["offsetMs": .integer(5_500_000), "updatedAt": .integer(100)]),
                         .object(["offsetMs": .integer(4_200_000), "updatedAt": .unsigned(.max)]),
                         .object(["offsetMs": .integer(4_200_000), "updatedAt": .integer(100), "durationMs": .integer(-1)]),
                         .object(["offsetMs": .integer(4_200_000), "updatedAt": .integer(100), "metaId": .string("other")])] {
            let bad = WatchTimePlan(playback: state([], points: ["standalone": badPoint]), previews: resident)
            precondition(bad.library([saved[0]], limit: .hour, key: { $0 }).unknown.count == 1)
        }
        for badLibrary in [
            VortxJSON.object(["watchContexts": .object(["standalone": knownContext])]),
            .object(["items": .array([.object(["kind": .string("standard"), "id": .string("standalone"),
                                              "type": .string("series")])])]),
            .object(["watchLog": .object(["standalone": .object(["reset_at": .integer(-1)])])]),
            .object(["watchLog": .object(["standalone": .object(["resume_at": .integer(101)])])]),
            .object(["watchLog": .object(["standalone": .object(["resume_at": .integer(100), "resume_ms": .integer(1)])])])
        ] {
            let bad = WatchTimePlan(playback: retainedState, library: badLibrary, previews: resident)
            precondition(bad.library([saved[0]], limit: .hour, key: { $0 }).unknown.count == 1,
                         "A conflicting context or clock cannot validate a playhead or a full-length estimate")
        }
        let ambiguous = WatchTimePlan(playback: state([episode], points: ["film": resume]),
                                      previews: [try preview("film", "90 min")])
        precondition(ambiguous.library([("film", "movie")], limit: .hour, key: { $0 }).unknown.count == 1)
        profiles.active = .init(id: UUID())
        core.playback = retainedState
        core.boardRows = [.init(items: resident)]
        core.library = .object(["watchLog": .object(["standalone": .object(["reset_at": .integer(101)])])])
        func retainedMovie() -> UInt64? {
            WatchTimePlan.current(core: core, profiles: profiles).offline(ready: copies, serverCount: 0)
                .remaining[standalone.id]
        }
        precondition(retainedMovie() == 5_400_000)
        core.library = .object(["watchLog": .object(["standalone": .object(["reset_at": .integer(99)])])])
        precondition(retainedMovie() == 1_200_000)
        let previouslyRead = core.historyReads
        profiles.active?.isKids = true
        precondition(retainedMovie() == nil && core.historyReads == previouslyRead)
        print("PASS Profile-scoped clocks, reset, removal, completion, opaque identity and unverified retained points")

        let ios = try String(contentsOfFile: "app/SourcesiOS/iOSRootView.swift", encoding: .utf8)
        let tv = try String(contentsOfFile: "app/SourcesTV/LibraryView.swift", encoding: .utf8)
        let tvDownloads = try String(contentsOfFile: "app/SourcesTV/TVDownloadsView.swift", encoding: .utf8)
        for ui in [ios, tv] {
            precondition(ui.contains("FinishWithinBar(") && ui.contains("limit: finishWithin") &&
                         ui.contains("of: finishWithin)") && ui.contains("finishWithin = .off"))
        }
        for ui in [ios, tvDownloads] {
            precondition(ui.contains("await store.readyDownloads()") && ui.contains("DownloadTimeSummary(") &&
                         ui.contains("offline.groups(") && ui.contains("readyFor == query"))
            precondition(ui.contains(".task(id: query) {\n            guard !Task.isCancelled else { return }"),
                         "a retired task must never clear the current viewer’s Ready result")
        }
        let controls = try String(contentsOfFile: "app/SourcesShared/WatchTimeControls.swift", encoding: .utf8)
        precondition(controls.contains("Unavailable offline") && controls.contains("record.state == .completed"),
                     "a missing completed copy remains removable and is not marked playable")
        precondition(controls.contains("if checking || !offline.readyIDs.isEmpty || limit != .off"),
                     "a live ready-list refresh cannot take away the focused time control")
        precondition(controls.contains("No timed titles fit.") && controls.contains("Finished videos use their full runtime."))
        precondition(tv.contains("ForEach(items, id: \\.libraryIdentity)"))
        precondition(ios.contains("if readyViewerIsCurrent {") && ios.contains("readyRetired = true"))
        print("PASS Shared Library and Downloads wiring on both Apple view families")
    }
}
