import test from "node:test";
import assert from "node:assert/strict";
import { registerHooks } from "node:module";

// A separate tab with no prior profiles. Reads work, but its first attempted roster write hits quota.
registerHooks({ resolve(specifier, context, next) {
  if (specifier.startsWith(".") && !/\.[a-z]+$/i.test(specifier) && context.parentURL) {
    return { url: new URL(specifier + ".ts", context.parentURL).href, shortCircuit: true };
  }
  return next(specifier,context);
} });
const addon = { transportUrl:"https://test.invalid/private/manifest.json", manifest:{id:"test",name:"Test"} };
const values = new Map([["vortx.web.addons.v1",JSON.stringify([addon.transportUrl])]]);
const writes = [];
globalThis.localStorage = { getItem:k=>values.get(k)??null, setItem(k) { writes.push(k); throw Error("quota"); } };
globalThis.sessionStorage = { getItem:()=>null };
const { addonOrder } = await import("./addonOrder.ts");
const { activeProfile } = await import("./profiles.ts");

test("a first temporary guest can use the installed default without saving an order or borrowing a profile", () => {
  activeProfile();
  const order=addonOrder([addon],"stream");
  assert.deepEqual(order.addons,[addon]);
  assert.ok(order.current());
  assert.equal(order.editable,false);
  assert.equal(order.save([addon]),false);
  assert.deepEqual(writes,["vortx.web.profiles.v1"]);
  values.set("vortx.web.activeProfile.v1","removed");
  assert.equal(order.current(),false);
  assert.deepEqual(addonOrder([addon],"search").addons,[]);
  values.delete("vortx.web.activeProfile.v1");
  assert.equal(order.current(),false,"once retired, never reused");
});
