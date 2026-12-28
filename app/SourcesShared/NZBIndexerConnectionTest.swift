import Foundation

/// The Test button in the shared indexer editor (Apple TV, Lite, iPhone, iPad and Mac). Android runs the same
/// test with the same wording (NzbIndexerConnectionTest.kt); both replay scripts/fixtures/nzb-indexer-test-v1.json.
///
/// It sends at most two requests under one time budget:
///   1. caps (`t=caps`): proves the address is a Newznab API and reads which searches it offers. A key or
///      account refusal, a limit, or a transport failure settles the test here.
///   2. a one-item search (`t=search&limit=1`): proves the API key, because most indexers answer caps without
///      one. When caps is not offered or fails, this search alone decides.
/// Only fixed Newznab codes and HTTP statuses reach the user (100 to 102 and 910 are key or account problems,
/// 500 and 501 are limits, as in UsenetFailureMessage); the indexer's own description text never does. HTTP 401
/// or 403 means the key only when the answer is empty or a Newznab document: a web page in its place (a firewall,
/// VPN or region block) is a blocked connection, so nobody re-copies a key that works. The key and the request
/// URLs are never logged.
enum NZBIndexerConnectionTest {
    static let timeout: TimeInterval = 20
    static let buttonTitle = "Test connection"
    static let runningTitle = "Testing…"
    static let buttonHint = "Checks the address and API key without saving them."
    static let requestNote = "A test uses up to two of the indexer's API requests."

    enum Step: String, Sendable { case caps, search }
    enum TransportFailure: String, Sendable, Equatable { case timedOut, unreachable, insecure, redirected, tooLarge }
    /// One request's result, reduced to what the test reads.
    enum Reply: Sendable, Equatable {
        case http(status: Int, body: Data)
        case failed(TransportFailure)
    }
    /// Sends one request with the time left in the budget. Throws only when the test is cancelled.
    typealias Fetch = @Sendable (URL, TimeInterval) async throws -> Reply

    enum Refusal: Sendable, Equatable { case key, suspended, notAllowed, apiDisabled, requestLimit, downloadLimit, other(code: Int) }

    enum Outcome: Sendable, Equatable {
        case working(NZBIndexerClient.Capabilities?)
        case searchRefused(code: Int, NZBIndexerClient.Capabilities?)
        case refused(Refusal)
        case notNewznab
        case serverTrouble(status: Int)
        case unexpectedAnswer(status: Int)
        case blocked(status: Int)
        case unreachable, timedOut, insecure, redirected
        case invalidAddress, missingKey, savedKeyOtherSite, profileChanged

        /// Stable name shared with Android, the fixture and the diagnostics line.
        var key: String {
            switch self {
            case .working: return "working"
            case .searchRefused: return "searchRefused"
            case .refused(let refusal):
                switch refusal {
                case .key: return "refusedKey"
                case .suspended: return "refusedSuspended"
                case .notAllowed: return "refusedNotAllowed"
                case .apiDisabled: return "refusedApiDisabled"
                case .requestLimit: return "refusedRequestLimit"
                case .downloadLimit: return "refusedDownloadLimit"
                case .other: return "refusedOther"
                }
            case .notNewznab: return "notNewznab"
            case .serverTrouble: return "serverTrouble"
            case .unexpectedAnswer: return "unexpectedAnswer"
            case .blocked: return "blocked"
            case .unreachable: return "unreachable"
            case .timedOut: return "timedOut"
            case .insecure: return "insecure"
            case .redirected: return "redirected"
            case .invalidAddress: return "invalidAddress"
            case .missingKey: return "missingKey"
            case .savedKeyOtherSite: return "savedKeyOtherSite"
            case .profileChanged: return "profileChanged"
            }
        }
        var code: Int? {
            switch self {
            case .searchRefused(let code, _), .refused(.other(let code)): return code
            default: return nil
            }
        }
        var status: Int? {
            switch self {
            case .serverTrouble(let status), .unexpectedAnswer(let status), .blocked(let status): return status
            default: return nil
            }
        }
        var capabilities: NZBIndexerClient.Capabilities? {
            switch self {
            case .working(let capabilities), .searchRefused(_, let capabilities): return capabilities
            default: return nil
            }
        }
        var isSuccess: Bool { if case .working = self { return true } else { return false } }
    }

    struct Report: Sendable, Equatable {
        let outcome: Outcome
        /// nil when nothing was sent (the address or key was refused first).
        let elapsedMilliseconds: Int?
        let requests: [Step]
        var quota: NZBQuota?
    }

    // MARK: - Choosing the key

    /// What a press of Test does before any request: the key it sends, or the line that settles it first.
    enum Start: Sendable, Equatable {
        case send(apiKey: String)
        case settle(Outcome)
    }

    /// The same rule as Android, pinned by the fixture's keyChoices. In order: a changed account or profile stops the
    /// test; an address the policy refuses is reported; a typed key is sent, trimmed; a blank key tests the saved
    /// key, but only while the address is still on the saved indexer's site (same scheme, host and port), the same
    /// rule that stops the test following a redirect off that site. `savedKey` is called only when its answer is
    /// about to be sent, so a key never leaves for a site it was not saved for.
    static func start(profileCurrent: Bool, endpoint: String, typedKey: String, savedEndpoint: String?,
                      savedKey: () -> String?) -> Start {
        guard profileCurrent else { return .settle(.profileChanged) }
        guard case .success(let address) = NZBIndexerEndpointPolicy.validate(endpoint) else { return .settle(.invalidAddress) }
        let typed = typedKey.trimmingCharacters(in: .whitespacesAndNewlines)
        if !typed.isEmpty { return .send(apiKey: typed) }
        guard let savedEndpoint else { return .settle(.missingKey) }
        guard case .success(let saved) = NZBIndexerEndpointPolicy.validate(savedEndpoint), site(saved) == site(address) else {
            return .settle(.savedKeyOtherSite)
        }
        guard let key = savedKey()?.trimmingCharacters(in: .whitespacesAndNewlines), !key.isEmpty else {
            return .settle(.missingKey)
        }
        return .send(apiKey: key)
    }

    /// Scheme, host and port, with the default port filled in, for addresses that passed the endpoint policy.
    private static func site(_ url: URL) -> String {
        let scheme = url.scheme?.lowercased() ?? ""
        return "\(scheme)://\(url.host?.lowercased() ?? ""):\(url.port ?? (scheme == "https" ? 443 : 80))"
    }

    // MARK: - Running

    /// The live test against the saved or typed address.
    static func run(endpoint: String, apiKey: String, isCurrent: @MainActor @Sendable () -> Bool) async throws -> Report {
        // An address the policy refuses settles the test before any request, so its fetch is never called.
        guard case .success(let origin) = NZBIndexerEndpointPolicy.validate(endpoint) else {
            return try await run(endpoint: endpoint, apiKey: apiKey) { _, _ in .failed(.unreachable) }
        }
        let live = NZBIndexerTestSession(origin: origin)
        defer { live.close() }
        var report = try await run(endpoint: endpoint, apiKey: apiKey, isCurrent: isCurrent) { url, timeLeft in
            try await live.fetch(url, timeout: timeLeft)
        }
        report.quota = live.observations.latest
        return report
    }

    static func run(endpoint: String, apiKey: String, timeout: TimeInterval = timeout,
                    isCurrent: @MainActor @Sendable () -> Bool = { true }, fetch: @escaping Fetch) async throws -> Report {
        guard case .success(let url) = NZBIndexerEndpointPolicy.validate(endpoint) else {
            return Report(outcome: .invalidAddress, elapsedMilliseconds: nil, requests: [])
        }
        let apiKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let capsURL = NZBIndexerClient.capsURL(endpoint: url, apiKey: apiKey),
              let searchURL = NZBIndexerClient.testSearchURL(endpoint: url, apiKey: apiKey) else {
            return Report(outcome: .missingKey, elapsedMilliseconds: nil, requests: [])
        }
        let clock = ContinuousClock()
        let start = clock.now
        var requests: [Step] = []
        func elapsedMilliseconds() -> Int {
            let elapsed = start.duration(to: clock.now).components
            return Int(elapsed.seconds) * 1000 + Int(elapsed.attoseconds / 1_000_000_000_000_000)
        }
        func send(_ step: Step, _ url: URL) async throws -> Answer {
            guard await isCurrent() else { throw CancellationError() }
            try Task.checkCancellation()
            let timeLeft = timeout - Double(elapsedMilliseconds()) / 1000
            guard timeLeft > 0 else { return .transport(.timedOut) }
            requests.append(step)
            let reply = try await fetch(url, timeLeft)
            try Task.checkCancellation()
            return answer(reply, step: step)
        }
        let caps = try await send(.caps, capsURL)
        let outcome: Outcome
        if let settled = settled(caps) {
            outcome = settled
        } else {
            outcome = decide(capabilities: caps.capabilities, search: try await send(.search, searchURL))
        }
        let report = Report(outcome: outcome, elapsedMilliseconds: elapsedMilliseconds(), requests: requests)
        DiagnosticsLog.log("usenet", "indexer test host=\(url.host?.lowercased() ?? "invalid") result=\(outcome.key)"
            + (outcome.code.map { " code=\($0)" } ?? "") + (outcome.status.map { " status=\($0)" } ?? "")
            + " requests=\(requests.map(\.rawValue).joined(separator: ",")) elapsed=\(report.elapsedMilliseconds ?? 0)ms")
        return report
    }

    // MARK: - Classification

    /// What one answer said, before the test decides what it means.
    private enum Answer: Equatable {
        case capabilities(NZBIndexerClient.Capabilities)
        case releases
        case refusal(code: Int)
        case http(status: Int)
        /// HTTP 401 or 403 with a body that is neither empty nor Newznab: something in front of the indexer said no.
        case blocked(status: Int)
        case notNewznab
        case transport(TransportFailure)

        var capabilities: NZBIndexerClient.Capabilities? {
            if case .capabilities(let capabilities) = self { return capabilities } else { return nil }
        }
    }

    /// A Newznab refusal is read from the body whatever the HTTP status, since some indexers send it with 401
    /// or 403. Anything else that is not a success is the status itself.
    private static func answer(_ reply: Reply, step: Step) -> Answer {
        switch reply {
        case .failed(.tooLarge): return .notNewznab
        case .failed(let failure): return .transport(failure)
        case .http(let status, let body):
            let succeeded = (200..<300).contains(status)
            do {
                switch step {
                case .caps:
                    let capabilities = try NZBIndexerClient.parseCaps(data: body)
                    return succeeded ? .capabilities(capabilities) : .http(status: status)
                case .search:
                    _ = try NZBIndexerClient.parseCounting(data: body, indexerHost: nil)
                    return succeeded ? .releases : .http(status: status)
                }
            } catch NZBIndexerClient.Failure.api(let code) {
                return .refusal(code: code)
            } catch {
                if succeeded { return .notNewznab }
                if status == 401 || status == 403, !isBlank(body) { return .blocked(status: status) }
                return .http(status: status)
            }
        }
    }

    private static func isBlank(_ body: Data) -> Bool { body.allSatisfy { [0x20, 0x09, 0x0A, 0x0D].contains($0) } }

    /// Answers that settle the test wherever they appear: key and account refusals, blocks, limits, and transport
    /// failures.
    private static func settled(_ answer: Answer) -> Outcome? {
        switch answer {
        case .refusal(code: 100), .http(status: 401), .http(status: 403): return .refused(.key)
        case .refusal(code: 101): return .refused(.suspended)
        case .refusal(code: 102): return .refused(.notAllowed)
        case .refusal(code: 910): return .refused(.apiDisabled)
        case .refusal(code: 500), .http(status: 429): return .refused(.requestLimit)
        case .refusal(code: 501): return .refused(.downloadLimit)
        case .blocked(let status): return .blocked(status: status)
        case .transport(.timedOut): return .timedOut
        case .transport(.insecure): return .insecure
        case .transport(.redirected): return .redirected
        case .transport: return .unreachable
        default: return nil
        }
    }

    /// The search's answer, read with what caps said (nil when caps was not offered or failed).
    private static func decide(capabilities: NZBIndexerClient.Capabilities?, search: Answer) -> Outcome {
        if let settled = settled(search) { return settled }
        switch search {
        case .releases:
            return .working(capabilities)
        case .refusal(let code):
            if capabilities != nil { return .searchRefused(code: code, capabilities) }
            return .refused(.other(code: code))
        case .http(let status) where status >= 500:
            return .serverTrouble(status: status)
        case .http(let status):
            if capabilities != nil { return .unexpectedAnswer(status: status) }
            return .notNewznab
        case .capabilities, .notNewznab, .transport, .blocked:
            return .notNewznab
        }
    }

    // MARK: - Wording (identical on Android: res/values/strings_usenet_test.xml)

    static func headline(_ outcome: Outcome) -> String {
        switch outcome {
        case .working: return "Connected. Your API key works."
        case .searchRefused(let code, _):
            return "Connected, but the indexer turned down a test search (code \(code)), so searches may come back empty."
        case .refused(let refusal):
            switch refusal {
            case .key: return "The indexer didn't accept this API key. Copy it again from your account page on the indexer's site."
            case .suspended: return "The indexer says this account is suspended. Check your account on the indexer's site."
            case .notAllowed: return "This account isn't allowed to use the indexer's API. Check your membership on the indexer's site."
            case .apiDisabled: return "The indexer has switched its API off for now. Try again later."
            case .requestLimit: return "You've reached this indexer's request limit for now. Searches will work again once it resets."
            case .downloadLimit: return "You've reached this indexer's download limit for now. It will work again once the limit resets."
            case .other(let code): return "The indexer refused the test (code \(code)). Check your account on the indexer's site."
            }
        case .notNewznab:
            return "Something answered at this address, but it isn't a Newznab API. Check the address; it usually ends in /api."
        case .serverTrouble(let status): return "The indexer is having trouble right now (error \(status)). Try again later."
        case .unexpectedAnswer(let status):
            return "The indexer gave an unexpected answer (error \(status)). Check the address, or try again later."
        case .blocked(let status):
            return "The indexer's site turned this connection away (error \(status)). Check the address and API key."
                + " A VPN or network filter can also cause this."
        case .unreachable: return "Couldn't reach this indexer. Check the address and your internet connection."
        case .timedOut: return "The indexer took too long to answer. Try again in a moment."
        case .insecure: return "Couldn't make a secure connection to this indexer. Check the address."
        case .redirected:
            return "This address sends VortX somewhere else. Enter the indexer's API address instead; it usually ends in /api."
        case .invalidAddress: return "Enter a valid HTTPS address for the indexer first."
        case .missingKey: return "Enter the indexer's API key first."
        case .savedKeyOtherSite:
            return "This address is on a different site from the saved one, so VortX won't send the saved API key there."
                + " Enter the API key for this address."
        case .profileChanged: return "The active account or profile changed. Reopen this page."
        }
    }

    static func capabilitiesLine(_ capabilities: NZBIndexerClient.Capabilities) -> String {
        switch (capabilities.movieSearch, capabilities.tvSearch) {
        case (true, true): return "Movie and TV searches are supported."
        case (true, false): return "Movie searches are supported, but TV searches aren't listed."
        case (false, true): return "TV searches are supported, but movie searches aren't listed."
        case (false, false): return "Movie and TV searches aren't listed, so results may be limited."
        }
    }

    /// Tenths of a second, rounded half up in whole numbers so Android prints exactly the same figure.
    static func timeTaken(milliseconds: Int) -> String {
        let tenths = max(1, (max(0, milliseconds) + 50) / 100)
        return "Time taken: \(tenths / 10).\(tenths % 10) seconds."
    }

    /// Everything the result row says, in reading order, for VoiceOver and the on-screen text alike.
    static func spokenSummary(_ report: Report) -> String {
        var lines = [headline(report.outcome)]
        if let capabilities = report.outcome.capabilities { lines.append(capabilitiesLine(capabilities)) }
        if let elapsed = report.elapsedMilliseconds { lines.append(timeTaken(milliseconds: elapsed)) }
        return lines.joined(separator: " ")
    }
}
