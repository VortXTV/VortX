// Source-contract tests for native server lifecycle wiring and executable policy tests for shared Apple
// same-source remount selection retention. Run with: bash scripts/test-apple-playback-recovery.sh

import Foundation

@MainActor private var failures = 0

@MainActor
private func check(_ name: String, _ condition: @autoclosure () -> Bool) {
    if condition() {
        print("PASS  \(name)")
    } else {
        failures += 1
        print("FAIL  \(name)")
    }
}

private func sourceContainsInOrder(_ source: String, _ needles: [String]) -> Bool {
    var cursor = source.startIndex
    for needle in needles {
        guard let range = source.range(of: needle, range: cursor..<source.endIndex) else { return false }
        cursor = range.upperBound
    }
    return true
}

/// The recovery runner supplies publish() from the production PlayerScreen track-list callback.
struct AirPlayTrackOrder {
    var appliedAutoTracks = false
    var pendingAdvance: Bool?
    var pendingAudioReapply: PlayerRecoveryAudioChoice?
    var pendingSubtitleReapply: SubtitleChoice? = .embedded(lang: "en", title: "English")
    var audioTracks: [MPVTrack] = []
    var subtitleTracks: [MPVTrack] = []
    var automaticPasses = 0
    var selected: [Int] = []

    mutating func autoSelectTracks(applyAutomaticSelections: Bool) {
        if applyAutomaticSelections { automaticPasses += 1 }
        if let pendingAudioReapply, case .reapply = AppleTrackRecoveryPolicy.audioAction(
            choice: pendingAudioReapply, tracks: audioTracks, automaticID: nil) {
            self.pendingAudioReapply = nil
        }
        if let pendingSubtitleReapply, case let .selectEmbedded(id) = AppleTrackRecoveryPolicy.subtitleAction(
            choice: pendingSubtitleReapply, tracks: subtitleTracks, pooledChoiceAvailable: false) {
            self.pendingSubtitleReapply = nil
            selected.append(id)
        }
    }
}

@main
private enum NativeServerAndTVAudioRecoveryTests {
    @MainActor
    static func main() {
        // Node's listener-rebind state machine and preload have been retired with that runtime.
        // Inspect the replacement lifecycle wiring; do not fabricate a second server implementation.
        guard let facade = try? String(contentsOfFile: "app/Sources/NodeServer.swift", encoding: .utf8),
              let native = try? String(contentsOfFile: "app/SourcesShared/VortxNativeServer.swift", encoding: .utf8) else {
            failures += 1
            print("FAIL  native server lifecycle source contract readable")
            finish()
            return
        }
        check("platform facade starts only the native in-process server",
              facade.contains("VortxNativeServer.startIfNeeded()")
              && !facade.contains("node_start(") && !facade.contains("import NodeMobile"))
        check("server ABI remains gated to server-inclusive targets", native.contains("#if VORTX_ENGINE_SERVER"))
        check(
            "native startup serializes ownership and publishes the actual bound port",
            sourceContainsInOrder(native, [
                "static func startIfNeeded()",
                "queue.async {",
                "guard handle == nil else { return }",
                "vortx_server_start($0)",
                "handle = h",
                "let port = Int(vortx_server_port(h))",
                "publish(port: port, baseURL: base)"
            ]))
        check(
            "native shutdown retires handle and address before consuming the server",
            sourceContainsInOrder(native, [
                "private static func stopOnQueue()",
                "guard let h = handle else { return }",
                "handle = nil",
                "publish(port: nil, baseURL: nil)",
                "vortx_server_stop(h)"
            ]))
        check(
            "native background stop enters the lifecycle FIFO immediately",
            sourceContainsInOrder(native, [
                "static func stopOnBackground()",
                "queue.async { stopOnQueue() }"
            ]))

        let manualAudio = PlayerRecoveryAudioChoice(language: " EN ", title: "Main Mix")
        let audioTracks = [MPVTrack(id: 8, type: "audio", title: "main mix", lang: "en", selected: false)]
        let subtitleTracks = [MPVTrack(id: 17, type: "sub", title: "English", lang: "en", selected: false)]
        var split = AirPlayTrackOrder(pendingAudioReapply: manualAudio, audioTracks: audioTracks)
        split.publish()
        check("audio-first publication consumes only audio", split.pendingAudioReapply == nil &&
            split.pendingSubtitleReapply != nil && split.automaticPasses == 1)
        var fallback = split
        split.subtitleTracks = subtitleTracks
        split.publish()
        split.publish()
        check("delayed AVPlayer subtitles restore once without replaying defaults",
              split.selected == [17] && split.pendingSubtitleReapply == nil && split.automaticPasses == 1)
        // On demotion the replacement inherits the completed first pass and only the queued caption.
        fallback.audioTracks = []
        fallback.publish()
        fallback.subtitleTracks = [MPVTrack(id: 41, type: "sub", title: "English", lang: "en", selected: false)]
        fallback.publish()
        fallback.publish()
        check("mpv fallback restores the queued subtitle with its new track ID and no audio retry",
              fallback.selected == [41] && fallback.pendingAudioReapply == nil &&
              fallback.pendingSubtitleReapply == nil && fallback.automaticPasses == 1)
        check("audio-first staged arrival retains pending embedded subtitle", AppleTrackRecoveryPolicy.subtitleAction(
            choice: .embedded(lang: "en", title: "English"), tracks: [], pooledChoiceAvailable: false) == .retain)
        check("audio-first staged arrival restores manual audio", AppleTrackRecoveryPolicy.audioAction(
            choice: manualAudio, tracks: audioTracks, automaticID: nil) == .reapply(8))
        check("later subtitle arrival restores exact embedded selection", AppleTrackRecoveryPolicy.subtitleAction(
            choice: .embedded(lang: "en", title: "English"), tracks: subtitleTracks, pooledChoiceAvailable: false) == .selectEmbedded(17))
        let personal = MPVTrack(id: 2, type: "sub", title: "English", lang: "en", selected: false,
                                isAddedSubtitle: true)
        check("an added file with the right title cannot satisfy embedded recovery",
              AppleTrackRecoveryPolicy.subtitleAction(choice: .embedded(lang: "en", title: "English"),
                  tracks: [personal], pooledChoiceAvailable: false) == .retain)
        check("the real embedded row wins even when a matching personal file appeared first",
              AppleTrackRecoveryPolicy.subtitleAction(choice: .embedded(lang: "en", title: "English"),
                  tracks: [personal] + subtitleTracks, pooledChoiceAvailable: false) == .selectEmbedded(17))
        check("subtitle-first staged arrival retains pending manual audio", AppleTrackRecoveryPolicy.audioAction(
            choice: manualAudio, tracks: [], automaticID: nil) == .retain)
        check("subtitle-first staged arrival restores subtitle", AppleTrackRecoveryPolicy.subtitleAction(
            choice: .embedded(lang: "en", title: "English"), tracks: subtitleTracks, pooledChoiceAvailable: false) == .selectEmbedded(17))
        check("later audio arrival restores exact manual audio", AppleTrackRecoveryPolicy.audioAction(
            choice: manualAudio, tracks: audioTracks, automaticID: nil) == .reapply(8))
        let regional = [MPVTrack(id: 21, type: "sub", title: "Dialogue", lang: "pt-PT", selected: false),
                        MPVTrack(id: 37, type: "sub", title: "Dialogue", lang: "por_BR", selected: false)]
        check("embedded recovery rematches aliases with the same region and a fresh ID",
              AppleTrackRecoveryPolicy.subtitleAction(choice: .embedded(lang: "pob", title: "Dialogue"),
                  tracks: regional, pooledChoiceAvailable: false) == .selectEmbedded(37))
        check("an incompatible regional subtitle is not an exact recovery match",
              AppleTrackRecoveryPolicy.subtitleAction(choice: .embedded(lang: "pob", title: "Dialogue"),
                  tracks: [regional[0]], pooledChoiceAvailable: false) == .retain)
        let mixes = regional.map { MPVTrack(id: $0.id, type: "audio", title: "Main", lang: $0.lang, selected: false) }
        check("manual recovery distinguishes a Brazilian alias from a Portugal dub",
              AppleTrackRecoveryPolicy.audioAction(choice: .init(language: "pob", title: "Main"),
                  tracks: mixes, automaticID: nil) == .reapply(37))
        check("manual subtitle Off is actionable before track discovery", AppleTrackRecoveryPolicy.subtitleAction(
            choice: .off, tracks: [], pooledChoiceAvailable: false) == .applyImmediately)
        check("manual external subtitle is actionable before track discovery", AppleTrackRecoveryPolicy.subtitleAction(
            choice: .external(url: "https://example.invalid/sub.vtt", title: "English", lang: "en"), tracks: [], pooledChoiceAvailable: false) == .applyImmediately)
        check("manual pool choice is retained before pool arrival", AppleTrackRecoveryPolicy.subtitleAction(
            choice: .pooled(id: 42), tracks: [], pooledChoiceAvailable: false) == .retain)
        check("later pool arrival makes manual choice actionable", AppleTrackRecoveryPolicy.subtitleAction(
            choice: .pooled(id: 42), tracks: [], pooledChoiceAvailable: true) == .applyImmediately)

        let special = PlayerRecoveryAudioChoice(language: "en", title: "Director commentary")
        let commentary = MPVTrack(id: 99, type: "audio", title: "Director Commentary", lang: "en", selected: false)
        let picked = AppleTrackRecoveryPolicy.EpisodeMix(series: "show", track: commentary)
        let newRow = MPVTrack(id: 34, type: "audio", title: commentary.title, lang: "eng", selected: false)
        let mix = picked?.matchingChoice(series: "show", desired: "en", tracks: audioTracks + [newRow])
        check("manual next-episode mix restores the physical row on its own load",
              mix == .init(language: "en", title: commentary.title)
                && AppleTrackRecoveryPolicy.admissionAudio(desired: "en", tracks: audioTracks + [newRow],
                    pending: mix) == .init(id: newRow.id, restoredID: newRow.id))
        check("a missing manual mix does not reject a playable next episode or override a new language",
              picked?.matchingChoice(series: "show", desired: "en", tracks: audioTracks) == nil &&
              picked?.matchingChoice(series: "show", desired: "ja", tracks: [newRow]) == nil)
        check("a manual mix is confined to its originating series",
              picked?.matchingChoice(series: "other", desired: "en", tracks: [newRow]) == nil &&
              AppleTrackRecoveryPolicy.EpisodeMix(series: nil, track: commentary) == nil)
        let main = MPVTrack(id: 45, type: "audio", title: "Main mix", lang: "en", selected: true)
        let dub = MPVTrack(id: 46, type: "audio", title: "Dub", lang: "ja", selected: false)
        let english = PlayerRecoveryAudioChoice(language: "eng", title: "Original")
        var retry = AirPlayTrackOrder(audioTracks: [main])
        check("same-episode recovery still captures the selected mix on both hosts",
              retry.captureTouchAudio() == retry.captureTVAudio() && retry.captureTVAudio() != nil)
        retry.pendingAdvance = true
        check("retry before a new episode's first frame ignores the outgoing mix on touch and Mac",
              retry.captureTouchAudio() == nil)
        check("retry before a new episode's first frame ignores the outgoing mix on TV",
              retry.captureTVAudio() == nil)
        retry.pendingAudioReapply = english
        check("both hosts keep an incoming mix already requested before the retry",
              retry.captureTouchAudio() == english && retry.captureTVAudio() == english)
        check("cross-engine ISO conversion preserves explicit commentary", AppleTrackRecoveryPolicy.audioAction(
            choice: .init(language: "eng", title: "Director commentary"),
            tracks: [commentary, main], automaticID: main.id) == .reapply(commentary.id))
        check("container code and regionless / two-letter tag represent the same mix", AppleTrackRecoveryPolicy.audioAction(
            choice: english, tracks: [main, dub], automaticID: dub.id) == .reapply(main.id))
        let british = MPVTrack(id: 47, type: "audio", title: main.title, lang: "en-GB", selected: false)
        let american = MPVTrack(id: 48, type: "audio", title: main.title, lang: "en-US", selected: false)
        check("an explicit region wins across containers", AppleTrackRecoveryPolicy.audioAction(
            choice: .init(language: "eng_US", title: main.title),
            tracks: [british, american], automaticID: british.id) == .reapply(american.id))
        check("two ambiguous regions cannot fall back to an unrelated automatic pick", AppleTrackRecoveryPolicy.audioAction(
            choice: english, tracks: [british, american, dub], automaticID: dub.id) == .retain)
        check("admission never reselects commentary over an already restored main mix",
              AppleTrackRecoveryPolicy.admissionAudio(
                desired: "eng", tracks: [commentary, main], pending: nil) == .init())
        check("admission restores an explicit commentary before any ordinary same-language mix",
              AppleTrackRecoveryPolicy.admissionAudio(
                desired: "eng", tracks: [main, commentary], pending: special) == .init(id: commentary.id, restoredID: commentary.id))
        check("admission does not install another mix while waiting for commentary",
              AppleTrackRecoveryPolicy.admissionAudio(
                desired: "en", tracks: [british], pending: special).waitingForMix)
        check("admission does not guess between regional variants of a pending manual pick",
              AppleTrackRecoveryPolicy.admissionAudio(
                desired: "en", tracks: [american, british], pending: english).waitingForMix)
        for name in ["", "Main mix"] {
            let pick = PlayerRecoveryAudioChoice(language: "eng", title: name)
            let a = MPVTrack(id: 49, type: "audio", title: name, lang: "en", selected: false)
            let b = MPVTrack(id: 50, type: "audio", title: name, lang: "eng", selected: true)
            check("two ordinary tracks named '\(name)' retain the one playing",
                  AppleTrackRecoveryPolicy.admissionAudio(desired: "en", tracks: [a, b], pending: pick)
                    == .init(restoredID: b.id))
            let c = MPVTrack(id: 51, type: "audio", title: name, lang: "en", selected: false)
            check("two inactive tracks named '\(name)' can be recovered without taking commentary",
                  AppleTrackRecoveryPolicy.admissionAudio(desired: "en", tracks: [commentary, a, c], pending: pick)
                    == .init(id: a.id, restoredID: a.id))
        }
        check("after the mix grace period, use an ordinary track in the heard language",
              AppleTrackRecoveryPolicy.admissionAudio(
                desired: "en", tracks: [commentary, american, british], pending: english, mixWaitElapsed: true)
                == .init(id: american.id, restoredID: american.id))
        check("the mix deadline preserves a request for commentary",
              AppleTrackRecoveryPolicy.admissionAudio(
                desired: "en", tracks: [american, british], pending: special, mixWaitElapsed: true).waitingForMix)
        let selectedDub = MPVTrack(id: 66, type: "audio", title: "Dub", lang: "ja", selected: true)
        let extra = MPVTrack(id: 67, type: "audio", title: "Commentary", lang: "ja", selected: true)
        let otherDub = MPVTrack(id: 68, type: "audio", title: "Main", lang: "ja", selected: false)
        let remembered = PlayerRecoveryAudioChoice(language: "jpn", title: "Dub")
        let specialDub = PlayerRecoveryAudioChoice(language: "ja", title: "Commentary")
        check("on remount a previously admitted main language keeps its saved track",
              AppleTrackRecoveryPolicy.admissionAudio(desired: "en", tracks: [selectedDub],
                pending: remembered, allowOtherMain: true) == .init(restoredID: selectedDub.id, otherMain: true))
        check("request the saved main mix on its new physical track",
              AppleTrackRecoveryPolicy.admissionAudio(desired: "en", tracks: [extra, otherDub],
                pending: remembered, allowOtherMain: true)
                == .init(id: otherDub.id, restoredID: otherDub.id, otherMain: true))
        check("recovery keeps the other main even when its id was issued before the gate",
              AppleTrackRecoveryPolicy.admissionAudio(desired: "en", tracks: [selectedDub],
                pending: nil, issuedID: selectedDub.id, allowOtherMain: true) == .init(otherMain: true))
        check("a stale issued id, commentary request or missing ownership cannot authorize fallback",
              AppleTrackRecoveryPolicy.admissionAudio(desired: "en", tracks: [selectedDub],
                pending: nil, issuedID: 77, allowOtherMain: true) == .init() &&
              AppleTrackRecoveryPolicy.admissionAudio(desired: "en", tracks: [extra, otherDub],
                pending: specialDub, allowOtherMain: true) == .init() &&
              AppleTrackRecoveryPolicy.admissionAudio(desired: "en", tracks: [selectedDub],
                pending: remembered) == .init())
        check("use an already playing main track only when authorized",
              AppleTrackRecoveryPolicy.admissionAudio(desired: "en", tracks: [selectedDub],
                pending: nil, allowOtherMain: true) == .init(otherMain: true) &&
              AppleTrackRecoveryPolicy.admissionAudio(desired: "en", tracks: [selectedDub],
                pending: nil) == .init())
        check("the foreign commentary is never a last-resort main",
              AppleTrackRecoveryPolicy.admissionAudio(desired: "en", tracks: [extra],
                pending: nil, allowOtherMain: true) == .init() &&
              AppleTrackRecoveryPolicy.admissionAudio(desired: "en", tracks: [extra, otherDub],
                pending: nil, allowOtherMain: true) == .init(id: otherDub.id, otherMain: true))
        check("the requested mix and a real English track always win",
              AppleTrackRecoveryPolicy.admissionAudio(desired: "en", tracks: [selectedDub],
                pending: english, allowOtherMain: true) == .init() &&
              AppleTrackRecoveryPolicy.admissionAudio(desired: "en", tracks: [selectedDub, british],
                pending: nil, allowOtherMain: true).id == british.id)
        check("a pending English selection cannot silently accept the Japanese default",
              AppleTrackRecoveryPolicy.admissionAudio(
                desired: "en", tracks: [selectedDub, american, british], pending: english).waitingForMix)
        check("an already restored track clears the pending intent without issuing a new select",
              AppleTrackRecoveryPolicy.admissionAudio(
                desired: "en", tracks: [commentary, main], pending: english) == .init(restoredID: main.id))
        // AVKit may still report the previous selection for several callbacks.
        let inventory = [selectedDub, british, commentary]
        let restored = AppleTrackRecoveryPolicy.audioAction(choice: special, tracks: inventory, automaticID: british.id)
        let ticket = AppleTrackRecoveryPolicy.IssuedAudio(owner: 9, track: commentary)
        check("a manual choice protects its load even while its row temporarily disappears",
              ticket?.belongs(to: 9) == true && ticket?.belongs(to: 10) == false)
        check("a track-list issue survives first-frame admission while AVKit is unsettled",
              restored == .reapply(commentary.id)
                && AppleTrackRecoveryPolicy.admissionAudio(
                    desired: "en", tracks: inventory, pending: nil,
                    issuedID: ticket?.currentID(owner: 9, tracks: inventory)).id == nil)
        let firstFrame = AppleTrackRecoveryPolicy.admissionAudio(
            desired: "en", tracks: inventory, pending: special)
        let earlyTicket = AppleTrackRecoveryPolicy.IssuedAudio(
            owner: 9, track: inventory.first { $0.id == firstFrame.restoredID })
        check("first-frame restoration prevents a later automatic pick without altering observed selection",
              earlyTicket?.currentID(owner: 9, tracks: inventory) == commentary.id && !commentary.selected)
        check("issued track IDs cannot cross a new load or a relabelled physical row",
              ticket?.currentID(owner: 10, tracks: inventory) == nil
                && ticket?.currentID(owner: 9, tracks: [
                    MPVTrack(id: commentary.id, type: "audio", title: "Main", lang: "en", selected: false)
                ]) == nil)
        check("an issued track cannot bypass a different episode language",
              AppleTrackRecoveryPolicy.admissionAudio(
                desired: "en", tracks: inventory, pending: nil, issuedID: selectedDub.id).id == british.id)
        check("missing commentary waits even if a default exists", AppleTrackRecoveryPolicy.audioAction(
            choice: special, tracks: audioTracks, automaticID: 8) == .retain)
        check("late commentary receives the new physical id", AppleTrackRecoveryPolicy.audioAction(
            choice: special, tracks: audioTracks + [commentary], automaticID: 8) == .reapply(99))
        check("never substitute a lone special track for missing main audio", AppleTrackRecoveryPolicy.audioAction(
            choice: manualAudio, tracks: [commentary], automaticID: 99) == .retain)
        check("ordinary automatic selection still applies to a missing language", AppleTrackRecoveryPolicy.audioAction(
            choice: .init(language: "es", title: "Dub"), tracks: audioTracks, automaticID: 8) == .automatic(8))
        for path in ["app/Sources/PlayerScreen.swift", "app/SourcesTV/TVPlayerView.swift"] {
            let code = (try? String(contentsOfFile: path, encoding: .utf8)) ?? ""
            check("first frame preserves manual same-language choices on \(path)",
                  code.contains("AppleTrackRecoveryPolicy.admissionAudio(")
                    && code.contains("desired: desired, tracks: tracks, pending: pendingAudioReapply")
                    && code.contains("languages: admission.waitingForMix ? [] : tracks.map")
                    && code.contains("if let id = admission.restoredID {"))
            check("a first-frame issue survives the next automatic selection pass on \(path)",
                  code.contains("issuedAudio?.currentID(owner: coordinator.player?.activeLoadToken, tracks: audioTracks) == nil"))
            check("a newer manual choice cancels pending recovery before selecting on \(path)",
                  sourceContainsInOrder(code, ["groupedTrackRows(audioTracks) { id in",
                       "viewer == playbackMutationTarget", "viewer.stillOwnsCurrentContext(core: core)",
                       "coordinator.player?.activeLoadToken == owner", "coordinator.player?.audioAndSubtitleTracks().audio",
                       "$0.lang == row.lang && $0.title == row.title",
                       "pendingAudioReapply = nil", "pendingAutomaticAudioLanguage = nil",
                       "coordinator.player?.setAudioTrack(id)", "rememberSeriesAudio(track.lang, explicit: true)"]))
            check("staged audio publication retries a retained choice on \(path)",
                  code.contains("firstAutomaticTrackPass || pendingAudioReapply != nil || pendingSubtitleReapply != nil"))
        }

        let tvSourcePath = "app/SourcesTV/TVPlayerView.swift"
        if let tv = try? String(contentsOfFile: tvSourcePath, encoding: .utf8) {
            check("a paired phone and the track picker commit through the same checked TV audio action",
                  sourceContainsInOrder(tv, ["groupedTrackRows(audioTracks) { id in",
                    "selectPlaybackAudio(id, offered: offered, owner: owner, viewer: viewer)",
                    "private func selectPlaybackAudio(", "coordinator.player?.activeLoadToken == owner",
                    "issuedAudio = .init(owner: owner, track: track)", "pendingAudioReapply = nil",
                    "pendingAutomaticAudioLanguage = nil", "coordinator.player?.setAudioTrack(id)",
                    "private func watchPartyPhoneTV()", "let audioOwner = player.activeLoadToken",
                    "guard audioTracks == tracks.audio", "return selectPlaybackAudio(id, offered: tracks.audio, owner: audioOwner, viewer: viewer)"]))
        }
        guard let tvSource = try? String(contentsOfFile: tvSourcePath, encoding: .utf8),
              let start = tvSource.range(of: "private func healLoopbackMountOnForeground"),
              let end = tvSource.range(of: "private func recoverFromStall", range: start.upperBound..<tvSource.endIndex) else {
            failures += 1
            print("FAIL  tvOS loopback remount source contract readable")
            finish()
            return
        }
        let remount = String(tvSource[start.lowerBound..<end.lowerBound])
        check(
            "tvOS remount snapshots manual audio before resetting track selection",
            sourceContainsInOrder(remount, [
                "pendingAudioReapply = captureSelectedAudioChoice()",
                "pendingSubtitleReapply = userPickedSubtitle ? captureSubtitleChoice() : nil",
                "appliedResume = false; appliedAutoTracks = false"
            ]))
        check(
            "rejected tvOS remount clears both snapshots because the old mount survives",
            sourceContainsInOrder(remount, [
                "pendingAudioReapply = nil",
                "pendingSubtitleReapply = nil",
                "return"
            ]))
        finish()
    }

    @MainActor
    private static func finish() {
        print("")
        if failures == 0 { print("ALL PASS") }
        else { print("\(failures) FAILED"); exit(1) }
    }
}
