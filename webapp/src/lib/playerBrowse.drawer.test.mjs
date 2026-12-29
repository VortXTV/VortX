import test from "node:test";
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { fresh } from "./auth-adoption.fixtures.mjs";
import { createFakeDom, FakeEvent } from "./fixtures/fakeDom.mjs";

const css = readFileSync(new URL("../styles/playerBrowse.css", import.meta.url), "utf8");

test("the desktop and inline launchers clear the system gesture area", () => {
  assert.match(css, /#player > \.pb-opener\s*\{[^}]*bottom: [^;]*env\(safe-area-inset-bottom/);
  assert.match(css, /\.pl-bottom > \.pb-opener\s*\{[^}]*env\(safe-area-inset-bottom/);
  assert.match(css, /\.pl-upcoming \.pb-opener\s*\{[^}]*bottom: [^;]*env\(safe-area-inset-bottom/);
});

test("wide cards have rounded artwork and reserve space for the TV lift and ring", () => {
  assert.match(css, /\.pb-art\s*\{[^}]*border-radius:\s*var\(--pb-radius\)/);
  assert.match(css, /html\.tv \.pb-titles\s*\{[^}]*--pb-radius: 26px/);
  assert.match(css, /html\.tv \.pb-titles \.pb-strip\s*\{[^}]*390px/);
  assert.match(css, /\.pb-titles \.pb-strip\s*\{[^}]*padding:[^;]*var\(--pb-gutter\)/);
  assert.match(css, /prefers-reduced-motion: no-preference[\s\S]*?\.pb-card:focus\s*\{[^}]*scale\(/);
  assert.doesNotMatch(css, /\.pb-card:hover[^{}]*\{[^}]*transform:/, "stationary cursors cannot lift a second card");
});

test("revealed episodes use a wide series fallback, but a late image error cannot unmask a hidden card", async () => {
  const { query } = await fresh();
  globalThis.HTMLElement = globalThis.HTMLButtonElement = class {};
  const { document, FakeElement } = createFakeDom({ Base: HTMLElement });
  globalThis.document = document;
  FakeElement.prototype.append = function(...nodes) { for (const node of nodes) this.appendChild(node); };
  FakeElement.prototype.replaceChildren = function(...nodes) { this.textContent = ""; this.append(...nodes); };
  const host = document.body.appendChild(document.createElement("div"));
  host.innerHTML = '<button id="pl-browse"></button>';
  const { mountPlayerBrowser } = await import("./playerBrowseView.ts" + query);
  const background = "https://art.invalid/wide", poster = "https://art.invalid/poster";
  const episodes = [
    { id: "a", season: 1, episode: 1 },
    { id: "b", season: 1, episode: 2, thumbnail: "https://art.invalid/still", rating: 7.2, title: "Hidden" },
  ];
  const drawer = mountPlayerBrowser(host, {
    item: { type: "series", id: "series", name: "Show", background, poster },
    current: () => true, metadataKey: () => "", episode: episodes[0], episodes: () => episodes,
    watched: () => new Set(), related: async () => [], play: () => assert.fail("selection must only reveal"),
  }, { allowed: () => true, seconds: () => 20, show() {} });
  try {
    assert.ok(drawer.open("titles", true));
    const [first, next] = host.querySelectorAll(".pb-episode");
    const picture = el => el.querySelector(".pb-image");
    assert.equal(picture(first)?.src, background);
    assert.equal(picture(next), null);
    assert.doesNotMatch(next.textContent, /Hidden/);
    next.onclick();
    assert.equal(picture(next).src, episodes[1].thumbnail);
    picture(next).dispatchEvent(new FakeEvent("error"));
    assert.equal(picture(next)?.src, background);
    assert.match(next.textContent, /7\.2/);
    picture(next).dispatchEvent(new FakeEvent("error"));
    const last = picture(next);
    assert.equal(last.src, poster);
    assert.ok(last.classList.contains("pb-fit"));
    next.onblur();
    last.dispatchEvent(new FakeEvent("error"));
    assert.equal(picture(next), null);
    assert.ok(next.querySelector(".pb-concealed"));
    assert.doesNotMatch(next.textContent, /Hidden/);
  } finally { drawer.dispose(); }
});
