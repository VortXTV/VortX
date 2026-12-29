import type { Settings } from "./settings";
import type { MetaItem } from "./types";

// Device-only choices. The shared playback fields continue to carry the profile's base language.
export const regionalLanguages = [
  ["en-US", "English (US)"], ["en-GB", "English (UK)"], ["en-CA", "English (Canada)"], ["en-AU", "English (Australia)"],
  ["es-ES", "Spanish (Spain)"], ["es-419", "Spanish (Latin America)"], ["es-MX", "Spanish (Mexico)"],
  ["fr-CA", "French (Canada)"], ["fr-FR", "French (France)"], ["pt-BR", "Portuguese (Brazil)"],
  ["pt-PT", "Portuguese (Portugal)"], ["zh-Hans", "Chinese (Simplified)"], ["zh-Hant", "Chinese (Traditional)"],
  ["zh-CN", "Chinese (China)"], ["zh-TW", "Chinese (Taiwan)"], ["zh-HK", "Chinese (Hong Kong)"],
  ["sr-Cyrl", "Serbian (Cyrillic)"], ["sr-Latn", "Serbian (Latin)"],
] as const;
const languages = new Set(["", "en", "es", "fr", "de", "it", "pt", "ru", "ja", "ko", "zh", "hi", "ar", "sr",
  ...regionalLanguages.map(([tag]) => tag)]);

export type SDHChoice = "auto" | "prefer" | "avoid";
type TrackPreferences = {
  audioVariant: string; subtitleVariant: string;
  audioFallback?: string; subtitleFallback?: string;
  animeAudio: string; animeSubtitle: string; animeMode: "profile" | "always" | "off";
  sdh: SDHChoice;
  rewindCaptions?: "on" | "off";
};
const defaults: TrackPreferences = { audioVariant: "", subtitleVariant: "", animeAudio: "", animeSubtitle: "",
  animeMode: "profile", sdh: "auto" };

function valid(field: string, value: unknown) {
  if (typeof value !== "string") return false;
  switch (field) {
    case "audioVariant": case "subtitleVariant": return !value || regionalLanguages.some(([tag]) => tag === value);
    case "audioFallback": case "subtitleFallback": case "animeSubtitle": return languages.has(value);
    case "animeAudio": return value === "original" || languages.has(value);
    case "animeMode": return ["profile", "always", "off"].includes(value);
    case "sdh": return ["auto", "prefer", "avoid"].includes(value);
    case "rewindCaptions": return value === "on" || value === "off";
    default: return false;
  }
}

export function trackEditor(viewer: { key: string; current(): boolean } | null) {
  if (!viewer) return null;
  try {
    let raw = localStorage.getItem(viewer.key);
    if (!viewer.current() || (raw && raw.length > 512)) return null;
    const parsed = JSON.parse(raw ?? "{}");
    if (!parsed || typeof parsed !== "object" || Array.isArray(parsed) ||
        Object.entries(parsed).some(([field, value]) => !valid(field, value))) return null;
    const values: TrackPreferences = { ...defaults, ...parsed };
    return {
      values, current: viewer.current,
      rewind() {
        try {
          if (localStorage.getItem(viewer.key) === raw && viewer.current()) return values.rewindCaptions !== "off";
        } catch { /* Do not carry an unreadable preference into playback. */ }
      },
      save(field: keyof TrackPreferences, value: string) {
        try {
          if (!valid(field, value) || !viewer.current() || localStorage.getItem(viewer.key) !== raw || !viewer.current()) return false;
          const next = JSON.stringify({ ...values, [field]: value });
          localStorage.setItem(viewer.key, next);
          if (localStorage.getItem(viewer.key) !== next || !viewer.current()) return false;
          raw = next;
          Object.assign(values, { [field]: value });
          return true;
        } catch { return false; }
      },
    };
  } catch { return null; }
}

export type TitleTracks = { anime: boolean; original: string };
/** Use only explicit title metadata. A language, country, title word or animation genre cannot identify anime. */
export function titleTracks(meta?: MetaItem | null): TitleTracks {
  if (!meta || !["movie", "series", "anime"].includes(meta.type)) return { anime: false, original: "" };
  const anime = meta.type === "anime" || /^(?:anilist|kitsu|mal|anidb):[1-9]\d{0,9}$/i.test(meta.id) ||
    (Array.isArray(meta.genres) && meta.genres.some(genre => typeof genre === "string" && /^anime$/i.test(genre.trim())));
  const row = meta as MetaItem & { originalLanguage?: unknown; original_language?: unknown };
  const tags = [row.originalLanguage, row.original_language].filter(tag => tag != null);
  const tag = tags[0];
  const original = typeof tag === "string" && /^[a-z]{2,3}(?:[-_][a-z]{4})?(?:[-_](?:[a-z]{2}|\d{3}))?$/i.test(tag) &&
    !/^(und|mul|zxx)(?:[-_]|$)/i.test(tag) && tags.every(value => typeof value === "string" &&
      value.toLowerCase().replace(/_/g, "-") === tag.toLowerCase().replace(/_/g, "-")) ? tag : "";
  return { anime, original };
}

export function trackPlan(settings: Settings, preferences: TrackPreferences = defaults, title?: TitleTracks) {
  const regional = (base: string, variant: string) => variant && variant.split("-")[0] === base ? variant : base;
  const anime = title?.anime === true;
  const audio = anime && preferences.animeAudio;
  const subtitle = anime && preferences.animeSubtitle;
  const subtitlesMode = anime && preferences.animeMode !== "profile" ? preferences.animeMode : settings.subtitlesMode;
  return {
    ...settings,
    audioLang: audio === "original" ? "" : audio || regional(settings.audioLang, preferences.audioVariant),
    subtitleLang: subtitle || regional(settings.subtitleLang, preferences.subtitleVariant),
    audioFallbackLang: preferences.audioFallback ?? settings.audioFallbackLang,
    subtitleFallbackLang: preferences.subtitleFallback ?? settings.subtitleFallbackLang,
    subtitlesMode, sdh: preferences.sdh, original: title?.original ?? "",
    animeAudio: !!audio, animeSubtitle: !!subtitle || (anime && preferences.animeMode !== "profile"),
  };
}
