// Shared building blocks for the device link command codec (deviceLink.ts) and the send-to-TV envelope
// (sendToTv.ts): the web twin of DeviceCodecSupport.swift and DeviceCodecSupport.kt. One canonical JSON form that
// every twin writes and accepts byte for byte, strict unpadded base64url, a constant time comparison, HKDF-SHA256
// and AES-256-GCM over WebCrypto. Nothing here logs, and no refusal carries key or message bytes.
//
// Dark: nothing in the app imports this yet. The relays that would carry these frames do not exist.

export type CanonicalValue = string | number | boolean | null | CanonicalValue[] | { [key: string]: CanonicalValue };
export type CodecResult<T, R extends string> = { ok: true; value: T } | { ok: false; reason: R };

export const MAX_SAFE_INTEGER = 9_007_199_254_740_991;
/** The deepest nesting any codec needs: a payload object, its item list, one item object. */
export const CANONICAL_MAX_DEPTH = 3;

const encoder = new TextEncoder();
const strictDecoder = new TextDecoder("utf-8", { fatal: true });

export const ok = <T>(value: T): { ok: true; value: T } => ({ ok: true, value });
export const refuse = <R extends string>(reason: R): { ok: false; reason: R } => ({ ok: false, reason });

export function utf8(text: string): Uint8Array {
  return encoder.encode(text);
}

/** False for a lone surrogate, which other platforms cannot hold in a string at all. */
export function isWellFormed(text: string): boolean {
  for (let i = 0; i < text.length; i += 1) {
    const unit = text.charCodeAt(i);
    if (unit >= 0xd800 && unit <= 0xdbff) {
      const next = text.charCodeAt(i + 1);
      if (!(next >= 0xdc00 && next <= 0xdfff)) return false;
      i += 1;
    } else if (unit >= 0xdc00 && unit <= 0xdfff) {
      return false;
    }
  }
  return true;
}

/** C0 and C1 control characters, which no codec field accepts. */
export function hasControl(text: string): boolean {
  for (let i = 0; i < text.length; i += 1) {
    const unit = text.charCodeAt(i);
    if (unit <= 0x1f || (unit >= 0x7f && unit <= 0x9f)) return true;
  }
  return false;
}

// The Unicode space separators, the line and paragraph separators and the byte order mark. Every twin uses this one
// set, because each platform's own trim differs (only JavaScript drops U+FEFF). Controls are refused before this.
const BLANK_CODE_POINTS = new Set([
  0x20, 0xa0, 0x1680, 0x2000, 0x2001, 0x2002, 0x2003, 0x2004, 0x2005, 0x2006, 0x2007, 0x2008, 0x2009, 0x200a,
  0x2028, 0x2029, 0x202f, 0x205f, 0x3000, 0xfeff,
]);

/** True when every character is a space of some kind, so a name would show as nothing. */
export function isBlank(text: string): boolean {
  for (let i = 0; i < text.length; i += 1) {
    if (!BLANK_CODE_POINTS.has(text.charCodeAt(i))) return false;
  }
  return true;
}

/** Every character is printable ASCII from `low` (0x21 excludes the space) to 0x7e. */
export function isPrintableAscii(text: string, low = 0x21): boolean {
  for (let i = 0; i < text.length; i += 1) {
    const unit = text.charCodeAt(i);
    if (unit < low || unit > 0x7e) return false;
  }
  return true;
}

export function isSafeInteger(value: unknown): value is number {
  return typeof value === "number" && Number.isSafeInteger(value);
}

export function inRange(value: unknown, low: number, high: number): value is number {
  return isSafeInteger(value) && value >= low && value <= high;
}

/** Well formed text of `minimum` to `maximum` UTF-8 bytes with no control characters. */
export function isBoundedText(value: unknown, minimum: number, maximum: number): value is string {
  if (typeof value !== "string" || !isWellFormed(value) || hasControl(value)) return false;
  const length = utf8(value).length;
  return length >= minimum && length <= maximum;
}

export function isPlainObject(value: unknown): value is { [key: string]: CanonicalValue } {
  return typeof value === "object" && value !== null && !Array.isArray(value) && !(value instanceof Uint8Array);
}

/** Sets an own member, so a key named "__proto__" stays an ordinary member as it does on every other platform. */
export function setMember<T>(target: { [key: string]: T }, key: string, value: T): void {
  Object.defineProperty(target, key, { value, enumerable: true, writable: true, configurable: true });
}

/** A copy of the own enumerable members with no prototype, so a check never reads an inherited field. */
export function ownMembers<T>(value: { [key: string]: T }): { [key: string]: T | undefined } {
  return Object.assign(Object.create(null) as { [key: string]: T | undefined }, value);
}

export function concatBytes(...parts: Uint8Array[]): Uint8Array {
  const out = new Uint8Array(parts.reduce((sum, part) => sum + part.length, 0));
  let offset = 0;
  for (const part of parts) {
    out.set(part, offset);
    offset += part.length;
  }
  return out;
}

/** Equal lengths are compared without an early exit, so the time taken never depends on where bytes differ. */
export function constantTimeEquals(a: Uint8Array, b: Uint8Array): boolean {
  if (a.length !== b.length) return false;
  let difference = 0;
  for (let i = 0; i < a.length; i += 1) difference |= a[i] ^ b[i];
  return difference === 0;
}

export function constantTimeEqualsText(a: string, b: string): boolean {
  return constantTimeEquals(utf8(a), utf8(b));
}

// ---- base64url, unpadded and canonical ----

export function b64url(data: Uint8Array): string {
  let binary = "";
  for (let i = 0; i < data.length; i += 0x2000) {
    binary += String.fromCharCode(...data.subarray(i, i + 0x2000));
  }
  return btoa(binary).replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/, "");
}

/** Null for padding, the standard alphabet, stray low bits or any other non-canonical spelling. */
export function unb64url(text: string): Uint8Array | null {
  if (typeof text !== "string" || text.length % 4 === 1 || !/^[A-Za-z0-9_-]*$/.test(text)) return null;
  const binary = atob(text.replace(/-/g, "+").replace(/_/g, "/") + "=".repeat((4 - (text.length % 4)) % 4));
  const out = new Uint8Array(binary.length);
  for (let i = 0; i < binary.length; i += 1) out[i] = binary.charCodeAt(i);
  return b64url(out) === text ? out : null;
}

// ---- canonical JSON ----

function compareBytes(a: Uint8Array, b: Uint8Array): number {
  const length = Math.min(a.length, b.length);
  for (let i = 0; i < length; i += 1) {
    if (a[i] !== b[i]) return a[i] - b[i];
  }
  return a.length - b.length;
}

function encodeValue(value: unknown, depth: number, out: string[]): boolean {
  if (value === null || typeof value === "boolean") {
    out.push(String(value));
    return true;
  }
  if (typeof value === "number") {
    if (!isSafeInteger(value) || Object.is(value, -0)) return false;
    out.push(String(value));
    return true;
  }
  if (typeof value === "string") {
    if (!isWellFormed(value)) return false;
    out.push(JSON.stringify(value));
    return true;
  }
  if (depth + 1 > CANONICAL_MAX_DEPTH) return false;
  if (Array.isArray(value)) {
    out.push("[");
    for (let i = 0; i < value.length; i += 1) {
      if (i > 0) out.push(",");
      if (!encodeValue(value[i], depth + 1, out)) return false;
    }
    out.push("]");
    return true;
  }
  if (!isPlainObject(value)) return false;
  const keys = Object.keys(value).filter((key) => value[key] !== undefined);
  if (!keys.every(isWellFormed)) return false;
  keys.sort((a, b) => compareBytes(utf8(a), utf8(b)));
  out.push("{");
  for (let i = 0; i < keys.length; i += 1) {
    if (i > 0) out.push(",");
    out.push(JSON.stringify(keys[i]), ":");
    if (!encodeValue(value[keys[i]], depth + 1, out)) return false;
  }
  out.push("}");
  return true;
}

/** The one byte form every twin writes: sorted keys, no spaces, safe integers only. Undefined members are absent. */
export function canonicalEncode(value: unknown): Uint8Array | null {
  const out: string[] = [];
  return encodeValue(value, 0, out) ? utf8(out.join("")) : null;
}

const SHORT_ESCAPES: Record<number, number> = { 0x22: 0x22, 0x5c: 0x5c, 0x62: 0x08, 0x66: 0x0c, 0x6e: 0x0a, 0x72: 0x0d, 0x74: 0x09 };
const SHORT_ESCAPED = new Set([0x08, 0x09, 0x0a, 0x0c, 0x0d]);
const LOWER_HEX = "0123456789abcdef";

class CanonicalParser {
  private position = 0;
  private readonly bytes: Uint8Array;

  constructor(bytes: Uint8Array) {
    this.bytes = bytes;
  }

  parse(): CanonicalValue | undefined {
    const value = this.value(0);
    return value !== undefined && this.position === this.bytes.length ? value : undefined;
  }

  private literal(word: string, value: CanonicalValue): CanonicalValue | undefined {
    for (let i = 0; i < word.length; i += 1) {
      if (this.bytes[this.position + i] !== word.charCodeAt(i)) return undefined;
    }
    this.position += word.length;
    return value;
  }

  private value(depth: number): CanonicalValue | undefined {
    const byte = this.bytes[this.position];
    if (byte === 0x7b) return this.object(depth + 1);
    if (byte === 0x5b) return this.array(depth + 1);
    if (byte === 0x22) return this.string();
    if (byte === 0x74) return this.literal("true", true);
    if (byte === 0x66) return this.literal("false", false);
    if (byte === 0x6e) return this.literal("null", null);
    if (byte === 0x2d || (byte >= 0x30 && byte <= 0x39)) return this.integer();
    return undefined;
  }

  private object(depth: number): CanonicalValue | undefined {
    if (depth > CANONICAL_MAX_DEPTH) return undefined;
    this.position += 1;
    const out: { [key: string]: CanonicalValue } = {};
    if (this.bytes[this.position] === 0x7d) {
      this.position += 1;
      return out;
    }
    let previous: Uint8Array | null = null;
    for (;;) {
      const start = this.position;
      const key = this.string();
      if (key === undefined) return undefined;
      const keyBytes = this.bytes.subarray(start, this.position);
      if (previous !== null && compareBytes(previous, keyBytes) >= 0) return undefined;
      previous = keyBytes;
      if (this.bytes[this.position] !== 0x3a) return undefined;
      this.position += 1;
      const member = this.value(depth);
      if (member === undefined) return undefined;
      setMember(out, key, member);
      const next = this.bytes[this.position];
      this.position += 1;
      if (next === 0x7d) return out;
      if (next !== 0x2c) return undefined;
    }
  }

  private array(depth: number): CanonicalValue | undefined {
    if (depth > CANONICAL_MAX_DEPTH) return undefined;
    this.position += 1;
    const out: CanonicalValue[] = [];
    if (this.bytes[this.position] === 0x5d) {
      this.position += 1;
      return out;
    }
    for (;;) {
      const element = this.value(depth);
      if (element === undefined) return undefined;
      out.push(element);
      const next = this.bytes[this.position];
      this.position += 1;
      if (next === 0x5d) return out;
      if (next !== 0x2c) return undefined;
    }
  }

  private string(): string | undefined {
    if (this.bytes[this.position] !== 0x22) return undefined;
    this.position += 1;
    const collected: number[] = [];
    for (;;) {
      if (this.position >= this.bytes.length) return undefined;
      const byte = this.bytes[this.position];
      this.position += 1;
      if (byte === 0x22) break;
      if (byte < 0x20) return undefined;
      if (byte !== 0x5c) {
        collected.push(byte);
        continue;
      }
      const escape = this.bytes[this.position];
      this.position += 1;
      if (escape in SHORT_ESCAPES) {
        collected.push(SHORT_ESCAPES[escape]);
        continue;
      }
      if (escape !== 0x75) return undefined;
      const digits = String.fromCharCode(...this.bytes.subarray(this.position, this.position + 4));
      this.position += 4;
      if (digits.length !== 4 || !digits.startsWith("00") || ![...digits].every((d) => LOWER_HEX.includes(d))) return undefined;
      const unit = parseInt(digits, 16);
      if (unit >= 0x20 || SHORT_ESCAPED.has(unit)) return undefined;
      collected.push(unit);
    }
    try {
      return strictDecoder.decode(Uint8Array.from(collected));
    } catch {
      return undefined;
    }
  }

  private integer(): number | undefined {
    const start = this.position;
    if (this.bytes[this.position] === 0x2d) this.position += 1;
    const first = this.position;
    while (this.bytes[this.position] >= 0x30 && this.bytes[this.position] <= 0x39) this.position += 1;
    const digits = this.position - first;
    if (digits === 0 || digits > 16) return undefined;
    if (this.bytes[first] === 0x30 && (digits > 1 || first > start)) return undefined;
    const value = Number(String.fromCharCode(...this.bytes.subarray(start, this.position)));
    return isSafeInteger(value) ? value : undefined;
  }
}

/** The value when `bytes` is exactly its own canonical form (strict UTF-8 included), else undefined. */
export function canonicalParse(bytes: Uint8Array): CanonicalValue | undefined {
  return new CanonicalParser(bytes).parse();
}

// ---- WebCrypto ----

const subtle = (): SubtleCrypto => globalThis.crypto.subtle;
const buffer = (data: Uint8Array): BufferSource => data as BufferSource;

export function randomBytes(count: number): Uint8Array {
  return globalThis.crypto.getRandomValues(new Uint8Array(count));
}

export async function sha256(data: Uint8Array): Promise<Uint8Array> {
  return new Uint8Array(await subtle().digest("SHA-256", buffer(data)));
}

export async function hkdfSha256(ikm: Uint8Array, salt: Uint8Array, info: Uint8Array, length: number): Promise<Uint8Array> {
  const material = await subtle().importKey("raw", buffer(ikm), "HKDF", false, ["deriveBits"]);
  const bits = await subtle().deriveBits({ name: "HKDF", hash: "SHA-256", salt: buffer(salt), info: buffer(info) }, material, length * 8);
  return new Uint8Array(bits);
}

/** AES-256-GCM: ciphertext followed by the 16 byte tag. */
export async function aesGcmSeal(key: Uint8Array, nonce: Uint8Array, plaintext: Uint8Array, aad: Uint8Array): Promise<Uint8Array> {
  const imported = await subtle().importKey("raw", buffer(key), "AES-GCM", false, ["encrypt"]);
  const sealed = await subtle().encrypt({ name: "AES-GCM", iv: buffer(nonce), additionalData: buffer(aad) }, imported, buffer(plaintext));
  return new Uint8Array(sealed);
}

/** Null on any failure: wrong key, changed bytes or a different binding. */
export async function aesGcmOpen(key: Uint8Array, nonce: Uint8Array, sealed: Uint8Array, aad: Uint8Array): Promise<Uint8Array | null> {
  try {
    const imported = await subtle().importKey("raw", buffer(key), "AES-GCM", false, ["decrypt"]);
    const plain = await subtle().decrypt({ name: "AES-GCM", iv: buffer(nonce), additionalData: buffer(aad) }, imported, buffer(sealed));
    return new Uint8Array(plain);
  } catch {
    return null;
  }
}

const PKCS8_PREFIX = { Ed25519: "302e020100300506032b657004220420", X25519: "302e020100300506032b656e04220420" };

function hexBytes(hex: string): Uint8Array {
  return Uint8Array.from(hex.match(/../g) ?? [], (pair) => parseInt(pair, 16));
}

/** Imports a raw 32 byte private key (an Ed25519 seed or an X25519 scalar) and reads its public key. */
export async function importRawPrivateKey(
  algorithm: "Ed25519" | "X25519",
  raw: Uint8Array,
  usages: KeyUsage[],
): Promise<{ privateKey: CryptoKey; publicKey: Uint8Array } | null> {
  if (raw.length !== 32) return null;
  try {
    const pkcs8 = buffer(concatBytes(hexBytes(PKCS8_PREFIX[algorithm]), raw));
    const readable = await subtle().importKey("pkcs8", pkcs8, { name: algorithm }, true, usages);
    const jwk = await subtle().exportKey("jwk", readable);
    const publicKey = typeof jwk.x === "string" ? unb64url(jwk.x) : null;
    if (!publicKey || publicKey.length !== 32) return null;
    const privateKey = await subtle().importKey("pkcs8", pkcs8, { name: algorithm }, false, usages);
    return { privateKey, publicKey };
  } catch {
    return null;
  }
}

/** Whether this browser has the Ed25519 and X25519 WebCrypto both codecs need, so a screen can hide itself. */
export async function deviceCodecsSupported(): Promise<boolean> {
  try {
    await subtle().generateKey({ name: "Ed25519" }, false, ["sign", "verify"]);
    await subtle().generateKey({ name: "X25519" }, false, ["deriveBits"]);
    return true;
  } catch {
    return false;
  }
}
