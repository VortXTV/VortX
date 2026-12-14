// Bidirectional mapping between the synced account doc's per-profile settings and the webapp's flat
// Settings shape. This is the read-down (account -> webapp) and write-up (webapp -> account) bridge so
// settings the user sets in a VortX app or the vortx.tv dashboard show on the web, and vice-versa.
//
// Two doc shapes carry the same values:
//   - doc.vortx.profiles[main].settings        -> app-authored mirror, top-level key `accentID`
//   - doc.profileEdits.roster[main].settings   -> web/dashboard-authored, top-level key `accent`
// Both nest playback/stream knobs under `settings.playback`. We read both (profileEdits wins when newer
// than the vortx mirror, matching the roster overlay rule), and we WRITE the dashboard-compatible shape
// (`accent`, nested `playback`) into doc.profileEdits so the webapp round-trips with the dashboard and
// the app treats it identically. Every field is validated against the webapp's own enums/ranges before
// it is applied, so a value the webapp does not understand is ignored rather than corrupting state.

import {
  ACCENTS,
  TEXT_MIN,
  TEXT_MAX,
  canonSubMode,
  canonSafety,
  canonSubFont,
  canonSubColor,
  canonSubEdge,
  canonSubScale,
  canonicalizeSettings,
  type Settings,
  type Background,
  type SourceType,
} from "./settings";

import { BADGE_KEYS, badgeSettings } from "./sourceBadgeSettings";

type Obj = Record<string, unknown>;

const obj = (v: unknown): Obj => (v && typeof v === "object" && !Array.isArray(v) ? (v as Obj) : {});
const str = (v: unknown): string | undefined => (typeof v === "string" ? v : undefined);
const bool = (v: unknown): boolean | undefined => (typeof v === "boolean" ? v : undefined);
const num = (v: unknown): number | undefined => (typeof v === "number" && Number.isFinite(v) ? v : undefined);
const clamp = (n: number, lo: number, hi: number): number => Math.min(hi, Math.max(lo, n));
function oneOf<T extends string>(v: unknown, set: readonly T[]): T | undefined {
  return typeof v === "string" && (set as readonly string[]).includes(v) ? (v as T) : undefined;
}

const BACKGROUNDS = ["warm", "oled"] as const;
const SOURCE_TYPES: readonly SourceType[] = ["debrid", "usenet", "torrent", "direct"];
// The synced enums are NOT restated here on purpose: settings.ts owns the vocabulary and this module reads
// it through the canon* helpers. This file previously kept its own copy of all five lists, which is exactly
// how the webapp drifted from the app without anything failing loudly.

/** The MAIN/owner profile id in the synced doc (the profile whose settings mirror the webapp's single
 *  global Settings). The entry flagged `main`, else the first profile. Null when there are no profiles. */
export function mainProfileId(doc: Obj): string | null {
  const vortx = obj(doc.vortx);
  const profiles = Array.isArray(vortx.profiles) ? (vortx.profiles as unknown[]) : [];
  const rows = profiles.filter((p): p is Obj => !!p && typeof p === "object" && (p as Obj).id != null);
  if (!rows.length) return null;
  const main = rows.find((p) => p.main === true) ?? rows[0];
  return String(main.id);
}

/** Merge the app-mirror and (when newer) the web/dashboard overlay into one settings object for the main
 *  profile: top-level {...} plus a merged `playback`. Returns {} when there is no main profile. Exported
 *  so write-up can use it as the base it merges webapp-owned keys over (preserving unmodeled keys). */
export function effectiveMainSettings(doc: Obj): Obj {
  const vortx = obj(doc.vortx);
  const mainId = mainProfileId(doc);
  if (!mainId) return {};
  const profiles = (Array.isArray(vortx.profiles) ? vortx.profiles : []) as Obj[];
  const base = obj(profiles.find((p) => obj(p).id != null && String(obj(p).id) === mainId)?.settings);

  let overlay: Obj = {};
  const edits = obj(doc.profileEdits);
  const newer = (num(edits.editedAt) ?? 0) > (num(vortx.updatedAt) ?? 0);
  if (newer && Array.isArray(edits.roster)) {
    const e = (edits.roster as Obj[]).find((r) => obj(r).id != null && String(obj(r).id) === mainId);
    if (e) overlay = obj(e.settings);
  }
  return { ...base, ...overlay, playback: { ...obj(base.playback), ...obj(overlay.playback) } };
}

/** READ-DOWN: build a validated Partial<Settings> from the synced doc's main-profile settings. Only keys
 *  present and valid are included, so missing/odd values fall back to the webapp's current value. */
export function settingsPatchFromDoc(doc: Obj): Partial<Settings> {
  const s = effectiveMainSettings(doc);
  const p = obj(s.playback);
  const out: Partial<Settings> = {};

  // Appearance (top-level on the settings object).
  const badges = badgeSettings(s);
  for (const key of BADGE_KEYS) if (key in s) Object.assign(out, { [key]: badges[key] });
  const accent = str(s.accentID) ?? str(s.accent); // app uses accentID, dashboard uses accent
  if (accent && ACCENTS.some((a) => a.id === accent)) out.accentID = accent;
  const bg = oneOf<Background>(s.oled === true ? "oled" : s.oled === false ? "warm" : undefined, BACKGROUNDS);
  if (bg) out.background = bg;
  const ts = num(s.textScale);
  if (ts !== undefined) out.textScale = clamp(ts, TEXT_MIN, TEXT_MAX);

  // Playback + subtitles.
  const audio = str(p.audioLang);
  if (audio !== undefined) out.audioLang = audio;
  const sub = str(p.subtitleLang);
  if (sub !== undefined) out.subtitleLang = sub;
  // canon* accepts the app's vocabulary AND migrates the webapp's own legacy spellings, so a doc this
  // browser corrupted before the fix reads back as the user's intent instead of being dropped.
  const mode = canonSubMode(p.forced ?? p.forcedPolicy);
  if (mode) out.subtitlesMode = mode;
  const font = canonSubFont(p.subFont);
  if (font) out.subtitleFont = font;
  const color = canonSubColor(p.subColor);
  if (color) out.subtitleColor = color;
  const edge = canonSubEdge(p.subBackground);
  if (edge) out.subtitleEdge = edge;
  const ss = num(p.subSizeScale);
  if (ss !== undefined) out.subtitleScale = canonSubScale(ss);

  // Stream filtering + ranking.
  const ao = bool(p.useAddonOrder);
  if (ao !== undefined) out.useAddonOrder = ao;
  if (Array.isArray(p.sourceTypeOrder)) {
    const order = (p.sourceTypeOrder as unknown[]).map((x) => oneOf<SourceType>(x, SOURCE_TYPES)).filter((x): x is SourceType => !!x);
    if (order.length) out.sourceOrder = [...new Set(order)];
  }
  const safety = canonSafety(p.safetyMode);
  if (safety) out.safetyFilter = safety;
  const inst = bool(p.instantOnly);
  if (inst !== undefined) out.instantOnly = inst;
  const dead = bool(p.hideDeadTorrents);
  if (dead !== undefined) out.hideDeadTorrents = dead;
  const hdr = bool(p.hdrOnly);
  if (hdr !== undefined) out.hdrOnly = hdr;
  const av1 = bool(p.excludeAV1);
  if (av1 !== undefined) out.hideAV1 = av1;
  const exc = str(p.excludeKeywords);
  if (exc !== undefined) out.hideWords = exc;
  const inc = str(p.includeKeywords);
  if (inc !== undefined) out.requireWords = inc;
  // Match words as patterns is read down but never written up (the account's playback parser does not take it
  // from the web yet). It says how the synced Hide and Require words read, so this browser follows the account
  // and the words mean the same on every device. The apps read an unset switch as off when they apply a
  // profile, so an account profile without it reads as off here too.
  if (mainProfileId(doc)) out.keywordsAreRegex = bool(p.keywordsAreRegex) ?? false;
  const maxRes = num(p.maxResolution);
  if (maxRes !== undefined) out.maxQuality = maxRes;
  const maxGb = num(p.maxFileSizeGB);
  if (maxGb !== undefined) out.maxFileSizeGB = maxGb;

  return out;
}

/** WRITE-UP: merge the webapp's Settings (the keys the webapp owns) onto the main profile's EXISTING
 *  settings object, preserving keys the webapp does not model (avatar, isKids, subSize, keywordsAreRegex,
 *  etc.) so a web write never drops an app/dashboard value. Returns the new settings object to store at
 *  doc.profileEdits.roster[main].settings (dashboard-compatible shape: `accent` + nested `playback`). */
const SYNCED_PROFILE_SETTING_KEYS: readonly (keyof Settings)[] = [
  "accentID",
  ...BADGE_KEYS,
  "background",
  "textScale",
  "audioLang",
  "subtitleLang",
  "subtitlesMode",
  "subtitleScale",
  "useAddonOrder",
  "sourceOrder",
  "safetyFilter",
  "instantOnly",
  "hideDeadTorrents",
  "hdrOnly",
  "hideAV1",
  "hideWords",
  "requireWords",
  "maxQuality",
  "maxFileSizeGB",
  "subtitleFont",
  "subtitleColor",
  "subtitleEdge",
];

export function mergeWebappSettingsPatchIntoProfile(
  existing: unknown,
  sIn: Settings,
  changedKeys: readonly (keyof Settings)[],
): Obj {
  const base = obj(existing);
  // Canonicalize AT THE BOUNDARY. getSettings() already heals what it loads, but this is the one function
  // that puts web values into the account doc, and the app reads those values raw. Gating here means no
  // future caller (a test, an importer, a restored backup) can push a foreign id into someone's account.
  const s = canonicalizeSettings(sIn);
  const changed = new Set(changedKeys);
  const next: Obj = { ...base };
  const playback: Obj = { ...obj(base.playback) };

  // Write BOTH accent spellings together so neither reader is masked by a stale sibling value.
  if (changed.has("accentID")) {
    next.accent = s.accentID;
    next.accentID = s.accentID;
  }
  for (const key of BADGE_KEYS) if (changed.has(key)) next[key] = s[key];
  if (changed.has("background")) next.oled = s.background === "oled";
  if (changed.has("textScale")) next.textScale = s.textScale;
  if (changed.has("audioLang")) playback.audioLang = s.audioLang;
  if (changed.has("subtitleLang")) playback.subtitleLang = s.subtitleLang;
  if (changed.has("subtitlesMode")) playback.forced = s.subtitlesMode;
  if (changed.has("subtitleFont")) playback.subFont = s.subtitleFont;
  if (changed.has("subtitleColor")) playback.subColor = s.subtitleColor;
  if (changed.has("subtitleEdge")) playback.subBackground = s.subtitleEdge;
  if (changed.has("subtitleScale")) playback.subSizeScale = s.subtitleScale;
  if (changed.has("useAddonOrder")) playback.useAddonOrder = s.useAddonOrder;
  if (changed.has("sourceOrder")) playback.sourceTypeOrder = [...s.sourceOrder];
  if (changed.has("safetyFilter")) playback.safetyMode = s.safetyFilter;
  if (changed.has("instantOnly")) playback.instantOnly = s.instantOnly;
  if (changed.has("hideDeadTorrents")) playback.hideDeadTorrents = s.hideDeadTorrents;
  if (changed.has("hdrOnly")) playback.hdrOnly = s.hdrOnly;
  if (changed.has("hideAV1")) playback.excludeAV1 = s.hideAV1;
  if (changed.has("hideWords")) playback.excludeKeywords = s.hideWords;
  if (changed.has("requireWords")) playback.includeKeywords = s.requireWords;
  if (changed.has("maxQuality")) playback.maxResolution = s.maxQuality;
  if (changed.has("maxFileSizeGB")) playback.maxFileSizeGB = s.maxFileSizeGB;

  next.playback = playback;
  return next;
}

export function mergeWebappSettingsIntoProfile(existing: unknown, sIn: Settings): Obj {
  return mergeWebappSettingsPatchIntoProfile(existing, sIn, SYNCED_PROFILE_SETTING_KEYS);
}
