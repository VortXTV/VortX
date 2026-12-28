import test from "node:test";
import assert from "node:assert/strict";
import { fresh, deferred, seedOwned, session } from "./auth-adoption.fixtures.mjs";

const item = { type: "series", id: "tt1234567" };
const episodes = (season = 1, show = item.id) => [3, 1, 2].map(episode => ({ id: show + ":" + season + ":" + episode, season, episode }));
const files = (...names) => names.map((name, i) => new File(["1\n00:00:01,000 --> 00:00:02,000\n<i>line " + i + "</i>\n"], name));
const entries = () => [...localStorage.values].filter(([k]) => k.startsWith("vortx.web.season-subtitles."));
async function fixture(account = false) {
  const { query, vault, account: app } = await fresh({ account });
  if (!account) localStorage.setItem("vortx.web.profiles.v1", JSON.stringify(["one", "two", "kid"].map(id =>
    ({ id, name: id, look: {}, kids: id === "kid" }))));
  if (!account) localStorage.setItem("vortx.web.activeProfile.v1", "one");
  if (account) {
    seedOwned(session());
    app.currentSession();
    assert.ok(app.applySyncDoc({ vortx: { profiles: [
      { id: "test-main", name: "Viewer", main: true, locked: false, settings: { isKids: false } },
    ] } }));
  } else vault.startSessionAuthority();
  const profiles = await import("./profiles.ts" + query);
  const { seasonSubtitles } = await import("./seasonSubtitles.ts" + query);
  const open = (videos = episodes(), season = 1, title = item, current = () => true) =>
    seasonSubtitles(title, season, videos, current);
  return { open, profiles, app, query };
}

test("only complete, unique, corroborated episodes are offered, including specials", async () => {
  const { open } = await fixture();
  assert.deepEqual(open().episodes, [1, 2, 3]);
  assert.deepEqual(open(episodes(0), 0).episodes, [1, 2, 3]);
  const [third, first, second] = episodes();
  assert.deepEqual(open([third, first, second, { ...first, id: "opaque" }]).episodes, [2, 3]);
  assert.deepEqual(open([third, first, second, { ...first, season: 2 }]).episodes, [2, 3]);
  assert.equal(open([{ ...third, id: item.id + ":2:3" }, { ...second, episode: undefined },
    { ...first, id: "other:1:1" }]), undefined);
  assert.equal(open(episodes(), 1, { ...item, type: "movie" }), undefined);
  assert.equal(open(episodes(), 1, { ...item, isLive: true }), undefined);
});

test("review never infers from order, dates, bare numbers, ranges or conflicting candidates", async () => {
  const { open } = await fixture();
  const scope = open();
  const batch = await scope.review(files("2024.05.01.srt", "02.srt", "A.S01E03.en.srt", "1x02.srt", "E01.srt",
    "S01E01-E02.srt", "S02E01.srt", "S01E01S02E01.srt", "S01E01 + 02.srt", "S01E01E02.srt", "S01E01x02.srt",
    "S01E01 - S01E03.srt", "S01E04.srt"));
  assert.deepEqual(batch.rows.map(row => row.episode), [null, null, 3, 2, null, null, null, null, null, null, null, null, null]);
  const duplicate = await scope.review(files("S01E02.en.srt", "S01E02.fr.srt", "Season 01 Episode 01.srt"));
  assert.deepEqual(duplicate.rows.map(row => row.episode), [null, null, 1]);
  assert.equal(duplicate.save([2, 2, 1]), false);
  assert.equal(duplicate.save([2, 4, 1]), false);
  assert.deepEqual(entries(), []);
  assert.ok(duplicate.save([2, null, 3]));
  assert.equal(scope.read(2).cues[0].text, "line 0");
  assert.equal(scope.read(3).cues[0].text, "line 2");
  assert.equal(scope.read(1), undefined);
  assert.equal(duplicate.save([1, null, null]), false, "a review cannot be replayed");
});

test("only approved plain cue copies restore on the same episode, profile, series and season", async () => {
  const { open, profiles } = await fixture();
  const scope = open();
  const approved = new File(["WEBVTT\n\nNOTE never-save\n\n00:01.000 --> 00:02.000\n<b>Hello</b> &lt;ok&gt;"], "sensitive.S01E02.en.vtt");
  const ass = new File(["[Events]\nDialogue: 0,0:00:01.00,0:00:02.00,Default,,0,0,0,,World"], "S1E3.ssa");
  const batch = await scope.review([approved, ass, ...files("S01E01.srt")]);
  assert.ok(batch.save([2, 3, null]));
  assert.equal(entries().length, 1);
  assert.doesNotMatch(JSON.stringify(entries()), /sensitive|never-save|tt1234567|line 0|<b>|S01E02|owner|\.vtt|\.ssa/);
  assert.equal(open().read(2).cues[0].text, "Hello <ok>");
  assert.equal(open().read(3).cues[0].text, "World");
  assert.equal(open().read(1), undefined);
  assert.equal(open(episodes(2), 2).read(2), undefined);
  assert.equal(open(episodes(1, "tt7654321"), 1, { ...item, id: "tt7654321" }).read(2), undefined);
  profiles.setActiveProfile("two");
  assert.equal(scope.read(2), undefined);
  assert.equal(open().read(2), undefined);
  profiles.setActiveProfile("kid");
  assert.equal(open(), undefined);
  profiles.setActiveProfile("one");
  assert.equal(scope.read(2), undefined, "a viewer round trip retires the old review");
  const again = open();
  assert.ok(again.remove(2));
  assert.equal(again.read(2), undefined);
  assert.equal(again.read(3).cues[0].text, "World");
  assert.ok(again.remove("all"));
  assert.equal(entries().length, 0);
});

test("read bounds, unsupported formats, paths, failed reads and cancellation fail closed", async () => {
  const { open } = await fixture();
  let count = 0;
  const fake = (name, size = 1) => ({ name, size, async arrayBuffer() { count++; throw Error(); } });
  const scope = open();
  const checked = await scope.review([fake("../../S1E1.srt"), fake("C:\\S1E2.srt"), fake("S01E01.zip"), fake("S01E01.srt", 8388609),
    fake("S1E1.srt"), new File(["not captions"], "S1E2.ssa"), ...files("S1E3.srt")]);
  assert.equal(count, 1);
  assert.equal(checked.rows.length, 1);
  assert.equal(checked.skipped, 6);
  assert.equal(await scope.review(Array(65).fill(fake("S1E1.srt"))), undefined);
  assert.equal(await scope.review(Array(3).fill(fake("S1E1.srt", 8388608))), undefined);
  assert.equal(count, 1);
  const gate = deferred();
  let alive = true;
  const inFlight = scope.review([{ ...fake("s1e1.srt"), arrayBuffer: () => gate.promise }, fake("S01E02.srt")], () => alive);
  alive = false;
  gate.resolve(new ArrayBuffer(1));
  assert.equal(await inFlight, undefined);
  assert.equal(count, 1);
  assert.deepEqual(entries(), []);
});

test("quota, conflicting writes, an ended play and untrusted device data never overwrite a prior copy", async () => {
  const { open } = await fixture();
  let owns = true;
  const scope = open(episodes(), 1, item, () => owns);
  const stale = await scope.review(files("S1E1.srt"));
  const batch = await scope.review(files("S1E2.srt"));
  assert.ok(batch.save([2]));
  assert.equal(stale.save([1]), false);
  const before = entries();
  const replacement = await scope.review(files("S1E3.srt"));
  localStorage.fault = op => { if (op === "before-set") throw Error("full"); };
  assert.equal(replacement.save([3]), false);
  localStorage.fault = undefined;
  assert.deepEqual(entries(), before);
  const pending = await scope.review(files("S1E1.srt"));
  owns = false;
  assert.equal(scope.read(2), undefined);
  assert.equal(pending.save([1]), false);
  assert.deepEqual(entries(), before);
  const unsafeCue = "<script>x</script>";
  const corrupt = before[0][1].replace("line 0", unsafeCue);
  assert.notEqual(corrupt, before[0][1]);
  localStorage.setItem(before[0][0], corrupt);
  assert.equal(open().read(2), undefined);
  assert.ok(open().remove("all"));
  assert.deepEqual(entries(), []);
});

test("deleting an inactive profile and signing out remove device copies", async () => {
  const { open, profiles } = await fixture();
  profiles.setActiveProfile("two");
  assert.ok((await open().review(files("S1E2.srt"))).save([2]));
  profiles.setActiveProfile("one");
  profiles.deleteProfile("two");
  assert.deepEqual(entries(), []);
  const signed = await fixture(true);
  assert.ok((await signed.open().review(files("S1E3.srt"))).save([3]));
  await signed.app.signOut();
  assert.deepEqual(entries(), []);
});

test("a local copy is bound to both its reviewed bytes and episode, including well-formed swapped VTT", async () => {
  const { open } = await fixture();
  const scope = open();
  assert.ok((await scope.review(files("S1E1.en.srt", "S1E2.en.srt"))).save([1, 2]));
  const [[key, raw]] = entries();
  localStorage.setItem(key, raw.replace("line 0", "line 1"));
  assert.equal(scope.read(1), undefined);
  assert.equal(scope.read(2).cues[0].text, "line 1");
});

test("identities with an extra range marker cannot preselect a single episode", async () => {
  const { open } = await fixture();
  const batch = await open().review(files("S01E02&E03.srt", "S01E01–E02.srt", "S01E03 [1x02].srt",
    "S01E01-E02-E03.srt", "S01E03-04.srt", "S01E02 to 03.srt"));
  assert.ok(batch.rows.every(row => row.episode === null));
});

test("a replacement account roster cannot inherit the previous owner's saved season", async () => {
  const { open, profiles } = await fixture(true);
  const owner = profiles.activeProfileId();
  const scope = open();
  assert.ok((await scope.review(files("S1E1.en.srt"))).save([1]));
  let retired = false;
  const off = scope.watch(() => { retired = true; });
  profiles.mergeSyncedProfiles([{ id: "different-main", main: true, name: "New viewer" }], new Set([owner]));
  off();
  assert.equal(retired, true);
  assert.equal(scope.read(1), undefined);
  assert.equal(open()?.read(1), undefined);
  assert.deepEqual(entries(), []);
});

test("contradictory series identities or split ranges require manual review", async () => {
  const { open } = await fixture();
  const scope = open();
  const batch = await scope.review(files("tt7654321.S01E01.en.srt", "S1E2.tmdb-123.srt", "tt1234567.S01E03.srt"));
  assert.deepEqual(batch.rows.map(row => row.episode), [null, null, 3]);
  const ranges = await scope.review(files("S1E1,02.srt", "S1E2~03.srt", "S1E3 through 05.srt"));
  assert.deepEqual(ranges.rows.map(row => row.episode), [null, null, null]);
});
