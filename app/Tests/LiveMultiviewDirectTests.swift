import Foundation

@main
struct LiveMultiviewDirectTests {
    @MainActor static func main() {
        typealias Policy = LiveMultiviewDirect
        var count = 0
        func check(_ value: Bool, line: Int = #line) {
            precondition(value, "Failed at line \(line)")
            count += 1
        }
        let manifest = "https://public.example/league/manifest.json"
        let root = URL(string: "https://media.example/live/one.m3u8")!
        let row = #"{"url":"https://media.example/live/one.m3u8"}"#
        func source(_ body: String, status: Int = 200, type: String = "application/json",
                    cap: String? = nil) -> Policy.Source? {
            var headers = ["content-type": type]
            headers["x-max-connections"] = cap
            return Policy.source(body: Data(body.utf8), status: status, headers: headers, type: "tv", id: "abc")
        }
        let body = "{\"streams\":[\(row)]}"
        func descriptor(_ metadata: String, outer: String = "",
                        resources: String = #"["meta","stream"]"#) -> CoreDescriptor {
            let json = """
            {\(outer)"transportUrl":"\(manifest)","flags":{"protected":true,"official":false},
             "manifest":{"id":"league.channels","name":"Channels","resources":\(resources),
                         "catalogs":[{"type":"tv","id":"all","maxStreams":3}]\(metadata)}}
            """
            return try! JSONDecoder().decode(CoreDescriptor.self, from: Data(json.utf8))
        }
        let legacy = descriptor("")
        check(legacy.manifest.name == "Channels" && legacy.transportUrl == manifest && legacy.isProtected)
        check(legacy.manifest.catalogs[0].permitsHome && legacy.manifest.resources?.count == 2)
        check(legacy.liveAllowance?.remaining == 3)
        let restricted = descriptor("", resources: #"["meta",{"name":"stream","types":["tv"],"max_connections":1}]"#)
        check(restricted.manifest.resources?.map(\.name) == ["meta", "stream"])
        check(restricted.liveAllowance?.remaining == 1)
        check(descriptor("", resources: #"["meta",{"name":"stream","maxStreams":0}]"#).liveAllowance?.remaining == 0)
        check(descriptor("", resources: #"[{"name":"meta","maxStreams":0},"stream"]"#).liveAllowance?.remaining == 3)
        let movies = #"["meta","stream",{"name":"stream","types":["movie"],"maxConnections":0}]"#
        let scoped = descriptor("", resources: movies)
        check(scoped.liveAllowance?.remaining == 3)
        check(scoped.onDemandAllowance?.permitsOnDemand(in: "GB") == true)
        check(scoped.manifest.resources?.last?.onDemandAllowance.permitsOnDemand(in: "GB") == false)
        let linear = descriptor("", resources: #"[{"name":"stream","types":["tv"],"allowPlayback":false}]"#)
        check(linear.liveAllowance?.permitsSinglePlayback == false)
        check(linear.onDemandAllowance?.permitsOnDemand(in: "GB") == true)
        let blocked = descriptor(#","permissions":{"blockedRegions":["GB"]}"#)
        check(blocked.onDemandAllowance?.permitsOnDemand(in: "GB") == false)
        check(blocked.onDemandAllowance?.permitsOnDemand(in: "US") == true)
        let catalog = try! JSONDecoder().decode(CoreManifestCatalog.self, from: Data(
            #"{"type":"movie","id":"one","behavior_hints":{"allow_playback":false}}"#.utf8))
        check(catalog.permitsHome && !catalog.onDemandAllowance.permitsOnDemand(in: "GB"))
        let mixed = #"["meta",{"name":"stream","types":["movie","channel"],"behaviorHints":{"maxStreams":2}}]"#
        check(descriptor(#","active_cons":1"#, resources: mixed).liveAllowance?.remaining == 1)
        let permissions = #"["meta",{"name":"stream","permissions":{"allowMultiview":false}}]"#
        let grants = descriptor("", resources: permissions).liveAllowance!
        check(!grants.permits(recording: false) && grants.permits(recording: true))
        let cannotRecord = #"["meta",{"name":"stream","rights":{"canRecord":false}}]"#
        check(!descriptor("", resources: cannotRecord).liveAllowance!.permits(recording: true))
        check(descriptor(#","behaviorHints":null"#).liveAllowance?.remaining == 3)
        check(descriptor(#","maxConnections":"bad""#).liveAllowance?.remaining == 0)
        check(descriptor(#","user_info":{"active_cons":1}"#, outer: #""max_connections":2,"#).liveAllowance?.remaining == 1)
        let rights = descriptor(#","permissions":{"canRecord":false}"#).liveAllowance!
        check(!rights.permits(recording: true) && rights.permits(recording: false))
        check(!descriptor(#","behaviorHints":{"rights":{"canPlay":false}}"#).liveAllowance!.permits(recording: false))
        check(Policy.resource(manifest: manifest, type: "tv", id: "chan:42")?.absoluteString ==
              "https://public.example/league/stream/tv/chan:42.json")
        for bad in ["http://media.example/manifest.json", "https://a.local/manifest.json", "file:///manifest.json",
                    "https://host@media.example/manifest.json", "https://public.example/manifest.json?mock",
                    "https://localhost/manifest.json", "https://127.0.0.1/manifest.json",
                    "https://private/manifest.json", "https://public.example/%2e%2e/manifest.json"] {
            check(Policy.resource(manifest: bad, type: "tv", id: "abc") == nil)
        }
        for bad in ["", "..", "/movie", "a?b", "x%2Fetc", "missing\n"] {
            check(Policy.resource(manifest: manifest, type: "tv", id: bad) == nil)
        }
        check(Policy.resource(manifest: manifest, type: "series", id: "abc") == nil)
        for id in ["magnet:fake", "command:run", "file:test", "debrid:test", "nzb:abc", "torrent:abc"] {
            check(Policy.resource(manifest: manifest, type: "tv", id: id) == nil)
        }
        for bad in [#""title":{"cmd":"open"}"#, #""name":"[RD+] Live""#, #""description":"DRM protected""#,
                    #""title":"Debrid stream""#, #""name":"Torrent""#, #""title":"[TB+] direct""#,
                    #""name":"Download video""#, #""description":"magnet:invalid""#, #""name":"VOD""#,
                    #""name":"HD\\nalldebrid""#, #""title":"Widevine""#, #""name":"https://relay.example/open""#] {
            check(source("{\"streams\":[{\(bad),\"url\":\"\(root.absoluteString)\"}]}") == nil)
        }
        check(source(body)?.url == root && source(body)?.limit == nil)
        check(source(body, status: 302) == nil && source(body, type: "text/html") == nil)
        check(source(body, cap: "1")?.limit == 1)
        check(source(body, cap: "x") == nil)
        check(source(body.replacingOccurrences(of: "live/one", with: "live/%2Fone")) == nil)
        check(source(body.replacingOccurrences(of: "live/one", with: "api/command/one")) == nil)
        check(source(body.replacingOccurrences(of: "live/one", with: "live/cmd/one")) == nil)
        check(source(body.replacingOccurrences(of: "live/one", with: "movie/one")) == nil)
        check(source(body.replacingOccurrences(of: "live/one", with: "timeshift/one")) == nil)
        check(source(body.replacingOccurrences(of: "live/one", with: "catchup/one")) == nil)
        check(source(body.replacingOccurrences(of: "live/one", with: "vod/one")) == nil)
        check(source(body.replacingOccurrences(of: "live/one", with: "abc;download=/one")) == nil)
        check(source(#"{"type":"tv","id":"abc","max_connections":"3","streams":[{"name":"HD","url":"https://media.example/live/one.m3u8","behaviorHints":{"maxConcurrentStreams":2,"isLive":true}}]}"#)?.limit == 2)
        for field in ["maxConnections", "maxStreams", "maxConcurrentStreams", "connectionLimit", "max_connections"] {
            check(source("{\"\(field)\":1,\"streams\":[\(row)]}")?.limit == 1)
            check(source("{\"\(field)\":true,\"streams\":[\(row)]}") == nil)
            check(source("{\"\(field)\":-1,\"streams\":[\(row)]}") == nil)
        }
        let split = #"{"user_info":{"max_connections":"4"},"streams":[{"url":"https://media.example/live/one.m3u8","behaviorHints":{"active_cons":2}}]}"#
        check(source(split)?.limit == 2)
        check(source(split, cap: "3")?.limit == 1)
        check(source(split.replacingOccurrences(of: "active_cons", with: "activeConnections"))?.limit == 2)
        check(source(split.replacingOccurrences(of: "user_info", with: "userInfo"))?.limit == 2)
        check(source(split.replacingOccurrences(of: #""4""#, with: #""1""#))?.limit == 0)
        check(source(split.replacingOccurrences(of: #""4""#, with: #""x""#)) == nil)
        check(source(split.replacingOccurrences(of: #""active_cons":2"#, with: #""active_cons":-1"#)) == nil)
        check(source(split.replacingOccurrences(of: #""max_connections":"4""#, with: #""cmd":"launch""#)) == nil)
        for (denied, expected) in [
            (#"{"max_connections":0,"streams":[]}"#, 0),
            (#"{"user_info":{"max_connections":"3"},"streams":[{"active_cons":2,"drm":true}]}"#, 1),
            (#"{"streams":[{"behaviorHints":{"maxConnections":1},"cmd":"save"}]}"#, 1),
            (#"{"maxStreams":"unknown","streams":[]}"#, 0)
        ] {
            var enforced: Int?
            check(Policy.source(body: Data(denied.utf8), status: 200, headers: ["content-type": "application/json"],
                                type: "tv", id: "abc", onLimit: { enforced = $0 }) == nil)
            check(enforced == expected)
        }
        for (field, value, watchable) in [("x-can-play", "false", false), ("x-drm", "true", false),
            ("x-allow-playback", "False", false), ("X-Allow-Multiview", "0", false), ("x-encrypted", "true", false),
            ("X-Blocked", "true", false), ("x-available-in-region", "false", false),
            ("X-Is-Drm-Protected", "true", false), ("x-is-geo-restricted", "true", false),
            ("x-allow-recording", "false", true), ("x-can-play", "true", true)] {
            var cap: Int?
            let result = Policy.source(body: Data(#"{"streams":[\#(row)]}"#.utf8), status: 200,
                headers: ["content-type": "application/json", "x-max-connections": "1", field: value],
                type: "tv", id: "abc", onLimit: { cap = $0 })
            check(cap == 1 && (result != nil) == watchable)
        }
        check((try? Policy.headerLimit(["x-max-connections": "4", "x-active-cons": "3"])) == 1)
        check((try? Policy.headerLimit(["x-max-streams": "4, 2", "x-active-streams": "1, 2"])) == 0)
        check((try? Policy.headerLimit(["max_connections": "3", "active_cons": "1"])) == 2)
        check((try? Policy.headerLimit(["x-max-connections": "4, nope"])) == nil)
        for bad in ["{}", "{\"streams\":[\(row),\(row)]}", "{\"id\":\"xyz\",\"streams\":[\(row)]}",
                    "{\"type\":\"movie\",\"streams\":[\(row)]}", "{\"streams\":[\(row)],\"streams\":[\(row)]}",
                    "{\"streams\":[\(row)],\"maxConnections\":1,\"maxConnections\":4}",
                    "{\"streams\":[\(row)],\"error\":\"no rights\"}"] {
            check(source(bad) == nil)
        }
        for field in [#""drm":true"#, #""infoHash":"item""#, #""fileIdx":0"#, #""ytId":"abc""#,
                      #""nzbUrl":"example""#, #""sources":[]"#, #""servers":[]"#, #""isLive":false"#,
                      #""externalUrl":"https://public.example/stream""#, #""debrid":true"#,
                      #""vortxProvider":"helper""#, #""behaviorHints":{"proxyHeaders":{}}"#,
                      #""behaviorHints":{"drm":true}"#, #""behaviorHints":{"maxStreams":false}"#,
                      #""cmd":"play""#, #""download":true"#, #""url":"https://media.example/dup.m3u8""#] {
            check(source("{\"streams\":[{\(field),\"url\":\"\(root.absoluteString)\"}]}") == nil)
        }
        for bad in ["https://media.example/one.mp4", "https://media.example/one.ts", "ftp://media.example/one.m3u8",
                    "https://debrid.example/live/one.m3u8", "http://media.example/live/one.m3u8",
                    "https://media.example/download/one.m3u8", "https://media.example/live/one.m3u8?cmd=fetch",
                    "https://media.example/live/one.m3u8?url=https%3A%2F%2Fother.example", "file:///one.m3u8",
                    "https://media.example/torrent/one.m3u8", "https://media.example/live/../one.m3u8",
                    "https://media.example/%64ebrid/one.m3u8", "https://[::1]/one.m3u8", "https://10.1.2.3/one.m3u8",
                    "https://user:pass@media.example/live/one.m3u8", "https://media.example/one.m3u8#fragment"] {
            check(source(body.replacingOccurrences(of: root.absoluteString, with: bad)) == nil)
        }
        let media = "#EXTM3U\n#EXT-X-VERSION:3\n#EXT-X-TARGETDURATION:6\n#EXT-X-MEDIA-SEQUENCE:700\n#EXTINF:5.95,\n700.ts\n#EXTINF:6,\n701.ts\n"
        func playlist(_ text: String) -> Policy.Playlist? { Policy.playlist(Data(text.utf8), at: root) }
        check(playlist(media)?.live == true)
        check(playlist(media.replacingOccurrences(of: "\n", with: "\r\n"))?.live == true)
        check(playlist(media.replacingOccurrences(of: "700.ts", with: "https://media.example/700.ts?token=abc"))?.live == true)
        let master = "#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=2400000,RESOLUTION=1280x720\n720/index.m3u8\n"
        check(playlist(master)?.live == false)
        check(playlist(master.replacingOccurrences(of: "2400000", with: "x")) == nil)
        check(playlist(master.replacingOccurrences(of: "BANDWIDTH", with: "AUDIO-BANDWIDTH")) == nil)
        check(playlist(media.replacingOccurrences(of: "700.ts", with: "a%2Fb.ts")) == nil)
        check(playlist(media.replacingOccurrences(of: "700.ts", with: "700.ts?token=abc"))?.live == true)
        check(playlist(master + "#EXT-X-SESSION-KEY:METHOD=SAMPLE-AES,URI=\"key\"\n") == nil)
        for extra in ["#EXT-X-ENDLIST", "#EXT-X-KEY:METHOD=AES-128,URI=\"k\"", "#EXT-X-PLAYLIST-TYPE:VOD",
                      "#EXT-X-KEY:METHOD=SAMPLE-AES", "#EXT-X-STREAM-INF:BANDWIDTH=100\nfile.m3u8",
                      "#EXT-X-MAP:URI=\"file.mp4\"", "#EXT-X-MEDIA:TYPE=AUDIO,URI=\"file.m3u8\"",
                      "#EXT-X-SESSION-DATA:DATA-ID=\"a\",URI=\"bad.json\"", "#EXT-X-DEFINE:NAME=\"x\",VALUE=\"y\"",
                      "unlisted.ts", "#EXT-X-MEDIA-SEQUENCE:701", "#EXTINF:2,", "#EXT-X-TARGETDURATION:5"] {
            check(playlist(media + extra + "\n") == nil)
        }
        for entry in ["http://other.example/a.ts", "https://wrong.example/seg.ts", "file:///unsafe.ts", "../save.exe",
                      "//other.example/seg.ts", "https://127.0.0.1/a.ts", "child.m3u8", "seg.ts?cmd=save",
                      " 700.ts", "700.ts#fragment", "seg.ts?link=magnet%3A", "701.ts"] {
            check(playlist(media.replacingOccurrences(of: "700.ts", with: entry)) == nil)
        }
        check(playlist(media.replacingOccurrences(of: "#EXT-X-TARGETDURATION:6", with: "")) == nil)
        check(playlist(media.replacingOccurrences(of: "SEQUENCE:700", with: "SEQUENCE:x")) == nil)
        check(playlist(media.replacingOccurrences(of: "5.95", with: "NaN")) == nil)
        check(playlist(media.replacingOccurrences(of: "5.95", with: "-1")) == nil)
        check(playlist("https://media.example/live/one.m3u8") == nil)
        var packets = Data(repeating: 0, count: 188 * 4)
        for i in 0..<4 { packets[188 * i] = 0x47; packets[188 * i + 3] = 0x10 }
        check(Policy.clearTransportStream(packets))
        check(!Policy.clearTransportStream(packets.dropLast()))
        packets[188 * 2 + 3] = 0x90
        check(!Policy.clearTransportStream(packets))
        packets[188 * 2 + 3] = 0x10
        packets[188 * 3] = 0
        check(!Policy.clearTransportStream(packets))
        check(!Policy.clearTransportStream(Data(master.utf8)))
        print("Multiview direct admission passed \(count) checks")
    }
}
