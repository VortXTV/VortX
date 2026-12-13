// Device link: one versioned, sealed command codec so a phone, a browser or a Mac can drive another VortX device
// on the same account. The web twin of DeviceLinkWire.swift and DeviceLinkWire.kt, held to the same bytes by
// scripts/tests/fixtures/device-link-vectors.json.
//
// A command is canonical JSON sealed with AES-256-GCM under a key derived from the account vault key (HKDF-SHA256
// with its own salt and info), so the relay only ever sees routing data. The clear header (sender, receiver,
// sequence, send time, nonce) is the AES-GCM additional data and is signed with the sending device's Ed25519 key, so
// the relay can neither read, forge, redirect nor reorder a command. The receiver checks the signature against the
// key whose hash is the sender's device id, and a replay guard refuses anything stale, out of order or seen before.
//
// Dark: nothing in the app imports this yet. The account relay, the device registry and the remote control screens
// come later; the flag that would turn them on does not exist.

import {
  aesGcmOpen,
  aesGcmSeal,
  b64url,
  canonicalEncode,
  canonicalParse,
  constantTimeEqualsText,
  hkdfSha256,
  importRawPrivateKey,
  inRange,
  isBoundedText,
  isPlainObject,
  isPrintableAscii,
  isSafeInteger,
  MAX_SAFE_INTEGER,
  ok,
  ownMembers,
  randomBytes,
  refuse,
  sha256,
  unb64url,
  utf8,
  type CanonicalValue,
  type CodecResult,
} from "./deviceCodec";

export const DEVICE_LINK = Object.freeze({
  version: 1,
  keySalt: "vortx-device-link-salt-v1",
  keyInfo: "vortx-device-link-v1",
  domain: "vortx/device-link/v1",
  deviceIdDomain: "vortx/device-link/device/v1\n",
  deviceIdBytes: 16,
  nonceBytes: 12,
  tagBytes: 16,
  signatureBytes: 64,
  publicKeyBytes: 32,
  maxCommandBytes: 8192,
  maxWireBytes: 16_384,
  freshnessWindowMs: 120_000,
  nonceMemory: 1024,
  senderMemory: 64,
  maxPositionMs: 86_400_000,
  maxSubtitleDelayMs: 600_000,
  maxSleepMinutes: 720,
  maxIdBytes: 256,
  maxSourceKeyBytes: 4096,
  maxTrackIdBytes: 128,
  maxKeyboardBytes: 512,
  subtitleSizePercent: Object.freeze([50, 300]),
  backgroundOpacityPercent: Object.freeze([0, 100]),
  audioPresets: Object.freeze(["normal", "dialogue", "night"]),
  maxSafeInteger: MAX_SAFE_INTEGER,
});

export const DEVICE_LINK_REASONS = [
  "malformed", "unsupportedVersion", "tooLarge", "notForThisDevice", "unknownSender", "badSignature",
  "unreadable", "invalidCommand", "stale", "replayed",
] as const;
export type DeviceLinkReason = (typeof DEVICE_LINK_REASONS)[number];

const none: readonly string[] = Object.freeze([]);
const fields = (required: readonly string[], optional: readonly string[] = none) =>
  Object.freeze({ required: Object.freeze([...required]), optional: Object.freeze([...optional]) });

/** Every command type with its required and optional fields (besides `type`). */
export const DEVICE_LINK_COMMAND_FIELDS = Object.freeze({
  play: fields(none), pause: fields(none), stop: fields(none),
  seek: fields(["positionMs"]), seekBy: fields(["deltaMs"]),
  open: fields(["mediaId"], ["positionMs", "sourceKey", "videoId"]),
  nextEpisode: fields(none), previousEpisode: fields(none), skipIntro: fields(none),
  audioTrack: fields(["trackId"]), subtitleTrack: fields(["trackId"]), subtitleDelay: fields(["delayMs"]),
  subtitleStyle: fields(none, ["backgroundOpacityPercent", "sizePercent", "textColor"]),
  audioPreset: fields(["preset"]), sleepTimer: fields(["minutes"]),
  keyboardText: fields(["submit", "text"]), movePlaybackHere: fields(none),
});
type CommandType = keyof typeof DEVICE_LINK_COMMAND_FIELDS;

export type AudioPreset = "normal" | "dialogue" | "night";
export type DeviceLinkCommand =
  | { type: "play" } | { type: "pause" } | { type: "stop" }
  | { type: "seek"; positionMs: number }
  | { type: "seekBy"; deltaMs: number }
  | { type: "open"; mediaId: string; videoId?: string; sourceKey?: string; positionMs?: number }
  | { type: "nextEpisode" } | { type: "previousEpisode" } | { type: "skipIntro" }
  | { type: "audioTrack"; trackId: string }
  | { type: "subtitleTrack"; trackId: string | null }
  | { type: "subtitleDelay"; delayMs: number }
  | { type: "subtitleStyle"; sizePercent?: number; textColor?: string; backgroundOpacityPercent?: number }
  | { type: "audioPreset"; preset: AudioPreset }
  | { type: "sleepTimer"; minutes: number }
  | { type: "keyboardText"; text: string; submit: boolean }
  | { type: "movePlaybackHere" };

/** One device's signing identity. The private key never leaves WebCrypto. */
export interface DeviceLinkIdentity {
  readonly deviceId: string;
  readonly publicKey: Uint8Array;
  readonly privateKey: CryptoKey;
}

export interface DeviceLinkSealOptions {
  /** From `commandKeyFromVault`; the same on every device of the account. */
  key: Uint8Array;
  identity: DeviceLinkIdentity;
  to: string;
  /** From `nextSequence`; strictly rising per sending device, kept across restarts. */
  sequence: number;
  sentAtMs: number;
}

export interface DeviceLinkOpenOptions {
  key: Uint8Array;
  receiverId: string;
  /** The account's registered public key for a device id, or null when the device is unknown. */
  senderPublicKey: (deviceId: string) => Uint8Array | null;
}

export interface DeviceLinkHeader {
  from: string;
  sequence: number;
  sentAtMs: number;
  nonce: string;
}

export interface DeviceLinkOpened extends DeviceLinkHeader {
  to: string;
  command: DeviceLinkCommand;
}

const text = (value: string) => utf8(value);

// ---- keys and identities ----

/** The command key for this account, or null unless the vault key is exactly 32 bytes. */
export async function commandKeyFromVault(vaultKey: Uint8Array): Promise<Uint8Array | null> {
  if (vaultKey.length !== 32) return null;
  return hkdfSha256(vaultKey, text(DEVICE_LINK.keySalt), text(DEVICE_LINK.keyInfo), 32);
}

/** A device id is the first 16 bytes of a hash of its public key, so an id cannot be claimed by another key. */
export async function deviceIdFor(publicKey: Uint8Array): Promise<string | null> {
  if (publicKey.length !== DEVICE_LINK.publicKeyBytes) return null;
  const digest = await sha256(new Uint8Array([...text(DEVICE_LINK.deviceIdDomain), ...publicKey]));
  return b64url(digest.subarray(0, DEVICE_LINK.deviceIdBytes));
}

export function isDeviceId(value: unknown): value is string {
  const decoded = typeof value === "string" ? unb64url(value) : null;
  return decoded !== null && decoded.length === DEVICE_LINK.deviceIdBytes;
}

export async function newIdentity(): Promise<DeviceLinkIdentity> {
  const pair = (await crypto.subtle.generateKey({ name: "Ed25519" }, false, ["sign", "verify"])) as CryptoKeyPair;
  const publicKey = new Uint8Array(await crypto.subtle.exportKey("raw", pair.publicKey));
  const deviceId = await deviceIdFor(publicKey);
  if (deviceId === null) throw new Error("Could not create this device's link key.");
  return { deviceId, publicKey, privateKey: pair.privateKey };
}

/** Restores an identity from its 32 byte Ed25519 seed (fixtures and saved keys), or null for any other size. */
export async function identityFromSeed(seed: Uint8Array): Promise<DeviceLinkIdentity | null> {
  const imported = await importRawPrivateKey("Ed25519", seed, ["sign"]);
  if (!imported) return null;
  const deviceId = await deviceIdFor(imported.publicKey);
  return deviceId === null ? null : { deviceId, publicKey: imported.publicKey, privateKey: imported.privateKey };
}

/** The next sequence after `previous`: never below the clock, so a sender that lost its counter still rises. */
export function nextSequence(previous: number, nowMs: number): number | null {
  if (!inRange(previous, 0, MAX_SAFE_INTEGER - 1) || !inRange(nowMs, 0, MAX_SAFE_INTEGER)) return null;
  return Math.max(previous + 1, nowMs);
}

// ---- commands ----

const isToken = (value: unknown, maximum: number): value is string =>
  isBoundedText(value, 1, maximum) && isPrintableAscii(value) && !value.includes('"') && !value.includes("\\");

function isValidCommand(input: { [key: string]: CanonicalValue | undefined }): boolean {
  const command = ownMembers(input);
  const type = command.type;
  if (typeof type !== "string" || !Object.prototype.hasOwnProperty.call(DEVICE_LINK_COMMAND_FIELDS, type)) return false;
  const shape = DEVICE_LINK_COMMAND_FIELDS[type as CommandType];
  const present = Object.keys(command).filter((key) => key !== "type" && command[key] !== undefined);
  if (!shape.required.every((key) => present.includes(key))) return false;
  if (!present.every((key) => shape.required.includes(key) || shape.optional.includes(key))) return false;
  const has = (key: string) => command[key] !== undefined;
  const limits = DEVICE_LINK;
  switch (type as CommandType) {
    case "seek":
      return inRange(command.positionMs, 0, limits.maxPositionMs);
    case "seekBy":
      return inRange(command.deltaMs, -limits.maxPositionMs, limits.maxPositionMs) && command.deltaMs !== 0;
    case "open":
      return isToken(command.mediaId, limits.maxIdBytes)
        && (!has("videoId") || isToken(command.videoId, limits.maxIdBytes))
        && (!has("sourceKey") || isBoundedText(command.sourceKey, 1, limits.maxSourceKeyBytes))
        && (!has("positionMs") || inRange(command.positionMs, 0, limits.maxPositionMs));
    case "audioTrack":
      return isToken(command.trackId, limits.maxTrackIdBytes);
    case "subtitleTrack":
      return command.trackId === null || isToken(command.trackId, limits.maxTrackIdBytes);
    case "subtitleDelay":
      return inRange(command.delayMs, -limits.maxSubtitleDelayMs, limits.maxSubtitleDelayMs);
    case "subtitleStyle":
      return present.length > 0
        && (!has("sizePercent") || inRange(command.sizePercent, limits.subtitleSizePercent[0], limits.subtitleSizePercent[1]))
        && (!has("backgroundOpacityPercent")
          || inRange(command.backgroundOpacityPercent, limits.backgroundOpacityPercent[0], limits.backgroundOpacityPercent[1]))
        && (!has("textColor") || (typeof command.textColor === "string" && /^[0-9A-F]{6}$/.test(command.textColor)));
    case "audioPreset":
      return typeof command.preset === "string" && limits.audioPresets.includes(command.preset);
    case "sleepTimer":
      return inRange(command.minutes, 0, limits.maxSleepMinutes);
    case "keyboardText":
      return typeof command.submit === "boolean" && isBoundedText(command.text, 0, limits.maxKeyboardBytes);
    default:
      return true;
  }
}

/** The canonical bytes of a valid command, or null. An `undefined` optional field counts as absent. */
export function encodeCommand(command: DeviceLinkCommand): Uint8Array | null {
  const plain = command as unknown as { [key: string]: CanonicalValue | undefined };
  if (!isPlainObject(plain) || !isValidCommand(plain)) return null;
  const encoded = canonicalEncode(plain);
  return encoded && encoded.length <= DEVICE_LINK.maxCommandBytes ? encoded : null;
}

/** The command in `bytes` when they are its exact canonical form and every field is in bounds, else null. */
export function parseCommand(bytes: Uint8Array): DeviceLinkCommand | null {
  if (bytes.length > DEVICE_LINK.maxCommandBytes) return null;
  const value = canonicalParse(bytes);
  return isPlainObject(value) && isValidCommand(value) ? (value as unknown as DeviceLinkCommand) : null;
}

// ---- sealing ----

function headerText(from: string, to: string, sequence: number, sentAtMs: number, nonce: string): string {
  return [DEVICE_LINK.domain, from, to, String(sequence), String(sentAtMs), nonce].join("\n");
}

async function seal(
  command: DeviceLinkCommand,
  options: DeviceLinkSealOptions,
  nonce: Uint8Array,
): Promise<CodecResult<string, DeviceLinkReason>> {
  const { key, identity, to, sequence, sentAtMs } = options;
  if (key.length !== 32 || nonce.length !== DEVICE_LINK.nonceBytes || !isDeviceId(to) || !isDeviceId(identity.deviceId)
    || !inRange(sequence, 1, MAX_SAFE_INTEGER) || !inRange(sentAtMs, 1, MAX_SAFE_INTEGER)) {
    return refuse("malformed");
  }
  const plain = encodeCommand(command);
  if (plain === null) return refuse("invalidCommand");
  const nonceText = b64url(nonce);
  const header = headerText(identity.deviceId, to, sequence, sentAtMs, nonceText);
  const box = b64url(await aesGcmSeal(key, nonce, plain, text(header)));
  const signature = await crypto.subtle.sign({ name: "Ed25519" }, identity.privateKey, text(header + "\n" + box) as BufferSource);
  const wire = canonicalEncode({
    box, from: identity.deviceId, nonce: nonceText, sentAt: sentAtMs, seq: sequence,
    sig: b64url(new Uint8Array(signature)), to, v: DEVICE_LINK.version,
  });
  return wire === null ? refuse("malformed") : ok(new TextDecoder().decode(wire));
}

/** Seals one command for one device with a fresh random nonce. */
export function sealCommand(command: DeviceLinkCommand, options: DeviceLinkSealOptions): Promise<CodecResult<string, DeviceLinkReason>> {
  return seal(command, options, randomBytes(DEVICE_LINK.nonceBytes));
}

/** Shared vectors only. Reusing a nonce under one key breaks AES-GCM, so the app always calls `sealCommand`. */
export function sealCommandUsingFixedNonce(
  command: DeviceLinkCommand,
  options: DeviceLinkSealOptions,
  nonce: Uint8Array,
): Promise<CodecResult<string, DeviceLinkReason>> {
  return seal(command, options, nonce);
}

// ---- opening ----

const ENVELOPE_KEYS = ["box", "from", "nonce", "sentAt", "seq", "sig", "to", "v"];

async function verified(publicKey: Uint8Array, signature: Uint8Array, message: Uint8Array): Promise<boolean> {
  try {
    const key = await crypto.subtle.importKey("raw", publicKey as BufferSource, { name: "Ed25519" }, false, ["verify"]);
    return await crypto.subtle.verify({ name: "Ed25519" }, key, signature as BufferSource, message as BufferSource);
  } catch {
    return false;
  }
}

/**
 * Opens one wire addressed to `receiverId`. Checks run cheapest first and every refusal is a reason code only:
 * size, canonical form, version, shape, receiver, sender id binding, signature, decryption, command.
 */
export async function openCommand(wire: string, options: DeviceLinkOpenOptions): Promise<CodecResult<DeviceLinkOpened, DeviceLinkReason>> {
  if (wire.length > DEVICE_LINK.maxWireBytes) return refuse("tooLarge");
  const data = text(wire);
  if (data.length > DEVICE_LINK.maxWireBytes) return refuse("tooLarge");
  const envelope = canonicalParse(data);
  if (!isPlainObject(envelope) || !isSafeInteger(envelope.v) || envelope.v < 1) return refuse("malformed");
  if (envelope.v !== DEVICE_LINK.version) return refuse("unsupportedVersion");
  const keys = Object.keys(envelope).sort();
  if (keys.length !== ENVELOPE_KEYS.length || keys.some((key, i) => key !== ENVELOPE_KEYS[i])) return refuse("malformed");
  const { from, to, seq, sentAt } = envelope;
  const decode = (value: CanonicalValue) => (typeof value === "string" ? unb64url(value) : null);
  const nonce = decode(envelope.nonce);
  const box = decode(envelope.box);
  const signature = decode(envelope.sig);
  if (!isDeviceId(from) || !isDeviceId(to) || !inRange(seq, 1, MAX_SAFE_INTEGER) || !inRange(sentAt, 1, MAX_SAFE_INTEGER)
    || nonce?.length !== DEVICE_LINK.nonceBytes || signature?.length !== DEVICE_LINK.signatureBytes
    || !box || box.length < DEVICE_LINK.tagBytes + 1 || box.length > DEVICE_LINK.maxCommandBytes + DEVICE_LINK.tagBytes) {
    return refuse("malformed");
  }
  if (!constantTimeEqualsText(to, options.receiverId)) return refuse("notForThisDevice");
  const publicKey = options.senderPublicKey(from);
  const boundId = publicKey ? await deviceIdFor(publicKey) : null;
  if (!publicKey || boundId === null || !constantTimeEqualsText(boundId, from)) return refuse("unknownSender");
  const header = headerText(from, to, seq, sentAt, envelope.nonce as string);
  if (!(await verified(publicKey, signature, text(header + "\n" + (envelope.box as string))))) return refuse("badSignature");
  if (options.key.length !== 32) return refuse("unreadable");
  const plain = await aesGcmOpen(options.key, nonce, box, text(header));
  if (plain === null) return refuse("unreadable");
  const command = parseCommand(plain);
  if (command === null) return refuse("invalidCommand");
  return ok({ from, to, sequence: seq, sentAtMs: sentAt, nonce: envelope.nonce as string, command });
}

// ---- replay refusal ----

/**
 * Refuses a command that is outside the freshness window, not above its sender's last sequence, or carries a nonce
 * seen recently. Remembers at most `senderMemory` senders (least recently heard forgotten first) and `nonceMemory`
 * nonces; save `highWater` and pass it back after a restart so old commands stay refused.
 */
export class DeviceLinkReplayGuard {
  private readonly senders = new Map<string, number>();
  private nonces: { nonce: string; sentAtMs: number }[] = [];

  constructor(highWater: Readonly<Record<string, number>> = {}) {
    for (const [sender, sequence] of Object.entries(highWater)) {
      if (isDeviceId(sender) && inRange(sequence, 0, MAX_SAFE_INTEGER) && this.senders.size < DEVICE_LINK.senderMemory) {
        this.senders.set(sender, sequence);
      }
    }
  }

  /** The highest accepted sequence per sender, to save between launches. */
  get highWater(): Record<string, number> {
    return Object.fromEntries(this.senders);
  }

  /** Null when the command is fresh and records it; otherwise "stale" or "replayed" and records nothing. */
  admit(header: DeviceLinkHeader, nowMs: number): "stale" | "replayed" | null {
    const window = DEVICE_LINK.freshnessWindowMs;
    if (header.sentAtMs < nowMs - window || header.sentAtMs > nowMs + window) return "stale";
    const last = this.senders.get(header.from);
    if (last !== undefined && header.sequence <= last) return "replayed";
    if (this.nonces.some((seen) => seen.nonce === header.nonce)) return "replayed";
    if (last !== undefined) {
      this.senders.delete(header.from);
    } else if (this.senders.size >= DEVICE_LINK.senderMemory) {
      const oldest = this.senders.keys().next().value;
      if (oldest !== undefined) this.senders.delete(oldest);
    }
    this.senders.set(header.from, header.sequence);
    this.nonces = this.nonces.filter((seen) => seen.sentAtMs >= nowMs - window);
    if (this.nonces.length >= DEVICE_LINK.nonceMemory) this.nonces = this.nonces.slice(1);
    this.nonces.push({ nonce: header.nonce, sentAtMs: header.sentAtMs });
    return null;
  }
}

/** Opens and admits in one step: a command reaches the player only if both pass. */
export async function receiveCommand(
  wire: string,
  options: DeviceLinkOpenOptions,
  guard: DeviceLinkReplayGuard,
  nowMs: number,
): Promise<CodecResult<DeviceLinkOpened, DeviceLinkReason>> {
  const opened = await openCommand(wire, options);
  if (!opened.ok) return opened;
  const reason = guard.admit(opened.value, nowMs);
  return reason === null ? opened : refuse(reason);
}
