// The custom web styles cleaner for version 1 theme files (the webCss block). Themes only reach the web, the desktop
// app and the LG and Samsung builds with web styles, and a theme can come from anyone, so the styles are cleaned
// before anything keeps them: nothing may load another style sheet, a font or a file from the internet, and nothing
// may break out of the style element it is placed in. The rules are an allowlist, not a blocklist:
//
// - Comments become one space. Every removed piece becomes one space too, so two halves can never join into a new
//   word (u/**/rl( or url\ ( must not turn into url().
// - Text inside quotes is kept as written, except that < is written as the CSS escape \3c (same meaning).
// - Backslash escapes outside quotes are removed: they are how url, @import and friends get spelt in disguise.
// - Only the @ rules in ALLOWED_AT_RULES stay. Any other @ rule (with @import first among them) is removed whole.
// - Only the functions in ALLOWED_FUNCTIONS stay. Any other function is removed with its brackets. url() stays only
//   for a built in image (a data:image link of a type in ALLOWED_DATA_IMAGES), with < percent encoded.
// - Control characters and a < outside quotes are removed.
//
// The Apple (ThemeCSS.swift) and Android (ThemeCss.kt) twins follow the same steps character for character, and
// all three replay the shared vectors in scripts/fixtures/theme-file-v1.json. Whoever applies the result must place
// it with textContent or a constructed style sheet, never as HTML.

export const ALLOWED_AT_RULES = ["media", "supports", "keyframes", "-webkit-keyframes", "container", "layer"] as const;

export const ALLOWED_FUNCTIONS = [
  "rgb", "rgba", "hsl", "hsla", "hwb", "lab", "lch", "oklab", "oklch", "color", "color-mix", "light-dark",
  "calc", "min", "max", "clamp", "round", "mod", "rem", "abs", "sign", "sin", "cos", "tan", "asin", "acos", "atan",
  "atan2", "pow", "sqrt", "hypot", "log", "exp",
  "var", "env",
  "linear-gradient", "radial-gradient", "conic-gradient", "repeating-linear-gradient", "repeating-radial-gradient",
  "repeating-conic-gradient",
  "translate", "translatex", "translatey", "translatez", "translate3d", "rotate", "rotatex", "rotatey", "rotatez",
  "rotate3d", "scale", "scalex", "scaley", "scalez", "scale3d", "skew", "skewx", "skewy", "matrix", "matrix3d",
  "perspective",
  "cubic-bezier", "steps", "linear",
  "blur", "brightness", "contrast", "drop-shadow", "grayscale", "hue-rotate", "invert", "opacity", "saturate", "sepia",
  "minmax", "repeat", "fit-content", "counter", "counters",
  "inset", "circle", "ellipse", "polygon",
  "not", "is", "where", "has", "nth-child", "nth-last-child", "nth-of-type", "nth-last-of-type", "lang", "dir",
  "selector",
] as const;

export const ALLOWED_DATA_IMAGES = ["png", "jpeg", "gif", "webp", "avif", "svg+xml"] as const;

/** The web styles notes, in the order a theme lists them (each at most once). */
export const WEB_CSS_NOTE_ORDER = [
  "webCssImport", "webCssLinks", "webCssRules", "webCssFunctions", "webCssEscapes", "webCssCharacters",
] as const;

export type WebCssNote = (typeof WEB_CSS_NOTE_ORDER)[number];

export interface WebCssResult {
  /** The cleaned styles, trimmed; empty when nothing was left. */
  css: string;
  /** What was removed, in WEB_CSS_NOTE_ORDER. */
  notes: WebCssNote[];
}

const AT_RULES = new Set<string>(ALLOWED_AT_RULES);
const FUNCTIONS = new Set<string>(ALLOWED_FUNCTIONS);
const DATA_PREFIXES = ALLOWED_DATA_IMAGES.flatMap((type) => [`data:image/${type};`, `data:image/${type},`]);

const isAsciiLetter = (c: number) => (c >= 0x41 && c <= 0x5a) || (c >= 0x61 && c <= 0x7a);
const isDigit = (c: number) => c >= 0x30 && c <= 0x39;
const isIdentStart = (c: number) => isAsciiLetter(c) || c === 0x5f || c === 0x2d || c >= 0x80;
const isIdentChar = (c: number) => isIdentStart(c) || isDigit(c);
const isHex = (c: number) => isDigit(c) || (c >= 0x41 && c <= 0x46) || (c >= 0x61 && c <= 0x66);
const isSpace = (c: number) => c === 0x20 || c === 0x09 || c === 0x0a;
const isHighSurrogate = (c: number) => c >= 0xd800 && c <= 0xdbff;
const isLowSurrogate = (c: number) => c >= 0xdc00 && c <= 0xdfff;

/** ASCII only lower casing, so the answer never depends on the device's language. */
function asciiLower(s: string): string {
  return s.replace(/[A-Z]/g, (ch) => String.fromCharCode(ch.charCodeAt(0) + 32));
}

/** Line endings become \n (as CSS itself reads them) and control characters other than tab and \n go. */
function normalise(input: string, flags: Set<WebCssNote>): string {
  const text = input.replace(/\r\n?|\f/g, "\n");
  let out = "";
  for (let i = 0; i < text.length; i++) {
    const c = text.charCodeAt(i);
    if ((c < 0x20 && c !== 0x09 && c !== 0x0a) || c === 0x7f) {
      flags.add("webCssCharacters");
      continue;
    }
    out += text[i];
  }
  return out;
}

class Cleaner {
  private readonly out: string[] = [];
  private readonly s: string;
  private readonly flags: Set<WebCssNote>;
  private i = 0;

  constructor(s: string, flags: Set<WebCssNote>) {
    this.s = s;
    this.flags = flags;
  }

  private code(j: number): number {
    return j < this.s.length ? this.s.charCodeAt(j) : -1;
  }

  /** Past a quoted string that starts at j: its closing quote, a line end (left in place) or the end. */
  private skipString(start: number): number {
    const quote = this.code(start);
    let j = start + 1;
    while (j < this.s.length) {
      const c = this.code(j);
      if (c === quote) return j + 1;
      if (c === 0x0a) return j;
      j += c === 0x5c ? 2 : 1;
    }
    return this.s.length;
  }

  /** Past the bracket that closes one already open at start. */
  private skipBrackets(start: number): number {
    let depth = 1;
    let j = start;
    while (j < this.s.length) {
      const c = this.code(j);
      if (c === 0x22 || c === 0x27) { j = this.skipString(j); continue; }
      if (c === 0x5c) { j += 2; continue; }
      if (c === 0x28) depth++;
      else if (c === 0x29 && --depth === 0) return j + 1;
      j++;
    }
    return this.s.length;
  }

  /** Past the brace that closes one already open at start. */
  private skipBlock(start: number): number {
    let depth = 1;
    let j = start;
    while (j < this.s.length) {
      const c = this.code(j);
      if (c === 0x22 || c === 0x27) { j = this.skipString(j); continue; }
      if (c === 0x5c) { j += 2; continue; }
      if (c === 0x7b) depth++;
      else if (c === 0x7d && --depth === 0) return j + 1;
      j++;
    }
    return this.s.length;
  }

  /** Past a removed @ rule: its ; or its whole { } block. A } that closes the outer block is left in place. */
  private skipAtRule(start: number): number {
    let depth = 0;
    let j = start;
    while (j < this.s.length) {
      const c = this.code(j);
      if (c === 0x22 || c === 0x27) { j = this.skipString(j); continue; }
      if (c === 0x5c) { j += 2; continue; }
      if (c === 0x28) depth++;
      else if (c === 0x29) depth = Math.max(0, depth - 1);
      else if (depth === 0) {
        if (c === 0x3b) return j + 1;
        if (c === 0x7d) return j;
        if (c === 0x7b) return this.skipBlock(j + 1);
      }
      j++;
    }
    return this.s.length;
  }

  private static isBuiltInImage(link: string): boolean {
    const lower = asciiLower(link);
    return DATA_PREFIXES.some((prefix) => lower.startsWith(prefix));
  }

  /** url( at start (just past the bracket): kept only for a built in image, otherwise removed with a note. */
  private url(start: number): number {
    let k = start;
    while (isSpace(this.code(k))) k++;
    const quote = this.code(k);
    let link: string | null = null;
    let end = -1;
    if (quote === 0x22 || quote === 0x27) {
      let e = k + 1;
      while (e < this.s.length && ![quote, 0x0a, 0x5c].includes(this.code(e))) e++;
      if (this.code(e) === quote) { link = this.s.slice(k + 1, e); end = e + 1; }
    } else {
      let e = k;
      while (e < this.s.length && ![0x20, 0x09, 0x0a, 0x29, 0x22, 0x27, 0x28, 0x5c].includes(this.code(e))) e++;
      if (e > k) { link = this.s.slice(k, e); end = e; }
    }
    if (link !== null) {
      while (isSpace(this.code(end))) end++;
      if (this.code(end) === 0x29 && Cleaner.isBuiltInImage(link)) {
        const q = quote === 0x22 || quote === 0x27 ? String.fromCharCode(quote) : "";
        this.out.push(`url(${q}${link.replace(/</g, "%3C")}${q})`);
        return end + 1;
      }
    }
    this.flags.add("webCssLinks");
    this.out.push(" ");
    return this.skipBrackets(start);
  }

  /** A quoted string at start, kept as written but closed, with < written as \3c. */
  private string(start: number): number {
    const quote = this.s[start];
    let text = quote;
    let j = start + 1;
    while (j < this.s.length) {
      const c = this.code(j);
      if (c === quote.charCodeAt(0)) { j++; break; }
      if (c === 0x0a) break;
      if (c === 0x5c) {
        if (j + 1 >= this.s.length) { j++; break; }
        if (this.code(j + 1) === 0x3c) { text += "\\3c "; j += 2; continue; }
        text += this.s.slice(j, j + 2);
        j += 2;
        continue;
      }
      text += c === 0x3c ? "\\3c " : this.s[j];
      j++;
    }
    this.out.push(text + quote);
    return j;
  }

  /** A backslash escape outside quotes at start: removed whole (hex digits and one space, or one character). */
  private escape(start: number): number {
    let j = start + 1;
    if (isHex(this.code(j))) {
      let e = j;
      while (e < this.s.length && e - j < 6 && isHex(this.code(e))) e++;
      if (isSpace(this.code(e))) e++;
      j = e;
    } else if (j < this.s.length && this.code(j) !== 0x0a) {
      j += isHighSurrogate(this.code(j)) && isLowSurrogate(this.code(j + 1)) ? 2 : 1;
    }
    this.flags.add("webCssEscapes");
    this.out.push(" ");
    return j;
  }

  private identEnd(start: number): number {
    let e = start;
    while (e < this.s.length && isIdentChar(this.code(e))) e++;
    return e;
  }

  run(): string {
    const s = this.s;
    while (this.i < s.length) {
      const c = this.code(this.i);
      if (c === 0x2f && this.code(this.i + 1) === 0x2a) {
        const close = s.indexOf("*/", this.i + 2);
        this.i = close < 0 ? s.length : close + 2;
        this.out.push(" ");
      } else if (c === 0x22 || c === 0x27) {
        this.i = this.string(this.i);
      } else if (c === 0x5c) {
        this.i = this.escape(this.i);
      } else if (c === 0x3c) {
        this.flags.add("webCssCharacters");
        this.out.push(" ");
        this.i++;
      } else if (c === 0x40 && isIdentStart(this.code(this.i + 1))) {
        const end = this.identEnd(this.i + 1);
        const name = s.slice(this.i + 1, end);
        const lower = asciiLower(name);
        if (AT_RULES.has(lower)) {
          this.out.push("@" + name);
          this.i = end;
        } else {
          this.flags.add(lower === "import" ? "webCssImport" : "webCssRules");
          this.out.push(" ");
          this.i = this.skipAtRule(end);
        }
      } else if (isIdentStart(c)) {
        const end = this.identEnd(this.i);
        const name = s.slice(this.i, end);
        if (this.code(end) !== 0x28) {
          this.out.push(name);
          this.i = end;
          continue;
        }
        const lower = asciiLower(name);
        if (lower === "url") {
          this.i = this.url(end + 1);
        } else if (FUNCTIONS.has(lower)) {
          this.out.push(name + "(");
          this.i = end + 1;
        } else {
          this.flags.add("webCssFunctions");
          this.out.push(" ");
          this.i = this.skipBrackets(end + 1);
        }
      } else {
        this.out.push(s[this.i]);
        this.i++;
      }
    }
    return this.out.join("").replace(/^[ \t\n]+|[ \t\n]+$/g, "");
  }
}

/** Clean one theme's custom web styles. The result can be longer than the input, so the caller checks the 16 KB size
 *  cap on both. */
export function sanitizeWebCss(input: string): WebCssResult {
  const flags = new Set<WebCssNote>();
  const css = new Cleaner(normalise(input, flags), flags).run();
  return { css, notes: WEB_CSS_NOTE_ORDER.filter((note) => flags.has(note)) };
}
