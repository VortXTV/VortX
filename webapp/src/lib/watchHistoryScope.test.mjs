import test from "node:test";
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { fresh, seedOwned, session } from "./auth-adoption.fixtures.mjs";

test("received aliases respect episode resets and newer watches, and stale account changes prevent a file commit", async () => {
  const { local, locks } = await fresh();
  const fixture = JSON.parse(readFileSync(new URL("./fixtures/native-sync-carrier.json", import.meta.url), "utf8"));
  const doc = structuredClone(fixture.cases[0].document), native = doc.nativeSync;
  seedOwned(session(native.scope.slice("account.".length)));
  const vault = await import("./vault.ts");
  vault.startSessionAuthority();
  const profiles = await import("./profiles.ts");
  const store = await import("./store.ts");
  const { projectNativeSync } = await import("./nativeSyncProjection.ts");
  const { historyFile } = await import("./watchHistoryFile.ts");
  const context = { metaId: "tt123", type: "series", name: "Show", updatedAt: 1700000000 };
  native.watches[native.ownerProfileId] = {
    identityLinks: [["tt123", "tmdb:456"]],
    log: {
      "tt123:1:1": { reset_at: 1710000000 },
      "tt123:1:2": { watched_at: 1710000000, times_watched: 1 },
    },
    contexts: { "tt123:1:1": context, "tt123:1:2": context },
  };
  const view = projectNativeSync(doc), owner = view.profiles.find(row => row.main);
  store.setNativeAccountProjection(view);
  profiles.setNativeProfiles(view.scope, view.profiles.map(row => ({
    ...row, look: {}, restricted: row.locked || row.pending || row.kids,
  })));
  const current = () => store.openWatchHistory(owner.id, owner.binding);
  const file = (...episodes) => new TextEncoder().encode(historyFile(episodes.map(number => ({
    type: "series", title: "Show", metaId: "tmdb:456", videoId: "tmdb:456:1:" + number,
    watchedAt: "2024-01-01T00:00:00Z", watched: true, offsetMs: 0, durationMs: 0, timesWatched: 1,
  })), "json"));
  const archive = current();
  assert.deepEqual(archive.read().entries.map(row => row.videoId), ["tt123:1:2"]);
  assert.equal(archive.preview(file(1)).accepted, 0, "an alias cannot revive the reset episode");
  assert.equal(archive.preview(file(2)).accepted, 0, "an alias cannot duplicate newer received progress");
  const preview = archive.preview(file(1, 2, 3));
  assert.equal(preview.accepted, 1);
  await preview.confirm();
  assert.deepEqual(archive.read().entries.map(row => row.videoId), ["tt123:1:2", "tmdb:456:1:3"]);
  const aliasDoc = structuredClone(doc);
  const aliasWatch = aliasDoc.nativeSync.watches[native.ownerProfileId];
  aliasWatch.log["tmdb:456:1:4"] = { watched_at: 1715000000, times_watched: 1 };
  aliasWatch.contexts["tmdb:456:1:4"] = { ...context, metaId: "tmdb:456" };
  aliasWatch.log["tt123:1:5"] = {
    watched_at: 1700000000, removed_at: 1710000000, resume_at: 1720000000, resume_ms: 12000, times_watched: 2,
  };
  aliasWatch.contexts["tt123:1:5"] = context;
  store.setNativeAccountProjection(projectNativeSync(aliasDoc));
  const projected = current().read();
  assert.equal(projected.skipped, 0, "preserve the source ID when a native episode has no explicit video ID");
  assert.ok(projected.entries.some(row => row.videoId === "tmdb:456:1:4" && row.metaId === "tmdb:456"));
  const restarted = projected.entries.find(row => row.videoId === "tt123:1:5");
  assert.equal(restarted.watched, false, "a new partial must not revive an earlier removed completion");
  assert.equal(restarted.timesWatched, 0);
  assert.equal(restarted.offsetMs, 12000);

  const linked = structuredClone(doc);
  const watch = linked.nativeSync.watches[native.ownerProfileId];
  watch.identityLinks = [["tt123", "tmdb:456", "kitsu:456"]];
  watch.log["tt123:4"] = { reset_at: 1710000000 };
  watch.log["kitsu:456:5"] = { removed_at: 1710000000 };
  watch.contexts["tt123:4"] = context;
  watch.contexts["kitsu:456:5"] = { ...context, metaId: "kitsu:456" };
  for (const episode of [6, 7, 8]) {
    const unit = "kitsu:456:" + episode;
    watch.log[unit] = { resume_at: 1720000000 + episode, resume_ms: 1000 * episode };
    watch.contexts[unit] = { ...context, metaId: "kitsu:456", durationMs: 100000 };
  }
  const linkedView = projectNativeSync(linked);
  store.setNativeAccountProjection(linkedView);
  assert.equal(linkedView.continueByProfile[owner.id].length, 1);
  assert.deepEqual(current().read().entries.filter(row => !row.watched).map(row => row.offsetMs), [8000, 7000, 6000]);
  const single = (metaId, n) => new TextEncoder().encode(historyFile([{
    type: "series", title: "Show", metaId, videoId: metaId + ":" + n, watchedAt: "2024-01-01T00:00:00Z",
    watched: true, offsetMs: 0, durationMs: 0, timesWatched: 1,
  }], "json"));
  assert.equal(current().preview(single("kitsu:456", 4)).accepted, 0, "one-number episode reset");
  assert.equal(current().preview(single("tt123", 5)).accepted, 0, "reverse one-number episode removal");
  assert.equal(current().preview(single("tt123", 7)).accepted, 0, "a native partial outside the rail wins");
  assert.equal(current().preview(single("tt123", 9)).accepted, 1);
  // The earlier local copy of episode 3 is retired by a native reset, even when saving another unit.
  watch.log["tt123:1:3"] = { reset_at: 1710000000 };
  watch.contexts["tt123:1:3"] = context;
  store.setNativeAccountProjection(projectNativeSync(linked));
  await current().preview(single("tt123", 9)).confirm();
  store.setNativeAccountProjection(view);
  assert.ok(!current().read().entries.some(row => row.videoId === "tmdb:456:1:3"));

  aliasDoc.nativeSync.ownerHistory = {};
  store.setNativeAccountProjection(projectNativeSync(aliasDoc));
  assert.equal(current(), null, "an unsupported native owner document cannot opt into recording");
  assert.throws(() => archive.read());
  store.setNativeAccountProjection(view);
  const pending = current().preview(file(4));
  locks.held = true;
  const commit = pending.confirm();
  seedOwned(session("replacement"));
  const before = new Map(local.values);
  locks.grant();
  await assert.rejects(commit);
  assert.deepEqual(local.values, before);
  assert.equal(current(), null);
});
