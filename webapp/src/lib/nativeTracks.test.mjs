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

test("selected native subtitles describe text or bitmap without implying file or cue access", async t => {
  const menu = document.body.appendChild(document.createElement("div"));
  let format;
  const row = { id: 5, kind: "sub", language: "und", forced: false, selected: true,
    default: true, commentary: false, descriptive: false, original: false, sdh: true };
  const controls = nativeTracks(menu, {
    async read() { return [{ ...row, format }]; },
    async select() { assert.fail("inspection must not switch tracks"); },
  }, () => true, () => trackPlan({ subtitleLang: "", subtitlesMode: "always", audioLang: "" }));
  t.after(() => { controls.dispose(); menu.remove(); });
  await new Promise(resolve => setImmediate(resolve));
  for (const [codec, label] of [[undefined, /Format unknown/], ["PGS", /Bitmap · PGS/], ["ASS", /Text · ASS/]]) {
    format = codec;
    await controls.refresh();
    const selected = menu.querySelector('[aria-checked="true"]');
    assert.match(selected.textContent, /Language unknown.*SDH/);
    assert.match(selected.textContent, label);
    assert.match(selected.textContent, /Playback only/);
  }
});

test("late subtitle format metadata cannot retry a refused automatic switch", async t => {
  const menu = document.body.appendChild(document.createElement("div"));
  const base = { id: 2, kind: "sub", language: "fr", forced: false, selected: true,
    default: true, commentary: false, descriptive: false, original: false, sdh: false };
  let rows = [base, { ...base, id: 3, language: "en", selected: false }];
  const requests = [];
  const controls = nativeTracks(menu, {
    async read() { return structuredClone(rows); },
    async select(expected, kind, id) {
      assert.deepEqual(expected, rows);
      requests.push([kind, id]);
      return null;
    },
  }, () => true, () => trackPlan({ subtitleLang: "en", subtitlesMode: "always", audioLang: "" }));
  t.after(() => { controls.dispose(); menu.remove(); });
  await new Promise(resolve => setImmediate(resolve));
  assert.deepEqual(requests, [["sub", 3]]);
  rows = rows.map(row => ({ ...row, format: "PGS" }));
  await controls.refresh();
  assert.match(menu.textContent, /Bitmap · PGS/);
  assert.deepEqual(requests, [["sub", 3]]);
  rows[1].id = 4;
  await controls.refresh();
  assert.deepEqual(requests, [["sub", 3], ["sub", 4]]);
});

for (const failure of ["read", "restore", "replacement"]) {
  test("a temporary subtitle can still be released after a single failed " + failure, async t => {
    const menu = document.body.appendChild(document.createElement("div"));
    const row = { id: 2, kind: "sub", language: "en", forced: false, selected: false,
      default: true, commentary: false, descriptive: false, original: false, sdh: false };
    let rows = [row, { ...row, id: 3, language: "fr" }];
    let fail = false;
    const control = nativeTracks(menu, {
      async read() {
        if (fail && failure === "read") { fail = false; return null; }
        return structuredClone(rows);
      },
      async select(expected, kind, id) {
        assert.deepEqual(expected, rows);
        if (fail && failure !== "read") { fail = false; return null; }
        rows = rows.map(r => ({ ...r, selected: r.id === id }));
        return structuredClone(rows);
      },
    }, () => true, () => trackPlan({ subtitleLang: "fr", subtitlesMode: "off", audioLang: "" }));
    t.after(() => { control.dispose(); menu.remove(); });
    const flush = () => new Promise(resolve => setImmediate(resolve));
    const choose = async id => { menu.querySelector('[data-native-track="sub:' + id + '"]').click(); await flush(); };
    await flush();
    await choose(2); await choose(0);
    assert.ok(await control.rewind.prepare().show());
    assert.equal(rows[0].selected, true);
    fail = true;
    if (failure === "replacement") await choose(3);
    await control.rewind.release();
    await control.refresh();
    assert.ok(!rows.some(row => row.selected));
  });
}

test("a rejected temporary change cannot claim an external selection on a different inventory", async t => {
  const menu = document.body.appendChild(document.createElement("div"));
  const row = { id: 2, kind: "sub", language: "en", forced: false, selected: false,
    default: true, commentary: false, descriptive: false, original: false, sdh: false };
  let rows = [row];
  const picks = [];
  const control = nativeTracks(menu, {
    async read() { return structuredClone(rows); },
    async select(expected, kind, id) {
      picks.push(id);
      rows = [{ ...row, selected: id === 2 }, { ...row, id: 9, language: "de" }];
      return null;
    },
  }, () => true, () => trackPlan({ subtitleLang: "en", subtitlesMode: "off", audioLang: "" }));
  t.after(() => { control.dispose(); menu.remove(); });
  await new Promise(resolve => setImmediate(resolve));
  assert.equal(await control.rewind.prepare().show(), false);
  await control.rewind.release();
  await control.refresh();
  assert.deepEqual(picks, [2]);
  assert.equal(rows[0].selected, true);
});

for (const [before, after, picks] of [["SRT", "PGS", [2]], ["ASS", "ASS", [2, 0]], [undefined, "ASS", [2, 0]]]) {
  test("rewind cleanup checks format " + (before ?? "unknown") + " to " + after, async t => {
    const menu = document.body.appendChild(document.createElement("div"));
    let rows = [{ id: 2, kind: "sub", language: "en", selected: false, default: true, forced: false,
      sdh: false, descriptive: false, commentary: false, original: false, ...(before && { format: before }) }];
    const requests = [];
    const control = nativeTracks(menu, {
      async read() { return structuredClone(rows); },
      async select(expected, kind, id) {
        assert.deepEqual(expected, rows);
        requests.push(id);
        rows = rows.map(row => ({ ...row, selected: row.id === id }));
        return structuredClone(rows);
      },
    }, () => true, () => trackPlan({ subtitleLang: "en", subtitlesMode: "off", audioLang: "" }));
    t.after(() => { control.dispose(); menu.remove(); });
    await new Promise(resolve => setImmediate(resolve));
    assert.equal(await control.rewind.prepare().show(), true);
    rows = [{ ...rows[0], format: after }];
    await control.rewind.release();
    assert.deepEqual(requests, picks);
  });
}
