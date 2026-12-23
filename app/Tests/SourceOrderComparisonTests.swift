import Foundation
import os

#if !canImport(VortxEngine)
struct VortxCABI: VortxRuntimeABI {
    func create(ownerID: String, ownerName: String) -> UInt { 0 }
    func hydrate(_ snapshot: String) -> UInt { preconditionFailure() }
    func dispatch(_ handle: UInt, action: String, now: UInt64) -> String? { preconditionFailure() }
    func resolve(_ handle: UInt, request: String) -> String? { preconditionFailure() }
    func state(_ handle: UInt) -> String? { preconditionFailure() }
    func delta(_ handle: UInt) -> String? { preconditionFailure() }
    func free(_ handle: UInt) { preconditionFailure() }
}
#endif

// No settings or credentials are read. The separate configuration tests exercise the actual decoder.
@MainActor enum RemoteConfig {
    struct Snapshot {
        var on: Bool?
        var grades: Bool?
        func isFeatureOn(_ key: String, default fallback: Bool) -> Bool {
            switch key {
            case "sourceOrderComparison": return on ?? fallback
            case "sourceGradeComparison": return grades ?? fallback
            default: preconditionFailure()
            }
        }
    }
    static var snapshot = Snapshot()
}
@MainActor enum VXProbe { static var enabled = false }
@MainActor final class CredentialScopeRegistry {
    typealias Capture = Int
    static let shared = CredentialScopeRegistry()
    var generation = 0
    func isCurrent(_ captured: Capture) -> Bool { generation == captured }
}
@MainActor struct DebridCacheAwareness {
    let confirmedCacheSnapshot: (capture: Int, hashes: Set<String>)
}

@main enum SourceOrderComparisonTests {
    typealias Trial = SourceOrderComparison

    static func row(_ text: String, file: Int = 0, hash: String = "same") throws -> CoreStream {
        let fields: [String: Any] = ["url": "https://fixture.invalid/opaque", "infoHash": hash,
                                   "fileIdx": file, "name": "private \(text)"]
        return try JSONDecoder().decode(CoreStream.self, from: JSONSerialization.data(withJSONObject: fields))
    }

    static func fixture(_ groups: [CoreStreamSourceGroup], cached: Set<String> = [],
                        episode: Bool = false) -> Trial.Input? {
        let worker = StreamRanking.WorkerPreferences(source: prefs(avoid: ["hidden"], behavior: "rank"), audioLanguages: [], isKids: true)
        var sample: Trial.Input?
        let before = StreamRanking.capturedPresentation(groups, preferences: worker,
            continuity: nil, pin: nil, sticky: nil, providerPenalty: nil, debridCachedHashes: cached)
        let after = StreamRanking.capturedPresentation(groups, preferences: worker,
            continuity: nil, pin: nil, sticky: nil, providerPenalty: nil, debridCachedHashes: cached,
            observeOrder: { admitted, eligible in
                sample = Trial.Input(groups: admitted, ranked: eligible, cachedHashes: cached, episode: episode)
            })
        precondition(before.0 == after.0 && before.1 == after.1 && before.2 == after.2)
        precondition(before.3().elementsEqual(after.3(), by: { $0.label == $1.label && $0.stream == $1.stream }))
        return sample
    }

    @MainActor private static func gradeReports(
        _ sample: Trial.Input, current: @escaping @MainActor @Sendable () -> Bool = { true },
        resolve: Trial.Resolve?
    ) async -> [Trial.Report] {
        let reports = OSAllocatedUnfairLock(initialState: [Trial.Report]())
        let task = Trial.start(sample, mode: .grades, current: current, resolve: resolve, consume: { report in
            reports.withLock { $0.append(report) }
        })
        await task?.value
        return reports.withLock { $0 }
    }

    @MainActor private static func checkGrades(_ sample: Trial.Input, pair: Trial.Input) async throws {
        let fresh = DebridCacheAwareness(confirmedCacheSnapshot: (1, []))
        func mode() -> Trial.Mode? { Trial.admission(for: fresh, rankedHashes: [])?.mode }
        let noQuery: Trial.Resolve = { _ in preconditionFailure("revoked or unexpected query") }
        let episode = SourceTitleMatch.Target(title: "private", season: 1, episode: 2)
        precondition(!Trial.acceptsTarget(mode: .grades, title: nil, streamID: nil))
        precondition(!Trial.acceptsTarget(mode: .grades, title: episode, streamID: nil))
        precondition(!Trial.acceptsTarget(mode: .grades, title: episode, streamID: " "))
        precondition(Trial.acceptsTarget(mode: .grades, title: episode, streamID: "opaque"))
        let unscoped = SourceTitleMatch.Target(title: "title without episode numbers")
        precondition(Trial.acceptsTarget(mode: .legacy, title: unscoped, streamID: nil))
        precondition(!Trial.acceptsTarget(mode: .grades, title: unscoped, streamID: nil))
        for type in ["series", "channel", ""] {
            precondition(!Trial.acceptsTarget(mode: .grades, title: unscoped, streamID: nil,
                                              metaID: "a", selectedID: "a", selectedType: type))
        }
        precondition(!Trial.acceptsTarget(mode: .grades, title: unscoped, streamID: nil,
                                          metaID: "a", selectedID: "b", selectedType: "movie"))
        precondition(Trial.acceptsTarget(mode: .grades, title: unscoped, streamID: nil,
                                         metaID: "a", selectedID: "a", selectedType: "movie"))
        precondition(mode() == .legacy)
        let missing = await gradeReports(pair, resolve: noQuery)
        precondition(missing.isEmpty)
        RemoteConfig.snapshot.grades = true
        precondition(mode() == .grades)
        RemoteConfig.snapshot.on = false
        precondition(mode() == nil)
        RemoteConfig.snapshot.on = true
        VXProbe.enabled = false
        precondition(mode() == nil)
        VXProbe.enabled = true
        precondition(mode() == .grades)

        // Two file indices share a hash, two occurrences are equal, and the host keeps
        // the cached row first. A contrary reply is only a position count.
        let chosen = sample.ranked.map { $0.stream.fileIdx }
        let calls = OSAllocatedUnfairLock(initialState: 0)
        let result = await gradeReports(sample) { request in
            calls.withLock { $0 += 1 }
            let fields = try OwnerHistoryExactJSON.Object(Data(request.utf8))
            let kind = try fields.text("kind"), content = try fields.text("contentKind")
            precondition(Set(fields.fields.keys) == ["kind", "version", "contentKind", "streams", "cached"])
            precondition(fields["version"] == Data("1".utf8) && kind == "compare_streams" && content == "movie")
            let rows = try JSONDecoder().decode([[String: String]].self, from: fields.required("streams"))
            let flags = try JSONDecoder().decode([Bool].self, from: fields.required("cached"))
            precondition(rows == ["1080p WEB-DL", "2160p WEB-DL", "1080p WEB-DL", "1080p WEB-DL"].map { ["title": $0] })
            precondition(flags == [false, false, true, false])
            return #"{"kind":"compare_streams","version":1,"order":[1,2,0,3]}"#
        }
        require(calls.withLock { $0 } == 1 && result.count == 1 && result[0].agreement == 2 &&
                sample.ranked.map { $0.stream.fileIdx } == chosen, "one comparison leaves handles and order untouched")

        let identity = #"{"kind":"compare_streams","version":1,"order":[0,1]}"#
        let series = await gradeReports(pair) { request in
            precondition(request.contains("series") && !request.contains("private") && !request.contains("opaque"))
            return identity
        }
        precondition(series.first?.agreement == 2)
        var invalid = ["", "{}", #"{"kind":"streams","ranked":[]}"#, #"{"kind":"error","error":"private"}"#,
                       identity + "junk", String(repeating: " ", count: 132_000) + identity,
                       identity.replacingOccurrences(of: "compare_streams", with: "streams"),
                       identity.replacingOccurrences(of: "{", with: #"{"extra":true,"#),
                       identity.replacingOccurrences(of: "{", with: #"{"\u0076ersion":1,"#),
                       identity.replacingOccurrences(of: "{", with: #"{"order":[1,0],"#)]
        invalid += ["0", "2", "true", "1.0", "1e0", #""1""#, "null"].map {
                identity.replacingOccurrences(of: ":1,", with: ":\($0),")
            }
        invalid += ["[]", "[0]", "[0,1,2]", "[0,0]", "[0,2]", "[-0,1]", "[1,-1]", "[0,true]", "[null,1]",
                 "[0,1.0]", "[0,1e0]", #"[0,"1"]"#, "[1,18446744073709551616]"].map {
                identity.replacingOccurrences(of: "[0,1]", with: $0)
            }
        for reply in invalid {
            let before = calls.withLock { $0 }
            let rejected = await gradeReports(pair) { _ in calls.withLock { $0 += 1 }; return reply }
            precondition(rejected.count == 1 && rejected[0].agreement == nil && calls.withLock { $0 } == before + 1)
            precondition(!rejected[0].diagnostic.contains("private"))
        }
        enum Unavailable: Error { case privateFailure }
        let failed = await gradeReports(pair) { _ in throw Unavailable.privateFailure }
        precondition(failed.count == 1 && failed[0].agreement == nil && !failed[0].diagnostic.contains("private"))

        // Admission, projected, opened, delivery. No downgrade to a second query.
        for revokeAt in 1...4 {
            let visits = OSAllocatedUnfairLock(initialState: 0)
            let before = calls.withLock { $0 }
            let dropped = await gradeReports(pair, current: {
                if visits.withLock({ $0 += 1; return $0 }) == revokeAt { RemoteConfig.snapshot.grades = false }
                return true
            }, resolve: { _ in calls.withLock { $0 += 1 }; return identity })
            precondition(dropped.isEmpty && calls.withLock { $0 } == before + (revokeAt == 4 ? 1 : 0))
            RemoteConfig.snapshot.grades = true
        }
        let owner = OSAllocatedUnfairLock(initialState: true)
        let closed = OSAllocatedUnfairLock(initialState: 0)
        let old = Trial.start(pair, mode: .grades, current: { owner.withLock { $0 } }, open: {
            owner.withLock { $0 = false }
            return Trial.Connection(resolve: noQuery, close: { closed.withLock { $0 += 1 } })
        }, consume: { _ in preconditionFailure("stale result") })
        await old?.value
        precondition(closed.withLock { $0 } == 1)
        let checks = OSAllocatedUnfairLock(initialState: 0)
        let lostOwner = await gradeReports(pair, current: {
            checks.withLock { $0 += 1; return $0 == 1 }
        }, resolve: noQuery)
        precondition(lostOwner.isEmpty)
        RemoteConfig.snapshot.grades = false
    }

    @MainActor private static func checkGradeLabels() async throws {
        RemoteConfig.snapshot.grades = true
        defer { RemoteConfig.snapshot.grades = false }
        #if canImport(VortxEngine)
        if let expected = ProcessInfo.processInfo.environment["VORTX_EXPECT_SOURCE_GRADES"] {
            precondition(expected == "1" || expected == "0")
            for episode in [false, true] {
                for (low, high) in [("1080p", "1440p"), ("540p", "576p")] {
                    let rows = try [row(low, file: 0), row(high, file: 1)]
                    let group = CoreStreamSourceGroup(id: "A", addon: "private", streams: rows)
                    let mixed = fixture([group], episode: episode)!
                    let reports = await gradeReports(mixed, resolve: nil)
                    precondition(reports.count == 1 && reports[0].agreement == (expected == "1" ? 2 : nil))
                }
            }
            print("PASS: linked movie and episode grade comparisons, supported=\(expected)")
        }
        #endif
        let grades = ["2160p", "1440p", "1080p", "720p", "576p", "540p", "480p", "Other"]
        let formats = [("The Web HDTV", " HDTV"), ("web-rip", " WebRip"), ("WEB_DL", " WEB-DL"),
                       ("WEB-DL Blu-Ray", " BluRay"), ("BluRay Remux", " Remux"), ("Web", ""),
                       ("Dolby Vision HDR10+ Atmos x265", " DV HDR10+ Atmos HEVC"),
                       ("notremux atmospheric dav1d", "")]
        var vectors: [(String, String)] = []
        for grade in grades {
            for (text, suffix) in formats {
                vectors.append(("\(grade) \(text) 2160 seeds", grade + suffix))
            }
        }
        let extras = [("UHD 1080p", "1080p"), ("4K 2560x1440", "1440p"),
                      ("720p 2160 seeds", "720p"), ("1024×576 H264", "576p H.264"),
                      ("960 x 540 AV1", "540p AV1"), ("UHD {720p}", "2160p"),
                      ("4K HDTV Web", "2160p HDTV"), ("uhd hdr10", "2160p HDR10"),
                      ("x1080p 540 seeds", "Other"), ("480p HDR avc", "480p HDR H.264"),
                      ("Edition.1440.AMZN.WEB", "1440p WEB-DL"), ("UHD 1080 2160 seeders", "1080p"),
                      ("720 × 576 HDTV", "576p HDTV"), ("540p WEBHD", "540p WEB-DL"),
                      ("BDRemux DVHDR", "Other Remux DV HDR"), ("Film.1080p.BDRip", "1080p BluRay"),
                      ("1080p WEB", "1080p WEB-DL"), ("2160p P7 FEL", "2160p DV"),
                      ("720 × 404", "Other"), ("Film.1080p.SDR.No.DV", "1080p"),
                      ("Film_DV_1080p", "1080p DV"), ("The.Web.2024.1080p", "1080p"),
                      ("1080p DolbyAtmos HDR10+", "1080p HDR10+ Atmos"), ("4K Show.S01E02.1080i", "1080p"),
                      ("1080p No.HDR10+", "1080p"), ("1080p No.DVHDR", "1080p"),
                      ("1080p No.DoViHDR", "1080p"), ("1080p HDR10.No.DV", "1080p HDR10")]
        for episode in [false, true] {
            for examples in [vectors, extras] {
                let streams = try examples.enumerated().map { try row($0.element.0, file: $0.offset) }
                let group = CoreStreamSourceGroup(id: "hidden", addon: "private", streams: streams)
                let rows = streams.map { (addon: group.addon, groupID: group.id, stream: $0) }
                let sample = Trial.Input(groups: [group], ranked: rows, cachedHashes: [], episode: episode)!
                let expected = examples.map { ["title": $0.1] }
                let report = await gradeReports(sample) { request in
                    let fields = try OwnerHistoryExactJSON.Object(Data(request.utf8))
                    let incoming = try JSONDecoder().decode([[String: String]].self, from: fields.required("streams"))
                    let kind = try fields.text("contentKind")
                    precondition(incoming == expected && kind == (episode ? "series" : "movie"))
                    let indices = expected.indices.map(String.init).joined(separator: ",")
                    return #"{"kind":"compare_streams","version":1,"order":[\#(indices)]}"#
                }
                precondition(report.count == 1 && report[0].agreement == examples.count)
            }
        }
        let direct = ["1080p", "1080p not cached ⚡", "1080p non-cached", "1080p [RD download]",
                      "1080p not instant", "1080p cached ❌", "1080p cached false", "1080p ⏳", "2160p {uncached}"]
        var streams = try direct.map { name in
            let data = try JSONSerialization.data(withJSONObject: ["url": "https://fixture.invalid/opaque", "name": name])
            return try JSONDecoder().decode(CoreStream.self, from: data)
        }
        streams.append(try JSONDecoder().decode(CoreStream.self, from: Data(
            #"{"name":"No","behaviorHints":{"filename":"DV.1080p.mkv"},"infoHash":"split"}"#.utf8)))
        streams.append(try row("1080p ⚡ [RD+] cached"))
        streams.append(try stream(#"{"name":"1080p ⚡","infoHash":"unconfirmed"}"#))
        let group = CoreStreamSourceGroup(id: "A", addon: "private", streams: streams)
        let rows = streams.map { (addon: group.addon, groupID: group.id, stream: $0) }
        let sample = Trial.Input(groups: [group], ranked: rows, cachedHashes: [], episode: false)!
        let report = await gradeReports(sample) { request in
            let fields = try OwnerHistoryExactJSON.Object(Data(request.utf8))
            let flags = try JSONDecoder().decode([Bool].self, from: fields.required("cached"))
            let titles = try JSONDecoder().decode([[String: String]].self, from: fields.required("streams"))
            precondition(titles[direct.count]["title"] == "1080p DV")
            precondition(flags == [true] + Array(repeating: false, count: 11))
            return #"{"kind":"compare_streams","version":1,"order":[0,1,2,3,4,5,6,7,8,9,10,11]}"#
        }
        precondition(report.first?.agreement == 12)
    }

    @MainActor static func main() async throws {
        func group(_ streams: [CoreStream], id: String = "A") -> CoreStreamSourceGroup {
            CoreStreamSourceGroup(id: id, addon: "private", streams: streams)
        }
        let cached = DebridCacheAwareness(confirmedCacheSnapshot: (0, ["instant"]))
        let fresh = DebridCacheAwareness(confirmedCacheSnapshot: (1, []))
        func accepted() -> Int? { Trial.admission(for: cached, rankedHashes: ["instant"])?.capture }
        require(accepted() == nil, "no default opt-in")
        VXProbe.enabled = true
        require(accepted() == nil, "logging alone does not start a second ranking")
        RemoteConfig.snapshot.grades = true
        require(accepted() == nil, "grade switch alone does not open a comparison")
        RemoteConfig.snapshot.grades = nil
        VXProbe.enabled = false
        RemoteConfig.snapshot.on = true
        require(accepted() == nil, "probe disabled")
        VXProbe.enabled = true
        require(accepted() == 0, "current cache with both switches on")
        CredentialScopeRegistry.shared.generation = 1
        require(accepted() == nil && Trial.admission(for: fresh, rankedHashes: ["instant"]) == nil &&
                Trial.admission(for: fresh, rankedHashes: [])?.capture == 1, "retired owner or inherited cache excluded")
        let many = Set((0...64).map(String.init))
        require(Trial.admission(for: .init(confirmedCacheSnapshot: (1, many)), rankedHashes: many)?.capture == 1,
                "oversized cache can report a skipped batch to the current diagnostic owner")
        RemoteConfig.snapshot.on = false
        require(Trial.admission(for: fresh, rankedHashes: []) == nil, "feature revoked while diagnostics still on")
        let first = try row("1080p WEB-DL", file: 1)
        let second = try row("2160p WEB-DL", file: 2)
        let displayWorker = StreamRanking.WorkerPreferences(source: prefs(avoid: [], behavior: "rank"),
                                                             audioLanguages: [], isKids: false)
        let provisional = StreamRanking.capturedPresentation([group([second], id: "waiting")],
            preferences: displayWorker, continuity: nil, pin: nil, sticky: nil,
            providerPenalty: nil, debridCachedHashes: [], manualOnlyGroups: ["waiting"])
        require(provisional.0.flatMap(\.streams) == [second] && provisional.1 == nil,
                "a playable provisional server row is manual only")
        let mixed = StreamRanking.capturedPresentation([group([second], id: "waiting"), group([first])],
            preferences: displayWorker, continuity: nil, pin: nil, sticky: nil,
            providerPenalty: nil, debridCachedHashes: [], manualOnlyGroups: ["waiting"])
        require(mixed.0.count == 2 && mixed.1 == first, "the waiting server leaves eligible settled picks intact")
        let fallback = try row("Unrelated.Movie.2021.1080p.WEB-DL")
        let matching = try row("Ocean.Festival.2026.2160p.WEB-DL")
        let strict = StreamRanking.capturedPresentation([group([fallback]), group([matching], id: "pending")],
            preferences: displayWorker, continuity: nil, pin: nil, sticky: nil,
            providerPenalty: nil, debridCachedHashes: [],
            titleMatch: SourceTitleMatch.Target(title: "Private Ocean Festival", year: 2026),
            titleMatchThreshold: 90, manualOnlyGroups: ["pending"])
        require(strict.0.count == 2 && strict.1 == fallback, "a provisional title match cannot hide the only settled fallback")
        let archive = try stream(#"{"rarUrls":[["opaque",4]]}"#)
        let low = try stream(#"{"name":"Film.2024.480p.CAM","url":"https://fixture.invalid/cam.mp4"}"#)
        let sorted = StreamRanking.capturedPresentation([group([archive, low])], preferences: displayWorker,
            continuity: nil, pin: nil, sticky: nil, providerPenalty: nil, debridCachedHashes: [])
        require(sorted.0.flatMap(\.streams) == [low, archive] && sorted.1 == low,
            "an unavailable archive cannot outrank an admitted low quality row")
        let provider = "https://one.invalid/manifest.json"
        let ordinary = try stream(#"{"name":"Movie","url":"https://fixture.invalid/unknown.mp4"}"#)
        var otherPin = SourcePin(addon: "private", quality: "Other", flavor: "", bingeGroup: "")
        otherPin.installation = PlaybackInstallation.pinToken(for: provider, profile: "owner")
        let entry = ResolvedPin(pin: otherPin, scope: .entry, profile: "owner")
        require(score(low, displayWorker.source) < 0 && StreamRanking.qualityLabel(low) != "Other"
            && StreamRanking.qualityLabel(archive) == "Other", "fixture has a negative film and a same-provider Other notice")
        for bound in [entry, ResolvedPin(pin: otherPin, scope: .global, profile: "owner")] {
            require(StreamRanking.pinBonus(ordinary, addon: "private", groupID: provider, pin: bound) == 1_000_000,
                    "an ordinary Other row keeps the saved pin")
            require(!SourcePinStore.matches(archive, addon: "private", groupID: provider, pin: bound)
                && StreamRanking.pinBonus(archive, addon: "private", groupID: provider, pin: bound) == 0,
                    "an unavailable archive cannot match the saved pin")
        }
        let pinnedSort = StreamRanking.capturedPresentation([group([archive, low], id: provider)], preferences: displayWorker,
            continuity: nil, pin: entry, sticky: nil, providerPenalty: nil, debridCachedHashes: [])
        require(pinnedSort.0.flatMap(\.streams) == [low, archive] && pinnedSort.1 == low,
                "a saved Other pin cannot float a notice above a negative-scoring film")
        let movie = SourceTitleMatch.Target(title: "Example Movie", year: 2024)
        let other = try stream(#"{"name":"Different.Film.2024.1080p.mkv","url":"https://fixture.invalid/other.mp4"}"#)
        let exact = try stream(#"{"name":"Example.Movie.2024.1080p.mkv","url":"https://fixture.invalid/exact.mp4"}"#)
        for order in [[other, archive], [archive, other]] {
            let restored = StreamRanking.titleMatched([group(order)], target: movie, threshold: 90)
            require(restored.flatMap(\.streams) == order, "a refusal cannot suppress the title fallback")
            let kept = StreamRanking.titleMatched([group(order), group([exact], id: "exact")], target: movie, threshold: 90)
            require(kept.flatMap(\.streams) == [archive, exact], "a real title match still filters the other film")
            let pending = StreamRanking.capturedPresentation([group(order), group([exact], id: "waiting")],
                preferences: displayWorker, continuity: nil, pin: nil, sticky: nil,
                providerPenalty: nil, debridCachedHashes: [], titleMatch: movie, titleMatchThreshold: 90,
                manualOnlyGroups: ["waiting"])
            require(pending.1 == other && pending.0.flatMap(\.streams).contains(archive)
                && pending.0.flatMap(\.streams).contains(exact),
                "a refusal next to a pending match preserves the settled choice")
        }
        let separate = StreamRanking.capturedPresentation([group([archive]), group([other], id: "other")],
            preferences: displayWorker, continuity: nil, pin: nil, sticky: nil, providerPenalty: nil,
            debridCachedHashes: [], titleMatch: movie, titleMatchThreshold: 90)
        require(separate.1 == other && separate.0.count == 2, "an archive-only provider cannot hide a film")
        let third = try row("1080p WEB-DL", file: 3, hash: "instant")
        let hidden = try row("hidden 2160p")
        let cam = try row("1080p CAM")
        let trailer = try stream(#"{"ytId":"private","name":"2160p"}"#)
        let unplayable = try stream(#"{"name":"private"}"#)
        let groups = [group([first, hidden, second, cam, third, first, trailer, unplayable])]
        guard let sample = fixture(groups, cached: ["instant"]) else { preconditionFailure("eligible fixture") }
        let expected = #"{"kind":"streams","ranked":[{"raw_index":1},{"raw_index":2},{"raw_index":0},{"raw_index":3}]}"#
        let projection: @Sendable (String) throws -> String = { request in
            let fields = try JSONSerialization.jsonObject(with: Data(request.utf8)) as? [String: Any]
            precondition(Set(fields?.keys.map { $0 } ?? []) == ["kind", "contentKind", "prefs", "streams", "cached"])
            precondition(fields?["kind"] as? String == "streams" && fields?["contentKind"] as? String == "movie")
            precondition((fields?["prefs"] as? [String: Any])?.isEmpty == true)
            let titles = ["1080p WEB-DL", "2160p WEB-DL", "1080p WEB-DL", "1080p WEB-DL"]
            precondition(fields?["streams"] as? [[String: String]] == titles.map { ["title": $0] })
            precondition(fields?["cached"] as? [Bool] == [false, false, true, false])
            return expected
        }
        let report = Trial.compare(sample, resolve: projection)
        require(sample.ranked.map { $0.stream.fileIdx } == [3, 2, 1, 1] &&
                report.agreement == 2 && report.count == 4, "host keeps cached row first, native fixture puts 2160p first, ties stable")
        let changed = Trial.compare(sample, resolve: { _ in
            #"{"kind":"streams","ranked":[{"raw_index":2},{"raw_index":1},{"raw_index":0},{"raw_index":3}]}"#
        })
        require(changed.agreement == 4, "equal positions agree without a host override")
        let equal = try row("unknown")
        let pair = fixture([group([equal]), group([equal], id: "B")], episode: true)!
        let two = #"{"kind":"streams","ranked":[{"raw_index":0},{"raw_index":1}]}"#
        require(Trial.compare(pair, resolve: { query in
            precondition(query.contains("series") && !query.contains("private"))
            return two
        }).agreement == 2, "same title and equal handles at two separate provider positions")
        for bad in ["", "{}", "[]", two.replacingOccurrences(of: "streams", with: "other"),
                    two.replacingOccurrences(of: "{\"kind\"", with: "{\"error\":\"failed\",\"kind\""),
                    #"{"kind":"streams","ranked":[{"raw_index":0}]}"#,
                    #"{"kind":"streams","ranked":[{"raw_index":0},{"raw_index":1},{"raw_index":2}]}"#,
                    #"{"kind":"streams","ranked":[{"raw_index":0},{"raw_index":1}],"unexpected":true}"#,
                    String(repeating: " ", count: 132_000) + two] +
                   ["0", "2", "-1", "true", "1.0", "1.25", "\"1\"", "null", "1e70"].map({
                       two.replacingOccurrences(of: ":1}", with: ":\($0)}")
                   }) {
            precondition(Trial.compare(pair, resolve: { _ in bad }).agreement == nil)
        }
        enum Failure: Error { case unavailable }
        require(Trial.compare(pair, resolve: { _ in throw Failure.unavailable }).agreement == nil,
                "malformed, incomplete, error and failed replies rejected")
        let long = try row(String(repeating: "x", count: 1024))
        require(fixture([group([first])]) == nil &&
                fixture([group(Array(repeating: first, count: 64))]) != nil &&
                fixture([group(Array(repeating: first, count: 65))]) == nil &&
                fixture([group([first, long])]) == nil, "sample and input label bounds")
        for (low, high) in [("1080p", "1440p"), ("540p", "576p")] {
            let mixed = fixture([try group([row(low), row(high)])])!
            require(Trial.compare(mixed, resolve: { _ in two }).agreement == 0, "host preserves \(high) ahead of \(low)")
            #if canImport(VortxEngine)
            require(Trial.compare(mixed).agreement == 0, "native grade difference remains observable")
            #endif
        }
        #if canImport(VortxEngine)
        for _ in 0..<1000 { precondition(Trial.compare(sample).agreement == 2) }
        print("PASS: 1000 local native comparisons through the production adapter")
        #else
        require(Trial.compare(sample).agreement == nil, "unavailable runtime")
        #endif
        RemoteConfig.snapshot.on = true
        let always = { @MainActor @Sendable () -> Bool in true }
        let oversizeReports = OSAllocatedUnfairLock(initialState: [String]())
        let skip: @MainActor @Sendable (Trial.Report) -> Void = { report in
            precondition(report.overLimit && report.agreement == nil)
            oversizeReports.withLock { $0.append(report.diagnostic) }
        }
        let neverOpen: @Sendable () throws -> Trial.Connection = { preconditionFailure("Opened an oversized comparison") }
        let worker = StreamRanking.WorkerPreferences(source: prefs(avoid: ["hidden"], behavior: "rank"), audioLanguages: [], isKids: true)
        for count in [63, 64, 65, 112] {
            let preferred = try row("2160p BluRay", file: count)
            let groups = [group(Array(repeating: first, count: count - 1) + [preferred])]
            var batch: Trial.Batch?
            let host = StreamRanking.capturedPresentation(groups, preferences: worker,
                continuity: nil, pin: nil, sticky: nil, providerPenalty: nil, debridCachedHashes: [])
            let observed = StreamRanking.capturedPresentation(groups, preferences: worker,
                continuity: nil, pin: nil, sticky: nil, providerPenalty: nil, debridCachedHashes: [],
                observeOrder: { rows, chosen in
                    batch = Trial.Batch(groups: rows, ranked: chosen, cachedHashes: [], episode: false)
                })
            precondition(host.0 == observed.0 && host.1 == observed.1)
            precondition(observed.0.flatMap(\.streams).count == count && observed.1 == preferred)
            guard let batch else { preconditionFailure("Dropped batch") }
            if count <= 64 {
                precondition(batch.input?.ranked.count == count)
            } else {
                precondition(batch.input == nil)
                _ = Trial.start(batch, mode: .legacy, current: always, open: neverOpen, consume: skip)
                _ = Trial.start(batch, mode: .legacy, current: { false }, open: neverOpen, consume: skip)
                VXProbe.enabled = false
                _ = Trial.start(batch, mode: .legacy, current: always, open: neverOpen, consume: skip)
                VXProbe.enabled = true
            }
        }
        precondition(oversizeReports.withLock { $0 } == Array(repeating: "source order skipped=over_limit", count: 2))
        let cacheBatch = Trial.Batch(groups: pair.groups, ranked: pair.ranked, cachedHashes: many, episode: false)!
        precondition(cacheBatch.input == nil && fixture(pair.groups, cached: many) == nil)
        RemoteConfig.snapshot.grades = true
        let prior = Trial.oversizedGrades
        _ = Trial.start(cacheBatch, mode: .grades, current: always, open: neverOpen, consume: { Trial.recordGrade($0) })
        precondition(Trial.oversizedGrades == prior + 1 && Trial.latestGradeReport?.overLimit == true)
        RemoteConfig.snapshot.grades = false
        print("PASS: 63/64/65/112 rows keep the late preferred release, skips require consent and never open the runtime")
        let messages = OSAllocatedUnfairLock(initialState: [String]())
        let record: @MainActor @Sendable (Trial.Report) -> Void = { report in
            messages.withLock { $0.append(report.diagnostic) }
        }
        require(Trial.start(sample, current: { false }, resolve: { _ in preconditionFailure() }, consume: record) == nil,
                "disabled or stale at admission")
        for cancel in [false, true] {
            let owner = OSAllocatedUnfairLock(initialState: true)
            let entered = AsyncStream<Void>.makeStream()
            let gate = DispatchSemaphore(value: 0)
            let job = Trial.start(sample, current: { owner.withLock { $0 } }, resolve: { request in
                entered.continuation.yield(())
                precondition(gate.wait(timeout: .now() + 5) == .success)
                return try projection(request)
            }, consume: record)!
            for await _ in entered.stream { break }
            precondition(Trial.start(sample, current: always, resolve: projection, consume: record) == nil)
            if cancel { job.cancel() } else { owner.withLock { $0 = false } }
            gate.signal()
            await job.value
            precondition(messages.withLock { $0.isEmpty })
        }
        await Trial.start(sample, current: always, resolve: projection, consume: record)?.value
        await Trial.start(sample, current: always, resolve: { _ in "private" }, consume: record)?.value
        try await checkGrades(sample, pair: pair)
        try await checkGradeLabels()
        let result = messages.withLock { $0 }
        require(result.count == 2 && result[0].contains("agreement=2/4") && result[1].contains("rejected") &&
                !result.joined().contains("private"), "bounded worker discards cancelled and stale replies, emits only counts and time")
    }
}
