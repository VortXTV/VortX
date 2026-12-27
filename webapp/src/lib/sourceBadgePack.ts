import type { BadgeStyle } from "./sourceBadgeSettings";
import type { viewerLocal } from "./viewerLocal";

export const badgeOrder = ["quality", "range", "audio", "sourceType", "codec", "direct", "size", "seeders", "languages"] as const;
export type BadgeCategory = typeof badgeOrder[number];
export type BadgePack = {
  version: 1; style: BadgeStyle; order: BadgeCategory[]; hidden: BadgeCategory[];
  tints: Partial<Record<BadgeCategory, string>>;
};
export const badgeByteLimit = 64 * 1024;
const colour = (value: unknown): value is string => typeof value === "string" && /^#[a-f0-9]{6}$/i.test(value);
const category = (value: unknown): value is BadgeCategory => badgeOrder.some(key => key === value);
const categories = (values: unknown): values is BadgeCategory[] => Array.isArray(values) &&
  values.length <= badgeOrder.length && values.every(category) && new Set(values).size === values.length;

export function presetBadgePack(pack: BadgePack, preset: "all" | "essentials" | "technical"): BadgePack {
  const order: BadgeCategory[] = preset === "technical"
    ? ["quality", "codec", "range", "audio", "sourceType", "direct", "size", "seeders", "languages"] : [...badgeOrder];
  return { ...pack, order, hidden: preset === "essentials" ? ["sourceType", "codec", "direct", "seeders"] : [] };
}

function readDocument(raw: string) {
  if (typeof raw !== "string" || raw.length > badgeByteLimit || new TextEncoder().encode(raw).length > badgeByteLimit) return null;
  try {
    // Each JSON member introduces one colon outside a string. Count the members left
    // after parsing so duplicate keys, including escaped spellings, fail at any depth.
    let members = 0;
    const doc = JSON.parse(raw, (_key, value) => {
      if (value && typeof value === "object" && !Array.isArray(value)) members += Object.keys(value).length;
      return value;
    });
    const shape = raw.replace(/"(?:[^"\\]|\\.)*"/g, "");
    if (shape.split(":").length !== members + 1) return null;
    // A v1 layout has just one number, the integer version. Do not accept rounded values.
    if (doc?.version === 1 && /[.eE]/.test(shape)) return null;
    return doc;
  } catch { return null; }
}

function validatedPack(doc: unknown): BadgePack | null {
  if (!doc || typeof doc !== "object" || Object.keys(doc).length !== 5) return null;
  const { version, style, order, hidden, tints } = doc as BadgePack;
  if (version !== 1 || !["classic", "plain", "tinted"].includes(style) ||
      !categories(order) || order.length !== badgeOrder.length || !categories(hidden) ||
      !tints || typeof tints !== "object" || Array.isArray(tints)) return null;
  const colours: BadgePack["tints"] = {};
  for (const [key, value] of Object.entries(tints)) {
    if (!category(key) || !colour(value)) return null;
    colours[key] = value.toUpperCase();
  }
  return { version, style, order, hidden, tints: colours };
}

export function parseBadgePack(raw: string): BadgePack | null {
  return validatedPack(readDocument(raw));
}

// A filter from another editor may describe a single format. Only recognise exact public
// names, never its expression, URL, image or chosen label. Unspecified categories stay on.
const names: Record<BadgeCategory, string[]> = {
  quality: ["resolution", "4k", "2160p", "1080p", "720p"],
  range: ["dynamicrange", "dv", "dolbyvision", "hdr", "hdr10", "hdr10+"],
  audio: ["audiocodec", "audioformat", "atmos", "dolbyatmos", "truehd", "dts"],
  sourceType: ["source", "remux", "bluray", "web", "webdl"],
  codec: ["videocodec", "av1", "hevc", "h265", "h.265", "h264", "h.264"],
  direct: [], size: ["filesize"], seeders: ["seeds"], languages: ["language", "audiolanguages"],
};

export function reviewBadgePack(raw: string): { pack: BadgePack; projected?: number } | null {
  const doc = readDocument(raw);
  const pack = validatedPack(doc);
  if (pack) return { pack };
  if (!Array.isArray(doc?.filters) || ["version", "style", "order", "hidden", "tints"].some(key => key in doc)) return null;
  const order: BadgeCategory[] = [], hidden: BadgeCategory[] = [], tints: BadgePack["tints"] = {};
  for (const filter of doc.filters) {
    if (typeof filter?.name !== "string" || typeof filter.isEnabled !== "boolean" ||
        (filter.tagColor != null && typeof filter.tagColor !== "string")) return null;
    const name = filter.name.toLowerCase().replace(/[- _]/g, "");
    const key = badgeOrder.find(id => id.toLowerCase() === name || names[id].includes(name));
    if (!key || order.includes(key)) continue;
    order.push(key);
    if (!filter.isEnabled) hidden.push(key);
    if (filter.tagColor != null) {
      if (!colour(filter.tagColor)) return null;
      tints[key] = filter.tagColor.toUpperCase();
    }
  }
  if (!order.length) return null;
  return { projected: order.length, pack: { version: 1, style: "tinted",
    order: order.concat(badgeOrder.filter(id => !order.includes(id))), hidden, tints } };
}

/** One locally owned value. A stale tab, unreadable storage or a newer version must never
 *  silently reset an existing layout or let an old control edit the newly active profile. */
export function localBadgePack(viewer: ReturnType<typeof viewerLocal>) {
  if (!viewer) return null;
  const { key, current: owns } = viewer;
  let raw: string | null;
  try { raw = localStorage.getItem(key); } catch { return null; }
  if (!owns() || (raw !== null && !parseBadgePack(raw))) return null;
  let retired = false;
  function current() {
    if (retired) return false;
    try { if (owns() && localStorage.getItem(key) === raw && owns()) return true; }
    catch { /* Retire the old controls. */ }
    retired = true;
    return false;
  }
  return {
    current,
    pack: () => current() && raw !== null ? parseBadgePack(raw) : null,
    save(next: BadgePack | null): boolean {
      try {
        const pack = next === null ? null : parseBadgePack(JSON.stringify(next));
        if ((!pack && next !== null) || !current()) return false;
        const value = pack ? JSON.stringify(pack) : null;
        if (value === null) localStorage.removeItem(key);
        else localStorage.setItem(key, value);
        raw = value;
        return current();
      } catch { return false; }
    },
  };
}
