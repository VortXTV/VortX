// The send-to-TV envelope: the web twin of SendToTVEnvelope.swift and SendToTvEnvelope.kt. Every case comes from
// scripts/tests/fixtures/send-to-tv-vectors.json (fixed TEST keys only), so details sent from a phone open the same
// way on Apple TV, Android TV and the LG and Samsung builds. Pure WebCrypto: no relay, saved data or network.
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
  readFileSync(new URL("../../../scripts/tests/fixtures/send-to-tv-vectors.json", import.meta.url), "utf8"),
);
const tv = await import("./sendToTv.ts");
const codec = await import("./deviceCodec.ts");

const bytes = (text) => codec.unb64url(text);
const utf8 = (text) => new TextEncoder().encode(text);
const text = (data) => new TextDecoder().decode(data);
const pair = (name) => tv.keyPairFromPrivateKey(bytes(vectors.keys[name].privateKey));
const payloadOf = (canonical) => {
  const parsed = tv.parsePayload(utf8(canonical));
  assert.ok(parsed.ok, canonical.slice(0, 80));
  return parsed.value;
};

test("the vectors file is the one this twin reads", () => {
  assert.equal(vectors.schema, "vortx.send-to-tv.vectors");
  assert.equal(vectors.version, 1);
});

test("constants, reasons and item types match the shared file", () => {
  assert.deepEqual(tv.SEND_TO_TV, vectors.constants);
  assert.deepEqual([...tv.SEND_TO_TV_REASONS], vectors.reasons);
  assert.deepEqual(tv.SEND_TO_TV_ITEM_FIELDS, vectors.itemTypes);
});

test("each test key pair has the shared public key", async () => {
  for (const [name, expected] of Object.entries(vectors.keys)) {
    assert.equal((await pair(name)).publicKey, expected.publicKey, name);
  }
  assert.equal(await tv.keyPairFromPrivateKey(new Uint8Array(31)), null);
});

test("the TV and the phone derive the same short matching code", async () => {
  for (const vector of vectors.matchCodes) {
    const onTv = await tv.matchCodeOnTv(await pair(vector.tv), vectors.keys[vector.sender].publicKey);
    const onPhone = await tv.matchCodeOnSender(await pair(vector.sender), vectors.keys[vector.tv].publicKey);
    assert.deepEqual(onTv, { ok: true, value: vector.matchCode });
    assert.deepEqual(onPhone, { ok: true, value: vector.matchCode });
  }
  assert.ok(tv.matchCodesEqual("969691", "969691"));
  assert.ok(!tv.matchCodesEqual("969691", "969692"));
  assert.ok(!tv.matchCodesEqual("969691", "96969"));
});

test("every payload encodes to the shared canonical bytes and parses back", () => {
  for (const vector of vectors.payloads) {
    const encoded = tv.encodePayload(payloadOf(vector.canonical));
    assert.ok(encoded.ok, vector.id);
    assert.equal(text(encoded.value), vector.canonical, vector.id);
  }
});

test("a payload written by hand gives the same bytes", () => {
  const encoded = tv.encodePayload({ items: [{ type: "addon", url: "http://192.168.1.20:7000/manifest.json" }] });
  assert.ok(encoded.ok);
  assert.equal(text(encoded.value), vectors.payloads.find((p) => p.id === "one add-on").canonical);
  const subtitle = payloadOf(vectors.payloads.find((p) => p.id === "one subtitle file").canonical).items[0];
  assert.equal(subtitle.type, "subtitleFile");
  assert.ok(subtitle.data instanceof Uint8Array);
  assert.match(text(subtitle.data), /Hello there\./);
  assert.equal(subtitle.language, undefined);
});

test("only an item's own members count, and a member named __proto__ is refused like any unknown member", () => {
  const addon = '{"type":"addon","url":"https://addon.example/manifest.json"}';
  const withProto = JSON.parse('{"__proto__":1,' + addon.slice(1));
  assert.deepEqual(tv.encodePayload({ items: [withProto] }), { ok: false, reason: "invalidPayload" });
  const inherited = Object.create(JSON.parse(addon));
  assert.deepEqual(tv.encodePayload({ items: [inherited] }), { ok: false, reason: "invalidPayload" });
});

test("sealing with the fixed keys gives the shared envelope and code", async () => {
  for (const vector of vectors.seal) {
    const sealed = await tv.sealForTvUsingFixedKeys(
      payloadOf(vector.payload), vectors.keys.tv.publicKey, bytes(vectors.keys.sender.privateKey), bytes(vector.nonce),
    );
    assert.deepEqual(sealed, { ok: true, value: { envelope: vector.envelope, matchCode: vector.matchCode } }, vector.id);
  }
});

test("every open vector reaches the shared outcome", async () => {
  for (const vector of vectors.open) {
    const opened = await tv.openOnTv(vector.envelope, await pair(vector.tv));
    if (vector.outcome === "opened") {
      assert.ok(opened.ok, vector.id);
      assert.equal(opened.value.matchCode, vector.matchCode, vector.id);
      assert.equal(opened.value.senderPublicKey, vectors.keys.sender.publicKey, vector.id);
      const again = tv.encodePayload(opened.value.payload);
      assert.equal(text(again.value), vector.payload, vector.id);
    } else {
      assert.deepEqual(opened, { ok: false, reason: vector.outcome }, vector.id);
    }
  }
});

test("an envelope over the size limit is tooLarge before anything is parsed", async () => {
  const limit = tv.SEND_TO_TV.maxEnvelopeBytes;
  assert.deepEqual(await tv.openOnTv("a".repeat(limit + 1), await pair("tv")), { ok: false, reason: "tooLarge" });
});

test("a subtitle file at the limit travels, one byte more is refused before sealing", async () => {
  const limit = tv.SEND_TO_TV.maxSubtitleBytes;
  const tvPair = await pair("tv");
  const file = (size) => ({ items: [{ type: "subtitleFile", fileName: "Big.ass", data: new Uint8Array(size).fill(65) }] });
  const sealed = await tv.sealForTv(file(limit), tvPair.publicKey);
  assert.ok(sealed.ok);
  const opened = await tv.openOnTv(sealed.value.envelope, tvPair);
  assert.ok(opened.ok);
  assert.equal(opened.value.payload.items[0].data.length, limit);
  assert.equal(opened.value.matchCode, sealed.value.matchCode);
  assert.deepEqual(await tv.sealForTv(file(limit + 1), tvPair.publicKey), { ok: false, reason: "invalidPayload" });
});

test("sealing refuses bad payloads and bad TV keys", async () => {
  const tvKey = vectors.keys.tv.publicKey;
  const refused = async (items, key = tvKey) => tv.sealForTv({ items }, key);
  assert.deepEqual(await refused([]), { ok: false, reason: "invalidPayload" });
  assert.deepEqual(await refused([{ type: "addon", url: "ftp://addon.example/manifest.json" }]), { ok: false, reason: "invalidPayload" });
  assert.deepEqual(await refused([{ type: "apiKey", service: "tmdb", key: "a b" }]), { ok: false, reason: "invalidPayload" });
  assert.deepEqual(await refused([{ type: "addon", url: "https://a.example/x" }], codec.b64url(new Uint8Array(32))), { ok: false, reason: "badKey" });
  assert.deepEqual(await refused([{ type: "addon", url: "https://a.example/x" }], "short"), { ok: false, reason: "malformed" });
  const usenet = { type: "usenetProvider", name: "N", host: "news.example.net", port: 563, useSSL: true,
    username: "u", password: "\ud800", maxConnections: 4 };
  assert.deepEqual(await refused([usenet]), { ok: false, reason: "invalidPayload" });
});

test("fresh keys on both sides round trip and agree on the code", async () => {
  const session = await tv.newKeyPair();
  const payload = payloadOf(vectors.payloads.find((p) => p.id === "everything at once").canonical);
  const sealed = await tv.sealForTv(payload, session.publicKey);
  assert.ok(sealed.ok);
  assert.match(sealed.value.matchCode, /^[0-9]{6}$/);
  const opened = await tv.openOnTv(sealed.value.envelope, session);
  assert.ok(opened.ok);
  assert.equal(opened.value.matchCode, sealed.value.matchCode);
  assert.deepEqual(tv.encodePayload(opened.value.payload), tv.encodePayload(payload));
  const other = await tv.newKeyPair();
  assert.deepEqual(await tv.openOnTv(sealed.value.envelope, other), { ok: false, reason: "unreadable" });
});
