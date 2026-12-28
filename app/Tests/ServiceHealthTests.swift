import Foundation

@main
struct ServiceHealthTests {
    static func main() async {
        typealias History = ServiceHealthHistory
        typealias Outcome = History.Outcome
        let clock = ContinuousClock.now
        let owner = UUID()
        let history = History()
        var total = 0
        func expect(_ value: Bool, _ description: String) {
            precondition(value, description)
            total += 1
        }
        func row(_ service: History.Service, at time: ContinuousClock.Instant) -> History.Row {
            history.rows(for: owner, at: time).first { $0.service == service }!
        }
        expect(history.begin(.trakt) == nil, "No collection before an eligible viewer")
        history.activate(owner)
        expect(history.rows(for: UUID()).isEmpty, "Other viewers cannot read")
        expect(history.rows(for: owner).allSatisfy { $0.state == .unknown }, "No observations yet")
        for (code, expected) in [(200, Outcome.responded), (204, .responded), (401, .authRequired),
                                  (403, .blocked), (408, .timeout), (429, .rateLimited),
                                  (500, .serviceError), (503, .serviceError), (504, .timeout),
                                  (404, .requestFailed), (402, .requestFailed), (302, .requestFailed)] {
            expect(Outcome.http(code) == expected, "HTTP classification \(code)")
        }
        expect(Outcome.transport(URLError(.notConnectedToInternet)) == .offline, "No connection is not an outage")
        expect(Outcome.transport(URLError(.timedOut)) == .timeout, "Local timeout")
        expect(Outcome.transport(URLError(.cannotConnectToHost)) == .requestFailed, "No invented outage")
        expect(Outcome.transport(CancellationError()) == nil && Outcome.transport(URLError(.cancelled)) == nil,
               "Cancellation is not a failure")
        let first = history.begin(.trakt, at: clock)!
        history.finish(first, .responded, at: clock + .milliseconds(82))
        let good = row(.trakt, at: clock + .seconds(1))
        expect(good.state == .recent(.responded) && good.milliseconds == 82 && good.ageSeconds == 0, "Recent latency")
        expect(row(.trakt, at: clock + .seconds(900)).state == .recent(.responded), "Age starts on receipt")
        let old = row(.trakt, at: clock + .milliseconds(900_082))
        expect(old.state == .expired && old.milliseconds == nil && old.ageSeconds == nil, "Stale timing and verdict disappear")
        expect(row(.trakt, at: clock + .seconds(910)).state == .expired, "Expired history differs from no history")
        let stale = history.begin(.trakt, at: clock)!
        let fresh = history.begin(.trakt, at: clock + .seconds(1))!
        history.finish(fresh, .blocked, at: clock + .seconds(2))
        history.finish(stale, .responded, at: clock + .seconds(3))
        expect(row(.trakt, at: clock + .seconds(4)).state == .recent(.blocked), "Delayed earlier requests cannot overwrite a newer result")
        let sameTime = history.begin(.simkl, at: clock)!
        history.finish(sameTime, .responded, at: clock)
        let pending = history.begin(.trakt, at: clock)!
        history.retire([.trakt])
        history.finish(pending, .responded, at: clock)
        expect(row(.trakt, at: clock).state == .unknown && row(.simkl, at: clock).state == .recent(.responded),
               "Provider reset revokes only its own pending and completed requests")
        let pendingClear = history.begin(.addons, at: clock)!
        history.clear(for: UUID())
        expect(row(.simkl, at: clock).state == .recent(.responded), "A stale clear cannot erase current evidence")
        history.clear(for: owner)
        history.finish(pendingClear, .responded, at: clock)
        expect(history.rows(for: owner, at: clock).allSatisfy { $0.state == .unknown }, "Clear revokes in-flight requests")
        let pendingSwap = history.begin(.trakt, at: clock)!
        history.activate(nil)
        expect(history.begin(.trakt) == nil && history.rows(for: owner).isEmpty, "Picker and child state fail closed")
        history.activate(owner)
        history.finish(pendingSwap, .responded, at: clock)
        expect(row(.trakt, at: clock).state == .unknown, "A to B to A cannot revive old work")
        let cancelled = history.begin(.simkl, at: clock)!
        await Task {
            withUnsafeCurrentTask { $0?.cancel() }
            history.finish(cancelled, .requestFailed, at: clock)
        }.value
        expect(row(.simkl, at: clock).state == .unknown, "A cancelled task cannot publish")
        var manifests = History.Manifests()
        manifests.include(.responded)
        manifests.include(.blocked)
        manifests.include(.requestFailed)
        let group = history.begin(.addons, at: clock)!
        history.finish(group, manifests.result, manifests: manifests, at: clock + .seconds(1))
        let batch = row(.addons, at: clock + .seconds(2))
        expect(batch.state == .recent(.partial) && batch.manifests?.responded == 1 &&
               batch.manifests?.total == 3 && batch.manifests?.blocked == 1, "Aggregate mixed manifest results")
        expect(row(.addons, at: clock + .seconds(901)).manifests == nil, "Manifest counts expire")
        var denied = History.Manifests()
        denied.include(.blocked)
        expect(denied.result == .blocked, "Explicit manifest refusal")
        expect(History.Manifests().result == nil, "A cancelled batch has no result")
        let obs = history.begin(.mdblist, at: clock)!
        history.finish(obs, .quota, at: clock)
        expect(row(.mdblist, at: clock).state == .recent(.quota), "Explicit quota evidence")
        expect(good.showing(.unsupported).state == .unsupported &&
               good.showing(.signedOut).state == .signedOut &&
               good.showing(.expires(.distantPast)).state == .expiredCredentials &&
               good.showing(.unknown).state == .unknown, "Local authority dominates a stale success")
        expect(good.showing(.signedOut).milliseconds == nil && good.showing(.available) == good,
               "Hidden state never exposes old timing")
        let expiry = Date(timeIntervalSince1970: 200)
        expect(good.showing(.expires(expiry), now: expiry.addingTimeInterval(-1)) == good &&
               good.showing(.expires(expiry), now: expiry).state == .expiredCredentials,
               "A live screen crosses a confirmed hard expiry without another credential read")
        history.setDebridRevision(4)
        expect(history.debridPermit(revision: 3) == nil, "An old credential revision is never admitted")
        let permit = history.debridPermit(revision: 4)!
        expect(history.beginDebrid(.torBox) == nil, "Ungated debrid work cannot publish")
        History.$debrid.withValue(permit) {
            expect(history.beginDebrid(.trakt) == nil, "Debrid grants cannot publish to another group")
            let request = history.beginDebrid(.realDebrid)!
            history.finish(request, .responded)
            expect(row(.realDebrid, at: .now).state == .recent(.responded), "Known service recorded")
            let late = history.beginDebrid(.torBox)!
            history.setDebridRevision(5)
            history.finish(late, .responded)
            expect(row(.torBox, at: .now).state == .unknown && row(.realDebrid, at: .now).state == .unknown,
                   "Credential revision erases debrid history and rejects late completions")
            expect(history.beginDebrid(.premiumize) == nil, "Subsequent work still bound to the original key")
        }
        let visit = history.debridPermit(revision: 5)!
        history.clear(for: owner)
        History.$debrid.withValue(visit) {
            expect(history.beginDebrid(.torBox) == nil, "A suspended provider operation cannot cross clear")
        }
        expect(History.Service.debrid(host: "api.real-debrid.com") == .realDebrid &&
               History.Service.debrid(host: "api.alldebrid.com") == .allDebrid &&
               History.Service.debrid(host: "www.premiumize.me") == .premiumize &&
               History.Service.debrid(host: "api.torbox.app") == .torBox &&
               History.Service.debrid(host: "api.torbox.app.invalid") == nil,
               "Only known provider responses qualify")
        let wirePermit = history.debridPermit(revision: 5)!
        await History.$debrid.withValue(wirePermit) {
            let host = "api.torbox.app"
            let reply = HTTPURLResponse(url: URL(string: "https://api.torbox.app/")!, statusCode: 429,
                                        httpVersion: nil, headerFields: nil)!
            let observed = try? await history.debridResponse(host: host) { (42, reply) }
            expect(observed?.0 == 42 && observed?.1 === reply &&
                   row(.torBox, at: .now).state == .recent(.rateLimited),
                   "Observing a header preserves the transport payload and response")
            let redirected = HTTPURLResponse(url: URL(string: "https://redirect.invalid/")!, statusCode: 200,
                                             httpVersion: nil, headerFields: nil)!
            _ = try? await history.debridResponse(host: host) { (0, redirected) }
            expect(row(.torBox, at: .now).state == .recent(.rateLimited),
                   "A redirect cannot certify the original provider")
            do {
                let _: (Int, URLResponse) = try await history.debridResponse(host: host) { throw URLError(.timedOut) }
                expect(false, "A transport failure must be rethrown")
            } catch {
                expect((error as? URLError)?.code == .timedOut &&
                       row(.torBox, at: .now).state == .recent(.timeout),
                       "Timeout evidence does not replace the caller’s error")
            }
        }
        history.activate(nil)
        let hiddenBatch = history.batchPermit()
        history.activate(owner)
        History.$batch.withValue(hiddenBatch) {
            expect(history.begin(.mdblist) == nil, "Work scheduled while locked cannot cross an unlock")
        }
        await withTaskGroup(of: Void.self) { tasks in
            for _ in 0..<50 {
                tasks.addTask {
                    for service in History.Service.allCases {
                        if let token = history.begin(service) { history.finish(token, .responded) }
                    }
                }
            }
        }
        let final = history.rows(for: owner)
        expect(final.count == 8 && Set(final.map(\.service)).count == 8, "Evidence is strictly bounded by known services")
        print("PASS service health \(total) checks")
    }
}
