import Foundation

@main @MainActor
enum LiveOnDemandTests {
    static let first = "https://a.invalid/private/manifest.json"
    static let other = "https://b.invalid/different/manifest.json"

    static func meta(_ id: String, _ type: String = "tv", name: String = "A title", extra: String = "") -> CoreMeta {
        let fields = #"{"id":"\#(id)","type":"\#(type)","name":"\#(name)"\#(extra)}"#
        return try! JSONDecoder().decode(CoreMeta.self, from: Data(fields.utf8))
    }

    static func row(_ base: String, _ items: [CoreMeta], type: String = "tv") -> CoreBoardRow {
        .init(id: "\(base)|\(type)|all", title: "All", type: type, items: items, engineIndex: 0)
    }

    static func installed(_ base: String) -> CoreDescriptor {
        .init(manifest: .init(name: "Local", catalogs: ["tv", "movie", "series"].map { .init(type: $0, id: "all") }),
              transportUrl: base)
    }

    static func main() {
        let source = [row(first, [meta("1"), meta("2", "movie"), meta("3", "series"),
                                  meta("4", "event"), meta("5", "unknown")])]
        let guide = LiveStationBoard(source).applying([:])
        guard guide.channels.map(\.id) == ["1", "4"], guide.rows.first?.items.map(\.channel.id) == ["1", "4"],
              guide.saved(["movie|2", "series|3"]).isEmpty else {
            print("FAIL mixed playlist exposed films, series or unknown entries as guide stations")
            exit(1)
        }
        envelopes()
        providerRoutes()
        playback()
        onDemand()
        reports()
        transfers()
        print("PASS mixed playlists keep only live channels and events in the guide")
    }

    static func envelopes() {
        let registry = [VortxResourceAddon(id: "source", transportUrl: first, manifest: nil)]
        let title: VortxJSON = .object(["id": .string("tt1234567"), "type": .string("movie"), "name": .string("A title")])
        for kind in [VortxResourceRequest.Resource.catalog, .meta, .stream] {
            let request = VortxResourceRequest(resource: kind, type: "movie", id: "tt1234567")
            let payload = kind == .meta ? ["meta": title] : [kind == .catalog ? "metas" : "streams": .array([title])]
            for denied in [false, true] {
                var fields = payload
                fields["rights"] = .object(["playbackAllowed": .bool(!denied), "privateLabel": .string("omit")])
                let group = VortxResourceGroup(addonId: "source", status: .ready, content: .object(fields), error: nil)
                let value = try! VortxResourceProjection.entry(group, request: request, registry: registry)["content"]?["content"]
                let row = kind == .meta ? value : value?.array?.first
                guard (row?["allowPlayback"] == .bool(false)) == denied, row?["rights"] == nil else {
                    print("FAIL a provider envelope lost its explicit playback refusal")
                    exit(1)
                }
            }
        }
        func page(_ number: Int, item: VortxJSON, outer: [String: VortxJSON] = [:]) -> VortxResourceSnapshot {
            let request = VortxResourceRequest(resource: .catalog, type: "movie", id: "all",
                                               extra: number == 0 ? [] : [["skip", String(number)]])
            let group = VortxResourceGroup(addonId: "source", status: .ready,
                content: .object(outer.merging(["metas": .array([item])]) { _, items in items }), error: nil)
            return .init(ownerID: "viewer", requestID: String(number), generation: 1, request: request,
                         groups: [group], sourceURLs: ["source": first])
        }
        for (field, value) in [("hidden", VortxJSON.bool(true)), ("name", .string("Contradiction")),
                               ("rights", .object(["playbackAllowed": .bool(false)]))] {
            guard case .object(var duplicate) = title else { fatalError() }
            duplicate[field] = value
            let board = try! VortxResourceProjection.board(pages: [page(0, item: title), page(1, item: .object(duplicate))],
                                                             registry: registry)
            let pages = board["catalogs"]?.array?.first?.array
            guard pages?.count == 2, pages?.first?["content"]?["content"]?.array?.first?["allowPlayback"] == .bool(false),
                  pages?.last?["content"]?["content"]?.array?.isEmpty == true,
                  pages?.last?["content"]?["sourceCount"] == .integer(1) else {
                print("FAIL a later catalogue veto was dropped or changed the provider page offset")
                exit(1)
            }
        }
        let policies: [([String: VortxJSON], Bool)] = [
            (["is_hidden": .bool(true)], false), (["isWithdrawn": .bool(true)], false),
            (["is_released": .bool(false)], false), (["unreleased": .bool(true)], false),
            (["allow-playback": .bool(true), "canStream": .bool(false)], false),
            (["behavior_hints": .object(["permissions": .object(["isBlocked": .bool(true)])])], false),
            (["rights": .object(["visible": .string("true")])], false), (["available": .null], false),
            (["year": .integer(2999)], false), (["releaseDate": .string("2999-01-01")], false),
            (["allowedRegions": .array([.string("US")])], false), (["max_connections": .integer(0)], false),
            (["blockedRegions": .array([.string("US")])], true), (["allowedRegions": .array([.string("gb")])], true),
            (["is_hidden": .bool(false), "can_stream": .bool(true), "providerExtension": .string("unrelated")], true)
        ]
        guard case .object(let plain) = title else { fatalError() }
        for (fields, enabled) in policies {
            let item = VortxJSON.object(plain.merging(fields) { _, new in new })
            for group in [[page(0, item: item)], [page(0, item: title, outer: fields)],
                          [page(0, item: title), page(1, item: item)], [page(0, item: item), page(1, item: title)]] {
                let board = try! VortxResourceProjection.board(pages: group, registry: registry)
                let pages = board["catalogs"]!.array!.first!.array!
                let rows = pages.flatMap { $0["content"]?["content"]?.array ?? [] }
                let card = try! rows[0].decode(CoreMeta.self)
                precondition(rows.count == 1 && pages.allSatisfy { $0["content"]?["sourceCount"] == .integer(1) })
                precondition(LiveViewerLease.permitsOnDemand(card, country: "GB") == enabled)
            }
        }
        print("PASS catalogue, metadata and stream envelopes carry only denials, including later overlapping pages")
    }

    static func providerRoutes() {
        let registry = [first, other].enumerated().map {
            VortxResourceAddon(id: "installed-\($0.offset)", transportUrl: $0.element, manifest: nil)
        }
        func route(_ base: String, type: String = "movie", path: String? = nil, mixed: Bool = false,
                   installed: [VortxResourceAddon]? = nil) -> String? {
            let meta = VortxResourceRequest(resource: .meta, type: type, id: "tt1234567")
            let stream = path.map { VortxResourceRequest(resource: .stream, type: $0, id: "video") }
            return VortxOnDemandProvider.select(.string(LiveGuideChannel.digest(base)), request: meta, stream: stream,
                live: mixed ? .string("invalid") : nil, registry: installed ?? registry)?.transportUrl
        }
        precondition(route(first, path: "movie") == first && route(other, path: "movie") == other)
        precondition(route(first, type: "series") == first && route(other, type: "series", path: "series") == other)
        precondition(route(first, installed: [registry[1]]) == nil && route(first, installed: registry + registry) == nil)
        precondition(route(first, type: "tv") == nil && route(first, mixed: true) == nil && route(first, path: "series") == nil)
        let unclaimed: VortxJSON = .object(["continueWatching": .array([]), "resumeById": .object([:]),
                                              "watchedVideoIdsByTitle": .object([:])])
        let claimed: VortxJSON = .object(["continueWatching": .array([.object(["metaId": .string("tt1234567")])]),
                                           "resumeById": .object([:]), "watchedVideoIdsByTitle": .object([:])])
        precondition(VortxOnDemandProvider.unclaimed("tt1234567", saved: nil, playback: unclaimed))
        precondition(!VortxOnDemandProvider.unclaimed("tt1234567", saved: .object([:]), playback: unclaimed))
        precondition(!VortxOnDemandProvider.unclaimed("tt1234567", saved: nil, playback: claimed))
        precondition(!VortxOnDemandProvider.unclaimed("tt1234567", saved: nil, playback: nil))
        print("PASS ambiguous, missing and occupied global history slots reject mutation")
        print("PASS movies and episodes select a single exact installation and never fall back to a peer")
    }

    static func playback() {
        let roster = [installed(first), installed(other)]
        let policy = LiveStationBoard([]).protected(by: .init(), installed: roster).membership
        func listing(_ kind: String) -> LiveOnDemandIndex.Entry {
            let rows = [row(first, [meta("tt1234567", kind)], type: kind)]
            return LiveOnDemandIndex(rows: rows, installed: roster, hidden: [], disabled: [],
                membership: policy, layouts: [:], country: "GB").entries[0]
        }
        func frame(_ kind: String = "movie", base: String = "https://a.invalid/private/manifest.json", stream: String? = nil,
                   ready: Bool = true, repeatRow: Bool = false, fields: String = "", streamFields: String = "",
                   video: String = "") -> VortxJSON {
            let path = #"{"resource":"meta","type":"\#(kind)","id":"tt1234567"}"#
            let otherPath = stream.map { #"{"resource":"stream","type":"\#(kind)","id":"\#($0)"}"# } ?? "null"
            let content = #"{"type":"Ready","content":{"id":"tt1234567","type":"\#(kind)","name":"A title"\#(fields)\#(video)}}"#
            let response = ready ? content : #"{"type":"Loading"},"retainedWhileLoading":\#(content)"#
            let row = #"{"request":{"base":"\#(base)","path":\#(path)},"content":\#(response)}"#
            let streams = stream == nil ? "" : #"{"request":{"base":"\#(base)","path":\#(otherPath)},"content":{"type":"Ready","content":[{"url":"https://media.invalid/movie.mp4"\#(streamFields)}]}}"#
            let value = #"{"selected":{"metaPath":\#(path),"streamPath":\#(otherPath),"onDemandProvider":"\#(LiveGuideChannel.digest(first))"},"metaItems":[\#(row)\#(repeatRow ? "," + row : "")],"streams":[\#(streams)],"metaStreams":[]}"#
            return try! JSONDecoder().decode(VortxJSON.self, from: Data(value.utf8))
        }
        let movie = listing("movie")
        func read(_ frame: VortxJSON, _ target: LiveOnDemandMedia.Target? = nil) -> LiveOnDemandMedia? {
            LiveOnDemandMedia(frame, entry: movie, target: target, membership: policy, country: "GB")
        }
        let target = read(frame())!.targets.first!
        precondition(target.id == movie.titleID)
        precondition(read(frame(stream: target.id), target)?.streams.count == 1)
        guard case .object(var signed) = frame(stream: target.id),
              case .object(var source)? = signed["streams"]?.array?.first else { fatalError() }
        source["content"] = .object(["type": .string("Ready"), "content": .array([
            .object(["url": .string("https://media.invalid/a?token=old"), "canPlay": .bool(false)]),
            .object(["url": .string("https://media.invalid/a?token=new")]),
            .object(["url": .string("https://media.invalid/b")])
        ])])
        signed["streams"] = .array([.object(source)])
        precondition(read(.object(signed), target)?.streams.map(\.url) == ["https://media.invalid/b"])
        guard case .object(var changed) = frame(), case .object(var row)? = changed["metaItems"]?.array?.first,
              case .object(var contents)? = row["content"], case .object(var title)? = contents["content"] else { fatalError() }
        title["name"] = .string("Changed title")
        contents["content"] = .object(title)
        row["content"] = .object(contents)
        changed["metaItems"] = .array([.object(row)])
        guard read(.object(changed)) == nil else { print("FAIL changed title accepted"); exit(1) }
        precondition(read(frame(base: other)) == nil && read(frame(repeatRow: true)) == nil)
        precondition(read(frame(stream: target.id, ready: false), target) == nil)
        precondition(read(frame(stream: "unrelated"), target) == nil)
        precondition(read(frame(stream: target.id, fields: #","rights":{"playbackAllowed":false}"#), target) == nil)
        for denied in [#","permissions":{"canPlay":false}"#, #","type":"tv""#, #","isLive":true"#,
                       #","infoHash":"0123456789abcdef0123456789abcdef01234567""#] {
            precondition(read(frame(stream: target.id, streamFields: denied), target)?.streams.isEmpty != false)
        }
        for veto in [#","withdrawn":true"#, #","is_removed":true"#, #","is_blocked":true"#, #","disabled":true"#,
                     #","is_private":true"#, #","is_hidden":true"#, #","is_released":false"#,
                     #","behavior_hints":{"rights":{"can_play":false}}"#, #","is-live":true"#,
                     #","blockedRegions":["GB"]"#, #","year":2999"#, #","ageRating":"18A""#] {
            precondition(read(frame(stream: target.id, fields: veto), target) == nil)
            precondition(read(frame(stream: target.id, streamFields: veto), target)?.streams.isEmpty != false)
            let videos = #","videos":[{"id":"tt1234567"\#(veto)}]"#
            precondition(read(frame(stream: target.id, video: videos), target) == nil)
        }
        let series = listing("series")
        for (id, valid) in [("e2", true), ("tt1234567:1:2", true), ("tt1234567", false),
                            ("tt1234567:1:3", false), ("tt7654321:1:2", false)] {
            let videos = #","videos":[{"id":"\#(id)","season":1,"episode":2}]"#
            let reading = LiveOnDemandMedia(frame("series", video: videos), entry: series, target: nil, membership: policy, country: "GB")
            precondition((reading?.targets.count == 1) == valid)
        }
        let episode = #","videos":[{"id":"e1","season":1,"episode":1},{"id":"e2","season":1,"episode":2}]"#
        let loaded = LiveOnDemandMedia(frame("series", video: episode), entry: series, target: nil, membership: policy, country: "GB")
        let firstEpisode = loaded!.targets.first!
        precondition(firstEpisode.id == "e1" && loaded?.targets.count == 2)
        for id in ["e1", "e2"] {
            let response = frame("series", stream: id, video: episode)
            let result = LiveOnDemandMedia(response, entry: series, target: firstEpisode, membership: policy, country: "GB")
            precondition(id == "e1" ? result?.streams.count == 1 : result == nil)
        }
        for (extra, expected) in [(#","allowRecording":false"#, true), (#","canPlay":false"#, false),
                                  (#","rights":{"is_protected":true}"#, false), (#","allowedRegions":["US"]"#, false),
                                  (#","behavior_hints":{"available":true}"#, true)] {
            let json = #"{"id":"tt1234567","type":"series","name":"Safe"\#(extra),"videos":[{"id":"e2","season":1,"episode":2\#(extra)}]}"#
            let detail = try! JSONDecoder().decode(CoreMetaItem.self, from: Data(json.utf8))
            precondition(detail.liveAllowance.permitsOnDemand(in: "GB") == expected)
            precondition(detail.videos![0].liveAllowance.permitsOnDemand(in: "GB") == expected)
        }
        let future = #"{"id":"tt1234567","type":"series","name":"Future","isReleased":false,"videos":[{"id":"e1","season":1,"episode":1,"released":"2999-01-01T00:00:00Z"}]}"#
        let detail = try! JSONDecoder().decode(CoreMetaItem.self, from: Data(future.utf8))
        precondition(detail.permitsRelease && detail.videos![0].permitsRelease)
        precondition(!detail.liveAllowance.permitsOnDemand(in: "GB") && !detail.videos![0].liveAllowance.permitsOnDemand(in: "GB"))
        print("PASS retained, removed, duplicate, denied, cross-provider and wrong episode responses cannot open playback")
    }

    static func onDemand() {
        let film = meta("tt1234567", "movie")
        let series = meta("tt1234567", "series")
        let alias = meta("a:1", "movie")
        let firstFilm = row(first, [film, alias], type: "movie")
        let secondFilm = row(other, [film, alias], type: "movie")
        let roster = [installed(first), installed(other)]
        func index(_ rows: [CoreBoardRow], installed: [CoreDescriptor]? = nil,
                   hidden: Set<String> = [], disabled: Set<String> = [],
                   policy: LiveStationProtection? = .init(), layout: LiveChannelLayout = .init()) -> LiveOnDemandIndex {
            let live = LiveStationBoard(rows.filter { LiveTypes.contains($0.type) }).protected(by: policy, installed: roster)
            return LiveOnDemandIndex(rows: rows, installed: installed ?? roster, hidden: hidden, disabled: disabled,
                membership: live.membership, layouts: [LiveGuideChannel.digest(first): layout], country: "GB")
        }
        let all = index([firstFilm, secondFilm, row(first, [series], type: "series")])
        let groups = all.groups(separate: [])
        precondition(groups.map(\.entries.count) == [2, 1, 1, 1])
        precondition(groups[0].entries.allSatisfy(\.canOpen) && groups[0].entries[0].source != groups[0].entries[1].source)
        precondition(!groups[1].entries[0].canOpen && !groups[2].entries[0].canOpen)
        precondition(all.entries.allSatisfy { !all.permitsHistory($0) })
        let single = index([firstFilm], installed: [installed(first)])
        precondition(single.permitsHistory(single.entries[0]) && !single.permitsHistory(single.entries[1]))
        let split = all.groups(separate: [groups[0].id])
        precondition(split.count == 5 && split.flatMap(\.entries).count == 5)
        precondition(all.groups(separate: []).map(\.id) == groups.map(\.id))
        precondition(index([firstFilm, firstFilm]).entries.count == 2)
        precondition(index([firstFilm, secondFilm], hidden: [firstFilm.id]).entries.count == 2)
        precondition(index([firstFilm, secondFilm], disabled: [ProfileAddonPreferencesPolicy.identity(first)]).entries.count == 2)
        precondition(index([firstFilm], installed: [installed(other)]).entries.isEmpty)
        precondition(index([firstFilm], installed: [installed(first), installed(first)]).entries.isEmpty)
        precondition(index([row(first, [series], type: "movie")]).entries.isEmpty)
        let mixed = row(first, [series, film, meta("channel"), meta("bad", "film")])
        precondition(index([mixed]).entries.map(\.type) == ["series", "movie"])
        var layout = LiveChannelLayout()
        layout.toggleGroup("rail." + LiveGuideChannel.digest(mixed.id))
        precondition(index([mixed], layout: layout).entries.isEmpty)
        var hiddenStation = LiveChannelLayout()
        hiddenStation.toggleChannel(LiveGuideChannel(id: film.id, type: "tv", name: "A", logo: nil, addonBase: first).key)
        precondition(index([row(first, [meta(film.id)]), firstFilm], layout: hiddenStation).entries.map(\.titleID) == ["a:1"])
        var policy = LiveStationProtection()
        policy.playlists[LiveGuideChannel.digest(first)] = .init(channels: [LiveGuideChannel.lockKey(base: first, id: film.id)])
        precondition(index([firstFilm, mixed], policy: policy).entries.map(\.titleID) == ["a:1"])
        precondition(index([firstFilm], policy: nil).entries.isEmpty)
        for field in [#""isLive":true"#, #""is_live":"no""#, #""isScheduled":true"#,
                      #""behaviorHints":{"hasScheduledVideos":true}"#, #""restricted":true"#, #""isPrivate":true"#,
                      #""blockedRegions":["GB"]"#, #""available":false"#, #""canPlay":false"#, #""nsfw":true"#,
                      #""rights":{"playbackAllowed":false}"#, #""permissions":{"playback_allowed":false}"#,
                      #""playbackAllowed":"true""#, #""behaviorHints":{"adult":true}"#] {
            let refused = meta(film.id, "movie", extra: "," + field)
            precondition(index([firstFilm, row(first, [refused], type: "movie")]).entries.map(\.titleID) == ["a:1"], field)
        }
        let mismatch = meta(film.id, "movie", name: "Another title")
        precondition(index([firstFilm, row(other, [mismatch], type: "movie")]).groups(separate: []).count == 3)
        let y23 = meta("tt1234567", "movie", name: "Café", extra: #","year":2023"#)
        let y24 = meta("tt1234567", "movie", name: "Café", extra: #","releaseYear":"2024""#)
        let y23b = meta("tt1234567", "movie", name: "CAFE\u{301}", extra: #","releaseInfo":"2023–2025""#)
        let noYear = meta("tt1234567", "movie", name: "Café")
        let corrupt = meta("tt1234567", "movie", name: "Café", extra: #","year":"bad""#)
        func compare(_ a: CoreMeta, _ b: CoreMeta) -> [LiveOnDemandIndex.Group] {
            index([row(first, [a], type: "movie"), row(other, [b], type: "movie")]).groups(separate: [])
        }
        let joined = compare(y23, y23b)
        guard joined.count == 1, joined.first?.entries.first?.year == "2023",
              compare(y23, y24).count == 2, compare(y23, noYear).count == 2, compare(corrupt, noYear).count == 2 else {
            print("FAIL title casing, normalization or release evidence did not protect the match")
            exit(1)
        }
        let third = "https://c.invalid/change/manifest.json"
        let different = index([row(first, [y23], type: "movie"), row(third, [y23b], type: "movie")],
                              installed: [installed(first), installed(third)])
        guard different.groups(separate: [joined[0].id]).count == 1 else {
            print("FAIL an earlier separation applied to a new installation")
            exit(1)
        }
        let privateRow = row(first, [alias], type: "movie")
        var limited = installed(first)
        limited.manifest.resources = try! JSONDecoder().decode([CoreManifestResource].self, from: Data(#"["meta"]"#.utf8))
        precondition(index([privateRow], installed: [limited]).entries.allSatisfy { !$0.canOpen })
        precondition(index([privateRow], installed: [installed(first)]).entries.first?.canOpen == true)
        func scoped(_ json: String, _ base: String) -> CoreDescriptor {
            var source = installed(base)
            source.manifest.resources = try! JSONDecoder().decode([CoreManifestResource].self, from: Data(json.utf8))
            return source
        }
        let films = row(first, [film], type: "movie")
        for denied in [#"["meta","stream",{"name":"catalog","types":["movie"],"idPrefixes":["all"],"is_hidden":true}]"#,
                       #"["meta",{"name":"stream","types":["movie"],"allowPlayback":false}]"#,
                       #"["stream",{"name":"meta","types":["movie"],"blockedRegions":["GB"]}]"#,
                       #"["meta","stream",{"name":"stream","idPrefixes":["tt"],"rights":{"can_play":false}}]"#] {
            precondition(index([films], installed: [scoped(denied, first)]).entries.isEmpty)
        }
        for allowed in [#"["meta","stream",{"name":"catalog","types":["movie"],"idPrefixes":["tt"],"hidden":true}]"#,
                        #"["meta","stream",{"name":"stream","types":["tv"],"allowPlayback":false}]"#,
                        #"["meta","stream",{"name":"meta","types":["series"],"hidden":true}]"#,
                        #"["meta","stream",{"name":"stream","idPrefixes":["tmdb:"],"canPlay":false}]"#,
                        #"["meta",{"name":"stream","types":["movie"],"allowedRegions":["GB"]}]"#] {
            precondition(index([films], installed: [scoped(allowed, first)]).entries.first?.canOpen == true)
        }
        for broken in [#"["meta",{"name":"stream","types":"movie"}]"#,
                       #"["meta",{"name":"stream","idPrefixes":"tt"}]"#] {
            precondition(index([films], installed: [scoped(broken, first)]).entries.first?.canOpen == false)
        }
        let peer = scoped(#"["meta",{"name":"stream","types":["movie"],"allowPlayback":false}]"#, other)
        precondition(index([privateRow], installed: [installed(first), peer]).entries.first?.canOpen == false)
        print("PASS movie resource permissions respect type, region, prefix and private route ambiguity")
        print("PASS release conflicts, Unicode title matching, exact membership and private route declarations")
        print("PASS declared types, exact evidence, reversible separation, hidden, locked and ambiguous provider handling")
    }

    static func reports() {
        let report = LiveSourceReport(["manifest": ["user_info": [
            "allowed_output_formats": ["m3u8", "ts", "https://a.invalid/key"], "exp_date": "1893456000",
            "active_cons": "0", "reserved_connections": 2, "max_connections": "4", "status": "Active",
            "username": "secret", "password": "private"]]])
        precondition(report.transports == ["HLS", "MPEG-TS"] && report.reserved == 2 && report.active == 0 &&
                     report.maximum == 4 && report.status == .active && report.expiry?.timeIntervalSince1970 == 1_893_456_000)
        let malformed = LiveSourceReport(["manifest": ["exp_date": "0", "active_cons": true,
            "reserved_connections": -1, "max_connections": "1000000", "status": "secret", "expires": 1,
            "allowed_output_formats": ["https://b.invalid/secret"]]])
        precondition(malformed.isEmpty)
        let conflicting = LiveSourceReport(["active_cons": 2, "user_info": ["active_cons": 3]])
        precondition(conflicting.active == nil)
        print("PASS reported transports, reservation, active, expiry and account status omit conflicting or invalid evidence")
    }

    static func transfers() {
        let source = [row(first, [meta("1"), meta("2"), meta("3"), meta("4", "event")]), row(other, [meta("1")])]
        for field in [#""rights":{"playbackAllowed":false}"#, #""adult":true"#, #""permissions":{"playback_allowed":false}"#] {
            let listed = [row(first, [meta("1", extra: "," + field)])]
            let blocked = LiveViewerLease.refusedChannels(in: listed, region: "GB", single: true)
            let board = LiveStationBoard(listed).protected(by: .init(), installed: [installed(first)]).applying([:])
            let favourites = board.channels.map(\.key)
            let transfer = LiveStationTransfer(board: board, allowed: Set(favourites).subtracting(blocked))
            precondition(transfer.export(favourites: favourites) == nil, field)
        }
        let raw = LiveStationBoard(source)
        let keys = raw.channels.map(\.key)
        var layout = LiveChannelLayout()
        layout.toggleChannel(keys[1])
        var locks = LiveStationProtection()
        locks.playlists[LiveGuideChannel.digest(first)] = .init(channels: [raw.channels[2].lockKey])
        let groups = LiveStationGroups(items: [.init(name: "Household label", members: keys)])
        let shown = raw.protected(by: locks).applying([LiveGuideChannel.digest(first): layout], groups: groups)
        let allowed = Set(keys)
        let directory = LiveStationTransfer(board: shown, allowed: allowed)
        let text = directory.export(favourites: keys)!
        precondition(text.contains("0964dc18e7a325099ee8735ef96a1ba77011cc4e5997b9301035d797ea6cad7f"))
        precondition(text.contains("eeb36b336894e59f673088522bedaf2b1c3289f1c6041d7107fdcaf46978727e"))
        for secret in ["Household label", "invalid", "private", "A title", "station.", "https:", "custom.", "event"] {
            precondition(!text.contains(secret))
        }
        let target = LiveStationTransfer(board: raw, allowed: allowed)
        let preview = target.preview(text, favourites: [keys[1]])!
        precondition(preview.favourites == [keys[1], keys[0], keys[4]] && preview.groups.items.count == 2)
        precondition(preview.groups.items.map(\.members) == [[keys[0]], [keys[4]]] && preview.missing == 0)
        let repeatImport = LiveStationTransfer(board: raw.applying([:], groups: preview.groups), allowed: allowed)
        precondition(repeatImport.preview(text, favourites: preview.favourites)?.changed == false)
        let partial = LiveStationTransfer(board: shown, allowed: [keys[0]]).preview(text, favourites: [])!
        precondition(partial.missing > 0 && partial.favourites == [keys[0]])
        for invalid in ["{}", String(repeating: " ", count: 65_537) + text,
                        text.replacingOccurrences(of: "vortx.live.1", with: "vortx.live.2"),
                        text.replacingOccurrences(of: #""format":"#, with: #""format":"vortx.live.1","format":"#),
                        text.replacingOccurrences(of: #""format":"#, with: #""token":"private","format":"#),
                        text.replacingOccurrences(of: "0964dc18e7a325099ee8735ef96a1ba77011cc4e5997b9301035d797ea6cad7f",
                                                  with: String(repeating: "a", count: 64))] {
            precondition(target.preview(invalid, favourites: []) == nil)
        }
        precondition(target.preview(text, favourites: (0..<500).map { "existing-\($0)" })?.changed != true)
        print("PASS cross-client digest vector, anonymous visible-only groups, misses, duplicate, malformed, mismatch and capacity checks")
        let viewer = UUID()
        let storage = Memory()
        let store = LiveTVPreferences(storage: storage, profileID: viewer.uuidString)
        let scope = LiveChannelLayout.Scope(binding: store.binding, viewer: viewer, owner: "account", playlist: LiveStationGroups.partition)
        func apply() -> Bool {
            store.mergeStationTransfer(preview.favourites, groups: preview.groups, previous: [], previousGroups: .init(),
                                       scope: scope, current: { true })
        }
        storage.rejectGroups = true
        precondition(!apply() && store.favourites.isEmpty && storage.values.isEmpty)
        storage.rejectGroups = false
        precondition(apply() && store.favourites == preview.favourites && !apply())
        precondition(store.groups(for: scope, current: { true }) == preview.groups)
        let groupID = LiveGuideChannel.digest("example association")
        precondition(store.onDemandSeparations(scope: scope, current: { true }) == [])
        precondition(store.changeOnDemandSeparations([groupID], replacing: [], scope: scope, current: { true }))
        precondition(!store.changeOnDemandSeparations([], replacing: [], scope: scope, current: { true }))
        precondition(!store.changeOnDemandSeparations([], replacing: [groupID], scope: scope, current: { false }))
        precondition(store.changeOnDemandSeparations([], replacing: [groupID], scope: scope, current: { true }))
        print("PASS per-viewer separation preferences can be reverted and reject stale edits")
        store.bind(profileID: UUID().uuidString)
        precondition(!apply() && store.favourites.isEmpty)
        print("PASS expired preview, viewer switch and refused group write leave existing data intact")
    }

    @MainActor final class Memory: LiveTVStorage {
        var values: [String: Data] = [:]
        var rejectGroups = false
        func data(forKey key: String) -> Data? { values[key] }
        func setData(_ data: Data?, forKey key: String) {
            if !rejectGroups || !key.hasSuffix(".groups") { values[key] = data }
        }
    }
}
