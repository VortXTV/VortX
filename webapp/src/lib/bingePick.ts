import type { Stream, Video } from "./types";
import { networkOffline } from "./networkUse";
import type { StreamGroup } from "./addon";
import { automaticQualityAllowed, continuityFacts, englishDirectEvidence, episodeFileFacts, episodeGroupLanguage, episodeMemberFacts, isTorrent, linkAvailability, matchesDirectFile, matchesFileQuery,
  pickPreferred, playbackFallbacks, releaseClassScore, resolutionOf, score, sourceExpired, type RankedGroup } from "./streamRanking";
import { directPath } from "./sourceShortlist";
import { isUsenetDirect, type ReleaseSnapshot } from "./usenetReleaseMemory";
import { decodedFloor, lines } from "./sourceStall";

// Private to this visit. Compare the installation itself, never the displayed add-on name.
// Neither its configured address nor a media URL belongs in a saved pin or a diagnostic.
export interface WatchedSource {
  readonly installedAt: (base: string) => boolean;
  readonly sameMedia: (candidate: Stream) => boolean;
  readonly release: string;
  readonly language: string;
  readonly tier: "direct" | "cached" | "peer";
  readonly floor: number;
  readonly height: number;
  /** Bound to the exact episode requested while this file was playing. */
  readonly member?: (row: Stream, episode: Video, checkedPath?: string) => { priority: number; route: string; opaque?: boolean } | undefined;
  readonly matchesDelivery?: (row: Stream, episode: Video) => boolean;
  readonly peerCurrent?: () => boolean;
}

/** The exact selected row must belong to one installation. Its advertised picture only
 *  pre-filters this episode's alternatives. Only a played frame can anchor the next episode. */
export function sourceAnchor(groups: readonly StreamGroup[], stream: Stream, preference: string, episode?: Video | null): WatchedSource | null {
  const source = selectedSource(groups, stream, preference, continuityFacts(stream, episode));
  if (!source || !episode || !requiresDeliveryMatch(stream)) return source;
  // The labelled-only fallback has no live member callback. It must still
  // bind service actions to the exact endpoint and the same named series.
  const current = episodeMember(stream, episode, false);
  if (!current?.named) return null;
  const grade = episodeGrade(stream, current.file), series = current.named.series;
  return { ...source, matchesDelivery(row, next) {
    const candidate = episodeMember(row, next, true);
    return !!candidate?.named && sameSeries(series, candidate.named.series) &&
      current.delivery === candidate.delivery && current.endpoint === candidate.endpoint &&
      episodeGrade(row, candidate.file) >= grade;
  } };
}

function selectedSource(groups: readonly StreamGroup[], stream: Stream, preference: string,
  facts: Pick<WatchedSource, "language" | "tier"> | null, measured?: number): WatchedSource | null {
  const rows = groups.filter(group => group.streams.includes(stream));
  const base = rows[0]?.transportUrl;
  if (!base?.trim() || rows.length !== 1 || groups.filter(group => group.transportUrl === base).length !== 1) return null;
  const group = stream.behaviorHints?.bingeGroup ?? "";
  const floor = resolutionOf(stream) ?? measured;
  if (!facts || !floor || typeof group !== "string" || (!group.trim() && !measured)) return null;
  const release = group.trim() ? group : "";
  const preferred = preference.trim().toLowerCase().split(/[-_]/)[0];
  if (preferred && preferred !== facts.language) return null;
  return {
    installedAt: candidate => candidate === base,
    sameMedia: candidate => (!!stream.url && stream.url === candidate.url) || sameFile(stream, candidate),
    release, ...facts, floor, height: 0,
  };
}

/** Retain actual lines separately from the label class: two 1080p releases may
 *  have different cropped heights. A viewer's new choice starts a fresh floor. */
export function reanchor(anchor: WatchedSource | null, width: number, height: number,
  previous: WatchedSource | null = null): WatchedSource | null {
  if (!anchor || !Number.isSafeInteger(width) || !Number.isSafeInteger(height) || width <= 0 || height <= 0) return null;
  return {
    ...anchor,
    floor: Math.max(previous?.floor ?? 0, decodedFloor(width, height) ?? 0, height),
    height: Math.max(previous?.height ?? 0, height),
  };
}

function sameFile(selected: Stream, candidate: Stream): boolean {
  const hash = selected.infoHash;
  return typeof hash === "string" && /^[a-f0-9]{40}$/i.test(hash) && typeof candidate.infoHash === "string" &&
    hash.toLowerCase() === candidate.infoHash.toLowerCase() && Number.isSafeInteger(selected.fileIdx) &&
    selected.fileIdx! >= 0 && selected.fileIdx === candidate.fileIdx;
}

/** A listing can outlive its signed links, including during a short pause. */
export function expiredEpisodeLink(row: Stream, episode?: Video | null): boolean {
  if (typeof row.url !== "string" || !row.url.includes("?")) return false;
  try { return sourceExpired(new URL(row.url), Date.now(), episode); } catch { return true; }
}

/** Check every row before ranking or deduplicating URLs. Only a same-episode
 *  retry requires the identical file. An episode transition uses the next listing. */
export function admittedGroups(groups: readonly RankedGroup[], watched: WatchedSource | null,
  releases: ReleaseSnapshot, retry?: Stream, episode?: Video | null): RankedGroup[] {
  if (!watched || (!retry && !watched.height)) return [];
  const installed = groups.filter(group => watched.installedAt(group.base));
  if (installed.length !== 1) return [];
  const group = installed[0];
  const streams = group.streams.filter(stream => {
    if (stream.behaviorHints?.bingeGroup !== watched.release || expiredEpisodeLink(stream, episode) || releases.verdict(stream) === "dead") return false;
    if (retry ? !sameFile(retry, stream) : watched.sameMedia(stream)) return false;
    if (!retry && episode && (watched.matchesDelivery ? !watched.matchesDelivery(stream, episode) : requiresDeliveryMatch(stream))) return false;
    const facts = continuityFacts(stream, episode, "incoming");
    return facts?.language === watched.language && facts.tier === watched.tier &&
      lines(resolutionOf(stream)) >= watched.floor;
  });
  return streams.length ? [{ ...group, streams }] : [];
}

export function bingePick(
  groups: readonly RankedGroup[],
  watched: WatchedSource | null,
  maxRes: number,
  sourceOrder: readonly unknown[] | undefined,
  releases: ReleaseSnapshot,
  preferKeywords: string,
  episode?: Video | null,
): Stream | undefined {
  if (!watched) return undefined;
  if (watched.member) {
    return episode ? episodeSiblings(groups, watched, episode, maxRes, sourceOrder, releases, preferKeywords)[0] : undefined;
  }
  const cap = maxRes > 0 ? Math.max(lines(maxRes), watched.floor) : 0;
  const pool = admittedGroups(groups, watched, releases, undefined, episode);
  return pickPreferred(pool, cap, sourceOrder, releases, preferKeywords);
}

/** Keep each eligible route once. A malformed or expired sibling cannot retire
 * the add-on's entire reply. Preserve the same order for preloading and playback. */
export function episodeSiblings(groups: readonly RankedGroup[], watched: WatchedSource, episode: Video,
  maxRes: number, sourceOrder: readonly unknown[] | undefined, releases: ReleaseSnapshot, preferKeywords: string): Stream[] {
  const installed = groups.filter(group => watched.installedAt(group.base));
  if (!watched.member || installed.length !== 1) return [];
  const cap = maxRes > 0 ? Math.max(lines(maxRes), watched.floor) : 0;
  const routes = new Set<string>(), priority = new Map<Stream, number>();
  // If this response repeats the watched file, other anonymous links in it
  // could be mirrors of the old episode. Named new members remain eligible.
  const repeats = installed[0].streams.some(row => row.behaviorHints?.bingeGroup === watched.release && watched.sameMedia(row));
  for (const row of installed[0].streams) {
    if (releases.verdict(row) === "dead") continue;
    const match = watched.member(row, episode);
    if (!match || (repeats && match.opaque) || routes.has(match.route)) continue;
    routes.add(match.route);
    const withinCap = !cap || lines(resolutionOf(row)) <= cap;
    priority.set(row, match.priority * 2 + Number(withinCap));
  }
  const rows = playbackFallbacks([{ ...installed[0], streams: [...priority.keys()] }], sourceOrder, releases, preferKeywords);
  return rows.sort((a, b) => priority.get(b)! - priority.get(a)!).slice(0, 9);
}

/** A mobile connection still supports direct resume and automatic episode handoff. */
export function allowAutomaticPlayback(): boolean {
  return !networkOffline();
}

const fileGroup = /^torrentio\|[a-fA-F0-9]{40}$/;
const fileNamespace = (release: string) => /^([^|]+(?:\|[^|]+)*)\|[a-f0-9]{40}$/i.exec(release)?.[1];

function languageSuffixOnly(before: string, after: string, language: string, height: number | null, grade: number) {
  const [id, quality, source, ...prior] = before.split("|");
  const [nextId, nextQuality, nextSource, ...labels] = after.split("|");
  if (!id.trim() || !source || nextId !== id || nextQuality !== quality || nextSource !== source ||
      !height || resolutionOf({ name: quality }) !== height || !grade || releaseClassScore({ name: source }) !== grade) return false;
  const offered = labels.map(episodeGroupLanguage);
  if (offered.includes(undefined) || prior.some(tag => episodeGroupLanguage(tag) === undefined)) return false;
  return !language || !offered.length || offered.includes("") || offered.includes(language);
}

// Signed variants, including an expired or filtered row, still describe the same path.
// Count the entire reply before any stream can be admitted or ranked.
function physicalKeys(row: Stream, mediaRoute?: string): string[] {
  const keys = [];
  if (mediaRoute) keys.push(mediaRoute);
  else if (row.url) {
    try {
      const url = new URL(row.url);
      keys.push(url.origin + decodeURIComponent(url.pathname));
    } catch { /* A malformed URL cannot supply a match. */ }
  }
  const video = row.behaviorHints?.videoHash;
  if (typeof video === "string" && video) keys.push("video:" + video.toLowerCase());
  const file = row.behaviorHints?.filename;
  if (typeof file === "string" && file && isUsenetDirect(row)) keys.push("usenet-file:" + file.toLowerCase());
  const release = row.behaviorHints?.bingeGroup;
  if (release && fileGroup.test(release)) keys.push(release.toLowerCase());
  if (typeof row.infoHash === "string") keys.push("torrentio|" + row.infoHash.toLowerCase());
  return keys;
}

function uniqueFiles(groups: readonly StreamGroup[]) {
  const counts = new Map<string, number>();
  for (const group of groups) for (const row of group.streams) {
    for (const key of physicalKeys(row)) counts.set(key, (counts.get(key) ?? 0) + 1);
  }
  return (row: Stream) => physicalKeys(row).every(key => counts.get(key) === 1);
}

// A direct file may carry a deadline and opaque signing material. Nothing in
// the query may choose another resource, episode, language or destination.
function signedMember(address: string, path: string, file: string, episode: Video, hashedNews = false) {
  const url = new URL(address);
  if (address.includes("#") || /%(?:25|2f|5c|23|3f)/i.test(url.pathname) || /[\\\p{Cc}]/u.test(path)) return false;
  if (!matchesFileQuery(url, episode, "signed")) return false;
  const parent = path.slice(0, path.lastIndexOf("/") + 1);
  if (/\.(?:mp4|m4v|webm|mkv|avi|mov|m3u8|mpd)\/|s[ ._-]*\d+[ ._-]*e[ ._-]*\d+|(?:^|[^a-z0-9])\d{1,2}x\d+/i.test(parent)) return false;
  const leaf = path.slice(parent.length);
  // A numeric file ID or a hex digest is opaque. A named file must be the exact member.
  return leaf === file || (hashedNews && /^[a-z0-9_-]{1,128}$/i.test(leaf)) || /^(?:\d{1,20}|[a-f0-9]{16,64})\.(?:mp4|m4v|webm)$/i.test(leaf);
}

function publicMediaName(url: URL): boolean {
  return /^[a-z0-9.-]+\.[a-z]{2,}$/i.test(url.hostname) &&
    !/\.(?:localhost|local|internal|lan|home|onion|arpa|stremio\.rocks)$/i.test(url.hostname);
}
const publicMediaHost = (url: URL) => url.protocol === "https:" && publicMediaName(url);
const actionPath = /(?:^|\/)(?:resolve|redirect|proxy|play(?:back)?|unrestrict|debrid|stream|download|requestdl|dl)(?:[./_-]|$)/i;
const directDownload = (row: Stream) => /^direct download$/i.test(row.description?.trim() ?? "");

// A listing can be prepared without requesting the media. Until real playback,
// keep action routes, private servers, opaque cached URLs and keys out of video.src.
export function preloadEpisodeFile(row: Stream, installations: readonly string[]): boolean {
  if (!row.url || isUsenetDirect(row) || row.infoHash || directDownload(row)) return false;
  try {
    const url = new URL(row.url), path = decodeURIComponent(url.pathname);
    if (!publicMediaHost(url) || url.username || url.password || url.hash || /[\\\p{Cc}]|:\/\//u.test(path) ||
        actionPath.test(path)) return false;
    // An installation may expose arbitrary action routes or put its configuration
    // on a different domain. Compare the installed addresses locally, before I/O.
    const query = (address: URL) => [...address.searchParams].flatMap(([key, value]) => [key, value, ...value.split("/")]);
    const values = new Set([...path.split("/"), ...query(url)]);
    for (const base of installations) {
      const addon = new URL(base.trim().replace(/^stremio:\/\//i, "https://"));
      if (addon.hostname.replace(/\.$/, "") === url.hostname) return false;
      const config = decodeURIComponent(addon.pathname).replace(/\/manifest\.json\/?$/i, "").split("/");
      if ([...config, ...addon.searchParams.values()].some(segment => segment &&
          (values.has(segment) || segment.split("/").some(part => part && values.has(part))))) return false;
    }
    for (const key of url.searchParams.keys()) {
      if (/key|redirect|uri|url|proxy|target|destination|forward|callback|cookie|header|download|password|^file_?(?:id|idx|index)$/i.test(key)) return false;
    }
    const leaf = path.slice(path.lastIndexOf("/") + 1);
    return /\.(?:mp4|m4v|mkv|webm|avi|mov)$/i.test(leaf) ||
      (linkAvailability(row) === "Web link" && leaf === row.name && !!resolutionOf({ name: leaf }));
  } catch { return false; }
}

const normalizedName = (file: string) => file.toLowerCase().replace(/\.(?:mp4|m4v|mkv|webm|avi|mov)$/, "")
  .replace(/[^\p{L}\p{N}]+/gu, " ").trim();

// Read only the code slots in a known delivery route as opaque. Keep readable
// folders, the file and any full season/episode coordinate as independent claims.
function encodedSlot(part: string) {
  if (/^[a-f0-9]{16,}$/i.test(part)) return true;
  return /^[\w-]{20,}$/.test(part) && /[a-z]/.test(part) && /[A-Z]/.test(part) &&
    (part.match(/[a-z]+|[A-Z]+|\d+/g)?.length ?? 0) >= 7;
}

function slotEvidence(part: string) {
  if (!encodedSlot(part)) return part;
  // Keep each whole label, its separators and any embedded full coordinates.
  // A placeholder stops two unrelated numbers from becoming an episode range.
  return part.replace(/[a-z0-9]+/gi, word => {
    if (/^(?:s\d{1,4}(?:e\d{1,5})*|(?:e|ep|episode|season)\d{0,5}|\d{1,4}(?:x\d{1,5})?)$/i.test(word)) return word;
    return "~" + (word.match(/s\d{2}(?:e\d{2,3})+/gi) ?? []).join("~") + "~";
  });
}

const requestPath = /^\/v1\/api\/(torrents|usenet)\/requestdl$/;
const deliveryPrefix = (path: string) => /^\/api\/v1\/(?:proxy|debrid\/playback|engine\/stream)\//.exec(path)?.[0] ??
  (/^\/dl\/(?:[\w-]{16,}|[\w-]*\d[\w-]*)(?:\/|\.|$)/.test(path) ? "/dl/" : undefined);

function requiresDeliveryMatch(row: Stream) {
  if (!row.url) return false;
  try {
    const url = new URL(row.url), path = decodeURIComponent(url.pathname);
    return !!deliveryPrefix(path) || requestPath.test(path) || url.searchParams.has("redirect");
  } catch { return true; }
}

function episodeDelivery(url: URL, path: string, namedFile: boolean, namedHint: string | undefined, episode: Video) {
  const prefix = deliveryPrefix(path);
  if (!prefix) {
    if (!namedFile || !url.searchParams.has("redirect")) return { evidence: path };
    if (url.searchParams.getAll("redirect").length !== 1 || url.searchParams.get("redirect") !== "true") return;
    const directory = path.slice(0, path.lastIndexOf("/") + 1)
      .replace(/(\d+)\/$/, (part, n) => +n === episode.episode ? "{episode}/" : part);
    return { delivery: url.origin + directory + "?redirect=true", evidence: path };
  }
  const parts = path.slice(prefix.length).split("/");
  if (url.search) return;
  if (prefix === "/dl/" && parts.length === 1) {
    const opaque = /^([\w-]{1,4096})(\.(?:mp4|m4v|mkv|webm|avi|mov))?$/i.exec(parts[0]);
    if (!opaque || !encodedSlot(opaque[1]) || !namedHint?.endsWith(opaque[2] ?? "")) return;
    return { delivery: url.origin + prefix + (opaque[2] ?? "code"), opaqueLeaf: true, labels: [], evidence: slotEvidence(opaque[1]) };
  }
  const engine = prefix.endsWith("/stream/");
  const leaf = engine ? "" : parts.pop();
  const unknown = prefix.endsWith("/playback/") && leaf === "unknown";
  if ((engine || unknown ? !namedHint : !namedFile) ||
      (prefix.endsWith("/playback/") ? parts.length !== 3 && parts.length !== 4 : parts.length !== 1) ||
      parts.some(part => part.length > 4096 || !/^[\w-]+(?:\.[\w-]+){0,2}$/.test(part))) return;
  const readable = parts.map(part => {
    const fields = part.split(".");
    // In e.auth.data or u.auth.data the first field is the proxy format,
    // never an episode prefix for a number at the start of the next field.
    if (prefix.endsWith("/proxy/") && fields.length === 3 && /^[eu]$/.test(fields[0])) fields.shift();
    return fields.map(slotEvidence).join(".");
  });
  // Numbers retained inside a code can finish an episode range. They never
  // supply title or picture labels, even when they happen to spell "576".
  const labels = parts.filter((part, i) => part === readable[i]);
  if (leaf) labels.push(leaf);
  const evidence = readable.join("\n") + "/" + leaf;
  return { delivery: url.origin + prefix + parts.length + (unknown ? "/unknown" : ""), opaqueLeaf: unknown || engine, labels, evidence };
}

// A release may use several CDN hosts. Never take a new private destination,
// downgrade HTTPS, forward a target or credentials, or change a file selector.
function episodeAddress(row: Stream, episode: Video, incoming: boolean) {
  const address = row.url;
  if (!address || !/^https?:\/\/[^\s/]/i.test(address) || /[\\#\p{Cc}]/u.test(address) || row.behaviorHints?.notWebReady ||
      /(?<![a-z0-9])p2p(?![a-z0-9])/i.test([row.name, row.title, row.description].join("\n")) ||
      [row, row.behaviorHints].some(item => item && Object.entries(item).some(([key, value]) =>
        /headers?|cookies?|authorization|credentials?|forward|redirect|proxy|referer|referrer/i.test(key) &&
        !(key === "proxyHeaders" && (value == null || (typeof value === "object" && !Array.isArray(value) && !Object.keys(value).length)))))) return;
  try {
    let url = new URL(address), proxy: string | undefined;
    // An already used media proxy may carry a plain named file. Compare the
    // complete outer configuration and inner origin at handoff, never forward
    // to a new destination, and keep both URLs out of speculative requests.
    if (url.pathname === "/proxy/stream" && url.searchParams.has("d")) {
      const outer = url;
      if (!publicMediaHost(outer) || outer.username || outer.password || outer.searchParams.getAll("d").length !== 1 ||
          outer.searchParams.getAll("api_password").length > 1 ||
          [...outer.searchParams.keys()].some(key => key !== "d" && key !== "api_password")) return;
      const target = outer.searchParams.get("d")!;
      if (!/^https:\/\/[^/]/i.test(target) || /[\s\\#?\p{Cc}]/u.test(target)) return;
      url = new URL(target);
      if (!publicMediaHost(url) || actionPath.test(decodeURIComponent(url.pathname))) return;
      outer.searchParams.delete("d");
      proxy = outer.href;
    }
    const path = decodeURIComponent(url.pathname);
    if (url.username || url.password || /%(?:2f|5c)/i.test(url.pathname) || /[\\\p{Cc}]|:\/\/|%[a-f0-9]{2}/iu.test(path) ||
        /\.(?:torrent|nzb|rar|zip|7z|tar|tgz|m3u8|mpd)(?:\/|$)/i.test(path) ||
        !matchesFileQuery(url, episode) || (incoming && sourceExpired(url, Date.now(), episode))) return;
    const leaf = path.slice(path.lastIndexOf("/") + 1);
    if (/^\d{1,4}$/.test(leaf) && +leaf !== episode.episode) return;
    const coordinates = /^tt\d+:(\d+):(\d+)$/i.exec(leaf);
    if (coordinates && (+coordinates[1] !== episode.season || +coordinates[2] !== episode.episode)) return;
    const queryFile = url.searchParams.get("name") ?? url.searchParams.get("filename");
    const hint = row.behaviorHints?.filename;
    const file = hint === "/" + leaf ? leaf : hint ?? (queryFile && namedEpisode(queryFile, episode) ? queryFile : leaf);
    if (typeof file !== "string" || file.length > 1024 || /[\\/\p{Cc}]/u.test(file) ||
        /\.(?:torrent|nzb|rar|zip|7z|tar|tgz|m3u8|mpd)$/i.test(file)) return;
    const named = namedEpisode(file, episode);
    const namedFile = leaf === file && !!named?.series && /\.(?:mp4|m4v|mkv|webm|avi|mov)$/i.test(leaf);
    const namedHint = named?.series && /\.(?:mp4|m4v|mkv|webm|avi|mov)$/i.test(file) ? hint : undefined;
    const delivery = episodeDelivery(url, path, namedFile, namedHint, episode);
    if (!delivery) return;
    if (/%(?:25|23|3f)/i.test(url.pathname) && (!namedFile || hint !== leaf || /[?#%]/.test(path.slice(0, -leaf.length)))) return;
    // Opaque route IDs and generic file leaves are common. A second spelled-out
    // movie or episode name in the route still contradicts the selected file.
    if (!delivery.opaqueLeaf && leaf !== file && /\.[a-z0-9]{2,5}$/i.test(leaf) && /[. _]/.test(leaf.slice(0, leaf.lastIndexOf("."))) &&
        normalizedName(leaf) !== normalizedName(file) &&
        !(named && /^s\d+e\d+\.\d{3,4}p\.[a-z0-9]{2,5}$/i.test(leaf) && leaf.split(".").pop() === file.split(".").pop())) return;
    let selector: string | undefined, endpoint: string | undefined;
    const request = requestPath.exec(path);
    const pack = request && (request[1] === "torrents" ? "torrent_id" : "usenet_id");
    if (pack) {
      // A permanent file URL selects a member by the pair, even when each
      // episode has its own pack with index zero. Everything else must match.
      const fields = url.searchParams;
      if (!hint || !named?.series || !publicMediaHost(url) ||
          [...fields.keys()].some(key => ![pack, "file_id", "token", "redirect"].includes(key) || fields.getAll(key).length !== 1) ||
          ![pack, "file_id"].every(key => /^\d{1,20}$/.test(fields.get(key) ?? ""))) return;
    }
    for (const [name, value] of url.searchParams) {
      if (/^(?:file(?:name)?|name|path)$/i.test(name)) {
        if (!value || value === file) continue;
        if (namedFile && name === "name" && seriesName(value) === named?.series) continue;
        // A short display name may omit the release tags. Never reinterpret a
        // file selector or accept a second title, episode or rendition.
        const short = /^name$/i.test(name) && /^.+[ ._-]s\d{1,3}e\d{1,5}\.[a-z0-9]{2,5}$/i.test(value)
          ? namedEpisode(value, episode) : undefined;
        if (!short || short.series !== named?.series ||
            value.split(".").pop()?.toLowerCase() !== file.split(".").pop()?.toLowerCase()) return;
      } else if (/^(?:file_?(?:id|idx|index)|id|f)$/i.test(name)) {
        if (selector || !/^[a-z0-9_-]{1,128}$/i.test(value) || !named?.series ||
            (/^file_?(?:idx|index)$/i.test(name) && +value !== (row.fileIdx ?? episode.episode))) return;
        selector = name + "=" + value;
        if (leaf !== file) {
          const fixed = new URL(url);
          fixed.searchParams.delete(name);
          if (pack) {
            selector = pack + "=" + fixed.searchParams.get(pack) + "&" + selector;
            fixed.searchParams.delete(pack);
          }
          endpoint = fixed.href + "|" + name;
        }
      } else if (/^response-content-disposition$/i.test(name)) {
        if (!namedFile || /^(?:attachment|inline);\s*filename="([^"]+)"$/i.exec(value)?.[1] !== file) return;
      } else if (name === "redirect" && (namedFile || pack) && value === "true") continue;
      else if (/url|uri|redirect|proxy|target|destination|forward|callback|headers?|cookie|audio|language|^lang$|^index$/i.test(name) ||
          /[\\\p{Cc}]|:\/\/|^\/\/|%(?:25|2f|3a|5c)|\.(?:mp4|mkv|webm|mov|m4v|avi)\b/iu.test(value)) return;
    }
    if (/^\/[a-f0-9]{40}\/\d+(?:\/|$)/i.test(path)) return;
    if (proxy && !namedFile) return;
    const publicHttpFile = url.protocol === "http:" && publicMediaName(url) && namedFile && !actionPath.test(path);
    return { file, path, namedFile, ...delivery, publicHost: publicMediaHost(url), publicHttpFile, proxy, endpoint, origin: url.origin,
      route: url.origin + path + (endpoint ? "?" + selector : "") };
  } catch { return; }
}

const seriesName = (text: string) => text.toLowerCase().replace(/^\[[^\]]+\][ ._-]+/, "")
  .replace(/['’]/g, "").replace(/&/g, " and ").replace(/[^\p{L}\p{N}]+/gu, " ").trim();
const withoutEdition = (title: string) => title.replace(/ (?:19\d{2}|20\d{2}|us|uk|au|ca|nz)$/, "");
const sameSeries = (a: string, b: string) => a === b || withoutEdition(a) === b || a === withoutEdition(b);

function namedEpisode(text: string, episode: Video) {
  const explicit = /^(.*?)(?:[ ._-]+s[ ._-]*(\d{1,3})[ ._-]*e(?:p(?:isode)?)?[ ._-]*|[ ._-]+(\d{1,3})x)(\d{1,5})(?![a-z0-9])/i.exec(text);
  // A bare chapter number must precede technical tags or the video extension.
  // Do not read "Audio - 5.1" or a line about size as another episode.
  const match = explicit ?? /^(.*?)[ ._\-[\]]+(?:(?:s(\d{1,3})|cap|folge|part)[ ._-]+)?(\d{1,4})(?:v\d+|of\d+)?(?=[ ._\-[\]]+(?:\d{3,4}[pi]|4k|uhd|web[ ._-]*dl|h26[45]|hevc)(?![a-z0-9]))/i.exec(text) ??
    /^(?:(.*?)[ ._\-[\]]+)?(?:(?:s(\d{1,3})|cap|folge|part)[ ._-]+)?(\d{1,3})(?:v\d+|of\d+)?\]?\.(?:mp4|m4v|mkv|webm|avi|mov)$/i.exec(text);
  if (!match) return;
  const digits = match[explicit ? 4 : 3];
  if (!explicit && /^(?:19|20)\d{2}$/.test(digits)) return null;
  const packed = !explicit && !match[2] && digits.length >= 3 && +digits !== episode.episode;
  const season = explicit ? match[2] ?? match[3] : match[2] ?? (packed ? digits.slice(0, -2) : undefined);
  if ((season && +season !== episode.season) || +(packed ? digits.slice(-2) : digits) !== episode.episode) return null;
  const series = seriesName(match[1] ?? "");
  if (!series || series === "episode") return;
  const tail = text.slice(match[0].length).toLowerCase();
  const cut = tail.match(/(?:^|[ ._(\[])(?:480p|576p|720p|1080p|1440p|2160p|4k|uhd)(?![a-z0-9]).+/)?.[0];
  return { series, cut: cut?.slice(1).replace(/[ ._](?:english|eng)(?=[ ._][a-z0-9]+[ ._-])/g, "") };
}

function episodeHeight(row: Stream, file: string) {
  const text = [row.name, row.title, row.description, file].join("\n");
  const rate = /(?<![a-z0-9])(\d{3,4})[pi]\d{2,3}(?![a-z0-9])/i.exec(text);
  if (rate) return +rate[1];
  const explicit = resolutionOf(row) ?? resolutionOf({ name: file });
  if (explicit) return explicit;
  // Read standalone picture labels only when no explicit resolution is given.
  const picture = text.replace(/\bdts(?::x)?[ ._-]*hd\b|\bhd[ ._-]*(?:audio|ma)\b/gi, "");
  if (/\bultra[ ._-]*hd\b/i.test(picture)) return 2160;
  if (/\b(?:full[ ._-]*hd|fhd)\b/i.test(picture)) return 1080;
  if (/\bhd\b/i.test(picture)) return 720;
  if (/\bsd\b/i.test(picture)) return 480;
  return null;
}

function episodeMember(row: Stream, episode: Video, incoming: boolean) {
  const address = episodeAddress(row, episode, incoming);
  if (!address) return;
  const { file, path } = address;
  const parts = address.labels ?? path.split("/").slice(-2);
  // Some providers label an ordinary named file "Direct Download" even
  // after it has played. A pending download or a new label still vetoes.
  const download = directDownload(row);
  if (download) {
    if (!address.namedFile || !address.publicHost || address.proxy || actionPath.test(path)) return;
    row = { ...row, description: undefined };
  }
  // A pack heading above an exact filename describes the containing release.
  // A range on the file itself is still a conflict.
  const description = row.description?.split(/\r?\n/);
  const named = description && description.length > 1 && description.includes(file) && namedEpisode(file, episode);
  if (description && named) {
    const kept = description.filter(line => {
      if (/^(?:📦\s*)?season pack$/iu.test(line.trim())) return false;
      const pack = /^(.*?)[ ._-]+s(\d+)(e\d+)?-([se])(\d+)(?!\d)/i.exec(line);
      if (!pack || !sameSeries(seriesName(pack[1]), named.series)) return true;
      return pack[4].toLowerCase() === "e"
        ? !pack[3] || +pack[2] !== episode.season || +pack[3].slice(1) !== 1 || +pack[5] < episode.episode!
        : !!pack[3] || +pack[2] > episode.season! || +pack[5] < episode.season!;
    });
    row = { ...row, description: kept.join("\n") };
  }
  const facts = episodeMemberFacts(row, episode, address.evidence);
  if (!facts) return;
  const claims = episodeClaims(row, episode, file, parts);
  if (address.opaqueLeaf && (!claims?.team || !claims.label || resolutionOf({ name: file }) !== claims.label ||
      !releaseClassScore({ name: file }))) return;
  return claims && { ...facts, ...address, ...claims, download };
}

function episodeClaims(row: Stream, episode: Video, file: string, parts: string[]) {
  let named = namedEpisode(file, episode);
  if (named === null) return;
  const label = episodeHeight(row, file);
  if (!automaticQualityAllowed(row) && !(label && label <= 576)) return;
  const claims = [row.name, row.title, row.description, row.behaviorHints?.filename, ...parts];
  for (const line of claims.flatMap(field => field?.split(/[\r\n]/) ?? [])) {
    const height = resolutionOf({ name: line });
    if (height && label && lines(height) < lines(label)) return;
    for (const match of line.matchAll(/(?<![a-z0-9])(\d{3,4})[pi](?![a-z0-9])/ig)) {
      if (label && +match[1] >= 240 && lines(+match[1]) < lines(label)) return;
    }
    if (line === file) continue;
    const claim = namedEpisode(line.trim(), episode);
    if (claim === null || (claim && named && !sameSeries(claim.series, named.series) && !claim.series.endsWith(" " + named.series))) return;
    named ??= claim;
  }
  const team = /-(?!(?:dl|rip|ray|hdr|sdr|uhd|avc|hevc|av1|atmos|aac|h26[45]|x26[45])\.)[a-z0-9][a-z0-9_]{1,39}\.[a-z0-9]+$/i.exec(file);
  return { named, label, team: team?.[0].split(".")[0].toLowerCase() };
}

function episodeRequest(from: Video, next: Video, action: "next" | "drawer" | "retry") {
  if (![from, next].every(video => Number.isSafeInteger(video.season) && video.season! >= 0 &&
      Number.isSafeInteger(video.episode) && video.episode! > 0)) return false;
  if (action === "retry") return from === next;
  if (from.id === next.id) return false;
  if (action === "drawer") return from.season !== next.season || from.episode !== next.episode;
  return next.season === from.season && next.episode === from.episode! + 1 ||
    next.season === from.season! + 1 && next.episode === 1;
}

function peerMember(row: Stream, episode: Video, path?: string) {
  if (!isTorrent(row) || row.ytId || row.externalUrl || typeof row.infoHash !== "string" ||
      !/^[0-9a-f]{40}$/i.test(row.infoHash) || !Number.isSafeInteger(row.fileIdx) || row.fileIdx! < 0) return;
  const parts = (path ?? row.behaviorHints?.filename ?? "").split("/").slice(-2);
  const claims = episodeClaims(row, episode, parts[parts.length - 1], parts);
  const facts = claims && episodeFileFacts(row, episode, parts.join("/"));
  return facts && { ...claims, ...facts };
}

/** Only the native shell can witness a peer file. The first pass selects an
 * index. Recheck the returned path before the shell is allowed to play it. */
export function peerEpisodeSource(groups: readonly StreamGroup[], stream: Stream, path: string, preference: string,
  from: Video, next: Video, action: "next" | "drawer"): WatchedSource | null {
  if (!episodeRequest(from, next, action)) return null;
  const current = peerMember(stream, from, path);
  if (!current || !stream.behaviorHints?.bingeGroup?.trim()) return null;
  const language = (!current.mixed && current.languages.size === 1 ? [...current.languages][0] : preference)
    .trim().toLowerCase().split(/[-_]/)[0];
  const source = selectedSource(groups, stream, language, { language, tier: "peer" }, current.label ?? undefined);
  if (!source) return null;
  return { ...source, member(row, episode, checkedPath) {
    if (episode !== next || source.sameMedia(row) || row.behaviorHints?.bingeGroup !== source.release) return;
    // Prefer an already playable copy returned by the same installation. A
    // hash by itself is never proof of a service hit and cannot start a job.
    const direct = row.url ? episodeMember(row, next, true) : undefined;
    const candidate = direct ?? peerMember(row, next, checkedPath);
    if (!candidate || (candidate.label && lines(candidate.label) < source.floor) ||
        (candidate.named && current.named && !sameSeries(candidate.named.series, current.named.series)) ||
        (language && !candidate.mixed && candidate.languages.size && !candidate.languages.has(language))) return;
    const priority = Number(candidate.languages.has(language) && !candidate.mixed);
    if (direct) {
      if (!direct.publicHost || direct.proxy || direct.delivery || direct.endpoint || direct.download || !direct.named?.series) return;
      return { priority: priority + 2, route: direct.route };
    }
    // Never silently introduce a tracker absent from the viewer's original selection.
    if (row.sources && (!Array.isArray(row.sources) || row.sources.some(item => typeof item !== "string" ||
        (item !== "dht:" + row.infoHash && !(Array.isArray(stream.sources) && stream.sources.includes(item)))))) return;
    return { priority, route: row.infoHash!.toLowerCase() + "/" + row.fileIdx };
  } };
}

// A source badge or a grade before the resolution is outside the technical
// suffix. Include the verified file even when only the URL supplied its name.
function episodeGrade(row: Stream, file: string) {
  return releaseClassScore(row.behaviorHints?.filename ? row : { ...row, behaviorHints: { filename: file } });
}

/** A measured picture belongs to one installation. The add-on answers for the
 * exact requested episode. Unknown metadata cannot undo that evidence. */
export function episodeSource(groups: readonly StreamGroup[], stream: Stream, preference: string, from: Video, next: Video,
  frame: { width: number; height: number; language: string } | null, previous: WatchedSource | null,
  action: "next" | "drawer" | "retry" = "next"): WatchedSource | null {
  if (!episodeRequest(from, next, action)) return null;
  // An explicit move during opening can carry the last measured floor through
  // its verified successor. The new file has no picture to report yet.
  if (!frame && (!previous?.height || !previous.member?.(stream, from) ||
      !groups.some(group => previous.installedAt(group.transportUrl) && group.streams.includes(stream)))) return null;
  const current = episodeMember(stream, from, false);
  if (!current) return null;
  const stated = !current.mixed && current.languages.size === 1 ? [...current.languages][0] : "";
  const language = ((frame ? frame.language : previous?.language) || stated || preference).trim().toLowerCase().split(/[-_]/)[0];
  const source = selectedSource(groups, stream, language, { language, tier: current.tier }, frame?.height ?? previous?.height);
  const minimum = frame ? reanchor(source, frame.width, frame.height, previous) :
    source && previous && { ...source, floor: previous.floor, height: previous.height };
  if (!minimum) return null;
  const played = physicalKeys(stream, current.route).filter(key => !key.startsWith("torrentio|"));
  const floor = minimum.floor === 1088 ? 1080 : minimum.floor;
  const namespace = fileNamespace(minimum.release);
  const grade = episodeGrade(stream, current.file);
  // A refreshed signature on the old path must also disqualify an opaque
  // replayed listing. Verified query selectors have their own media route.
  const sameMedia = (row: Stream) => minimum.sameMedia(row) || physicalKeys(row).some(key => played.includes(key));
  return { ...minimum, sameMedia, member(row, episode) {
    if (episode !== next) return;
    const group = row.behaviorHints?.bingeGroup ?? "";
    if (typeof group !== "string") return;
    const sameRelease = !!minimum.release && group === minimum.release;
    const perFile = (!group && !minimum.release) || (namespace && fileNamespace(group) === namespace);
    const changedLanguage = !sameRelease && !perFile && languageSuffixOnly(minimum.release, group, language, current.label, grade);
    if (!sameRelease && !perFile && !changedLanguage) return;
    const candidate = episodeMember(row, next, true);
    if (!candidate || current.proxy !== candidate.proxy || current.endpoint !== candidate.endpoint || current.delivery !== candidate.delivery ||
        (candidate.download && (!current.download || !sameRelease)) ||
        (current.proxy && (!sameRelease || candidate.origin !== current.origin)) ||
        (!candidate.publicHost && candidate.origin !== current.origin &&
          !(sameRelease && current.publicHttpFile && candidate.publicHttpFile)) ||
        (action !== "retry" && (minimum.sameMedia(row) || physicalKeys(row, candidate.route).some(key => played.includes(key)))) ||
        (candidate.label && lines(candidate.label) < floor) ||
        (candidate.named && current.named && !sameSeries(candidate.named.series, current.named.series)) ||
        (language && !candidate.mixed && candidate.languages.size && !candidate.languages.has(language))) return;
    // Without a stable group, require the same complete named release from this
    // installation. A bare URL, episode number or quality alone never suffices.
    if (!sameRelease && (!current.named?.series || !candidate.named || !current.named.cut ||
        current.named.cut !== candidate.named.cut || !current.team || candidate.team !== current.team)) return;
    if (group !== minimum.release && episodeGrade(row, candidate.file) !== grade) return;
    if ((current.delivery || current.endpoint) && episodeGrade(row, candidate.file) < grade) return;
    if (changedLanguage && (current.label !== candidate.label || current.tier !== candidate.tier ||
        current.service !== candidate.service || current.origin !== candidate.origin)) return;
    const sameTeam = !!current.team && candidate.team === current.team;
    if (current.team && candidate.team && !sameTeam && (namespace || !sameRelease || !candidate.named ||
        !candidate.label || episodeGrade(row, candidate.file) < grade ||
        (current.tier === "cached" && candidate.tier !== "cached"))) return;
    const matching = language ? candidate.languages.has(language) && !candidate.mixed : !candidate.languages.size;
    const priority = Number(sameTeam) * 64 + Number(sameRelease) * 32 + Number(action === "retry" && row.url !== stream.url) * 16 +
      Number(matching) * 8 + Number(candidate.service === current.service) * 4 + Number(candidate.tier === current.tier);
    return { priority, route: candidate.route, opaque: action !== "retry" && !candidate.named };
  } };
}

// Outside the exact file, admit only the ordinary technical badge, an English
// declaration and the listing's size/index line. A second title or service is ambiguous.
function directProvider(row: Stream, file: string) {
  const name = (row.name ?? "").replace(/\b(?:english|eng)\b/gi, "").replace(/\s+/g, " ").trim().toLowerCase();
  const tokens = name.split(" ");
  const service = /^\[(?:rd|ad|pm|tb|dl|oc|ed|st|db|pp|putio)\]$/;
  const badge = /^(?:torrentio|(?:720|1080|1440|2160)p|4k|uhd|web[-.]?dl|bluray|hdr(?:10)?|[xh][.]?264|av1|aac|opus|10bit)$/;
  if (tokens.filter(token => service.test(token)).length > 1 ||
      tokens.some(token => !service.test(token) && !badge.test(token))) return;
  for (const field of [row.title, row.description]) {
    for (const line of field?.split(/[\r\n]/) ?? []) {
      const text = line.trim();
      if (!text || text === file || /^(?:(?:audio|language)\s*[:=]\s*)?(?:english|eng|en)$/i.test(text)) continue;
      if (!/^(?:👤\s*\d+\s+)?💾\s*\d+(?:[.,]\d+)?\s*[mg]i?b(?:\s+⚙️?\s*[a-z0-9_.-]{1,64})?$/iu.test(text)) return;
    }
  }
  return name;
}

export function stableUsenetMember(row: Stream): boolean {
  const hints = row.behaviorHints;
  if (!isUsenetDirect(row) || !row.url?.startsWith("https://") || row.infoHash !== undefined || row.fileIdx !== undefined ||
      typeof hints?.filename !== "string" || !/\.(?:mp4|m4v|webm)$/i.test(hints.filename) ||
      typeof hints.videoSize !== "number" || !Number.isSafeInteger(hints.videoSize) || hints.videoSize <= 0) return false;
  if (hints.videoHash !== undefined) {
    return typeof hints.videoHash === "string" && /^(?!0+$)[a-f0-9]{16}$/i.test(hints.videoHash);
  }
  // Some direct listings give only a size and the complete file name. Never
  // infer a file identity from an opaque route, query selector or mirror.
  const path = directPath(row);
  return !!path && !new URL(row.url).port && !/[?#]|%(?:25|2f|5c|23|3f)/i.test(row.url) &&
    path.slice(path.lastIndexOf("/") + 1) === hints.filename;
}

// A different per-file tag cannot prove the release. Require the same series and
// full technical suffix (including the team), independently of the episode title.
function directMember(row: Stream, episode: Video, use: "played" | "incoming", seriesTitle?: string) {
  const hints = row.behaviorHints;
  const usenet = isUsenetDirect(row);
  if (!hints?.bingeGroup || (!usenet && !fileGroup.test(hints.bingeGroup)) || !row.url?.startsWith("https://") ||
      row.infoHash !== undefined || row.fileIdx !== undefined || (usenet && !stableUsenetMember(row)) || score(row) < 0 ||
      linkAvailability(row) !== "Web link" || !matchesDirectFile(row, episode, use) || !automaticQualityAllowed(row)) return;
  const path = directPath(row);
  if (!path || (!usenet && !/\.(?:mp4|m4v|webm)$/i.test(path)) || /(?:^|\/)(?:redirect|resolve|proxy)(?:[./]|$)/i.test(path)) return;
  const file = hints.filename;
  if (!file || /[\\/\r\n]/.test(file) || file.length > 512 ||
      (!usenet && !signedMember(row.url, path, file, episode))) return;
  const delivery = episodeDelivery(new URL(row.url), path, path.endsWith("/" + file), file, episode);
  if (!delivery || delivery.opaqueLeaf) return;
  const provider = usenet ? "usenet" : directProvider(row, file);
  if (!provider) return;
  const member = /^(.+?)[ ._-]s(\d{1,3})e(\d{1,4})(?=[ ._(])/i.exec(file);
  if (!member || +member[2] !== episode.season || +member[3] !== episode.episode) return;
  const tail = file.slice(member[0].length);
  const suffix = /(?:^|[ ._(\[])(?:720p|1080p|1440p|2160p|4k|uhd)(?![a-z0-9]).*\.(?:mp4|m4v|webm)$/i.exec(tail);
  if (!suffix || /^[ ._]+\d{1,3}(?![a-z0-9])/i.test(tail) || /(?:^|[^a-z0-9])(?:s\d+e\d+|e\d+|\d{1,2}x\d+)(?![a-z0-9])/i.test(tail)) return;
  const normalize = (title: string) => title.trim().toLowerCase().replace(/[ ._-]+/g, " ");
  const verifiedTitle = !!seriesTitle && normalize(member[1]) === normalize(seriesTitle);
  if (usenet && !verifiedTitle) return;
  const named = usenet && hints.videoHash === undefined;
  if (named && !/-(?!(?:dl|rip|ray|hdr|sdr|uhd|avc|hevc|av1|atmos|aac|h26[45]|x26[45])\.)[a-z0-9][a-z0-9_]{1,39}\.[a-z0-9]+$/i.test(suffix[0])) return;
  const audio = englishDirectEvidence(row, episode, path, verifiedTitle ? member[1] : undefined);
  if (!audio) return;
  const cut = suffix[0].slice(1).toLowerCase().replace(/[ ._](?:english|eng)(?=[ ._][a-z0-9]+[ ._-])/g, "");
  return { series: verifiedTitle ? normalize(member[1]) : member[1].toLowerCase(), verifiedTitle,
    provider, cut, audio, named, delivery: delivery.delivery, origin: new URL(row.url).origin, grade: releaseClassScore(row) };
}

export interface ColdSource {
  minimum: WatchedSource;
  accepts: (row: Stream) => boolean;
}

/** Separate from the warm anchor. Only the player reporting a single English
 * track can cover an absent label, and only for this immediate successor. */
export function coldSource(groups: readonly StreamGroup[], stream: Stream, preference: string,
  from: Video, next: Video, watched: WatchedSource | null, english: { width: number; height: number } | undefined,
  allowUnknown: boolean, seriesTitle?: string): ColdSource | null {
  if (!from.season || !from.episode || !(next.season === from.season && next.episode === from.episode + 1 ||
      next.season === from.season + 1 && next.episode === 1)) return null;
  const current = directMember(stream, from, "played", seriesTitle);
  if (!current || groups.some(group => group.incompleteIdentity && group.streams.includes(stream)) ||
      !uniqueFiles(groups)(stream)) return null;
  const observed = allowUnknown && english;
  const minimum = watched ?? (observed && (current.audio === "absent" || current.verifiedTitle) ?
    reanchor(selectedSource(groups, stream, preference, { language: "en", tier: "direct" }), observed.width, observed.height) : null);
  if (!minimum?.height || minimum.language !== "en" || minimum.tier !== "direct" ||
      minimum.release !== stream.behaviorHints?.bingeGroup) return null;
  const played = physicalKeys(stream).filter(key => !key.startsWith("torrentio|"));
  return { minimum, accepts(row) {
    if (minimum.sameMedia(row) || physicalKeys(row).some(key => played.includes(key)) ||
        lines(resolutionOf(row)) < minimum.floor) return false;
    const candidate = directMember(row, next, "incoming", seriesTitle);
    const sameRelease = row.behaviorHints?.bingeGroup === minimum.release;
    return !!candidate && candidate.provider === current.provider && candidate.series === current.series && candidate.delivery === current.delivery &&
      (current.provider !== "usenet" || sameRelease) &&
      (!(current.named || candidate.named) || (!!observed && candidate.origin === current.origin)) &&
      candidate.cut === current.cut && (sameRelease ? candidate.grade >= current.grade : candidate.grade === current.grade) &&
      (candidate.audio === "declared" || !!observed);
  } };
}

export function coldPick(raw: readonly StreamGroup[], filtered: readonly RankedGroup[], cold: ColdSource,
  maxRes: number, sourceOrder: readonly unknown[] | undefined, releases: ReleaseSnapshot, preferKeywords: string): Stream | undefined {
  const installed = filtered.filter(group => cold.minimum.installedAt(group.base));
  if (installed.length !== 1 || raw.some(group => group.incompleteIdentity && cold.minimum.installedAt(group.transportUrl))) return;
  const unique = uniqueFiles(raw);
  const group = installed[0];
  const streams = group.streams.filter(row => unique(row) && releases.verdict(row) !== "dead" && cold.accepts(row));
  const cap = maxRes > 0 ? Math.max(lines(maxRes), cold.minimum.floor) : 0;
  return pickPreferred([{ ...group, streams }], cap, sourceOrder, releases, preferKeywords);
}
