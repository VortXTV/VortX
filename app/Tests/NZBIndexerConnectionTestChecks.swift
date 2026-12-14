// The indexer Test button: the real request builders, caps parser, classification and wording, replayed
// against the shared fixture (scripts/fixtures/nzb-indexer-test-v1.json, also replayed by the Android unit
// tests). Answers come from the fixture through the test's transport seam; nothing reaches a real indexer.
// Run: bash scripts/test-nzb-indexer-client.sh
import Foundation

/// Hands out the fixture's answers in order and records every URL the test asked for.
private actor FixtureIndexer {
    private var replies: [NZBIndexerConnectionTest.Reply]
    private(set) var urls: [URL] = []
    init(_ replies: [NZBIndexerConnectionTest.Reply]) { self.replies = replies }
    func answer(_ url: URL) -> NZBIndexerConnectionTest.Reply {
        urls.append(url)
        guard !replies.isEmpty else { return .failed(.unreachable) }
        return replies.removeFirst()
    }
}

@main @MainActor private enum NZBIndexerConnectionTestChecks {
    static var failures = 0

    static func main() async throws {
        let path = CommandLine.arguments.dropFirst().first ?? "scripts/fixtures/nzb-indexer-test-v1.json"
        let fixture = try object(JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: path))))
        check(fixture["version"] as? Int == 1, "fixture version 1")
        let bodies = try object(fixture["bodies"])
        let defaults = try object(fixture["defaults"])
        let copy = try object(fixture["copy"])

        try await replayScenarios(try list(fixture["scenarios"]), bodies: bodies, defaults: defaults)
        try keyChoices(try object(fixture["keyChoices"]))
        requestShapes()
        capsParsing(bodies: bodies)
        try wording(copy: copy, durations: try list(fixture["durations"]))
        try await secrecyAndCancellation(bodies: bodies)

        print(failures == 0 ? "All indexer test checks passed" : "\(failures) indexer test check(s) failed")
        if failures > 0 { exit(1) }
    }

    // MARK: - Scenarios

    static func replayScenarios(_ scenarios: [Any], bodies: [String: Any], defaults: [String: Any]) async throws {
        for raw in scenarios {
            let scenario = try object(raw)
            let name = scenario["name"] as? String ?? "?"
            let replies = try list(scenario["replies"]).map { try reply(object($0), bodies: bodies) }
            let indexer = FixtureIndexer(replies)
            let endpoint = scenario["endpoint"] as? String ?? defaults["endpoint"] as? String ?? ""
            let apiKey = scenario["apiKey"] as? String ?? defaults["apiKey"] as? String ?? ""
            let report = try await NZBIndexerConnectionTest.run(endpoint: endpoint, apiKey: apiKey) { url, _ in
                await indexer.answer(url)
            }
            let urls = await indexer.urls
            let steps = urls.map { query($0, "t") ?? "?" }
            // Every request carries the key, trimmed: a key pasted with spaces around it still works.
            let sentKey = scenario["sentKey"] as? String ?? defaults["apiKey"] as? String ?? ""
            check(urls.allSatisfy { query($0, "apikey") == sentKey }, "\(name): sends the key \(sentKey) as typed, trimmed")
            let expectedSteps = (scenario["requests"] as? [String] ?? []).map { $0 == "caps" ? "caps" : "search" }
            check(steps == expectedSteps, "\(name): requests \(expectedSteps) (got \(steps))")
            check(report.requests.map(\.rawValue) == (scenario["requests"] as? [String] ?? []), "\(name): report lists its requests")
            check(report.outcome.key == scenario["outcome"] as? String, "\(name): outcome \(scenario["outcome"] ?? "?") (got \(report.outcome.key))")
            check(report.outcome.code == scenario["code"] as? Int, "\(name): refusal code")
            check(report.outcome.status == scenario["status"] as? Int, "\(name): HTTP status")
            check(report.outcome.capabilities?.key == scenario["capabilities"] as? String, "\(name): capabilities")
            check((report.elapsedMilliseconds == nil) == steps.isEmpty, "\(name): time taken only when a request was made")
        }
    }

    static func query(_ url: URL, _ name: String) -> String? {
        URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == name }?.value
    }

    static func reply(_ raw: [String: Any], bodies: [String: Any]) throws -> NZBIndexerConnectionTest.Reply {
        if let failure = raw["failure"] as? String {
            guard let kind = NZBIndexerConnectionTest.TransportFailure(rawValue: failure) else { throw FixtureError.bad(failure) }
            return .failed(kind)
        }
        guard let status = raw["status"] as? Int, let name = raw["body"] as? String, let body = bodies[name] as? String else {
            throw FixtureError.bad("\(raw)")
        }
        return .http(status: status, body: Data(body.utf8))
    }

    // MARK: - Which key a press of Test sends

    static func keyChoices(_ section: [String: Any]) throws {
        let savedKey = section["savedKey"] as? String ?? ""
        for raw in try list(section["cases"]) {
            let item = try object(raw)
            let name = item["name"] as? String ?? "?"
            let readable = item["savedKeyReadable"] as? Bool ?? true
            var reads = 0
            let start = NZBIndexerConnectionTest.start(
                profileCurrent: item["profileCurrent"] as? Bool ?? true,
                endpoint: item["endpoint"] as? String ?? "",
                typedKey: item["typedKey"] as? String ?? "",
                savedEndpoint: item["saved"] as? String,
                savedKey: { reads += 1; return readable ? savedKey : nil }
            )
            if let send = item["send"] as? String {
                check(start == .send(apiKey: send), "\(name): sends \(send) (got \(start))")
            } else if case .settle(let outcome) = start {
                check(outcome.key == item["outcome"] as? String, "\(name): shows \(item["outcome"] ?? "?") (got \(outcome.key))")
            } else {
                check(false, "\(name): shows \(item["outcome"] ?? "?") and sends nothing (got \(start))")
            }
            // The saved key is read only when it is about to be sent (or turns out unreadable), never otherwise.
            let expectedReads = (item["send"] as? String == savedKey || !readable) ? 1 : 0
            check(reads == expectedReads, "\(name): reads the saved key \(expectedReads) time(s) (got \(reads))")
        }
    }

    // MARK: - Requests

    static func requestShapes() {
        let endpoint = URL(string: "https://indexer.example/newznab/api")!
        let key = "a&b=c key"
        guard let caps = NZBIndexerClient.capsURL(endpoint: endpoint, apiKey: key),
              let search = NZBIndexerClient.testSearchURL(endpoint: endpoint, apiKey: key) else {
            check(false, "caps and test search URLs build"); return
        }
        let capsItems = URLComponents(url: caps, resolvingAgainstBaseURL: false)?.queryItems ?? []
        let searchItems = URLComponents(url: search, resolvingAgainstBaseURL: false)?.queryItems ?? []
        func value(_ items: [URLQueryItem], _ name: String) -> String? { items.first { $0.name == name }?.value }
        check(caps.host == "indexer.example" && caps.path == "/newznab/api", "caps keeps the saved host and path")
        check(value(capsItems, "t") == "caps" && value(capsItems, "o") == "xml" && value(capsItems, "apikey") == key, "caps request asks t=caps with the key")
        check(value(searchItems, "t") == "search" && value(searchItems, "limit") == "1" && value(searchItems, "apikey") == key,
              "test search asks for one item with the key")
        check(value(searchItems, "q") == nil, "test search sends no query text")
        check(NZBIndexerClient.capsURL(endpoint: endpoint, apiKey: "") == nil, "no caps request without a key")
        check(NZBIndexerClient.capsURL(endpoint: URL(string: "http://indexer.example/api")!, apiKey: key) == nil, "no caps request over cleartext")
        let bare = NZBIndexerClient.capsURL(endpoint: URL(string: "https://drunkenslug.example")!, apiKey: key)
        check(bare?.path == "/api", "a saved bare site address tests /api")
    }

    // MARK: - Caps parser

    static func capsParsing(bodies: [String: Any]) {
        func caps(_ name: String) -> NZBIndexerClient.Capabilities? {
            (bodies[name] as? String).flatMap { try? NZBIndexerClient.parseCaps(data: Data($0.utf8)) }
        }
        check(caps("capsBoth") == .init(movieSearch: true, tvSearch: true, support: .init(title: true, movieID: true)),
              "caps reads movie and TV search and only the supported title and IMDb parameters")
        check(caps("capsMovieOnly") == .init(movieSearch: true, tvSearch: false), "caps reads movie search only")
        check(caps("capsBare") == .init(movieSearch: false, tvSearch: false), "missing search kinds read as unavailable")
        for name in ["html", "capsEntityBomb", "rssOne", "empty"] {
            check(caps(name) == nil, "caps refuses \(name)")
        }
        do { _ = try NZBIndexerClient.parseCaps(data: Data("<error code='100'/>".utf8)); check(false, "caps error code surfaces") }
        catch NZBIndexerClient.Failure.api(let code) { check(code == 100, "caps error code surfaces") }
        catch { check(false, "caps error code surfaces") }
        let utf16 = "<?xml version='1.0' encoding='UTF-16'?><!DOCTYPE caps [<!ENTITY a 'a'>]><caps/>".data(using: .utf16)!
        check((try? NZBIndexerClient.parseCaps(data: utf16)) == nil, "a UTF-16 caps document hiding a declaration is refused")
        let oversized = Data(repeating: 0x20, count: NZBIndexerClient.maxResponseBytes + 1)
        check((try? NZBIndexerClient.parseCaps(data: oversized)) == nil, "an oversized caps document is refused")
    }

    // MARK: - Wording

    static func wording(copy: [String: Any], durations: [Any]) throws {
        typealias Outcome = NZBIndexerConnectionTest.Outcome
        let both = NZBIndexerClient.Capabilities(movieSearch: true, tvSearch: true)
        let outcomes: [Outcome] = [
            .working(both), .searchRefused(code: 201, both), .refused(.key), .refused(.suspended), .refused(.notAllowed),
            .refused(.apiDisabled), .refused(.requestLimit), .refused(.downloadLimit), .refused(.other(code: 900)),
            .notNewznab, .serverTrouble(status: 502), .unexpectedAnswer(status: 418), .blocked(status: 403), .unreachable, .timedOut, .insecure,
            .redirected, .invalidAddress, .missingKey, .savedKeyOtherSite, .profileChanged,
        ]
        for outcome in outcomes {
            let expected = (copy[outcome.key] as? String ?? "<missing \(outcome.key)>")
                .replacingOccurrences(of: "{code}", with: outcome.code.map(String.init) ?? "")
                .replacingOccurrences(of: "{status}", with: outcome.status.map(String.init) ?? "")
            check(NZBIndexerConnectionTest.headline(outcome) == expected, "copy for \(outcome.key)")
            check(outcome.isSuccess == (outcome.key == "working"), "\(outcome.key) success flag")
        }
        let keys = Set(outcomes.map(\.key))
        let outcomeCopy = Set(copy.keys.filter { !$0.hasPrefix("capabilities") && !["timeTaken", "button", "running", "hint", "note"].contains($0) })
        check(keys == outcomeCopy, "every outcome has copy and every copy line has an outcome")
        for (capabilities, key) in [(both, "capabilitiesBoth"), (.init(movieSearch: true, tvSearch: false), "capabilitiesMovieOnly"),
                                    (.init(movieSearch: false, tvSearch: true), "capabilitiesTvOnly"),
                                    (.init(movieSearch: false, tvSearch: false), "capabilitiesNeither")] {
            check(NZBIndexerConnectionTest.capabilitiesLine(capabilities) == copy[key] as? String, "copy for \(key)")
        }
        check(NZBIndexerConnectionTest.buttonTitle == copy["button"] as? String, "button title")
        check(NZBIndexerConnectionTest.runningTitle == copy["running"] as? String, "running title")
        check(NZBIndexerConnectionTest.buttonHint == copy["hint"] as? String, "button hint")
        check(NZBIndexerConnectionTest.requestNote == copy["note"] as? String, "request note")
        let template = copy["timeTaken"] as? String ?? ""
        for raw in durations {
            guard let pair = raw as? [Any], let ms = pair.first as? Int, let seconds = pair.last as? String else { throw FixtureError.bad("\(raw)") }
            check(NZBIndexerConnectionTest.timeTaken(milliseconds: ms) == template.replacingOccurrences(of: "{seconds}", with: seconds),
                  "time taken for \(ms) ms reads \(seconds) seconds")
        }
        for text in copy.values.compactMap({ $0 as? String }) {
            check(!text.contains("\u{2014}") && !text.contains("\u{2013}"), "no long dashes in: \(text)")
        }
    }

    // MARK: - Secrecy and cancellation

    static func secrecyAndCancellation(bodies: [String: Any]) async throws {
        let caps = Data((bodies["capsBoth"] as? String ?? "").utf8)
        let rss = Data((bodies["rssOne"] as? String ?? "").utf8)
        let indexer = FixtureIndexer([.http(status: 200, body: caps), .http(status: 200, body: rss)])
        let secret = "super-secret-key-123"
        let stale = FixtureIndexer([.http(status: 200, body: caps)])
        let scope = NZBIndexerStore.captureScope()
        let revision = NZBIndexerStore.load(scope: scope).revision
        let current: @MainActor @Sendable () -> Bool = { NZBIndexerStore.isCurrent(scope, revision: revision) }
        for _ in 0..<2 {
            do {
                _ = try await NZBIndexerConnectionTest.run(endpoint: "https://indexer.example/api", apiKey: secret, isCurrent: current) { url, _ in
                    await MainActor.run {
                        _ = NZBIndexerStore.save(NZBIndexerConfig(id: "one", name: "One", endpoint: "https://indexer.example/api"),
                                                 apiKey: "fixture", scope: scope)
                    }
                    return await stale.answer(url)
                }
                check(false, "stale test must stop")
            } catch is CancellationError {}
        }
        check(await stale.urls.count == 1, "stale revision blocks the test search and repeated test")
        let earlier = DiagnosticsLog.lines.count
        _ = try await NZBIndexerConnectionTest.run(endpoint: "https://indexer.example/api", apiKey: secret) { url, _ in await indexer.answer(url) }
        let lines = DiagnosticsLog.lines.dropFirst(earlier)
        check(lines.count == 1 && lines.allSatisfy { $0.contains("indexer test host=indexer.example result=working requests=caps,search") },
              "one diagnostics line names the host, the result and the requests")
        check(DiagnosticsLog.lines.allSatisfy { !$0.contains(secret) && !$0.contains("apikey") && !$0.contains("/api?") },
              "diagnostics never carry the key or a request URL")

        // Closing the editor cancels the test: no second request goes out and the caller sees the cancellation.
        let slow = FixtureIndexer([.http(status: 200, body: caps), .http(status: 200, body: rss)])
        let task = Task {
            try await NZBIndexerConnectionTest.run(endpoint: "https://indexer.example/api", apiKey: "key") { url, _ in
                let reply = await slow.answer(url)
                try await Task.sleep(for: .seconds(5))
                return reply
            }
        }
        try await Task.sleep(for: .milliseconds(100))
        task.cancel()
        do { _ = try await task.value; check(false, "a cancelled test reports nothing") }
        catch is CancellationError { check(true, "a cancelled test reports nothing") }
        catch { check(false, "a cancelled test reports nothing (\(error))") }
        let slowRequests = await slow.urls.count
        check(slowRequests == 1, "a cancelled test sends no further request")

        // The whole test shares one time budget: a request that would start after it has run out is never sent.
        let budget = FixtureIndexer([.http(status: 503, body: Data()), .http(status: 200, body: rss)])
        let report = try await NZBIndexerConnectionTest.run(endpoint: "https://indexer.example/api", apiKey: "key", timeout: 0.05) { url, _ in
            let reply = await budget.answer(url)
            try await Task.sleep(for: .milliseconds(120))
            return reply
        }
        let budgetRequests = await budget.urls.count
        check(report.outcome == .timedOut && budgetRequests == 1, "the time budget is shared by both requests")
    }

    // MARK: - Helpers

    enum FixtureError: Error { case bad(String) }
    static func object(_ value: Any?) throws -> [String: Any] {
        guard let value = value as? [String: Any] else { throw FixtureError.bad("expected an object") }
        return value
    }
    static func list(_ value: Any?) throws -> [Any] {
        guard let value = value as? [Any] else { throw FixtureError.bad("expected a list") }
        return value
    }
    static func check(_ condition: Bool, _ label: String) {
        if condition { print("PASS  \(label)") } else { failures += 1; print("FAIL  \(label)") }
    }
}
