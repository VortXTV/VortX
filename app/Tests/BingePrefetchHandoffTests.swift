import Foundation

// Unit contracts for the libmpv prefetch handoff: the arm gate, the arming and disarming command order, the
// replace handoff, the cap state machine, the end-of-file dedupe and the handoff line's prefetch label. A fake
// recorder stands in for libmpv and keeps every command in order.
//
// Run: scripts/test-binge-prefetch-handoff.sh

private final class FakeMPV: MPVPrefetchCommandSink {
    var commands: [String] = []
    var nextEntryID: Int64 = 7
    var refuseOption: String?
    var refuseAppend = false

    func setPrefetchOption(_ name: String, _ value: String) -> Bool {
        commands.append("set \(name)=\(value)")
        return name != refuseOption
    }

    func appendPrefetchEntry(_ url: String) -> Int64? {
        commands.append("append \(url)")
        return refuseAppend ? nil : nextEntryID
    }

    func removePrefetchEntry(id: Int64) -> Bool {
        commands.append("remove \(id)")
        return true
    }
}

@main
private enum BingePrefetchHandoffTests {
    static func main() {
        var passed = 0
        var failed = 0
        func expect(_ condition: Bool, _ name: String) {
            if condition {
                passed += 1
            } else {
                failed += 1
                print("FAIL  \(name)")
            }
        }
        let next = "https://cdn.example.net/show/s01e02.mkv?token=abc"
        let other = "https://cdn.example.net/show/s01e03.mkv"
        let mib: Int64 = 1_048_576
        let armSequence = [
            "set prefetch-playlist=yes", "set keep-open=always", "set keep-open-pause=no", "append \(next)",
        ]

        // MARK: Remote switch and platform caps

        expect(BingePrefetchConfig.remoteConfigKey == "bingePrefetchHandoff",
               "one remote key on every Apple platform (Android reads its own)")
        expect(BingePrefetchConfig.bakedDefault(for: .macOS), "Mac is on by default")
        expect(BingePrefetchConfig.bakedDefault(for: .iOS), "iPhone and iPad are on by default")
        expect(!BingePrefetchConfig.bakedDefault(for: .tvOS), "Apple TV is off by default (tvOS memory)")
        expect(BingePrefetchConfig.capBytes(for: .macOS) == 128 * mib, "Mac prefetch cap is 128 MiB")
        expect(BingePrefetchConfig.capBytes(for: .iOS) == 64 * mib, "iPhone and iPad prefetch cap is 64 MiB")
        expect(BingePrefetchConfig.capBytes(for: .tvOS) == 64 * mib, "Apple TV prefetch cap is 64 MiB")
        expect(BingePrefetchConfig.isEnabled(platform: .tvOS) { key, fallback in
            key == "bingePrefetchHandoff" ? true : fallback
        }, "a remote true turns Apple TV on")
        expect(!BingePrefetchConfig.isEnabled(platform: .macOS) { _, _ in false }, "a remote false turns Mac off")
        expect(BingePrefetchConfig.isEnabled(platform: .iOS) { _, fallback in fallback },
               "an absent remote value keeps the baked default")

        // MARK: Byte sizes

        expect(MPVByteSize.parse("48MiB") == 48 * mib, "MiB parses")
        expect(MPVByteSize.parse("1GiB") == 1_024 * mib, "GiB parses")
        expect(MPVByteSize.parse("512KiB") == 512 * 1_024, "KiB parses")
        expect(MPVByteSize.parse("67108864") == 64 * mib, "plain bytes parse")
        expect(MPVByteSize.parse("lots") == nil, "garbage does not parse")
        expect(MPVByteSize.parse("") == nil, "empty does not parse")

        // MARK: Arm gate

        let url = URL(string: next)!
        let eligible = BingePrefetchArmCandidate(
            enabled: true, libmpvLane: true, live: false, inArmWindow: true, autoplayAdvances: true,
            stillWatchingDue: false, advanceInFlight: false, transportSettled: true, url: url
        )
        expect(BingePrefetchArmGate.hold(eligible) == nil, "an eligible candidate arms")
        func held(_ change: (inout BingePrefetchArmCandidate) -> Void) -> BingePrefetchHold? {
            var candidate = eligible
            change(&candidate)
            return BingePrefetchArmGate.hold(candidate)
        }
        expect(held { $0.enabled = false } == .switchOff, "the remote switch holds")
        expect(held { $0.libmpvLane = false } == .engine, "another engine holds")
        expect(held { $0.live = true } == .live, "live holds")
        expect(held { $0.inArmWindow = false } == .window, "outside the arm window holds")
        expect(held { $0.autoplayAdvances = false } == .noAdvance, "an end that would not advance holds")
        expect(held { $0.stillWatchingDue = true } == .stillWatching, "a due still-watching prompt holds")
        expect(held { $0.advanceInFlight = true } == .advancing, "an advance in flight holds")
        expect(held { $0.transportSettled = false } == .unsettled, "an unsettled final URL holds")
        expect(held { $0.url = nil } == .noValue, "no prepared value holds")
        expect(held { $0.url = URL(string: "ftp://cdn.example.net/a.mkv") } == .scheme, "non HTTP holds")
        expect(held { $0.url = URL(string: "http://127.0.0.1:11470/abc/0") } == .loopback, "IPv4 loopback holds")
        expect(held { $0.url = URL(string: "http://localhost:8080/a.mkv") } == .loopback, "localhost holds")
        expect(held { $0.url = URL(string: "http://[::1]:8080/a.mkv") } == .loopback, "IPv6 loopback holds")
        expect(held { $0.url = URL(string: "http://media.localhost/a.mkv") } == .loopback, ".localhost holds")
        expect(held { $0.url = URL(string: "https://example.net:443/a.mkv?x=1") } == nil, "plain https arms")

        // The end-of-episode branch counts this advance first, then compares; the gate mirrors it.
        expect(BingePrefetchArmGate.stillWatchingDue(promptEnabled: true, consecutiveAutoAdvances: 3, after: 4),
               "the fourth advance prompts, so its prefetch holds")
        expect(!BingePrefetchArmGate.stillWatchingDue(promptEnabled: true, consecutiveAutoAdvances: 2, after: 4),
               "the third advance does not prompt")
        expect(!BingePrefetchArmGate.stillWatchingDue(promptEnabled: false, consecutiveAutoAdvances: 9, after: 4),
               "a disabled prompt never holds")
        expect(BingePrefetchArmGate.stillWatchingDue(promptEnabled: true, consecutiveAutoAdvances: 0, after: 0),
               "a zero threshold prompts at every advance")

        // MARK: Arming sequence and once per file

        do {
            let fake = FakeMPV()
            var machine = MPVPrefetchHandoff<Int>(capBytes: 64 * mib)
            expect(machine.canArm(owner: 1), "a fresh load can arm")
            let outcome = machine.arm(owner: 1, url: next, requestIdentityMatches: true, diskCacheArmed: false, sink: fake)
            expect(outcome == .armed(entryID: 7), "arming returns the appended entry id")
            expect(!machine.canArm(owner: 1) && !machine.canArm(owner: 2), "nothing arms while armed")
            expect(fake.commands == armSequence, "arming sets the options in order, then appends")
            expect(machine.armed == .init(owner: 1, url: next, entryID: 7), "the armed URL is frozen")
            expect(machine.keepsOpen(owner: 1), "the armed file is kept open")
            expect(!machine.keepsOpen(owner: 2), "another file is not")
            expect(machine.arm(owner: 1, url: other, requestIdentityMatches: true, diskCacheArmed: false, sink: fake) == .refused("armed"),
                   "an armed file does not arm twice")
            expect(fake.commands == armSequence, "a refused re-arm sends nothing")
            expect(machine.armed?.url == next, "a refused re-arm keeps the frozen URL")
        }
        do {
            let fake = FakeMPV()
            var machine = MPVPrefetchHandoff<Int>(capBytes: 64 * mib)
            expect(machine.arm(owner: 1, url: next, requestIdentityMatches: false, diskCacheArmed: false, sink: fake) == .refused("headers"),
                   "different request headers refuse")
            expect(fake.commands.isEmpty, "a header refusal sends nothing")
            expect(machine.arm(owner: 1, url: next, requestIdentityMatches: true, diskCacheArmed: false, sink: fake) == .armed(entryID: 7),
                   "a header refusal does not spend the file's arm")
        }
        do {
            // With cache-on-disk armed, mpv counts only packet metadata against demuxer-max-bytes, so the prefetch
            // cap would not bound the next episode's read-ahead: such a core never arms.
            let fake = FakeMPV()
            var machine = MPVPrefetchHandoff<Int>(capBytes: 64 * mib)
            expect(machine.arm(owner: 1, url: next, requestIdentityMatches: true, diskCacheArmed: true, sink: fake)
                   == .refused("disk-cache"), "a core with the disk cache armed refuses")
            expect(fake.commands.isEmpty, "a disk cache refusal sends nothing")
            expect(machine.armed == nil && !machine.canArm(owner: 1), "a disk cache refusal spends the file's arm")
        }
        do {
            let fake = FakeMPV()
            fake.refuseAppend = true
            var machine = MPVPrefetchHandoff<Int>(capBytes: 64 * mib)
            expect(machine.arm(owner: 1, url: next, requestIdentityMatches: true, diskCacheArmed: false, sink: fake) == .refused("append"),
                   "a refused append refuses")
            expect(fake.commands == armSequence + ["set keep-open=no", "set prefetch-playlist=no"],
                   "a refused append rolls the options back")
            expect(machine.armed == nil, "a refused append leaves nothing armed")
            fake.refuseAppend = false
            fake.commands = []
            expect(machine.arm(owner: 1, url: next, requestIdentityMatches: true, diskCacheArmed: false, sink: fake) == .refused("once"),
                   "a failed arm spends the file's one arm")
            expect(fake.commands.isEmpty, "a spent arm sends nothing")
            expect(machine.arm(owner: 2, url: next, requestIdentityMatches: true, diskCacheArmed: false, sink: fake) == .armed(entryID: 7),
                   "the next file arms again")
        }
        do {
            let fake = FakeMPV()
            fake.refuseOption = "keep-open"
            var machine = MPVPrefetchHandoff<Int>(capBytes: 64 * mib)
            expect(machine.arm(owner: 1, url: next, requestIdentityMatches: true, diskCacheArmed: false, sink: fake) == .refused("option"),
                   "a refused option refuses")
            expect(!fake.commands.contains { $0.hasPrefix("append") }, "a refused option never appends")
            expect(fake.commands.suffix(2) == ["set keep-open=no", "set prefetch-playlist=no"],
                   "a refused option rolls back")
        }

        // MARK: Handoff ordering

        do {
            let fake = FakeMPV()
            var machine = MPVPrefetchHandoff<Int>(capBytes: 64 * mib)
            _ = machine.arm(owner: 1, url: next, requestIdentityMatches: true, diskCacheArmed: false, sink: fake)
            expect(machine.observeCache(owner: 1, demuxerEOF: true) == .lower, "cache EOF lowers the cap")
            fake.commands = []
            // The controller issues `loadfile <armed url> replace` itself, then reports it here.
            let outcome = machine.completeReplace(url: next, sink: fake)
            expect(outcome == .matched(prefetchStarted: true), "the same-URL replace matches the started prefetch")
            expect(fake.commands == ["set keep-open=no", "set prefetch-playlist=no"],
                   "after the replace: keep-open off, then the playlist prefetch off, and no removal")
            expect(machine.armed == nil && !machine.capLowered, "the replace ends the arm and the clamp")
            expect(machine.clamp(requestedBytes: 256 * mib) == 256 * mib, "the new file gets its own cap")
        }
        do {
            let fake = FakeMPV()
            var machine = MPVPrefetchHandoff<Int>(capBytes: 64 * mib)
            _ = machine.arm(owner: 1, url: next, requestIdentityMatches: true, diskCacheArmed: false, sink: fake)
            fake.commands = []
            expect(machine.completeReplace(url: next, sink: fake) == .matched(prefetchStarted: false),
                   "a replace before the demuxer reached its end matches without a started prefetch")
        }
        do {
            let fake = FakeMPV()
            var machine = MPVPrefetchHandoff<Int>(capBytes: 64 * mib)
            _ = machine.arm(owner: 1, url: next, requestIdentityMatches: true, diskCacheArmed: false, sink: fake)
            fake.commands = []
            expect(machine.completeReplace(url: other, sink: fake) == .mismatched,
                   "a replace of another URL (a source hop, a reload, a pick) is a mismatch")
            expect(fake.commands == ["set keep-open=no", "set prefetch-playlist=no"],
                   "a mismatched replace also turns the prefetch options off")
            expect(machine.arm(owner: 2, url: next, requestIdentityMatches: true, diskCacheArmed: false, sink: fake) == .armed(entryID: 7),
                   "the reloaded file re-arms")
        }
        do {
            let fake = FakeMPV()
            var machine = MPVPrefetchHandoff<Int>(capBytes: 64 * mib)
            expect(machine.completeReplace(url: next, sink: fake) == .notArmed, "an unarmed replace is not armed")
            expect(fake.commands.isEmpty, "an unarmed replace sends nothing")
        }

        // MARK: Non-advance disarm

        do {
            let fake = FakeMPV()
            var machine = MPVPrefetchHandoff<Int>(capBytes: 64 * mib)
            _ = machine.arm(owner: 1, url: next, requestIdentityMatches: true, diskCacheArmed: false, sink: fake)
            fake.commands = []
            expect(!machine.disarm(owner: 2, sink: fake), "another file's disarm is ignored")
            expect(fake.commands.isEmpty, "an ignored disarm sends nothing")
            expect(machine.disarm(owner: 1, sink: fake), "the armed file disarms")
            expect(fake.commands == ["remove 7", "set keep-open=no", "set prefetch-playlist=no"],
                   "disarm removes the entry FIRST, so keep-open=no can never advance into it")
            expect(machine.armed == nil, "disarm clears the arm")
            expect(!machine.disarm(owner: nil, sink: fake), "a second disarm is a no-op")
            expect(machine.arm(owner: 1, url: next, requestIdentityMatches: true, diskCacheArmed: false, sink: fake) == .refused("once"),
                   "a disarmed file does not arm again")
        }
        do {
            // A started prefetch cannot be cancelled: it lives until the next loadfile or core destroy, and the
            // lowered cap is what bounds it, so a disarm after the start keeps the clamp.
            let fake = FakeMPV()
            var machine = MPVPrefetchHandoff<Int>(capBytes: 64 * mib)
            _ = machine.arm(owner: 1, url: next, requestIdentityMatches: true, diskCacheArmed: false, sink: fake)
            _ = machine.observeCache(owner: 1, demuxerEOF: true)
            _ = machine.disarm(owner: 1, sink: fake)
            expect(machine.capLowered, "a disarm after the prefetch started keeps the clamp")
            expect(machine.clamp(requestedBytes: 256 * mib) == 64 * mib, "the orphaned prefetch stays bounded")
            fake.commands = []
            expect(machine.completeReplace(url: next, sink: fake) == .matched(prefetchStarted: true),
                   "a later same-URL replace (Continue after still-watching) still reuses the orphan")
            expect(fake.commands.isEmpty, "the options were already off")
            expect(!machine.capLowered, "the next loadfile ends the orphan and its clamp")
        }

        do {
            // A seek out of cache after the prefetch started: the playing demuxer must read again, but the started
            // prefetch keeps reading too (it cannot be cancelled) and both read the one global cap. They share it:
            // each gets half the requested cap, never less than the prefetch cap.
            let fake = FakeMPV()
            var machine = MPVPrefetchHandoff<Int>(capBytes: 64 * mib)
            _ = machine.arm(owner: 1, url: next, requestIdentityMatches: true, diskCacheArmed: false, sink: fake)
            _ = machine.observeCache(owner: 1, demuxerEOF: true)
            expect(machine.observeSeek(target: 30, cachedStart: 1_325.5) == .share,
                   "a seek before the cached range after the prefetch started shares the cap")
            expect(!machine.capLowered, "the playing demuxer is no longer held at the prefetch cap")
            expect(machine.clamp(requestedBytes: 256 * mib) == 128 * mib,
                   "iPhone and iPad: two demuxers stay within the 256 MiB baseline")
            expect(machine.clamp(requestedBytes: 384 * mib) == 192 * mib,
                   "Apple TV: two demuxers stay within the 384 MiB baseline under the memory wall")
            expect(machine.clamp(requestedBytes: 96 * mib) == 64 * mib, "a share never drops below the prefetch cap")
            expect(machine.clamp(requestedBytes: 48 * mib) == 48 * mib, "a smaller shed cap passes through")
            expect(machine.demuxerMaxBytesValue(requested: "256MiB") == String(128 * mib),
                   "the shared cap is what the option write sends")
            _ = machine.disarm(owner: 1, sink: fake)
            expect(machine.clamp(requestedBytes: 256 * mib) == 128 * mib,
                   "a disarm while the cap is shared keeps the started prefetch bounded")
            expect(machine.observeSeek(target: 10, cachedStart: 900) == nil, "the share happens once")
            fake.commands = []
            expect(machine.completeReplace(url: next, sink: fake) == .matched(prefetchStarted: true),
                   "the orphan is still the same-URL replace's open")
            expect(machine.clamp(requestedBytes: 256 * mib) == 256 * mib, "the next loadfile ends the share")
        }
        do {
            // Before the prefetch started nothing else reads, so nothing is held and nothing is shared.
            let fake = FakeMPV()
            var machine = MPVPrefetchHandoff<Int>(capBytes: 64 * mib)
            _ = machine.arm(owner: 1, url: next, requestIdentityMatches: true, diskCacheArmed: false, sink: fake)
            expect(machine.observeSeek(target: 10, cachedStart: 900) == nil, "an unstarted arm holds no cap")
            expect(machine.clamp(requestedBytes: 256 * mib) == 256 * mib, "an unstarted arm clamps nothing")
        }

        // MARK: Cap state machine

        do {
            let fake = FakeMPV()
            var machine = MPVPrefetchHandoff<Int>(capBytes: 64 * mib)
            expect(machine.observeCache(owner: 1, demuxerEOF: true) == nil, "unarmed cache EOF changes nothing")
            _ = machine.arm(owner: 1, url: next, requestIdentityMatches: true, diskCacheArmed: false, sink: fake)
            expect(machine.observeCache(owner: 1, demuxerEOF: false) == nil, "no cache EOF changes nothing")
            expect(machine.observeCache(owner: 2, demuxerEOF: true) == nil, "another file's cache EOF is ignored")
            expect(machine.clamp(requestedBytes: 256 * mib) == 256 * mib, "no clamp before the cache EOF")
            expect(machine.observeCache(owner: 1, demuxerEOF: true) == .lower, "the armed file's cache EOF lowers")
            expect(machine.observeCache(owner: 1, demuxerEOF: true) == nil, "the cap lowers once")
            expect(machine.clamp(requestedBytes: 256 * mib) == 64 * mib, "shed restore never exceeds the cap")
            expect(machine.clamp(requestedBytes: 48 * mib) == 48 * mib, "a smaller shed cap passes through")
            expect(machine.observeCache(owner: 1, demuxerEOF: nil) == nil, "an unread cache flag changes nothing")
            expect(machine.observeSeek(target: 1_400, cachedStart: 1_325.5) == nil,
                   "a seek inside the cached range keeps the cap")
            expect(machine.observeSeek(target: .nan, cachedStart: 1_325.5) == nil, "a non-finite target changes nothing")
            expect(machine.observeSeek(target: 1_325.5, cachedStart: 1_325.5) == nil, "the cache start is still cached")
            expect(machine.observeSeek(target: 1_300, cachedStart: 1_325.5) == .share,
                   "a backward seek out of cache shares the cap")
            expect(machine.clamp(requestedBytes: 256 * mib) == 128 * mib, "shared: half the requested cap")
            expect(machine.observeSeek(target: 10, cachedStart: nil) == nil, "the share happens once")
            expect(machine.observeCache(owner: 1, demuxerEOF: true) == .lower, "a second cache EOF lowers again")
            expect(machine.clamp(requestedBytes: 256 * mib) == 64 * mib, "lowered again: the prefetch cap")
            expect(machine.prefetchedURL == next, "the started prefetch is the armed URL")
            machine.reset()
            expect(machine.armed == nil && !machine.capLowered && machine.prefetchedURL == nil,
                   "core destroy forgets everything")
            expect(machine.clamp(requestedBytes: 256 * mib) == 256 * mib, "core destroy ends every clamp")
            expect(machine.canArm(owner: 1), "core destroy forgets the spent arm, so a reloaded load arms again")
        }
        do {
            let fake = FakeMPV()
            var machine = MPVPrefetchHandoff<Int>(capBytes: 64 * mib)
            _ = machine.arm(owner: 1, url: next, requestIdentityMatches: true, diskCacheArmed: false, sink: fake)
            _ = machine.observeCache(owner: 1, demuxerEOF: true)
            expect(machine.observeSeek(target: 0, cachedStart: nil) == .share,
                   "no cached range at all: any seek leaves the cache")
        }

        // MARK: The demuxer-max-bytes write

        do {
            let fake = FakeMPV()
            var machine = MPVPrefetchHandoff<Int>(capBytes: 64 * mib)
            expect(machine.demuxerMaxBytesValue(requested: "512MiB") == "512MiB", "unarmed: the request as written")
            expect(machine.demuxerMaxBytesValue(requested: "auto") == "auto", "unarmed: even an unparsed request")
            _ = machine.arm(owner: 1, url: next, requestIdentityMatches: true, diskCacheArmed: false, sink: fake)
            _ = machine.observeCache(owner: 1, demuxerEOF: true)
            expect(machine.demuxerMaxBytesValue(requested: "512MiB") == String(64 * mib),
                   "lowered: the write is the prefetch cap")
            expect(machine.demuxerMaxBytesValue(requested: "48MiB") == "48MiB", "lowered: a smaller request as written")
            expect(machine.demuxerMaxBytesValue(requested: "auto") == String(64 * mib),
                   "lowered: an unparsed request falls to the prefetch cap")
        }

        // MARK: mpv advancing into the armed entry by itself

        do {
            let fake = FakeMPV()
            var machine = MPVPrefetchHandoff<Int>(capBytes: 64 * mib)
            _ = machine.arm(owner: 1, url: next, requestIdentityMatches: true, diskCacheArmed: false, sink: fake)
            expect(machine.unexpectedAdvance(startedEntryID: 3) == nil, "the app's own load is not unexpected")
            expect(machine.unexpectedAdvance(startedEntryID: 7) == 7,
                   "mpv starting the appended entry itself (after an error end) is removed")
            expect(machine.armed == nil, "an unexpected advance ends the arm")
        }

        // MARK: End of file dedupe

        do {
            var dedupe = MPVEOFDedupe<Int>()
            expect(dedupe.claim(1), "the first end of file for a load is handled")
            expect(!dedupe.claim(1), "a later real END_FILE for the same load is ignored")
            expect(dedupe.claim(2), "the next load's end of file is handled")
            expect(!dedupe.claim(2), "and deduped too")
        }
        do {
            var dedupe = MPVEOFDedupe<Int>()
            var asked = 0
            func end(_ flag: Int32?, kept: Int? = 1, owner: Int = 1, active: Int? = 1,
                     accepted: Bool = true) -> MPVEOFDedupe<Int>.KeptOpenEnd {
                dedupe.keptOpenEnd(flag: flag, keptOpenOwner: kept, owner: owner, activeOwner: active) {
                    asked += 1
                    return accepted
                }
            }
            expect(end(0) == .ignore, "eof-reached cleared (a seek back from the end) is no end of file")
            expect(end(nil) == .ignore, "an unread eof-reached value is no end of file")
            expect(end(2) == .ignore, "only mpv's true flag (1) is an end of file")
            expect(end(1, kept: nil) == .ignore, "without keep-open the real END_FILE stays the only signal")
            expect(end(1, kept: 2) == .ignore, "another file's keep-open does not count")
            expect(end(1, active: 2) == .ignore, "a stale load's eof-reached does not count")
            expect(end(1, active: nil) == .ignore, "a destroyed core's eof-reached does not count")
            expect(asked == 0, "an ignored eof-reached never asks whether the end can be accepted")
            expect(end(1, accepted: false) == .disarm,
                   "an end the seek settlement cannot accept drops the arm so mpv's own END_FILE takes over")
            expect(end(1) == .end, "eof-reached on the kept-open file is its end of file")
            expect(end(1) == .disarm, "a second eof-reached of the same load is not a second end")
            expect(!dedupe.claim(1), "the real END_FILE after a synthesized end of the same load is ignored")
            expect(end(1, kept: 3, owner: 3, active: 3) == .end, "the next kept-open load ends once too")
        }

        // MARK: Prefetch label

        let ceiling = BingePrefetchConfig.usedOpenCeilingMs
        expect(BingePrefetchLabel.label(.notArmed, openMs: 10) == .notArmed, "nothing armed: not-armed")
        expect(BingePrefetchLabel.label(.mismatched, openMs: 10) == .missed, "another URL: missed")
        expect(BingePrefetchLabel.label(.matched(prefetchStarted: false), openMs: 10) == .missed,
               "no prefetch started: missed")
        expect(BingePrefetchLabel.label(.matched(prefetchStarted: true), openMs: ceiling) == .used,
               "a started prefetch opened fast: used")
        expect(BingePrefetchLabel.label(.matched(prefetchStarted: true), openMs: ceiling + 1) == .missed,
               "a slow open was not the prefetch: missed")
        expect(BingePrefetchLabel.label(.matched(prefetchStarted: true), openMs: nil) == .missed,
               "an unknown open time is not claimed as used")

        // MARK: Frozen arm record at the advance

        do {
            let addon = URL(string: "https://addon.example.net/resolve/abc")!
            let final = URL(string: "https://cdn.example.net/final.mkv?sig=1")!
            let refreshed = URL(string: "https://cdn.example.net/refreshed.mkv?sig=2")!
            let resolvedAt = Date(timeIntervalSince1970: 1_000_000)
            let record = BingePrefetchArmRecord(episodeID: "tt1:1:2", sourceURL: addon, finalTransport: final,
                                                resolvedAt: resolvedAt)
            expect(record.armedURL == final, "the armed URL is the final transport when one was adopted")
            func advance(_ armed: BingePrefetchArmRecord?, reusable: URL?, episode: String = "tt1:1:2",
                         source: URL? = nil, after seconds: TimeInterval = 60, adopt: URL? = refreshed) -> URL? {
                BingePrefetchArmRecord.advanceTransport(
                    armed, reusableURL: reusable, episodeID: episode, sourceURL: source ?? addon,
                    now: resolvedAt.addingTimeInterval(seconds)) { adopt }
            }
            expect(advance(record, reusable: final) == final, "a refresh after arming does not move the frozen URL")
            expect(advance(record, reusable: nil) == refreshed,
                   "no open to reuse (disarmed before the prefetch started) adopts normally")
            expect(advance(record, reusable: refreshed) == refreshed, "another reusable URL adopts normally")
            expect(advance(nil, reusable: final) == refreshed, "nothing armed adopts normally")
            expect(advance(record, reusable: final, episode: "tt1:1:3") == refreshed, "another episode adopts normally")
            expect(advance(record, reusable: final, source: final) == refreshed, "another source adopts normally")
            expect(advance(record, reusable: final, after: PreparedTransportPolicy.maxAge - 1) == final,
                   "a frozen final URL inside the transport age limit is reused")
            expect(advance(record, reusable: final, after: PreparedTransportPolicy.maxAge) == refreshed,
                   "a frozen final URL past the age limit (a long pause or a still-watching prompt) is not reused")
            expect(advance(record, reusable: final, after: PreparedTransportPolicy.maxAge, adopt: nil) == nil,
                   "past the age limit with no fresh capture the add-on link opens")
            expect(advance(record, reusable: final, after: -1) == refreshed,
                   "a clock that moved backwards never proves a frozen URL fresh")
            let undated = BingePrefetchArmRecord(episodeID: "tt1:1:2", sourceURL: addon, finalTransport: final,
                                                 resolvedAt: nil)
            expect(advance(undated, reusable: final) == refreshed, "a frozen final URL of unknown age is not reused")
            let addonOnly = BingePrefetchArmRecord(episodeID: "tt1:1:2", sourceURL: addon, finalTransport: nil,
                                                   resolvedAt: nil)
            expect(addonOnly.armedURL == addon, "without a final transport the add-on link is armed")
            expect(advance(addonOnly, reusable: addon, adopt: final) == nil,
                   "an add-on arm never adopts a capture that arrived later")
            expect(advance(addonOnly, reusable: addon, after: 86_400, adopt: final) == nil,
                   "the add-on link carries no token age, so its arm is reused at any age")
        }

        // MARK: The end of an episode

        do {
            let advancing = BingeEpisodeEndState(nextEpisodeAvailable: true)
            func route(_ change: (inout BingeEpisodeEndState) -> Void) -> BingeEpisodeEndRoute {
                var state = advancing
                change(&state)
                return BingeEpisodeEndRoute.route(state)
            }
            expect(BingeEpisodeEndRoute.route(advancing) == .nextEpisode, "a plain series end advances")
            expect(route { $0.sleepAtEpisodeEnd = true } == .sleep, "the end-of-episode sleep timer stops")
            expect(route { $0.upNextSuppressed = true } == .credits, "Watch Credits stops")
            expect(route { $0.queueOwnsTitle = true } == .queue, "a queue-owned title follows its queue")
            expect(route { $0.downloadedEpisode = true } == .downloaded, "a downloaded episode finishes its own way")
            expect(route { $0.nextEpisodeAvailable = false } == .other, "no next episode does not advance")
            expect(route { $0.skipEditActive = true } == .other, "an open skip editor does not advance")
            expect(route { $0.playbackExited = true } == .other, "a player that is leaving does not advance")
            expect(route { $0.skipEditActive = true; $0.queueOwnsTitle = true } == .other,
                   "an open skip editor holds the queue too")
            expect(route { $0.skipEditActive = true; $0.downloadedEpisode = true } == .other,
                   "an open skip editor holds a download too")
            expect(route { $0.sleepAtEpisodeEnd = true; $0.upNextSuppressed = true } == .sleep,
                   "the sleep timer comes first, as in the end-of-file branch")
            expect(route { $0.upNextSuppressed = true; $0.queueOwnsTitle = true } == .credits,
                   "Watch Credits comes before the queue")
            expect(route { $0.queueOwnsTitle = true; $0.downloadedEpisode = true } == .queue,
                   "the queue comes before a download")
        }

        // MARK: Handoff line

        do {
            final class Sink: @unchecked Sendable {
                var lines: [String] = []
                var clock: UInt64 = 1_000
            }
            let sink = Sink()
            let recorder = BingeHandoffRecorder<Int>(nowMs: { sink.clock }, label: { "t\($0)" },
                                                     emit: { sink.lines.append($0) })
            recorder.armAtEOF()
            sink.clock = 1_100
            recorder.mark(.loadfile, owner: 5)
            recorder.bind(owner: 5, transport: .final)
            recorder.notePrefetch(.used, owner: 5)
            recorder.notePrefetch(.missed, owner: 6)
            sink.clock = 1_200
            recorder.mark(.frame, owner: 5)
            recorder.mark(.audio, owner: 5)
            expect(sink.lines.count == 1 && sink.lines[0].contains("prefetch=used transport=final"),
                   "the handoff line carries the prefetch label of its own load")
            recorder.armAtEOF()
            recorder.bind(owner: 8)
            recorder.mark(.frame, owner: 8)
            recorder.mark(.audio, owner: 8)
            expect(sink.lines.count == 2 && sink.lines[1].contains("prefetch=not-armed"),
                   "a new end of episode resets the label")
        }

        print("BingePrefetchHandoffTests: \(passed) passed, \(failed) failed")
        if failed > 0 { exit(1) }
    }
}
