"use strict";
const assert = require("node:assert/strict");
const { readFileSync } = require("node:fs");
const { join } = require("node:path");
const { test } = require("node:test");

const read = path => readFileSync(join(__dirname, "../app", path), "utf8").replace(/\/\/[^\n]*/g, "");
const root = read("SourcesiOS/iOSRootView.swift");
const hero = read("SourcesiOS/FeaturedHeroView.swift");
const room = read("SourcesShared/WatchPartyRoomPanel.swift");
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
    for (const area of [actions, nav, hero]) {
        assert.match(area, /#if os\(macOS\)\s*\.vortxGlass\(in: Capsule\(\),[^)]*role: \.chrome\)/);
    }
    assert.match(lobby, /#if os\(macOS\) \|\| os\(tvOS\)\s*\.buttonStyle\(ChipButtonStyle\(selected: lobby.connected, profileTinted: true\)\)/);
    assert.equal((root.match(/\.vortxGlassControl\(in: Circle\(\)\)/g) || []).length, 2);
});

test("both Mac room presenters use one translucent sheet with accessible fallback", () => {
    for (const source of [lobby, player]) {
        const section = source.slice(source.indexOf("WatchPartyRoomPanel(model:"));
        assert.match(section.slice(0, 820), /#if os\(macOS\)\s*\.modifier\(MacWatchPartySheet\(\)\)/);
    }
    assert(room.includes("@GlassDeviceTier private var tier"));
    assert.match(room, /\.presentationBackground \{\s*switch tier \{\s*case \.solid:\s*Theme\.Palette\.canvas/);
    assert.match(room, /case \.frost, \.liquid:\s*Rectangle\(\).fill\(\.ultraThinMaterial\)/);
    assert.match(room, /\.padding\(24\)\s*#if !os\(macOS\)\s*\.vortxGlass\(/, "no second grey panel over the Mac sheet");
});
