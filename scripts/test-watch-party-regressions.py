#!/usr/bin/env python3
"""Run the actual Session and panel-model regressions on macOS, sequentially."""
from pathlib import Path
import fcntl
import hashlib
import json
import os
import platform
import re
import subprocess
import sys
import tempfile


ROOT = Path(__file__).resolve().parent.parent
SOURCE = Path("app/SourcesShared")
TESTS = Path("app/Tests/WatchPartyRegression")
BUILD = ROOT / "app/_build/watch-party-regressions"
COMMON = [SOURCE / name for name in (
    "CredentialScope.swift", "LegacyWatchOwnership.swift", "AuthenticatedHTTPTransport.swift",
    "WatchPartyWire.swift", "WatchPartyClientAdmissionPolicy.swift", "WatchPartyChat.swift", "WatchPartyPhone.swift", "WatchPartyClientSession.swift")]
HELPERS = [TESTS / "PlaybackFacades.swift", TESTS / "ControlledTransport.swift"]
CHAT_TESTS = Path("app/Tests/WatchPartyChatTests.swift")
PHONE_TESTS = Path("app/Tests/WatchPartyPhoneTests.swift")
WATCHED = COMMON + HELPERS + [Path("app/project.yml"), CHAT_TESTS, PHONE_TESTS, SOURCE / "QRCodeImage.swift",
    SOURCE / "VortXSyncManager.swift", SOURCE / "WatchPartyRoomPanel.swift", SOURCE / "WatchPartyLobby.swift",
    SOURCE / "EpisodeSourceCollection.swift", Path("app/Tests/EpisodeSourceCollectionTests.swift"),
    Path("app/SourcesiOS/iOSRootView.swift"), Path("app/SourcesTV/RootTabView.swift"),
    Path("app/SourcesTV/HomeView.swift"),
    Path("app/SourcesiOS/iOSDeepLinkHost.swift"), SOURCE / "SourceIndexContract.swift",
    Path("app/SourcesiOS/iOSDetailView.swift"), Path("app/SourcesTV/DetailView.swift"),
    SOURCE / "RemoteConfig.swift", Path("app/Sources/PlayerScreen.swift"), Path("app/SourcesTV/TVPlayerView.swift"),
    SOURCE / "WatchPartyReplayObligation.swift", SOURCE / "WatchPartyInviteLink.swift",
    TESTS / "WatchPartyClientSessionAsyncTests.swift", TESTS / "WatchPartyPanelModelAsyncTests.swift",
    TESTS / "README.md", Path("scripts/test-watch-party-regressions.py"),
    Path("app/_build/watch-party-regressions/.gitignore")]


def digest(data):
    return hashlib.sha256(data).hexdigest()


def read_sources():
    sources = {}
    for relative in WATCHED:
        path = ROOT / relative
        if path.is_symlink() or not path.is_file() or not path.resolve().is_relative_to(ROOT):
            raise RuntimeError("missing or nonlocal source: " + relative.as_posix())
        sources[relative.as_posix()] = path.read_bytes()
    return sources


def identities(sources):
    return {name: {"bytes": len(data), "sha256": digest(data)}
            for name, data in sources.items()}


def unique(data, marker):
    if data.count(marker) != 1:
        raise RuntimeError("missing or ambiguous production source-region fence")
    return data.index(marker)


def prefix(data, start, end, declarations):
    if unique(data, start) != 0:
        raise RuntimeError("production prefix must start at the beginning of its file")
    stop = unique(data, end)
    for declaration in declarations:
        if unique(data, declaration) >= stop:
            raise RuntimeError("production declaration is outside the extracted region")
    return data[:stop], {"byteRangeHalfOpen": [0, stop], "sha256": digest(data[:stop]),
                         "beforeFenceSHA256": digest(data[max(0, stop - 128):stop]),
                         "afterFenceSHA256": digest(data[stop:stop + 128])}


def app_release(project):
    targets = project.decode().split("\ntargets:\n", 1)[1].split("\nschemes:\n", 1)[0]
    versions = set()
    for name in ("VortXiOSNative", "VortXMac", "VortXTV", "VortXTVLite"):
        block, = re.findall(rf"^  {name}:\n((?:    .*\n|\n|  #.*\n)*)", targets, re.M)
        version, = re.findall(r'^ +MARKETING_VERSION: "([0-9.]+)"$', block, re.M)
        build, = re.findall(r'^ +CURRENT_PROJECT_VERSION: "([0-9]+)"$', block, re.M)
        versions.add((version, build))
    if len(versions) != 1:
        raise RuntimeError("Watch Party app targets disagree on the release version")
    return versions.pop()


def verify_player_entries(sources):
    player = sources["app/Sources/PlayerScreen.swift"]
    tv = sources["app/SourcesTV/TVPlayerView.swift"]
    panel = sources[str(SOURCE / "WatchPartyRoomPanel.swift")]
    config = sources[str(SOURCE / "RemoteConfig.swift")]
    for source in (player, tv, panel):
        if b'isFeatureOn("watchParty",' in source:
            raise RuntimeError("legacy Watch Party flag cannot enable the beta")
    for source in (player, tv):
        unique(source, b'@Environment(\\.scenePhase) private var watchPartyScenePhase')
        unique(source, b'.setChatForeground(phase == .active)')
        unique(source, b'performPhoneControl:')
        remote = source[unique(source, b'private func applyWatchPartyPhoneCommand('):].split(b'\n    }', 1)[0]
        for marker in (b'isHost == true', b'currentWatchPartyContext', b'!stillWatching',
                       b'command.position(current: currentTime, duration: duration, seekable: isSeekable)',
                       b'watchedDwell.reset()', b'issueSeek(to: target', b'viewerPlay(', b'viewerPause(',
                       b'WatchPartyControl("seek"', b'noteInteraction()'):
            if marker not in remote:
                raise RuntimeError("phone commands must pass current local host controls and playback safeguards")
    for marker in (b'Label("Chat on phone"', b'"Chat only" : "Allow chat"', b'Button("Chat & controls")',
                   b'Button("Disconnect phone")', b'QRCodeImage.make(', b'client.phone?.dismiss()'):
        if marker not in panel:
            raise RuntimeError("phone access needs QR, explicit role-based approval and revocation")
    unique(player, b'controller.$isPictureInPictureActive.combineLatest(controller.$pictureInPictureTransition)')
    lobby = sources[str(SOURCE / "WatchPartyLobby.swift")]
    unique(lobby, b"#if os(tvOS)\n        let writable = false")
    unique(lobby, b"WatchPartyPanelModel(chatWritable: writable")
    opening = lobby[unique(lobby, b"func open() -> WatchPartyPanelModel? {"):].split(b"\n    }", 1)[0]
    admission = unique(opening, b"\n        guard foreground, eligible, let auth = authentication() else { return nil }")
    reuse = unique(opening, b"\n        if let model { return model }")
    create = unique(opening, b"\n        let room = WatchPartyPanelModel(chatWritable: writable,")
    store = unique(opening, b"\n        model = room")
    if not admission < reuse < create < store < unique(opening, b"\n        return room"):
        raise RuntimeError("opening Watch Party must reuse the current viewer's room before creating another")
    for shell in ("app/SourcesiOS/iOSRootView.swift", "app/SourcesTV/RootTabView.swift"):
        unique(sources[shell], b".modifier(WatchPartyLifetime())")
    unique(sources["app/SourcesiOS/iOSRootView.swift"], b"WatchPartyShellBar()")
    tv_root = sources["app/SourcesTV/RootTabView.swift"]
    bar = tv_root[unique(tv_root, b'private func applyTabBarAccent()'):unique(tv_root, b'private func retintTabBars(')]
    native = bar[unique(bar, b'case .liquid:'):unique(bar, b'case .frost, .tint:')]
    for key in (b'backgroundColor', b'backgroundEffect', b'backgroundImage'):
        if native.count(key) != 1 or key + b' = nil' not in native or b'configureWith' in native:
            raise RuntimeError("the native tvOS glass bar must remain free of a second UIKit backdrop")
    home = sources["app/SourcesTV/HomeView.swift"]
    unique(tv_root, b".environment(\\.tvHomePartyActivation, launchReady && presenter.request == nil ? $homePartyActivation : nil)")
    unique(tv_root, b"if selection != 7 {\n                        WatchPartyEntry(activation: homePartyActivation)")
    shell = tv_root[unique(tv_root, b"private var browsingTabs:"):unique(tv_root, b"// Back/Menu floor, depth-aware.")]
    if any(x in shell for x in (b".safeAreaInset(edge: .bottom", b".overlay(alignment: .bottom",
                                b"WatchPartyShellBar(", b"WatchPartyBrowseStatus(")):
        raise RuntimeError("Apple TV must not put room controls below or over the focused content")
    order = [unique(shell, marker) for marker in (b'.tag(5)', b'if showsPartyTab {', b'if engineVisible(7)',
             b'TVWatchPartyTab {', b'Label("Watch Party", systemImage: "person.2.fill")', b'.tag(7)')]
    if order != sorted(order):
        raise RuntimeError("the gated party destination must follow Settings on Apple TV")
    unique(tv_root, b"launchReady && partyLobby.eligible")
    unique(tv_root, b"if !visible, selection == 7 { selection = 0 }")
    unique(lobby, b"Color.clear.frame(width: 0, height: 0).allowsHitTesting(false).accessibilityHidden(true)")
    unique(lobby, b"if value != nil, lobby.eligible { open(announce: true) }")
    entry = lobby[unique(lobby, b"struct WatchPartyEntry:"):unique(lobby, b"struct WatchPartyShellBar:")]
    for marker in (b"private struct Panel: Identifiable", b"panel = Panel(room: model, choice: choice)",
                   b"Binding(get: { panel }, set: { if $0 == nil { close() } })",
                   b".sheet(item: panelBinding)", b".fullScreenCover(item: panelBinding)",
                   b"WatchPartyRoomPanel(model: item.room", b"TVWatchPartyRoomPresentation(model: item.room",
                   b"current.room.closePanel()", b"panel.room === lobby.model"):
        unique(entry, marker)
    if b"$presented" in entry or b"if let room {" in entry:
        raise RuntimeError("the first open on a new screen must render an existing lobby without a second publication")
    unique(home, b"let stripHeight: CGFloat = catalogPrefs.posterWidth == .large && !catalogPrefs.hidePosterLabels ? 520 : 470")
    unique(home, b"BrowseHeroBackdrop(model: focusModel, detailsBottom: stripHeight + 50)")
    rail = home[unique(home, b"let renderedNextEpisodes = renderedContinueWatching.nextEpisodes"):
                unique(home, b".heroBottomStrip(height: stripHeight)")]
    if unique(rail, b"TVHomeActions(isActive: isActive, candidates: homeSurpriseCandidates)") < unique(rail, b"LazyVStack("):
        raise RuntimeError("the actions must scroll with the full-height Apple TV rails")
    actions = home[unique(home, b"private struct TVHomeActions: View {"):].split(b"\n}\n", 1)[0]
    order = [unique(actions, s) for s in (
        b"HStack(", b"if isActive, lobby.eligible, let activation",
        b"Button { activation.wrappedValue = UUID() }", b'Label("Watch Party", systemImage: "person.2.fill")',
        b"HomeCatalogueEditorLink()", b"HomeSurpriseButton(", b".focusSection()")]
    if order != sorted(order) or any(view in home for view in (
            b"WatchPartyEntry(", b"WatchPartyShellBar(", b"WatchPartyShellStatus(", b"WatchPartyBrowseStatus(")):
        raise RuntimeError("Apple TV Home needs adjacent actions above the rows and a single shell presentation")
    root = sources["app/SourcesiOS/iOSRootView.swift"]
    unique(root, b"if launchReady, shellVisible, !playbackGate.playerActive {\n            WatchPartyShellBar()\n        }")
    unique(root, b"WatchPartyEntry(activation: partyActivation)")
    unique(root, b"if !usesPhoneToolbar {")
    unique(root, b"if isActive, showsPhoneParty, UIDevice.current.userInterfaceIdiom == .phone {")
    if b"if !usesPhoneToolbar ||" in root or root.count(b"WatchPartyBrowseButton(iconOnly: true)") != 2:
        raise RuntimeError("the phone needs exactly one toolbar action on Home and the other primary tabs")
    bottom = root[unique(root, b"private var bottomTabBarRow:"):unique(root, b"private var visibleTabs:")]
    if unique(bottom, b"WatchPartyBrowseStatus()") > unique(bottom, b"customTabBar"):
        raise RuntimeError("the connected status belongs above the iPhone tabs, outside pushed pages")
    if root.count(b"WatchPartyBrowseStatus()") != 2:
        raise RuntimeError("each device must have a single persistent status, without per-page copies")
    status = lobby[unique(lobby, b"struct WatchPartyBrowseStatus:"):unique(lobby, b"struct WatchPartySelectionCard:")]
    unique(status, b"if lobby.eligible, lobby.connected, let room = lobby.model")
    for marker in (b'case "select"', b'case "watching"', b'Host is choosing a source', b'.privacySensitive()'):
        unique(status, marker)
    unique(lobby, b"struct WatchPartyBrowseButton: View {")
    unique(root, b"VStack(spacing: 0) {\n                browseActions\n                selectedTabContent")
    unique(root, b'homeModeButton("Discover", discover: true)')
    if b"watchPartyControl" in root[unique(root, b"private var shellPresentation:"):unique(root, b"private var browseAmbientAllowed:")]:
        raise RuntimeError("the party button must not cover the native navigation bar")
    bar = root[unique(root, b"private var cinematicTopBar:"):unique(root, b"private var horizontalTabBar:")]
    search = unique(bar, b".popover(isPresented: $macSearchPresented)")
    if unique(bar, b"watchPartyControl\n            #endif") < search:
        raise RuntimeError("the Mac party button belongs directly after Search")
    shell_bar = lobby[unique(lobby, b"struct WatchPartyShellBar:"):unique(lobby, b"struct WatchPartyShellStatus:")]
    desktop = shell_bar[unique(shell_bar, b"#if os(macOS)"):unique(shell_bar, b"#elseif os(iOS)")]
    unique(desktop, b"WatchPartyEntry()")
    unique(desktop, b"WatchPartyShellStatus(model: room)")
    if b"Spacer(" in desktop:
        raise RuntimeError("the Mac party button should hug the Search button")
    for detail in ("app/SourcesiOS/iOSDetailView.swift", "app/SourcesTV/DetailView.swift"):
        if sources[detail].count(b"WatchPartyEntry(meta:") < 2 or b"WatchPartySourceChoice(meta:" not in sources[detail]:
            raise RuntimeError("both films and episodes need explicit lobby and guest source choices")
    for source in (player, tv):
        for marker in (b"model.attach(", b"model.detach(old)", b"WatchPartyLobby.shared.open()",
                       b"restoreWatchPartyPlayer()", b"assetSanityAttempt.isAccepted(owner: load)",
                       b"callbackBelongsToCommittedMedia(load)", b"onChooseSource: { openPanel(.sources) }"):
            if marker not in source:
                raise RuntimeError("the app-owned party must bind and revoke only a proved local player")
        if b".cancelAndDisconnect()" in source:
            raise RuntimeError("player changes cannot tear down the app-owned socket")
    for marker in (b"VortXLink.titleShareURL", b"WatchPartyClientSession.canonicalTitleToken(forPlaybackVideoID: video) == token",
                   b"captureNativeEpisodeSourceRegistry()", b"ProfileStore.activeDisabledAddons()", b"access: .publicNetwork",
                   b"list.playbackReceiptIsCurrent", b"SourceOrigin.current(for:", b'Button("Choose another source")'):
        if marker not in lobby:
            raise RuntimeError("guest lookup and choice must be current, scoped and viewer-controlled")
    for page in ("app/SourcesiOS/iOSDeepLinkHost.swift", "app/SourcesTV/RootTabView.swift"):
        unique(sources[page], b".environment(\\.watchPartyPage,")
    unique(panel, b'Button("Leave party")')
    for detail in ("app/SourcesiOS/iOSDetailView.swift", "app/SourcesTV/DetailView.swift"):
        source = sources[detail]
        for marker in (b"partyLaunch: grant", b"WatchPartyLobby.shared.sources.manualPick(videoID:",
                       b"!WatchPartyLobby.shared.isPartyPage(watchPartyPage)",
                       b"partyLaunch?.automatic == true", b"WatchPartyCatalog.directMedia("):
            if marker not in source:
                raise RuntimeError("guest launches and ordinary manual overrides must reach actual source screens")
    for source in (player, tv):
        unique(source, b"stream: curSourceStream)")
        unique(source, b"guard !watchPartySleepHold else { return }")
        if source.count(b"WatchPartyLobby.shared.foreground") < 2:
            raise RuntimeError("background players cannot accept party mutations")
    for marker in (b"SourceIndexContract.isPublicPooledHost", b"await AddonURLGuard.validate(url, access: .publicNetwork)",
                   b"phase != .idle", b"viewport.isVisible", b"Play matching source", b"page == openedPage"):
        if marker not in lobby:
            raise RuntimeError("matching needs local current viewers, visible controls and public direct media")
    unique(panel, b'Button("Turn on chat")')
    unique(panel, b'Button("Mute and clear chat")')
    messages = panel[unique(panel, b"private var messages: some View {"):].split(b"\n    }", 1)[0]
    if not (unique(messages, b"let parts = WatchPartyChatWire.parts(line.text)") <
            unique(messages, b"sender(line, nickname: parts.nickname)") <
            unique(messages, b"Text(verbatim: parts.body)")):
        raise RuntimeError("chat must render verified sender attribution and a verbatim message body")
    for marker in (b'Text(verbatim: nickname).fontWeight(.semibold)', b'Text(line.mine ? "You" : "Party member")',
                   b'let parts = WatchPartyChatWire.parts(latest.text)'):
        unique(panel, marker)
    end_button = panel[unique(panel, b'model.endPartyForEveryone()'):].split(b'}', 1)[0]
    if b'onClose()' in end_button:
        raise RuntimeError("the panel must stay visible until End is acknowledged")
    unique(panel, b'.onValueChange(of: model.endedForEveryone) { ended in if ended { onClose() } }')
    for marker in (b'Label("Resume party"', b'Label("New invitation"', b'Button("Take a break")',
                   b'kSecAttrAccessibleWhenUnlockedThisDeviceOnly', b'kSecAttrSynchronizable as String: false',
                   b'24 hours', b'30 minutes'):
        if marker not in panel:
            raise RuntimeError("missing party lifetime, host return or device-only storage protection")
    for source in (player, tv):
        seek = source[unique(source, b'private func issueSeek(to target: Double, reason: String)'):].split(b'\n    }', 1)[0]
        if not all(marker in seek for marker in (b'"chapter"', b'"restart"', b'"skip', b'"automatic-skip"', b'WatchPartyControl("seek"')):
            raise RuntimeError("host chapter, restart and skip need an immediate encrypted update")
    for source, model, dismiss in ((player, b'watchPartyPanelModel', b'invalidateWatchPartyOwner'),
                                   (tv, b'watchPartyModel', b'invalidateWatchParty')):
        unique(source, b'segment: !allowed || ' + model + b'?.isFollowing == true ? nil : skip')
        unique(source, b'guard ' + model + b'?.isFollowing != true, delay > 0, ownsSkipCountdown,')
        owner = source[unique(source, b'private var ownsSkipCountdown: Bool {'):].split(b'\n    }', 1)[0]
        unique(owner, b'if partyLobby.connected || ' + model + b'?.connected == true {\n'
                      b'            return ' + model + b'?.isHost == true && ' + model + b'?.canUseRoom == true')
        apply = source[unique(source, b'private func applyWatchPartyControl('):].split(b'\n    }', 1)[0]
        if not (unique(apply, b'WatchPartyPlaybackAdjustment(control, currentTime: currentTime, duration: duration, timing: timing)') <
                unique(apply, b'watchedDwell.reset()') < unique(apply, b'issueSeek(to: target,')):
            raise RuntimeError("both Apple players must validate local duration and reset dwell before a party seek")
        timer = source[unique(source, b'private func armSleep(minutes: Int?, atEpisodeEnd: Bool)'):].split(b'\n    }', 1)[0]
        detach = b'if ' + model + b' != nil { ' + dismiss + b'() }'
        if unique(timer, detach) >= timer.index(b'if !isPaused { viewerPause() }'):
            raise RuntimeError("a host heartbeat must not override a guest sleep timer")
        if b'.endPartyForEveryone()' in source:
            raise RuntimeError("implicit player lifecycle changes must not close a remote room")
    prompt = player[unique(player, b'private func presentStillWatching('):].split(b'\n    }', 1)[0]
    context = player[unique(player, b'private var currentWatchPartyContext:'):].split(b'\n    }', 1)[0]
    if (b'!stillWatchingPrompt' not in context or
            unique(prompt, b'if watchPartyPanelModel != nil { invalidateWatchPartyOwner() }') >=
            unique(prompt, b'if !isPaused { viewerPause() }')):
        raise RuntimeError("the idle prompt must detach locally before pausing and block new control admission")
    close = player[unique(player, b'WatchPartyRoomPanel(model: watchPartyPanelModel, onClose: {'):].split(b'})', 1)[0]
    if unique(close, b'watchPartyPanelModel.closePanel()') >= unique(close, b'showWatchParty = false'):
        raise RuntimeError("pending connections must be cancelled before dismissing the sheet")
    unique(panel, b'.interactiveDismissDisabled(model.isBusy || model.isChecking || model.isPairingChatPhone)')
    for marker in (b'put("watchPartyBeta2", f.watchPartyBeta2)',):
        unique(config, marker)
    for marker in (b'isFeatureOn("watchPartyBeta2", default: true)', b'Label("Start a party"',
                   b'Label("Join a party"', b'Button("Join")', b'PasteButton(payloadType: String.self)',
                   b'Label("Pair by phone"', b'await model.confirm(preview.id)'):
        unique(panel, marker)
    if b'Pasteboard.general' in panel or b'Text(invite.absoluteString)' in panel:
        raise RuntimeError("only explicit system paste and private sharing are allowed")
    for marker in (b'controlButton("person.2.fill", PlayerTimeChrome.control("Watch Party")) { beginWatchParty() }',
                   b'.sheet(isPresented: $showWatchParty, onDismiss: closeWatchPartyPanel)',
                   b'guard room.owns(watchPartyOwnerGeneration) else { return }'):
        unique(player, marker)
    for marker in (b'if canOpenWatchParty { ctrlButton(.watchParty, "person.2.fill") }',
                   b'case .watchParty: openWatchPartyPanel()', b'case .watchParty: return PlayerTimeChrome.control("Watch Party")',
                   b'if canOpenWatchParty { c.append(.watchParty) }', b'case .watchParty: return "watch-party"',
                   b'controls.append(contentsOf: buttonRow)', b'let phone = model.phoneCodeURL'):
        unique(tv, marker)
    for order in ((b'var c: [Control] = [.settings]', b'if canOpenWatchParty { c.append(.watchParty) }',
                   b'c.append(contentsOf: [.aspect, .playback])'),
                  (b'ctrlButton(.settings, "gearshape.fill")', b'ctrlButton(.watchParty, "person.2.fill")',
                   b'ctrlButton(.aspect, "aspectratio")')):
        start, middle, finish = (unique(tv, marker) for marker in order)
        if not start < middle < finish:
            raise RuntimeError("TV party shortcut and D-pad order must agree between Settings and Aspect")
    if (tv.count(b'[Control.close, .timeLabel] + buttonRow + [.scrub]') != 2
            or b'controls.append(.watchParty)' in tv or b'watchPartyShortcut' in tv
            or b'case .close, .watchParty:' in tv):
        raise RuntimeError("TV accessibility focus and activation must reach a single transport shortcut")
    panel_open = tv[unique(tv, b'private func openWatchPartyPanel()'):unique(tv, b'private func closeWatchPartyPanel()')]
    if b'hideTask?.cancel()' in panel_open or b'if returnToShortcut && canOpenWatchParty {' not in tv:
        raise RuntimeError("TV Watch Party must preserve auto-hide and restore eligible transport focus")
    # First Select starts without a room. SwiftUI can defer a State read until the next render.
    attach = tv[unique(tv, b'private func attachWatchPartyPlayer('):unique(tv, b'private func openWatchPartyPanel()')]
    path = [unique(attach, key) for key in (b'let id = watchPartyOwner.bind(load: load, auth: auth)',
            b'model.attach(id, current:', b'guard model.owns(id)', b'watchPartyModel = model')]
    if path != sorted(path) or b'invalidateWatchParty()' in attach or b'watchPartyAuthWitness' in tv:
        raise RuntimeError("first Select must bind a complete owner before publishing the room without resetting focus")
    if unique(panel_open, b'attachWatchPartyPlayer(room)') >= unique(panel_open, b'showWatchParty = true'):
        raise RuntimeError("direct activation must present the bound room")
    context = tv[unique(tv, b'private func currentWatchPartyContext()'):unique(tv, b'private func restoreWatchPartyPlayer()')]
    for marker in (b'watchPartyCommittedLoad == binding.load', b'binding.load.target.stillOwnsCurrentContext(core: core)',
                   b'isCurrentWatchPartyAuth(binding.auth)', b'binding.auth.profileID == ProfileStore.shared.activeID',
                   b'localOwnerGeneration: binding.generation'):
        unique(context, marker)
    detach = tv[unique(tv, b'private func detachWatchPartyPlayer()'):unique(tv, b'private func invalidateWatchParty()')]
    if unique(detach, b'showWatchParty = false') >= unique(detach, b'watchPartyModel = nil'):
        raise RuntimeError("a rejected rebind must leave the remote available when the panel has no model")
    print("player entries: Apple controls and beta-only admission verified", flush=True)


def write_json(path, value):
    with path.open("x", encoding="utf-8") as stream:
        stream.write(json.dumps(value, sort_keys=True, indent=2) + "\n")


def main():
    if sys.platform != "darwin" or platform.machine() not in ("arm64", "x86_64"):
        raise RuntimeError("requires macOS with an Apple Swift 6 toolchain and macOS SDK")
    for path in (ROOT / "app", ROOT / "app/_build", BUILD):
        if path.is_symlink():
            raise RuntimeError("build output symlinks are not supported")
    ignore_marker = BUILD / ".gitignore"
    if ignore_marker.is_symlink() or not ignore_marker.is_file():
        raise RuntimeError("place the complete regression sources, including the build ignore marker")
    BUILD.mkdir(parents=True, exist_ok=True)
    if not BUILD.resolve().is_relative_to(ROOT):
        raise RuntimeError("build output must remain in this repository")
    lock_path = BUILD / "runner.lock"
    if lock_path.is_symlink():
        raise RuntimeError("build lock symlink is not supported")
    with lock_path.open("a") as lock:
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            raise RuntimeError("another watch-party regression runner owns the module cache") from None
        run = Path(tempfile.mkdtemp(prefix="run-", dir=BUILD))
        cache = BUILD / "module-cache"
        if cache.is_symlink():
            raise RuntimeError("module cache symlink is not supported")
        cache.mkdir(exist_ok=True)
        temporary = run / "tmp"
        temporary.mkdir()
        environment = os.environ.copy()
        environment.update(TMPDIR=str(temporary), CLANG_MODULE_CACHE_PATH=str(cache),
                           SWIFT_MODULE_CACHE_PATH=str(cache))
        before = read_sources()
        result = {"scope": "Apple player routing and actual Session and panel-model schedules with synthetic transport",
                  "steps": [], "exit": 1}
        try:
            verify_player_entries(before)
            version, build = app_release(before["app/project.yml"])
            environment.update(PARTY_TEST_APP_VERSION=version, PARTY_TEST_APP_BUILD=build)
            auth, auth_record = prefix(before[str(SOURCE / "VortXSyncManager.swift")],
                b"import Foundation\nimport CoreFoundation\n#if !CREDENTIAL_RETRY_COORDINATOR_STANDALONE\n",
                b"#if !CREDENTIAL_RETRY_COORDINATOR_STANDALONE\n\n/// Bridges the thread-agnostic",
                (b"struct VortXWatchPartyAuthSnapshot:", b"enum VortXWatchPartyAuthCapturePolicy {",
                 b"final class VortXWatchPartyProfileEpoch:"))
            model, model_record = prefix(before[str(SOURCE / "WatchPartyRoomPanel.swift")],
                b"import SwiftUI\n", b"struct WatchPartyRoomPanel: View {\n",
                (b"@MainActor\nfinal class WatchPartyPanelModel: ObservableObject {",))
            intent, intent_record = prefix(before[str(SOURCE / "WatchPartyLobby.swift")],
                b"import SwiftUI\nimport Combine\n", b"/// Only the page actually presented",
                (b"struct WatchPartySourceLaunch {", b"final class WatchPartyGuestIntent {"))
            intent_path = run / "WatchPartyGuestIntent.swift"
            auth_path, model_path = run / "AuthHelpers.swift", run / "WatchPartyPanelModel.swift"
            for path, data in ((auth_path, auth), (model_path, model), (intent_path, intent)):
                with path.open("xb") as stream:
                    stream.write(data)
                if path.read_bytes() != data:
                    raise RuntimeError("generated genuine source readback failed")
            auth_record.update(sourcePath=str(SOURCE / "VortXSyncManager.swift"),
                               generatedPath=str(auth_path.relative_to(ROOT)))
            model_record.update(sourcePath=str(SOURCE / "WatchPartyRoomPanel.swift"),
                                generatedPath=str(model_path.relative_to(ROOT)))
            intent_record.update(sourcePath=str(SOURCE / "WatchPartyLobby.swift"),
                                 generatedPath=str(intent_path.relative_to(ROOT)))
            write_json(run / "sources.json", {"wholeSources": identities(before), "guestIntent": intent_record,
                "auth": auth_record, "model": model_record, "sourceRewritten": False})
            compiler = subprocess.check_output(["/usr/bin/xcrun", "--find", "swiftc"], text=True).strip()
            sdk = subprocess.check_output(["/usr/bin/xcrun", "--sdk", "macosx", "--show-sdk-path"], text=True).strip()
            flags = ["-j", "1", "-swift-version", "6", "-strict-concurrency=complete", "-warnings-as-errors",
                     "-target", platform.machine() + "-apple-macos13.0", "-parse-as-library",
                     "-D", "CREDENTIAL_RETRY_COORDINATOR_STANDALONE", "-D", "WATCH_PARTY_ASYNC_TESTS",
                     "-sdk", sdk, "-module-cache-path", str(cache.relative_to(ROOT))]
            result["toolchain"] = {"compiler": compiler, "sdk": sdk, "flags": flags}
            common = COMMON[:3] + [auth_path.relative_to(ROOT)] + COMMON[3:]
            suites = [
                ("chat", [SOURCE / "WatchPartyChat.swift", CHAT_TESTS]),
                ("phone", [SOURCE / "WatchPartyPhone.swift", PHONE_TESTS]),
                ("session", common + HELPERS + [TESTS / "WatchPartyClientSessionAsyncTests.swift"]),
                ("model", common + [SOURCE / "WatchPartyReplayObligation.swift", SOURCE / "WatchPartyInviteLink.swift",
                                    model_path.relative_to(ROOT), intent_path.relative_to(ROOT)] + HELPERS + [TESTS / "WatchPartyPanelModelAsyncTests.swift"])]
            for name, sources in suites:
                binary = run / (name + "-tests")
                commands = [(name + "-compile", [compiler] + flags + [str(path) for path in sources] +
                             ["-o", str(binary.relative_to(ROOT))]), (name + "-run", [str(binary)])]
                for label, argv in commands:
                    result["phase"] = label
                    log = run / (label + ".log")
                    with log.open("xb") as stream:
                        completed = subprocess.run(argv, cwd=ROOT, env=environment, stdout=stream,
                                                   stderr=subprocess.STDOUT, timeout=180)
                    result["steps"].append({"name": label, "exit": completed.returncode,
                                            "log": str(log.relative_to(ROOT))})
                    print(label + ": exit " + str(completed.returncode), flush=True)
                    if completed.returncode != 0:
                        print(log.read_text(errors="replace"), end="")
                        return 1
            result["exit"] = 0
            result["phase"] = "complete"
        finally:
            after = read_sources()
            result["sourcesConserved"] = identities(after) == identities(before)
            if not result["sourcesConserved"]:
                result["exit"] = 1
            write_json(run / "result.json", result)
            print("Retained regression receipt: " + str(run.relative_to(ROOT)), flush=True)
        return result["exit"]


if __name__ == "__main__":
    sys.exit(main())
