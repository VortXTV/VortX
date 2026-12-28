// Only for human-readable provider fields. Keep the original values for routes, search,
// filenames and storage. The result is plain text and still needs escaping in HTML.
const named = new Map(Object.entries({
  amp: "&", AMP: "&", lt: "<", LT: "<", gt: ">", GT: ">", quot: '"', QUOT: '"', apos: "'",
  ndash: "–", mdash: "—", hellip: "…", bull: "•", trade: "™", euro: "€", minus: "−", times: "×",
  lsquo: "‘", rsquo: "’", sbquo: "‚", ldquo: "“", rdquo: "”", bdquo: "„", prime: "′", Prime: "″",
  lsaquo: "‹", rsaquo: "›", OElig: "Œ", oelig: "œ", Scaron: "Š", scaron: "š", Yuml: "Ÿ",
  ensp: " ", emsp: " ", thinsp: " ", NewLine: "\n", Tab: " ", colon: ":", sol: "/", equals: "=",
  lrm: "", rlm: "", zwj: "\u200d", zwnj: "\u200c", COPY: "©", REG: "®",
}));
// Latin-1 named references, in code point order.
const latin = "nbsp iexcl cent pound curren yen brvbar sect uml copy ordf laquo not shy reg macr " +
  "deg plusmn sup2 sup3 acute micro para middot cedil sup1 ordm raquo frac14 frac12 frac34 iquest " +
  "Agrave Aacute Acirc Atilde Auml Aring AElig Ccedil Egrave Eacute Ecirc Euml Igrave Iacute Icirc Iuml " +
  "ETH Ntilde Ograve Oacute Ocirc Otilde Ouml times Oslash Ugrave Uacute Ucirc Uuml Yacute THORN szlig " +
  "agrave aacute acirc atilde auml aring aelig ccedil egrave eacute ecirc euml igrave iacute icirc iuml " +
  "eth ntilde ograve oacute ocirc otilde ouml divide oslash ugrave uacute ucirc uuml yacute thorn yuml";
latin.split(" ").forEach((name, index) => named.set(name, String.fromCharCode(160 + index)));

function decode(reference: string, name: string): string {
  if (name[0] !== "#") return named.get(name) ?? reference;
  const hex = name[1] === "x" || name[1] === "X";
  const code = parseInt(name.slice(hex ? 2 : 1), hex ? 16 : 10);
  return code > 0x10ffff || (code >= 0xd800 && code <= 0xdfff) ? reference : String.fromCodePoint(code);
}

function bounded(value: string): string {
  if (value.length <= 8192) return value;
  let end = 0;
  for (let count = 0; count < 8192 && end < value.length; count++) {
    end += value.codePointAt(end)! > 0xffff ? 2 : 1;
  }
  return end === value.length ? value : value.slice(0, end) + "…";
}

// Regional indicators often render as two boxes on TV and desktop. Region names
// don't presume a language or require measuring a font for every row.
let regions: Intl.DisplayNames | null | undefined;
function region(pair: string): string {
  const code = String.fromCharCode(pair.codePointAt(0)! - 0x1f1e6 + 65, pair.codePointAt(2)! - 0x1f1e6 + 65);
  try {
    if (regions === undefined) regions = new Intl.DisplayNames(undefined, { type: "region", fallback: "none" });
    return "[" + (regions?.of(code) || code) + "]";
  } catch {
    regions = null;
    return "[" + code + "]";
  }
}

const reference = /&(#(?:[xX][a-fA-F0-9]{1,8}|\d{1,10})|[a-zA-Z][a-zA-Z0-9]{1,30});/g;

// A reader may span several blocks. Keep a possible unfinished reference (at
// most 33 code units) for the next block and rejoin before the next pass.
function decodePass(value: string): string {
  if (value.length <= 8192) return value.replace(reference, decode);
  const pieces: string[] = [];
  let start = 0;
  while (start < value.length) {
    let end = Math.min(start + 8192, value.length);
    if (end < value.length) {
      const tail = value.slice(end - 33, end);
      const amp = tail.lastIndexOf("&");
      if (amp >= 0 && !tail.includes(";", amp)) end -= tail.length - amp;
    }
    pieces.push(value.slice(start, end).replace(reference, decode));
    start = end;
  }
  return pieces.join("");
}

function readable(raw: unknown, reader: boolean): string {
  if (typeof raw !== "string") return "";
  let value = reader ? raw : bounded(raw);
  if (!/[&<\x00-\x1f\x7f-\uffff]/.test(value)) return value;
  for (let pass = 0; pass < 2 && value.includes("&"); pass++) {
    const next = decodePass(value);
    if (next === value) break;
    value = next;
  }
  value = value.replace(/<br[ \t]*\/?>|\r\n?|[\u2028\u2029]/gi, "\n").replace(/\t/g, " ")
    .replace(/[\x00-\x09\x0b-\x1f\x7f-\x9f\u061c\u200b\u200e\u200f\u202a-\u202e\u2060\u2066-\u206f\ufeff]/g, "")
    .replace(/[\ud800-\udfff]/gu, "�");
  if (!value.includes("\ud83c")) return value;
  value = value.replace(/[\u{1f1e6}-\u{1f1ff}]{2}/gu, region);
  return reader ? value : bounded(value);
}

/** Use before privacy checks or shortening a caption. Isolate only after those operations. */
export function plainDisplayText(raw: unknown): string {
  return readable(raw, false);
}

/** Only for an explicitly expanded synopsis. Lists and previews retain their field limit. */
export function displayReaderText(raw: unknown): string {
  return isolateDisplayText(readable(raw, true));
}

/** Keep direction local to the label, including in aria-label, status and document title.
 * Isolates cannot span paragraphs. Technical runs like S01E02 and 10:30 stay together. */
export function isolateDisplayText(value: string): string {
  if (!/[\u0590-\u08ff\ufb1d-\ufdff\ufe70-\ufefc\u{10800}-\u{10fff}\u{1e800}-\u{1eeff}]/u.test(value)) return value;
  return value.replace(/[^\n]+/g, line => "\u2068" +
    line.replace(/[\p{Script=Latin}\p{N}][\p{Script=Latin}\p{M}\p{N}]*(?:[.:/+_-][\p{Script=Latin}\p{N}][\p{Script=Latin}\p{M}\p{N}]*)*/gu, "\u2066$&\u2069") + "\u2069");
}

export function displayText(raw: unknown): string {
  return isolateDisplayText(plainDisplayText(raw));
}

/** Decorative placeholder from an already displayed label, before HTML escaping. */
export function displayInitial(label: string): string {
  return /[^\s\u2066-\u2069]/u.exec(label)?.[0] ?? "?";
}
