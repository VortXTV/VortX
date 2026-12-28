import { hasArchive } from "./archiveSource";
import type { StreamGroup, SubtitleTrack } from "./addon";
import type { Addon, Stream } from "./types";
import { baseLanguage, captionLanguage, sdhCaption } from "./subtitleLanguageFilter";
import { WEB_MAX_PER_LANGUAGE, WEB_MAX_TRACKS } from "./subtitleTimingContract";

// Preserve the identity of the installed provider without putting its address in a menu row.
const indexedOwners = new WeakMap<SubtitleTrack, Addon>();
export function noteSubtitleOwners(rows: SubtitleTrack[], sources: Addon[]): SubtitleTrack[] {
  for (const row of rows) {
    const source = sources[(row.sourceNumber ?? 1) - 1];
    if (source) indexedOwners.set(row, source);
  }
  return rows;
}

function directFile(raw: unknown): URL | null {
  if (typeof raw !== "string" || raw.length > 4096 || !/^https:\/\//i.test(raw) ||
      /[\s\\?#\p{Cc}]/u.test(raw) || new TextEncoder().encode(raw).length > 4096) return null;
  try {
    const url = new URL(raw);
    if (url.username || url.password || url.port || !url.hostname.includes(".") ||
        !/[a-z]$/i.test(url.hostname) || /\.(?:local|localhost|internal|lan|home\.arpa)$/i.test(url.hostname)) return null;
    return url;
  } catch { return null; }
}

/** Already-supplied files of one direct source. A different origin or a header requirement needs a
 *  separate provider permission. A caption never borrows the media request or its credentials. */
export function streamSubtitleChoices(row: Stream | undefined, groups: readonly StreamGroup[],
  installed: readonly Addon[], indexed: readonly SubtitleTrack[]): SubtitleTrack[] {
  const entries = (row as { subtitles?: unknown } | undefined)?.subtitles;
  if (!row || hasArchive(row) || !Array.isArray(entries) || !entries.length) return [];
  const media = directFile(row.url);
  if (!media || !/\.(?:mp4|m4v|mov|mkv|webm)$/i.test(media.pathname)) return [];
  const unsupported = ["infoHash", "nzbUrl", "nzbUrls", "servers", "externalUrl", "ytId", "vortxProvider",
    "headers", "requestHeaders", "proxyHeaders", "drm", "drmInfo", "license", "licenseUrl"];
  if (unsupported.some(key => Object.prototype.hasOwnProperty.call(row, key) || Object.prototype.hasOwnProperty.call(row.behaviorHints ?? {}, key))) return [];
  const owners = groups.filter(group => group.streams.includes(row));
  if (owners.length !== 1) return [];
  const providers = installed.filter(source => source.transportUrl === owners[0].transportUrl);
  if (providers.length !== 1 || !directFile(providers[0].transportUrl)) return [];

  const indexedIDs = new Set(indexed.filter(file => indexedOwners.get(file) === providers[0]).map(file => file.id));
  const indexedURLs = new Set(indexed.map(file => file.url));
  const ids = new Set<string>(), urls = new Set<string>();
  const offered: SubtitleTrack[] = [];
  const counts = new Map<string, number>();
  const languages = new Map<string, number>();
  for (const raw of entries.slice(0, 512)) {
    if (!raw || typeof raw !== "object" || Array.isArray(raw) ||
        ["headers", "requestHeaders", "proxyHeaders"].some(key => Object.prototype.hasOwnProperty.call(raw, key))) continue;
    const file = directFile(raw.url);
    if (!file || file.origin !== media.origin || file.pathname === media.pathname || file.pathname.endsWith("/")) continue;
    if (typeof raw.lang !== "string" || raw.lang.length > 35 || !/^[a-z]{2,3}(?:[-_][a-z0-9]{2,8}){0,3}$/i.test(raw.lang)) continue;
    const id = typeof raw.id === "string" ? raw.id : raw.url;
    if (!id || id.length > 4096 || new TextEncoder().encode(id).length > 4096) continue;
    if (ids.has(id) || urls.has(raw.url)) continue;
    ids.add(id);
    urls.add(raw.url);
    if (indexedIDs.has(id) || indexedURLs.has(raw.url)) continue;
    const tag = baseLanguage(raw.lang);
    const kept = languages.get(tag) ?? 0;
    if (kept >= WEB_MAX_PER_LANGUAGE) continue;
    languages.set(tag, kept + 1);
    const text = [raw.label, raw.name, raw.subtitleFileName].find(value =>
      typeof value === "string" && value.length <= 128 && value.trim() && !/[\p{Cc}\p{Cf}\/\\?@=]/u.test(value) &&
      new TextEncoder().encode(value).length <= 128);
    const lang = captionLanguage(raw.lang, text);
    const sdh = (raw.sdh === true || raw.hearingImpaired === true) && !sdhCaption({ label: text });
    const description = [lang.toUpperCase(), text, sdh ? "SDH" : "", raw.forced === true && !/\bforced\b/i.test(text ?? "") ? "Forced" : ""]
      .filter(Boolean).join(" · ");
    const count = (counts.get(description) ?? 0) + 1;
    counts.set(description, count);
    offered.push({ id, lang, url: raw.url, label: count === 1 ? description : description + " " + count,
      ...(raw.forced === true ? { forcedLines: true } : {}) });
    if (offered.length >= WEB_MAX_TRACKS) break;
  }
  return offered;
}
