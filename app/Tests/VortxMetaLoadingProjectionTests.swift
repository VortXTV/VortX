import Foundation

enum VortxMetaLoadingProjectionTests {
    static func expect(_ condition: @autoclosure () -> Bool, _ message: String) {
        if !condition() { fatalError(message) }
    }
    static func replacing(_ value: VortxJSON, _ key: String, _ replacement: VortxJSON) -> VortxJSON {
        guard case .object(var fields) = value else { fatalError("object fixture required") }
        fields[key] = replacement; return .object(fields)
    }
    static func run() {
        let metaPath: VortxJSON = .object(["resource": .string("meta"), "type": .string("series"),
            "id": .string("title"), "extra": .array([])])
        func request(_ base: String, path: VortxJSON? = nil) -> VortxJSON {
            .object(["base": .string(base), "path": path ?? metaPath])
        }
        func row(_ base: String, _ content: VortxJSON, path: VortxJSON? = nil) -> VortxJSON {
            .object(["request": request(base, path: path), "content": content,
                     "rowExtension": .string("new-row-extension")])
        }
        let metadata: VortxJSON = .object(["id": .string("title"), "type": .string("series"),
            "name": .string("Title"), "videos": .array([.object(["id": .string("episode-two"),
                "season": .integer(1), "episode": .integer(2), "providerExtension": .unsigned(UInt64.max)])]),
            "unknownProviderObject": .object(["nested": .array([.null, .bool(true), .integer(7)])])])
        let ready: VortxJSON = .object(["type": .string("Ready"), "content": metadata,
                                     "contentExtension": .string("unchanged")])
        let loading: VortxJSON = .object(["type": .string("Loading")])
        let error: VortxJSON = .object(["type": .string("Err"), "content": .object(["code": .string("network")])])
        func projection(_ rows: [VortxJSON], episode: String, meta: VortxJSON? = nil,
                        streams: [VortxJSON] = []) -> VortxJSON {
            .object(["selected": .object(["metaPath": meta ?? metaPath, "streamPath": .object([
                "resource": .string("stream"), "type": .string("series"), "id": .string(episode), "extra": .array([])])]),
                "metaItems": .array(rows), "streams": .array(streams), "metaStreams": .array([]),
                "projectionExtension": .string("new-projection-extension")])
        }
        let oldStream: VortxJSON = .object(["old": .string("episode-one-source")])
        let old = replacing(projection([row("addon-a", ready), row("addon-b", error)],
            episode: "episode-one", streams: [oldStream]), "metaStreams", .array([oldStream]))
        let newStreamPath = replacing(replacing(metaPath, "resource", .string("stream")), "id", .string("episode-two"))
        let pendingStream = row("addon-a", loading, path: newStreamPath)
        let initial = projection([row("addon-a", loading), row("addon-b", loading)],
            episode: "episode-two", streams: [pendingStream])
        func carry(_ next: VortxJSON, previous: VortxJSON? = nil, current: Bool = true) -> VortxJSON {
            VortxMetaLoadingProjection.retainingReadyMetadata(previous: previous ?? old, incoming: next, ownerIsCurrent: current)
        }
        let carried = carry(initial)
        expect(carried["metaItems"]?.array?.first?["retainedWhileLoading"] == ready, "same resource retains exact Ready JSON for display")
        expect(carried["metaItems"]?.array?.first?["content"] == loading, "raw current request remains Loading")
        expect(carried["metaItems"]?.array?.last?["content"] == loading, "old Error never retained")
        expect(carried["selected"] == initial["selected"], "new episode owns selection")
        expect(carried["streams"] == initial["streams"] && carried["metaStreams"] == initial["metaStreams"], "no old stream source survives")
        expect(carried["projectionExtension"] == initial["projectionExtension"] &&
            carried["metaItems"]?.array?.first?["rowExtension"] == .string("new-row-extension"), "incoming unknown fields preserved")
        expect(carry(initial) == carried, "session initial Loading update also carries")
        expect(carry(initial, previous: carried) == carried, "consecutive same-owner episode request keeps display without claiming readiness")
        let streamReady = replacing(pendingStream, "content", .object(["type": .string("Ready"),
            "content": .array([.object(["url": .string("https://synthetic.invalid/new-episode")])])]))
        let partial = replacing(initial, "streams", .array([streamReady]))
        expect(carry(partial)["metaItems"] == carried["metaItems"] && carry(partial)["streams"] == partial["streams"],
            "stream-first onUpdate keeps metadata while publishing only new streams")
        let fresh = replacing(ready, "content", replacing(metadata, "name", .string("Changed title")))
        let displayed = try! carried.decode(CoreMetaDetails.self)
        expect(displayed.meta?.id == "title" && displayed.meta?.videos?.first?.id == "episode-two", "actual detail model retains display metadata")
        expect(displayed.appleCWTerminalFullMeta(for: "title") == nil && displayed.metaResolution(for: "title") == .pending,
            "display metadata never certifies a current terminal response")
        let streamsFirst = try! carry(partial).decode(CoreMetaDetails.self)
        expect(streamsFirst.appleCWTerminalFullMeta(for: "title", streamID: "episode-two") == nil,
            "fresh stream response cannot promote retained display metadata to terminal")
        let alias = replacing(ready, "content", replacing(metadata, "id", .string("provider-alias")))
        let secondaryAlias = projection([row("addon-a", ready), row("addon-b", alias), row("addon-c", error)],
                                        episode: "episode-two")
        let resume = try! secondaryAlias.decode(CoreMetaDetails.self)
        expect(resume.appleCWResumeMeta(for: "title")?.id == "title"
            && resume.appleCWTerminalFullMeta(for: "title") == nil,
            "secondary title alias cannot veto the exact episode or certify title completion")
        let inline = row("addon-b", .object(["type": .string("Ready"), "content": .array([.object([:])])]),
                         path: newStreamPath)
        let conflict = replacing(secondaryAlias, "metaStreams", .array([inline]))
        expect(try! conflict.decode(CoreMetaDetails.self).appleCWResumeMeta(for: "title") == nil,
               "a mismatched title cannot introduce embedded streams")
        for denied in [
            carried, projection([row("addon-a", alias), row("addon-b", ready)], episode: "episode-two"),
            projection([row("addon-a", ready), row("addon-b", loading)], episode: "episode-two"),
            projection([row("addon-a", ready), row("addon-b", .null)], episode: "episode-two"),
            projection([row("addon-a", ready), row("addon-b", alias, path: newStreamPath)], episode: "episode-two")
        ] {
            expect(try! denied.decode(CoreMetaDetails.self).appleCWResumeMeta(for: "title") == nil,
                   "retain exact preferred title, request and settlement fences when resuming")
        }
        // A movie press plays from the first exact answer. One slow add-on used to hold it back.
        let moviePath = replacing(metaPath, "type", .string("movie"))
        func movie(_ name: String, id: String = "title", video: String? = nil, live: Bool = false) -> VortxJSON {
            var fields: [String: VortxJSON] = ["id": .string(id), "type": .string("movie"), "name": .string(name)]
            if let video { fields["behaviorHints"] = .object(["defaultVideoId": .string(video)]) }
            return .object(["type": .string("Ready"), "content": .object(fields)])
        }
        func film(_ rows: [VortxJSON], inline: [VortxJSON] = [], requested: String = "title") -> CoreMetaItem? {
            let frame = replacing(projection(rows, episode: "title", meta: moviePath), "metaStreams", .array(inline))
            return try! frame.decode(CoreMetaDetails.self).appleCWMovieMeta(for: requested)
        }
        let answered = row("addon-a", movie("Film"), path: moviePath)
        let slow = row("addon-b", loading, path: moviePath), renamed = row("addon-b", movie("Le Film", video: "title"), path: moviePath)
        expect(film([answered, slow])?.name == "Film" && film([slow, answered])?.name == "Film"
            && film([answered, row("addon-b", error, path: moviePath)])?.name == "Film",
            "a movie press does not wait for the slowest add-on")
        expect(film([slow]) == nil && film([row("addon-a", error, path: moviePath)]) == nil
            && film([answered], requested: "other") == nil && film([row("addon-a", ready)]) == nil
            && film([row("addon-a", movie("Film", id: "other"), path: moviePath)]) == nil,
            "no answer, another title or a series is never played as the movie")
        let strange = row("addon-b", movie("Other", id: "other"), path: moviePath)
        let embedded = row("addon-b", .object(["type": .string("Ready"), "content": .array([.object([:])])]), path: moviePath)
        expect(film([answered, strange])?.name == "Film" && film([answered, strange], inline: [embedded]) == nil,
            "a mismatched title cannot introduce embedded movie streams")
        let firstName = film([answered, slow])!, laterName = film([renamed])!
        expect(CoreMetaDetails.isSameCWTitle(laterName, as: firstName), "a later add-on may word the same movie differently")
        expect(!CoreMetaDetails.isSameCWTitle(film([row("addon-a", movie("Film", video: "another-video"), path: moviePath)]), as: firstName)
            && !CoreMetaDetails.isSameCWTitle(resume.advisoryMetadata, as: firstName)
            && !CoreMetaDetails.isSameCWTitle(nil, as: firstName),
            "another file or another kind of title still ends the press")
        // The foreground queue press needs a verified episode, never a full-series completion proof.
        func press(_ rows: [VortxJSON], anchor: String = "episode-two",
                   intent: CoreMetaDetails.CWPlayIntent = .current) -> [CoreVideo] {
            let frame = try! projection(rows, episode: "episode-two").decode(CoreMetaDetails.self)
            return frame.appleCWPlayEpisodes(for: "title", anchor: anchor, intent: intent)
        }
        let shell = replacing(ready, "content", replacing(metadata, "videos", .array([])))
        func episode(_ id: String, _ season: Int64, _ number: Int64) -> VortxJSON {
            .object(["id": .string(id), "season": .integer(season), "episode": .integer(number)])
        }
        let special = replacing(episode("bonus", 0, 1), "isSpecial", .bool(true))
        let first = episode("episode-one", 1, 1), second = episode("episode-two", 1, 2)
        let future = replacing(episode("episode-three", 1, 3), "isReleased", .bool(false))
        func mixed(_ chosen: VortxJSON, shell envelope: VortxJSON, hidden: Bool = false) -> [CoreVideo] {
            let listing = replacing(metadata, "videos", .array([future, chosen, first, special]))
            let source = replacing(ready, "content", hidden ? replacing(listing, "hidden", .bool(true)) : listing)
            return press([row("addon-a", envelope), row("addon-b", source)], anchor: "episode-one")
        }
        let series = mixed(second, shell: shell)
        expect(series.map(\.id) == ["bonus", "episode-one", "episode-two", "episode-three"],
               "an unrelated special or future episode cannot erase the released successor")
        let upNext = AppleCWCard(id: "title", type: "series", videoID: "episode-one", seconds: 0, upNext: true)
        func successor(_ videos: [CoreVideo], watched: Set<String> = []) -> String? {
            guard let inventory = EpisodePlaybackIdentity.appleCWSeriesInventory(from: videos, authority: .launch) else { return nil }
            let unavailable = Set(videos.filter { !$0.permitsCWPlayback(in: "title") }.map(\.id))
            return upNext.target(in: inventory.ordered, unavailable: unavailable, watched: watched)?.id
        }
        expect(successor(series) == "episode-two" && successor(series, watched: ["episode-two"]) == nil,
               "only the exact available successor may play automatically")
        func listing(_ episodes: [VortxJSON]) -> VortxJSON {
            replacing(ready, "content", replacing(metadata, "videos", .array(episodes)))
        }
        let extra: VortxJSON = .object(["id": .string("unnumbered-bonus")])
        let withBonus = row("addon-a", listing([first, extra, second]))
        let resumeRows = press([withBonus, row("addon-b", loading)], intent: .resume)
        expect(resumeRows.map(\.id) == ["episode-two"] && resumeRows[0].permitsCWPlayback(in: "title"),
               "a positive offset resumes only its exact verified row despite an unrelated unnumbered extra")
        expect(press([withBonus], intent: .resume).map(\.id) == ["episode-two"] &&
               successor(press([withBonus], anchor: "episode-one", intent: .advance(watched: []))) == nil,
               "a settled positive resume cannot turn an incomplete listing into a successor proof")
        for invalid in [[extra, first], [extra, second, second], [extra, second, episode("alternate", 1, 2)],
                        [second, replacing(extra, "id", .string("episode-two"))]] {
            expect(press([row("addon-a", listing(invalid))], intent: .resume).isEmpty,
                   "an absent or ambiguous resume identity is never guessed")
        }
        let deniedResume = press([row("addon-a", listing([extra, replacing(second, "hidden", .bool(true))]))],
                                 intent: .resume)
        expect(deniedResume.first?.permitsCWPlayback(in: "title") == false,
               "isolating the saved episode cannot lift its provider restriction")

        let nextSeason = episode("next-season", 2, 1)
        func advance(_ primary: [VortxJSON], _ donor: VortxJSON, watched: Set<String> = []) -> [CoreVideo] {
            press([row("addon-a", listing(primary)), row("addon-b", donor)],
                  anchor: "episode-one", intent: .advance(watched: watched))
        }
        let complete = listing([first, second, nextSeason])
        expect(advance([first], loading).isEmpty && advance([first, nextSeason], loading).isEmpty
            && advance([first, second, nextSeason], loading, watched: ["episode-two"]).isEmpty,
            "wait for a donor at the end, at rollover or after contiguous watched episodes")
        expect(successor(advance([first, second], loading)) == "episode-two",
               "a confirmed same-season successor starts without waiting for an unrelated reply")
        expect(successor(advance([first], complete)) == "episode-two"
            && successor(advance([first, nextSeason], complete)) == "episode-two"
            && successor(advance([first, nextSeason], error)) == "next-season",
            "a verified whole listing fills the gap before crossing seasons")
        let titled = advance([replacing(first, "title", .string("Original"))],
                             listing([first, replacing(second, "title", .string("Spoiler"))]))
        expect(titled.map(\.title) == ["Original", nil], "keep preferred details and suppress borrowed descriptions")
        expect(successor(advance([first, nextSeason], listing([first, future, nextSeason]))) == nil &&
               successor(advance([first, nextSeason],
                                 listing([first, replacing(second, "isReleased", .bool(false)), nextSeason]))) == nil,
               "never skip an unreleased row or a missing number")
        for conflicting in [[first, second], [first, second, episode("other", 2, 1)],
                            [episode("episode-one", 1, 3), second, nextSeason],
                            [first, second, second, nextSeason],
                            [replacing(first, "hidden", .bool(true)), second, nextSeason]] {
            expect(advance([first, nextSeason], listing(conflicting)).isEmpty,
                   "a partial, contradictory or veto-changing donor cannot replace the preferred timeline")
        }
        expect(press([row("addon-a", listing([first])), row("addon-b", complete),
                      row("addon-c", listing([first, episode("other-two", 1, 2), nextSeason]))],
                     anchor: "episode-one", intent: .advance(watched: [])).isEmpty,
               "two competing extensions cannot choose a successor")
        for key in ["hidden", "blocked", "isPrivate", "withdrawn", "isSpecial"] {
            expect(successor(mixed(replacing(second, key, .bool(true)), shell: shell)) == nil,
                   "the selected episode retains its provider veto")
        }
        let hiddenShell = replacing(shell, "content", replacing(replacing(metadata, "videos", .array([])), "hidden", .bool(true)))
        expect(mixed(second, shell: hiddenShell).isEmpty && mixed(second, shell: shell, hidden: true).isEmpty,
               "a title restriction on either provider must survive the join")
        let delayed = projection([row("addon-a", ready), row("addon-b", loading)], episode: "episode-two")
        let current = try! delayed.decode(CoreMetaDetails.self)
        expect(!current.appleCWLookupSettled(type: "series", id: "title", videoID: "episode-two"),
               "a pending metadata provider cannot finish a lookup")
        let settledShell = try! projection([row("addon-a", shell), row("addon-b", error)],
                                           episode: "episode-two").decode(CoreMetaDetails.self)
        expect(settledShell.appleCWLookupSettled(type: "series", id: "title", videoID: "episode-two")
            && !settledShell.appleCWLookupSettled(type: "series", id: "title", videoID: nil)
            && !settledShell.appleCWLookupSettled(type: "series", id: "other", videoID: "episode-two")
            && !settledShell.appleCWLookupSettled(type: "series", id: "title", videoID: "episode-one"),
               "only this lookup may stop waiting after all metadata replies")
        expect(current.appleCWTerminalFullMeta(for: "title") == nil
            && current.appleCWPlayEpisodes(for: "title", anchor: "episode-two").first?.id == "episode-two",
            "a slower lower-priority provider cannot block a confirmed episode or authorise completion")
        expect(resume.appleCWPlayEpisodes(for: "title", anchor: "episode-two").count == 1,
               "a secondary alias without embedded streams cannot veto an exact Up Next inventory")
        expect(press([row("addon-a", shell), row("addon-b", ready)]).first?.id == "episode-two",
               "an empty title-only card may use one unambiguous exact listing for this press")
        expect(press([row("addon-a", shell), row("addon-b", ready)], anchor: "episode-three").isEmpty,
               "the donor must include the exact history episode")
        expect(press([row("addon-a", loading), row("addon-b", ready)]).isEmpty,
               "never skip a pending higher-ranked response")
        expect(press([row("addon-a", alias), row("addon-b", ready)]).isEmpty,
               "a mismatched preferred title cannot borrow the listing")
        expect(press([row("addon-a", shell), row("addon-b", alias)]).isEmpty,
               "a different title cannot fill the preferred shell")
        expect(try! conflict.decode(CoreMetaDetails.self).appleCWPlayEpisodes(for: "title", anchor: "episode-two").isEmpty,
               "a conflicting row is not allowed to supply embedded streams")
        expect(displayed.appleCWPlayEpisodes(for: "title", anchor: "episode-two").isEmpty,
               "never borrow retained display metadata for navigation")
        let variant = replacing(ready, "content", replacing(metadata, "videos", .array([.object([
            "id": .string("episode-two"), "season": .integer(3), "episode": .integer(4)])])))
        expect(press([row("addon-a", shell), row("addon-b", ready), row("addon-c", variant)]).isEmpty,
               "competing supplemental timelines cannot agree by id alone")
        expect(press([row("addon-a", ready), row("addon-b", variant)], anchor: "episode-three").isEmpty,
               "never replace a nonempty preferred inventory with an alternate series")
        let freshProjection = replacing(initial, "metaItems", .array([row("addon-a", fresh), row("addon-b", error)]))
        let refreshed = try! carry(freshProjection).decode(CoreMetaDetails.self)
        expect(refreshed.meta?.name == "Changed title" && refreshed.appleCWTerminalFullMeta(for: "title")?.name == "Changed title"
            && refreshed.metaResolution(for: "title") == .ready, "fresh terminal metadata replaces display envelope and resolves")
        expect(refreshed.appleCWTerminalFullMeta(for: "title", streamID: "episode-two") == nil, "requested streams still need their own terminal response")
        for content in [error, .null, .object(["type": .string("Unknown")])] {
            let staleEnvelope = replacing(row("addon-a", content), "retainedWhileLoading", ready)
            let rejectedDisplay = try! projection([staleEnvelope], episode: "episode-two").decode(CoreMetaDetails.self)
            expect(rejectedDisplay.meta == nil, "actual non-Loading content cannot borrow display fallback")
            expect(carry(initial, previous: projection([staleEnvelope], episode: "episode-one")) == initial,
                "next request cannot revive fallback from an old terminal/missing/unknown row")
        }
        for content in [fresh, error, .null, .object(["type": .string("Unknown")])] {
            let next = replacing(initial, "metaItems", .array([row("addon-a", content)]))
            expect(carry(next) == next, "terminal/replacement/malformed metadata is authoritative")
        }
        expect(carry(initial, current: false) == initial, "changed owner cannot retain metadata")
        let stationOwner = MetaProjectionOwnerFixture()
        let provider = VortxJSON.string(String(repeating: "a", count: 64))
        let otherProvider = VortxJSON.string(String(repeating: "b", count: 64))
        func selected(_ value: VortxJSON, _ provider: VortxJSON) -> VortxJSON {
            replacing(value, "selected", replacing(value["selected"]!, "liveProvider", provider))
        }
        let station = selected(old, provider)
        let same = stationOwner.capture(previous: station, profile: "profile-a", liveProvider: provider)
        expect(same(initial) == selected(carried, provider), "same station retains ready metadata")
        let changed = stationOwner.capture(previous: station, profile: "profile-a", liveProvider: otherProvider)
        expect(changed(initial) == selected(initial, otherProvider), "new provider cannot borrow the old station")
        let ordinary = stationOwner.capture(previous: station, profile: "profile-a")
        expect(ordinary(initial) == initial, "a normal request does not inherit a station")
        for boundary in ["account", "profile-generation", "registry", "profile-id", "closed", "registry-invalid"] {
            let owner = MetaProjectionOwnerFixture()
            let project = owner.capture(previous: old, profile: "profile-a")
            expect(project(initial) == carried, "actual production closure initially carries")
            owner.pendingProfileTransitions = 1
            expect(project(initial) == carried, "queued sync alone does not change acknowledged owner")
            switch boundary {
            case "account": owner.accountEpoch = UUID()
            case "profile-generation": owner.watchlistProfileGeneration = UUID()
            case "registry": owner.registryGeneration = UUID()
            case "profile-id": owner.values["native_state"] = .object(["activeProfileId": .string("profile-b")])
            case "closed": owner.closed = true
            default: owner.resourceRegistryValid = false
            }
            expect(project(initial) == initial, "actual owner closure rejects " + boundary)
        }
        let aba = MetaProjectionOwnerFixture()
        let oldOwnerProject = aba.capture(previous: old, profile: "profile-a")
        aba.watchlistProfileGeneration = UUID()
        aba.values["native_state"] = .object(["activeProfileId": .string("profile-b")])
        aba.watchlistProfileGeneration = UUID()
        aba.values["native_state"] = .object(["activeProfileId": .string("profile-a")])
        expect(oldOwnerProject(initial) == initial, "profile A-B-A cannot resurrect captured owner")
        expect(VortxMetaLoadingProjection.retainingReadyMetadata(previous: nil, incoming: initial, ownerIsCurrent: true) == initial
            && carry(.null) == .null, "nil is never globally ignored")
        let failure: VortxJSON = .object(["nativeError": .string("native_operation_failed")])
        expect(carry(failure) == failure, "enqueue failure clears retained metadata")
        expect(carry(replacing(initial, "nativeError", .string("failed"))) == replacing(initial, "nativeError", .string("failed")),
            "error projection with residual fields cannot carry")
        for path in [replacing(metaPath, "id", .string("foreign")), replacing(metaPath, "type", .string("movie")),
                     replacing(metaPath, "resource", .string("stream")),
                     replacing(metaPath, "extra", .array([.array([.string("lang"), .string("fr")])]))] {
            let next = projection([row("addon-a", loading, path: path)], episode: "episode-two", meta: path)
            expect(carry(next) == next, "full selected path must match")
            let mismatched = replacing(initial, "metaItems", .array([row("addon-a", loading, path: path)]))
            expect(carry(mismatched) == mismatched, "row path must match exact selection")
        }
        for rows in [[row("addon-removed", loading)], [], [row("", loading)]] {
            let next = replacing(initial, "metaItems", .array(rows))
            expect(carry(next) == next, "absent/replaced/empty addon base cannot carry")
        }
        for badMeta in [replacing(metadata, "id", .string("foreign")), replacing(metadata, "type", .string("movie")), .null] {
            let prior = replacing(old, "metaItems", .array([row("addon-a", replacing(ready, "content", badMeta))]))
            expect(carry(initial, previous: prior) == initial, "foreign Ready payload cannot carry")
        }
        let duplicated = replacing(old, "metaItems", .array([row("addon-a", ready), row("addon-a", ready)]))
        expect(carry(initial, previous: duplicated) == initial, "ambiguous duplicate Ready source cannot carry")
        let mixedDuplicate = replacing(old, "metaItems", .array([row("addon-a", ready), row("addon-a", error)]))
        expect(carry(initial, previous: mixedDuplicate) == initial, "duplicate resource cannot hide an error behind Ready")
        let errored = replacing(initial, "metaItems", .array([row("addon-a", error), row("addon-b", error)]))
        expect(carry(initial, previous: errored) == initial, "later request cannot resurrect cleared Ready metadata")
        let noSelection = replacing(initial, "selected", .null)
        expect(carry(noSelection) == noSelection, "unload remains empty")
        print("VortxMetaLoadingProjection PASS: same-resource transition, every partial, owner/error/foreign fences and raw JSON preservation")
    }
}
