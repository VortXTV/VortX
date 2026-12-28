import { test } from 'node:test';
import assert from 'node:assert/strict';
import { registerHooks } from 'node:module';
const base = new URL("../", import.meta.url).href;
const {fresh}=await import(base+'lib/auth-adoption.fixtures.mjs');
const {createFakeDom,FakeEvent}=await import(base+'lib/fixtures/fakeDom.mjs');
const wait=()=>new Promise(r=>setImmediate(r));
registerHooks({resolve(name,ctx,next) {
  if(ctx.parentURL?.includes('/views/offline.ts') && name==='../lib/offlineInventory')
    return {url:'data:text/javascript,'+encodeURIComponent('export const offlineInventory=()=>globalThis.inventory, freeSpace=async()=>null;'),shortCircuit:true};
  return next(name,ctx);
}});
async function fixture() {
  const {local,query}=await fresh();
  globalThis.HTMLElement=class extends EventTarget {
    volume=1; muted=false;
    play(){this.startVolume=this.volume;this.startMuted=this.muted;return Promise.resolve();}
    pause(){} load(){}
  };
  const dom=createFakeDom({Base:HTMLElement});
  globalThis.document=dom.document;
  document.querySelector=s=>document.documentElement.querySelector(s);
  document.querySelectorAll=s=>document.documentElement.querySelectorAll(s);
  document.documentElement.style={setProperty(){},removeProperty(){}};
  dom.FakeElement.prototype.replaceChildren=function(){this.textContent='';};
  const click=dom.FakeElement.prototype.click;
  dom.FakeElement.prototype.click=function(){this.onclick?.();click.call(this);};
  const host=document.body.appendChild(document.createElement('main'));
  local.setItem('vortx.web.profiles.v1',JSON.stringify([{id:'me',name:'Adult',look:{}}]));
  local.setItem('vortx.web.activeProfile.v1','me');
  globalThis.isSecureContext=true;
  globalThis.indexedDB={open(){throw Error('unexpected IDB open')}};
  Object.assign(window,{localStorage:local});
  Object.assign(location,{hash:'#/offline',href:'https://app.example/#/offline'});
  const {viewerLocal}=await import(base+'lib/viewerLocal.ts'+query);
  const {soundSettings}=await import(base+'lib/nightSound.ts'+query);
  const {VOL_KEY}=await import(base+'lib/playerVolume.ts'+query);
  local.setItem(VOL_KEY,JSON.stringify({volume:.9,muted:true}));
  const prefs=soundSettings(viewerLocal('night-sound'));
  assert.ok(prefs?.save({...prefs.value,ceiling:30}));
  assert.equal(soundSettings(viewerLocal('night-sound')).value.ceiling,30);
  const row={id:'a'.repeat(64),title:'Sample',bytes:3,savedAt:1,position:0,duration:80};
  const file=new Blob([new Uint8Array([0,0,0])]);
  const readers=new Set();
  globalThis.inventory={
    canManage:true,list:async()=>[row],protect:async signal=>{readers.add(signal);signal.addEventListener('abort',()=>readers.delete(signal));return async()=>{}},
    open:async(id,signal)=>{assert.ok(readers.has(signal));return{item:row,file}}, resume:async()=>{},
  };
  const dispose=(await import(base+'views/offline.ts'+query)).renderOffline(host);
  await wait();
  const q=selector=>host.querySelector(selector);
  assert.ok(q('[data-offline-play]'),host.textContent);
  return {q,dispose,readers,local};
}
test('Trip Play for an approved offline file inherits the actual 30% ceiling and saved mute',async t=>{
  const {q,dispose,readers}=await fixture();
  t.after(dispose);
  q('[data-trip="toggle"]').click();await wait();
  assert.equal(readers.size,0);
  q('[data-trip="open-0"]').click();await wait();
  const video=q('video');
  assert.ok(video);assert.equal(readers.size,1);
  video.onloadedmetadata();
  assert.deepEqual([video.startVolume, video.startMuted],[.3,true]);
  video.volume=.9;video.dispatchEvent(new FakeEvent('volumechange'));
  assert.equal(video.volume,.3);
  q('[data-offline-stop]').click();await wait();
  assert.equal(readers.size,0);
  video.volume=.9;video.dispatchEvent(new FakeEvent('volumechange'));
  assert.equal(video.volume,.9);
});
test('A detached Play control cannot open a fresh reader after the shelf is replaced',async t=>{
  const {q,dispose,readers}=await fixture();
  t.after(dispose);
  const old=q('[data-offline-play]');
  document.hidden=true;document.dispatchEvent(new FakeEvent('visibilitychange'));
  document.hidden=false;document.dispatchEvent(new FakeEvent('visibilitychange'));await wait();
  assert.equal(old.isConnected,false);
  assert.ok(q('[data-offline-play]'));
  old.click();await wait();
  assert.equal(readers.size,0);
  assert.equal(q('video'),null);
});
test('Profile replacement releases an active reader, retires old controls and clears the private label',async t=>{
  const {q,dispose,readers,local}=await fixture();
  t.after(dispose);
  q('[data-offline-play]').click();await wait();
  const video=q('video');video.onloadedmetadata();
  const old=q('[data-offline-night]');
  assert.equal(readers.size,1);
  local.setItem('vortx.web.activeProfile.v1','other');
  window.dispatchEvent(new Event('vortx:profile-changed'));await wait();
  assert.equal(q('video'),null);
  assert.doesNotMatch(document.body.textContent,/Sample/);
  assert.equal(readers.size,0);
  video.volume=.9;video.dispatchEvent(new FakeEvent('volumechange'));old.click();
  assert.equal(video.volume,.9);
});
test('Per-play Night override cannot carry to a fresh offline opening',async t=>{
  const {q,dispose,readers,local}=await fixture();
  t.after(dispose);
  q('[data-offline-play]').click();await wait();
  const video=q('video');video.onloadedmetadata();
  q('[data-offline-night]').click();
  assert.match(q('[data-offline-night]').textContent,/On/);
  assert.equal(video.volume,.3);
  q('[data-offline-stop]').click();await wait();
  assert.equal(readers.size,0);
  q('[data-offline-play]').click();await wait();
  assert.match(q('[data-offline-night]').textContent,/Schedule/);
});
test('Returning to an open removal prompt and cancelling keeps a usable planner on the shelf',async t=>{
  const {q,dispose}=await fixture(); t.after(dispose);
  assert.ok(q('[data-trip="toggle"]'));
  q('[data-offline-delete]').click();
  assert.ok(q('[data-offline-confirm]'));
  document.hidden=true;document.dispatchEvent(new FakeEvent('visibilitychange'));
  document.hidden=false;document.dispatchEvent(new FakeEvent('visibilitychange'));await wait();
  q('[data-offline-cancel]')?.click();await wait();
  assert.equal(q('[data-offline-shelf]').hidden,false);
  assert.ok(q('[data-trip="toggle"]'),'visible shelf lost planner');
});
test('A rejected operation returning in the foreground keeps a usable planner',async t=>{
  const {q,dispose}=await fixture();t.after(dispose);
  const deferred=Promise.withResolvers();
  globalThis.inventory.open=()=>deferred.promise;
  q('[data-offline-play]').click();await wait();
  document.hidden=true;document.dispatchEvent(new FakeEvent('visibilitychange'));
  document.hidden=false;document.dispatchEvent(new FakeEvent('visibilitychange'));
  deferred.reject(Error('interrupted'));await wait();
  assert.equal(q('[data-offline-shelf]').hidden,false);
  assert.ok(q('[data-trip="toggle"]'),'visible shelf lost planner');
});

test('Offline lets the current viewer preview their own sidecar without opening a second reader or changing playback',async t=>{
  const {q,dispose,readers}=await fixture();
  t.after(dispose);
  q('[data-offline-play]').click();await wait();
  const video=q('video'); video.currentTime=4; video.onloadedmetadata();
  const url=video.src;
  const launch=q('[data-cue-pick]');
  assert.ok(launch);
  launch.click();
  const input=q('[data-cue-file]');
  input.files=[new File(['00:00:04,000 --> 00:00:05,000\nLocal words'],'private.srt')];
  input.dispatchEvent(new FakeEvent('change'));
  for(let i=0;i<20&&!q('[data-cue-text]');i++)await wait();
  assert.equal(q('[data-cue-text]').textContent,'Local words');
  q('[data-cue="later"]').click();
  assert.equal(video.currentTime,4);
  assert.equal(video.src,url);
  assert.equal(readers.size,1);
  video.dispatchEvent(new FakeEvent('encrypted'));await wait();
  assert.equal(q('[data-cue-text]'),null);
  assert.equal(readers.size,0);
  assert.doesNotMatch(document.body.textContent,/Local words|private\.srt/);
});
