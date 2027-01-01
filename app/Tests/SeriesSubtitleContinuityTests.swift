import Foundation

// Executable contract for per-series subtitle memory and the load-time subtitle decision.
// SeriesStickyFixtureSupport supplies the RAM-only ProfileStore/UserDefaults/DiagnosticsLog collaborators,
// so neither the installed app's profiles nor its preferences are touched. Run by
// scripts/test-series-subtitle-continuity.sh.

struct TrackPreferences {
    enum ForcedPolicy {
        case off
        case forced
        case always
    }

    var audioLanguages: [String]
    let subtitleLanguages: [String]
    let forcedPolicy: ForcedPolicy
    let rejectTerms: [String]
    var hearing: TrackHearingPreference = .auto
    var originalAudio = false
    var viewerAudioLanguages: [String]? = nil

    static let subtitlesOnlyPreferred = false
    static let current = TrackPreferences(
        audioLanguages: ["en"], subtitleLanguages: ["en"], forcedPolicy: .forced, rejectTerms: ["commentary", "sdh"])
}

@MainActor private var checks = 0
@MainActor private var failures = 0

@MainActor private func check(_ name: String, _ condition: @autoclosure () -> Bool) {
    checks += 1
    if condition() {
        print("PASS  \(name)")
    } else {
        failures += 1
        print("FAIL  \(name)")
    }
}

private func sub(_ id: Int, _ lang: String, _ title: String = "", forced: Bool = false,
                 selected: Bool = false) -> MPVTrack {
    MPVTrack(id: id, type: "sub", title: title, lang: lang, selected: selected, forced: forced)
}

private func audio(_ id: Int, _ lang: String, selected: Bool = false) -> MPVTrack {
    MPVTrack(id: id, type: "audio", title: "", lang: lang, selected: selected)
}

private func prefs(_ policy: TrackPreferences.ForcedPolicy, subtitles: [String] = ["en"],
                   audio: [String] = ["en"]) -> TrackPreferences {
    TrackPreferences(audioLanguages: audio, subtitleLanguages: subtitles, forcedPolicy: policy,
                     rejectTerms: ["commentary", "sdh"])
}

@main enum SeriesSubtitleContinuityTests {
    @MainActor static func main() throws {
        let profileA = UUID(), profileB = UUID(), series = "fixture-series"
        defer {
            for profile in [profileA, profileB] {
                UserDefaults.standard.removeObject(forKey: SeriesSubtitleMemory.storageKey(profile.uuidString))
                UserDefaults.standard.removeObject(forKey: "stremiox.seriesSourceSticky.\(profile.uuidString)")
            }
        }
        ProfileStore.shared.activeID = profileA

        let englishAudio = [audio(10, "en", selected: true)]
        let signsOnly = [sub(201, "eng", "Signs", forced: true)]
        let dialoguePolicy = prefs(.always, subtitles: ["en", "fr"])
        let installedLanguages = SeriesSubtitleContinuity.installedDialogueLanguages(
            .policy, audio: englishAudio, subtitles: signsOnly, preferences: dialoguePolicy)
        let existing = installedLanguages.flatMap { languages in
            AutomaticCaptionChoice(languages: languages,
                labels: [("eng", "English_FORCED"), ("en", "Commentary"), ("fr", "Dialogue")],
                rejected: dialoguePolicy.rejectTerms, canonical: TrackSelector.canonical)
        }
        check("forced signs admit existing dialogue without making the language eligible for a pool lookup",
              existing?.eligibleFallback(2) == 2 && existing?.eligibleFallback(0) == nil &&
              !TrackSelector.wantsExternalSubtitle(audio: englishAudio, subtitles: signsOnly, preferences: dialoguePolicy))
        let tagged = AutomaticCaptionChoice(languages: ["en", "fr"],
            labels: [("en", "Signs.srt"), ("en", "English_FORCED"), ("fr", "Dialogue")],
            rejected: [], explicitlyForced: { $0 == 0 }, canonical: TrackSelector.canonical)
        check("a declared forced role and a filename token independently exclude an automatic file",
              tagged?.eligibleFallback(0) == nil && tagged?.eligibleFallback(1) == nil && tagged?.eligibleFallback(2) == 2)
        check("a forced title is a whole token",
              SeriesSubtitleContinuity.installedDialogueLanguages(.policy, audio: englishAudio,
                  subtitles: [sub(202, "en", "English_FORCED")], preferences: dialoguePolicy) != nil &&
              SeriesSubtitleContinuity.installedDialogueLanguages(.policy, audio: englishAudio,
                  subtitles: [sub(203, "en", "Unforced")], preferences: dialoguePolicy) == nil)
        for tracks in [[], [sub(204, "de", forced: true)], signsOnly + [sub(205, "fr")]] {
            check("only matching signs without an embedded dialogue alternative permit the exception",
                  SeriesSubtitleContinuity.installedDialogueLanguages(.policy, audio: englishAudio, subtitles: tracks,
                      preferences: dialoguePolicy) == nil)
        }
        for fallback in [SubtitleLoadDecision.ExternalFallback.none, .language("en")] {
            check("never replace a series or provider decision",
                  SeriesSubtitleContinuity.installedDialogueLanguages(fallback, audio: englishAudio, subtitles: signsOnly,
                      preferences: dialoguePolicy) == nil)
        }
        for policy in [TrackPreferences.ForcedPolicy.off, .forced] {
            check("Off and forced-only stay in force with preferred audio",
                  SeriesSubtitleContinuity.installedDialogueLanguages(.policy, audio: englishAudio, subtitles: signsOnly,
                      preferences: prefs(policy)) == nil)
            let foreign = prefs(policy, subtitles: ["tr"], audio: ["tr"])
            let signs = [sub(206, "tur", "Signs", forced: true)]
            check("fallback audio leaves Turkish dialogue eligible only for the installed list",
                  SeriesSubtitleContinuity.installedDialogueLanguages(.policy, audio: englishAudio,
                      subtitles: signs, preferences: foreign) == ["tr"] &&
                  !TrackSelector.wantsExternalSubtitle(audio: englishAudio, subtitles: signs, preferences: foreign))
            check("a remembered Off stays off even with foreign audio",
                  SeriesSubtitleContinuity.installedDialogueLanguages(.none, audio: englishAudio,
                      subtitles: signs, preferences: foreign) == nil)
            check("retained episode audio takes precedence over the profile for dialogue eligibility",
                  SeriesSubtitleContinuity.installedDialogueLanguages(.policy, audio: englishAudio,
                      subtitles: signs, preferences: foreign, episodeAudioLanguage: "en") == nil &&
                  SeriesSubtitleContinuity.installedDialogueLanguages(.policy, audio: englishAudio,
                      subtitles: signsOnly, preferences: prefs(policy), episodeAudioLanguage: "tr") == ["en"])
            var listed = prefs(policy, audio: ["tr", "en"])
            listed.viewerAudioLanguages = ["en"]
            check("preferences that name the viewer's own languages decide about dialogue themselves",
                  SeriesSubtitleContinuity.installedDialogueLanguages(.policy, audio: englishAudio,
                      subtitles: signsOnly, preferences: listed, episodeAudioLanguage: "tr") == (policy == .always ? ["en"] : nil))
        }

        let offers = [sub(1, "zh-Hans", "First"), sub(2, "zh-Hant", "Part.Forced"),
                      sub(3, "zh-Hant", "Complete"), sub(4, "en", "English")]
        let original = TrackSelector.preferredSubtitle(in: offers, languages: ["zh-Hant", "en"], language: \.lang)
        let trial = AutomaticCaptionChoice(preferred: "zh-Hant", labels: offers.map { ($0.lang, $0.title) },
                                           rejected: [], canonical: TrackSelector.canonical)
        let trialIndex = trial?.selectedIndex { query in
            check("query omits release labels and unrelated tracks", !query.contains("Complete") &&
                  !query.contains("First") && !query.contains("English") && !query.contains("zh-hans"))
            return #"{"kind":"subtitles","selected":{"track_index":1}}"#
        }
        let automatic = (trialIndex ?? trial?.eligibleFallback(0)).map { offers[$0] }
        check("full external dialogue follows an explicit script before provider order", automatic?.id == 3)
        check("manual regional order still includes forced rows when the trial is disabled", original?.id == 2)
        let safe = TrackSelector.dialogue(in: offers, languages: ["zh-Hant", "en"], reject: [], hearing: .auto,
                                          metadata: { ($0.lang, $0.title, $0.forced) })
        check("the local dialogue fallback skips the wrong script and forced release", safe?.id == 3)
        let mixedRegions = AutomaticCaptionChoice(preferred: "en",
            labels: [("en-US", "English Forced"), ("eng_GB", "Dialogue"), ("en-CA", "Alternate")],
            rejected: [], canonical: TrackSelector.canonical)
        check("a forced row cannot pin an unrelated region ahead of full dialogue",
              mixedRegions?.eligibleFallback(1) == 1 && mixedRegions?.eligibleFallback(2) == nil)
        let releases = AutomaticCaptionChoice(preferred: "en",
            labels: [("en", "First release"), ("en", "Second release")],
            rejected: [], canonical: TrackSelector.canonical)
        check("a conflicting engine order cannot substitute a different release with identical metadata",
              releases?.selectedIndex { _ in #"{"kind":"subtitles","selected":{"track_index":1}}"# } == nil)
        check("unsupported release metadata cannot remove another valid candidate",
              AutomaticCaptionChoice(preferred: "en", labels: [("en", String(repeating: "a", count: 513)), ("en", "Complete")],
                  rejected: [], canonical: TrackSelector.canonical)?.eligibleFallback(1) == 1)
        let backup = AutomaticCaptionChoice(languages: ["zh-Hant", "en"],
            labels: [("zh-Hans", "Full"), ("zh-Hant", "Forced"), ("en", "Dialogue")],
            rejected: [], canonical: TrackSelector.canonical)
        check("an explicit backup language beats a conflicting script or a forced-only release",
              backup?.selectedIndex { _ in #"{"kind":"subtitles","selected":{"track_index":0}}"# } == 2 &&
              backup?.eligibleFallback(0) == nil && backup?.eligibleFallback(1) == nil)
        check("an enabled trial cannot fall back across scripts or onto a forced-only row",
              trial?.eligibleFallback(0) == nil && trial?.eligibleFallback(1) == nil &&
              trial?.eligibleFallback(2) == 2 && trial?.eligibleFallback(3) == nil &&
              AutomaticCaptionChoice(preferred: "zh-Hant", labels: [("zh-Hans", nil), ("zh-Hant", "forced")],
                                     rejected: [], canonical: TrackSelector.canonical) == nil)
        for reply in [#"{"kind":"subtitles","selected":{"track_index":0}}"#,
                      #"{"kind":"subtitles","selected":{"track_index":2}}"#,
                      #"{"kind":"subtitles","selected":{"track_index":-1}}"#,
                      #"{"kind":"subtitles","selected":{"track_index":true}}"#,
                      #"{"kind":"other","selected":{"track_index":1}}"#, "null", String(repeating: " ", count: 8193)] {
            check("forced, stale, malformed and out-of-range choices cannot replace the original",
                  trial?.selectedIndex { _ in reply } == nil)
        }
        check("unsupported scripts decline the trial",
              AutomaticCaptionChoice(preferred: "zh-Hant", labels: [("zh-Hans", nil), ("en", nil)],
                                     rejected: [], canonical: TrackSelector.canonical) == nil)
        let many = Array(repeating: ("zh-Hant", "Part.Forced"), count: 1_004)
            + [("zh-Hans", "Other"), ("zh-Hant", "Commentary"), ("zh-Hant", "Release"), ("zh-Hant", "Later")]
        let overflow = AutomaticCaptionChoice(languages: ["zh-Hant", "en"], labels: many,
            rejected: ["commentary"], canonical: TrackSelector.canonical)
        let late = overflow?.selectedIndex { query in
            let payload = try JSONSerialization.jsonObject(with: Data(query.utf8)) as? [String: Any]
            guard let tracks = payload?["tracks"] as? [[String: Any]], tracks.count <= 128,
                  let first = tracks.firstIndex(where: { $0["forced"] as? Bool == false }),
                  !query.contains("zh-hans"), !query.contains("Release") else { return "{}" }
            return #"{"kind":"subtitles","selected":{"track_index":\#(first)}}"#
        }
        check("a bounded request can select the original dialogue after a long prefix of signs", late == 1_006)
        check("a shortlist cannot make a forced, rejected or incompatible original eligible",
              overflow?.eligibleFallback(1_006) == 1_006 && overflow?.eligibleFallback(1_005) == nil &&
              overflow?.eligibleFallback(1_004) == nil && overflow?.eligibleFallback(0) == nil)
        let manyRegions = AutomaticCaptionChoice(languages: ["en", "fr"],
            labels: [("fr", "Backup")] + Array(repeating: ("en-US", "Signs"), count: 200) +
                [("en-GB", "Print"), ("en-CA", "Other")], rejected: [],
            explicitlyForced: { (1...200).contains($0) }, canonical: TrackSelector.canonical)
        check("a late first language outranks an early backup and forced-only region",
              manyRegions?.eligibleFallback(201) == 201 && manyRegions?.eligibleFallback(0) == nil &&
              manyRegions?.eligibleFallback(202) == nil)

        let hearingLabels = [("en", "Account.srt"), ("en", "Commentary.SDH"),
                             ("en", "Forced.CC"), ("en", "English_sDh.srt"), ("en", "Later.CC")]
        let accessible = AutomaticCaptionChoice(languages: ["en"], labels: hearingLabels,
            rejected: ["commentary", "SDH"], preferSDH: true, canonical: TrackSelector.canonical)
        let requested = accessible?.selectedIndex { query in
            let payload = try JSONSerialization.jsonObject(with: Data(query.utf8)) as? [String: Any]
            let prefs = payload?["prefs"] as? [String: Any]
            let rows = payload?["tracks"] as? [[String: Any]]
            guard prefs?["wantHearingImpaired"] as? Bool == true, prefs?["wantForced"] as? Bool == false,
                  rows?.compactMap({ $0["hearingImpaired"] as? Bool }) == [false, true, true, true],
                  !query.contains("Account"), !query.contains("English") else { return "{}" }
            return #"{"kind":"subtitles","selected":{"track_index":2}}"#
        }
        check("SDH preference admits only eligible tagged dialogue and sends both intent and role", requested == 3)
        for index in [0, 1, 3] {
            check("a competing release, forced row or later accessible tie cannot override the first eligible SDH",
                  accessible?.selectedIndex { _ in
                      #"{"kind":"subtitles","selected":{"track_index":\#(index)}}"#
                  } == nil)
        }
        let noSDH = AutomaticCaptionChoice(languages: ["en"], labels: [("en", "File.CC"), ("en", "Plain")],
            rejected: ["sdh"], canonical: TrackSelector.canonical)
        check("without opt-in the first admitted release retains its true role and place",
              noSDH?.selectedIndex { query in
                  guard query.contains(#""wantHearingImpaired":false"#),
                        query.contains(#""hearingImpaired":true"#) else { return "{}" }
                  return #"{"kind":"subtitles","selected":{"track_index":0}}"#
              } == 0)
        let manySDH = AutomaticCaptionChoice(languages: ["en"], labels: Array(repeating: ("en", "Full"), count: 1_002)
            + [("en", "file.CC")], rejected: ["sdh"], preferSDH: true, canonical: TrackSelector.canonical)
        check("the last request slot can carry a preferred file after the first thousand",
              manySDH?.selectedIndex { _ in #"{"kind":"subtitles","selected":{"track_index":127}}"# } == 1_002)
        let blocked = AutomaticCaptionChoice(languages: ["en"], labels: [("en", "First"), ("en", "Title_CC")],
            rejected: ["cc"], preferSDH: true, canonical: TrackSelector.canonical)
        check("the SDH preference never disables custom CC exclusions",
              blocked?.eligibleFallback(1) == nil && blocked?.eligibleFallback(0) == 0)

        // The owner's S2E11 file: audio [ja, en, fr] with the English dub chosen, embedded subtitles en + fr,
        // neither forced. The default forced-only policy turns subtitles off here (the 01:43:56.473 log line).
        let nextAudio = [audio(1, "jpn"), audio(2, "eng", selected: true), audio(3, "fre")]
        let nextSubs = [sub(1, "eng", "English"), sub(2, "fre", "Francais")]
        let forcedOnly = prefs(.forced)
        check("today's policy alone turns the English subtitle off on the next episode",
              TrackSelector.select(audio: nextAudio, subtitles: nextSubs, preferences: forcedOnly).subtitle == -1)

        // 1. The viewer turned English on in episode N: episode N+1 follows it, over the forced-only policy.
        SeriesSubtitleMemory.recordOn(seriesKey: series, language: "eng", kind: .embedded, forced: false)
        let followed = SeriesSubtitleContinuity.decide(
            audio: nextAudio, subtitles: nextSubs, preferences: forcedOnly,
            memory: SeriesSubtitleMemory.choice(for: series))
        check("nextEpisodeReappliesRememberedEmbeddedSubtitleOverForcedPolicy",
              followed.track == 1 && followed.visible && followed.source == .seriesMemory)
        check("an embedded match needs no add-on fallback", followed.external == .none)

        // 2. An explicit Off is remembered and wins even over the always-on policy. The best track is still held
        // (hidden) so turning it back on only flips visibility and never reselects a demuxer stream.
        SeriesSubtitleMemory.recordOff(seriesKey: series)
        let off = SeriesSubtitleContinuity.decide(
            audio: nextAudio, subtitles: nextSubs, preferences: prefs(.always),
            memory: SeriesSubtitleMemory.choice(for: series))
        check("an explicit Off plus forcedPolicy .always stays off", !off.visible && off.source == .seriesMemory)
        check("Off keeps the remembered language preselected while hidden", off.track == 1)
        check("Off never auto-loads an external subtitle", off.external == .none)
        check("Off carries the last language forward",
              SeriesSubtitleMemory.choice(for: series)?.language == "en"
                && SeriesSubtitleMemory.choice(for: series)?.enabled == false)

        // Opening the review is read-only, including when the previously hidden language is available.
        do {
            let key = "reset-series"
            SeriesSubtitleMemory.recordOn(seriesKey: key, language: "eng", kind: .embedded, forced: false)
            SeriesSubtitleMemory.recordOff(seriesKey: key)
            let shown = SeriesSubtitleMemory.review(for: key)!
            let saved = SeriesSubtitleMemory.choice(for: series)
            check("Off is a local choice even when a remembered language exists", shown.summary == "Off")
            check("no local choice shows profile defaults", SeriesSubtitleMemory.review(for: "other")?.summary == "Profile defaults")
            check("closing a review keeps Off", SeriesSubtitleMemory.choice(for: key)?.enabled == false)
            check("a different show cannot inherit a confirmation", !SeriesSubtitleMemory.reset(shown, for: "other") { true })
            check("a retired account cannot confirm", !SeriesSubtitleMemory.reset(shown, for: key) { false })
            var admissions = 0
            check("a profile change before persistence stops the reset",
                  !SeriesSubtitleMemory.reset(shown, for: key) {
                      admissions += 1
                      return admissions == 1
                  })
            check("Off stays active after a refusal", SeriesSubtitleMemory.choice(for: key)?.enabled == false)

            ProfileStore.shared.activeID = profileB
            SeriesSubtitleMemory.recordOff(seriesKey: key)
            check("a different viewer cannot confirm", !SeriesSubtitleMemory.reset(shown, for: key) { true })
            ProfileStore.shared.activeID = profileA
            SeriesSubtitleMemory.recordOn(seriesKey: key, language: "fr", kind: .addon, forced: true)
            check("a late confirmation cannot clear a newer selection", !SeriesSubtitleMemory.reset(shown, for: key) { true })
            let fresh = SeriesSubtitleMemory.review(for: key)!
            check("forced subtitles are identified", fresh.summary.hasSuffix("(forced)"))
            SeriesSourceSticky.recordAudio(seriesKey: key, language: "ja")
            let audioBefore = SeriesSourceSticky.currentSnapshot(for: key)
            check("reset removes only the reviewed override", SeriesSubtitleMemory.reset(fresh, for: key) { true })
            check("confirmation cannot be reused", !SeriesSubtitleMemory.reset(fresh, for: key) { true })
            SeriesSubtitleMemory.invalidateCache()
            check("no override returns after reloading", SeriesSubtitleMemory.choice(for: key) == nil)
            check("the other show's hidden track survives", SeriesSubtitleMemory.choice(for: series) == saved)
            check("a subtitle reset preserves audio and source memory", SeriesSourceSticky.currentSnapshot(for: key) == audioBefore)
            let resetDecision = SeriesSubtitleContinuity.decide(audio: nextAudio, subtitles: nextSubs,
                preferences: forcedOnly, memory: SeriesSubtitleMemory.choice(for: key))
            check("next playback follows the current profile", resetDecision == SeriesSubtitleContinuity.decide(
                audio: nextAudio, subtitles: nextSubs, preferences: forcedOnly, memory: nil))
            ProfileStore.shared.activeID = profileB
            check("the second profile still remembers Off", SeriesSubtitleMemory.choice(for: key)?.enabled == false)
            let second = SeriesSubtitleMemory.review(for: key)!
            check("reset also clears a remembered Off", SeriesSubtitleMemory.reset(second, for: key) { true })
            let restored = SeriesSubtitleContinuity.decide(audio: nextAudio, subtitles: nextSubs,
                preferences: prefs(.always), memory: SeriesSubtitleMemory.choice(for: key))
            check("the current profile policy applies again after Off", restored.visible && restored.source == .policy)

            ProfileStore.shared.activeID = profileA
        }

        let regionalRows = [sub(42, "pt-PT"), sub(305, "pob"), sub(13, "por-BR", "SDH")]
        SeriesSubtitleMemory.recordOn(seriesKey: "regional", language: "por_BR", kind: .embedded, forced: false)
        SeriesSubtitleMemory.invalidateCache()
        let regionalMemory = SeriesSubtitleMemory.choice(for: "regional")
        let regionalDecision = SeriesSubtitleContinuity.decide(audio: nextAudio, subtitles: regionalRows,
            preferences: forcedOnly, memory: regionalMemory)
        check("manual regional memory survives a different track inventory", regionalDecision.track == 305)
        check("manual regional memory still shares only the canonical language",
              SeriesSubtitleShare(local: regionalMemory, saved: nil)?.localValue == "full.pt")
        check("a held hidden alternate no longer masks the requested exact region",
              SeriesSubtitleContinuity.toggleOnTrack(regionalRows, language: "pt-BR", rejectTerms: [], heldHiddenID: 42)?.id == 305)

        // 3. A subtitle record must never invalidate the prepared next episode: it is a sibling store, outside
        // SeriesSourceSticky's snapshot equality.
        SeriesSourceSticky.record(seriesKey: series, addon: "Fixture source", bingeGroup: "fixture-pack")
        SeriesSourceSticky.recordAudio(seriesKey: series, language: "eng")
        let frozen = SeriesSourceSticky.currentSnapshot(for: series)
        SeriesSubtitleMemory.recordOn(seriesKey: series, language: "fre", kind: .embedded, forced: false)
        SeriesSubtitleMemory.recordOff(seriesKey: series)
        SeriesSubtitleMemory.recordOn(seriesKey: series, language: "eng", kind: .addon, forced: false)
        check("subtitle toggles keep the prepared episode's frozen choice admitted", SeriesSourceSticky.admits(frozen))

        // 4. The remembered language is not embedded in this release: ask for an add-on/community subtitle in that
        // language, even though the forced-only policy would veto any external subtitle.
        SeriesSubtitleMemory.recordOn(seriesKey: series, language: "spa", kind: .addon, forced: false)
        let missing = SeriesSubtitleContinuity.decide(
            audio: nextAudio, subtitles: nextSubs, preferences: forcedOnly,
            memory: SeriesSubtitleMemory.choice(for: series))
        check("a missing remembered language falls back to an external subtitle in that language",
              missing.external == .language("es") && !missing.visible)

        check("the language fallback bypasses the policy veto",
              SeriesSubtitleContinuity.externalLanguages(missing.external, policyWants: { false },
                                                         policyLanguages: ["en"]) == ["es"])
        check("a remembered Off never runs the external auto path",
              SeriesSubtitleContinuity.externalLanguages(off.external, policyWants: { true },
                                                         policyLanguages: ["en"]) == nil)
        check("no memory keeps the policy's external decision",
              SeriesSubtitleContinuity.externalLanguages(.policy, policyWants: { true }, policyLanguages: ["en", "fr"])
                == ["en", "fr"]
                && SeriesSubtitleContinuity.externalLanguages(.policy, policyWants: { false },
                                                              policyLanguages: ["en"]) == nil)

        // 5. No memory: today's policy, unchanged, but on libmpv the chain match is held hidden for a free On.
        let fresh = "fresh-series"
        let policy = SeriesSubtitleContinuity.decide(
            audio: nextAudio, subtitles: nextSubs, preferences: forcedOnly,
            memory: SeriesSubtitleMemory.choice(for: fresh))
        check("a new series uses the global policy", policy.source == .policy && policy.external == .policy)
        check("policy Off holds the preferred-language track hidden", policy.track == 1 && !policy.visible)
        let always = SeriesSubtitleContinuity.decide(
            audio: nextAudio, subtitles: nextSubs, preferences: prefs(.always), memory: nil)
        check("policy On selects and shows the preferred track", always.track == 1 && always.visible)
        let noChain = SeriesSubtitleContinuity.decide(
            audio: nextAudio, subtitles: [sub(4, "ger")], preferences: forcedOnly, memory: nil)
        check("no chain match leaves the engine's own selection hidden", noChain.track == -1 && !noChain.visible)

        // 6. Forced and SDH disambiguation inside the remembered language.
        let anime = [sub(1, "eng", "Signs & Songs", forced: true), sub(2, "eng", "English SDH"),
                     sub(3, "eng", "Full Subtitles")]
        SeriesSubtitleMemory.recordOn(seriesKey: series, language: "en", kind: .embedded, forced: false)
        let full = SeriesSubtitleContinuity.decide(
            audio: nextAudio, subtitles: anime, preferences: forcedOnly,
            memory: SeriesSubtitleMemory.choice(for: series))
        check("a full-subtitle memory skips forced and rejected tracks", full.track == 3 && full.visible)
        SeriesSubtitleMemory.recordOn(seriesKey: series, language: "en", kind: .embedded, forced: true)
        let signs = SeriesSubtitleContinuity.decide(
            audio: nextAudio, subtitles: anime, preferences: forcedOnly,
            memory: SeriesSubtitleMemory.choice(for: series))
        check("a forced memory picks the forced track", signs.track == 1 && signs.visible)
        let onlySDH = SeriesSubtitleContinuity.decide(
            audio: nextAudio, subtitles: [sub(5, "eng", "English SDH")], preferences: forcedOnly,
            memory: SeriesSubtitleChoice(enabled: true, language: "en", kind: .embedded, forced: false, ts: Date()))
        check("the only track in the remembered language is used even when its title is rejected",
              onlySDH.track == 5 && onlySDH.visible)

        // 7. Add-on preference: an explicit add-on pick keeps fetching the add-on when the viewer prefers add-ons.
        let addonMemory = SeriesSubtitleChoice(enabled: true, language: "en", kind: .addon, forced: false, ts: Date())
        let preferAddon = SeriesSubtitleContinuity.decide(
            audio: nextAudio, subtitles: nextSubs, preferences: forcedOnly, memory: addonMemory,
            preferAddonSubtitles: true)
        check("an add-on memory with add-ons preferred shows embedded now and replaces it with the add-on",
              preferAddon.track == 1 && preferAddon.visible && preferAddon.external == .language("en"))

        // An installed forced file is scoped to the series, installation and exact language variant.
        let installation = "https://fixture.invalid/private-options/manifest.json"
        func binding(_ code: String, _ show: String = "bound", _ base: String = installation) -> String? {
            AutomaticCaptionChoice.forcedInstallation(series: show, base: base, language: code,
                                                        canonical: TrackSelector.canonical)
        }
        let key = binding("eng")
        check("a forced role can be declared or a whole filename token",
              AutomaticCaptionChoice.isForced("Signs", explicit: true) &&
              AutomaticCaptionChoice.isForced("Movie_FORCED.srt", explicit: false) &&
              !AutomaticCaptionChoice.isForced("Unforced", explicit: false))
        check("the same installation accepts aliases but another series, installation or variant cannot match",
              key?.count == 64 && key == binding("en") && key != binding("en", "next") &&
              key != binding("en", "bound", "https://fixture.invalid/other/manifest.json") &&
              binding("zh-Hant") != binding("zh-Hans") && binding("und") == nil && binding("") == nil)
        check("the legacy Brazilian tag restores only Brazilian Portuguese signs",
              binding("pob") == binding("pt-BR") && binding("POB") == binding("por_BR") &&
              binding("pob") != binding("por") && binding("pob") != binding("pt") &&
              binding("pob") != binding("pt-PT") && binding("pob-PT") == nil)
        SeriesSubtitleMemory.recordOn(seriesKey: "bound", language: "eng", kind: .addon, forced: true,
                                      forcedInstallation: key)
        SeriesSubtitleMemory.invalidateCache()
        let savedFile = SeriesSubtitleMemory.choice(for: "bound")
        let bound = SeriesSubtitleContinuity.decide(audio: nextAudio, subtitles: signsOnly + nextSubs,
            preferences: prefs(.always), memory: savedFile, preferAddonSubtitles: true)
        check("the next episode waits for the chosen installed signs and never requests the pool",
              savedFile?.forced == true && bound.forcedInstallation == key && !bound.visible &&
              bound.track == -1 && bound.external == .none)
        let savedData = UserDefaults.standard.data(forKey: SeriesSubtitleMemory.storageKey(profileA.uuidString))!
        check("only the local fingerprint is stored and profile transfer contains just role and language",
              !String(decoding: savedData, as: UTF8.self).contains("private-options") &&
              SeriesSubtitleShare(local: savedFile, saved: nil)?.localValue == "forced.en")
        SeriesSubtitleMemory.recordOff(seriesKey: "bound")
        let clearedFile = SeriesSubtitleContinuity.decide(audio: nextAudio, subtitles: nextSubs, preferences: prefs(.always),
                                                    memory: SeriesSubtitleMemory.choice(for: "bound"))
        check("an explicit Off cancels the installed match",
              clearedFile.forcedInstallation == nil && !clearedFile.visible && clearedFile.external == .none)
        for tag in [nil, "eng"] as [String?] {
            SeriesSubtitleMemory.recordOn(seriesKey: "bound", language: tag, kind: .addon, forced: true)
            let missing = SeriesSubtitleContinuity.decide(audio: nextAudio, subtitles: signsOnly + nextSubs,
                preferences: prefs(.always), memory: SeriesSubtitleMemory.choice(for: "bound"))
            check("a forced file with missing evidence cannot be recovered by URL or become embedded or full",
                  missing.forcedFile != nil && missing.forcedInstallation == nil && !missing.visible && missing.external == .none)
        }
        let prior = try JSONDecoder().decode(SeriesSubtitleChoice.self, from: Data(
            #"{"enabled":true,"language":"en","kind":"addon","forced":false,"ts":100}"#.utf8))
        check("older installed preferences keep their exact behaviour",
              SeriesSubtitleContinuity.decide(audio: nextAudio, subtitles: nextSubs, preferences: forcedOnly,
                  memory: prior, preferAddonSubtitles: true) == preferAddon)

        // 8. Profiles are isolated and persistence is synchronous in the owner turn.
        let savedA = try JSONDecoder().decode([String: SeriesSubtitleChoice].self,
            from: UserDefaults.standard.data(forKey: SeriesSubtitleMemory.storageKey(profileA.uuidString))!)
        check("profile A persisted its choice", savedA[series]?.enabled == true && savedA[series]?.forced == true)
        ProfileStore.shared.activeID = profileB
        check("profile B has no memory for the same series", SeriesSubtitleMemory.choice(for: series) == nil)
        SeriesSubtitleMemory.recordOff(seriesKey: series)
        check("profile B's Off has no language to carry", SeriesSubtitleMemory.choice(for: series)?.language == nil)
        ProfileStore.shared.activeID = profileA
        check("profile A is unchanged by profile B", SeriesSubtitleMemory.choice(for: series)?.enabled == true)
        SeriesSubtitleMemory.recordOn(seriesKey: "", language: "en", kind: .embedded, forced: false)
        check("an empty series key records nothing", SeriesSubtitleMemory.choice(for: "") == nil)
        SeriesSubtitleMemory.recordOn(seriesKey: "und-series", language: "und", kind: .embedded, forced: false)
        check("an undetermined language is stored as unknown",
              SeriesSubtitleMemory.choice(for: "und-series")?.language == nil
                && SeriesSubtitleMemory.choice(for: "und-series")?.enabled == true)

        // 9. Bounded per profile, least recently chosen out.
        for index in 0..<205 {
            SeriesSubtitleMemory.recordOn(seriesKey: "cap-\(index)", language: "en", kind: .embedded, forced: false)
        }
        let capped = try JSONDecoder().decode([String: SeriesSubtitleChoice].self,
            from: UserDefaults.standard.data(forKey: SeriesSubtitleMemory.storageKey(profileA.uuidString))!)
        check("the store stays within its per-profile cap", capped.count <= 200 && capped["cap-204"] != nil)

        // 10. libmpv keeps a hidden primary subtitle selected; every picker must present it as Off.
        let selected = [sub(1, "eng", selected: true), sub(2, "fre", selected: true)]
        let hidden = MPVTrack.presentingPrimarySubtitle(selected, primaryID: 1, visible: false)
        check("a hidden primary is presented as not selected", hidden.first { $0.id == 1 }?.selected == false)
        check("the secondary subtitle keeps its selected flag", hidden.first { $0.id == 2 }?.selected == true)
        let shown = MPVTrack.presentingPrimarySubtitle(selected, primaryID: 1, visible: true)
        check("a visible primary is presented unchanged", shown.allSatisfy(\.selected))

        // 11. The subtitle toggle turns On the track libmpv holds hidden, so it flips visibility and never writes
        // `sid` (a demuxer refresh-seek). With nothing held it follows the load decision's full-track-first rule.
        let forcedFirst = [sub(1, "eng", "Signs", forced: true), sub(2, "eng", "English"), sub(3, "fre")]
        check("toggle On turns on the held hidden track",
              SeriesSubtitleContinuity.toggleOnTrack(forcedFirst, language: "en", rejectTerms: [], heldHiddenID: 2)?.id == 2)
        check("toggle On keeps a held forced track the viewer last chose",
              SeriesSubtitleContinuity.toggleOnTrack(forcedFirst, language: "en", rejectTerms: [], heldHiddenID: 1)?.id == 1)
        check("toggle On ignores a held track in another language",
              SeriesSubtitleContinuity.toggleOnTrack(forcedFirst, language: "en", rejectTerms: [], heldHiddenID: 3)?.id == 2)
        check("with nothing held, toggle On prefers the full track over a forced one",
              SeriesSubtitleContinuity.toggleOnTrack(forcedFirst, language: "en", rejectTerms: [], heldHiddenID: -1)?.id == 2)
        check("a file with only a forced track still turns it on",
              SeriesSubtitleContinuity.toggleOnTrack([sub(1, "eng", forced: true)], language: "en", rejectTerms: [],
                                                     heldHiddenID: -1)?.id == 1)
        check("no track in the language gives nothing to turn on",
              SeriesSubtitleContinuity.toggleOnTrack(forcedFirst, language: "de", rejectTerms: [], heldHiddenID: 3) == nil)

        // Sharing is per choice. Reopening the settings page, even after a pull, is never consent.
        let account = UUID(), show = "tt4574334"
        let field = SeriesSubtitleShare.field(account: account, profile: profileA, series: show)!
        check("sharedFieldBindsAccountProfileAndSeriesWithoutPlaintext",
              !field.contains(show) && !field.contains(profileA.uuidString) && !field.contains(account.uuidString)
                && field == SeriesSubtitleShare.field(account: account, profile: profileA, series: show)
                && field != SeriesSubtitleShare.field(account: UUID(), profile: profileA, series: show)
                && field != SeriesSubtitleShare.field(account: account, profile: profileB, series: show)
                && field != SeriesSubtitleShare.field(account: account, profile: profileA, series: "tt104"))
        for invalid in ["", "https://example.invalid/movie", "file:///tmp/video", "a/b", "a?key=x", "a\nb"] {
            check("unrecognised show identities cannot be enrolled",
                  SeriesSubtitleShare.field(account: account, profile: profileA, series: invalid) == nil)
        }
        let recorded = SeriesSubtitleChoice(enabled: true, language: "en", kind: .community, forced: true, ts: Date())
        let outbound = SeriesSubtitleShare(local: recorded, saved: nil)!
        check("saveSendsOnlyLanguageAndForcedFlag",
              outbound.actions == [.save] && outbound.localValue == "forced.en")
        var disabled = recorded
        disabled.enabled = false
        let offWire = SeriesSubtitleShare(local: disabled, saved: nil)!.localValue
        check("sharedOffDoesNotDisclosePreviousChoice", offWire == "off")
        var untagged = recorded
        untagged.language = nil
        check("untagged choices remain local", SeriesSubtitleShare(local: untagged, saved: nil)?.actions == [])
        for invalid in ["", "Off", "off.en", "full.und", "full.zz", "full.eng", "forced.EN", "full.en-US",
                        "full.en.3", "full.en\n", "forced.1", "full.https://example.invalid/sub"] {
            check("a malformed register cannot replace the local choice or be overwritten",
                  SeriesSubtitleShare(local: recorded, saved: invalid) == nil)
        }
        let transferred = [field: outbound.localValue!]
        let foreign = SeriesSubtitleShare.field(account: UUID(), profile: profileA, series: show)!
        let sibling = SeriesSubtitleShare.field(account: account, profile: profileB, series: show)!
        check("sameLocalProfileIDOnAnotherAccountCannotSeeTransfer",
              transferred[foreign] == nil && transferred[sibling] == nil)
        let receivingKey = SeriesSubtitleShare.field(account: account, profile: profileA, series: show)!
        let inbound = SeriesSubtitleShare(local: nil, saved: transferred[receivingKey])!
        check("unrequestedPullNeverChangesDeviceChoice",
              inbound.actions == [.use, .remove] && SeriesSubtitleMemory.choice(for: show) == nil)
        ProfileStore.shared.activeID = profileB
        check("differentViewerCannotAcceptHeldChoice",
              !inbound.adopt(series: show, profile: profileA) && SeriesSubtitleMemory.choice(for: show) == nil)
        ProfileStore.shared.activeID = profileA
        check("explicitUseAcceptsSyncedChoice", inbound.adopt(series: show, profile: profileA))
        SeriesSubtitleMemory.invalidateCache() // reload the second device's persisted local choice
        let reordered = [sub(1, "fre", "French"), sub(5, "eng", "English"), sub(83, "eng", "Signs", forced: true)]
        let imported = SeriesSubtitleContinuity.decide(audio: nextAudio, subtitles: reordered, preferences: forcedOnly,
            memory: SeriesSubtitleMemory.choice(for: show), preferAddonSubtitles: true)
        check("secondDeviceMatchesForcedTrackAfterReordering",
              imported.visible && imported.track == 83 && imported.external == .none)
        let shareFull = SeriesSubtitleShare(local: SeriesSubtitleMemory.choice(for: show), saved: "full.en")!
        check("fullAndForcedAreDistinctChoices", shareFull.actions == [.save, .use, .remove]
              && shareFull.adopt(series: show, profile: profileA))
        let importedFull = SeriesSubtitleContinuity.decide(audio: nextAudio, subtitles: reordered, preferences: forcedOnly,
            memory: SeriesSubtitleMemory.choice(for: show), preferAddonSubtitles: true)
        check("sharedFullMatchesReorderedTrackWithoutSourcePreference",
              importedFull.visible && importedFull.track == 5 && importedFull.external == .none)
        let absent = [sub(1, "fre"), sub(2, "eng", forced: true)]
        let withoutMatch = SeriesSubtitleContinuity.decide(audio: nextAudio, subtitles: absent, preferences: forcedOnly,
            memory: SeriesSubtitleMemory.choice(for: show), preferAddonSubtitles: true)
        check("missingSharedTrackLeavesNormalPolicyIntact",
              withoutMatch == SeriesSubtitleContinuity.decide(audio: nextAudio, subtitles: absent,
                  preferences: forcedOnly, memory: nil, preferAddonSubtitles: true))
        let heldOff = SeriesSubtitleShare(local: SeriesSubtitleMemory.choice(for: show), saved: offWire)!
        SeriesSubtitleMemory.recordOn(seriesKey: show, language: "fra", kind: .embedded, forced: false)
        check("localManualOverrideRejectsStaleUse",
              !heldOff.adopt(series: show, profile: profileA) && SeriesSubtitleMemory.choice(for: show)?.language == "fr")
        let acceptOff = SeriesSubtitleShare(local: SeriesSubtitleMemory.choice(for: show), saved: offWire)!
        check("explicitOffCanBeImported", acceptOff.adopt(series: show, profile: profileA))
        let importedOff = SeriesSubtitleContinuity.decide(audio: nextAudio, subtitles: reordered,
            preferences: prefs(.always), memory: SeriesSubtitleMemory.choice(for: show))
        check("sharedOffWinsOverAlwaysEvenWithDifferentLocalTrackIDs",
              !importedOff.visible && importedOff.external == .none)
        check("removingASharedPreferenceLeavesDeviceChoiceAlone",
              SeriesSubtitleShare(local: SeriesSubtitleMemory.choice(for: show), saved: nil)?.actions == [.save]
                && SeriesSubtitleMemory.choice(for: show)?.enabled == false)

        // A profile Use may race the first track pass or the later add-on/pool completion.
        // The same media load must see its original policy in both cases, including a nil memory.
        let delayedShow = "tt612345"
        var held = SeriesSubtitleLoadHold<Int>()
        let beforeFirstPass = SeriesSubtitleShare(local: nil, saved: "off")!
        check("useBeforeFirstTrackPassFreezesAnAbsentChoice",
              beforeFirstPass.adopt(series: delayedShow, profile: profileA) {
                  held.freeze($0, series: delayedShow, load: 10)
              })
        let storedOff = SeriesSubtitleMemory.choice(for: delayedShow)
        let initialMemory = held.memory(series: delayedShow, load: 10, current: storedOff)
        let initialPass = SeriesSubtitleContinuity.decide(audio: nextAudio, subtitles: nextSubs,
            preferences: prefs(.always), memory: initialMemory)
        check("firstPassKeepsGlobalPolicyUntilNextLoad",
              initialMemory == nil && initialPass.visible && initialPass.external == .policy
                && held.memory(series: delayedShow, load: 11, current: storedOff)?.enabled == false)
        let nextUse = SeriesSubtitleShare(local: storedOff, saved: "full.ja")!
        check("useAfterOffAndBeforeAddonCompletion", nextUse.adopt(series: delayedShow, profile: profileA) {
            held.freeze($0, series: delayedShow, load: 11)
        })
        let storedLanguage = SeriesSubtitleMemory.choice(for: delayedShow)
        let lateResult = SeriesSubtitleContinuity.decide(audio: nextAudio, subtitles: nextSubs,
            preferences: prefs(.always), memory: held.memory(series: delayedShow, load: 11, current: storedLanguage))
        check("delayedPoolOrAddonCannotOverrideTheCurrentOff",
              !lateResult.visible && lateResult.external == .none
                && SeriesSubtitleContinuity.externalLanguages(lateResult.external, policyWants: { true },
                                                            policyLanguages: ["fr"]) == nil)
        held.freeze(storedLanguage, series: delayedShow, load: 11)
        check("repeatedUseKeepsOriginalUntilLoadChanges",
              held.memory(series: delayedShow, load: 11, current: storedLanguage) == storedOff
                && held.memory(series: delayedShow, load: 12, current: storedLanguage)?.language == "ja"
                && held.memory(series: show, load: 11, current: nil) == nil
                && held.memory(series: nil, load: 11, current: nil) == nil)
        held.clear()
        SeriesSubtitleMemory.recordOn(seriesKey: delayedShow, language: "fra", kind: .embedded, forced: false)
        check("manualChoiceReleasesTheLoadHold",
              held.memory(series: delayedShow, load: 11, current: SeriesSubtitleMemory.choice(for: delayedShow))?.language == "fr")

        // 12. The memory is per profile, read through the ACTIVE profile. A player that outlives its profile or
        // account (a switch while it is still mounted, or after it closed) must neither write its pick into the
        // new profile's store nor read that profile's choice, so every player access goes through one fenced key.
        for (file, exited) in [("app/Sources/PlayerScreen.swift", "playbackExited"),
                               ("app/SourcesTV/TVPlayerView.swift", "leftPlayback")] {
            let name = (file as NSString).lastPathComponent
            guard let source = try? String(contentsOfFile: file, encoding: .utf8) else {
                check("\(name) is readable from the repository root", false)
                continue
            }
            let lines = source.components(separatedBy: "\n")
            let fenced = [
                "    private var seriesSubtitleMemoryKey: String? {",
                "        guard !\(exited), playbackMutationTarget.stillOwnsCurrentContext(core: core) else { return nil }",
                "        return seriesStickyKey",
                "    }",
            ].joined(separator: "\n")
            check("\(name) fences the subtitle memory key to the playback that owns the profile",
                  source.contains(fenced))
            check("\(name) exposes explicit profile actions only through the fenced settings page",
                  source.contains("+= seriesSubtitleRows()")
                    && source.contains("let offer = core.seriesSubtitleOffer(series: series, target: target)")
                    && source.contains("core.performSeriesSubtitleAction(action, offer: offer")
                    && source.contains("seriesSubtitleMemoryKey == series")
                    && source.contains("seriesSubtitleHold.freeze(")
                    && source.contains("memory: seriesSubtitleHold.memory(")
                    && source.components(separatedBy: "seriesSubtitleHold.clear()").count >= 4)
            let reapply = source.components(separatedBy: "private func reapplySubtitleChoice(").last?
                .components(separatedBy: "case let .external(urlStr, _, _):").last?
                .components(separatedBy: "addonSubs.first(where:").first ?? ""
            check("\(name) checks the forced installation before any engine recovery by URL",
                  reapply.contains("subtitleLoadDecision(TrackPreferences.current).forcedFile") &&
                  reapply.contains("applySubtitleDecision(track: -1, visible: false)") &&
                  reapply.contains("if file.installation != nil") && reapply.contains("autoAddonSubTried = false"))
            for marker in ["selectPrimarySubtitleTrack", "selectPrimaryPooledSubtitle", "selectAddonSubtitle"] {
                let body = source.components(separatedBy: "private func \(marker)(").last?
                    .components(separatedBy: "\n    }").first ?? ""
                let manual = body.components(separatedBy: "userPickedSubtitle = true").last ?? ""
                check("\(name) \(marker) supersedes pending recovery",
                      manual.contains("pendingSubtitleReapply = nil"))
            }
            check("\(name) records a mounted role only on the current player's successful mount",
                  source.contains("self.mountedForcedFiles.record(sub, identity: source.identityURL, key: subtitleKey,") &&
                  source.contains("series: self.seriesSubtitleMemoryKey, player: player, lifetime: loadLifetime)") &&
                  source.contains("mountedForcedFiles.forcedFile(track: track.id, series: series, player: player)") &&
                  source.contains("forcedInstallation: file.installation"))
            let capture = source.components(separatedBy: "private func captureSubtitleChoice(").last?
                .components(separatedBy: "if let selected = selectedAetherExternalSubtitle").first ?? ""
            check("\(name) prioritises the exact primary mount before matching previous files by URL or language",
                  capture.contains("mountedForcedFiles.forcedFile(track: primary.id, series: series, player: player)") &&
                  capture.contains("return .external(url: file.identity.absoluteString, title: primary.title, lang: file.language)") &&
                  (capture.contains("let primary = primarySubtitleTrack") || capture.contains("track.id == $0 } ?? track.selected")))
            check("\(name) requires exact forced-file evidence before replacing a series' embedded primary",
                  source.contains("series == nil || !AutomaticCaptionChoice.isForced(sub.releaseName, explicit: sub.forced)") &&
                  source.contains("CaptionOffers.mountedChoice(player: player, track: sel, addons: subtitleMenuFiles, pooled: pooledSubs)") &&
                  !source.contains("addedSubURLs.contains($0.url) && $0.lang.lowercased() == selLang"))
            let memoryUses = lines.filter { $0.contains("SeriesSubtitleMemory.") }
            check("\(name) never reaches the subtitle memory through the unfenced series key",
                  !memoryUses.isEmpty && memoryUses.allSatisfy { line in
                      !line.contains("seriesStickyKey")
                          && (line.contains("seriesSubtitleMemoryKey") || line.contains("seriesKey: series"))
                  })
            check("\(name) rechecks the series after the forced-file inventory scan",
                  source.contains("pick = .forced(installation: installation, series: series)") &&
                  source.contains("series == seriesSubtitleMemoryKey, addonSubs == inventory"))
            check("\(name) remembers an embedded pick or Off only under the fenced key",
                  source.contains("guard let series = seriesSubtitleMemoryKey else { return }"))
        }

        for path in ["app/SourcesTV/SettingsView.swift", "app/SourcesiOS/iOSSettingsView.swift"] {
            let settings = try String(contentsOfFile: path, encoding: .utf8)
            check("\(path) offers the viewer-bound SDH setting beside add-on preferences",
                  settings.contains("ProfileTrackSettings(core: core)"))
        }
        let chooser = try String(contentsOfFile: "app/Sources/Player/PlayerAutomaticCaptionChoice.swift", encoding: .utf8)
        let background = chooser.components(separatedBy: "await Task.detached(priority: .utility)").last?
            .components(separatedBy: "}.value").first ?? ""
        check("restoring a unique forced installation scans the original inventory off the main actor",
              background.contains("rememberedForcedIndex(in: offers") &&
              chooser.contains("nonisolated private static func rememberedForcedIndex("))
        check("a stored add-on hearing preference needs the current credential and device owner",
              chooser.contains("switch binding.credential.scope") && chooser.contains("sync.account?.id == owner") &&
              chooser.contains("DevicePlaybackMemory.ownerKey) == owner") &&
              chooser.contains("preferSDH == hearingPreference()") && chooser.contains("guard isCurrent else { return }"))

        for path in ["app/SourcesTV/DetailView.swift", "app/SourcesiOS/iOSDetailView.swift"] {
            let detail = try String(contentsOfFile: path, encoding: .utf8)
            check("\(path) shows the series subtitle setting on the current metadata", detail.contains(
                "SeriesSubtitleDetailControl(series: meta.id, title: meta.name"))
        }
        let control = try String(contentsOfFile: "app/SourcesShared/SeriesSubtitleDetailControl.swift", encoding: .utf8)
        check("the device-only reset confirms the original choice and live viewer",
              control.contains(".confirmationDialog(") && control.contains("SeriesSubtitleMemory.reset(item.review, for: series)")
                && control.contains("item.owner.isCurrent()") && control.contains("core.metaDetails?.meta?.id == series")
                && !control.contains("performSeriesSubtitleAction") && !control.contains("markWatched("))

        // The host adapter remains an app dependency. Keep the real mutation and publication
        // seams in this source contract, alongside the executable device/transfer checks above.
        let bridge = try String(contentsOfFile: "app/SourcesShared/CoreBridge.swift", encoding: .utf8)
        let adapter = bridge.components(separatedBy: "struct SeriesSubtitleOffer {").last ?? ""
        check("profileTransferRequiresAuthenticatedViewerAndCurrentPlayback",
              adapter.contains("sync.account?.id == account.uuidString.lowercased()")
                && adapter.contains("nativeWatchlistTargetIsCurrent(viewer)")
                && adapter.contains("PlaybackMutationOwnershipPolicy.allowsNative(target, binding: viewer.owner)")
                && adapter.contains("playerIsCurrent() && seriesSubtitleViewerIsCurrent(offer.viewer)"))
        check("profileTransferComparesOriginalRegisterAfterPreparationAndAtCommit",
              adapter.contains("VortxNativeHostFieldEvidence.json(fresh.baseline, offer.baseline)")
                && adapter.contains("guard unchanged(), nativeXperienceTargetIsCurrent(target)")
                && adapter.contains("expectedRegister: offer.baseline")
                && adapter.contains("setCapturedHostProfileField(edit,")
                && adapter.contains("sourceAuthority: target.authority, checkpointValidator: budget"))

        print("\(checks) checks, \(failures) failures")
        exit(failures == 0 ? 0 : 1)
    }
}
