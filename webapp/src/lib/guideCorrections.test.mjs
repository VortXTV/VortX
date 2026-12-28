import assert from "node:assert/strict";
import test from "node:test";
import { fresh, seedOwned, session } from "./auth-adoption.fixtures.mjs";

const id = "one";
const selected = "vortx.web.activeProfile.v1";
const account = session().account.id;
const scope = "account." + account;
const binding = value => JSON.stringify({ account: { kind: "own", value } });
const owner = { id, name: "Owner", main: true, binding: binding("original") };
const child = { id: "two", name: "Second", binding: JSON.stringify({ account: { kind: "shared", value: id } }) };

async function fixture() {
  const f = await fresh();
  seedOwned(session());
  f.vault.startSessionAuthority();
  const { GuideCorrections } = await import("./guideCorrections.ts" + f.query);
  const { parseXmlGuide } = await import("./xmlGuide.ts" + f.query);
  const { hiddenRecommendations } = await import("./hiddenRecommendations.ts" + f.query);
  const store = await import("./store.ts" + f.query);
  const profiles = await import("./profiles.ts" + f.query);
  const stations = (await import("./liveGuide.ts" + f.query)).channelsFrom(["alpha", "beta"].map((name, index) => ({
    addonBase: "https://" + name + ".invalid/manifest.json", items: [{ id: "same", name: "Name", type: "tv", channelNumber: index + 1 }],
  })));
  const sources = new Map(stations.map((row, index) => [row.addonBase, {
    lineup: { editable: true, sourceDigest: String(index + 1).repeat(64) },
  }]));
  const admit = (...rows) => {
    store.setNativeAccountProjection({ scope, profiles: rows });
    profiles.setNativeProfiles(scope, rows.map(row => ({ ...row, look: {}, restricted: !!(row.kids || row.locked || row.pending) })));
    f.local.values.set(selected + "." + scope, rows.at(-1).id);
    window.dispatchEvent(new Event("vortx:profile-changed"));
  };
  const open = (peek = () => undefined) => {
    const grant = hiddenRecommendations();
    const viewer = store.sourcePreferenceProfile(account);
    if (grant && viewer) return new GuideCorrections(f.local, { ...viewer, account }, grant.owner,
      grant.current, stations, sources, row => row.name, peek);
  };
  const local = parseXmlGuide(`<tv><channel id="a"><display-name>Example</display-name></channel>
    <programme channel="a" start="20270115070000 +0000" stop="20270115080000 +0000">
    <title>Private guide</title></programme></tv>`);
  return { ...f, admit, open, localGuide: local, stations };
}

test("private listings survive only the same unrestricted viewer and parent, even when a binding is later reused", async () => {
  const { admit, open, local, localGuide } = await fixture();
  admit(owner, child);
  const first = open();
  assert.ok(first.save({ ...first.settings, local: localGuide }));
  assert.match(local.getItem(first.key), /Private guide/);
  admit(owner, { ...child, name: "Updated" });
  assert.equal(open().settings.local.length, 1);
  admit({ ...owner, binding: binding("replacement") }, child);
  assert.equal(local.getItem(first.key), null);
  assert.equal(open().settings.local.length, 0);
  admit(owner, child);
  assert.equal(first.save({ ...first.settings, language: "de" }), false);
  const active = open();
  assert.ok(active.save({ ...active.settings, local: localGuide }));
  admit({ ...owner, locked: true }, child);
  assert.equal(open(), undefined);
  assert.equal(local.getItem(active.key), null);
  admit(owner, child);
  const restored = open();
  assert.equal(restored.settings.local.length, 0);
  assert.ok(restored.save({ ...restored.settings, local: localGuide }));
  admit(owner);
  assert.equal(local.getItem(restored.key), null);
});

test("guide storage is bounded, preserves original IDs and shifts a mapped station by its selected source only", async () => {
  const { admit, open, local, stations, localGuide } = await fixture();
  admit(owner);
  const show = { id: "airing", title: "Sports", start: 600000, end: 900000 };
  const schedule = { state: "loaded", at: 1, stationVerified: true, attributed: true, eventChannel: true, list: [show] };
  const current = open(channel => channel === stations[1] ? schedule : undefined);
  const [first, second] = current.stations.values();
  for (const patch of [
    { sources: { [first.source]: 721 } }, { language: "bad_value" }, { stations: { [first.key]: { minutes: 12.5 } } },
    { stations: { [first.key]: { listing: "https://not-admitted.invalid" } } },
    { stations: { [first.key]: { listing: first.key } } }, { stations: { [first.key]: { art: localGuide[0].key } } },
    { local: Array(513).fill(localGuide[0]) }, { local: [{ ...localGuide[0], shows: Array(8193).fill(localGuide[0].shows[0]) }] },
  ]) assert.equal(current.save({ ...current.settings, ...patch }), false);
  assert.equal(local.getItem(current.key), null);
  const draft = { ...current.settings, sources: { [first.source]: -720, [second.source]: 720 },
    stations: { [first.key]: { listing: second.key, minutes: -600 }, [second.key]: { minutes: 90 } } };
  assert.ok(current.save(draft));
  const result = open(channel => channel === stations[1] ? schedule : undefined).schedule(stations[0]);
  assert.equal(result.list[0].id, show.id);
  assert.equal(result.list[0].start, 600000 + 120 * 60000);
  assert.equal(result.list[0].end, 900000 + 120 * 60000);
  assert.equal(result.stationVerified, false);
  assert.equal(result.attributed, false);
  assert.equal(schedule.list[0].start, 600000);
  assert.doesNotMatch(local.getItem(current.key), /airing|Sports|same|alpha|beta|https|Private/);
});

test("a large guide shared by many stations stays bounded before Save and on a late provider response", async () => {
  const { admit, open, stations, localGuide } = await fixture();
  admit(owner);
  for (let n = 0; n < 70; ++n) stations.push({ ...stations[0], id: "test" + n,
    stationKey: "station." + String(n).padStart(64, "0") });
  const store = open();
  const local = { ...localGuide[0], shows: Array(1000).fill(localGuide[0].shows[0]) };
  const rows = [...store.stations.values()];
  const links = listing => Object.fromEntries(rows.slice(1).map(row => [row.key, { listing }]));
  assert.equal(store.save({ ...store.settings, local: [local], stations: links(local.key) }), false);
  assert.ok(store.save({ ...store.settings, stations: links(rows[0].key) }));
  const loaded = { state: "loaded", at: 1, stationVerified: true, attributed: true, eventChannel: false,
    list: Array(1000).fill({ id: "one", title: "Programme", start: 600000, end: 900000 }) };
  const after = open(() => loaded);
  let displayed = 0;
  for (const row of rows.slice(1)) displayed += after.schedule(row.channel)?.list?.length ?? 0;
  assert.ok(displayed > 0 && displayed <= 65536);
  assert.equal(after.limited, true);
});

test("when a mapped donor is removed, neither that station's shift nor its source shift silently transfers", async () => {
  const { admit, open, stations } = await fixture();
  admit(owner);
  const store = open();
  const [a, b] = store.stations.values();
  assert.ok(store.save({ ...store.settings, sources: { [a.source]: 20, [b.source]: 40 },
    stations: { [a.key]: { listing: b.key, minutes: -10 } } }));
  const original = { state: "loaded", at: 1, stationVerified: true, attributed: true, eventChannel: false,
    list: [{ id: "x", title: "Original", start: 1200000, end: 1600000 }] };
  stations.pop();
  const missing = open(() => original);
  assert.equal(missing.schedule(a.channel), original);
});
