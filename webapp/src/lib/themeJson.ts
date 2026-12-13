// A small, strict JSON reader for theme files. The browser's JSON.parse would accept a file that names the same field
// twice (the last one wins), while other readers refuse it or keep the first, so a shared theme could look different
// on two devices. This reader follows RFC 8259 exactly, refuses duplicate field names and anything nested deeper than
// the theme limit, and turns a lone surrogate escape into U+FFFD. The Apple (ThemeFileJSON.swift) and Android
// (ThemeFileJson.kt) twins follow the same rules, so every device reads a file the same way or refuses it.

export type JsonValue = null | boolean | number | string | JsonValue[] | JsonObject;
/** Objects keep their fields in file order. A Map also means a field called __proto__ is just a field. */
export type JsonObject = Map<string, JsonValue>;

class JsonError extends Error {}

const NUMBER = /-?(?:0|[1-9][0-9]*)(?:\.[0-9]+)?(?:[eE][+-]?[0-9]+)?/y;
const HEX4 = /^[0-9a-fA-F]{4}$/;
const SIMPLE_ESCAPES: Record<string, string> = { '"': '"', "\\": "\\", "/": "/", b: "\b", f: "\f", n: "\n", r: "\r", t: "\t" };

class Reader {
  private p = 0;
  private readonly text: string;
  private readonly maxDepth: number;

  constructor(text: string, maxDepth: number) {
    this.text = text;
    this.maxDepth = maxDepth;
  }

  read(): JsonValue {
    const value = this.value(0);
    this.space();
    if (this.p !== this.text.length) throw new JsonError();
    return value;
  }

  private space(): void {
    while (this.p < this.text.length && " \t\n\r".includes(this.text[this.p])) this.p++;
  }

  private value(depth: number): JsonValue {
    this.space();
    const c = this.text[this.p];
    if (c === "{") return this.object(depth + 1);
    if (c === "[") return this.array(depth + 1);
    if (c === '"') return this.string();
    for (const [word, value] of [["true", true], ["false", false], ["null", null]] as const) {
      if (this.text.startsWith(word, this.p)) {
        this.p += word.length;
        return value;
      }
    }
    NUMBER.lastIndex = this.p;
    const match = NUMBER.exec(this.text);
    if (!match || match[0].length === 0) throw new JsonError();
    this.p += match[0].length;
    return Number(match[0]);
  }

  private object(depth: number): JsonObject {
    if (depth > this.maxDepth) throw new JsonError();
    this.p++;
    const object: JsonObject = new Map();
    this.space();
    if (this.text[this.p] === "}") { this.p++; return object; }
    for (;;) {
      this.space();
      if (this.text[this.p] !== '"') throw new JsonError();
      const key = this.string();
      if (object.has(key)) throw new JsonError();
      this.space();
      if (this.text[this.p] !== ":") throw new JsonError();
      this.p++;
      object.set(key, this.value(depth));
      this.space();
      const next = this.text[this.p++];
      if (next === "}") return object;
      if (next !== ",") throw new JsonError();
    }
  }

  private array(depth: number): JsonValue[] {
    if (depth > this.maxDepth) throw new JsonError();
    this.p++;
    const array: JsonValue[] = [];
    this.space();
    if (this.text[this.p] === "]") { this.p++; return array; }
    for (;;) {
      array.push(this.value(depth));
      this.space();
      const next = this.text[this.p++];
      if (next === "]") return array;
      if (next !== ",") throw new JsonError();
    }
  }

  private hex4(at: number): number | null {
    const digits = this.text.slice(at, at + 4);
    return HEX4.test(digits) ? parseInt(digits, 16) : null;
  }

  private string(): string {
    this.p++;
    let out = "";
    for (;;) {
      if (this.p >= this.text.length) throw new JsonError();
      const c = this.text[this.p];
      if (c === '"') { this.p++; return out; }
      if (c.charCodeAt(0) < 0x20) throw new JsonError();
      if (c !== "\\") { out += c; this.p++; continue; }
      const e = this.text[this.p + 1];
      if (e !== undefined && Object.prototype.hasOwnProperty.call(SIMPLE_ESCAPES, e)) { out += SIMPLE_ESCAPES[e]; this.p += 2; continue; }
      if (e !== "u") throw new JsonError();
      const unit = this.hex4(this.p + 2);
      if (unit === null) throw new JsonError();
      this.p += 6;
      if (unit >= 0xd800 && unit <= 0xdbff && this.text.startsWith("\\u", this.p)) {
        const low = this.hex4(this.p + 2);
        if (low !== null && low >= 0xdc00 && low <= 0xdfff) {
          out += String.fromCharCode(unit, low);
          this.p += 6;
          continue;
        }
      }
      out += unit >= 0xd800 && unit <= 0xdfff ? "�" : String.fromCharCode(unit);
    }
  }
}

/** The file's value, or undefined when it isn't strict JSON within maxDepth levels. A leading byte order mark is skipped. */
export function readStrictJson(text: string, maxDepth: number): JsonValue | undefined {
  const body = text.startsWith("﻿") ? text.slice(1) : text;
  try {
    return new Reader(body, maxDepth).read();
  } catch (error) {
    if (error instanceof JsonError || error instanceof RangeError) return undefined;
    throw error;
  }
}
