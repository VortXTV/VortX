import test from "node:test";
import assert from "node:assert/strict";
import { existsSync, readFileSync } from "node:fs";
import { registerHooks } from "node:module";

registerHooks({ resolve(specifier, context, next) {
  if (specifier.startsWith(".") && !/\.[a-z]+$/i.test(specifier) && context.parentURL) {
    const url = new URL(specifier + ".ts", context.parentURL);
    if (existsSync(url)) return { url: url.href, shortCircuit: true };
  }
  return next(specifier, context);
} });
const json = (name) => JSON.parse(readFileSync(new URL("../../../test/fixtures/" + name + ".json", import.meta.url)));
const spec = json("source-badges-v1"), corpus = json("source-row-facts-v1");
const data = new Map();
globalThis.localStorage = {
  getItem: (k) => data.get(k) ?? null,
  setItem: (k, v) => data.set(k, String(v)),
  removeItem: (k) => data.delete(k),
};
globalThis.document = { documentElement: { dataset: {}, style: { setProperty() {}, removeProperty() {} } } };
const settings = await import("./settings.ts");
const [style, seen, tints] = spec.settings.keys.map(k => k.key);
const defaults = Object.fromEntries(spec.settings.keys.map(k => [k.key, k.default]));
const pick = (s) => Object.fromEntries(Object.keys(defaults).map(k => [k, s[k]]));

test("the web settings store uses the shared badge keys and canonical values", () => {
  assert.deepEqual(pick(settings.getSettings()), defaults);
  for (const {key} of spec.settings.keys) {
    for (const v of spec.settings.parseVectors[key.split(".").at(-1)]) {
      assert.equal(settings.canonicalizeSettings({...settings.getSettings(), [key]:v.stored})[key], v.canonical ?? v.value);
    }
  }
});

test("supported native badge events keep the typed sparse settings, including an explicit tint reset", async () => {
  const {nativeProfileEditPatch} = await import("./nativeProfileEvents.ts");
  const settings = {badgeStyle:"tinted", badgeStyleChooserSeen:true, badgeTints:{}};
  assert.deepEqual(nativeProfileEditPatch({id:"one", settings:{...settings, ignored:true}}), {id:"one", settings});
  const {badgeLookFromProfile, profileBadgeFields} = await import("./sourceBadgeSettings.ts");
  assert.deepEqual(badgeLookFromProfile({badgeStyle:"bad", badgeStyleChooserSeen:1, badgeTints:"{}"}), {});
  assert.deepEqual(badgeLookFromProfile({badgeTints:{audio:"#12345678"}}), {});
  assert.deepEqual(profileBadgeFields({[tints]:"{}"}), {badgeTints:{}});
  assert.deepEqual(profileBadgeFields({[tints]:"bad"}), {});
  for (let i = 0; i < 100; ++i) {
    const size = "#" + (0xaabb00 + i).toString(16);
    const patch = badgeLookFromProfile({...settings, badgeTints:{size, audio:"#ff0033", unknown:"#000000", range:"bad"}});
    const older = badgeLookFromProfile({accent:"ember"});
    assert.deepEqual({...patch, ...older}, {...older, ...patch});
    assert.deepEqual(profileBadgeFields(patch), {...settings, badgeTints:{audio:"#FF0033", size:size.toUpperCase()}});
  }
});

test("a profile change, a missing old snapshot, deletion and backup keep badge ownership", async () => {
  const profiles = await import("./profiles.ts");
  const {exportBackup} = await import("./store.ts");
  const first = profiles.activeProfileId();
  const set = {[style]:"tinted", [seen]:true, [tints]:'{"codec":"#227799"}'};
  settings.updateSettings(set);
  assert.deepEqual(pick(JSON.parse(exportBackup()).data["vortx.web.settings.v1"]), set);
  const next = profiles.addProfile("Friend", "B");
  assert.deepEqual(pick(settings.getSettings()), defaults);
  settings.updateSettings({[style]:"plain", [seen]:true});
  profiles.setActiveProfile(first);
  assert.deepEqual(pick(settings.getSettings()), set);
  profiles.setActiveProfile(next.id);
  assert.deepEqual(pick(settings.getSettings()), {...defaults,[style]:"plain",[seen]:true});
  profiles.deleteProfile(next.id);
  assert.deepEqual(pick(settings.getSettings()), set);
  assert.equal(profiles.profiles().some(p => p.id === next.id), false);
});

test("profile settings round trip beside accent, preserving unrelated fields and native playback", async () => {
  const {mergeWebappSettingsPatchIntoProfile, settingsPatchFromDoc} = await import("./syncSettings.ts");
  const set = {[style]:"tinted", [seen]:true, [tints]:'{"audio":"#3366CC"}'};
  const existing = {accent:"royal", playback:{forced:"off"}, other:5};
  const merged = mergeWebappSettingsPatchIntoProfile(existing, {...settings.getSettings(), ...set}, Object.keys(set));
  assert.deepEqual(merged, {...existing, ...set});
  const doc = {vortx:{profiles:[{id:"one",main:true,settings:merged}]}};
  assert.deepEqual(pick(settingsPatchFromDoc(doc)), set);
  assert.deepEqual(mergeWebappSettingsPatchIntoProfile(existing, settings.getSettings(), []), existing);
});

test("every glyph is drawn from the shared grammar, and malformed paths are refused", async () => {
  const {parsePath, sourceBadgeData} = await import("./sourceBadges.ts");
  for (const v of spec.pathGrammar.parseVectors) assert.deepEqual(parsePath(v.d), v.segments ?? null, v.d);
  for (const shape of Object.values(spec.shapes)) for (const {d} of shape.paths) assert.ok(parsePath(d));
  const {steps, ...rule} = spec.colour.rule;
  assert.ok(steps.length);
  assert.deepEqual(sourceBadgeData, {
    ...Object.fromEntries(["categories","shapes","runStyles","badges","lookup","userVisibleText"].map(k => [k,spec[k]])),
    languageNames:spec.conventions.languageNames, arity:spec.pathGrammar.arity, rule,
    swatches:spec.colour.swatches.map(({name,hex}) => ({name,hex})),
    fixed:spec.colour.fixed, plain:spec.colour.plain, surfaces:spec.colour.surfaces.web,
    layout:{shapeSizes:spec.layout.shapeSizes,plate:spec.layout.plate,warningStrip:spec.layout.warningStrip},
  });
});

test("labels, speech, fallback text and web row order come from the current ranker", async () => {
  const {resolveBadge, badgeMarkup, classifyRow} = await import("./sourceBadges.ts");
  const {rowFacts, isTorrent} = await import("./streamRanking.ts");
  for (const {kind,from,...expected} of spec.resolveVectors) {
    const resolved = resolveBadge(kind, from);
    if (expected.keep) { assert.equal(resolved, null, from); continue; }
    for (const key of Object.keys(expected)) assert.equal(resolved[key], expected[key], from + " " + key);
    const html = badgeMarkup(resolved, {plate:"#111111",ink:"#FFFFFF",edge:"#FFFFFF"});
    assert.ok(html.includes('aria-label="' + expected.spoken + '"'), html);
    assert.doesNotMatch(html, /<img|href=|undefined|\{[a-z]+\}/i);
  }
  for (const v of [...spec.rows.vectors,...spec.rows.extraCases]) {
    if (!v.devices.web) continue;
    const c = v.stream ? v : corpus.cases.find(row => row.id === v.case);
    const facts = v.stream ? {quality:v.expect.qualityPill, pills:v.expect.trailingPills, ...v.expect}
      : rowFacts(c.stream, c.viewerAudioLanguages ?? corpus.conventions.viewerAudioLanguages);
    assert.deepEqual(classifyRow(facts, isTorrent(c.stream)), v.devices.web, c.id);
  }
  const unsafe = badgeMarkup(resolveBadge("quality", '"><img src=x>'), {plate:"#111111",ink:"#FFFFFF",edge:"#FFFFFF"});
  assert.doesNotMatch(unsafe, /<img/);
});

test("all colour vectors meet contrast, hue separation and custom note rules", async () => {
  const {palette, cachedPlate, automaticHues, colourNote} = await import("./sourceBadgeColours.ts");
  const {parseHexColor,contrastRatio} = await import("./themeFile.ts");
  const check = (actual, expected) => {
    for (const key of ["plate","ink","edge"]) assert.equal(actual[key], expected[key], JSON.stringify(expected));
    assert.ok(contrastRatio(parseHexColor(actual.plate),parseHexColor(actual.ink)) >= 4.5);
  };
  for (const v of spec.colour.automaticVectors) {
    const hues = automaticHues(v.accent);
    for (const [k,h] of Object.entries(v.hues)) assert.ok(Math.abs(hues[k]-h) < 0.05);
    for (const family of ["dark", "glass"]) {
      const p = palette("tinted", v.accent, {}, family);
      for (const [k,expected] of Object.entries(v[family])) check(p[k], expected);
    }
    const plain = palette("plain", v.accent, {audio:"#123456"});
    for (const k of Object.keys(v.dark)) check(plain[k], k === "quality" ? spec.colour.plain.quality
      : {...spec.colour.plain, edge:spec.colour.plain.edgeSolid});
  }
  for (const v of spec.colour.cachedVectors) {
    for (const value of Object.values(v.surfaces)) check(cachedPlate(v.accent,value.surface), {...value,edge:v.accent});
  }
  for (const v of spec.colour.customVectors) {
    const p = palette("tinted", v.accent, {[v.category]:v.custom}, v.family);
    if (v.ignored) assert.deepEqual(p[v.category],palette("tinted",v.accent,{},v.family)[v.category]);
    else { check(p[v.category],v); assert.equal(colourNote(v.custom,v.accent),v.note); }
  }
});

test("one-time chooser waits for visible rows and an unrestricted, idle profile", async () => {
  const {shouldChooseBadges, chooseBadgeStyle} = await import("./sourceBadgeSettings.ts");
  for (const {given,action,expect,name} of spec.settings.chooser.cases) {
    if (!action) assert.equal(shouldChooseBadges(given),expect.show,name);
    else {
      const answer = chooseBadgeStyle(action.replace("settings:", ""));
      assert.deepEqual({...defaults,...answer},{...defaults,[style]:expect.badgeStyle,[seen]:expect.chooserSeen},name);
    }
  }
});

test("native look choices survive reprojection without leaking into unsupported profile events", async () => {
  const p = await import("./profiles.ts");
  const profiles = ["owner","other"].map(id => ({id, name:id, look:{}, binding:"v1", restricted:false}));
  const changes = [];
  p.registerNativeLookSyncPusher((id, binding, patch) => changes.push([id, binding, patch]));
  try {
    p.setNativeProfiles("fixture", profiles);
    p.setActiveProfile("owner");
    const set = {[style]:"tinted", [seen]:true, [tints]:'{"size":"#123456"}'};
    settings.updateSettings(set);
    assert.deepEqual(changes, []);
    p.setActiveProfile("other");
    assert.deepEqual(pick(settings.getSettings()), defaults);
    p.setNativeProfiles("fixture", profiles);
    p.setActiveProfile("owner");
    assert.deepEqual(pick(settings.getSettings()), set);
    settings.updateSettings({accentID:"rose"});
    assert.deepEqual(changes, [["owner","v1",{accentID:"rose"}]]);
    assert.deepEqual(p.pendingNativeLookIntent("owner","v1"), {accentID:"rose"});
    p.retireNativeLookIntent("fixture","owner","v1",{accentID:"rose"});
    p.setNativeProfiles("fixture", profiles);
    assert.deepEqual(pick(p.activeProfile().look), set);
    p.setNativeProfiles("fixture", profiles.map(profile => ({...profile,binding:"v2"})));
    assert.deepEqual(pick(p.activeProfile().look), defaults);
  } finally {
    p.registerNativeLookSyncPusher(undefined);
    p.setNativeProfiles("", null);
  }
});

test("Badge colours has nine live previews, free pickers, swatches, automatic and status notes", async () => {
  const ui = await import("../views/sourceBadgeControls.ts");
  const current = {...settings.getSettings(),...defaults};
  assert.equal(ui.badgeColours(current),"");
  assert.equal(ui.badgeColours({...current,[style]:"plain"}),"");
  const panel = ui.badgeColours({...current,[style]:"tinted",[tints]:'{"audio":"#FF0000"}'});
  assert.equal((panel.match(/type="color"/g)??[]).length,9);
  assert.equal((panel.match(/data-badge="/g)??[]).length,9);
  assert.equal((panel.match(/data-action="badge-tint"/g)??[]).length,9*25);
  assert.ok(panel.includes(spec.userVisibleText.colours.noteStatus));
  assert.ok(panel.includes(spec.userVisibleText.colours.reset));
  assert.doesNotMatch(panel,/data-category="(?:warning|cached)"/);
  const choices = ui.badgeChoices(current);
  assert.equal((choices.match(/class="sb-sample"/g)??[]).length,4);
  assert.equal((choices.match(/data-choice="/g)??[]).length,3);
  assert.doesNotMatch(choices, /data-action="play|https?:/);
});

test("new rows preserve text, capsules and release placement, with full spoken formats", async () => {
  const {sourceBadgeRow, badgePainter} = await import("./sourceBadges.ts");
  const facts = {quality:"4K",showsCached:true,pills:["DV","DD+ 7.1","<unknown>"],facts:["HEVC","EN FR","<other>"]};
  const result = sourceBadgeRow(facts,true,badgePainter(settings.getSettings(),"plain"),"ADDON","TORRENT","RELEASE");
  let pos = -1;
  for (const expected of ["quality.4k","ADDON","TORRENT","cached.cached","RELEASE","range.dv","audio.ddplus","&lt;unknown&gt;"]) {
    pos = result.meta.indexOf(expected,pos+1);
    assert.ok(pos >= 0, expected);
  }
  assert.match(result.factsLine,/codec.hevc.*languages.*&lt;other&gt;/);
  assert.equal(result.quality,"4K Ultra HD");
  assert.match(result.speech,/Dolby Vision, Dolby Digital Plus 7.1.*Audio in English and French/);
});

test("the modal focuses Plain, handles Escape, browser Back and clicks once, and abandons unanswered exits", async () => {
  const {createFakeDom, keydown} = await import("./fixtures/fakeDom.mjs");
  const {openBadgeChooser} = await import("../views/sourceBadgeControls.ts");
  const before = globalThis.document;
  const {document,FakeElement} = createFakeDom();
  FakeElement.prototype.showModal = function () { this.setAttribute("open", ""); };
  FakeElement.prototype.close = function () { this.removeAttribute("open"); };
  globalThis.document = document;
  globalThis.window = new EventTarget();
  globalThis.location = { href: "https://web.invalid/#/detail" };
  globalThis.history = {
    state: null,
    pushState(v) { this.state = v; },
    back() { this.state = null; window.dispatchEvent(new Event("popstate")); },
  };
  try {
    const answers = [];
    const open = () => openBadgeChooser(settings.getSettings(), value => answers.push(value));
    const dismiss = open();
    assert.equal(document.activeElement.dataset.choice, "plain");
    document.activeElement.dispatchEvent(keydown("Escape"));
    dismiss();
    assert.deepEqual(answers, ["back"]);
    assert.equal(document.getElementById("source-badge-chooser"), null);
    open();
    history.back();
    assert.deepEqual(answers, ["back", "back"]);
    open();
    document.body.querySelector('[data-choice="tinted"]').click();
    assert.deepEqual(answers, ["back", "back", "tinted"]);
    open()();
    assert.equal(answers.length, 3);
    assert.equal(history.state, null);
  } finally {
    globalThis.document = before;
    delete globalThis.window;
    delete globalThis.history;
    delete globalThis.location;
  }
});

test("restore updates the matching profile across reload without applying its choices to a different active viewer", async () => {
  const p = await import("./profiles.ts");
  const {exportBackup, importBackup} = await import("./store.ts");
  const owner = p.activeProfileId(), set = {[style]:"tinted",[seen]:true,[tints]:'{"codec":"#123ABC"}'};
  settings.updateSettings(set);
  const backup = exportBackup();
  assert.ok(!backup.includes(owner), "no raw profile identifier");
  settings.updateSettings(defaults);
  const other = p.addProfile("Guest","G");
  const otherLook = {...defaults,[style]:"plain",[seen]:true};
  settings.updateSettings(otherLook);
  assert.equal(importBackup(backup),true);
  const fresh = await import("./profiles.ts?after-badge-restore");
  const live = await import("./settings.ts?after-badge-restore");
  assert.deepEqual(pick(live.getSettings()),otherLook);
  assert.equal(fresh.activeProfileId(),other.id);
  assert.deepEqual(pick(fresh.activeProfile().look),otherLook);
  fresh.setActiveProfile(owner);
  assert.deepEqual(pick(settings.getSettings()),set);
  fresh.setActiveProfile(other.id);
  assert.deepEqual(pick(settings.getSettings()),otherLook);
  p.deleteProfile(other.id);
});

test("native backup targets only the matching binding and never exports the private roster", async () => {
  const p = await import("./profiles.ts");
  const {exportBackup, importBackup} = await import("./store.ts");
  const roster = binding => [{id:"private-id", name:"Private name", look:{}, binding, restricted:false}];
  const first = "private-binding", scope = "bound-account";
  const chosen = {[style]:"tinted",[seen]:true,[tints]:'{"range":"#123ABC"}'};
  try {
    p.setNativeProfiles(scope,roster(first));
    p.setActiveProfile("private-id");
    settings.updateSettings(chosen);
    const backup = exportBackup();
    assert.doesNotMatch(backup,/Private name|private-id|bound-account|private-binding/);
    settings.updateSettings(defaults);
    p.setNativeProfiles(scope,roster("replacement"));
    p.setActiveProfile("private-id");
    assert.equal(importBackup(backup),true);
    assert.deepEqual(pick(JSON.parse(data.get("vortx.web.settings.v1"))),defaults);
    p.setNativeProfiles(scope,roster(first));
    p.setActiveProfile("private-id");
    settings.updateSettings({accentID:"ocean"});
    assert.equal(importBackup(backup),true);
    p.setNativeProfiles(scope,roster(first));
    assert.deepEqual(pick(p.activeProfile().look),chosen);
    assert.deepEqual(p.pendingNativeLookIntent("private-id",first),{accentID:"ocean"});
  } finally { p.setNativeProfiles("",null); }
});
