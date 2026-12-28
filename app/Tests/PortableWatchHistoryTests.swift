import Foundation

@main
struct PortableWatchHistoryTests {
    private static func strictInputFixtures() throws {
        typealias History = PortableWatchHistory
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let row = #"{"type":"series","metaId":"kitsu:42","videoId":"kitsu:42:1","title":"Example","watchedAt":"2024-02-29T02:03:04.123456789Z","watched":true,"offsetMs":0,"durationMs":31536000000,"timesWatched":0}"#
        let json = #"{"format":"vortx.watch-history","version":1,"entries":[\#(row)]}"#
        let header = "type,metaId,videoId,title,watchedAt,watched,offsetMs,durationMs,timesWatched\r\n"
        let csv = "series,kitsu:42,kitsu:42:1,\"  Tea, \"\"hot\"\"  \",2024-02-29T02:03:04Z,true,0,31536000000,1"
        func reject(_ data: Data, as format: History.Format = .json, line: UInt = #line) {
            precondition((try? History.read(data, as: format, now: now)) == nil,
                         "Accepted invalid portable history", line: line)
        }
        func mutated(_ from: String, _ to: String) -> Data {
            let text = json.replacingOccurrences(of: from, with: to)
            precondition(text != json)
            return Data(text.utf8)
        }
        let valid = try History.read(Data(("\u{FEFF}" + json).utf8), as: .json, now: now)
        precondition(valid.entries.first?.watchedAt == "2024-02-29T02:03:04Z")
        precondition(valid.entries.first?.timesWatched == 1)
        let escaped = try History.read(mutated(#""title":"Example""#, #""\u0074itle":"  A \uD83E\uDE90  ""#), as: .json, now: now)
        precondition(escaped.entries.first?.title == "  A 🪐  ")
        let preserved = try History.read(Data((header + csv + "\r\n").utf8), as: .csv, now: now)
        precondition(preserved.entries.first?.title == "  Tea, \"hot\"  ")
        for good in ["Magnet: A Story", "  Data:  42  ", "Normal:film", "  Two  "] {
            let parsed = try History.read(mutated("Example", good), as: .json, now: now)
            precondition(parsed.entries.first?.title == good)
        }
        for encoding: String.Encoding in [.utf16LittleEndian, .utf16BigEndian, .utf32LittleEndian, .utf32BigEndian] {
            reject(json.data(using: encoding)!)
            reject((header + csv).data(using: encoding)!, as: .csv)
        }
        reject(Data([0xef, 0xbb, 0xbf, 0xff]) + Data(json.utf8))
        for (from, to) in [
            (#""version":1"#, #""version":1,"ignored":null"#),
            (#""version":1"#, #""version":1,"\u0076ersion":1"#),
            (#""title":"Example""#, #""title":"Example","title":"Other""#),
            (#""title":"Example""#, #""title":"Example","\u0074itle":"Other""#),
            (#""title":"Example""#, #""title":"Example","unknown":false"#),
            (#""title":"Example","#, ""), (#""title":"Example""#, #""title":"\uD800""#),
            (#""version":1"#, #""version":1.0"#), (#""watched":true"#, #""watched":1"#),
            (#""watched":true"#, #""watched":"true""#), ("}]", "},]"), ("]}", "],}"),
            ("}]}", ",}]}"), ("]}", "]} {}"), ("2024-02-29", "2023-02-29"),
            ("T02:03:04.123456789Z", "T02:03:04.Z"), ("123456789Z", "1234567890Z"),
            ("T02:03:04.123456789Z", "T02:03:04+00:00"), ("T02", "T24"),
            ("2024-02-29T02:03:04.123456789Z", "1970-01-01T00:00:00Z"),
        ] { reject(mutated(from, to)) }
        for badNumber in ["-0", "00", "1.0", "1e0", "1E+0", "true", #""1""#, "9223372036854775808"] {
            reject(mutated(#""offsetMs":0"#, #""offsetMs":\#(badNumber)"#))
        }
        for id in ["magnet:123", "FILE:foo", "http:1", "https", "vortx:1", "stremiox:2", "data:3",
                   "constructor", "test:prototype", "abc:__proto__", "toString", "abc:valueOf", "hasOwnProperty"] {
            reject(mutated("kitsu:42", id))
            reject(Data((header + csv.replacingOccurrences(of: "kitsu:42", with: id)).utf8), as: .csv)
        }
        for title in ["file:foo", "  MAGNET:?xt=urn:example", "magnet: ?xt", "magnet:", "stremiox:watch",
                      "vortx:watch", "data:sample", "http:example", "text https://example.invalid", "  "] {
            reject(mutated("Example", title))
            reject(Data((header + csv.replacingOccurrences(of: "  Tea, \"\"hot\"\"  ", with: title)).utf8), as: .csv)
        }
        let film = row.replacingOccurrences(of: "series", with: "movie").replacingOccurrences(of: "kitsu:42:1", with: "kitsu:42")
        let conflicting = row.replacingOccurrences(of: #""metaId":"kitsu:42""#, with: #""metaId":"kitsu:42:1""#)
        for second in [film, conflicting] {
            reject(mutated(row, row + "," + second))
            reject(mutated(row, second + "," + row))
        }
        let movieCSV = csv.replacingOccurrences(of: "series", with: "movie").replacingOccurrences(of: "kitsu:42:1", with: "kitsu:42")
        for bad in [header + csv + "\r\n" + movieCSV, header + csv + "\r", header + "\n" + csv,
                    header + csv + "\n\n", header + csv + "\r" + csv] {
            reject(Data(bad.utf8), as: .csv)
        }
    }

    private static func scopedHistory() throws {
        typealias History = PortableWatchHistory
        let state = Data("""
        {"history":[{"metaId":"show","videoId":"show:1:3","name":"  A title  ","type":"series","updatedAt":1620000011,"watched":true},
                    {"metaId":"show","videoId":"show:1:2","offsetMs":300,"updatedAt":1620000010,"watched":false}],
         "continueWatching":[{"metaId":"show","videoId":"show:1:2","offsetMs":300,"updatedAt":1620000010,"watched":false}],
         "resumeById":{"show:1:1":{"offsetMs":200,"updatedAt":1620000001},
                       "show:1:2":{"offsetMs":300,"updatedAt":1620000010},
                       "show:1:4":{"offsetMs":200,"updatedAt":1620000002},
                       "show:1:5":{"offsetMs":300,"updatedAt":1620000002},"gone":null}}
        """.utf8)
        let library = Data("""
        {"items":[{"id":"show","type":"series","kind":"standard","name":"The Show"}],
         "watchContexts":{"show:1:1":{"metaId":"show","videoId":"show:1:1","poster":"private","name":"Known","durationMs":800,"updatedAt":1620000001},
            "show:1:4":{"metaId":"show","videoId":"show:1:4"},"show:1:5":{"metaId":"show","videoId":"show:1:5"},
            "other:2":{"metaId":"other","videoId":"other:2","type":"series"}},
         "watchLog":{"show:1:4":{"reset_at":1620000003},"show:1:5":{"removed_at":1620000004}}}
        """.utf8)
        let scoped = try History.Snapshot(playback: state, library: library)
        let file = try scoped.export()
        precondition(file.entries.map(\.videoId) == ["show:1:3", "show:1:2", "show:1:1"])
        precondition(file.entries.map(\.title) == ["  A title  ", "The Show", "Known"])
        precondition(file.entries.filter(\.watched).count == 1 && file.entries.last?.durationMs == 800)
        let exported = try file.encoded(as: .json)
        precondition(!String(decoding: exported, as: UTF8.self).contains("private"))
        let repeatPlan = try scoped.plan(file)
        precondition(repeatPlan.count == 0 && repeatPlan.unchanged == 3)
        func read(_ rows: String) throws -> History {
            try History.read(Data(("type,metaId,videoId,title,watchedAt,watched,offsetMs,durationMs,timesWatched\n" + rows).utf8), as: .csv)
        }
        let newer = try read("""
        series,show,show:1:1,show,2023-01-01T00:00:00Z,false,500,0,0
        series,show,show:1:4,show,2020-01-01T00:00:00Z,false,200,0,0
        series,show,show:1:5,show,2020-01-01T00:00:00Z,false,200,0,0
        """)
        let plan = try scoped.plan(newer)
        precondition(plan.count == 1 && plan.unchanged == 2)
        let doc = try JSONSerialization.jsonObject(with: plan.document()) as! [String: Any]
        let local = (doc["contexts"] as! [String: [String: Any]])["show:1:1"]!
        precondition(local["poster"] as? String == "private" && local["durationMs"] as? Int == 800)
        precondition(local["name"] as? String == "Known")
        for id in ["show", "other"] {
            let conflict = try read("movie,\(id),\(id),Movie,2024-01-01T00:00:00Z,true,0,0,1")
            do {
                _ = try scoped.plan(conflict)
                fatalError("Overwrote an existing series as a movie")
            } catch History.Failure.invalid {}
        }
    }

    private static func sharedFixtures() throws {
        typealias History = PortableWatchHistory
        let base = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("tests/fixtures/portable-history")
        func fixture(_ name: String) throws -> Data {
            try Data(contentsOf: base.appendingPathComponent(name))
        }
        struct Expected: Decodable { let entries: [History.Entry] }
        let expected = try JSONDecoder().decode(Expected.self, from: fixture("shared-expected.json")).entries
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        for source in [History.Format.csv, .json] {
            let history = try History.read(fixture("shared-valid.\(source.rawValue)"), as: source, now: now)
            precondition(history.entries == expected && expected.count == 5)
            for destination in [History.Format.csv, .json] {
                let roundTrip = try History.read(history.encoded(as: destination), as: destination, now: now)
                precondition(roundTrip.entries == expected)
            }
        }
        let trakt = try fixture("trakt-v1.json")
        let events = try History.readTrakt(trakt, now: now)
        let plays = try JSONDecoder().decode(Expected.self, from: fixture("trakt-v1-expected.json"))
        precondition(events.entries == plays.entries && events.duplicates == 2 && events.skipped == 6)
        precondition((try? History.read(trakt, as: .json, now: now)) == nil)
        let own = try fixture("shared-valid.json")
        precondition((try? History.readTrakt(own, now: now)) == nil)
        let linked = try History.Snapshot(
            playback: Data(#"{"history":[],"continueWatching":[{"type":"movie","metaId":"tmdb:11","updatedAt":1800000000,"offsetMs":1}]}"#.utf8),
            library: Data(#"{"resumeVault":{"aliases":{"tt0000101":"tmdb:11","tmdb:22":"tt0000212"}},"watchLog":{"tmdb:22:0:2":{"removed_at":1800000000}}}"#.utf8))
        let linkedPlan = try linked.plan(events)
        precondition(linkedPlan.count == 1 && linkedPlan.unchanged == 2, "Linked progress or a reset would be lost")
        let emptyPlayback = Data(#"{"history":[],"continueWatching":[]}"#.utf8)
        for library in [
            #"{"resumeVault":{"aliases":{"tt0000101":"tmdb:11"}},"items":[{"kind":"standard","id":"tmdb:11","type":"series"}]}"#,
            #"{"resumeVault":{"aliases":{"tt0000101":"tmdb:11","tt0000212":"tmdb:11"}}}"#,
            #"{"resumeVault":{"aliases":{"tt0000212:0:2":"tt0000212:1:2"}}}"#,
            #"{"resumeVault":{"aliases":{"tt0000101":"tmdb:11","tmdb:11":"id:22"}},"watchLog":{"id:22":{"removed_at":1800000000}}}"#,
            #"{"resumeVault":{"aliases":{"tt0000101":"tmdb:11","tmdb:11":"tt0000101"}}}"#
        ] {
            let conflict = try History.Snapshot(playback: emptyPlayback, library: Data(library.utf8))
            precondition((try? conflict.plan(events)) == nil, "Accepted ambiguous linked tracker identities")
        }
        let unsafe = try JSONDecoder().decode([String].self, from: fixture("trakt-v1-invalid.json"))
        for (index, text) in unsafe.enumerated() {
            precondition((try? History.readTrakt(Data(text.utf8), now: now)) == nil, "Accepted unsafe row \(index)")
        }
        let movie = #"{"type":"movie","watched_at":"2024-02-29T12:00:00Z","movie":{"ids":{"imdb":"tt0000101"},"title":"Tea"}}"#
        let oversized = Data(("[" + String(repeating: movie + ",", count: 50_000) + movie + "]").utf8)
        do { _ = try History.readTrakt(oversized, now: now); fatalError("Accepted too many events") }
        catch History.Failure.tooLarge {}
        let state = Data(#"{"history":[],"continueWatching":[{"type":"movie","metaId":"tt0000101","updatedAt":1800000000,"offsetMs":1}]}"#.utf8)
        let snapshot = try History.Snapshot(playback: state,
            library: Data(#"{"watchLog":{"tt0000212:0:2":{"removed_at":1800000000}}}"#.utf8))
        let plan = try snapshot.plan(events)
        precondition(plan.count == 1 && plan.unchanged == 2)
        let reviewed = plan.reviewed(from: events)
        precondition(reviewed.entries == [plays.entries[0]] && reviewed.duplicates == 2 && reviewed.skipped == 6)
        let stored = try plan.document()
        let doc = try JSONSerialization.jsonObject(with: stored) as! [String: Any]
        let replay = try History.Snapshot(playback: state, library: JSONSerialization.data(withJSONObject: [
            "watchLog": doc["log"]!, "watchContexts": doc["contexts"]!
        ])).plan(reviewed)
        precondition(replay.count == 0 && replay.unchanged == 1)
        let invalid = try JSONSerialization.jsonObject(with: fixture("shared-invalid.json")) as! [String: Any]
        func reject(_ entries: [Any]) throws {
            let document = try JSONSerialization.data(withJSONObject: [
                "format": "vortx.watch-history", "version": 1, "entries": entries
            ])
            precondition((try? History.read(document, as: .json, now: now)) == nil)
        }
        for row in invalid["rows"] as! [Any] { try reject([row]) }
        for pair in invalid["pairs"] as! [[Any]] {
            try reject(pair)
            try reject(Array(pair.reversed()))
        }
    }

    private static func completedPlayhead() throws {
        let playback = Data("""
        {"history":[{"metaId":"tt9","type":"movie","updatedAt":1234567890,"watched":true,
        "offsetMs":0,"durationMs":5000}],"continueWatching":[]}
        """.utf8)
        for (resume, position, expected) in [(1234567890, 1, 1), (1234567889, 30, 0),
                                             (1234567891, 30, 0), (1234567890, 5001, 0)] {
            let library = Data("""
            {"watchLog":{"tt9":{"watched_at":1234567890,"resume_at":\(resume),"resume_ms":\(position)}}}
            """.utf8)
            let file = try PortableWatchHistory.Snapshot(playback: playback, library: library).export()
            precondition(file.entries.first?.offsetMs == Int64(expected), "Completed title exported an unrelated position")
        }
    }

    static func main() throws {
        try sharedFixtures()
        try completedPlayhead()
        try scopedHistory()
        try strictInputFixtures()
        typealias History = PortableWatchHistory
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let header = "type,metaId,videoId,title,watchedAt,watched,offsetMs,durationMs,timesWatched"
        let row = "series,tt0903747,tt0903747:1:2,Example,2026-12-01T02:03:04Z,true,0,2600000,1"
        let movie = "movie,tt0123456,tt0123456,巴士,2026-12-02T02:03:04Z,false,525000,5600000,0"
        let quoted = row.replacingOccurrences(of: "Example", with: "\"A, \"\"B\"\"\r\nΔ\"")
        func read(_ input: String, _ format: History.Format = .csv) throws -> History {
            try History.read(Data(input.utf8), as: format, now: now)
        }
        func rejects(_ input: String, _ format: History.Format = .csv) {
            do {
                _ = try read(input, format)
                fatalError("Invalid watch history accepted")
            } catch { }
        }
        let history = try read("\u{feff}\(header)\r\n\(quoted)\r\n\(movie)\r\n\(quoted)\r\n")
        precondition(history.entries.count == 2 && history.duplicates == 1)
        precondition(history.entries.first(where: { $0.metaId == "tt0903747" })?.title == "A, \"B\"\r\nΔ")
        for format in [History.Format.csv, .json] {
            let copy = try History.read(history.encoded(as: format), as: format, now: now)
            precondition(copy.entries == history.entries && copy.duplicates == 0)
        }
        let json = try String(decoding: history.encoded(as: .json), as: UTF8.self)
        for (from, to) in [("vortx.watch-history", "other"), ("\"version\":1", "\"version\":2"),
                           ("\"watched\":true", "\"watched\":1"), ("525000", "-525000")] {
            let bad = json.replacingOccurrences(of: from, with: to)
            precondition(bad != json)
            rejects(bad, .json)
        }
        let spreadsheet = try read(header + "\n" + row.replacingOccurrences(of: "Example", with: "  =2+2"))
        let csv = try String(decoding: spreadsheet.encoded(as: .csv), as: UTF8.self)
        precondition(csv.contains("'  =2+2"))
        let cleanCopy = try read(csv)
        precondition(cleanCopy.entries == spreadsheet.entries)
        for name in ["'Quoted", "'=literal", "@user", "+12", "\tword", "🪐 Movie"] {
            let input = try read(header + "\n" + row.replacingOccurrences(of: "Example", with: name), .csv)
            let output = try History.read(input.encoded(as: .csv), as: .csv, now: now)
            precondition(output.entries == input.entries)
        }
        let newer = row.replacingOccurrences(of: "12-01", with: "12-03").replacingOccurrences(of: "Example", with: "New")
        for rows in [[row, newer], [newer, row]] {
            let combined = try read(([header] + rows).joined(separator: "\n"))
            precondition(combined.entries.count == 1 && combined.entries.first?.title == "New")
        }
        for (field, replacement) in [(0,"anything"),(1,"https://example.test"),(1,"constructor"),
                                     (2,"tt0903748:1:2"),(2,"tt0903747:1:2:3"),(2,"tt0903747::2"),
                                     (3,""),(3,"\"broken"),(3,"ab\"cd"),(3,"\"bad\"stray"),(3,"a\0b"),
                                     (4,"2025-02-30T01:00:00Z"),(4,"2077-10-01T00:00:00Z"),
                                     (4,"2026-12-01T02:03:04Zgarbage"),(5,"1"),(5,"false"),
                                     (6,"-1"),(6,"12.3"),(6,"3000000"),(7,"31536000001"),
                                     (8,"1000001"),(8,"18446744073709551616")] {
            var columns = row.components(separatedBy: ",")
            columns[field] = replacement
            rejects([header, movie, columns.joined(separator: ",")].joined(separator: "\n"))
        }
        rejects(header)
        rejects(header + "\n" + row + ",extra")
        rejects(header + "\n" + movie + "\n" + movie.replacingOccurrences(of: "movie,", with: "series,"))
        rejects(header + "\n" + String(repeating: row + "\n", count: 50_001))
        let sample = """
        {"history":[{"metaId":"tt0903747","videoId":"tt0903747:1:2","name":"Example","type":"series",
        "poster":"https://example.test/private","offsetMs":0,"durationMs":2600000,"updatedAt":1796090584,"timesWatched":1,"watched":true},
        {"metaId":"https://user.test/abcd","type":"movie","name":"This row must not leave","updatedAt":1234}],
        "continueWatching":[{"metaId":"tt0123456","type":"movie","name":"https://example.test/private","offsetMs":525000,
        "durationMs":5600000,"updatedAt":1796176984,"watched":false},
        {"metaId":"tt0000001","type":"series","videoId":"tt0000001:1:3","offsetMs":0,"watched":false}]}
        """
        let snapshot = try History.export(playback: Data(sample.utf8), now: now)
        let exported = try String(decoding: snapshot.encoded(as: .json), as: UTF8.self)
        precondition(!exported.contains("private") && !exported.contains("https") && !exported.contains("must not leave"))
        precondition(snapshot.entries.count == 2 && snapshot.skipped == 1)
        let payload = try JSONSerialization.jsonObject(with: snapshot.document()) as! [String: Any]
        precondition(Set(payload.keys) == ["log", "contexts"])
        let log = payload["log"] as! [String: [String: Any]]
        let contexts = payload["contexts"] as! [String: [String: Any]]
        precondition(log["tt0903747:1:2"]?["watched_at"] as? Int == 1796090584)
        precondition(log["tt0123456"]?["resume_ms"] as? Int == 525000)
        precondition(log["tt0123456"]?["watched_at"] as? Int == 0)
        precondition(contexts["tt0123456"]?["videoId"] == nil)
        precondition(contexts["tt0903747:1:2"]?["metaId"] as? String == "tt0903747")
        print("Portable watch history round trips, escaping, limits, owner-free export and merge fields passed")
    }
}
