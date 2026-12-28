import assert from 'node:assert/strict';
import {test} from 'node:test';
const base = new URL("../", import.meta.url).href;
const {fresh,deferred}=await import(base+'lib/auth-adoption.fixtures.mjs');
const {createFakeDom}=await import(base+'lib/fixtures/fakeDom.mjs');
const wait=()=>new Promise(r=>setImmediate(r));
async function fixture(t) {
 const {local,query}=await fresh();
 globalThis.HTMLElement=class extends EventTarget {volume=1;play(){return Promise.resolve();}};
 globalThis.document=createFakeDom({Base:HTMLElement}).document;
 document.querySelector=s=>document.documentElement.querySelector(s);
 document.querySelectorAll=s=>document.documentElement.querySelectorAll(s);
 document.documentElement.classList.add('tv');
 globalThis.indexedDB={};
 let timers=new Map(), next=0;
 Object.assign(window,{setInterval:(fn,ms)=>{timers.set(++next,{fn,ms});return next}, clearInterval:id=>timers.delete(id)});
 local.setItem('vortx.web.profiles.v1',JSON.stringify([{id:'me',name:'Adult',look:{}}]));
 local.setItem('vortx.web.activeProfile.v1','me');
 const {RecordingStore}=await import(base+'lib/liveRecordingStore.ts'+query);
 const {showRecordings}=await import(base+'views/liveRecordings.ts'+query);
 const root=document.body.appendChild(document.createElement('button'));
 let now=Date.now();
 t.mock.method(Date,'now',()=>now);
 const row={id:'a'.repeat(32),start:now-7*86400000+2000,station:'station.'+'c'.repeat(64),target:25,durations:[20,20,20],bytes:564};
 const newRow={...row,id:'b'.repeat(32),station:'station.'+'d'.repeat(64),start:now-10000};
 const files=[row,newRow], read=[], claimed=[], waitLast=deferred();
 let deny=false,hold=false;
 t.mock.method(RecordingStore,'open',async()=>({
  list:async()=>({files,rules:[]}),
  read:async(file,seq)=>{read.push(file.id[0]);if(hold&&file===newRow)await waitLast.promise;return new Uint8Array(188);},
  inspectPart:async()=>new Uint8Array(188),close(){},release(){},claim:async file=>{claimed.push(file.id[0]);return true;}
 }));
 showRecordings(root,()=>true,id=>id===row.station?(deny?undefined:'Old station'):'Current station');
 await wait();
 const dialog=document.getElementById('live-recordings');
 const q=s=>dialog.querySelector(s);
 const unlock=()=>{waitLast.resolve();};
 const tick=()=>{for(const {fn,ms} of [...timers.values()])if(ms===1000)fn();};
 t.after(()=>{if(dialog.isConnected)q('[data-record="close"]')?.click();unlock();});
 return {q,dialog,read,claimed,waitLast,tick,deny:()=>{deny=true;},advance:()=>{now+=3000;},hold:()=>{hold=true;},unlock};
}
for (const kind of ['deny','advance']) {
 test('Late '+kind+' during verification cannot leave a withdrawn or expired station in the trip',async t=>{
  const f=await fixture(t);
  f.hold(); f.q('[data-trip="toggle"]').click(); await wait();
  assert.deepEqual(f.read,['a','a','a','b']);
  f[kind]();f.unlock();await wait();f.tick();await wait();
  const panel=f.q('[data-recording-trip]');
  if(f.dialog.isConnected && panel) assert.doesNotMatch(panel.textContent,/Old station|2 verified/);
 });
 test('Late '+kind+' after successful review cannot leave a withdrawn or expired station in the trip',async t=>{
  const f=await fixture(t);
  f.q('[data-trip="toggle"]').click();await wait();
  assert.match(f.q('[data-recording-trip]').textContent,/2 verified/);
  f[kind]();f.tick();await wait();
  const panel=f.q('[data-recording-trip]');
  if(f.dialog.isConnected && panel) assert.doesNotMatch(panel.textContent,/Old station|2 verified/);
 });
}

import {registerHooks} from 'node:module';
registerHooks({resolve(name,context,next){
 if(name==='hls.js' && context.parentURL?.includes('/views/liveRecordings.ts'))return {url:'data:text/javascript,'+encodeURIComponent('export default class {static isSupported(){return true;} static Events={ERROR:"error"}; on(){}loadSource(){}attachMedia(){}destroy(){} }'),shortCircuit:true};
 return next(name,context);
}});
for(const kind of ['advance','deny'])test('The previous shelf cannot stop another valid recording on '+kind,async t=>{
 const f=await fixture(t);
 f.q('[data-record="play"][data-value="1"]').click();await wait();await wait();
 assert.deepEqual(f.claimed,['b']);
 assert.ok(f.q('video'));
 f[kind]();f.tick();await wait();
 assert.ok(f.dialog.isConnected && f.q('video')?.isConnected,'unrelated previous shelf row stopped permitted playback');
});
for(const kind of ['advance','deny'])test('The actively playing recording still retires on '+kind,async t=>{
 const f=await fixture(t);
 f.q('[data-record="play"][data-value="0"]').click();await wait();await wait();
 assert.deepEqual(f.claimed,['a']);
 assert.ok(f.q('video'));
 f[kind]();f.tick();await wait();
 assert.equal(f.dialog.isConnected,false,'withdrawn current recording remained active');
});
