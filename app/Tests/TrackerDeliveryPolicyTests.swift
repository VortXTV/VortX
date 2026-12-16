import Foundation

@main enum TrackerDeliveryPolicyTests {
    static func main() {
        let earlier = TrackerConfirmation(viewer: "a", session: 1, item: "one")
        precondition(earlier.matches(viewer: "a", session: 1, item: "one"))
        precondition(!earlier.matches(viewer: "b", session: 1, item: "one"))
        precondition(!earlier.matches(viewer: "a", session: 2, item: "one"))
        precondition(!earlier.matches(viewer: "a", session: 1, item: "two"))
        precondition(!earlier.matches(viewer: nil, session: 1, item: "one"))

        let now = Date(timeIntervalSince1970: 1_000)
        let conflict = TrackerCheckInReceipt(expiresAt: now)
        precondition(conflict != TrackerCheckInReceipt(expiresAt: now))
        precondition(conflict.valid(at: now.addingTimeInterval(-1)))
        precondition(!conflict.valid(at: now) && !conflict.valid(at: now.addingTimeInterval(1)))
        let unknown = TrackerCheckInReceipt(expiresAt: nil)
        precondition(unknown.valid())
        precondition(!unknown.valid(at: Date().addingTimeInterval(61)))
        precondition(unknown.expiresAt == nil && unknown.valid(at: Date().addingTimeInterval(59)))
        let future = Date().addingTimeInterval(120)
        let reported = TrackerCheckInReceipt(expiresAt: future)
        precondition(reported.valid(at: future.addingTimeInterval(-1)) && !reported.valid(at: future))

        let stop = TrackerSample(.stop, position: 899.9, duration: 1_000)
        precondition(!stop.watched)
        let valid = stop.decision { input in
            precondition(input["positionMs"] as? UInt64 == 899_900)
            precondition(input["durationMs"] as? UInt64 == 1_000_000)
            precondition(input["watchedAtPermille"] as? Int == 900 && input["event"] as? String == "stop")
            return Data(#"{"action":"stop","progressPermille":899,"watched":false}"#.utf8)
        }
        precondition(valid.fromTrial && !valid.watched)
        precondition(valid.progress == stop.progress)
        for bad in [#"{"action":"stop","progressPermille":899,"watched":true}"#,
                    #"{"action":"pause","progressPermille":899}"#,
                    #"{"action":"stop","progressPermille":899,"watched":0}"#,
                    #"{"action":"stop","progressPermille":899,"watched":false,"retry":1}"#,
                    #"{"action":"stop","progressPermille":899.0,"watched":false}"#,
                    #"{"action":"stop","progressPermille":900,"watched":false}"#] {
            let rejected = stop.decision { _ in Data(bad.utf8) }
            precondition(!rejected.fromTrial && !rejected.watched && rejected.progress == stop.progress)
        }
        // A fractional clock can round across the boundary. A contradictory engine pair
        // must fall back to the exact host percentage, even if its watched flag agrees.
        let near = TrackerSample(.stop, position: 90.0002, duration: 100.0009)
        precondition(!near.watched)
        for watched in [true, false] {
            let result = near.decision { _ in
                Data(#"{"action":"stop","progressPermille":900,"watched":\#(watched)}"#.utf8)
            }
            precondition(!result.fromTrial && !result.watched && result.progress == near.progress)
        }
        let exact = TrackerSample(.stop, position: 90, duration: 100)
        precondition(exact.watched && exact.decision { _ in nil }.watched)
        precondition(exact.decision { _ in Data(#"{"action":"stop","progressPermille":900,"watched":true}"#.utf8) }.fromTrial)
        precondition(!TrackerSample(.pause, position: 95, duration: 100).watched)
        for duration in [Double.nan, .infinity, -.infinity, -1, 0, .greatestFiniteMagnitude] {
            let invalid = TrackerSample(.stop, position: 20, duration: duration)
            precondition(!invalid.decision { _ in fatalError("invalid point sent") }.watched)
        }
        precondition(TrackerSample(.start, position: 120, duration: 100).decision { _ in
            Data(#"{"action":"start","progressPermille":1000}"#.utf8)
        }.fromTrial)

        var owner = PlaybackScrobbleSessionOwnership<String, String>()
        _ = owner.beginPlayback(itemKey: "one", playbackToken: "first", traktSessionID: "a", simklSessionID: "b")
        _ = owner.beginPlayback(itemKey: "one", playbackToken: "rewatch", traktSessionID: "x", simklSessionID: "y")
        precondition(!owner.owns(itemKey: "one", playbackToken: "first"))
        precondition(!owner.owns(itemKey: "two", playbackToken: "rewatch"))
        precondition(owner.owns(itemKey: "one", playbackToken: "rewatch"))
        precondition(owner.snapshot.traktSessionID == "x")
        precondition(!TrackerTitle.valid(isSeries: true, season: 1, episode: nil))
        precondition(!TrackerTitle.valid(isSeries: true, season: nil, episode: 2))
        precondition(!TrackerTitle.valid(isSeries: true, season: 1, episode: 0))
        precondition(TrackerTitle.valid(isSeries: true, season: 0, episode: 4))
        precondition(TrackerTitle.valid(isSeries: false, season: nil, episode: nil))
        print("PASS tracker consent, rewatch, episode coordinates, exact playback and 90% boundary")
    }
}
