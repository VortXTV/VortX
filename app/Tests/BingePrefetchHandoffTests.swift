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

        expect(BingePrefetchConfig.remoteConfigKey == "bingePrefetchHandoff", "one remote key on every platform")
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
            let outcome = machine.arm(owner: 1, url: next, requestIdentityMatches: true, sink: fake)
            expect(outcome == .armed(entryID: 7), "arming returns the appended entry id")
            expect(!machine.canArm(owner: 1) && !machine.canArm(owner: 2), "nothing arms while armed")
            expect(fake.commands == armSequence, "arming sets the options in order, then appends")
            expect(machine.armed == .init(owner: 1, url: next, entryID: 7), "the armed URL is frozen")
            expect(machine.keepsOpen(owner: 1), "the armed file is kept open")
            expect(!machine.keepsOpen(owner: 2), "another file is not")
            expect(machine.arm(owner: 1, url: other, requestIdentityMatches: true, sink: fake) == .refused("armed"),
                   "an armed file does not arm twice")
            expect(fake.commands == armSequence, "a refused re-arm sends nothing")
            expect(machine.armed?.url == next, "a refused re-arm keeps the frozen URL")
        }
        do {
            let fake = FakeMPV()
            var machine = MPVPrefetchHandoff<Int>(capBytes: 64 * mib)
            expect(machine.arm(owner: 1, url: next, requestIdentityMatches: false, sink: fake) == .refused("headers"),
                   "different request headers refuse")
            expect(fake.commands.isEmpty, "a header refusal sends nothing")
            expect(machine.arm(owner: 1, url: next, requestIdentityMatches: true, sink: fake) == .armed(entryID: 7),
                   "a header refusal does not spend the file's arm")
        }
        do {
            let fake = FakeMPV()
            fake.refuseAppend = true
            var machine = MPVPrefetchHandoff<Int>(capBytes: 64 * mib)
            expect(machine.arm(owner: 1, url: next, requestIdentityMatches: true, sink: fake) == .refused("append"),
                   "a refused append refuses")
            expect(fake.commands == armSequence + ["set keep-open=no", "set prefetch-playlist=no"],
                   "a refused append rolls the options back")
            expect(machine.armed == nil, "a refused append leaves nothing armed")
            fake.refuseAppend = false
            fake.commands = []
            expect(machine.arm(owner: 1, url: next, requestIdentityMatches: true, sink: fake) == .refused("once"),
                   "a failed arm spends the file's one arm")
            expect(fake.commands.isEmpty, "a spent arm sends nothing")
            expect(machine.arm(owner: 2, url: next, requestIdentityMatches: true, sink: fake) == .armed(entryID: 7),
                   "the next file arms again")
        }
        do {
            let fake = FakeMPV()
            fake.refuseOption = "keep-open"
            var machine = MPVPrefetchHandoff<Int>(capBytes: 64 * mib)
            expect(machine.arm(owner: 1, url: next, requestIdentityMatches: true, sink: fake) == .refused("option"),
                   "a refused option refuses")
            expect(!fake.commands.contains { $0.hasPrefix("append") }, "a refused option never appends")
            expect(fake.commands.suffix(2) == ["set keep-open=no", "set prefetch-playlist=no"],
                   "a refused option rolls back")
        }

        // MARK: Handoff ordering

        do {
            let fake = FakeMPV()
            var machine = MPVPrefetchHandoff<Int>(capBytes: 64 * mib)
            _ = machine.arm(owner: 1, url: next, requestIdentityMatches: true, sink: fake)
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
            _ = machine.arm(owner: 1, url: next, requestIdentityMatches: true, sink: fake)
            fake.commands = []
            expect(machine.completeReplace(url: next, sink: fake) == .matched(prefetchStarted: false),
                   "a replace before the demuxer reached its end matches without a started prefetch")
        }
        do {
            let fake = FakeMPV()
            var machine = MPVPrefetchHandoff<Int>(capBytes: 64 * mib)
            _ = machine.arm(owner: 1, url: next, requestIdentityMatches: true, sink: fake)
            fake.commands = []
            expect(machine.completeReplace(url: other, sink: fake) == .mismatched,
                   "a replace of another URL (a source hop, a reload, a pick) is a mismatch")
            expect(fake.commands == ["set keep-open=no", "set prefetch-playlist=no"],
                   "a mismatched replace also turns the prefetch options off")
            expect(machine.arm(owner: 2, url: next, requestIdentityMatches: true, sink: fake) == .armed(entryID: 7),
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
            _ = machine.arm(owner: 1, url: next, requestIdentityMatches: true, sink: fake)
            fake.commands = []
            expect(!machine.disarm(owner: 2, sink: fake), "another file's disarm is ignored")
            expect(fake.commands.isEmpty, "an ignored disarm sends nothing")
            expect(machine.disarm(owner: 1, sink: fake), "the armed file disarms")
            expect(fake.commands == ["remove 7", "set keep-open=no", "set prefetch-playlist=no"],
                   "disarm removes the entry FIRST, so keep-open=no can never advance into it")
            expect(machine.armed == nil, "disarm clears the arm")
            expect(!machine.disarm(owner: nil, sink: fake), "a second disarm is a no-op")
            expect(machine.arm(owner: 1, url: next, requestIdentityMatches: true, sink: fake) == .refused("once"),
                   "a disarmed file does not arm again")
        }
        do {
            // A started prefetch cannot be cancelled: it lives until the next loadfile or core destroy, and the
            // lowered cap is what bounds it, so a disarm after the start keeps the clamp.
            let fake = FakeMPV()
            var machine = MPVPrefetchHandoff<Int>(capBytes: 64 * mib)
            _ = machine.arm(owner: 1, url: next, requestIdentityMatches: true, sink: fake)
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

        // MARK: Cap state machine

        do {
            let fake = FakeMPV()
            var machine = MPVPrefetchHandoff<Int>(capBytes: 64 * mib)
            expect(machine.observeCache(owner: 1, demuxerEOF: true) == nil, "unarmed cache EOF changes nothing")
            _ = machine.arm(owner: 1, url: next, requestIdentityMatches: true, sink: fake)
            expect(machine.observeCache(owner: 1, demuxerEOF: false) == nil, "no cache EOF changes nothing")
            expect(machine.observeCache(owner: 2, demuxerEOF: true) == nil, "another file's cache EOF is ignored")
            expect(machine.clamp(requestedBytes: 256 * mib) == 256 * mib, "no clamp before the cache EOF")
            expect(machine.observeCache(owner: 1, demuxerEOF: true) == .lower, "the armed file's cache EOF lowers")
            expect(machine.observeCache(owner: 1, demuxerEOF: true) == nil, "the cap lowers once")
            expect(machine.clamp(requestedBytes: 256 * mib) == 64 * mib, "shed restore never exceeds the cap")
            expect(machine.clamp(requestedBytes: 48 * mib) == 48 * mib, "a smaller shed cap passes through")
            expect(machine.observeSeekOutOfCache() == .restore, "a backward seek out of cache restores")
            expect(machine.clamp(requestedBytes: 256 * mib) == 256 * mib, "restored: no clamp")
            expect(machine.observeSeekOutOfCache() == nil, "restore happens once")
            expect(machine.observeCache(owner: 1, demuxerEOF: true) == .lower, "a second cache EOF lowers again")
            expect(machine.prefetchedURL == next, "the started prefetch is the armed URL")
            machine.reset()
            expect(machine.armed == nil && !machine.capLowered && machine.prefetchedURL == nil,
                   "core destroy forgets everything")
        }

        // MARK: mpv advancing into the armed entry by itself

        do {
            let fake = FakeMPV()
            var machine = MPVPrefetchHandoff<Int>(capBytes: 64 * mib)
            _ = machine.arm(owner: 1, url: next, requestIdentityMatches: true, sink: fake)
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
            expect(MPVEOFDedupe<Int>.synthesizes(eofReached: true, keptOpenOwner: 1, owner: 1),
                   "eof-reached on the kept-open file synthesizes an end of file")
            expect(!MPVEOFDedupe<Int>.synthesizes(eofReached: false, keptOpenOwner: 1, owner: 1),
                   "eof-reached false never does")
            expect(!MPVEOFDedupe<Int>.synthesizes(eofReached: true, keptOpenOwner: nil, owner: 1),
                   "without keep-open the real END_FILE stays the only signal")
            expect(!MPVEOFDedupe<Int>.synthesizes(eofReached: true, keptOpenOwner: 2, owner: 1),
                   "another file's keep-open does not count")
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

        let addon = URL(string: "https://addon.example.net/resolve/abc")!
        let final = URL(string: "https://cdn.example.net/final.mkv?sig=1")!
        let record = BingePrefetchArmRecord(episodeID: "tt1:1:2", sourceURL: addon, finalTransport: final)
        expect(record.armedURL == final, "the armed URL is the final transport when one was adopted")
        expect(record.finalTransport(forEpisode: "tt1:1:2", sourceURL: addon) {
            URL(string: "https://cdn.example.net/refreshed.mkv")
        } == final, "a refresh after arming does not move the frozen URL")
        expect(record.finalTransport(forEpisode: "tt1:1:3", sourceURL: addon) { nil } == nil,
               "another episode adopts normally")
        expect(record.finalTransport(forEpisode: "tt1:1:2", sourceURL: final) { nil } == nil,
               "another source adopts normally")
        let addonOnly = BingePrefetchArmRecord(episodeID: "tt1:1:2", sourceURL: addon, finalTransport: nil)
        expect(addonOnly.armedURL == addon, "without a final transport the add-on link is armed")
        expect(addonOnly.finalTransport(forEpisode: "tt1:1:2", sourceURL: addon) { final } == nil,
               "an add-on arm never adopts a capture that arrived later")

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
