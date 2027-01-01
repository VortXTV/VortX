import Foundation

enum SubtitleTimingContract {
    static let SETTING_NATIVE_KEY = "fixture"
    static let AUTO_TIMING_DEFAULT = true
}
enum RemoteConfig {
    struct Snapshot { let dvRemuxWindowMiB = 64 }
    static let snapshot = Snapshot()
}
enum DiagnosticsLog { static func log(_ tag: String, _ message: String) {} }

@main enum TrackRegionTests {
    static func main() throws {
        var failed = 0
        func check(_ name: String, _ result: Bool) {
            if !result { failed += 1 }
            print("\(result ? "PASS" : "FAIL") \(name)")
        }
        func audio(_ id: Int, _ lang: String, _ title: String = "", selected: Bool = false) -> MPVTrack {
            MPVTrack(id: id, type: "audio", title: title, lang: lang, selected: selected)
        }
        func sub(_ id: Int, _ lang: String, _ title: String = "", forced: Bool = false,
                 reason: String? = nil) -> MPVTrack {
            MPVTrack(id: id, type: "sub", title: title, lang: lang, selected: false,
                     forced: forced, unavailableReason: reason)
        }
        var prefs = TrackPreferences(audioLanguages: ["pt-BR", "en"], subtitleLanguages: ["zh-Hant", "en"],
                                     forcedPolicy: .always, rejectTerms: ["commentary", "sdh"])
        let audioRows = [audio(22, "pt-PT", selected: true), audio(23, "por"), audio(119, "pob", "Commentary"),
                         audio(407, "POR_br"), audio(1, "en")]
        let captions = [sub(54, "zh-Hans"), sub(58, "zh"), sub(2, "zh-Hant", reason: "Unavailable"),
                        sub(876, "chi_Hant_TW"), sub(39, "eng")]
        let initial = TrackSelector.select(audio: audioRows, subtitles: captions, preferences: prefs)
        check("explicit region beats active alternate, neutral and rejected commentary", initial.audio == 407)
        check("explicit script beats neutral and skips unavailable rows", initial.subtitle == 876)
        check("manual shortcut uses the same playable script", TrackSelector.preferredSelectableSubtitle(
            in: captions, language: "zh-Hant", rejectTerms: [])?.id == 876)
        check("other script does not beat an explicit backup", TrackSelector.select(audio: audioRows,
            subtitles: [captions[0], captions[4]], preferences: prefs).subtitle == 39)
        check("changed inventory resolves neutral before a different region", TrackSelector.select(
            audio: Array(audioRows.prefix(3)), subtitles: [], preferences: prefs).audio == 23)
        check("POB means Brazil even after a Portuguese dub", TrackSelector.select(
            audio: [audio(19, "pt-PT"), audio(330, "pob")], subtitles: [], preferences: prefs).audio == 330)
        check("stable external ordinal and aliases", TrackSelector.preferredSubtitle(
            in: ["pt-PT", "pt", "pob", "por-BR"], languages: ["pt-BR"], language: { $0 }) == "pob")
        check("exact numeric region", TrackSelector.preferredSubtitle(
            in: ["es-ES", "es", "spa_419"], languages: ["es-419"], language: { $0 }) == "spa_419")
        check("explicit and trustworthy language label", TrackSelector.select(
            audio: [audio(4, "pt"), audio(50, "por", "Portuguese (Brazil)")],
            subtitles: [], preferences: prefs).audio == 50)
        check("conflicting or free-form labels cannot replace explicit metadata", TrackSelector.select(
            audio: [audio(4, "pt-PT", "Brazilian Portuguese"), audio(5, "pt", "News from Brazil"),
                    audio(88, "pt-BR")], subtitles: [], preferences: prefs).audio == 88)
        check("malformed tags cannot masquerade as English", TrackSelector.preferredSubtitle(
            in: ["english?secret", "und", "unknown", "en--US", "eng"], languages: ["en"], language: { $0 }) == "eng")
        prefs.forcedPolicy = .forced
        let forced = [sub(43, "zh", forced: true), sub(7, "zh-Hant", forced: true)]
        check("forced-only follows the variant", TrackSelector.select(
            audio: audioRows, subtitles: forced, preferences: prefs).subtitle == 7)
        let remux = [MultiAudioPolicy.AudioTrack(index: 343, codecID: 1, channels: 6, language: "por-PT"),
                     MultiAudioPolicy.AudioTrack(index: 138, codecID: 1, channels: 2, language: "pob")]
        check("initial remux uses original container index", MultiAudioPolicy.initialSourceTrack(
            from: remux, requestedSourceIndex: nil, preferredLanguages: prefs.audioLanguages, rejectTerms: [])?.index == 138)
        check("explicit remux pick wins", MultiAudioPolicy.initialSourceTrack(
            from: remux, requestedSourceIndex: 343, preferredLanguages: prefs.audioLanguages, rejectTerms: [])?.index == 343)
        prefs.forcedPolicy = .always
        prefs.subtitleLanguages = ["en-GB"]
        let dialogue = [sub(24, "en-GB", "Dialogue"), sub(1, "en-GB", "CC"),
                        sub(72, "en-GB", "SDH"), sub(80, "en-GB", "Commentary SDH")]
        let accessibleOnly = [dialogue[2]]
        prefs.hearing = .prefer
        check("prefer selects the first SDH or CC in the correct variant", TrackSelector.select(
            audio: audioRows, subtitles: dialogue, preferences: prefs).subtitle == 1)
        check("language variant beats hearing preference", TrackSelector.select(
            audio: audioRows, subtitles: [sub(27, "en-US", "SDH"), dialogue[0]], preferences: prefs).subtitle == 24)
        prefs.hearing = .avoid
        check("avoid chooses dialogue and still allows the only available SDH", TrackSelector.select(
            audio: audioRows, subtitles: dialogue.reversed(), preferences: prefs).subtitle == 24 &&
              TrackSelector.select(audio: [], subtitles: accessibleOnly, preferences: prefs).subtitle == 72)
        prefs.hearing = .auto
        check("automatic keeps existing exclusions", TrackSelector.select(
            audio: [], subtitles: accessibleOnly, preferences: prefs).subtitle == -1)
        let ordinary = [audio(1, "eng", selected: true), audio(34, "jpn", "Original"),
                        audio(78, "en", "Commentary (Original)")]
        prefs.originalAudio = true
        check("original never guesses from language or filename", TrackSelector.select(
            audio: ordinary, subtitles: [], preferences: prefs).audio == 34 &&
            TrackSelector.select(audio: [audio(80, "ja", "Original.Soundtrack.mkv"), ordinary[0]],
                                 subtitles: [], preferences: prefs).audio == 1)
        prefs.originalAudio = false
        prefs.forcedPolicy = .off
        let options = ProfileTrackOptions(audio: "en-us", captions: "fr-ca", hearing: .prefer,
                                          anime: true, animeFullCaptions: true)
        let anime = options.applying(to: prefs, isAnime: true)
        let regular = options.applying(to: prefs, isAnime: false)
        let mixed = [sub(6, "fr-CA"), sub(12, "eng"), sub(42, "en", "SDH")]
        check("new anime title uses Japanese with preferred English SDH", TrackSelector.select(
            audio: ordinary, subtitles: mixed, preferences: anime).audio == 34 &&
            TrackSelector.select(audio: ordinary, subtitles: mixed, preferences: anime).subtitle == 42)
        check("different title resumes regional defaults and Off", TrackSelector.select(
            audio: ordinary, subtitles: mixed, preferences: regular).audio == 1 &&
            TrackSelector.select(audio: ordinary, subtitles: mixed, preferences: regular).subtitle == -1)
        check("anime detection requires actual matching metadata or catalog ID",
            ProfileTrackOptions.isAnime(type: "anime", id: "tt123") &&
            ProfileTrackOptions.isAnime(type: "series", id: "kitsu:421") &&
            ProfileTrackOptions.isAnime(type: "series", id: "tt123", metadataID: "tt123", genres: ["ANIME"]) &&
            !ProfileTrackOptions.isAnime(type: "series", id: "tt123", metadataID: "tt124", genres: ["Anime"]) &&
            !ProfileTrackOptions.isAnime(type: "series", id: "tt123", metadataID: "tt123", genres: ["Animation"]) &&
            !ProfileTrackOptions.isAnime(type: "series", id: "mal:"))
        let heardKorean = options.applying(to: prefs, isAnime: true, explicitAudio: ["ko"])
        check("series and session audio keep precedence, the viewer's own languages follow",
              heardKorean.audioLanguages == ["ko"] + anime.audioLanguages && heardKorean.viewerAudioLanguages == anime.audioLanguages)
        // What a series was heard in leads the sound. It does not make that language the viewer's own.
        let captionRows = [sub(6, "en"), MPVTrack(id: 7, type: "sub", title: "Forced", lang: "en", selected: false, forced: true)]
        for (own, heard, tracks, sound, captions, external, name) in [
            (["en"], "ko", ["ko"], 0, 6, true, "a series heard in Korean keeps its English subtitles"),
            (["en"], "ja", ["en", "ja"], 1, 6, true, "the heard language goes on with full subtitles beside a dub"),
            (["en"], "ja", ["en"], 0, 7, false, "the viewer's own language needs no full subtitles"),
            (["en"], "en", ["en", "fr"], 0, 7, false, "the same language as before changes nothing"),
            (["en"], "en", ["de"], nil, 6, true, "a file in another language gets subtitles"),
            (["en", "fr"], "en", ["de", "fr"], 1, 7, false, "without the heard language the viewer's next one plays"),
            (["fr"], "ja", ["de", "fr"], 1, 7, false, "a language heard once does not hide the viewer's only one"),
            (["de"], "en", ["en", "de"], 0, 6, true, "the heard language stays first")
        ] as [([String], String, [String], Int?, Int, Bool, String)] {
            let base = TrackPreferences(audioLanguages: own, subtitleLanguages: ["en"], forcedPolicy: .forced, rejectTerms: ["commentary"])
            let policy = ProfileTrackOptions().applying(to: base, isAnime: false, explicitAudio: [heard])
            let audio = tracks.enumerated().map { MPVTrack(id: $0.offset, type: "audio", title: "", lang: $0.element, selected: $0.offset == 0) }
            let pick = TrackSelector.select(audio: audio, subtitles: captionRows, preferences: policy)
            check(name, pick.audio == sound && pick.subtitle == captions &&
                  TrackSelector.wantsExternalSubtitle(audio: audio, subtitles: [], preferences: policy) == external)
            check(name + ", as before without a heard language", policy.viewerAudioLanguages == own &&
                  ProfileTrackOptions().applying(to: base, isAnime: false) == base)
        }
        let profileA = UUID(), profileB = UUID()
        let saved = try JSONEncoder().encode(options)
        check("profile isolation and invalid storage", ProfileTrackOptions.key(profileA) != ProfileTrackOptions.key(profileB) &&
            ProfileTrackOptions.read(saved) == options &&
            ProfileTrackOptions.read(Data("malformed".utf8)) == ProfileTrackOptions())
        check("no profile preference stored means no change", ProfileTrackOptions().applying(
            to: prefs, isAnime: true) == prefs)
        for file in ["app/SourcesShared/DevicePlaybackMemory.swift", "app/SourcesShared/SettingsBackup.swift"] {
            let source = try String(contentsOfFile: file, encoding: .utf8)
            check("local purge and backup exclude " + file, source.contains(ProfileTrackOptions.prefix))
        }
        let marked = MPVTrack(id: 37, type: "sub", title: "Dialogue", lang: "en", selected: true, hearingImpaired: true)
        let original = MPVTrack(id: 91, type: "audio", title: "Français", lang: "fr", selected: false, original: true)
        var markedPrefs = anime
        markedPrefs.originalAudio = true
        let identified = TrackSelector.select(audio: [ordinary[0], original],
            subtitles: [sub(43, "eng"), marked], preferences: markedPrefs)
        check("backend dispositions remain authoritative and IDs are not ordinals",
              identified.audio == 91 && identified.subtitle == 37)
        check("hidden SDH metadata survives", MPVTrack.presentingPrimarySubtitle(
            [marked], primaryID: 37, visible: false).first?.hearingImpaired == true)
        let external = [sub(12, "en-US", "SDH"), sub(8, "eng-GB", "Forced"), sub(17, "en-GB", "CC"),
                        sub(20, "en-GB", "Plain"), sub(77, "en-GB", "Commentary")]
        for (mode, expected) in [(TrackHearingPreference.prefer, 17), (.avoid, 20), (.auto, 17)] {
            let result = TrackSelector.dialogue(in: external, languages: ["en-GB"], reject: ["commentary", "sdh"],
                                                hearing: mode, metadata: { ($0.lang, $0.title, $0.forced) })
            check("installed dialogue chooses a real eligible row for " + mode.rawValue, result?.id == expected)
        }
        for path in ["app/Sources/PlayerScreen.swift", "app/SourcesTV/TVPlayerView.swift"] {
            let source = try String(contentsOfFile: path, encoding: .utf8)
            check("viewer settings reach load, manual picker and remux in " + path,
                  source.contains("let preferences = playbackTrackPreferences") &&
                  source.contains("preferredLanguages: playbackTrackPreferences.subtitleLanguages") &&
                  source.contains(".initialAudio { playbackTrackPreferences.initialAudioLanguages }"))
            check("late caption decisions revalidate the active media and profile in " + path,
                  source.contains("currentPreferences: { playbackTrackPreferences }") &&
                  source.contains("subtitlePresentationEpoch == epoch, series == seriesSubtitleMemoryKey, addonSubs == inventory"))
            check("community consent and title still gate the inventory in " + path,
                  source.contains("MoatConsent.contributeAndConsume && VortXSyncManager.shared.isSignedIn") &&
                  source.contains("let pooledPick = TrackSelector.preferredSubtitle(in: availablePool"))
        }
        check("absent anime tracks fall back through the ordinary profile first",
              anime.audioLanguages.prefix(2) == ["ja", "en-us"] && anime.subtitleLanguages.prefix(2) == ["en", "fr-ca"])
        check("base episode audio keeps the profile variant when the language agrees",
              options.applying(to: prefs, isAnime: false, explicitAudio: ["eng"]).audioLanguages.first == "en-us")
        check("explicit script cannot be reversed by an inherited generic tag",
              ProfileTrackOptions(captions: "zh-hant").applying(
                to: TrackPreferences(audioLanguages: ["en"], subtitleLanguages: ["zh", "en"],
                                     forcedPolicy: .always, rejectTerms: []), isAnime: false).subtitleLanguages == ["zh-hant", "en"])
        check("known alias regions remain precise in recovery labels",
              TrackLanguage.resolve("por", title: "Português (Brasil) | AAC 2ch")?.code == "pt-br")
        for path in ["app/SourcesiOS/iOSDetailView.swift", "app/SourcesiOS/iOSNextEpisodePreparer.swift"] {
            let source = try String(contentsOfFile: path, encoding: .utf8)
            check("initial and prepared remux use the same preferences in " + path,
                  source.components(separatedBy: "AVPlayerEngineController.prepareRemuxTransport(").count ==
                  source.components(separatedBy: "initialAudioLanguages: PlayerAutomaticCaptionChoice.preparedAudio(").count)
        }
        let followOriginal = ProfileTrackOptions(captions: "original")
        let originalPolicy = followOriginal.applying(to: prefs, isAnime: false,
            originalLanguage: TrackSelector.originalLanguage(in: [ordinary[0], original]))
        check("original caption language is identified from explicit evidence", originalPolicy.subtitleLanguages.first == "fr")
        check("ambiguous original language falls back without guessing",
              TrackSelector.originalLanguage(in: [ordinary[1], original]) == nil &&
              followOriginal.applying(to: prefs, isAnime: false).subtitleLanguages == prefs.subtitleLanguages)
        check("nonmatching labels never imply original", TrackSelector.originalLanguage(
            in: [audio(14, "fr", "Original.Soundtrack.mkv"), audio(2, "en", "Dub")]) == nil)
        check("negated hearing labels never count as a positive marker",
              ["non-SDH", "CC off", "Not hearing-impaired", "No CC", "SDH-free"].allSatisfy {
                  !TrackHearingPreference.isMarked($0)
              } && TrackHearingPreference.isMarked("Spanish [CC]") && TrackHearingPreference.isMarked("Hearing impaired"))
        check("only valid anime identifiers opt in",
              !ProfileTrackOptions.isAnime(type: "series", id: ":mal:9") &&
              !ProfileTrackOptions.isAnime(type: "series", id: "mal::9"))
        let unmarked = [sub(8, "en", "Non-SDH"), sub(4, "en", "SDH")]
        check("prefer skips a negated label without rejecting it when avoiding SDH",
              TrackSelector.preferredSelectableSubtitle(in: unmarked, language: "en", rejectTerms: ["sdh"], hearing: .prefer)?.id == 4 &&
              TrackSelector.preferredSelectableSubtitle(in: unmarked.reversed(), language: "en", rejectTerms: ["sdh"], hearing: .avoid)?.id == 8)
        for path in ["app/Sources/PlayerScreen.swift", "app/SourcesTV/TVPlayerView.swift"] {
            let source = try String(contentsOfFile: path, encoding: .utf8)
            check("the shortcut ranks alternatives before toggling off in " + path,
                  source.contains("TrackSelector.subtitleShortcut(") && !source.contains("TrackSelector.matches(activeLanguage, language)"))
        }
        let british = sub(691, "eng", "British English")
        func shortcut(_ active: String?, _ embedded: MPVTrack?, addon: String? = nil,
                      sibling: String? = nil, pooled: String? = nil, preferAddon: Bool = false) -> TrackSelector.SubtitleShortcut? {
            TrackSelector.subtitleShortcut(for: "en-GB", active: active, loaded: embedded,
                                           addon: addon, sibling: sibling, pooled: pooled, preferAddon: preferAddon)
        }
        check("shortcut upgrades the active variant and turns it off on a second press",
              shortcut("en-US", british) == .loaded && shortcut("en-GB", british) == .off)
        check("shortcut turns off a fallback when a better match is missing",
              shortcut("eng", sub(10, "en-US")) == .off && shortcut("en-US", nil) == .off)
        check("shortcut respects eligible exact subtitles across sources",
              shortcut("en-US", sub(9, "en"), addon: "eng-GB") == .addon &&
              shortcut("en-US", nil, sibling: "en-GB") == .sibling &&
              shortcut("en-US", nil, pooled: "eng_GB") == .pooled &&
              shortcut(nil, british, addon: "en-GB", preferAddon: true) == .addon &&
              shortcut(nil, british, addon: "en-GB") == .loaded && shortcut("fr", nil) == nil)
        check("the selected label retains its trusted regional identity",
              TrackSelector.primarySubtitleLanguage(in: [british], primaryID: 691) == "en-gb")
        var discovery = TrackSelector.Inventory<Int>()
        var preferences = prefs
        preferences.audioLanguages = ["pt-BR"]
        preferences.subtitleLanguages = ["en-GB"]
        preferences.forcedPolicy = .always
        func publish(_ first: Bool, _ audioList: [MPVTrack], _ captions: [MPVTrack], owner: Int = 1,
                     protectAudio: Bool = false, protectCaptions: Bool = false) -> (Int?, Int?) {
            let changes = discovery.publish(owner: owner, first: first, audio: audioList, subtitles: captions,
                                            protectAudio: protectAudio, protectSubtitles: protectCaptions)
            let next = TrackSelector.select(audio: audioList, subtitles: captions, preferences: preferences)
            return (changes.audio ? next.audio : nil, changes.subtitles ? next.subtitle : nil)
        }
        let uk = sub(765, "en-GB")
        let firstDub = [audio(412, "pt-PT", selected: true)]
        let dubs = [firstDub[0], audio(798, "pob")]
        let echoed = [audio(412, "pt-PT"), audio(798, "pob", selected: true)]
        check("the initial pass owns automatic decisions",
              publish(true, firstDub, []) == (nil, nil))
        check("an audio publication does not consume a later caption choice",
              publish(false, firstDub, [sub(43, "en-US")]) == (nil, 43))
        check("late variants upgrade both real tracks",
              publish(false, dubs, [sub(43, "en-US"), uk]) == (798, 765))
        check("selection echoes and order changes cannot reissue automatic setters",
              publish(false, echoed.reversed(), [uk, sub(43, "en-US")]) == (nil, nil))
        check("a manual audio or secondary caption survives a changed inventory",
              publish(false, firstDub, [sub(910, "en-GB")], protectAudio: true,
                      protectCaptions: true) == (nil, nil))
        check("a new load never borrows the prior inventory",
              publish(false, [], [uk], owner: 2) == (nil, nil))
        check("a later audio list revisits foreign-language caption policy",
              publish(false, dubs, [uk], owner: 2) == (798, 765))
        let attached = MPVTrack(id: 572, type: "sub", title: "Attached", lang: "en-GB", selected: true,
                                isAddedSubtitle: true)
        check("an attached file is never replaced on a later publication",
              publish(false, dubs, [attached, uk], owner: 2) == (nil, nil))
        for path in ["app/Sources/PlayerScreen.swift", "app/SourcesTV/TVPlayerView.swift"] {
            let source = try String(contentsOfFile: path, encoding: .utf8)
            check("late choices use the same owned and playable rows in " + path,
                  source.contains("automaticInventory.publish(owner:") &&
                  !source.contains("pendingSubtitleReapply != nil || autoAddonSubTried ||") &&
                  source.contains("!addedSubURLs.isEmpty || !addedPooledIDs.isEmpty ||") &&
                  source.contains("player.secondarySubtitleID >= 0") &&
                  source.contains("issuedAudio?.belongs(to:") &&
                  source.contains("updateDiscoveredTracks(loadToken)"))
        }
        let local = [NetworkShareSubtitle(url: URL(fileURLWithPath: "/main"), label: "Dialogue", language: "en-gb"),
                     NetworkShareSubtitle(url: URL(fileURLWithPath: "/cc"), label: "CC", language: "eng-gb", role: "sdh")]
        preferences.hearing = .prefer
        check("the manual share shortcut chooses a marked exact sibling when preferred",
              NetworkShareCaptionSelection.preferred(local, preferences: preferences) == local[1])
        preferences.hearing = .avoid
        check("avoid keeps the only marked sibling and never reads an ambiguous or oversized listing",
              NetworkShareCaptionSelection.preferred(local, preferences: preferences) == local[0] &&
              NetworkShareCaptionSelection.preferred([local[1]], preferences: preferences) == local[1] &&
              NetworkShareCaptionSelection.preferred([local[0], local[0]], preferences: preferences) == nil &&
              NetworkShareCaptionSelection.preferred(Array(repeating: local[1], count: 16) + [local[0]],
                                                       preferences: preferences) == nil)
        for file in ["app/Sources/PlayerScreen.swift", "app/SourcesTV/TVPlayerView.swift"] {
            let source = try String(contentsOfFile: file, encoding: .utf8)
            check("early series admission seeds discovery on " + file,
                  source.contains("updateDiscoveredTracks(coordinator.player?.activeLoadToken)"))
        }
        let signs = TrackPreferences(audioLanguages: ["en"], subtitleLanguages: ["zh-Hant", "en"],
                                     forcedPolicy: .forced, rejectTerms: [])
        func forcedChoice(_ tracks: [MPVTrack]) -> Int? {
            TrackSelector.select(audio: [audio(18, "eng")], subtitles: tracks, preferences: signs).subtitle
        }
        let incompatible = sub(893, "zh-Hans", "Signs", forced: true)
        check("unreadable forced signs cannot replace a readable title-only fallback",
              forcedChoice([incompatible, sub(503, "eng", "Forced")]) == 503)
        check("a lone conflicting forced script is never selected",
              forcedChoice([incompatible]) == -1)
        check("an ordinary unknown or foreign forced track is still eligible",
              forcedChoice([sub(48, "und", forced: true)]) == 48 && forcedChoice([sub(4, "de", forced: true)]) == 4)
        if failed > 0 { print("\(failed) FAILED"); exit(1) }
    }
}
