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
  ["por", "pt"], ["portuguese", "pt"], ["pob", "pt"],
  ["srp", "sr"], ["serbian", "sr"], ["chs", "zh"], ["cht", "zh"], ["zhs", "zh"], ["zht", "zh"],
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

const variantAliases = new Map([
  ["pob", "pt-br"], ["chs", "zh-hans"], ["zhs", "zh-hans"], ["cht", "zh-hant"], ["zht", "zh-hant"],
]);
const labels = new Map([
  ["brazilian portuguese", "pt-br"], ["portuguese brazil", "pt-br"], ["português brasil", "pt-br"],
  ["português brasileiro", "pt-br"], ["portuguese portugal", "pt-pt"], ["european portuguese", "pt-pt"],
  ["português portugal", "pt-pt"], ["spanish spain", "es-es"], ["castilian spanish", "es-es"],
  ["spanish latin america", "es-419"], ["latin american spanish", "es-419"], ["spanish latino", "es-419"],
  ["español latino", "es-419"], ["español latinoamérica", "es-419"], ["español españa", "es-es"],
  ["spanish mexico", "es-mx"], ["español méxico", "es-mx"], ["mexican spanish", "es-mx"],
  ["canadian french", "fr-ca"], ["french canada", "fr-ca"], ["français canada", "fr-ca"],
  ["french france", "fr-fr"], ["français france", "fr-fr"], ["english us", "en-us"],
  ["english united states", "en-us"], ["american english", "en-us"], ["english uk", "en-gb"],
  ["english united kingdom", "en-gb"], ["british english", "en-gb"], ["english australia", "en-au"],
  ["english canada", "en-ca"], ["chinese simplified", "zh-hans"], ["simplified chinese", "zh-hans"],
  ["chinese traditional", "zh-hant"], ["traditional chinese", "zh-hant"], ["简体中文", "zh-hans"],
  ["繁體中文", "zh-hant"], ["chinese taiwan", "zh-tw"], ["chinese hong kong", "zh-hk"],
  ["chinese china", "zh-cn"], ["serbian cyrillic", "sr-cyrl"], ["serbian latin", "sr-latn"],
]);

/** Keep language, script and region distinct even on TV engines without Intl.Locale. */
function tagOf(value: string): string {
  if (typeof value !== "string" || value.length > 64) return "";
  const raw = value.trim().toLowerCase().replace(/_/g, "-");
  const alias = variantAliases.get(raw);
  if (alias) return alias;
  const tag = [baseLanguage(raw), ...raw.split("-").slice(1)].join("-");
  if (!/^[a-z]{2,3}(?:-[a-z]{4})?(?:-(?:[a-z]{2}|\d{3}))?(?:-(?:[a-z0-9]{5,8}|\d[a-z0-9]{3})){0,3}$/.test(tag)) return "";
  try { return Intl.getCanonicalLocales(tag)[0]?.toLowerCase() || tag; } catch { return tag; }
}

export function trackLanguage(value: string, label?: string): string {
  const tag = tagOf(value);
  if (tag.includes("-") || typeof label !== "string" || !label || label.length > 96 || /[^\p{L}\p{N} _().[\]·-]/u.test(label)) return tag;
  const text = label.trim().toLowerCase().replace(/\b(?:sdh|cc|forced|original|main|stereo|subtitles)\b/g, " ")
    .replace(/[()[\]·]/g, " ").replace(/\s+/g, " ").trim();
  const known = labels.get(text) ?? LANGUAGE_ALIASES.get(text) ??
    (/^[a-z]{2,3}[-_](?:[a-z]{2}|[a-z]{4}|\d{3})$/.test(text) ? tagOf(text) : undefined);
  return known && (tag === "und" || !tag || tag === baseLanguage(known)) ? known : tag;
}

/** Only replace provider spelling when a constrained label contributes a region or script. */
export function captionLanguage(tag: string, label?: string): string {
  if (!label) return tag;
  const hint = trackLanguage(tag, label);
  return hint.includes("-") && hint !== trackLanguage(tag) ? hint : tag;
}

const unknownLanguage = (tag: string) => !tag || /^(und|zxx|mul)(-|$)/.test(tag);
function parts(tag: string) {
  const [language, ...subtags] = tag.split("-");
  const region = subtags.find(part => /^(?:[a-z]{2}|\d{3})$/.test(part));
  const script = subtags.find(part => /^[a-z]{4}$/.test(part)) ??
    (language !== "zh" ? undefined : /^(tw|hk|mo)$/.test(region ?? "") ? "hant" :
      /^(cn|sg|my)$/.test(region ?? "") ? "hans" : undefined);
  return { language, script, region };
}

/** A conflicting script is never an automatic substitute. The viewer can still choose it by hand. */
export function languageRank(tag: string, wanted: string): number {
  if (unknownLanguage(tag) || unknownLanguage(wanted)) return -1;
  if (tag === wanted) return 4;
  const target = parts(wanted), actual = parts(tag);
  if (actual.language !== target.language || (target.script && actual.script && actual.script !== target.script)) return -1;
  if (target.region && target.region === actual.region) return 3;
  if (target.script && actual.script === target.script) return 2;
  if (target.language === "es" && target.region === "419" &&
      /^(ar|bo|br|cl|co|cr|cu|do|ec|gt|hn|mx|ni|pa|pe|pr|py|sv|uy|ve)$/.test(actual.region ?? "")) return 2;
  return !actual.script && !actual.region ? 1 : 0;
}

type LanguageTrack = { language: string; label?: string; kind?: string; sdh?: boolean };
/** The legacy first-file fallback may use another language, never a rejected script of the requested one. */
export function compatibleScript(track: LanguageTrack, first: string, backup = ""): boolean {
  const actual = trackLanguage(track.language, track.label);
  const related = [tagOf(first), tagOf(backup)].filter(tag => tag && baseLanguage(tag) === baseLanguage(actual));
  return !related.length || related.some(tag => languageRank(actual, tag) >= 0);
}

export function sdhCaption(track: Omit<LanguageTrack, "language">): boolean {
  if (track.sdh === true || track.kind === "captions") return true;
  if (typeof track.label !== "string" || track.label.length > 512) return false;
  const words = track.label.toLowerCase().replace(/[^\p{L}\p{N}]+/gu, " ");
  const role = /\b(?:sdh|cc|hearing impaired|hard of hearing|closed captions?)\b/.exec(words);
  if (!role) return false;
  return !/\b(?:no|not|non|without) $/.test(words.slice(0, role.index)) &&
    !/^ (?:off|free|disabled)\b/.test(words.slice(role.index + role[0].length));
}

export function languagePick<T extends LanguageTrack>(
  tracks: readonly T[], first: string, backup = "", sdh: "auto" | "prefer" | "avoid" = "auto",
  accessibility: (row: T) => boolean = sdhCaption,
) {
  const primary = tagOf(first), second = tagOf(backup);
  if (unknownLanguage(primary)) return;
  for (const tag of [primary, ...(second !== primary && !unknownLanguage(second) ? [second] : [])]) {
    let best = -1, track: T | undefined;
    for (const row of tracks) {
      const rank = languageRank(trackLanguage(row.language, row.label), tag);
      if (rank < 0) continue;
      const score = rank * 2 + Number(sdh !== "auto" && accessibility(row) === (sdh === "prefer"));
      if (score > best) { best = score; track = row; }
    }
    if (track) return { track, reason: tag === primary ? "Preferred language" : "Backup language" };
  }
}

export function audioPick<T extends LanguageTrack & { original?: boolean; extra?: boolean }>(
  tracks: readonly T[], settings: { audioLang: string; audioFallbackLang: string; original: string; animeAudio: boolean },
) {
  const regular = tracks.filter(row => !row.extra);
  if (settings.audioLang) {
    const pick = languagePick(regular, settings.audioLang, settings.audioFallbackLang);
    return pick && settings.animeAudio ? { ...pick, reason: "Anime · " + pick.reason } : pick;
  }
  const marked = regular.filter(row => row.original || /(?:^|[\s([])original(?:$|[\s)\]])/i.test(row.label ?? ""));
  const explicit = marked.length === 1 ? marked[0] : undefined;
  const track = explicit ?? languagePick(marked.length ? marked : regular, settings.original)?.track;
  if (track) return { track, reason: settings.animeAudio ? "Anime · Original audio" : "Original audio" };
}
