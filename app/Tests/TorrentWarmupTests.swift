import Foundation

@main
enum TorrentWarmupTests {
    @MainActor static func main() async throws {
        let hash = "0123456789abcdef0123456789abcdef01234567"
        let base = "http://127.0.0.1:12777"
        let playback = URL(string: "\(base)/\(hash)/1")!
        let poll = TorrentWarmup(playback: playback, base: base, isCustom: false)!
        let path = "/\(hash)/stats.json"
        precondition(poll.request.url?.absoluteString == base + path + "?view=transfer")
        precondition(poll.request.timeoutInterval == 4 && poll.request.httpMethod == "GET")
        precondition(TorrentWarmup(playback: URL(string: "http://localhost:10000/\(hash)/1")!, base: base, isCustom: false)?.request.url == poll.request.url)
        for bad in ["abc", String(repeating: "g", count: 40), "proxy", "%2F" + hash] {
            precondition(TorrentWarmup(playback: URL(string: "\(base)/\(bad)/1")!, base: base, isCustom: false) == nil)
        }
        let remote = "https://custom.invalid:8888"
        let remotePlayback = URL(string: "\(remote)/\(hash)/1")!
        precondition(TorrentWarmup(playback: playback, base: remote, isCustom: true) == nil)
        precondition(TorrentWarmup(playback: remotePlayback, base: base, isCustom: false) == nil)
        precondition(TorrentWarmup(playback: remotePlayback, base: remote, isCustom: true)?.request.url?.absoluteString == remote + path)
        precondition(TorrentWarmup(playback: remotePlayback, base: "http://custom.invalid:8888", isCustom: true) == nil)

        let customBase = "http://localhost:12222"
        let customPlayback = URL(string: "\(customBase)/\(hash)/1")!
        let matching = TorrentWarmup(playback: customPlayback, base: customBase, isCustom: true)
        precondition(matching?.request.url?.absoluteString == customBase + path)
        precondition(TorrentWarmup(playback: customPlayback, base: base, isCustom: true) == nil)
        precondition(TorrentWarmup(playback: remotePlayback, base: remote, isCustom: false) == nil)
        for alternate in ["http://localhost:12223", "http://127.0.0.1:12222", "https://localhost:12222"] {
            precondition(TorrentWarmup(playback: customPlayback, base: alternate, isCustom: true) == nil)
        }
        let customPath = customBase + "/Media"
        let subpath = URL(string: "\(customPath)/\(hash)/1")!
        precondition(TorrentWarmup(playback: subpath, base: customPath, isCustom: true)?.request.url?.absoluteString == customPath + path)
        for mismatch in ["/media", "/Media2", "/Media//", "/%4Dedia"] {
            let other = URL(string: "\(customBase)\(mismatch)/\(hash)/1")!
            precondition(TorrentWarmup(playback: other, base: customPath, isCustom: true) == nil)
        }

        func response(_ status: Int, at url: URL) -> HTTPURLResponse {
            HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!
        }
        precondition(TorrentWarmup.accepts(response(200, at: poll.request.url!), for: poll.request))
        precondition(!TorrentWarmup.accepts(response(200, at: remotePlayback), for: poll.request))
        for status in [206, 302, 307, 404, 500] {
            precondition(!TorrentWarmup.accepts(response(status, at: poll.request.url!), for: poll.request))
        }

        func data(_ fields: String, id: String = hash, version: String = "1") -> Data {
            Data("{\"infoHash\":\"\(id)\",\"transferVersion\":\(version),\(fields)}".utf8)
        }
        let measured = data(#""peers":2,"connecting":7,"downloaded":1048576,"downloadSpeed":0"#, id: hash.uppercased())
        let zero = data(#""peers":0,"connecting":0,"downloaded":0,"downloadSpeed":0"#)
        let unknown = data(#""peers":null,"connecting":null,"downloaded":null,"downloadSpeed":null"#)
        precondition(poll.sample(measured).line == "Torrent · 2 connected · 7 connecting\n1 MiB available · 0 B/s")
        precondition(poll.sample(zero).line == "Torrent · 0 connected · 0 connecting\n0 B available · 0 B/s")
        precondition(poll.sample(unknown) == .waiting)
        precondition(poll.sample(data(#""peers":null,"connecting":5,"downloadSpeed":1536"#)).line
            == "Torrent · 5 connecting\n1.5 KiB/s")
        let legacy = Data(#"{"infoHash":"\#(hash)","peers":2,"swarmConnections":9,"connectionTries":30,"downloaded":1048576,"files":[{"name":"PRIVATE"}]}"#.utf8)
        precondition(poll.sample(legacy).line == "Torrent · 2 connected\n1 MiB available")
        precondition(poll.sample(Data(#"{"infoHash":"\#(hash)","swarmConnections":9,"peers":0,"downloadSpeed":0}"#.utf8)) == .waiting)
        precondition(!poll.sample(data(#""downloaded":3000000"#)).warm)
        let ready = data(#""downloaded":3000001"#)
        precondition(poll.sample(ready).warm)
        precondition(poll.sample(Data(#"{"infoHash":"\#(hash)","downloaded":3000001,"swarmConnections":99}"#.utf8)).warm)
        for bad in ["true", "null", "2", "\"1\"", "1.5"] {
            precondition(poll.sample(data(#""downloaded":3000001"#, version: bad)) == .waiting)
        }
        for bad in [data(#""downloaded":3000001"#, id: String(repeating: "a", count: 40)),
                    data(#""peers":false,"connecting":-1,"downloaded":3000000.9,"downloadSpeed":-1"#),
                    Data(#"{"transferVersion":1,"downloaded":4000000}"#.utf8), Data("null".utf8), Data()] {
            precondition(poll.sample(bad) == .waiting)
        }
        precondition(poll.sample(nil) == .waiting)
        precondition(poll.sample(data(#""downloadSpeed":1e200"#)) == .waiting)
        precondition(poll.sample(data(#""downloadSpeed":0.125"#)).line == "Torrent\n<1 B/s")
        precondition(poll.sample(data(#""downloaded":18446744073709551616"#)) == .waiting)

        var active = true
        var lines: [String] = []
        var replies: [Data?] = [measured, nil, ready]
        let warm = await poll.run(current: { active }, publish: { lines.append($0) },
                                  read: { _ in replies.removeFirst() }, pause: {})
        precondition(warm == .warm && replies.isEmpty && lines == [poll.sample(measured).line, TorrentWarmup.Sample.waiting.line, poll.sample(ready).line])
        lines = []
        let stale = await poll.run(current: { active }, publish: { lines.append($0) },
                                   read: { _ in active = false; return ready }, pause: {})
        precondition(stale == .retired && lines.isEmpty)
        for change in ["profile", "endpoint", "custom", "file"] {
            let capturedProfile = UUID()
            var profile = capturedProfile, server = base, isCustom = false, mounted = playback
            let outcome = await poll.run(current: {
                capturedProfile == profile && server == base && !isCustom && mounted == playback
            }, publish: { lines.append($0) }, read: { _ in
                switch change {
                case "profile": profile = UUID()
                case "endpoint": server = "http://127.0.0.1:12778"
                case "custom": isCustom = true
                default: mounted = URL(string: "\(base)/\(hash)/2")!
                }
                return ready
            }, pause: {})
            precondition(outcome == .retired && lines.isEmpty, "late response survived \(change)")
        }
        let notStarted = await poll.run(current: { false }, publish: { _ in preconditionFailure() },
                                        read: { _ in preconditionFailure() }, pause: {})
        precondition(notStarted == .retired)
        let cancelled = await Task { @MainActor in
            await poll.run(current: { true }, publish: { _ in preconditionFailure() },
                           read: { _ in withUnsafeCurrentTask { $0?.cancel() }; return ready }, pause: {})
        }.value
        precondition(cancelled == .retired)
        let cold = await poll.run(until: .distantPast, current: { true }, publish: { _ in preconditionFailure() },
                                  read: { _ in preconditionFailure() }, pause: {})
        precondition(cold == .cold)
        print("PASS embedded and custom routes, measured and unavailable values, legacy counts, retry threshold, stale profile, endpoint, file and cancellation")

        for file in ["app/Sources/PlayerScreen.swift", "app/SourcesTV/TVPlayerView.swift"] {
            let source = try String(contentsOfFile: file, encoding: .utf8)
            let start = source.range(of: "private func warmUpTorrent()")!.lowerBound
            let body = String(source[start...]).components(separatedBy: "\n    }")[0]
            for required in ["torrentWarmupsUsed < 2", "TorrentWarmup(playback:", "warmup.run(",
                             "target == playbackMutationTarget", "target.stillOwnsCurrentContext(core: core)",
                             "episode == episodeSwitchGeneration", "source == sourceSwitchGeneration",
                             "resume == resumeRetryGeneration", "token == coordinator.player?.activeLoadToken",
                             "let isCustom = StremioServer.isCustom", "base: base, isCustom: isCustom)",
                             "curURL == playback", "StremioServer.base == base", "StremioServer.isCustom == isCustom",
                             "torrentStatus?.id == round",
                             "!hasStartedPlaying", "!loadFailed", "guard current()", "retryLoad(resetAutoRetries: true)"] {
                precondition(body.contains(required), "\(file) missing \(required)")
            }
            precondition(!body.contains("swarmConnections") && !body.contains("stats.json") && !body.contains("hash.prefix"))
        }
        print("PASS both Apple warm-up hosts use the same owner-bound poll and recovery path")
    }
}
