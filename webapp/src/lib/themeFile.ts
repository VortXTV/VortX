// Version 1 theme files: read one, keep it within the ranges and size caps, make sure text and controls stay easy to
// read (the contrast floors, fixed automatically with a note), clean its custom web styles, and write it back out in
// one canonical form. This is groundwork only: nothing here applies a theme yet.
//
// The Apple (ThemeFile.swift) and Android (ThemeFile.kt) twins follow these rules step for step, and all three replay
// scripts/fixtures/theme-file-v1.json, so a theme reads, corrects and writes out the same way on every device.
//
// What a theme can set: the accent, its glow, the four surfaces and the dividers, the focus ring, the player accent,
// true black or tinted backgrounds, text size, corner rounding, depth and (web, desktop, LG and Samsung only) custom
// web styles. What it can't: text colours, the warning and status colours, fonts, imagery, the X mark and layout.
// VortX works out the ink on the accent itself.

import { readStrictJson, type JsonObject, type JsonValue } from "./themeJson";
import { sanitizeWebCss } from "./themeCss";

export const THEME_FORMAT = "vortx-theme";
export const THEME_VERSION = 1;

export const THEME_LIMITS = {
  maxFileBytes: 65536,
  maxDepth: 16,
  maxNameLength: 40,
  maxAuthorLength: 40,
  maxWebCssBytes: 16384,
} as const;

export interface ThemeRange { min: number; max: number; default: number }
export const TEXT_SCALE_RANGE: ThemeRange = { min: 0.8, max: 1.4, default: 1.0 };
export const CORNER_SCALE_RANGE: ThemeRange = { min: 0.5, max: 1.5, default: 1.0 };

export const THEME_CHROMES = ["tinted", "oled"] as const;
export type ThemeChrome = (typeof THEME_CHROMES)[number];
export const DEFAULT_CHROME: ThemeChrome = "tinted";
export const THEME_DEPTHS = ["flat", "standard", "deep"] as const;
export type ThemeDepth = (typeof THEME_DEPTHS)[number];
export const DEFAULT_DEPTH: ThemeDepth = "standard";

/** VortX's own colours a theme is checked against (the text tiers, the two inks for the accent, the player glass). */
export const THEME_INKS = {
  textPrimary: "#F6F1E9",
  textSecondary: "#BCB1A1",
  textTertiary: "#9E9485",
  inkDark: "#1A1A1C",
  inkLight: "#F7F7F5",
  playerScrim: "#141110",
} as const;

/** WCAG contrast floors: 4.5 to 1 for text, 3 to 1 for controls (focus, progress, accents). */
export const TEXT_CONTRAST_FLOOR = 4.5;
export const UI_CONTRAST_FLOOR = 3.0;
/** The faintest text each surface carries. */
export const SURFACE_TEXT_FLOORS = {
  canvas: "textTertiary",
  surface1: "textTertiary",
  surface2: "textSecondary",
  surface3: "textSecondary",
} as const;

export const OLED_LADDER = ["#000000", "#0E0E0F", "#181819", "#242426", "#323234"] as const;
export const TINTED_BRIGHTNESS = [0.085, 0.13, 0.175, 0.225, 0.26] as const;
export const ACCENT_BRIGHT_MIX_STEPS = 15;

export const OPTIONAL_COLOR_KEYS = [
  "accentBright", "canvas", "surface1", "surface2", "surface3", "hairline", "focusRing", "playerAccent",
] as const;
export const FIXED_COLOR_KEYS = ["textPrimary", "textSecondary", "textTertiary", "danger", "ok", "warn"] as const;
export const TOP_LEVEL_KEYS = [
  "format", "version", "name", "author", "chrome", "colors", "textScale", "cornerScale", "depth", "webCss",
] as const;
const SURFACE_KEYS = ["canvas", "surface1", "surface2", "surface3", "hairline"] as const;

export interface ThemeColors {
  accent: string;
  accentBright: string;
  onAccent: string;
  canvas: string;
  surface1: string;
  surface2: string;
  surface3: string;
  hairline: string;
  focusRing: string;
  playerAccent: string;
}

export interface ThemeFileTheme {
  name: string;
  author?: string;
  chrome: ThemeChrome;
  colors: ThemeColors;
  textScale: number;
  cornerScale: number;
  depth: ThemeDepth;
  webCss?: string;
}

export interface ThemeNote { code: string; field: string | null }
export type ThemeRefusal = "tooLarge" | "unreadable" | "newerVersion" | "noAccent";
export type ThemeResult =
  | { ok: true; theme: ThemeFileTheme; notes: ThemeNote[] }
  | { ok: false; refusal: ThemeRefusal };

// MARK: colour maths (integers in, integers out, so every device lands on the same hex)

export type Rgb = readonly [number, number, number];

/** #RGB or #RRGGBB, any case. Anything else is null. */
export function parseHexColor(value: unknown): Rgb | null {
  if (typeof value !== "string" || !/^#(?:[0-9a-fA-F]{3}|[0-9a-fA-F]{6})$/.test(value)) return null;
  const digits = value.length === 4 ? [...value.slice(1)].map((d) => d + d).join("") : value.slice(1);
  return [parseInt(digits.slice(0, 2), 16), parseInt(digits.slice(2, 4), 16), parseInt(digits.slice(4, 6), 16)];
}

export function hexColor(c: Rgb): string {
  return "#" + c.map((v) => v.toString(16).toUpperCase().padStart(2, "0")).join("");
}

function linear(channel: number): number {
  const s = channel / 255;
  return s <= 0.04045 ? s / 12.92 : Math.pow((s + 0.055) / 1.055, 2.4);
}

function luminance(c: Rgb): number {
  return 0.2126 * linear(c[0]) + 0.7152 * linear(c[1]) + 0.0722 * linear(c[2]);
}

/** The WCAG 2 contrast ratio, 1 to 21. */
export function contrastRatio(a: Rgb, b: Rgb): number {
  const la = luminance(a);
  const lb = luminance(b);
  return (Math.max(la, lb) + 0.05) / (Math.min(la, lb) + 0.05);
}

/** steps fiftieths of the way to white (or black), rounded half up in whole numbers. */
export function mixToward(c: Rgb, white: boolean, steps: number): Rgb {
  const channel = (v: number) => (white ? v + Math.floor(((255 - v) * steps + 25) / 50) : v - Math.floor((v * steps + 25) / 50));
  return [channel(c[0]), channel(c[1]), channel(c[2])];
}

/** The first colour, from c itself toward white (or black) in fiftieths, that passes; white (or black) at worst. */
export function adjustUntil(c: Rgb, white: boolean, passes: (candidate: Rgb) => boolean): Rgb {
  for (let steps = 0; steps <= 50; steps++) {
    const candidate = mixToward(c, white, steps);
    if (passes(candidate)) return candidate;
  }
  return mixToward(c, white, 50);
}

/** A dark surface at brightness (0 to 1) carrying the accent's hue at half its saturation, capped at 0.34: the
 *  same generator the apps' tinted chrome uses, written in plain maths so every device gets the same digits. */
export function tintedDark(accent: Rgb, brightness: number): Rgb {
  const [r, g, b] = accent;
  const max = Math.max(r, g, b);
  const delta = max - Math.min(r, g, b);
  const saturation = max === 0 ? 0 : delta / max;
  let hue = 0;
  if (delta !== 0) {
    if (max === r) {
      hue = (g - b) / delta;
      if (hue < 0) hue += 6;
    } else if (max === g) {
      hue = (b - r) / delta + 2;
    } else {
      hue = (r - g) / delta + 4;
    }
  }
  const chroma = brightness * Math.min(saturation * 0.5, 0.34);
  const x = chroma * (1 - Math.abs(hue - 2 * Math.floor(hue / 2) - 1));
  const m = brightness - chroma;
  const sextants: [number, number, number][] = [
    [chroma, x, 0], [x, chroma, 0], [0, chroma, x], [0, x, chroma], [x, 0, chroma], [chroma, 0, x],
  ];
  const [r1, g1, b1] = sextants[Math.floor(hue)];
  const to255 = (v: number) => Math.floor((v + m) * 255 + 0.5);
  return [to255(r1), to255(g1), to255(b1)];
}

const ink = (key: keyof typeof THEME_INKS): Rgb => parseHexColor(THEME_INKS[key]) as Rgb;

// MARK: reading

const utf8Length = (text: string) => new TextEncoder().encode(text).length;

/** Control characters become spaces, runs of spaces become one, and spaces at the ends go. */
function cleanText(text: string): string {
  return text.replace(/[\u0000-\u001f\u007f-\u009f]/g, " ").replace(/ +/g, " ").replace(/^ | $/g, "");
}

/** The first limit code points, with any space left at the end trimmed. */
function shorten(text: string, limit: number): { text: string; shortened: boolean } {
  const points = Array.from(text);
  if (points.length <= limit) return { text, shortened: false };
  return { text: points.slice(0, limit).join("").replace(/ +$/, ""), shortened: true };
}

const round2 = (v: number) => Math.floor(v * 100 + 0.5) / 100;
const isObject = (v: JsonValue | undefined): v is JsonObject => v instanceof Map;

class Notes {
  readonly list: ThemeNote[] = [];
  add(code: string, field: string | null = null): void {
    if (!this.list.some((n) => n.code === code && n.field === field)) this.list.push({ code, field });
  }
}

function readChoice<T extends string>(root: JsonObject, key: string, values: readonly T[], fallback: T, notes: Notes): T {
  if (!root.has(key)) return fallback;
  const value = root.get(key);
  if (typeof value === "string" && (values as readonly string[]).includes(value)) return value as T;
  notes.add("invalidValue", key);
  return fallback;
}

function readRange(root: JsonObject, key: string, range: ThemeRange, notes: Notes): number {
  if (!root.has(key)) return range.default;
  const value = root.get(key);
  if (typeof value !== "number") {
    notes.add("invalidValue", key);
    return range.default;
  }
  const clamped = Math.min(Math.max(value, range.min), range.max);
  if (clamped !== value) notes.add("rangeAdjusted", key);
  return round2(clamped);
}

function readName(root: JsonObject, notes: Notes): string {
  const raw = root.get("name");
  const name = typeof raw === "string" ? cleanText(raw) : "";
  if (!name) {
    notes.add("nameMissing");
    return UNTITLED_THEME_NAME;
  }
  const short = shorten(name, THEME_LIMITS.maxNameLength);
  if (short.shortened) notes.add("nameShortened");
  return short.text;
}

function readAuthor(root: JsonObject, notes: Notes): string | undefined {
  if (!root.has("author")) return undefined;
  const raw = root.get("author");
  if (typeof raw !== "string") {
    notes.add("invalidValue", "author");
    return undefined;
  }
  const author = cleanText(raw);
  if (!author) return undefined;
  const short = shorten(author, THEME_LIMITS.maxAuthorLength);
  if (short.shortened) notes.add("authorShortened");
  return short.text;
}

function readColors(colors: JsonObject, accent0: Rgb, chrome: ThemeChrome, notes: Notes): ThemeColors {
  const given = new Map<string, Rgb>();
  for (const key of OPTIONAL_COLOR_KEYS) {
    if (!colors.has(key)) continue;
    const color = parseHexColor(colors.get(key));
    if (color) given.set(key, color);
    else notes.add("invalidValue", key);
  }

  const surfaces = new Map<string, Rgb>();
  SURFACE_KEYS.forEach((key, i) => {
    surfaces.set(key, given.get(key)
      ?? (chrome === "oled" ? (parseHexColor(OLED_LADDER[i]) as Rgb) : tintedDark(accent0, TINTED_BRIGHTNESS[i])));
  });
  if (chrome === "oled" && hexColor(surfaces.get("canvas") as Rgb) !== "#000000") {
    surfaces.set("canvas", [0, 0, 0]);
    notes.add("oledCanvas");
  }
  for (const [key, inkKey] of Object.entries(SURFACE_TEXT_FLOORS)) {
    const text = ink(inkKey);
    const surface = surfaces.get(key) as Rgb;
    if (contrastRatio(text, surface) < TEXT_CONTRAST_FLOOR) {
      surfaces.set(key, adjustUntil(surface, false, (c) => contrastRatio(text, c) >= TEXT_CONTRAST_FLOOR));
      notes.add("contrastDarkened", key);
    }
  }
  const canvas = surfaces.get("canvas") as Rgb;
  const surface1 = surfaces.get("surface1") as Rgb;

  let accent = accent0;
  if (contrastRatio(accent, canvas) < UI_CONTRAST_FLOOR) {
    accent = adjustUntil(accent, true, (c) => contrastRatio(c, canvas) >= UI_CONTRAST_FLOOR);
    notes.add("contrastLightened", "accent");
  }
  const dark = ink("inkDark");
  const light = ink("inkLight");
  if (Math.max(contrastRatio(dark, accent), contrastRatio(light, accent)) < TEXT_CONTRAST_FLOOR) {
    accent = adjustUntil(accent, true, (c) => contrastRatio(dark, c) >= TEXT_CONTRAST_FLOOR);
    notes.add("contrastLightened", "accent");
  }
  const onAccent = contrastRatio(dark, accent) >= contrastRatio(light, accent) ? dark : light;

  let accentBright = given.get("accentBright") ?? mixToward(accent, true, ACCENT_BRIGHT_MIX_STEPS);
  if (contrastRatio(accentBright, canvas) < UI_CONTRAST_FLOOR) {
    accentBright = adjustUntil(accentBright, true, (c) => contrastRatio(c, canvas) >= UI_CONTRAST_FLOOR);
    notes.add("contrastLightened", "accentBright");
  }
  const ringPasses = (c: Rgb) => contrastRatio(c, canvas) >= UI_CONTRAST_FLOOR && contrastRatio(c, surface1) >= UI_CONTRAST_FLOOR;
  let focusRing = given.get("focusRing") ?? accentBright;
  if (!ringPasses(focusRing)) {
    focusRing = adjustUntil(focusRing, true, ringPasses);
    notes.add("contrastLightened", "focusRing");
  }
  const scrim = ink("playerScrim");
  let playerAccent = given.get("playerAccent") ?? accent;
  if (contrastRatio(playerAccent, scrim) < UI_CONTRAST_FLOOR) {
    playerAccent = adjustUntil(playerAccent, true, (c) => contrastRatio(c, scrim) >= UI_CONTRAST_FLOOR);
    notes.add("contrastLightened", "playerAccent");
  }
  const hex = (key: string) => hexColor(surfaces.get(key) as Rgb);
  return {
    accent: hexColor(accent), accentBright: hexColor(accentBright), onAccent: hexColor(onAccent),
    canvas: hex("canvas"), surface1: hex("surface1"), surface2: hex("surface2"), surface3: hex("surface3"),
    hairline: hex("hairline"), focusRing: hexColor(focusRing), playerAccent: hexColor(playerAccent),
  };
}

function readWebCss(root: JsonObject, notes: Notes): string | undefined {
  if (!root.has("webCss")) return undefined;
  const raw = root.get("webCss");
  if (typeof raw !== "string") {
    notes.add("invalidValue", "webCss");
    return undefined;
  }
  if (utf8Length(raw) > THEME_LIMITS.maxWebCssBytes) {
    notes.add("webCssTooLarge");
    return undefined;
  }
  // Cleaning can make the styles longer (a < in quotes becomes \3c, one in a built in image %3C, and open quotes get
  // closed), so the cap applies to what is kept too. That keeps every theme VortX writes out well under 64 KB.
  const cleaned = sanitizeWebCss(raw);
  if (utf8Length(cleaned.css) > THEME_LIMITS.maxWebCssBytes) {
    notes.add("webCssTooLarge");
    return undefined;
  }
  cleaned.notes.forEach((code) => notes.add(code));
  return cleaned.css || undefined;
}

function readTheme(root: JsonObject): ThemeResult {
  if (root.get("format") !== THEME_FORMAT) return { ok: false, refusal: "unreadable" };
  const version = root.get("version");
  if (typeof version !== "number" || Math.floor(version) !== version || version < 1) return { ok: false, refusal: "unreadable" };
  if (version > THEME_VERSION) return { ok: false, refusal: "newerVersion" };
  const colors = root.get("colors");
  const accent = isObject(colors) ? parseHexColor(colors.get("accent")) : null;
  if (!isObject(colors) || !accent) return { ok: false, refusal: "noAccent" };

  const notes = new Notes();
  const name = readName(root, notes);
  const author = readAuthor(root, notes);
  const chrome = readChoice(root, "chrome", THEME_CHROMES, DEFAULT_CHROME, notes);
  let unused = false;
  let fixed = false;
  for (const key of colors.keys()) {
    if (key === "accent" || key === "onAccent" || (OPTIONAL_COLOR_KEYS as readonly string[]).includes(key)) continue;
    if ((FIXED_COLOR_KEYS as readonly string[]).includes(key)) fixed = true;
    else unused = true;
  }
  if (fixed) notes.add("fixedColors");
  const palette = readColors(colors, accent, chrome, notes);
  const textScale = readRange(root, "textScale", TEXT_SCALE_RANGE, notes);
  const cornerScale = readRange(root, "cornerScale", CORNER_SCALE_RANGE, notes);
  const depth = readChoice(root, "depth", THEME_DEPTHS, DEFAULT_DEPTH, notes);
  const webCss = readWebCss(root, notes);
  for (const key of root.keys()) if (!(TOP_LEVEL_KEYS as readonly string[]).includes(key)) unused = true;
  if (unused) notes.add("notUsed");

  const theme: ThemeFileTheme = { name, chrome, colors: palette, textScale, cornerScale, depth };
  if (author !== undefined) theme.author = author;
  if (webCss !== undefined) theme.webCss = webCss;
  return { ok: true, theme, notes: notes.list };
}

/** Read a theme file's text. Never throws: a file VortX can't use comes back refused with the reason. */
export function validateTheme(text: string): ThemeResult {
  if (utf8Length(text) > THEME_LIMITS.maxFileBytes) return { ok: false, refusal: "tooLarge" };
  const root = readStrictJson(text, THEME_LIMITS.maxDepth);
  if (!isObject(root)) return { ok: false, refusal: "unreadable" };
  return readTheme(root);
}

/** Read a theme file's bytes, refusing ones that aren't UTF-8. */
export function validateThemeBytes(bytes: Uint8Array): ThemeResult {
  if (bytes.length > THEME_LIMITS.maxFileBytes) return { ok: false, refusal: "tooLarge" };
  let text: string;
  try {
    text = new TextDecoder("utf-8", { fatal: true, ignoreBOM: true }).decode(bytes);
  } catch {
    return { ok: false, refusal: "unreadable" };
  }
  return validateTheme(text);
}

// MARK: writing

function jsonString(text: string): string {
  let out = '"';
  for (const ch of text) {
    const c = ch.codePointAt(0) as number;
    if (ch === '"') out += '\\"';
    else if (ch === "\\") out += "\\\\";
    else if (ch === "\n") out += "\\n";
    else if (ch === "\r") out += "\\r";
    else if (ch === "\t") out += "\\t";
    else if (ch === "\b") out += "\\b";
    else if (ch === "\f") out += "\\f";
    else if (c < 0x20) out += "\\u" + c.toString(16).padStart(4, "0");
    else out += ch;
  }
  return out + '"';
}

const COLOR_ORDER: readonly (keyof ThemeColors)[] = [
  "accent", "accentBright", "onAccent", "canvas", "surface1", "surface2", "surface3", "hairline", "focusRing", "playerAccent",
];

/** The one canonical way to write a theme: fixed field order, no spaces, numbers to two places. */
export function encodeTheme(theme: ThemeFileTheme): string {
  const parts = [`{"format":${jsonString(THEME_FORMAT)},"version":${THEME_VERSION},"name":${jsonString(theme.name)}`];
  if (theme.author !== undefined) parts.push(`,"author":${jsonString(theme.author)}`);
  parts.push(`,"chrome":${jsonString(theme.chrome)},"colors":{`);
  parts.push(COLOR_ORDER.map((key) => `${jsonString(key)}:${jsonString(theme.colors[key])}`).join(","));
  parts.push(`},"textScale":${theme.textScale.toFixed(2)},"cornerScale":${theme.cornerScale.toFixed(2)}`);
  parts.push(`,"depth":${jsonString(theme.depth)}`);
  if (theme.webCss !== undefined) parts.push(`,"webCss":${jsonString(theme.webCss)}`);
  parts.push("}");
  return parts.join("");
}

// MARK: words (the same on Apple and Android; the shared fixture keeps them equal)

export const UNTITLED_THEME_NAME = "Untitled theme";

const REFUSALS: Record<ThemeRefusal, string> = {
  tooLarge: "This theme file is too big. Theme files can be up to 64 KB.",
  unreadable: "This isn't a theme file VortX can read.",
  newerVersion: "This theme was made for a newer version of VortX. Update VortX to use it.",
  noAccent: "This theme has no accent colour, so VortX can't use it.",
};

const NOTES: Record<string, string> = {
  nameMissing: "This theme had no name, so it's called Untitled theme.",
  nameShortened: "The theme's name was shortened to 40 characters.",
  authorShortened: "The creator's name was shortened to 40 characters.",
  invalidValue: "VortX couldn't read the {field} in this theme, so it used the default.",
  oledCanvas: "True black keeps the background black, so this theme's background colour wasn't used.",
  contrastDarkened: "The {field} was too light for text to stay easy to read, so it was made darker.",
  contrastLightened: "The {field} was too dark to stand out clearly, so it was made lighter.",
  rangeAdjusted: "The {field} was outside the range VortX supports, so it was set to the nearest value.",
  fixedColors: "VortX keeps its own text, warning and status colours, so the theme's versions weren't used.",
  notUsed: "Some parts of this file aren't used by VortX themes, so they were left out.",
  webCssTooLarge: "The custom web styles were over 16 KB, so they were left out.",
  webCssImport: "Custom web styles can't load other style sheets, so those lines were removed.",
  webCssLinks: "Custom web styles can only use built in images, so links to other files were removed.",
  webCssRules: "Some @ rules in the custom web styles aren't supported, so they were removed.",
  webCssFunctions: "Some functions in the custom web styles aren't supported, so they were removed.",
  webCssEscapes: "Backslash escapes outside quotes were removed from the custom web styles.",
  webCssCharacters: "Some characters that can't be used in custom web styles were removed.",
};

const FIELDS: Record<string, string> = {
  author: "creator's name",
  chrome: "background style",
  depth: "depth setting",
  textScale: "text size",
  cornerScale: "corner rounding",
  webCss: "custom web styles",
  accent: "accent colour",
  accentBright: "accent glow colour",
  canvas: "background colour",
  surface1: "panel colour",
  surface2: "button colour",
  surface3: "highlight colour",
  hairline: "divider colour",
  focusRing: "focus ring colour",
  playerAccent: "player accent colour",
};

export function refusalMessage(refusal: ThemeRefusal): string {
  return REFUSALS[refusal];
}

/** The note in plain words, with the field named the way a viewer would call it. */
export function noteMessage(note: ThemeNote): string {
  const template = NOTES[note.code] ?? "";
  const field = note.field !== null ? FIELDS[note.field] ?? note.field : "";
  return template.replace("{field}", field);
}
