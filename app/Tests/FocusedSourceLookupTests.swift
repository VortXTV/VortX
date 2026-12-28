import Foundation

/// Run with scripts/test-focused-source-lookup.sh. No transport, account or defaults domain is mounted.
@main struct FocusedSourceLookupTests {
    @MainActor static func main() {
        typealias Target = FocusedSourceLookup.Target
        typealias Plan = VortxProviderLegPolicy.SourceLookup
        var total = 0
        func check(_ passed: Bool, _ message: String) {
            guard passed else { fatalError(message) }
            total += 1
        }
        let movie = Target(type: "movie", id: "tt1234567")!
        let episode = Target(type: "series", id: "tt1234567", videoID: "tt1234567:2:9")!
        check(Target(type: "series", id: movie.id) == nil, "no guessed episode")
        for bad in ["tt1234567", "tt1111111:2:9", "tt1234567:02:9", "tt1234567:2:0",
                    "tt1234567:2", "tt1234567:2:9?token", "tt1234567:0:1:2"] {
            check(Target(type: "series", id: movie.id, videoID: bad) == nil, "invalid episode")
        }
        for bad in ["", "tt", "tt0000000", "tmdb:42", "tt1234567:1:1", "tt1234567?q", "tt123456٧",
                    "tt12345678912345", "https://example.invalid"] {
            check(Target(type: "movie", id: bad) == nil, "invalid title")
        }
        check(Target(type: "movie", id: movie.id, videoID: "tt1111111") == nil, "conflicting movie identity")
        check(Target(type: "live", id: movie.id) == nil, "no live")
        let declarations: [VortxJSON?] = [
            .object(["resources": .array([.string("catalog")])]),
            .object(["resources": .array([.string("meta")])]),
            .object(["resources": .array([.string("stream")]), "types": .array([.string("series")])]),
            .object(["resources": .array([.object(["name": .string("stream"), "idPrefixes": .array([.string("tt")]),
                                                   "types": .array([.string("movie")])])]), "types": .array([.string("series")])]),
            nil, .object(["resources": .array([.integer(2)])]),
            .object(["resources": .array([.string("stream")]), "idPrefixes": .array([.string("anime:")])]),
            .object(["resources": .array([.object(["name": .string("stream"), "idPrefixes": .array([])])]),
                     "idPrefixes": .array([.string("other")])]),
            .object(["resources": .array([.string("stream"), .string("meta")])])
        ]
        let registry = declarations.enumerated().map { i, manifest in
            VortxResourceAddon(id: "p\(i)", transportUrl: "https://host.invalid/hidden/\(i)", manifest: manifest)
        }
        func plan(_ target: Target) -> Plan {
            Plan(request: target.request, stream: target.stream, addons: registry)
        }
        let order = Array(registry.indices)
        check(plan(movie).order(order, resource: .meta) == [1, 4, 5, 8, 0, 2, 3, 6, 7], "stable metadata priority")
        check(plan(movie).order(order, resource: .stream) == [3, 4, 5, 7, 8, 0, 1, 2, 6], "movie order")
        check(plan(episode).order(order, resource: .stream) == [2, 4, 5, 7, 8, 0, 1, 3, 6], "series order")
        check(!String(reflecting: plan(movie)).contains("hidden"), "plans hold only installation positions")
        check(VortxProviderLegPolicy.streamOrder(count: registry.count, degraded: [3, 6], lookup: plan(movie)) ==
              [4, 5, 7, 8, 0, 1, 2, 3, 6], "declared match cannot jump the health boundary")
        let uncertain: [VortxResourceAddon] = [
            .init(id: "a", transportUrl: "", manifest: .object(["resources": .array([.string("Stream")])])),
            .init(id: "b", transportUrl: "", manifest: .object(["resources": .array([.string("stream")])])),
            .init(id: "c", transportUrl: "", manifest: .object(["resources": .array(Array(repeating: .string("catalog"), count: 33))])),
            .init(id: "d", transportUrl: "", manifest: .object(["resources": .array([.string("stream")])]))
        ]
        check(Plan(request: movie.request, stream: movie.stream, addons: uncertain)
              .order(Array(uncertain.indices), resource: .stream) == Array(uncertain.indices),
              "unknown or oversized declarations preserve installed priority")
        let origin = ContinuousClock.now
        let slot = FocusedSourceLookup()
        var generation = 1
        var scans = 0
        func begin(_ target: Target, allowed: Bool = true) -> UUID? {
            let owner = generation
            return slot.begin(target, now: origin, isCurrent: { allowed && generation == owner })
        }
        func settle(_ id: UUID, at millis: Int = 850) {
            slot.settle(id, now: origin + .milliseconds(millis)) { target in
                scans += 1
                return plan(target)
            }
        }
        func take(_ target: Target, at millis: Int = 1_000, fresh: Bool = false) -> Plan? {
            slot.take(request: target.request, stream: target.stream, fresh: fresh, now: origin + .milliseconds(millis))
        }
        check(begin(movie, allowed: false) == nil, "disabled or ineligible")
        let first = begin(movie)!
        settle(first, at: 799)
        check(scans == 0, "early wake cannot scan")
        check(take(movie) == nil, "demand before dwell never waits")
        settle(first)
        check(scans == 0, "demand retired the delayed job")
        let retired = begin(movie)!, replacement = begin(episode)!
        settle(retired)
        slot.leave(retired)
        settle(replacement)
        settle(replacement)
        check(scans == 1 && take(episode) == plan(episode), "one scan after rapid movement, old blur cannot cancel")
        check(take(episode) == nil, "single use")
        let left = begin(movie)!
        slot.leave(left)
        settle(left)
        check(scans == 1 && take(movie) == nil, "offscreen before dwell")
        let dismissed = begin(movie)!
        settle(dismissed)
        slot.leave(dismissed)
        check(take(movie) == nil, "dismissed before adoption")
        let adopted = begin(movie)!
        settle(adopted)
        slot.adopt(movie)
        slot.leave(adopted)
        check(take(movie) == plan(movie), "opening survives blur")
        let previous = begin(movie)!
        generation += 1
        settle(previous)
        check(scans == 3 && take(movie) == nil, "generation changes prevent scanning")
        settle(begin(movie)!)
        generation += 2
        check(take(movie) == nil, "owner or settings ABA after scan")
        settle(begin(movie)!)
        check(take(episode) == nil && take(movie) == nil, "wrong request retires lookup")
        settle(begin(movie)!)
        check(take(movie, fresh: true) == nil && take(movie) == nil, "explicit reload bypasses")
        settle(begin(movie)!)
        check(take(movie, at: 849) == nil, "clock reversal")
        settle(begin(movie)!)
        check(take(movie, at: 20_850) == nil, "expiry boundary")
        settle(begin(movie)!)
        check(take(movie, at: 20_849) == plan(movie), "inside lifetime")
        let poster = begin(movie)!
        settle(poster)
        slot.adopt(movie)
        let preview = slot.transfer(movie, now: origin + .seconds(1))
        check(preview != nil && preview != poster, "Quick View receives a separate observer")
        slot.leave(poster)
        check(take(movie) == plan(movie), "poster blur cannot cancel a transferred lookup")
        settle(begin(movie)!)
        slot.adopt(movie)
        let dismissedPreview = slot.transfer(movie, now: origin + .seconds(1))!
        slot.leave(dismissedPreview)
        check(take(movie) == nil, "dismissed preview releases the original lookup")
        settle(begin(movie)!)
        slot.adopt(movie)
        check(slot.transfer(episode, now: origin + .seconds(1)) == nil, "cannot transfer to another video")
        check(slot.transfer(movie, now: origin + .seconds(21)) == nil, "transfer cannot renew the lifetime")
        func action(_ target: Target, extra: [VortxJSON] = [], live: Bool = false) -> VortxJSON {
            let meta: VortxJSON = .object(["resource": .string("meta"), "type": .string(target.type),
                                          "id": .string(target.id), "extra": .array([])])
            let stream: VortxJSON = .object(["resource": .string("stream"), "type": .string(target.type),
                                            "id": .string(target.videoID), "extra": .array(extra)])
            var args: [String: VortxJSON] = ["metaPath": meta, "streamPath": stream]
            if live { args["liveProvider"] = .string("synthetic") }
            return .object(["action": .string("Load"), "args": .object([
                "model": .string("MetaDetails"), "args": .object(args)])])
        }
        settle(begin(episode)!)
        check(slot.take(action: action(episode), fresh: false, now: origin + .seconds(1)) == plan(episode),
              "selection reuses matching paths")
        for request in [action(movie), action(episode, live: true), action(episode, extra: [.array([])]), .null] {
            settle(begin(episode)!)
            check(slot.take(action: request, fresh: false, now: origin + .seconds(1)) == nil && take(episode) == nil,
                  "mismatch, narrowed provider, extras or unload retire the slot")
        }
        let privacy = begin(movie)!
        slot.settle(privacy, now: origin + .seconds(1)) { target in generation += 1; return plan(target) }
        check(take(movie) == nil, "reentrant retirement")
        print("Focused source lookup checks=\(total)")
    }
}
