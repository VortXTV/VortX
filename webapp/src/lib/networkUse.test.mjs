import { test } from "node:test";
import assert from "node:assert/strict";
import { Storage, deferred } from "./auth-adoption.fixtures.mjs";
const { PreparedEpisodeVideo } = await import("./preparedEpisodeVideo.ts");

function fixture(t) {
  globalThis.localStorage = new Storage();
  globalThis.window = Object.assign(new EventTarget(), { setTimeout, clearTimeout });
  const link = Object.assign(new EventTarget(), { type: "wifi" });
  Object.defineProperty(navigator, "connection", { configurable: true, value: link });
  t.after(() => { delete navigator.connection; delete navigator.onLine; });
  const videos = [];
  globalThis.document = Object.assign(new EventTarget(), {
    visibilityState: "visible",
    createElement() {
      const video = Object.assign(new EventTarget(), {
        paused: true, currentTime: 0, getAttribute() { return this.src; },
        pause() {}, removeAttribute() { this.src = ""; }, load() { this.stopped = true; },
      });
      videos.push(video);
      return video;
    },
  });
  const source = Object.assign(new EventTarget(), {
    paused: false, readyState: 4, currentTime: 800, duration: 1000,
    buffered: { length: 1, start: () => 0, end: () => 990 },
  });
  const row = {}, offer = { row, episodeId: "s1e2", url: "https://media.invalid/a.mp4", current: () => true, retained: () => true };
  const slot = new PreparedEpisodeVideo();
  t.after(() => slot.cancel());
  const tick = (read = async () => offer) => slot.tick(source, () => true, read);
  return { link, videos, source, slot, tick, offer };
}

test("cost evidence distinguishes offline, limited and unknown, with no default change", async t => {
  const { link } = fixture(t);
  const { networkUse, setNetworkMode, watchNetworkUse } = await import("./networkUse.ts");
  const seen = [];
  const off = watchNetworkUse(use => seen.push(use.saving));
  const change = patch => { Object.assign(link, patch); link.dispatchEvent(new Event("change")); };
  assert.equal(networkUse().mode, "usual");
  assert.equal(networkUse().saving, false);
  change({ type: "cellular" });
  assert.equal(networkUse().saving, false);
  change({ metered: true, saveData: true });
  assert.equal(networkUse().saving, false, "a cost report cannot silently opt in");
  change({ metered: false, saveData: false });
  assert.equal(setNetworkMode("metered"), true);
  assert.equal(networkUse().saving, true);
  change({ type: "wifi", metered: true });
  assert.equal(networkUse().cost, "metered");
  change({ metered: false, saveData: true });
  assert.equal(networkUse().cost, "limited");
  change({ saveData: false, type: undefined, metered: undefined, effectiveType: "4g" });
  assert.equal(networkUse().cost, "unknown");
  assert.equal(networkUse().saving, true);
  Object.defineProperty(navigator, "onLine", { configurable: true, value: false });
  window.dispatchEvent(new Event("offline"));
  assert.equal(networkUse().cost, "offline");
  delete navigator.onLine;
  change({ type: "ethernet" });
  assert.equal(networkUse().saving, false);
  assert.equal(setNetworkMode("always"), true);
  assert.equal(networkUse().saving, true);
  assert.equal(setNetworkMode("bad"), false);
  localStorage.fault = phase => { if (phase === "before-set") throw new Error("storage disabled"); };
  assert.equal(setNetworkMode("usual"), false);
  assert.equal(networkUse().saving, true);
  assert.ok(seen.includes(true) && seen.includes(false));
  const count = seen.length;
  off();
  change({ type: "cellular" });
  assert.equal(seen.length, count);
});

test("metered and mobile transitions preserve the prepared video and its exact handoff", async t => {
  const { videos, source, link, slot, tick, offer } = fixture(t);
  localStorage.setItem("vortx.network-use.v1", "metered");
  link.type = "cellular";
  let reads = 0;
  await tick(async () => { reads++; return offer; });
  assert.equal(reads, 1);
  link.type = "wifi";
  await tick();
  assert.equal(videos.length, 1);
  link.metered = true;
  link.dispatchEvent(new Event("change"));
  assert.equal(videos[0].stopped, undefined);
  assert.equal(source.paused, false);
  link.metered = false;
  source.currentTime = 940;
  await tick();
  const adopted = slot.take(offer.row, offer.episodeId, offer.url);
  assert.equal(adopted, videos[0]);
  link.metered = true;
  link.dispatchEvent(new Event("change"));
  assert.equal(adopted.src, offer.url);
});

test("a pending video survives changes to Save data, but an offline report releases it", async t => {
  const { tick, offer, link, videos, source } = fixture(t);
  const { setNetworkMode } = await import("./networkUse.ts");
  const pending = deferred();
  const waiting = tick(() => pending.promise);
  setNetworkMode("always");
  link.type = "cellular";
  link.metered = true;
  link.dispatchEvent(new Event("change"));
  pending.resolve(offer);
  await waiting;
  assert.equal(videos.length, 1);
  link.type = "none";
  link.dispatchEvent(new Event("change"));
  assert.equal(videos[0].stopped, true);
  assert.equal(source.paused, false);
});

test("a late listing cannot start a media read after a brief offline period", async t => {
  const { tick, offer, link, videos } = fixture(t);
  localStorage.setItem("vortx.network-use.v1", "metered");
  const pending = deferred();
  const waiting = tick(() => pending.promise);
  for (const type of ["none", "wifi"]) {
    link.type = type;
    link.dispatchEvent(new Event("change"));
  }
  pending.resolve(offer);
  await waiting;
  assert.equal(videos.length, 0);
});

test("a pause during a listing does not waste the opening before the credits", async t => {
  const { tick, offer, videos, source } = fixture(t);
  const pending = deferred();
  const first = tick(() => pending.promise);
  source.paused = true;
  pending.resolve(offer);
  await first;
  assert.equal(videos.length, 0, "never start a new media read while paused");
  source.paused = false;
  await tick();
  assert.equal(videos.length, 1);
});

test("an expired offer is retired and replaced while there is still headroom", async t => {
  const { tick, offer, videos, source } = fixture(t);
  await tick(async () => ({ ...offer, retained: () => false }));
  source.currentTime = 803;
  await tick();
  assert.equal(videos[0].stopped, true);
  await tick();
  assert.equal(videos.length, 2, "renewal does not wait for the credits");
});
