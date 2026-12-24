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
        let selectedURL = base + path + "?view=transfer&fileIdx=1"
        precondition(poll.selectedRequest?.url?.absoluteString == selectedURL)
        precondition(poll.matchesSelection(infoHash: hash.uppercased(), index: 1))
        precondition(!poll.matchesSelection(infoHash: hash, index: 0))
        precondition(!poll.matchesSelection(infoHash: String(repeating: "f", count: 40), index: 1))
        precondition(!poll.matchesSelection(infoHash: nil, index: 1))
        let movie = TorrentWarmup(playback: URL(string: "\(base)/\(hash)/0")!, base: base, isCustom: false)!
        precondition(!movie.matchesSelection(infoHash: hash, index: nil))
        precondition(movie.matchesSelection(infoHash: hash, index: 0))
        for bad in ["", "01", "-1", "+1", "4294967296", "2/1", "%31", "1?fileIdx=2", "1#2", "1/"] {
            precondition(TorrentWarmup(playback: URL(string: "\(base)/\(hash)/\(bad)")!, base: base, isCustom: false) == nil)
        }
        for valid in ["0", "4294967295"] {
            let file = URL(string: "\(base)/\(hash)/\(valid)")!
            precondition(TorrentWarmup(playback: file, base: base, isCustom: false)?.selectedRequest?.url?.absoluteString
                == base + path + "?view=transfer&fileIdx=\(valid)")
        }
        let moved = URL(string: "http://127.0.0.1:10001/\(hash)/1")!
        precondition(TorrentWarmup(playback: moved, base: base, isCustom: false)?.selectedRequest == nil)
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
        precondition(matching?.selectedRequest == nil)
        precondition(matching?.matchesSelection(infoHash: hash, index: 1) == false)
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
        precondition(StreamingServerConnectionPolicy.accepts(response(200, at: poll.request.url!), for: poll.request))
        precondition(!StreamingServerConnectionPolicy.accepts(response(200, at: remotePlayback), for: poll.request))
        for status in [206, 302, 307, 404, 500] {
            precondition(!StreamingServerConnectionPolicy.accepts(response(status, at: poll.request.url!), for: poll.request))
        }

        func data(_ fields: String, id: String = hash, version: String = "1") -> Data {
            Data("{\"infoHash\":\"\(id)\",\"transferVersion\":\(version),\(fields)}".utf8)
        }
        let measured = data(#""peers":2,"connecting":7,"downloaded":1048576,"downloadSpeed":0"#, id: hash.uppercased())
        let zero = data(#""peers":0,"connecting":0,"downloaded":0,"downloadSpeed":0"#)
        let unknown = data(#""peers":null,"connecting":null,"downloaded":null,"downloadSpeed":null"#)
        precondition(poll.sample(measured).line == "Torrent · 2 connected · 7 connecting\n1 MiB in torrent cache · 0 B/s")
        precondition(poll.sample(zero).line == "Torrent · 0 connected · 0 connecting\n0 B in torrent cache · 0 B/s")
        precondition(poll.sample(unknown) == .waiting)
        precondition(poll.sample(data(#""peers":null,"connecting":5,"downloadSpeed":1536"#)).line
            == "Torrent · 5 connecting\n1.5 KiB/s")
        let legacy = Data(#"{"infoHash":"\#(hash)","peers":2,"swarmConnections":9,"connectionTries":30,"downloaded":1048576,"files":[{"name":"PRIVATE"}]}"#.utf8)
        precondition(poll.sample(legacy).line == "Torrent · 2 connected\n1 MiB in torrent cache")
        precondition(poll.sample(Data(#"{"infoHash":"\#(hash)","swarmConnections":9,"peers":0,"downloadSpeed":0}"#.utf8)) == .waiting)
        precondition(!poll.sample(data(#""downloaded":3000000"#)).warm)
        let aggregate = data(#""downloaded":3000001"#)
        precondition(!poll.sample(aggregate).warm, "a different episode may own every cached byte")
        precondition(!poll.sample(Data(#"{"infoHash":"\#(hash)","downloaded":3000001,"swarmConnections":99}"#.utf8)).warm)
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

        func selected(_ prefix: String, size: String = "6000000", downloaded: String = "4000000",
                      index: String = "1", total: String = "9000000") -> Data {
            data(#""peers":2,"connecting":0,"downloadSpeed":0,"downloaded":\#(total),"fileIdx":\#(index),"fileLength":\#(size),"fileDownloaded":\#(downloaded),"contiguous":\#(prefix)"#, version: "2")
        }
        let ready = selected("3000001")
        let sibling = selected("0", downloaded: "0")
        precondition(poll.sample(ready) == .waiting)
        precondition(matching!.sample(ready, selected: true) == .waiting)
        precondition(poll.sample(ready, selected: true).warm)
        precondition(!poll.sample(sibling, selected: true).warm)
        precondition(poll.sample(sibling, selected: true).line.contains("0 B in selected file"))
        precondition(!poll.sample(selected("3000000"), selected: true).warm)
        precondition(!poll.sample(ready, selected: true, fromStart: false).warm)
        precondition(!poll.sample(selected("99", size: "100", downloaded: "99"), selected: true).warm)
        precondition(poll.sample(selected("100", size: "100", downloaded: "100"), selected: true).warm)
        let entire = selected("8388608", size: "9000000", downloaded: "9000000")
        precondition(poll.sample(entire, selected: true, fromStart: false).warm)
        for bad in [selected("0", index: "2"), selected("0", index: "1.0"), selected("0", size: "0"),
                    selected("3000001", downloaded: "3000000"), selected("4000000", size: "3999999"),
                    selected("8388609", size: "9000000", downloaded: "9000000"),
                    selected("8388607", size: "9000000", downloaded: "9000000"),
                    selected("3000001", total: "null"),
                    selected("0", downloaded: "100", total: "99"),
                    selected("true"), selected("\"3000001\""), selected("null"), selected("1.0"),
                    selected("3000001e0"), selected("0", downloaded: "-0"), selected("0", size: "18446744073709551616"),
                    selected("0,\"contiguous\":3000001"), selected("3000001,\"fileIdx\":2"),
                    Data(repeating: 32, count: 32 * 1024) + ready] {
            precondition(poll.sample(bad, selected: true) == .waiting)
        }

        // A current read can be far from the file prefix. It never makes a retry warm.
        let window = #"{"version":1,"generation":9007199254740991,"offset":5000000,"length":2048,"contiguous":512,"ageMs":25,"missingCurrentPiece":false}"#
        func withRead(_ value: String, prefix: String = "0") -> Data {
            selected(prefix + #","readWindow":"# + value)
        }
        let demand = poll.sample(withRead(window), selected: true)
        precondition(demand.line == poll.sample(selected("0"), selected: true).line + "\nCurrent read · 512 B of 2 KiB cached",
                     "Display verified bytes in the requested range separately from the prefix")
        precondition(!demand.warm && demand.needsTimedRetry && !demand.line.contains("5000000"))
        precondition(poll.sample(withRead(window), selected: false) == .waiting)
        let missing = window.replacingOccurrences(of: ":512", with: ":0").replacingOccurrences(of: "false", with: "true")
        let waiting = poll.sample(withRead(missing, prefix: "3000001"), selected: true)
        precondition(waiting.warm && waiting.line.contains("Current read · Waiting for a piece"))
        let prefixOnly = poll.sample(selected("0"), selected: true)
        for invalid in ["null", "true", "[]", "{}", #"{"generation":1}"#] + [
            (#""version":1"#, #""version":2"#), ("9007199254740991", "9007199254740992"),
            ("9007199254740991", "0"), ("9007199254740991", "1.0"), ("5000000", "-0"),
            ("5000000", "6000000"), ("5000000", "5999999"), ("2048", "0"),
            ("512", "2049"), ("512", "0"), ("512", #""512""#), (":25,", ":10000,"),
            (":25,", ":1e0,"), ("false", "true"), ("false", "0"), ("false", #""false""#),
            (#""version":1"#, #""version":1,"fileIdx":2"#)
        ].map({ window.replacingOccurrences(of: $0.0, with: $0.1) }) {
            precondition(poll.sample(withRead(invalid), selected: true) == prefixOnly,
                         "An invalid optional range must preserve the validated prefix")
        }
        let overdue = window.replacingOccurrences(of: ":25,", with: ":9999,")
        var delayedLines: [String] = []
        let overdueResult = await poll.run(retryAfter: .distantPast, selectedEnabled: { true }, current: { true },
            publish: { delayedLines.append($0) }, read: { _ in
                try? await Task.sleep(for: .milliseconds(5))
                return withRead(overdue)
            }, pause: { preconditionFailure() })
        precondition(overdueResult == .retry && delayedLines == [prefixOnly.line])

        var status = TorrentWarmup.Status(id: UUID(), line: prefixOnly.line)
        status.update(demand.readWindow, issuedAt: status.seekRevision)
        precondition(status.displayLine == demand.line)
        status.sought()
        precondition(status.displayLine == prefixOnly.line)
        let newReader = missing.replacingOccurrences(of: "9007199254740991", with: "1")
            .replacingOccurrences(of: ":25,", with: ":0,")
        let next = poll.sample(withRead(newReader), selected: true)
        status.update(next.readWindow, issuedAt: 0)
        precondition(status.displayLine == prefixOnly.line, "The original request crossed a seek")
        status.update(demand.readWindow, issuedAt: status.seekRevision)
        precondition(status.displayLine == prefixOnly.line, "The pre-seek generation is retired")
        status.update(next.readWindow, issuedAt: status.seekRevision)
        precondition(status.displayLine == next.line, "The new reader must replace the old window")
        status.update(nil, issuedAt: status.seekRevision)
        precondition(status.displayLine == prefixOnly.line)
        let expired = poll.sample(withRead(window), selected: true, requestedAt: .now - .seconds(10))
        precondition(expired == prefixOnly, "The elapsed request time counts towards the range age")
        // No known generation yet. Even a correctly scoped HTTP reply can describe a pre-seek read.
        var firstPoll = TorrentWarmup.Status(id: UUID(), line: prefixOnly.line)
        firstPoll.sought()
        let staleRange = window.replacingOccurrences(of: ":25,", with: ":8500,")
        let oldRead = poll.sample(withRead(staleRange), selected: true, requestedAt: .now + .milliseconds(100))
        precondition(oldRead.readWindow != nil)
        firstPoll.update(oldRead.readWindow, issuedAt: firstPoll.seekRevision)
        precondition(firstPoll.displayLine == prefixOnly.line, "A read predating the first seek leaked into warm-up")
        let recent = poll.sample(withRead(window), selected: true, requestedAt: .now + .milliseconds(100))
        firstPoll.update(recent.readWindow, issuedAt: firstPoll.seekRevision)
        precondition(firstPoll.displayLine == recent.line, "The first post-seek observation should be admitted")

        var observations = 0
        let crossed = await poll.run(retryAfter: .distantPast, selectedEnabled: { true },
            seekRevision: { status.seekRevision }, publishWindow: { window, revision in
                observations += 1
                status.update(window, issuedAt: revision)
            }, current: { true }, publish: { status.line = $0 }, read: { _ in
                status.sought()
                return withRead(window)
            }, pause: { preconditionFailure() })
        precondition(crossed == .retry && observations == 1 && status.displayLine == prefixOnly.line)

        var active = true
        var lines: [String] = []
        var replies: [Data?] = [measured, nil, aggregate, sibling, ready]
        let warm = await poll.run(selectedEnabled: { true }, current: { active }, publish: { lines.append($0) },
                                  read: { request in
            let expected = replies.count == 3 ? poll.request.url?.absoluteString : selectedURL
            precondition(request.url?.absoluteString == expected, "missing selected stats must fall back on the next poll")
            return replies.removeFirst()
        }, pause: {})
        precondition(warm == .warm && replies.isEmpty && lines == [poll.sample(measured).line, TorrentWarmup.Sample.waiting.line,
            poll.sample(aggregate).line, poll.sample(sibling, selected: true).line, poll.sample(ready, selected: true).line])
        let older = await poll.run(retryAfter: .distantPast, selectedEnabled: { false }, current: { true }, publish: { _ in }, read: {
            precondition($0.url == poll.request.url)
            return aggregate
        }, pause: { preconditionFailure() })
        precondition(older == .retry)
        for incomplete in [sibling, selected("1048576"), selected("0", downloaded: "4000000")] {
            let stalled = await poll.run(retryAfter: .distantPast, selectedEnabled: { true }, current: { true },
                publish: { _ in }, read: { _ in incomplete },
                pause: { preconditionFailure("sampling alone cannot fetch the next missing piece") })
            precondition(stalled == .retry, "re-open a demand-driven reader without marking the file warm")
        }
        var seek = false
        let resumed = await poll.run(retryAfter: .distantPast, selectedEnabled: { true }, fromStart: { !seek },
            current: { true }, publish: { _ in }, read: { _ in seek = true; return ready }, pause: { preconditionFailure() })
        precondition(resumed == .retry)
        var enabled = true
        let disabled = await poll.run(retryAfter: .distantPast, selectedEnabled: { enabled }, current: { true },
            publish: { _ in }, read: { request in
                if enabled { enabled = false; return ready }
                precondition(request.url == poll.request.url)
                return aggregate
            }, pause: {})
        precondition(disabled == .retry)
        lines = []
        let stale = await poll.run(current: { active }, publish: { lines.append($0) },
                                   read: { _ in active = false; return ready }, pause: {})
        precondition(stale == .retired && lines.isEmpty)
        for change in ["profile", "endpoint", "custom", "file"] {
            let capturedProfile = UUID()
            var profile = capturedProfile, server = base, isCustom = false, mounted = playback
            let outcome = await poll.run(selectedEnabled: { true }, current: {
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
                             "torrentStatus?.id == round", "TorrentWarmup.feature, default: true", "fromStart:",
                             "token != nil", "curDebridRef == nil", "let stream = curSourceStream",
                             "StremioServer.transferStatsBase == base", "!PlaybackSettings.torrentsDisabled",
                             "warmup.matchesSelection(infoHash: stream.infoHash, index: stream.fileIdx)",
                             "outcome == .retry", "!scrubbing", "pendingLibmpvResumeSeek == nil",
                             "!hasStartedPlaying", "!loadFailed", "guard current()", "retryLoad(resetAutoRetries: true)"] {
                precondition(body.contains(required), "\(file) missing \(required)")
            }
            precondition(body.contains("lastSeek:") && source.contains("torrentReadSeek") &&
                         source.components(separatedBy: "noteTorrentReadSeek()").count >= 4,
                         "Both seek paths must fence the first warm-up request")
            precondition(!body.contains("swarmConnections") && !body.contains("stats.json") && !body.contains("hash.prefix"))
        }
        print("PASS both Apple warm-up hosts use the same owner-bound poll and recovery path")
    }
}
