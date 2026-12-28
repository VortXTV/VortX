import assert from "node:assert/strict";
import { test } from "node:test";
import { Storage } from "./auth-adoption.fixtures.mjs";

// This fixture has a readable station policy and no locked channels.
globalThis.localStorage = new Storage();

const time = Date.parse("2026-10-01T12:00:00Z");
const minute = 60000;
const rules = () => import("./liveRecordingRules.ts");
const { channelsFrom, programmes } = await import("./liveGuide.ts");
const channel = (id = "news") => channelsFrom([{ addonBase: "https://guide.example/private/manifest.json",
  items: [{ id, name: "Morning", type: "tv" }] }])[0];
function rows(station = channel(), extra = {}) {
  return programmes(Array.from({ length: 4 }, (_, n) => ({
    id: "private-id-" + n, seriesId: "private-show-id", title: "Café world",
    released: new Date(time + n * 30 * minute).toISOString(), ...(n === 0 ? extra : {}),
  })), station);
}
function make(ruleFor, kind = "once", opts = {}, show = rows()[0]) {
  return ruleFor(show, { kind, days: [new Date(time).getDay()], keyword: "Cafe", before: 2, after: 5, skipReruns: true, ...opts });
}

test("verified IDs, padding and station identity gate one-off, series, keyword and local weekday recordings", async () => {
  const { ruleFor, matches } = await rules();
  const [first, next, , last] = rows();
  const once = make(ruleFor), series = make(ruleFor, "series"), word = make(ruleFor, "keyword"), days = make(ruleFor, "days");
  for (const rule of [once, series, word, days]) {
    assert.ok(rule);
    assert.doesNotMatch(JSON.stringify(rule), /private|guide|https|cafe|world|news/i);
    assert.equal(matches(rule, first, time - 2 * minute), true);
    assert.equal(matches(rule, first, time - 2 * minute - 1), false);
    assert.equal(matches(rule, first, first.end + 5 * minute), false);
    assert.equal(matches(rule, rows(channel("other"))[0], time), false);
    assert.equal(matches(rule, rows(channel(), { isRepeat: true })[0], time), false);
    assert.equal(matches(rule, { ...first, ambiguousStart: true }, time), false);
    assert.equal(matches(rule, { ...first, occurrence: undefined }, time), false);
    assert.equal(matches(rule, last, last.start), false);
  }
  assert.equal(matches(once, next, next.start), false);
  assert.equal(matches(once, { ...first, start: time + 1000 }, time), false);
  assert.equal(matches(days, next, next.start), false);
  assert.equal(matches(series, next, next.start), true);
  assert.equal(matches(series, rows(channel(), { seriesId: "other" })[0], time), false);
  assert.equal(matches(word, next, next.start), true);
  assert.equal(matches(word, { ...first, title: "Cafeteria" }, time), false);
  assert.equal(matches(make(ruleFor, "series", { skipReruns: false }), rows(channel(), { rerun: true })[0], time), true);
  assert.equal(make(ruleFor, "series", {}, rows(channel(), { seriesId: undefined })[0]), undefined);
  assert.equal(make(ruleFor, "once", {}, last), undefined);
  for (const [kind, invalid] of [["days", { days: [] }], ["days", { days: [7] }], ["keyword", { keyword: "https://x.invalid" }],
    ["once", { after: 1 }], ["once", { before: -2 }], ["other", {}]]) assert.equal(make(ruleFor, kind, invalid), undefined);
});

test("conflicts retain the first choice, same programme coalesces and duplicate recordings stay skipped", async () => {
  const { ruleFor, overlaps, dueNow } = await rules();
  const [first, next] = rows();
  const once = make(ruleFor), other = make(ruleFor, "once", {}, rows(channel("other"))[0]);
  const later = make(ruleFor, "once", {}, next);
  assert.equal(overlaps(once, other), true);
  assert.equal(overlaps(once, later), true);
  assert.equal(overlaps(make(ruleFor, "once", { after: 0 }), make(ruleFor, "once", { before: 0 }, next)), false);
  assert.equal(dueNow([once, make(ruleFor, "series")], rows(), time, new Set()).show.occurrence.event, first.occurrence.event);
  assert.equal(dueNow([once], rows(), time, new Set([first.occurrence.event])), undefined);
  assert.equal(dueNow([other], rows(), time, new Set()), undefined);
  assert.equal(dueNow([once, later], rows(), next.start, new Set()).conflict, true);
});

test("catalogue, metadata, nested permissions, reruns and duplicate cards can withdraw recording",async()=>{
  const {recordingDenied} = await import("./liveGuide.ts");
  for(const row of [{canRecord:false},{allowRecording:false},{recordable:false},{behaviorHints:{allowTimeShift:false}},
    {drm:true},{isProtected:true},{encrypted:true},{rights:{recording:false}}, {recordingAllowed:"yes"}])
    assert.equal(recordingDenied(row),true);
  assert.equal(recordingDenied({recordable:true,behaviorHints:{isProtected:false}}),false);
  const original=channel();
  const duplicate=channelsFrom([{addonBase:original.addonBase,items:[{id:original.id,type:original.type,name:original.name,recordable:false}]}],[original]);
  assert.equal(duplicate[0].recordingDenied,true);
  const refused=rows(channel(),{recordable:false})[0];
  const {ruleFor}=await rules();
  assert.equal(make(ruleFor,"once",{},refused),undefined);
});

test("a provider-wide capture refusal survives ordinary stream grouping without blocking viewing",async t=>{
  const {fetchStreams}=await import("./addon.ts");
  const provider={manifest:{name:"Station",resources:["stream"]},transportUrl:"https://guide.example/manifest.json"};
  t.mock.method(globalThis,"fetch",async()=>Response.json({streams:[{url:"https://watch.example/news.m3u8"}],recordable:false}));
  const [result]=await fetchStreams([provider],"tv","news");
  assert.equal(result.streams.length,1);
  assert.equal(result.recordingBlocked,true);
});

test("a denied programme stays denied without an ID, title, occurrence, unique start or usable end", async () => {
  const { recordingVeto } = await import("./liveGuide.ts");
  for (const extra of [{ id: "" }, { title: "" }, { id: "private-id-1" }, { released: new Date(time + 30 * minute).toISOString() }]) {
    const denied = rows(channel(), { ...extra, allowRecording: false }).find(row => row.recordingDenied);
    assert.ok(denied);
    assert.equal(denied.occurrence, undefined);
  }
  const veto = recordingVeto([{ id: "", released: new Date(time).toISOString(), recordable: false },
    { id: "next", released: new Date(time + 15 * minute).toISOString() }]);
  assert.equal(veto(time - 1000), false);
  assert.equal(veto(time), true);
  assert.equal(veto(time + 15 * minute), false);
  assert.equal(recordingVeto([{ recordable: false }])(time), true);
  assert.equal(recordingVeto([{ released: new Date(time).toISOString(), recordable: false }])(time + 90 * minute), true);
});

test("restricted playback, private broadcasts and invalid connection budgets cannot grant permission", async () => {
  const { recordingDenied } = await import("./liveGuide.ts");
  for (const fields of [{ allowPlayback: false }, { canPlay: false }, { noRecord: true }, { copyProtected: true },
    { private: true }, { blocked: true }, { playbackAllowed: false }, { maxConnections: 0 }, { max_streams: "0" },
    { rights: { limits: { max_concurrent_streams: 0 } } }, { behaviorHints: { isPrivate: true } }]) {
    assert.equal(recordingDenied(fields), true, JSON.stringify(fields));
  }
  assert.equal(recordingDenied({ maxConnections: 1, private: false, limits: { maxStreams: "1" } }), false);
});

test("hidden, restricted or unverifiable territorial grants retire the recorder", async () => {
  const { recordingDenied, recordingHeaders } = await import("./liveGuide.ts");
  for (const row of [{ restricted: true }, { isHidden: true }, { geoBlocked: true }, { regionBlocked: true },
    { available: false }, { visible: false }, { availableInRegion: false }, { allowedCountries: ["GB"] },
    { blockedRegions: ["US"] }, { geoRestriction: { allow: ["AU"] } }, { rights: { countries: ["US"] } }])
    assert.equal(recordingDenied(row), true, JSON.stringify(row));
  assert.equal(recordingHeaders(key => key === "X-Allow-Timeshift" ? "false" : null), false);
});

test("stream response refusal headers keep ordinary viewing but veto the recording grant", async t => {
  const { fetchStreams } = await import("./addon.ts");
  const provider = { manifest: { name: "Station", resources: ["stream"] }, transportUrl: "https://guide.example/manifest.json" };
  t.mock.method(globalThis, "fetch", async () => Response.json({ streams: [{ url: "https://watch.example/news.m3u8" }] },
    { headers: { "X-No-Record": "true" } }));
  const [result] = await fetchStreams([provider], "tv", "news");
  assert.equal(result.streams.length, 1);
  assert.equal(result.recordingBlocked, true);
});
