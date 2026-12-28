import { recommendationFacts } from "./familyPicker";
import { activeProfile } from "./profiles";
import { titleTracks } from "./trackPreferences";
import type { MetaItem } from "./types";
import { viewerLocal } from "./viewerLocal";

export const detailSections = { synopsis: "Synopsis", credits: "Credits", facts: "Budget and revenue",
  episodes: "Episodes", related: "Related titles" };
export type DetailSection = keyof typeof detailSections;
export type DetailChoice = "hideText" | "hideCast" | "originalArt";
const sections = Object.keys(detailSections) as DetailSection[];
const defaults = { hideText: false, hideCast: false, originalArt: false, order: sections };
export type DetailPreferences = typeof defaults;

function decode(raw: string | null): DetailPreferences | null {
  if (raw === null) return defaults;
  if (raw.length > 512) return null;
  try {
    const value = JSON.parse(raw);
    if (typeof value.hideText !== "boolean" || typeof value.hideCast !== "boolean" ||
        typeof value.originalArt !== "boolean" || Object.keys(value).length !== 4 ||
        !Array.isArray(value.order) || value.order.length !== sections.length ||
        !sections.every(key => value.order.includes(key))) return null;
    return value;
  } catch { return null; }
}

/** Each edit is conditional on the profile and revision that drew its button. */
export function detailPreferences() {
  const profile = activeProfile();
  if (profile.kids || profile.restricted) return;
  const viewer = viewerLocal("detail-view");
  if (!viewer || viewer.id !== profile.id || viewer.binding !== profile.nativeBinding) return;
  const { key } = viewer;
  const covered = { ...defaults, hideText: true, hideCast: true };
  const unavailable = { key, current: viewer.current, value: covered, unavailable: true,
    invalid: true, save: () => false };
  function current(raw: string | null) {
    try { return viewer!.current() && localStorage.getItem(key) === raw && viewer!.current(); }
    catch { return false; }
  }
  try {
    const raw = localStorage.getItem(key);
    if (!current(raw)) return unavailable;
    const parsed = decode(raw);
    return {
      key, current: () => current(raw),
      value: parsed ?? covered, unavailable: false,
      invalid: !parsed,
      save(value?: DetailPreferences) {
        try {
          const text = value ? JSON.stringify(value) : null;
          if (!decode(text) || !current(raw)) return false;
          if (text) localStorage.setItem(key, text);
          else localStorage.removeItem(key);
          return current(text);
        } catch { return false; }
      },
    };
  } catch { return unavailable; }
}

type Fields = Record<string, unknown>;
const object = (row: unknown) => row && typeof row === "object" && !Array.isArray(row) ? row as Fields : undefined;
const fallbackCurrencies = "AED ARS AUD BDT BRL CAD CHF CNY CZK DKK EGP EUR GBP HKD HUF IDR ILS INR JPY KRW MXN MYR NGN NOK NZD PHP PKR PLN RUB SAR SEK SGD THB TRY TWD UAH USD VND ZAR";
const currency = new Set((Intl as typeof Intl & { supportedValuesOf?: (kind: "currency") => string[] })
  .supportedValuesOf?.("currency") ?? fallbackCurrencies.split(" "));

export function detailMoney(meta: MetaItem) {
  const data = meta as unknown as Fields;
  function read(key: "budget" | "revenue") {
    const row = object(data[key]);
    const amount = row ? row.amount : data[key];
    const units = [row?.currency, data[key + "Currency"], data[key + "_currency"]].filter(unit => unit != null);
    const unit = units[0] ?? data.currency;
    if (typeof amount !== "number" || !Number.isSafeInteger(amount) || amount <= 0 ||
        typeof unit !== "string" || !currency.has(unit) || units.some(other => unit !== other)) return;
    return unit + " " + amount.toLocaleString();
  }
  return { budget: read("budget"), revenue: read("revenue") };
}

// Only a supplied, same-origin image can replace a displayed one. An origin, a
// filename or the audio preference alone never supplies a language or a new URL.
export function originalArtwork(meta: MetaItem) {
  const tag = titleTracks(meta).original.toLowerCase().replace(/_/g, "-");
  const images = object((meta as unknown as Fields).images);
  if (!tag || !images || !recommendationFacts(meta, true) || !recommendationFacts(images, true)) return;
  function variant(current: string | undefined, rows: unknown) {
    if (!current || !Array.isArray(rows)) return;
    try {
      const base = new URL(current);
      if (base.protocol !== "https:" || base.username || base.password) return;
      for (const entry of rows.slice(0, 64)) {
        const row = object(entry);
        if (!row || !recommendationFacts(row, true) || typeof row.url !== "string" || row.url.length > 2048 ||
            !/^https:\/\/[a-z0-9.-]+\/[a-z0-9._/-]+\.(?:png|jpe?g|webp|avif)$/i.test(row.url)) continue;
        const languages = [row.iso_639_1, row.language, row.lang].filter(value => value != null);
        if (!languages.length || !languages.every(value => typeof value === "string" &&
            value.toLowerCase().replace(/_/g, "-") === tag)) continue;
        const url = new URL(row.url);
        if (url.origin === base.origin && url.pathname !== base.pathname && url.href === row.url) return row.url;
      }
    } catch { /* Keep the admitted primary image. */ }
  }
  const logo = variant(meta.logo, images.logos);
  const background = meta.background ? variant(meta.background, images.backdrops) : variant(meta.poster, images.posters);
  return logo || background ? { logo, background } : undefined;
}
