// swiftc -parse-as-library app/SourcesShared/{SkipLookupRequestOwner,TheIntroDBV4}.swift \
//   app/Sources/Player/{SkipSegments,TitleSkipChoices}.swift app/Tests/TitleSkipChoiceTests.swift -o "$OUT"
import Foundation

@main @MainActor enum TitleSkipChoiceTests {
    static func main() {
        let suite = "TitleSkipChoiceTests.\(UUID().uuidString)"
        let store = UserDefaults(suiteName: suite)!
        defer { store.removePersistentDomain(forName: suite) }
        let viewer = UUID(), other = UUID(), stamp = UUID().uuidString
        var checks = 0, failures = 0
        func check(_ ok: Bool, _ name: String) {
            if !ok { failures += 1 }
            checks += 1
            print(ok ? "PASS" : "FAIL", name)
        }
        typealias Run = SkipLookupRequestOwner<Int>
        typealias Slot = TitleSkipSlot<Int>
        func run(_ number: Int? = 1, source: Int = 1, load: Int = 1, duration: Double = 600,
                 id: String = "tt1234567") -> Run? {
            Run(metaId: id, season: number == nil ? nil : 2, episode: number, durationSeconds: duration,
                sourceGeneration: source, loadToken: load, videoId: number.map { "\(id):2:\($0)" } ?? id)
        }
        let a = Slot(run: run(), profile: viewer, owner: stamp)!
        let next = Slot(run: run(2), profile: viewer, owner: stamp)!
        let film = Slot(run: run(nil), profile: viewer, owner: stamp)!
        let different = Slot(run: run(id: "tt7654321"), profile: viewer, owner: stamp)!
        let elsewhere = Slot(run: run(), profile: other, owner: stamp)!
        let switched = Slot(run: run(), profile: viewer, owner: UUID().uuidString)!
        check(Slot(run: nil, profile: viewer, owner: stamp) == nil &&
              Slot(run: run(), profile: nil, owner: stamp) == nil &&
              Slot(run: run(), profile: viewer, owner: nil) == nil &&
              Slot(run: run(), profile: viewer, owner: "") == nil, "no slot without a verified owner and run")
        check(Slot(run: run(-1), profile: viewer, owner: stamp) == nil &&
              Slot(run: run(duration: 700000), profile: viewer, owner: stamp) == nil &&
              Slot(run: run(id: "https://example.invalid"), profile: viewer, owner: stamp) == nil,
              "bad coordinates, clocks and locators cannot form a title")
        check(a != next && a.key == next.key && a.key != film.key && a.key != different.key,
              "one series shares a setting while the exact interaction stays episode-bound")
        check(a != Slot(run: run(source: 2), profile: viewer, owner: stamp) &&
              a != Slot(run: run(load: 2), profile: viewer, owner: stamp) &&
              a != Slot(run: run(duration: 600.001), profile: viewer, owner: stamp), "a source, load or cut invalidates an action")
        let initial = TitleSkipRules()
        check(a.read(in: store) == initial && store.persistentDomain(forName: suite)?.isEmpty != false,
              "a read never records viewing history")
        var rules = initial
        rules.intro.mode = .automatic
        rules.recap.mode = .ask
        rules.credits.mode = .never
        rules.recap.showButton = false
        rules.requireAgreement = true
        for stale in [nil, next, elsewhere, switched, different] as [Slot?] {
            check(!a.save(rules, replacing: initial, current: stale, in: store), "stale or unowned edits cannot persist")
        }
        check(a.save(rules, replacing: initial, current: a, in: store) && next.read(in: store) == rules, "same series recalls the edit")
        check(elsewhere.read(in: store) == initial && switched.read(in: store) == initial &&
              film.read(in: store) == initial && different.read(in: store) == initial, "isolate accounts, profiles and films")
        check(!a.save(initial, replacing: initial, current: a, in: store), "stale menu cannot undo a newer edit")
        let bytes = store.data(forKey: a.key)!
        let payload = String(decoding: bytes, as: UTF8.self)
        for unsafe in ["tt1234567", "tt1234567:2:1", stamp, "https://"] {
            check(!a.key.contains(unsafe) && !payload.contains(unsafe), "no raw title, episode, account or source in preferences")
        }
        check(film.save(rules, replacing: initial, current: film, in: store) &&
              elsewhere.save(rules, replacing: initial, current: elsewhere, in: store) &&
              switched.save(rules, replacing: initial, current: switched, in: store), "separate choices persist")
        check(a.save(initial, replacing: rules, current: a, in: store) && store.object(forKey: a.key) == nil &&
              film.read(in: store) == rules, "reset removes only this title")
        store.set(Data("broken".utf8), forKey: a.key)
        check(a.read(in: store) == nil, "a corrupt preference cannot authorize a skip")
        store.set(false, forKey: AutoSkipKinds.introKey(viewer))
        TitleSkipRules.forget(profile: viewer, owner: stamp, in: store)
        check(a.read(in: store) == initial && film.read(in: store) == initial && elsewhere.read(in: store) == rules &&
              store.object(forKey: AutoSkipKinds.introKey(viewer)) as? Bool == false, "forget respects the profile and preserves global switches")
        check(switched.read(in: store) == rules, "forget cannot erase another account with the same primary profile ID")
        var kinds = AutoSkipKinds(intro: false, recap: false)
        let intro = SkipSegment(kind: .intro, start: 15, end: 70)
        for kind in [SkipSegment.Kind.intro, .recap, .credits] {
            let span = SkipSegment(kind: kind, start: 15, end: 70)
            kinds.title = .init()
            check(kinds.delay(for: span, configured: 17) == (kind == .credits ? 17 : 0), "inherit the existing delay and switches")
            kinds.title[kind].mode = .automatic
            check(kinds.delay(for: span, configured: 17) == 17 && kinds.delay(for: span, configured: 0) == 5,
                  "Auto uses the delay or a cancellable five second fallback")
            kinds.title[kind].mode = .ask
            check(kinds.delay(for: span, configured: 17) == 0 && kinds.title.showsButton(for: span), "Ask keeps just a button")
            kinds.title[kind].mode = .never
            check(kinds.delay(for: span, configured: 17) == 0 && !kinds.title.showsButton(for: span), "Never suppresses both actions")
        }
        kinds.title = rules
        check(kinds.title.showsButton(for: intro) && !kinds.title.showsButton(for: .init(kind: .recap, start: 0, end: 10)) &&
              kinds.delay(for: .init(kind: .preview, start: 500, end: 520), configured: 15) == 15,
              "button visibility is independent and previews retain their old policy")
        let chapter = SegmentCandidate(kind: .intro, start: 15, end: 70, source: .chapter, confidence: 0.8)
        func remote(_ start: Double = 15, _ end: Double = 70, exact: Bool = true, score: Double = 0.9,
                    kind: SkipSegment.Kind = .intro) -> SegmentCandidate {
            .init(kind: kind, start: start, end: end, source: .crowdAPI, confidence: score,
                  releaseMatched: exact, identityConfirmed: exact)
        }
        func timeline(_ items: [SegmentCandidate]) -> SkipTimeline {
            SegmentResolver.timeline(items, duration: 600)
        }
        func allowed(_ items: [SegmentCandidate], strict: Bool = true, pending: Bool = false) -> Bool {
            let result = timeline(items)
            return result.allowsCountdown(for: result.segments.first, requireAgreement: strict, pending: pending)
        }
        check(allowed([chapter], strict: false) && !allowed([chapter]) && !allowed([remote(), remote()]),
              "one source and duplicate or mirrored reports are never agreement")
        check(allowed([chapter, remote(17, 72)]) && allowed([remote(13, 68), chapter]),
              "two independent timings can agree at both tolerance boundaries")
        for cue in [remote(17.001), remote(15, 72.001), remote(90, 110), remote(kind: .recap)] {
            check(!allowed([chapter, cue], strict: false) && !allowed([cue, chapter]), "conflict always requires explicit action")
        }
        check(!allowed([chapter, remote(15, 78, exact: false)], strict: false) &&
              allowed([chapter, remote(15, 78, exact: false, score: 0)], strict: false),
              "a bounded contrary timing can veto a skip but a zero-score report has no vote")
        check(!allowed([chapter, remote(13, 68), remote(17, 72)], strict: false),
              "transitive near matches cannot hide disagreement")
        check(!allowed([chapter, remote(exact: false)]) && !allowed([chapter, remote(score: 0)]) &&
              !allowed([chapter, remote(score: .nan)]) && !allowed([chapter, remote(score: 1.01)]),
              "estimates, invalid scores and zero confidence cannot corroborate a chapter")
        check(!allowed([chapter, remote()], pending: true) &&
              !allowed([remote(exact: false)], strict: false), "pending and manual-only evidence never override safety")
        check(!allowed([remote(-1, 70)], strict: false) && !allowed([remote(510, 620, kind: .credits)], strict: false),
              "clamping an invalid cue cannot turn it into an automatic target")
        check(!allowed([remote(15, 40, score: 1.5), remote(), chapter]),
              "a malformed winner cannot borrow matching evidence from a different end")
        let late = SegmentCandidate(kind: .credits, start: 520, end: 600, source: .chapter, confidence: 0.8)
        let protected = timeline([late, remote(520, 600, kind: .credits), .story(start: 565, end: 579, source: .chapter)])
        check(protected.segments.first?.end == 565 && protected.holdsAdvance(at: 553) && !protected.holdsAdvance(at: 580),
              "matching evidence never jumps across the protected scene")
        let fractional = timeline([late, remote(520, 600, kind: .credits),
                                   .story(start: 565.0006, end: 579, source: .chapter)])
        check((fractional.segments.first?.end ?? 600) <= 565.0006,
              "rounding a seek target must not pass the start of a protected scene")
        let menu = TitleSkipMenu.items(series: true, kinds: kinds, delay: 0, timeline: timeline([chapter, remote()]),
                                       pending: false, manual: intro)
        check(Set(menu.map(\.id)).count == menu.count && menu.contains { $0.label == intro.skipNowLabel } &&
              menu.contains { $0.label.contains("0:15") && $0.label.contains("1:10") } &&
              menu.contains { $0.label.contains("agree") }, "a human-readable preview has stable actions, times and agreement")
        check(TitleSkipMenu.items(series: false, kinds: kinds, delay: 0, timeline: timeline([chapter, remote(15, 90)]),
                                  pending: false, manual: nil).contains { $0.label.contains("disagree") },
              "the preview states why Auto cannot run")
        if failures > 0 { exit(1) }
        print("PASS", checks, "title skip checks")
    }
}
