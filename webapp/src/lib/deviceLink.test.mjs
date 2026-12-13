// The device link command codec: the web twin of DeviceLinkWire.swift and DeviceLinkWire.kt. Every case comes from
// scripts/tests/fixtures/device-link-vectors.json (fixed TEST keys only), so a command sealed on one device opens
// the same way on every other. Pure WebCrypto: no socket, relay, saved data or network.
import { test } from "node:test";
import assert from "node:assert/strict";
import { existsSync, readFileSync } from "node:fs";
import { registerHooks } from "node:module";
import { fileURLToPath } from "node:url";

registerHooks({
  resolve(specifier, context, next) {
    if (specifier.startsWith(".") && !/\.[a-z]+$/i.test(specifier) && context.parentURL) {
      const candidate = new URL(specifier + ".ts", context.parentURL);
      if (existsSync(fileURLToPath(candidate))) return { url: candidate.href, shortCircuit: true };
    }
    return next(specifier, context);
  },
});

const vectors = JSON.parse(
  readFileSync(new URL("../../../scripts/tests/fixtures/device-link-vectors.json", import.meta.url), "utf8"),
);
const link = await import("./deviceLink.ts");
const codec = await import("./deviceCodec.ts");

const bytes = (text) => codec.unb64url(text);
const utf8 = (text) => new TextEncoder().encode(text);
const text = (data) => new TextDecoder().decode(data);
const key = bytes(vectors.commandKey);
const identity = (name) => link.identityFromSeed(bytes(vectors.identities[name].seed));
const registry = new Map(vectors.registry.map((entry) => [entry.deviceId, bytes(entry.publicKey)]));
const options = (receiver) => ({
  key,
  receiverId: vectors.identities[receiver].deviceId,
  senderPublicKey: (id) => registry.get(id) ?? null,
});
const commandFor = (id) => link.parseCommand(utf8(vectors.commands.find((c) => c.id === id).canonical));

test("the vectors file is the one this twin reads", () => {
  assert.equal(vectors.schema, "vortx.device-link.vectors");
  assert.equal(vectors.version, 1);
});

test("constants, reasons and command types match the shared file", () => {
  assert.deepEqual(link.DEVICE_LINK, vectors.constants);
  assert.deepEqual([...link.DEVICE_LINK_REASONS], vectors.reasons);
  assert.deepEqual(link.DEVICE_LINK_COMMAND_FIELDS, vectors.commandTypes);
});

test("the command key comes from the account vault key and nothing shorter", async () => {
  assert.equal(codec.b64url(await link.commandKeyFromVault(bytes(vectors.vaultKey))), vectors.commandKey);
  assert.equal(await link.commandKeyFromVault(new Uint8Array(31)), null);
});

test("each test identity has the shared public key and a device id bound to it", async () => {
  for (const [name, expected] of Object.entries(vectors.identities)) {
    const id = await identity(name);
    assert.equal(codec.b64url(id.publicKey), expected.publicKey, name);
    assert.equal(id.deviceId, expected.deviceId, name);
    assert.equal(await link.deviceIdFor(id.publicKey), expected.deviceId, name);
  }
  assert.equal(await link.identityFromSeed(new Uint8Array(31)), null);
  assert.equal(await link.deviceIdFor(new Uint8Array(31)), null);
});

test("the next sequence never repeats, even after a restart that lost the counter", () => {
  for (const vector of vectors.nextSequence) {
    assert.equal(link.nextSequence(vector.previous, vector.nowMs), vector.next, JSON.stringify(vector));
  }
});

test("every command encodes to the shared canonical bytes and parses back", () => {
  for (const vector of vectors.commands) {
    const command = link.parseCommand(utf8(vector.canonical));
    assert.ok(command, vector.id);
    assert.equal(text(link.encodeCommand(command)), vector.canonical, vector.id);
  }
});

test("typed commands written by hand give the same bytes", () => {
  const cases = [
    ["seek", { type: "seek", positionMs: 754_321 }],
    ["subtitles off", { type: "subtitleTrack", trackId: null }],
    ["phone keyboard", { type: "keyboardText", text: 'Pâtisserie "rêve" \\ ⭐', submit: false }],
    ["open the title only", { type: "open", mediaId: "tt0111161" }],
    ["subtitle style", { type: "subtitleStyle", sizePercent: 120, textColor: "FFD60A", backgroundOpacityPercent: 40 }],
  ];
  for (const [id, command] of cases) {
    assert.equal(text(link.encodeCommand(command)), vectors.commands.find((c) => c.id === id).canonical, id);
  }
  assert.equal(link.encodeCommand({ type: "seek", positionMs: 1.5 }), null);
  assert.equal(link.encodeCommand({ type: "keyboardText", text: "\ud800", submit: false }), null);
  assert.equal(text(link.encodeCommand({ type: "open", mediaId: "tt1", videoId: undefined })), '{"mediaId":"tt1","type":"open"}');
  assert.equal(link.encodeCommand({ type: "play", extra: 1 }), null);
});

test("only a command's own members count, and a member named __proto__ is refused like any unknown member", () => {
  assert.equal(link.encodeCommand(JSON.parse('{"__proto__":1,"type":"play"}')), null);
  assert.equal(link.encodeCommand(Object.create({ type: "play" })), null);
  const inherited = Object.assign(Object.create({ sourceKey: "x" }), { type: "open", mediaId: "tt1" });
  assert.equal(text(link.encodeCommand(inherited)), '{"mediaId":"tt1","type":"open"}');
  assert.equal(link.parseCommand(utf8('{"__proto__":{"sourceKey":"x"},"mediaId":"tt1","type":"open"}')), null);
});

test("sealing with the fixed nonce gives the shared wire, byte for byte", async () => {
  const sender = await identity("sender");
  for (const vector of vectors.seal) {
    const sealed = await link.sealCommandUsingFixedNonce(
      link.parseCommand(utf8(vector.command)),
      { key, identity: sender, to: vector.to, sequence: vector.sequence, sentAtMs: vector.sentAtMs },
      bytes(vector.nonce),
    );
    assert.ok(sealed.ok, vector.id);
    assert.equal(sealed.value, vector.wire, vector.id);
  }
});

test("every open vector reaches the shared outcome", async () => {
  for (const vector of vectors.open) {
    const opened = await link.openCommand(vector.wire, options(vector.receiver));
    if (vector.outcome === "opened") {
      assert.ok(opened.ok, vector.id);
      assert.equal(opened.value.from, vector.from, vector.id);
      assert.equal(opened.value.sequence, vector.sequence, vector.id);
      assert.equal(opened.value.sentAtMs, vector.sentAtMs, vector.id);
      assert.equal(opened.value.nonce, vector.nonce, vector.id);
      assert.equal(text(link.encodeCommand(opened.value.command)), vector.command, vector.id);
    } else {
      assert.deepEqual(opened, { ok: false, reason: vector.outcome }, vector.id);
    }
  }
});

test("a wire over the size limit is tooLarge before anything is parsed", async () => {
  const limit = link.DEVICE_LINK.maxWireBytes;
  assert.deepEqual(await link.openCommand("{" + "a".repeat(limit), options("receiver")), { ok: false, reason: "tooLarge" });
  const wide = "é".repeat(limit / 2) + "a";
  assert.ok(wide.length <= limit, "under the limit in characters");
  assert.deepEqual(await link.openCommand(wide, options("receiver")), { ok: false, reason: "tooLarge" });
});

test("sealing refuses bad commands and bad headers without sending anything", async () => {
  const sender = await identity("sender");
  const to = vectors.identities.receiver.deviceId;
  const base = { key, identity: sender, to, sequence: 1, sentAtMs: 1 };
  const refused = async (command, overrides = {}) => (await link.sealCommand(command, { ...base, ...overrides }));
  assert.deepEqual(await refused({ type: "keyboardText", text: "a".repeat(513), submit: false }), { ok: false, reason: "invalidCommand" });
  assert.deepEqual(await refused({ type: "open", mediaId: "tt1", sourceKey: "a".repeat(4097) }), { ok: false, reason: "invalidCommand" });
  assert.deepEqual(await refused({ type: "play" }, { sequence: 0 }), { ok: false, reason: "malformed" });
  assert.deepEqual(await refused({ type: "play" }, { sentAtMs: Number.MAX_SAFE_INTEGER + 1 }), { ok: false, reason: "malformed" });
  assert.deepEqual(await refused({ type: "play" }, { to: to.slice(1) }), { ok: false, reason: "malformed" });
  assert.deepEqual(await refused({ type: "play" }, { key: new Uint8Array(16) }), { ok: false, reason: "malformed" });
});

test("a fresh identity round trips and random nonces differ every time", async () => {
  const fresh = await link.newIdentity();
  const receiver = await identity("receiver");
  const keys = new Map([[fresh.deviceId, fresh.publicKey]]);
  const open = { key, receiverId: receiver.deviceId, senderPublicKey: (id) => keys.get(id) ?? null };
  const nonces = new Set();
  for (let sequence = 1; sequence <= 8; sequence += 1) {
    const sealed = await link.sealCommand(commandFor("seek"), {
      key, identity: fresh, to: receiver.deviceId, sequence, sentAtMs: 1_765_432_100_000,
    });
    assert.ok(sealed.ok);
    const opened = await link.openCommand(sealed.value, open);
    assert.ok(opened.ok);
    assert.deepEqual(opened.value.command, { type: "seek", positionMs: 754_321 });
    nonces.add(opened.value.nonce);
  }
  assert.equal(nonces.size, 8);
});

test("replayed and stale commands are refused, in order, with the shared high water left behind", async () => {
  for (const scenario of vectors.replay) {
    const guard = new link.DeviceLinkReplayGuard(scenario.highWater);
    for (const [index, step] of scenario.steps.entries()) {
      const received = await link.receiveCommand(step.wire, options("receiver"), guard, step.nowMs);
      assert.equal(received.ok ? "opened" : received.reason, step.outcome, `${scenario.id} step ${index}`);
    }
    assert.deepEqual(guard.highWater, scenario.highWaterAfter, scenario.id);
  }
});

test("the guard forgets the least recently heard sender first but still remembers its nonces", () => {
  const guard = new link.DeviceLinkReplayGuard();
  for (const [index, step] of vectors.guard.steps.entries()) {
    const reason = guard.admit({ from: step.from, sequence: step.sequence, nonce: step.nonce, sentAtMs: step.sentAtMs }, step.nowMs);
    assert.equal(reason ?? "opened", step.outcome, `guard step ${index}`);
  }
  assert.deepEqual(guard.highWater, vectors.guard.highWaterAfter);
});

test("a refused open never records anything in the guard", async () => {
  const guard = new link.DeviceLinkReplayGuard();
  const notMine = vectors.open.find((v) => v.outcome === "notForThisDevice");
  assert.deepEqual(await link.receiveCommand(notMine.wire, options("other"), guard, 1_765_432_100_000), {
    ok: false, reason: "notForThisDevice",
  });
  assert.deepEqual(guard.highWater, {});
});
