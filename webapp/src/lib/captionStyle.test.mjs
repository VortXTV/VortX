import test, { beforeEach } from "node:test";
import assert from "node:assert/strict";
import { registerHooks } from "node:module";
import { readFileSync } from "node:fs";
import { createFakeDom, FakeEvent } from "./fixtures/fakeDom.mjs";

// Real Settings, player controls and local profiles, with a test-only session and browser media surface.
const authority = globalThis.authority = { revision: 0, session: null, mode: "guest", allowed: true };
const vault = `export const sessionOwner=()=>globalThis.authority, captureSessionOwnership=()=>()=>globalThis.authority.allowed,
  onSessionAuthority=()=>()=>{};`;
const stubs = {
  "../lib/account": `export const currentSession=()=>globalThis.authority.session, accountSyncStatus=()=>({}),
    signOut=()=>{throw Error("unexpected sign out")}, retryAccountSync=()=>{throw Error("unexpected sync")};`,
  "../lib/controllerInput": "export const connectedControllerFamily=()=>null;",
  "../lib/vault": vault, "./vault": vault,
};
registerHooks({ resolve(specifier, context, next) {
  if (stubs[specifier]) return { url: "data:text/javascript," + encodeURIComponent(stubs[specifier]), shortCircuit: true };
  if (specifier.startsWith(".") && !/\.[a-z]+$/i.test(specifier) && context.parentURL) {
    return { url: new URL(specifier + ".ts", context.parentURL).href, shortCircuit: true };
  }
  return next(specifier, context);
} });
globalThis.HTMLElement = class extends EventTarget {};
const dom = createFakeDom({ Base: HTMLElement });
globalThis.document = dom.document;
document.documentElement.style = { setProperty() {}, removeProperty() {} };
globalThis.window = Object.assign(new EventTarget(), { setTimeout() { return 0; }, clearTimeout() {} });
const values = new Map();
let quota = false;
globalThis.localStorage = { getItem: key => values.get(key) ?? null, setItem(key,value) {
  if (quota) throw new Error("full"); values.set(key, value);
}, removeItem: key => values.delete(key) };
const { renderSettings, handleSettingsClick } = await import("../views/settings.ts");
const { mountControls } = await import("./playerControls.ts");
const { updateSettings, getSettings } = await import("./settings.ts");
const profiles = await import("./profiles.ts");
const store = await import("./store.ts");
const view = document.createElement("main");
document.body.appendChild(view);
view.addEventListener("click", e => handleSettingsClick(e.target));
const pick = (value, root = view) => root.querySelector(`[data-action="caption-style"][data-value="${value}"]`);
function choose(value, root = view) {
  const button = pick(value, root);
  assert.ok(button && !button.disabled, "enabled " + value);
  button.focus();
  button.click();
}
const sample = (root = view) => root.querySelector(".caption-sample");
const selected = (value, root = view) => {
  const button = pick(value, root);
  assert.ok(button, "has " + value);
  return (button.getAttribute("aria-pressed") ?? button.getAttribute("aria-checked")) === "true";
};
const local = () => [...values].filter(([k]) => k.startsWith("vortx.web.caption-style."));
const original = { subtitleColor: "white", subtitleScale: 1, subtitleEdge: "outline", subBrightness: "100", subtitleFont: "modern" };
beforeEach(() => {
  quota = false;
  document.pictureInPictureElement = null;
  authority.mode = "guest"; authority.session = null; authority.revision++; authority.allowed = true;
  for (const [key] of local()) values.delete(key);
  store.setNativeAccountProjection(null);
  profiles.setNativeProfiles("", null);
  profiles.setActiveProfile(profiles.profiles()[0].id);
  updateSettings(original);
  renderSettings(view);
});

test("two lines over light and dark use the current size, colour and brightness without starting playback", () => {
  assert.ok(sample(), "a live sample in Subtitle Style");
  assert.ok(sample().querySelector("br"));
  assert.equal(view.querySelector("video"), null);
  assert.equal(local().length, 0, "render is not a save");
  for (const id of ["position:auto", "bold:off", "outline:auto", "opacity:100", "backing:auto"]) assert.ok(selected(id));
  view.querySelector('[data-color="yellow"]').click();
  view.querySelector('[data-brightness="60"]').click();
  view.querySelector('[data-size="1.25"]').click();
  assert.match(sample().getAttribute("style"), /--sub-color:\s*#999900/);
  assert.equal(getSettings().subtitleScale, 1.3, "the existing fine step rounds the Large preset");
  assert.match(sample().getAttribute("style"), /--sub-scale:\s*1\.3/);
  const css = readFileSync(new URL("../styles/app.css", import.meta.url),"utf8");
  assert.match(css, /\.caption-sample\s*\{[^}]*linear-gradient/i);
  assert.doesNotMatch(css, /\.player-video::cue\s*\{\s*background: rgba/);
  for (const prop of ["--sub-shadow", "--sub-bg", "--sub-weight", "--sub-color"]) {
    assert.match(css, new RegExp("video::cue[^{]*\\{[^}]*"+prop));
  }
});

test("two saved looks are local, complete and reusable, with manual edits taking precedence after recall", () => {
  choose("bold:on"); choose("position:top"); choose("outline:thick"); choose("opacity:75"); choose("backing:50");
  choose("save:1");
  view.querySelector('[data-color="yellow"]').click();
  view.querySelector('[data-edge="box"]').click();
  choose("position:raised"); choose("bold:off"); choose("save:2");
  const base = { ...getSettings() };
  const backup = store.exportBackup();
  choose("load:1");
  assert.ok(selected("bold:on") && selected("position:top") && selected("backing:50"));
  assert.match(sample().getAttribute("style"), /--sub-color:\s*rgba\(255,\s*255,\s*255,\s*0\.75\)/);
  assert.deepEqual(getSettings(), base);
  assert.equal(store.exportBackup(), backup);
  view.querySelector('[data-color="grey"]').click();
  assert.equal(getSettings().subtitleColor, "grey");
  assert.match(sample().getAttribute("style"), /rgba\(179,\s*179,\s*179,/);
  assert.ok(selected("bold:on"));
  choose("load:2");
  assert.ok(selected("position:raised") && selected("bold:off"));
  choose("reset");
  assert.ok(selected("position:auto") && selected("opacity:100"));
  assert.match(sample().getAttribute("style"), /#b3b3b3/);
  renderSettings(view);
  choose("load:1");
  assert.ok(selected("position:top"));
  assert.ok(!store.exportBackup().includes("caption-style"));
});

test("same-account profile ABA, a different account and a session refresh cannot retarget an old menu", () => {
  authority.session = { account: { id: "account-A" } }; authority.mode = "persisted"; authority.revision++;
  const first = profiles.activeProfileId();
  renderSettings(view);
  choose("bold:on"); choose("save:1");
  const stale = pick("reset");
  const second = profiles.addProfile("Second","🙂").id;
  profiles.setActiveProfile(first);
  stale.click();
  renderSettings(view);
  assert.ok(selected("bold:on"), "the old reset was refused after A to B to A");
  profiles.setActiveProfile(second);
  renderSettings(view);
  assert.ok(selected("bold:off") && pick("load:1").disabled);
  choose("position:top");
  profiles.setActiveProfile(first);
  renderSettings(view);
  assert.ok(selected("bold:on") && selected("position:auto"));
  const old = pick("reset");
  authority.revision++;
  old.click();
  renderSettings(view);
  assert.ok(selected("bold:on"));
  authority.session = { account: { id: "account-B" } }; authority.revision++;
  renderSettings(view);
  assert.ok(selected("bold:off") && pick("load:1").disabled);
  assert.ok(local().every(([k,v]) => !/account-A|Second/.test(k+v)));
});

test("native rebinding, restricted rows and unavailable authority never borrow another slot", () => {
  authority.session = { account: { id: "account-A" } }; authority.mode = "persisted"; authority.revision++;
  const load = (binding, flags = {}) => {
    const p = { id: "one", name: "Viewer", binding, look: {}, ...flags };
    profiles.setNativeProfiles("account.account-a", [{...p, restricted: !!(p.locked || p.pending || p.kids)}]);
    store.setNativeAccountProjection({scope:"account.account-a", profiles:[p]});
    renderSettings(view);
  };
  load("one"); choose("position:top");
  load("two"); assert.ok(selected("position:auto"));
  const before = new Map(local());
  for (const flags of [{locked:true},{pending:true},{kids:true}]) {
    load("one", flags);
    assert.ok(!pick("position:raised") || pick("position:raised").disabled);
  }
  load("one");
  authority.allowed=false;
  pick("position:raised").click();
  assert.deepEqual(new Map(local()),before);
});

test("quota errors and hostile records cannot claim success or feed markup to the preview", () => {
  choose("bold:on");
  const [key,entry] = local()[0];
  quota = true;
  choose("save:1");
  assert.match(view.textContent,/could not save/i);
  assert.equal(values.get(key), entry);
  quota = false;
  values.set(key, '{"current":{"bold":"<img onerror=bad>"}}');
  renderSettings(view);
  assert.ok(selected("bold:off"));
  assert.equal(sample().querySelector("img"), null);
  assert.equal(view.innerHTML.includes("onerror=bad"), false);
});

function player(track, run) {
  const host = document.createElement("div");
  document.body.appendChild(host);
  const video = document.createElement("video");
  const css = new Map();
  Object.assign(video, { textTracks: track ? [track] : [], muted:false, currentTime:50, paused:true, playbackRate:1, volume:0.5,
    buffered:{length:0}, duration:100, videoWidth:1920, videoHeight:1080, clientWidth:1280, clientHeight:720,
    style:{ setProperty:(k,v)=>css.set(k,v), removeProperty:k=>css.delete(k) } });
  host.appendChild(video);
  const controller = mountControls(host,video,{title:"Playback", skipStep:10, onSelectSubtitle(){ throw Error("unexpected selection"); }});
  try {
    host.querySelector("#pl-subs-btn").click();
    run(host,video,css,controller);
  } finally { controller.dispose(); host.remove(); }
}
function fixture() {
  const cue = {line: "auto", snapToLines:true, lineAlign:"start", vertical:"", startTime:1,endTime:5,text:"A\nB"};
  return {cue, track:Object.assign(new EventTarget(),{kind:"subtitles",mode:"showing",cues:[cue],activeCues:[cue]})};
}

test("in-player edits paint only showing WebVTT, restore native placement, follow new cues and preserve timings", () => {
  const {cue,track} = fixture();
  player(track,(host,video,css,controller)=>{
    assert.ok(sample(host));
    choose("position:top",host);
    assert.equal(cue.snapToLines,false);
    assert.ok(cue.line > 0 && cue.line < 45);
    choose("bold:on",host); choose("outline:thick",host); choose("backing:50",host); choose("opacity:75",host);
    assert.equal(css.get("--sub-weight"),"700");
    assert.match(css.get("--sub-shadow"), /2px/);
    assert.match(css.get("--sub-bg"), /0\.5/);
    assert.match(css.get("--sub-color"), /0\.75/);
    const next = {...fixture().cue, line:3};
    track.activeCues = [next];
    track.dispatchEvent(new Event("cuechange"));
    assert.equal(cue.line,"auto");
    assert.equal(cue.snapToLines,true);
    assert.equal(next.snapToLines,false);
    choose("position:bottom",host);
    assert.ok(next.line >= 50 && next.line < 90);
    video.videoHeight=800;
    video.dispatchEvent(new FakeEvent("resize"));
    assert.ok(next.line >= 50 && next.line < 90);
    assert.equal(track.mode,"showing");
    assert.equal(video.currentTime,50);
    assert.deepEqual([next.text,next.startTime,next.endTime], ["A\nB",1,5]);
    choose("save:1",host); choose("reset",host);
    assert.equal(next.line,3); assert.equal(next.snapToLines,true);
    choose("load:1",host);
    track.mode="disabled"; controller.refreshSubtitles();
    assert.equal(next.line,3);
    assert.equal(track.mode,"disabled");
  });
  renderSettings(view);
  assert.ok(selected("position:bottom"));
});

test("unavailable and vertical tracks explain limits without moving or selecting them", () => {
  for (const track of [null, {kind:"captions",mode:"showing",activeCues:[{text:"x"}]}, {kind:"captions",mode:"showing",activeCues:[{line:2,vertical:"rl",snapToLines:true}]}]) {
    const before = JSON.stringify(track);
    player(track,host=>{
      assert.match(host.querySelector("#pl-menu-subs").textContent,/position.*(unavailable|horizontal|only|limited)/i);
      assert.ok(!pick("position:top",host) || pick("position:top",host).disabled);
    });
    assert.equal(JSON.stringify(track),before);
  }
});

test("a disposed or retired player cannot style later cues or update either profile", () => {
  const {cue,track} = fixture();
  player(track,(host,video,css,controller)=>{
    choose("position:top",host);
    const before = new Map(local());
    const first = profiles.activeProfileId();
    profiles.addProfile("Second","🙂");
    profiles.setActiveProfile(first);
    pick("position:bottom",host)?.click();
    assert.equal(cue.line,"auto");
    assert.deepEqual(new Map(local()),before);
    controller.dispose();
    track.dispatchEvent(new Event("cuechange"));
    assert.equal(cue.line,"auto");
  });
});

test("authored negative lines survive explicit movement, a remote display and a return to automatic position", () => {
  const {cue,track} = fixture();
  let line = -2;
  Object.defineProperty(cue,"line", { get:()=>line, set(next) {
    if (!this.snapToLines && next < 0) throw Error("invalid percentage");
    line=next;
  } });
  cue.lineAlign="end";
  player(track,(host,video,css)=>{
    assert.equal(cue.line,-2);
    choose("position:bottom",host);
    assert.ok(cue.line > 0);
    document.pictureInPictureElement=video;
    video.dispatchEvent(new FakeEvent("enterpictureinpicture"));
    assert.equal(cue.line,-2);
    assert.equal(cue.lineAlign,"end");
    assert.equal(cue.snapToLines,true);
    assert.ok(pick("position:top",host).disabled);
    document.pictureInPictureElement=null;
    video.dispatchEvent(new FakeEvent("leavepictureinpicture"));
    assert.ok(cue.line > 0);
    choose("position:auto",host);
    assert.equal(cue.line,-2);
    assert.equal(cue.lineAlign,"end");
    assert.equal(cue.snapToLines,true);
  });
});

test("a protected cue cannot leave a half-applied position or damage its neighbour", () => {
  const {cue,track} = fixture();
  const other = { ...cue };
  Object.defineProperty(other, "line", { writable:false });
  player(track,host=>{
    choose("position:top",host);
    track.activeCues = [cue,other];
    track.dispatchEvent(new Event("cuechange"));
    assert.equal(other.line,"auto");
    assert.equal(other.snapToLines,true);
    assert.equal(cue.line,"auto");
    assert.ok(pick("position:top",host).disabled);
    assert.match(host.querySelector("#pl-menu-subs").textContent,/position is unavailable/i);
  });
});

test("a profile revocation retires the preview as well as the old click targets", () => {
  const {cue,track} = fixture();
  player(track,(host,video,css)=>{
    choose("bold:on",host);
    choose("position:raised",host);
    const before = new Map(local());
    const stale = pick("reset",host);
    store.blockNativeAccountProjection("fixture");
    window.dispatchEvent(new Event("vortx:profile-changed"));
    assert.equal(cue.line,"auto");
    assert.equal(css.get("--sub-weight"),"400");
    assert.ok(pick("reset",host).disabled);
    stale.click();
    assert.deepEqual(new Map(local()),before);
  });
});

test("live size and background edits release only the corresponding recalled values", () => {
  choose("bold:on");
  choose("backing:75");
  choose("save:1");
  view.querySelector('[data-size="1.5"]').click();
  choose("load:1");
  const {track} = fixture();
  player(track,(host,video,css)=>{
    assert.equal(css.get("--sub-scale"),"1");
    host.querySelector('[data-action="player-subsize"][data-value="1.6"]').click();
    assert.equal(css.get("--sub-scale"),"1.6");
    assert.equal(getSettings().subtitleScale,1.6);
    host.querySelector('[data-action="player-subbg"][data-value="box"]').click();
    assert.equal(css.get("--sub-bg"),"rgba(0, 0, 0, 1)");
    assert.equal(css.get("--sub-weight"), "700");
    assert.ok(selected("backing:auto",host));
  });
  renderSettings(view);
  assert.match(sample().getAttribute("style"), /--sub-scale:1\.6/);
});

test("overlapping captions keep their separate authored lines until the next single cue", () => {
  const {cue,track} = fixture();
  cue.line = -3;
  const other = {...cue,line:-1};
  player(track,host=>{
    choose("position:top",host);
    assert.ok(cue.line > 0);
    track.activeCues = [cue,other];
    track.dispatchEvent(new Event("cuechange"));
    assert.deepEqual([cue.line, other.line],[-3,-1]);
    assert.match(host.querySelector("#pl-menu-subs").textContent,/simultaneous/i);
    track.activeCues = [other];
    track.dispatchEvent(new Event("cuechange"));
    assert.ok(other.line > 0);
  });
  assert.equal(other.line,-1);
});

test("a single read-only cue leaves no partial movement and shows the limit", () => {
  const {cue,track} = fixture();
  Object.defineProperty(cue, "line", { writable:false });
  player(track,host=>{
    choose("position:top",host);
    assert.equal(cue.snapToLines,true);
    assert.equal(cue.line,"auto");
    assert.ok(pick("position:top",host).disabled);
  });
});

test("a remembered background opacity drives the player's On state, while choosing Off clears it", () => {
  choose("backing:75");
  const {track} = fixture();
  player(track,(host,video,css)=>{
    assert.equal(host.querySelector('[data-action="player-subbg"][data-value="box"]').getAttribute("aria-checked"), "true");
    host.querySelector('[data-action="player-subbg"][data-value="outline"]').click();
    assert.equal(css.get("--sub-bg"),"transparent");
    assert.ok(selected("backing:auto",host));
  });
});

test("a horizontal forced text cue supports placement without changing the manual track", () => {
  const {cue,track} = fixture();
  track.kind = "forced";
  player(track,host=>{
    choose("position:raised",host);
    assert.equal(cue.snapToLines,false);
    assert.equal(track.mode,"showing");
    choose("position:auto",host);
    assert.equal(cue.line,"auto");
  });
});

test("a cue arriving after a silent ownership loss is never moved by the previous editor", () => {
  const {cue,track} = fixture();
  player(track,(host,video,css)=>{
    choose("position:top",host);
    choose("bold:on",host);
    store.blockNativeAccountProjection("fixture");
    const next = fixture().cue;
    track.activeCues = [next];
    track.dispatchEvent(new Event("cuechange"));
    assert.equal(next.line,"auto");
    assert.equal(cue.line,"auto");
    assert.equal(css.get("--sub-weight"),"400");
    assert.ok(pick("reset",host).disabled);
  });
});

test("a malformed account update retires the open preview and placement on the add-ons event alone", async () => {
  // The real projection path and the real account module share the profile and store modules above.
  const { Storage, session, seedOwned } = await import("./auth-adoption.fixtures.mjs");
  globalThis.sessionStorage = new Storage();
  globalThis.fetch = async () => { throw Error("unexpected transport"); };
  const user = session();
  seedOwned(user);
  const account = await import("./account.ts");
  assert.equal(account.currentSession()?.account.id,user.account.id);
  authority.session = user;
  authority.mode = "persisted";
  authority.revision++;
  const good = JSON.parse(readFileSync(new URL("./fixtures/native-sync-carrier.json", import.meta.url),"utf8")).cases[0].document;
  good.nativeSync.scope = good.nativeHostPreferences.scope = "account." + user.account.id;
  account.applySyncDoc(good);
  assert.ok(profiles.activeProfile().nativeBinding && !profiles.activeProfile().restricted);
  renderSettings(view);
  choose("bold:on");
  choose("position:top");
  const {cue,track} = fixture();
  player(track,(host,video,css)=>{
    assert.equal(css.get("--sub-weight"),"700");
    assert.ok(cue.line > 0);
    const old = pick("reset",host), before = new Map(local());
    const events = [];
    for (const name of ["vortx:addons-changed","vortx:profile-changed"]) {
      window.addEventListener(name, () => events.push(name), {once:true});
    }
    assert.equal(account.applySyncDoc({nativeSync:{}}),false);
    assert.deepEqual(events, ["vortx:addons-changed"]);
    assert.equal(store.profileLocalKey("captions"),null);
    assert.ok(profiles.activeProfile().restricted);
    assert.equal(cue.line,"auto");
    assert.equal(cue.snapToLines,true);
    assert.equal(css.get("--sub-weight"),"400");
    for (const surface of [view,host]) {
      assert.match(sample(surface).getAttribute("style"), /--sub-weight:400/);
      assert.ok(pick("reset",surface).disabled);
    }
    assert.ok(host.querySelector('[data-action="player-subsize"]').disabled);
    assert.ok(view.querySelector('[data-action="set-sub-font"]').disabled);
    const later = fixture().cue;
    track.activeCues = [later];
    track.dispatchEvent(new Event("cuechange"));
    assert.equal(later.line,"auto");
    old.click();
    assert.deepEqual(new Map(local()),before);
  });
});
