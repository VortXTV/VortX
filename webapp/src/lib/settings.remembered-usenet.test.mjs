import test from "node:test";
import assert from "node:assert/strict";
import { registerHooks } from "node:module";
import { existsSync } from "node:fs";
import { fileURLToPath } from "node:url";

// The web settings offer the one way to undo what this browser remembers about usenet links for the active
// profile, as the Apple and Android usenet settings do.
registerHooks({ resolve(specifier, context, next) {
  if (specifier.startsWith(".") && !/\.[a-z]+$/i.test(specifier) && context.parentURL) {
    const url = new URL(specifier + ".ts", context.parentURL);
    if (existsSync(fileURLToPath(url))) return { url: url.href, shortCircuit: true };
  }
  return next(specifier, context);
} });

const saved = new Map();
globalThis.localStorage = { getItem: key => saved.has(key) ? saved.get(key) : null,
  setItem: (key, value) => saved.set(key, String(value)), removeItem: key => saved.delete(key),
  clear: () => saved.clear() };
class Element {
  innerHTML = "";
  dataset;
  constructor(dataset = {}) { this.dataset = dataset; }
  closest() { return this; }
  querySelector() { return null; }
  querySelectorAll() { return []; }
}
globalThis.HTMLElement = Element;

const { renderSettings, handleSettingsClick } = await import("../views/settings.ts");
const { webReleaseMemory } = await import("./usenetReleaseMemory.ts");

const forgetButton = html => html.match(/<button[^>]*data-action="forget-usenet-releases"[^>]*>[^<]*<\/button>/)?.[0];

test("settings forget what this browser remembers about usenet links", () => {
  const host = new Element();
  renderSettings(host);
  const idle = forgetButton(host.innerHTML);
  assert.ok(idle, "the settings offer the control");
  assert.match(idle, />Forget remembered releases</);
  assert.match(idle, /disabled/, "nothing to forget yet");

  const link = { url: "https://usenet.example/stream/1?apikey=SECRET", name: "Usenet 1080p", title: "Movie 1080p WEB-DL" };
  webReleaseMemory.recordPlayed(link);
  renderSettings(host);
  assert.doesNotMatch(forgetButton(host.innerHTML), /disabled/);

  assert.equal(handleSettingsClick(new Element({ action: "forget-usenet-releases" })), true);
  assert.equal(webReleaseMemory.snapshot().verdict(link), null);
  assert.match(forgetButton(host.innerHTML), /disabled/, "the screen shows the memory is empty");
  assert.match(host.innerHTML, /Remembered releases forgotten\./);
});
