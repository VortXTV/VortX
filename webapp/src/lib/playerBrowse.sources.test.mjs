import test from "node:test";
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { fresh } from "./auth-adoption.fixtures.mjs";
import { createFakeDom } from "./fixtures/fakeDom.mjs";

const css = readFileSync(new URL("../styles/playerBrowse.css", import.meta.url), "utf8");
const card = /\.pb-source\s*\{([^}]+)\}/.exec(css)[1];

test("source cards have a solid base under the profile tint and distinct playing and focused edges", () => {
  assert.match(card, /background:\s*linear-gradient\(var\(--glass-fill\), var\(--glass-fill\)\), var\(--surface\)/);
  assert.match(card, /grid-template-columns:\s*minmax\(0, 1fr\)/);
  assert.match(css, /\.pb-line\s*\{[^}]*white-space:\s*pre-wrap/);
  assert.match(css, /\.pb-source > strong\s*\{[^}]*white-space:\s*pre-wrap/);
  assert.match(card, /min-height:\s*44px/);
  assert.match(css, /\.pb-source\[aria-current\]\s*\{[^}]*border-color:\s*var\(--accent-bright\)/);
  assert.match(css, /\.pb-source:focus\s*\{[^}]*outline:\s*3px solid var\(--text\)/);
});

test("full source text preserves the add-on format while removing routes, tokens and split credentials", async () => {
  const { query } = await fresh();
  const { sourceText } = await import("./playerBrowse.ts" + query);
  const title = "Secret.Garden.2026.HEVC.2160p.mkv";
  const name = "DebridAccount  •  4K";
  const description = "📦  5 GB\n\n  • English/Hindi\nDV/HDR10+";
  const hidden = ["https://private.invalid/route", "h&#116;tps&#58;//private.invalid", "query=key", "abc?query",
    "Cookie:", "hidden", "Authorization&#58;", "bad", "signature=route", "value@private.invalid",
    "www.private.invalid", "private.invalid/route", "magnet:?xt=abc", "a".repeat(64), "x:04:05:06:07:08:66"];
  assert.deepEqual(sourceText({ name, title, description: [description, ...hidden].join("\n"),
    behaviorHints: { filename: title } }, true), { label: name, description: title + "\n" + description, file: undefined });
  assert.deepEqual(sourceText({ title, description: "OK\nA&#117;thorization&#58;",
    behaviorHints: { filename: "opaque" } }, true), { label: title, description: "OK", file: undefined });
});

test("idle edges remain visible against both the source and the panel on imported colours", async () => {
  const { readLocalTheme } = await import("./localTheme.ts");
  const { parseHexColor, contrastRatio, UI_CONTRAST_FLOOR } = await import("./themeFile.ts");
  const edgeAlpha = Number(/border: 1px solid rgb\(255 255 255 \/ ([.\d]+)\)/.exec(card)[1]);
  for (const [accent, surface1] of [["#fff", "#323232"], ["#fff", "#0200a7"], ["#009a00", "#000"]]) {
    const file = { format: "vortx-theme", version: 1, colors: { accent, surface1, canvas: "#303030" } };
    const { colors } = await readLocalTheme(new Blob([JSON.stringify(file)]));
    const tint = parseHexColor(colors.accent);
    const row = parseHexColor(colors.surface1).map((channel, i) => Math.round(.9 * channel + .1 * tint[i]));
    const edge = row.map(channel => Math.floor(channel * (1 - edgeAlpha) + 255 * edgeAlpha));
    for (const under of [row, parseHexColor(colors.canvas)]) {
      assert.ok(contrastRatio(edge, under) >= UI_CONTRAST_FLOOR, `edge on ${under} for ${accent}, ${surface1}`);
    }
  }
});

test("vertical remote steps read the whole tall source before changing focus without selecting it", async () => {
  const { query } = await fresh();
  globalThis.HTMLElement = class {};
  const { document, FakeElement } = createFakeDom({ Base: globalThis.HTMLElement });
  globalThis.document = document;
  FakeElement.prototype.append = function(...nodes) { for (const node of nodes) this.appendChild(node); };
  const host = document.createElement("div");
  document.body.appendChild(host);
  host.innerHTML = '<button id="pl-sources">Sources</button>';
  const { mountPlayerBrowser } = await import("./playerBrowseView.ts" + query);
  const model = { current: () => true, item: { name: "Film" }, sources: () => [0, 1].map(index => ({
    addon: "Films", current: index === 0, stream: { name: "Edition " + index, title: "Secret.Garden.2160p.mkv",
      description: "English/Hindi\n5.1\nDV/HDR10+\nAuthorization:\nprivate-value\nhttps://private.invalid",
      behaviorHints: { filename: "Film.2026.2160p.mkv" } },
    facts: () => ({ quality: "4K", linkLabel: "Web link", pills: ["DV"], facts: ["7.29 GB"] }),
    select: () => assert.fail("navigation must not play"),
  })) };
  const browser = mountPlayerBrowser(host, model, { allowed: () => true, seconds: () => 30, show() {} });
  try {
    browser.open("sources", true);
    const panel = host.querySelector(".pb-panel");
    const [current, next] = host.querySelectorAll(".pb-source");
    assert.equal(current.getAttribute("aria-current"), "true");
    assert.match(current.textContent, /Playing.*4K.*Web link.*DV.*7\.29 GB.*Secret\.Garden.*English\/Hindi.*5\.1.*DV\/HDR10\+.*Film\.2026/s);
    assert.doesNotMatch(current.textContent, /private-value|Authorization:|private\.invalid/);
    panel.scrollTop = 0;
    panel.getBoundingClientRect = () => ({ top: 0, bottom: 400, height: 400 });
    host.querySelector(".pb-header").getBoundingClientRect = () => ({ top: 0, bottom: 60, height: 60 });
    current.getBoundingClientRect = () => ({ top: 60 - panel.scrollTop, bottom: 900 - panel.scrollTop, height: 840 });
    browser.key({ key: "ArrowDown" });
    assert.ok(document.activeElement === current);
    assert.ok(panel.scrollTop > 0 && panel.scrollTop < 340, "the next view overlaps the previous one");
    browser.gamepad({ action: "moveDown" });
    assert.ok(document.activeElement === current);
    assert.ok(current.getBoundingClientRect().bottom <= 401);
    browser.key({ key: "ArrowDown" });
    assert.ok(document.activeElement === next);
    browser.gamepad({ action: "moveUp" });
    assert.ok(document.activeElement === current);
    browser.key({ key: "ArrowUp" });
    assert.ok(document.activeElement === current && panel.scrollTop > 0 && panel.scrollTop < 340);
    browser.gamepad({ action: "moveUp" });
    assert.ok(document.activeElement === current && panel.scrollTop <= 1);
    browser.key({ key: "ArrowRight" });
    assert.ok(document.activeElement === next, "horizontal steps stay direct");
    browser.key({ key: "GoBack" });
    assert.ok(document.activeElement === host.querySelector("#pl-sources"));
  } finally {
    browser.dispose();
  }
});

test("the mirrored source drawer moves Left to the next choice without changing its action", async () => {
  const { query } = await fresh();
  globalThis.HTMLElement = class {};
  const { document, FakeElement } = createFakeDom({ Base: globalThis.HTMLElement });
  globalThis.document = document;
  const style = globalThis.getComputedStyle;
  globalThis.getComputedStyle = () => ({ direction: "rtl" });
  FakeElement.prototype.append = function(...nodes) { for (const node of nodes) this.appendChild(node); };
  const host = document.createElement("div");
  document.body.appendChild(host);
  host.innerHTML = '<button id="pl-sources">Sources</button>';
  const { mountPlayerBrowser } = await import("./playerBrowseView.ts" + query);
  const model = { current: () => true, item: { name: "Film" }, sources: () => [0, 1].map(index => ({
    addon: "DebridAccount | Art &amp; Film", current: index === 0, stream: { name: "Caf&eacute; " + index,
      behaviorHints: { filename: "A&amp;B.mkv" } },
    facts: () => ({ quality: "HD", pills: [], facts: [] }),
    select: () => assert.fail("moving must not play"),
  })) };
  const browser = mountPlayerBrowser(host, model, { allowed: () => true, seconds: () => 0, show() {} });
  try {
    browser.open("sources", true);
    const [first, second] = host.querySelectorAll(".pb-source");
    browser.key({ key: "ArrowLeft" });
    assert.ok(document.activeElement === second);
    browser.gamepad({ action: "moveRight" });
    assert.ok(document.activeElement === first);
    assert.equal(host.querySelector("h3").textContent, "DebridAccount | Art & Film");
    assert.match(first.textContent, /Café 0.*A&amp;B\.mkv/);
  } finally {
    browser.dispose();
    globalThis.getComputedStyle = style;
  }
});
