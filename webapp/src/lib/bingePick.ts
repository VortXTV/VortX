import type { Stream, Video } from "./types";
import { networkOffline } from "./networkUse";
import type { StreamGroup } from "./addon";
import { automaticQualityAllowed, continuityFacts, englishDirectEvidence, episodeFileFacts, episodeMemberFacts, isTorrent, linkAvailability, matchesDirectFile, matchesFileQuery,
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
  readonly member?: (row: Stream, episode: Video, checkedPath?: string) => { priority: number; route: string } | undefined;
  readonly peerCurrent?: () => boolean;
}

/** The exact selected row must belong to one installation. Its advertised picture only
 *  pre-filters this episode's alternatives. Only a played frame can anchor the next episode. */
export function sourceAnchor(groups: readonly StreamGroup[], stream: Stream, preference: string, episode?: Video | null): WatchedSource | null {
  return selectedSource(groups, stream, preference, continuityFacts(stream, episode));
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
  for (const row of installed[0].streams) {
    if (releases.verdict(row) === "dead") continue;
    const match = watched.member(row, episode);
    if (!match || routes.has(match.route)) continue;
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

// Signed variants, including an expired or filtered row, still describe the same path.
// Count the entire reply before any stream can be admitted or ranked.
function physicalKeys(row: Stream): string[] {
  const keys = [];
  if (row.url) {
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

function publicMediaHost(url: URL): boolean {
  return url.protocol === "https:" && /^[a-z0-9.-]+\.[a-z]{2,}$/i.test(url.hostname) &&
    !/\.(?:localhost|local|internal|lan|home|onion|arpa)$/i.test(url.hostname);
}

// A listing can be prepared without requesting the media. Until real playback,
// keep action routes, private servers, opaque cached URLs and keys out of video.src.
export function preloadEpisodeFile(row: Stream, installations: readonly string[]): boolean {
  if (!row.url || isUsenetDirect(row) || row.infoHash) return false;
  try {
    const url = new URL(row.url), path = decodeURIComponent(url.pathname);
    if (!publicMediaHost(url) || url.username || url.password || url.hash || /[\\\p{Cc}]|:\/\//u.test(path) ||
        /(?:^|\/)(?:resolve|redirect|proxy|play(?:back)?|unrestrict|debrid|stream|download)(?:[./_-]|$)/i.test(path)) return false;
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
      if (/key|redirect|uri|url|proxy|target|destination|forward|callback|cookie|header|download|password/i.test(key)) return false;
    }
    const leaf = path.slice(path.lastIndexOf("/") + 1);
    return /\.(?:mp4|m4v|mkv|webm|avi|mov)$/i.test(leaf) ||
      (linkAvailability(row) === "Web link" && leaf === row.name && !!resolutionOf({ name: leaf }));
  } catch { return false; }
}

const normalizedName = (file: string) => file.toLowerCase().replace(/\.(?:mp4|m4v|mkv|webm|avi|mov)$/, "")
  .replace(/[^\p{L}\p{N}]+/gu, " ").trim();

// A release may use several CDN hosts. Never take a new private destination,
// downgrade HTTPS, forward a target or credentials, or change a file selector.
function episodeAddress(row: Stream, episode: Video, incoming: boolean) {
  const address = row.url;
  if (!address || !/^https?:\/\/[^/]/i.test(address) || /[\s\\#\p{Cc}]/u.test(address) || row.behaviorHints?.notWebReady ||
      [row, row.behaviorHints].some(item => item && Object.keys(item).some(key =>
        /headers?|cookies?|authorization|credentials?|forward|redirect|proxy|referer|referrer/i.test(key)))) return;
  try {
    const url = new URL(address), path = decodeURIComponent(url.pathname);
    if (url.username || url.password || /%(?:25|2f|5c|23|3f)/i.test(url.pathname) || /[\\\p{Cc}]|:\/\//u.test(path) ||
        /\.(?:torrent|nzb|rar|zip|7z|tar|tgz|m3u8|mpd)(?:\/|$)/i.test(path) ||
        !matchesFileQuery(url, episode) || (incoming && sourceExpired(url, Date.now(), episode))) return;
    const leaf = path.slice(path.lastIndexOf("/") + 1);
    if (/^\d{1,4}$/.test(leaf) && +leaf !== episode.episode) return;
    const queryFile = url.searchParams.get("name") ?? url.searchParams.get("filename");
    const file = row.behaviorHints?.filename ?? (queryFile && namedEpisode(queryFile, episode) ? queryFile : leaf);
    if (typeof file !== "string" || file.length > 1024 || /[\\/\p{Cc}]/u.test(file) ||
        /\.(?:torrent|nzb|rar|zip|7z|tar|tgz|m3u8|mpd)$/i.test(file)) return;
    // Opaque route IDs and generic file leaves are common. A second spelled-out
    // movie or episode name in the route still contradicts the selected file.
    if (leaf !== file && /\.[a-z0-9]{2,5}$/i.test(leaf) && /[. _]/.test(leaf.slice(0, leaf.lastIndexOf("."))) &&
        normalizedName(leaf) !== normalizedName(file)) return;
    for (const [name, value] of url.searchParams) {
      if (/^(?:file(?:name)?|name|path)$/i.test(name)) {
        if (!value || value === file) continue;
        // A short display name may omit the release tags. Never reinterpret a
        // file selector or accept a second title, episode or rendition.
        const short = /^name$/i.test(name) && /^.+[ ._-]s\d{1,3}e\d{1,5}\.[a-z0-9]{2,5}$/i.test(value)
          ? namedEpisode(value, episode) : undefined;
        if (!short || short.series !== namedEpisode(file, episode)?.series ||
            value.split(".").pop()?.toLowerCase() !== file.split(".").pop()?.toLowerCase()) return;
      } else if (/url|uri|redirect|proxy|target|destination|forward|callback|headers?|cookie|audio|language|^lang$|^file(?:id|idx|index)$|^index$/i.test(name) ||
          /[\\\p{Cc}]|:\/\/|^\/\/|%(?:25|2f|3a|5c)|\.(?:mp4|mkv|webm|mov|m4v|avi)\b/iu.test(value)) return;
    }
    if (/^\/[a-f0-9]{40}\/\d+(?:\/|$)/i.test(path) && !publicMediaHost(url)) return;
    return { file, path, publicHost: publicMediaHost(url), origin: url.origin, route: url.origin + path };
  } catch { return; }
}

function namedEpisode(text: string, episode: Video) {
  const match = /^(.*?)(?:[ ._-]+s[ ._-]*(\d{1,3})[ ._-]*e(?:p(?:isode)?)?[ ._-]*|[ ._-]+(\d{1,3})x|\s+-\s+)(\d{1,5})(?![a-z0-9])/i.exec(text);
  if (!match) return;
  const season = match[2] ?? match[3];
  if ((season && +season !== episode.season) || +match[4] !== episode.episode) return null;
  const series = match[1].toLowerCase().replace(/[ ._-]+/g, " ").trim();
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
  const parts = path.split("/").slice(-2);
  const facts = episodeMemberFacts(row, episode, path);
  if (!facts) return;
  const claims = episodeClaims(row, episode, file, parts);
  return claims && { ...facts, ...address, ...claims };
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
    if (line === file) continue;
    const claim = namedEpisode(line.trim(), episode);
    if (claim === null || (claim && named && claim.series !== named.series && !claim.series.endsWith(" " + named.series))) return;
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
    const candidate = peerMember(row, next, checkedPath);
    if (!candidate || (candidate.label && lines(candidate.label) < source.floor) ||
        (candidate.named && current.named && candidate.named.series !== current.named.series) ||
        (language && !candidate.mixed && candidate.languages.size && !candidate.languages.has(language))) return;
    // Never silently introduce a tracker absent from the viewer's original selection.
    if (row.sources && (!Array.isArray(row.sources) || row.sources.some(item => typeof item !== "string" ||
        (item !== "dht:" + row.infoHash && !(Array.isArray(stream.sources) && stream.sources.includes(item)))))) return;
    const priority = Number(candidate.languages.has(language) && !candidate.mixed);
    return { priority, route: row.infoHash!.toLowerCase() + "/" + row.fileIdx };
  } };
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
  const played = physicalKeys(stream).filter(key => !key.startsWith("torrentio|"));
  const floor = minimum.floor === 1088 ? 1080 : minimum.floor;
  return { ...minimum, member(row, episode) {
    if (episode !== next) return;
    const group = row.behaviorHints?.bingeGroup ?? "";
    if (typeof group !== "string") return;
    const sameRelease = !!minimum.release && group === minimum.release;
    const perFile = (!group && !minimum.release) || (fileGroup.test(group) && fileGroup.test(minimum.release));
    if (!sameRelease && !perFile) return;
    if (action !== "retry" && (minimum.sameMedia(row) || physicalKeys(row).some(key => played.includes(key)))) return;
    const candidate = episodeMember(row, next, true);
    if (!candidate || (!candidate.publicHost && candidate.origin !== current.origin) ||
        (candidate.label && lines(candidate.label) < floor) ||
        (candidate.named && current.named && candidate.named.series !== current.named.series) ||
        (language && !candidate.mixed && candidate.languages.size && !candidate.languages.has(language))) return;
    // Without a stable group, require the same complete named release from this
    // installation. A bare URL, episode number or quality alone never suffices.
    if (!sameRelease && (!current.named?.series || !candidate.named || !current.named.cut ||
        current.named.cut !== candidate.named.cut || !current.team || candidate.team !== current.team)) return;
    const matching = language ? candidate.languages.has(language) && !candidate.mixed : !candidate.languages.size;
    const priority = Number(sameRelease) * 32 + Number(action === "retry" && row.url !== stream.url) * 16 +
      Number(matching) * 8 + Number(candidate.service === current.service) * 4 +
      Number(!!current.team && candidate.team === current.team) * 2 + Number(candidate.tier === current.tier);
    return { priority, route: candidate.route };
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
    provider, cut, audio, named, origin: new URL(row.url).origin, grade: releaseClassScore(row) };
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
    return !!candidate && candidate.provider === current.provider && candidate.series === current.series &&
      (current.provider !== "usenet" || row.behaviorHints?.bingeGroup === minimum.release) &&
      (!(current.named || candidate.named) || (!!observed && candidate.origin === current.origin)) &&
      candidate.cut === current.cut && candidate.grade >= current.grade &&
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
