"""Check the actual keyboard, remote and preference entry points alongside the Swift behavior tests."""
from pathlib import Path

app = Path(__file__).resolve().parents[1]
failures = []

def includes(path, *tokens):
    source = (app / path).read_text() if (app / path).is_file() else ""
    for token in tokens:
        if token not in source:
            failures.append(f"{path} needs {token}")

includes("SourcesShared/SettingsBackup.swift", '"vortx.local.playerShortcuts.v1."')
includes("SourcesShared/Profiles.swift", "PlayerShortcutVisit.remove(viewerKey: badgeKey)",
         "PlayerShortcutVisit.remove(viewerKey: prefix + id)")
for path in ("SourcesiOS/iOSSettingsView.swift", "SourcesTV/SettingsView.swift"):
    includes(path, "PlayerShortcutSettings()")
includes("SourcesShared/PlayerShortcutSettings.swift", "PlayerActionSettings.canEdit", "sourceBadgeViewer",
         "LegacyWatchOwnership.applicationEpochIsCurrent", "visit.save(", "draft.conflicts",
         "Reset all shortcuts", "Revert changes", "Short press", "Long press", ".accessibilityLabel(")
includes("Sources/PlayerScreen.swift", ".onKeyPress(phases: [.down, .repeat, .up])", "PlayerShortcutInput<UInt16>",
         "shortcuts.end(event.keyCode", "shortcuts.cancelAll()", "shortcutBinding", "acceptsPlayerKeyboardTransport",
         "PlayerShortcutVisit.current", "PlayerShortcutHelp", "event.isARepeat", "PlayerMomentaryKey()")
includes("SourcesTV/TVPlayerView.swift", "shortcuts.end(", "shortcuts.cancelAll()", "shortcutBinding",
         "controllerEcho.admitsRemotePress(", "PlayerShortcutVisit.current", "PlayerShortcutHelp",
         "controlsHidden", "yieldsFocusToTextEntry", "UIAccessibility.isSwitchControlRunning",
         "onAccessibilityEscape: { handlePress(.menu) }")
for path in ("Sources/PlayerScreen.swift", "SourcesTV/TVPlayerView.swift"):
    source = (app / path).read_text()
    start = source.index("private var shortcutLoad: PlayerLoadToken? {")
    load = source[start:source.index("\n    }", start)]
    hints = source.index("let layout = PlayerShortcutVisit.current?.load()")
    if "privatePlayback == nil" not in load or "privatePlayback == nil" not in source[hints-170:hints]:
        failures.append(f"{path} must not read personal shortcuts in private playback")
includes("SourcesTV/TVPlayerView.swift", "retiredShortcuts.add(press)", "claimedShortcuts.removeAll()",
         "retiredShortcuts.contains(press)", "shortcuts.ticket(for: $0) != nil", "Show next shortcut",
         "press.type == .menu || press.key?.keyCode == .keyboardEscape { cancelShortcuts() }")
includes("Sources/PlayerScreen.swift", "NSWorkspace.shared.isSwitchControlEnabled",
         "PlayerShortcutInput<UIPress>()", "private struct LegacyPlayerKeyboard: UIViewRepresentable",
         "if press.key == .escape { shortcuts.cancelAll() }", "if event.keyCode == 53 { self.shortcuts.cancelAll() }")
if failures:
    raise SystemExit("\n".join(failures))
print("PASS Apple playback shortcut wiring")
