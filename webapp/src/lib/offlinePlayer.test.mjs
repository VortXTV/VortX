import { test } from "node:test";
import assert from "node:assert/strict";
import { Storage } from "./auth-adoption.fixtures.mjs";
import { createFakeDom, FakeEvent } from "./fixtures/fakeDom.mjs";

// Real guard + button, synthetic media/transport. No endpoint is contacted.
globalThis.HTMLElement = class extends EventTarget {};
const dom = createFakeDom({ Base: HTMLElement });
globalThis.document = dom.document;
document.documentElement.style = { setProperty() {} };
globalThis.window = new EventTarget();
globalThis.localStorage = new Storage();
globalThis.sessionStorage = new Storage();
globalThis.isSecureContext = true;
globalThis.indexedDB = {open() { throw Error("denied"); }};
globalThis.location = {origin:"https://watch.example.org"};
const { mountOfflineSave } = await import("./offlinePlayer.ts");
const profiles = await import("./profiles.ts");
(await import("./vault.ts")).startSessionAuthority();
profiles.profiles();

test("save is an explicit press for the exact playing file. Revocation cancels without pausing it", async () => {
  const button = document.createElement("button"), video = document.createElement("video");
  document.body.appendChild(button); document.body.appendChild(video);
  const url = location.origin + "/media/ferry.mp4";
  let current = true;
  Object.assign(video, {src:url,currentSrc:url, videoWidth:1280, videoHeight:720, readyState:4,
    currentTime:50, duration:600, paused:false, ended:false, pause() { throw Error("unexpected pause"); }});
  let calls = 0, signal;
  globalThis.fetch = async (_, options) => {
    calls++; signal = options.signal;
    return new Promise((_, reject) => signal.addEventListener("abort", () => reject(Error("cancelled"))));
  };
  const mount = (address = url) => mountOfflineSave(button, video,
    {url:address, title:"Ferry", current:() => current}, () => {});
  const play = () => video.dispatchEvent(new FakeEvent("playing"));
  const afterDispatch = () => new Promise(resolve => setTimeout(resolve, 0));
  for (const address of [url + "?key=hidden", "https://other.example.org/ferry.mp4"]) {
    const stop = mount(address); play();
    assert.equal(button.hidden, true); stop?.();
  }
  const stop = mount();
  assert.equal(button.hidden, true);
  play();
  await afterDispatch();
  assert.equal(button.hidden, false);
  assert.equal(calls, 0);
  button.click();
  await new Promise(resolve => setImmediate(resolve));
  assert.equal(calls, 1); assert.equal(signal.aborted, false);
  button.click();
  assert.equal(signal.aborted, true, "second press cancels");
  await new Promise(resolve => setImmediate(resolve));
  button.click();
  await new Promise(resolve => setImmediate(resolve));
  assert.equal(calls, 2);
  current = false;
  window.dispatchEvent(new Event("vortx:profile-changed"));
  assert.equal(signal.aborted, true);
  assert.equal(button.hidden, true);
  stop();
  assert.equal(video.paused, false);
  assert.equal(video.src, url);
  assert.equal(video.currentTime, 50);
  assert.equal(localStorage.writes.filter(([_, key]) => key.includes("offline")).length, 0);
  for (const changes of [{mediaKeys:{}}, {srcObject:{}}, {currentSrc:"other"}, {ended:true}, {duration:Infinity}]) {
    current = true;
    Object.assign(video, {mediaKeys:null,srcObject:null,currentSrc:url,ended:false,duration:600}, changes);
    const retire = mount(); play(); await afterDispatch();
    assert.equal(button.hidden, true);
    retire?.();
  }
  assert.equal(calls, 2);
});

test("a late seek grants only the already playing current video and never revives retired controls", async () => {
  const next = () => new Promise(resolve => setTimeout(resolve, 5));
  for (const mode of ["eligible", "replaced", "retired", "unplayed"]) {
    const button = document.createElement("button"), video = document.createElement("video");
    document.body.appendChild(button); document.body.appendChild(video);
    const url = location.origin + "/media/ferry.mp4";
    Object.assign(video, {src:url, currentSrc:url, videoWidth:1280, videoHeight:720, readyState:4,
      currentTime:50, duration:600, paused:false, ended:false});
    let measured = false;
    const dispose = mountOfflineSave(button, video, {url,title:"Ferry",current:() => measured}, () => {});
    if (mode !== "unplayed") video.dispatchEvent(new FakeEvent("playing"));
    await next();
    assert.equal(button.hidden, true);
    video.dispatchEvent(new FakeEvent("seeked"));
    measured = true;
    if (mode === "replaced") video.currentSrc = location.origin + "/media/other.mp4";
    if (mode === "retired") dispose();
    await next();
    assert.equal(button.hidden, mode !== "eligible", mode);
    dispose();
  }
});

test("foreground save shows response byte rate only for its own current request", async t => {
  const button = document.createElement("button"), video = document.createElement("video");
  document.body.appendChild(button); document.body.appendChild(video);
  const url = location.origin + "/media/ferry.mp4";
  Object.assign(video, {src:url, currentSrc:url, videoWidth:1280, videoHeight:720, readyState:4,
    currentTime:50, duration:600, paused:false, ended:false});
  let wall = 10000, stream, cancelled = 0, reads = 0;
  t.mock.method(performance, "now", () => wall);
  t.mock.method(globalThis, "fetch", async () => {
    reads++;
    const response = new Response(new ReadableStream({
      start(controller) { stream = controller; }, cancel() { cancelled++; },
    }), {headers:{"content-length":"2000000","content-type":"video/mp4"}});
    return Object.defineProperties(response, {url:{value:url},type:{value:"basic"}});
  });
  const dispose = mountOfflineSave(button, video, {url,title:"Ferry",current:()=>true}, () => {});
  t.after(() => dispose());
  video.dispatchEvent(new FakeEvent("playing"));
  await new Promise(resolve => setTimeout(resolve, 10));
  assert.equal(reads, 0);
  button.click();
  await new Promise(resolve => setImmediate(resolve));
  wall += 1000;
  stream.enqueue(new Uint8Array(1000000));
  await new Promise(resolve => setImmediate(resolve));
  const label = button.textContent;
  button.click();
  await new Promise(resolve => setImmediate(resolve));
  assert.equal(label, "Cancel offline save · 50% · 1.00 MB/s");
  assert.equal(reads, 1);
  assert.equal(cancelled, 1);
  assert.equal(button.textContent, "Save for offline");
  assert.equal(video.paused, false);
});
