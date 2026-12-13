// Links that open VortX at a title, an episode of it and a moment in it: the web twin of Apple's VortXLink.swift
// and Android's VortXDeepLinks, held to one shared vectors file (scripts/tests/fixtures/vortx-link-vectors.json).
//
// Two forms name the same thing: the app form vortx://open?type=&id= with optional season, episode, t (seconds) and
// play=1, and the web form https://vortx.tv/watch/<type>/<id> with optional s, e, t and play=1. A link is untrusted:
// a value that is present must be valid or the whole link is refused, and unknown names are ignored. A play link
// opens the title page with Play ready and never starts playback by itself.

export interface VortXLink {
  type: "movie" | "series";
  id: string;
  season: number | null;
  episode: number | null;
  /** Seconds into the title (or the episode); null for no time. */
  startSeconds: number | null;
  play: boolean;
}

/** One video of a title, as the title page knows it, for finding a linked episode by its numbers. */
export interface EpisodeRow {
  id: string;
  season?: number | null;
  episode?: number | null;
}

export const MAX_ID_SCALARS = 256;
export const MAX_DIGITS = 6;
export const MAX_SEASON = 9999;
export const MAX_EPISODE = 99999;
export const MAX_SECONDS = 86400;
/** The owner decision for links: a link never starts playback without the viewer pressing Play. */
export const STARTS_PLAYBACK_WITHOUT_A_TAP = false;

const DEFAULT_SCHEME = "vortx";
const WEB_HOSTS = new Set(["vortx.tv", "www.vortx.tv"]);
const WATCH_PREFIX = "/watch/";

interface Names { season: string; episode: string; seconds: string; play: string }
const APP_NAMES: Names = { season: "season", episode: "episode", seconds: "t", play: "play" };
const WEB_NAMES: Names = { season: "s", episode: "e", seconds: "t", play: "play" };

class Refused extends Error {}

/** The link `raw` names, or null when it is not one of ours or does not validate. VortX Lite passes its own scheme. */
export function parseVortXLink(raw: string, scheme: string = DEFAULT_SCHEME): VortXLink | null {
  try {
    return read(raw, scheme);
  } catch (error) {
    if (error instanceof Refused) return null;
    throw error;
  }
}

/** The web form's path and query as the hash router sees it: `/watch/<type>/<id>?s=&e=&t=&play=`. */
export function parseWatchPath(pathAndQuery: string): VortXLink | null {
  if (!pathAndQuery.startsWith(WATCH_PREFIX)) return null;
  return parseVortXLink(`https://vortx.tv${pathAndQuery}`);
}

function read(raw: string, scheme: string): VortXLink {
  if (!raw || ![...raw].every((c) => c >= "\x21" && c <= "\x7e")) throw new Refused();
  // A fragment is ignored and never decoded.
  const beforeFragment = raw.split("#", 1)[0];
  const mark = beforeFragment.indexOf("?");
  const head = mark >= 0 ? beforeFragment.slice(0, mark) : beforeFragment;
  const query = mark >= 0 ? beforeFragment.slice(mark + 1) : null;
  const separator = head.indexOf("://");
  if (separator < 0) throw new Refused();
  const givenScheme = head.slice(0, separator).toLowerCase();
  const rest = head.slice(separator + 3);
  const slash = rest.indexOf("/");
  const authority = (slash >= 0 ? rest.slice(0, slash) : rest).toLowerCase();
  const path = slash >= 0 ? rest.slice(slash) : "";

  if (givenScheme === scheme.toLowerCase()) {
    if (authority !== "open" || (path !== "" && path !== "/") || query === null) throw new Refused();
    const values = fields(query);
    return title(values.get("type"), values.get("id"), values, APP_NAMES);
  }
  if (givenScheme === "https" && WEB_HOSTS.has(authority)) {
    const values = query === null ? new Map<string, string>() : fields(query);
    if (!path.startsWith(WATCH_PREFIX)) throw new Refused();
    let parts = path.slice(WATCH_PREFIX.length).split("/");
    if (parts.length === 3 && parts[2] === "") parts = parts.slice(0, 2);
    if (parts.length !== 2 || !parts[0] || !parts[1]) throw new Refused();
    return title(decode(parts[0]), decode(parts[1]), values, WEB_NAMES);
  }
  throw new Refused();
}

/** Query fields split on `&` and the first `=`; empty fields are skipped and the first repeated name wins. */
function fields(query: string): Map<string, string> {
  const values = new Map<string, string>();
  for (const field of query.split("&")) {
    if (!field) continue;
    const equals = field.indexOf("=");
    const name = decode(equals >= 0 ? field.slice(0, equals) : field);
    const value = decode(equals >= 0 ? field.slice(equals + 1) : "");
    if (!values.has(name)) values.set(name, value);
  }
  return values;
}

const strictUtf8 = new TextDecoder("utf-8", { fatal: true, ignoreBOM: true });

/** Percent decoding as strict UTF-8. `+` stays a plus sign. */
function decode(raw: string): string {
  const bytes: number[] = [];
  for (let index = 0; index < raw.length; ) {
    if (raw[index] !== "%") {
      bytes.push(raw.charCodeAt(index++));
      continue;
    }
    const pair = raw.slice(index + 1, index + 3);
    if (!/^[0-9a-fA-F]{2}$/.test(pair)) throw new Refused();
    bytes.push(parseInt(pair, 16));
    index += 3;
  }
  try {
    return strictUtf8.decode(new Uint8Array(bytes));
  } catch {
    throw new Refused();
  }
}

function title(rawType: string | undefined, rawId: string | undefined, values: Map<string, string>, names: Names): VortXLink {
  if (rawId === undefined) throw new Refused();
  const startSeconds = number(values.get(names.seconds), 0, MAX_SECONDS);
  const link = validated({
    type: rawType as VortXLink["type"],
    id: trimAscii(rawId),
    season: number(values.get(names.season), 0, MAX_SEASON),
    episode: number(values.get(names.episode), 1, MAX_EPISODE),
    startSeconds: startSeconds === 0 ? null : startSeconds,
    play: playValue(values.get(names.play)),
  });
  if (!link) throw new Refused();
  return link;
}

function playValue(raw: string | undefined): boolean {
  if (raw === undefined || raw === "0") return false;
  if (raw === "1") return true;
  throw new Refused();
}

/** 1 to MAX_DIGITS ASCII digits, no sign, inside the range; null when absent. */
function number(raw: string | undefined, low: number, high: number): number | null {
  if (raw === undefined) return null;
  if (!new RegExp(`^[0-9]{1,${MAX_DIGITS}}$`).test(raw)) throw new Refused();
  const value = Number(raw);
  if (value < low || value > high) throw new Refused();
  return value;
}

/** The title rules shared by reading and writing; null when the link would be refused. */
function validated(link: VortXLink): VortXLink | null {
  if (link.type !== "movie" && link.type !== "series") return null;
  const { id } = link;
  if (!id || id !== trimAscii(id) || [...id].length > MAX_ID_SCALARS || /[\u0000-\u001f\u007f]/.test(id)) return null;
  if ((link.season === null) !== (link.episode === null)) return null;
  if (link.season !== null && (link.type !== "series" || !inRange(link.season, 0, MAX_SEASON))) return null;
  if (link.episode !== null && !inRange(link.episode, 1, MAX_EPISODE)) return null;
  if (link.startSeconds !== null && !inRange(link.startSeconds, 1, MAX_SECONDS)) return null;
  // A series needs an episode to carry a time.
  if (link.startSeconds !== null && link.type === "series" && link.season === null) return null;
  return link;
}

const inRange = (value: number, low: number, high: number): boolean =>
  Number.isInteger(value) && value >= low && value <= high;

/** ASCII white space (tab, line feed, vertical tab, form feed, carriage return and space) off each end only. */
function trimAscii(value: string): string {
  return value.replace(/^[\t\n\v\f\r ]+|[\t\n\v\f\r ]+$/g, "");
}

/** The optional fields as [app name, web name, value] in written order, or null when the link would not read back. */
function canonicalFields(link: VortXLink): Array<[string, string, string]> | null {
  const startSeconds = link.startSeconds === 0 ? null : link.startSeconds;
  const checked = validated({ ...link, startSeconds });
  if (!checked) return null;
  const out: Array<[string, string, string]> = [];
  if (checked.season !== null && checked.episode !== null) {
    out.push([APP_NAMES.season, WEB_NAMES.season, String(checked.season)]);
    out.push([APP_NAMES.episode, WEB_NAMES.episode, String(checked.episode)]);
  }
  if (startSeconds !== null) out.push([APP_NAMES.seconds, WEB_NAMES.seconds, String(startSeconds)]);
  if (checked.play) out.push([APP_NAMES.play, WEB_NAMES.play, "1"]);
  return out;
}

/** Every UTF-8 byte except letters, digits, `-`, `.`, `_`, `~` and `:` is percent encoded, in upper case hex. */
export function encodeLinkId(value: string): string {
  let text = "";
  for (const byte of new TextEncoder().encode(value)) {
    const char = String.fromCharCode(byte);
    text += /[A-Za-z0-9\-._~:]/.test(char) ? char : `%${byte.toString(16).toUpperCase().padStart(2, "0")}`;
  }
  return text;
}

/** The app form, or null when the parser would refuse this link. VortX Lite passes its own scheme. */
export function appUrlFor(link: VortXLink, scheme: string = DEFAULT_SCHEME): string | null {
  const optional = canonicalFields(link);
  if (!optional) return null;
  return `${scheme}://open?type=${link.type}&id=${encodeLinkId(link.id)}` +
    optional.map(([name, , value]) => `&${name}=${value}`).join("");
}

/** The web form's path and query, `/watch/<type>/<id>?s=&e=&t=&play=`, or null when the parser would refuse it. */
export function watchPathFor(link: VortXLink): string | null {
  const optional = canonicalFields(link);
  if (!optional) return null;
  const query = optional.map(([, name, value]) => `${name}=${value}`).join("&");
  return `${WATCH_PREFIX}${link.type}/${encodeLinkId(link.id)}${query ? `?${query}` : ""}`;
}

/** The web form on vortx.tv, or null when the parser would refuse this link. */
export function webUrlFor(link: VortXLink): string | null {
  const path = watchPathFor(link);
  return path === null ? null : `https://vortx.tv${path}`;
}

/**
 * The video of an episode in a title's own videos: the first listed with the same season and episode number, or
 * null when the title has no such episode (the page then keeps its own choice).
 */
export function videoIdFor(want: { season: number; episode: number }, videos: readonly EpisodeRow[]): string | null {
  return videos.find((video) => video.season === want.season && video.episode === want.episode)?.id ?? null;
}
