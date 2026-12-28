import test from "node:test";
import { registerHooks } from "node:module";
import assert from "node:assert/strict";
import { createFakeDom } from "./fixtures/fakeDom.mjs";

registerHooks({ resolve(specifier, context, next) {
  if (specifier.startsWith(".") && !/\.[a-z]+$/i.test(specifier) && context.parentURL)
    return { url: new URL(specifier + ".ts", context.parentURL).href, shortCircuit: true };
  return next(specifier, context);
}});
const { nativeTracks } = await import("./nativeTracks.ts");
const { trackPlan } = await import("./trackPreferences.ts");
globalThis.HTMLElement = class extends EventTarget {};
globalThis.document = createFakeDom({ Base: HTMLElement }).document;

for (const gap of ["read failure", "empty", "audio only"]) {
  for (const off of [true, false]) {
    test(`native subtitles after ${gap} preserve ${off ? "manual Off" : "automatic upgrades"}`, async t => {
      const menu = document.body.appendChild(document.createElement("div"));
      const row = { id: 2, kind: "sub", language: "en-US", forced: false, selected: true,
        default: true, commentary: false, descriptive: false, original: false, sdh: false };
      let tracks = [row];
      const requests = [];
      const control = nativeTracks(menu, {
        async read() { return structuredClone(tracks); },
        async select(rows, kind, id) {
          requests.push([kind, id]);
          return rows.map(r => r.kind === kind ? { ...r, selected: r.id === id } : r);
        }
      }, () => true, () => trackPlan({ subtitleLang: "en-GB", subtitlesMode: "always", audioLang: "" }));
      t.after(() => { control.dispose(); menu.remove(); });
      await new Promise(resolve => setImmediate(resolve));
      assert.deepEqual(requests, []);
      tracks = gap === "read failure" ? null : gap === "empty" ? [] : [{ ...row, kind: "audio" }];
      await control.refresh();
      tracks = [{ ...row, selected: !off }, { ...row, id: 3, selected: false, language: "en-GB" }];
      await control.refresh();
      assert.deepEqual(requests, off ? [] : [["sub", 3]]);
    });
  }
}

for (const failure of [false, true]) for (const initial of [false, true]) {
  test(`manual Off survives a ${initial ? "first" : "late"} ${failure ? "refused" : "confirmed"} audio change`, async t => {
    const menu = document.body.appendChild(document.createElement("div"));
    const row = { id: 2, kind: "sub", language: "en-GB", forced: false, selected: true,
      default: true, commentary: false, descriptive: false, original: false, sdh: false };
    const fr = { ...row, kind: "audio", id: 3, language: "fr" };
    const preferred = { ...fr, id: 4, language: "en-GB", selected: false };
    let tracks = initial ? [row, fr, preferred] : [row, fr];
    const requests = [];
    const control = nativeTracks(menu, {
      async read() { return structuredClone(tracks); },
      async select(rows, kind, id) {
        requests.push([kind, id]);
        if (failure && kind === "audio") return null;
        tracks = rows.map(r => r.kind === kind ? { ...r, selected: r.id === id } : r);
        return tracks;
      }
    }, () => true, () => trackPlan({ subtitleLang: "en-GB", subtitlesMode: "always", audioLang: "en-GB" }));
    t.after(() => { control.dispose(); menu.remove(); });
    await new Promise(resolve => setImmediate(resolve));
    assert.deepEqual(requests, initial ? [["audio", 4]] : []);
    tracks = [{ ...row, selected: false }, ...tracks.slice(1)];
    if (!initial) tracks.push(preferred);
    await control.refresh();
    await control.refresh();
    assert.deepEqual(requests, [["audio", 4]]);
  });
}
