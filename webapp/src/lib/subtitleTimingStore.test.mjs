// Saved hand timing on the web app (design 5.9, S5 persistence, task W3): one record per title or episode and
// subtitle file, per profile, device-local, at most WEB_MEMORY_MAX_ENTRIES per profile, never in a backup,
// removed with a deleted profile and kept across a profile switch.
import { test } from "node:test";
import assert from "node:assert/strict";
import { existsSync } from "node:fs";
import { fileURLToPath } from "node:url";
import { registerHooks } from "node:module";

registerHooks({
  resolve(specifier, context, next) {
    if (specifier.startsWith(".") && !/\.[a-z]+$/i.test(specifier) && context.parentURL) {
      const candidate = new URL(specifier + ".ts", context.parentURL);
      if (existsSync(fileURLToPath(candidate))) return { url: candidate.href, shortCircuit: true };
    }
    return next(specifier, context);
  },
});

const values = new Map();
globalThis.localStorage = {
  get length() { return values.size; },
  key: (index) => [...values.keys()][index] ?? null,
  getItem: (key) => (values.has(key) ? values.get(key) : null),
  setItem: (key, value) => values.set(key, String(value)),
  removeItem: (key) => values.delete(key),
  clear: () => values.clear(),
};
globalThis.document = { documentElement: { dataset: {}, style: { setProperty() {}, removeProperty() {} } } };
globalThis.window = new EventTarget();
globalThis.matchMedia = () => ({ matches: false });

const look = { accentID: "vortx", background: "warm", textScale: 1, audioLang: "", subtitleLang: "", subtitlesMode: "always" };
values.set("vortx.web.profiles.v1", JSON.stringify([
  { id: "owner", name: "Owner", avatar: "🦊", look },
  { id: "viewer", name: "Viewer", avatar: "🐼", look },
  { id: "guest", name: "Guest", avatar: "🐨", look },
]));
values.set("vortx.web.activeProfile.v1", "owner");

let now = 1_000;
Date.now = () => now;

const { setActiveProfile, deleteProfile } = await import("./profiles.ts");
const store = await import("./store.ts");
const { timingKey, loadTiming, saveTiming } = await import("./subtitleTimingStore.ts");
const { SUBTITLE_TIMING_STORE_KEY: K, WEB_MEMORY_MAX_ENTRIES } = await import("./subtitleTimingContract.ts");

const record = (patch = {}) => ({ handSeconds: 1.5, baseKind: "none", ratioId: null, baseShiftMs: 0, folded: false, ...patch });
const stored = (storageKey = K) => JSON.parse(values.get(storageKey) ?? "null");
const timingKeys = () => [...values.keys()].filter((key) => key === K || key.startsWith(K + ".")).sort();
const native = (scope, patch = {}) => ({ scope, profiles: [{ id: "owner", binding: "slot", pending: false, locked: false, kids: false, ...patch }] });
const fresh = () => {
  for (const key of timingKeys()) values.delete(key);
  store.setNativeAccountProjection(null);
  setActiveProfile("owner");
  now = 1_000;
};

const EPISODE = "tt0903747:5:16";
const FILE_A = "addon:5f2c9a01";
const FILE_B = "addon:7d41be22";

test("a saved timing reads back field for field, stamped by the store's clock", () => {
  fresh();
  const key = timingKey(EPISODE, FILE_A);
  assert.equal(typeof key, "string");
  now = 5_000;
  saveTiming(key, record({ handSeconds: 2.3 }));
  assert.deepEqual(loadTiming(key), record({ handSeconds: 2.3 }), "a load carries the five record fields and nothing else");
  assert.deepEqual(stored().records[key], { ...record({ handSeconds: 2.3 }), updated: 5_000 });
  for (const saved of [
    record({ baseKind: "ratio", ratioId: "r25_23976", handSeconds: -0.4 }),
    record({ baseKind: "automatic", handSeconds: 0.7, baseShiftMs: 1_200 }),
    record({ handSeconds: 3.1, baseShiftMs: -2_500, folded: true }),
  ]) {
    saveTiming(key, saved);
    assert.deepEqual(loadTiming(key), saved);
  }
  saveTiming(key, record({ handSeconds: 1.2499999 }));
  assert.equal(loadTiming(key).handSeconds, 1.2, "the hand value is kept on the 0.1 s grid");
  saveTiming(key, record({ handSeconds: -0.04 }));
  assert.ok(Object.is(loadTiming(key).handSeconds, 0), "a value that rounds to zero is +0, never -0");
});

test("an explicit zero is a kept choice, and only forgetting removes it", () => {
  fresh();
  const key = timingKey(EPISODE, FILE_A);
  saveTiming(key, record({ handSeconds: 0 }));
  assert.deepEqual(loadTiming(key), record({ handSeconds: 0 }), "Use original timing is saved as hand 0, not as no record");
  saveTiming(key, null);
  assert.equal(loadTiming(key), null);
  assert.equal(values.has(K), false, "an empty store leaves no value behind");
});

test("two files of one title, and one file in two episodes, never read each other's timing", () => {
  fresh();
  saveTiming(timingKey(EPISODE, FILE_A), record({ handSeconds: 2 }));
  assert.equal(loadTiming(timingKey(EPISODE, FILE_B)), null);
  assert.equal(loadTiming(timingKey("tt0903747:5:15", FILE_A)), null);
  assert.equal(loadTiming(timingKey(EPISODE, "file:5f2c9a01")), null, "the same hash under another kind is another file");
  saveTiming(timingKey(EPISODE, FILE_B), record({ handSeconds: -1 }));
  assert.equal(loadTiming(timingKey(EPISODE, FILE_A)).handSeconds, 2);
  assert.equal(loadTiming(timingKey(EPISODE, FILE_B)).handSeconds, -1);
  const pairs = [
    ["tt1:1:2", "addon:ab"], ["tt1:1", "addon:ab"], ["tt1:1:2", "addon:abc"], ["tt1:1:2", "file:ab"],
    ["tt1:1:2|addon:ab", "addon:ab"], ["tt1:1:2", "embedded:en:ab"], ["tt1:1:2%7C", "addon:ab"],
  ];
  const keys = pairs.map(([resumeId, subtitleKey]) => timingKey(resumeId, subtitleKey));
  assert.ok(keys.every((key) => typeof key === "string"));
  assert.equal(new Set(keys).size, pairs.length, "distinct title and file pairs never share a key");
});

test("a timing key refuses anything that is not a subtitle key, and can never hold an address", () => {
  fresh();
  for (const subtitleKey of ["pool:a1b2", "file:0f9e8d", "embedded:pt-BR:4c4c", "addon:A-z_0.9~"]) {
    assert.equal(typeof timingKey(EPISODE, subtitleKey), "string", subtitleKey);
  }
  for (const [resumeId, subtitleKey] of [
    ["", FILE_A], [EPISODE, ""], [EPISODE, "addon:"], [EPISODE, "http:ab12"], [EPISODE, "Addon:ab12"],
    [EPISODE, "addon:https://subs.example/en/episode.srt"], [EPISODE, "addon:ab|cd"], [EPISODE, "addon:ab cd"],
    [EPISODE, "addon:" + "a".repeat(201)], ["t".repeat(513), FILE_A], [undefined, FILE_A], [EPISODE, 5],
  ]) {
    assert.equal(timingKey(resumeId, subtitleKey), null, `${String(resumeId).slice(0, 20)} / ${String(subtitleKey).slice(0, 40)}`);
  }
  const before = JSON.stringify([...values]);
  assert.equal(loadTiming(null), null);
  saveTiming(null, record());
  saveTiming("https://subs.example/en/episode.srt", record());
  saveTiming(`${EPISODE}|addon:ab`, record());
  assert.equal(JSON.stringify([...values]), before, "only a key made by timingKey is ever written");
});

test("a record the app could not apply as written is never stored, and the saved one stays", () => {
  fresh();
  const key = timingKey(EPISODE, FILE_A);
  saveTiming(key, record({ handSeconds: 120 }));
  assert.equal(loadTiming(key).handSeconds, 120);
  saveTiming(key, record({ handSeconds: -120 }));
  assert.equal(loadTiming(key).handSeconds, -120);
  const before = values.get(K);
  for (const bad of [
    record({ handSeconds: 120.1 }), record({ handSeconds: -121 }), record({ handSeconds: Number.NaN }),
    record({ handSeconds: Number.POSITIVE_INFINITY }), record({ handSeconds: "1.5" }),
    record({ baseKind: "sideways" }), record({ baseKind: "ratio", ratioId: "r30_25" }), record({ baseKind: "ratio", ratioId: null }),
    record({ baseKind: "none", ratioId: "r25_24" }), record({ baseShiftMs: Number.NaN }), record({ folded: "yes" }),
    undefined, [], "1.5",
  ]) {
    saveTiming(key, bad);
    assert.equal(values.get(K), before, JSON.stringify(bad));
  }
});

test("each profile keeps at most 300 records and the oldest goes first", () => {
  fresh();
  assert.equal(WEB_MEMORY_MAX_ENTRIES, 300);
  for (let index = 0; index < WEB_MEMORY_MAX_ENTRIES; index++) {
    now = 10_000 + index;
    saveTiming(timingKey(`tt${index}`, FILE_A), record());
  }
  assert.equal(Object.keys(stored().records).length, WEB_MEMORY_MAX_ENTRIES);
  now = 50_000;
  saveTiming(timingKey("tt0", FILE_A), record({ handSeconds: 0.2 }));
  assert.equal(Object.keys(stored().records).length, WEB_MEMORY_MAX_ENTRIES, "saving again refreshes, never adds");
  now = 60_000;
  saveTiming(timingKey("tt300", FILE_A), record());
  assert.equal(Object.keys(stored().records).length, WEB_MEMORY_MAX_ENTRIES);
  assert.equal(loadTiming(timingKey("tt1", FILE_A)), null, "the least recently saved record is evicted");
  assert.equal(loadTiming(timingKey("tt0", FILE_A)).handSeconds, 0.2, "a refreshed record is young again");
  assert.notEqual(loadTiming(timingKey("tt2", FILE_A)), null);
  assert.notEqual(loadTiming(timingKey("tt300", FILE_A)), null);
  // A clock that does not move (or moved back) still never evicts the record just saved.
  now = 1;
  saveTiming(timingKey("tt301", FILE_A), record());
  saveTiming(timingKey("tt302", FILE_A), record());
  assert.notEqual(loadTiming(timingKey("tt301", FILE_A)), null);
  assert.notEqual(loadTiming(timingKey("tt302", FILE_A)), null);
  const records = stored().records;
  assert.ok(records[timingKey("tt302", FILE_A)].updated > records[timingKey("tt301", FILE_A)].updated);
  assert.equal(Object.keys(records).length, WEB_MEMORY_MAX_ENTRIES);
});

test("a malformed store reads as empty and the next save replaces it", () => {
  const key = timingKey(EPISODE, FILE_A);
  for (const raw of ["{not json", "[]", "null", "42", JSON.stringify({ records: "x" }), JSON.stringify({ records: [record()] })]) {
    fresh();
    values.set(K, raw);
    assert.equal(loadTiming(key), null, raw);
    saveTiming(key, record({ handSeconds: 0.9 }));
    assert.deepEqual(stored(), { records: { [key]: { ...record({ handSeconds: 0.9 }), updated: 1_000 } } }, raw);
  }
});

test("a malformed entry reads as no record and never hides its neighbours", () => {
  fresh();
  const good = timingKey(EPISODE, FILE_A);
  const entry = (patch = {}) => ({ ...record(), updated: 5, ...patch });
  const bad = {
    stringHand: entry({ handSeconds: "1.5" }),
    farHand: entry({ handSeconds: 120.1 }),
    hugeHand: entry({ handSeconds: -1e300 }),
    unknownKind: entry({ baseKind: "sideways" }),
    unknownRatio: entry({ baseKind: "ratio", ratioId: "r30_25" }),
    numberRatio: entry({ baseKind: "ratio", ratioId: 7 }),
    ratioOnNone: entry({ ratioId: "r25_24" }),
    fractionShift: entry({ baseShiftMs: 0.5 }),
    noFolded: (({ folded, ...rest }) => rest)(entry()),
    noUpdated: (({ updated, ...rest }) => rest)(entry()),
    badUpdated: entry({ updated: -1 }),
    array: [entry()],
    nothing: null,
  };
  const badKeys = Object.fromEntries(Object.keys(bad).map((name) => [name, timingKey(EPISODE, `addon:${name}`)]));
  values.set(K, JSON.stringify({ records: {
    [good]: entry({ handSeconds: -2.5 }),
    ...Object.fromEntries(Object.entries(bad).map(([name, value]) => [badKeys[name], value])),
    "https://subs.example/en/episode.srt": entry(),
    ["__proto__"]: entry(),
  } }));
  assert.deepEqual(loadTiming(good), record({ handSeconds: -2.5 }));
  for (const [name, key] of Object.entries(badKeys)) assert.equal(loadTiming(key), null, name);
  now = 9_000;
  saveTiming(timingKey(EPISODE, FILE_B), record());
  assert.deepEqual(Object.keys(stored().records).sort(), [good, timingKey(EPISODE, FILE_B)].sort(),
    "the next save keeps only records that read back");
});

test("each profile and account slot has its own timing, and a switch removes nothing", () => {
  fresh();
  const key = timingKey(EPISODE, FILE_A);
  saveTiming(key, record({ handSeconds: 1 }));
  setActiveProfile("viewer");
  assert.equal(loadTiming(key), null, "an overlay profile never reads the owner's timing");
  saveTiming(key, record({ handSeconds: 2 }));
  assert.deepEqual(timingKeys(), [K, `${K}.viewer`]);
  setActiveProfile("owner");
  assert.equal(loadTiming(key).handSeconds, 1);
  setActiveProfile("viewer");
  assert.equal(loadTiming(key).handSeconds, 2);
  setActiveProfile("owner");
  assert.deepEqual(timingKeys(), [K, `${K}.viewer`], "switching profiles back and forth removes nothing");

  store.setNativeAccountProjection(native("account.a"));
  assert.equal(loadTiming(key), null, "a signed-in account never reads the signed-out owner's timing");
  saveTiming(key, record({ handSeconds: 3 }));
  store.setNativeAccountProjection(native("account.b"));
  assert.equal(loadTiming(key), null, "another account on this browser never reads the first account's timing");
  saveTiming(key, record({ handSeconds: 4 }));
  store.setNativeAccountProjection(native("account.a"));
  assert.equal(loadTiming(key).handSeconds, 3);
  store.setNativeAccountProjection(native("account.a", { binding: "rebound" }));
  assert.equal(loadTiming(key), null, "a rebound account profile starts clean");
  const before = JSON.stringify([...values]);
  for (const unavailable of [{ locked: true }, { kids: true }, { pending: true }]) {
    store.setNativeAccountProjection(native("account.a", unavailable));
    assert.equal(loadTiming(key), null, JSON.stringify(unavailable));
    saveTiming(key, record({ handSeconds: 9 }));
  }
  store.setNativeAccountProjection({ scope: "account.a", profiles: [] });
  assert.equal(loadTiming(key), null);
  saveTiming(key, record({ handSeconds: 9 }));
  store.blockNativeAccountProjection("account.a");
  assert.equal(loadTiming(key), null);
  saveTiming(key, record({ handSeconds: 9 }));
  assert.equal(JSON.stringify([...values]), before, "a protected, pending, missing or blocked profile writes nothing");
  store.setNativeAccountProjection(null);
  assert.equal(loadTiming(key).handSeconds, 1);
});

test("deleting a profile removes that profile's timing only", () => {
  fresh();
  const key = timingKey(EPISODE, FILE_A);
  saveTiming(key, record({ handSeconds: 1 }));
  setActiveProfile("viewer");
  saveTiming(key, record({ handSeconds: 2 }));
  setActiveProfile("guest");
  saveTiming(key, record({ handSeconds: 3 }));
  assert.deepEqual(timingKeys(), [K, `${K}.guest`, `${K}.viewer`]);
  deleteProfile("guest");
  assert.deepEqual(timingKeys(), [K, `${K}.viewer`], "the deleted profile's timing goes with it");
  assert.equal(loadTiming(key).handSeconds, 1, "deleting the active profile falls back to the owner, whose timing stays");
  setActiveProfile("viewer");
  assert.equal(loadTiming(key).handSeconds, 2);
});

test("saved timing is never exported in a backup and a backup can never write it", () => {
  fresh();
  saveTiming(timingKey(EPISODE, FILE_A), record({ handSeconds: 1 }));
  const backup = JSON.parse(store.exportBackup());
  assert.equal(Object.keys(backup.data).some((key) => key.includes("subtitleTiming")), false);
  assert.equal(JSON.stringify(backup).includes(FILE_A), false);
  fresh();
  const smuggled = { records: { [timingKey(EPISODE, FILE_A)]: { ...record({ handSeconds: 7 }), updated: 1 } } };
  assert.equal(store.importBackup(JSON.stringify({ data: { "vortx.web.recent.v1": ["query"], [K]: smuggled } })), true);
  assert.equal(values.has(K), false, "an imported file cannot plant a timing record");
  assert.equal(loadTiming(timingKey(EPISODE, FILE_A)), null);
});
