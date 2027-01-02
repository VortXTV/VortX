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
const storage = (values) => ({
  getItem: (key) => (values.has(key) ? values.get(key) : null),
  setItem: (key, value) => values.set(key, String(value)),
  removeItem: (key) => values.delete(key),
  clear: () => values.clear(),
});
globalThis.localStorage = storage(values);
globalThis.sessionStorage = storage(new Map());
globalThis.document = {
  documentElement: {
    dataset: {},
    style: { setProperty() {}, removeProperty() {} },
  },
};
globalThis.window = new EventTarget();
globalThis.matchMedia = () => ({ matches: false });

const look = {
  accentID: "vortx",
  background: "warm",
  textScale: 1,
  audioLang: "en",
  subtitleLang: "en",
  subtitlesMode: "always",
};
values.set(
  "vortx.web.profiles.v1",
  JSON.stringify([
    { id: "owner", name: "Owner", avatar: "🦊", look },
    { id: "overlay", name: "Overlay", avatar: "🐼", look },
  ]),
);
values.set("vortx.web.activeProfile.v1", "owner");

const { setActiveProfile } = await import("./profiles.ts");
const {
  clearProgress,
  registerCwSyncPusher,
  completedEpisodeIds,
  cwPosition,
  cwProgressForEpisodes,
  cwResumeId,
  setNativeAccountProjection,
  webProgressTombstones,
  continueWatching,
  exportBackup,
  importBackup,
  mergeContinueWatching,
  recordProgress,
} = await import("./store.ts");

const entry = (patch = {}) => ({
  id: "tmdb:1396",
  type: "series",
  name: "Breaking Bad",
  poster: "https://img/current.jpg",
  resumeId: "tt0903747:5:16",
  position: 1200,
  duration: 2700,
  updatedAt: 200,
  ...patch,
});

const clearCW = () => {
  for (const key of [...values.keys()]) {
    if (key.startsWith("vortx.web.cw.")) values.delete(key);
  }
  values.set("vortx.web.activeProfile.v1", "owner");
};

for (const native of [true, false]) for (const type of ["movie", "series"]) {
  for (const result of ["newer", "older", "absent", "removed", "sibling"]) {
    if (result === "sibling" && type !== "series") continue;
    test(`late viewer confirmation keeps the pause time · ${type} ${native ? "app" : "web"} ${result}`, () => {
      clearCW();
      const paused = 1_700_000_000_000;
      const clock = Date.now;
      const row = entry({ type, id: "tt77", resumeId: type === "movie" ? "tt77" : "tt77:2:2" });
      const remote = { ...row, position: 200, duration: 600, updatedAt: paused + (result === "older" ? -5000 : 5000),
        resumeId: result === "sibling" ? "tt77:2:3" : row.resumeId };
      const present = result !== "absent" && result !== "removed";
      const pushes = [];
      try {
        Date.now = () => paused + 5000;
        if (native) {
          setNativeAccountProjection({
            scope: "account.synthetic", profiles: [{ id: "owner", main: true, binding: "pause" }],
            watchRemovalsByProfile: { owner: result === "removed" ? [{ ...row, aliases: [], removedAt: paused + 5000 }] : [] },
            continueByProfile: { owner: present ? [{ ...remote, t: 200_000, d: 600_000, updatedAt: remote.updatedAt / 1000 }] : [] },
          }, () => ({ addons: [], progress: {} }));
        } else if (present) mergeContinueWatching([remote]);
        else if (result === "removed") {
          mergeContinueWatching([remote]);
          clearProgress(row.id, type);
        }
        Date.now = () => paused + 10000;
        registerCwSyncPusher(change => pushes.push(change));
        recordProgress(row, 109, 600, undefined, undefined, undefined, false, true, paused);
        const suppressed = result === "newer" || result === "removed";
        assert.equal(cwPosition(row.resumeId), suppressed ? result === "newer" ? 200 : 0 : 109);
        assert.deepEqual(pushes.map(h => h.entry.updatedAt), suppressed ? [] : [paused]);
        if (result === "sibling") assert.equal(cwPosition(remote.resumeId), 200);
        recordProgress(row, 121, 600);
        assert.equal(cwPosition(row.resumeId), 121, "playing again records normal progress");
      } finally {
        Date.now = clock;
        registerCwSyncPusher(null);
        setNativeAccountProjection(null, () => ({ addons: [], progress: {} }));
        clearCW();
      }
    });
  }
}

test("local Up next stays with its viewer and requires the matching finish marker", async () => {
  clearCW();
  const title = entry({ id: "tt0903747", resumeId: "tt0903747:1:1" });
  recordProgress(title, 235, 260);
  recordProgress(title, 248, 260, undefined, undefined, () => "tt0903747:1:2");
  const fresh = await import("./store.ts?up-next-reload");
  const read = () => fresh.continueWatching().map(row => [row.resumeId, row.position]);
  assert.deepEqual(read(), [["tt0903747:1:2", 0]]);
  assert.deepEqual(fresh.webProgressEntries(), []);
  setActiveProfile("overlay");
  assert.deepEqual(read(), []);
  setActiveProfile("owner");
  assert.deepEqual(read(), [["tt0903747:1:2", 0]]);
  values.delete("vortx.web.cw.removed.v1");
  assert.deepEqual(read(), []);
});

test("episode progress indexes the current viewer's newest exact positions once for a long series", t => {
  clearCW();
  const rows = Array.from({ length: 40 }, (_, i) => entry({ resumeId: "tt0903747:5:" + (i + 1), position: i, duration: 100 }));
  rows.push(entry({ resumeId: "imdb:tt0903747:5:16", position: 45, duration: 100, updatedAt: 300 }));
  const raw = JSON.stringify(rows);
  values.set("vortx.web.cw.v1", raw);
  const parse = JSON.parse;
  let reads = 0;
  t.mock.method(JSON, "parse", function (text, ...args) {
    const parsed = parse(text, ...args);
    if (text === raw) {
      for (const row of parsed) {
        const id = row.resumeId;
        Object.defineProperty(row, "resumeId", { get() { reads++; return id; } });
      }
    }
    return parsed;
  });
  const ids = Array.from({ length: 1_200 }, (_, i) => "tt0903747:5:" + (i + 1));
  const result = cwProgressForEpisodes(ids);
  assert.equal(result[15], .45);
  assert.equal(result[16], .16);
  assert.equal(result[1_199], 0);
  assert.ok(reads <= rows.length * 6, "history must not be scanned again for every episode");
  setActiveProfile("overlay");
  assert.deepEqual(cwProgressForEpisodes([ids[15]]), [0]);
  clearCW();
});

test("player previews use only the active profile's completed episode in this series", () => {
  clearCW();
  const episode = entry({ resumeId: "episode-2" });
  const ids = ["episode-1", "episode-2"];
  recordProgress(episode, 94, 100);
  assert.deepEqual(completedEpisodeIds(episode.id, ids), new Set());
  recordProgress(episode, 95, 100);
  assert.deepEqual(completedEpisodeIds(episode.id, ids), new Set(["episode-2"]));
  assert.deepEqual(completedEpisodeIds("tmdb:2710", ids), new Set());
  setActiveProfile("overlay");
  assert.deepEqual(completedEpisodeIds(episode.id, ids), new Set());
  setActiveProfile("owner");
  assert.deepEqual(completedEpisodeIds(episode.id, ids), new Set(["episode-2"]));
  clearCW();
});

test("web Continue Watching rejects zero duration and tombstones the exact finish boundary", () => {
  clearCW();
  recordProgress(entry(), 10, 0);
  assert.deepEqual(continueWatching(), [], "zero duration is never valid progress");

  recordProgress(entry(), 100, 200);
  assert.equal(continueWatching().length, 1, "in-progress playback is retained");
  recordProgress(entry(), 190, 200);
  assert.deepEqual(continueWatching(), [], "exactly 95% is finished");
  assert.equal(
    mergeContinueWatching([entry({ position: 100, duration: 200, updatedAt: 0 })]),
    false,
    "stale hydration cannot resurrect a finished row",
  );
});

test("backup validates and restores timestamped Continue Watching removals", () => {
  clearCW();
  const tombstones = [{ keys: ["id:series:imdb:tt0903747"], removedAt: 1234 }];
  values.set("vortx.web.cw.removed.v1", JSON.stringify(tombstones));
  const backup = exportBackup();
  values.delete("vortx.web.cw.removed.v1");
  assert.equal(importBackup(backup), true);
  assert.deepEqual(JSON.parse(values.get("vortx.web.cw.removed.v1")), tombstones);

  const malformed = JSON.parse(backup);
  malformed.data["vortx.web.cw.removed.v1"] = [{ keys: [7], removedAt: "now" }];
  values.set("sentinel", "preserved");
  assert.equal(importBackup(JSON.stringify(malformed)), false, "malformed tombstones reject the whole restore");
  assert.equal(values.get("sentinel"), "preserved");
});

const browserChoices = ["onlineSkipSuggestions", "trailerAutoplayAllowed", "trailerAutoplaySound"];
const backupSettingsKey = "vortx.web.settings.v1";

test("a backup round trip moves ordinary playback settings but never this browser's permissions", t => {
  const previous = values.get(backupSettingsKey);
  t.after(() => previous === undefined ? values.delete(backupSettingsKey) : values.set(backupSettingsKey, previous));
  values.set(backupSettingsKey, JSON.stringify({
    skipStep: 20, trailerAutoplayOrder: "latest", trailerAutoplayTeasersOnly: true,
    onlineSkipSuggestions: true, trailerAutoplayAllowed: true, trailerAutoplaySound: false,
  }));
  const file = exportBackup();
  const exported = JSON.parse(file).data[backupSettingsKey];
  for (const key of browserChoices) assert.equal(Object.hasOwn(exported, key), false, key);
  const local = { onlineSkipSuggestions: false, trailerAutoplayAllowed: true, trailerAutoplaySound: true };
  values.set(backupSettingsKey, JSON.stringify({ skipStep: 10, ...local }));
  assert.equal(importBackup(file), true);
  const restored = JSON.parse(values.get(backupSettingsKey));
  for (const key of browserChoices) assert.equal(restored[key], local[key], key);
  assert.equal(restored.skipStep, 20);
  assert.equal(restored.trailerAutoplayOrder, "latest");
  assert.equal(restored.trailerAutoplayTeasersOnly, true);
});

test("an arbitrary backup can neither grant browser permissions nor replace explicit local choices", t => {
  const previous = values.get(backupSettingsKey);
  t.after(() => previous === undefined ? values.delete(backupSettingsKey) : values.set(backupSettingsKey, previous));
  const arbitrary = (value) => JSON.stringify({ data: { [backupSettingsKey]: {
    skipStep: 5, onlineSkipSuggestions: value, trailerAutoplayAllowed: value, trailerAutoplaySound: value,
  } } });
  for (const raw of [null, "not JSON", '{"onlineSkipSuggestions":"true","trailerAutoplayAllowed":1,"trailerAutoplaySound":{}}']) {
    if (raw === null) values.delete(backupSettingsKey); else values.set(backupSettingsKey, raw);
    assert.equal(importBackup(arbitrary(true)), true);
    const restored = JSON.parse(values.get(backupSettingsKey));
    assert.equal(restored.skipStep, 5);
    for (const key of browserChoices) assert.equal(restored[key] ?? false, false, key);
  }
  for (const local of [true, false]) {
    values.set(backupSettingsKey, JSON.stringify(Object.fromEntries(browserChoices.map(key => [key, local]))));
    assert.equal(importBackup(arbitrary(!local)), true);
    const restored = JSON.parse(values.get(backupSettingsKey));
    for (const key of browserChoices) assert.equal(restored[key], local, key);
  }
});

test("a failed local backup write preserves earlier settings and add-on slots", () => {
  const settingsKey = "vortx.web.settings.v1", addonsKey = "vortx.web.addons.v1", libraryKey = "vortx.web.library.v1";
  const oldSettings = values.get(settingsKey), oldAddons = values.get(addonsKey);
  const setItem = localStorage.setItem;
  values.set(settingsKey, '{"accentID":"forest"}'); values.delete(addonsKey);
  localStorage.setItem = (key, value) => {
    if (key === libraryKey) throw new DOMException("synthetic quota", "QuotaExceededError");
    setItem(key, value);
  };
  try {
    const data = { [settingsKey]: { accentID: "royal" }, [addonsKey]: ["https://example.invalid/manifest.json"], [libraryKey]: [] };
    assert.equal(importBackup(JSON.stringify({ data })), false);
    assert.equal(values.get(settingsKey), '{"accentID":"forest"}');
    assert.equal(values.has(addonsKey), false);
  } finally {
    localStorage.setItem = setItem;
    if (oldSettings === undefined) values.delete(settingsKey); else values.set(settingsKey, oldSettings);
    if (oldAddons === undefined) values.delete(addonsKey); else values.set(addonsKey, oldAddons);
  }
});

test("web Continue Watching keeps alias removal and profile boundaries durable", () => {
  clearCW();
  values.set(
    "vortx.web.cw.v1",
    JSON.stringify([
      entry(),
      entry({
        id: "imdb:tt0903747",
        poster: "https://img/old.jpg",
        resumeId: "tt0903747:5:15",
        updatedAt: 100,
      }),
    ]),
  );
  assert.deepEqual(continueWatching().map((item) => item.id), ["tmdb:1396"], "owner aliases render once");

  clearProgress("tmdb:1396");
  assert.deepEqual(continueWatching(), [], "explicit removal clears the whole alias component");
  assert.equal(
    mergeContinueWatching([entry({ id: "imdb:tt0903747", updatedAt: 150 })]),
    false,
    "stale account hydration cannot resurrect a tombstoned alias",
  );

  const rewatchAt = Date.now() + 1000;
  assert.equal(
    mergeContinueWatching([entry({ id: "imdb:tt0903747", updatedAt: rewatchAt, position: 60 })]),
    true,
    "newer playback explicitly re-adds the title",
  );
  assert.deepEqual(continueWatching().map((item) => item.id), ["imdb:tt0903747"]);

  values.set("vortx.web.cw.v1.overlay", JSON.stringify([entry({ id: "tt7654321", resumeId: "tt7654321:1:1" })]));
  setActiveProfile("overlay");
  assert.deepEqual(continueWatching().map((item) => item.id), ["tt7654321"], "overlay reads only its scope");
  clearProgress("tt7654321");
  assert.deepEqual(continueWatching(), [], "overlay removal applies only to the overlay scope");

  setActiveProfile("owner");
  assert.deepEqual(
    continueWatching().map((item) => item.id),
    ["imdb:tt0903747"],
    "switching back restores the untouched owner rail",
  );
  assert.ok(values.has("vortx.web.cw.removed.v1"));
  assert.ok(values.has("vortx.web.cw.removed.v1.overlay"));
});

test("finishing one episode survives reload without dismissing unfinished siblings or another viewer", async () => {
  clearCW();
  const later = entry({ resumeId: "tt0903747:1:5" });
  const earlier = entry({ resumeId: "tt0903747:1:2" });
  values.set("vortx.web.cw.v1", JSON.stringify([later, earlier]));
  values.set("vortx.web.cw.v1.overlay", JSON.stringify([earlier]));
  recordProgress(earlier, 189, 200);
  assert.equal(cwPosition(earlier.resumeId), 189);
  recordProgress(earlier, 190, 200);
  const reloaded = await import("./store.ts?finish-reload");
  assert.equal(reloaded.cwResumeId(later.id), later.resumeId);
  assert.equal(reloaded.cwPosition(later.resumeId), 1200);
  assert.equal(reloaded.cwPosition(earlier.resumeId), 0);
  const [{ removedAt }] = reloaded.webProgressTombstones();
  assert.equal(reloaded.mergeContinueWatching([
    entry({ id: "tt0903747", resumeId: "imdb:TT0903747:1:2", updatedAt: removedAt }),
    entry({ id: "tmdb:tv:1396", resumeId: "tmdb:1396:1:2", updatedAt: removedAt - 1 }),
  ]), false, "stale aliases of the finished episode stay hidden");
  assert.ok(reloaded.mergeContinueWatching([{ ...earlier, updatedAt: removedAt + 1 }]));
  assert.equal(reloaded.cwResumeId(later.id), earlier.resumeId, "a real rewatch wins");
  setActiveProfile("overlay");
  assert.equal(reloaded.cwPosition(earlier.resumeId), 1200);
  setActiveProfile("owner");
});

test("a finish cannot extend an older explicit series dismissal across a newer play", () => {
  clearCW();
  const original = entry({ resumeId: "episode-one" });
  const later = entry({ resumeId: "episode-five" });
  const earlier = entry({ resumeId: "episode-two" });
  const clock = Date.now;
  try {
    Date.now = () => 300;
    values.set("vortx.web.cw.v1", JSON.stringify([original]));
    clearProgress(original.id);
    Date.now = () => 400;
    recordProgress(later, 100, 200);
    Date.now = () => 500;
    recordProgress(earlier, 200, 200);
    assert.equal(cwResumeId(later.id), later.resumeId);
    assert.equal(mergeContinueWatching([original, { ...earlier, updatedAt: 450 }]), false);
    clearProgress(later.id);
    assert.deepEqual(continueWatching(), []);
    assert.equal(mergeContinueWatching([{ ...later, updatedAt: 450 }]), false);
  } finally { Date.now = clock; }
});

test("native overlay and pending episode removals leave other episodes visible and respect viewer binding", () => {
  clearCW();
  const profile = { id: "owner", main: true, binding: "first" };
  const earlier = entry({ resumeId: "tt0903747:1:2" });
  const later = entry({ resumeId: "tt0903747:1:5" });
  const remote = { ...later, updatedAt: 10, t: 30_000, d: 60_000 };
  const view = { scope: "account.synthetic", profiles: [profile], watchRemovalsByProfile: {}, continueByProfile: {} };
  const pending = { addons: [], progress: {} };
  try {
    setNativeAccountProjection(view, () => pending);
    recordProgress(later, 30, 60);
    recordProgress(earlier, 25, 60);
    view.watchRemovalsByProfile.owner = [{ ...earlier, aliases: [later.resumeId], removedAt: Date.now() + 10 }];
    assert.equal(cwPosition(earlier.resumeId), 0);
    assert.equal(cwPosition(later.resumeId), 30, "native episode completion cannot erase browser progress on E5");
    view.watchRemovalsByProfile.owner = [];
    recordProgress(earlier, 60, 60);
    const markers = webProgressTombstones();
    pending.progress[""] = { entries: [], tombstones: markers };
    view.continueByProfile.owner = [remote, { ...remote, resumeId: earlier.resumeId }];
    assert.equal(cwPosition(earlier.resumeId), 0);
    assert.equal(cwResumeId(later.id), later.resumeId);
    view.continueByProfile.owner[1].updatedAt = Math.ceil(markers[0].removedAt / 1000) + 1;
    assert.equal(cwPosition(earlier.resumeId), 30, "native rewatch supersedes the pending finish");
    view.continueByProfile.owner[1].updatedAt = 10;
    pending.progress = {};
    profile.binding = "second";
    assert.equal(cwPosition(earlier.resumeId), 30, "a different native slot has independent progress");
    assert.deepEqual(webProgressTombstones(), []);
    profile.binding = "first";
    profile.locked = true;
    assert.deepEqual(continueWatching(), []);
    assert.deepEqual(webProgressTombstones(), []);
  } finally { setNativeAccountProjection(null, () => ({ addons: [], progress: {} })); }
});

test("episode finish retention is bounded independently from explicit title dismissals", () => {
  clearCW();
  values.set("vortx.web.cw.removed.v1", JSON.stringify([{ keys: ["movie\u001fimdb:tt1"], removedAt: 100 }]));
  const clock = Date.now;
  let time = 200;
  try {
    Date.now = () => time++;
    for (let episode = 1; episode <= 103; episode++) {
      recordProgress(entry({ resumeId: "tt0903747:1:" + episode }), 95, 100);
    }
    assert.equal(webProgressTombstones().length, 101, "one dismissal plus the 100 latest episode finishes");
    assert.equal(mergeContinueWatching([entry({ type: "movie", id: "tt1", resumeId: "tt1", updatedAt: 99 })]), false);
    assert.equal(mergeContinueWatching([entry({ resumeId: "tt0903747:1:4", updatedAt: 99 })]), false);
    assert.equal(mergeContinueWatching([entry({ resumeId: "tt0903747:1:3", updatedAt: 99 })]), true);
  } finally { Date.now = clock; }
});

test("a native opaque played ID stays episode-specific even when also listed as a link", () => {
  clearCW();
  const profile = { id: "owner", main: true, binding: "opaque" };
  const earlier = entry({ resumeId: "opaque-video-two" });
  const later = entry({ resumeId: "opaque-video-five" });
  const view = { scope: "account.synthetic", profiles: [profile], watchRemovalsByProfile: {}, continueByProfile: {} };
  try {
    setNativeAccountProjection(view);
    recordProgress(later, 50, 100);
    recordProgress(earlier, 42, 100);
    view.watchRemovalsByProfile.owner = [{ ...earlier, aliases: [earlier.id, earlier.resumeId], removedAt: Date.now() + 1 }];
    assert.equal(cwPosition(earlier.resumeId), 0);
    assert.equal(cwPosition(later.resumeId), 50);
    view.watchRemovalsByProfile.owner[0].resumeId = earlier.id;
    assert.deepEqual(continueWatching(), [], "an explicit native title removal still covers every episode");
  } finally { setNativeAccountProjection(null); }
});

test("an older finish retains fresher synced progress and prunes stale aliases on disk", () => {
  clearCW();
  const episode = entry({ resumeId: "tt0903747:1:2" });
  const rewatch = { ...episode, updatedAt: Date.now() + 10_000 };
  const alias = entry({ resumeId: "tmdb:1396:1:2" });
  values.set("vortx.web.cw.v1", JSON.stringify([rewatch, alias]));
  recordProgress(episode, 95, 100);
  assert.equal(cwPosition(episode.resumeId), rewatch.position);
  assert.deepEqual(JSON.parse(values.get("vortx.web.cw.v1")), [rewatch]);
});

test("a provider's reused opaque episode label cannot finish a different title", () => {
  clearCW();
  const first = entry({ resumeId: "episode-2" });
  const other = { ...first, id: "tt111", name: "Another series" };
  values.set("vortx.web.cw.v1", JSON.stringify([other]));
  recordProgress(first, 95, 100);
  assert.deepEqual(continueWatching(), [other]);
});

test("native progress reads only expand synced removals when local positions need filtering", () => {
  clearCW();
  const profile = { id: "owner", main: true, binding: "reads" };
  const remote = entry({ t: 30_000, d: 60_000 });
  const local = entry({ resumeId: "tt0903747:2:3" });
  let reads = 0;
  const removals = [];
  const view = {
    scope: "account.synthetic", profiles: [profile], continueByProfile: { owner: [remote] },
    watchRemovalsByProfile: { get owner() { ++reads; return removals; } },
  };
  try {
    setNativeAccountProjection(view, () => ({ addons: [], progress: {} }));
    assert.equal(cwPosition(remote.resumeId), 30);
    assert.equal(reads, 0);
    recordProgress(local, 20, 60);
    assert.equal(cwPosition(local.resumeId), 20);
    removals.push({ ...local, aliases: [], removedAt: Date.now() + 100 });
    assert.equal(cwPosition(local.resumeId), 0);
    assert.equal(cwPosition(remote.resumeId), 30);
  } finally { setNativeAccountProjection(null, () => ({ addons: [], progress: {} })); }
});
