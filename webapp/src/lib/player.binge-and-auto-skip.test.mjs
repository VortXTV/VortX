import { test, beforeEach } from "node:test";
import assert from "node:assert/strict";
import { existsSync, readFileSync } from "node:fs";
import { registerHooks } from "node:module";
import { fileURLToPath } from "node:url";
import { createFakeDom, FakeEvent, keydown } from "./fixtures/fakeDom.mjs";

// "Still watching?" and automatic skip, driven through the real player (player.ts) and the real controls
// (playerControls.ts) on a small DOM, with a hand-run timer queue and a fixed clock. Each test checks what the
// viewer sees and what the video is asked to do: the count of episodes that started by themselves, the dialog,
// its two buttons and the idle poll; the countdown, its cancel button, a seek and a source fallback.

const state = globalThis.__playerBingeAutoSkip = { host: null, viewer: "A", progress: [] };
const mocks = {
  "./dom": "export const el = (id) => (id === 'player' ? globalThis.__playerBingeAutoSkip.host : null);",
  "./store": "export const cwPosition = () => 0; const s = globalThis.__playerBingeAutoSkip; export const recordProgress = (item, position) => s.progress.push([item.resumeId, position]); export const captureProgressAdmission = () => { const viewer = s.viewer; return () => viewer === s.viewer; };",
  "./desktop": "export const nativePlaybackOwned = () => false;",
  "./nativePlayer": "export const releaseNative = () => {};",
  "./subtitleTimingStore": "export const timingKey = () => null; export const loadTiming = () => null; export const saveTiming = () => {};",
};
registerHooks({
  resolve(specifier, context, next) {
    if (mocks[specifier] && /\/player\.ts$/.test(context.parentURL ?? "")) {
      return { url: "data:text/javascript," + encodeURIComponent(mocks[specifier]), shortCircuit: true };
    }
    if (specifier.startsWith(".") && !/\.[a-z]+$/i.test(specifier) && context.parentURL) {
      const candidate = new URL(specifier + ".ts", context.parentURL);
      if (existsSync(fileURLToPath(candidate))) return { url: candidate.href, shortCircuit: true };
    }
    return next(specifier, context);
  },
});

const HOUR = 60 * 60 * 1000;
let now = Date.UTC(2026, 11, 13, 21, 0, 0);
Date.now = () => now;

const store = new Map();
globalThis.sessionStorage = { getItem: () => null };
globalThis.localStorage = {
  getItem: (k) => (store.has(k) ? store.get(k) : null),
  setItem: (k, v) => store.set(k, String(v)),
  removeItem: (k) => store.delete(k),
  clear: () => store.clear(),
};

/** Timers run only when a test says so. */
let timers = new Map();
let nextTimer = 1;
globalThis.window = Object.assign(new EventTarget(), {
  setTimeout(fn, ms) { const id = nextTimer++; timers.set(id, { fn, ms }); return id; },
  clearTimeout(id) { timers.delete(id); },
  setInterval() { return nextTimer++; }, clearInterval() {}, // the stall watcher never fires in these cases
});
const waiting = (ms) => [...timers.values()].filter((t) => t.ms === ms).length;
const fire = (ms) => {
  const due = [...timers.entries()].filter(([, t]) => t.ms === ms);
  assert.ok(due.length > 0, `a ${ms} ms timer is waiting`);
  for (const [id, t] of due) { timers.delete(id); t.fn(); }
};

globalThis.HTMLElement = class extends EventTarget {};
const dom = createFakeDom({ Base: globalThis.HTMLElement, createElement: (tag) => (tag === "video" ? videoElement() : undefined) });
globalThis.document = dom.document;
dom.document.documentElement.style = { setProperty() {}, removeProperty() {} };

/** A <video> as the player and its controls read it: a real fake element (so querySelector finds it) with the
 *  media fields and methods they use. */
const createdVideos = [];
function videoElement() {
  const video = new dom.FakeElement("video");
  createdVideos.push(video);
  video.srcAssignments = 0;
  Object.defineProperty(video, "src", {
    get() { return this.getAttribute("src") ?? undefined; },
    set(value) { this.srcAssignments++; this.setAttribute("src", value); },
  });
  Object.assign(video, {
    currentTime: 0, duration: 1500, paused: true, ended: false, seeking: false, readyState: 4, muted: false, volume: 1,
    playbackRate: 1, textTracks: [], error: null, plays: 0,
    buffered: { length: 0, start: () => 0, end: () => 0 },
  });
  video.play = function play() {
    if (state.blockAutoplay && !this.muted) return Promise.reject(new DOMException("Playback interrupted",
      state.blockAutoplay === true ? "NotAllowedError" : state.blockAutoplay));
    this.paused = false;
    this.plays += 1;
    this.dispatchEvent(new FakeEvent("play"));
    return Promise.resolve();
  };
  video.pause = function pause() { if (this.paused) return; this.paused = true; this.dispatchEvent(new FakeEvent("pause")); };
  video.load = () => {};
  video.canPlayType = () => "";
  return video;
}

const host = dom.document.createElement("div");
host.id = "player";
host.className = "hidden";
dom.document.body.appendChild(host);
state.host = host;

const player = await import("./player.ts");
const still = await import("./stillWatching.ts");
const { editingKey } = await import("./playerSeek.ts");
const { updateSettings } = await import("./settings.ts");

// The app's own exits, wired as main.ts wires them at start up (so before any controls mount): the Back button
// in the player (data-action="close-player") and Escape both close the player.
dom.document.body.addEventListener("click", (e) => {
  if (e.target instanceof HTMLElement && e.target.closest('[data-action="close-player"]')) player.close();
});
dom.document.addEventListener("keydown", (e) => {
  if (e.key === "Escape" && !e.defaultPrevented && !editingKey(e) && player.isPlayerOpen()) player.close();
});

const $ = (id) => host.querySelector(`#${id}`);
const video = () => host.querySelector("video");
const dialog = () => $("pl-still");
/** A key press where focus is, or on the page when the focused control has gone with a closed player. */
const press = (key) => {
  const focused = dom.document.activeElement;
  (focused?.isConnected ? focused : dom.document.body).dispatchEvent(keydown(key));
};

/** One episode, started the way Detail starts it. `next` stands in for Detail's playEpisodeById. */
async function playEpisode(name, { next, segments, skipTimingPending, fallbacks, continuity, sourceFacts, seriesId = "tt0000001" } = {}) {
  await player.play(`https://media.test/${name}.mp4`, `Show · ${name}`, {
    item: { id: seriesId, type: "series", name: "Show", resumeId: name },
    onNextEpisode: next,
    skipSegments: segments, skipTimingPending,
    fallbacks, continuity, sourceFacts,
  });
  const v = video();
  v.currentTime = 600;
  return v;
}

/** The episode plays to the end. */
function end(v = video()) {
  v.currentTime = v.duration;
  v.ended = true;
  v.dispatchEvent(new FakeEvent("ended"));
}

/** `count` episodes in a row, each one started by the one before it ending. Returns how often Detail was asked to
 *  roll on, and leaves the last episode playing. */
async function bingeRun(count, first = "E1") {
  const asked = { count: 0 };
  const next = () => { asked.count += 1; };
  await playEpisode(first, { next });
  for (let i = 1; i < count; i++) {
    end();
    await playEpisode(`${first}+${i}`, { next });
  }
  return asked;
}

beforeEach(() => {
  if (player.isPlayerOpen()) player.close();
  timers = new Map();
  state.viewer = "A";
  state.blockAutoplay = false;
  state.progress = [];
  still.resetBingeStreak();
  updateSettings({ stillWatchingPrompt: true, stillWatchingAfterEpisodes: 4, autoSkipDelaySeconds: 5 });
});

test("ordinary early EOF and an unsettled seek cannot finish the episode", async () => {
  let advances = 0;
  const v = await playEpisode("Clock", { next: () => advances++ });
  v.ended = true;
  v.dispatchEvent(new FakeEvent("ended"));
  assert.deepEqual({ advances, progress: state.progress }, { advances: 0, progress: [] });
  v.ended = false;
  v.seeking = true;
  atCredits(v, 1440);
  end(v);
  assert.deepEqual({ advances, progress: state.progress }, { advances: 0, progress: [] });
  v.seeking = false;
  v.error = { code: 3 };
  end(v);
  assert.deepEqual({ advances, progress: state.progress }, { advances: 0, progress: [] });
  v.error = null;
  end(v);
  assert.deepEqual({ advances, progress: state.progress }, { advances: 1, progress: [["Clock", 1500]] });
});

test("the last timeupdate and duplicate EOF finish once, then a replay can save a new point", async () => {
  let advances = 0;
  const v = await playEpisode("Replay", { next: () => advances++ });
  atCredits(v, 1440);
  assert.deepEqual(state.progress, [], "a sample near the end is not proof it ended");
  end(v);
  end(v);
  assert.deepEqual(state.progress, [["Replay", 1500]]);
  v.ended = false;
  v.currentTime = 100;
  v.dispatchEvent(new FakeEvent("playing"));
  atCredits(v, 600);
  assert.deepEqual(state.progress, [["Replay", 1500], ["Replay", 600]]);
  end(v);
  assert.deepEqual(state.progress.at(-1), ["Replay", 1500]);
  assert.equal(advances, 1, "replaying the same video cannot queue a second Next");
});

test("Back keeps a settled credits finish, never an early EOF or unpresented seek", async () => {
  for (const mode of ["seen", "buffering", "seeking", "truncated", "error"]) {
    state.progress = [];
    const v = await playEpisode(mode);
    v.readyState = mode === "buffering" ? 1 : 4;
    atCredits(v, 1440);
    if (mode === "seeking") v.seeking = true;
    if (mode === "truncated") { v.ended = true; v.dispatchEvent(new FakeEvent("ended")); }
    if (mode === "error") v.error = { code: 2 };
    player.close();
    assert.deepEqual(state.progress, mode === "seen" ? [["seen", 1440]] : []);
  }
});

test("an ended event alone cannot prove an invalid or unfinished clock", async () => {
  let advances = 0;
  const v = await playEpisode("Rejected", { next: () => advances++ });
  for (const [time, duration, ended] of [[NaN, 1500, true], [0, 0, true], [1500, Infinity, true],
    [1500, 1500, false], [1510, 1500, true], [1498, 1500, true]]) {
    Object.assign(v, { currentTime: time, duration, ended });
    v.dispatchEvent(new FakeEvent("ended"));
  }
  assert.deepEqual({ advances, progress: state.progress }, { advances: 0, progress: [] });
});

// ---- Stay here ----

function atCredits(v = video(), seconds = 1499.8) {
  v.currentTime = seconds;
  v.dispatchEvent(new FakeEvent("timeupdate"));
}

for (const action of ["Stay here", "Escape", "TV Back", "Back", "pointer before release"]) {
  test(action + " in the final second keeps playing, records completion and leaves manual Next available", async () => {
    let advances = 0;
    const v = await playEpisode("E1", { next: () => advances++ });
    v.paused = false;
    assert.equal($("pl-stay").hidden, true);
    atCredits(v);
    const stay = $("pl-stay");
    assert.equal(stay.hidden, false);
    assert.equal(stay.textContent, "Stay here");
    assert.equal(stay.getAttribute("aria-keyshortcuts"), "Escape");
    assert.equal(host.querySelector(".pl-corner").classList.contains("up-next"), true);
    const saved = [...store];
    if (action === "Stay here") {
      stay.focus();
      stay.click();
      assert.equal(document.activeElement, $("pl-stage"));
    } else if (action === "Escape") {
      press("Escape");
      document.body.dispatchEvent(keydown("Escape", { repeat: true }));
    } else if (action === "TV Back") assert.equal(player.dismissPlayerSurface(), true);
    else if (action === "Back") host.querySelector(".pl-back").click();
    else {
      stay.dispatchEvent(new FakeEvent("pointerdown", { bubbles: true, isPrimary: true, button: 0 }));
      $("pl-stage").click(); // a release retargeted when the button disappeared must not pause the picture
    }
    assert.equal(player.isPlayerOpen(), true);
    assert.equal(stay.hidden, true);
    assert.equal(host.querySelector(".pl-corner").classList.contains("up-next"), false);
    assert.equal(v.paused, false);
    assert.equal(v.currentTime, 1499.8);
    end(v);
    if (action === "pointer before release") stay.click();
    end(v);
    assert.equal(advances, 0);
    assert.equal(still.bingeStreak(), 0);
    assert.deepEqual(state.progress.at(-1), ["E1", 1500]);
    assert.deepEqual([...store], saved);
    assert.equal($("pl-next").hidden, false);
    $("pl-next").click();
    end(v);
    assert.equal(advances, 1);
  });
}

test("a Back press that straddles the end dismisses once, then a separate Back still exits", async () => {
  let advances = 0;
  await playEpisode("E1", { next: () => advances++ });
  atCredits();
  const back = host.querySelector(".pl-back");
  back.dispatchEvent(new FakeEvent("pointerdown", { bubbles: true, isPrimary: true, button: 0 }));
  end();
  back.dispatchEvent(new FakeEvent("click", { bubbles: true, detail: 1 }));
  assert.equal(advances, 0);
  assert.equal(player.isPlayerOpen(), true);
  back.click();
  assert.equal(player.isPlayerOpen(), false);
});

test("a focused Space press cancels before its release, and credits arriving later play to the end", async () => {
  let advances = 0;
  const v = await playEpisode("E1", { next: () => advances++ });
  v.paused = false;
  atCredits(v, 1410);
  $("pl-stay").focus();
  press(" ");
  assert.equal($("pl-stay").hidden, true);
  player.setSkipSegments(player.currentPlayToken(), [{ kind: "credits", start: 1400, end: 1500 }]);
  playFor(8);
  assert.equal(v.currentTime, 1418);
  assert.equal(v.paused, false);
  end();
  assert.equal(advances, 0);
});

test("menus dismiss first and cancelling just the credits skip leaves automatic Next intact", async () => {
  let advances = 0;
  const v = await playEpisode("E1", { next: () => advances++, segments: [{ kind: "credits", start: 1400, end: 1500 }] });
  v.paused = false;
  atCredits(v, 1450);
  $("pl-settings-btn").click();
  press("Escape");
  assert.equal($("pl-stay").hidden, false);
  $("pl-skipseg-cancel").click();
  assert.equal($("pl-stay").hidden, false);
  end();
  assert.equal(advances, 1);
});

test("Stay here survives a pause, seek and source rebuild, and also stops the automatic credits seek", async () => {
  const credits = { kind: "credits", start: 1300, end: 1480 };
  let advances = 0;
  const next = () => advances++;
  const fallbacks = ["https://media.test/E1.mp4", "https://media.test/alt.mp4"];
  const v = await playEpisode("E1", { next, segments: [credits], fallbacks,
    sourceFacts: new Map(fallbacks.map(url => [url, { resolution: 1080, p2p: false }])),
    continuity: { current: () => true, automatic: () => true, measured() {}, choose: () => assert.fail("unexpected chooser") },
  });
  const picture = { videoWidth: 1920, videoHeight: 1080, paused: false };
  Object.assign(v, picture);
  v.dispatchEvent(new FakeEvent("playing"));
  atCredits(v, 1302);
  assert.equal($("pl-stay").hidden, false, "known credits before the ordinary window");
  assert.equal($("pl-skipseg-cancel").hidden, false);
  v.pause();
  press("Escape");
  assert.equal(v.paused, true);
  assert.equal($("pl-skipseg-cancel").hidden, true);
  await v.play();
  playFor(8);
  assert.equal(v.currentTime, 1310);
  v.dispatchEvent(new FakeEvent("seeking"));
  atCredits(v, 600);
  v.dispatchEvent(new FakeEvent("seeked"));
  atCredits(v, 1340);
  assert.equal($("pl-stay").hidden, true);
  v.dispatchEvent(new FakeEvent("error"));
  assert.notEqual(v, video());
  Object.assign(video(), picture);
  video().dispatchEvent(new FakeEvent("loadedmetadata"));
  video().dispatchEvent(new FakeEvent("playing"));
  assert.equal(video().currentTime, 1340);
  atCredits(video(), 1401);
  playFor(8);
  assert.equal(video().currentTime, 1409);
  assert.equal($("pl-stay").hidden, true);
  end(v);
  end();
  assert.equal(advances, 0);
  press("n");
  assert.equal(advances, 1);
  await playEpisode("E2", { next });
  atCredits();
  assert.equal($("pl-stay").hidden, false);
  end();
  end();
  assert.equal(advances, 2, "the next episode has one normal automatic advance");
});

test("stale controls and end events cannot cancel or launch a fresh play, even the same episode", async () => {
  let advances = 0;
  const next = () => advances++;
  const old = await playEpisode("E1", { next });
  atCredits();
  const oldStay = $("pl-stay"), oldNext = $("pl-next");
  state.viewer = "B";
  const current = await playEpisode("E1", { next });
  atCredits();
  oldStay.click();
  oldNext.click();
  end(old);
  assert.equal(advances, 0);
  assert.equal($("pl-stay").hidden, false);
  end(current);
  assert.equal(advances, 1);
});

test("episode or viewer changes withdraw Stay and Next authority from a mounted player", async () => {
  let advances = 0;
  for (const change of ["episode", "viewer"]) {
    let selected = true;
    const v = await playEpisode("E1", {
      next: () => advances++, continuity: { current: () => selected, automatic: () => true, measured() {} },
    });
    atCredits(v);
    assert.equal($("pl-stay").hidden, false);
    if (change === "viewer") state.viewer = "B";
    else selected = false;
    $("pl-stay").click();
    $("pl-next").click();
    atCredits(v);
    assert.equal($("pl-stay").hidden, true);
    end(v);
    assert.equal(advances, 0);
  }
});

test("a delayed Still watching answer cannot advance a retired viewer", async () => {
  updateSettings({ stillWatchingAfterEpisodes: 2 });
  const asked = await bingeRun(2);
  end();
  assert.equal(dialog().hidden, false);
  state.viewer = "B";
  $("pl-still-go").click();
  assert.equal(asked.count, 1);
});

test("retired Still watching buttons cannot act on a new episode", async () => {
  updateSettings({ stillWatchingAfterEpisodes: 2 });
  for (const id of ["pl-still-go", "pl-still-stop"]) {
    const asked = await bingeRun(2);
    end();
    const button = $(id);
    assert.equal(dialog().hidden, false);
    await playEpisode("Chosen", { next: () => asked.count++ });
    atCredits();
    button.click();
    assert.equal(asked.count, 1);
    assert.equal(player.isPlayerOpen(), true);
    assert.equal($("pl-stay").hidden, false);
  }
});

test("manual Next in the final second and a late end cannot both advance", async () => {
  let advances = 0;
  await playEpisode("E1", { next: () => advances++ });
  atCredits();
  $("pl-next").click();
  end();
  assert.equal(advances, 1);
  await playEpisode("Last");
  atCredits();
  assert.equal($("pl-stay"), null);
  assert.equal(player.dismissPlayerSurface(), false);
});

// ---- Still watching? ----

test("the fourth episode in a row pauses and asks first; Continue rolls on to the episode that was waiting", async () => {
  const asked = await bingeRun(4);
  assert.equal(asked.count, 3, "three episodes rolled straight on");
  assert.equal(dialog().hidden, true);
  end();
  assert.equal(asked.count, 3, "the next episode waits for an answer");
  assert.equal(dialog().hidden, false);
  assert.equal($("pl-still-text").textContent, still.STILL_WATCHING_COPY.binge);
  assert.equal(dom.document.activeElement, $("pl-still-go"), "the dialog takes focus on Continue");
  $("pl-still-go").click();
  assert.equal(asked.count, 4, "Continue starts it");
  assert.equal(dialog().hidden, true);
  assert.equal(still.bingeStreak(), 0, "and the count starts again");
});

test("Stop leaves the player through its Back button and never starts the waiting episode", async () => {
  updateSettings({ stillWatchingAfterEpisodes: 2 });
  const asked = await bingeRun(2);
  end();
  assert.equal(dialog().hidden, false);
  $("pl-still-stop").click();
  assert.equal(player.isPlayerOpen(), false);
  assert.equal(asked.count, 1);
});

test("a click or press in the player, or a key anywhere, starts the count again", async () => {
  let asked = await bingeRun(3);
  host.dispatchEvent(new FakeEvent("pointerdown", { bubbles: true }));
  end();
  assert.equal(asked.count, 3, "the episode after the press rolled straight on");
  assert.equal(dialog().hidden, true);
  assert.equal(still.bingeStreak(), 1);

  player.close();
  asked = await bingeRun(3, "K1");
  dom.document.body.dispatchEvent(keydown("x"));
  end();
  assert.equal(asked.count, 3);
  assert.equal(dialog().hidden, true);
  assert.equal(still.bingeStreak(), 1);
});

test("leaving with Escape ends the run: a title chosen next rolls on after its first episode with no prompt", async () => {
  await bingeRun(4);
  assert.equal(still.bingeStreak(), 3);
  press("Escape");
  assert.equal(player.isPlayerOpen(), false, "Escape closed the player");
  assert.equal(still.bingeStreak(), 0, "leaving the player starts a new run");

  const asked = { count: 0 };
  await playEpisode("B1", { next: () => { asked.count += 1; } });
  end();
  assert.equal(asked.count, 1, "the first episode of the new title rolls straight on");
  assert.equal(dialog().hidden, true);
});

test("closing the player any other way (TV Back, a route or account change) ends the run too", async () => {
  await bingeRun(3);
  end();
  assert.equal(still.bingeStreak(), 3);
  player.close();
  assert.equal(still.bingeStreak(), 0);
});

test("a title started by hand while the count runs starts a new run; only the binge advance carries it on", async () => {
  await bingeRun(4);
  assert.equal(still.bingeStreak(), 3, "the fourth episode in a row is playing");
  await playEpisode("chosen", { next: () => {} }); // a play that no episode end asked for
  assert.equal(still.bingeStreak(), 0);
});

test("an unanswered next episode request cannot pass the count to another series", async () => {
  await bingeRun(3);
  end();
  assert.equal(still.bingeStreak(), 3);
  let advances = 0;
  await playEpisode("Other1", { seriesId: "tt0000002", next: () => { advances += 1; } });
  end();
  assert.equal(advances, 1, "the first episode of a different series rolls straight on");
  assert.equal(dialog().hidden, true);
});

test("a late end from a replaced source cannot advance the new player or count its episode", async () => {
  let advances = 0;
  const old = await playEpisode("E1", { next: () => { advances += 1; },
    fallbacks: ["https://media.test/E1.mp4", "https://media.test/E1-alt.mp4"] });
  old.dispatchEvent(new FakeEvent("error"));
  assert.notEqual(video(), old);
  end(old);
  assert.equal(advances, 0);
  assert.equal(still.bingeStreak(), 0);
  end();
  assert.equal(advances, 1);
  assert.equal(still.bingeStreak(), 1);
});

for (const menu of [false, true]) {
  test("controller Back stays on Still watching over " + (menu ? "a subtitle menu" : "the visible bar"), async () => {
    const { controllerNavigate } = await import("./tvnav.ts");
    const v = await playEpisode("Idle");
    v.paused = false;
    if (menu) assert.equal(player.handlePlayerGamepad({ action: "tracks" }), true);
    now += 4 * HOUR;
    fire(still.STILL_WATCHING_POLL_MS);
    assert.equal(player.playerGamepadTarget(), dialog());
    assert.equal(dom.document.activeElement, $("pl-still-go"));
    for (let i = 0; i < 3; i++) {
      assert.equal(controllerNavigate("back"), true);
      assert.equal(player.isPlayerOpen(), true);
      assert.equal(dialog().hidden, false);
      assert.equal(dom.document.activeElement, $("pl-still-stop"));
      assert.equal($("pl-menu-subs").hidden, !menu);
      assert.equal($("pl-stage").classList.contains("pl-hidden"), false);
      assert.equal(v.paused, true);
    }
    assert.equal(player.handlePlayerGamepad({ action: "select" }), true);
    assert.equal(player.isPlayerOpen(), false, "only an explicit confirmation leaves playback");
  });
}

test("four hours of playing with no activity pauses and asks; Continue resumes; closing stops the poll", async () => {
  const v = await playEpisode("Idle");
  v.paused = false;
  now += 4 * HOUR - 1000;
  fire(still.STILL_WATCHING_POLL_MS);
  assert.equal(dialog().hidden, true, "not yet");
  now += 1000;
  fire(still.STILL_WATCHING_POLL_MS);
  assert.equal(dialog().hidden, false);
  assert.equal($("pl-still-text").textContent, still.STILL_WATCHING_COPY.idle);
  assert.equal(v.paused, true, "playback paused while it asks");
  const plays = v.plays;
  $("pl-still-go").click();
  assert.equal(v.plays, plays + 1, "Continue resumes the same title");
  assert.equal(dialog().hidden, true);
  assert.equal(waiting(still.STILL_WATCHING_POLL_MS), 1);
  player.close();
  assert.equal(waiting(still.STILL_WATCHING_POLL_MS), 0, "the poll stops with the player");
});

// ---- automatic skip ----

const INTRO = { kind: "intro", start: 30, end: 90 };

/** Real playback: `seconds` one-second samples from where the video is. */
function playFor(seconds, v = video()) {
  for (let i = 0; i < seconds; i++) {
    v.currentTime += 1;
    v.dispatchEvent(new FakeEvent("timeupdate"));
  }
}

/** Start an episode inside the intro with playback running. */
async function intoIntro(options = {}) {
  const v = await playEpisode("Skip", { segments: [INTRO], ...options });
  v.paused = false;
  v.currentTime = 40;
  v.dispatchEvent(new FakeEvent("timeupdate"));
  return v;
}

function storageChange(key) {
  window.dispatchEvent(Object.assign(new Event("storage"), { key }));
}

async function skipViewerFixture(t) {
  const profiles = await import("./profiles.ts");
  const { viewerLocal } = await import("./viewerLocal.ts");
  const id = profiles.activeProfileId();
  const slot = viewerLocal("auto-skip-kinds");
  assert.equal(slot?.id, id);
  t.after(() => {
    player.close();
    store.delete(slot.key);
  });
  return { id, profiles, slot, viewerLocal };
}

async function introPrompt(t, seconds, options = {}) {
  const { slot } = await skipViewerFixture(t);
  store.set(slot.key, JSON.stringify({ introPromptSeconds: seconds }));
  const v = await playEpisode("Opening", { segments: [INTRO], ...options });
  v.paused = false;
  return { v, slot };
}

test("a lead offers only a manual action, then S seeks to the admitted end and the same cue stays done", async t => {
  const { v } = await introPrompt(t, -7);
  atCredits(v, 22.99);
  assert.equal($("pl-skipseg").hidden, true);
  atCredits(v, 23);
  assert.equal($("pl-skipseg").hidden, false);
  assert.equal($("pl-skipseg").textContent, "Skip Intro");
  assert.equal($("pl-skipseg-cancel").hidden, true);
  assert.equal(host.querySelector(".pl-corner").classList.contains("intro-prompt"), true);
  playFor(6);
  assert.equal(v.currentTime, 29);
  press("s");
  assert.equal(v.currentTime, INTRO.end);
  atCredits(v, 24);
  assert.equal($("pl-skipseg").hidden, true);
  atCredits(v, 30);
  playFor(6);
  assert.equal(v.currentTime, 36);
});

test("delaying the action preserves the countdown, including its final second and TV Back", async t => {
  const { v, slot } = await introPrompt(t, 10);
  atCredits(v, 30);
  assert.equal($("pl-skipseg").hidden, true);
  assert.equal($("pl-skipseg-cancel").hidden, false);
  assert.match($("pl-skipseg-cancel").textContent, /5s/);
  press("s");
  assert.equal(v.currentTime, 30);
  playFor(4);
  store.set(slot.key, JSON.stringify({ introPromptSeconds: 8 }));
  storageChange(slot.key);
  assert.match($("pl-skipseg-cancel").textContent, /1s/);
  playFor(1);
  assert.equal(v.currentTime, 90);
  const next = await playEpisode("Cancel", { segments: [INTRO] });
  atCredits(next, 30);
  assert.equal(player.dismissPlayerSurface(), true);
  playFor(12);
  assert.equal(next.currentTime, 42);
  assert.equal($("pl-skipseg").hidden, true);
});

test("an early action never starts the automatic clock early", async t => {
  const { v } = await introPrompt(t, -10);
  atCredits(v, 20);
  assert.equal($("pl-skipseg").hidden, false);
  playFor(9);
  assert.equal(v.currentTime, 29);
  playFor(1);
  assert.equal($("pl-skipseg").textContent, "Skip Intro in 4s");
  playFor(4);
  assert.equal(v.currentTime, 90);
});

test("a positive delay leaves one visible second even on a short manual-only opening", async t => {
  const { v } = await introPrompt(t, 10, { segments: [{ ...INTRO, end: 35, manualOnly: true }] });
  atCredits(v, 33.49);
  assert.equal($("pl-skipseg").hidden, true);
  atCredits(v, 33.5);
  assert.equal($("pl-skipseg").hidden, false);
  assert.equal($("pl-skipseg-cancel").hidden, true);
  $("pl-skipseg").click();
  assert.equal(v.currentTime, 35);
});

test("a lead respects zero, an adjacent recap, a preceding protected scene and a clipped end", async t => {
  updateSettings({ autoSkipDelaySeconds: 0 });
  const { v } = await introPrompt(t, -10, { segments: [{ ...INTRO, start: 3 }] });
  atCredits(v, -1);
  assert.equal($("pl-skipseg").hidden, true);
  atCredits(v, 0);
  assert.equal($("pl-skipseg").hidden, false);
  const { normaliseSkipTimeline } = await import("./skip.ts");
  player.setSkipSegments(player.currentPlayToken(), normaliseSkipTimeline([
    { type: "recap", start: 1, end: 25 }, { type: "intro", start: 30, end: 90 },
    { type: "post_credit", start: 26, end: 28.25 }, { type: "post_credit", start: 65.5, end: 80 },
  ]));
  atCredits(v, 23);
  assert.equal($("pl-skipseg").textContent, "Skip Recap");
  for (const position of [24.75, 25, 26, 28.24]) {
    atCredits(v, position);
    assert.equal($("pl-skipseg").hidden, true);
  }
  atCredits(v, 28.25);
  assert.equal($("pl-skipseg").hidden, false);
  $("pl-skipseg").click();
  assert.equal(v.currentTime, 65.5);
});

test("a lead cannot bypass the end guard on the previous segment or an ineligible opening", async t => {
  const { v } = await introPrompt(t, -10, { segments: [{ kind: "recap", start: 2, end: 27 }, INTRO] });
  v.dispatchEvent(new FakeEvent("loadedmetadata"));
  atCredits(v, 26.75);
  assert.equal($("pl-skipseg").hidden, true);
  atCredits(v, 27);
  assert.equal($("pl-skipseg").hidden, false);
  player.setSkipSegments(player.currentPlayToken(), [{ ...INTRO, end: 31 }]);
  atCredits(v, 28);
  assert.equal($("pl-skipseg").hidden, true);
});

test("an early action rechecks chapter edits, seeking, stale viewers and removed sources", async t => {
  const { v } = await introPrompt(t, -5, { segments: [] });
  const cue = { text: "Opening", startTime: 30, endTime: 90 };
  v.textTracks = [{ kind: "chapters", mode: "hidden", cues: [cue] }];
  atCredits(v, 26);
  const button = $("pl-skipseg");
  assert.equal(button.hidden, false);
  cue.endTime = 100;
  button.click();
  assert.equal(v.currentTime, 26);
  atCredits(v, 27);
  v.seeking = true;
  button.click();
  assert.equal(v.currentTime, 27);
  v.seeking = false;
  atCredits(v, 28);
  state.viewer = "B";
  button.click();
  assert.equal(v.currentTime, 28);
  state.viewer = "A";
  const replacement = await playEpisode("Replacement");
  button.click();
  assert.deepEqual([v.currentTime, replacement.currentTime], [28, 600]);
});

test("the adjusted action waits through a paused seek and returns on settle or preview cancellation", async t => {
  const { v } = await introPrompt(t, -5);
  v.paused = true;
  atCredits(v, 26);
  const button = $("pl-skipseg");
  assert.equal(button.hidden, false);
  v.seeking = true;
  v.dispatchEvent(new FakeEvent("seeking"));
  assert.equal(button.hidden, true);
  atCredits(v, 27);
  v.seeking = false;
  v.dispatchEvent(new FakeEvent("seeked"));
  assert.equal(button.hidden, false);
  movePointer("pointerdown", 45);
  assert.equal(button.hidden, true);
  press("s");
  press("Escape");
  assert.equal(button.hidden, false);
  assert.equal(v.currentTime, 27);
});

test("the lead waits for pending story data and stays inside the final safe window", async t => {
  const { v } = await introPrompt(t, -10, { skipTimingPending: true, segments: [] });
  v.textTracks = [{ kind: "chapters", mode: "hidden", cues: [{ text: "Opening", startTime: 30, endTime: 90 }] }];
  atCredits(v, 23);
  assert.equal($("pl-skipseg").hidden, true);
  const { normaliseSkipTimeline } = await import("./skip.ts");
  player.setSkipSegments(player.currentPlayToken(), normaliseSkipTimeline({
    post_credit: { start_ms: 25000, end_ms: 28000 },
  }));
  assert.equal($("pl-skipseg").hidden, true);
  atCredits(v, 28);
  assert.equal($("pl-skipseg").hidden, false);
  $("pl-skipseg").click();
  assert.equal(v.currentTime, 90);
});

test("TV Up does not change the original volume shortcut after resetting the offset", async t => {
  document.documentElement.classList.add("tv");
  t.after(() => document.documentElement.classList.remove("tv"));
  const { v, slot } = await introPrompt(t, 3);
  atCredits(v, 33);
  store.delete(slot.key);
  storageChange(slot.key);
  $("pl-stage").focus();
  v.volume = 0.5;
  press("ArrowUp");
  assert.equal(v.volume, 0.6);
  assert.equal(document.activeElement?.id, "pl-stage");
});

test("TV Up reaches the adjusted action, held OK cannot skip and Select returns focus", async t => {
  document.documentElement.classList.add("tv");
  t.after(() => document.documentElement.classList.remove("tv"));
  const { v } = await introPrompt(t, -5);
  atCredits(v, 26);
  $("pl-stage").focus();
  press("ArrowUp");
  assert.equal(document.activeElement?.id, "pl-skipseg");
  document.activeElement.dispatchEvent(keydown("Enter", { repeat: true }));
  assert.equal(v.currentTime, 26);
  press("Select");
  assert.equal(v.currentTime, 90);
  assert.equal(document.activeElement?.id, "pl-stage");
});

for (const seconds of [-10, 10]) for (const automatic of [false, true]) {
  test(`TV focus returns when a ${automatic ? "countdown" : "button"} starts seeking immediately at offset ${seconds}`, async t => {
    document.documentElement.classList.add("tv");
    t.after(() => document.documentElement.classList.remove("tv"));
    if (!automatic) updateSettings({ autoSkipDelaySeconds: 0 });
    const { v } = await introPrompt(t, seconds);
    atCredits(v, automatic ? INTRO.start : INTRO.start + seconds);
    $("pl-stage").focus();
    press("ArrowUp");
    if (automatic && seconds < 0) press("ArrowRight");
    const focused = automatic ? $("pl-skipseg-cancel") : $("pl-skipseg");
    assert.equal(document.activeElement?.id, focused.id);
    // Browser playhead assignments can mark the element seeking before the seeking event is queued.
    let position = v.currentTime;
    Object.defineProperty(v, "currentTime", {
      get: () => position,
      set(value) { position = value; v.seeking = true; },
    });
    if (automatic) {
      for (let i = 0; i < 5; i++) {
        position++;
        v.dispatchEvent(new FakeEvent("timeupdate"));
      }
    } else press("Enter");
    assert.equal(position, INTRO.end);
    assert.equal(v.seeking, true);
    assert.equal(focused.hidden, true);
    assert.equal(document.activeElement?.id, "pl-stage");
    v.dispatchEvent(new FakeEvent("seeking"));
    v.seeking = false;
    v.dispatchEvent(new FakeEvent("seeked"));
    v.dispatchEvent(new FakeEvent("timeupdate"));
    assert.equal(document.activeElement?.id, "pl-stage");
  });
}

test("reset during playback restores the original manual prompt without changing auto-skip switches", async t => {
  const { v, slot } = await introPrompt(t, -5);
  atCredits(v, 26);
  assert.equal($("pl-skipseg").hidden, false);
  $("pl-skipseg").focus();
  store.set(slot.key, JSON.stringify({ intro: false }));
  storageChange(slot.key);
  assert.equal($("pl-skipseg").hidden, true);
  assert.equal(document.activeElement?.id, "pl-stage");
  atCredits(v, 30);
  assert.equal($("pl-skipseg").textContent, "Skip Intro");
  assert.equal($("pl-skipseg-cancel").hidden, true);
  assert.equal(host.querySelector(".pl-corner").classList.contains("intro-prompt"), false);
});

for (const kind of ["intro", "recap", "credits", "preview"]) {
  test("unrelated skip switches preserve four seconds of " + kind + " countdown", async t => {
    const { slot } = await skipViewerFixture(t);
    const late = kind === "credits" || kind === "preview";
    const segment = { kind, start: late ? 1300 : 30, end: late ? 1360 : 90 };
    const v = await playEpisode("Switch-" + kind, { segments: [segment] });
    v.paused = false;
    v.currentTime = segment.start + 10;
    v.dispatchEvent(new FakeEvent("timeupdate"));
    playFor(4);
    assert.match($("pl-skipseg").textContent, /in 1s$/);
    store.set(slot.key, JSON.stringify({ [kind === "recap" ? "intro" : "recap"]: false }));
    storageChange(slot.key);
    assert.match($("pl-skipseg").textContent, /in 1s$/, "the pending countdown is still visible");
    playFor(1);
    assert.equal(v.currentTime, segment.end);
  });
}

test("a renamed profile still receives skip opt-outs and restarts only the affected countdown", async t => {
  const { id, profiles, slot } = await skipViewerFixture(t);
  const v = await intoIntro();
  playFor(4);
  profiles.updateProfileMeta(id, { name: "Same viewer" });
  storageChange("vortx.web.profiles.v1");
  assert.equal(slot.current(), false, "the old control was retired");
  store.set(slot.key, JSON.stringify({ intro: false }));
  storageChange(slot.key);
  assert.equal($("pl-skipseg").textContent, "Skip Intro");
  assert.equal($("pl-skipseg-cancel").hidden, true);
  playFor(2);
  assert.equal(v.currentTime, 46);
  store.delete(slot.key);
  storageChange(slot.key);
  assert.equal($("pl-skipseg").textContent, "Skip Intro in 5s");
  playFor(4);
  assert.equal(v.currentTime, 50);
  playFor(1);
  assert.equal(v.currentTime, INTRO.end);
});

test("a mounted player never adopts another viewer's skip switches", async t => {
  const { id, profiles, slot, viewerLocal } = await skipViewerFixture(t);
  store.set(slot.key, JSON.stringify({ intro: false }));
  const v = await intoIntro();
  assert.equal($("pl-skipseg").textContent, "Skip Intro");
  const other = profiles.addProfile("Other skip viewer", "moon");
  const different = viewerLocal("auto-skip-kinds");
  assert.equal(different?.id, other.id);
  t.after(() => {
    store.delete(different.key);
    profiles.setActiveProfile(id);
    profiles.deleteProfile(other.id);
  });
  store.set(different.key, JSON.stringify({ intro: true }));
  storageChange(different.key);
  store.delete(slot.key);
  storageChange(slot.key);
  assert.equal($("pl-skipseg").textContent, "Skip Intro");
  playFor(6);
  assert.equal(v.currentTime, 46);
});

for (const kind of ["intro", "recap", "credits", "preview"]) {
  for (const delay of [0, 5]) {
    test("the same prominent Skip action works for " + kind + (delay ? " during countdown" : " manually"), async () => {
      updateSettings({ autoSkipDelaySeconds: delay });
      const late = kind === "credits" || kind === "preview";
      const segment = { kind, start: late ? 1300 : 30, end: late ? 1360 : 90 };
      const v = await playEpisode("Skip-" + kind, { segments: [segment] });
      v.paused = false;
      v.currentTime = segment.start + 10;
      v.dispatchEvent(new FakeEvent("timeupdate"));
      const skip = $("pl-skipseg");
      assert.equal(skip.hidden, false);
      assert.ok(skip.classList.contains("pl-skipseg"));
      assert.equal(skip.textContent, "Skip " + kind[0].toUpperCase() + kind.slice(1) + (delay ? " in 5s" : ""));
      assert.equal($("pl-skipseg-cancel").hidden, !delay);
      skip.click();
      assert.equal(v.currentTime, segment.end);
    });
  }
}

test("a countdown runs on real playback only, shows its cancel button, then skips to the end of the intro", async () => {
  const v = await intoIntro();
  assert.equal($("pl-skipseg").hidden, false);
  assert.equal($("pl-skipseg").textContent, "Skip Intro in 5s");
  assert.equal($("pl-skipseg-cancel").hidden, false);
  assert.equal($("pl-skipseg-cancel").getAttribute("aria-label"), "Cancel automatic skip for intro");
  v.paused = true;
  playFor(3);
  assert.equal($("pl-skipseg").textContent, "Skip Intro in 5s", "paused time does not count down");
  v.paused = false;
  playFor(4);
  assert.equal($("pl-skipseg").textContent, "Skip Intro in 1s");
  playFor(1);
  assert.equal(v.currentTime, INTRO.end, "skipped to the end of the intro");
  assert.equal($("pl-skipseg").hidden, true);
  assert.equal($("pl-skipseg-cancel").hidden, true);
});

test("the cancel button stops the countdown for that intro", async () => {
  const v = await intoIntro();
  playFor(2);
  $("pl-skipseg-cancel").click();
  assert.equal($("pl-skipseg-cancel").hidden, true);
  assert.equal($("pl-skipseg").hidden, true, "the viewer chose to watch it, so no Skip button nags");
  playFor(10);
  assert.equal(v.currentTime, 52, "never skipped by itself");
});

test("after the Skip button, seeking back into the intro never skips it by itself again", async () => {
  const v = await intoIntro();
  $("pl-skipseg").click();
  assert.equal(v.currentTime, INTRO.end, "Skip jumps to the end of the intro");
  v.currentTime = 35;
  v.seeking = true;
  v.dispatchEvent(new FakeEvent("seeking"));
  v.seeking = false;
  v.dispatchEvent(new FakeEvent("timeupdate"));
  playFor(10, v);
  assert.equal(v.currentTime, 45, "the viewer went back to watch it");
  assert.equal($("pl-skipseg").hidden, true);
});

test("a seek starts the countdown again from where playback lands", async () => {
  const v = await intoIntro();
  playFor(4);
  v.currentTime += 1.5; // a short jump forward, inside the intro
  v.seeking = true;
  v.dispatchEvent(new FakeEvent("seeking"));
  v.seeking = false;
  v.dispatchEvent(new FakeEvent("timeupdate"));
  assert.equal($("pl-skipseg").textContent, "Skip Intro in 5s", "the jump is not viewing time");
  playFor(4);
  assert.notEqual(v.currentTime, INTRO.end);
  playFor(1);
  assert.equal(v.currentTime, INTRO.end);
});

test("a cancelled intro stays cancelled after a source fallback in the same episode", async () => {
  const first = await intoIntro({ fallbacks: ["https://media.test/Skip.mp4", "https://media.test/Skip-2.mp4"] });
  $("pl-skipseg-cancel").click();
  first.dispatchEvent(new FakeEvent("error")); // the source fails: the player moves to the next one in place
  const replacement = video();
  assert.notEqual(replacement, first, "a new source took over");
  replacement.paused = false;
  replacement.currentTime = 41;
  replacement.dispatchEvent(new FakeEvent("timeupdate"));
  playFor(10, replacement);
  assert.equal(replacement.currentTime, 51, "the intro the viewer chose to watch is not skipped");
  assert.equal($("pl-skipseg-cancel").hidden, true);
  assert.equal($("pl-skipseg").hidden, true);
});

test("a countdown keeps its corner on screen with the controls hidden, by a class rather than :has()", async () => {
  const v = await intoIntro();
  const corner = host.querySelector(".pl-corner");
  assert.equal(corner.classList.contains("counting"), true);
  playFor(5, v);
  assert.equal(corner.classList.contains("counting"), false, "the class goes when the countdown ends");
  const css = readFileSync(new URL("../styles/app.css", import.meta.url), "utf8").replace(/\/\*[\s\S]*?\*\//g, "");
  assert.match(css, /\.pl-stage\.pl-hidden \.pl-corner\.up-next[^{]*\{[^}]*opacity:\s*1/);
  assert.match(css, /\.pl-stage\.pl-hidden \.pl-corner\.counting\s*\{[^}]*opacity:\s*1/);
  assert.doesNotMatch(css, /:has\(/, "older TV browsers drop a whole rule that uses :has()");
});

test("Escape or the TV remote's Back cancels a running countdown before it closes anything", async () => {
  const v = await intoIntro();
  assert.equal($("pl-skipseg-cancel").getAttribute("aria-keyshortcuts"), "Escape");
  press("Escape");
  assert.equal(player.isPlayerOpen(), true, "the first Escape only cancels the countdown");
  assert.equal($("pl-skipseg-cancel").hidden, true);
  playFor(10, v);
  assert.equal(v.currentTime, 50, "and the intro plays on");
  press("Escape");
  assert.equal(player.isPlayerOpen(), false, "with nothing left to cancel, Escape leaves");

  const again = await intoIntro();
  assert.equal(player.dismissPlayerSurface(), true, "Back cancels the countdown");
  assert.equal($("pl-skipseg-cancel").hidden, true);
  assert.equal(player.dismissPlayerSurface(), false, "and then has nothing left to close here");
  playFor(10, again);
  assert.equal(again.currentTime, 50);
});

// Scrubbing through the real player, including key routing, focus, callbacks and source replacement.
const release = key => dom.document.body.dispatchEvent(new FakeEvent("keyup", { key, code: key, bubbles: true }));
const tap = key => { press(key); release(key); };
function movePointer(type, x, opts) {
  $("pl-seek").dispatchEvent(new FakeEvent(type, {
    bubbles: true, pointerId: 2, button: 0, isPrimary: true, clientX: x, ...opts,
  }));
}
function watchSeeks(media) {
  let position = media.currentTime;
  const writes = [];
  Object.defineProperty(media, "currentTime", {
    get: () => position,
    set: t => { writes.push(t); position = t; },
  });
  return writes;
}

test("scrub reversal uses local chapter cues, then the known segment, and commits once at pointer up", async () => {
  const v = await playEpisode("scrub", { segments: [INTRO] });
  const writes = watchSeeks(v);
  const chapters = [{ startTime: 1190, endTime: 1210, text: "<img src=untrusted> Finale" }];
  v.textTracks = [{ kind: "chapters", mode: "hidden", cues: chapters }];
  movePointer("pointerdown", 15);
  movePointer("pointermove", 80);
  assert.deepEqual(writes, []);
  assert.match($("pl-tip").textContent, /20:00.*Finale/);
  assert.equal($("pl-tip").querySelector("img"), null);
  assert.equal($("pl-seek").getAttribute("aria-valuenow"), "1200");
  assert.match($("pl-seek").getAttribute("aria-valuetext"), /Preview.*20:00/);
  movePointer("pointermove", 4);
  v.dispatchEvent(new FakeEvent("progress"));
  v.dispatchEvent(new FakeEvent("timeupdate"));
  assert.equal($("pl-played").style.width, "4%");
  assert.match($("pl-tip").textContent, /1:00.*Intro/);
  assert.doesNotMatch($("pl-tip").textContent, /Finale/);
  assert.deepEqual(writes, []);
  movePointer("pointerup", 6);
  movePointer("pointerup", 55);
  assert.deepEqual(writes, [90]);
  assert.equal($("pl-seek").getAttribute("aria-valuenow"), "90");
  assert.doesNotMatch($("pl-seek").getAttribute("aria-valuetext"), /Preview/);
});

test("a disabled or unavailable chapter track is untouched and plain time still works", async () => {
  const v = await playEpisode("time only");
  const writes = watchSeeks(v);
  const track = { kind: "chapters", mode: "disabled", get cues() { assert.fail("no track load"); } };
  v.textTracks = [track];
  movePointer("pointerdown", 56);
  assert.equal($("pl-tip").textContent, "14:00");
  assert.equal(track.mode, "disabled");
  movePointer("pointerup", 222);
  assert.deepEqual(writes, [1500]);
  movePointer("pointerdown", 52);
  movePointer("pointerup", -50);
  assert.deepEqual(writes, [1500, 0]);
});

for (const [reason, retire] of Object.entries({
  cancel: () => movePointer("pointercancel", 50),
  "capture loss": () => movePointer("lostpointercapture", 50),
  blur: () => window.dispatchEvent(new Event("blur")),
  hidden: () => document.dispatchEvent(new FakeEvent("visibilitychange")),
  Escape: () => press("Escape"),
  "open menu": () => $("pl-settings-btn").click(),
  "media replacement": v => v.dispatchEvent(new FakeEvent("emptied")),
})) {
  test("scrub " + reason + " restores the actual time and ignores the released pointer", async () => {
    const v = await playEpisode("cancel");
    const writes = watchSeeks(v);
    movePointer("pointerdown", 70);
    movePointer("pointermove", 80);
    retire(v);
    assert.equal(player.isPlayerOpen(), true);
    movePointer("pointerup", 99);
    assert.deepEqual(writes, []);
    assert.equal($("pl-seek").getAttribute("aria-valuenow"), "600");
    assert.equal($("pl-handle").style.left, "40%");
  });
}

test("scrubbing rejects a different pointer, a non-primary press, failed capture and unknown duration", async () => {
  const v = await playEpisode("pointer");
  const writes = watchSeeks(v);
  movePointer("pointerdown", 90, { isPrimary: false });
  movePointer("pointerup", 95);
  movePointer("pointerdown", 10);
  movePointer("pointermove", 55, { pointerId: 7 });
  movePointer("pointerup", 55, { pointerId: 7 });
  assert.equal($("pl-seek").getAttribute("aria-valuenow"), "150");
  assert.deepEqual(writes, []);
  movePointer("pointerup", 11);
  $("pl-seek").setPointerCapture = () => { throw Error("gone"); };
  movePointer("pointerdown", 33);
  movePointer("pointerup", 65);
  v.duration = Infinity;
  movePointer("pointerdown", 99);
  movePointer("pointerup", 99);
  tap("ArrowRight");
  assert.deepEqual(writes, [165]);
});

test("three quick seek taps show the configured target and settle exactly once, stale timers do nothing", async () => {
  updateSettings({ skipStep: 15 });
  const v = await playEpisode("taps");
  const writes = watchSeeks(v);
  $("pl-seek").focus();
  tap("ArrowRight");
  assert.deepEqual(writes, []);
  const stale = [...timers.values()].find(t => t.ms === 200).fn;
  tap("ArrowRight");
  tap("ArrowRight");
  assert.equal($("pl-seek").getAttribute("aria-valuenow"), "645");
  stale();
  assert.deepEqual(writes, []);
  assert.equal(waiting(200), 1);
  fire(200);
  assert.deepEqual(writes, [645]);
  tap("ArrowLeft");
  fire(200);
  assert.deepEqual(writes, [645, 630]);
  tap("j");
  fire(200);
  assert.deepEqual(writes, [645, 630, 620]);
  updateSettings({ skipStep: 10 });
});

test("a long hold accelerates without seeking until release and a reversal resets acceleration", async () => {
  updateSettings({ skipStep: 10 });
  const v = await playEpisode("hold");
  const writes = watchSeeks(v);
  press("ArrowRight");
  for (let i = 0; i < 8; i++) document.body.dispatchEvent(keydown("ArrowRight", { repeat: true }));
  assert.deepEqual(writes, []);
  const target = Number($("pl-seek").getAttribute("aria-valuenow"));
  assert.ok(target > 690 && target < 1500);
  press("ArrowLeft");
  release("ArrowRight");
  assert.equal(waiting(200), 0);
  release("ArrowLeft");
  fire(200);
  assert.deepEqual(writes, [target - 10]);
  for (let i = 0; i < 50; i++) tap("ArrowRight");
  fire(200);
  assert.equal(writes.length, 2);
  assert.ok(writes[1] <= 1500);
});

test("release after a held arrow commits once and a stray repeat cannot start a new seek", async () => {
  const v = await playEpisode("release");
  const writes = watchSeeks(v);
  press("ArrowLeft");
  for (let i = 0; i < 60; i++) document.body.dispatchEvent(keydown("ArrowLeft", { repeat: true }));
  release("ArrowLeft");
  assert.deepEqual(writes, [0]);
  document.body.dispatchEvent(keydown("ArrowLeft", { repeat: true }));
  release("ArrowLeft");
  assert.equal(waiting(200), 0);
  assert.deepEqual(writes, [0]);
});

for (const [reason, retire] of Object.entries({
  blur: () => window.dispatchEvent(new Event("blur")),
  menu: () => { $("pl-subs-btn").click(); $("pl-subs-btn").click(); },
  "lost focus": () => $("pl-vol").dispatchEvent(new FakeEvent("focusin", { bubbles: true })),
  Escape: () => press("Escape"),
  "other interaction": () => $("pl-play").click(),
  "stale source": () => player.close(),
})) {
  test("a queued seek is retired on " + reason + " even if its old callback arrives", async () => {
    const v = await playEpisode("queued");
    const writes = watchSeeks(v);
    tap("ArrowRight");
    const late = [...timers.values()].find(t => t.ms === 200).fn;
    retire();
    late();
    assert.equal(waiting(200), 0);
    assert.deepEqual(writes, []);
  });
}

test("a stale owner or replacement source cannot receive a pending key or the old pointer", async () => {
  let current = true;
  const continuity = { current: () => current, automatic: () => true, minimumHeight: null, minimumFloor: null,
    measured() {}, choose() {}, audioChanged() {} };
  await player.play("https://media.test/old.mp4", "old", { continuity });
  const old = video();
  const first = watchSeeks(old);
  tap("ArrowRight");
  current = false;
  fire(200);
  assert.deepEqual(first, []);
  const before = [old.paused, old.muted, old.volume];
  for (const event of [keydown("л", { code: "KeyK" }), keydown("m"), keydown("ArrowDown")]) {
    document.body.dispatchEvent(event);
    assert.equal(event.defaultPrevented, false, "a retired owner cannot claim playback shortcuts");
  }
  assert.deepEqual([old.paused, old.muted, old.volume], before);
  current = true;
  const rail = $("pl-seek");
  movePointer("pointerdown", 30);
  await playEpisode("new");
  const replacement = watchSeeks(video());
  rail.dispatchEvent(new FakeEvent("pointerup", { pointerId: 2, clientX: 33 }));
  document.body.dispatchEvent(keydown("ArrowRight", { repeat: true }));
  release("ArrowRight");
  assert.deepEqual(first, []);
  assert.deepEqual(replacement, []);
});

test("inaccessible chapters and data-saving mode stay on time-only feedback without any new requests", async () => {
  const v = await playEpisode("unknown chapter");
  const writes = watchSeeks(v);
  const before = globalThis.fetch;
  const previous = Object.getOwnPropertyDescriptor(navigator, "connection");
  const requests = [];
  Object.defineProperty(navigator, "connection", { configurable: true, value: { saveData: true } });
  globalThis.fetch = (...args) => { requests.push(args); return Promise.reject(new Error("unexpected request")); };
  try {
    v.textTracks = [{ kind: "chapters", mode: "hidden", get cues() { throw Error("not available"); } }];
    movePointer("pointerdown", 10);
    movePointer("pointermove", 20);
    assert.equal($("pl-tip").textContent, "5:00");
    movePointer("pointerup", 30);
    assert.deepEqual(writes, [450]);
    assert.deepEqual(requests, []);
  } finally {
    globalThis.fetch = before;
    if (previous) Object.defineProperty(navigator, "connection", previous);
    else delete navigator.connection;
  }
});

test("a timeline that becomes live clears its pending destination and accessible value", async () => {
  const v = await playEpisode("live");
  const writes = watchSeeks(v);
  movePointer("pointerdown", 40);
  v.duration = Infinity;
  v.dispatchEvent(new FakeEvent("durationchange"));
  movePointer("pointerup", 66);
  assert.deepEqual(writes, []);
  assert.equal($("pl-seek").getAttribute("aria-valuenow"), "0");
  assert.doesNotMatch($("pl-seek").getAttribute("aria-valuetext") ?? "", /Preview/);
});

test("slow drags stay visible, page loss and same-element media changes cannot apply an old target", async () => {
  const v = await playEpisode("slow");
  const writes = watchSeeks(v);
  movePointer("pointerdown", 87);
  if (waiting(3000)) fire(3000);
  assert.equal($("pl-stage").classList.contains("pl-hidden"), false);
  window.dispatchEvent(new Event("pagehide"));
  movePointer("pointerup", 22);
  tap("ArrowLeft");
  v.src = "https://media.test/replaced.mp4";
  fire(200);
  movePointer("pointerdown", 22);
  v.src = "https://media.test/different.mp4";
  movePointer("pointerup", 23);
  assert.deepEqual(writes, []);
});

test("TV activation hands its launcher focus to the player and returns it only on close", async () => {
  const opener = document.body.appendChild(document.createElement("button"));
  let opened;
  let launches = 0;
  opener.addEventListener("click", () => { launches++; opened = playEpisode("remote"); });
  opener.focus();
  document.activeElement.click(); // tvnav handles OK by clicking the focused launcher
  const v = await opened;
  const writes = watchSeeks(v);
  assert.ok(document.activeElement === $("pl-stage"), "the launch button cannot receive Enter through the overlay");
  assert.equal(document.activeElement.tabIndex, -1);
  for (const key of ["ArrowRight", "j", "l"]) {
    const event = keydown(key);
    document.activeElement.dispatchEvent(event);
    assert.equal(event.defaultPrevented, true);
    document.activeElement.dispatchEvent(new FakeEvent("keyup", { key, bubbles: true }));
    fire(200);
  }
  assert.deepEqual(writes, [610, 600, 610]);
  for (const control of [$("pl-play"), $("pl-vol")]) {
    control.focus();
    for (const key of ["ArrowRight", "Enter", "j"]) {
      const event = keydown(key);
      document.activeElement.dispatchEvent(event);
      assert.equal(event.defaultPrevented, false);
      release(key);
    }
    assert.equal(waiting(200), 0);
  }
  assert.equal(launches, 1);
  await playEpisode("replacement");
  assert.ok(document.activeElement === $("pl-stage"));
  press("Escape");
  assert.ok(document.activeElement === opener);
  opener.remove();
});

for (const reason of ["removed", "hidden", "disabled", "other focus", "retired owner"]) {
  test("closing the player ignores its old launcher after " + reason, async () => {
    const opener = document.body.appendChild(document.createElement("button"));
    opener.focus();
    let current = true;
    await player.play("https://media.test/retire.mp4", "retire", {
      continuity: { current: () => current, automatic: () => true, minimumHeight: null, minimumFloor: null },
    });
    assert.ok(host.contains(document.activeElement));
    if (reason === "retired owner") current = false;
    if (reason === "removed") opener.remove();
    if (reason === "hidden") opener.setAttribute("aria-hidden", "true");
    if (reason === "disabled") opener.setAttribute("disabled", "");
    if (reason === "other focus") document.body.focus();
    let restored = false;
    opener.focus = () => { restored = true; };
    player.close();
    assert.equal(restored, false);
    opener.remove();
  });
}

test("legacy TV array-like tracks still provide local chapter names", async () => {
  const v = await playEpisode("legacy");
  v.textTracks = { length: 1, 0: { kind: "chapters", mode: "hidden",
    cues: [{ startTime: 0, endTime: v.duration, text: "Act one" }] } };
  tap("ArrowRight");
  assert.match($("pl-tip").textContent, /Act one/);
  fire(200);
  assert.equal(v.currentTime, 610);
});

test("remotes without key codes announce their target and cancel when the page goes away", async () => {
  const v = await playEpisode("remote");
  const writes = watchSeeks(v);
  const arrow = keydown("ArrowRight", { code: "" });
  document.activeElement.dispatchEvent(arrow);
  assert.equal(arrow.defaultPrevented, true);
  assert.match($("pl-seek-status").textContent, /Preview 10:10/);
  release("ArrowRight");
  window.dispatchEvent(new Event("pagehide"));
  assert.equal(waiting(200), 0);
  assert.equal($("pl-seek-status").textContent, "");
  assert.deepEqual(writes, []);
});

test("a long drag keeps automatic skips paused and never leaves a skip action for an expired segment", async () => {
  const v = await intoIntro();
  movePointer("pointerdown", 80);
  playFor(6, v);
  assert.equal(v.currentTime, 46);
  v.currentTime = 91;
  v.dispatchEvent(new FakeEvent("timeupdate"));
  assert.equal($("pl-skipseg").hidden, true);
  movePointer("pointercancel", 80);
  assert.equal(v.currentTime, 91);
});

test("direct skip buttons remain immediate and a pending tap cannot add a second jump", async () => {
  const v = await playEpisode("button");
  const writes = watchSeeks(v);
  tap("ArrowLeft");
  $("pl-ff").click();
  assert.deepEqual(writes, [610]);
  assert.equal(waiting(200), 0);
});

// Start the real TV key router after the browser-only cases. Both Back codes must reach the live controls.
test("overlapping Stay and non-credit skips dismiss one action per Back or Escape press", async (t) => {
  window.webOS = {};
  globalThis.MutationObserver = class { observe() {} };
  globalThis.requestAnimationFrame = () => 0;
  const { initTvPlatform } = await import("./tvnav.ts");
  initTvPlatform();
  for (const [kind, key, keyCode] of [
    ["intro", "Escape", 27], ["recap", "webOS", 461], ["preview", "Tizen", 10009],
    ["preview", "Back button"], ["intro", "Back key"],
  ]) {
    await t.test(kind + " with " + key, async () => {
      let advances = 0;
      const v = await playEpisode("Short", { next: () => advances++, segments: [{ kind, start: 10, end: 55 }] });
      v.duration = 90;
      atCredits(v, 12);
      const back = host.querySelector(".pl-back");
      const dismiss = () => {
        if (key === "Back button") {
          back.dispatchEvent(new FakeEvent("pointerdown", { bubbles: true, isPrimary: true, button: 0 }));
          back.dispatchEvent(new FakeEvent("click", { bubbles: true, detail: 1 }));
        } else {
          if (key === "Back key") back.focus();
          for (const repeat of [false, true]) {
            const event = keydown(key === "Escape" ? key : key === "Back key" ? "Enter" : "Unidentified", { keyCode, repeat });
            document.activeElement.dispatchEvent(event);
            if (key === "Back key" && !event.defaultPrevented && event.target === back) back.click();
          }
        }
      };
      assert.equal($("pl-skipseg-cancel").hidden, false);
      assert.equal($("pl-stay").hidden, false);
      dismiss();
      assert.equal($("pl-skipseg-cancel").hidden, true);
      assert.equal($("pl-stay").hidden, false, "a held or released press does not also cancel Next");
      if (key === "Back key") assert.equal(document.activeElement, $("pl-stage"));
      playFor(7);
      assert.equal(v.currentTime, 19);
      if (kind !== "recap") {
        dismiss();
        assert.equal($("pl-stay").hidden, true, "a fresh press cancels Next");
      }
      assert.equal(player.isPlayerOpen(), true);
      end(v);
      assert.equal(advances, kind === "recap" ? 1 : 0);
    });
  }
});

test("Stay itself cancels Next even with an overlapping preview countdown", async () => {
  let advances = 0;
  const v = await playEpisode("Short", { next: () => advances++, segments: [{ kind: "preview", start: 1400, end: 1480 }] });
  atCredits(v, 1410);
  $("pl-stay").click();
  assert.equal($("pl-stay").hidden, true);
  assert.equal($("pl-skipseg-cancel").hidden, false);
  end(v);
  assert.equal(advances, 0);
});

test("a seek keeps its physical key and original direction across layouts, then retires at source change", async () => {
  const writes = watchSeeks(await playEpisode("keyboard"));
  const down = (key, code, repeat = false) => document.body.dispatchEvent(keydown(key, { code, repeat }));
  const up = (key, code) => document.body.dispatchEvent(new FakeEvent("keyup", { key, code, bubbles: true }));
  down("о", "KeyJ");
  down("l", "KeyJ", true);
  up("о", "KeyL");
  assert.equal(waiting(200), 0);
  assert.deepEqual(writes, [], "same label on a different key is unrelated");
  up("x", "KeyJ");
  assert.deepEqual(writes, [580]);
  down("д", "KeyL");
  up("д", "Unidentified");
  fire(200);
  assert.deepEqual(writes, [580, 590]);
  down("j", "KeyL");
  up("l", "KeyL");
  fire(200);
  assert.deepEqual(writes, [580, 590, 580], "Latin remapping wins on press");
  down("д", "KeyL");
  const replacement = watchSeeks(await playEpisode("keyboard-replacement"));
  down("l", "KeyL", true);
  up("l", "KeyL");
  assert.equal(waiting(200), 0);
  assert.deepEqual(replacement, []);
  assert.deepEqual(writes, [580, 590, 580]);
});

test("player shortcuts work on non-Latin layouts without taking keys from an editor or composition", async () => {
  const video = await playEpisode("typing");
  const pause = (key = "л", init = {}) => {
    const event = keydown(key, { code: "KeyK", ...init });
    document.body.dispatchEvent(event);
    return event.defaultPrevented;
  };
  assert.equal(pause(), true);
  assert.equal(video.paused, true);
  assert.equal(pause("л", { repeat: true }), false);
  for (const key of ["x", "é", "Dead", "Process", "Enter"]) assert.equal(pause(key), false, key);
  for (const init of [{ isComposing: true }, { keyCode: 229 }, { metaKey: true }, { ctrlKey: true },
    { altKey: true }, { shiftKey: true }, { code: "" }]) assert.equal(pause("л", init), false);
  const editor = document.createElement("div");
  editor.setAttribute("role", "textbox");
  document.body.appendChild(editor);
  const child = document.createElement("span");
  editor.appendChild(child);
  child.focus();
  try {
    assert.equal(pause("k"), false, "retargeted event with an editor focused");
    const key = keydown("k");
    child.dispatchEvent(key);
    assert.equal(key.defaultPrevented, false);
    assert.equal(video.paused, true);
  } finally {
    child.blur();
    editor.remove();
  }
  assert.equal(pause("k", { code: "" }), true);
  assert.equal(video.paused, false);
});

test("Escape reaches an editor without dismissing the open player menu or closing playback", async () => {
  await playEpisode("editor");
  $("pl-settings-btn").click();
  const menu = host.querySelector(".pl-menu:not([hidden])");
  assert.ok(menu);
  const editor = document.createElement("textarea");
  document.body.appendChild(editor);
  let received = 0;
  editor.addEventListener("keydown", () => { received++; });
  editor.focus();
  try {
    editor.dispatchEvent(keydown("Escape"));
    assert.equal(received, 1);
    assert.equal(menu.hidden, false);
    assert.equal(player.isPlayerOpen(), true);
  } finally {
    editor.blur();
    editor.remove();
  }
  document.body.dispatchEvent(keydown("Escape", { keyCode: 229 }));
  assert.equal(menu.hidden, false);
  assert.equal(player.isPlayerOpen(), true);
});

for (const replacement of [false, true]) {
  test("close unloads the actual direct video after its host is " + (replacement ? "replaced" : "removed"), async () => {
    const media = await playEpisode("detached");
    const calls = [];
    media.pause = () => { media.paused = true; calls.push("pause"); };
    media.removeAttribute = name => { if (name === "src") calls.push("clear"); };
    media.load = () => { calls.push("unload"); };
    const replacementHost = document.createElement("div");
    const other = videoElement();
    other.pause = () => calls.push("other");
    replacementHost.appendChild(other);
    host.remove();
    state.host = replacement ? replacementHost : null;
    try {
      player.close();
      assert.deepEqual(calls, ["pause", "clear", "unload"]);
      assert.equal(replacementHost.querySelector("video"), other, "replacement video stays mounted");
      assert.equal(replacementHost.classList.contains("hidden"), false);
      media.dispatchEvent(new FakeEvent("timeupdate"));
      media.dispatchEvent(new FakeEvent("ended"));
      assert.deepEqual(state.progress, []);
    } finally {
      state.host = host;
      host.innerHTML = "";
      document.body.appendChild(host);
      player.close();
    }
  });
}

test("events queued by the previous video cannot repaint its replacement or a closed player", async () => {
  const retired = await playEpisode("first");
  const active = await playEpisode("second");
  active.currentTime = 100;
  active.dispatchEvent(new FakeEvent("timeupdate"));
  const snapshot = () => [$("pl-cur").textContent, $("pl-play").getAttribute("aria-label"), $("pl-vol").value];
  const before = snapshot();
  const late = () => {
    for (const type of ["timeupdate", "progress", "durationchange", "pause", "play", "playing", "seeked",
      "ratechange", "volumechange", "loadedmetadata", "seeking", "ended"]) retired.dispatchEvent(new FakeEvent(type));
  };
  retired.volume = 0;
  late();
  assert.deepEqual(snapshot(), before);
  assert.ok(state.progress.every(([id]) => id === "second"));
  player.close();
  assert.doesNotThrow(late);
});

for (const cause of ["error", "silent", "viewer", "video"]) {
  test("a retired source cannot start a fallback on " + cause, async () => {
    const v = await playEpisode("A", { fallbacks: ["https://media.test/A.mp4", "https://media.test/B.mp4"] });
    if (cause === "silent") {
      v.webkitAudioDecodedByteCount = 0;
      v.dispatchEvent(new FakeEvent("playing"));
      v.currentTime += 2;
    }
    if (cause === "viewer") state.viewer = "B";
    else if (cause === "video") v.remove();
    else state.host = null;
    try {
      if (cause === "silent") fire(3000);
      else v.dispatchEvent(new FakeEvent("error"));
      assert.equal(video() === (cause === "video" ? null : v), true, "fallback stayed closed");
    } finally {
      state.host = host;
      state.viewer = "A";
      player.close();
    }
  });
}

test("a failure handler that starts a new play cannot also advance that new source", async () => {
  let next;
  await player.play("https://media.test/A.mp4", "A", {
    onSourceOutcome() {
      next = playEpisode("C", { fallbacks: ["https://media.test/C.mp4", "https://media.test/D.mp4"] });
    },
  });
  video().dispatchEvent(new FakeEvent("error"));
  await next;
  assert.equal(video().src, "https://media.test/C.mp4");
});

test("a removed video cannot finish its episode, write progress or use Next before close", async () => {
  let advances = 0;
  const v = await playEpisode("A", { next: () => advances++ });
  v.remove();
  v.dispatchEvent(new FakeEvent("timeupdate"));
  end(v);
  assert.deepEqual({ advances, progress: state.progress }, { advances: 0, progress: [] });
});

test("the old video cannot measure the first picture or receive shortcuts after child replacement", async () => {
  let measured = 0, advances = 0;
  const v = await playEpisode("A", {
    next: () => advances++,
    continuity: { current: () => true, automatic: () => true, measured: () => measured++ },
  });
  v.remove();
  host.appendChild(videoElement());
  Object.assign(v, { videoWidth: 1920, videoHeight: 1080 });
  v.dispatchEvent(new FakeEvent("playing"));
  press("n");
  assert.deepEqual({ measured, advances }, { measured: 0, advances: 0 });
});

for (const change of ["viewer", "selection", "video", "none"]) {
  test("Next preparation requires a current picture and viewer after change to " + change, async () => {
    let prepared = 0, selected = true;
    await player.play("https://media.test/A.mp4", "A", {
      item: { id: "show", type: "series", name: "Show", resumeId: "A" },
      continuity: { current: () => selected, automatic: () => true, measured() {} },
      onPrepareNextEpisode: () => prepared++,
    });
    const v = video();
    if (change === "viewer") state.viewer = "B";
    if (change === "selection") selected = false;
    if (change === "video") v.remove();
    for (const position of [800, 810, 1499, 1500]) atCredits(v, position);
    assert.equal(prepared, change === "none" ? 2 : 0);
  });
}

for (const removed of ["host", "video"]) {
  test("Continue checks the original " + removed + " again after the end prompt opens", async () => {
    updateSettings({ stillWatchingAfterEpisodes: 2 });
    const asked = await bingeRun(2);
    end();
    assert.equal(dialog().hidden, false);
    if (removed === "host") state.host = null;
    else video().remove();
    try {
      $("pl-still-go").click();
      assert.equal(asked.count, 1);
    } finally {
      state.host = host;
      player.close();
    }
  });
}

for (const change of ["host", "viewer", "selection", "video", "none"]) {
  test("a fallback rechecks its owner before metadata and the switch notice after change to " + change, async () => {
    const fallbacks = ["https://media.test/A.mp4", "https://media.test/B.mp4"];
    let selected = true, choices = 0;
    const first = await playEpisode("A", {
      fallbacks,
      sourceFacts: new Map(fallbacks.map(url => [url, { resolution: 1080, p2p: false }])),
      continuity: change === "viewer" ? undefined : {
        current: () => selected, automatic: () => true, measured() {}, choose: () => choices++,
      },
    });
    Object.assign(first, { videoWidth: 1920, videoHeight: 1080, paused: false });
    first.dispatchEvent(new FakeEvent("playing"));
    first.dispatchEvent(new FakeEvent("error"));
    const fallback = video();
    assert.notEqual(fallback, first);
    if (change === "host") {
      state.host = document.createElement("div");
      fallback.duration = 601; // A live guarded fallback would reopen Sources here.
    }
    if (change === "viewer") state.viewer = "B";
    if (change === "selection") selected = false;
    if (change === "video") fallback.remove();
    try {
      fallback.dispatchEvent(new FakeEvent("loadedmetadata"));
      await Promise.resolve();
      const notice = host.querySelector(".pl-flash");
      assert.deepEqual([choices, fallback.currentTime, !!notice], change === "none" ? [0, 600, true] : [0, 0, false]);
    } finally {
      state.host = host;
      state.viewer = "A";
      player.close();
    }
  });
}

test("a loading play interrupted by Pause must not restart muted", async () => {
  state.blockAutoplay = "AbortError";
  const v = await playEpisode("A");
  assert.equal(v.paused, true);
  assert.equal(v.muted, false);
  assert.equal(v.plays, 0);
});

for (const removed of [true, false]) {
  test("the first key restores autoplay audio only for the mounted video, removed " + removed, async () => {
    state.blockAutoplay = true;
    const v = await playEpisode("A");
    assert.equal(v.muted, true);
    if (removed) v.remove();
    press("z");
    assert.equal(v.muted, removed);
  });
}

for (const change of ["viewer", "selection", "video", "host"]) {
  test("idle Continue cannot restart the old video after a change of " + change, async () => {
    let selected = true;
    const v = await playEpisode("Idle", { continuity: { current: () => selected, automatic: () => true, measured() {} } });
    now += 4 * HOUR;
    fire(still.STILL_WATCHING_POLL_MS);
    assert.equal(dialog().hidden, false);
    assert.equal(v.paused, true);
    const before = v.plays;
    if (change === "viewer") state.viewer = "B";
    if (change === "selection") selected = false;
    if (change === "video") v.remove();
    if (change === "host") state.host = null;
    try {
      $("pl-still-go").click();
      assert.equal(v.plays, before);
    } finally {
      state.host = host;
      player.close();
    }
  });
}

test("stale player buttons cannot restart, unmute or seek a removed video", async () => {
  state.blockAutoplay = true;
  const v = await intoIntro();
  v.pause();
  v.remove();
  for (const id of ["pl-unmute", "pl-play", "pl-skipseg", "pl-ff"]) $(id).click();
  assert.deepEqual([v.paused, v.muted, v.currentTime], [true, true, 40]);
});

for (const change of ["video", "viewer"]) {
  test("time updates cannot finish the automatic skip countdown after changing " + change, async () => {
    const v = await intoIntro();
    if (change === "video") v.remove();
    else state.viewer = "B";
    playFor(5, v);
    assert.equal(v.currentTime, 45);
  });
}

test("idle Continue can resume the same video over its subtitle menu", async () => {
  const v = await playEpisode("Idle");
  assert.equal(player.handlePlayerGamepad({ action: "tracks" }), true);
  now += 4 * HOUR;
  fire(still.STILL_WATCHING_POLL_MS);
  assert.equal(v.paused, true);
  $("pl-still-go").click();
  assert.equal(v.paused, false);
  assert.equal($("pl-menu-subs").hidden, false);
});

test("a mounted story holds Up Next and the finish threshold, then genuine EOF still advances", async () => {
  let next = 0;
  const v = await playEpisode("Story", { next: () => next++ });
  v.paused = false;
  const { normaliseSkipTimeline } = await import("./skip.ts");
  player.setSkipSegments(player.currentPlayToken(), normaliseSkipTimeline({
    outro: { start_ms: 1410000, end_ms: 1500000 }, post_credit: { start_ms: 1460125, end_ms: null },
  }));
  atCredits(v, 1428);
  playFor(6);
  assert.equal(v.currentTime, 1434, "an unverified provider cannot automate a seek");
  assert.equal($("pl-skipseg").textContent, "Skip Credits");
  assert.equal($("pl-stay").hidden, true);
  $("pl-skipseg").click();
  assert.equal(v.currentTime, 1460.125, "manual action stops at the story");
  atCredits(v, 1495);
  assert.equal($("pl-skipseg").hidden, true);
  assert.deepEqual(state.progress, []);
  v.dispatchEvent(new FakeEvent("ended"));
  assert.equal(next, 0, "a truncated signal before the story ends cannot launch the next episode");
  assert.deepEqual(state.progress, []);
  end(v);
  assert.equal(next, 1);
  assert.deepEqual(state.progress, [["Story", 1500]]);
});

test("a chapter protects this source only and a late title lookup cannot replace a fallback", async () => {
  const v = await playEpisode("Story", { next() {}, fallbacks: ["https://media.test/Story.mp4", "https://media.test/other.mp4"] });
  const { normaliseSkipTimeline } = await import("./skip.ts");
  v.textTracks = [{ kind: "chapters", mode: "hidden", cues: [
    { text: "End credits", startTime: 1310, endTime: 1500 },
    { text: "Mid-credits scene", startTime: 1450, endTime: 1496 },
  ] }];
  v.dispatchEvent(new FakeEvent("loadedmetadata"));
  v.paused = false;
  atCredits(v, 1400);
  playFor(6);
  assert.equal(v.currentTime, 1451, "verified chapter still counts down to the safe boundary");
  assert.equal($("pl-stay").hidden, true);
  atCredits(v, 1496);
  assert.equal($("pl-stay").hidden, false);
  const token = player.currentPlayToken();
  v.dispatchEvent(new FakeEvent("error"));
  assert.notEqual(v, video());
  player.setSkipSegments(token, normaliseSkipTimeline({ outro: { start_ms: 1300000, end_ms: 1500000 } }));
  atCredits(video(), 1410);
  assert.equal($("pl-skipseg").hidden, true);
});

test("opening a file near the end waits for story timing before spending automatic credits", async () => {
  const v = await playEpisode("Near", { next() {}, skipTimingPending: true });
  v.paused = false;
  v.textTracks = [{ kind: "chapters", mode: "hidden", cues: [
    { text: "Credits", startTime: 1410, endTime: 1500 },
  ] }];
  v.dispatchEvent(new FakeEvent("loadedmetadata"));
  atCredits(v, 1428);
  playFor(6);
  assert.equal(v.currentTime, 1434);
  assert.equal($("pl-skipseg").textContent, "Skip Credits");
  const { normaliseSkipTimeline } = await import("./skip.ts");
  player.setSkipSegments(player.currentPlayToken(), normaliseSkipTimeline({
    post_credit: { start_ms: 1465000, end_ms: 1500000 },
  }));
  $("pl-skipseg").click();
  assert.equal(v.currentTime, 1465);
});

test("credits cannot cross a chapter added to the same track, even without track or duration events", async () => {
  for (const change of ["append", "enable", "replace"]) {
    const v = await playEpisode("Late " + change, { next() {} });
    const chapter = { text: "Stinger", startTime: 1465, endTime: 1498 };
    const credits = { kind: "chapters", mode: "hidden", cues: [
      { text: "Credits", startTime: 1350, endTime: 1500 },
    ] };
    const scenes = { kind: "chapters", mode: change === "enable" ? "disabled" : "hidden",
      cues: change === "append" ? [] : [{ ...chapter, text: change === "enable" ? "Stinger" : "Scene" }] };
    v.textTracks = [credits, scenes];
    v.dispatchEvent(new FakeEvent("loadedmetadata"));
    v.paused = false;
    atCredits(v, 1400);
    playFor(4);
    if (change === "enable") scenes.mode = "hidden";
    else if (change === "replace") scenes.cues[0].text = "Stinger";
    else scenes.cues.push(chapter);
    playFor(7);
    assert.ok(v.currentTime >= 1465 && v.currentTime < 1498, change + " still reaches the story");
    assert.equal($("pl-stay").hidden, true);
  }
});

test("a button press and an early EOF both ask for the current chapter boundary", async () => {
  let next = 0;
  const v = await playEpisode("Late manual", { next: () => next++ });
  const cues = [{ text: "Credits", startTime: 1350, endTime: 1500 }];
  v.textTracks = [{ kind: "chapters", mode: "hidden", cues }];
  v.dispatchEvent(new FakeEvent("loadedmetadata"));
  v.paused = false;
  atCredits(v, 1400);
  assert.equal($("pl-skipseg").hidden, false);
  cues.push({ text: "Stinger", startTime: 1465, endTime: 1475 });
  $("pl-skipseg").click();
  assert.equal(v.currentTime, 1465);
  v.currentTime = 1485;
  cues[1].endTime = 1498;
  v.ended = true;
  v.dispatchEvent(new FakeEvent("ended"));
  assert.equal(next, 0);
  assert.deepEqual(state.progress, [["Late manual", 1400]], "only the earlier resume point was saved");
  end(v);
  assert.equal(next, 1);
  assert.deepEqual(state.progress, [["Late manual", 1400], ["Late manual", 1500]]);
});

const warmURL = "https://media.test/second.mp4";
const secondItem = { id: "tt0001", type: "series", name: "Show", resumeId: "two" };
const warmed = () => createdVideos.findLast(v => !v.isConnected && v.preload === "auto");
function preloadTest(name, run) {
  test(name, async t => {
    t.mock.method(globalThis, "fetch", async () => new Response(new Uint8Array([1, 2]), {
      status: 206, headers: { "Content-Range": "bytes 0-1/1000000", "Content-Length": "2" },
    }));
    return run();
  });
}
const waitOffer = () => new Promise(resolve => setImmediate(resolve));
async function warmPlay(offer, onNextEpisode = () => {}) {
  createdVideos.length = 0;
  await player.play("https://media.test/one.mp4", "First", {
    item: { ...secondItem, resumeId: "one" }, onNextEpisode, onPreloadNextEpisode: offer,
  });
  const first = video();
  first.videoHeight = 1080;
  first.videoWidth = 1920;
  first.buffered = { length: 1, start: () => 0, end: () => 1480 };
  first.dispatchEvent(new FakeEvent("playing"));
  return first;
}
function clockTick(v, position) {
  v.currentTime = position;
  v.dispatchEvent(new FakeEvent("timeupdate"));
}

for (const signal of ["resize", "timeupdate"]) {
  preloadTest("a late " + signal + " arms the next video after the first playing callback has no dimensions", async () => {
    const row = {};
    createdVideos.length = 0;
    const measured = [];
    let asks = 0, starts = 0;
    await player.play("https://media.test/one.mp4", "First", {
      item: { ...secondItem, resumeId: "one" }, onNextEpisode: () => {},
      continuity: {
        current: () => true, automatic: () => true, minimumHeight: null, minimumFloor: null,
        measured: (w, h) => measured.push([w, h]), choose: () => assert.fail("manual source lost"),
      },
      onSourceOutcome: () => starts++,
      onPreloadNextEpisode: async () => {
        asks++;
        return measured.length ? { url: warmURL, row, episodeId: "two", retained: () => true, current: () => true } : null;
      },
    });
    const v = video();
    Object.assign(v, { videoWidth: 0, videoHeight: 0, buffered: { length: 1, start: () => 0, end: () => 1500 } });
    v.dispatchEvent(new FakeEvent("playing"));
    clockTick(v, 1140);
    await waitOffer();
    assert.equal(warmed(), undefined);
    Object.assign(v, { videoWidth: 3840, videoHeight: 1744 });
    v.dispatchEvent(new FakeEvent(signal));
    await waitOffer();
    assert.deepEqual(measured, [[3840, 1744]]);
    assert.equal(asks, 1, "missing dimensions did not spend the media request");
    const warm = warmed();
    assert.ok(warm);
    clockTick(v, 1141);
    assert.equal(starts, 1, "one source start per play");
    await player.play(warmURL, "Second", { item: secondItem, preloadedRow: row });
    assert.equal(video(), warm);
    assert.equal(warm.srcAssignments, 1);
  });
}

for (const interruption of ["offline", "waiting"]) {
  preloadTest("the prepared episode can recover once after a brief " + interruption + " during credits", async () => {
    let reads = 0;
    const v = await warmPlay(async () => {
      if (++reads === 1) return null;
      return { url: warmURL, episodeId: "two", row: {}, retained: () => true, current: () => true };
    });
    clockTick(v, 1140);
    await waitOffer();
    clockTick(v, 1400);
    await waitOffer();
    const first = warmed();
    assert.ok(first);
    const interrupt = () => {
      if (interruption === "waiting") v.dispatchEvent(new FakeEvent("waiting"));
      else window.dispatchEvent(new Event("offline"));
    };
    interrupt();
    assert.equal(first.src, undefined);
    clockTick(v, 1401);
    await waitOffer();
    assert.equal(reads, 3);
    assert.ok(warmed());
    assert.notEqual(warmed(), first);
    interrupt();
    for (let i = 0; i < 5; i++) clockTick(v, 1402 + i);
    await waitOffer();
    assert.equal(reads, 3, "do not retry indefinitely");
  });
}

preloadTest("the detached video can be renewed once after a long pause, even inside the credits", async () => {
  let reads = 0;
  const row = {};
  const v = await warmPlay(async () => {
    reads++;
    if (reads === 1) return null;
    return { url: warmURL, episodeId: "two", row, retained: () => true, current: () => true };
  });
  clockTick(v, 1140);
  await waitOffer();
  clockTick(v, 1400);
  await waitOffer();
  const original = warmed();
  assert.ok(original);
  v.pause();
  fire(15 * 60_000);
  assert.equal(original.src, undefined);
  clockTick(v, 1401);
  assert.equal(reads, 2, "a pause never opens a new file");
  v.paused = false;
  clockTick(v, 1402);
  await waitOffer();
  assert.equal(reads, 3);
  assert.ok(warmed());
  assert.notEqual(warmed(), original);
  fire(15 * 60_000);
  for (let i = 0; i < 10; i++) clockTick(v, 1403 + i);
  await waitOffer();
  assert.equal(reads, 3, "one renewal, not a loop");
});

preloadTest("the player reads one opening and assigns the seekable media URL only on adoption", async () => {
  const row = {};
  let asks = 0;
  const v = await warmPlay(async () => {
    asks++;
    return { url: warmURL, episodeId: "two", row, retained: () => true, current: () => true };
  });
  clockTick(v, 1139);
  assert.equal(asks, 0);
  v.seeking = true;
  clockTick(v, 1140);
  v.seeking = false;
  v.paused = true;
  clockTick(v, 1140);
  v.paused = false;
  v.buffered.end = () => 1141;
  clockTick(v, 1140);
  assert.equal(asks, 0, "foreground playback has priority");
  v.buffered.end = () => 1480;
  clockTick(v, 1140);
  clockTick(v, 1141);
  await waitOffer();
  const warm = warmed();
  assert.ok(warm);
  assert.equal(asks, 1);
  assert.equal(video(), v);
  assert.equal(warm.preload, "auto");
  assert.equal(warm.plays, 0);
  assert.ok(!warm.isConnected && !warm.autoplay);
  assert.equal(warm.paused, true);
  assert.equal(warm.srcAssignments, 0);
  warm.dispatchEvent(new FakeEvent("loadedmetadata"));
  warm.dispatchEvent(new FakeEvent("timeupdate"));
  clockTick(v, 1410);
  assert.equal(asks, 1);
  assert.ok(state.progress.every(([id]) => id === "one"));
  await player.play(warmURL, "Second", { item: secondItem, preloadedRow: row });
  assert.equal(video(), warm);
  assert.equal(warm.srcAssignments, 1);
  assert.equal(warm.plays, 1);
  assert.equal(warm.muted, false);
});

for (const first of ["end", "Next"]) {
  preloadTest(first + " followed by the other action adopts the prepared episode once", async () => {
    const row = {};
    let requests = 0, advances = 0;
    const old = await warmPlay(async () => {
      requests++;
      return { url: warmURL, episodeId: "two", row, retained: () => true, current: () => true };
    }, () => advances++);
    clockTick(old, 1140);
    await waitOffer();
    const warm = warmed(), next = $("pl-next");
    assert.ok(warm);
    if (first === "end") end(old);
    else next.click();
    assert.equal(advances, 1);
    now += 99;
    next.click();
    end(old);
    next.click();
    assert.equal(advances, 1, "a pending choice owns this transition");
    let later = 0;
    await player.play(warmURL, "Second", { item: secondItem, preloadedRow: row, onNextEpisode: () => later++ });
    next.click();
    end(old);
    assert.equal(advances, 1);
    assert.equal(later, 0);
    assert.equal(video(), warm);
    assert.equal(requests, 1);
    assert.equal(warm.srcAssignments, 1);
    assert.equal(warm.plays, 1);
    $("pl-next").click();
    assert.equal(later, 1, "the new episode can still advance");
  });
}

preloadTest("a retired or mismatched media request is torn down even if the URL is identical", async () => {
  for (const reason of ["account", "row", "episode", "revoked", "error", "encrypted", "rewind", "closed", "late"]) {
    const row = {};
    let valid = true;
    let resolve;
    const request = new Promise(done => { resolve = done; });
    const v = await warmPlay(() => request);
    clockTick(v, 1140);
    if (reason === "late") player.close();
    resolve({ url: warmURL, episodeId: "two", row, retained: () => valid, current: () => valid });
    await waitOffer();
    if (reason === "late") {
      assert.equal(warmed(), undefined);
      continue;
    }
    const warm = warmed();
    assert.ok(warm, reason);
    if (reason === "account") state.viewer += "x";
    if (reason === "revoked") valid = false;
    if (reason === "error" || reason === "encrypted") warm.dispatchEvent(new FakeEvent(reason));
    if (reason === "rewind") clockTick(v, 500);
    if (reason === "closed") player.close();
    await player.play(warmURL, "Second", {
      item: { ...secondItem, resumeId: reason === "episode" ? "other" : "two" },
      preloadedRow: reason === "row" ? {} : row,
    });
    assert.notEqual(video(), warm, reason);
    assert.equal(warm.plays, 0);
    assert.equal(warm.src, undefined, reason);
  }
});

preloadTest("retiring a prepared source unloads the paused element before any further play", async () => {
  for (const event of ["vortx:addons-changed", "vortx:profile-changed", "vortx:account-sync-changed", "storage", "tick"]) {
    let valid = true;
    const v = await warmPlay(async () => ({
      url: warmURL, episodeId: "two", row: {}, current: () => valid, retained: () => valid,
    }));
    clockTick(v, 1140);
    await waitOffer();
    const warm = warmed();
    assert.ok(warm);
    v.pause();
    valid = false;
    if (event === "tick") clockTick(v, 1141);
    else window.dispatchEvent(new Event(event));
    assert.equal(warm.src, undefined, event);
    assert.equal(warm.plays, 0);
    assert.equal(video(), v);
    player.close();
  }
});

function afterCreditsModel() {
  const item = { id: "feature", name: "Feature", type: "movie" };
  const picks = ["One", "Two"].map((name, i) => ({ item: { id: "choice" + i, type: "movie", name }, collection: !i }));
  const opened = [];
  let active = true, reads = 0;
  const browse = { item, current: () => active, open: row => opened.push(row),
    postPlay: () => { reads++; return picks; }, related: () => { throw Error("No new lookup"); } };
  return { browse, item, picks, opened, revoke: () => { active = false; }, reads: () => reads };
}

test("after credits strip waits for real EOF and opens the selected Detail once without playing", async () => {
  const model = afterCreditsModel();
  await player.play("https://media.invalid/movie", "Feature", model);
  const v = video();
  const panel = () => host.querySelector(".post-play");
  atCredits(v, 1450);
  v.ended = true;
  v.dispatchEvent(new FakeEvent("ended"));
  assert.equal(panel(), null);
  assert.equal(model.reads(), 0);
  end(v);
  assert.ok(panel());
  assert.equal(panel().getAttribute("role"), "dialog");
  assert.match(panel().textContent, /Next in collection/);
  assert.match(panel().textContent, /More like this/);
  assert.equal(panel().querySelector("img"), null, "a suggestion never starts loading artwork");
  assert.equal(document.activeElement, panel().querySelector(".post-play-dismiss"));
  assert.equal(player.playerGamepadTarget(), panel());
  const scroll = new FakeEvent("wheel", { bubbles: true, deltaY: 150 });
  panel().querySelector(".post-play-list").dispatchEvent(scroll);
  assert.equal(scroll.defaultPrevented, false, "let the panel scroll");
  assert.equal(v.currentTime, v.duration, "do not seek beneath the panel");
  press("ArrowRight");
  assert.match(document.activeElement.textContent, /One/);
  player.handlePlayerGamepad({ action: "moveRight" });
  assert.match(document.activeElement.textContent, /Two/);
  const old = document.activeElement;
  old.dispatchEvent(keydown("Enter", { repeat: true }));
  assert.deepEqual(model.opened, []);
  press("Enter");
  old.click();
  assert.deepEqual(model.opened, [model.picks[1].item]);
  assert.equal(v.plays, 1);
  assert.equal(panel(), null);
});

test("after credits dismiss, TV Back, replay and changed owners cannot act through a retired card", async () => {
  for (const mode of ["button", "Back", "Escape", "play", "profile", "revoke", "changed"]) {
    const model = afterCreditsModel();
    await player.play("https://media.invalid/movie", "Feature", model);
    const v = video();
    end(v);
    const old = host.querySelector(".post-play-choice");
    assert.ok(old, mode);
    if (mode === "Back") assert.equal(player.dismissPlayerSurface(), true);
    if (mode === "button") host.querySelector(".post-play-dismiss").click();
    if (mode === "Escape") press("Escape");
    if (mode === "play") { v.ended = false; v.dispatchEvent(new FakeEvent("play")); }
    if (mode === "profile") window.dispatchEvent(new Event("vortx:profile-changed"));
    if (mode === "revoke") model.revoke();
    if (mode === "changed") model.picks.shift();
    old.click();
    assert.equal(host.querySelector(".post-play"), null, mode);
    assert.deepEqual(model.opened, [], mode);
    assert.equal(player.isPlayerOpen(), true, mode);
    end(v);
    assert.equal(host.querySelector(".post-play"), null, "duplicate EOF is not another offer");
  }
});

test("an episode handoff, a missing list or an open player menu takes precedence over suggestions", async () => {
  for (const mode of ["next", "empty", "menu", "live", "no consent"]) {
    const model = afterCreditsModel();
    let advances = 0;
    if (mode === "next") model.onNextEpisode = () => advances++;
    if (mode === "empty") model.picks.length = 0;
    if (mode === "live") model.live = true;
    if (mode === "no consent") delete model.browse.postPlay;
    await player.play("https://media.invalid/movie", "Feature", model);
    if (mode === "menu") $("pl-settings-btn").click();
    end();
    assert.equal(host.querySelector(".post-play"), null, mode);
    assert.equal(advances, mode === "next" ? 1 : 0);
    assert.equal(model.reads(), mode === "empty" ? 1 : 0);
  }
});

test("credits badges use only upcoming positive markers from this edition and never reveal descriptions", async () => {
  const { normaliseSkipTimeline } = await import("./skip.ts");
  const model = afterCreditsModel();
  await player.play("https://media.invalid/movie", "Feature", model);
  const v = video();
  const badge = () => host.querySelector(".pl-credit-scene:not([hidden])")?.textContent;
  assert.equal(badge(), undefined);
  const feed = raw => player.setSkipSegments(player.currentPlayToken(), normaliseSkipTimeline(raw));
  for (const marker of [{ start_ms: -1, end_ms: 200 }, { start_ms: 1510000, end_ms: null },
    { start_ms: 1460000, end_ms: null, match: "out-of-range" }]) {
    feed({ post_credit: marker });
    assert.equal(badge(), undefined);
  }
  feed({ post_credit: { start_ms: 1460000, end_ms: null, title: "Spoiler" } });
  assert.equal(badge(), "Post-credits scene");
  v.textTracks = [{ kind: "chapters", mode: "hidden", cues: [
    { text: "Mid-credits scene 1", startTime: 1390, endTime: 1410 },
    { text: "Post credits scene in which something happens", startTime: 1480, endTime: 1490 },
  ] }];
  v.dispatchEvent(new FakeEvent("loadedmetadata"));
  assert.equal(badge(), "Mid- and post-credits scenes");
  atCredits(v, 1420);
  assert.equal(badge(), "Post-credits scene");
  atCredits(v, 1461);
  assert.equal(badge(), undefined);
  atCredits(v, 1330);
  feed({});
  assert.equal(badge(), "Mid-credits scene");
  v.textTracks = [];
  v.dispatchEvent(new FakeEvent("durationchange"));
  assert.equal(badge(), undefined);
});

test("the shortlist sees only in-band track codes from a successfully playing direct file",async()=>{
  const url="https://media.test/episode.mp4";
  const received=[];
  await player.play(url,"Title",{onSourceMedia:(...args)=>received.push(args)});
  const v=video();
  Object.assign(v,{currentSrc:url,videoWidth:1920,videoHeight:1080,audioTracks:[{enabled:true,language:"en",label:"hidden"}]});
  const sidecar=document.createElement("track");
  sidecar.track={kind:"subtitles",language:"ja",label:"untrusted"};
  v.appendChild(sidecar);
  v.textTracks=[sidecar.track,{kind:"subtitles",language:"fr",label:"private"},{kind:"metadata",language:"hi"}];
  v.dispatchEvent(new FakeEvent("loadedmetadata"));
  assert.deepEqual(received,[]);
  v.dispatchEvent(new FakeEvent("playing"));
  assert.deepEqual(received,[[url,{seconds:1500,width:1920,height:1080,audio:["en"],captions:["fr"]}]]);
  for (const options of [{live:true},{privatePlayback:true},{}]) {
    await player.play(url,"Title",{...options,onSourceMedia:(...args)=>received.push(args)});
    const latest=video();
    if (!latest || latest===v) continue;
    Object.assign(latest,{currentSrc:options.live || options.privatePlayback ? url : url+"?other",videoWidth:1280,videoHeight:720});
    latest.dispatchEvent(new FakeEvent("playing"));
  }
  player.close();
  assert.equal(received.length,1);
});

async function withShortcuts(t, map, mode = "web") {
  const { viewerLocal } = await import("./viewerLocal.ts");
  const key = viewerLocal("playback-shortcuts").key + "." + mode;
  document.documentElement.classList.toggle("tv", mode === "tv");
  store.set(key, JSON.stringify(map));
  t.after(() => { player.close(); store.delete(key); document.documentElement.classList.remove("tv"); });
  return playEpisode("Shortcuts");
}

const liftKey = (key, code = key) => {
  const event = new FakeEvent("keyup", { key, code, bubbles: true });
  document.body.dispatchEvent(event);
  return event;
};

test("custom playback shortcuts dispatch just one tap or hold, preserve physical releases and describe the new keys", async t => {
  const v = await withShortcuts(t, { KeyK: { short: "mute", long: "playPause" } });
  assert.equal($("pl-play").getAttribute("aria-keyshortcuts"), "Space");
  assert.doesNotMatch($("pl-play").getAttribute("aria-label"), /Space\/K/);
  assert.match($("pl-mute").getAttribute("aria-keyshortcuts"), /K/);
  assert.match($("pl-play").getAttribute("title"), /hold K/i);
  document.body.dispatchEvent(keydown("л", { code: "KeyK" }));
  assert.equal(v.paused, false);
  assert.equal(v.muted, false);
  liftKey("k", "KeyQ");
  assert.equal(v.muted, false);
  assert.ok(liftKey("k", "KeyK").defaultPrevented);
  assert.equal(v.muted, true);
  assert.equal(v.paused, false);
  press("k");
  document.body.dispatchEvent(keydown("k", { repeat: true }));
  fire(500);
  assert.equal(v.paused, true);
  assert.ok(liftKey("k", "KeyK").defaultPrevented);
  assert.equal(v.muted, true);
  assert.equal(v.paused, true);
  assert.doesNotMatch($("pl-play").getAttribute("aria-label"), /Space\/K/);
  assert.equal(waiting(500), 0);
});

test("custom playback shortcuts drop held actions on blur, editing, overlays, profile change and source replacement", async t => {
  let v = await withShortcuts(t, { KeyK: { short: "mute", long: "playPause" } });
  const clean = () => { assert.equal(v.paused, false); assert.equal(v.muted, false); };
  for (const init of [{ ctrlKey: true }, { metaKey: true }, { shiftKey: true }, { altKey: true }, { keyCode: 229 }, { isComposing: true }]) {
    const event = keydown("k", init);
    document.body.dispatchEvent(event);
    assert.equal(event.defaultPrevented, false);
    liftKey("k", "KeyK");
    clean();
  }
  press("k");
  window.dispatchEvent(new Event("blur"));
  liftKey("k", "KeyK");
  clean();
  press("k");
  $("pl-settings-btn").click();
  liftKey("k", "KeyK");
  clean();
  player.dismissPlayerSurface();
  $("pl-stage").focus();
  press("k");
  const field = document.createElement("input");
  document.body.appendChild(field);
  field.focus();
  liftKey("k", "KeyK");
  clean();
  field.remove();
  $("pl-stage").focus();
  press("k");
  window.dispatchEvent(new Event("vortx:profile-changed"));
  liftKey("k", "KeyK");
  clean();
  v = await playEpisode("Replacement");
  press("k");
  v = await playEpisode("Fresh");
  liftKey("k", "KeyK");
  clean();
  assert.equal(waiting(500), 0);
});

test("packaged TV uses a custom direction only on the bare picture and never seeks again after its hold", async t => {
  const v = await withShortcuts(t, { ArrowLeft: { short: "playPause", long: "seekForward" } }, "tv");
  $("pl-stage").focus();
  press("ArrowLeft");
  fire(500);
  liftKey("ArrowLeft");
  assert.equal(v.currentTime, 600 + (await import("./settings.ts")).getSettings().skipStep);
  assert.equal(v.paused, false);
  press("ArrowLeft");
  liftKey("ArrowLeft");
  assert.equal(v.paused, true);
  $("pl-settings-btn").focus();
  press("ArrowLeft");
  liftKey("ArrowLeft");
  assert.equal(v.paused, true);
  assert.equal(waiting(500), 0);
});

test("controller playback shortcuts honor tap, hold, missed frames, Back and panel changes on the mounted player", async t => {
  const v = await withShortcuts(t, { "pad-x": { short: "playPause", long: "seekForward" } });
  const { createGamepadPoller } = await import("./gamepad.ts");
  const buttons = Array.from({ length: 17 }, () => ({ value: 0, pressed: false }));
  const pad = { index: 0, id: "Xbox", connected: true, mapping: "standard", buttons, axes: [0, 0] };
  let clock = 0;
  const events = [];
  const poller = createGamepadPoller({
    getGamepads: () => [pad], now: () => clock, context: () => "player", isEnabled: () => true,
    shortcutTarget: player.playerGamepadTarget,
    onAction: event => { events.push(event.action); player.handlePlayerGamepad(event); },
  });
  const read = (pressed, elapsed = 0) => { clock += elapsed; buttons[2].pressed = pressed; poller.poll(); };
  read(false);
  read(true);
  assert.deepEqual(events, []);
  read(false, 499);
  assert.equal(v.paused, true);
  read(true);
  read(true, 500);
  read(true, 800);
  read(false);
  read(true);
  read(false, 700);
  assert.deepEqual(events, ["playPause", "seekForward", "seekForward"]);
  assert.equal(v.currentTime, 600 + 2 * (await import("./settings.ts")).getSettings().skipStep);
  read(true);
  buttons[1].pressed = true; read(true, 50);
  buttons[1].pressed = false; read(false, 100);
  assert.deepEqual(events, ["playPause", "seekForward", "seekForward", "back"]);
  read(true);
  $("pl-settings-btn").click();
  read(false, 200);
  player.dismissPlayerSurface();
  read(true);
  pad.connected = false; read(true, 300);
  pad.connected = true; read(true, 800);
  read(false);
  assert.equal(events.length, 4);
});

test("invalid playback shortcuts cannot claim navigation or change a supported key's stock action", async t => {
  const v = await withShortcuts(t, {
    Escape: { short: "mute", long: "none" }, Enter: { short: "playPause", long: "none" },
    KeyK: { short: "mute", long: "mute" }, KeyJ: { short: "close", long: "none" },
  });
  press("Enter");
  assert.equal(v.paused, false);
  press("k");
  assert.equal(v.paused, true);
  assert.equal(v.muted, false);
  press("Escape");
  assert.equal(player.isPlayerOpen(), false);
});

test("the I binding yields to hardware Info and a focused seek slider keeps its accessible arrows", async t => {
  const v = await withShortcuts(t, {
    KeyI: { short: "mute", long: "none" }, ArrowRight: { short: "playPause", long: "none" },
  });
  press("i"); liftKey("i", "KeyI");
  assert.ok(v.muted);
  assert.equal($("pl-menu-settings").hidden, true);
  assert.equal($("pl-settings-btn").getAttribute("aria-keyshortcuts"), null);
  $("pl-stage").dispatchEvent(keydown("Info", { keyCode: 457 }));
  assert.ok(host.querySelector(".pl-info"));
  player.dismissPlayerSurface();
  $("pl-seek").focus();
  press("ArrowRight"); liftKey("ArrowRight");
  fire(200);
  assert.equal(v.currentTime, 600 + (await import("./settings.ts")).getSettings().skipStep);
  assert.equal(v.paused, false);
});

test("TV Back cancels a custom hold before hiding controls, and TV OK still opens playback info", async t => {
  window.webOS = {};
  globalThis.MutationObserver = class { observe() {} };
  globalThis.requestAnimationFrame = () => 0;
  (await import("./tvnav.ts")).initTvPlatform();
  const v = await withShortcuts(t, { ArrowRight: { short: "seekForward", long: "playPause" } }, "tv");
  const stage = $("pl-stage");
  stage.focus();
  for (const keyCode of [461, 10009]) {
    press("ArrowRight");
    stage.dispatchEvent(keydown("Unidentified", { keyCode }));
    assert.equal(waiting(500), 0);
    liftKey("ArrowRight");
    assert.equal(v.paused, false);
    assert.equal(v.currentTime, 600);
    assert.ok(player.isPlayerOpen());
  }
  press("Enter");
  assert.ok(host.querySelector(".pl-info"));
});

test("controller Back cancels a keyboard hold even when it only hides the control bar", async t => {
  const { controllerNavigate } = await import("./tvnav.ts");
  const v = await withShortcuts(t, { KeyK: { short: "mute", long: "playPause" } });
  press("k");
  assert.equal(waiting(500), 1);
  assert.ok(controllerNavigate("back"));
  assert.equal(waiting(500), 0);
  liftKey("k", "KeyK");
  assert.equal(v.paused, false);
  assert.equal(v.muted, false);
  assert.ok(player.isPlayerOpen());
});

async function upNextFixture({ autoplay = true, countdown = true, segments = [], ...options } = {}) {
  const events = [];
  let active = true;
  const upNext = {
    read: () => active ? { code: "S1E2", title: "A quiet morning", description: "A new dawn",
      artwork: "https://still.invalid/next.jpg", compact: false, countdown, autoplay } : null,
    automatic: () => active && autoplay,
    choose: () => events.push("sources"),
  };
  await player.play("https://media.test/one.mp4", "Show", {
    item: { id: "tt44", type: "series", name: "Show", resumeId: "tt44:1:1" },
    onNextEpisode: () => events.push("play"), upNext, skipSegments: segments, ...options,
  });
  const v = video();
  v.paused = false;
  return { v, events, retire: () => { active = false; } };
}

function closingFrames(v, duration = 1723.723, stop = 1699.531) {
  Object.assign(v, { duration, currentSrc: v.src, videoWidth: 1920, videoHeight: 1080, currentTime: stop - 2 });
  v.dispatchEvent(new FakeEvent("playing"));
  atCredits(v, stop - 2);
  for (const position of [stop - 1, stop]) {
    now += 1000;
    atCredits(v, position);
  }
}

function earlyEnd(v) {
  v.ended = true;
  v.pause(); // Browsers can dispatch the transport's own pause immediately before ended.
  v.dispatchEvent(new FakeEvent("ended"));
}

test("a moving episode ending 24.2 seconds early requests Next once without inventing progress", async () => {
  const requested = [];
  const { v } = await upNextFixture({ onNextEpisode: why => requested.push(why) });
  closingFrames(v);
  assert.deepEqual(requested, [], "time alone cannot start the next episode");
  earlyEnd(v);
  assert.equal($("up-next").hidden, true, "an accepted request retires the early-end buttons");
  earlyEnd(v);
  assert.deepEqual(requested, ["eof"]);
  assert.deepEqual(state.progress, []);
});

for (const mode of ["no movement", "pause", "error", "seek", "waiting", "stale", "story", "short", "outside 2%", "outside 30s",
  "autoplay off", "viewer changed", "credits requested", "no picture", "timing pending", "jump", "changed source", "changed duration"]) {
  test(`an early episode end cannot force Next or completion after ${mode}`, async () => {
    const { v, events, retire } = await upNextFixture({ autoplay: mode !== "autoplay off", skipTimingPending: mode === "timing pending" });
    if (mode === "no movement") atCredits(v, 1497);
    else if (mode === "short") closingFrames(v, 95, 94);
    else if (mode === "outside 2%") closingFrames(v, 1100, 1076);
    else if (mode === "outside 30s") closingFrames(v, 2200, 2169);
    else closingFrames(v);
    if (mode === "pause") v.pause();
    if (mode === "error") v.error = { code: 2 };
    if (mode === "seek") v.dispatchEvent(new FakeEvent("seeking"));
    if (mode === "waiting") v.dispatchEvent(new FakeEvent("waiting"));
    if (mode === "stale") now += 10_000;
    if (mode === "viewer changed") retire();
    if (mode === "credits requested") $("up-next-stay").click();
    if (mode === "no picture") v.videoHeight = 0;
    if (mode === "changed source") v.currentSrc = "https://media.test/different.mp4";
    if (mode === "changed duration") v.duration += 1;
    if (mode === "jump") v.currentTime += 20;
    if (mode === "story") {
      v.textTracks = [{ kind: "chapters", mode: "hidden",
        cues: [{ text: "Post-credits scene", startTime: 1701, endTime: 1721 }] }];
    }
    earlyEnd(v);
    assert.deepEqual(events, []);
    assert.deepEqual(state.progress, []);
  });
}

for (const [duration, stop, story] of [[1723.7, 1523, false], [2700, 2598, false], [1723.723, 1699.531, true]]) {
  test(`an early end at ${stop} of ${duration} always leaves a deliberate source or Next choice`, async () => {
    const { v, events } = await upNextFixture({ onShowSources: () => { events.push("retry"); return true; } });
    closingFrames(v, duration, stop);
    if (story) {
      v.textTracks = [{ kind: "chapters", mode: "hidden",
        cues: [{ text: "Post-credits scene", startTime: 1701, endTime: 1721 }] }];
    }
    const progressAtEnd = [...state.progress];
    earlyEnd(v);
    assert.deepEqual(events, []);
    assert.equal($("up-next").hidden, false);
    assert.equal($("up-next-status").textContent, "Source ended early");
    assert.equal($("up-next-time").hidden, true);
    assert.equal($("up-next-stay").textContent, "Sources");
    $("up-next-play").click();
    assert.deepEqual(events, ["play"]);
    assert.deepEqual(state.progress, progressAtEnd, "no progress beyond the actual cutoff");
    assert.ok(state.progress.every(([, position]) => position <= stop));
  });
}

for (const action of ["stay", "source", "play"]) {
  test(`an uncertain early end offers current and next episode choices (${action})`, async () => {
    const { v, events } = await upNextFixture({
      onShowSources: () => { events.push("current sources"); return true; },
      onRetryEpisode: seconds => { events.push(["retry", seconds]); return true; },
    });
    atCredits(v, 1486);
    earlyEnd(v);
    assert.deepEqual(events, []);
    assert.equal($("up-next").hidden, false);
    assert.equal($("up-next-status").textContent, "Source ended early");
    assert.equal($("up-next-time").hidden, true);
    assert.equal($("up-next-stay").textContent, "Retry this episode");
    assert.equal($("up-next-source").textContent, "Next sources");
    const button = $("up-next-" + action);
    button.dispatchEvent(new FakeEvent("pointerdown", { bubbles: true, isPrimary: true, button: 0 }));
    assert.deepEqual(events, [], "a pointer press alone is not a selection");
    button.click();
    button.click();
    assert.deepEqual(events, [action === "stay" ? ["retry", 1486] : action === "source" ? "sources" : "play"]);
    assert.deepEqual(state.progress, []);
  });
}

test("an unavailable early retry keeps the current episode's explicit source list available", async () => {
  const { v, events } = await upNextFixture({
    onRetryEpisode: () => false,
    onShowSources: () => { events.push("current sources"); return true; },
  });
  atCredits(v, 1425);
  earlyEnd(v);
  $("up-next-stay").click();
  assert.deepEqual(events, ["current sources"]);
  assert.deepEqual(state.progress, []);
});

for (const back of ["Escape", "Back", "remote"]) {
  test(back + " exits an early end without leaving a bare player or launching another episode", async () => {
    const { v, events } = await upNextFixture({ onRetryEpisode: () => assert.fail("unexpected retry") });
    atCredits(v, 1482);
    earlyEnd(v);
    assert.equal($("up-next").hidden, false);
    if (back === "Escape") press("Escape");
    else if (back === "Back") host.querySelector(".pl-back").click();
    else if (!player.dismissPlayerSurface()) player.close();
    assert.equal(player.isPlayerOpen(), false);
    assert.deepEqual(events, []);
    assert.deepEqual(state.progress, []);
  });
}

test("a retired listing at genuine EOF exits without using a stale Next target", async () => {
  const { v, events, retire } = await upNextFixture();
  atCredits(v);
  retire();
  end(v);
  assert.equal(player.isPlayerOpen(), false);
  assert.deepEqual(state.progress, [["tt44:1:1", 1500]]);
  assert.deepEqual(events, []);
});

test("an episode gap without an automatic card keeps the deliberate Next action at EOF", async () => {
  const { v, events } = await upNextFixture({ upNext: { read: () => null, automatic: () => false } });
  atCredits(v);
  end(v);
  assert.ok(player.isPlayerOpen());
  assert.deepEqual(events, []);
  $("pl-next").click();
  assert.deepEqual(events, ["play"]);
});

test("Up next counts real playback, clears on seek and stale metadata, and never advances on a timer", async () => {
  const { v, events, retire } = await upNextFixture();
  atCredits(v, 1399);
  assert.equal($("up-next").hidden, true);
  atCredits(v, 1479.5);
  assert.equal($("up-next").hidden, false);
  assert.match($("up-next-status").textContent, /Autoplay/);
  assert.equal($("up-next-time").textContent, "21s");
  assert.equal($("up-next-title").textContent, "A quiet morning");
  assert.equal($("up-next-description").textContent, "A new dawn");
  assert.equal($("up-next-art").getAttribute("src"), "https://still.invalid/next.jpg");
  v.pause();
  now += HOUR;
  assert.match($("up-next-status").textContent, /paused/i);
  assert.equal($("up-next-time").textContent, "21s");
  assert.deepEqual(events, []);
  await v.play();
  v.seeking = true;
  v.dispatchEvent(new FakeEvent("seeking"));
  assert.equal($("up-next").hidden, true);
  assert.equal($("up-next-art").getAttribute("src"), null);
  v.seeking = false;
  atCredits(v, 1499);
  const choice = $("up-next-source");
  retire();
  choice.click();
  atCredits(v, 1499.8);
  assert.equal($("up-next").hidden, true);
  assert.equal($("up-next-title").textContent, "");
  end(v);
  assert.deepEqual(events, []);
});

for (const autoplay of [true, false]) {
  test("Up next offers explicit source and credits actions with the countdown hidden and autoplay " + autoplay, async () => {
    const { v, events } = await upNextFixture({ autoplay, countdown: false });
    atCredits(v);
    assert.equal($("up-next").hidden, false);
    assert.match($("up-next-status").textContent, autoplay ? /Autoplay at end/ : /Autoplay off/);
    assert.equal($("up-next-time").textContent, "");
    assert.equal($("up-next-time").hidden, true);
    assert.equal($("up-next-stay").textContent, "Watch credits");
    const button = $("up-next-source");
    button.focus();
    button.dispatchEvent(new FakeEvent("pointerenter", { bubbles: true }));
    assert.deepEqual(events, []);
    button.dispatchEvent(new FakeEvent("pointerdown", { bubbles: true, isPrimary: true, button: 0 }));
    end(v);
    assert.deepEqual(events, [], "EOF cannot win between the press and release");
    button.click();
    button.click();
    end(v);
    assert.deepEqual(events, ["sources"]);
  });
}

test("Up next autoplay off leaves media preparation and the manual Play next action available at EOF", async () => {
  let prepared = 0;
  const { v, events } = await upNextFixture({ autoplay: false, onPrepareNextEpisode: () => prepared++ });
  atCredits(v, 1470);
  assert.equal(prepared, 1);
  end(v);
  assert.deepEqual(events, []);
  assert.equal($("up-next").hidden, false);
  $("up-next-play").click();
  $("up-next-source").click();
  assert.deepEqual(events, ["play"]);
});

test("Up next TV focus reaches Watch credits and Choose source, with Back cancelling both autoplay and credit skip", async () => {
  document.documentElement.classList.add("tv");
  try {
    const { v, events } = await upNextFixture({ segments: [{ kind: "credits", start: 1300, end: 1498 }] });
    atCredits(v, 1310);
    $("pl-stage").focus();
    press("ArrowUp");
    assert.equal(document.activeElement, $("up-next-stay"));
    press("ArrowRight");
    assert.equal(document.activeElement, $("up-next-source"));
    press("Escape");
    assert.equal(document.activeElement, $("pl-stage"));
    assert.equal($("up-next").hidden, true);
    playFor(7);
    assert.equal(v.currentTime, 1317);
    end(v);
    assert.deepEqual(events, []);
    press("n");
    assert.deepEqual(events, ["play"]);
  } finally { document.documentElement.classList.remove("tv"); }
});

test("Up next recomputes chapter protection on a button press even if the track changed in place", async () => {
  const { v, events } = await upNextFixture();
  const cue = { text: "End sequence", startTime: 1485, endTime: 1497 };
  v.textTracks = [{ kind: "chapters", mode: "hidden", cues: [cue] }];
  v.dispatchEvent(new FakeEvent("loadedmetadata"));
  atCredits(v, 1450);
  assert.equal($("up-next").hidden, false);
  cue.text = "Post-credits scene";
  $("up-next-source").click();
  assert.deepEqual(events, []);
  assert.equal($("up-next").hidden, true);
  atCredits(v, 1498);
  assert.equal($("up-next").hidden, false);
  $("up-next-source").click();
  assert.deepEqual(events, ["sources"]);
});

test("Up next suppresses a last-frame release click on the picture, keeps credits, and still allows a deliberate Next", async () => {
  const { v, events } = await upNextFixture();
  atCredits(v);
  $("up-next-stay").dispatchEvent(new FakeEvent("pointerdown", { bubbles: true, isPrimary: true, button: 0 }));
  $("pl-stage").click();
  assert.equal(v.paused, false);
  end(v);
  assert.deepEqual(events, []);
  press("n");
  assert.deepEqual(events, ["play"]);
});

test("Up next clears on tab withdrawal and refreshes during a pause without rearming autoplay", async () => {
  const { v, events, retire } = await upNextFixture();
  atCredits(v, 1450);
  v.pause();
  try {
    document.hidden = true;
    document.dispatchEvent(new FakeEvent("visibilitychange"));
    assert.equal($("up-next").hidden, true);
    assert.equal($("up-next-art").getAttribute("src"), null);
    document.hidden = false;
    document.dispatchEvent(new FakeEvent("visibilitychange"));
    assert.equal($("up-next").hidden, false);
    retire();
    storageChange("vortx.web.profiles.v1");
    assert.equal($("up-next").hidden, true);
    end(v);
    assert.deepEqual(events, []);
  } finally { document.hidden = false; }
});

test("Up next identifies automatic EOF separately from the viewer's Play next request", async () => {
  for (const automatic of [true, false]) {
    const requests = [];
    const { v } = await upNextFixture({ onNextEpisode: reason => requests.push(reason) });
    atCredits(v, 1499);
    if (!automatic) $("up-next-play").click();
    end(v);
    assert.deepEqual(requests, [automatic ? "eof" : undefined]);
    player.close();
  }
});

test("Up next gamepad can enter from the transport and select a source while other controls fade", async () => {
  const { v, events } = await upNextFixture();
  atCredits(v, 1475);
  $("pl-play").focus();
  player.handlePlayerGamepad({ action: "moveUp" });
  assert.equal(document.activeElement, $("up-next-stay"));
  player.handlePlayerGamepad({ action: "moveRight" });
  assert.equal(document.activeElement, $("up-next-source"));
  $("pl-stage").classList.add("pl-hidden");
  player.handlePlayerGamepad({ action: "select" });
  assert.deepEqual(events, ["sources"]);
});

test("a remounted retired end panel cannot open a title", async () => {
  const { showPostPlay } = await import("./postPlayView.ts");
  const model = afterCreditsModel();
  const panel = showPostPlay(host, model.browse, () => true, () => {});
  assert.ok(panel.dismiss());
  host.appendChild(panel.root);
  panel.root.querySelector(".post-play-choice").click();
  assert.deepEqual(model.opened, []);
});

const skipChoice = action => host.querySelector('[data-title-skip="' + action + '"]');
async function titlePlayback(t, { id = "tt1234567", number = 1, film = false, stale = false, ...options } = {}) {
  const { viewerLocal } = await skipViewerFixture(t);
  const viewer = viewerLocal("title-skips");
  t.after(() => store.delete(viewer.key));
  const episode = film ? undefined : { id: id + ":1:" + number, season: 1, episode: number };
  const item = { id, name: "Secret title", type: film ? "movie" : "series", resumeId: episode?.id ?? id };
  let current = !stale;
  const browse = { item, episode, episodes: () => [episode], current: () => current, sources: () => [] };
  await player.play("https://media.invalid/private-locator", item.name, {
    item, browse, subtitleEpisode: episode, ...options,
  });
  const v = video();
  v.textTracks = [{ kind: "chapters", mode: "hidden", cues: [
    { text: "Recap", startTime: 0, endTime: 30 }, { text: "Intro", startTime: 30, endTime: 90 },
    { text: "Credits", startTime: 1320, endTime: 1500 }, { text: "Stinger", startTime: 1450, endTime: 1498 },
  ] }];
  v.dispatchEvent(new FakeEvent("loadedmetadata"));
  atCredits(v, 40);
  return { v, viewer, episode, revoke: () => { current = false; } };
}
function openTitleSkips() {
  $("pl-settings-btn").click();
  assert.ok(skipChoice("open") && !skipChoice("open").closest("[hidden]"));
  skipChoice("open").click();
}
function chooseSkip(kind, mode) {
  skipChoice(kind).click();
  skipChoice(kind + "-" + mode).click();
}

test("this series remembers only explicit choices across episodes, not a film, and keeps manual skip after Never", async t => {
  const { viewer, v } = await titlePlayback(t);
  assert.equal(store.has(viewer.key), false);
  openTitleSkips();
  chooseSkip("intro", "never");
  assert.equal($("pl-skipseg").hidden, true);
  assert.equal($("pl-skipseg-cancel").hidden, true);
  playFor(6);
  assert.equal(v.currentTime, 46);
  assert.match(skipChoice("now").textContent, /Skip Intro/);
  skipChoice("now").click();
  assert.equal(v.currentTime, 90);
  assert.doesNotMatch(viewer.key + store.get(viewer.key), /tt1234567|Secret title|media.invalid|private-locator|:1:1/);
  const { v: second } = await titlePlayback(t, { number: 2 });
  playFor(6);
  assert.equal(second.currentTime, 46);
  assert.equal($("pl-skipseg").hidden, true);
  await titlePlayback(t, { film: true });
  assert.equal($("pl-skipseg-cancel").hidden, false);
  openTitleSkips();
  chooseSkip("credits", "ask");
  assert.equal(Object.keys(JSON.parse(store.get(viewer.key))).length, 2);
  skipChoice("reset").click();
  assert.equal(Object.keys(JSON.parse(store.get(viewer.key))).length, 1);
  skipChoice("forget").click();
  assert.equal(store.has(viewer.key), true);
  skipChoice("confirm").click();
  assert.equal(store.has(viewer.key), false);
});

test("Ask, hidden prompts and explicit Auto stay independent, cancellable and safe on packaged TV", async t => {
  document.documentElement.classList.add("tv");
  t.after(() => document.documentElement.classList.remove("tv"));
  updateSettings({ autoSkipDelaySeconds: 0 });
  const { v } = await titlePlayback(t);
  openTitleSkips();
  chooseSkip("intro", "ask");
  assert.equal($("pl-skipseg").textContent, "Skip Intro");
  assert.equal($("pl-skipseg-cancel").hidden, true);
  skipChoice("intro-prompt").click();
  assert.equal($("pl-skipseg").hidden, true);
  chooseSkip("recap", "auto");
  skipChoice("recap-prompt").click();
  chooseSkip("credits", "auto");
  assert.equal(player.dismissPlayerSurface(), true);
  assert.equal(document.activeElement, skipChoice("open"));
  player.dismissPlayerSurface();
  atCredits(v, 10);
  assert.equal($("pl-skipseg").hidden, true);
  assert.match($("pl-skipseg-cancel").textContent, /recap in 5s/i);
  $("pl-stage").focus();
  press("ArrowUp");
  assert.equal(document.activeElement, $("pl-skipseg-cancel"));
  press("Select");
  playFor(6);
  assert.equal(v.currentTime, 16);
  atCredits(v, 1400);
  playFor(5);
  assert.equal(v.currentTime, 1450);
});

test("agreement mode explains missing or conflicting evidence, and rechecks the original viewer and mounted cues", async t => {
  const { skipReply } = await import("./skip.ts");
  updateSettings({ onlineSkipSuggestions: true });
  t.after(() => updateSettings({ onlineSkipSuggestions: false }));
  const { v, revoke } = await titlePlayback(t);
  openTitleSkips();
  skipChoice("agreement").click();
  assert.match(skipChoice("intro-note").textContent, /second|one source/i);
  playFor(7);
  assert.equal(v.currentTime, 47);
  const feed = start_ms => player.setSkipSegments(player.currentPlayToken(),
    skipReply({ key: "imdb:tt1234567:1:1", duration_ms: 1500000,
      segments: { intro: { start_ms, end_ms: 90000, match: "exact" } } }, "imdb:tt1234567:1:1"));
  feed(20000);
  assert.match(skipChoice("intro-note").textContent, /disagree|conflict/i);
  assert.equal($("pl-skipseg-cancel").hidden, true);
  feed(30000);
  assert.match(skipChoice("intro-note").textContent, /agree/i);
  assert.equal($("pl-skipseg-cancel").hidden, false);
  player.dismissPlayerSurface();
  player.dismissPlayerSurface();
  playFor(4);
  v.textTracks[0].cues[1].startTime = 33;
  playFor(1);
  assert.equal(v.currentTime, 52);
  feed(33000);
  playFor(4);
  revoke();
  playFor(1);
  assert.equal(v.currentTime, 57);
  assert.equal(skipChoice("open")?.closest("[hidden]") != null || !skipChoice("open"), true);
});

test("stale clicks, storage failure and a switched source cannot save or skip for the wrong title", async t => {
  const { v, viewer } = await titlePlayback(t);
  openTitleSkips();
  const set = localStorage.setItem;
  localStorage.setItem = () => { throw Error("full"); };
  try {
    chooseSkip("intro", "ask");
    assert.match(skipChoice("status").textContent, /could not|unable/i);
    assert.equal(store.has(viewer.key), false);
  } finally { localStorage.setItem = set; }
  chooseSkip("intro", "never");
  const saved = store.get(viewer.key);
  const old = skipChoice("now"), reset = skipChoice("reset");
  await titlePlayback(t, { id: "tt9876543" });
  old.click();
  reset.click();
  assert.equal(store.get(viewer.key), saved);
  assert.equal(v.currentTime, 40);
  assert.equal(video().currentTime, 40);
  openTitleSkips();
  skipChoice("intro").click();
  const delayed = skipChoice("intro-auto");
  store.delete(viewer.key);
  delayed.click();
  assert.equal(store.has(viewer.key), false);
});

test("private, live, malformed and unverified titles never expose title controls", async t => {
  for (const options of [{ privatePlayback: true }, { live: true }, { id: "https://bad.test/" },
    { id: "tt1234567:1:1" }, { number: 0 }, { stale: true }]) {
    await titlePlayback(t, options);
    $("pl-settings-btn").click();
    assert.ok(!skipChoice("open") || skipChoice("open").closest("[hidden]"));
    player.close();
  }
});

test("a hidden countdown pauses behind settings and while the tab is hidden, and S still skips a hidden prompt", async t => {
  const { v } = await titlePlayback(t);
  openTitleSkips();
  chooseSkip("intro", "auto");
  skipChoice("intro-prompt").click();
  playFor(6);
  assert.equal(v.currentTime, 46);
  player.dismissPlayerSurface();
  player.dismissPlayerSurface();
  try {
    document.hidden = true;
    playFor(7);
    assert.equal(v.currentTime, 53);
  } finally { document.hidden = false; }
  $("pl-stage").focus();
  press("s");
  assert.equal(v.currentTime, 90);
});

test("a second source never authorises a seek after the viewer withdraws online estimates", async t => {
  updateSettings({ onlineSkipSuggestions: true });
  t.after(() => updateSettings({ onlineSkipSuggestions: false }));
  const { skipReply } = await import("./skip.ts");
  const { v } = await titlePlayback(t);
  openTitleSkips();
  skipChoice("agreement").click();
  player.dismissPlayerSurface();
  player.dismissPlayerSurface();
  const timing = skipReply({ imdb_id: "tt1234567", season: 1, episode: 1, duration_ms: 1500000, segments: {
    intro: { start_ms: 30000, end_ms: 90000, match: "exact" },
    post_credit: { start_ms: 1430000, end_ms: 1440000 },
  } }, "imdb:tt1234567:1:1");
  player.setSkipSegments(player.currentPlayToken(), timing);
  playFor(4);
  assert.match($("pl-skipseg").textContent, /1s/);
  updateSettings({ onlineSkipSuggestions: false });
  updateSettings({ onlineSkipSuggestions: true });
  playFor(2);
  assert.equal(v.currentTime, 46);
  assert.equal($("pl-skipseg-cancel").hidden, true);
  atCredits(v, 1390);
  $("pl-skipseg").click();
  assert.equal(v.currentTime, 1430, "the protection survives withdrawal");
});

test("agreement enables only a supported matching chapter, with the viewer's delay and an explicit Auto override", async t => {
  updateSettings({ onlineSkipSuggestions: true, autoSkipDelaySeconds: 10 });
  t.after(() => updateSettings({ onlineSkipSuggestions: false }));
  const { slot } = await skipViewerFixture(t);
  store.set(slot.key, JSON.stringify({ intro: false }));
  const { skipReply } = await import("./skip.ts");
  const { v } = await titlePlayback(t);
  assert.equal($("pl-skipseg-cancel").hidden, true);
  openTitleSkips();
  chooseSkip("intro", "auto");
  skipChoice("agreement").click();
  player.dismissPlayerSurface();
  player.dismissPlayerSurface();
  const token = player.currentPlayToken();
  player.setSkipSegments(token, skipReply({ key: "imdb:tt1234567:1:1", duration_ms: 1500000, segments: {
    intro: { start_ms: 31000, end_ms: 91000, match: "exact" },
  } }, "imdb:tt1234567:1:1"));
  playFor(9);
  assert.equal(v.currentTime, 49);
  playFor(1);
  assert.equal(v.currentTime, 90);
  v.textTracks = [];
  v.dispatchEvent(new FakeEvent("loadedmetadata"));
  atCredits(v, 40);
  playFor(11);
  assert.equal(v.currentTime, 51, "an exact estimate on its own cannot trigger a skip");
});

test("a malformed title preference fails to manual and can be forgotten without a repair write", async t => {
  const { viewer, v } = await titlePlayback(t);
  store.set(viewer.key, "");
  storageChange(viewer.key);
  playFor(6);
  assert.equal(v.currentTime, 46);
  assert.equal($("pl-skipseg-cancel").hidden, true);
  openTitleSkips();
  assert.match(skipChoice("status").textContent, /could not be read/i);
  assert.equal(store.get(viewer.key), "");
  skipChoice("forget").click();
  skipChoice("confirm").click();
  assert.equal(store.has(viewer.key), false);
});

test("ordinary samples reuse the same title choice, with a fresh ownership check before the automatic seek", async t => {
  const { viewer, v } = await titlePlayback(t);
  const get = localStorage.getItem;
  let reads = 0;
  localStorage.getItem = key => { if (key === viewer.key) reads++; return get(key); };
  try {
    playFor(4);
    assert.equal(reads, 0);
    playFor(1);
    assert.equal(v.currentTime, 90);
    assert.equal(reads, 1);
  } finally { localStorage.getItem = get; }
});

test("the open preview follows late timing away from the playhead, and a retired floating action cannot seek", async t => {
  const { skipReply } = await import("./skip.ts");
  const { v, revoke } = await titlePlayback(t);
  atCredits(v, 350);
  openTitleSkips();
  assert.match(skipChoice("intro-note").textContent, /0:30.*1:30/);
  player.setSkipSegments(player.currentPlayToken(), skipReply({ segments: {
    intro: { start_ms: 20000, end_ms: 85000 },
  } }, "imdb:tt1234567:1:1"));
  assert.match(skipChoice("intro-note").textContent, /disagree/i);
  player.dismissPlayerSurface();
  player.dismissPlayerSurface();
  atCredits(v, 40);
  assert.equal($("pl-skipseg").hidden, false);
  revoke();
  $("pl-skipseg").click();
  assert.equal(v.currentTime, 40);
});

test("a matching shape for another episode cannot satisfy strict mode even with this player token", async t => {
  updateSettings({ onlineSkipSuggestions: true });
  t.after(() => updateSettings({ onlineSkipSuggestions: false }));
  const { skipReply } = await import("./skip.ts");
  const { v } = await titlePlayback(t);
  openTitleSkips();
  skipChoice("agreement").click();
  player.dismissPlayerSurface();
  player.dismissPlayerSurface();
  player.setSkipSegments(player.currentPlayToken(), skipReply({ imdb_id: "tt1234567", season: 1, episode: 2, duration_ms: 1500000, segments: {
    intro: { start_ms: 30000, end_ms: 90000, match: "exact" },
  } }, "imdb:tt1234567:1:2"));
  playFor(6);
  assert.equal(v.currentTime, 46);
});

test("an explicit Watch credits survives rewinding into earlier credits that lead to a protected scene", async t => {
  const { v } = await titlePlayback(t, { onNextEpisode() {} });
  openTitleSkips();
  chooseSkip("credits", "auto");
  player.dismissPlayerSurface();
  player.dismissPlayerSurface();
  atCredits(v, 1499);
  $("pl-stay").click();
  atCredits(v, 1400);
  playFor(6);
  assert.equal(v.currentTime, 1406);
});

test("matching subtitle coordinates cannot overrule the selected playback episode for title agreement", async t => {
  updateSettings({ onlineSkipSuggestions: true });
  t.after(() => updateSettings({ onlineSkipSuggestions: false }));
  const { skipReply } = await import("./skip.ts");
  const { v } = await titlePlayback(t, { number: 1, subtitleEpisode: { season: 1, episode: 2 } });
  openTitleSkips();
  skipChoice("agreement").click();
  player.dismissPlayerSurface();
  player.dismissPlayerSurface();
  const key = "imdb:tt1234567:1:2";
  player.setSkipSegments(player.currentPlayToken(), skipReply({ key, duration_ms: 1500000, segments: {
    intro: { start_ms: 30000, end_ms: 90000, match: "exact" },
  } }, key));
  playFor(6);
  assert.equal(v.currentTime, 46);
});

test("only a confirmed active main English track supplies revocable EOF evidence, separate from the full inventory", async () => {
  const url = "https://media.test/episode.mp4";
  const main = { kind: "main", language: "en-GB", enabled: true };
  for (const [tracks, confirmed] of [
    [[main], true], [[main, { language: "fr", enabled: false, kind: "main" }], true],
    [[{ ...main, enabled: false }], false], [[{ ...main, kind: "commentary" }], false],
    [[{ ...main, label: "Director commentary" }], false], [[{ ...main, kind: "descriptions" }], false],
    [[{ ...main, language: "nl" }], false], [[{ ...main, label: "NLD" }], false],
    [[{ ...main, kind: "" }], false], [[main, main], false], [[], false],
  ]) {
    let evidence, inventory;
    await player.play(url, "Title", {
      onSourceMedia: (_, media) => { inventory = media; },
      onMainEnglish: (_, value) => { evidence = value; },
    });
    const v = video();
    Object.assign(v, { currentSrc: url, videoWidth: 1920, videoHeight: 1080, audioTracks: structuredClone(tracks) });
    v.dispatchEvent(new FakeEvent("playing"));
    assert.equal(inventory.audio.length, tracks.length);
    assert.equal(!!evidence, confirmed);
    if (confirmed) {
      assert.equal(evidence.current(), true);
      v.audioTracks[0].enabled = false;
      assert.equal(evidence.current(), false);
      v.audioTracks[0].enabled = true;
      v.audioTracks[0].label = "Audio description";
      assert.equal(evidence.current(), false);
    }
    player.close();
    if (confirmed) assert.equal(evidence.current(), false);
  }
});

test("an automatically matched unlabelled file must confirm its main English audio before playback is credited", async () => {
  const url = "https://media.test/episode.mp4";
  for (const [tracks, ok] of [[[], false], [[{ enabled: false, language: "en", kind: "main" }], false],
    [[{ enabled: true, language: "en", kind: "commentary" }], false], [[{ enabled: true, language: "en", kind: "main" }], true]]) {
    let choices = 0, measured = 0;
    await player.play(url, "Title", {
      continuity: { language: "en", requireMainEnglish: true, minimumHeight: 1080, minimumFloor: 1080,
        current: () => true, automatic: () => true, measured: () => measured++, choose: () => choices++ },
    });
    const v = video();
    Object.assign(v, { currentSrc: url, videoWidth: 1920, videoHeight: 1080, audioTracks: tracks });
    v.dispatchEvent(new FakeEvent("playing"));
    assert.deepEqual([measured, choices], ok ? [1, 0] : [0, 1]);
    player.close();
  }
});

test("same-release playback accepts unknown and mixed audio but refuses a known contradiction or commentary at opening", async () => {
  const url = "https://media.test/episode.mp4";
  const main = { enabled: true, kind: "main", language: "en" };
  for (const [tracks, language] of [[undefined, ""], [[], ""], [[{ ...main, language: "" }], ""],
    ...["unknown", "und", "mul", "zxx", "mis", "qaa", "qtz"].map(language => [[{ ...main, language }], ""]),
    [[{ ...main, language: "eng", label: "Japanese" }], ""], [[main, main], ""], [[main], "en"],
    [[{ ...main, language: "fr" }], null], [[{ ...main, language: "", label: "French" }], null],
    [[{ ...main, kind: "commentary" }], null], [[{ ...main, enabled: false }], ""]]) {
    let choices = 0, measured = 0, proof;
    await player.play(url, "Title", {
      onSourceOutcome: (_, outcome, audio) => { proof = audio; },
      continuity: { language: "en", allowUnknownAudio: true, minimumHeight: 1080, minimumFloor: 1080,
        current: () => true, automatic: () => true, measured: () => measured++, choose: () => choices++ },
    });
    const v = video();
    Object.assign(v, { currentSrc: url, videoWidth: 1920, videoHeight: 1080, audioTracks: structuredClone(tracks) });
    v.dispatchEvent(new FakeEvent("playing"));
    assert.deepEqual([measured, choices], language === null ? [0, 1] : [1, 0], JSON.stringify(tracks));
    if (language !== null) {
      assert.equal(proof?.language, language);
      assert.equal(proof.current(), true);
      v.audioTracks = [{ ...main, language: "fr" }];
      assert.equal(proof.current(), true);
      assert.equal(proof.language, "fr");
      v.src = "https://media.test/replacement.mp4";
      assert.equal(proof.current(), false, "the next URL is loading");
      v.src = url;
      v.currentSrc = "https://media.test/other.mp4";
      assert.equal(proof.current(), false, "the file itself changed");
    }
    player.close();
    if (proof) assert.equal(proof.current(), false);
  }
});

for (const signal of ["resize", "timeupdate"]) {
  for (const minimumHeight of [null, 1080]) {
    test(`a delayed ${signal} supplies one measured episode proof for minimum height ${minimumHeight}`, async () => {
      const seen = [], outcomes = [], files = [], preparations = [];
      const url = "https://media.test/late.mkv";
      await player.play(url, "Late", {
        item: { id: "show", type: "series", resumeId: "show:1:2", name: "Show" },
        continuity: { language: "en", allowUnknownAudio: true, minimumHeight, minimumFloor: minimumHeight,
          current: () => true, automatic: () => true, measured: (w, h) => seen.push([w, h]), choose: () => seen.push("choose") },
        onSourceOutcome: (_, result, proof) => outcomes.push({ result, proof }),
        onPrepareNextEpisode: () => preparations.push(outcomes[0]?.proof?.language),
        continueSource: source => { files.push(source); return "episode"; },
      });
      const v = video();
      Object.assign(v, { currentSrc: url, videoWidth: 0, videoHeight: 0, audioTracks: [{ enabled: true, language: "eng" }] });
      v.dispatchEvent(new FakeEvent("playing"));
      atCredits(v, 750);
      assert.deepEqual([seen, outcomes, files], [[], [], []]);
      if (minimumHeight) assert.deepEqual([state.progress, preparations], [[], []]);
      else assert.deepEqual(state.progress, [["show:1:2", 750]], "a manual play can save progress without a size");
      Object.assign(v, { videoWidth: 1920, videoHeight: 1080 });
      v.dispatchEvent(new FakeEvent(signal));
      v.dispatchEvent(new FakeEvent("resize"));
      v.dispatchEvent(new FakeEvent("timeupdate"));
      assert.deepEqual(seen, [[1920, 1080]]);
      assert.deepEqual(files, [url]);
      assert.deepEqual(preparations, minimumHeight ? ["en"] : [undefined]);
      assert.equal(outcomes.length, 1);
      const { result, proof } = outcomes[0];
      assert.deepEqual(result, { kind: "played", width: 1920, height: 1080 });
      assert.equal(proof.language, "en");
      assert.equal(proof.current(), true);
      state.viewer = "B";
      assert.equal(proof.current(), false);
      assert.equal(proof.language, "");
    });
  }
}

test("a matching enabled track wins over a different default when an unlabelled release opens", async () => {
  const url = "https://media.test/episode.mp4";
  let choices = 0, measured = 0;
  await player.play(url, "Title", {
    continuity: { language: "ja", allowUnknownAudio: true, minimumHeight: 1080, minimumFloor: 1080,
      current: () => true, automatic: () => true, measured: () => measured++, choose: () => choices++ },
  });
  const v = video();
  const tracks = [{ enabled: true, kind: "main", language: "en" }, { enabled: false, kind: "main", language: "ja" }];
  Object.assign(v, { currentSrc: url, videoWidth: 1920, videoHeight: 1080, audioTracks: tracks });
  v.dispatchEvent(new FakeEvent("loadedmetadata"));
  v.dispatchEvent(new FakeEvent("playing"));
  assert.deepEqual(tracks.map(t => t.enabled), [false, true]);
  assert.deepEqual([measured, choices], [1, 0]);
  player.close();
});
