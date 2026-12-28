import { test } from "node:test";
import assert from "node:assert/strict";
import { registerHooks } from "node:module";

// Keep the isolated storage tests independent of the browser session. The
// native roster, generation and retirement paths run in liveLineup.privacy.
const grant = "data:text/javascript," + encodeURIComponent(`
  let selected;
  export function select(viewer) { selected = viewer; }
  export function hiddenRecommendations() {
    const row = selected;
    return { ...row, key: "device", owner: "generation", current: () => selected === row };
  }
`);
const { select } = await import(grant);
registerHooks({ resolve(specifier, context, next) {
  if (specifier === "./hiddenRecommendations" && context.parentURL?.endsWith("/liveLineup.ts"))
    return { url: grant, shortCircuit: true };
  if (specifier.startsWith(".") && !/\.[a-z]+$/i.test(specifier) && context.parentURL)
    return { url: new URL(specifier + ".ts", context.parentURL).href, shortCircuit: true };
  return next(specifier, context);
} });

const { channelsFrom, forgetLiveProfile, purgeAllLiveMemory } = await import("./liveGuide.ts");
const { LiveLineup } = await import("./liveLineup.ts");
const viewer = { account: "private-account", id: "private-viewer", nativeScope: "scope", binding: "slot", owner: true };
select(viewer);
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
  select(otherViewer);
  const other = new LiveLineup(store, otherViewer, source, current, "fixture");
  const edit = other.draft(rows);
  edit.toggleChannel(rows[0]);
  assert.ok(other.save(edit));
  select(viewer);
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
  const otherViewer = { ...viewer, id: "two" };
  select(otherViewer);
  const other = open(otherViewer);
  assert.equal(other.save(other.stations[0], new Set([other.stations[1]])), true);
  select(viewer);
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

test("station changes preserve source data, ignore bad labels and reject cross-playlist number collisions", async () => {
  const { LiveChannelNumbers } = await import("./liveGuide.ts");
  const store = storage(), owner = new LiveLineup(store, viewer, source, current, "fixture");
  const list = channelsFrom([{ addonBase: source, items: [
    { ...station("raw-one", "News"), name: "US | World news", channelNumber: 8 },
    { ...station("raw-two", "News"), name: "us | Morning" },
    { ...station("raw-three", "Local"), name: "US |" },
  ] }]);
  const [one, two] = list;
  const draft = owner.draft(list), original = structuredClone(list);
  for (const bad of ["https://unit.invalid/private", "x\u202ey", "token=private", "x".repeat(81), "x\nnext"]) {
    assert.ok(draft.editStation(one, bad, "99"));
    assert.ok(draft.rename(draft.groups[0], bad));
    assert.ok(draft.setPrefix(bad));
  }
  for (const bad of ["0", "10000", "1.5", "-2", "3e1", "01", "8"]) assert.ok(draft.editStation(two, "Early", bad));
  assert.ok(draft.editStation(two, "Early", "20", new Set([20])));
  assert.equal(draft.serialise(), null);
  assert.equal(draft.setPrefix("US |"), "");
  assert.equal(draft.editStation(one, "Late edition", "2"), "");
  assert.ok(draft.editStation(two, "late EDITION", "99"));
  assert.ok(draft.editStation(two, "Early", "2"));
  assert.ok(draft.rename(draft.groups[0], " local "));
  assert.equal(draft.rename(draft.groups[0], "Headlines"), "");
  assert.deepEqual(list, original, "draft edits never mutate the live source");
  assert.ok(owner.save(draft));
  assert.doesNotMatch(store.getItem(owner.key), /private|raw-|News|Local|World news|Morning|manifest|https:/);
  const saved = owner.draft(list);
  assert.equal(saved.groups[0].name, "Headlines");
  saved.applyLabels();
  assert.deepEqual(list.map(row => row.name), ["Late edition", "Morning", "US |"]);
  assert.deepEqual(list.map(row => row.groups), original.map(row => row.groups));
  assert.deepEqual(one.providerNumbers, [8]);
  const base = LiveChannelNumbers.lineup(list);
  const local = LiveChannelNumbers.lineup(list, base.reserved, [], owner.numbers);
  assert.equal(local.byNumber.get(2), one);
  assert.equal(local.byNumber.size, 3);
  assert.equal(new Set(local.byKey.values()).size, 3);
  assert.equal(base.byNumber.get(8), one, "provider numbering unchanged");
  const next = channelsFrom([{ addonBase: source, items: [{ ...station("late", "Local"), channelNumber: 2 }] }], list);
  const contested = LiveChannelNumbers.lineup(next, base.reserved, [], owner.numbers);
  assert.equal(contested.byNumber.has(2), false, "late competing metadata cannot silently change a shortcut target");
  assert.ok(contested.conflict);
  assert.ok(owner.save(saved.reset()));
  owner.draft(list).applyLabels();
  assert.deepEqual(list.map(row => row.name), original.map(row => row.name));
  assert.equal(store.data.size, 0);
});

test("personal groups use visible membership only, retain missing channels and support reorder, follow and removal", () => {
  const store = storage(), owner = new LiveLineup(store, viewer, source, current, "fixture");
  const list = channelsFrom([{ addonBase: source, items: [station("one", "Talk"), station("two", "Talk"), station("three", "Culture")] }]);
  const draft = owner.draft(list);
  assert.equal(draft.setCollection(undefined, "Evenings", [list[2], list[1], list[0]]), "");
  assert.ok(draft.setCollection(undefined, "evenings", [list[0]]));
  assert.ok(draft.setCollection(undefined, "Talk", [list[1]]));
  assert.equal(draft.setCollection(undefined, "Following", draft.groups[0]), "");
  draft.moveCollection(1, -1);
  const [follow, manual] = draft.collections();
  assert.deepEqual(follow.channels, list.slice(0, 2));
  assert.ok(owner.save(draft));
  const partial = owner.draft([list[0], list[2]]);
  assert.equal(partial.setCollection(manual.key, "Weekend", [list[0], list[2]]), "");
  assert.ok(owner.save(partial));
  const more = channelsFrom([{ addonBase: source, items: [station("four", "Talk")] }], list);
  const again = owner.draft(more);
  assert.deepEqual(again.collections()[1].channels.map(c => c.id), ["one", "two", "three"]);
  assert.equal(again.collections()[1].key, manual.key);
  assert.deepEqual(again.collections()[0].channels.map(c => c.id), ["one", "two", "four"]);
  again.toggleGroup(again.groups[0]);
  assert.deepEqual(again.collections().map(c => c.channels.map(row => row.id)), [[], ["three"]]);
  assert.ok(again.setCollection(follow.key, "Different", again.groups[0]));
  assert.ok(again.setCollection(undefined, "No leaks", [more[0]]));
  assert.deepEqual(again.visibleGroups().map(g => g.name), ["Weekend", "Culture"]);
  again.removeCollection(manual.key);
  assert.deepEqual(again.visibleGroups().map(g => g.name), ["Culture"]);
  assert.ok(owner.save(again));
  assert.doesNotMatch(store.getItem(owner.key), /one|two|three|four|Talk|Culture|Channel|private|https:/);
});

test("viewer group choices and favourite order are opaque, scoped, stale-safe and purged with Live", async () => {
  const { LiveGroupChoices } = await import("./liveLineup.ts");
  const store = storage();
  globalThis.localStorage = store;
  const choices = new LiveGroupChoices(store, viewer, current);
  const lineup = new LiveLineup(store, viewer, source, current, "fixture");
  const group = lineup.draft(rows).visibleGroups()[0];
  assert.ok(choices.save({ home: group.key, last: group.key }));
  assert.ok(choices.save({ favourites: [rows[1].stationKey, rows[0].stationKey] }));
  assert.deepEqual(choices.arrange([...rows]), [rows[1], rows[0], rows[2]]);
  assert.doesNotMatch(store.getItem(choices.key), /private|Talk|Culture|fixture|Channel|manifest/);
  for (const profile of [{ account: "a" }, { id: "x" }, { nativeScope: "s" }, { binding: "b" }, { owner: false }]) {
    const other = new LiveGroupChoices(store, { ...viewer, ...profile }, current);
    assert.notEqual(other.key, choices.key);
    assert.equal(other.home, "");
  }
  assert.equal(choices.save({ last: "raw" }), false);
  const stale = new LiveGroupChoices(store, viewer, current);
  assert.ok(choices.save({ home: "" }));
  assert.equal(stale.save({ last: "" }), false);
  forgetLiveProfile(viewer.id);
  assert.equal(store.data.size, 0);
});

test("unreadable station edits cannot reveal hidden channels or overwrite the readable visibility policy", () => {
  const store = storage(), owner = new LiveLineup(store, viewer, source, current, "fixture");
  const draft = owner.draft(rows);
  draft.toggleChannel(rows[0]);
  draft.toggleGroup(draft.groups[1]);
  assert.equal(draft.editStation(rows[1], "Afternoon", "27"), "");
  assert.ok(owner.save(draft));
  const saved = JSON.parse(store.getItem(owner.key));
  saved.edits.numbers[0][1] = -1;
  const corrupt = JSON.stringify(saved);
  store.setItem(owner.key, corrupt);
  const bad = new LiveLineup(store, viewer, source, current, "fixture");
  assert.equal(bad.editable, false);
  assert.deepEqual(bad.draft(rows).visible(), [rows[1]]);
  assert.equal(bad.save(bad.draft(rows)), false);
  assert.equal(store.getItem(owner.key), corrupt);
  for (const malformed of ["{", "x".repeat(2_500_001), JSON.stringify({ ...saved, stations: ["unknown"] })]) {
    store.setItem(owner.key, malformed);
    const unknown = new LiveLineup(store, viewer, source, current, "fixture");
    assert.equal(unknown.editable, false);
    assert.deepEqual(unknown.draft(rows).visible(), []);
  }
});

test("Undo preserves an oversized unsaved draft instead of silently resetting visibility", () => {
  const store = storage(), owner = new LiveLineup(store, viewer, source, current, "fixture");
  const list = Array.from({ length: 34000 }, (_, i) => ({ ...rows[0], stationKey: "station." + i.toString(16).padStart(64, "0") }));
  const draft = owner.draft(list);
  list.forEach(row => draft.toggleChannel(row));
  assert.equal(owner.save(draft), false);
  const prior = draft.snapshot();
  draft.toggleChannel(list[0]);
  assert.equal(prior.visible().length, 0);
  assert.equal(draft.visible().length, 1);
  assert.equal(store.data.size, 0);
});

test("a dormant explicit number cannot be reassigned, including when later provider metadata contests it", async () => {
  const { LiveChannelNumbers } = await import("./liveGuide.ts");
  const old = new Map([[rows[0].stationKey, 1]]);
  for (const providerNumbers of [[], [1]]) {
    const result = LiveChannelNumbers.lineup([{ ...rows[1], providerNumbers }], new Map(), [], old);
    assert.equal(result.byNumber.has(1), false);
    assert.equal(result.byKey.has(rows[0].stationKey), false);
    assert.equal(result.byNumber.get(2)?.stationKey, rows[1].stationKey);
    assert.equal(result.conflict, providerNumbers.length > 0);
  }
});

test("late duplicate provider labels stay distinct, prefix preview agrees with the visible shared membership", () => {
  const owner = new LiveLineup(storage(), viewer, source, current, "fixture");
  const list = channelsFrom([{ addonBase: source, items: [
    { ...station("first", "Second"), name: "First" },
    { ...station("shared", "First"), name: "Prefix • Chosen" },
    { ...station("shared", "Second"), name: "Prefix • Other" },
    { ...station("accent", "SECOND"), name: "Alpha" },
  ] }]);
  const draft = owner.draft(list);
  assert.equal(new Set(draft.visibleGroups().map(group => group.name.toLowerCase())).size, 3);
  assert.match(draft.preview("prefix •"), /Prefix • Chosen → Chosen/);
  assert.equal(draft.setPrefix("PREFIX •"), "");
  draft.applyLabels();
  assert.equal(list[1].name, "Chosen");
  assert.equal(draft.displayName(list[1]), "Chosen");
  draft.toggleGroup(draft.groups[1]);
  assert.equal(draft.displayName(list[1]), "Other");
  assert.doesNotMatch(draft.preview("prefix •"), /Chosen/);
});

test("an explicit number cannot select one of the station’s conflicting provider claims", () => {
  const owner = new LiveLineup(storage(), viewer, source, current, "fixture");
  const ambiguous = { ...rows[0], providerNumbers: [12, 13] };
  const draft = owner.draft([ambiguous]);
  for (const n of ["12", "13"]) assert.match(draft.editStation(ambiguous, "", n), /conflict|use/i);
  assert.equal(draft.serialise(), null);
  assert.equal(draft.editStation(ambiguous, "", "14"), "");
});
