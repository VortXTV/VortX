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

    let audioLanguages: [String]
    let subtitleLanguages: [String]
    let forcedPolicy: ForcedPolicy
    let rejectTerms: [String]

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
            let memoryUses = lines.filter { $0.contains("SeriesSubtitleMemory.") }
            check("\(name) never reaches the subtitle memory through the unfenced series key",
                  !memoryUses.isEmpty && memoryUses.allSatisfy { line in
                      !line.contains("seriesStickyKey")
                          && (line.contains("seriesSubtitleMemoryKey") || line.contains("seriesKey: series"))
                  })
            check("\(name) remembers an embedded pick or Off only under the fenced key",
                  source.contains("guard let series = seriesSubtitleMemoryKey else { return }"))
        }

        print("\(checks) checks, \(failures) failures")
        exit(failures == 0 ? 0 : 1)
    }
}
