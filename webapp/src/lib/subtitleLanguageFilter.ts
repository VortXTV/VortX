// "Only show subtitles in my languages": the web twin of TrackSelector.keepingPreferredSubtitleLanguages on Apple
// and the same switch on Android (stremiox.tracks.subOnlyPreferred). It decides which add-on subtitle files the
// player lists; it never touches a file the viewer added themselves.

/** Three letter and English name spellings of the languages the web's Subtitle language row offers, so an
 *  add-on that tags a file "fre", "fra" or "French" still counts as French. */
const LANGUAGE_ALIASES: ReadonlyMap<string, string> = new Map([
  ["eng", "en"], ["english", "en"],
  ["spa", "es"], ["spanish", "es"],
  ["fra", "fr"], ["fre", "fr"], ["french", "fr"],
  ["deu", "de"], ["ger", "de"], ["german", "de"],
  ["ita", "it"], ["italian", "it"],
  ["por", "pt"], ["portuguese", "pt"],
  ["rus", "ru"], ["russian", "ru"],
  ["jpn", "ja"], ["japanese", "ja"],
  ["kor", "ko"], ["korean", "ko"],
  ["zho", "zh"], ["chi", "zh"], ["chinese", "zh"],
  ["hin", "hi"], ["hindi", "hi"],
  ["ara", "ar"], ["arabic", "ar"],
]);

/** Tags that say nothing about the language. A file with one of these is always kept. */
const UNTAGGED: ReadonlySet<string> = new Set(["", "und", "unknown"]);

/** The base language of a tag: lower case, region dropped, a known three letter code or name read as its two
 *  letter code ("FR-ca" and "fre" are both "fr"). */
export function baseLanguage(tag: string): string {
  if (typeof tag !== "string") return "";
  const base = tag.trim().toLowerCase().replace(/_/g, "-").split("-")[0] ?? "";
  return LANGUAGE_ALIASES.get(base) ?? base;
}

/** Filter by both choices but always keep untagged files and tracks the player must retain. */
export function keepingPreferredSubtitleLanguages<T>(
  items: readonly T[],
  preferredLanguage: string,
  onlyPreferred: boolean,
  language: (item: T) => string,
  backupLanguage = "",
  retain?: (item: T, index: number) => boolean,
): T[] {
  const preferred = baseLanguage(preferredLanguage);
  if (!onlyPreferred || !preferred) return [...items];
  const backup = baseLanguage(backupLanguage);
  return items.filter((item, index) => {
    const base = baseLanguage(language(item));
    return UNTAGGED.has(base) || base === preferred || base === backup || !!retain?.(item, index);
  });
}
