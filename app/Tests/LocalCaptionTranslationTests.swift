import Foundation
#if TRANSLATION_PORTS
import SwiftUI
#endif

@main enum LocalCaptionTranslationTests {
    static func main() async throws {
        let cues = (0..<37).map { i in
            SubtitleTimedCue(startMs: Int64(i * 1000), endMs: Int64(i * 1000 + 950), text: "Line \(i)")
        }
        let translated = try await LocalCaptionTranslation.translate(cues, permits: { true }) { @Sendable chunk in
            precondition(chunk.count <= 16)
            return chunk.reversed().filter { $0.key != 1 }.map { ($0.key, "译文 \($0.key)") }
        }
        precondition(cues.count == 37 && cues[1].text == "Line 1")
        precondition(translated.count == 36 && translated[1] == .init(startMs: 2000, endMs: 2950, text: "译文 2"))
        precondition(translated.last?.startMs == 36000)
        print("PASS reordered and missing results stay on their original clocks across batches")
        for reply: [(Int, String)] in [[], [(0, "   ")], [(0, "bad\u{0}")], [(0, "one"), (0, "two")], [(16, "other")]] {
            do {
                _ = try await LocalCaptionTranslation.translate(cues, permits: { true }) { @Sendable _ in reply }
                fatalError("bad output was accepted")
            } catch {}
        }
        for bad in ["", "\u{fffd}", "oops\u{1}", String(repeating: "x", count: 4097)] {
            do {
                _ = try await LocalCaptionTranslation.translate([.init(startMs: 0, endMs: 1, text: bad)],
                    permits: { true }) { @Sendable _ in fatalError("invalid source sent") }
                fatalError("invalid source accepted")
            } catch {}
        }
        do {
            _ = try await LocalCaptionTranslation.translate(cues, permits: { false }) { @Sendable _ in fatalError("revoked") }
            fatalError("revocation ignored")
        } catch is CancellationError {}
        print("PASS stale scope and malformed input or output fail closed")
        let job = Task {
            try await LocalCaptionTranslation.translate(cues, permits: { true }) { @Sendable _ in
                try await Task.sleep(for: .seconds(10))
                return [(0, "stale")]
            }
        }
        job.cancel()
        do { _ = try await job.value; fatalError("cancelled job published") } catch is CancellationError {}
        print("PASS cancelled work cannot publish")
        #if TRANSLATION_PORTS
        let player = MPVMetalViewController()
        let profiles = ProfileStore.shared
        let target = PlaybackMutationTarget.native(BindingFixture(profileID: profiles.activeID!))
        let scope = CaptionReadingSession.Scope(viewer: target, session: "first", source: 1, episode: 1,
            video: "first", engine: ObjectIdentifier(player), load: player.activeLoadToken!)
        let session = CaptionReadingSession(scope: scope, player: player)!
        let draft = try LocalCaptionDraft(translated, label: "Synthetic")
        let selection = LocalCaptionSelection(draft, session: session, original: UUID(), key: "abc", offset: 3)
        selection.sample(2.45, settled: true)
        precondition(session.playback.companion == "译文 2")
        selection.sample(2.46, settled: false)
        precondition(session.playback.companion == nil)
        selection.sample(2.46, settled: true)
        precondition(session.playback.companion == "译文 2")
        selection.sample(1.35, settled: false)
        precondition(session.playback.companion == nil)
        selection.sample(1.35, settled: true)
        precondition(session.playback.companion == nil)
        selection.sample(0.35, settled: true)
        precondition(session.playback.companion == "译文 0")
        player.secondarySubtitleID = 4
        selection.sample(0.6, settled: true)
        precondition(session.playback.companion == nil && player.secondarySubtitleID == 4)
        player.secondarySubtitleID = -1
        @MainActor final class Holder {
            var selection: LocalCaptionSelection?
            var offset: Int64? = 0
            var off = false
        }
        let state = Holder()
        let request = LocalCaptionRequest.make(scope: scope, player: player, original: UUID(), key: "abc",
            data: Data(), selection: Binding(get: { state.selection }, set: { state.selection = $0 }),
            offset: { state.offset }, occupied: { false }, off: { state.off = true })!
        precondition(state.selection == nil && request.apply(draft))
        let accepted = state.selection
        player.secondarySubtitleID = 7
        precondition(!request.apply(draft) && state.selection === accepted)
        request.off()
        precondition(!state.off && player.secondarySubtitleID == 7)
        player.secondarySubtitleID = -1
        state.offset = nil
        precondition(!request.current() && !request.apply(draft))
        state.offset = 0
        profiles.needsPicker = true
        precondition(!request.current() && !request.apply(draft))
        profiles.needsPicker = false
        precondition(request.apply(nil) && state.selection == nil && !accepted!.session.matches(scope))
        request.off()
        precondition(state.off)
        print("PASS opt-in, restoration, occupied secondary slot and revoked authorization")
        player.activeLoadToken = PlayerLoadToken()
        selection.sample(3.4, settled: true)
        precondition(session.playback.companion == nil && !session.matches(scope))
        precondition(player.reads == 0 && player.chosen == 1)
        print("PASS original selection, second captions, offset, backwards seek and retirement")
        #endif
    }
}
