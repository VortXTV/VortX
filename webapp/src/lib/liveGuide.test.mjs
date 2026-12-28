import test from "node:test";
import assert from "node:assert/strict";
import { existsSync } from "node:fs";
import { registerHooks } from "node:module";
import { fileURLToPath } from "node:url";

registerHooks({
  resolve(specifier, context, next) {
    if (specifier.startsWith(".") && !/\.[a-z]+$/i.test(specifier) && context.parentURL) {
      const candidate = new URL(specifier + ".ts", context.parentURL);
      if (existsSync(fileURLToPath(candidate))) return { url: candidate.href, shortCircuit: true };
    }
    return next(specifier, context);
  },
});

const guide = await import("./liveGuide.ts");
const {
  LIVE_TYPES, isLiveType, channelKey, channelsFrom, programmes, guideWindow, shiftedWindow, cells, segments, marks, metaUrl,
  LiveLibraryPolicy, LiveChannelNumbers, LiveNumberEntry, LiveReminderPolicy, LivePrefs,
} = guide;

const MINUTE = 60_000;
const NOW = 1_800_000_000_000;
const channel = (id, name, type = "tv", addonBase = "https://a.example/manifest.json") => ({ id, type, name, addonBase });

test("restart needs an exact programme and the current provider's DVR range", () => {
  const slot = { id: "ev", title: "News", start: NOW, end: NOW + 60 * MINUTE };
  const next = { ...slot, id: "next", start: slot.end, end: slot.end + MINUTE };
  const now = NOW + 10 * MINUTE;
  const pick = (list, time = now) => guide.restartProgramme(list, "station", time);
  assert.equal(pick([slot, next]), slot);
  assert.equal(pick(programmes([
    { id: "one", title: "News", released: "2027-01-15T13:30:00+05:30" },
    { id: "two", title: "Sport", released: "2027-01-15T09:00:00Z" },
  ]))?.start, NOW, "offsets are parsed as absolute instants");
  assert.equal(pick([slot]), undefined);
  assert.equal(pick([slot, next, slot]), undefined);
  assert.equal(pick([{...slot, id:"station"}, next]), undefined);
  assert.equal(pick([slot, next], slot.end), undefined);
  const seek = (from, to, at = now) => guide.restartOffset(slot, from, to, at);
  assert.equal(seek(NOW - MINUTE, now - 5000), 60);
  assert.equal(seek(NOW, now - 30000), 0);
  assert.equal(seek(NOW + 1, now), undefined);
  assert.equal(seek(NOW, now + 1), undefined);
  assert.equal(seek(NOW, now - 30001), undefined);
  assert.equal(seek(NOW, slot.end, slot.end), undefined);
  assert.equal(seek(NOW, NaN), undefined);
});

test("DVR requires a continuous live clock, keeps the media offset and rejects a stale click", () => {
  const slot = { id: "ev", title: "News", start: NOW, end: NOW + 60 * MINUTE };
  const now = NOW + 600_000;
  const fragments = [
    { start: 111, duration: 300, cc: 1, programDateTime: NOW - 10_000 },
    { start: 411, duration: 300, cc: 1, programDateTime: NOW + 290_000 },
  ];
  const video = { readyState: 4, currentTime: 704, seekable: { length: 1, start: () => 111, end: () => 711 } };
  const hls = { latestLevelDetails: { live: true, fragments }, liveSyncPosition: 705 };
  const read = () => guide.liveDVR(video, hls, slot, now);
  assert.deepEqual(read(), { restart: 121, live: 705 });
  video.remote = { state: "connecting" };
  assert.equal(read(), undefined, "do not seek while a receiver is taking playback");
  video.remote = { state: "disconnected" };
  video.webkitCurrentPlaybackTargetIsWireless = true;
  assert.equal(read(), undefined);
  video.webkitCurrentPlaybackTargetIsWireless = false;
  fragments[0].cc = 0;
  assert.equal(read(), undefined);
  fragments[0].cc = 1;
  fragments[0].encrypted = true;
  assert.equal(read(), undefined);
  fragments[0].encrypted = false;
  hls.latestLevelDetails.live = false;
  assert.equal(read(), undefined);
  hls.latestLevelDetails.live = true;
  video.seekable.start = () => 135;
  assert.deepEqual(read(), { restart: undefined, live: 705 });
  video.seekable.length = 2;
  assert.equal(read(), undefined);
  video.seekable.length = 1;
  video.duration = Infinity;
  video.getStartDate = () => new Date(NOW - 121_000);
  assert.deepEqual(guide.liveDVR(video, null, slot, now), { restart: undefined, live: 708 });
  video.getStartDate = () => new Date(NaN);
  assert.equal(guide.liveDVR(video, null, slot, now), undefined);
});

class MemoryStorage {
  constructor() { this.values = new Map(); }
  getItem(key) { return this.values.has(key) ? this.values.get(key) : null; }
  setItem(key, value) { this.values.set(key, String(value)); }
  removeItem(key) { this.values.delete(key); }
}

test("live types match Apple and Android, exact tokens only", () => {
  for (const type of ["tv", "channel", "channels", "events", "event", "sport", "sports", "live", "linear", "iptv"]) {
    assert.ok(LIVE_TYPES.has(type), type);
  }
  assert.equal(isLiveType("Sports"), true);
  assert.equal(isLiveType("tvshow"), false);
  assert.equal(isLiveType("movie"), false);
});

test("channels are unique within each provider, in catalog order, logo before poster", () => {
  const list = channelsFrom([
    { addonBase: "https://a.example/manifest.json", items: [
      { id: "1", type: "tv", name: "One", logo: "https://a.example/1.png", poster: "https://a.example/p1.png" },
      { id: "2", type: "tv", name: "Two", poster: "https://a.example/p2.png" },
    ] },
    { addonBase: "https://a.example/manifest.json", items: [{ id: "1", type: "tv", name: "Same provider" }] },
    { addonBase: "https://b.example/manifest.json", items: [
      { id: "1", type: "tv", name: "One again" },
      { id: "1", type: "channel", name: "Other one" },
    ] },
  ]);
  assert.deepEqual(list.map((c) => `${channelKey(c.type, c.id)} ${c.name}`), ["tv|1 One", "tv|2 Two", "tv|1 One again", "channel|1 Other one"]);
  assert.equal(list[0].logo, "https://a.example/1.png");
  assert.equal(list[1].logo, "https://a.example/p2.png");
  assert.equal(list[2].addonBase, "https://b.example/manifest.json");
});

test("programmes come from meta videos in start order, each ending where the next begins", () => {
  const list = programmes([
    { id: "b", title: "Later", released: "2027-01-15T09:00:00Z" },
    { id: "a", name: "  Morning  ", released: "2027-01-15T08:00:00.000Z", overview: "News" },
    { id: "x", title: "No time" },
    { id: "c", title: "", released: "2027-01-15T10:30:00+01:00" },
  ]);
  assert.deepEqual(list.map((p) => p.title), ["Morning", "Later", "Programme"]);
  assert.equal(list[0].overview, "News");
  assert.equal(list[0].end, Date.parse("2027-01-15T09:00:00Z"));
  assert.equal(list[1].end, Date.parse("2027-01-15T09:30:00Z"));
  assert.equal(list[2].end - list[2].start, 60 * MINUTE, "the last runs an hour");
  assert.deepEqual(programmes(undefined), []);
});

test("partial guide data keeps valid boundaries and stable fallback labels", () => {
  const rows = programmes([
    null, {}, { released: 123 }, { id: "bad", released: "not a date" },
    { id: "later", released: "2027-01-15T08:45:00Z", title: 42, name: " News ", overview: {} },
    { id: "first", released: "2027-01-15T08:00:00Z", title: "Opening" },
    { id: false, released: "2027-01-15T13:30:00+05:30", title: [], name: null },
    { id: "last", released: "2027-01-15T08:45:00.000Z", title: "End" },
  ]);
  assert.deepEqual(rows.map(p => [p.id, p.title]), [
    ["first", "Opening"], ["p1", "Programme"], ["later", "News"], ["last", "End"],
  ]);
  assert.ok(rows.every(p => p.overview === undefined));
  assert.deepEqual(rows.map(p => (p.end - NOW) / MINUTE), [45, 45, 105, 105]);
  assert.equal(guide.restartProgramme(rows, "channel", NOW), undefined);
  assert.deepEqual(programmes([{ released: "broken" }, null]), []);
});

test("large tied guide rows share the next distinct start without copying every suffix", () => {
  let copied = 0;
  class Schedule extends Array {
    slice(...range) {
      const result = super.slice(...range);
      copied += result.length;
      return result;
    }
  }
  const count = 2048;
  const videos = new Schedule();
  for (let i = 0; i < count; ++i) {
    videos.push({ id: "end" + i, released: "2027-01-15T08:45:00Z" });
    videos.push({ id: "start" + i, released: i % 2 ? "2027-01-15T13:30:00+05:30" : "2027-01-15T08:00:00Z" });
  }
  const rows = programmes(videos);
  assert.equal(rows.length, count * 2);
  assert.ok(rows.every((p, i) => i < count
    ? p.id === "start" + i && p.start === NOW && p.end === NOW + 45 * MINUTE
    : p.id === "end" + (i - count) && p.start === NOW + 45 * MINUTE && p.end === NOW + 105 * MINUTE));
  assert.equal(videos[0].id, "end0");
  assert.ok(copied <= videos.length, `copied ${copied} programme entries for ${videos.length} inputs`);
});

test("the window starts on the half hour and pages by half hours", () => {
  const now = Date.parse("2027-01-15T08:47:12Z");
  const window = guideWindow(now, 2);
  assert.equal(window.start, Date.parse("2027-01-15T08:30:00Z"));
  assert.equal(window.end, Date.parse("2027-01-15T10:30:00Z"));
  assert.deepEqual(shiftedWindow(window, 3), { start: window.start + 90 * MINUTE, end: window.end + 90 * MINUTE });
  assert.deepEqual(marks(window).map((t) => new Date(t).toISOString().slice(11, 16)), ["08:30", "09:00", "09:30", "10:00"]);
});

test("cells are clipped to the window, laid out per minute, and slivers dropped", () => {
  const window = { start: 0, end: 120 * MINUTE };
  const list = [
    { id: "a", title: "Before", start: -30 * MINUTE, end: 15 * MINUTE },
    { id: "b", title: "Sliver", start: 15 * MINUTE, end: 16 * MINUTE },
    { id: "c", title: "Main", start: 16 * MINUTE, end: 90 * MINUTE },
    { id: "d", title: "After", start: 200 * MINUTE, end: 260 * MINUTE },
  ];
  const laid = cells(list, window, 2, 4);
  assert.deepEqual(laid.map((c) => [c.programme.id, c.x, c.width]), [["a", 0, 30], ["c", 32, 148]]);
  const segs = segments(laid);
  assert.deepEqual(segs.map((s) => s.kind === "gap" ? `gap ${s.width}` : `cell ${s.cell.programme.id}`), ["cell a", "gap 2", "cell c"]);
});

test("the meta address sits beside the manifest and keeps : and @ readable", () => {
  assert.equal(metaUrl(channel("iptv:abc@1 2/3", "X")), "https://a.example/meta/tv/iptv:abc@1%202%2F3.json");
  assert.equal(metaUrl(channel("1", "X", "tv", "https://a.example/addon")), null);
});

test("favourites keep their order, toggle off and stay bounded", () => {
  const favourites = LiveLibraryPolicy.toggled("tv|2", LiveLibraryPolicy.toggled("tv|1", []));
  assert.deepEqual(favourites, ["tv|1", "tv|2"]);
  assert.deepEqual(LiveLibraryPolicy.toggled("tv|1", favourites), ["tv|2"]);
  const full = Array.from({ length: LiveLibraryPolicy.FAVOURITE_LIMIT }, (_, i) => `tv|${i}`);
  const overflow = LiveLibraryPolicy.toggled("tv|new", full);
  assert.equal(overflow.length, LiveLibraryPolicy.FAVOURITE_LIMIT);
  assert.equal(overflow.at(-1), "tv|new");
  assert.equal(overflow[0], "tv|1");
});

test("recents keep the last ten and the previous channel flips", () => {
  let recents = [];
  for (let i = 1; i <= 12; i += 1) recents = LiveLibraryPolicy.opened(`tv|${i}`, recents);
  assert.equal(recents.length, 10);
  assert.equal(recents[0], "tv|12");
  assert.equal(recents.at(-1), "tv|3");
  recents = LiveLibraryPolicy.opened("tv|5", recents);
  assert.equal(recents[0], "tv|5");
  assert.equal(recents.filter((k) => k === "tv|5").length, 1);
  assert.equal(LiveLibraryPolicy.previous(recents), "tv|12");
  assert.equal(LiveLibraryPolicy.previous(["tv|1"]), null);
  let flip = ["tv|a", "tv|b"];
  flip = LiveLibraryPolicy.opened(LiveLibraryPolicy.previous(flip), flip);
  assert.deepEqual(flip, ["tv|b", "tv|a"]);
  const channels = [channel("1", "One"), channel("2", "Two"), channel("3", "Three")];
  assert.deepEqual(LiveLibraryPolicy.channels(["tv|3", "tv|gone", "tv|1"], channels).map((c) => c.name), ["Three", "One"]);
});

test("channel numbers are list positions and typing is ready as soon as it can be", () => {
  const channels = Array.from({ length: 25 }, (_, i) => channel(String(i + 1), `Channel ${i + 1}`));
  const numbers = LiveChannelNumbers.numbers(channels);
  assert.equal(numbers.get("tv|1"), 1);
  assert.equal(numbers.get("tv|25"), 25);
  assert.equal(LiveChannelNumbers.channel(7, channels)?.name, "Channel 7");
  assert.equal(LiveChannelNumbers.channel(0, channels), null);
  assert.equal(LiveChannelNumbers.channel(26, channels), null);

  let { entry, ready } = LiveNumberEntry.type(LiveNumberEntry.empty, 2, NOW, 25);
  assert.equal(ready, null, "a 2 waits because 20 to 25 could follow");
  assert.equal(entry.digits, "2");
  assert.equal(LiveNumberEntry.type(entry, 1, NOW + 400, 25).ready, 21);
  assert.equal(LiveNumberEntry.type(LiveNumberEntry.empty, 3, NOW, 25).ready, 3);
  const twenty = LiveNumberEntry.type(LiveNumberEntry.empty, 2, NOW, 20);
  assert.equal(twenty.ready, null, "with exactly 20 channels a 2 waits, because 20 is still a channel");
  assert.equal(LiveNumberEntry.type(twenty.entry, 0, NOW + 400, 20).ready, 20, "and the 0 that makes 20 is ready at once");
  assert.equal(LiveNumberEntry.type(LiveNumberEntry.empty, 3, NOW, 20).ready, 3);

  entry = LiveNumberEntry.type(LiveNumberEntry.empty, 1, NOW, 250).entry;
  assert.equal(LiveNumberEntry.isDue(entry, NOW + 1_000), false);
  assert.equal(LiveNumberEntry.isDue(entry, NOW + LiveNumberEntry.TIMEOUT_MS), true);
  entry = LiveNumberEntry.type(entry, 4, NOW + 1_000, 250).entry;
  assert.equal(LiveNumberEntry.isDue(entry, NOW + 1_000 + LiveNumberEntry.TIMEOUT_MS - 100), false, "each digit restarts the pause");
  entry = LiveNumberEntry.deleteLast(entry);
  assert.equal(entry.digits, "1");
  assert.equal(LiveNumberEntry.number(entry), 1);
  entry = LiveNumberEntry.deleteLast(entry);
  assert.equal(entry.digits, "");
  assert.equal(LiveNumberEntry.number(entry), null);
  assert.equal(LiveNumberEntry.isDue(entry, NOW + 99_000), false);

  entry = LiveNumberEntry.type(LiveNumberEntry.empty, 0, NOW, 25).entry;
  assert.equal(entry.digits, "0", "a leading zero waits for the real number");
  assert.equal(LiveNumberEntry.type(entry, 5, NOW, 25).ready, 5);
  let long = LiveNumberEntry.empty;
  for (const digit of [1, 0, 0, 0]) long = LiveNumberEntry.type(long, digit, NOW, 99_999).entry;
  assert.equal(long.digits, "1000");
  const fifth = LiveNumberEntry.type(long, 1, NOW, 99_999);
  assert.equal(fifth.entry.digits, "1", "a fifth digit starts over");
  assert.equal(fifth.ready, null);
  assert.equal(LiveNumberEntry.type(LiveNumberEntry.empty, 12, NOW, 25).entry.digits, "", "only single digits count");
});

test("reminders sort, toggle, fall due and stay bounded", () => {
  const reminder = (key, startMinutes, title = "Show", length = 60) =>
    ({ channelKey: key, channelName: "One", title, start: NOW + startMinutes * MINUTE, end: NOW + (startMinutes + length) * MINUTE });
  const soon = reminder("tv|1", 30, "Soon");
  const later = reminder("tv|2", 90, "Later");
  const list = LiveReminderPolicy.toggled(soon, LiveReminderPolicy.toggled(later, [], NOW), NOW);
  assert.deepEqual(list.map((r) => r.title), ["Soon", "Later"]);
  assert.deepEqual(LiveReminderPolicy.toggled(reminder("tv|1", 30, "Renamed"), list, NOW).map((r) => r.title), ["Later"]);
  assert.equal(LiveReminderPolicy.id(soon), "tv|1@1800001800");

  assert.equal(LiveReminderPolicy.canRemind({ start: NOW + MINUTE }, NOW), true);
  assert.equal(LiveReminderPolicy.canRemind({ start: NOW + MINUTE }, NOW + MINUTE), false);

  const lead = LiveReminderPolicy.LEAD_TIME_MS;
  assert.deepEqual(LiveReminderPolicy.due(list, NOW + 30 * MINUTE - lead - 1), []);
  assert.deepEqual(LiveReminderPolicy.due(list, NOW + 30 * MINUTE - lead).map((r) => r.title), ["Soon"]);
  assert.deepEqual(LiveReminderPolicy.due(list, NOW + 87 * MINUTE).map((r) => r.title), ["Soon"]);
  assert.deepEqual(LiveReminderPolicy.due(list, NOW + 90 * MINUTE).map((r) => r.title), ["Later"]);
  assert.deepEqual(LiveReminderPolicy.due(list, NOW + 90 * MINUTE - lead).map((r) => r.title), ["Soon", "Later"]);
  assert.equal(LiveReminderPolicy.nextWake(list, NOW), NOW + 30 * MINUTE - lead);
  assert.equal(LiveReminderPolicy.nextWake(list, NOW + 30 * MINUTE), NOW + 90 * MINUTE - lead);
  assert.deepEqual(LiveReminderPolicy.pruned(list, NOW + 91 * MINUTE).map((r) => r.title), ["Later"]);

  let many = [];
  for (let i = 0; i < LiveReminderPolicy.LIMIT + 5; i += 1) many = LiveReminderPolicy.toggled(reminder(`tv|${i}`, 10 + i), many, NOW);
  assert.equal(many.length, LiveReminderPolicy.LIMIT);
  assert.equal(many[0].channelKey, "tv|0");

  const stored = JSON.parse(LiveReminderPolicy.encode([soon]))[0];
  assert.deepEqual(stored, { channel: "tv|1", channelName: "One", title: "Soon", start: 1_800_001_800, end: 1_800_005_400 });
  assert.deepEqual(LiveReminderPolicy.decode(LiveReminderPolicy.encode([soon])), [soon]);
  assert.deepEqual(LiveReminderPolicy.decode("nope"), []);
  assert.deepEqual(LiveReminderPolicy.decode(null), []);
  assert.deepEqual(LiveReminderPolicy.decode('[{"channel":"tv|9"},null,{"channel":"tv|8","channelName":"Eight","title":"Film","start":1800000600,"end":1800004200}]'),
    [{ channelKey: "tv|8", channelName: "Eight", title: "Film", start: 1_800_000_600_000, end: 1_800_004_200_000 }]);
});

test("only a unique attributed programme can follow a guide edit", () => {
  const station = channelsFrom([{ addonBase: "https://a.example/manifest.json", items: [channel("news", "News")] }])[0];
  const other = channelsFrom([{ addonBase: "https://b.example/manifest.json", items: [channel("news", "News")] }])[0];
  const event = "private-provider-event";
  const video = (minute, id = event, title = "News") => ({ id, title,
    released: minute < 0 ? "undated" : new Date(NOW + minute * MINUTE).toISOString() });
  const listing = (rows, provider = station) => programmes(rows, provider);
  const at = (released, id = "event") => ({ id, title: "News", released });
  assert.ok(listing([at("2028-02-29T00:00:00.000+05:30")])[0].occurrence);
  for (const date of ["2027-02-29T12:00:00Z", "2028-02-30T07:00:00+01:00", "2027-04-31T10:00:00Z"]) {
    assert.ok(listing([at(date)]).every(row => !row.occurrence), "normalized dates are not reminder evidence");
  }
  const boundary = listing([at("2027-02-28T12:00:00Z"), at("2027-02-29T00:00:00Z", "next")]);
  assert.ok(boundary.length === 1 || !boundary[0].occurrence, "invalid following slots cannot move the end");
  const original = listing([video(10)])[0];
  const first = LiveReminderPolicy.forProgramme(station, original, []);
  assert.match(first.event, /^[0-9a-f]{64}$/);
  assert.deepEqual(LiveReminderPolicy.reconciled([first], station, listing([video(1450)]), first.end), [],
    "a warm store cannot revive an expired reminder when the provider recycles its ID");
  assert.equal(programmes([video(10)])[0].occurrence, undefined);
  assert.equal(LiveReminderPolicy.forProgramme(other, original, []), undefined);
  for (const rows of [[video(10), video(-1)], [video(10), video(40)], [video(10), video(10, "second")],
    [video(10, station.id)], [video(10, " null ")], [video(10, "NULL")], [video(10, 2)], [video(10, "")]]) {
    assert.ok(listing(rows).every(row => row.occurrence === undefined));
  }
  const storage = new MemoryStorage(), live = new LivePrefs(storage, "A", NOW);
  const binding = live.reminderBinding;
  live.toggleReminder(first, NOW);
  for (let n = 20; n < 120; n++) {
    const rows = listing([video(10, "different"), video(n)]);
    live.reconcile(station, rows, binding, NOW);
    assert.equal(live.reminders.length, 1);
    assert.equal(LiveReminderPolicy.id(live.reminders[0]), LiveReminderPolicy.id(first));
    assert.equal(live.reminders[0].start, rows[1].start);
    assert.equal(live.reminders[0].end, rows[1].end);
  }
  const [moved] = live.reminders;
  assert.deepEqual(live.dueReminders(original.start), []);
  assert.deepEqual(live.dueReminders(moved.start), [moved]);
  const raw = storage.values.get("vortx.live.reminders.A");
  assert.doesNotMatch(raw, /private-provider-event|manifest|a\.example/);
  assert.deepEqual(LiveReminderPolicy.decode(raw), [moved]);
  assert.deepEqual(LiveReminderPolicy.decode(raw.replace(moved.event, "bad")), []);
  const legacy = { channelKey: station.legacyKey, channelName: "One", title: "Old", start: first.start, end: first.end };
  assert.deepEqual(LiveReminderPolicy.reconciled([legacy, moved], station, [original], NOW), [legacy, moved]);
  assert.equal(LiveReminderPolicy.forProgramme(station, original, [legacy]).event, undefined);
  const timeOnly = { ...legacy, channelKey: station.stationKey, start: moved.start, end: moved.end };
  assert.deepEqual(LiveReminderPolicy.toggled(timeOnly, [moved], NOW), []);
  assert.deepEqual(LiveReminderPolicy.toggled(moved, [timeOnly], NOW), []);
  assert.equal(LiveReminderPolicy.forProgramme(station, listing([video(119, "another")])[0], [moved]), undefined);
  for (const rows of [listing([video(45, event, "Recycled")]), listing([video(50), video(70)]),
    listing([video(65), video(-1)]), listing([video(40)], other), []]) {
    live.reconcile(station, rows, binding, NOW);
    assert.deepEqual(live.reminders, [moved]);
  }
  assert.equal(live.watchReminder(first, () => "stale"), null);
  live.dismissReminder(first);
  assert.deepEqual(live.reminders, [moved]);
  assert.deepEqual(LiveReminderPolicy.reconciled([first, moved], station, listing([video(70)]), NOW), [first, moved]);
  live.bind("B", NOW);
  live.bind("A", NOW);
  live.reconcile(station, listing([video(40)]), binding, NOW);
  assert.deepEqual(live.reminders, [moved], "old responses are retired on a round trip through another profile");
  live.dismissReminder(moved);
  live.reconcile(station, listing([video(45)]), live.reminderBinding, NOW);
  assert.deepEqual(live.reminders, []);
});

test("a late guide response cannot restore a reminder another tab dismissed or overwrite its replacement", () => {
  const station = channelsFrom([{ addonBase: "https://a.example/manifest.json", items: [channel("news", "News")] }])[0];
  const slot = (minute, id = "first") => programmes([{ id, title: "News",
    released: new Date(NOW + minute * MINUTE).toISOString() }], station)[0];
  const key = "vortx.live.reminders.A";
  for (const replace of [false, true]) {
    const storage = new MemoryStorage(), firstTab = new LivePrefs(storage, "A", NOW);
    const original = LiveReminderPolicy.forProgramme(station, slot(15), []);
    firstTab.toggleReminder(original, NOW);
    const pending = firstTab.reminderBinding;
    const secondTab = new LivePrefs(storage, "A", NOW);
    secondTab.dismissReminder(secondTab.reminders[0]);
    if (replace) secondTab.toggleReminder(LiveReminderPolicy.forProgramme(station, slot(45, "new"), []), NOW);
    const expected = storage.getItem(key);
    firstTab.reconcile(station, [slot(30)], pending, NOW);
    assert.equal(storage.getItem(key), expected);
    assert.deepEqual(firstTab.reminders, secondTab.reminders);
    assert.notEqual(firstTab.reminderBinding, pending);
    firstTab.reconcile(station, [slot(60, "new")], pending, NOW);
    assert.equal(storage.getItem(key), expected, "an older response cannot edit the new selection");
  }
});

test("the store keeps each profile's channels under its own keys", () => {
  const storage = new MemoryStorage();
  const prefs = new LivePrefs(storage, "A", NOW);
  let changes = 0;
  const stop = prefs.subscribe(() => { changes += 1; });
  prefs.toggleFavourite("tv|1");
  prefs.recordOpened("tv|1");
  prefs.recordOpened("tv|2");
  prefs.recordOpened("tv|2");
  assert.equal(changes, 3, "opening the channel already first changes nothing");
  assert.equal(prefs.isFavourite("tv|1"), true);
  assert.equal(prefs.previousKey, "tv|1");
  assert.deepEqual([...storage.values.keys()].sort(), ["vortx.live.favorites.A", "vortx.live.recents.A"]);
  assert.equal(storage.values.get("vortx.live.recents.A"), '["tv|2","tv|1"]');

  prefs.bind("B", NOW);
  assert.deepEqual(prefs.favourites, []);
  assert.deepEqual(prefs.recents, []);
  assert.equal(prefs.previousKey, null);
  prefs.recordOpened("tv|9");
  prefs.bind("A", NOW);
  assert.deepEqual(prefs.recents, ["tv|2", "tv|1"]);
  assert.equal(prefs.isFavourite("tv|1"), true);

  const reminder = { channelKey: "tv|1", channelName: "One", title: "News", start: NOW + 10 * MINUTE, end: NOW + 70 * MINUTE };
  prefs.toggleReminder(reminder, NOW);
  assert.equal(prefs.hasReminder("tv|1", reminder.start), true);
  assert.ok(storage.values.get("vortx.live.reminders.A"));
  assert.deepEqual(prefs.dueReminders(NOW + 10 * MINUTE - LiveReminderPolicy.LEAD_TIME_MS), [reminder]);
  prefs.dismissReminder(reminder);
  assert.deepEqual(prefs.reminders, []);
  assert.equal(storage.values.has("vortx.live.reminders.A"), false, "an empty list leaves no key behind");

  storage.values.set("vortx.live.reminders.A", LiveReminderPolicy.encode([reminder]));
  assert.deepEqual(new LivePrefs(storage, "A", NOW + 71 * MINUTE).reminders, [], "a finished programme's reminder is dropped on load");
  assert.equal(storage.values.has("vortx.live.reminders.A"), false);
  storage.values.set("vortx.live.favorites.A", "{broken");
  assert.deepEqual(new LivePrefs(storage, "A", NOW).favourites, []);
  stop();
  prefs.toggleFavourite("tv|3");
  assert.equal(changes, 8, "no calls after unsubscribing (three edits, two profile switches, a recent, a reminder set and dismissed)");
});

test("taking out the last favourite or the last reminder leaves no key behind", () => {
  const storage = new MemoryStorage();
  const prefs = new LivePrefs(storage, "A", NOW);
  prefs.toggleFavourite("tv|1");
  assert.equal(storage.values.get("vortx.live.favorites.A"), '["tv|1"]');
  prefs.toggleFavourite("tv|1");
  assert.deepEqual(prefs.favourites, []);
  assert.equal(storage.values.has("vortx.live.favorites.A"), false);
  const reminder = { channelKey: "tv|1", channelName: "One", title: "News", start: NOW + 10 * MINUTE, end: NOW + 70 * MINUTE };
  prefs.toggleReminder(reminder, NOW);
  prefs.toggleReminder(reminder, NOW);
  assert.equal(storage.values.has("vortx.live.reminders.A"), false, "toggling the last reminder off leaves no key");
});

test("a reminder's Watch opens the channel first and only then uses the reminder up", () => {
  const storage = new MemoryStorage();
  const prefs = new LivePrefs(storage, "A", NOW);
  const reminder = { channelKey: "tv|1", channelName: "One", title: "News", start: NOW + 10 * MINUTE, end: NOW + 70 * MINUTE };
  prefs.toggleReminder(reminder, NOW);
  assert.equal(prefs.watchReminder(reminder, () => undefined), null, "a channel that is not listed right now opens nothing");
  assert.equal(prefs.hasReminder("tv|1", reminder.start), true, "and the reminder is kept");
  const one = channel("1", "One");
  assert.equal(prefs.watchReminder(reminder, (key) => (key === "tv|1" ? one : undefined)), one, "a listed channel opens");
  assert.equal(prefs.hasReminder("tv|1", reminder.start), false, "and the reminder is done");
  assert.equal(storage.values.has("vortx.live.reminders.A"), false);
});

test("a storage that throws (private mode, full quota) never breaks Live TV", () => {
  const broken = { getItem() { throw new Error("denied"); }, setItem() { throw new Error("full"); }, removeItem() { throw new Error("denied"); } };
  const prefs = new LivePrefs(broken, "A", NOW);
  prefs.toggleFavourite("tv|1");
  assert.equal(prefs.isFavourite("tv|1"), true, "kept for this visit");
});

test("overlapping station keys are opaque, stay with providers, and leave old ambiguous history unresolved", () => {
  const a = { addonBase:"https://a.invalid/private-a/manifest.json", items:[{ type:"tv", id:"same", name:"A" }] };
  const b = { addonBase:"https://b.invalid/private-b/manifest.json", items:[{ type:"tv", id:"same", name:"B" }] };
  const list = channelsFrom([a, b, a]);
  const keys = list.map(guide.keyOf);
  assert.equal(new Set(keys).size, 2);
  assert.equal(keys.every(key => /^station\.[a-f0-9]{64}$/.test(key)), true);
  assert.equal(LiveChannelNumbers.numbers(list).get(keys[1]), 2);
  assert.deepEqual(LiveLibraryPolicy.channels(["tv|same"], list), []);
  const prefs = new LivePrefs(new MemoryStorage(), "A", NOW);
  prefs.toggleFavourite("tv|same");
  prefs.toggleFavourite(keys[1]);
  const [only] = channelsFrom([b]);
  prefs.toggleFavourite(only.stationKey, only.legacyKey);
  assert.deepEqual(prefs.favourites, [], "removing the single visible favourite clears both aliases");
  assert.deepEqual(LiveLibraryPolicy.channels(["tv|same"], channelsFrom([b])).map(x=>x.name), ["B"]);
  assert.deepEqual(LiveLibraryPolicy.channels(keys, channelsFrom([b,a])).map(x=>x.name), ["A","B"]);
  assert.deepEqual(LiveLibraryPolicy.channels([keys[1]], channelsFrom([a])), []);
});

test("channel numbers survive refreshes, mixed providers, missing favourites and sparse remote digits", () => {
  const storage = new MemoryStorage(), live = new LivePrefs(storage, "viewer", NOW);
  const rows = channelsFrom([
    { addonBase: "https://a.example/private-feed/manifest.json", items: [
      { ...channel("private-station", "Viewer Name"), channelNumber: "abc123" },
      { ...channel("other", "Other"), channelNumber: 0 },
    ] },
    { addonBase: "https://b.example/manifest.json", items: [
      { ...channel("other", "Three"), "tvg-chno": "0701" },
    ] },
  ]);
  const [a,b,c] = rows;
  const first = live.numbering(rows, live.reminderBinding);
  assert.equal(first.byKey.get(a.stationKey), 1);
  assert.equal(first.byKey.get(b.stationKey), 2);
  assert.equal(first.byNumber.get(701), c);
  assert.doesNotMatch(JSON.stringify([...storage.values]), /private-|Viewer Name|example/);
  let typed = LiveNumberEntry.empty;
  for (const digit of [0, 7, 0, 1]) {
    const step = LiveNumberEntry.type(typed, digit, NOW, 3, first.prefixes);
    assert.equal(step.ready, digit === 1 ? 701 : null);
    typed = step.entry;
  }
  live.toggleFavourite(b.stationKey);
  const fresh = channelsFrom([{ addonBase: c.addonBase, items: [channel("new", "New")] }])[0];
  assert.equal(live.numbering([a, fresh], live.reminderBinding).byNumber.has(2), false);
  const again = new LivePrefs(storage, "viewer", NOW);
  const old = again.reminderBinding;
  assert.deepEqual(again.numbering([...rows].reverse(), old).byKey, first.byKey);
  again.bind("other", NOW);
  assert.equal(again.numbering(rows, old).byKey.size, 0);
  assert.equal(again.numbering([b, a], again.reminderBinding).byNumber.get(1), b);
  const duplicate = channelsFrom([{ addonBase: "https://duplicate.example/manifest.json", items: [
    { ...channel("other", "Fourth"), channelNumber: 701 },
  ] }])[0];
  const clash = live.numbering([duplicate, c, duplicate], live.reminderBinding);
  assert.ok(clash.conflict);
  assert.equal(clash.byNumber.has(701), false);
  assert.equal(clash.byNumber.size, 2);
  assert.equal(new Set(clash.byKey.values()).size, 2);
  const disagreements = channelsFrom([{ addonBase: c.addonBase, items: [
    { ...channel("other", "Three"), channelNumber: 701 },
    { ...channel("other", "Three"), channelNumber: 702 },
  ] }]);
  const uncertain = live.numbering(disagreements, live.reminderBinding);
  assert.ok(uncertain.conflict && !uncertain.byNumber.has(701) && !uncertain.byNumber.has(702));
});

test("5,000 unlocked shortcuts stay fixed for 100 reordered guides", () => {
  const storage = new MemoryStorage(), live = new LivePrefs(storage, "viewer", NOW);
  const stations = channelsFrom([{ addonBase: "https://a.example/manifest.json",
    items: Array.from({ length: 5000 }, (_, i) => channel("station" + i, "Station " + i)) }]);
  const first = live.numbering(stations, live.reminderBinding);
  assert.equal(first.byKey.size, 5000);
  for (let i = 1; i <= 100; i++) {
    const shifted = stations.slice(i).concat(stations.slice(0, i));
    const table = live.numbering(shifted, live.reminderBinding);
    assert.deepEqual(table.byKey, first.byKey);
    assert.equal(table.byNumber.get(i), stations[i - 1]);
  }
});
