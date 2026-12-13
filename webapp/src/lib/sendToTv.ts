// Send to TV: the end to end envelope that carries usenet servers, indexers, add-on addresses, API keys and a
// subtitle file from a phone to a TV, so nobody types a password with a remote. The web twin of
// SendToTVEnvelope.swift and SendToTvEnvelope.kt, held to the same bytes by
// scripts/tests/fixtures/send-to-tv-vectors.json.
//
// It reuses the existing pairing primitive (X25519, HKDF-SHA256, AES-256-GCM with the nonce in front, as in
// vault.ts) under its own salt and info, with both public keys bound into the derivation. The TV shows a QR code
// carrying its one time public key; the phone seals to it and both screens show a six digit matching code derived
// from the shared secret, so a relay that swapped keys cannot make the codes agree. The TV saves nothing until the
// viewer confirms the codes match, and drops its private key after the first accepted envelope.
//
// Dark: nothing in the app imports this yet. The relay that would carry the envelope does not exist.

import {
  aesGcmOpen,
  aesGcmSeal,
  b64url,
  canonicalEncode,
  canonicalParse,
  concatBytes,
  constantTimeEqualsText,
  hkdfSha256,
  importRawPrivateKey,
  inRange,
  isBlank,
  isBoundedText,
  isPlainObject,
  isPrintableAscii,
  isSafeInteger,
  ok,
  ownMembers,
  randomBytes,
  refuse,
  setMember,
  unb64url,
  utf8,
  type CanonicalValue,
  type CodecResult,
} from "./deviceCodec";

export const SEND_TO_TV = Object.freeze({
  version: 1,
  salt: "vortx-send-to-tv-salt-v1",
  info: "vortx-send-to-tv-v1",
  matchInfo: "vortx-send-to-tv-match-v1",
  aad: "vortx/send-to-tv/v1",
  matchDigits: 6,
  publicKeyBytes: 32,
  nonceBytes: 12,
  tagBytes: 16,
  maxPayloadBytes: 3_145_728,
  maxEnvelopeBytes: 4_195_328,
  maxSubtitleBytes: 2_097_152,
  maxItems: 32,
  maxUsenetProviders: 16,
  // What the indexer stores on every TV hold: 8 indexers, names up to 100 bytes. Server names share the name limit.
  maxIndexers: 8,
  maxAddons: 30,
  maxSubtitleFiles: 1,
  maxNameBytes: 100,
  maxHostBytes: 253,
  maxCredentialBytes: 256,
  maxUrlBytes: 2048,
  maxApiKeyBytes: 512,
  maxFileNameBytes: 255,
  maxConnections: 100,
  apiKeyServices: Object.freeze(["allDebrid", "fanart", "mdblist", "premiumize", "realDebrid", "skipdb", "tmdb", "torBox"]),
});

export const SEND_TO_TV_REASONS = ["malformed", "unsupportedVersion", "tooLarge", "badKey", "unreadable", "invalidPayload"] as const;
export type SendToTvReason = (typeof SEND_TO_TV_REASONS)[number];

const fields = (required: string[], optional: string[] = []) =>
  Object.freeze({ required: Object.freeze(required), optional: Object.freeze(optional) });

/** Every item type with its required and optional fields (besides `type`). */
export const SEND_TO_TV_ITEM_FIELDS = Object.freeze({
  usenetProvider: fields(["host", "maxConnections", "name", "password", "port", "useSSL", "username"]),
  indexer: fields(["apiKey", "endpoint", "name"]),
  addon: fields(["url"]),
  apiKey: fields(["key", "service"]),
  subtitleFile: fields(["data", "fileName"], ["language"]),
});
type ItemType = keyof typeof SEND_TO_TV_ITEM_FIELDS;

export type ApiKeyService = "allDebrid" | "fanart" | "mdblist" | "premiumize" | "realDebrid" | "skipdb" | "tmdb" | "torBox";
export type SendToTvItem =
  | { type: "usenetProvider"; name: string; host: string; port: number; useSSL: boolean; username: string; password: string;
    maxConnections: number }
  | { type: "indexer"; name: string; endpoint: string; apiKey: string }
  | { type: "addon"; url: string }
  | { type: "apiKey"; service: ApiKeyService; key: string }
  | { type: "subtitleFile"; fileName: string; language?: string; data: Uint8Array };

/** Array order is kept: the first usenet server stays the primary on the TV. */
export interface SendToTvPayload {
  items: SendToTvItem[];
}

/** A one time X25519 key pair: the TV's session, or a phone's key for one send. */
export interface SendToTvKeyPair {
  readonly publicKey: string;
  readonly privateKey: CryptoKey;
}

export interface SendToTvSealed {
  envelope: string;
  matchCode: string;
}

export interface SendToTvOpened {
  payload: SendToTvPayload;
  matchCode: string;
  senderPublicKey: string;
}

// ---- payload rules ----

const isName = (value: unknown): value is string =>
  isBoundedText(value, 1, SEND_TO_TV.maxNameBytes) && !isBlank(value);

function isBareHost(value: unknown): boolean {
  if (typeof value !== "string" || value.length < 1 || value.length > SEND_TO_TV.maxHostBytes || !isPrintableAscii(value)) {
    return false;
  }
  return value.split(".").every((label) =>
    label.length >= 1 && label.length <= 63 && !label.startsWith("-") && !label.endsWith("-") && /^[A-Za-z0-9-]+$/.test(label));
}

function isUrl(value: unknown, schemes: readonly string[]): boolean {
  if (typeof value !== "string" || value.length > SEND_TO_TV.maxUrlBytes || !isPrintableAscii(value)) return false;
  return schemes.some((scheme) => value.startsWith(scheme) && value.length > scheme.length && value[scheme.length] !== "/");
}

const isAsciiKey = (value: unknown, maximum: number): boolean =>
  typeof value === "string" && value.length >= 1 && value.length <= maximum && isPrintableAscii(value);

function isValidItem(value: CanonicalValue): boolean {
  if (!isPlainObject(value)) return false;
  const item = ownMembers(value);
  if (typeof item.type !== "string" || !Object.prototype.hasOwnProperty.call(SEND_TO_TV_ITEM_FIELDS, item.type)) return false;
  const shape = SEND_TO_TV_ITEM_FIELDS[item.type as ItemType];
  const present = Object.keys(item).filter((key) => key !== "type");
  if (!shape.required.every((key) => present.includes(key))) return false;
  if (!present.every((key) => shape.required.includes(key) || shape.optional.includes(key))) return false;
  const limits = SEND_TO_TV;
  switch (item.type as ItemType) {
    case "usenetProvider":
      return isName(item.name) && isBareHost(item.host) && inRange(item.port, 1, 65_535) && typeof item.useSSL === "boolean"
        && inRange(item.maxConnections, 1, limits.maxConnections)
        && isBoundedText(item.username, 1, limits.maxCredentialBytes) && isBoundedText(item.password, 1, limits.maxCredentialBytes);
    case "indexer":
      return isName(item.name) && isUrl(item.endpoint, ["https://"]) && isAsciiKey(item.apiKey, limits.maxCredentialBytes);
    case "addon":
      return isUrl(item.url, ["https://", "http://"]);
    case "apiKey":
      return typeof item.service === "string" && limits.apiKeyServices.includes(item.service)
        && isAsciiKey(item.key, limits.maxApiKeyBytes);
    case "subtitleFile": {
      const data = typeof item.data === "string" ? unb64url(item.data) : null;
      const name = item.fileName;
      return isBoundedText(name, 1, limits.maxFileNameBytes) && !isBlank(name) && !name.includes("/")
        && !name.includes("\\") && name !== "." && name !== ".."
        && (item.language === undefined || (typeof item.language === "string" && /^[A-Za-z0-9-]{2,35}$/.test(item.language)))
        && data !== null && data.length >= 1 && data.length <= limits.maxSubtitleBytes;
    }
  }
}

/** Null when the canonical payload object is a valid v1 payload, otherwise why it is refused. */
function payloadReason(payload: CanonicalValue | undefined): SendToTvReason | null {
  if (!isPlainObject(payload) || !isSafeInteger(payload.v) || payload.v < 1) return "invalidPayload";
  if (payload.v !== SEND_TO_TV.version) return "unsupportedVersion";
  const items = payload.items;
  const keys = Object.keys(payload).sort();
  if (keys.join(",") !== "items,v" || !Array.isArray(items) || items.length < 1 || items.length > SEND_TO_TV.maxItems) {
    return "invalidPayload";
  }
  if (!items.every(isValidItem)) return "invalidPayload";
  const typed = items as { [key: string]: CanonicalValue }[];
  const count = (type: ItemType) => typed.filter((item) => item.type === type).length;
  const services = typed.filter((item) => item.type === "apiKey").map((item) => item.service);
  const urls = typed.filter((item) => item.type === "addon").map((item) => item.url);
  if (count("usenetProvider") > SEND_TO_TV.maxUsenetProviders || count("indexer") > SEND_TO_TV.maxIndexers
    || count("addon") > SEND_TO_TV.maxAddons || count("subtitleFile") > SEND_TO_TV.maxSubtitleFiles
    || new Set(services).size !== services.length || new Set(urls).size !== urls.length) {
    return "invalidPayload";
  }
  return null;
}

function toCanonicalItem(item: SendToTvItem): CanonicalValue | undefined {
  if (typeof item !== "object" || item === null || Array.isArray(item)) return undefined;
  const isSubtitle = item.type === "subtitleFile";
  const plain: { [key: string]: CanonicalValue } = {};
  for (const [key, value] of Object.entries(item) as [string, unknown][]) {
    if (value === undefined) continue;
    if (value instanceof Uint8Array) {
      if (!isSubtitle || key !== "data") return undefined;
      plain.data = b64url(value);
    } else {
      setMember(plain, key, value as CanonicalValue);
    }
  }
  return plain;
}

function fromCanonicalItem(item: { [key: string]: CanonicalValue }): SendToTvItem {
  if (item.type !== "subtitleFile") return item as unknown as SendToTvItem;
  const file: SendToTvItem = { type: "subtitleFile", fileName: item.fileName as string, data: unb64url(item.data as string)! };
  if (typeof item.language === "string") file.language = item.language;
  return file;
}

/** The canonical bytes of a valid payload, or why it cannot travel. An `undefined` optional field counts as absent. */
export function encodePayload(payload: SendToTvPayload): CodecResult<Uint8Array, SendToTvReason> {
  if (!isPlainObject(payload) || !Array.isArray(payload.items)) return refuse("invalidPayload");
  const items = payload.items.map(toCanonicalItem);
  if (items.some((item) => item === undefined)) return refuse("invalidPayload");
  const plain = { items: items as CanonicalValue[], v: SEND_TO_TV.version };
  const reason = payloadReason(plain);
  if (reason !== null) return refuse(reason);
  const encoded = canonicalEncode(plain);
  if (encoded === null) return refuse("invalidPayload");
  return encoded.length > SEND_TO_TV.maxPayloadBytes ? refuse("tooLarge") : ok(encoded);
}

/** The payload in `bytes` when they are its exact canonical form and every item is in bounds. */
export function parsePayload(bytes: Uint8Array): CodecResult<SendToTvPayload, SendToTvReason> {
  if (bytes.length > SEND_TO_TV.maxPayloadBytes) return refuse("tooLarge");
  const value = canonicalParse(bytes);
  const reason = payloadReason(value);
  if (reason !== null) return refuse(reason);
  const items = (value as { items: { [key: string]: CanonicalValue }[] }).items;
  return ok({ items: items.map(fromCanonicalItem) });
}

// ---- keys ----

/** X25519 public keys must be canonical: the top bit clear and the value below 2^255 - 19. */
function isCanonicalPublicKey(key: Uint8Array): boolean {
  if (key.length !== SEND_TO_TV.publicKeyBytes || (key[31] & 0x80) !== 0) return false;
  if (key[31] !== 0x7f || key[0] < 0xed) return true;
  for (let i = 1; i < 31; i += 1) if (key[i] !== 0xff) return true;
  return false;
}

export async function newKeyPair(): Promise<SendToTvKeyPair> {
  const pair = (await crypto.subtle.generateKey({ name: "X25519" }, false, ["deriveBits"])) as CryptoKeyPair;
  const publicKey = new Uint8Array(await crypto.subtle.exportKey("raw", pair.publicKey));
  return { publicKey: b64url(publicKey), privateKey: pair.privateKey };
}

/** Restores a key pair from its raw 32 byte private key (fixtures), or null for any other size. */
export async function keyPairFromPrivateKey(raw: Uint8Array): Promise<SendToTvKeyPair | null> {
  const imported = await importRawPrivateKey("X25519", raw, ["deriveBits"]);
  return imported ? { publicKey: b64url(imported.publicKey), privateKey: imported.privateKey } : null;
}

async function sharedSecret(ours: CryptoKey, peer: Uint8Array): Promise<Uint8Array | null> {
  if (!isCanonicalPublicKey(peer)) return null;
  try {
    const peerKey = await crypto.subtle.importKey("raw", peer as BufferSource, { name: "X25519" }, false, []);
    const secret = new Uint8Array(await crypto.subtle.deriveBits({ name: "X25519", public: peerKey }, ours, 256));
    return secret.some((byte) => byte !== 0) ? secret : null;
  } catch {
    return null;
  }
}

async function derive(secret: Uint8Array, tvPublic: Uint8Array, senderPublic: Uint8Array): Promise<{ key: Uint8Array; matchCode: string }> {
  const salt = utf8(SEND_TO_TV.salt);
  const key = await hkdfSha256(secret, salt, concatBytes(utf8(SEND_TO_TV.info), tvPublic, senderPublic), 32);
  const code = await hkdfSha256(secret, salt, concatBytes(utf8(SEND_TO_TV.matchInfo), tvPublic, senderPublic), 4);
  const number = ((code[0] << 24) >>> 0) + (code[1] << 16) + (code[2] << 8) + code[3];
  const modulus = 10 ** SEND_TO_TV.matchDigits;
  return { key, matchCode: String(number % modulus).padStart(SEND_TO_TV.matchDigits, "0") };
}

async function matchCode(ours: SendToTvKeyPair, peerText: string, oursIsTv: boolean): Promise<CodecResult<string, SendToTvReason>> {
  const own = unb64url(ours.publicKey);
  const peer = unb64url(peerText);
  if (own?.length !== SEND_TO_TV.publicKeyBytes || peer?.length !== SEND_TO_TV.publicKeyBytes) return refuse("malformed");
  const secret = await sharedSecret(ours.privateKey, peer);
  if (secret === null) return refuse("badKey");
  const derived = oursIsTv ? await derive(secret, own, peer) : await derive(secret, peer, own);
  return ok(derived.matchCode);
}

/** The code the TV shows once a phone's public key arrives. */
export function matchCodeOnTv(tv: SendToTvKeyPair, senderPublicKey: string): Promise<CodecResult<string, SendToTvReason>> {
  return matchCode(tv, senderPublicKey, true);
}

/** The code the phone shows for the TV it scanned. */
export function matchCodeOnSender(sender: SendToTvKeyPair, tvPublicKey: string): Promise<CodecResult<string, SendToTvReason>> {
  return matchCode(sender, tvPublicKey, false);
}

/** For a screen that asks the viewer to type the other screen's code: compares without an early exit. */
export function matchCodesEqual(a: string, b: string): boolean {
  return constantTimeEqualsText(a, b);
}

// ---- sealing and opening ----

async function seal(
  payload: SendToTvPayload,
  tvPublicKey: string,
  sender: SendToTvKeyPair,
  nonce: Uint8Array,
): Promise<CodecResult<SendToTvSealed, SendToTvReason>> {
  const tvPublic = unb64url(tvPublicKey);
  const senderPublic = unb64url(sender.publicKey);
  if (tvPublic?.length !== SEND_TO_TV.publicKeyBytes || senderPublic?.length !== SEND_TO_TV.publicKeyBytes
    || nonce.length !== SEND_TO_TV.nonceBytes) {
    return refuse("malformed");
  }
  const plain = encodePayload(payload);
  if (!plain.ok) return plain;
  const secret = await sharedSecret(sender.privateKey, tvPublic);
  if (secret === null) return refuse("badKey");
  const { key, matchCode: code } = await derive(secret, tvPublic, senderPublic);
  const box = concatBytes(nonce, await aesGcmSeal(key, nonce, plain.value, utf8(SEND_TO_TV.aad)));
  const envelope = canonicalEncode({ box: b64url(box), sender: sender.publicKey, v: SEND_TO_TV.version });
  if (envelope === null) return refuse("malformed");
  return ok({ envelope: new TextDecoder().decode(envelope), matchCode: code });
}

/** Phone side: seals the payload to the TV's scanned public key with a fresh key pair and nonce. */
export async function sealForTv(payload: SendToTvPayload, tvPublicKey: string): Promise<CodecResult<SendToTvSealed, SendToTvReason>> {
  return seal(payload, tvPublicKey, await newKeyPair(), randomBytes(SEND_TO_TV.nonceBytes));
}

/** Shared vectors only: a fixed sender key and nonce make the envelope repeatable, which the app must never be. */
export async function sealForTvUsingFixedKeys(
  payload: SendToTvPayload,
  tvPublicKey: string,
  senderPrivateKey: Uint8Array,
  nonce: Uint8Array,
): Promise<CodecResult<SendToTvSealed, SendToTvReason>> {
  const sender = await keyPairFromPrivateKey(senderPrivateKey);
  return sender ? seal(payload, tvPublicKey, sender, nonce) : refuse("badKey");
}

/** TV side: opens an envelope with the session key pair shown in the QR code. */
export async function openOnTv(envelopeText: string, tv: SendToTvKeyPair): Promise<CodecResult<SendToTvOpened, SendToTvReason>> {
  if (envelopeText.length > SEND_TO_TV.maxEnvelopeBytes) return refuse("tooLarge");
  const data = utf8(envelopeText);
  if (data.length > SEND_TO_TV.maxEnvelopeBytes) return refuse("tooLarge");
  const envelope = canonicalParse(data);
  if (!isPlainObject(envelope) || !isSafeInteger(envelope.v) || envelope.v < 1) return refuse("malformed");
  if (envelope.v !== SEND_TO_TV.version) return refuse("unsupportedVersion");
  if (Object.keys(envelope).sort().join(",") !== "box,sender,v") return refuse("malformed");
  const sender = typeof envelope.sender === "string" ? unb64url(envelope.sender) : null;
  const box = typeof envelope.box === "string" ? unb64url(envelope.box) : null;
  const overhead = SEND_TO_TV.nonceBytes + SEND_TO_TV.tagBytes;
  if (sender?.length !== SEND_TO_TV.publicKeyBytes || !box || box.length < overhead + 1
    || box.length > overhead + SEND_TO_TV.maxPayloadBytes) {
    return refuse("malformed");
  }
  const tvPublic = unb64url(tv.publicKey);
  if (tvPublic?.length !== SEND_TO_TV.publicKeyBytes) return refuse("badKey");
  const secret = await sharedSecret(tv.privateKey, sender);
  if (secret === null) return refuse("badKey");
  const { key, matchCode: code } = await derive(secret, tvPublic, sender);
  const nonce = box.subarray(0, SEND_TO_TV.nonceBytes);
  const plain = await aesGcmOpen(key, nonce, box.subarray(SEND_TO_TV.nonceBytes), utf8(SEND_TO_TV.aad));
  if (plain === null) return refuse("unreadable");
  const payload = parsePayload(plain);
  if (!payload.ok) return payload;
  return ok({ payload: payload.value, matchCode: code, senderPublicKey: envelope.sender as string });
}
