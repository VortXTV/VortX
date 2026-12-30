import type { Stream, Video } from "./types";
import { networkOffline } from "./networkUse";
import type { StreamGroup } from "./addon";
import { automaticQualityAllowed, continuityFacts, englishDirectEvidence, episodeMemberFacts, linkAvailability, matchesDirectFile, matchesFileQuery,
  pickPreferred, releaseClassScore, resolutionOf, score, sourceExpired, type RankedGroup } from "./streamRanking";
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
  readonly tier: "direct" | "cached";
  readonly floor: number;
  readonly height: number;
  /** Only the immediate successor of a measured, identified web file. */
  readonly member?: (row: Stream, episode: Video) => { namedTeam: boolean; knownLanguage: boolean } | undefined;
}

/** The exact selected row must belong to one installation. Its advertised picture only
 *  pre-filters this episode's alternatives. Only a played frame can anchor the next episode. */
export function sourceAnchor(groups: readonly StreamGroup[], stream: Stream, preference: string, episode?: Video | null): WatchedSource | null {
  return selectedSource(groups, stream, preference, continuityFacts(stream, episode));
}

function selectedSource(groups: readonly StreamGroup[], stream: Stream, preference: string,
  facts: ReturnType<typeof continuityFacts>): WatchedSource | null {
  const rows = groups.filter(group => group.streams.includes(stream));
  const base = rows[0]?.transportUrl;
  if (!base?.trim() || rows.length !== 1 || groups.filter(group => group.transportUrl === base).length !== 1) return null;
  const release = stream.behaviorHints?.bingeGroup;
  const floor = resolutionOf(stream);
  if (!facts || !floor || typeof release !== "string" || !release.trim()) return null;
  const preferred = preference.trim().toLowerCase().split(/[-_]/)[0];
  if (preferred && preferred !== facts.language) return null;
  return {
    installedAt: candidate => candidate === base,
    sameMedia: candidate => stream.url === candidate.url || sameFile(stream, candidate),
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
  raw?: readonly StreamGroup[],
): Stream | undefined {
  if (!watched) return undefined;
  const cap = maxRes > 0 ? Math.max(lines(maxRes), watched.floor) : 0;
  if (watched.member) {
    const installed = groups.filter(group => watched.installedAt(group.base));
    if (!episode || !raw || installed.length !== 1 || raw.some(group => group.incompleteIdentity && watched.installedAt(group.transportUrl))) return;
    const distinct = distinctMembers(raw);
    // Prefer the watched team, then a known matching language. Keep the first
    // working route for each file before applying ordinary source ranking.
    const files = new Map<string, Stream>();
    let best = -1;
    for (const row of installed[0].streams) {
      const hints = row.behaviorHints;
      if (!hints?.filename || hints.bingeGroup !== watched.release || !distinct(row) || releases.verdict(row) === "dead") continue;
      const match = watched.member(row, episode);
      if (!match) continue;
      const priority = Number(match.namedTeam) * 2 + Number(match.knownLanguage);
      if (priority < best) continue;
      if (priority > best) { files.clear(); best = priority; }
      const key = hints.filename.toLowerCase();
      if (!files.has(key)) files.set(key, row);
    }
    return pickPreferred([{ ...installed[0], streams: [...files.values()] }], cap, sourceOrder, releases, preferKeywords);
  }
  const pool = admittedGroups(groups, watched, releases, undefined, episode);
  return pickPreferred(pool, cap, sourceOrder, releases, preferKeywords);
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

// Duplicate listings of one route must agree. A conflicting selector or
// another provider identifying that route differently retires only that file.
function distinctMembers(groups: readonly StreamGroup[]) {
  const claims = new Map<string, string | null>();
  for (const group of groups) for (const row of group.streams) {
    if (!row.url) continue;
    const key = physicalKeys(row)[0];
    if (!key) continue;
    const identity = JSON.stringify([group.transportUrl, row.url, row.name, row.title, row.description, row.behaviorHints]);
    claims.set(key, !claims.has(key) || claims.get(key) === identity ? identity : null);
  }
  return (row: Stream) => !!claims.get(physicalKeys(row)[0]);
}

function episodeMember(row: Stream, episode: Video, series: string, use: "played" | "incoming") {
  const hints = row.behaviorHints, file = hints?.filename;
  if (!hints?.bingeGroup?.trim() || !row.url?.startsWith("https://") || row.infoHash !== undefined || row.fileIdx !== undefined ||
      typeof file !== "string" || file.length > 512 || /[\\/\p{Cc}]/u.test(file) || !/\.(?:mp4|m4v|webm)$/i.test(file) ||
      (hints.videoSize !== undefined && (!Number.isSafeInteger(hints.videoSize) || hints.videoSize <= 0)) ||
      (hints.videoHash !== undefined && (typeof hints.videoHash !== "string" || !/^(?!0+$)[a-f0-9]{16}$/i.test(hints.videoHash))) ||
      !automaticQualityAllowed(row) || !matchesDirectFile(row, episode, use)) return;
  const path = directPath(row);
  if (!path || new URL(row.url).port || /(?:^|\/)(?:redirect|resolve|proxy)(?:[./]|$)/i.test(path) ||
      !signedMember(row.url, path, file, episode, !!hints.videoHash && isUsenetDirect(row))) return;
  // The same file can be repeated in the description. A second named
  // episode or media file cannot be resolved from this row.
  const rest = [row.name, row.title, row.description].join("\n").toLowerCase().replaceAll(file.toLowerCase(), "");
  if (/s[ ._-]*\d+[ ._-]*e[ ._-]*\d+|\.(?:mp4|m4v|webm|mkv|avi|mov)(?![a-z0-9])/.test(rest)) return;
  const member = /^(.+?)[ ._-]s(\d{1,3})e(\d{1,4})(?=[ ._(])/i.exec(file);
  const normalize = (name: string) => name.trim().toLowerCase().replace(/[ ._-]+/g, " ");
  if (!member || normalize(member[1]) !== normalize(series) || +member[2] !== episode.season || +member[3] !== episode.episode ||
      /^[ ._]+\d{1,3}(?![a-z0-9])/i.test(file.slice(member[0].length))) return;
  const facts = episodeMemberFacts(row, episode, use, path, member[1]);
  if (!facts) return;
  const team = /-(?!(?:dl|rip|ray|hdr|sdr|uhd|avc|hevc|av1|atmos|aac|h26[45]|x26[45])\.)[a-z0-9][a-z0-9_]{1,39}\.[a-z0-9]+$/i.exec(file);
  return { ...facts, origin: new URL(row.url).origin, grade: releaseClassScore(row), team: team?.[0].split(".")[0].toLowerCase() };
}

/** Keep an exact release even when neither the add-on nor the browser can
 * name its audio. This is not evidence for retries, pins or another release. */
export function episodeSource(groups: readonly StreamGroup[], stream: Stream, preference: string, from: Video, next: Video,
  series: string, frame: { width: number; height: number; language: string }, previous: WatchedSource | null): WatchedSource | null {
  if (!from.season || !from.episode || !(next.season === from.season && next.episode === from.episode + 1 ||
      next.season === from.season + 1 && next.episode === 1) ||
      groups.some(group => group.incompleteIdentity && group.streams.includes(stream)) || !distinctMembers(groups)(stream)) return null;
  const current = episodeMember(stream, from, series, "played");
  if (!current) return null;
  const language = frame.language || preference.trim().toLowerCase().split(/[-_]/)[0] ||
    (current.languages.size === 1 ? [...current.languages][0] : "");
  if (language && current.languages.size && !current.languages.has(language)) return null;
  const source = selectedSource(groups, stream, preference, { language, tier: current.tier });
  const minimum = reanchor(source, frame.width, frame.height, previous);
  if (!minimum) return null;
  const played = physicalKeys(stream).filter(key => !key.startsWith("torrentio|"));
  return { ...minimum, member(row, episode) {
    if (episode !== next || minimum.sameMedia(row) || lines(resolutionOf(row)) < minimum.floor ||
        physicalKeys(row).some(key => played.includes(key))) return;
    const candidate = episodeMember(row, next, series, "incoming");
    if (!candidate || candidate.origin !== current.origin || candidate.grade < current.grade ||
        (candidate.team && current.team && candidate.team !== current.team) ||
        (candidate.service && current.service && candidate.service !== current.service) ||
        (language && candidate.languages.size && !candidate.languages.has(language))) return;
    return { namedTeam: !!current.team && candidate.team === current.team, knownLanguage: candidate.languages.size > 0 };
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
