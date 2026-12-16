import { test } from "node:test";
import assert from "node:assert/strict";
import { existsSync } from "node:fs";
import { registerHooks } from "node:module";
import { fileURLToPath } from "node:url";
registerHooks({ resolve(specifier, context, next) {
  if (specifier.startsWith(".") && !/\.[a-z]+$/i.test(specifier) && context.parentURL) {
    const candidate = new URL(specifier + ".ts", context.parentURL);
    if (existsSync(fileURLToPath(candidate))) return { url: candidate.href, shortCircuit: true };
  }
  return next(specifier, context);
} });
const stored = new Map();
globalThis.localStorage = { getItem: (key) => stored.get(key) ?? null, setItem: (key, value) => stored.set(key, String(value)), removeItem: (key) => stored.delete(key) };
const { loadAddon, catalogRefs, supportsResource } = await import("./addon.ts");
const { AddonEditUnavailable, addAddon, blockNativeAccountProjection, captureAddonRemoval, registerAddonsSyncPusher, removeAddon, setNativeAccountProjection } = await import("./store.ts");
const { activeProfileId } = await import("./profiles.ts");
const base = { id: "synthetic", name: "Synthetic" };
const respond = (manifest) => { globalThis.fetch = async () => new Response(JSON.stringify(manifest), { status: 200 }); };

test("malformed known manifest fields fail admission before catalog/resource code can consume them", async () => {
  const invalid = [
    null, [], "manifest", { id: "missing-name" }, { ...base, name: 7 }, { ...base, version: null },
    { ...base, types: {} }, { ...base, types: [1] },
    { ...base, resources: { catalog: true } }, { ...base, resources: [null] }, { ...base, resources: [1] },
    { ...base, resources: [{ name: null }] }, { ...base, resources: [{ name: "catalog", types: "movie" }] },
    { ...base, resources: [{ name: "meta", idPrefixes: [1] }] },
    { ...base, catalogs: {} }, { ...base, catalogs: [null] }, { ...base, catalogs: [{ type: "movie", id: 1 }] },
    { ...base, catalogs: [{ type: "movie", id: "top", name: 7 }] },
    { ...base, catalogs: [{ type: "movie", id: "top", extra: {} }] },
    { ...base, catalogs: [{ type: "movie", id: "top", extra: [null] }] },
    { ...base, catalogs: [{ type: "movie", id: "top", extra: [{ name: "search", isRequired: "yes" }] }] },
    { ...base, catalogs: [{ type: "movie", id: "top", extra: [{ name: "genre", options: "Drama" }] }] },
    { ...base, catalogs: [{ type: "movie", id: "top", extra: [{ name: "genre", optionsLimit: 1.5 }] }] },
    { ...base, catalogs: [{ type: "movie", id: "top", extraSupported: {} }] },
    { ...base, catalogs: [{ type: "movie", id: "top", extraRequired: [7] }] },
  ];
  for (const [index, manifest] of invalid.entries()) {
    respond(manifest);
    await assert.rejects(loadAddon("https://synthetic.test/manifest.json"), /Not a valid add-on manifest/, `malformed fixture ${index}`);
  }
});

test("minimal optional/default fields remain admitted without rewriting the returned manifest", async () => {
  respond(base); const addon = await loadAddon("https://synthetic.test/manifest.json");
  assert.deepEqual(addon.manifest, base); assert.equal("version" in addon.manifest, false);
  assert.deepEqual(catalogRefs([addon]), []); assert.equal(supportsResource(addon, "catalog"), false);
});

test("valid resource/catalog DTOs retain documented nulls, unknown extensions and configured URL identity", async () => {
  const manifest = {
    ...base, version: "1.0.0", types: ["movie"], idPrefixes: null, description: null,
    resources: ["catalog", { name: "meta", types: ["movie"], idPrefixes: null, futureResource: { retained: true } }],
    catalogs: [{ type: "movie", id: "top", name: null, extraSupported: null, extraRequired: null,
      extra: [{ name: "genre", isRequired: false, options: null, optionsLimit: null, futureExtra: ["retained"] }], futureCatalog: { retained: true } }],
    behaviorHints: { configurable: true, futureHint: "retained" }, futureManifest: { retained: [null, 1, "value"] },
  };
  let requested; globalThis.fetch = async (url) => { requested = url; return new Response(JSON.stringify(manifest), { status: 200 }); };
  const expected = "https://EXAMPLE.test/SecretCase/manifest.json?config=Case%2BValue";
  const addon = await loadAddon("stremio://EXAMPLE.test/SecretCase/manifest.json?config=Case%2BValue");
  assert.equal(requested, expected); assert.equal(addon.transportUrl, expected);
  assert.deepEqual(addon.manifest, manifest); assert.equal(catalogRefs([addon]).length, 1);
  assert.equal(supportsResource(addon, "meta", "movie", "tt1"), true);
});

test("the real installation path rejects a malformed manifest without persisting any add-on", async () => {
  stored.clear(); respond({ ...base, resources: { catalog: true } });
  await assert.rejects(addAddon("https://synthetic.test/manifest.json"), /Not a valid add-on manifest/);
  assert.equal(stored.size, 0);
});

test("unavailable, pending or protected account profiles cannot request or mutate add-ons", async () => {
  stored.clear();
  const transportUrl = "https://private-addon.test/configured-secret/manifest.json";
  const profile = { id: activeProfileId(), binding: "original", pending: false, locked: false, kids: false };
  let fetches = 0, pushes = 0;
  registerAddonsSyncPusher(() => { pushes++; });
  globalThis.fetch = async () => { fetches++; return Response.json(base); };
  const initial = new Map(stored);
  try {
    blockNativeAccountProjection("account.example");
    for (const protection of [null, { pending: true }, { locked: true }, { kids: true }]) {
      if (protection) setNativeAccountProjection({ scope: "account.example", profiles: [{ ...profile, ...protection }] });
      await assert.rejects(addAddon(transportUrl), (error) => {
        assert.ok(error instanceof AddonEditUnavailable);
        assert.doesNotMatch(error.message, /configured-secret|invalid manifest/i);
        return true;
      });
      assert.equal(removeAddon(transportUrl), false);
    }
    assert.equal(fetches, 0);
    assert.equal(pushes, 0);
    assert.deepEqual(stored, initial);
  } finally {
    setNativeAccountProjection(null);
    registerAddonsSyncPusher(null);
  }
});

test("shared profiles can see Main's installations but cannot request, replace or remove them", async () => {
  stored.clear();
  const a = "https://same.test/Team/manifest.json", b = "https://same.test/team/manifest.json";
  const profile = { id: activeProfileId(), main: false, binding: "original", settings: { disabledAddons: [] } };
  const entries = [a, b].map(identity => ({ identity, live: true, addedAt: 1, removedAt: 0,
    addon: { transportUrl: identity, manifest: { ...base, future: { keep: true } } } }));
  const project = (shared) => setNativeAccountProjection({
    scope: "account.example", profiles: [profile], ownerAddons: shared ? entries : [],
    addonsByProfile: { [profile.id]: entries }, addonOrderByProfile: { [profile.id]: [a, b] },
  });
  let fetches = 0, pushes = [], finish;
  registerAddonsSyncPusher(hint => pushes.push(hint));
  globalThis.fetch = () => { fetches++; return new Promise(resolve => { finish = resolve; }); };
  const original = new Map(stored);
  try {
    project(true);
    assert.equal(removeAddon(a), false);
    await assert.rejects(addAddon(b), /Main/);
    assert.equal(fetches, 0);
    project(false);
    const attempt = addAddon(b);
    assert.equal(fetches, 1);
    project(true);
    finish(Response.json(base));
    await assert.rejects(attempt, AddonEditUnavailable);
    assert.deepEqual(stored, original);
    assert.deepEqual(pushes, []);
    project(false);
    assert.equal(removeAddon(b), true);
    assert.deepEqual(pushes, [{ removed: b }]);
    assert.equal(removeAddon(b), false, "an absent installation cannot create a new deletion");
    assert.equal(pushes.length, 1);
  } finally {
    setNativeAccountProjection(null);
    registerAddonsSyncPusher(null);
  }
});

test("same URL replacements and account changes retire the clicked installation", () => {
  stored.clear();
  const profile = { id: activeProfileId(), main: true, binding: "original", settings: { disabledAddons: [] } };
  const url = "https://same.test/manifest.json?case=One";
  function project(scope, addedAt, protectedFlag = false) {
    const entries = [{ identity: url, live: true, addedAt, removedAt: 0, addon:
      { transportUrl: url, manifest: { ...base, future: { version: addedAt } }, flags: { protected: protectedFlag } } }];
    setNativeAccountProjection({ scope, profiles: [profile], ownerAddons: entries,
      addonsByProfile: { [profile.id]: entries }, addonOrderByProfile: { [profile.id]: [url] } });
  }
  const pushes = [];
  registerAddonsSyncPusher(hint => pushes.push(hint));
  try {
    project("one", 1);
    const first = captureAddonRemoval();
    project("two", 1);
    assert.equal(removeAddon(url, () => first(url)), false);
    project("one", 2);
    assert.equal(removeAddon(url, () => first(url)), false);
    project("one", 3, true);
    assert.equal(removeAddon(url), false);
    assert.deepEqual(pushes, []);
    project("one", 4);
    const current = captureAddonRemoval();
    assert.equal(removeAddon(url, () => current(url)), true);
    assert.deepEqual(pushes, [{ removed: url }]);
  } finally {
    setNativeAccountProjection(null);
    registerAddonsSyncPusher(null);
  }
});

test("a delayed add-on manifest cannot persist into a rebound profile", async () => {
  stored.clear();
  const profile = { id: activeProfileId(), binding: "original", pending: false, locked: false, kids: false };
  const project = (binding) => setNativeAccountProjection({ scope: "account.example", profiles: [{ ...profile, binding }] });
  let finish, pushes = 0;
  registerAddonsSyncPusher(() => { pushes++; });
  globalThis.fetch = () => new Promise((resolve) => { finish = resolve; });
  const initial = new Map(stored);
  try {
    project("original");
    const attempt = addAddon("https://private-addon.test/manifest.json");
    const check = assert.rejects(attempt, /Account changed/);
    assert.equal(typeof finish, "function", "the original profile could start the request");
    project("new");
    finish(Response.json(base));
    await check;
    assert.equal(pushes, 0);
    assert.deepEqual(stored, initial);
  } finally {
    setNativeAccountProjection(null);
    registerAddonsSyncPusher(null);
  }
});
