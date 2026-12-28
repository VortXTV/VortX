import Foundation

// Narrow integration checks supplement the policy and owner tests. No player is started.
@main private enum PlayerSoundWiringTests {
    static func main() {
        let root = URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent("app")
        var errors = 0
        func check(_ file: String, _ fragments: [String]) {
            let source = (try? String(contentsOf: root.appendingPathComponent(file), encoding: .utf8)) ?? ""
            for fragment in fragments where !source.contains(fragment) {
                errors += 1
                print("FAIL  \(file) missing \(fragment)")
            }
        }

        for file in ["Sources/PlayerScreen.swift", "SourcesTV/TVPlayerView.swift"] {
            check(file, ["coordinator.openingSound =", "PlayerSoundOpening(viewer:", "privateSession: privatePlayback != nil",
                         "soundSession.override(session: session)", "onRecall:", "guard privatePlayback == nil",
                         ".playerSoundClock(", "refreshPlayerSound()", "soundSession.rows(", "audioSoundRows",
                         "soundSession.refresh(", "assetSanityAttempt.isAccepted(owner: load)", "AudioOutputMode.available"])
        }
        check("Sources/PlayerScreen.swift", ["let clamped = limitedVolume(v)", "setPlayerVolume(limitedVolume(100))",
                                              "playerMuted ? 0 : limitedVolume(playerVolume)"])
        check("Sources/Player/MPVMetalPlayerView.swift", ["openingSound?()", "mpv.openingSound =", "player.setVolume(opening.level)"])
        check("Sources/Player/MPVMetalViewController.swift", ["PlayerSoundRoute(driver:", "soundCeiling", "openingSound.level",
             "refreshBitstreamPolicy()", "PlayerSoundClock.routeChanged", "soundCodecs", "audio-out-params/format",
             "AudioOutputMode.tvosSpdifExperimentEnabled", "outputPortType == .HDMI", "current-ao", "coreaudio_exclusive"])
        for file in ["SourcesiOS/iOSSettingsView.swift", "SourcesTV/SettingsView.swift"] {
            check(file, ["PlayerSoundSettingsLink(core: core)"])
        }
        check("SourcesShared/TrailerAutoplayView.swift", ["previewVolume(", "PlayerSoundProfile(viewer: request.owner, core: .shared)", "request.owner.stillOwnsCurrentContext(core: .shared)", ".playerPreviewSound"])
        check("Sources/Player/MPVMetalPlayerView.swift", ["mountedSoundCeiling = opening.preferences.ceiling",
               "mpv.previewSoundProfile = context.environment.playerPreviewSound"])
        check("Sources/Player/MPVMetalViewController.swift", ["previewSoundProfile?.previewVolume(",
               "previewSoundProfile?.current == true"])
        check("Sources/PlayerScreen.swift", ["coordinator.mountedSoundCeiling"])
        guard errors == 0 else { exit(1) }
        print("PASS  both Apple player surfaces and settings, opening volume, route updates and manual controls")
    }
}
