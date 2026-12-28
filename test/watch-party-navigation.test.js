"use strict";
const { test } = require("node:test");
const assert = require("node:assert/strict");
const { readFileSync } = require("node:fs");
const { join } = require("node:path");
const read = name => readFileSync(join(__dirname, "../app", name + ".swift"), "utf8").replace(/\/\/[^\n]*/g, "");
const phone = read("SourcesiOS/iOSRootView");
const tv = read("SourcesTV/RootTabView");
const lobby = read("SourcesShared/WatchPartyLobby");
const panel = read("SourcesShared/WatchPartyRoomPanel");
const presentation = read("SourcesTV/TVPlayerView").split("struct TVWatchPartyRoomPresentation: View")[1]?.split("private struct TVWatchPartyQR:")[0];

test("each phone tab has a toolbar action alongside a centred brand, with no separate action row", () => {
    const toolbar = phone.split("func stremioWordmarkTitle(")[1].split(".toolbarBackground(")[0];
    assert.ok(toolbar.includes("ToolbarItem(placement: .principal)") && toolbar.includes("VortXWordmark("));
    assert.ok(toolbar.includes("isActive, showsPhoneParty, UIDevice.current.userInterfaceIdiom == .phone"));
    assert.ok(toolbar.includes("ToolbarItem(placement: .primaryAction)") && toolbar.includes("WatchPartyBrowseButton(iconOnly: true)"));
    assert.ok(phone.includes("if !usesPhoneToolbar {") && !phone.includes("if !usesPhoneToolbar ||"));
    assert.ok(phone.includes('stremioWordmarkTitle(String(localized: "Home"), isActive: isActive, showsPhoneParty: false)'));
    for (const tab of ["Search", "Library", "Discover"]) {
        assert.ok(phone.includes('stremioWordmarkTitle(String(localized: "' + tab + '"), isActive: isActive, showsPhoneParty: path.isEmpty)'), tab);
    }
    assert.equal(phone.split("WatchPartyBrowseButton(iconOnly: true)").length - 1, 2);
    assert.ok(read("SourcesiOS/iOSLiveView").includes('stremioWordmarkTitle("Live TV", showsPhoneParty: path.isEmpty)'));
    assert.ok(read("SourcesShared/AddonsView").includes('.phonePartyTitle(String(localized: "Add-ons"))'));
    assert.ok(read("SourcesiOS/iOSSettingsView").includes('.phonePartyTitle(String(localized: "Settings"))'));
});

test("TV uses a genuine gated destination after Settings and no party footer", () => {
    const tabs = tv.split("private var browsingTabs:")[1].split("// Back/Menu floor")[0];
    assert.ok(/Label\("Settings"[^]*?\.tag\(5\)\s*if showsPartyTab \{[^]*?TVWatchPartyTab[^]*?Label\("Watch Party"[^]*?\.tag\(7\)/.test(tabs));
    assert.ok(tv.includes("launchReady && partyLobby.eligible") && tv.includes("if !visible, selection == 7 { selection = 0 }"));
    assert.ok(tv.includes("if engineVisible(7)") && tv.includes("room === lobby.model") && tv.includes("lobby.open()"));
    assert.ok(!/WatchPartyShellBar\(|WatchPartyBrowseStatus\(/.test(tv));
    assert.ok(!tv.split("private struct TVWatchPartyTab:")[1].includes("cancelAndDisconnect()"));
});

test("Apple TV detail and Home party actions inherit the compact glass control", () => {
    const entry = lobby.split("private var entryButton:")[1].split("var body:")[0];
    assert.doesNotMatch(entry, /\.font\(|\.background\(|\.bordered/, "all platforms inherit the shared chip sizing and material");
    assert.ok(entry.includes(".buttonStyle(ChipButtonStyle(selected: lobby.connected, profileTinted: true, overArtwork: meta == nil))"));
    const home = read("SourcesTV/HomeView").split("private struct TVHomeActions:")[1].split("\n}")[0];
    assert.match(home, /if isActive, lobby\.eligible, let activation \{\s*Button \{ activation\.wrappedValue = UUID\(\) \}/);
    assert.ok(home.includes(".buttonStyle(ChipButtonStyle(selected: lobby.connected, profileTinted: true))"));
    assert.ok(home.includes(".focusSection()"));
});

test("connected TV room separates choice from room controls and keeps all actions reachable", () => {
    assert.ok(panel.includes("TVPartyButtonStyle()") && panel.includes(".focusEffectDisabled()"));
    assert.ok(panel.includes("HStack(alignment: .top") && panel.includes("WatchPartySelectionCard("));
    assert.ok(panel.includes("Theme.Typography.sectionTitle") && !panel.includes(".frame(maxWidth: 880, alignment: .leading)"));
    assert.ok(panel.includes("model.endPartyForEveryone()") && panel.includes(".confirmationDialog("));
    assert.ok(lobby.includes("Text(verbatim: card.overview)") && lobby.includes(".lineLimit(3)"));
    assert.ok(presentation.includes("ScrollView") && !presentation.includes("canvas.opacity(0.94)"));
    assert.ok(presentation.includes("showInviteQR = false") && presentation.includes("model.stopPhonePairing()"));
});

test("backup status lives with backup actions and distinguishes pending changes", () => {
    for (const file of ["SourcesiOS/iOSSettingsView", "SourcesTV/SettingsView"]) {
        const settings = read(file);
        assert.ok(!/Moving day|seedingBanner|seedingSection/.test(settings));
        assert.ok(settings.split("private var backupSection:")[1].slice(0, 180).includes("backupStatus"));
        assert.ok(settings.includes("MoveSeeding.backedUpLine(") && settings.includes("pendingSettingsMessage: vortxSync.pendingSettingsMessage"));
        assert.ok(settings.includes("MoveSeeding.lastSyncLine(") && settings.includes("pushThisDeviceForSyncNow()"));
    }
    assert.ok(!read("SourcesShared/MoveSeeding").includes("moving to a new home soon"));
});

test("room binding and teardown belong to a stable TV host while availability loads", () => {
    const tab = tv.split("private struct TVWatchPartyTab:")[1];
    assert.ok(/let ready = mounted && phase == \.active\s*ZStack \{\s*if let room, room === lobby.model/.test(tab));
    assert.ok(/\.onAppear \{ mounted = true \}\s*\.task\(id: ready\) \{\s*guard ready, !Task\.isCancelled/.test(tab));
    assert.ok(/\.onDisappear \{\s*mounted = false/.test(tab));
    assert.ok(/\.onValueChange\(of: pending\.revision\) \{ _ in\s*guard panelVisible else \{ return \}/.test(panel));
    assert.ok(panel.includes("panelVisible = true") && panel.includes("panelVisible = false"));
    assert.ok(tab.includes(".onDisappear") && tab.includes("closePanel()"));
});

test("TV descriptions use their reserved height and messages are reachable with a remote", () => {
    const party = lobby.split("struct WatchPartySelectionCard:")[1].split("struct WatchPartySourceChoice:")[0];
    assert.ok(/\.lineLimit\(3\)\s*\.fixedSize\(horizontal: false, vertical: true\)/.test(party));
    assert.ok(/\.lineLimit\(2\)\s*\.fixedSize\(horizontal: false, vertical: true\)/.test(party));
    const chat = panel.split("private struct WatchPartyChatSection:")[1].split("extension WatchPartyPanelModel")[0];
    assert.ok(chat.includes("chat.lines.last") && chat.includes("showMessages.toggle()"));
    assert.ok(chat.includes("ForEach(chat.lines.suffix(hideChat != nil && !chat.canWrite ? 3 : chat.lines.count))"));
    assert.ok(chat.includes(".focusable(hideChat == nil)") && chat.includes(".focused($focusedMessage, equals: line.id)"));
    assert.ok(panel.includes(".allowsHitTesting(false)"), "the three-line overlay leaves remote input with the player");
    assert.ok(chat.includes("focusedMessage == line.id"), "the focused message must be visible");
});

test("the Live TV stub follows the actual navigation API", () => {
    const signature = phone.match(/func stremioWordmarkTitle\([^\n]+ -> some View/)[0];
    assert.ok(read("Tests/LiveViewStubs").includes(signature));
});

test("wide iPad uses a single shell logo and leaves the native Search bar clear when actions are hidden", () => {
    const shell = phone.split("private var mobileCinematicShell:")[1].split("CinemaCompactNavigationShell")[0];
    assert.match(shell, /measuredTabContent\.environment\(\\\.cinemaNavigationArtworkInset, navigationHeight\)\s*\.padding\(\.top, Theme\.Space\.xs\)/);
    assert.match(phone, /struct CompactBrowseWordmark: ViewModifier \{\s*@Environment\(\\\.cinemaNavigationArtworkInset\) private var shellBarHeight\s*func body\(content: Content\) -> some View \{\s*if shellBarHeight == 0 \{ content \}/);
    assert.match(phone.split("func stremioWordmarkTitle(")[1].split(".toolbarBackground(")[0], /\.modifier\(CompactBrowseWordmark\(\)\)/);
});

test("a new room grant is required before chat controls or a sidebar can appear", () => {
    const gate = lobby.split("private var activeChatTicket:")[1].split("func retire()")[0];
    for (const check of ["foreground, eligible, connected, WatchPartyPreference.enabled", "model.canUseRoom",
        "chat.mode == .on", "chat.ticket == chatTicket", "model === self.model", "model.owns(owner)",
        "guard ticket == activeChatTicket"]) assert(gate.includes(check), check);
    assert.match(lobby, /guard ticket != chatTicket else \{ return \}\s*chatTicket = ticket\s*chatExpanded = true/);
    const player = read("Sources/PlayerScreen");
    const body = player.split("private func partyChatPane(")[1].split("private var playerContent:")[0];
    assert(body.includes("partyLobby.chatExpanded ? playerChatTicket(eligible: currentWatchPartyContext != nil) : nil"));
    assert.match(player, /private func playerChatTicket\(eligible: @autoclosure \(\) -> Bool\)[^{]+\{\s*guard partyLobby\.chatTicket != nil,[^{}]*eligible\(\) else/);
    assert.match(player, /let partyAvailable = currentWatchPartyContext != nil\s*let chatTicket = playerChatTicket\(eligible: partyAvailable\)/);
    assert(body.includes("size.width < 568"), "reserve 300 points for transport beside a 268 point chat");
    assert(body.includes("AnyLayout(VStackLayout(") && body.includes("AnyLayout(HStackLayout("));
    assert.equal(body.split("partyChatPane(ticket)").length - 1, 1, "keyboard changes keep the same draft editor");
    assert.equal(body.split("PlayerLayer { playerContent }").length - 1, 1, "one video surface across rotations");
    const remote = read("SourcesTV/TVPlayerView");
    assert(remote.includes('if canOpenWatchParty { ctrlButton(.watchParty, "person.2.fill") }'));
    assert.match(remote, /if playerChatTicket != nil \{\s*ctrlButton\(\.partyChat,/);
    assert(remote.includes("if playerChatTicket != nil { c.append(.partyChat) }"));
    assert(remote.includes("if selected == .partyChat { selected = fallback }"));
    assert(remote.includes("if lastButton == .partyChat { lastButton = fallback }"));
});

test("the device switch suppresses party admission and retires pending and live sessions", () => {
    const choice = lobby.split("enum WatchPartyPreference {")[1].split("struct WatchPartySettingsToggle:")[0];
    assert(choice.includes('static let key = "vortx.watchParty.enabled"'));
    assert.match(choice, /if !enabled \{\s*_ = WatchPartyPendingInvite.shared.take\(for: nil\)\s*WatchPartyLobby.shared.retire\(\)/);
    assert(panel.includes("isBetaBuild && WatchPartyPreference.enabled && RemoteConfig.snapshot.isFeatureOn("));
    for (const route of ["SourcesTV/SettingsView", "SourcesiOS/iOSSettingsView"])
        assert(read(route).includes("WatchPartySettingsToggle()"), route);
    for (const route of ["SourcesTV/TVPlayerView", "Sources/PlayerScreen"])
        assert(read(route).includes("publisher(for: WatchPartyPreference.changed)"), route);
    assert(read("SourcesShared/SettingsBackup").includes('"vortx.watchParty.enabled"'));
});
