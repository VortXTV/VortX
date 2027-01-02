import type { Stream, Video } from "./types";
import { networkOffline } from "./networkUse";
import type { StreamGroup } from "./addon";
import { additionalEpisode, catalogueWords, headingLines, seasonBadge, seasonAudio, automaticQualityAllowed, conflictingEpisode, continuityFacts, englishDirectEvidence, episodeFileFacts, episodeGroupLanguage, episodeMemberFacts, isTorrent, linkAvailability, matchesDirectFile, matchesFileQuery,
  episodeSizeBytes, isPlayable, isWebReady, pickPreferred, pictureMode, playbackFallbacks, providerEpisodeFile, releaseClassScore, resolutionOf, score, sourceExpired, sourceTypeOf, webReadyPool, type PictureMode, type RankedGroup } from "./streamRanking";
import { directPath } from "./sourceShortlist";
import { isUsenetDirect, type ReleaseSnapshot } from "./usenetReleaseMemory";
import { decodedFloor, lines, pictureClass } from "./sourceStall";
import { episodeHasAired } from "./series";

type CopyAudio = { languages: ReadonlySet<string>; mixed: boolean };
type EpisodeListing = { audio?: CopyAudio; only?: boolean };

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
  readonly watchedSize?: number;
  /** A normalized picture mode only; never retain the source filename or URL. */
  readonly picture?: PictureMode;
  /** Bound to the exact episode requested while this file was playing. */
  readonly member?: (row: Stream, episode: Video, checkedPath?: string, use?: "advance", listing?: EpisodeListing) =>
    { priority: number; route: string; opaque?: boolean; transfer?: boolean; alternate?: boolean; sameTeam?: boolean; audio?: "last" | "eligible" } | undefined;
  /** Extra proof for a labelled transfer. Keep unknown decoder tracks disabled. */
  readonly labelledTransfer?: WatchedSource["member"];
  /** A labelled-only or cold handoff has no sibling callback. */
  readonly otherAudio?: (row: Stream, episode: Video) => boolean;
  readonly matchesDelivery?: (row: Stream, episode: Video) => boolean | "verifiedBadge";
  readonly labelledPriority?: (row: Stream, episode: Video) => number;
  readonly peerCurrent?: () => boolean;
}

/** The exact selected row must belong to one installation. Its advertised picture only
 *  pre-filters this episode's alternatives. Only a played frame can anchor the next episode. */
export function sourceAnchor(groups: readonly StreamGroup[], stream: Stream, preference: string, episode?: Video | null,
  title?: string, allowDifferent = false): WatchedSource | null {
  const source = selectedSource(groups, stream, preference, continuityFacts(episodeListing(stream, episode), episode));
  if (!source || !episode) return source;
  if (episodeCopies(groups, episode).get(stream.url ?? "") === null) return null;
  // The labelled-only fallback has no live member callback. It must still
  // bind service actions to the exact endpoint and the same named series.
  const context = title && seriesName(title);
  const current = episodeMember(stream, episode, false, context);
  const series = current?.named?.series || context;
  if (!current?.named && requiresDeliveryMatch(stream)) return null;
  // Retain the current file's retry proof. A rejected episode member
  // cannot authorize a labelled fallback to another episode.
  if (!current) return { ...source, matchesDelivery: () => false };
  if (!series) return source;
  const grade = episodeGrade(stream, current.file);
  const incoming = (row: Stream, next: Video) => episodeMember(row, next, true, series, current.edition);
  return { ...source, labelledPriority: current.named ? (row, next) => {
    const candidate = incoming(row, next);
    if (!candidate) return 0;
    const short = current.named?.series !== candidate.named?.series;
    const service = current.service || current.resolver?.provider;
    const exactService = current.team && current.team === candidate.team && service && service === (candidate.service || candidate.resolver?.provider);
    return Number(preferredCut(current, candidate)) * 2 + (exactService ? 0.5 : 0) - Number(candidate.unusual) - Number(supplemental(row, candidate.file, next)) * 4 -
      Number(short) * 3 + dayPreference(current.named, candidate.named);
  } : undefined, otherAudio: allowDifferent && current.named ? (row, next) => {
    const candidate = incoming(row, next);
    return !!candidate?.named && current.team === candidate.team && current.service === candidate.service &&
      candidate.languages.size === 1 && !candidate.languages.has(source.language) && !candidate.mixed;
  } : undefined, matchesDelivery(row, next) {
    if (!current.named && requiresDeliveryMatch(row)) return false;
    const candidate = incoming(row, next);
    if (!candidate) return false;
    const nextGrade = episodeGrade(row, candidate.file);
    const verified = episode.id !== next.id && !!context && current.named?.series === context &&
      sameServiceRoute(row, current, candidate, grade, nextGrade);
    return (candidate.named ? sameSeries(series, candidate.named.series) : !current.named) &&
      sameNumbering(current.named, candidate.named) &&
      (!row.infoHash || !!stream.infoHash) && (row.fileIdx === undefined || !!row.infoHash || stream.fileIdx !== undefined) &&
      sameDelivery(current, candidate, true, grade, nextGrade, verified) &&
      (candidate.publicHost || current.origin === candidate.origin || (current.publicHttpFile && candidate.publicHttpFile)) &&
      (!current.proxy || current.origin === candidate.origin) &&
      nextGrade >= grade && (verified ? "verifiedBadge" : true);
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
    release, ...facts, floor, height: 0, watchedSize: episodeSizeBytes(stream), picture: pictureMode(stream),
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
    if (retry ? !sameFile(retry, stream) || peerOffer(stream) : watched.sameMedia(stream)) return false;
    if (episode && episodeBonus(stream, episode) !== (!!retry && episodeBonus(retry, episode))) return false;
    const delivery = !retry && episode ? watched.matchesDelivery?.(stream, episode) ?? !requiresDeliveryMatch(stream) : true;
    if (!delivery) return false;
    const facts = continuityFacts(episodeListing(stream, episode), episode, "incoming");
    return !!facts && (facts.language === watched.language || !retry && !!episode && watched.otherAudio?.(stream, episode)) &&
      (facts.tier === watched.tier || delivery === "verifiedBadge") &&
      pictureClass(resolutionOf(stream)) >= pictureClass(watched.floor);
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
  original?: readonly StreamGroup[],
): Stream | undefined {
  if (!watched) return undefined;
  if (watched.member) {
    return episode ? episodeSiblings(groups, watched, episode, maxRes, sourceOrder, releases, preferKeywords, original)[0] : undefined;
  }
  const cap = maxRes > 0 ? Math.max(lines(maxRes), watched.floor) : 0;
  const pool = admittedGroups(groups, watched, releases, undefined, episode);
  if (episode && original && pool.length) {
    const copies = episodeCopies(original, episode);
    pool[0].streams = pool[0].streams.filter(row => {
      const audio = copies.get(row.url ?? "");
      return audio === undefined || !!audio && (audio.mixed || !audio.languages.size || audio.languages.has(watched.language) ||
        !!watched.otherAudio?.(row, episode));
    });
  }
  if (!pool[0]?.streams.length) {
    if (watched.labelledTransfer && episode) {
      const named = { ...watched, member:watched.labelledTransfer };
      return episodeSiblings(groups, named, episode, maxRes, sourceOrder, releases, preferKeywords, original)[0];
    }
    return;
  }
  let rows = pool[0].streams;
  if (watched.otherAudio && episode) {
    const preferred = rows.filter(row => !watched.otherAudio!(row, episode) && (watched.labelledPriority?.(row, episode) ?? 0) >= 0);
    if (preferred.length) rows = preferred;
  }
  // The strict audio route has no sibling callback. Compare only approved,
  // playable files under the same quality and browser rules as pickPreferred.
  const rank = watched.labelledPriority;
  if (rank && episode && rows.length > 1) {
    const playable = rows.filter(isPlayable);
    const capped = cap ? playable.filter(row => (resolutionOf(row) ?? 0) <= cap) : playable;
    const eligible = webReadyPool(capped.length ? capped : playable);
    const extras = episodeSupplements(eligible, watched, episode);
    const priority = eligible.map(row => rank(row, episode) - Number(extras.has(row)) * 16);
    const best = priority.reduce((highest, value) => Math.max(highest, value), -Infinity);
    rows = eligible.filter((_, index) => priority[index] === best);
  }
  const winner = pickPreferred([{ ...pool[0], streams:rows }], cap, sourceOrder, releases, preferKeywords);
  if (!winner || !rank || !episode || rows.length < 2) return winner;
  const copies = [winner, ...rows.filter(row => row !== winner && row.behaviorHints?.filename === winner.behaviorHints?.filename)];
  preferSimilarCopies(copies, watched, episode);
  return copies[0];
}

/** Keep each eligible route once. A malformed or expired sibling cannot retire
 * the add-on's entire reply. Preserve the same order for preloading and playback. */
export function episodeSiblings(groups: readonly RankedGroup[], watched: WatchedSource, episode: Video,
  maxRes: number, sourceOrder: readonly unknown[] | undefined, releases: ReleaseSnapshot, preferKeywords: string,
  original?: readonly StreamGroup[]): Stream[] {
  const installed = groups.filter(group => watched.installedAt(group.base));
  if (!watched.member || installed.length !== 1) return [];
  const cap = maxRes > 0 ? Math.max(lines(maxRes), watched.floor) : 0;
  const candidates: { row: Stream; match: NonNullable<ReturnType<typeof watched.member>> }[] = [];
  const routes = new Map<string, Stream>(), matches = new Map<Stream, EpisodeSiblingMatch>();
  let unique: ((row: Stream) => boolean) | undefined;
  const copies = original && episodeCopies(original, episode, !watched.release);
  const owner = original?.filter(group => watched.installedAt(group.transportUrl));
  const only = owner?.length === 1 && !owner[0].incompleteIdentity &&
    owner[0].streams.filter(row => row.behaviorHints?.bingeGroup === watched.release).length === 1;
  // If this response repeats the watched file, other anonymous links in it
  // could be mirrors of the old episode. Named new members remain eligible.
  const repeats = installed[0].streams.some(row => row.behaviorHints?.bingeGroup === watched.release && watched.sameMedia(row));
  for (const row of installed[0].streams) {
    const audio = copies?.get(row.url ?? "");
    if (audio === null || releases.verdict(row) === "dead") continue;
    const match = watched.member(row, episode, undefined, "advance", { audio, only });
    if (!match || (repeats && match.opaque)) continue;
    if (match.transfer && !(unique ??= uniqueReply(original, watched))(row)) continue;
    if (isPlayable(row)) candidates.push({ row, match });
  }
  // A refused or dead member cannot reserve its release. Keep the original
  // sibling queue intact whenever any of its playable members survived.
  const preferred = candidates.filter(({ match }) => !match.alternate);
  for (const { row, match } of preferred.length ? preferred : candidates) {
    const withinCap = !cap || lines(resolutionOf(row)) <= cap;
    const priority = match.priority * 2 + Number(withinCap), last = match.audio === "last";
    const previous = routes.get(match.route);
    if (previous) {
      // Keep the first signature for equivalent evidence. A duplicate with
      // preferred audio still outranks a last-resort copy of the same route.
      const before = matches.get(previous)!;
      if (before.last === last ? before.priority >= priority : last) continue;
      matches.delete(previous);
    }
    routes.set(match.route, row);
    matches.set(row, { priority, last, sameTeam:match.sameTeam });
  }
  const rows = playbackFallbacks([{ ...installed[0], streams: [...matches.keys()] }], sourceOrder, releases, preferKeywords);
  const extras = episodeSupplements(rows, watched, episode);
  preferSimilarCopies(rows, watched, episode);
  // Break equal-quality ties between different members in favour of a
  // plain listing. Keep mirrors of the exact same filename together.
  const plain = new Set(rows.flatMap(row => {
    const file = row.behaviorHints?.filename;
    return file && [row.title,row.description].some(text => text?.trimEnd().endsWith("\n" + file)) ? [] : [file];
  }));
  rows.sort((a, b) => {
    const first = matches.get(a)!, second = matches.get(b)!;
    return Number(first.last) - Number(second.last) || Number(extras.has(a)) - Number(extras.has(b)) ||
      second.priority - first.priority ||
      Number(plain.has(b.behaviorHints?.filename)) - Number(plain.has(a.behaviorHints?.filename));
  });
  return preferPictureSiblings(rows.slice(0, 9), installed[0], watched, episode, matches, extras);
}

type EpisodeSiblingMatch = { priority: number; last: boolean; sameTeam?: boolean };

/** Keep the original fallback order and slots. Picture continuity may swap only
 * positively identified, same-evidence siblings; weak rows stay where ranked. */
function preferPictureSiblings(rows: Stream[], installation: RankedGroup, watched: WatchedSource, episode: Video,
  matches: ReadonlyMap<Stream, EpisodeSiblingMatch>, extras: ReadonlySet<Stream>): Stream[] {
  if (!watched.picture || watched.picture === "unknown" || !watched.release) return rows;
  const slots = new Map<string, number[]>();
  rows.forEach((row, index) => {
    if (pictureMode(row) === "unknown") return;
    const match = matches.get(row);
    const key = match && row.behaviorHints?.bingeGroup === watched.release
      ? pictureSiblingKey(row, episode, installation, watched, match, extras.has(row)) : null;
    if (!key) return;
    const group = slots.get(key);
    if (group) group.push(index);
    else slots.set(key, [index]);
  });
  for (const indexes of slots.values()) {
    if (indexes.length < 2) continue;
    const ordered = indexes.map((index, order) => ({ row: rows[index], order })).sort((a, b) =>
      pictureDistance(watched.picture!, pictureMode(a.row)) - pictureDistance(watched.picture!, pictureMode(b.row)) ||
      a.order - b.order).map(({ row }) => row);
    indexes.forEach((slot, index) => { rows[slot] = ordered[index]; });
  }
  return rows;
}

function pictureSiblingKey(row: Stream, episode: Video, installation: RankedGroup, watched: WatchedSource,
  match: EpisodeSiblingMatch, supplement: boolean): string | null {
  if (match.sameTeam !== true) return null;
  const hinted = row.behaviorHints?.filename;
  if (typeof hinted !== "string" || !hinted) return null;
  const file = hinted.slice(hinted.lastIndexOf("/") + 1);
  const named = namedEpisode(file, episode), team = episodeTeam(file), height = resolutionOf(row);
  if (!named?.series || !team || !height) return null;
  const facts = episodeMemberFacts(row, episode, hinted, named.series);
  const tier = facts?.tier ?? continuityFacts(row, episode, "incoming")?.tier;
  if (!tier) return null;
  return [installation.base, installation.addon, watched.release, Number(match.last), Number(supplement),
    match.priority, named.series, sourceTypeOf(row), team, height, facts?.service ?? "", tier].join("\0");
}

function pictureDistance(watched: PictureMode, candidate: PictureMode): number {
  return candidate === watched ? 0 : 1;
}

// Some listings report a rounded size or the entire season for one mirror.
// Reorder only those slots, before the stable release and audio ranking.
function preferSimilarCopies(rows: Stream[], watched: WatchedSource, episode: Video) {
  const size = watched.watchedSize;
  if (!size || rows.length < 2) return;
  const copies = new Map<string, number[]>();
  rows.forEach((row, index) => {
    const file = row.behaviorHints?.filename;
    if (!row.url || !file || row.behaviorHints?.bingeGroup !== watched.release) return;
    const slots = copies.get(file);
    if (slots) slots.push(index);
    else copies.set(file, [index]);
  });
  for (const [file,slots] of copies) {
    if (slots.length < 2 || !namedEpisode(file, episode)) continue;
    const group = slots.map(index => rows[index]);
    if (new Set(group.map(row => row.behaviorHints?.videoHash).filter(Boolean)).size > 1 ||
        new Set(group.map(row => row.infoHash).filter(Boolean)).size > 1) continue;
    const distance = (row: Stream) => Math.abs((episodeSizeBytes(row) || Infinity) - size);
    group.sort((a,b) => distance(a) - distance(b));
    slots.forEach((index,i) => { rows[index] = group[i]; });
  }
}

/** A mobile connection still supports direct resume and automatic episode handoff. */
export function allowAutomaticPlayback(): boolean {
  return !networkOffline();
}

const fileGroup = /^torrentio\|[a-fA-F0-9]{40}$/;
const uploadId = /^(?:[a-f0-9]{40}|[a-f0-9]{64})$/i;
export function fileNamespace(release: string) {
  const parts = release.split("|");
  const index = parts.findIndex(part => uploadId.test(part));
  if (index <= 0 || parts.some(part => !part.trim())) return;
  const width = parts[index].length;
  parts[index] = "{" + width + "}";
  if (index === parts.length - 2 && /^\d+$/.test(parts[index + 1])) parts[index + 1] = "{index}";
  return parts.join("|");
}

// A namespace can compare independently proven named releases. It does
// not establish file identity or authorize a renewal on its own.
export function namedUploadId(group: string, file: string): string | undefined {
  const parts = group.split("|");
  const tail = parts.pop()!;
  if (parts.some(part => !part.trim())) return;
  if (file && tail === file && mediaSuffix.test(file)) return JSON.stringify([...parts, "file"]);
  const prefixed = /^([a-z0-9][\w.-]{0,63})-[a-f0-9]{40}$/i.exec(tail);
  if (prefixed) return JSON.stringify([...parts, prefixed[1], "dash-40"]);
  if (/^[a-f0-9]{8}(?:-[a-f0-9]{4}){3}-[a-f0-9]{12}$/i.test(tail)) return JSON.stringify([...parts, "uuid"]);
  if (uploadId.test(tail) || /^[a-f0-9]{32}$/i.test(tail) ||
      (parts.length && /^(?:(?=.*\d)[a-f0-9]{4}|[a-f0-9]{8}|(?=.*\d)[a-z0-9]{8}|\d{1,19})$/i.test(tail))) {
    return JSON.stringify([...parts, tail.length]);
  }
}

function languageSuffix(before: string, after: string, height: number | null, grade: number) {
  const [id, quality, source, ...prior] = before.split("|");
  const [nextId, nextQuality, nextSource, ...labels] = after.split("|");
  if (!id.trim() || !source || nextId !== id || nextQuality !== quality || nextSource !== source ||
      !height || resolutionOf({ name: quality }) !== height || !grade || releaseClassScore({ name: source }) !== grade) return;
  const offered = labels.map(episodeGroupLanguage);
  if (offered.includes(undefined) || prior.some(tag => episodeGroupLanguage(tag) === undefined)) return;
  return offered;
}

// When a verified language column changes, compare the remaining technical
// suffix verbatim. Never remove the team after a dash or strip arbitrary words.
function audioCut(cut: string, languages: ReadonlySet<string>, mixed = false) {
  return cut.replace(/[ ._]([a-z]{2,12})(?=[ ._][a-z0-9]+[ ._-])/g,
    (match, token) => languages.has(episodeGroupLanguage(token) || "") ||
      (mixed && /^(?:multi|dual)$/.test(token)) ? "" : match);
}

// Signed variants, including an expired or filtered row, still describe the same path.
// Count the entire reply before any stream can be admitted or ranked.
function physicalKeys(row: Stream, mediaRoute?: string, listing = false): string[] {
  const keys = [];
  let indexedPack: string | undefined;
  if (mediaRoute) keys.push(mediaRoute);
  if (row.url) {
    try {
      const url = new URL(row.url);
      if (!mediaRoute) keys.push(url.origin + decodeURIComponent(url.pathname));
      // A changed filename, CDN host or signature can still point at the
      // same download. Compare actual file selectors, never the pack alone.
      const slot = /^(\/(?:api\/v1\/debrid\/playback\/[a-f0-9]{40}|play)\/[a-f0-9]{40})\/[^/]+$/i.exec(url.pathname);
      if (slot) keys.push(url.origin + slot[1]);
      if (url.hostname === "torrentio.strem.fun") {
        // A second cache service can list the same member. Comparing with
        // the watched file must still reject a replay through either one.
        const file = /^\/resolve\/([\w-]+)\/[^/]+\/([a-f0-9]{40})\/(?:null|\d{1,10})\/(\d{1,10})\/[^/]+$/i.exec(url.pathname);
        if (file) {
          const hash = file[2].toLowerCase();
          if (listing && resolverServices.has(file[1].toLowerCase())) indexedPack = "torrentio|" + hash;
          keys.push("pack-file:" + (indexedPack ? file[1].toLowerCase() + "/" : "") + hash + "/" + Number(file[3]));
        }
      } else if (/^[a-z0-9-]+\.download\.real-debrid\.com$/.test(url.hostname)) {
        const file = /^\/d\/([A-Za-z0-9_-]{8,128})\/[^/]+$/.exec(url.pathname);
        if (file) keys.push("rd-file:" + file[1]);
      }
    } catch { /* A malformed URL cannot supply a match. */ }
  }
  const video = row.behaviorHints?.videoHash;
  if (typeof video === "string" && video) keys.push("video:" + video.toLowerCase());
  const file = row.behaviorHints?.filename;
  if (typeof file === "string" && file && isUsenetDirect(row)) keys.push("usenet-file:" + file.toLowerCase());
  const release = row.behaviorHints?.bingeGroup;
  if (release && fileGroup.test(release) && release.toLowerCase() !== indexedPack) keys.push(release.toLowerCase());
  if (typeof row.infoHash === "string") keys.push("torrentio|" + row.infoHash.toLowerCase());
  return keys;
}

// Repeated signatures are still ambiguous. An identical address or a
// verified content hash may repeat across add-ons, but only for the same
// named member. Check the raw reply, including rows hidden by filters.
function episodeCopies(groups: readonly { streams: readonly Stream[] }[], episode: Video, ungrouped = false) {
  const first = new Map<string, Stream>(), copies = new Map<string, CopyAudio | null>();
  for (const group of groups) {
    const releases = ungrouped ? new Map<string, string | undefined>() : undefined;
    for (const row of group.streams) {
      const url = row.url;
      if (!url || copies.get(url) === null) continue;
      const previous = first.get(url);
      if (!previous) first.set(url, row);
      else {
        const before = previous.behaviorHints?.filename, after = row.behaviorHints?.filename;
        const file = before || after || "";
        const evidence = (item: Stream) => episodeFileFacts(item, episode, file);
        if (typeof file !== "string" || (before && after && (typeof after !== "string" || before.toLowerCase() !== after.toLowerCase())) ||
            (releases?.has(url) && releases.get(url) !== row.behaviorHints?.bingeGroup)) {
          copies.set(url, null);
          continue;
        }
        const a = copies.get(url) ?? evidence(previous), b = evidence(row);
        const leaf = file.slice(file.lastIndexOf("/") + 1);
        if (!a || !b) {
          copies.set(url, null);
          continue;
        }
        // A missing language on the preferred row cannot hide the only
        // declared track on another copy. A named file still outranks a badge.
        if (!before && after) first.set(url, row);
        const member = leaf && episodeFileFacts({}, episode, leaf);
        const languages = new Set([...a.languages, ...b.languages]);
        copies.set(url, member && !member.mixed && member.languages.size === 1 ? member :
          { languages, mixed:a.mixed || b.mixed || languages.size > 1 });
      }
      releases?.set(url, row.behaviorHints?.bingeGroup);
    }
  }
  return copies;
}

function uniqueFiles(groups: readonly StreamGroup[], copies = false) {
  const first = new Map<string, Stream>(), conflicts = new Set<string>();
  for (const group of groups) for (const row of group.streams) {
    for (const key of physicalKeys(row, undefined, copies)) {
      const prior = first.get(key);
      if (!prior) first.set(key, row);
      else {
        const name = row.behaviorHints?.filename;
        const hash = row.behaviorHints?.videoHash;
        const sameHash = typeof hash === "string" && /^(?!0+$)[a-f0-9]{16}$/i.test(hash) &&
          typeof prior.behaviorHints?.videoHash === "string" && hash.toLowerCase() === prior.behaviorHints.videoHash.toLowerCase();
        // Exact URLs were checked as a set by episodeCopies. Different
        // addresses still require a positive hash and the same named member.
        if (!copies || ((!row.url || prior.url !== row.url) &&
            (!sameHash || !name || prior.behaviorHints?.filename !== name))) conflicts.add(key);
      }
    }
  }
  return (row: Stream) => physicalKeys(row, undefined, copies).every(key => first.has(key) && !conflicts.has(key));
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
const actionPath = /(?:^|\/)(?:resolve|redirect|proxy|play(?:back)?|unrestrict|debrid|stream|strem|api\/link|download|requestdl|dld|dl)(?:[./_-]|$)/i;
const directDownload = (row: Stream) => /^direct download$/i.test(row.description?.trim() ?? "");

// An instant link can retain its original torrent identity. This never
// authorises a speculative read, a tracker, or a change to peer playback.
function peerOffer(row: Stream, advance = false) {
  if (row.sources !== undefined && (!Array.isArray(row.sources) || row.sources.length)) return true;
  if (row.infoHash !== undefined && (typeof row.infoHash !== "string" || !/^[a-f0-9]{40}$/i.test(row.infoHash))) return true;
  if (row.fileIdx !== undefined && (!Number.isSafeInteger(row.fileIdx) || row.fileIdx < 0 ||
      (!row.infoHash && (!row.url || !row.behaviorHints?.filename)))) return true;
  // The release group P2P often appears in a formatter line. A
  // measured HTTPS handoff still honours every transport badge.
  const fields = advance && !row.infoHash && row.url?.startsWith("https://") ? [row.name] :
    [row.name, row.title, row.description, row.behaviorHints?.filename];
  for (const field of fields) {
    if (!field || !/p2p/i.test(field)) continue;
    for (const line of field.split(/[\r\n]/)) {
      // A group's file suffix or a cached file's size line is not an offer.
      if (!/\bp2p\b/i.test(line.replace(/-p2p\.(?:mp4|m4v|mkv|webm|avi|mov)\b/ig, ""))) continue;
      if (/^\s*p2p\s+\d+(?:[.,]\d+)?\s*[kmgt]i?b\s*$/i.test(line) && row.url &&
          linkAvailability(row) === "Instant per add-on") {
        try {
          const url = new URL(row.url), path = decodeURIComponent(url.pathname);
          if (publicMediaHost(url) && !actionPath.test(path) && mediaSuffix.test(path) &&
              path.split("/").pop() === row.behaviorHints?.filename) continue;
        } catch { return true; }
      }
      return true;
    }
  }
  return false;
}

// A listing can be prepared without requesting the media. Until real playback,
// keep action routes, private servers, opaque cached URLs and keys out of video.src.
export function preloadEpisodeFile(row: Stream, installations: readonly string[]): boolean {
  if (!row.url || isUsenetDirect(row) || row.infoHash !== undefined || row.fileIdx !== undefined ||
      row.behaviorHints?.notWebReady || directDownload(row) || customRequest(row) || peerOffer(row)) return false;
  try {
    const url = new URL(row.url), path = decodeURIComponent(url.pathname);
    if (!publicMediaHost(url) || url.username || url.password || url.hash || /%2f/i.test(url.pathname) || /[\\\p{Cc}]|:\/\//u.test(path) ||
        actionPath.test(path) || /\/(?:[a-f0-9]{40}|v\d+\/store\/link|[^/]+\/files\/v\d+|eyJ[\w=-]{5,})(?:\/|$)/i.test(path)) return false;
    // An installation may expose arbitrary action routes or put its configuration
    // on a different domain. Compare the installed addresses locally, before I/O.
    const query = (address: URL) => [...address.searchParams].flatMap(([key, value]) => [key, value, ...value.split("/")]);
    const pieces = (part: string) => [part, ...part.split(/[|=,/&;]/)].map(token => token.replace(/=+$/, "")).filter(Boolean);
    const values = new Set([...path.split("/"), ...query(url)].flatMap(pieces));
    for (const base of installations) {
      const addon = new URL(base.trim().replace(/^stremio:\/\//i, "https://"));
      const host = addon.hostname.replace(/\.$/, "");
      if (host === url.hostname || url.hostname.endsWith("." + host)) return false;
      const config = decodeURIComponent(addon.pathname).replace(/\/manifest\.json\/?$/i, "").split("/");
      if ([...config, ...addon.searchParams.values()].flatMap(pieces).some(part => values.has(part))) return false;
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

function slotEvidence(part: string, advance = false) {
  if (!encodedSlot(part)) return part;
  // An opaque provider field is a single token, including interior "-" and
  // "_". Never mask a readable folder, a full id or the final file name.
  if (advance) {
    const marker = /[-_](?:ep?\d{1,5}|s\d{1,3}e\d{1,5}|\d{1,3}x\d{1,5})[-_]/i.exec(part);
    const mixed = (value: string) => value.length >= 6 && /[a-z]/.test(value) && /[A-Z]/.test(value) &&
      /[a-zA-Z][A-Z]/.test(value) && (/[a-zA-Z]\d+[a-zA-Z]/.test(value) ||
        (/[A-Z]{2}/.test(value) && /[a-z][A-Z].*[a-z][A-Z]/.test(value)));
    if (marker && mixed(part.slice(0,marker.index)) && mixed(part.slice(marker.index + marker[0].length)) &&
        !/(?:^|[_-])(?:\d{3,4}[pi]|web|blu[-_]?ray|season|episode|complete|sample|trailer)(?:[_-]|$)/i.test(part)) return "~";
  }
  // Keep each whole label, its separators and any embedded full coordinates.
  // A placeholder stops two unrelated numbers from becoming an episode range.
  return part.replace(/[a-z0-9]+/gi, word => {
    if (/^(?:s\d{1,4}(?:e\d{1,5})*|(?:e|ep|episode|season)\d{0,5}|\d{1,4}(?:x\d{1,5})?)$/i.test(word)) return word;
    return "~" + (word.match(/s\d{2}(?:e\d{2,3})+/gi) ?? []).join("~") + "~";
  });
}

const requestPath = /^\/v1\/api\/(torrents|usenet)\/requestdl$/;
const mediaProxy = /^\/(?:([\w.~=-]+)\/)?proxy\/stream(?:\/([^/]+))?$/;
const proxyStreamPath = /\/proxy\/stream(?:\/|$)/i;
const deliveryPrefix = (path: string) => /^\/api\/v1\/(?:proxy|debrid\/playback|engine\/stream)\//.exec(path)?.[0] ??
  (/^\/dl\/(?:[\w-]{16,}|[\w-]*\d[\w-]*)(?:\/|\.|$)/.test(path) ? "/dl/" : undefined);

function requiresDeliveryMatch(row: Stream) {
  if (!row.url) return false;
  try {
    const url = new URL(row.url), path = decodeURIComponent(url.pathname);
    // The labelled fallback must not bypass a missing catalogue date or
    // absolute number just because a language tag survived the main check.
    const numbers = [row.behaviorHints?.filename, path.split("/").pop(), row.title, row.description]
      .some(text => text?.split(/[\r\n]/).some(line => datedChapter.test(line) || dashedChapter.test(line)));
    return numbers || !publicMediaHost(url) || !!url.username || !!url.password || !!url.hash ||
      !!deliveryPrefix(path) || requestPath.test(path) ||
      proxyStreamPath.test(path) || customRequest(row) || peerOffer(row) ||
      url.searchParams.has("redirect") || url.searchParams.has("idx") ||
      torrentRoute.test(path) || [...url.searchParams].some(([name, value]) => /^(?:magnet|link)$/i.test(name) || /^magnet:/i.test(value));
  } catch { return true; }
}

// Only a terminal hash/index pair is a file selector. Providers also use
// hashes as folders before their own episode coordinates and named files.
const torrentRoute = /\/[a-f0-9]{40}\/\d+$/i;
const mediaSuffix = /\.(?:mp4|m4v|mkv|webm|avi|mov)$/i;
function emptyHeaders(value: unknown) {
  return value == null || (typeof value === "object" && !Array.isArray(value) && Object.entries(value).every(([key, map]) =>
    (key === "request" || key === "response") && map && typeof map === "object" && !Array.isArray(map) && !Object.keys(map).length));
}
function customRequest(row: Stream) {
  return [row, row.behaviorHints].some(item => item && Object.entries(item).some(([key, value]) =>
    /headers?|cookies?|authorization|credentials?|forward|redirect|proxy|referer|referrer/i.test(key) &&
    !(key === "proxyHeaders" && emptyHeaders(value))));
}
// These display hints don't require a different browser transport. We never
// install request headers. Compare them on the two files and keep them out of
// speculative playback, just as we do for any custom request.
function requestHints(row: Stream) {
  if (!customRequest(row)) return "";
  const hints = [];
  for (const fields of [row, row.behaviorHints]) for (const [key, value] of Object.entries(fields ?? {})) {
    if (!/headers?|cookies?|authorization|credentials?|forward|redirect|proxy|referer|referrer/i.test(key)) continue;
    if (key === "headers" && value && typeof value === "object" && !Array.isArray(value) && !Object.keys(value).length) continue;
    if (fields !== row.behaviorHints || key !== "proxyHeaders" || !value || typeof value !== "object" ||
        Object.keys(value).some(field => field !== "request")) return;
    const request = value.request;
    if (!request || typeof request !== "object" || Array.isArray(request)) return;
    for (const [name, text] of Object.entries(request).sort()) {
      if (typeof text !== "string" || !/^[\x20-\x7e]{1,512}$/.test(text) ||
          !(name === "User-Agent" || (name === "Accept" && /^(?:\*\/\*|video\/[\w*.+-]+)$/i.test(text)))) return;
      hints.push([name, text]);
    }
  }
  return JSON.stringify(hints);
}
function fileDisposition(value: string) {
  const match = /^(?:attachment|inline);\s*filename(?:="([^"]+)"|=([^";]+)|\*=utf-8''([^";]+))$/i.exec(value);
  return match?.[3] ? decodeURIComponent(match[3]) : match?.[1] ?? match?.[2];
}

function episodeDelivery(url: URL, path: string, namedFile: boolean, namedHint: string | undefined, episode: Video,
  advance = false, measuredMember = false) {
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
  // A real pack folder may follow a provider code. Keep it visible to
  // edition, language and file checks, outside the signed code slots.
  const last = parts[parts.length-1];
  const folder = advance && namedFile && namedHint && !engine && parts.length > 1 &&
    last && /[ .]/.test(last) && (seasonHeading.test(last) || /\bcomplete$/i.test(last)) &&
    !mediaSuffix.test(last) ? parts.pop() : undefined;
  if (folder && namedHint && parts.length > 1 && seriesName(parts[parts.length-1]) === namedEpisode(namedHint, episode)?.series) parts.pop();
  const paired = measuredMember && prefix.endsWith("/playback/") && parts.length === 2 &&
    parts.every(part => /^(?!0+$)[a-f0-9]{40}$/i.test(part));
  if ((engine || unknown ? !namedHint : !namedFile && !paired) ||
      (prefix.endsWith("/playback/") ? !paired && parts.length !== 3 && parts.length !== 4 : parts.length !== 1) ||
      parts.some(part => part.length > 4096 || !/^[\w-]+={0,2}(?:\.[\w-]+={0,2}){0,2}$/.test(part))) return;
  const readable = parts.map(part => {
    const fields = part.split(".");
    // In e.auth.data or u.auth.data the first field is the proxy format,
    // never an episode prefix for a number at the start of the next field.
    if (prefix.endsWith("/proxy/") && fields.length === 3 && /^[eu]$/.test(fields[0])) fields.shift();
    return fields.map(field => slotEvidence(field, advance && prefix.startsWith("/api/v1/"))).join(".");
  });
  // Numbers retained inside a code can finish an episode range. They never
  // supply title or picture labels, even when they happen to spell "576".
  const labels = parts.filter((part, i) => part === readable[i]);
  if (folder) labels.push(unpackHeading(folder, leaf!, episode, undefined, false) ?? folder);
  if (leaf) labels.push(leaf);
  const evidence = readable.join("\n") + "/" + (folder ? folder + "/" : "") + leaf;
  return { delivery: url.origin + prefix + parts.length + (unknown ? "/unknown" : ""), opaqueLeaf: unknown || engine, labels, evidence };
}

// Some installations return the selected file through their own playback
// endpoint one day and a public service URL the next. Recognize only the
// provider's returned shapes. Never synthesize a URL or follow a redirect.
function returnedService(url: URL, path: string, exactFile: boolean, hint: string | undefined, episode: Video,
  advance = false, requested = episode) {
  if (!hint || !publicMediaHost(url) || url.port || /%2f|%5c|%23|%3f/i.test(url.pathname)) return;
  const host = url.hostname;
  if (/^store-[a-z0-9-]+\.[a-z0-9-]+\.tb-cdn\.io$/.test(host) &&
      (/^\/dld\/[\w-]{1,512}$/.test(path) || (exactFile && /^\/dld\/[\w-]{1,512}\/[^/]+$/.test(path))) &&
      url.searchParams.size === 1 && /^[\w-]{1,2048}={0,2}$/.test(url.searchParams.get("token") ?? "")) return "tb";

  // Season and episode in these paths were checked against the request.
  // Comet may end on that number, with the file named in the hint instead.
  const comet = /^\/[\w.=-]+\/playback\/[a-f0-9]{40}\/\d+\/\d+\/\d+\/\d+(\/[^/]+)?$/i.exec(path);
  if (comet) {
    const name = url.searchParams.get("name");
    const series = namedEpisode(hint, episode)?.series;
    const duplicateName = advance && url.searchParams.get("torrent_name") === hint;
    if (url.search && (url.searchParams.size !== (duplicateName ? 2 : 1) || !name || /[\\/?#%\p{Cc}]/u.test(name) ||
        (name !== hint && seriesName(name) !== series))) return null;
    const label = comet[1]?.slice(1);
    if (!label || exactFile) return "comet";
    // A season caption is not a member selector. Require the same named
    // release, with only the chapter omitted, above the checked numbers.
    const season = hint.replace(mediaSuffix, "").replace(/(s\d+)e\d+(?=[ ._-])/i, "$1");
    const short = /^(.+?)[ ._-]+s(?:eason[ ._-]*)?(\d+)$/i.exec(label);
    if (name && !mediaSuffix.test(label) && (normalizedName(label) === normalizedName(season) ||
        (short && +short[2] === episode.season && seriesName(short[1]) === series))) return "comet";
    if (name) return null;
  }
  if (advance && !url.search) {
    // Older resolver versions end with the requested coordinates and
    // give the complete release only in the checked filename field.
    const selector = /^(?:\/[\w.=-]+\/playback\/[a-f0-9]{40}\/\d+|\/streaming_provider\/[\w.=-]+\/playback\/(realdebrid|torbox)\/[a-f0-9]{40})\/(\d+)\/(\d+)$/i.exec(path);
    if (selector && +selector[2] === requested.season && +selector[3] === requested.episode) {
      return !selector[1] ? "comet" : selector[1].toLowerCase() === "torbox" ? "tb" : "rd";
    }
  }
  if (!exactFile) return;
  if (!url.search && /^\/streaming_provider\/[\w.=-]+\/playback\/realdebrid\/[a-f0-9]{40}\/\d+\/\d+\/[^/]+$/i.test(path)) return "rd";
  if (!url.search && /^[a-z0-9-]+\.debrid\.it$/.test(host) && /^\/dl\/[\w-]{1,512}\/[^/]+$/.test(path)) return "ad";
  if (!url.search && /^(?:[a-z0-9-]+\.)?(?:energycdn\.com|premiumize\.me)$/.test(host) &&
      /^\/dl\/[\w-]+\/\d+\/\d+\/[\w-]+\.\d+\/[^/]+$/.test(path)) return "pm";
  if (host === "members.easynews.com") {
    const member = /^\/dl\/[\w-]+\/(?:auto|\d{1,5})\/[\w-]+(\.\w+)\/[^/]+$/.exec(path);
    if (!url.search && member && hint.endsWith(member[1])) return "easynews";
    if (/^\/dl\/[\w-]+\/[^/]+$/.test(path) && url.searchParams.has("sig") &&
        matchesFileQuery(url, episode, "signed")) return "easynews";
  }
}

// Identify only the named routes used by the installed resolver. A store
// link has no provider field, so both files must retain the same store.
const resolverServices = new Map([["realdebrid","rd"], ["alldebrid","ad"], ["torbox","tb"],
  ["premiumize","pm"], ["debridlink","dl"]]);
function resolverRoute(url: URL, directory: string, verified: boolean) {
  const resolver = /^\/resolve\/([^/]+)\//i.exec(directory);
  const store = /^\/(?:v0\/store\/link|stremio\/store)\//.test(directory);
  if (!resolver && !store) return;
  const provider = resolver && resolverServices.get(resolver[1].toLowerCase());
  // Even a weak or unrecognised route can contradict the previous service.
  // Only a complete, named, unmodified route can authorize a badge change.
  if (verified && !url.search && !url.port && publicMediaHost(url) && !/%2f|%5c|%25/i.test(url.pathname)) {
    if (/^\/(?:v0\/store\/link\/[\w.=-]+|stremio\/store\/[\w.=-]+\/_\/strem)\/$/.test(directory)) {
      return { scope:directory, provider };
    }
    const route = provider && /^\/resolve\/[^/]+\/([\w.=-]+)\/([a-f0-9]{40})\/(null|\d{1,10})\/(\d{1,10})\/$/i.exec(directory);
    if (route) return { scope:"/resolve/"+route[1], provider, selector:route[2].toLowerCase()+"/"+route[3]+"/"+route[4] };
  }
  return { provider };
}

// A release may use several CDN hosts. Never take a new private destination,
// downgrade HTTPS, forward a target or credentials, or change a file selector.
function episodeAddress(row: Stream, episode: Video, incoming: boolean, advance?: string, opening = false, selection?: Video) {
  const address = row.url;
  const headers = requestHints(row);
  if (!address || !/^https?:\/\/[^\s/]/i.test(address) || /[\\#\p{Cc}]/u.test(address) || headers === undefined || peerOffer(row, !!advance)) return;
  try {
    let url = new URL(address), proxy: string | undefined;
    // An already used media proxy may carry a plain named file. Compare the
    // complete outer configuration and inner origin at handoff, never forward
    // to a new destination, and keep both URLs out of speculative requests.
    const proxied = mediaProxy.exec(url.pathname);
    if (!proxied && proxyStreamPath.test(decodeURIComponent(url.pathname))) return;
    if (proxied) {
      const outer = new URL(url);
      const leaf = proxied[2] && decodeURIComponent(proxied[2]);
      const destinations = outer.searchParams.getAll("d");
      if (!publicMediaHost(outer) || outer.username || outer.password || destinations.length > 1 ||
          outer.searchParams.getAll("api_password").length > 1 ||
          [...outer.searchParams.keys()].some(key => key !== "d" && key !== "api_password")) return;
      if (leaf) {
        if (!mediaSuffix.test(leaf) || /[\\/?#\p{Cc}]/u.test(leaf)) return;
        outer.pathname = outer.pathname.slice(0, outer.pathname.lastIndexOf("/") + 1);
      }
      if (destinations.length) {
        const target = destinations[0];
        if (!/^https:\/\/[^/]/i.test(target) || /[\s\\#?\p{Cc}]/u.test(target)) return;
        url = new URL(target);
        if (!publicMediaHost(url) || actionPath.test(decodeURIComponent(url.pathname)) ||
            (leaf && decodeURIComponent(url.pathname.split("/").pop()!) !== leaf)) return;
        outer.searchParams.delete("d");
      } else if (!proxied[1] || !leaf || outer.search) return;
      // Keep the proxy, any configuration and the inner origin bound to
      // the same named member. Only the provider's per-file code rotates.
      if (!destinations.length && /^_token_[\w-]{6,}$/.test(proxied[1])) outer.pathname = "/_token_/proxy/stream/";
      const directory = leaf && destinations.length ? url.pathname.slice(0, url.pathname.lastIndexOf("/") + 1) : "";
      proxy = JSON.stringify([outer.href, !!destinations.length, directory.replace(/^\/[a-z0-9_-]*\d[a-z0-9_-]*\/$/i, "/{key}/")]);
    }
    const path = decodeURIComponent(url.pathname);
    if (url.username || url.password || /[\\\p{Cc}]|:\/\/|%[a-f0-9]{2}/iu.test(path) ||
        /\.(?:torrent|nzb|rar|zip|7z|tar|tgz|mpd)(?:\/|$)|\.m3u8\//i.test(path) ||
        !matchesFileQuery(url, episode) || (incoming && sourceExpired(url, Date.now(), episode))) return;
    const leaf = path.slice(path.lastIndexOf("/") + 1);
    const playlist = /\.m3u8$/i.test(leaf);
    const requested = selection ?? episode;
    const episodeID = /^(tt\d+):\d+:\d+$/i.exec(episode.id)?.[1];
    for (const match of path.matchAll(/(?:^|[^a-z0-9])(tt\d+):(\d+):(\d+)(?!\d)/gi)) {
      if ((episodeID && episodeID.toLowerCase() !== match[1].toLowerCase()) || +match[2] !== requested.season || +match[3] !== requested.episode) return;
    }
    const queryFile = url.searchParams.get("name") ?? url.searchParams.get("filename");
    const fullHint = row.behaviorHints?.filename;
    if (fullHint && (fullHint.length > 2048 || /[\\\p{Cc}]|:\/\/|(?:^|\/)\.\.?(?:\/|$)/u.test(fullHint))) return;
    const hint = fullHint?.split("/").pop();
    const file = hint ?? (queryFile && namedEpisode(queryFile, episode) ? queryFile : leaf);
    if (typeof file !== "string" || file.length > 1024 || /[\\/\p{Cc}]/u.test(file) ||
        /\.(?:torrent|nzb|rar|zip|7z|tar|tgz|mpd)$/i.test(file) || (!playlist && /\.m3u8$/i.test(file))) return;
    const named = namedEpisode(file, episode);
    const namedFile = leaf === file && (!!named?.series || bareEpisode(leaf)) && mediaSuffix.test(leaf);
    const namedHint = named?.series && mediaSuffix.test(file) ? hint : undefined;
    const complete = !!namedHint && namedFile && publicMediaHost(url) &&
      !proxy && !headers && !url.port && !/[?#]/.test(path) && !/%(?:25|23|3f|5c)/i.test(url.pathname) &&
      !/(?:^|\/)\.\.?(?:\/|$)/.test(decodeURIComponent(address.split("?")[0]));
    const checked = complete && !!advance && !!named?.explicit;
    const directory = path.slice(0,-leaf.length);
    const numberedFile = checked && named?.seasonal && named.series === advance;
    // A cached resolver repeats the filename. In a conventional TV
    // library only the catalogue title can occupy the series slot.
    const tv = numberedFile && !/%2f/i.test(url.pathname) &&
      /^\/tv\/([^/]+)\/season[ ._-]+(\d{1,3})\/$/i.exec(directory);
    const titleFolder = tv && +tv[2] === episode.season && seriesName(tv[1]) === advance ? tv[1] : undefined;
    // A delivery code is not a second selector. Explicit title ids,
    // season/episode pairs and other media members remain binding.
    for (const id of directory.matchAll(/(?:^|\/)(tt\d+)(?=[:/]|$)/ig)) {
      if (episodeID && id[1].toLowerCase() !== episodeID.toLowerCase()) return;
    }
    const folders = directory.split("/");
    for (const [index,part] of folders.entries()) {
      if (numberedFile && (part === file || part === titleFolder)) continue;
      if (/^(?:delete|remove|add|account|transfer|upload|enqueue|download[._-]to)(?:[._-]|$)/i.test(part)) {
        // The release pack can be named after a series such as Upload.
        // Require that precise title, season and technical suffix immediately
        // above this file, including the checked inner file of a resolver.
        const pack = numberedFile && !/%2f/i.test(url.pathname) && seasonHeading.exec(part);
        if (!pack || !pack[1] || seriesName(pack[1]) !== advance || +pack[2] !== episode.season ||
            !(index === folders.length - 2 || folders[index+1] === file) || !resolutionOf({name:pack[3]}) ||
            !(" "+normalizedName(file)+" ").includes(" "+seriesName(pack[3])+" ")) return;
      }
      if (mediaSuffix.test(part) && part !== file &&
          !(/\.easynews\.com$/i.test(url.hostname) && /^[a-f0-9]{32,64}\.\w+$/i.test(part) && part.slice(part.lastIndexOf(".")) === file.slice(file.lastIndexOf(".")))) return;
    }
    // Torrentio's cached TorBox resolver selects the *inner* name. The
    // final display name alone cannot identify the requested file.
    const torbox = /^\/resolve\/torbox\//i.test(path) ? path.split("/") : undefined;
    const packFolder = checked && torbox?.length === 9 && torbox[6] === leaf && /^\d+$/.test(torbox[7]) &&
      seasonHeading.test(torbox[5]) && !conflictingEpisode(torbox[5],episode) ? torbox.splice(5,1)[0] : undefined;
    const namedTorbox = !!torbox && torbox.length >= 7 && !/^(?:null|\d+)$/.test(torbox[5]);
    if (torbox && namedTorbox) {
      const group = row.behaviorHints?.bingeGroup ?? "";
      const direct = checked && torbox.length === 7 && torbox[5] === leaf;
      const single = direct || /^(?:null|undefined)$/.test(torbox[6]);
      const stem = file.replace(mediaSuffix, "");
      // Missing indices denote single-file answers. Both displayed names
      // still have to describe this exact provider member and release.
      const title = leaf.replace(/\[TGx\]$/i, "");
      const display = single && !mediaSuffix.test(title) && /^[\p{L}\p{N} ._-]+$/u.test(title) &&
        normalizedName(title) === normalizedName(stem);
      if ((!direct && torbox.length !== 8) || !torbox[3] || !publicMediaHost(url) || url.search || (!packFolder && /%2f/i.test(url.pathname)) ||
          !/^[a-f0-9]{40}$/i.test(torbox[4]) || (!single && (!/^\d+$/.test(torbox[6]) || !Number.isSafeInteger(+torbox[6]))) ||
          !namedHint || fullHint !== file || torbox[5] !== leaf || (!namedFile && leaf !== stem && !display) ||
          (fileGroup.test(group) && group.split("|")[1].toLowerCase() !== torbox[4].toLowerCase())) return;
    }
    const hashRoute = torrentRoute.test(path);
    // Comet and MediaFusion put a season/episode pair after the torrent
    // selector. An ordinary hash/index path has no such interpretation.
    const coordinates = /\/(?:playback\/[a-f0-9]{40}\/\d+\/\d+|play(?:back)?\/[\w-]+\/(?:[^/]+\/)?[a-f0-9]{40})\/(\d+)\/(\d+)(?:\/[^/]+)?$/i.exec(path);
    // A resolver selects the catalogue episode. The file may carry the
    // watched release's running number instead.
    if (coordinates && (+coordinates[1] !== requested.season || +coordinates[2] !== requested.episode)) return;
    // The verified resolver establishes the route, independently of any
    // cached-service badge the formatter actually reported.
    const returned = namedTorbox && checked ? "tb" : returnedService(url, path, namedFile, namedHint, episode, !!advance, requested);
    if (returned === null) return;
    const selectorPair = /^\/(?:resolve\/[\w-]+\/[\w.-]+\/)?[a-f0-9]{40}\/\d+\/\d+\/$/i.test(directory);
    // Older Comet responses put an index before their final coordinate.
    // Check the played selector too when the catalogue identifies it.
    // Older links without that evidence can retain a prior selection.
    const indexed = /\/playback\/[a-f0-9]{40}\/(\d+)\/(\d+)\/(\d+)(?:\/[^/]+)?$/i.exec(path);
    if (!coordinates && indexed && (incoming || selection)) {
      // Either index/season/episode or season/episode/index. Never disregard
      // a contradictory selection for this season in the customary order.
      const trailingIndex = numberedFile && +indexed[2] !== requested.season &&
        +indexed[1] === requested.season && +indexed[2] === requested.episode;
      if (!trailingIndex && (+indexed[2] !== requested.season || +indexed[3] !== requested.episode)) return;
    }
    // /v/{episode}/{copy}/master.m3u8 names a rendition, not a season.
    // The file must independently identify the series, season and episode.
    const rendition = /^\/v\/([1-9]\d{0,4})\/[1-9]\d{0,4}\/master\.m3u8$/.exec(path);
    if (rendition && (!namedHint || fullHint !== file || !named?.explicit || !named.seasonal || +rendition[1] !== episode.episode ||
        !publicMediaHost(url) || url.port || url.pathname !== path || proxy || headers)) return;
    if (!rendition && !coordinates && !indexed && !selectorPair && returned !== "pm") for (const pair of directory.matchAll(/\/(\d{1,3})(?=\/(\d{1,5})\/)/g)) {
      // A date or storage index outside the requested season is not a
      // stronger claim than the exact named file. Explicit routes above are.
      if (numberedFile && !directory.startsWith("/v/") && +pair[1] !== requested.season) continue;
      if (+pair[1] !== requested.season || +pair[2] !== requested.episode) return;
    }
    const slot = opening && namedHint === file && !namedFile && !returned && !headers && !proxy && !url.search &&
      publicMediaHost(url) && !url.port &&
      (/^\/dl\/(?:\d+\/stream-s\d+e\d+|[\w=-]+)$/i.test(path) ||
        /^\/dl\/(?:[a-f0-9]{32}|[a-f0-9]{40}|[a-f0-9]{64})\.(?:mp4|m4v|webm|mov|mkv)$/i.test(path) &&
        leaf.split(".").pop()?.toLowerCase() === file.split(".").pop()?.toLowerCase()) &&
      printedMember(row, episode, path);
    if (!slot && returned !== "tb" && /^\d{1,4}$/.test(leaf) && (!namedHint || (actionPath.test(path) && !hashRoute))) {
      const season = /\/(\d{1,3})\/\d+$/.exec(path)?.[1];
      if (+leaf !== requested.episode || (season && +season !== requested.season)) return;
    }
    const labels = (namedFile || namedHint) && named?.series ?
      providerEpisodeFile(row, url, episode, false, !!advance && sameSeries(advance, named.series))?.path : undefined;
    const delivery = slot ? { delivery: url.origin + "/dl/code", evidence: "", opaqueLeaf: true, labels: [] as string[] } :
      returned && path.startsWith("/dl/")
      ? { delivery: url.origin + "/dl/" + returned, evidence:path }
      : episodeDelivery(url, labels ?? path, namedFile, namedHint, episode, checked,
        !!selection && fullHint === leaf && publicMediaHost(url) && !url.port && !proxy && !headers &&
        (namedFile || /^\d{1,4}\.(?:mp4|mkv|webm)$/i.test(leaf)) && episodeSizeBytes(row) > 0);
    if (!delivery) return;
    if (checked && !delivery.labels) {
      // Hex CDN object keys can start with e followed by a digit.
      delivery.evidence = delivery.evidence.split("/").map(part =>
        /^(?:[a-f0-9]{32}|[a-f0-9]{40}|[a-f0-9]{64}|[a-f0-9]{8}(?:-[a-f0-9]{4}){3}-[a-f0-9]{12})$/i.test(part) ? "~" : part).join("/");
    }
    if (hashRoute) {
      if (!namedHint || !publicMediaHost(url) || delivery.delivery) return;
      delivery.delivery = url.origin + path.replace(torrentRoute, "/{hash}/{index}");
    }
    if (packFolder) delivery.evidence = delivery.evidence.split("/").slice(0,6).join("/") + "/" + file;
    if (checked && delivery.evidence.split("/").slice(0,-1).some(part =>
        /^(?:ep?(?:isode)?[ ._-]*\d+|\d+x\d+)(?![a-z0-9])/i.test(part) && conflictingEpisode(part,episode))) return;
    const memberFolder = checked && fullHint !== file && path.endsWith("/" + fullHint);
    if (/%2f/i.test(url.pathname) && !packFolder && !memberFolder) {
      const prefix = url.pathname.slice(0, url.pathname.lastIndexOf("/") + 1);
      if (!namedFile || !hint || !/%2f/i.test(prefix) || /%2f/i.test(url.pathname.slice(prefix.length)) ||
          delivery.delivery || /(?:^|\/)\.\.?(?:\/|$)|[?#]/.test(path)) return;
      delivery.delivery = url.origin + prefix.replace(/\/(play(?:back)?)\/[\w-]+\/$/, "/$1/{key}/");
    }
    if (/%(?:25|23|3f)/i.test(url.pathname) && (!namedFile || hint !== leaf || /[?#%]/.test(path.slice(0, -leaf.length)))) return;
    // Opaque route IDs and generic file leaves are common. A second spelled-out
    // movie or episode name in the route still contradicts the selected file.
    const alias = namedHint && fullHint === file && named?.seasonal && named.explicit && publicMediaHost(url) &&
      !proxy && !headers && !delivery.delivery && !returned &&
      /^(?:stream|video|watch|play|file|movie|media|episode)[ ._-](s(\d{1,3})e(\d{1,4}))(\.(?:mp4|m4v|mkv|webm|mov))?$/i.exec(leaf);
    if (alias) {
      if (+alias[2] !== episode.season || +alias[3] !== episode.episode ||
          (alias[4] && !file.toLowerCase().endsWith(alias[4].toLowerCase())) ||
          !episodeTeam(file) || !resolutionOf({name:file}) || releaseClassScore({name:file}) <= 0) return;
      // Only the generic service word is decoration. Keep the coordinate in
      // the evidence, and the complete original path for route comparisons.
      delivery.evidence = directory + alias[1];
    }
    const short = named && /[ ._-]+s\d+e\d+\.[a-z0-9]{2,5}$/i.test(leaf) && namedEpisode(leaf, episode);
    if (!alias && !delivery.opaqueLeaf && !namedTorbox && returned !== "comet" && leaf !== file && /\.[a-z0-9]{2,5}$/i.test(leaf) && /[. _]/.test(leaf.slice(0, leaf.lastIndexOf("."))) &&
        normalizedName(leaf) !== normalizedName(file) &&
        !(short && (short.series === named!.series || short.series === withoutEdition(named!.series)) &&
          leaf.split(".").pop() === file.split(".").pop()) &&
        !(named && /^(?:stream|video)[ ._-](?:v\d+|\d{3,4}p?)\.(?:mp4|m4v|mkv|webm|avi|mov)$/i.test(leaf)) &&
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
      if (returned === "comet" && name === "torrent_name" && value === file) continue;
      if (/^(?:file(?:name)?|name|path)$/i.test(name)) {
        if (!value || value === file) continue;
        if ((namedFile || returned === "comet") && name === "name" && seriesName(value) === named?.series) continue;
        // A short display name may omit the release tags. Never reinterpret a
        // file selector or accept a second title, episode or rendition.
        const short = /^name$/i.test(name) && /^.+[ ._-]s\d{1,3}e\d{1,5}\.[a-z0-9]{2,5}$/i.test(value)
          ? namedEpisode(value, episode) : undefined;
        if (!short || short.series !== named?.series ||
            value.split(".").pop()?.toLowerCase() !== file.split(".").pop()?.toLowerCase()) return;
      } else if (/^(?:file_?(?:id|idx|index)|id|f|idx)$/i.test(name)) {
        const id = /^id$/i.test(name);
        if (selector || !named?.series || (!/^[a-z0-9_-]{1,128}$/i.test(value) &&
            !(id && /^tt\d+:\d+:\d+$/i.test(value) && value === episode.id))) return;
        if (id && /(?:^|[_-])(?:s\d+e\d+|\d{1,3}x\d+|ep?\d+)(?![a-z0-9])/i.test(value) && conflictingEpisode(value, episode)) return;
        if (/^(?:file_?)?(?:idx|index)$/i.test(name) &&
            (!/^\d{1,10}$/.test(value) || (row.fileIdx !== undefined && row.fileIdx !== +value))) return;
        selector = name + "=" + value;
        if (leaf !== file && !id) {
          const fixed = new URL(url);
          fixed.searchParams.delete(name);
          if (pack) {
            selector = pack + "=" + fixed.searchParams.get(pack) + "&" + selector;
            fixed.searchParams.delete(pack);
          } else if (name === "idx") {
            if (fixed.searchParams.getAll("hash").length !== 1 || !/^[a-f0-9]{40}$/i.test(fixed.searchParams.get("hash")!)) return;
            selector = "hash=" + fixed.searchParams.get("hash") + "&" + selector;
            fixed.searchParams.delete("hash");
          }
          endpoint = fixed.href + "|" + name;
        }
      } else if (/^response-content-disposition$/i.test(name)) {
        if (!namedFile || fileDisposition(value) !== file) return;
      } else if (/^x-(?:amz|goog)-signedheaders$/i.test(name)) {
        if (!namedFile || !/^host$/i.test(value)) return;
      } else if (name === "redirect" && (namedFile || pack) && value === "true") continue;
      else if (/url|uri|redirect|proxy|target|destination|forward|callback|headers?|cookie|audio|language|^lang$|^index$|^link$|magnet/i.test(name) ||
          /[\\\p{Cc}]|:\/\/|^\/\/|magnet:|%(?:25|2f|3a|5c)|\.(?:mp4|mkv|webm|mov|m4v|avi)\b/iu.test(value)) return;
    }
    // On an opaque endpoint a sole key can select the file. A signature on
    // a named path never creates a second copy of the same episode.
    if (!selector && namedHint && !mediaSuffix.test(leaf) && url.searchParams.size === 1) {
      const [key, value] = [...url.searchParams][0];
      if (/^(?:token|key|hash|v)$/i.test(key) && /^[a-z0-9_-]{1,2048}={0,2}$/i.test(value)) selector = key + "=" + value;
    }
    if (proxy && !namedFile) return;
    // Expand route matching only for an already measured, completely
    // named HTTPS file. A resolver or proxy is never a preload address.
    const namedLink = complete && !endpoint && matchesFileQuery(url,episode,"signed");
    const linked = checked && namedLink &&
      (!actionPath.test(directory) || /^(?:\/api\/v1\/debrid\/playback\/|\/(?:dl|dld)\/[\w-]+\/|\/resolve\/[\w-]+\/)/i.test(directory) ||
        /\/(?:strem|download|play)\/[^/]+\/|\/dl\/[\w-]{16,}\/$|\/playback\/(?:[\w-]+\/)?[a-f0-9]{40}\//i.test(directory));
    const publicHttpFile = url.protocol === "http:" && publicMediaName(url) && namedFile && !actionPath.test(path);
    if (headers && (!publicMediaHost(url) || !named?.series || proxy || endpoint)) return;
    const indexedTorbox = !!(namedTorbox && torbox && /^\d+$/.test(torbox[6]));
    const resolver = namedTorbox ? undefined : resolverRoute(url, directory, namedFile && fullHint === file && !!named?.seasonal);
    const storeItem = /^\/stremio\/store\/[\w.=-]+\/_\/strem\/([^/]+)\/$/i.exec(directory)?.[1];
    return { file, path, namedFile, namedTorbox, indexedTorbox, returned, resolver, namedLink, storeItem, linked, ...delivery, publicHost: publicMediaHost(url), publicHttpFile, proxy, endpoint, headers, origin: url.origin,
      playlist, rendition:!!rendition, hashIndex:hashRoute || url.searchParams.has("idx"), route: url.origin + path + (selector && !namedFile ? "?" + selector : "") };
  } catch { return; }
}

const seriesName = (text: string) => catalogueWords(text.replace(/^\[[^\]]+\][ ._-]+/, ""));
const withoutEdition = (title: string) => title.replace(/(?: (?:19|20)\d\d){1,2}$| (?:us|uk|au|ca|nz)$/, "");
const sameSeries = (a: string, b: string) => a === b || withoutEdition(a) === b || a === withoutEdition(b) ||
  (/(?:19|20)\d\d$/.test(a) && /(?:19|20)\d\d$/.test(b) && withoutEdition(a) === withoutEdition(b));
const datedChapter = /^(.*?)[ ._-]+((?:19|20)\d{2})[._-](\d\d)[._-](\d\d)(?!\d)/;
const dashedChapter = /^(.*?)[ ._]+-[ ._]+(\d{1,4})(?:v\d+)?(?![a-z0-9]|\.\d(?:\D|$))/i;
const bareEpisode = (value: string) => /^(?:(?:s\d+[ ._-]*e(?:p)?|\d+x|ep?)\d+(?![a-z0-9])|\d{1,4}[ ._]+-[ ._]+)/i.test(value);

// A day can stand in for a chapter only when one episode in the entire
// original listing uses it. Absolute numbers are an independent inventory.
const episodeDays = new WeakMap<Video, string>();
const episodeNumbers = new WeakMap<Video, { series: string; number: number }>();
const episodeYears = new WeakMap<Video, { premiere?: number; airYears?: ReadonlySet<number> }>();
const catalogue = new WeakMap<Video, { series: string; index: number;
  days: ReadonlyMap<string, Video | null>; numbers: ReadonlyMap<number, Video>; running?: number }>();
export function noteEpisodeNumbers(series: string, rows: readonly Video[], videos: readonly Video[], releaseInfo?: string) {
  for (const video of videos) {
    episodeDays.delete(video);
    episodeNumbers.delete(video);
    episodeYears.delete(video);
    catalogue.delete(video);
  }
  if (rows.length !== videos.length) return;
  const firstYear = typeof releaseInfo === "string" && /(?:^|\D)((?:19|20)\d\d)(?!\d)/.exec(releaseInfo);
  const premiere = firstYear ? +firstYear[1] : undefined;
  const seasons = new Map<number, Set<number>>();
  const days = new Map<string, Video | null>();
  for (const [index, video] of videos.entries()) {
    const row = rows[index];
    if (!row || row.id !== video.id || row.season !== video.season || row.episode !== video.episode) return;
    if (row.released && row.released === video.released && episodeHasAired(video, Infinity)) {
      const day = row.released.trim().slice(0, 10);
      if (day) days.set(day, days.has(day) ? null : video);
      if (day && video.season !== undefined) {
        const years = seasons.get(video.season) ?? new Set<number>();
        years.add(+day.slice(0,4));
        seasons.set(video.season, years);
      }
    } else if (!row.released && !video.released) episodeDays.set(video, "");
  }
  for (const [day, video] of days) if (video) episodeDays.set(video, day);
  // Bad absolute numbers cannot erase an independently verified premiere.
  for (const video of videos) episodeYears.set(video, { premiere,
    airYears:video.season === undefined ? undefined : seasons.get(video.season) });
  const numbered = new Map<number, Video>();
  for (const [index, video] of videos.entries()) {
    const row = rows[index] as Video & { absolute_number?: number; absoluteNumber?: number };
    if (row.absoluteNumber === undefined && row.absolute_number === undefined) continue;
    const n = row.absoluteNumber ?? row.absolute_number;
    if (n === undefined || !Number.isSafeInteger(n) || n < 1 || numbered.has(n) ||
        (row.absoluteNumber !== undefined && row.absoluteNumber !== n) ||
        (row.absolute_number !== undefined && row.absolute_number !== n)) return;
    numbered.set(n, video);
  }
  for (const [number, video] of numbered) episodeNumbers.set(video, { series, number });
  // A season-local number is ambiguous after season one. Infer the
  // running count only from an unbroken inventory starting at S01E01.
  let season = 1, chapter = 0, running = 0, complete = !numbered.size;
  videos.forEach((video, index) => {
    if (complete && video.season !== 0) {
      if (chapter && video.season === season + 1) {
        // Some catalogues number continuously through the season break.
        // Either restart at one or prove the next number without any gap.
        season++;
        if (video.episode === 1) chapter = 0;
      }
      complete = video.season === season && video.episode === ++chapter;
      running++;
    }
    catalogue.set(video, { series, index, days, numbers:numbered,
      running:numbered.size ? episodeNumbers.get(video)?.number : complete && video.season ? running : undefined });
  });
}

// A running number may precede the episode's title. Stop at technical
// labels, measurements and film markers rather than counting their digits.
const titledChapter = /^(.+?)\.(?:s(\d{1,3})e|e)?(\d{1,4})(?=(?:\.(?!(?:bits?|fps|[kmgt]i?b|kbps|khz|hz|aac|hevc|avc|dolby|atmos|movie|film)\.)\p{L}+){1,12}\.\d{3,4}[pi]\b)/iu;

function chapterClaims(text: string) {
  const explicit = /^(?:(.*?)[ ._-]+)?(?:s(?:eason)?[ ._-]*(\d{1,3})[ ._-]*e(?:p(?:isode)?)?[ ._-]*|(\d{1,3})x|ep?)(\d{1,5})(?:v\d+)?(?![a-z0-9])/i.exec(text);
  // A bare chapter is evidence in a file name or a description of this show.
  // A badge, folder, audio layout or encoder version is not another chapter.
  const dated = explicit ? null : datedChapter.exec(text) ??
    /^(.*?)[ ._-]+(\d\d) (\d\d) ((?:19|20)\d{2})(?= \d{3,4}[pi]\b)/i.exec(text);
  if (dated?.[2].length === 2) [dated[2], dated[4]] = [dated[4], dated[2]];
  const dashed = explicit || dated ? null : dashedChapter.exec(text);
  const tagged = /^(?:(.*?)[ ._\-[\]]+)?(?:(?:s(\d{1,3})|cap)[ ._-]+)?(\d{1,4})(?:v\d+|of\d+)?(?=[ ._\-[\]()]+(?:\d{3,4}[pi]|4k|uhd|web|hdtv|blu[ ._-]?ray|[hx]26[45]|hevc|mp4|m4v|mkv|webm|avi|mov)(?![a-z0-9]))/i;
  const numbered = /^(?:(.*?)[ ._-]+)?(?:folge|part)[ ._-]+(\d{1,4})(?![a-z0-9])/i;
  const leading = /^(\d{1,4})(?:v\d+)?[ ._]+-[ ._]+/i;
  const match = explicit ?? dated ?? dashed ?? numbered.exec(text) ?? leading.exec(text) ?? titledChapter.exec(text) ?? tagged.exec(text);
  return { match, explicit, dated, dashed };
}

export function dashedEpisodeNumber(row: Stream) {
  const file = row.behaviorHints?.filename;
  if (typeof file !== "string" || file.length > 1024 || !file.includes("-")) return;
  const { dashed } = chapterClaims(file);
  return dashed ? +dashed[2] : undefined;
}

function namedEpisode(text: string, episode: Video, context?: string) {
  if (/^[a-f0-9]{8}-(?:[a-f0-9]{4}-){3}[a-f0-9]{12}$/i.test(text)) return;
  const { match, explicit, dated, dashed } = chapterClaims(text);
  if (!match) return;
  const digits = match[match.length - 1];
  if (explicit) {
    const rest = text.slice(explicit[0].length);
    // A number such as "24" can be the chapter title. A neighbouring
    // two-digit number joined by a space, dot or underscore can be a pair.
    const extra = /^[ ._]+(\d\d)(?:[ ._]+(?:\d{3,4}[pi]|4k|uhd|web|blu[ ._-]?ray|[hx]26[45]|hevc|mp4|mkv|avi)(?![a-z0-9])|$)/i.exec(rest);
    if (extra && +extra[1] === episode.episode! + 1) return null;
    // A parenthesized absolute number can coexist with a local chapter.
    // A neighbouring member needs the series inventory to prove that.
    const annotation = /^[ ._\t-]*\(e(\d+)\)/i.exec(rest);
    if (annotation && +annotation[1] === episode.episode! + 1 && +annotation[1] !== episodeNumbers.get(episode)?.number) return null;
  }
  let series = match.length > 2 ? seriesName(match[1] ?? "") : "";
  const localSeason = dashed && / s(\d{1,3})$/.exec(series);
  if (localSeason) {
    if (+localSeason[1] !== episode.season) return null;
    series = series.slice(0,localSeason.index);
  }
  if (explicit?.[2]) series = series.replace(/ season (\d+)$/, (original, season) => +season === +explicit[2] ? "" : original);
  // With separators or icons before E02 the optional name can consume S01.
  // Keep that season as evidence rather than treating it as the show.
  if (explicit && !explicit[2] && !explicit[3]) {
    const prefix = /(?:^| )s(?:eason )?(\d{1,3})(?: of \d+)?$/.exec(series);
    if (prefix) {
      if (+prefix[1] !== episode.season) return null;
      series = series.slice(0, prefix.index);
    }
  }
  if (!explicit && context !== undefined && (!series || !sameSeries(series, context))) {
    // A date or dash on a stats line isn't an episode. Keep independently
    // labelled files and release names as contradictory evidence.
    const technical = /(?:^|[ ._[(])(?:\d{3,4}[pi]|web[ ._-]?dl|hevc|[hx]26[45])\b/i.test(text.slice(match[0].length));
    if (series && (dated || dashed) && (technical || mediaSuffix.test(text) || /^\[[^\]]+\]/.test(text))) return null;
    return;
  }
  const id = dashed && episodeNumbers.get(episode);
  const absolute = id && id.number === +digits ? id.series : undefined;
  let local = true, day: number | undefined, offset: number | undefined;
  if (dated) {
    const value = dated.slice(2).join("-");
    const date = episodeDays.get(episode);
    day = Date.parse(value + "T00:00:00Z");
    if (date === undefined || date !== (episode.released?.trim().slice(0, 10) ?? "") || day > Date.now() ||
        (!date && catalogue.get(episode)?.days.has(value) !== false) ||
        !Number.isFinite(day) || new Date(day).toISOString().slice(0,10) !== value) return null;
    if (date) {
      offset = Date.parse(date) - day;
      if (offset !== 0 && (offset !== 86400000 || !episode.released?.includes("T"))) return null;
    }
  } else {
    if (!explicit && !dashed && /^(?:19|20)\d{2}$/.test(digits)) return;
    const stated = explicit ? match[2] ?? match[3] : match.length === 4 ? match[2] : undefined;
    const packed = !stated && !dashed && digits.length >= 3 && +digits !== episode.episode;
    const season = stated ?? (packed ? digits.slice(0, -2) : undefined);
    if (season && +season !== episode.season) return null;
    local = +(packed ? digits.slice(-2) : digits) === episode.episode;
    // A missing coordinate can follow the watched file, but an assignment
    // elsewhere in the complete series always takes precedence.
    if (!local && localSeason) return null;
    if (!local && !absolute && !(dashed && !id && catalogue.get(episode)?.numbers.has(+digits) === false &&
        +digits > episode.episode!)) return null;
  }
  if (!series || series === "episode") return;
  const tail = text.slice(match[0].length).toLowerCase();
  const cut = tail.match(/(?:^|[ ._(\[])(?:480p|576p|720p|1080p|1440p|2160p|4k|uhd)(?![a-z0-9]).+/)?.[0];
  return { series, local, absolute, episode, ordinal: dashed ? +digits : undefined, day, offset,
    explicit: !!explicit, seasonal: !!(explicit?.[2] || explicit?.[3] || localSeason), ending: cut?.slice(1), cut: cut?.slice(1).replace(/[ ._](?:english|eng)(?=[ ._][a-z0-9]+[ ._-])/g, "") };
}

// A provider may number the same series continuously, or use a different
// season split. Read only the member name, never a route ID or a stats line.
function fileCount(row: Stream, title: string) {
  const file = row.behaviorHints?.filename;
  if (typeof file !== "string" || file.length > 1024 || file.includes("/") || !mediaSuffix.test(file)) return;
  const stem = file.replace(mediaSuffix, "");
  const match = titledChapter.exec(stem) ??
    /^(.+?)[ ._-]+(?:s(\d{1,3})e|e(?:p(?:isode)?)?[ ._-]*)?(\d{1,4})(?=$|[ ._()[\]-]+(?:\d{3,4}[pi]|[48]k|web|blu[ ._-]?ray|av1|[hx]26[45])\b| - \p{L})/iu.exec(stem);
  const leading = match ? undefined : /^(\d{1,4})(?: - (.+))?$/.exec(stem.replace(/ +[[(]\d{3,4}p\b.*$/i,""));
  if (!match && !leading) return;
  const prefix = match ? match[1] : leading?.[2];
  const name = prefix && seriesName(prefix);
  const number = +(match ? match[3] : leading![1]);
  if (!number || (name && name !== title) || (number >= 1900 && number <= 2099) ||
      [240,360,480,540,576,720,1080,1440,2160,4320].includes(number)) return;
  return { number, season:match?.[2] ? +match[2] : undefined, named:!!name };
}

// Only a decoded picture or a full saved-file match can establish that
// the chosen file used its own count. This is never a new source choice.
export function measuredFileLabel(row: Stream, episode: Video | null, title?: string) {
  if (!episode?.season || episode.season < 2 || !episode.episode || !title || row.infoHash || row.fileIdx !== undefined) return;
  const inventory = catalogue.get(episode), hints = row.behaviorHints;
  if (!inventory || !hints?.videoSize || typeof hints.bingeGroup !== "string" || !hints.bingeGroup.trim() ||
      typeof hints.filename !== "string" ||
      !directPath(row, episode, title)?.endsWith("/" + hints.filename)) return;
  const count = fileCount(row, seriesName(title));
  if (!count?.named || count.number < episode.episode + 10 || count.season === 0 ||
      (inventory.numbers.size && inventory.numbers.get(count.number) !== episode)) return;
  return { ...episode, season: count.season ?? episode.season, episode: count.number };
}

function countedEpisodes(stream: Stream, from: Video, next: Video, title: string, series?: string) {
  const prior = catalogue.get(from), target = catalogue.get(next);
  if (!prior || !target || !series || series !== prior.series || prior.numbers !== target.numbers ||
      target.index !== prior.index + 1 || prior.numbers.size || !from.season || !next.season ||
      !episodeRequest(from, next, "next") || typeof stream.behaviorHints?.bingeGroup !== "string" ||
      !stream.behaviorHints.bingeGroup.trim()) return;
  const count = fileCount(stream, title);
  if (!count) return;
  const project = (episode: Video, position: typeof count) => {
    const checked = { ...episode, season:position.season ?? episode.season, episode:position.number };
    const years = episodeYears.get(episode);
    if (years) episodeYears.set(checked, years);
    return checked;
  };
  const local = count.number === from.episode && (!count.season || count.season === from.season);
  if (from.season === 1) return;
  return { from:local ? from : project(from, count), to(row: Stream, single: boolean) {
    const offered = fileCount(row, title);
    if (!offered) return local || chapterClaims(row.behaviorHints?.filename ?? "").explicit ? next : null;
    // A complete catalogue can confirm S01E144 for S07E02. Never
    // infer that jump solely from the fact that one file was returned.
    if (local && target.running) {
      return offered.number === target.running && offered.number !== next.episode &&
        (offered.season === 1 || !offered.season) && offered.named === count.named ? project(next, offered) : next;
    }
    if (offered.season === next.season && offered.number === next.episode) return next;
    if (count.named !== offered.named) return null;
    if (count.season === offered.season && offered.number === count.number + 1) return project(next, offered);
    // A lone, unambiguous running label can replace a local season tag only
    // when the catalogue supplies no competing assignment.
    if (local && count.season && !target.running && single && offered.number >= 100 && offered.number > count.number + 1 &&
        !offered.season) return project(next, offered);
    return null;
  }};
}

// Season one's final chapter can be both the local and the running number.
// A rollover must have a common interpretation proved by both members.
type Chapter = ReturnType<typeof namedEpisode>;
// Break ties on undated shows without assuming a maximum gap between
// broadcasts. A verified episode number is stronger than any inferred day.
function dayPreference(a: Chapter, b: Chapter) {
  if (a?.day === undefined || a.offset !== undefined || !b) return 0;
  if (b.explicit) return 1;
  return b.day === undefined ? 0 : 1 / (1 + Math.abs(b.day - a.day) / 86400000);
}

function sameNumbering(a: Chapter, b: Chapter) {
  if (a?.day !== undefined || b?.day !== undefined) {
    if (a?.day !== undefined && b?.explicit && catalogue.has(a.episode) &&
        catalogue.get(a.episode)?.series === catalogue.get(b.episode)?.series) return true;
    if (a?.day === undefined || b?.day === undefined) return !!a && !!b && a.episode === b.episode;
    // An evening broadcast may be dated the following day in UTC. Both
    // files must use the same convention. Never reuse the same air date.
    if (a.episode === b.episode) return a.day === b.day;
    if (a.offset !== b.offset) return false;
    return (b.day - a.day) * ((b.episode.season! - a.episode.season!) || (b.episode.episode! - a.episode.episode!)) > 0;
  }
  if (a && b && a.episode !== b.episode) {
    if (b.seasonal && a.ordinal !== undefined) return true;
    if (b.ordinal !== undefined && !b.seasonal && b.episode.season! > 1 &&
        (a.seasonal || a.ordinal === undefined)) {
      const listing = catalogue.get(b.episode);
      return !!listing && listing.series === catalogue.get(a.episode)?.series && listing.running === b.ordinal;
    }
  }
  if (a?.local !== false && b?.local !== false) return true;
  if (a?.absolute || b?.absolute) return a?.absolute === b?.absolute;
  if (a?.ordinal === undefined || b?.ordinal === undefined) return false;
  const before = catalogue.get(a.episode), after = catalogue.get(b.episode);
  if (!before || before.series !== after?.series) return false;
  const delta = a.episode.season === b.episode.season ? b.episode.episode! - a.episode.episode! : after.index - before.index;
  return b.ordinal - a.ordinal === delta;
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
  // HD describes a range through 1080p. It cannot by itself prove 720p or
  // replace a UHD picture. Actual lines are still checked on the new file.
  if (/\b(?:hd|fhd)\b/i.test(picture)) return 1080;
  if (/\bsd\b/i.test(picture)) return 480;
  return null;
}

const seasonHeading = /^(?:(?!s(?:easons?[ ._-]*)?\d+)(.*?)[ ._-]+)?s(?:easons?[ ._-]*)?(\d+)(.*)$/i;
const seriesPrefix = (text: string) => seriesName(text).replace(/ (?:(?:the )?complete(?: series| \p{L}+ season)?|serie completa)$/u, "");

// A numbered filename supplies the identity. Read the watched headings
// once, then compare each incoming edition without guessing the formatter.
class EpisodeHeadings {
  // If the premiere is different, a number in the catalogue title (e.g.
  // Space: 1999) belongs to the series. Only the remaining text can date it.
  private readonly numberedTitle: string;
  private remainder(name: string) {
    const title = this.numberedTitle;
    return title && (name === title || name.startsWith(title + " ")) ? name.slice(title.length) : name;
  }

  private years(name: string) {
    const match = / ((?:19|20)\d\d)(?: ((?:19|20)\d\d))?$/.exec(this.remainder(name));
    return match && { first:+match[1], last:+(match[2] || match[1]) };
  }

  private edition(name: string) {
    const rest = this.remainder(name);
    return name.slice(0, name.length - rest.length) + rest.replace(/(?: (?:19|20)\d\d){1,2}$/, "").replace(/ usa$/, " us");
  }

  private static base(name: string) {
    // Only established edition suffixes can distinguish adaptations.
    // Disc, service and language tags such as BD, CR and IT cannot.
    return name.replace(/ (?:uk|us|au|aus|ca|nz)$/, "");
  }

  private labels(row: Stream, file: string, path: string, episode: Video) {
    const folder = (value?: string) => value?.endsWith("/" + file) ? value.split("/").slice(-2)[0] : undefined;
    const fields = [row.name, row.title, row.description, folder(path), folder(row.behaviorHints?.filename)];
    const labels: string[] = [];
    const lines = fields.flatMap(field => field?.split(/[\r\n]/) ?? []).flatMap(raw => {
      const split = headingLines(raw, file)!.split("\n");
      return split.map(line => ({ line, joined:split.length > 1 }));
    });
    for (const { line, joined } of lines) {
      if (!line || line === file) continue;
      const text = line.trim().replace(/^[^\p{L}\p{N}\[]+/u, "");
      const role = seriesName(text.replace(/^type\s*:\s*/i,""));
      const extra = /^(?:(.+) )?(ova|oad|ona|movie|specials?|featurettes?|ncop|nced|creditless)(?: \d+)?$/.exec(role);
      if (extra && (!extra[1] || this.names.has(extra[1])) && !this.names.has(role) &&
          seriesName(episode.title || episode.name || "") !== extra[2]) {
        // A folder or an extra listed with an absolute chapter is a
        // different work. Keep an isolated display tag secondary.
        const chapter = chapterClaims(file).explicit;
        if (episode.season === 0 && chapter?.[2] === "00" && +chapter[4] === episode.episode &&
            /^(?:specials?|ova)$/.test(extra[2])) continue;
        if (joined || line.includes("/") || dashedChapter.test(file)) return null;
        labels.push(role);
        continue;
      }
      const marker = /(?<![a-z0-9])(?:s(?:eason)?[ ._-]*\d{1,4}(?:[ ._-]*e(?:p(?:isode)?)?[ ._-]*\d+)?|\d+x\d+|\d+(?:st|nd|rd|th)[ ._-]+season|season[ ._-]+(?:one|two|three|four|five|six|seven|eight|nine|ten))(?![a-z0-9])/i.exec(text);
      const explicit = /^(?:folder|title|show|series)\s*:/i.test(text);
      const prefix = marker ? text.slice(0,marker.index) : text.split(
        /(?:^|[ ._[(])(?:\d{3,4}[pi]|[48]k|uhd|web(?:[ ._-]?dl|rip)?|blu[ ._-]?ray|hevc|[hx][ .]?26[45])(?![a-z0-9])/i,1)[0];
      const label = seriesPrefix(episodeLine(prefix));
      if (!label || /^(?:file|episode|folder|season|complete|pack|series|(?:19|20)\d\d)$/.test(label) || resolutionOf({ name:label })) continue;
      const plain = this.edition(label);
      if (!this.names.has(plain) && / [a-z]{2}$/.test(plain) && !/ (?:tv|nf)$/.test(plain) && EpisodeHeadings.base(plain) === plain &&
          this.names.has(plain.slice(0,-3))) {
        labels.push(label);
        continue;
      }
      if (joined && chapterClaims(text).explicit?.[1] && !this.names.has(plain) &&
          /^[\p{L}\p{N} ]+$/u.test(prefix.trim())) return null;
      if (!marker && !explicit && !joined && ![...this.names].some(name => {
        const base = EpisodeHeadings.base(name);
        return base && EpisodeHeadings.base(this.edition(label)) === base;
      })) continue;
      if ((explicit || joined) && episodeGroupLanguage(label.replace(/^(?:audio|folder|language) /,"")) !== undefined) continue;
      labels.push(label);
    }
    return labels;
  }

  readonly catalogue: string;
  private readonly names: Set<string>;
  private readonly watched = new Set<string>();
  private year?: number;
  private readonly file: string;
  private readonly catalogueYear?: number;
  constructor(title: string, file?: string, premiere?: number) {
    this.numberedTitle = premiere && / (?:19|20)\d\d$/.test(title) && Math.abs(+title.slice(-4) - premiere) > 1 ? title : "";
    this.file = this.edition(file || title);
    this.catalogue = this.edition(title || file || "");
    this.names = new Set([this.catalogue, this.file]);
    this.catalogueYear = premiere ?? this.years(title || file || "")?.first;
    this.year = this.years(file || "")?.first ?? this.catalogueYear;
  }

  match(row: Stream, file: string, path: string, named: string | undefined, incoming: boolean, episode: Video) {
    const expected = this.catalogueYear ?? (incoming ? this.year : undefined);
    const airYears = episodeYears.get(episode)?.airYears;
    const compatible = (span: { first: number; last: number }) => {
      if (expected === undefined) return true;
      const holds = (year: number) => span.first === span.last ? Math.abs(span.first - year) <= 1 :
        span.first <= year && year <= span.last;
      return holds(expected) || !!airYears && [...airYears].some(holds);
    };
    if (named) {
      if (this.numberedTitle && this.remainder(named) === named) return "conflict";
      const name = this.edition(named), seen = incoming ? this.file : this.catalogue;
      const base = EpisodeHeadings.base(name);
      if (base === EpisodeHeadings.base(seen)) {
        const stated = this.years(named);
        if (stated && !compatible(stated)) return "conflict";
        // A running number alone cannot identify a newly dated adaptation.
        if (incoming && stated && !expected && !airYears?.size && chapterClaims(file).dashed) return "conflict";
        if (name !== seen && name !== base && (seen !== base || (incoming && !this.names.has(name)))) return "conflict";
        if (incoming && name === base && seen !== base && seen !== this.catalogue) return "conflict";
      }
    }
    const labels = this.labels(row,file,path,episode);
    if (!labels) return "conflict";
    let unfamiliar = false;
    for (const label of labels) {
      if (this.watched.has(label)) continue;
      const name = this.edition(label), base = EpisodeHeadings.base(name);
      const known = this.names.has(name);
      const editions = [...this.names].filter(other => EpisodeHeadings.base(other) === base);
      if (editions.length) {
        if (!known && base !== name && (incoming || editions.some(other => other !== base))) return "conflict";
        const span = this.years(label);
        if (span && !compatible(span)) return "conflict";
      }
      if (!known || (this.years(label) && !this.year)) unfamiliar = true;
    }
    if (!incoming) for (const label of labels) {
      this.watched.add(label);
      this.names.add(this.edition(label));
      this.year ??= this.years(label)?.first;
    }
    if (!unfamiliar) return "plain";
    return named && mediaSuffix.test(file) && this.names.has(this.edition(named)) ? "unfamiliar" : "conflict";
  }
}

function seriesEdition(row: Stream, episode: Video, file: string, path: string, incoming: boolean, title?: string | EpisodeHeadings) {
  const named = namedEpisode(file, episode)?.series;
  const edition = title instanceof EpisodeHeadings ? title : new EpisodeHeadings(title || "", named, episodeYears.get(episode)?.premiere);
  const match = edition.match(row, file, path, named, incoming, episode);
  if (match === "conflict") return null;
  return { edition, unusual:match === "unfamiliar" };
}

// Only the folder directly above a verified, named file can describe its pack.
// The original URL, identity and permissions remain unchanged.
function memberPath(path: string, file: string, episode: Video, advance = false) {
  if (!mediaSuffix.test(file) || !path.endsWith("/" + file)) return path;
  const parts = path.split("/"), index = parts.length - 2;
  const folder = parts[index];
  if (!folder || /[\r\n]/.test(folder)) return path;
  parts[index] = unpackHeading(folder, file, episode, undefined, !advance || conflictingEpisode(folder, episode)) ?? folder;
  return parts.join("/");
}

// A labelled or cold fallback can use the same verified pack as a measured
// file. Its other provider fields must still meet the original contract.
function episodeListing(row: Stream, episode?: Video | null, checkedFile?: string) {
  const hint = row.behaviorHints?.filename;
  const file = checkedFile ?? hint?.split("/").pop();
  if (!episode || !file) return row;
  if (hint?.includes("/")) {
    const filename = memberPath(hint, file, episode);
    if (filename !== hint) row = { ...row, behaviorHints:{ ...row.behaviorHints, filename } };
  }
  const unpack = (text?: string) => unpackHeading(headingLines(text, file), file, episode, row.behaviorHints?.videoSize, !checkedFile);
  const name = headingLines(row.name, file), title = unpack(row.title), description = unpack(row.description);
  return name === row.name && title === row.title && description === row.description ? row : { ...row, name, title, description };
}

// Ignore a matching show's heading, never the technical or audio claims after
// it. A range must be independent of the verified single member.
function unpackHeading(field: string | undefined, file: string, episode: Video, bytes: number | undefined, rangesOnly: boolean) {
  if (!field || !/(?:season|s\d|\d+x\d+| - \d+|trailer|sample|extras?|bonus|preview|pack)/i.test(field)) return field;
  const lines = field.split(/\r?\n/);
  const member = lines.findIndex(line => line.trim().replace(/^(?:\p{Extended_Pictographic}\uFE0F?|file:|name:)\s*/iu, "") === file);
  const named = namedEpisode(file, episode);
  if (!named) return field;
  const labels = (line: string, badge?: string | null) =>
    seasonAudio(line.replace(/\b(?:complete|pack|extras?)\b/ig, "")) + (badge ? " Audio: " + badge : "");
  // A separate line can describe the package around the printed episode.
  // Keep its season, language and quality claims. Never strip a media role
  // from a filename, member heading, path or standalone item.
  const printed = member >= 0 && !rangesOnly && named.explicit && mediaSuffix.test(file) && !!episodeTeam(file);
  const display = (line: string) => {
    if (!printed || mediaSuffix.test(line.trim())) return line;
    // A count beside a byte total or a leech count is not a season marker.
    if (/^\s*(?:s\s+\d+\s+l\s+\d+|[^\p{L}\p{N}]*\d+(?:[.,]\d+)?\s*[kmgt]i?b\s+s\s+\d+)\s*$/iu.test(line)) return "";
    line = line.replace(/\+\s*(?:extras?|bonus)\b/ig,"");
    if (!chapterClaims(line).match && /(?:^|\s)(?:\p{L}+\s+(?:extras?|preview)|(?:bonus|preview)\s+\p{L}+)\s*$/iu.test(line)) {
      line = line.replace(/\b(?:extras?|bonus|preview)\b/ig, "");
    }
    return line;
  };
  let pack = false;
  const rest = lines.map((line, index) => {
    if (index === member) return line;
    line = display(line);
    if (!rangesOnly && mediaSuffix.test(file) && !mediaSuffix.test(line.trim())) {
      // A pack heading does not make the verified single member a pack.
      line = line.replace(/\bpack\b/ig, "").replace(/\((?=seasons?[ ._-]*\d)/ig, " ");
      line = line.replace(/\bs(\d+)\s*(?:-|to)\s*s?(\d+)(?=[^\p{L}\p{N}]+e\d|e\d+-\d+)/iu,
        (range, start, end) => +start <= episode.season! && episode.season! <= +end ? "S" + episode.season : range);
    }
    const headingAllowed = !rangesOnly && (member < 0 ? mediaSuffix.test(file) : index < member);
    if (headingAllowed && (/^(?:📦\s*)?season pack$/iu.test(line.trim()) || seriesName(line) === named.series)) return "";
    const text = line.trim().replace(/^www\.\S+\s+-\s+/i, "")
      .replace(/(s\d+[ ._-]*ep?)[ ._-]*\((\d+[ ._~-]+\d+)\)/i, "$1$2")
      .replace(/([ ._-])(\d{1,3})x(\d+)(?=[ ._~-]|$)/gi, "$1S$2E$3")
      .replace(/ - (\d+)\s*([~-])\s*(\d+)(?![a-z0-9])/i, " S" + episode.season + "E$1$2$3");
    const heading = seasonHeading.exec(text);
    if (!heading) return line;
    const prefix = seriesPrefix(heading[1] ?? "");
    const audio = /^(.+) (\p{L}{3,})$/u.exec(prefix);
    if (headingAllowed && audio && sameSeries(audio[1], named.series) && !sameSeries(prefix, named.series) &&
        episodeGroupLanguage(audio[2]) !== undefined && /^[ ._-]*e(?:p(?:isode)?)?[ ._-]*\d/i.test(heading[3])) {
      return "S" + heading[2] + heading[3] + "\nAudio: " + audio[2];
    }
    if (prefix && !/^(?:19|20)\d\d$/.test(prefix) && !sameSeries(prefix, named.series) &&
        !sameSeries(withoutEdition(prefix), named.series)) return line;
    const start = +heading[2], tail = heading[3].replace(/^\s*\((e[^()]+)\)/i,"$1");
    const range = /^[ ._-]*e(?:p(?:isode)?)?[ ._-]*(\d+)[ ._]*(?:-|~|to)[ ._]*(?:(?:s(\d+)[ ._-]*)?ep?[ ._-]*)?(\d+)(?![a-z0-9])/i.exec(tail);
    if (range) {
      const first = +range[1];
      let last = +range[3];
      // A bare adjacent pair may name a double episode. A second printed
      // member is needed to treat it as a heading.
      let suffix = tail.slice(range[0].length);
      const printedFile = mediaSuffix.test(line.trim());
      // Join consecutive sub-packs only above a separate single file.
      const following = /^\s*\+\s*e(\d+)\s*-\s*e(\d+)(?![a-z0-9])/i.exec(suffix);
      if (following && !printedFile && named.explicit && last > first + 1 &&
          +following[1] === last + 1 && +following[2] > +following[1] + 1) {
        last = +following[2];
        suffix = suffix.slice(following[0].length);
      }
      if (!first || first >= last || first > episode.episode! || last < episode.episode! || additionalEpisode(suffix) ||
          start !== episode.season || (range[2] && +range[2] !== start) ||
          (last === first + 1 && (member < 0 || printedFile)) ||
          (printedFile && (member <= index || !file.endsWith(suffix))) ||
          (!named.explicit && !mediaSuffix.test(file)) || conflictingEpisode(file, episode)) return text;
      // A formatter may repeat the file's exact technical suffix in its
      // heading. Retain every additional claim for the ordinary checks.
      pack = true;
      const token = suffix.trim().replace(/^[._]+/, "");
      return /^\d{3,4}p(?:\.[a-z0-9-]+)*$/i.test(token) && file.includes("." + token + ".") ? "" : seasonAudio(suffix);
    }
    if (!headingAllowed || (!prefix && !printed)) return line;
    if (/(?:^|[^a-z0-9]|s\d+)e(?:p(?:isode)?)?[ ._-]*\d+/i.test(tail)) return line;
    const end = /^[ ._]*(?:-|to)[ ._]*s?(\d+)(?![a-z0-9])/i.exec(tail);
    if (end) {
      if (start > episode.season! || +end[1] < episode.season!) return line;
      const rest = tail.slice(end[0].length);
      const second = /^[ ._]+s(\d+)\s*-\s*s(\d+)(?![a-z0-9])/i.exec(rest);
      if (second && (+second[1] > episode.season! || +second[2] < episode.season!)) return line;
      return labels(second ? rest.slice(second[0].length) : rest, seasonBadge(line));
    }
    const number = /(?:^|[ ._+-])s(\d+)(?![a-z0-9])/ig;
    const seasons = [...tail.matchAll(number)].map(m => +m[1]);
    return [start, ...seasons].includes(episode.season!) ? labels(tail.replace(number, " "), seasonBadge(line)) : line;
  });
  if (pack && member >= 0 && bytes && bytes > 0 && Number.isSafeInteger(bytes)) {
    return rest.filter(line => line.trim() !== bytes / 1e9 + " GB").join("\n");
  }
  return rest.join("\n");
}

// Add-ons can print the running count above a season-numbered file,
// or the reverse. Discount only an isolated display number. Keep every
// language, quality, edition, path and media-file claim in the listing.
function displayNumbering(row: Stream, file: string, episode: Video, incoming: boolean) {
  const chapter = mediaSuffix.test(file) && namedEpisode(file, episode);
  if (!chapter || (!chapter.seasonal && !chapter.ordinal)) return;
  let changed = false;
  const clean = (field?: string) => field?.split(/\r?\n/).map(line => {
    if (/[\\/]|(?:^|\s)(?:file|folder)\s*:|\.(?:mp4|mkv|mov|webm|avi|m4v|m2ts|ts|flv|wmv)(?![a-z0-9])/i.test(line)) return line;
    const text = episodeLine(line);
    // A season range with a separately displayed member count is a
    // package label. Keep the range for the ordinary season checks.
    const pack = /^(.*?\bs(\d+)[ ._-]+s(\d+))[^\p{L}\p{N}]+e(\d+)(?![a-z0-9])/iu.exec(text);
    if (pack && +pack[2] <= episode.season! && episode.season! <= +pack[3] &&
        !incoming && +pack[4] !== episode.episode) {
      changed = true;
      return pack[1] + text.slice(pack[0].length);
    }
    const mark = /(?<![a-z0-9])(?:s(?:eason)?[ ._-]*(\d+)(?:[ ._•|·-]*e(?:p(?:isode)?)?[ ._-]*(\d+))?|(\d+)x(\d+)|(?:ep?(?:isode)?|part)[ ._-]*(\d+)|- +(\d+))(?![a-z0-9])/i.exec(text);
    if (!mark) return line;
    const prefix = seriesPrefix(text.slice(0,mark.index));
    const watchedLabel = !incoming && field?.includes(file) &&
      (prefix === chapter.series || prefix.replace(/^the /,"") === chapter.series.replace(/^the /,""));
    if (prefix && !watchedLabel && !sameSeries(prefix,chapter.series) && !/^\d+(?: \d+)? [kmgt]i?b$/i.test(prefix)) return line;
    const tail = text.slice(mark.index + mark[0].length);
    if (/^[ ._]*(?:[-+&~]|to)[ ._]*(?:s|e|\d)/i.test(tail) || additionalEpisode(tail) ||
        /(?<![a-z0-9])(?:s\d|ep?\d|\d+x\d)/i.test(tail)) return line;
    const season = mark[1] ?? mark[3], number = mark[2] ?? mark[4] ?? mark[5] ?? mark[6];
    // A second full S/E coordinate is not an alternate count. An
    // unqualified chapter in season one cannot be a larger running number.
    if (!watchedLabel && season && number && (+season !== episode.season || +number !== episode.episode)) return line;
    if (incoming && episode.season === 1 && (!chapter.ordinal || chapter.local)) return line;
    if ((!season || +season === episode.season) && (!number || +number === episode.episode) &&
        !(chapter.ordinal && !chapter.local && season && number)) return line;
    changed = true;
    return text.slice(0,mark.index) + " " + tail;
  }).join("\n");
  const name = clean(row.name), title = clean(row.title), description = clean(row.description);
  if (changed) return { ...row, name, title, description };
}

function episodeMember(row: Stream, episode: Video, incoming: boolean, context?: string, title: string | EpisodeHeadings | undefined = context, advance = false, opening = false, selection?: Video) {
  const address = episodeAddress(row, episode, incoming, advance ? context : undefined, opening, selection);
  if (!address) return;
  const { file, path } = address;
  const edition = seriesEdition(row, episode, file, address.evidence, incoming, title);
  if (edition === null) return;
  const evidence = memberPath(address.evidence, file, episode, advance);
  const parts = address.labels ?? evidence.split("/").slice(-2);
  // Some providers label an ordinary named file "Direct Download" even
  // after it has played. A pending download or a new label still vetoes.
  const download = !advance && directDownload(row);
  if (download) {
    if (!address.namedFile || !address.publicHost || address.proxy || actionPath.test(path)) return;
    row = { ...row, description: undefined };
  }
  const marked = row.behaviorHints?.notWebReady;
  if (marked !== undefined && typeof marked !== "boolean") return;
  // Treat this flag as advisory only on an already playing release. The
  // transition still requires the same flag and the ordinary access checks.
  const display = advance && displayNumbering(row,file,episode,incoming);
  if (display) edition.unusual = true;
  row = episodeListing(display || row, episode, file);
  if (marked) row = { ...row, behaviorHints:{ ...row.behaviorHints, notWebReady:false } };
  // A complete HTTPS member may also carry an informational hash and
  // index. Do not promote it to a cached source or discard a peer badge.
  const directReference = address.linked && !!row.infoHash && row.fileIdx !== undefined && !row.sources?.length;
  const facts = episodeMemberFacts(row, episode, evidence, edition.edition.catalogue) ??
    (directReference ? episodeMemberFacts({ ...row, infoHash:undefined, fileIdx:undefined }, episode,
      evidence, edition.edition.catalogue) : null);
  if (address.namedTorbox && facts?.tier === "cached" && !facts.service &&
      /(?:⚡\uFE0F?\s*TorBox\b|\bTB\s*⚡)/iu.test(row.name ?? "")) facts.service = "tb";
  if (!facts || (address.hashIndex && facts.tier !== "cached") ||
      (address.namedTorbox && !address.linked && (facts.service !== "tb" || facts.tier !== "cached"))) return;
  // Opaque Store IDs carry no service claim. An explicit prefix must agree with the badge.
  if (address.storeItem && /^st:store:/i.test(address.storeItem)) {
    const service = /^st:store:([^:]+):.+$/i.exec(address.storeItem)?.[1].toLowerCase();
    if (!service || (facts.service && (resolverServices.get(service) ?? service) !== facts.service)) return;
  }
  const claims = episodeClaims(row, episode, file, parts, context, edition.edition.catalogue,
    !!selection && address.namedFile && facts.tier === "cached" && episodeSizeBytes(row) > 0);
  // A coded store can omit the source grade only for two members of
  // that same service. Keep the full team and picture checks.
  const codedStore = selection && address.returned && !address.namedFile && !releaseClassScore({ name:file }) ?
    address.returned : undefined;
  if ((address.opaqueLeaf || (address.returned && !address.namedFile)) &&
      (!claims?.team || !claims.label || resolutionOf({ name:file }) !== claims.label ||
        (!codedStore && !releaseClassScore({ name:file })))) return;
  // A generic badge saying English beside a French filename does not prove
  // a bilingual release. A MULTi file or multiple file languages still do.
  const member = facts.mixed && (claims?.named || bareEpisode(file)) && mediaSuffix.test(file) ?
    episodeFileFacts({}, episode, file) : null;
  const audio = member && !member.mixed && member.languages.size === 1 ? member : facts;
  const provider = address.returned || address.resolver?.provider;
  // A checked resolver names its own provider. Ignore a different badge
  // only for a measured episode handoff, never for same-file recovery.
  const mislabelled = !!(provider && provider !== "comet" && facts.service && provider !== facts.service);
  if (mislabelled) {
    if (!advance || !address.namedFile || address.hashIndex || (address.resolver && !address.resolver.scope)) return;
    facts.service = undefined;
    if (!cachedForService(row, provider)) facts.tier = "direct";
  }
  return claims && { ...facts, languages:audio.languages, mixed:audio.mixed, ...address, ...claims, ...edition,
    directReference, download, marked:!!marked, mislabelled, codedStore };
}

function episodeLine(line: string) {
  return line.trim().replace(/^(?:\p{Extended_Pictographic}\uFE0F?\s*)+/u, "")
    .replace(/^(?:(?:file|name|episode|folder|title|series|show|tmdb):|www\.\S+\s+-)\s*/i, "")
    .replace(/^file\s+(?=s\d+e\d+\s+\d+(?:[.,]\d+)?\s*[kmgt]i?b$)/i, "");
}


function episodeTeam(file: string) {
  const stem = file.replace(mediaSuffix,"").replace(/(?:\[(?:rartv|eztv(?:\.re)?|tgx)\]| \(\d+\))$/i,"");
  const suffix = /-(?!(?:dl|rip|ray|hdr|sdr|uhd|avc|hevc|av1|atmos|aac|h26[45]|x26[45])$)([a-z0-9][a-z0-9_]{1,39})$/i.exec(stem)
    ?? /(?:[hx]\.?26[45]|hevc|av1) ([a-z][a-z0-9_]{1,39})\)?$/i.exec(stem);
  const prefix = /^\[([a-z0-9][\w-]{1,39})\][ ._-]/i.exec(stem);
  return (suffix ?? prefix)?.[1].toLowerCase();
}

function episodeClaims(row: Stream, episode: Video, file: string, parts: string[], context?: string, title?: string,
  measured = false) {
  let named = namedEpisode(file, episode);
  if (named === null) return;
  if (!named && mediaSuffix.test(file) && !bareEpisode(file)) {
    const heading = /^(.*?)[ ._-]+(?:\d{3,4}p|4k|uhd)(?![a-z0-9])/i.exec(file)?.[1];
    if (heading && context && !sameSeries(seriesName(heading), context) && /\p{L}{2,}[ ._-]+\p{L}{2,}/u.test(heading)) return;
    if (/(?:^|[ ._-])(?:movies?|behind[ ._-]+the[ ._-]+scenes|featurettes?|extras?)(?![a-z0-9])/i.test(file)) return;
  }
  // A resolver may repeat one badge on the whole pack. The lower of
  // the badge and the exact file's height remains the effective floor.
  const fileHeight = measured && named?.seasonal && resolutionOf({ name:file });
  const badge = fileHeight && resolutionOf({ name:row.name });
  const label = badge && fileHeight && Math.min(fileHeight, badge) >= 720 ?
    Math.min(fileHeight, badge) : episodeHeight(row, file);
  const hdts = /(?<![a-z0-9])hd[ ._-]*ts(?![a-z0-9])/i.test(file);
  if (!automaticQualityAllowed(row, named?.explicit && episodeTeam(file) ? episode : undefined) && !(label && label <= 576)) {
    // An existing HDTS edition can continue at the viewer's measured floor.
    // Keep every other quality veto and the viewer's own filters in force.
    const clean = (text?: string) => text?.replace(/(?<![a-z0-9])hd[ ._-]*ts(?![a-z0-9])/gi, " ");
    if (!hdts || !named || !automaticQualityAllowed({ ...row, name:clean(row.name), title:clean(row.title),
        description:clean(row.description), behaviorHints:{ ...row.behaviorHints, filename:clean(row.behaviorHints?.filename) } })) return;
  }
  const team = episodeTeam(file);
  const claims = [row.name, row.title, row.description, ...(row.behaviorHints?.filename?.split("/") ?? []), ...parts];
  for (const [index, field] of claims.entries()) for (const line of field?.split(/[\r\n]|\s+\/\s+/) ?? []) {
    const height = resolutionOf({ name: line });
    if (height && label && pictureClass(height) < pictureClass(label)) return;
    for (const match of line.matchAll(/(?<![a-z0-9])(\d{3,4})[pi](?![a-z0-9])/ig)) {
      if (label && +match[1] >= 240 && pictureClass(+match[1]) < pictureClass(label)) return;
    }
    if (line === file) continue;
    const text = episodeLine(line);
    if (text === file) continue;
    if (named && mediaSuffix.test(file) && text.endsWith(file)) {
      const prefix = text.slice(0, -file.length);
      if (chapterClaims(prefix).explicit || /\.(?:mkv|mp4|webm|m4v|avi|mov)\b/i.test(prefix) ||
          /^(?:trailer|preview|samples?|extras?|bonus)$/i.test(seriesName(prefix))) return;
      // The original line still supplies season, technical and audio facts.
      continue;
    }
    const reversed = /^(s\d+e\d+)\s*•\s*(\p{L}+(?:\.\p{L}+)+)$/iu.exec(text);
    const claim = namedEpisode(reversed ? reversed[2] + " " + reversed[1] : text, episode, named?.series ?? context ?? "");
    if (claim === null || (claim && named && !sameNumbering(claim, named))) return;
    if (claim && named && !sameSeries(claim.series, named.series)) {
      if (!claim.explicit || mediaSuffix.test(text)) return;
      const catalogue = title && claim.series.replace(/ (?:19|20)\d\d$/, "") === title.replace(/ (?:19|20)\d\d$/, "");
      const subtitle = seriesName(episode.title || episode.name || "");
      const labelled = subtitle && (claim.series === subtitle || claim.series === named.series + " " + subtitle);
      // Only a numbered display line above an independently proven file
      // may vary. A filename, explicit path or second file is still binding.
      const display = !reversed && named.explicit && !!team && mediaSuffix.test(file) && index < 3 &&
        /\s/.test(line) &&
        !/\p{L}[._]\p{L}+|\p{L}[._]s\d+e\d+/iu.test(text) &&
        !/^\s*(?:file|folder)\s*:|[\\/]|\.(?:mkv|mp4|mov|webm|m4v|avi|ts|m2ts|wmv|flv)(?![a-z0-9])/i.test(line.replace(/([kmgt]i?b)\/s\b/ig,"$1"));
      if (!catalogue && !labelled && !display) return;
    }
    named ??= claim;
  }
  const processing = /(?<![a-z0-9])(?<!not[ ._-])(?<!non[ ._-])(?:re[ ._-]?graded?|(?:ai[ ._-]?)?upscaled?|ai[ ._-]?enhanced?)(?![a-z0-9])/i
    .exec(named?.cut ?? file)?.[0].toLowerCase().replace(/[ ._-]/g,"");
  return { named, label, hdts, processing, team };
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

function peerMember(row: Stream, episode: Video, path?: string, title?: string | EpisodeHeadings, incoming = false) {
  if (!isTorrent(row) || row.ytId || row.externalUrl || typeof row.infoHash !== "string" ||
      !/^[0-9a-f]{40}$/i.test(row.infoHash) || !Number.isSafeInteger(row.fileIdx) || row.fileIdx! < 0) return;
  const location = path ?? row.behaviorHints?.filename ?? "";
  const file = location.slice(location.lastIndexOf("/") + 1);
  const edition = seriesEdition(row, episode, file, location, incoming, title);
  if (edition === null) return;
  const parts = memberPath(location, file, episode).split("/").slice(-2);
  row = episodeListing(row, episode, file);
  const actual = path ? { ...row, behaviorHints:{ ...row.behaviorHints, filename:file } } : row;
  const claims = episodeClaims(actual, episode, file, parts);
  const facts = claims && episodeFileFacts(row, episode, parts.join("/"), edition.edition.catalogue);
  if (!facts) return;
  // The checked file can contradict an optimistic listing. Its grade and
  // explicit language stand on their own, even beside an English badge.
  const verified = path && episodeFileFacts({ behaviorHints:{ filename:file } }, episode, parts.join("/"));
  if (path && !verified) return;
  const audio = verified && (verified.languages.size || verified.mixed) ? verified : facts;
  const grade = releaseClassScore({name:file}) || releaseClassScore(actual);
  return { ...claims, ...audio, grade, file, ...edition };
}

/** Only the native shell can witness a peer file. The first pass selects an
 * index. Recheck the returned path before the shell is allowed to play it. */
export function peerEpisodeSource(groups: readonly StreamGroup[], stream: Stream, path: string, preference: string,
  from: Video, next: Video, action: "next" | "drawer", allowDifferent = true, carried?: string, title?: string): WatchedSource | null {
  if (!episodeRequest(from, next, action)) return null;
  const context = title && seriesName(title);
  const current = peerMember(stream, from, path, context);
  if (!current || !stream.behaviorHints?.bingeGroup?.trim()) return null;
  const language = (carried || (!current.mixed && current.languages.size === 1 ? [...current.languages][0] : preference))
    .trim().toLowerCase().split(/[-_]/)[0];
  const source = selectedSource(groups, stream, language, { language, tier: "peer" }, current.label ?? undefined);
  if (!source) return null;
  return { ...source, member(row, episode, checkedPath) {
    if (episode !== next || source.sameMedia(row)) return;
    const group = row.behaviorHints?.bingeGroup;
    const changed = group !== source.release;
    if (changed && (row.url || typeof row.infoHash !== "string" || !fileGroup.test(source.release) || !group || !fileGroup.test(group) ||
        source.release.toLowerCase() !== "torrentio|" + stream.infoHash?.toLowerCase() ||
        group.toLowerCase() !== "torrentio|" + row.infoHash?.toLowerCase())) return;
    // Prefer an already playable copy returned by the same installation. A
    // hash by itself is never proof of a service hit and cannot start a job.
    const direct = row.url ? episodeMember(row, next, true, current.named?.series, current.edition) : undefined;
    const candidate = direct ?? peerMember(row, next, checkedPath, current.edition, true);
    if (!candidate || episodeBonus(row, episode, candidate.file) ||
        (candidate.processing && candidate.processing !== current.processing) || !sameNumbering(current.named, candidate.named) ||
        (candidate.hdts && !current.hdts) || (candidate.label && pictureClass(candidate.label) < pictureClass(source.floor)) ||
        (candidate.named && current.named && !sameSeries(candidate.named.series, current.named.series))) return;
    const different = language && !candidate.mixed && candidate.languages.size && !candidate.languages.has(language);
    const grade = "grade" in candidate ? candidate.grade : episodeGrade(row, candidate.file);
    if (grade && grade < current.grade) return;
    // A per-file torrent id may change after a witnessed peer selection.
    // The next indexed file must still carry the identical release.
    if (changed && (!current.named?.cut || !candidate.named?.cut || !grade || grade !== current.grade ||
        !current.team || current.team !== candidate.team || current.label !== candidate.label ||
        audioCut(current.named.cut, current.languages) !== audioCut(candidate.named.cut, candidate.languages))) return;
    const eligible = allowDifferent && candidate.team === current.team && grade >= current.grade;
    if (different && !eligible) return;
    const audio = eligible ? different ? "last" as const : "eligible" as const : undefined;
    const priority = Number(preferredCut(current, candidate)) * 8 + Number(candidate.languages.has(language) && !candidate.mixed) * 4
      - Number(candidate.unusual) * 5 - Number(supplemental(row, candidate.file, episode)) * 16
      + dayPreference(current.named, candidate.named);
    if (direct) {
      if (!direct.publicHost || direct.proxy || direct.delivery || direct.endpoint || direct.download ||
          direct.playlist || direct.marked || !direct.named?.series) return;
      return { priority: priority + 2, route: direct.route, audio };
    }
    // Never silently introduce a tracker absent from the viewer's original selection.
    if (row.sources && (!Array.isArray(row.sources) || row.sources.some(item => typeof item !== "string" ||
        (item !== "dht:" + row.infoHash && !(Array.isArray(stream.sources) && stream.sources.includes(item)))))) return;
    return { priority, route: row.infoHash!.toLowerCase() + "/" + row.fileIdx, audio };
  } };
}

// A source badge or a grade before the resolution is outside the technical
// suffix. Include the verified file even when only the URL supplied its name.
// A format badge can conceal the team. An unchanged technical suffix is
// useful for ordering only and never authorises a new provider or release.
type Edition = Pick<EpisodeMember, "team" | "named">;
function preferredCut(current: Edition, candidate: Edition) {
  return current.team ? candidate.team === current.team :
    !!current.named?.cut && current.named.cut === candidate.named?.cut;
}

// Match only the part after a chapter. A series name can itself be the
// marker, and a real episode can have that exact title in the catalogue.
const bonusMarker = /(?<![\p{L}\p{N}])(?:behind[ ._-]+the[ ._-]+scenes|deleted[ ._-]+scenes?|featurettes?)(?![\p{L}\p{N}])/iu;
function numberedBonus(text: string, episode: Video, headingFor?: string) {
  if (!bonusMarker.test(text)) return false;
  const { match: chapter, explicit } = chapterClaims(text);
  if (!chapter) return false;
  const suffix = text.slice(chapter.index + chapter[0].length);
  const marker = bonusMarker.exec(suffix);
  if (!marker) return false;
  if (headingFor !== undefined) {
    // A provider can list other chapters or mention included extras. Only
    // a title attached directly to this episode describes the selected file.
    if (/[\p{L}\p{N}]/u.test(suffix.slice(0, marker.index))) return false;
    const claim = namedEpisode(text, episode);
    if (claim === null || (!claim && !explicit) || (claim && !claim.local && !claim.absolute)) return false;
    const member = namedEpisode(headingFor, episode);
    if (claim && member && (!sameSeries(claim.series, member.series) || !sameNumbering(claim, member))) return false;
  }
  return ![episode.title, episode.name].some(title => title && seriesName(title).includes(seriesName(marker[0])));
}

/** Watch and labelled picks may have no measured file yet. Keep the original
 * listing intact for an explicit choice in Sources. */
export function episodeBonus(row: Stream, episode: Video, checkedFile?: string) {
  const hint = row.behaviorHints?.filename;
  const path = checkedFile || (typeof hint === "string" && hint) ||
    (row.url && /behind|featurette|deleted/i.test(row.url) && directPath(row)) || "";
  const file = path.slice(path.lastIndexOf("/") + 1);
  if (numberedBonus(file, episode)) return true;
  return [row.name, row.title, row.description].some(text => typeof text === "string" &&
    bonusMarker.test(text) && text.split(/\r?\n/).some((line, index, lines) => {
      // Join only a standalone label directly below its chapter, never a
      // subtitle field, provider note or a label from a different field.
      const label = line.trim();
      const heading = index > 0 && bonusMarker.exec(label)?.[0] === label ? lines[index - 1] + " " + label : line;
      return numberedBonus(episodeLine(heading), episode, file);
    }));
}

function supplemental(row: Stream, file: string, episode: Video) {
  const size = episodeSizeBytes(row);
  const extra = /(?:^|[ ._-])(recap)(?![a-z0-9])/i.exec(file);
  return (size > 0 && size < 128 * 1024 ** 2) ||
    !!(extra && seriesName(extra[1]) !== seriesName(episode.title || episode.name || ""));
}

// Rank descriptions of bonus material only when choosing between viable
// copies. A matching episode title or a hyphenated team is not a clip.
// Keep the stricter transfer and same-file recovery checks independent.
function isEpisodeSupplement(file: string, episode: Video, team?: string) {
  const chapter = chapterClaims(file).match;
  if (!chapter) return false;
  const tailTeam = team ? file.toLowerCase().lastIndexOf("-" + team + ".") : -1;
  const tags = file.slice(chapter.index + chapter[0].length, tailTeam < 0 ? undefined : tailTeam);
  const title = tags.split(/(?<![a-z0-9])(?:\d{3,4}[pi]|[48]k|uhd|web[ ._-]?(?:dl|rip)|blu[ ._-]?ray)(?![a-z0-9])/i, 1)[0];
  const known = episode.title || episode.name;
  const words = seriesName(title).replace(/(?: (?:repack|proper|rerip|internal|hdr(?:10)?|atmos))+$/,"");
  const tail = known && seriesName(known) === words ? tags.slice(title.length) : tags;
  const marker = /(?:^|[ ._[(-])(?:interviews?|inside[ ._-]+the[ ._-]+episode|previously[ ._-]+on|teasers?|promos?|preview|trailers?|sneak[ ._-]+peek|making[ ._-]+of|bloopers?|extras?|bonus)(?![a-z0-9])/ig;
  for (const extra of tail.matchAll(marker)) {
    if (!/(?:subs?|subtitles?|captions?)[ ._:-]*$/i.test(tail.slice(0,extra.index))) return true;
  }
  return false;
}

// Compare only eligible peers of the same quality. Without byte counts a
// translated title like "The Interview" is inconclusive across release teams.
function episodeSupplements(rows: Stream[], watched: WatchedSource, episode: Video) {
  const extras = new Set<Stream>();
  if (rows.length < 2) return extras;
  const full = new Set<string>(), largest = new Map<string, number>();
  const features = rows.map(row => {
    const file = row.behaviorHints?.filename?.split("/").pop() ?? "";
    const team = episodeTeam(file), extra = isEpisodeSupplement(file, episode, team);
    if (team && !extra) full.add(team);
    const size = episodeSizeBytes(row);
    const format = resolutionOf(row) + "/" + releaseClassScore(row);
    if (!extra && size > (largest.get(format) ?? 0)) largest.set(format,size);
    return {row, team, extra, size, format};
  });
  for (const {row, team, extra, size, format} of features) {
    if (!extra) continue;
    const short = watched.watchedSize && size ?
      size * 4 <= watched.watchedSize && size * 4 < (largest.get(format) ?? 0) : team && full.has(team);
    if (short) extras.add(row);
  }
  return extras;
}

function episodeGrade(row: Stream, file: string) {
  return releaseClassScore(row.behaviorHints?.filename ? row : { ...row, behaviorHints: { filename: file } });
}

type EpisodeMember = NonNullable<ReturnType<typeof episodeMember>>;

// A small set of opaque download addresses carries no title of its own. On the
// same listing, require the exact name twice and an independent byte count.
// A later Continue Watching press can use the provider's structured name
// after a size is lost. It cannot override a conflicting URL or title.
export function printedMember(row: Stream, episode: Video | null, path: string, resume = false): boolean {
  const { filename, videoSize } = row.behaviorHints ?? {};
  if (!filename || !isWebReady(row)) return false;
  const hasSize = videoSize !== undefined && Number.isSafeInteger(videoSize) && videoSize > 0;
  if ((!hasSize && (!resume || videoSize !== undefined)) ||
      (!resume && ![row.title, row.description].some(field => typeof field === "string" &&
        field.split(/[\r\n]/).some(line => line.trim() === filename)))) return false;
  const leaf = path.slice(path.lastIndexOf("/") + 1);
  const number = /^stream-s(\d+)e(\d+)$/i.exec(leaf);
  if (number) return !!episode && +number[1] === episode.season && +number[2] === episode.episode;
  return /^(?:[\da-f]{16,64}|\d{1,12}|stream|watch|video|play)(?:\.(?:mp4|m4v|webm|mov|mkv))?$/i.test(leaf) ||
    /^[\da-f]{8}-(?:[\da-f]{4}-){3}[\da-f]{12}$/i.test(leaf) ||
    (/^\/dl\/[\w=-]+$/.test(path) || (/^[\w=-]{16,}$/.test(leaf) && /\d/.test(leaf) && /[a-z]/i.test(leaf))) &&
      !/(?:s\d+e\d+|\d+x\d+|(?:19|20)\d{2}|season|episode|sample|trailer|extras?|bonus|pack|part)/i.test(leaf);
}

/** Before the first picture a release has no measured anchor. An alternate
 *  address must independently name the same installed, numbered member. */
export function openingEpisodeCopies(stream: Stream, episode: Video, title: string, language: string, allowDifferent: boolean) {
  const series = seriesName(title);
  const first = episodeMember(stream, episode, false, series, series, false, true);
  if (!first?.named?.seasonal || !first.named.explicit || !first.label ||
      !sameSeries(first.named.series, series) || !(first.namedFile || printedMember(stream, episode, first.path)) ||
      first.download || first.playlist ||
      episodeBonus(stream, episode, first.file)) return;
  const grade = episodeGrade(stream, first.file);
  return { member(row: Stream, requested: Video) {
    const copy = requested === episode && episodeMember(row, episode, true, series, first.edition, false, true);
    if (!copy || !(copy.namedFile || printedMember(row, episode, copy.path)) ||
        ((!first.namedFile || !copy.namedFile) && first.file !== copy.file) ||
        !copy.named?.seasonal || !copy.named.explicit || !grade ||
        copy.team !== first.team || (!first.team && first.file !== copy.file) ||
        copy.label !== first.label || copy.named.series !== first.named?.series ||
        copy.origin !== first.origin || copy.service !== first.service || copy.tier !== first.tier ||
        copy.delivery !== first.delivery || copy.download || copy.playlist || episodeBonus(row, episode, copy.file) ||
        episodeGrade(row, copy.file) !== grade || !sameDelivery(first, copy, true, grade, grade)) return;
    const different = language && !copy.mixed && copy.languages.size && !copy.languages.has(language);
    if (different && !allowDifferent) return;
    return { audio: allowDifferent ? different ? "last" as const : "eligible" as const : undefined };
  } };
}
// A provider can assign each numbered file its own upload ID without
// identifying a team or codec. Bind both the file and the surrounding
// route to that reply. Only the matching upload ID may rotate.
function uploadRoute(member: EpisodeMember, group: string) {
  if (!member.named?.explicit || !member.namedFile || bareEpisode(member.file) || !member.publicHost ||
      !member.service || member.tier !== "cached" || member.delivery || member.endpoint || member.proxy ||
      member.headers || member.marked || member.download || member.hashIndex ||
      !releaseClassScore({ name: member.file }) || resolutionOf({ name: member.file }) !== member.label) return;
  const directory = member.path.slice(0, -member.file.length);
  const id = group.split("|").find(tag => uploadId.test(tag));
  if (!id) return;
  if (directory.includes("/" + id + "/")) return directory.replace("/" + id + "/", "/{upload}/");
  if (!actionPath.test(directory) && !directory.split("/").some(part => uploadId.test(part))) {
    const chapter = member.named.episode.episode;
    return directory.replace(/\/(\d+)\/$/, (suffix, number) => +number === chapter ? "/{episode}/" : suffix);
  }
}

function uploadCut(member: EpisodeMember) {
  const cut = member.named?.cut ?? "";
  // Only a label separated from the preceding tag by space, dot or
  // underscore can vary. Keep the dash and the team that follows it.
  return cut.replace(/[ ._]([a-z]{2,12})(?=[ ._-])/g, (match, tag) => {
    const code = episodeGroupLanguage(tag);
    return (code ? member.languages.has(code) : code === "" && member.mixed) ? "" : match;
  });
}

// Do not use the audio label as an edition identifier. Keep video format,
// release credit and cut intact even if the provider changes its captions.
function uploadForm(file: string) {
  const tags = file.toLowerCase().match(/(?<![a-z])(?:hevc|av1|avc|[hx][ ._]?26[45]|hdr(?:10(?:plus|\+)?)?|dv|dovi|dolby[ ._-]?vision|hlg|sdr|(?:8|10|12)[ ._-]?bit|extended|uncut|unrated|uncensored|directors?|theatrical|remaster(?:ed)?|imax|commentary)(?![a-z])/g) ?? [];
  const canon = tags.map(tag => {
    if (/^(?:avc|[hx][ ._]?264)$/.test(tag)) return "h264";
    if (/^(?:hevc|[hx][ ._]?265)$/.test(tag)) return "h265";
    return tag.replace(/[ ._-]/g, "");
  });
  const unique = [...new Set(canon)].sort();
  return { format: unique.filter(tag => !/^(?:8|10)bit$/.test(tag)).join(),
    depth: unique.filter(tag => tag.endsWith("bit")).join() };
}

function sameNamedUpload(a: EpisodeMember, b: EpisodeMember) {
  return !!a.team && a.team === b.team && a.namedFile && b.namedFile && a.named?.explicit && b.named?.explicit &&
    a.named.series === b.named.series && !!a.label && a.label === b.label &&
    a.origin === b.origin && a.tier === b.tier && a.service === b.service && a.delivery === b.delivery &&
    !a.marked && !b.marked && !a.download && !b.download &&
    !!releaseClassScore({ name:a.file }) && releaseClassScore({ name:a.file }) === releaseClassScore({ name:b.file }) &&
    a.file.split(".").pop()?.toLowerCase() === b.file.split(".").pop()?.toLowerCase() &&
    sourceTypeOf({ name:a.file }) === sourceTypeOf({ name:b.file }) && sameUploadForm(a.file, b.file);
}

// A missing bit-depth badge can coexist with an explicit 8 or 10 bit
// declaration. Two conflicting badges still describe different encodes.
function sameUploadForm(a: string, b: string) {
  const before = uploadForm(a), after = uploadForm(b);
  return before.format === after.format && (before.depth === after.depth ||
    (!before.depth && /^(?:8|10)bit$/.test(after.depth)) || (!after.depth && /^(?:8|10)bit$/.test(before.depth)));
}

// Some providers assign a new group to every upload, including simple
// filenames without a team or a technical suffix. This is weaker evidence
// than a known release. Keep it within the same provider and audio style.
function sameUploadStyle(a: EpisodeMember, b: EpisodeMember) {
  if (!a.named || !b.named || !a.namedFile || !b.namedFile || !a.publicHost || !b.publicHost ||
      a.named.series !== b.named.series || !a.label || a.label !== b.label || a.service !== b.service ||
      a.tier !== b.tier || a.origin !== b.origin || a.team !== b.team || a.mixed !== b.mixed ||
      a.proxy || a.endpoint || a.headers || a.marked || b.marked || a.hashIndex || b.hashIndex ||
      a.languages.size !== b.languages.size || [...a.languages].some(code => !b.languages.has(code))) return false;
  if (a.team && !/^\[[^\]]+\]/.test(a.file)) return false;
  if (!a.service && !a.delivery && a.path.slice(0,-a.file.length) !== b.path.slice(0,-b.file.length)) return false;
  const style = (m: EpisodeMember) => {
    const { match, explicit, dashed } = chapterClaims(m.file);
    if (!match || (!explicit && !dashed)) return;
    const technical = /(?:^|[ ._[(])(?:\d{3,4}[pi]|web[ ._-]?(?:dl|rip)|blu[ ._-]?ray|hevc|avc|[hx]\.?26[45]|av1|aac|ddp?)(?![a-z])/i;
    const tail = m.file.slice(match[0].length).toLowerCase();
    const start = tail.search(technical);
    return (dashed ? "dash" : explicit?.[3] ? "cross" : "episode") +
      (start >= 0 ? tail.slice(start) : tail.slice(tail.lastIndexOf(".")));
  };
  const before = style(a);
  return before !== undefined && before === style(b);
}

// A projected list may hide a duplicate or an ambiguous owner. Check the
// original reply before allowing a new route to a separately numbered file.
function uniqueReply(groups: readonly StreamGroup[] | undefined, source: WatchedSource) {
  const owner = groups?.filter(group => source.installedAt(group.transportUrl));
  if (!groups || owner?.length !== 1 || owner[0].incompleteIdentity) return () => false;
  const unique = uniqueFiles(groups, true), listed = new Set(owner[0].streams);
  return (row: Stream) => listed.has(row) && unique(row);
}

// Only a complete episode name on an ordinary media URL or the provider's
// playback route can stand in for an absent group. A provider proxy may
// retain the original delivery only. Never add a new proxy or a peer job.
function namedDelivery(row: Stream, member: EpisodeMember, existingProxy = false, alternate?: Video, counted = false) {
  // A known provider slot can carry the file name in its structured hint.
  // A different release still needs the exact episode and its own route.
  const measured = counted && member.tier === "cached" && !!member.service &&
    !member.delivery && !member.endpoint && !member.headers &&
    cachedForService(row, member.service) && episodeSizeBytes(row) > 0;
  const slot = measured && /^\/play\/\d{1,20}$/.test(member.path);
  const running = slot || (measured && member.namedFile);
  const identified = member.namedFile || slot || (alternate && ((member.opaqueLeaf && member.tier === "cached") ||
    printedMember(row, alternate, member.path, true)));
  if (!identified || !member.named || (!running && !member.named.explicit) || !member.publicHost || !member.team || !member.label ||
      member.headers || member.proxy || member.endpoint || member.returned || member.playlist || member.hashIndex ||
      member.marked || member.download || member.hdts || !row.url || row.infoHash !== undefined || row.fileIdx !== undefined) return false;
  const coordinate = chapterClaims(member.file).explicit;
  if (!running && (!coordinate?.[1] || !(coordinate[2] || coordinate[3]))) return false;
  const url = new URL(row.url);
  if (url.port || url.href !== row.url || /%(?:25|5c|23|3f)/i.test(url.pathname) || (!member.linked && /%2f/i.test(url.pathname)) ||
      !matchesFileQuery(url, member.named.episode, "signed")) return false;
  const { videoHash, videoSize } = row.behaviorHints ?? {};
  if ((videoSize !== undefined && (!Number.isSafeInteger(videoSize) || videoSize <= 0)) ||
      (videoHash !== undefined && (typeof videoHash !== "string" || !/^(?!0+$)[a-f0-9]{16}$/i.test(videoHash)))) return false;
  if (existingProxy) return /^\/api\/v1\/proxy\/[eu]\.[\w-]+={0,2}\.[\w-]+={0,2}\/[^/]+$/.test(member.path);
  return !!slot || member.linked || (member.delivery ? member.path.startsWith("/api/v1/debrid/playback/") : !actionPath.test(member.path));
}

// Count only generic instant marks or marks for the actual destination.
// The original fields already passed the checks for pending jobs and peers.
const cacheService = "(?:rd|ad|pm|tb|dl|oc|ed|st|db|pp|putio|real[ ._-]?debrid|all[ ._-]?debrid|tor[ ._-]?box|premiumize|debrid[ ._-]?link)";
const serviceBadge = new RegExp("\\[("+cacheService+")(?:[+⚡])?\\]|\\(instant\\s+("+cacheService+")\\)|" +
  "\\b("+cacheService+")[ \\t]*⚡|⚡[ \\t]*("+cacheService+")\\b","giu");
function cachedForService(row: Stream, service?: string | null) {
  if (!service) return linkAvailability(row) === "Instant per add-on";
  const clean = (field?: string) => field?.replace(/\uFE0F/g,"").replace(serviceBadge, (badge, tag, instant, before, after) => {
    const code = (tag || instant || before || after).toLowerCase().replace(/[ ._-]/g,"");
    return (resolverServices.get(code) ?? code) === service ? badge : " ";
  });
  return linkAvailability({ ...row, name:clean(row.name), title:clean(row.title), description:clean(row.description),
    behaviorHints:{ ...row.behaviorHints, filename:clean(row.behaviorHints?.filename) } }) === "Instant per add-on";
}

// A fully named new member may have another team or source grade. Bind
// the fallback to the measured installation, account, provider and route.
// The resolver's catalogue selectors have already passed episodeAddress.
function alternateRoute(row: Stream, member: EpisodeMember) {
  if (!member.namedFile || !member.publicHost || member.headers || member.proxy || member.endpoint ||
      member.marked || member.download || member.hdts || member.playlist || member.hashIndex || member.mislabelled ||
      !row.url || row.infoHash !== undefined || row.fileIdx !== undefined || row.behaviorHints?.filename !== member.file ||
      !member.label || (resolutionOf({ name:member.file }) ?? 0) < member.label || !episodeSizeBytes(row)) return;
  const url = new URL(row.url);
  if (url.port || url.search || url.href !== row.url || /%(?:25|2f|5c|23|3f)/i.test(url.pathname)) return;
  const directory = member.path.slice(0, -member.file.length);
  if (!actionPath.test(directory)) return directory;
  if (member.tier !== "cached" || !cachedForService(row, member.service)) return;
  const match = /^(\/resolve\/(?:torbox|realdebrid)\/[\w.=-]+\/)[a-f0-9]{40}\/(?:null|\d+)\/\d+\/$/i.exec(directory) ??
    /^(\/[\w.=-]+\/playback\/)[a-f0-9]{40}\/\d+\/\d+\/\d+\/\d+\/$/i.exec(directory) ??
    /^(\/streaming_provider\/[\w.=-]+\/playback\/(?:torbox|realdebrid)\/)[a-f0-9]{40}\/\d+\/\d+\/$/i.exec(directory) ??
    /^(\/stremio\/torz\/[\w.=-]+\/_\/strem\/tt\d+):\d+:\d+\/(tb|rd)\/[a-f0-9]{40}\/\d+\/$/i.exec(directory) ??
    /^(\/api\/v1\/debrid\/playback\/)[a-f0-9]{40}\/[a-f0-9]{40}\/$/i.exec(directory) ??
    /^(\/play\/)[a-f0-9]{40}\/$/i.exec(directory);
  return match && match[1] + (match[2] ?? "");
}

// Which add-on inside an installation resolves this link.
const upstream = (m: EpisodeMember) => m.returned === "comet" ? "comet" :
  /^\/(resolve|streaming_provider|stremio\/(?:torz|store)|v0\/store\/link)\//i.exec(m.path)?.[1].toLowerCase();

// Torrentio and Torz can expose the same file through different links.
function selectedSlot(m: EpisodeMember) {
  if (m.storeItem) return "store:" + m.storeItem;
  if (!m.resolver && !m.path.startsWith("/stremio/torz/")) return;
  const file = /\/([a-f0-9]{40})\/(?:(?:null|\d+)\/)?(\d+)\/[^/]+$/i.exec(m.path);
  return file && file[1].toLowerCase() + "/" + Number(file[2]);
}

function checkedUpstream(m: EpisodeMember) {
  if (m.returned === "comet" || m.resolver?.scope) return true;
  if (!m.namedLink || !m.service) return false;
  const directory = m.path.slice(0, -m.file.length);
  const torz = /^\/stremio\/torz\/[\w.=-]+\/_\/strem\/tt\d+:\d+:\d+\/(rd|tb|ad|pm|dl)\/[a-f0-9]{40}\/\d+\/$/i.exec(directory);
  if (m.storeItem) return true;
  if (/^\/(?:stremio\/store\/[\w.=-]+\/_\/strem|v0\/store\/link\/[\w.=-]+)\/$/i.test(directory)) return true;
  const fusion = /^\/streaming_provider\/[\w.=-]+\/playback\/([\w-]+)\/[a-f0-9]{40}\/\d+\/\d+\/$/i.exec(directory);
  return torz?.[1].toLowerCase() === m.service || (!!fusion && resolverServices.get(fusion[1].toLowerCase()) === m.service);
}

// A measured installation may change its media host. Keep resolver
// accounts and services bound, and never move a forwarding endpoint.
function sameDownloadRoute(first: Stream, a: EpisodeMember, row: Stream, b: EpisodeMember) {
  if (!a.namedFile || !b.namedFile || a.playlist || b.playlist || a.mislabelled || b.mislabelled ||
      [a,b].some(m => /^\/api\/v1\/proxy\//i.test(m.path)) ||
      a.returned !== b.returned || a.service !== b.service || a.tier !== b.tier ||
      a.resolver?.provider !== b.resolver?.provider) return false;
  const directory = (m: EpisodeMember) => m.path.slice(0, -m.file.length);
  const direct = (m: EpisodeMember) => !m.resolver && !m.returned &&
    ((!m.delivery && !actionPath.test(directory(m))) || m.path.startsWith("/api/v1/debrid/playback/"));
  if (direct(a) && direct(b)) return !a.delivery || !b.delivery || directory(a) !== directory(b);
  const scope = alternateRoute(first, a);
  return !!scope && directory(a) !== directory(b) && scope === alternateRoute(row, b);
}

// Badge variation cannot authorize a different endpoint or a peer job.
function sameServiceRoute(row: Stream, a: EpisodeMember, b: EpisodeMember, grade: number, nextGrade: number) {
  if (!a.mislabelled && !b.mislabelled && a.service === b.service && a.tier === b.tier &&
      a.resolver?.provider === b.resolver?.provider) return false;
  if (row.infoHash !== undefined || row.fileIdx !== undefined || peerOffer(row) || directDownload(row)) return false;
  if (a.resolver || b.resolver) {
    // An unchanged service may lose its badge. A provider switch needs
    // positive availability on the target, never just a Web link.
    if (!a.resolver?.scope || !b.resolver?.scope ||
        (a.resolver.selector && a.resolver.selector === b.resolver.selector)) return false;
    // Each service has its own key in the link. Only the same service keeps it.
    if (a.resolver.provider === b.resolver.provider && a.resolver.scope !== b.resolver.scope) return false;
    const changed = a.resolver.provider !== b.resolver.provider || (a.service && b.service && a.service !== b.service);
    if (changed && (b.tier !== "cached" || !cachedForService(row, b.resolver.provider))) return false;
  } else if (!a.delivery && !a.returned && (actionPath.test(a.path) || actionPath.test(b.path))) return false;
  return !!a.team && a.team === b.team && a.namedFile && b.namedFile && a.named?.seasonal && b.named?.seasonal &&
    a.named.series === b.named.series && !!a.label && a.label === b.label && nextGrade >= grade &&
    a.origin === b.origin && a.publicHost && b.publicHost && a.delivery === b.delivery && a.returned === b.returned &&
    !a.playlist && !b.playlist && !a.endpoint && !b.endpoint && !a.headers && !b.headers && !a.proxy && !b.proxy &&
    !a.download && !b.download && !a.marked && !b.marked;
}

function sameDelivery(a: EpisodeMember, b: EpisodeMember, fixed: boolean, grade: number, nextGrade: number,
  verifiedRoute = false, sameStore = false, handoff = false) {
  if (a.codedStore !== b.codedStore || a.proxy !== b.proxy || a.endpoint !== b.endpoint || a.headers !== b.headers ||
      (a.origin !== b.origin && !!a.headers) ||
      (b.processing && b.processing !== a.processing)) return false;
  if ((a.namedTorbox || b.namedTorbox) && /^\/resolve\//i.test(a.path) && /^\/resolve\//i.test(b.path)) {
    const first = a.path.split("/", 5), next = b.path.split("/", 5);
    if (!a.namedTorbox || !b.namedTorbox || a.origin !== b.origin || a.team !== b.team || first[3] !== next[3]) return false;
    // For a pack, the numeric index enables selection by the verified inner
    // name. A missing index selects the whole upload, even if its name changes.
    if (a.named?.episode !== b.named?.episode && first[4].toLowerCase() === next[4].toLowerCase() &&
        (!a.indexedTorbox || !b.indexedTorbox)) return false;
  }
  const provider = (m: EpisodeMember) => !!m.delivery && /^\/api\/v1\/(?:proxy|debrid\/playback)\//.test(m.path);
  if ((a.rendition || b.rendition) && (!fixed || !a.team || a.team !== b.team || !grade || grade !== nextGrade ||
      a.service !== b.service || a.tier !== b.tier || a.origin !== b.origin)) return false;
  const sameRoute = a.delivery === b.delivery && a.playlist === b.playlist && a.returned === b.returned;
  const selected = selectedSlot(a);
  if (selected && a.named?.episode.id !== b.named?.episode.id && selected === selectedSlot(b)) return false;
  if (upstream(a) && upstream(b) && upstream(a) !== upstream(b)) {
    // Even a repair of the current episode on its own host must verify both routes.
    return handoff && fixed && checkedUpstream(a) && checkedUpstream(b) && a.publicHost && b.publicHost &&
      a.namedFile && b.namedFile && !!a.service && a.service === b.service && a.tier === "cached" && b.tier === "cached" &&
      !a.mislabelled && !b.mislabelled && a.team === b.team && a.label === b.label && grade === nextGrade &&
      !!a.named && !!b.named && a.named.explicit === b.named.explicit && a.named.series === b.named.series &&
      !a.proxy && !a.endpoint && !a.headers && !a.playlist && !b.playlist && !a.download && !b.download && !a.marked && !b.marked;
  }
  if (a.resolver?.scope && b.resolver && a.resolver.scope !== b.resolver.scope &&
      (a.resolver.provider === b.resolver.provider || !handoff)) return false;
  if (a.mislabelled || b.mislabelled ||
      (a.resolver && b.resolver && a.resolver.provider !== b.resolver.provider)) return verifiedRoute;
  if (a.service !== b.service || a.tier !== b.tier) {
    if (verifiedRoute) return true;
    if (a.resolver || b.resolver) return false;
    // Preserve the existing direct-copy order and a formatter badge
    // appearing on the same add-on route. Neither can prove a transfer.
    if (!sameRoute || a.returned || a.namedTorbox || b.namedTorbox) return false;
    if (!a.delivery) return !actionPath.test(a.path) && !actionPath.test(b.path);
    return provider(a) && provider(b) && !(a.service && b.service && a.service !== b.service);
  }
  if (sameRoute) return true;
  if (sameStore && fixed && grade === nextGrade && a.team && b.team &&
      a.label && a.label === b.label && a.named && b.named && a.named.explicit === b.named.explicit) return true;
  if (fixed && a.linked && b.linked && a.team && a.team === b.team && a.label && a.label === b.label &&
      grade && grade === nextGrade && a.named?.series === b.named?.series && a.returned === b.returned) return true;
  // A provider can offer the identical release on its own proxy, playback
  // route or a direct CDN. Only the returned URL is ever used. Keep custom
  // endpoints, forwarding, credentials and different service origins bound.
  if (!fixed || !a.publicHost || !b.publicHost || !a.team || a.team !== b.team || !a.named || !b.named ||
      !grade || grade !== nextGrade ||
      a.proxy || a.endpoint || a.headers || a.hashIndex || b.hashIndex || a.download || b.download) return false;
  const plain = (m: EpisodeMember) => !m.delivery && (m.namedFile || m.playlist) && !actionPath.test(m.path);
  if (a.playlist !== b.playlist) return plain(a) && plain(b);
  if (provider(a) && provider(b)) return a.origin === b.origin;
  if (a.returned || b.returned) {
    if (!a.label || a.label !== b.label || !a.named.explicit || !b.named.explicit) return false;
    // An add-on's own playback route may yield its checked provider
    // address. A generic worker cannot stand in for that provider.
    return (a.returned && provider(b)) || (b.returned && provider(a)) ||
      (!!a.returned && a.returned === b.returned);
  }
  const supplied = (m: EpisodeMember) => plain(m) || m.linked || !m.delivery && m.namedFile &&
    /^\/(?:resolve\/[\w-]+\/(?:[\w.=-]+\/)*[0-9a-f]{40}\/(?:null|\d+)\/\d+|nzb\/play\/[\w.=-]+)\/[^/]+$/i.test(m.path);
  return (provider(a) && supplied(b)) || (provider(b) && supplied(a));
}

/** A measured picture belongs to one installation. The add-on answers for the
 * exact requested episode. Unknown metadata cannot undo that evidence. */
export function episodeSource(groups: readonly StreamGroup[], stream: Stream, preference: string, from: Video, next: Video,
  frame: { width: number; height: number; language: string; hls?: boolean } | null, previous: WatchedSource | null,
  action: "next" | "drawer" | "retry" = "next", title?: string, seriesId?: string, allowDifferent = true,
  labelledOnly = false, child = false): WatchedSource | null {
  if (!episodeRequest(from, next, action)) return null;
  // An explicit move during opening can carry the last measured floor through
  // its verified successor. The new file has no picture to report yet.
  let carried = false;
  if (!frame) {
    if (!previous?.height || !groups.some(group => previous.installedAt(group.transportUrl) && group.streams.includes(stream))) return null;
    if (!previous.member?.(stream, from)) {
      if (action === "retry" || !previous.member?.(stream, from, undefined, "advance")) return null;
      carried = true;
    }
  }
  const context = title && seriesName(title);
  const advance = !!frame && !!context && action !== "retry";
  const repeated = advance || carried ? episodeCopies(groups, from).get(stream.url ?? "") : undefined;
  if (repeated === null) return null;
  const counted = advance && context ? countedEpisodes(stream, from, next, context, seriesId) : undefined;
  const measured = advance && !child && !labelledOnly;
  const plain = episodeMember(stream, from, false, context, context, advance, false, measured ? from : undefined);
  const current = plain ?? (counted && counted.from !== from ? episodeMember(stream, counted.from, false, context, context, advance, false, measured ? from : undefined) : undefined);
  if (!current || (frame && current.playlist !== !!frame.hls) ||
      (current.named?.absolute && seriesId && current.named.absolute !== seriesId)) return null;
  const priorAudio = repeated ?? current;
  const stated = !priorAudio.mixed && priorAudio.languages.size === 1 ? [...priorAudio.languages][0] : "";
  const language = ((frame ? frame.language : previous?.language) || stated || preference).trim().toLowerCase().split(/[-_]/)[0];
  if (labelledOnly && continuityFacts(episodeListing(stream, from), from, "played", "advance")?.language !== language) return null;
  const source = selectedSource(groups, stream, language, { language, tier: current.tier }, frame?.height ?? previous?.height);
  const minimum = frame ? reanchor(source, frame.width, frame.height, previous) :
    source && previous && { ...source, floor: previous.floor, height: previous.height };
  if (!minimum) return null;
  const played = physicalKeys(stream, current.route).filter(key => !key.startsWith("torrentio|"));
  const floor = minimum.floor === 1088 ? 1080 : minimum.floor;
  const namespace = fileNamespace(minimum.release);
  const upload = namespace && uploadRoute(current, minimum.release);
  const namedGroup = !namespace && (advance || carried) && namedUploadId(minimum.release, current.file);
  const grade = episodeGrade(stream, current.file);
  const titleLabel = (file: string, video: Video) => conflictingEpisode(file, video) && !conflictingEpisode(file, video, true);
  const currentTitle = titleLabel(current.file, from);
  const series = current.named?.series ?? context;
  const proven = !!frame && action !== "retry" && !!context && !!current.named && sameSeries(current.named.series, context);
  // A handoff can confirm a rotating upload, never a new delivery route
  // or decoder capability. Those still require a measured picture.
  const verifiedUpload = proven || (carried && !!context && !!current.named && sameSeries(current.named.series, context));
  const named = proven && namedDelivery(stream, current);
  const proxy = proven && !named && namedDelivery(stream, current, true);
  let verifiedSource: boolean | undefined;
  // A refreshed signature on the old path must also disqualify an opaque
  // replayed listing. Verified query selectors have their own media route.
  const previousFiles = new Set(groups.filter(group => minimum.installedAt(group.transportUrl))
    .flatMap(group => group.streams.flatMap(row => physicalKeys(row))));
  const sameMedia = (row: Stream) => minimum.sameMedia(row) || physicalKeys(row).some(key => previousFiles.has(key));
  // Playback asks again for the admitted row's language policy. Keep its
  // evidence local to this handoff and never alter the original listing.
  const copyAudio = new WeakMap<Stream, CopyAudio>();
  return { ...minimum, sameMedia, member(row, episode, _path, use, listing) {
    if (episode !== next) return;
    const tag = row.behaviorHints?.bingeGroup ?? "";
    if (typeof tag !== "string") return;
    const group = use === "advance" && (named || proxy) && !tag.trim() ? "" : tag;
    const sameRelease = !!minimum.release && group === minimum.release;
    const step = use === "advance" && sameRelease && counted ? counted.to(row, !!listing?.only) : next;
    // Prefer ordinary proof for packs and rotating delivery hosts. Keep the
    // release's own step for ranking against competing catalogue labels.
    const offer = plain && step !== next ? episodeMember(row, next, true, series, current.edition, proven, false, measured ? next : undefined) : undefined;
    const ordinary = offer?.named && sameNumbering(current.named, offer.named) ? offer : undefined;
    const checked = ordinary ? next : step;
    if (!checked) return;
    const candidate = ordinary ?? episodeMember(row, checked, true, series, current.edition, proven && use === "advance", false, measured && use === "advance" ? next : undefined);
    if (!candidate) return;
    // A season label or a pack title alone cannot identify the next file.
    if (use === "advance" && counted && sameRelease && checked === next && !chapterClaims(candidate.file).match) return;
    const moved = candidate.origin !== current.origin;
    const differentResolver = !!upstream(current) && !!upstream(candidate) && upstream(current) !== upstream(candidate);
    const handoff = differentResolver ||
      (!!current.resolver?.scope && !!candidate.resolver?.scope && current.resolver.scope !== candidate.resolver.scope &&
        current.resolver.provider !== candidate.resolver.provider);
    const repair = action === "retry" && !moved && differentResolver;
    if (handoff && ((!repair && (!measured || use !== "advance" || !proven)) || !sameRelease ||
        !(verifiedSource ??= uniqueReply(groups, minimum)(stream)))) return;
    // A different team within one pack is a last resort. The complete
    // series must prove both dash numbers, or the new file must state
    // the requested local season and episode. Never infer this from a hash.
    const dashReserve = measured && use === "advance" && proven && allowDifferent && sameRelease &&
      !!current.team && !!candidate.team && current.team !== candidate.team &&
      current.named?.ordinal !== undefined && current.named.ordinal === catalogue.get(from)?.running &&
      candidate.named?.ordinal !== undefined && candidate.named.series === current.named.series &&
      (candidate.named.ordinal === catalogue.get(next)?.running || (candidate.named.seasonal && candidate.named.local)) &&
      !!current.label && current.label === candidate.label && current.tier === "cached" && candidate.tier === "cached" &&
      current.service === candidate.service && current.returned === candidate.returned &&
      [current,candidate].every(m => !m.marked && !m.download && !m.proxy && !m.headers && !m.endpoint && !m.mislabelled &&
        !m.playlist && m.publicHost && resolutionOf({ name:m.file }) === m.label) &&
      !supplemental(row, candidate.file, next) && (verifiedSource ??= uniqueReply(groups, minimum)(stream));
    const pack = dashReserve && !moved && /^(?:torrentio|comet\|(torbox|realdebrid))\|([a-f0-9]{40})$/i.exec(group);
    const samePack = !!pack && [current,candidate].every(m => m.path.split("/")[pack[1] ? 3 : 4] === pack[2]) &&
      (pack[1] ? current.returned === "comet" && current.service === resolverServices.get(pack[1].toLowerCase()) &&
        current.path.split("/")[1] === candidate.path.split("/")[1] :
        !!current.resolver?.provider && current.resolver.provider === current.service && sameDownloadRoute(stream, current, row, candidate));
    // CDN names can change within the same service or installation. Only
    // the returned media is used, never headers or a new proxy destination.
    const sameStore = measured && use === "advance" && sameRelease && current.publicHost && candidate.publicHost &&
      !current.proxy && !current.endpoint && !current.headers && !candidate.proxy && !candidate.endpoint && !candidate.headers &&
      ((candidate.returned === current.returned && (current.returned === "ad" || current.returned === "pm" ||
        (current.returned === "tb" && [current.origin, candidate.origin].every(origin => origin.endsWith(".tb-cdn.io"))))) ||
       [current.origin, candidate.origin].every(origin => /^https:\/\/[a-z0-9-]+\.download\.real-debrid\.com$/.test(origin)) ||
       (moved && proven && !!current.team && (current.team === candidate.team || dashReserve) && current.named?.series === candidate.named?.series &&
        grade === episodeGrade(row, candidate.file) && (allowDifferent || candidate.languages.has(language)) &&
        sameDownloadRoute(stream, current, row, candidate) && (verifiedSource ??= uniqueReply(groups, minimum)(stream))));
    // Ordinary dash names can also carry a resolver account. An equal
    // display name cannot authorize an unrelated endpoint after a host change.
    // The list can still offer a second direct copy under a different badge when
    // both plain files explicitly name the season and episode. sameDelivery checks the paths.
    if (moved && current.service && candidate.service && current.service !== candidate.service &&
        ![current, candidate].every(m => m.named?.explicit && m.named.seasonal && !m.delivery && !m.resolver && !m.returned)) return;
    if (moved && !sameStore && upstream(current) && upstream(current) === upstream(candidate)) return;
    if (checked !== next && (!candidate.publicHost ||
        (!sameStore && (moved || candidate.delivery !== current.delivery)) ||
        candidate.tier !== current.tier || candidate.service !== current.service ||
        candidate.marked || candidate.download || candidate.headers || candidate.endpoint || candidate.proxy ||
        candidate.team !== current.team || minimum.sameMedia(row) ||
        // A pack shares one hash. Keep rejecting repeats of a specific file.
        physicalKeys(row, candidate.route).some(key => !key.startsWith("torrentio|") && previousFiles.has(key)))) return;
    const rotating = (!!namespace && fileNamespace(group) === namespace) ||
      (!!namedGroup && use === "advance" && verifiedUpload && namedGroup === namedUploadId(group, candidate.file) &&
        sameNamedUpload(current,candidate));
    const perFile = !group || !minimum.release || rotating;
    const suffix = !perFile ? languageSuffix(minimum.release, group, current.label, grade) : undefined;
    const changedLanguage = !sameRelease && !!suffix;
    // Only a measured advance can leave the release. A different team must
    // independently prove the requested episode on this same delivery route.
    const alternate = !sameRelease && !perFile && !changedLanguage;
    const countedReturn = !!counted && counted.from !== from && !!candidate.named?.seasonal && candidate.named.explicit &&
      candidate.named.series === context && candidate.tier === "cached" && current.tier === "cached" &&
      !!current.service && !!episodeGrade(row, candidate.file);
    // Per-file tokens must pass the existing namespace and service checks.
    // A matching host and directory cannot turn them into a different release.
    const reserveRoute = alternate && measured && allowDifferent && proven && use === "advance" &&
      !namespace && !namedGroup && !fileNamespace(group) && !namedUploadId(group, candidate.file) &&
      alternateRoute(stream, current);
    const reserve =
      !!candidate.named?.seasonal && candidate.named.explicit && candidate.named.series === context &&
      !!(current.named?.seasonal || (counted && counted.from !== from)) &&
      (isWebReady(row) || (/\.mkv$/i.test(current.file) && /\.mkv$/i.test(candidate.file))) &&
      !!reserveRoute && reserveRoute === alternateRoute(row, candidate);
    if (alternate && (!group.trim() || !proven || use !== "advance" ||
        (!reserve && ((!grade && !countedReturn) || !(named || namedDelivery(stream, current, false, from, countedReturn)) ||
          (!isWebReady(row) && (!countedReturn || isWebReady(stream))))) ||
        current.origin !== candidate.origin || current.delivery !== candidate.delivery ||
        isEpisodeSupplement(candidate.file, next, candidate.team))) return;
    const nextGrade = episodeGrade(row, candidate.file);
    const verifiedRoute = proven && use === "advance" && sameRelease &&
      sameServiceRoute(row, current, candidate, grade, nextGrade);
    // Renewals and retries use the original release and route checks.
    const transfer = use === "advance" && (named || alternate) && !current.mislabelled && !candidate.mislabelled && (alternate || !minimum.release || !group ||
      (sameRelease && current.delivery !== candidate.delivery && current.tier === candidate.tier &&
        current.service === candidate.service)) && (reserve || namedDelivery(row, candidate, false, alternate ? next : undefined, alternate && countedReturn));
    const namedTitle = currentTitle || titleLabel(candidate.file, next);
    if (alternate && !transfer) return;
    if (!reserve && (transfer || namedTitle) && (nextGrade < grade || (releaseClassScore({ name:candidate.file }) || nextGrade) < grade)) return;
    if (transfer) {
      const offered = candidate.named?.series;
      const dated = alternate && offered && series && (offered.replace(/ (?:19|20)\d\d$/, "") === series ||
        series.replace(/ (?:19|20)\d\d$/, "") === offered);
      if ((offered !== series && !dated) || (!alternate && current.team !== candidate.team) ||
          (candidate.label ?? 0) < (current.label ?? 0) ||
          candidate.service !== current.service || candidate.tier !== current.tier ||
          (current.resolver && candidate.resolver && current.resolver.provider !== candidate.resolver.provider) ||
          sourceTypeOf(row) !== sourceTypeOf(stream) || (isWebReady(stream) && !isWebReady(row)) ||
          sameMedia(row) || supplemental(row, candidate.file, next) ||
          !(verifiedSource ??= uniqueReply(groups, minimum)(stream))) return;
    } else if (!sameDelivery(current, candidate, sameRelease, grade, nextGrade, verifiedRoute,
        sameStore && (current.team === candidate.team || dashReserve), handoff)) return;
    if (labelledOnly) {
      // The ordinary labelled rule stays strict for retry and recovery. A
      // measured, named title can also account for its own picture label.
      const title = namedTitle && sameRelease && current.team && current.team === candidate.team &&
        current.tier === candidate.tier && current.service === candidate.service;
      if ((!transfer && !title && !verifiedRoute) || continuityFacts(episodeListing(row, next), next, "incoming", "advance")?.language !== language) return;
    }
    if ((candidate.processing && candidate.processing !== current.processing) ||
        (row.infoHash && !stream.infoHash && !candidate.directReference) || (row.fileIdx !== undefined && !row.infoHash && stream.fileIdx === undefined) ||
        (candidate.download && (!current.download || !sameRelease)) ||
        (candidate.marked && (!current.marked || !sameRelease)) ||
        (candidate.hdts && (!current.hdts || !sameRelease || !candidate.named || !current.named)) ||
        ((candidate.playlist || current.playlist) && !sameRelease) ||
        (current.proxy && (!sameRelease || candidate.origin !== current.origin)) ||
        (!candidate.publicHost && candidate.origin !== current.origin &&
          !(sameRelease && current.publicHttpFile && candidate.publicHttpFile)) ||
        (action !== "retry" && (minimum.sameMedia(row) || physicalKeys(row, candidate.route).some(key => played.includes(key)))) ||
        (candidate.label && pictureClass(candidate.label) < pictureClass(floor)) ||
        (checked === next && !sameNumbering(current.named, candidate.named)) ||
        (candidate.named && series && !sameSeries(candidate.named.series, series))) return;
    // Without a stable group, require the same complete named release from this
    // installation. A bare URL, episode number or quality alone never suffices.
    const sameUpload = rotating && !sameRelease && !!upload && candidate.named?.series === current.named?.series &&
      current.origin === candidate.origin && current.label === candidate.label && candidate.tier === current.tier &&
      upload === uploadRoute(candidate, group) && !sameMedia(row) && uploadCut(current) === uploadCut(candidate);
    const sameStyle = use === "advance" && verifiedUpload && rotating && !sameRelease && !sameMedia(row) &&
      (sameUploadStyle(current,candidate) || (!!grade && sameNamedUpload(current,candidate)));
    const mixedTag = use === "advance" && rotating && !!current.team && !!current.label && current.label === candidate.label;
    if (!transfer && !sameStyle && !sameRelease && (!current.named?.series || !candidate.named || !current.named.cut ||
        (current.named.cut !== candidate.named.cut && !sameUpload && !((changedLanguage || rotating) && candidate.named.cut &&
          audioCut(current.named.cut, current.languages, mixedTag && current.mixed) ===
          audioCut(candidate.named.cut, candidate.languages, mixedTag && candidate.mixed))) ||
        candidate.team !== current.team || current.service !== candidate.service)) return;
    if (!transfer && !sameStyle && !sameRelease && (!current.team || !group || !minimum.release) &&
        (!grade || !current.label || current.label !== candidate.label || current.service !== candidate.service ||
        current.tier !== candidate.tier || current.origin !== candidate.origin ||
        (!current.team && !sameUpload && !/(?:^|[ ._-])(?:[hx][.]?26[45]|hevc|avc|av1)(?![a-z0-9])/i.test(current.named!.cut!)))) return;
    if (!transfer && group !== minimum.release && episodeGrade(row, candidate.file) !== grade) return;
    if (!reserve && (current.delivery || current.endpoint) && episodeGrade(row, candidate.file) < grade &&
        !(measured && step !== next && step?.episode === catalogue.get(next)?.running && current.team && current.team === candidate.team && !nextGrade)) return;
    if (changedLanguage && (current.label !== candidate.label || current.tier !== candidate.tier ||
        current.service !== candidate.service || current.origin !== candidate.origin)) return;
    const sameTeam = !!current.team && candidate.team === current.team;
    if (!alternate && current.team && candidate.team && !sameTeam && ((namespace && !samePack) || !sameRelease || !candidate.named ||
        !candidate.label || episodeGrade(row, candidate.file) < grade ||
        (current.tier === "cached" && candidate.tier !== "cached"))) return;
    // A different main language is a last resort only on this same release.
    // A secondary team, a weaker delivery or a per-file guess has no such right.
    if (listing?.audio) copyAudio.set(row, listing.audio);
    else if (listing) copyAudio.delete(row);
    const tracks = (use === "advance" && copyAudio.get(row)) || candidate;
    const groupLanguage = !tracks.languages.size && suffix?.length === 1 ? suffix[0] : undefined;
    const heard = tracks.languages.has(language) || groupLanguage === language;
    const different = !!language && !tracks.mixed && !!(tracks.languages.size || groupLanguage) && !heard;
    if (alternate && language && tracks.languages.size && !heard &&
        !(reserve && tracks.mixed && tracks.languages.size === 1)) return;
    const unmarkedFile = sameRelease && sameTeam && grade &&
      candidate.publicHost && current.origin === candidate.origin && current.namedFile && candidate.namedFile &&
      !candidate.service && candidate.tier === "direct" && !candidate.proxy && !candidate.delivery &&
      !actionPath.test(candidate.path);
    // If an ungrouped proxy already matched the same route, origin and cut,
    // its one remaining main language may play after all better matches.
    const lastProxy = different && proxy && use === "advance" && (!group || !minimum.release) && sameTeam &&
      current.delivery === candidate.delivery && current.named?.series === candidate.named?.series &&
      namedDelivery(row, candidate, true) && sourceTypeOf(row) === sourceTypeOf(stream) &&
      (releaseClassScore({ name:candidate.file }) || nextGrade) >= grade &&
      !sameMedia(row) && !supplemental(row, candidate.file, next) &&
      (verifiedSource ??= uniqueReply(groups, minimum)(stream));
    const eligible = !alternate && allowDifferent && !!(transfer || lastProxy || sameRelease || changedLanguage ||
      (rotating && sameTeam && grade && current.label === candidate.label)) &&
      (!candidate.team || !current.team || sameTeam) &&
      (unmarkedFile || verifiedRoute || (candidate.service === current.service && candidate.tier === current.tier)) &&
      episodeGrade(row, candidate.file) >= grade;
    if (different && !eligible) return;
    const audio = eligible ? different ? "last" as const : "eligible" as const : undefined;
    const matching = !language ? Number(!tracks.languages.size) :
      heard ? (tracks.mixed ? 2 : 3) : Number(!tracks.languages.size);
    // Keep a compatible short title and likely extras as alternatives, behind
    // the complete edition actually watched. Neither signal alone is a veto.
    const before = current.named?.series, after = candidate.named?.series;
    const short = before && after && before !== after;
    const yearOnly = short && before.replace(/ (?:19|20)\d\d$/, "") === after.replace(/ (?:19|20)\d\d$/, "");
    // Retry can renew an explicitly chosen clip, but a clip can never
    // replace a full episode, even when every other copy is unavailable.
    if (episodeBonus(row, episode, candidate.file) !== (action === "retry" && episodeBonus(stream, from, current.file))) return;
    const supplement = supplemental(row, candidate.file, episode);
    const preferred = sameStyle && !current.team && !sameUpload ? false : sameUpload && !current.team ? current.named?.ending === candidate.named?.ending :
      preferredCut(current, candidate);
    const inferred = next.season! > 1 && candidate.named?.ordinal !== undefined && !candidate.named.seasonal;
    // A watched release using its own count can also contain the
    // catalogue's label for a different chapter. Prefer the proved step.
    const continued = !!step && step !== next && counted?.from !== from && candidate.team === current.team &&
      (!inferred || catalogue.get(next)?.running !== step.episode);
    const service = current.service || current.resolver?.provider;
    const priority = Number(continued) * 64 + Number(preferred) * 64 - Number(inferred) * 32 + Number(!!(sameRelease || changedLanguage)) * 32 +
      Number(action === "retry" && row.url !== stream.url) * 16 + matching * 4 + Number(transfer && current.delivery === candidate.delivery) +
      Number((candidate.service || candidate.resolver?.provider) === service) * (sameTeam && service ? 16 : 2) + Number(candidate.tier === current.tier) -
      Number(candidate.unusual) * 16 - (yearOnly ? 20 : short ? 128 : 0) - (supplement ? 256 : 0) + dayPreference(current.named, candidate.named);
    return { priority, route: candidate.route, opaque: action !== "retry" && !candidate.named && checked === next, transfer: transfer || handoff || lastProxy || checked !== next || !!(moved && sameStore) || dashReserve,
      alternate: alternate || dashReserve, sameTeam: current.team && candidate.team ? sameTeam : undefined, audio };
  } };
}

// Outside the exact file, admit only the ordinary technical badge, an English
// declaration and the listing's size/index line. A second title or service is ambiguous.
function directProvider(row: Stream, file: string, other?: string) {
  const name = (row.name ?? "").replace(/\b[a-z]{2,12}\b/gi, token => /^(english|eng)$/i.test(token) ||
    other && episodeGroupLanguage(token) === other ? "" : token).replace(/\s+/g, " ").trim().toLowerCase();
  const tokens = name.split(" ");
  const service = /^\[(?:rd|ad|pm|tb|dl|oc|ed|st|db|pp|putio)\]$/;
  const badge = /^(?:torrentio|(?:720|1080|1440|2160)p|4k|uhd|web[-.]?dl|bluray|hdr(?:10)?|[xh][.]?264|av1|aac|opus|10bit)$/;
  if (tokens.filter(token => service.test(token)).length > 1 ||
      tokens.some(token => !service.test(token) && !badge.test(token))) return;
  for (const field of [row.title, row.description]) {
    for (const line of field?.split(/[\r\n]/) ?? []) {
      const text = line.trim();
      if (!text || text === file || /^(?:(?:audio|language)\s*[:=]\s*)?(?:english|eng|en)$/i.test(text)) continue;
      if (other && episodeGroupLanguage(text.replace(/^(?:audio|language)\s*[:=]\s*/i, "")) === other) continue;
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
function directMember(row: Stream, episode: Video, use: "played" | "incoming", seriesTitle?: string, allowDifferent = false,
  previousEdition?: EpisodeHeadings) {
  const hints = row.behaviorHints;
  const usenet = isUsenetDirect(row);
  const original = row;
  row = episodeListing(row, episode);
  if (!hints?.bingeGroup || (!usenet && !fileGroup.test(hints.bingeGroup)) || !row.url?.startsWith("https://") ||
      row.infoHash !== undefined || row.fileIdx !== undefined || peerOffer(row) ||
      (usenet && !stableUsenetMember(row)) || score(row) < 0 ||
      linkAvailability(row) !== "Web link" || !matchesDirectFile(row, episode, use, "advance") || !automaticQualityAllowed(row)) return;
  const path = directPath(row);
  if (!path || (!usenet && !/\.(?:mp4|m4v|webm)$/i.test(path)) || /(?:^|\/)(?:redirect|resolve|proxy)(?:[./]|$)/i.test(path)) return;
  const file = hints.filename;
  if (!file || /[\\/\r\n]/.test(file) || file.length > 512 || (use === "incoming" && episodeBonus(original, episode, file)) ||
      (!usenet && !signedMember(row.url, path, file, episode))) return;
  const edition = seriesEdition(original, episode, file, path, use === "incoming", previousEdition ?? (seriesTitle && seriesName(seriesTitle)));
  if (edition === null) return;
  const delivery = episodeDelivery(new URL(row.url), path, path.endsWith("/" + file), file, episode);
  if (!delivery || delivery.opaqueLeaf) return;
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
  // A known alternative still needs an unambiguous main track, the verified
  // show, the same provider and the entire matching technical suffix.
  const other = !audio && allowDifferent && verifiedTitle ? continuityFacts(row, episode, use, "advance")?.language : undefined;
  if (!audio) {
    const member = other && episodeMemberFacts(row, episode, path);
    if (!member || other === "en" || member.tier !== "direct" || member.mixed || !member.languages.has(other)) return;
  }
  const provider = usenet ? "usenet" : directProvider(row, file, other);
  if (!provider) return;
  const cut = audioCut(suffix[0].slice(1).toLowerCase(), new Set([other ?? "en"]));
  return { series: verifiedTitle ? normalize(member[1]) : member[1].toLowerCase(), verifiedTitle, ...edition,
    provider, cut, audio: audio ?? "last" as const, named, delivery: delivery.delivery, origin: new URL(row.url).origin, grade: releaseClassScore(row) };
}

export interface ColdSource {
  minimum: WatchedSource;
  accepts: (row: Stream) => boolean;
  rank: (row: Stream) => number;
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
  const rank = (row: Stream) => {
    if (minimum.sameMedia(row) || physicalKeys(row).some(key => played.includes(key)) ||
        pictureClass(resolutionOf(row)) < pictureClass(minimum.floor)) return 0;
    const sameRelease = row.behaviorHints?.bingeGroup === minimum.release;
    const candidate = directMember(row, next, "incoming", seriesTitle, sameRelease && allowUnknown && current.verifiedTitle, current.edition);
    if (!candidate || candidate.provider !== current.provider || candidate.series !== current.series ||
        candidate.delivery !== current.delivery || (current.provider === "usenet" && !sameRelease) ||
        ((current.named || candidate.named) && (!observed || candidate.origin !== current.origin)) ||
        candidate.cut !== current.cut || (sameRelease ? candidate.grade < current.grade : candidate.grade !== current.grade)) return 0;
    if (candidate.audio === "last") return candidate.origin === current.origin ? 1 : 0;
    return candidate.audio === "declared" ? 3 : observed ? 2 : 0;
  };
  return { minimum: { ...minimum, otherAudio: (row, episode) => episode === next && rank(row) === 1 },
    rank, accepts: row => rank(row) > 0 };
}

export function coldPick(raw: readonly StreamGroup[], filtered: readonly RankedGroup[], cold: ColdSource,
  maxRes: number, sourceOrder: readonly unknown[] | undefined, releases: ReleaseSnapshot, preferKeywords: string): Stream | undefined {
  const installed = filtered.filter(group => cold.minimum.installedAt(group.base));
  if (installed.length !== 1 || raw.some(group => group.incompleteIdentity && cold.minimum.installedAt(group.transportUrl))) return;
  const unique = uniqueFiles(raw);
  const group = installed[0];
  const streams: Stream[] = [];
  let best = 0;
  for (const row of group.streams) {
    if (!unique(row) || releases.verdict(row) === "dead") continue;
    const rank = cold.rank(row);
    if (!rank || rank < best) continue;
    if (rank > best) streams.length = 0;
    streams.push(row);
    best = rank;
  }
  const cap = maxRes > 0 ? Math.max(lines(maxRes), cold.minimum.floor) : 0;
  return pickPreferred([{ ...group, streams }], cap, sourceOrder, releases, preferKeywords);
}
