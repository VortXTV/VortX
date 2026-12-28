import test from "node:test";
import assert from "node:assert/strict";
import { registerHooks } from "node:module";
registerHooks({ resolve(specifier, context, next) {
  if (specifier.startsWith(".") && !/\.[a-z]+$/i.test(specifier) && context.parentURL)
    return { url: new URL(specifier + ".ts", context.parentURL).href, shortCircuit: true };
  return next(specifier, context);
} });
const { agendaDay, agendaEvents, eventLabel, AgendaMemory } = await import("./liveAgenda.ts");
const { programmes, forgetLiveProfile, purgeAllLiveMemory } = await import("./liveGuide.ts");
const start = new Date(2027, 0, 15, 10).getTime(), day = agendaDay(start);
const show = (title, n = 0, extra = {}) => ({ title, id: title, released: new Date(start + n * 60000).toISOString(), ...extra });
function station(name, list) {
  return { key: name, label: name, channel: { name, eventChannel: true, stationKey: name },
    listing: () => ({ list, at: start, stationVerified: true, eventChannel: false }) };
}

test("local agenda days are calendar days across both DST boundaries", () => {
  const zone = process.env.TZ;
  try {
    process.env.TZ = "America/New_York";
    for (const [month, date, hours] of [[2, 14, 23], [10, 7, 25]]) {
      const day = agendaDay(new Date(2027, month, date, 8).getTime());
      assert.equal(day.end - day.start, hours * 3600000);
      assert.equal(agendaDay(day.start, 1).start, day.end);
      assert.equal(agendaDay(day.end, -1).start, day.start);
    }
  } finally {
    if (zone) process.env.TZ = zone; else delete process.env.TZ;
  }
});

test("only exact fixtures at the same instant share a card, with no title guesses promoted to team or league facts", () => {
  const list = ["Green v Gold", "Green vs. Gold", "Green v Gold U19", "Gold v Green", "Green v Gold",
    "Championship", "Championship", "Green v Gold", "Green v Gold", "Football News"];
  const sources = list.map((title, i) => station("channel" + i, programmes([show(title, i === 4 ? 1 : 0,
    i === 7 ? { league: "City Cup" } : i === 8 ? { league: "World Cup" } : {})])));
  const rows = agendaEvents(sources, day, start).events;
  assert.equal(rows.length, 8);
  assert.equal(rows[0].broadcasts.length, 2);
  assert.ok(rows[0].labels.every(row => row.fromTitle));
  assert.equal(rows.filter(row => row.title === "Championship").length, 2);
  assert.ok(!rows.some(row => /News/.test(row.title)));
  const tied = programmes([show("Green v Gold"), show("Green v Gold")]);
  assert.equal(agendaEvents([station("one", tied), sources[1]], day, start).events.length, 3);
});

test("scores, outcomes and addresses never become event or follow labels", () => {
  for (const text of ["3:2", "Blue 3-nil Red", "South two-nil North", "United 2 : one City", "South three to one North", "Blue 2 − 1 Gold", "Blue 3–0 Gold", "Blue won the cup", "Final score", "A 221/6", "Blue 2 Gold 1", "٢–١", "https://secret.invalid/path"]) {
    assert.notEqual(eventLabel(text), text);
    assert.doesNotMatch(eventLabel(text), /[\p{N}]|won|score|https/iu);
  }
  assert.equal(eventLabel("Round 3"), "Round 3");
  const list = programmes([show("Blue v Gold", 0, { teams: ["Blue 2-1", "Gold"], league: "https://secret.invalid" })]);
  assert.doesNotMatch(JSON.stringify(agendaEvents([station("one", list)], day, start).events[0].labels), /2-1|secret/);
});

test("a large schedule seeks straight to the requested day and caps simultaneous entries", t => {
  const size = 200000, row = { title: "Blue v Gold", event: true };
  let inspected = 0;
  const list = new Proxy({ length: size }, { get(target, k) {
    if (k === "length") return size;
    inspected++;
    const n = Number(k), at = start + (n - size + 2) * 3600000;
    return { ...row, id: k, start: at, end: at + 3600000 };
  } });
  const index = agendaEvents([station("test", list)], day, start);
  assert.ok(index.events.length > 0 && inspected < 70);
  const flood = Array.from({ length: 50000 }, (_, i) => ({ ...row, id: i, start, end: start + 60000, ambiguousStart: true }));
  const result = agendaEvents([station("big", flood)], day, start);
  assert.ok(result.truncated && result.events.length <= 4096);
  t.diagnostic("200k previews, " + inspected + " rows inspected. Simultaneous rows capped at " + result.events.length);
});

test("agenda follows are isolated by account, owner and profile binding, and follow Live purge rules", () => {
  const values = new Map();
  const storage = globalThis.localStorage = {
    get length() { return values.size; }, key: n => [...values.keys()][n],
    getItem: k => values.get(k) ?? null, setItem: (k, v) => values.set(k, v), removeItem: k => values.delete(k),
  };
  const id = "a".repeat(64);
  const viewer = { id: "one", account: "active", nativeScope: "", owner: true };
  const open = extra => new AgendaMemory(storage, { ...viewer, ...extra }, () => true);
  assert.ok(open().toggle(id));
  assert.equal(open().follows.has(id), true);
  for (const change of [{ account: "other" }, { owner: false }, { binding: "other" }, { id: "two" }])
    assert.equal(open(change).follows.has(id), false);
  assert.ok(open({ id: "two" }).toggle(id));
  const stale = open();
  forgetLiveProfile("one");
  assert.equal(stale.toggle("b".repeat(64)), false);
  assert.equal(values.size, 1);
  purgeAllLiveMemory();
  assert.equal(values.size, 0);
});

test("a general station admits direct matchup titles and explicit competitions while bulletins still veto them", () => {
  const source = station("general", programmes([
    show("Falcons vs Owls"), show("Evening session", 10, { league: "Spring Cup" }),
    show("Day two", 20, { competition: { name: "Open Championship" } }),
    show("News · Red v Blue", 30, { league: "City League" }),
    show("Blue vs Red", 40, { categories: ["News", "Sport"], competition: "Open" }),
    show("Preview", 50, { overview: "Falcons v Owls" }), show("Interview", 60, { league: "https://invalid.example" }),
  ]));
  source.channel.eventChannel = false;
  const events = agendaEvents([source], day, start).events;
  assert.deepEqual(events.map(row => row.title), ["Falcons vs Owls", "Evening session", "Day two"]);
  assert.equal(events[1].labels[0].name, "Spring Cup");
  assert.ok(events[0].labels.every(l => l.fromTitle));
});

test("masked titles with recycled programme IDs cannot inherit another fixture's correction", () => {
  const key = title => agendaEvents([station("one", programmes([show(title, 0, { id: "recycled" })]))], day, start).events[0].key;
  assert.notEqual(key("Lions 2–0 Owls"), key("Sharks 1–3 Falcons"));
});

test("placeholders and incomplete or contradictory participant metadata do not create follows or broadcast matches", () => {
  for (const [title, fields] of [
    ["TBD v TBC", {}], ["To be determined vs Falcons", {}],
    ["Evening game", { teams: ["Unknown", "Owls"] }],
    ["Blue v Red", { homeTeam: "Green" }],
    ["Blue v Red", { teams: ["Blue", "Red"], awayTeam: "Gold" }],
    ["Blue v Red", { teams: ["Owls", "Falcons"] }],
  ]) {
    const list = programmes([show(title, 0, fields)]);
    const { events } = agendaEvents([station("a", list), station("b", list)], day, start);
    assert.equal(events.length, 2, title);
    assert.ok(events.every(row => row.labels.length === 0));
  }
});
