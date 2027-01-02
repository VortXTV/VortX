#!/usr/bin/env bash
# Ambient screen (Apple): the idle rules, stepped dimming, drift, Reduce Motion steps, presses and the slide feed,
# replayed against scripts/fixtures/ambient-idle-v1.json (the Android AmbientIdleControllerTest replays the same
# file). Then the rules are type checked for Apple TV, Apple TV Lite (VORTX_NO_EMBEDDED_SERVER), iPhone and iPad,
# and Mac, the three settings are checked to stay on the device, and the new Swift is searched for closures
# Xcode 26.6 cannot type. No app build, device, saved app data or network; the build directory is removed again.
# Usage: scripts/test-ambient-idle.sh [path/to/ambient-idle-v1.json]
set -euo pipefail
cd "$(dirname "$0")/.."
fail() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }

fixture="${1:-scripts/fixtures/ambient-idle-v1.json}"
[[ -f "$fixture" ]] || fail "fixture not found: $fixture"

mkdir -p app/build
dir=$(mktemp -d "$PWD/app/build/ambient-idle.XXXXXX")
cleanup() {
  rm -rf "$dir"
  rmdir app/build 2>/dev/null || true
}
trap cleanup EXIT
export CLANG_MODULE_CACHE_PATH="$dir/mc"
export SWIFT_MODULE_CACHE_PATH="$dir/mc"

rules=app/SourcesShared/AmbientIdleController.swift
sources=("$rules" app/SourcesShared/TopShelfPlan.swift app/SourcesShared/TopShelfSnapshot.swift)
flags=(-parse-as-library -swift-version 6 -strict-concurrency=complete -warnings-as-errors -j 1 -num-threads 1
  -module-cache-path "$dir/mc")

printf '%s\n' 'Ambient screen rules: the shared fixture replayed on the Mac'
nice -n 15 xcrun swiftc "${flags[@]}" "${sources[@]}" app/Tests/AmbientIdleControllerTests.swift -o "$dir/rules"
"$dir/rules" "$fixture"

# Apple syncs every app setting that is not on the device-local list, and the pinned engine's website parser
# rejects unknown synced keys, so each ambient key must be listed there by its exact name. SettingsBackup.swift
# needs half the app to compile, so its list is read as source.
python3 - "$fixture" app/SourcesShared/SettingsBackup.swift "$rules" <<'PY'
import json, re, sys
from pathlib import Path
settings = json.load(open(sys.argv[1]))["settings"]
backup, rules = open(sys.argv[2]).read(), open(sys.argv[3]).read()
start = backup.index("static let deviceLocalKeys: Set<String> = [")
local = set(re.findall(r'^\s*"([^"]+)"', backup[start:backup.index("\n    ]", start)], re.M))
failed = []
for name, setting in settings.items():
    if setting.get("scope") != "device": failed.append(f"the fixture no longer says {name} is per device")
    if f'"{setting["key"]}"' not in rules: failed.append(f'{setting["key"]} is not declared in {sys.argv[3]}')
    if setting["key"] not in local: failed.append(f'{setting["key"]} is not in SettingsBackup.deviceLocalKeys, so it would sync')
screen = Path("app/SourcesShared/AmbientScreen.swift").read_text()
for_you = screen.split("private func forYou()", 1)[1].split("private func refreshToday", 1)[0]
for marker in ("HomeRailPreferences.shared.isHidden(.forYou)", "ForYouStore.shared", "store.ready",
               "store.profileID == active", "WatchedIndex.shared.ids", "AmbientFeed.recommendations("):
    if marker not in for_you: failed.append(f"ambient For You bypasses {marker}")
hold = screen.split("private func applyIdleHold", 1)[1].split("private static func shellIsCovered", 1)[0]
if "guard wanted != holdsIdle" in hold or "if wanted" not in hold or "isIdleTimerDisabled = true" not in hold:
    failed.append("ambient must renew the idle hold after a late player release")
if "if !playbackActive" not in hold:
    failed.append("ambient must leave playback's idle hold alone")
covered = screen.split("private static func shellIsCovered", 1)[1].split("struct AmbientActivityProbe", 1)[0]
for marker in ("presentedViewController", "selectedViewController", "viewControllers.count > 1"):
    if marker not in covered: failed.append(f"ambient misses a covered shell: {marker}")
root = Path("app/SourcesTV/RootTabView.swift").read_text()
hero = Path("app/SourcesTV/HomeView.swift").read_text().split("private struct HomeHeroTrailerLayer", 1)[1]
if r".environment(\.ambientShowing, ambient.phase == .showing)" not in root:
    failed.append("the shell must tell Home when ambient starts and ends")
if r"@Environment(\.ambientShowing)" not in hero or "!ambientShowing && presenter.request == nil" not in hero:
    failed.append("the hero must release the hidden trailer and allow it to rebuild on dismissal")
if not all(marker in hero for marker in (
        "if let presentation, let hero = model.settledHero(for: presentation)",
        "await model.fetchTrailer(for: hero, generation: presentation, selection: selection)", ".id(presentation)",
        "model.updatePresentation(presenter, generation: generation)",
        "presenter?.request == nil && presenter?.requestGeneration == generation",
        "presentationGeneration == generation ? settled : nil")):
    failed.append("the hero view and pending trailer task must follow presentation changes")
sync = root.split("private func syncShellCover()", 1)[1]
presented = sync.split("case .ambientResume(let route):", 1)[1].split("guard shellVisible else", 1)[0]
if not re.search(r"guard shellVisible,.*?ambientResume\?\.id == route.id,.*?else \{\s*dismissShellCover\(presented\)\s*beginHostDismissal\(\)", presented, re.S):
    failed.append("the ambient title route would reopen after playback exits")
dismiss = root.split("private func dismissShellCover(", 1)[1].split("// MARK: Ambient screen", 1)[0]
if not re.search(r"guard ambientResume\?\.id == route.id else \{ return \}\s*route.intent.revoke\(\)\s*ambientResume = nil", dismiss):
    failed.append("the dismissal must retire only the matching ambient route")
press = root.split("private func handleAmbientPress(", 1)[1].split("private func ambientDidDismiss()", 1)[0]
completion = root.split("private func ambientDidDismiss()", 1)[1].split("private func syncShellCover()", 1)[0]
if ("RandomPickUIAccess.capture(" not in screen or "onPress(.select, slide, access)" not in screen
        or "access.isCurrent(" not in press or "access.isCurrent(" not in completion
        or "RandomPickUIAccess.capture(" in completion):
    failed.append("a resume must keep the displayed slide's owner through press and dismissal")
# The iPad/Mac clock is intentionally a different host from the TV feed. It must
# never borrow TV's resume action, network artwork, personal titles or sleep hold.
browse = screen.partition("struct BrowseAmbientHost: ViewModifier")[2]
phone = Path("app/SourcesiOS/iOSRootView.swift").read_text()
phone = (phone.partition(".modifier(BrowseAmbientHost")[2].partition("private var shellWithConnectivityRouting")[0]
         + phone.partition("homeForYouObservers\n")[2].partition("private var homeForYouObservers")[0])
prefs = Path("app/SourcesiOS/iOSSettingsView.swift").read_text()
phone_hero = Path("app/SourcesiOS/FeaturedHeroView.swift").read_text()
preview = Path("app/SourcesShared/TrailerAutoplayView.swift").read_text()
answer, publishes, _ = preview.rpartition("await YouTubeDirectResolver.resolve(")[2].partition("source = (")
if not publishes or "await " in answer: failed.append("trailer must publish without a wait after its final guards")
for label, text, required in (
        ("Home", phone, ("(allowed: browseAmbientAllowed,", "tab == .home", "!homeBrowse",
                        "launchReady", "shellVisible", "!controllerMenuOpen", "!playbackGate.playerActive", "quickViewPresenter.presentation == nil",
                        "!macSearchPresented", "!macSearchFocused", "BrowseAmbientHomeKey.self", "path.isEmpty",
                        "!showSignIn", "!showCustomizeHome", "interestsPresentation == nil", "player == nil",
                        "continueWatchingRequestID == nil", "homeSurpriseRoute == nil", "!profiles.needsPicker",
                        "profiles.pickerPresentation().pinChallenge == nil", "!profile.isKids", "account.isSignedIn || vortxSync.isSignedIn", ".accountRestoreState == .ready")),
        ("host", browse, ("BrowseAmbientCountdown()", "scenePhase == .active", "accessibilityVoiceOverEnabled",
                          "AmbientIdle.remoteFeature", "isKeyWindow", "presentedViewController", "attachedSheet",
                          "!cast.owned", "!cast.connecting", "!cast.suspended", "isFirstResponder", "mouse.change(held:", "key.change(held:", "touchesBegan", "touchesCancelled", "pressesBegan",
                          "addLocalMonitorForEvents", "removeMonitor", "windowDidResignKey", "onContinuousHover",
                          "homeSelected && optedIn && !voiceOver && home != nil", "clock.pausedViewer == home",
                          ".disabled(showing || holdingWake)", "clock?.setHeld(held)", "BrowseAmbientHomeKey.self", "AmbientIdle.dimLevel", "AmbientIdle.drift")),
        ("settings", prefs, ("BrowseAmbientSettings()",)),
        ("hero", phone_hero, ("@Environment(\\.ambientShowing)", "if !ambientShowing { heroClip }",
                              "if heroTrailerBlockReason == nil, let hero", "TrailerAutoplayView(metaID: hero.id")),
        ("preview", preview, ("guard appeared, onScreen, isEnabled, !covered", ".onDisappear { appeared = false }",
                              ".id(request)", ".task(id: attempt) {\n                await resolve()\n")),
        # What stands between the last wait and the picture: a late answer passes both guards first.
        ("preview answer", answer,
         ("guard isCurrent() else { return }",
          "guard !Task.isCancelled, !FullscreenPlaybackGate.shared.playerActive else { return }"))):
    for marker in required:
        if marker not in text: failed.append(f"{label} idle guard missing {marker}")
for forbidden in ("isIdleTimerDisabled", "addGlobalMonitor", "URLSession", "LandscapeBackdropCache",
                  "DiagnosticsLog", "event.characters", "event.keyCode", "ResumeIntent", "HomeContinueWatchingSelection", "calendar.refresh(", "VXProbe"):
    if forbidden in browse: failed.append(f"the local Home clock must not use {forbidden}")
for message in failed: print(f"FAIL: {message}")
print("device-local: " + ", ".join(s["key"] for s in settings.values()) if not failed else "device-local: failed")
sys.exit(1 if failed else 0)
PY

# The app targets compile this file on every Apple platform at its floor; Lite builds it with the embedded server off.
check() {
  local sdk=$1 target=$2
  shift 2
  nice -n 15 xcrun --sdk "$sdk" swiftc -typecheck "${flags[@]}" -target "$target" "$@" "${sources[@]}"
  printf 'type-checked: %s %s\n' "$target" "$*"
}
check appletvos arm64-apple-tvos18.0
check appletvos arm64-apple-tvos18.0 -D VORTX_NO_EMBEDDED_SERVER
check iphoneos arm64-apple-ios16.0
check macosx arm64-apple-macos14.0

# Xcode 26.6 rejects closures whose type it has to infer from a ternary or a nil-coalescing default.
if grep -nE '\? nil : \{|\?\? \{' "$rules" app/SourcesShared/AmbientScreen.swift 2>/dev/null; then
  fail 'untyped closure after "? nil :" or "??"'
fi
printf '%s\n' 'ambient screen: fixture replayed; type-checked on tvOS, tvOS Lite, iOS and macOS'
