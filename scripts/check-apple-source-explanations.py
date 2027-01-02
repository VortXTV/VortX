"""Verify production presentation wiring alongside the executable Swift tests."""
from pathlib import Path

app = Path(__file__).resolve().parents[1] / "app"
missing = []
def require(path, *checks):
    source = (app / path).read_text()
    for check in checks:
        if check not in source:
            missing.append(f"{path} needs {check}")

require("SourcesShared/SourceQuickFilterControls.swift", "next.device", "Compatible links", "Show all codecs and routes")
preference = '@AppStorage("vortx.streams.showSourceExplanations") private var showSourceExplanations = false'
for path in ["SourcesTV/SettingsView.swift", "SourcesiOS/iOSSettingsView.swift"]:
    require(path, preference, '"Show source explanations"')
require("SourcesShared/SettingsBackup.swift", '"vortx.streams.showSourceExplanations"')
require("SourcesShared/SourceQuickFilterControls.swift", preference, "if showSourceExplanations {")
require("SourcesShared/SourceBadgeSettings.swift", 'defaults.bool(forKey: "vortx.streams.showSourceExplanations")',
        "style.showSourceExplanations ? sourceNotes : nil")
require("SourcesShared/SourceListModel.swift", "publicationOwner.sourceReasons =", "preferences: workerPreferences")
for path in ["SourcesTV/DetailView.swift", "SourcesiOS/iOSDetailView.swift"]:
    require(path, "let confirmedCache = debridCache.confirmedCacheSnapshot", "reasons.caption(", "sourceReasons", "reason: reason", "Text(verbatim: reason)")
    require(path, preference, "guard showSourceExplanations || !available else { return nil }")
    for line in (app / path).read_text().splitlines():
        if "sourceReasons?.recommendation(" in line and "showSourceExplanations" not in line:
            missing.append(f"{path} needs opt-in Watch explanations")
for path in ["Sources/PlayerScreen.swift", "SourcesTV/TVPlayerView.swift"]:
    terminal, presentation = (app / path).read_text().split("private func presentTerminalLoadFailure() {", 1)[1].split("TerminalLoadFailurePolicy.presentTerminal(", 1)
    native = presentation.split("publish:", 1)[0].partition("coordinator.player?.stop()")[2]
    screen = "progressUploadHoldToken" if path.startswith("SourcesTV/") else "playbackGateToken"
    require(path, f'VXProbeState.shared.setRoute("player", playerScreen: {screen})')
    if f"VXProbeState.shared.failPlayer({screen})" not in native:
        missing.append(f"{path} must mark the current heartbeat failed after stopping AVPlayer")
    if terminal.count("observeSourceFailure()") != 1 or terminal.index("observeSourceFailure()") > terminal.index("autoRetryTask?.cancel()"):
        missing.append(f"{path} must record the terminal failure before cancelling the retry task")
    require(path, "privatePlayback == nil", "observeSourceStart()", "observeSourceFailure()",
            "SourcePlaybackNotes.shared.record(", "sourceNoteViewer", "SourceExplanations.player(",
            "sourceNotes: notes", "player.activeLoadToken == assetSanityDeferredStartToken")
require("SourcesShared/SourceBadgeSettings.swift", "sourceNotes", "Text(verbatim: notes)")
require("SourcesShared/SourceExplanations.swift", "let lookup = SourcePlaybackNotes.shared.lookup(")
if "isLastPlayed(stream)" in (app / "SourcesTV/DetailView.swift").read_text():
    missing.append("tvOS must not call a hash or release signature alone proof of a start")
if missing:
    raise SystemExit("\n".join(missing))
print("PASS source explanations, compatibility controls, accepted playback and terminal error hooks")
