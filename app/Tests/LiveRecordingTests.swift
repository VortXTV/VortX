import Foundation

enum VortXEdgeAuth { static func sign(_ request: inout URLRequest) {} }

@main
enum LiveRecordingTests {
    static let channel = LiveGuideChannel(id: "news", type: "tv", name: "News", logo: nil,
                                          addonBase: "https://station.example/manifest.json")
    static let media = URL(string: "https://station.example/news/index.m3u8")!
    static let provider = Data(#"{"streams":[{"name":"News","url":"https://station.example/news/index.m3u8"}]}"#.utf8)
    @MainActor static var checks = 0
    @MainActor static var failures = 0

    @MainActor static func check(_ label: String, _ result: Bool) {
        if !result { print("FAIL  \(label)"); failures += 1; return }
        print("PASS  \(label)")
        checks += 1
    }

    // A single programme with an AVC elementary stream. The media payload is synthetic.
    static func packet(_ pid: Int, _ payload: [UInt8]) -> Data {
        var bytes = [0x47, UInt8(0x40 | pid >> 8), UInt8(pid & 255), 0x10] + payload
        bytes += [UInt8](repeating: 0xff, count: 188 - bytes.count)
        return Data(bytes)
    }

    static let ts = packet(0, [0, 0, 0xb0, 13, 0, 1, 0xc1, 0, 0, 0, 1, 0xe1, 0, 0xe8, 0xf9, 0x5e, 0x7d])
        + packet(256, [0, 2, 0xb0, 18, 0, 1, 0xc1, 0, 0, 0xe1, 1, 0xf0, 0, 0x1b, 0xe1, 1, 0xf0, 0, 0x4f, 0xc4, 0x3d, 0x1b])
        + packet(257, [0, 0, 1, 0xe0, 0, 0, 0x80, 0, 0, 0, 0, 1, 0x65])

    static func list(_ first: Int, count: Int = 4) -> String {
        "#EXTM3U\n#EXT-X-VERSION:3\n#EXT-X-TARGETDURATION:6\n#EXT-X-MEDIA-SEQUENCE:\(first)\n" +
            (first..<(first + count)).map { "#EXTINF:6.000,\nclip-\($0).ts\n" }.joined()
    }

    @MainActor static func main() async throws {
        try await testMedia()
        try testRules()
        try await testVault()
        try await testBreaks()
        testPlayback()
        try await testSession()
        try await testScheduledCapture()
        try await testScopedCapture()
        try await testGuideVeto()
        try await testRetirement()
        guard failures == 0 else { exit(1) }
        print("PASS  \(checks) live recording checks")
    }

    @MainActor static func testMedia() async throws {
        let endpoint = LiveRecordingSource.endpoint(channel, resource: "stream")
        check("only the exact selected provider can list sources",
              endpoint?.absoluteString == "https://station.example/stream/tv/news.json")
        for raw in ["https://u:p@station.example/manifest.json", "https://station.example/confidential/long-secret-config/path/manifest.json",
                    "http://station.example/manifest.json", "https://localhost/manifest.json", "https://station.example/manifest.json?a=b"] {
            let other = LiveGuideChannel(id: "news", type: "tv", name: "News", logo: nil, addonBase: raw)
            check("opaque or private provider refused", LiveRecordingSource.endpoint(other, resource: "stream") == nil)
        }
        let duplicated = Data(#"{"streams":[{"url":"https://station.example/news/index.m3u8","recordable":true,"recordable":false}]}"#.utf8)
        check("repeated permission fields cannot erase a denial", LiveRecordingSource.choices(duplicated).isEmpty)
        check("bare direct HLS offered", LiveRecordingSource.choices(provider).map(\.url) == [media])
        for field in [#""recordable":false"#, #""behaviorHints":{"allowRecording":false}"#, #""drm":true"#,
                      #""headers":{}"#, #""infoHash":"opaque""#, #""behaviorHints":{"proxyHeaders":{}}"#] {
            let body = Data("{\"streams\":[{\"url\":\"\(media)\",\(field)}]}".utf8)
            check("source restrictions fail closed", LiveRecordingSource.choices(body).isEmpty)
        }
        for field in [#""name":"Protected channel""#, #""description":"[RD] x""#, #""title":"DRM""#,
                      #""name":{"recordable":false}"#, #""description":"No recording""#] {
            let body = Data("{\"streams\":[{\"url\":\"\(media)\",\(field)}]}".utf8)
            check("contradictory transport or permission descriptions cannot imply a clear source", LiveRecordingSource.choices(body).isEmpty)
        }
        for id in ["magnet:demo", "cmd:demo", "debrid:demo", "torrent:demo"] {
            let other = LiveGuideChannel(id: id, type: "tv", name: "Demo", logo: nil, addonBase: channel.addonBase)
            check("non-channel identifiers cannot resolve streams", LiveRecordingSource.endpoint(other, resource: "stream") == nil)
        }
        for raw in ["http://station.example/a.m3u8", "https://user@station.example/a.m3u8",
                    "https://station.example/live/username/password/t.m3u8", "https://station.example/a.m3u8?q=signed",
                    "https://station.example/%2e%2e/a.m3u8", "https://127.0.0.1/x.m3u8", "https://station.example/x.mpd",
                    "https://debrid.example/news/a.m3u8", "https://station.example/resolve/live.m3u8",
                    "https://station.example/proxy/a.m3u8", "https://station.example/alice/hunter2/channel.m3u8",
                    "https://station.example/abcdefghijklmnopq/index.m3u8", "https://station.example/password/index.m3u8"] {
            check("credential-bearing, indirect or untrusted media refused", LiveRecordingSource.mediaURL(raw) == nil)
        }
        func parse(_ text: String) throws -> LiveRecordingPlaylist {
            try LiveRecordingPlaylist(data: Data(text.utf8), base: media)
        }
        let pdt = "#EXT-X-PROGRAM-DATE-TIME:2027-01-15T08:00:00Z\n"
        let nextDate = "#EXT-X-PROGRAM-DATE-TIME:2027-01-15T08:00:06Z\n"
        let dated = list(3).replacingOccurrences(of: "#EXTINF:", with: pdt + "#EXTINF:")
        let once = list(3).replacingOccurrences(of: "#EXT-X-MEDIA-SEQUENCE:3\n", with: "#EXT-X-MEDIA-SEQUENCE:3\n" + pdt)
        let repeated = once.replacingOccurrences(of: "clip-3.ts\n", with: "clip-3.ts\n" + nextDate)
        check("adjacent date-times must agree with segment duration", try parse(once).segments == parse(repeated).segments)
        for malformed in [dated, once.replacingOccurrences(of: pdt, with: pdt + nextDate),
                          once + pdt, once.replacingOccurrences(of: "00Z", with: "00Zbad")] {
            check("duplicate, inconsistent and dangling date-times are refused", (try? parse(malformed)) == nil)
        }
        let following = list(7).replacingOccurrences(of: "#EXT-X-MEDIA-SEQUENCE:7\n", with: "#EXT-X-MEDIA-SEQUENCE:7\n" + pdt)
        check("adjacent reload cannot reset the dated timeline", (try? parse(following).newSegments(after: parse(once))) == nil)
        let first = try parse(list(5))
        check("first read starts at the current edge", try first.newSegments(after: nil).map(\.sequence) == [8])
        let next = try parse(list(7))
        check("only new segments are requested", try next.newSegments(after: first).map(\.sequence) == [9, 10])
        check("equal reload consumes no bytes", try next.newSegments(after: next).isEmpty)
        for wrong in [list(5).replacingOccurrences(of: "clip-8.ts", with: "other.ts"), list(4), list(10)] {
            check("changed identity, regression and gaps stop", (try? parse(wrong).newSegments(after: first)) == nil)
        }
        for tag in ["#EXT-X-KEY:METHOD=AES-128,URI=\"key\"", "#EXT-X-SESSION-KEY:METHOD=SAMPLE-AES",
                    "#EXT-X-KEY:METHOD=NONE", "#EXT-X-MAP:URI=\"init.mp4\"", "#EXT-X-ENDLIST",
                    "#EXT-X-STREAM-INF:BANDWIDTH=500", "#EXT-X-BYTERANGE:3", "#EXT-X-DISCONTINUITY",
                    "#EXT-X-MEDIA-SEQUENCE:99", "#EXT-X-TARGETDURATION:10", "#EXT-X-GAP"] {
            check("unsafe playlist tag refused", (try? parse(list(3) + tag + "\n")) == nil)
        }
        for name in ["//other.example/a.ts", "https://other.example/b.ts", "../a.ts", "clip-4.ts", "a.ts?t=key", "a.mp4", "a%2ets"] {
            check("segment must be a unique plain sibling", (try? parse(list(3).replacingOccurrences(of: "clip-3.ts", with: name))) == nil)
        }
        for altered in [list(3) + "#EXT-X-VERSION:4\n", list(3).replacingOccurrences(of: "6.000", with: "6e0"),
                        list(3) + "#EXT-X-PROGRAM-DATE-TIME:broken\r#EXT-X-KEY:METHOD=AES-128"] {
            check("ambiguous tag grammar rejected", (try? parse(altered)) == nil)
        }
        for bad in ["#EXT-X-MEDIA-SEQUENCE:3\n", "#EXT-X-TARGETDURATION:6\n", "#EXTINF:6.000,\n"] {
            check("mandatory timing and sequence", (try? parse(list(3).replacingOccurrences(of: bad, with: ""))) == nil)
        }
        check("complete clear TS accepted", LiveRecordingPlaylist.clearTransportStream(ts))
        let service = packet(17, [0, 0x42, 0xf0, 0x25, 0, 1, 0xc1, 0, 0, 0xff, 1, 0xff, 0, 1, 0xfc, 0x80,
                                  0x14, 0x48, 0x12, 1, 6, 70, 70, 109, 112, 101, 103, 9, 83, 101, 114, 118, 105, 99,
                                  101, 48, 49, 0x77, 0x7c, 0x43, 0xca])
        check("service description is metadata, not a video packet", LiveRecordingPlaylist.clearTransportStream(service + ts))
        for offset in [0, 3, 191, 379, 381] {
            var bad = ts
            bad[offset] ^= 0xc0
            check("damaged or scrambled TS refused", !LiveRecordingPlaylist.clearTransportStream(bad))
        }
        check("truncation refused", !LiveRecordingPlaylist.clearTransportStream(ts.dropLast()))
        check("sync bytes alone are insufficient", !LiveRecordingPlaylist.clearTransportStream(packet(0, []) + packet(0, []) + packet(0, [])))
        check("multiview-only veto still permits recording",
              LiveResponsePermissions.recording.allows(["x-allow-multiview": "false"]))
        for (status, headers) in [(200, ["content-type": "application/json", "x-max-streams": "0"]),
                                  (200, ["content-type": "application/json", "x-max-streams": "1", "x-active-streams": "1"]),
                                  (200, ["content-type": "application/json", "x-active-connections": "1"]),
                                  (200, ["content-type": "application/json", "x-connection-limit": "0"]),
                                  (200, ["content-type": "application/json", "x-can-record": "false"]),
                                  (200, ["content-type": "application/json", "X-Copy-Protected": "true"]),
                                  (200, ["content-type": "application/json", "x-protected": "true"]),
                                  (200, ["content-type": "application/json", "x-hidden": "true"]),
                                  (200, ["content-type": "application/json", "x-geoblocked": "true"]),
                                  (200, ["content-type": "application/json", "x-available-in-region": "false"]),
                                  (200, ["content-type": "application/json", "X-Is-Drm-Protected": "true"]),
                                  (200, ["content-type": "application/json", "x-allow-time-shift": "false"]),
                                  (200, ["content-type": "application/json", "x-allow-recording": "false"]),
                                  (200, ["content-type": "text/html"]), (302, ["location": "https://other.example"]), (200, ["set-cookie": "x"]),
                                  (200, ["content-encoding": "gzip"]), (206, [:])] {
            let client = LiveRecordingClient { request, _ in
                .init(statusCode: status, headers: headers, body: provider)
            }
            let result = try? await client.sources(channel)
            check("redirects, cookies, compressed and partial replies refused", result == nil)
        }
    }
}

extension LiveRecordingTests {
    static let guide = """
    {"meta":{"id":"news","type":"tv","videos":[
        {"id":"a","title":"Morning News","seriesId":"breakfast","episodeId":"one","released":"2027-01-15T08:00:00Z"},
        {"id":"b","title":"Evening News","seriesId":"breakfast","episodeId":"one","isRerun":true,"released":"2027-01-15T09:00:00Z"},
        {"id":"c","title":"Other Stories","released":"2027-01-15T10:00:00Z"},
        {"id":"d","title":"Weekly Show","released":"2027-01-22T08:00:00Z"},
        {"id":"e","title":"Last Show","released":"2027-01-22T09:00:00Z"}
    ]}}
    """

    @MainActor static func testRules() throws {
        let rows = try LiveRecordingShow.guide(Data(guide.utf8), channel: channel)
        check("only attributed real IDs with a reliable next boundary", rows.map(\.programme.id) == ["a", "b", "d"])
        let first = rows[0], repeatShow = rows[1], nextWeek = rows[2]
        for altered in [guide.replacingOccurrences(of: "news", with: "other"),
                        guide.replacingOccurrences(of: "\"type\":\"tv\"", with: "\"type\":\"tv\",\"hasScheduledVideos\":false"),
                        guide.replacingOccurrences(of: "\"a\"", with: "\"b\""),
                        guide.replacingOccurrences(of: "09:00:00", with: "08:00:00")] {
            let rejected = try? LiveRecordingShow.guide(Data(altered.utf8), channel: channel)
            check("wrong station, disabled guide, duplicate ID or time cannot schedule",
                  rejected?.contains(where: { $0.event == first.event }) != true)
        }
        let once = LiveRecordingRule(show: first, kind: .once, before: 5, after: 10, skipReruns: true)
        let series = LiveRecordingRule(show: first, kind: .series, before: 0, after: 0, skipReruns: true)
        let weekly = LiveRecordingRule(show: first, kind: .weekly, before: 0, after: 0, skipReruns: true)
        let keyword = LiveRecordingRule(show: first, kind: .keyword, keyword: "NEWS", before: 0, after: 0, skipReruns: false)
        check("one-off is occurrence-specific", once.matches(first) && !once.matches(nextWeek))
        check("series follows provider identity and detects reruns", series.matches(repeatShow) && !series.matches(nextWeek) && repeatShow.rerun)
        check("weekly uses the same calendar weekday and time", weekly.matches(nextWeek) && !weekly.matches(repeatShow))
        let future = LiveRecordingRule(show: nextWeek, kind: .weekly, before: 0, after: 0, skipReruns: true)
        check("a future rule never records an earlier programme", !future.matches(first))
        check("keyword selects the whole word across shows", keyword.matches(first) && keyword.matches(repeatShow) && !keyword.matches(nextWeek))
        let encoded = String(decoding: try JSONEncoder().encode([once, series, weekly, keyword]), as: UTF8.self).lowercased()
        check("rules save only local identifiers and intervals",
              !["news", "breakfast", "one\"", "http", "station.example"].contains(where: encoded.contains))
        let before = first.programme.start.addingTimeInterval(-300)
        func due(_ rules: [LiveRecordingRule], _ at: Date, past: Set<String> = []) -> [LiveRecordingPlan] {
            LiveRecordingPlan.due(rules: rules, shows: rows, at: at, completed: past)
        }
        check("independent pre and post padding",
              due([once], before.addingTimeInterval(-1)).isEmpty && due([once], before).count == 1 &&
              due([once], first.programme.end.addingTimeInterval(599)).count == 1 &&
              due([once], first.programme.end.addingTimeInterval(600)).isEmpty)
        check("reruns and completed episodes are skipped by default", due([series], repeatShow.programme.start).isEmpty &&
              due([series], first.programme.start, past: [first.episode]).isEmpty)
        check("explicit rerun opt-in still deduplicates the same occurrence",
              due([keyword], repeatShow.programme.start, past: [first.episode]).count == 1 &&
              due([keyword], repeatShow.programme.start, past: [repeatShow.event]).isEmpty)
        let overlap = due([keyword, once, series], first.programme.end)
        check("overlapping shows share one deterministic priority list", overlap.map(\.event) == [first.event, repeatShow.event])
        check("multiple matching rules share one recording", due([series, keyword, once], first.programme.start).count == 1)
    }
}

extension LiveRecordingTests {
    @MainActor static func testVault() async throws {
        let directory = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
        let owner = LiveGuideChannel.digest("adult-A"), station = channel.stationKey
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let limits = LiveRecordingVault.Limits(seconds: 18, rolling: ts.count * 4, saved: ts.count * 5, reserve: 0)
        let store = LiveRecordingVault(root: directory, owner: owner, limits: limits)
        let mount = UUID()
        let guide = try LiveRecordingShow.guide(Data(guide.utf8), channel: channel)
        let rule = LiveRecordingRule(show: guide[0], kind: .daily, before: 2, after: 5, skipReruns: true)
        let plan = LiveRecordingPlan.due(rules: [rule], shows: guide, at: now, completed: [])[0]
        let empty = try await store.open(now: now)
        check("new owner is empty", empty.clips.isEmpty && empty.rules.isEmpty)
        let folder = directory.appendingPathComponent(owner, isDirectory: true)
        check("owner files excluded from backups", try folder.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup == true)
        try await store.save([rule])
        try await store.begin(mount, station: station, target: 6)
        for index in 0..<12 {
            let state = try await store.append(ts, seconds: 6, mount: mount)
            check("repeated duration rollover stays bounded", state.seconds == Double(min(index + 1, 3)) * 6)
        }
        let local = try await store.resource("live.m3u8", mount: mount)
        let text = String(decoding: local, as: UTF8.self)
        check("rolling playlist contains only current local media",
              text.contains("#EXT-X-MEDIA-SEQUENCE:9") && text.contains("11.ts") && !text.contains("http") && !text.contains("ENDLIST"))
        let old = try? await store.resource("8.ts", mount: mount)
        let latest = try await store.resource("11.ts", mount: mount)
        try await testLoopback(store, mount: mount)
        let stale = try? await store.resource("11.ts", mount: UUID())
        let path = try? await store.resource("../11.ts", mount: mount)
        check("evicted, stale and traversal paths rejected", old == nil && stale == nil && path == nil && latest == ts)
        try await store.record(mount, plan: plan, now: now)
        do {
            try await store.record(mount, plan: nil, now: now)
            check("second capture denied", false)
        } catch LiveRecordingFailure.conflict { check("one capture per connection", true) }
        for _ in 0..<5 { _ = try await store.append(ts, seconds: 6, mount: mount) }
        do {
            _ = try await store.append(ts, seconds: 6, mount: mount)
            check("saved byte limit enforced", false)
        } catch LiveRecordingFailure.full { check("saved byte limit enforced", true) }
        let saved = try await store.stop(mount, keep: true)
        let clip = saved.clips[0]
        check("continuous capture survives buffer rollover", clip.bytes == ts.count * 5 && clip.duration == 30 && clip.event == plan.event)
        check("retired mount cannot still read", (try? await store.resource("live.m3u8", mount: mount)) == nil)
        let export = try await store.export(clip, now: now)
        check("explicit export is the original TS bytes", try Data(contentsOf: export) == ts + ts + ts + ts + ts)
        let files = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
        check("temporary bytes removed at stop",
              files.filter { $0.pathExtension == "ts" }.map(\.standardizedFileURL.path) == [export.standardizedFileURL.path] &&
              !FileManager.default.fileExists(atPath: folder.appendingPathComponent("buffer").path))
        let json = try Data(contentsOf: files.first { $0.pathExtension == "json" }!)
        let metadata = String(decoding: json, as: UTF8.self)
        check("no addresses, raw owner, title or keyword in catalogue",
              !["adult-A", "News", "station.example", "m3u8", "http"].contains(where: metadata.contains))
        let other = LiveRecordingVault(root: directory, owner: LiveGuideChannel.digest("adult-B"), limits: limits)
        let otherLibrary = try await other.open(now: now)
        let crossOwner = try? await other.export(clip, now: now)
        check("account changes cannot adopt a capture", otherLibrary.clips.isEmpty && crossOwner == nil)
        let reloaded = LiveRecordingVault(root: directory, owner: owner, limits: limits)
        let library = try await reloaded.open(now: now)
        check("saved rules and recordings survive reopening", library.clips == [clip] && library.rules == [rule])
        let playback = UUID()
        try await reloaded.play(clip, mount: playback, now: now)
        let vod = try await reloaded.resource("live.m3u8", mount: playback)
        let data = try await reloaded.resource("4.ts", mount: playback)
        check("saved recording uses local indexed HLS", String(decoding: vod, as: UTF8.self).contains("#EXT-X-ENDLIST") && data == ts)
        _ = try await reloaded.stop(playback, keep: true)
        let later = now.addingTimeInterval(7 * 86_400)
        check("expired recording cannot be exported", (try? await reloaded.export(clip, now: later)) == nil)
        check("retention removes expired files and receipts", try await reloaded.open(now: later).clips.isEmpty &&
              !FileManager.default.fileExists(atPath: export.path))
        let next = UUID()
        try await reloaded.begin(next, station: station, target: 6)
        for _ in 0..<8 { _ = try await reloaded.append(ts, seconds: 1, mount: next) }
        try await reloaded.record(next, plan: nil, now: later)
        let short = try await reloaded.append(ts, seconds: 1, mount: next)
        check("byte cap also bounds short segments", short.seconds == 4)
        let revoked = try await reloaded.stop(next, keep: false)
        check("revocation discards uncommitted media", revoked.clips.isEmpty)
        let final = UUID()
        try await reloaded.begin(final, station: station, target: 6)
        try await reloaded.record(final, plan: nil, now: later)
        _ = try await reloaded.append(ts, seconds: 6, mount: final)
        let manual = try await reloaded.stop(final, keep: true).clips[0]
        let destination = try await reloaded.export(manual, now: later)
        try Data().write(to: destination)
        check("missing media cannot be replayed", (try? await reloaded.export(manual, now: later)) == nil)
        let deleted = try await reloaded.delete(manual)
        check("delete removes metadata and bytes", deleted.clips.isEmpty && !FileManager.default.fileExists(atPath: destination.path))
    }
}

extension LiveRecordingTests {
    @MainActor static func testPlayback() {
        let key = UUID()
        func request(_ path: String, host: String = "127.0.0.1:4100", method: String = "GET", extra: String = "") -> LiveRecordingRequest? {
            LiveRecordingRequest(header: "\(method) /\(path) HTTP/1.1\r\nHost: \(host)\r\n\(extra)\r\n", mount: key, port: 4100)
        }
        let name = "\(key.uuidString)/0.ts"
        let good = request(name)
        check("only exact mount-scoped loopback resources are served", good?.resource == "0.ts")
        check("listener rejects other origins, stale token and methods",
              request(name, host: "other.example") == nil && request(name, method: "PUT") == nil &&
              request("\(UUID().uuidString)/live.m3u8") == nil && request(name + "?url=other") == nil)
        let partial = request(name, extra: "Range: bytes=2-5\r\n")?.response(ts)
        check("local byte ranges are precise", partial?.suffix(4) == ts[2..<6] &&
              String(decoding: partial?.prefix(20) ?? Data(), as: UTF8.self).contains("206"))
        let head = request(name, method: "HEAD")?.response(ts)
        check("HEAD returns no content and never caches", head?.suffix(4) == Data("\r\n\r\n".utf8) &&
              String(decoding: head ?? Data(), as: UTF8.self).contains("no-store"))
        check("invalid ranges and parent components rejected", request(name, extra: "Range: bytes=999-\r\n")?.response(ts) == nil &&
              request("\(key.uuidString)/../0.ts") == nil)
        check("rewind clamps to the current rolling window", LiveRecordingSeek.back.target(first: 31, position: 33, end: 60) == 31)
        check("forward stays within available media", LiveRecordingSeek.forward.target(first: 31, position: 55, end: 60) == 60)
        check("return to live uses the current edge", LiveRecordingSeek.live.target(first: 31, position: 33, end: 62) == 62)
        check("invalid range cannot seek", LiveRecordingSeek.live.target(first: 31, position: 33, end: .infinity) == nil)
    }
}

extension LiveRecordingTests {
    private actor Reader {
        var requests: [String] = []
        var revoke = false
        var guideResponse = guide
        func setGuide(_ text: String) { guideResponse = text }
        func revokeSource() { revoke = true }
        func read(_ request: PinnedHTTPClient.Request) -> PinnedHTTPClient.Response {
            requests.append(request.url.path)
            let bytes: Data
            switch request.url.path {
            case "/stream/tv/news.json": bytes = revoke ? Data(#"{"streams":[]}"#.utf8) : provider
            case "/meta/tv/news.json": bytes = Data(guideResponse.utf8)
            case "/news/index.m3u8": bytes = Data(list(5).utf8)
            case "/news/clip-8.ts": bytes = ts
            default: bytes = Data()
            }
            let mime = request.url.pathExtension == "ts" ? "video/mp2t" :
                (request.url.pathExtension == "m3u8" ? "application/vnd.apple.mpegurl" : "application/json")
            return .init(statusCode: 200, headers: ["content-type": mime], body: bytes)
        }
    }

    @MainActor private final class Viewer {
        var current = true
        var hidden = false
        var restricted = false
        var privatePlayback = false
        var leased = false
        var opening: Bool { current && !restricted && !privatePlayback }
        var authority: LiveRecordingAuthority {
            .init(owner: LiveGuideChannel.digest("viewer-session"), channels: [channel],
                  current: { self.opening }, visible: { self.opening && !self.hidden && $0 == channel },
                  schedules: { self.opening && !self.hidden && $0 == channel },
                  claim: { self.leased = true; return true }, release: { self.leased = false })
        }
    }

    @MainActor static func testSession() async throws {
        let root = URL(fileURLWithPath: CommandLine.arguments[1]).appendingPathComponent("session")
        let viewer = Viewer(), reader = Reader()
        let client = LiveRecordingClient { request, _ in await reader.read(request) }
        let session = LiveRecordingSession(authority: viewer.authority, root: root, client: client,
                                             clock: { Date(timeIntervalSince1970: 1_800_000_000) })
        await session.open()
        check("single viewer acquired and authority opened", viewer.leased && session.page == .library)
        viewer.hidden = true
        await session.select(channel)
        viewer.hidden = false
        viewer.restricted = true
        await session.select(channel)
        viewer.restricted = false
        viewer.privatePlayback = true
        await session.select(channel)
        viewer.privatePlayback = false
        check("hidden, child and private sessions make no requests", await reader.requests.isEmpty)
        await session.select(channel)
        let source = session.sources[0]
        session.start(source, permission: false)
        check("no segment access without explicit permission", await reader.requests == ["/stream/tv/news.json"])
        await session.loadGuide()
        let rule = LiveRecordingRule(show: session.shows[0], kind: .once, before: 2, after: 0, skipReruns: false)
        try await session.add(rule, show: session.shows[0])
        check("visible attributed programme creates a saved rule", session.library.rules == [rule])
        try await session.remove(rule)
        check("rule removal persists", session.library.rules.isEmpty)
        session.start(source, permission: true)
        for _ in 0..<150 where session.buffer == 0 { try await Task.sleep(for: .milliseconds(10)) }
        check("approved live session consumes one stream before local playback", session.buffer == 6 && session.page == .live)
        let captured = await reader.requests.filter { $0.hasSuffix(".ts") }
        check("only one segment request at the edge", captured == ["/news/clip-8.ts"])
        viewer.current = false
        session.validate()
        check("owner change immediately retires playback", session.page == .closed && session.player.currentItem == nil)
        await session.drained()
        check("closed viewer releases connection and wipes temporary bytes", !viewer.leased &&
              !FileManager.default.fileExists(atPath: root.appendingPathComponent(viewer.authority.owner).appendingPathComponent("buffer").path))
        viewer.current = true
        let replacement = LiveRecordingSession(authority: viewer.authority, root: root, client: client,
                                             clock: { Date(timeIntervalSince1970: 1_800_000_000) })
        await replacement.open()
        await replacement.select(channel)
        await reader.revokeSource()
        replacement.start(source, permission: true)
        for _ in 0..<150 where replacement.page == .live { try await Task.sleep(for: .milliseconds(10)) }
        await replacement.drained()
        let reads = await reader.requests.filter { $0.hasSuffix(".ts") }
        check("revoked source cannot start a new capture", reads == captured && replacement.page == .library)
        replacement.close()
        await replacement.drained()
    }
}

extension LiveRecordingTests {
    @MainActor static func testScheduledCapture() async throws {
        let root = URL(fileURLWithPath: CommandLine.arguments[1]).appendingPathComponent("rules")
        let viewer = Viewer(), reader = Reader()
        let client = LiveRecordingClient { request, _ in await reader.read(request) }
        let session = LiveRecordingSession(authority: viewer.authority, root: root, client: client,
                                             clock: { Date(timeIntervalSince1970: 1_800_000_000) })
        await session.open()
        await session.select(channel)
        let source = session.sources[0]
        await session.loadGuide()
        let rule = LiveRecordingRule(show: session.shows[0], kind: .once, before: 2, after: 0, skipReruns: false)
        try await session.add(rule, show: session.shows[0])
        check("scheduling alone never opens media", await reader.requests.allSatisfy { $0.hasSuffix(".json") })
        session.start(source, permission: true)
        for _ in 0..<150 where session.buffer == 0 { try await Task.sleep(for: .milliseconds(10)) }
        check("a due guide rule saves the active stream", session.recording && session.savedBytes == ts.count)
        session.stop(keep: true)
        await session.drained()
        check("ending the stream finalises its active capture", session.library.clips.first?.bytes == ts.count)
        session.close()
        await session.drained()
    }
}

extension LiveRecordingTests {
    /// Exercise the same loopback-only endpoint that the player consumes. The upstream
    /// is the test vault. Neither this request nor a redirect may leave this machine.
    @MainActor static func testLoopback(_ store: LiveRecordingVault, mount: UUID) async throws {
        let viewer = Viewer()
        let playback = LiveRecordingPlayback(mount: mount, vault: store, current: { viewer.current })
        defer { playback.stop() }
        let base = try await playback.start()
        guard base.host == "127.0.0.1", base.scheme == "http", base.port != nil else { throw LiveRecordingFailure.restricted }
        let config = URLSessionConfiguration.ephemeral
        config.connectionProxyDictionary = [:]
        config.httpShouldSetCookies = false
        config.urlCache = nil
        config.timeoutIntervalForRequest = 3
        let reader = URLSession(configuration: config)
        defer { reader.invalidateAndCancel() }
        let (manifest, response) = try await reader.data(from: base)
        check("local playback reads only generated HLS",
              response.url == base && String(decoding: manifest, as: UTF8.self).contains("11.ts"))
        let segment = base.deletingLastPathComponent().appendingPathComponent("11.ts")
        let (payload, _) = try await reader.data(from: segment)
        check("same listener plays exact local transport bytes", payload == ts)
        viewer.current = false
        let revoked = try? await reader.data(from: segment)
        check("listener revocation blocks a later local media read", revoked == nil)
    }
}

extension LiveRecordingTests {
    @MainActor static func testGuideVeto() async throws {
        let root = URL(fileURLWithPath: CommandLine.arguments[1]).appendingPathComponent("veto")
        let cases = [
            guide.replacingOccurrences(of: #""id":"a""#, with: #""id":"a","recordable":false"#),
            guide.replacingOccurrences(of: #""id":"a""#, with: #""id":"a","behaviorHints":{"allowRecording":false}"#),
            guide.replacingOccurrences(of: #""meta":{"#, with: #""recordable":false,"meta":{"#),
            guide.replacingOccurrences(of: #""meta":{"#, with: #""rights":{"allowTimeShift":false},"meta":{"#),
            guide.replacingOccurrences(of: #""id":"a""#, with: #""id":"a","permissions":{"canRecord":false}"#),
            guide.replacingOccurrences(of: #""type":"tv""#, with: #""type":"tv","behaviorHints":{"recordable":false}"#),
        ]
        for (i, text) in cases.enumerated() {
            let viewer = Viewer(), reader = Reader()
            await reader.setGuide(text)
            let client = LiveRecordingClient { request, _ in await reader.read(request) }
            let session = LiveRecordingSession(authority: viewer.authority, root: root, client: client,
                                                 clock: { Date(timeIntervalSince1970: 1_800_000_100) })
            await session.open()
            await session.select(channel)
            let source = session.sources[0]
            if i != 1 { await session.loadGuide() }
            if [2, 3, 5].contains(i) {
                check("channel-wide recording veto retires offered sources", session.sources.isEmpty && session.failure == .restricted)
            }
            session.start(source, permission: true)
            session.toggleRecording()
            for _ in 0..<150 where session.page == .live && session.buffer == 0 { try await Task.sleep(for: .milliseconds(10)) }
            check("guide veto blocks manual, scheduled and temporary media", await reader.requests.allSatisfy { !$0.hasSuffix(".ts") })
            session.close()
            await session.drained()
        }
    }
}

extension LiveRecordingTests {
    @MainActor static func testRetirement() async throws {
        let root = URL(fileURLWithPath: CommandLine.arguments[1]).appendingPathComponent("retire")
        let first = UUID(), second = UUID()
        let now = Date()
        let manager = FileManager.default
        func save(_ profile: UUID, _ stamp: String) async throws -> URL {
            let vault = LiveRecordingVault(root: root.appendingPathComponent(profile.uuidString), owner: stamp)
            let mount = UUID()
            _ = try await vault.open(now: now)
            try await vault.begin(mount, station: channel.stationKey, target: 6)
            try await vault.record(mount, plan: nil, now: now)
            _ = try await vault.append(ts, seconds: 6, mount: mount)
            let clip = try await vault.stop(mount, keep: true).clips[0]
            let playing = UUID()
            try await vault.play(clip, mount: playing, now: now)
            _ = try await vault.breaks(mount: playing, now: now, replacing: [.init(start: 1000, end: 2000)])
            _ = try await vault.stop(playing, keep: true)
            return try await vault.export(clip, now: now)
        }
        let owner = LiveGuideChannel.digest("first-viewer"), other = LiveGuideChannel.digest("second-viewer")
        let a = try await save(first, owner), b = try await save(second, other)
        let viewer = root.appendingPathComponent(first.uuidString)
        let buffer = viewer.appendingPathComponent(owner).appendingPathComponent("buffer")
        try manager.createDirectory(at: buffer, withIntermediateDirectories: true)
        try ts.write(to: buffer.appendingPathComponent("0.ts"))
        LiveRecordingStorage.reconcile(root: root, now: now.addingTimeInterval(5))
        check("launch clears interrupted buffers across owners", !manager.fileExists(atPath: buffer.path) && manager.fileExists(atPath: a.path))
        let newOwner = LiveGuideChannel.digest("new-binding")
        let rebound = try await save(second, newOwner)
        LiveRecordingStorage.retireReplacedBindings(in: root.appendingPathComponent(second.uuidString), retaining: newOwner)
        check("different account on one profile retires the old binding only",
              manager.fileExists(atPath: a.path) && manager.fileExists(atPath: rebound.path) && !manager.fileExists(atPath: b.path))
        let removed = UUID()
        let removedClip = try await save(removed, other)
        let unrelated = root.appendingPathComponent("notes")
        try Data().write(to: unrelated)
        LiveRecordingStorage.reconcile(retaining: [first, second], root: root)
        check("acknowledged roster retires removed clips including rules without touching retained viewers",
              !manager.fileExists(atPath: removedClip.path) && !manager.fileExists(atPath: removedClip.deletingLastPathComponent().path) &&
              manager.fileExists(atPath: a.path) && manager.fileExists(atPath: rebound.path) && manager.fileExists(atPath: unrelated.path))
        LiveRecordingStorage.retire(profileID: first, root: root)
        check("profile deletion removes exactly its recordings", !manager.fileExists(atPath: a.path) && manager.fileExists(atPath: rebound.path))
        let replacement = try await save(first, owner)
        LiveRecordingStorage.reconcile(root: root, now: now.addingTimeInterval(8 * 86_400))
        check("unvisited slots also expire", !manager.fileExists(atPath: replacement.path) && !manager.fileExists(atPath: rebound.path))
        check("launch also expires unvisited recording markers", !manager.fileExists(atPath:
              replacement.deletingPathExtension().appendingPathExtension("breaks").path))
        let last = try await save(first, owner)
        LiveRecordingStorage.retire(root: root)
        check("sign-out removes files, metadata and scratch synchronously", !manager.fileExists(atPath: last.path) && !manager.fileExists(atPath: root.path))
    }
}

extension LiveRecordingTests {
    @MainActor static func testScopedCapture() async throws {
        let root = URL(fileURLWithPath: CommandLine.arguments[1]).appendingPathComponent("scoped")
        let viewer = Viewer(), reader = Reader()
        let client = LiveRecordingClient { request, _ in
            if request.url.pathExtension == "m3u8" {
                let dated = list(5).replacingOccurrences(of: "#EXT-X-MEDIA-SEQUENCE:5\n", with:
                    "#EXT-X-MEDIA-SEQUENCE:5\n#EXT-X-PROGRAM-DATE-TIME:2027-01-15T07:54:00Z\n")
                return .init(statusCode: 200, headers: ["content-type": "application/vnd.apple.mpegurl"], body: Data(dated.utf8))
            }
            return await reader.read(request)
        }
        let session = LiveRecordingSession(authority: viewer.authority, root: root, client: client,
                                             clock: { Date(timeIntervalSince1970: 1_800_000_000) })
        await session.open()
        await session.select(channel)
        await session.loadGuide()
        let rule = LiveRecordingRule(show: session.shows[0], kind: .once, before: 0, after: 0, skipReruns: false)
        try await session.add(rule, show: session.shows[0])
        session.start(session.sources[0], permission: true)
        for _ in 0..<150 where session.buffer == 0 { try await Task.sleep(for: .milliseconds(10)) }
        check("a delayed feed does not save an earlier programme under the next rule",
              session.buffer == 6 && !session.recording && session.savedBytes == 0)
        session.close()
        await session.drained()
        var limited = LiveRecordingClient { _, _ in
            .init(statusCode: 200, headers: ["content-type": "application/json", "x-max-streams": "4",
                                             "x-active-streams": "1"], body: provider)
        }
        limited.quota = { station, headers in
            guard station == channel.stationKey, let active = Int(headers["x-active-streams"] ?? "") else { return true }
            return active < 1
        }
        let next = LiveRecordingSession(authority: viewer.authority, root: root, client: limited)
        await next.open()
        await next.select(channel)
        check("the station cap of one still binds against an active stream in a more generous reply",
              next.sources.isEmpty && next.failure != nil)
        next.close()
        await next.drained()
    }
}

extension LiveRecordingTests {
    @MainActor static func testBreaks() async throws {
        typealias Span = LiveRecordingBreak
        let ranges = [Span(start: 0, end: 1200), Span(start: 1200, end: 3500)]
        check("breaks have a half-open skip window", Span.active(ranges, at: 1200, duration: 6000) == ranges.last &&
              Span.active(ranges, at: 3500, duration: 6000) == nil && Span.active(ranges, at: 1, duration: 3000) == nil)
        for bad in [[Span(start: -1, end: 2)], [Span(start: 0, end: 0)], [Span(start: 1, end: 6000)],
                    [ranges[0], Span(start: 300, end: 500)], Array(ranges.reversed()), (0...64).map { Span(start: $0, end: $0 + 1) }] {
            check("out-of-bounds or overlapping ranges cannot seek", !Span.valid(bad, duration: 6000) &&
                  Span.active(bad, at: 1, duration: 6000) == nil)
        }
        for bad in [Double.nan, -.infinity, .infinity, -0.001, 6, .greatestFiniteMagnitude] {
            check("invalid playback position rejected", Span.position(bad, limit: 6) == nil)
        }
        let directory = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
        let owner = LiveGuideChannel.digest("local-breaks"), folder = directory.appendingPathComponent(owner)
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let store = LiveRecordingVault(root: directory, owner: owner)
        let live = UUID(), mount = UUID()
        _ = try await store.open(now: now)
        try await store.begin(live, station: channel.stationKey, target: 6)
        try await store.record(live, plan: nil, now: now)
        _ = try await store.append(ts, seconds: 6, mount: live)
        check("live buffer never accepts markers", (try? await store.breaks(mount: live, now: now, replacing: ranges)) == nil)
        let clip = try await store.stop(live, keep: true).clips[0]
        try await store.play(clip, mount: mount, now: now)
        check("saved break ranges commit locally", try await store.breaks(mount: mount, now: now, replacing: ranges) == ranges)
        check("stale mount cannot remove markers", (try? await store.breaks(mount: UUID(), now: now, replacing: [])) == nil)
        check("bad marker edit rejected", (try? await store.breaks(mount: mount, now: now, replacing: [ranges[0], ranges[0]])) == nil)
        _ = try await store.stop(mount, keep: true)
        let exported = try await store.export(clip, now: now)
        check("breaks leave the local export unchanged", try Data(contentsOf: exported) == ts)
        let metadata = folder.appendingPathComponent(clip.id.uuidString + ".breaks")
        let other = LiveRecordingVault(root: directory, owner: LiveGuideChannel.digest("other-owner"))
        _ = try await other.open(now: now)
        check("another owner cannot read the markers", (try? await other.breaks(mount: mount, now: now)) == nil)
        let next = LiveRecordingVault(root: directory, owner: owner)
        _ = try await next.open(now: now)
        try await next.play(clip, mount: mount, now: now)
        check("breaks reopen for the same saved capture", try await next.breaks(mount: mount, now: now) == ranges)
        _ = try await next.breaks(mount: mount, now: now, replacing: [])
        check("clear removes the local marker file", !FileManager.default.fileExists(atPath: metadata.path))
        _ = try await next.breaks(mount: mount, now: now, replacing: ranges)
        try Data("corrupt".utf8).write(to: metadata)
        check("malformed marker file ignored", try await next.breaks(mount: mount, now: now).isEmpty)
        check("media survives malformed marks", try await next.resource("0.ts", mount: mount) == ts)
        _ = try await next.breaks(mount: mount, now: now, replacing: ranges)
        try FileManager.default.setAttributes([.modificationDate: Date.distantPast], ofItemAtPath: exported.path)
        check("changed capture cannot use prior marks", (try? await next.breaks(mount: mount, now: now))?.isEmpty != false)
        _ = try await next.stop(mount, keep: true)
        try await next.play(clip, mount: mount, now: now)
        check("old ranges stay retired across remounts", try await next.breaks(mount: mount, now: now).isEmpty)
        _ = try await next.breaks(mount: mount, now: now, replacing: ranges)
        _ = try await next.stop(mount, keep: true)
        _ = try await next.delete(clip)
        check("recording deletion removes marker storage", !FileManager.default.fileExists(atPath: metadata.path))
    }
}
