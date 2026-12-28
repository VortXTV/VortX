import assert from "node:assert/strict";
import test from "node:test";
import { fresh, session, seedOwned } from "./auth-adoption.fixtures.mjs";

for (const native of [false, true]) {
  test("a cold account reset retires named presets and receiver permissions on the " + (native ? "synced" : "local") + " profile", async () => {
    async function launch(byte, prior) {
      const { local, query, vault } = await fresh();
      if (prior) for (const [key, value] of prior.values) local.setItem(key, value);
      const owner = session("test-viewer", byte);
      seedOwned(owner);
      vault.startSessionAuthority();
      const use = name => import("./" + name + ".ts" + query);
      const profiles = await use("profiles"), store = await use("store");
      if (native) {
        const scope = "account." + owner.account.id;
        const profile = { id: "main", name: "Main", binding: "a", main: true, kids: false, look: {}, restricted: false };
        local.setItem("vortx.web.activeProfile.v1." + scope, "main");
        profiles.setNativeProfiles(scope, [profile]);
        store.setNativeAccountProjection({ scope, profiles: [profile] });
      } else {
        local.setItem("vortx.web.profiles.v1", JSON.stringify([{ id: "main", name: "Main", look: {} }]));
        local.setItem("vortx.web.activeProfile.v1", "main");
      }
      const editor = (await use("captionStyle")).captionEditor();
      const sound = (await use("nightSound")).soundSettings((await use("viewerLocal")).viewerLocal("night-sound"));
      assert.ok(editor.current() && editor.presets() && sound.current());
      return { local, editor, sound };
    }
    const before = await launch(1);
    before.editor.edit("preset:new");
    before.editor.edit("preset:confirm", "Saved name");
    assert.ok(before.sound.save({ ...before.sound.value, enabled: true, ceiling: 65, codecs: 7 }));
    const same = await launch(1, before.local);
    assert.equal(same.editor.presets().rows[0].name, "Saved name");
    assert.equal(same.sound.value.codecs, 7);
    const reset = await launch(2, same.local);
    assert.equal(reset.editor.presets().rows.length, 0);
    assert.equal(reset.sound.value.codecs, 0);
    assert.equal(reset.sound.value.enabled, false);
    reset.editor.edit("preset:new");
    reset.editor.edit("preset:confirm", "New owner");
    assert.deepEqual(reset.editor.presets().rows.map(row => row.name), ["New owner"]);
  });
}
