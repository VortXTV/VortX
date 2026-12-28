import Foundation

enum VortXEdgeAuth { static func sign(_ request: inout URLRequest) {} }

@MainActor private final class Memory: LiveTVStorage {
    var data: [String: Data] = [:]
    var enabled = true
    func data(forKey key: String) -> Data? { data[key] }
    func setData(_ value: Data?, forKey key: String) { if enabled { data[key] = value } }
}

@main enum LiveWatchTimeTests {
    static let day = 20_100
    static let now = Double(day * 86_400)
    static func station(_ index: Int) -> String {
        "station." + String(format: "%064llx", Int64(index))
    }
    static func check(_ test: Bool, _ message: String) {
        guard test else { print("FAIL", message); exit(1) }
    }

    static func clock() {
        var clock = LiveWatchClock<Int>()
        func tick(_ t: Double, _ p: Double, rate: Double = 1, owner: Int = 1,
                  active: Bool = true, offset: Double = 0) -> Int {
            clock.observe(owner: owner, uptime: t, wall: now + t + offset,
                          position: p, rate: rate, eligible: active)?.milliseconds ?? 0
        }
        check(tick(0, 10) == 0 && tick(1, 11) == 1000, "a first frame alone is not time")
        check(tick(2, 11) == 0 && tick(3, 11.25) == 250, "stalls and partial playback")
        check(tick(4, 99) == 0 && tick(5, 11) == 0, "seek and rewind")
        check(tick(15, 21) == 0 && tick(16, 22, active: false) == 0 && tick(17, 23) == 0, "gaps and ineligible intervals")
        check(tick(18, 24, owner: 2) == 0 && tick(19, 25) == 0, "load ownership")
        clock.reset()
        check(tick(20, 26) == 0 && tick(21, 28, rate: 2) == 0 && tick(22, 30, rate: 2) == 1000, "rate and explicit pause")
        check(tick(23, 32, rate: 2, offset: 3600) == 0, "clock change")
        check(tick(24, 34) == 0 && tick(23, 35) == 0 && tick(24, .nan) == 0 && tick(25, 37) == 0, "invalid clocks")
        check(tick(26, 38, rate: 0) == 0 && tick(.infinity, 1) == 0 && tick(27, 39, offset: .infinity) == 0,
              "non-finite samples reject without a trap")
        check(tick(30, 40, offset: -30) == 0 && tick(30.125, 40.125, offset: -30.2) == 0,
              "a backward day boundary cannot move credit into yesterday")
        print("PASS monotonic advancing playback, ownership, eligibility, time jumps, speed and interruption")
    }

    @MainActor static func main() {
        clock()
        let memory = Memory()
        let profile = UUID()
        let store = LiveWatchTimeStore(storage: memory, profile: profile, stamp: "owner")
        let replacement = LiveWatchTimeStore(storage: memory, profile: profile, stamp: "replacement")
        let other = LiveWatchTimeStore(storage: memory, profile: UUID(), stamp: "owner")
        let channel = station(1)
        let crossing = LiveWatchSpan(end: now + 0.25, milliseconds: 1000)
        check(store.read() == nil && !store.hasData, "default off")
        check(!store.append([crossing], station: channel, consent: UUID()) && memory.data.isEmpty, "no implicit opt-in")
        check(store.enable(), "opt in")
        guard let consent = store.read()?.consent else { exit(1) }
        check(replacement.read() == nil && other.read() == nil && !store.enable(), "isolation and stale opt-in")
        check(!store.append([crossing], station: "Sensitive Station", consent: consent), "do not store names")
        check(!store.append([crossing], station: "https://example.invalid/stream", consent: consent), "do not store addresses")
        check(store.append([crossing], station: channel, consent: consent), "measured span")
        func total(_ period: LiveWatchLedger.Period, _ channels: Set<String> = [station(1)]) -> Int? {
            store.read()?.summary(period, today: day, visible: channels).milliseconds
        }
        check(total(.today) == 250 && total(.week) == 1000 && total(.all, []) == 0, "split at UTC midnight and hide removed stations")
        for d in [6, 7, 29, 30] {
            check(store.append([.init(end: now - Double(d * 86_400) + 1, milliseconds: 1000)],
                               station: channel, consent: consent), "retained day")
        }
        check(total(.week) == 2000 && total(.month) == 4000 && total(.all) == 5000, "UTC rolling boundaries")
        let channels = Set((1...12).map(station))
        for index in (2...12).reversed() {
            check(store.append([.init(end: now + Double(index), milliseconds: 1000)],
                               station: station(index), consent: consent), "additional channel")
        }
        let ranking = store.read()!.summary(.all, today: day, visible: channels)
        check(ranking.milliseconds == 16000 && ranking.top.map(\.station) == (1...8).map(station)
            && ranking.top.map(\.rank) == Array(1...8), "stable ties, one row per station, totals include all stations")
        check(!store.append([.init(end: .nan, milliseconds: 1)], station: channel, consent: consent)
            && !store.append([.init(end: now, milliseconds: .max)], station: channel, consent: consent), "invalid intervals")
        let saved = String(decoding: memory.data.values.first!, as: UTF8.self)
        check(!saved.contains("Sensitive") && !saved.contains("example.invalid") && !saved.contains("owner"),
              "no station text or account identifiers in the document")
        check(store.erase(consent: consent) && total(.all) == 0, "erase while remaining opted in")
        check(!store.append([crossing], station: channel, consent: consent), "erase rejects late player")
        let fresh = store.read()!.consent
        check(fresh != consent && !store.erase(consent: consent), "old confirmation cannot erase a new generation")
        var ledger = LiveWatchLedger()
        for index in 1...(LiveWatchLedger.capacity + 5) {
            check(ledger.append([.init(end: now + Double(index), milliseconds: 1000)], station: station(index)), "fill")
        }
        let all = Set((1...(LiveWatchLedger.capacity + 5)).map(station))
        check(ledger.summary(.all, today: day, visible: all).milliseconds == LiveWatchLedger.capacity * 1000,
              "bounded station days")
        check(ledger.summary(.all, today: day + 366, visible: all).milliseconds == 0
              && ledger.summary(.all, today: day - 1, visible: all).milliseconds == 0, "expired and future periods")
        check(store.disable() && !store.hasData && !store.append([crossing], station: channel, consent: fresh),
              "opt out erases everything")
        memory.enabled = false
        check(!store.enable(), "failed save")
        memory.enabled = true
        check(store.enable(), "fresh opt in")
        let key = memory.data.keys.first!
        let first: [String: Any] = ["day": day, "station": channel, "milliseconds": 43_200_001]
        let second: [String: Any] = ["day": day, "station": station(2), "milliseconds": 43_200_001]
        for buckets in [[first, first], [first, second]] {
            memory.data[key] = try! JSONSerialization.data(withJSONObject: ["consent": UUID().uuidString, "buckets": buckets])
            check(store.read() == nil, "duplicate rows or a total exceeding 24 hours in one UTC day")
        }
        memory.data[key] = Data("{}".utf8)
        check(store.read() == nil && store.hasData && !store.enable(), "corrupt storage fails closed")
        memory.data[key] = Data(repeating: 1, count: 100_000)
        check(store.read() == nil && store.disable() && memory.data.isEmpty, "oversize data can still be erased")
        print("PASS UTC ranges, bounded storage, ranked accessible channels, consent, erasure, isolation and malformed data")
        var current = false
        func session() -> LiveWatchSession<Int>? {
            LiveWatchSession(store: store, station: channel) { current }
        }
        check(session() == nil, "closed viewer")
        current = true
        check(session() == nil && store.enable(), "no recorder without consent")
        guard let player = session() else { exit(1) }
        func tick(_ t: Double, eligible: Bool = true) {
            player.sample(owner: 1, uptime: t, wall: now + t + 10, position: t, rate: 1, eligible: eligible)
        }
        tick(0)
        tick(1)
        tick(2, eligible: false)
        tick(3)
        tick(4)
        player.suspend()
        check(total(.all) == 2000, "suspend only flushes observed spans")
        tick(5)
        tick(6)
        current = false
        player.suspend()
        current = true
        tick(7)
        tick(8)
        player.suspend()
        check(total(.all) == 2000, "revocation closes the original player even on a round trip")
        let next = session()!
        for second in 0...6 {
            next.sample(owner: 1, uptime: Double(second), wall: now + Double(second) + 20,
                        position: Double(second), rate: 1, eligible: true)
        }
        check(total(.all) == 7000, "bounded periodic checkpoint")
        check(store.disable() && store.enable(), "replace the grant")
        next.suspend()
        check(total(.all) == 0, "late callbacks never resurrect an erased document")
        print("PASS pause, periodic checkpoint, opt-out while playing and revocation before flush")
    }
}
