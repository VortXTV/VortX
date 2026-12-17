"use strict";
const assert = require("node:assert/strict");
const { readFileSync } = require("node:fs");
const { join } = require("node:path");
const { test } = require("node:test");

const read = path => readFileSync(join(__dirname, "../app", path), "utf8").replace(/\/\/[^\n]*/g, "");
const root = read("SourcesiOS/iOSRootView.swift");
const hero = read("SourcesiOS/FeaturedHeroView.swift");
const room = read("SourcesShared/WatchPartyRoomPanel.swift");
const glass = read("SourcesShared/GlassStyle.swift");
const lobby = read("SourcesShared/WatchPartyLobby.swift");
const player = read("Sources/PlayerScreen.swift");

function between(source, first, next) {
    const start = source.indexOf(first);
    const end = source.indexOf(next, start + first.length);
    assert(start >= 0 && end > start, "missing source region beginning " + first);
    return source.slice(start, end);
}

test("Mac Home modes share the floating navigation and leave the scroll view under it", () => {
    const tabs = between(root, "private var measuredTabContent:", "private var watchPartyControl:");
    const mac = between(tabs, "#if os(macOS)", "#else");
    assert(mac.includes("selectedTabContent") && !mac.includes("browseActions"));
    assert(tabs.includes("browseActions\n                selectedTabContent"), "keep mobile layout");
    const nav = between(root, "private var cinematicTopBar:", "private var horizontalTabBar:");
    assert.match(nav, /cinematicNavigationRow\s*#if os\(macOS\)\s*if showsHomeModes \{ browseActions \}/);
    const modes = nav.indexOf("browseActions");
    assert(modes >= 0 && nav.indexOf("CinemaNavigationHeightKey.self") > modes);
    const search = nav.indexOf(".popover(isPresented: $macSearchPresented)");
    assert(search >= 0 && nav.indexOf("watchPartyControl") > search, "Watch Party follows Search");
    assert(!nav.includes("Theme.Palette.canvas"));
    assert(root.includes("tab == .home && mergeHomeDiscover && !hideDiscoverTab && !homeHasDestination"));
});

test("Mac navigation and actions use the app glass gate", () => {
    const actions = between(root, "private var browseActions:", "private func homeModeButton(");
    const nav = between(root, "private var horizontalTabBar:", "private var horizontalTabItems:");
    assert.match(nav, /\.vortxNavigationGlass\(in: Capsule\(\)\)/);
    assert.match(glass, /func vortxNavigationGlass[\s\S]*?role: \.chrome,\s*faceTint: Theme\.Palette\.accent\.opacity\(VortXGlass\.navigationTint\)/);
    for (const area of [actions, hero]) {
        assert.match(area, /#if os\(macOS\)\s*\.vortxGlass\(in: Capsule\(\),[^)]*role: \.chrome\)/);
    }
    const entry = between(lobby, "private var entryButton:", "var body:");
    assert.match(entry, /\.buttonStyle\(ChipButtonStyle\(selected: lobby.connected, profileTinted: true, overArtwork: meta == nil\)\)/);
    assert.doesNotMatch(entry, /#if|\.background\(|\.bordered/);
    const disc = between(glass, "func vortxNavigationDisc()", "func vortxUpNextPanel(");
    assert.match(disc, /\.vortxNavigationGlass\(in: Circle\(\), shadow: \.disc\)/);
    assert.match(disc, /\.contentShape\(Circle\(\)\)/);
    for (const action of [
        between(root, "private var controllerMenuButton:", "private var controllerNavigationShell:"),
        between(root, "Button { macSearchPresented = true } label:", ".help(\"Search (⌘F)\")"),
        between(root, "private var profileSwitchButton:", "private func compactTabLabel("),
    ]) {
        assert.match(action, /\.frame\(width: 44, height: 44\)\s*\.vortxNavigationDisc\(\)/);
    }
});

test("both Mac room presenters use one translucent sheet with accessible fallback", () => {
    for (const source of [lobby, player]) {
        const section = source.slice(source.indexOf("WatchPartyRoomPanel(model:"));
        assert.match(section.slice(0, 820), /#if os\(macOS\)\s*\.modifier\(MacWatchPartySheet\(\)\)/);
    }
    const sheet = room.slice(room.indexOf("struct MacWatchPartySheet:"));
    assert.match(sheet, /\.vortxDialogSurface\(\)/);
    const surface = between(glass, "struct VortXDialogSurface:", "func vortxDialogSurface()");
    assert(surface.includes("@GlassDeviceTier private var tier"));
    assert.match(surface, /switch tier \{\s*case \.solid:\s*Theme\.Palette\.canvas/);
    assert.match(surface, /case \.frost:\s*Rectangle\(\).fill\(\.ultraThinMaterial\)\.opacity\(VortXGlass\.frostOpacity\)/);
    assert.match(surface, /case \.liquid:\s*VortXGlass\.liquidGlass\(Color\.clear, in: Rectangle\(\)\)/);
    assert.match(surface, /pane\.presentationBackground \{ surface\.ignoresSafeArea\(\) \}/);
    assert.match(surface, /else \{\s*pane\.background \{ surface\.ignoresSafeArea\(\) \}/);
    const roomBody = between(room, "struct WatchPartyRoomPanel: View", "model.reviewPending()");
    const content = roomBody.split(".vortxGlassPanel(in: RoundedRectangle(cornerRadius: 32")[1].split("#else")[1];
    assert(content.includes(".buttonStyle(ChipButtonStyle("));
    assert.doesNotMatch(content, /\.background|\.vortxGlass|\.bordered/, "one sheet surface behind room content");
});
