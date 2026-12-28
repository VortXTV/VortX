import { test } from "node:test";
import assert from "node:assert/strict";
import { registerHooks } from "node:module";

registerHooks({ resolve(specifier, context, next) {
  if (specifier.startsWith(".") && !/\.[a-z]+$/i.test(specifier) && context.parentURL)
    return { url: new URL(specifier + ".ts", context.parentURL).href, shortCircuit: true };
  return next(specifier, context);
} });

const { channelsFrom, forgetLiveProfile, purgeAllLiveMemory } = await import("./liveGuide.ts");
const { LiveLineup } = await import("./liveLineup.ts");
const viewer = { account: "private-account", id: "private-viewer", nativeScope: "scope", binding: "slot", owner: true };
const source = "https://fixture.invalid/private-stream/manifest.json";
const current = () => true;
const station = (id, group) => ({ name: "Channel " + id, type: "tv", id, "group-title": group });
const rows = channelsFrom([{ addonBase: source, items: [station("a", "Talk"), station("b", "Talk"), station("c", "Culture")] }]);
function storage() {
  const data = new Map(), calls = [];
  return { data, calls, get length() { return data.size; }, key: i => [...data.keys()][i],
    getItem(k) { calls.push(["read", k]); return data.get(k) ?? null; },
    setItem(k, v) { calls.push(["write", k]); data.set(k, v); },
    removeItem(k) { calls.push(["delete", k]); data.delete(k); } };
}

test("only the exact installation, account, owner, profile and binding can read, apply or delete local choices", () => {
  const store = storage();
  globalThis.localStorage = store;
  const first = new LiveLineup(store, viewer, source, current, "fixture");
  const draft = first.draft(rows);
  draft.toggleGroup(draft.groups[0]);
  assert.ok(first.save(draft));
  const saved = JSON.stringify([...store.data]);
  assert.doesNotMatch(saved, /private|scope|slot|Talk|Culture|fixture|Channel|manifest/);
  const otherViewer = { ...viewer, id: "other" };
  for (const [profile, url] of [[otherViewer, source], [{ ...viewer, account: "other" }, source],
    [{ ...viewer, owner: false }, source], [{ ...viewer, binding: "other" }, source],
    [{ ...viewer, nativeScope: "other" }, source], [viewer, source + "?new"]]) {
    const other = new LiveLineup(store, profile, url, current, "fixture");
    assert.deepEqual(other.draft(rows).visible(), rows);
    assert.equal(other.save(draft), false);
    assert.notEqual(first.key, other.key);
  }
  const other = new LiveLineup(store, otherViewer, source, current, "fixture");
  const edit = other.draft(rows);
  edit.toggleChannel(rows[0]);
  assert.ok(other.save(edit));
  forgetLiveProfile(viewer.id);
  assert.deepEqual([...store.data.keys()], [other.key]);
  purgeAllLiveMemory();
  assert.equal(store.data.size, 0);
});

test("retired surfaces, malformed snapshots and changed storage cannot silently replace settings", () => {
  const store = storage();
  let active = false;
  const stale = new LiveLineup(store, viewer, source, () => active, "fixture");
  assert.equal(stale.editable, false);
  assert.deepEqual(store.calls, []);
  active = true;
  const owned = new LiveLineup(store, viewer, source, () => active, "fixture");
  const draft = owned.draft(rows);
  draft.toggleChannel(rows[0]);
  active = false;
  const count = store.calls.length;
  assert.equal(owned.save(draft), false);
  assert.equal(store.calls.length, count);
  active = true;
  store.data.set(owned.key, "{invalid");
  assert.equal(owned.save(draft), false);
  const invalid = new LiveLineup(store, viewer, source, current, "fixture");
  assert.equal(invalid.editable, false);
  assert.equal(invalid.save(invalid.draft(rows)), false);
  assert.equal(store.data.get(owned.key), "{invalid");
  store.data.clear();
  const flip = new LiveLineup({ ...store, getItem(k) { active = false; return store.getItem(k); } }, viewer, source, () => active, "fixture");
  assert.equal(flip.editable, false);
  active = true;
  const between = new LiveLineup(store, viewer, source, () => active, "fixture");
  const changed = between.draft(rows);
  changed.toggleChannel(rows[0]);
  store.getItem = () => { active = false; return null; };
  assert.equal(between.save(changed), false);
  assert.equal(store.data.size, 0);
});

test("late groups, duplicates, filtered and partial pages keep explicit and automatic choices separate", () => {
  const store = storage();
  const sourceList = new LiveLineup(store, viewer, source, current, "fixture");
  const draft = sourceList.draft(rows);
  draft.toggleGroup(draft.groups[0]);
  draft.toggleNew();
  assert.equal(sourceList.save(draft), true);
  const more = channelsFrom([{ addonBase: source, items: [station("a", "Culture"), station("d", "Arrivals")] }], rows);
  assert.deepEqual([...rows[0].groups.keys()], ["Talk"], "a page builds a new candidate before touching the current listing");
  assert.deepEqual([...more[0].groups.keys()], ["Talk", "Culture"]);
  const later = sourceList.draft(more);
  assert.deepEqual(later.visible().map(c => c.id), ["a", "c"]);
  later.toggleNew();
  assert.deepEqual(later.visible().map(c => c.id), ["a", "c"], "switching off keeps already hidden groups");
  assert.ok(sourceList.save(later));
  const arrivals = channelsFrom([{ addonBase: source, items: [station("e", "Tomorrow")] }], more);
  assert.deepEqual(sourceList.draft(arrivals).visible().map(c => c.id), ["a", "c", "e"]);
  const edited = sourceList.draft(more);
  edited.toggleGroup(edited.groups[2]);
  edited.toggleGroup(edited.groups[0]);
  edited.move(null, 2, -1);
  edited.move(edited.groups[0], 1, -1);
  assert.deepEqual(edited.visible().map(c => c.id), ["b", "a", "d", "c"]);
  assert.ok(sourceList.save(edited));
  const partial = sourceList.draft(rows);
  partial.toggleChannel(rows[2]);
  assert.ok(sourceList.save(partial));
  assert.deepEqual(sourceList.draft(more).visible().map(c => c.id), ["b", "a", "d"]);
});

test("ten thousand synthetic stations stay unique through ordering, hidden groups and a saved refresh", t => {
  const list = Array.from({ length: 10000 }, (_, i) => station(String(i), "Group " + (i % 100)));
  const catalogue = channelsFrom([{ addonBase: source, items: list }]);
  const start = performance.now();
  const store = storage(), lineup = new LiveLineup(store, viewer, source, current, "fixture");
  const draft = lineup.draft(catalogue);
  assert.equal(draft.groups.length, 100);
  draft.toggleNew();
  draft.move(null, 1, -1);
  for (let i = 0; i < 50; i++) draft.toggleGroup(draft.groups[i]);
  assert.ok(lineup.save(draft));
  const visible = new LiveLineup(store, viewer, source, current, "fixture").draft(catalogue).visible();
  t.diagnostic("10k stations, group index + edits + save + reload + projection in " +
    (performance.now() - start).toFixed(1) + " ms, " + store.data.get(lineup.key).length + " stored characters");
  assert.equal(new Set(visible).size, 5000);
  assert.equal(visible[0].id, "50");
});

test("Live alternatives persist only validated links scoped to current account, binding and each playlist", async () => {
  const { LiveAlternatives } = await import("./liveAlternatives.ts");
  const store = storage();
  globalThis.localStorage = store;
  let active = true;
  const open = (profile = viewer, enabled = () => active) => {
    const lineup = new LiveLineup(store, profile, source, current, "fixture");
    return new LiveAlternatives(store, profile, enabled, rows, new Map([
      [source, { label: "Talk", lineup, supports: () => true }],
    ]), new Map());
  };
  const original = open();
  const [one, two] = original.stations;
  assert.equal(original.save(one, new Set([one])), false, "no self-link");
  assert.equal(original.save(one, new Set([two])), true);
  const encoded = store.getItem(original.key);
  assert.doesNotMatch(original.key + encoded, /private|scope|slot|Talk|Culture|fixture|Channel|manifest|https/);
  assert.equal(open().targets(rows[0]).length, 1);
  for (const detail of [{ id: "two" }, { account: "other" }, { owner: false }, { binding: "other" }, { nativeScope: "other" }]) {
    const other = open({ ...viewer, ...detail });
    assert.notEqual(other.key, original.key);
    assert.deepEqual(other.targets(rows[0]), []);
    assert.equal(other.save(one, new Set([two])), false, "another viewer cannot apply this draft");
  }
  const next = open();
  active = false;
  const before = store.calls.length;
  assert.deepEqual(next.targets(rows[0]), []);
  assert.equal(next.save(next.stations[0], new Set()), false);
  assert.equal(store.calls.length, before);
  active = true;
  assert.deepEqual(next.targets(rows[0]), [], "a retired draft cannot regain authority");
  for (const invalid of ["{", JSON.stringify([["token", "provider"]]), JSON.stringify([...JSON.parse(encoded), ...JSON.parse(encoded)])]) {
    store.data.set(original.key, invalid);
    const bad = open();
    assert.equal(bad.editable, false);
    assert.deepEqual(bad.targets(rows[0]), []);
    assert.equal(store.getItem(original.key), invalid);
  }
  store.data.set(original.key, encoded);
  const other = open({ ...viewer, id: "two" });
  assert.equal(other.save(other.stations[0], new Set([other.stations[1]])), true);
  forgetLiveProfile(viewer.id);
  assert.deepEqual([...store.data.keys()], [other.key]);
  purgeAllLiveMemory();
  assert.equal(store.data.size, 0);
});

test("Live alternatives keep multiple directed links independent across partial and filtered catalogues", async () => {
  const { LiveAlternatives } = await import("./liveAlternatives.ts");
  const store = storage();
  const open = (visible = rows) => {
    const lineup = new LiveLineup(store, viewer, source, current, "fixture");
    return new LiveAlternatives(store, viewer, current, visible, new Map([
      [source, { label: "One", lineup, supports: () => true }],
    ]), new Map());
  };
  const initial = open();
  const [a, b, c] = initial.stations;
  assert.ok(initial.save(a, new Set([b, c])));
  const full = open();
  assert.deepEqual(full.targets(rows[0]).map(({row, primary}) => [row.channel.id, primary]), [["b", false], ["c", false]]);
  assert.deepEqual(full.targets(rows[1]).map(({row, primary}) => [row.channel.id, primary]), [["a", true]],
    "a shared primary does not link siblings");
  const partial = open(rows.slice(0, 2));
  assert.ok(partial.save(partial.stations[1], new Set()));
  const back = open();
  assert.equal(back.targets(rows[1]).length, 0, "unlinking from a backup removes only the chosen pair");
  assert.equal(back.targets(rows[0])[0].row.channel.id, "c", "editing a partial list preserves dormant links");
});
