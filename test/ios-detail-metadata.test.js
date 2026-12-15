"use strict";
const assert = require("node:assert/strict");
const { readFileSync } = require("node:fs");
const { join } = require("node:path");
const { test } = require("node:test");

const detail = readFileSync(join(__dirname, "../app/SourcesiOS/iOSDetailView.swift"), "utf8");
function section(start, end) {
    const a = detail.indexOf(start);
    const b = detail.indexOf(end, a + start.length);
    assert(a >= 0 && b > a, "Missing section beginning " + start);
    return detail.slice(a, b).replace(/\/\/[^\n]*/g, "").replace(/\s+/g, " ");
}

// On a cold title push Swift asks for both alternatives' metadata, even for a movie.
// Erasing the outer screen or wrapping the conditional as a whole leaves that work intact.
test("mobile detail bounds the episode and source types before the conditional joins them", () => {
    const page = section("private var detailScene: AnyView", "private var detailLifecycle:");
    const start = page.indexOf("if isEpisodic {");
    const end = page.indexOf("whereToWatchSection", start);
    assert(start > 0 && end > start);
    const fork = page.slice(start, end);
    assert.match(fork, /PlaybackCoveredFreeze\(isSuspended: episodeSectionSuspended\) \{ AnyView\(episodeList\(viewportWidth: geo\.size\.width, pageProxy: proxy\)\) \} \.equatable\(\)/,
        "keep the rail lazy while covered and out of the combined metadata");
    assert.match(fork, /else \{ AnyView\(sourceSection\.id\(Self\.sourcesAnchor\) \.frame\(maxWidth: geo\.size\.width > Theme\.Space\.wideLayoutMinWidth \? Theme\.Space\.contentColumn : \.infinity\) \.frame\(maxWidth: \.infinity\)\)/,
        "erase movie sources with the jump target and both width constraints intact");
    assert(page.includes("proxy.scrollTo(Self.sourcesAnchor, anchor: .top)"));
    assert(page.includes(".coordinateSpace(name: Self.detailScrollSpace)"));
    assert(page.includes(".overlay(alignment: .top) { pinnedSeasonStrip(proxy: proxy) }"));
});

test("the grid and scrolling episode rail are bounded as sections, never per card", () => {
    const layout = section("@ViewBuilder private func episodeList(", "/// The per-card actions disc");
    assert.match(layout, /AnyView\(episodeGrid\(visibleEpisodes, watched: watched, viewportWidth: viewportWidth, facts: cardFacts\)\)/);
    assert.match(layout, /AnyView\(ScrollViewReader \{ railProxy in VStack/);
    assert(layout.includes("pageProxy.scrollTo(focusRequest.ids[index], anchor: .center)"));
    assert(layout.includes("railProxy.scrollTo(focusRequest.ids[index], anchor: .leading)"));
    assert(layout.includes("LazyHStack(") && layout.includes(".id(v.id)"));
    assert(!layout.includes("AnyView(episodeRow("));
});
