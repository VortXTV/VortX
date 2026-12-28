import Foundation

@main struct CaptionVoiceTests {
    @MainActor static func main() async throws {
        var checks = 0
        func check(_ condition: Bool, _ label: String) {
            guard condition else { print("FAIL \(label)"); exit(1) }
            checks += 1
        }
        let local = CaptionVoiceChoice(id: "com.apple.voice.compact.en-GB.Sample", name: "Sample", language: "en-GB")
        check(local.compatible(with: "eng"), "base language")
        check(local.compatible(with: ""), "allow explicit choice when metadata is absent")
        check(!local.compatible(with: "fr"), "language mismatch")
        check(!CaptionVoiceChoice(id: "extension.sample", name: "External", language: "en").compatible(with: "en"),
              "third party voice")
        check(!CaptionVoiceChoice(id: local.id, name: "Sample", language: "und").compatible(with: ""), "invalid voice")
        check(!CaptionVoiceChoice(id: local.id, name: "Sample", language: "zh-CN").compatible(with: "zh-Hant"), "script mismatch")
        var utterances: [String] = []
        var stops = 0, accepted = true
        let values = ["First line.", "Second line.", "♪", "[singing]", String(repeating: "x", count: 513), "Last line."]
        let cues = values.enumerated().map { index, text in
            let start = Int64(index + 1) * 1000
            return SubtitleTimedCue(startMs: start, endMs: start + 1000, text: text)
        }
        func reader(_ lines: [SubtitleTimedCue]) -> CaptionVoicePlayback? {
            CaptionVoicePlayback(cues: lines, speak: { line, rate, volume in
                check(rate == 1.5 && volume == 0.45, "playback speed and volume")
                utterances.append(line)
                return accepted
            }, stop: { stops += 1 })
        }
        check(reader([]) == nil, "empty")
        check(reader(cues.reversed()) == nil, "out of order")
        check(reader([.init(startMs: 500, endMs: 500, text: "Invalid.")]) == nil, "bad times")
        let playback = reader(cues)!
        @discardableResult
        func tick(_ clock: Int64, _ volume: Double = 0.45, visible: Bool = true) -> Bool {
            playback.sample(positionMs: clock, offsetMs: 300, rate: 1.5, volume: volume, visible: { _ in visible })
        }
        tick(1299)
        check(utterances.isEmpty, "before hand correction")
        tick(1300); tick(1600)
        check(utterances == ["First line."], "inclusive start, one utterance")
        tick(1700, 0)
        check(stops == 1, "explicit mute")
        tick(1800)
        check(utterances.count == 1, "no repeated speech after unmute")
        tick(2300)
        check(utterances == ["First line."], "shared endpoint still belongs to the earlier visible cue")
        tick(2301)
        check(utterances.last == "Second line.", "adjacent cue after the shared endpoint")
        playback.interrupt()
        tick(2450)
        check(stops == 2 && utterances.count == 2, "pause or seek does not queue")
        tick(3300); tick(4300); tick(5300); tick(6300, visible: false)
        check(utterances.count == 2, "skip songs, excessive and masked text")
        tick(1400)
        check(utterances.count == 3, "backward seek can revisit dialogue")
        tick(1500, visible: false)
        check(stops == 3, "respect a new mask")
        accepted = false
        check(!tick(2350), "withdrawn voice")
        accepted = true
        check(!tick(6500) && utterances.count == 4, "retired voice cannot restart")
        let deadline = reader([.init(startMs: 10, endMs: 40, text: "Short.")])!
        let before = stops
        check(deadline.sample(positionMs: 10, offsetMs: 0, rate: 1.5, volume: 0.45, visible: { _ in true }), "short cue")
        try await Task.sleep(for: .milliseconds(120))
        check(stops == before + 1, "deadline during a stalled clock")
        deadline.retire()
        check(stops == before + 1, "no cancel after release")
        let overlap = reader([
            .init(startMs: 1000, endMs: 4000, text: "First"),
            .init(startMs: 2000, endMs: 3000, text: "Second"),
            .init(startMs: 2600, endMs: 2700, text: "Nested"),
            .init(startMs: 3500, endMs: 6000, text: "Third")
        ])!
        utterances.removeAll()
        func sample(_ ms: Int64) {
            _ = overlap.sample(positionMs: ms, offsetMs: 0, rate: 1.5, volume: 0.45, visible: { _ in true })
        }
        _ = overlap.sample(positionMs: 1400, offsetMs: 400, rate: 1.5, volume: 0.45, visible: { _ in true })
        check(utterances.isEmpty, "a shifted clock just below the renderer's start cannot speak early")
        sample(2300)
        check(utterances == ["First"], "the first visible cue owns overlapping dialogue")
        sample(2650); sample(3150); sample(3900); sample(4000)
        check(utterances == ["First"], "nested lines and the inclusive end cannot replace the visible line")
        sample(4001)
        check(utterances == ["First", "Third"], "a longer second line can speak when revealed")
        sample(3150)
        check(utterances == ["First", "Third", "First"], "seeking after a nested line restores the longer first line")
        overlap.retire()
        print("PASS \(checks) caption voice checks")
    }
}
