// Run from repository root with swift app/Tests/PlaybackCheckWiringTests.swift.
import Foundation

func source(_ path: String) -> String {
    (try? String(contentsOfFile: "app/" + path + ".swift", encoding: .utf8)) ?? ""
}

let touch = source("SourcesiOS/iOSSettingsView")
let television = source("SourcesTV/SettingsView")
let page = source("SourcesShared/PlaybackCheckView")
let local = source("SourcesShared/PlaybackCheckLocalFiles")
let backup = source("SourcesShared/SettingsBackup")
var failures = 0
func require(_ ok: Bool, _ message: String) {
    if !ok { failures += 1 }
    print((ok ? "PASS  " : "FAIL  ") + message)
}
for settings in [touch, television] {
    require(settings.contains("PlaybackCheckView()"), "Playback settings links the shared check")
    require(settings.contains("manualPlaybackEdit(.scaling)") && settings.contains("manualPlaybackEdit(.recognition)"),
            "standard editors invalidate a prior receipt")
}
require([touch, source("SourcesTV/TVSettingsCategoryPolicy")].allSatisfy { $0.contains("\"device playback check\"") },
        "settings search covers both shells")
require(backup.contains("\"vortx.playbackCheck.") && backup.contains("!deviceLocalKeyPrefixes.contains"),
        "undo data cannot be backed up, restored or synced")
require(page.contains("PlayerAutomaticCaptionChoice.preferenceProfile") && page.contains(".isOwner == true")
        && page.contains("accountSignInAgainRequired") && page.contains(".accountRestoreState == .ready")
        && page.contains("case .account") && page.contains("ContinueWatchingPreferences.selectionEpoch"),
        "actions require the original settled adult owner and profile visit")
require(page.contains("ApplePlaybackOutput.rows()") && page.contains("AVPlayer.eligibleForHDRPlayback")
        && page.contains("VTIsHardwareDecodeSupported") && page.contains("RecentPlayback.shared.read()"),
        "capabilities and passive readings use production sources")
require(local.contains("playableDownload(") && local.contains("revalidated()") && local.contains(".isFileURL")
        && local.contains("refreshSeasonBoundary: false") && local.contains("iOSPlayerCover(")
        && local.contains("presenter.request = .downloaded("),
        "local playback revalidates and uses each platform's ordinary downloaded player")
require(!["URLSession", "DownloadManager.", "setActive(", "setCategory(", "RemoteConfig.", "DiagnosticsLog."].contains {
    (local + page + source("SourcesShared/PlaybackCheck")).contains($0)
}, "no transfer, audio reconfiguration or new diagnostic logging")
if failures != 0 { exit(1) }
