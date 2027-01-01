// App settings: the web twin of the Apple app's Settings (Theme.swift / ThemeManager). The webapp ships
// the SAME knobs every platform has, scoped to what a serverless browser client can honour: appearance
// (accent theme, warm/OLED background, app text size) and playback language/subtitles. Persisted locally
// (localStorage) and APPLIED LIVE by overriding the CSS custom properties the whole UI already consumes
// (the :root gold theme in app.css is just the default; every control reads var(--accent*) / var(--bg) /
// surfaces, so writing overrides onto documentElement re-themes everything for free).

import { forgetMDBListHealth } from "./serviceHealth";
import { contrastRatio, hexColor, mixToward, parseHexColor, TEXT_CONTRAST_FLOOR, type Rgb } from "./themeFile";
import { BADGE_DEFAULTS, badgeSettings, type BadgeSettings } from "./sourceBadgeSettings";
import { AUTO_TIMING_DEFAULT } from "./subtitleTimingContract";
import { DEFAULT_AUTO_SKIP_DELAY_SECONDS, parseAutoSkipDelay } from "./autoSkip";
import { DEFAULT_STILL_WATCHING_AFTER_EPISODES, parseStillWatchingEpisodes } from "./stillWatching";
import {
  DEFAULT_HOLD_SPEED,
  DEFAULT_SHOW_CLOCK,
  DEFAULT_TIME_LABEL_MODE,
  parseHoldSpeed,
  parseShowClock,
  parseTimeLabelMode,
  type TimeLabelMode,
} from "./playerTimeLabel";

// VOCABULARY (HARD): the six enums below are SYNCED values, not private web state. They are written into
// doc.profileEdits...playback.{forced,safetyMode,subFont,subColor,subBackground,subSizeScale} and read back
// RAW by the Apple app (Profiles.playbackPrefs -> applyPlaybackPrefs -> live UserDefaults). The APP is the
// source of truth for every id here; iOS, tvOS, Android and the vortx.tv dashboard already agree with it.
// The webapp once shipped its OWN spellings ("moderate", "on", "shadow", "none", "cyan", "mint", "mono"),
// which the app cannot parse, so a web write silently corrupted the account's playback state. Do not add,
// rename, or "improve" an id here without changing the app first: an id that is not in the app's list is
// not a nicer label, it is a corrupt value on someone's Apple TV.
//   app source of truth ->  SubtitleStyle.fonts / .colors / .backgrounds / .sizeScaleRange (Player/SubtitleStyle.swift)
//                           TrackPreferences.ForcedPolicy                (Player/TrackPreferences.swift)
//                           the Safety filter Picker tags               (SourcesiOS/iOSSettingsView.swift)
export type Background = "warm" | "oled";
export type SubtitlesMode = "off" | "forced" | "always";
export type SafetyFilter = "off" | "balanced" | "strict";
export type Performance = "auto" | "full" | "reduced";
export type SubtitleFont = "modern" | "classic";
export type SubtitleColor = "white" | "yellow" | "soft" | "grey";
export type SubtitleEdge = "outline" | "shaded" | "box";
/** Subtitle brightness in percent (SubtitleStyle.brightnessLevels on Apple, SubtitleStyle on Android). */
export type SubtitleBrightness = "100" | "80" | "60" | "40";
export type SourceType = "debrid" | "usenet" | "torrent" | "direct";
/** The order a title's source list starts in: the ranked order, largest file or most seeders first. */
export type SourceSort = "addon" | "best" | "size" | "seeders";
/** The lowest quality a source may state (0 = off), the apps' Off / 720p / 1080p / 4K choices. */
export type MinResolution = 0 | 720 | 1080 | 2160;

export interface Settings extends BadgeSettings {
  accentID: string;
  background: Background;
  textScale: number; // 0.80 - 1.40, matching ThemeManager.textScale
  audioLang: string; // ISO 639-1, "" = default
  subtitleLang: string; // ISO 639-1, "" = none
  subtitlesMode: SubtitlesMode;
  autoplayTrailers: boolean;
  // The account switch and this browser must both allow previews. Sound and the local
  // switch never travel in a profile, a synced account snapshot or an exported backup.
  trailerAutoplayAllowed: boolean;
  trailerAutoplaySound: boolean;
  trailerAutoplayOrder: "any" | "oldest" | "latest";
  trailerAutoplayTeasersOnly: boolean;
  // The apps' Playback "Trailer language" row (stremiox.trailerLanguage). Empty follows the audio language, then
  // the browser's language. Device-local: never in the account sync lists (the playback parser rejects it).
  trailerLanguage: string;
  // Presentation stays on this device. Zero retains the browser's automatic delay.
  trailerDelay: 0 | 1 | 3 | 5 | 10;
  trailerFraming: "fit" | "fill" | "zoom";
  trailerFocus: "center" | "top" | "bottom" | "left" | "right";
  lightweightBrowsing: boolean;
  ambientEffects: "system" | "always" | "off";
  mdblistKey: string; // optional MDBList API key for IMDb/RT/TMDB ratings on the detail page
  subtitleScale: number; // 0.7 - 1.8, scales the player's subtitle text (video::cue)
  subtitleBackground: boolean; // legacy translucent-backing flag; superseded by subtitleEdge (kept for migration)
  preferredQuality: number; // auto-pick resolution cap in p (2160/1080/720/480); 0 = Auto (absolute best)

  // ---- Parity with the Apple Settings (the owner's "same settings on every platform" rule) ----
  // Account / Metadata
  tmdbKey: string; // optional TMDB v4 key for richer metadata (twin of the app's Metadata row)
  // Playback
  directLinksOnly: boolean; // hide torrent/magnet sources; only direct + debrid links play
  skipStep: number; // player skip granularity in seconds (10 | 15 | 30)
  // The apps' "Auto-skip intro, recap & credits" (stremiox.autoSkipDelaySeconds): seconds of real playback before a
  // known segment is skipped, 0 = Off. Device-local: never in the account sync lists.
  autoSkipDelaySeconds: number;
  spoilerSafe: boolean; // Hide unwatched episode details on this browser.
  onlineSkipSuggestions: boolean; // Browser-only consent to request title or episode timings.
  // The apps' "Still watching prompt" (vortx.stillWatchingPrompt) and "Ask after this many episodes"
  // (vortx.stillWatchingAfterEpisodes). Device-local: never in the account sync lists.
  stillWatchingPrompt: boolean;
  stillWatchingAfterEpisodes: number;
  // Notifications
  episodeAlerts: boolean; // browser notification when a new episode of an opened series is about to air
  // Streams (filter + ranking, the web twin of iOSSettingsView's Streams group)
  useAddonOrder: boolean; // keep the add-on's own order instead of VortX's ranking
  sourceOrder: SourceType[]; // source-type priority, highest first
  safetyFilter: SafetyFilter; // hide CAM / fake-quality sources
  hideWords: string; // comma-separated words; a source whose label contains any is hidden
  requireWords: string; // comma-separated words; a source that contains any one of them is kept
  instantOnly: boolean; // only cached / instantly-playable sources
  hideDeadTorrents: boolean; // hide torrent sources with no seeders (limited effect on web)
  hdrOnly: boolean; // only HDR / Dolby Vision sources
  hideAV1: boolean; // hide AV1-encoded sources
  maxQuality: number; // resolution cap in p that FILTERS the source list (0 = unlimited)
  maxFileSizeGB: number; // file-size cap in GB that filters the list (0 = unlimited)
  // Appearance
  performance: Performance; // 'reduced' trims animations app-wide (a11y / low-power)
  // Subtitle Style
  subtitleFont: SubtitleFont;
  subtitleColor: SubtitleColor;
  subtitleEdge: SubtitleEdge; // outline / drop-shadow / box / none (the app's "Background" subtitle row)
  // The apps' Subtitle Style "Brightness" row (stremiox.sub.brightness): dims the chosen colour, hue kept.
  // Device-local: never in the account sync lists, because the account's playback parser rejects unknown keys.
  subBrightness: SubtitleBrightness;
  // Audio & Subtitles. Device-local: never in the account sync lists (the native apps sync their own key).
  subtitleAutoTiming: boolean; // "Automatic subtitle timing"; the web player cannot check timing itself yet
  // Backup languages and the subtitle list filter live on this device, outside account playback settings.
  audioFallbackLang: string;
  subtitleFallbackLang: string;
  subOnlyPreferred: boolean;
  // Player controls (playerTimeLabel.ts). Device-local: never in the account sync lists, because the account's
  // playback parser rejects keys it does not know. The apps keep the same values under vortx.player.*.
  timeLabelMode: TimeLabelMode; // the time beside the progress bar: total, time left or the time it ends
  showClock: boolean; // the time of day in the player controls
  verticalSwipes: boolean; // browser only, right-side touch volume
  holdSpeed: number; // the speed a press and hold on the picture plays at (1.5 | 2 | 2.5 | 3)
  // Source list (the Apple and Android key names). Device-local: never in the account sync lists, because the
  // account's playback parser rejects keys it does not know. Every one starts off.
  keywordsAreRegex: boolean; // read Hide words and Require words as one pattern each, not comma separated words
  preferKeywords: string; // comma separated words that lift a source within its type; never hides one
  minResolution: MinResolution; // hide a source that states a lower quality (0 = off); unstated quality is kept
  hideUnknownResolution: boolean; // hide a source that states no quality at all
  preferredAudioOnly: boolean; // hide a release that clearly has one audio language other than yours
  defaultSourceSort: SourceSort; // the order a title's source list starts in
  compactLabels: boolean; // source rows show their pills and facts line, not the full release name
  showSourceExplanations: boolean;
  // Game controller (controllerInput.ts). Device-local like the player controls above; the apps keep the same
  // value under vortx.input.controllerEnabled. Off until the viewer turns it on.
  controllerEnabled: boolean;
}

/** The accent palette, ported 1:1 from ThemeManager.accents (the app's source of truth). base/bright are
 *  the fill + hover/glow; onAccent is the ink drawn ON the fill (per ThemeManager.onAccent): VortX and Ember
 *  keep their brand inks, every other accent takes #1a1a1c or #f7f7f5, whichever reads better by the WCAG
 *  contrast ratio, dark on a tie, so the BEST, Instant and Pinned pills read at 4.5:1 or better. */
export interface Accent {
  id: string;
  label: string;
  base: string;
  bright: string;
  onAccent: string;
}

export const ACCENTS: Accent[] = [
  { id: "vortx", label: "VortX", base: "#d97706", bright: "#f59e0b", onAccent: "#0f0d0a" },
  { id: "ember", label: "Ember", base: "#f2784b", bright: "#ff9163", onAccent: "#1b110b" },
  { id: "ocean", label: "Ocean", base: "#4c90e2", bright: "#6fb0fb", onAccent: "#1a1a1c" },
  { id: "forest", label: "Forest", base: "#60b471", bright: "#7ad48d", onAccent: "#1a1a1c" },
  { id: "royal", label: "Royal", base: "#9473e6", bright: "#b18ffb", onAccent: "#1a1a1c" },
  { id: "crimson", label: "Crimson", base: "#e24f5b", bright: "#fb6b76", onAccent: "#1a1a1c" },
  { id: "gold", label: "Gold", base: "#e2b44a", bright: "#facd66", onAccent: "#1a1a1c" },
  { id: "rose", label: "Rose", base: "#ed739e", bright: "#ff8fb5", onAccent: "#1a1a1c" },
  { id: "mono", label: "Mono", base: "#d1ccc2", bright: "#ebe8e1", onAccent: "#1a1a1c" },
];

/** OLED background overrides (ThemeManager oled branch): true black canvas + neutral surfaces. */
const OLED = { bg: "#000000", surface1: "#0e0e0f", surface2: "#181819", surface3: "#242426", hairline: "#323234" };

/** Subtitle color presets (the app's Subtitle Style "Color" row). Hexes mirror SubtitleStyle.colors so the
 *  swatch previews the colour the player will actually draw; a swatch that renders a different colour than
 *  the app is the same lie as a wrong id, just harder to notice. */
export const SUB_COLORS: Record<SubtitleColor, string> = {
  white: "#ffffff",
  yellow: "#ffff00",
  soft: "#f2f2f2",
  grey: "#b3b3b3",
};

/** Subtitle font presets - the app's "Modern / Classic" choices map to web font stacks (SubtitleStyle.fonts). */
export const SUB_FONTS: Record<SubtitleFont, string> = {
  modern: "system-ui, -apple-system, 'Segoe UI', Roboto, sans-serif",
  classic: "'Times New Roman', Georgia, serif",
};

export const TEXT_MIN = 0.8;
export const TEXT_MAX = 1.4;
export const TEXT_STEP = 0.05;

const KEY = "vortx.web.settings.v1";

/** These local choices never grant playback or sound. */
function browseChoices(s: Partial<Settings>) {
  const { trailerDelay, trailerFraming, trailerFocus, ambientEffects } = s;
  return {
    trailerDelay: trailerDelay === 1 || trailerDelay === 3 || trailerDelay === 5 || trailerDelay === 10 ? trailerDelay : 0,
    trailerFraming: trailerFraming === "fit" || trailerFraming === "zoom" ? trailerFraming : "fill",
    trailerFocus: trailerFocus === "top" || trailerFocus === "bottom" || trailerFocus === "left" || trailerFocus === "right"
      ? trailerFocus : "center",
    lightweightBrowsing: s.lightweightBrowsing === true,
    ambientEffects: ambientEffects === "always" || ambientEffects === "off" ? ambientEffects : "system",
  } as const;
}

const DEFAULTS: Settings = {
  ...BADGE_DEFAULTS,
  accentID: "vortx",
  background: "warm",
  textScale: 1,
  audioLang: "",
  subtitleLang: "",
  subtitlesMode: "always",
  autoplayTrailers: true,
  trailerAutoplayAllowed: false,
  trailerAutoplaySound: false,
  trailerAutoplayOrder: "any",
  trailerAutoplayTeasersOnly: false,
  trailerLanguage: "",
  ...browseChoices({}),
  mdblistKey: "",
  subtitleScale: 1,
  subtitleBackground: true,
  preferredQuality: 0,
  tmdbKey: "",
  directLinksOnly: false,
  skipStep: 10,
  autoSkipDelaySeconds: DEFAULT_AUTO_SKIP_DELAY_SECONDS,
  spoilerSafe: true,
  onlineSkipSuggestions: false,
  stillWatchingPrompt: true,
  stillWatchingAfterEpisodes: DEFAULT_STILL_WATCHING_AFTER_EPISODES,
  episodeAlerts: false,
  useAddonOrder: false,
  sourceOrder: ["debrid", "usenet", "torrent", "direct"],
  safetyFilter: "off",
  hideWords: "",
  requireWords: "",
  instantOnly: false,
  hideDeadTorrents: false,
  hdrOnly: false,
  hideAV1: false,
  maxQuality: 0,
  maxFileSizeGB: 0,
  performance: "auto",
  subtitleFont: "modern",
  subtitleColor: "white",
  subtitleEdge: "outline",
  subBrightness: "100",
  subtitleAutoTiming: AUTO_TIMING_DEFAULT,
  audioFallbackLang: "",
  subtitleFallbackLang: "",
  subOnlyPreferred: false,
  timeLabelMode: DEFAULT_TIME_LABEL_MODE,
  showClock: DEFAULT_SHOW_CLOCK,
  verticalSwipes: false,
  holdSpeed: DEFAULT_HOLD_SPEED,
  keywordsAreRegex: false,
  preferKeywords: "",
  minResolution: 0,
  hideUnknownResolution: false,
  preferredAudioOnly: false,
  defaultSourceSort: "addon",
  compactLabels: false,
  showSourceExplanations: false,
  controllerEnabled: false,
};

// SubtitleStyle.sizeScaleRange (0.60...1.80). The webapp's floor used to be 0.7, so the web slider could
// not express, and silently re-clamped, a 0.6 set on an app.
export const SUB_MIN = 0.6;
export const SUB_MAX = 1.8;
export const SUB_STEP = 0.1;

/** The canonical id list per synced enum: the app's vocabulary, and the ONLY values that may be persisted
 *  or written up. Exported so the pickers and the sync bridge render/validate from one authority instead of
 *  each restating the vocabulary (restating it is how the drift happened in the first place). */
export const SUB_MODE_IDS: readonly SubtitlesMode[] = ["off", "forced", "always"];
export const SAFETY_IDS: readonly SafetyFilter[] = ["off", "balanced", "strict"];
export const SUB_FONT_IDS: readonly SubtitleFont[] = ["modern", "classic"];
export const SUB_COLOR_IDS: readonly SubtitleColor[] = ["white", "yellow", "soft", "grey"];
export const SUB_EDGE_IDS: readonly SubtitleEdge[] = ["outline", "shaded", "box"];
export const SUB_BRIGHTNESS_IDS: readonly SubtitleBrightness[] = ["100", "80", "60", "40"];
/** The trailer languages the web offers: the same languages as its Audio and Subtitle language rows. */
export const TRAILER_LANGUAGE_IDS: readonly string[] = ["en", "es", "fr", "de", "it", "pt", "ru", "ja", "ko", "zh", "hi", "ar"];
export const SOURCE_SORT_IDS: readonly SourceSort[] = ["addon", "best", "size", "seeders"];
export const MIN_RESOLUTION_IDS: readonly MinResolution[] = [0, 720, 1080, 2160];

/** A boolean setting as stored, or its default for anything that is not a real true or false. */
const canonBool = (v: unknown, fallback: boolean): boolean => (typeof v === "boolean" ? v : fallback);
export const canonSourceSort = (v: unknown): SourceSort =>
  (SOURCE_SORT_IDS as readonly unknown[]).includes(v) ? (v as SourceSort) : DEFAULTS.defaultSourceSort;
/** A stored brightness level, or full brightness for anything else, so a bad value never darkens subtitles. */
export const canonSubBrightness = (v: unknown): SubtitleBrightness =>
  (SUB_BRIGHTNESS_IDS as readonly unknown[]).includes(v) ? (v as SubtitleBrightness) : DEFAULTS.subBrightness;
/** A trailer language the web offers, or empty (follow the audio language) for anything else. */
export const canonTrailerLanguage = (v: unknown): string =>
  typeof v === "string" && TRAILER_LANGUAGE_IDS.includes(v) ? v : DEFAULTS.trailerLanguage;
export const canonTrailerOrder = (v: unknown): Settings["trailerAutoplayOrder"] =>
  v === "oldest" || v === "latest" ? v : "any";
export const canonMinResolution = (v: unknown): MinResolution =>
  (MIN_RESOLUTION_IDS as readonly unknown[]).includes(v) ? (v as MinResolution) : DEFAULTS.minResolution;

/** LEGACY SHIM: the webapp's old private spellings -> the app's vocabulary. Real accounts already hold these
 *  values (written by every shipped webapp build to date), in localStorage AND in the synced doc, so reading
 *  them has to MIGRATE rather than reject: rejecting would silently revert a user's real choice. Each legacy
 *  id maps to the app value closest to the user's original intent; "cyan"/"mint" and "none" have no app
 *  equivalent at all and degrade to the app default for that row. Retire a row here only once no live doc can
 *  still carry it, which is not a thing we can currently prove, so treat this table as permanent. */
const LEGACY_SUB_MODE: Readonly<Record<string, SubtitlesMode>> = { on: "always" };
const LEGACY_SAFETY: Readonly<Record<string, SafetyFilter>> = { moderate: "balanced" };
const LEGACY_SUB_FONT: Readonly<Record<string, SubtitleFont>> = { mono: "modern" };
const LEGACY_SUB_COLOR: Readonly<Record<string, SubtitleColor>> = { cyan: "white", mint: "white" };
const LEGACY_SUB_EDGE: Readonly<Record<string, SubtitleEdge>> = { shadow: "shaded", none: "outline" };

/** Canonical id, migrated legacy id, or undefined when the value is absent/unrecognized. Undefined means "I
 *  do not know what this is": every caller then keeps the value it already had rather than inventing one. */
function canonId<T extends string>(v: unknown, ids: readonly T[], legacy: Readonly<Record<string, T>>): T | undefined {
  if (typeof v !== "string") return undefined;
  if ((ids as readonly string[]).includes(v)) return v as T;
  return Object.prototype.hasOwnProperty.call(legacy, v) ? legacy[v] : undefined;
}

export const canonSubMode = (v: unknown): SubtitlesMode | undefined => canonId(v, SUB_MODE_IDS, LEGACY_SUB_MODE);
export const canonSafety = (v: unknown): SafetyFilter | undefined => canonId(v, SAFETY_IDS, LEGACY_SAFETY);
export const canonSubFont = (v: unknown): SubtitleFont | undefined => canonId(v, SUB_FONT_IDS, LEGACY_SUB_FONT);
export const canonSubColor = (v: unknown): SubtitleColor | undefined => canonId(v, SUB_COLOR_IDS, LEGACY_SUB_COLOR);
export const canonSubEdge = (v: unknown): SubtitleEdge | undefined => canonId(v, SUB_EDGE_IDS, LEGACY_SUB_EDGE);

/** Clamp the fine subtitle multiplier into SubtitleStyle.sizeScaleRange. */
export const canonSubScale = (n: number): number => Math.min(SUB_MAX, Math.max(SUB_MIN, n));

/** Force a settings object onto the app's vocabulary, migrating legacy ids and falling back to the default
 *  for anything unrecognized. Applied to every localStorage read, so a browser holding pre-fix values heals
 *  on load and can never write a foreign id back up to the account. */
export function canonicalizeSettings(s: Settings): Settings {
  return {
    ...s,
    ...badgeSettings(s),
    ...browseChoices(s),
    // Old local exports may contain an unreadable preference. Keep the rest available, and keep
    // unknown array slots because a newer build can understand them.
    sourceOrder: Array.isArray(s.sourceOrder) ? s.sourceOrder : [...DEFAULTS.sourceOrder],
    subtitlesMode: canonSubMode(s.subtitlesMode) ?? DEFAULTS.subtitlesMode,
    safetyFilter: canonSafety(s.safetyFilter) ?? DEFAULTS.safetyFilter,
    subtitleFont: canonSubFont(s.subtitleFont) ?? DEFAULTS.subtitleFont,
    subtitleColor: canonSubColor(s.subtitleColor) ?? DEFAULTS.subtitleColor,
    subtitleEdge: canonSubEdge(s.subtitleEdge) ?? DEFAULTS.subtitleEdge,
    subBrightness: canonSubBrightness(s.subBrightness),
    trailerLanguage: canonTrailerLanguage(s.trailerLanguage),
    trailerAutoplayAllowed: s.trailerAutoplayAllowed === true,
    trailerAutoplaySound: s.trailerAutoplaySound === true,
    trailerAutoplayOrder: canonTrailerOrder(s.trailerAutoplayOrder),
    trailerAutoplayTeasersOnly: s.trailerAutoplayTeasersOnly === true,
    autoSkipDelaySeconds: parseAutoSkipDelay(s.autoSkipDelaySeconds),
    stillWatchingPrompt: canonBool(s.stillWatchingPrompt, DEFAULTS.stillWatchingPrompt),
    stillWatchingAfterEpisodes: parseStillWatchingEpisodes(s.stillWatchingAfterEpisodes),
    subtitleScale: canonSubScale(typeof s.subtitleScale === "number" && Number.isFinite(s.subtitleScale) ? s.subtitleScale : 1),
    spoilerSafe: s.spoilerSafe !== false,
    onlineSkipSuggestions: s.onlineSkipSuggestions === true,
    subtitleAutoTiming: typeof s.subtitleAutoTiming === "boolean" ? s.subtitleAutoTiming : DEFAULTS.subtitleAutoTiming,
    audioFallbackLang: typeof s.audioFallbackLang === "string" && /^[a-z]{2}$/.test(s.audioFallbackLang) ? s.audioFallbackLang : "",
    subtitleFallbackLang: typeof s.subtitleFallbackLang === "string" && /^[a-z]{2}$/.test(s.subtitleFallbackLang) ? s.subtitleFallbackLang : "",
    subOnlyPreferred: canonBool(s.subOnlyPreferred, DEFAULTS.subOnlyPreferred),
    timeLabelMode: parseTimeLabelMode(s.timeLabelMode),
    showClock: parseShowClock(s.showClock),
    verticalSwipes: canonBool(s.verticalSwipes, DEFAULTS.verticalSwipes),
    holdSpeed: parseHoldSpeed(s.holdSpeed),
    keywordsAreRegex: canonBool(s.keywordsAreRegex, DEFAULTS.keywordsAreRegex),
    preferKeywords: typeof s.preferKeywords === "string" ? s.preferKeywords : DEFAULTS.preferKeywords,
    minResolution: canonMinResolution(s.minResolution),
    hideUnknownResolution: canonBool(s.hideUnknownResolution, DEFAULTS.hideUnknownResolution),
    preferredAudioOnly: canonBool(s.preferredAudioOnly, DEFAULTS.preferredAudioOnly),
    defaultSourceSort: canonSourceSort(s.defaultSourceSort),
    compactLabels: canonBool(s.compactLabels, DEFAULTS.compactLabels),
    showSourceExplanations: canonBool(s.showSourceExplanations, DEFAULTS.showSourceExplanations),
    controllerEnabled: s.controllerEnabled === true,
  };
}

let cache: Settings | null = null;
const listeners = new Set<(s: Settings) => void>();

// Never merge another tab's whole settings object into this profile. Only these three
// browser permissions cross tabs, including while a lookup or preview is in progress.
const browserPermissions = ["onlineSkipSuggestions", "trailerAutoplayAllowed", "trailerAutoplaySound"] as const;
let lastSettingsJSON: string | null | undefined;

// Storage notifications must never run profile or account edit handlers. The active
// profile may already belong to a different tab while our look is still mounted.
const permissionListeners = new Set<(settings: Settings) => void>();

export function onBrowserPermissionsChange(fn: (settings: Settings) => void): () => void {
  permissionListeners.add(fn);
  return () => permissionListeners.delete(fn);
}

function notifyPermissions(next: Settings): void {
  for (const fn of permissionListeners) {
    try { fn(next); } catch { /* One failed subscriber cannot prevent a withdrawal. */ }
  }
}

function reconcilePermissions(raw: string | null, withdrawalsOnly = false): void {
  if (!cache) return;
  let saved: Partial<Settings> | null = null;
  try { if (raw) saved = JSON.parse(raw); } catch { /* Damaged settings grant nothing. */ }
  const next = { ...cache };
  let changed = false;
  for (const key of browserPermissions) {
    next[key] = saved?.[key] === true && (!withdrawalsOnly || cache[key]);
    if (next[key] !== cache[key]) changed = true;
  }
  if (!changed) return;
  cache = next;
  notifyPermissions(next);
}

if (typeof window !== "undefined") window.addEventListener?.("storage", event => {
  if (!cache || (event.key !== KEY && event.key !== null)) return;
  if (event.storageArea && event.storageArea !== localStorage) return;
  // A rapid off/on pair can both be queued. Retire old requests on the first event,
  // but only accept grants from the current store, never from a stale event payload.
  if (event.key === null || event.newValue !== undefined) {
    reconcilePermissions(event.key === null ? null : event.newValue, true);
  }
  lastSettingsJSON = undefined;
  getSettings("permissions");
});

/** Read the persisted settings, merged over defaults (tolerant of corrupt / partial JSON) and forced onto the
 *  app's vocabulary. The canonicalize step is what stops a browser that still holds pre-fix values (this key
 *  long predates the fix) from feeding a legacy id straight back into the account on the next write-up. */
export function getSettings(refresh?: "permissions" | "episode-preview"): Settings {
  if (cache) {
    // A stale opt-out must never uncover a still or title. A disclosure check
    // can withhold the preview, but cannot import another tab's settings.
    if (refresh === "episode-preview" && !cache.spoilerSafe) {
      try {
        const raw = localStorage.getItem(KEY);
        if (raw && JSON.parse(raw)?.spoilerSafe === false) return cache;
      } catch { /* Unavailable storage cannot grant a disclosure. */ }
      return { ...cache, spoilerSafe: true };
    }
    // Storage events are asynchronous. Recheck at disclosure, playback and write boundaries,
    // keeping ordinary rendering on the existing in-memory fast path.
    if (refresh === "permissions") {
      let raw: string | null = null;
      try { raw = localStorage.getItem(KEY); } catch {
        // A failed read must revoke a fresh browser's defaults even when the last read was null.
        lastSettingsJSON = undefined;
        reconcilePermissions(null);
        return cache;
      }
      if (raw !== lastSettingsJSON) {
        lastSettingsJSON = raw;
        reconcilePermissions(raw);
      }
    }
    return cache;
  }
  try {
    const raw = localStorage.getItem(KEY);
    lastSettingsJSON = raw;
    // Only a confirmed first use gets the new defaults. Missing keys in a previous
    // installation or a restored backup retain the old silent, artwork-only behaviour.
    cache = canonicalizeSettings(raw === null
      ? { ...DEFAULTS, trailerAutoplayAllowed: true, trailerAutoplaySound: true }
      : { ...DEFAULTS, ...(JSON.parse(raw) as Partial<Settings>) });
  } catch {
    cache = { ...DEFAULTS };
  }
  return cache;
}

/** Account and profile snapshots can outlive the browser choices they captured. Only
 *  an explicit local edit can change those choices, even if a snapshot contains them. */
export function applySettingsSnapshot(snapshot: Partial<Settings>, afterMerge?: (publish: () => void) => void): Settings {
  const patch = { ...snapshot };
  for (const key of browserPermissions) delete patch[key];
  for (const key of Object.keys(browseChoices({})) as (keyof Settings)[]) delete patch[key];
  return writeSettings(patch, afterMerge);
}

/** Patch + persist + apply + notify. Returns the new settings. */
export function updateSettings(patch: Partial<Settings>): Settings {
  return writeSettings(patch);
}

function writeSettings(patch: Partial<Settings>, afterMerge?: (publish: () => void) => void): Settings {
  const previous = getSettings("permissions");
  const next = { ...previous, ...patch };
  if (previous.mdblistKey !== next.mdblistKey) forgetMDBListHealth();
  Object.assign(next, badgeSettings(next), browseChoices(next));
  cache = next;
  try {
    const raw = JSON.stringify(next);
    localStorage.setItem(KEY, raw);
    lastSettingsJSON = raw;
  } catch {
    // private mode / quota - keep the in-memory value so the UI still reflects the change this session.
  }
  if (previous.autoplayTrailers !== next.autoplayTrailers || browserPermissions.some(key => previous[key] !== next[key])) {
    notifyPermissions(next);
  }
  applySettings(next);
  if (Object.keys(patch).some(key => !browserPermissions.some(field => field === key))) {
    // New profiles inherit the current look immediately. Player listeners need
    // the matching roster too, and a reentrant edit supersedes this snapshot.
    const publish = () => listeners.forEach((fn) => fn(next));
    if (afterMerge) afterMerge(() => { if (cache === next) publish(); });
    else publish();
  }
  return next;
}

export function onSettingsChange(fn: (s: Settings) => void): () => void {
  listeners.add(fn);
  return () => listeners.delete(fn);
}

export function accentById(id: string): Accent {
  return ACCENTS.find((a) => a.id === id) ?? ACCENTS[0];
}

/** A selection can sit on anything from black to white as a movie plays. Check both
 *  extremes, including channel rounding. Change the ink first. Only if neither ink
 *  passes, move the accent the fewest theme steps toward light or dark. */
function actionColours(base: Rgb, preferred: Rgb, alpha: number): { fill: string; ink: string } {
  const black: Rgb = [0, 0, 0], white: Rgb = [255, 255, 255];
  function reads([r, g, b]: Rgb, ink: Rgb): boolean {
    const low = (v: number) => Math.floor(v * alpha);
    const high = (v: number) => Math.ceil(v * alpha + 255 * (1 - alpha));
    return contrastRatio([low(r), low(g), low(b)], ink) >= TEXT_CONTRAST_FLOOR &&
      contrastRatio([high(r), high(g), high(b)], ink) >= TEXT_CONTRAST_FLOOR;
  }
  for (const ink of [preferred, black, white]) {
    if (reads(base, ink)) return { fill: hexToRgba(hexColor(base), alpha), ink: hexColor(ink) };
  }
  for (let step = 1; step < 50; step++) {
    for (const lighten of [true, false]) {
      const fill = mixToward(base, lighten, step);
      const ink = lighten ? black : white;
      if (reads(fill, ink)) return { fill: hexToRgba(hexColor(fill), alpha), ink: hexColor(ink) };
    }
  }
  return { fill: hexToRgba("#ffffff", alpha), ink: "#000000" };
}

/** Both presets and the viewer's local palette use the same fixed colour tokens. */
export function applyColours(accent: Pick<Accent, "base" | "bright" | "onAccent">, surfaces?: typeof OLED): void {
  const root = document.documentElement;
  root.style.setProperty("--accent", accent.base);
  root.style.setProperty("--accent-bright", accent.bright);
  root.style.setProperty("--accent-glass", hexToRgba(accent.base, 0.10));
  root.style.setProperty("--accent-navigation", hexToRgba(accent.base, 0.24));
  root.style.setProperty("--accent-player-browse", hexToRgba(accent.base, 0.25));
  root.style.setProperty("--accent-source", hexToRgba(accent.base, 0.24));
  const base = parseHexColor(accent.base)!;
  // These controls sit directly on the current settings canvas, including
  // OLED and imported palettes. Keep the half-tint exact and adapt only the ink.
  const canvas = parseHexColor(surfaces?.bg ?? "#15120e")!;
  const channel = (i: number) => Math.floor((base[i] + canvas[i]) / 2);
  const choice: Rgb = [channel(0), channel(1), channel(2)];
  root.style.setProperty("--accent-choice", hexToRgba(accent.base, 0.5));
  root.style.setProperty("--on-choice", contrastRatio(choice, [0, 0, 0]) >= TEXT_CONTRAST_FLOOR ? "#000000" : "#ffffff");
  const preferred = parseHexColor(accent.onAccent)!;
  for (const [role, alpha] of [["selected", 0.84], ["primary", 0.94], ["segment", 0.90]] as const) {
    const { fill, ink } = actionColours(base, preferred, alpha);
    root.style.setProperty("--accent-" + role, fill);
    root.style.setProperty("--on-" + role, ink);
  }
  root.style.setProperty("--accent-soft", hexToRgba(accent.base, 0.18));
  root.style.setProperty("--accent-tint", hexToRgba(accent.base, 0.22));
  root.style.setProperty("--on-accent", accent.onAccent);
  root.style.setProperty("--glow-accent", `0 0 18px ${hexToRgba(accent.base, 0.6)}`);

  // OLED and imported palettes own their canvas, even when a Warm gradient is saved.
  root.setAttribute?.("data-solid-canvas", String(!!surfaces));
  if (surfaces) {
    root.style.setProperty("--bg", surfaces.bg);
    root.style.setProperty("--surface", surfaces.surface1);
    root.style.setProperty("--surface-2", surfaces.surface2);
    root.style.setProperty("--surface-3", surfaces.surface3);
    root.style.setProperty("--hairline", surfaces.hairline);
  } else {
    // Warm: revert to the :root defaults.
    for (const v of ["--bg", "--surface", "--surface-2", "--surface-3", "--hairline"]) root.style.removeProperty(v);
  }
}

/** Apply settings to the document by overriding the CSS variables app.css already cascades from. Called
 *  once on boot and on every change, so theme + text size take effect live with no reload. */
export function applySettings(s: Settings = getSettings()): void {
  const root = document.documentElement;
  applyColours(accentById(s.accentID), s.background === "oled" ? OLED : undefined);

  // App text size: a unitless multiplier on the responsive root font-size (app.css html calc), so rem/em
  // UI text follows both the viewport and the preference (ThemeManager.textScale twin).
  if (Math.abs(s.textScale - 1) < 0.001) root.style.removeProperty("--text-scale");
  else root.style.setProperty("--text-scale", String(s.textScale));

  // Performance: 'reduced' trims animations app-wide (the app's Performance row; also an a11y win). CSS
  // keys off [data-perf="reduced"] to near-zero all transition/animation durations. On the default
  // 'auto', also honor the OS prefers-reduced-motion setting so users who set it system-wide get it
  // without opening Settings.
  const osReduce =
    typeof matchMedia === "function" && matchMedia("(prefers-reduced-motion: reduce)").matches;
  const reduceMotion = s.performance === "reduced" || (s.performance === "auto" && osReduce);
  root.dataset.perf = reduceMotion ? "reduced" : "full";
  root.setAttribute?.("data-lightweight", String(s.lightweightBrowsing));
  root.setAttribute?.("data-ambient", s.ambientEffects);

  // Subtitle style: the player's native <track> cues read these via `video::cue` (see app.css).
  for (const [key, value] of Object.entries(subtitlePaint(s))) root.style.setProperty(key, value);
}

export type SubtitleLook = Pick<Settings, "subtitleScale" | "subtitleColor" | "subBrightness" | "subtitleFont" | "subtitleEdge">;

/** The inherited player defaults, the local style preview and the video all start with this palette. */
export function subtitlePaint(s: SubtitleLook) {
  const edge = s.subtitleEdge;
  return {
    "--sub-scale": String(s.subtitleScale),
    "--sub-color": subtitleColorHex(s.subtitleColor, s.subBrightness),
    "--sub-font": SUB_FONTS[s.subtitleFont] ?? SUB_FONTS.modern,
    "--sub-bg": edge === "box" ? "rgba(0, 0, 0, 1)" : edge === "shaded" ? "rgba(0, 0, 0, 0.5)" : "transparent",
    "--sub-shadow": edge === "outline" ?
      "-1px -1px 0 #000, 1px -1px 0 #000, -1px 1px 0 #000, 1px 1px 0 #000, 0 0 4px rgba(0,0,0,0.9)" : "none",
  };
}

/** The preset colour at the chosen brightness: the exact colour the player draws (SubtitleStyle.colorHex twin). */
export function subtitleColorHex(color: SubtitleColor, brightness: SubtitleBrightness): string {
  const base = SUB_COLORS[color] ?? SUB_COLORS.white;
  return dimmedHex(base, Number(canonSubBrightness(brightness)) / 100);
}

/** Multiply each channel of a "#rrggbb" colour by `factor` (clamped to 0...1), lowering brightness and keeping
 *  the hue; at 1 the colour comes back unchanged. Anything that is not six hex digits is returned as given. */
export function dimmedHex(hex: string, factor: number): string {
  const digits = hex.startsWith("#") ? hex.slice(1) : hex;
  if (!/^[0-9a-f]{6}$/i.test(digits)) return hex;
  const f = Math.min(Math.max(Number.isFinite(factor) ? factor : 1, 0), 1);
  const value = parseInt(digits, 16);
  const channel = (shift: number) => Math.round(((value >> shift) & 0xff) * f).toString(16).padStart(2, "0");
  return `#${channel(16)}${channel(8)}${channel(0)}`;
}

/** "#rrggbb" + alpha -> "rgba(r,g,b,a)" for the soft/glow tints. */
function hexToRgba(hex: string, alpha: number): string {
  const h = hex.replace("#", "");
  const r = parseInt(h.slice(0, 2), 16);
  const g = parseInt(h.slice(2, 4), 16);
  const b = parseInt(h.slice(4, 6), 16);
  return `rgba(${r}, ${g}, ${b}, ${alpha})`;
}
