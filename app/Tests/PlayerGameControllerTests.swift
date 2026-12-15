import Foundation

// Executable contract for how the Apple TV, iPhone, iPad and Mac players use a game controller
// (app/Sources/Player/PlayerGameController.swift): which player command runs each action of the shared controller
// table, how X, Y and Select move between the panels they open, how Apple TV drops the remote copy of a pad's
// Menu or Options press, and the Settings words. Pure Foundation: no player, view, controller, device or network.
// Run by scripts/test-player-game-controller.sh.

@MainActor private var checks = 0
@MainActor private var failures = 0

@MainActor private func check(_ name: String, _ condition: @autoclosure () -> Bool) {
    checks += 1
    if !condition() {
        failures += 1
        print("FAIL  \(name)")
    }
}

@MainActor private func group(_ name: String, _ body: () -> Void) {
    let before = failures
    body()
    print(failures == before ? "PASS  \(name)" : "FAIL  \(name) (\(failures - before) failed checks)")
}

private func event(_ button: ControllerButton, multiplier: Int = 1, isRepeat: Bool = false) -> ControllerInputEvent {
    let action = ControllerActionTable.action(for: button, in: .player)!
    return ControllerInputEvent(atMs: 0, action: action, button: button, multiplier: multiplier, isRepeat: isRepeat)
}

private func command(_ button: ControllerButton, on platform: ControllerPlatform, multiplier: Int = 1) -> PlayerControllerCommand {
    PlayerControllerCommand.command(for: event(button, multiplier: multiplier), on: platform)
}

@main enum PlayerGameControllerTests {
    @MainActor static func main() {
        group("the buttons every Apple player shares run the player's own commands") {
            for platform in [ControllerPlatform.appleTV, .apple] {
                check("\(platform) Start plays or pauses", command(.start, on: platform) == .keyboard(.playPause))
                check("\(platform) LT skips back one step", command(.l2, on: platform) == .skip(steps: -1))
                check("\(platform) RT skips forward one step", command(.r2, on: platform) == .skip(steps: 1))
                check("\(platform) LB goes back a chapter or episode", command(.l1, on: platform) == .shoulder(.previous))
                check("\(platform) RB goes on a chapter or episode", command(.r1, on: platform) == .shoulder(.next))
                check("\(platform) X opens subtitles and audio", command(.x, on: platform) == .panel(.tracks))
                check("\(platform) Y opens sources", command(.y, on: platform) == .panel(.sources))
            }
        }

        group("a held trigger skips the steps the table adds up, never fewer than one") {
            check("held back", command(.l2, on: .appleTV, multiplier: 6) == .skip(steps: -6))
            check("held forward", command(.r2, on: .apple, multiplier: 12) == .skip(steps: 12))
            check("a broken multiplier still skips once", command(.r2, on: .apple, multiplier: 0) == .skip(steps: 1))
        }

        group("Select shows playback info: over the picture on Apple TV, as a panel elsewhere") {
            check("Apple TV", command(.select, on: .appleTV) == .keyboard(.playbackInfo))
            check("iPhone, iPad and Mac", command(.select, on: .apple) == .panel(.info))
        }

        group("Apple TV leaves A, B and the D-pad to the focus engine, which already sends them as remote presses") {
            for button in [ControllerButton.a, .b, .up, .down, .left, .right] {
                check("Apple TV \(button)", command(button, on: .appleTV) == PlayerControllerCommand.none)
            }
        }

        group("on iPhone, iPad and Mac A, B and the D-pad do what Space, Escape and the arrow keys do") {
            check("A plays or pauses", command(.a, on: .apple) == .keyboard(.playPause))
            check("B goes back", command(.b, on: .apple) == .keyboard(.back))
            check("Left skips back", command(.left, on: .apple) == .keyboard(.seekBackward))
            check("Right skips forward", command(.right, on: .apple) == .keyboard(.seekForward))
            check("Up turns the volume up", command(.up, on: .apple) == .keyboard(.volumeUp))
            check("Down turns the volume down", command(.down, on: .apple) == .keyboard(.volumeDown))
        }

        group("every action in the player has a command on iPhone, iPad and Mac") {
            for button in ControllerButton.allCases {
                check("\(button)", command(button, on: .apple) != PlayerControllerCommand.none)
            }
        }

        group("only A or Start answers Still watching, and keeps watching") {
            check("A", command(.a, on: .apple).keepsWatching)
            check("Start", command(.start, on: .apple).keepsWatching)
            for button in [ControllerButton.b, .x, .y, .l1, .r1, .l2, .r2, .select, .left, .right, .up, .down] {
                check("not \(button)", !command(button, on: .apple).keepsWatching)
            }
        }

        group("X opens Subtitles, then moves on to Audio, then closes") {
            let step = { (showing: PlayerControllerShowing, audio: Bool) in
                PlayerControllerPanels.step(for: .tracks, showing: showing, hasAudioChoices: audio, hasOtherSources: true)
            }
            check("from the picture", step(.nothing, true) == .openSubtitles)
            check("from Subtitles to Audio", step(.subtitles, true) == .openAudio)
            check("from Subtitles with no audio to choose, closes", step(.subtitles, false) == .close)
            check("from Audio, closes", step(.audio, true) == .close)
            check("from Sources", step(.sources, true) == .openSubtitles)
            check("from playback info", step(.info, true) == .openSubtitles)
            check("never over another panel", step(.other, true) == PlayerControllerPanelStep.none)
        }

        group("Y opens Sources only when there is another source, and closes it again") {
            let step = { (showing: PlayerControllerShowing, sources: Bool) in
                PlayerControllerPanels.step(for: .sources, showing: showing, hasAudioChoices: true, hasOtherSources: sources)
            }
            check("from the picture", step(.nothing, true) == .openSources)
            check("nothing else to play", step(.nothing, false) == PlayerControllerPanelStep.none)
            check("from Subtitles", step(.subtitles, true) == .openSources)
            check("from Audio", step(.audio, true) == .openSources)
            check("pressed again, closes", step(.sources, true) == .close)
            check("pressed again with one source left, still closes", step(.sources, false) == .close)
            check("never over another panel", step(.other, true) == PlayerControllerPanelStep.none)
        }

        group("Select opens playback info and closes it again on iPhone, iPad and Mac") {
            let step = { (showing: PlayerControllerShowing) in
                PlayerControllerPanels.step(for: .info, showing: showing, hasAudioChoices: true, hasOtherSources: true)
            }
            check("from the picture", step(.nothing) == .openInfo)
            check("from Sources", step(.sources) == .openInfo)
            check("pressed again, closes", step(.info) == .close)
            check("never over another panel", step(.other) == PlayerControllerPanelStep.none)
        }

        group("Apple TV drops the remote copy of a pad's Menu or Options press, and nothing else") {
            let window = PlayerControllerRemoteEchoGate.windowSeconds
            check("the window is short", window > 0 && window <= 0.5)

            let off = PlayerControllerRemoteEchoGate()
            check("switch off: Back passes even with the pad's Menu down",
                  off.admitsRemotePress(.menu, controllerEnabled: false, padMenuButtonDown: true, now: 10))
            _ = off.admitsPadAction(.start, now: 20)
            check("switch off: Play/Pause passes just after Start",
                  off.admitsRemotePress(.playPause, controllerEnabled: false, padMenuButtonDown: false, now: 20.1))

            let held = PlayerControllerRemoteEchoGate()
            check("Back while the pad's Menu is down is its copy",
                  !held.admitsRemotePress(.menu, controllerEnabled: true, padMenuButtonDown: true, now: 10))
            check("Play/Pause while it is down is its copy",
                  !held.admitsRemotePress(.playPause, controllerEnabled: true, padMenuButtonDown: true, now: 10))
            check("Select while it is down is its copy",
                  !held.admitsRemotePress(.select, controllerEnabled: true, padMenuButtonDown: true, now: 10))
            check("a direction always passes",
                  held.admitsRemotePress(.direction, controllerEnabled: true, padMenuButtonDown: true, now: 10))
            check("the pad action itself still runs after a dropped copy", held.admitsPadAction(.start, now: 10.05))

            let after = PlayerControllerRemoteEchoGate()
            check("Start acts", after.admitsPadAction(.start, now: 30))
            check("Back just after Start is its copy",
                  !after.admitsRemotePress(.menu, controllerEnabled: true, padMenuButtonDown: false, now: 30 + window / 2))
            check("Back long after Start is the remote",
                  after.admitsRemotePress(.menu, controllerEnabled: true, padMenuButtonDown: false, now: 30 + window + 0.01))
            check("Select acts", after.admitsPadAction(.select, now: 40))
            check("Play/Pause just after Select is its copy",
                  !after.admitsRemotePress(.playPause, controllerEnabled: true, padMenuButtonDown: false, now: 40.1))

            let first = PlayerControllerRemoteEchoGate()
            check("a remote Play/Pause acts", first.admitsRemotePress(.playPause, controllerEnabled: true,
                                                                       padMenuButtonDown: false, now: 50))
            check("Start just after it already acted as that press", !first.admitsPadAction(.start, now: 50.1))
            check("Start a moment later is a new press", first.admitsPadAction(.start, now: 50 + window + 0.01))
            check("triggers and face buttons are never copies", first.admitsPadAction(.r2, now: 50 + window + 0.02))
            _ = first.admitsRemotePress(.menu, controllerEnabled: true, padMenuButtonDown: false, now: 60)
            check("X right after a remote press still runs", first.admitsPadAction(.x, now: 60.05))

            let quiet = PlayerControllerRemoteEchoGate()
            check("no pad down and nothing just now: the remote passes",
                  quiet.admitsRemotePress(.menu, controllerEnabled: true, padMenuButtonDown: false, now: 70))
            let never = PlayerControllerRemoteEchoGate()
            var asked = false
            _ = never.admitsRemotePress(.menu, controllerEnabled: false, padMenuButtonDown: { asked = true; return true }(),
                                        now: 80)
            check("the pads are not read while the switch is off", !asked)
        }

        group("Settings words") {
            check("section", PlayerControllerCopy.sectionTitle == "Game controller")
            check("switch", PlayerControllerCopy.toggleLabel == "Use a game controller")
            let tv = PlayerControllerCopy.description(family: nil, platform: .appleTV)
            check("Apple TV says the pad already moves around",
                  tv.hasPrefix("Your controller already moves around, chooses and goes back."))
            check("Apple TV names Start", tv.contains("Start plays or pauses"))
            check("Apple TV names the triggers", tv.contains("L2 and R2 skip back and forward"))
            check("Apple TV never promises A or B", !tv.contains("A or") && !tv.contains("B goes back"))
            let phone = PlayerControllerCopy.description(family: nil, platform: .apple)
            check("menu directions and confirmation are explained", phone.contains("D-pad to open the destination menu")
                  && phone.contains("left stick, choose with A and cancel with B"))
            check("no duplicate menu controls on TV", !tv.contains("destination menu"))
            check("iPhone, iPad and Mac name A and B", phone.contains("A or Start plays or pauses, B goes back"))
            check("iPhone, iPad and Mac name the D-pad", phone.contains("the D-pad skips and changes the volume"))
            let xbox = PlayerControllerCopy.description(family: .xbox, platform: .appleTV)
            check("an Xbox pad's own names", xbox.contains("Menu plays or pauses") && xbox.contains("LT and RT")
                  && xbox.contains("LB and RB") && xbox.contains("View shows playback info"))
            let playStation = PlayerControllerCopy.description(family: .dualsense, platform: .apple)
            check("a PlayStation pad's own names", playStation.contains("Cross or Options plays or pauses")
                  && playStation.contains("Square opens subtitles and audio") && playStation.contains("Triangle opens sources"))
            let nintendo = PlayerControllerCopy.description(family: .nintendo, platform: .appleTV)
            check("a sign is written as a word", nintendo.contains("Plus plays or pauses")
                  && nintendo.contains("Minus shows playback info") && !nintendo.contains("+ ") && !nintendo.contains("- "))
            let spoken = PlayerControllerCopy.description(family: .xbox, platform: .appleTV, spoken: true)
            check("VoiceOver hears the spoken names", spoken.contains("Menu button plays or pauses")
                  && spoken.contains("Left trigger and Right trigger"))
            for family in ControllerGlyphFamily.allCases {
                for platform in [ControllerPlatform.appleTV, .apple] {
                    for text in [PlayerControllerCopy.description(family: family, platform: platform),
                                 PlayerControllerCopy.description(family: family, platform: platform, spoken: true)] {
                        check("no dashes for \(family) \(platform)", !text.contains("\u{2013}") && !text.contains("\u{2014}"))
                        check("one full stop at the end for \(family) \(platform)", text.hasSuffix("info."))
                    }
                }
            }
            check("search words", ["game controller", "gamepad", "controller"].allSatisfy(PlayerControllerCopy.searchTerms.contains))
        }

        print("\(checks - failures)/\(checks) checks passed")
        exit(failures == 0 ? 0 : 1)
    }
}
