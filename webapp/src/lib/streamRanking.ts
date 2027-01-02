import { HEIGHT, isHeight, LABELLED_SEEDERS } from "./releaseHeights";
import { hasArchive } from "./archiveSource";
import type { Stream, Video } from "./types";
import type { SourcePreferences } from "./sourcePreferences";
import type { StreamGroup } from "./addon";
import type { Settings, SourceSort, SourceType } from "./settings";
import { torrentsAvailable } from "./desktop";
import { EMPTY_RELEASES, type ReleaseSnapshot } from "./usenetReleaseMemory";

// Ranks loaded streams so the strongest source surfaces first and "Watch" can auto-pick one, and
// groups them per add-on for the source filter + quality picker. A focused port of the Apple app's
// StreamRanking.swift. The dominant signals are resolution, source
// class (remux > bluray > web > ...), HDR/Dolby Vision, audio, file size, and cache/instant markers.
//
// TORRENTS: in a browser there is no streaming server, so a TORRENT (infoHash, no url) stream is NOT
// playable and `isPlayable` accepts only direct/debrid HTTP(S) urls; torrent-only sources are still
// surfaced (see playableState) but greyed out with an explanation, per the README's
// "direct/debrid/HLS-first" contract. Inside the VortX desktop shell the embedded VortX streaming
// server makes torrents playable too, once it is listening (see desktop.ts).
//
// MIN-SAFARI CONSTRAINT (conscious): the codec/quality-marker regexes below use lookbehind assertions
// ((?<![a-z0-9]) word-boundary guards on codec/container/CAM/AV1 tokens). Regex literals are parsed at
// script-parse time and the build target is es2021, so esbuild leaves lookbehind untouched (it cannot
// lower regex assertions). That means this module's minimum runtime is iOS Safari >= 16.4 (RegExp
// lookbehind support). This is the same baseline the CAM/FAKE/AV1 filters already required, so it is
// the effective web floor, not a new constraint. If the support matrix must reach older Safari, these
// guards have to be rewritten to a capture-group boundary-set form ((?:^|[^a-z0-9])(token)(?:[^a-z0-9]|$))
// rather than left as lookbehind.

export interface RankedGroup {
  base: string; // addon transport URL - the grouping key + stable id
  addon: string; // display name
  streams: Stream[];
}

/** A torrent stream: no direct url, but an infoHash a streaming server would be needed to play. */
export function isTorrent(stream: Stream): boolean {
  return !hasArchive(stream) && !stream.url && !!stream.infoHash;
}

/** A playable stream: any direct/debrid HTTP(S) url, plus torrents inside the desktop shell once its
 *  streaming server is up. YouTube-only streams are handled separately. */
export function isPlayable(stream: Stream): boolean {
  if (hasArchive(stream)) return false;
  if (stream.url) return /^https?:\/\//i.test(stream.url);
  return isTorrent(stream) && torrentsAvailable();
}

/** Ranking only reorders playable rows. Counting them needs no scores or release lookups. */
export function countPlayableStreams(groups: readonly StreamGroup[]): number {
  let count = 0;
  for (const group of groups) {
    for (const stream of group.streams) if (isPlayable(stream)) count++;
  }
  return count;
}

/** Whether at least one source exists but none are playable (torrents only) - drives the empty-state
 *  copy that explains the web client needs direct/debrid links. */
export function hasOnlyUnplayable(groups: StreamGroup[]): boolean {
  const all = groups.flatMap((g) => g.streams).filter(s => !hasArchive(s));
  return all.length > 0 && all.every(isTorrent) && !all.some(isPlayable);
}

// ---- Quality text parsing ----------------------------------------------------------------------

interface ReleaseText {
  name?: string;
  title?: string;
  description?: string;
  filename?: string;
  hasLink: boolean;
  hasHash: boolean;
  archive: boolean;
  measures: string;
  instant?: boolean;
  score?: number;
  type?: SourceType;
}

const releasesByRow = new WeakMap<Stream, ReleaseText>();

// A list can ask for the same release during filtering, Watch, sorting and row display.
// Capture only ranking inputs. A changed file or newly resolved link needs fresh facts.
function releaseText(s: Stream): ReleaseText {
  const { name, title, description } = s;
  const filename = s.behaviorHints?.filename;
  const hasLink = !!s.url, hasHash = !!s.infoHash;
  const archive = !hasLink && hasHash && hasArchive(s);
  const old = releasesByRow.get(s);
  if (old && old.name === name && old.title === title && old.description === description &&
    old.filename === filename && old.hasLink === hasLink && old.hasHash === hasHash && old.archive === archive) {
    return old;
  }
  const measures = withoutTemplates(lowerText([name, title, description, filename], "\0"));
  const entry = { name, title, description, filename, hasLink, hasHash, archive,
    measures };
  releasesByRow.set(s, entry);
  return entry;
}

/** Read the same release text for display, ranking, eligibility and the picker.
 *  Real file extensions must survive for the browser's container checks. */
function qualityText(s: Stream): string {
  return measurementText(s).replaceAll("\0", " ");
}

/** The given fields joined and lower-cased, the way qualityText reads a whole stream. */
function lowerText(fields: readonly (string | undefined)[], separator = " "): string {
  return fields
    .filter(Boolean)
    .join(separator)
    .toLowerCase()
    .replace(/\uFE0F/g, ""); // strip the variation selector so an emoji + selector matches the bare glyph
}

function reportedText(s: Stream, separator = " "): string {
  return lowerText([s.name, s.title, s.description, s.behaviorHints?.filename], separator);
}

/** A stream's add-on name, then the rest of its text (title, description, file name), each read as qualityText
 *  reads the whole, so the two joined are qualityText. */
function nameAndRest(s: Stream, clean: (text: string) => string): readonly [string, string] {
  return [clean(withoutTemplates(lowerText([s.name]))),
    withoutTemplates(lowerText([s.title, s.description, s.behaviorHints?.filename], "\0")).split("\0").map(clean).join(" ")];
}

/** A token matched only at delimiter boundaries (no alphanumeric either side). */
function bounded(text: string, pattern: string): boolean {
  return new RegExp(`(?<![a-z0-9])(?:${pattern})(?![a-z0-9])`).test(text);
}

// A line break can wrap one field's measurement. A different field starts a new claim.
function measurementText(s: Stream): string {
  return releaseText(s).measures;
}

const SEEDER_COUNT_RES: readonly RegExp[] = [/👤[:\s]*([0-9]+)/, LABELLED_SEEDERS];
// Seeds without a colon only before a peers or leechers count, so "The Bad Seed 2018" is never 2018 seeders.
const DISPLAY_SEEDERS_RE = /(?<![a-z0-9])seed(?:s|ers)\s+([0-9]{1,7})(?=\s*[|,\/]?\s*(?:peers?|leech(?:ers|es)?)(?![a-z]))/;

/** Explicit numeric resolution wins over marketing tokens (a "UHD.1080p" is a 1080p encode). */
function resolution(t: string): number | null {
  let highest = 0;
  for (const match of t.matchAll(HEIGHT)) {
    if (!isHeight(t, match)) continue;
    const height = Number(match[1]);
    if (height === 2160) return 2160;
    if (height < 480 && match[0] === match[1]) continue;
    highest = Math.max(highest, height);
  }
  return highest || (bounded(t, "4k|uhd") ? 2160 : null);
}

/** A short resolution tag ("4K" / "1080p" / ...), or "Other" when the release names none: an untagged
 *  source is of unknown quality, not the best one, so its row draws no quality pill. A 4K tag, numeric or
 *  not, is only believed when the file is not far too small for 4K (implausibleFor4K), as on the apps. */
export function qualityLabel(s: Stream): string {
  const t = measurementText(s);
  const r = resolution(t);
  if (r === 2160) return implausibleFor4K(t) ? "Other" : "4K";
  return r === null ? "Other" : `${r}p`;
}

const EPISODE_RE = /s\d{1,2}[ ._-]?e\d{1,2}/;

/** A file far too small to be real 4K: under 1800 MB for a film, under 700 MB for an episode (an SxxEyy token,
 *  "season" or "episode"). An unknown size cannot be judged. The apps' implausibleForResolution floors. */
function implausibleFor4K(t: string): boolean {
  return smallerThan(t, 700, 1800);
}

/** The apps' implausibleForResolution: a 4K tag on a file too small for 4K, or a 1080p tag on a file under
 *  150 MB for an episode or 600 MB for a film. 720p and below are never doubted: small files are normal there. */
function implausibleForResolution(t: string, height: number | null): boolean {
  if (height === 2160) return implausibleFor4K(t);
  if (height === 1080) return smallerThan(t, 150, 600);
  return false;
}

/** Whether the stated file size is under the episode or film floor in MB; an unknown size is never doubted. */
function smallerThan(t: string, episodeMB: number, filmMB: number): boolean {
  const mb = (statedSize(t)?.gb ?? 0) * 1024;
  if (!(mb > 0)) return false;
  const isEpisode = EPISODE_RE.test(t) || t.includes("season") || t.includes("episode");
  return mb < (isEpisode ? episodeMB : filmMB);
}

// File sizes, never transfer rates. A grouped number must be read in full.
// Keep the existing GB preference and the GB-only score bonus and default cap.
const FILE_SIZE = /(?<![a-z0-9,+-])(?<!\d[._'’])((?:\d{1,3}(?:\p{Zs}\d{3}){1,2}|\d+)(?:\.\d+)?)\s*([mg])i?b(?![a-z0-9]|\s*\/)/gu;
// A height in “1280 x 720 500 MB” is not the thousands group. Separate
// recognised labels before parsing, retaining the decimal and grouping
// guards for all other numbers. A year or layout needs an actual space.
const NUMERIC_LABEL_BEFORE_SIZE = /(?<![a-z0-9])(?:(?:[xh][._-]?26[45]|av1|\d{3,5}\s*[x×]\s*\d{3,5}[pi]?)(?=[._\p{Zs}]+\d)|(?:(?:19|20)\d\d|[257]\.[01])(?=\p{Zs}+\d))/gu;
function statedSize(text: string, mode: "preferGB" | "onlyGB" | "first" = "preferGB", above = 0) {
  if (!/[mg]i?b/.test(text)) return null;
  const measures = text.replace(NUMERIC_LABEL_BEFORE_SIZE, "|");
  let mb = null;
  for (const match of measures.matchAll(FILE_SIZE)) {
    const isMB = match[2] === "m";
    if (isMB && (mode === "onlyGB" || mb)) continue;
    // Check only the adjacent number, not the whole prefix for every size.
    const before = measures.slice(Math.max(0, match.index - 24), match.index);
    if (/(?<![a-z0-9])\d+\p{Zs}+$/u.test(before) &&
      !/(?<!\d)(?:2160|1440|1080|720|576|540|480)\p{Zs}+$/u.test(before)) continue;
    const amount = Number(match[1].replace(/\p{Zs}/gu, ""));
    const gb = amount / (isMB ? 1024 : 1);
    if (!(gb > above && gb <= SIZE_SORT_CEILING_GB)) continue;
    const base = match[0].endsWith("ib") ? 1024 : 1000;
    const size = { gb, bytes: Math.round(amount * base ** (isMB ? 2 : 3)), label: match[0].toUpperCase().replace("IB", "B") };
    if (!isMB || mode === "first") return size;
    mb ??= size;
  }
  return mb;
}

function sizeGB(t: string): number {
  return statedSize(t, "onlyGB")?.gb ?? 0;
}

/** Whether this stream plays instantly (an explicit add-on cache marker, or a plain url). */
function isCached(s: Stream, text: string): boolean {
  const facts = releaseText(s);
  return facts.instant ??= hasCacheSignal(s, text);
}

function hasCacheSignal(s: Stream, text: string): boolean {
  if (!cacheMarker(text) && (!s.url || s.infoHash)) return false;
  // Positive claims require real release text. An explicit refusal, even in
  // a leaked formatter, must veto the bonus, inferred type and instant pick.
  return !reportsCacheMiss(s, text);
}

export function reportsCacheMiss(s: Stream, text = qualityText(s)): boolean {
  const reported = reportedText(s, "\n");
  return negativeCacheClaim(text) || (reported !== text && negativeCacheClaim(reported));
}

function cacheMarker(text: string): boolean {
  return (
    text.includes("⚡") || // high voltage
    text.includes("+]") ||
    text.includes("instant") ||
    text.includes("cached")
  );
}

// ---- Scoring -----------------------------------------------------------------------------------

/** The apps' fake quality sink: larger than the top source type's weight plus the whole quality spread. */
const IMPLAUSIBLE_SIZE_SINK = 100_000;

/** Base quality score: resolution + source class + HDR + size + audio + cached, best-first. */
export function score(s: Stream): number {
  const facts = releaseText(s);
  if (facts.score !== undefined) return facts.score;
  const measures = facts.measures;
  const t = measures.replaceAll("\0", " ");
  const height = resolution(measures);
  let value = height === 2160 ? 4000 : height ?? 100;
  value += releaseClass(t).points;
  if (isHDRish(t)) value += 80;
  // File size is the strongest objective signal WITHIN a resolution tier (capped so it never lifts a
  // 1080p over a 4K).
  value += Math.min(Math.round(sizeGB(measures) * 6), 600);
  if (affirmed(t, ATMOS_RE) || t.includes("truehd") || t.includes("true-hd")) value += 70;
  else if (t.includes("dts-hd") || t.includes("dts hd") || t.includes("dts-ma")) value += 50;
  else if (t.includes("dts")) value += 20;
  // Cached/instant dominates within its tier.
  if (isCached(s, t)) value += 8000;
  // A file far too small for the resolution it states sinks below every real source, whatever its type, as on
  // the apps, so Watch never picks a doubted 4K file over a real 1080p one.
  if (implausibleForResolution(measures, height)) value -= IMPLAUSIBLE_SIZE_SINK;
  facts.score = value;
  return value;
}

// ---- Source type (the saved source-type order) --------------------------------------------------

const SOURCE_TYPES: readonly SourceType[] = ["debrid", "usenet", "torrent", "direct"];
const DEBRID_CODES = "rd|ad|pm|tb|dl|oc|ed|st|db|pp";
const DEBRID_TAG_RE = new RegExp(`\\[(${DEBRID_CODES}|putio)([+⚡⏳⬇🔄]|\\s+download|\\s+[cu])?\\]`, "u");
const DEBRID_CODE_RE = new RegExp(`(?<![a-z0-9])(${DEBRID_CODES})(?![a-z0-9])\\s*[⚡⏳⬇)]`, "u");
const DEBRID_INSTANT_RE = new RegExp(`\\(instant\\s+(${DEBRID_CODES})\\)`, "u");
// Service names in the release text. A word match, not a URL check: "put.io" is a name here.
const DEBRID_SERVICE_NAME_RE = /debrid|premiumize|torbox|offcloud|pikpak|put\.io/;

/** The source type a stream ranks under. The same grammar as the Apple and Android apps
 *  (StreamRanking.sourceType), without their media-server tier, which the web has no source for. */
export function sourceTypeOf(s: Stream): SourceType {
  const facts = releaseText(s);
  return facts.type ??= classify(s, qualityText(s));
}

function classify(s: Stream, t: string): SourceType {
  // Usenet first: a debrid service's usenet results carry the same service code.
  if (t.includes("usenet") || t.includes("nzb") || t.includes("easynews") || t.includes("📰")) return "usenet";
  // A torrent a service already resolved to a link keeps its infoHash and gains a url.
  if (s.url && s.infoHash) return "debrid";
  if (DEBRID_TAG_RE.test(t) || DEBRID_CODE_RE.test(t) || DEBRID_INSTANT_RE.test(t)) return "debrid";
  if (DEBRID_SERVICE_NAME_RE.test(t)) return "debrid";
  if (isTorrent(s)) return "torrent";
  // An instant link from a service whose tag is not in the grammar above ranks with debrid.
  if (isCached(s, t)) return "debrid";
  return "direct";
}

// The 20,000-point step between types is larger than the whole quality spread of score() (about 13,100 with
// the cache bonus) plus the Prefer lift, so the saved order always decides first and quality, then the Prefer
// words, rank within a type. A preferred, cached, top quality source never jumps its type.
const TIER_WEIGHTS: readonly number[] = [60_000, 40_000, 20_000, 0];

/** The Prefer words' lift within a type: the Apple and Android rankers' +2,500. It reorders, never hides. */
const PREFER_LIFT = 2_500;

/** The weight of a stream's type under the saved order, highest first. Entries this client does not
 *  know are skipped; a type the order leaves out ranks with the last listed one. No order means no
 *  weighting, so callers without settings keep ranking by quality alone. */
function tierWeight(type: SourceType, sourceOrder?: readonly unknown[]): number {
  if (!Array.isArray(sourceOrder)) return 0;
  const order = sourceOrder.filter((x): x is SourceType => SOURCE_TYPES.includes(x as SourceType));
  if (!order.length) return 0;
  const index = order.indexOf(type);
  return TIER_WEIGHTS[index >= 0 ? index : order.length - 1] ?? 0;
}

/** The Prefer words setting as plain lower case words (never a pattern, as in the apps). */
function preferWords(raw: unknown): string[] {
  return typeof raw === "string" ? csvWords(raw) : [];
}

function preferLift(s: Stream, prefer: readonly string[]): number {
  if (!prefer.length) return 0;
  const t = qualityText(s);
  return prefer.some((word) => t.includes(word)) ? PREFER_LIFT : 0;
}

/** The ranking score: the saved source-type order first, then quality plus the Prefer lift. */
export function rankScore(s: Stream, sourceOrder?: readonly unknown[], prefer: readonly string[] = []): number {
  return score(s) + preferLift(s, prefer) + tierWeight(sourceTypeOf(s), sourceOrder);
}

/** The same weights used by Watch, without exposing preference text or provider data. */
export function rankingFactors(row: Stream, settings: Settings) {
  const preferred = preferLift(row, preferWords(settings.preferKeywords));
  const tier = tierWeight(sourceTypeOf(row), settings.sourceOrder);
  const quality = score(row);
  return { preferred, tier, quality, total: tier + quality + preferred };
}

// ---- Remembered usenet releases ----------------------------------------------------------------
// A usenet link this browser could not load at all is listed after every other source (in both ranking
// modes) and labelled; it is never hidden, so a list of only those still offers one.

/** Below any quality score, so a known-dead link never outranks a live one. */
const DEAD_RELEASE_SINK = -1_000_000;

/** The order kept, with known-dead streams moved after the rest. */
function knownDeadLast(streams: Stream[], releases: ReleaseSnapshot): Stream[] {
  if (releases.isEmpty) return streams;
  const dead = streams.filter((s) => releases.verdict(s) === "dead");
  if (!dead.length) return streams;
  return [...streams.filter((s) => releases.verdict(s) !== "dead"), ...dead];
}

/** The streams not known to be dead, or the whole pool when every one is. */
function preferNotDead(pool: Stream[], releases: ReleaseSnapshot): Stream[] {
  if (releases.isEmpty) return pool;
  const alive = pool.filter((s) => releases.verdict(s) !== "dead");
  return alive.length ? alive : pool;
}

/** The viewer-facing label for a remembered release, or null. */
export function releaseLabel(s: Stream, releases: ReleaseSnapshot = EMPTY_RELEASES): string | null {
  switch (releases.verdict(s)) {
    case "dead":
      return "Unavailable";
    case "played":
      return "Played fine";
    default:
      return null;
  }
}

/** Preserve provider and row order for a single pick. The winner scan scores eligible
 *  rows itself and keeps the first on a tie, just like the stable display sort. */
export function playableGroups(groups: readonly StreamGroup[], releases: ReleaseSnapshot = EMPTY_RELEASES): RankedGroup[] {
  const result: RankedGroup[] = [];
  for (const group of groups) {
    const streams = group.streams.filter(isPlayable);
    if (streams.length) result.push({
      base: group.transportUrl,
      addon: group.addonName,
      streams: knownDeadLast(streams, releases),
    });
  }
  return result;
}

/** Group the add-on stream responses into playable, per-add-on, best-first ranked groups. When
 *  `keepAddonOrder` is set (the "Use add-on ranking order" setting), the add-on's own order is preserved
 *  instead of VortX's ranking; otherwise `sourceOrder` (the saved source-type order) ranks first, then quality
 *  and the Prefer words (`preferKeywords`, the raw setting). Known-dead usenet links go last either way. */
export function rankedGroups(
  groups: StreamGroup[],
  keepAddonOrder = false,
  sourceOrder?: readonly unknown[],
  releases: ReleaseSnapshot = EMPTY_RELEASES,
  preferKeywords = "",
): RankedGroup[] {
  if (keepAddonOrder) return playableGroups(groups, releases);
  const prefer = preferWords(preferKeywords);
  const ranked = playableGroups(groups);
  for (const group of ranked) {
    const scored = group.streams.map((stream, index) => ({
      stream,
      index,
      s: rankScore(stream, sourceOrder, prefer),
    }));
    scored.sort((a, b) => (a.s !== b.s ? b.s - a.s : a.index - b.index));
    group.streams = knownDeadLast(scored.map((x) => x.stream), releases);
  }
  return ranked;
}

/** Mobile browsers (iOS Safari / Android Chrome) can't demux MKV and lack AC3/EAC3/DTS/TrueHD decoders, so
 *  an MKV / HEVC / lossless-audio source plays as a black <video>. Detect a mobile browser so the auto-pick
 *  prefers (and the player can gate on) a mobile-playable MP4/H.264/AAC source. */
export function isMobileBrowser(): boolean {
  if (typeof navigator === "undefined") return false;
  const ua = navigator.userAgent;
  const touchMac = /Macintosh/.test(ua) && ((navigator as { maxTouchPoints?: number }).maxTouchPoints ?? 0) > 1; // iPadOS masquerades as Mac
  return /iP(ad|hone|od)/.test(ua) || /Android/.test(ua) || touchMac;
}

/** True if a direct stream is likely to PLAY in a mobile browser: not flagged notWebReady, and not an MKV
 *  container / HEVC video / lossless-or-undecodable audio codec that mobile Safari/Chrome can't handle. A
 *  SOFT heuristic on the quality text + url; never a hard block (callers fall back to the best source). */
export function isMobileFriendly(s: Stream): boolean {
  if (hasArchive(s) || s.behaviorHints?.notWebReady) return false;
  const t = (qualityText(s) + " " + (s.url ?? "")).toLowerCase();
  if (/(?<![a-z0-9])(mkv|matroska)(?![a-z0-9])|x-matroska/.test(t)) return false;
  if (/(?<![a-z0-9])(hevc|h\.?265|x265)(?![a-z0-9])/.test(t)) return false;                 // mobile HEVC-in-mp4 is spotty; prefer H.264
  if (/(?<![a-z0-9])(ac3|eac3|e-ac-3|dts|dts-hd|truehd|atmos)(?![a-z0-9])/.test(t)) return false; // no mobile decoder
  return true;
}

/** Prefer web-ready sources when running in a browser, so "Watch" never auto-picks a DTS-HD/TrueHD or MKV
 *  remux that plays silently or as a black frame while a fully-playable web source exists. SOFT: falls back
 *  to the whole pool when none are web-ready. Applies on DESKTOP as well as mobile (both lack the AC3/DTS
 *  decoders and the Matroska demuxer), superseding the old mobile-only pool for the auto-pick. */
export function webReadyPool(pool: Stream[]): Stream[] {
  if (typeof navigator === "undefined") return pool; // non-browser context (tests): keep the raw pool
  const ready = pool.filter(isWebReady);
  return ready.length ? ready : pool;
}

/** Audio codecs NO browser can decode in an HTML5 <video> (AC3/E-AC3/DTS/TrueHD are the common culprits in
 *  debrid remuxes). When a source's label declares one of these, the video plays but the audio is silent -
 *  the D6 "mobile no audio" bug. Distinct from isMobileFriendly (which also gates MKV/HEVC on mobile only):
 *  this is a codec-only signal that holds on desktop too, used to prefer decodable audio and to explain an
 *  auto-advance honestly. A SOFT heuristic on the label text; never a hard block. */
export function hasUndecodableAudio(s: Stream): boolean {
  const t = (qualityText(s) + " " + (s.url ?? "")).toLowerCase();
  return /(?<![a-z0-9])(ac3|eac3|e-ac-3|e-ac3|dts|dts-hd|dts-ma|truehd|true-hd|atmos)(?![a-z0-9])/.test(t);
}

/** Whether a source is LIKELY to have browser-decodable audio: it either declares a browser-friendly codec
 *  (AAC/Opus/MP3/FLAC/Vorbis), or it declares no undecodable codec at all (unknown -> optimistically allow,
 *  since most web-dl/mp4 encodes carry AAC). Used to rank/auto-advance toward a source that will actually
 *  produce sound in the browser. */
export function hasDecodableAudio(s: Stream): boolean {
  return !hasUndecodableAudio(s);
}

/** True if a source is LIKELY to fully play - VIDEO AND AUDIO - in a desktop OR mobile browser's HTML5
 *  <video>: the add-on hasn't flagged it notWebReady, its audio is browser-decodable (not AC3/E-AC3/DTS/
 *  TrueHD), its video isn't HEVC/H.265 (spotty in browsers), and its container is one a browser can demux.
 *  A raw MKV/Matroska is treated as NOT web-ready even when it declares AAC, because no desktop browser ships
 *  a Matroska demuxer - the classic "picture plays but Chrome shows a black frame / no sound" case. Prefers
 *  H.264/AV1 + AAC/Opus in mp4/fMP4/webm/HLS. A SOFT heuristic on the label + url; callers fall back to the
 *  ranked best when nothing is web-ready, so it never strands the user. Unlike isMobileFriendly (mobile-only)
 *  this holds on desktop too, because desktop browsers share the same missing decoders and demuxer. */
export function isWebReady(s: Stream): boolean {
  if (hasArchive(s) || s.behaviorHints?.notWebReady === true) return false;
  if (!hasDecodableAudio(s)) return false;
  const t = (qualityText(s) + " " + (s.url ?? "")).toLowerCase();
  if (/(?<![a-z0-9])(hevc|h\.?265|x265)(?![a-z0-9])/.test(t)) return false; // no reliable browser HEVC decode
  // Containers no browser can demux (MKV/Matroska especially - Chrome has no Matroska demuxer). An unknown
  // or undeclared container passes (optimistic: most web-dl / direct debrid encodes are mp4/fMP4).
  if (/(?<![a-z0-9])(mkv|matroska|avi|wmv|vob|flv)(?![a-z0-9])|x-matroska/.test(t)) return false;
  return true;
}

/** An ordered fallback chain of playable sources for one title/episode, best-first, with sources whose audio
 *  the browser can decode preferred ahead of the rest. The player walks this list: it starts on the best
 *  source, and on a decode error or detected silent-audio it advances to the next entry. Sources are still
 *  ranked by the saved source-type order, then quality, WITHIN each audio-decodability bucket, so we never
 *  drop from a decodable 4K to a decodable 480p unnecessarily, and undecodable-audio sources stay as a last
 *  resort rather than vanishing (some browsers/OSes DO carry the codec, so they can still work). On mobile
 *  the mobile-friendly filter is applied to the decodable bucket first as well. Known-dead usenet links go
 *  last. */
export function playbackFallbacks(
  groups: RankedGroup[],
  sourceOrder?: readonly unknown[],
  releases: ReleaseSnapshot = EMPTY_RELEASES,
  preferKeywords = "",
): Stream[] {
  const all = groups.flatMap((g) => g.streams).filter(isPlayable);
  if (!all.length) return [];
  const prefer = preferWords(preferKeywords);
  const byScore = (a: Stream, b: Stream): number => rankScore(b, sourceOrder, prefer) - rankScore(a, sourceOrder, prefer);
  const decodable = all.filter(hasDecodableAudio).sort(byScore);
  const undecodable = all.filter((s) => !hasDecodableAudio(s)).sort(byScore);
  // On mobile, float the mobile-friendly decodable sources to the very front (they also avoid MKV/HEVC),
  // but keep the rest of the decodable sources next so a fallback is always available.
  if (isMobileBrowser()) {
    const friendly = decodable.filter(isMobileFriendly);
    const rest = decodable.filter((s) => !isMobileFriendly(s));
    return knownDeadLast([...friendly, ...rest, ...undecodable], releases);
  }
  return knownDeadLast([...decodable, ...undecodable], releases);
}

export interface WatchShortlist {
  considered: number;
  ranked: number;
}

/** Record just the final pool sizes at the existing decision point. The optimistic
 *  format policy and the first-on-tie winner scan stay independent of the display. */
function rankedWebChoice(pool: Stream[], sourceOrder: readonly unknown[] | undefined, prefer: string[],
  evidence?: WeakMap<Stream, WatchShortlist>): Stream {
  const ranked = webReadyPool(pool);
  const winner = highest(ranked, sourceOrder, prefer);
  evidence?.set(winner, { considered: pool.length, ranked: ranked.length });
  return winner;
}

/** The single best playable stream across all groups, for the one-press "Watch". In a browser, prefers a
 *  web-ready source (decodable audio, no HEVC, a browser-muxable container) so Watch doesn't auto-pick a
 *  DTS-HD/TrueHD or MKV remux that plays silently or renders a black <video>; falls back to the ranked best
 *  when nothing is web-ready. */
export function best(
  groups: RankedGroup[],
  sourceOrder?: readonly unknown[],
  releases: ReleaseSnapshot = EMPTY_RELEASES,
  preferKeywords = "",
  evidence?: WeakMap<Stream, WatchShortlist>,
): Stream | undefined {
  const all = groups.flatMap((g) => g.streams).filter(isPlayable);
  if (!all.length) return undefined;
  return rankedWebChoice(preferNotDead(all, releases), sourceOrder, preferWords(preferKeywords), evidence);
}

function highest(pool: Stream[], sourceOrder?: readonly unknown[], prefer: readonly string[] = []): Stream {
  let winner = pool[0];
  if (pool.length === 1) return winner;
  let top = rankScore(winner, sourceOrder, prefer);
  for (let i = 1; i < pool.length; i++) {
    const value = rankScore(pool[i], sourceOrder, prefer);
    if (value > top) {
      top = value;
      winner = pool[i];
    }
  }
  return winner;
}

/** A stream's advertised resolution as a number (2160 / 1080 / ...), or null when the source doesn't declare
 *  one. It reads the tag as given, even on a file too small for it, so the quality cap, the resolution floor
 *  and Hide unknown resolution judge what the add-on claims, as on the apps; only the row's pill doubts it. */
export function resolutionOf(s: Stream): number | null {
  return resolution(measurementText(s));
}

/** Auto-pick honoring a preferred max resolution: the highest-SCORED playable stream at or under `maxRes`
 *  (sources with no declared resolution are allowed through). maxRes = 0 means "Auto" -> the absolute best.
 *  Falls back to the absolute best when nothing meets the cap, so the user is never left with no source. */
export function pickPreferred(
  groups: RankedGroup[],
  maxRes: number,
  sourceOrder?: readonly unknown[],
  releases: ReleaseSnapshot = EMPTY_RELEASES,
  preferKeywords = "",
  evidence?: WeakMap<Stream, WatchShortlist>,
): Stream | undefined {
  if (!maxRes) return best(groups, sourceOrder, releases, preferKeywords, evidence);
  const all = preferNotDead(groups.flatMap((g) => g.streams).filter(isPlayable), releases);
  if (!all.length) return undefined;
  const eligible = all.filter((s) => {
    const r = resolutionOf(s);
    return r === null || r <= maxRes;
  });
  return rankedWebChoice(eligible.length ? eligible : all, sourceOrder, preferWords(preferKeywords), evidence);
}

/** Enriched label for the Watch button, from the EXACT stream best() plays ("4K - HDR - Remux"). The
 *  Watch wording keeps its leading "Best" when the quality is unknown. */
export function watchLabel(s: Stream): string {
  const t = qualityText(s);
  const label = qualityLabel(s);
  const tags = [label === "Other" ? "Best" : label];
  if (isDolbyVisionDisplay(t)) tags.push("DV");
  else if (hdrLabel(t)) tags.push("HDR");
  const { tag } = releaseClass(t);
  if (tag) tags.push(tag);
  return tags.join(" · ");
}

// ---- Quality picker (two levels: resolution tier, then flavor variant) -------------------------

function tierOf(s: Stream): string {
  switch (qualityLabel(s)) {
    case "4K":
      return "4K";
    case "1080p":
      return "1080p";
    case "720p":
      return "720p";
    default:
      return "Others";
  }
}

/** The resolution tiers that actually have playable sources, in fixed order. */
export function tiers(groups: RankedGroup[]): string[] {
  const present = new Set<string>();
  for (const s of groups.flatMap((g) => g.streams)) if (!hasArchive(s)) present.add(tierOf(s));
  return ["4K", "1080p", "720p", "Others"].filter((t) => present.has(t));
}

export interface QualityOption {
  label: string;
  stream: Stream;
}

/** Distinct flavor variants inside one resolution tier ("Dolby Vision - Remux - 12.4 GB"), best-first. */
export function variantOptions(
  groups: RankedGroup[],
  wanted: string,
  releases: ReleaseSnapshot = EMPTY_RELEASES,
  preferKeywords = "",
  focused?: Stream,
): QualityOption[] {
  const playable = groups.flatMap((g) => g.streams).filter((s) => !hasArchive(s) && tierOf(s) === wanted);
  const prefer = preferWords(preferKeywords);
  // A known-dead usenet link only stands for its flavor when no other source of that flavor exists; a release
  // with a Prefer word stands for its flavor over a plainer one.
  const rank = (s: Stream): number =>
    score(s) + preferLift(s, prefer) + (releases.verdict(s) === "dead" ? DEAD_RELEASE_SINK : 0);
  // A focused choice may represent its flavor only while it is still eligible and not known dead.
  const held = focused && releases.verdict(focused) !== "dead" ? focused : undefined;
  const bestByKey: Record<string, { score: number; stream: Stream }> = {};
  for (const s of playable) {
    const t = qualityText(s);
    const tags: string[] = [];
    if (isDolbyVisionDisplay(t)) tags.push("Dolby Vision");
    else if (hdrLabel(t)) tags.push("HDR");
    const { tag } = releaseClass(t);
    if (tag) tags.push(tag);
    if (affirmed(t, ATMOS_RE)) tags.push("Atmos");
    else if (t.includes("truehd")) tags.push("TrueHD");
    else if (t.includes("dts-hd") || t.includes("dts hd")) tags.push("DTS-HD");
    const key = tags.length ? tags.join(" · ") : "Standard";
    const sc = rank(s);
    const prior = bestByKey[key];
    if (prior && (prior.stream === held || (s !== held && prior.score >= sc))) continue;
    bestByKey[key] = { score: sc, stream: s };
  }
  return Object.entries(bestByKey)
    .map(([key, v]) => {
      const size = statedSize(measurementText(v.stream), "onlyGB")?.label;
      return { label: size ? `${key}  ·  ${size}` : key, stream: v.stream };
    })
    .sort((a, b) => rank(b.stream) - rank(a.stream))
    .slice(0, 8);
}

// ---- Row facts: the pills and the quiet facts line on one source row ------------------------------
// The shared corpus test/fixtures/source-row-facts-v1.json holds all three platforms to the same pills and facts.

/** A pattern matched only at delimiter boundaries, compiled once. */
function boundedPattern(pattern: string): RegExp {
  return new RegExp(`(?<![a-z0-9])(?:${pattern})(?![a-z0-9])`);
}

const CONTAINER_EXTENSION_RE = /\.(ts|m2ts|mkv|mp4|avi|webm|mov)(?![a-z0-9])/g;

/** A .ts container must not become a TeleSync tag. Only the display parser drops extensions. */
function rowText(s: Stream): string {
  return qualityText(s).replace(CONTAINER_EXTENSION_RE, "");
}

/** Skip balanced formatters in one pass regardless of nesting depth.
 *  Leave unmatched braces visible to the link admission check. */
function withoutTemplates(raw: string): string {
  if (!raw.includes("{")) return raw;
  let depth = 0, open = 0, next = 0;
  let clean = "";
  for (let i = 0; i < raw.length; i++) {
    if (raw[i] === "\0") depth = 0; // Never complete a formatter using the next field.
    else if (raw[i] === "{") {
      if (depth === 0) open = i;
      depth++;
    } else if (raw[i] === "}" && depth > 0 && --depth === 0) {
      clean += raw.slice(next, open) + " ";
      next = i + 1;
    }
  }
  return clean + raw.slice(next);
}

function withoutRowNoise(raw: string): string {
  return withoutTemplates(raw).replace(CONTAINER_EXTENSION_RE, "");
}

// Dolby Vision as the row and the Watch text show it. A profile number counts only next to DV ("dv p8",
// "dvp8.1") or with its FEL or MEL layer ("p7 fel"), so a bare "p5" in a release name is not DV.
const DOLBY_VISION_DISPLAY_RE =
  /(?<![a-z0-9])(?:dolby[ ._-]?vision|dovi(?:hdr)?|dv(?:hdr)?|bl\+?rpu|dv[ ._-]?p?[578]|p(?:rofile[ ._-]?)?7(?:\.[0-9])?[ ._-]?(?:fel|mel))(?![a-z0-9])/g;
const ATMOS_RE = /(?<![a-z0-9])(?:dolby[ ._-]?)?atmos(?![a-z0-9])/g;
const HDR_RE = /(?<![a-z0-9])(?:dv|dovi)?hdr(10(?:\+|plus|p)?)?(?![a-z0-9])/g;
const SDR_RE = /(?<![a-z0-9])sdr(?![a-z0-9])/g;

function affirmed(text: string, pattern: RegExp): boolean {
  for (const match of text.matchAll(pattern)) if (!negated(text, match.index)) return true;
  return false;
}

function hdrLabel(text: string): string | null {
  let label = null;
  for (const match of text.matchAll(HDR_RE)) {
    if (negated(text, match.index)) continue;
    if (match[1] && match[1] !== "10") return "HDR10+";
    if (match[1]) label = "HDR10";
    else label ??= "HDR";
  }
  return label;
}

export function isDolbyVisionDisplay(text: string): boolean {
  return affirmed(text.toLowerCase(), DOLBY_VISION_DISPLAY_RE);
}

export type PictureMode = "dv" | "hdr10+" | "hdr10" | "hdr" | "hlg" | "sdr" | "unknown";

/** The advertised display mode, with plain SDR inferred only from a real qualified filename. */
export function pictureMode(s: Stream): PictureMode {
  const text = qualityText(s);
  if (isDolbyVisionDisplay(text)) return "dv";
  const hdr = hdrLabel(text);
  if (hdr) return hdr.toLowerCase() as PictureMode;
  if (affirmed(text, /(?<![a-z0-9])hlg(?![a-z0-9])/g)) return "hlg";
  if (affirmed(text, SDR_RE)) return "sdr";
  const filename = s.behaviorHints?.filename;
  if (typeof filename !== "string" || !/\.(?:mkv|mp4|m4v|webm|mov|avi)$/i.test(filename)) return "unknown";
  const file = filename.toLowerCase();
  return resolution(file) && releaseClass(file).tag && videoCodecTag(file) ? "sdr" : "unknown";
}

const DTS_HD_MA_RE = /dts[ .-]?hd[ .-]?ma/;
// "DD5.1" and "DD 2.0" are Dolby Digital; "DDP5.1" is not (it reads as DD+ first).
const DOLBY_DIGITAL_RE = /(?<![a-z0-9])dd(?=[ .]?[257]\.[01]|(?![a-z0-9]))/;
// A channel layout, never part of a bigger number or a size: "17.1 GB", "7.1 GB" and "p7.1080p" are not 7.1.
const CHANNELS_7_1_RE = /(?<![0-9])7\.1(?![0-9])(?!\s*(gb|gib|mb|mib))/;
const CHANNELS_5_1_RE = /(?<![0-9])5\.1(?![0-9])(?!\s*(gb|gib|mb|mib))/;
const AVC_RE = boundedPattern("avc");
const DISC_RIP_RE = boundedPattern("b[dr][ ._-]?rip");
const WEB_DOWNLOAD_RE = boundedPattern("web[ ._-]?(?:dl|hd|cap)");
const WEB_RIP_RE = boundedPattern("web[ ._-]?rip");
// A title can contain Web. Keep a standalone label, a service tag or a tag
// following a height, with an optional codec, container or file size.
const WEB_RE = /(?<![a-z0-9])(?:^\s*web\s*$|amzn[ ._-]web|[0-9]{1,6}(?:[.,][0-9]{1,3})?\s*[gm]i?b\s+web\s*$|(?:4k|uhd|(?:[0-9]{3,5}\s*[x×]\s*)?(?:2160|1440|1080|720|576|540|480)[pi]?)[\s._-]+web(?=\s*$|[\s._-]+(?:(?:aac|eac3|ac3|dts|ddp?)(?:[12567][.][01])?|[xh][._-]?26[45]|av1|hevc|atmos|hdr10\+?|dv)(?![a-z0-9])|[\s·]+(?:💾\s*)?[0-9]{1,6}(?:[.,][0-9]{1,3})?\s*[gm]i?b(?![a-z0-9]|\s*\/)))(?![a-z0-9])/;
const HDTV_RE = boundedPattern("hdtv");
const DVD_RIP_RE = boundedPattern("dvd[ ._-]?rip");

/** Use one source ladder for rows, Watch, the picker and scoring. An explicit
 *  HDTV release outweighs a lone title word such as “Web” in “The Web”. */
function releaseClass(t: string): { tag: string; points: number } {
  if (t.includes("remux")) return { tag: "Remux", points: 250 };
  if (t.includes("bluray") || t.includes("blu-ray")) return { tag: "BluRay", points: 120 };
  if (DISC_RIP_RE.test(t)) return { tag: "", points: 120 };
  if (WEB_DOWNLOAD_RE.test(t)) return { tag: "WEB", points: 100 };
  if (WEB_RIP_RE.test(t)) return { tag: "WEB", points: 40 };
  if (HDTV_RE.test(t)) return { tag: "", points: -150 };
  // Row facts remove the extension. Apply the same rule to the raw text
  // used by scoring, the picker and Watch, including a size after a file name.
  if (t.includes("web") && WEB_RE.test(t.replace(CONTAINER_EXTENSION_RE, ""))) return { tag: "WEB", points: 100 };
  if (DVD_RIP_RE.test(t)) return { tag: "", points: -200 };
  return { tag: "", points: 0 };
}
/** The shortlist must keep the same quality floor even when different releases share a badge. */
export function releaseClassScore(stream: Stream): number {
  return releaseClass(qualityText(stream)).points;
}

/** No letter on either side: "AAC2.0" and "HE-AAC" read AAC, a name such as Isaac does not. */
const AAC_RE = /(?<![a-z])aac(?![a-z])/;
/** A whole token, as the Hide AV1 filter reads it: "SVT-AV1" is AV1, the dav1d decoder's name is not. */
const AV1_RE = boundedPattern("av1");

function audioFormatTag(t: string): string | null {
  if (affirmed(t, ATMOS_RE)) return "Atmos";
  if (t.includes("truehd") || t.includes("true-hd")) return "TrueHD";
  if (DTS_HD_MA_RE.test(t)) return "DTS-HD MA";
  if (t.includes("dts-hd") || t.includes("dts hd") || t.includes("dtshd")) return "DTS-HD";
  if (t.includes("dts")) return "DTS";
  if (t.includes("eac3") || t.includes("e-ac3") || t.includes("ddp") || t.includes("dd+")) return "DD+";
  if (t.includes("ac3") || DOLBY_DIGITAL_RE.test(t)) return "DD";
  if (AAC_RE.test(t)) return "AAC";
  return null;
}

function channelTag(t: string): string | null {
  if (CHANNELS_7_1_RE.test(t)) return "7.1";
  if (CHANNELS_5_1_RE.test(t)) return "5.1";
  return null;
}

function videoCodecTag(t: string): string | null {
  if (t.includes("hevc") || t.includes("x265") || t.includes("h265") || t.includes("h.265")) return "HEVC";
  if (AV1_RE.test(t)) return "AV1";
  if (t.includes("x264") || t.includes("h264") || t.includes("h.264") || AVC_RE.test(t)) return "H.264";
  return null;
}

const JUNK_CAM_RE = boundedPattern(String.raw`h[dq][ .\-_]?cam(rip)?|cam[ .\-_]?rip|s[ .\-]+print`);
const JUNK_TS_RE = boundedPattern(String.raw`telesynch?|hd[ .\-_]?ts(rip)?|ts[ .\-_]?rip`);
const JUNK_TC_RE = boundedPattern(String.raw`telecine|hd[ .\-_]?tc`);
const JUNK_SCR_RE = boundedPattern(String.raw`(dvd|bd|br|web|hd)[ .\-_]?scr|p(re)?dvd(rip)?`);
const JUNK_R5_RE = boundedPattern("r5");
// Negation guard: "real 4K, NOT upscaled" advertises the opposite.
const JUNK_UPSCALED_RE = boundedPattern(
  String.raw`1xbet|read[ .\-_]?note|(?<!not[ .\-_])(?<!non[ .\-_])(upscaled?|up[ .\-_]?rez)|ai[ .\-_]?(upscaled?|enhanced?)|re[ .\-_]?graded?`,
);
const GOOD_SOURCE_RE = boundedPattern(String.raw`b[dr][ .\-_]?rip|web[ .\-_]?(dl|rip)?|hdtv|dvd[ .\-_]?rip`);
const BARE_CAM_RE = boundedPattern("cam");
const BARE_TS_RE = boundedPattern("ts");
const BARE_SCR_RE = boundedPattern("scr");

/** Theatrical-rip or fake-release class (CAM, TS, TC, SCR, Workprint, R5, Upscaled), null for anything
 *  legitimate. Long forms always count; the bare cam, ts and scr tokens count only when nothing marks the
 *  release as a real source, so "Cam.2018.1080p.WEB-DL" stays a WEB-DL. */
function junkClass(t: string): string | null {
  if (JUNK_CAM_RE.test(t)) return "CAM";
  if (JUNK_TS_RE.test(t)) return "TS";
  if (JUNK_TC_RE.test(t)) return "TC";
  // "screener" by substring: run-together forms (DVDScreener) defeat the boundary check.
  if (t.includes("screener") || JUNK_SCR_RE.test(t)) return "SCR";
  if (t.includes("workprint")) return "Workprint";
  if (JUNK_R5_RE.test(t)) return "R5";
  if (JUNK_UPSCALED_RE.test(t)) return "Upscaled";
  const goodSource = t.includes("remux") || t.includes("bluray") || t.includes("blu-ray") || GOOD_SOURCE_RE.test(t);
  if (goodSource) return null;
  if (BARE_CAM_RE.test(t)) return "CAM";
  if (BARE_TS_RE.test(t)) return "TS";
  if (BARE_SCR_RE.test(t)) return "SCR";
  return null;
}

/** The parsed tags without the resolution: class, Dolby Vision, HDR, audio, channels, codec, Cached and a
 *  junk class. "Cached" uses the same cache reading as ranking and the instant-only filter. */
function flavorTagsIn(s: Stream, t: string): string[] {
  const tags: string[] = [];
  const { tag } = releaseClass(t);
  if (tag) tags.push(tag);
  // HDR formats are layered (Dolby Vision often sits over an HDR10 base), so DV is additive.
  if (isDolbyVisionDisplay(t)) tags.push("DV");
  const hdr = hdrLabel(t);
  if (hdr) tags.push(hdr);
  const parsed = [audioFormatTag(t), channelTag(t), videoCodecTag(t)];
  for (const tag of parsed) if (tag) tags.push(tag);
  if (isCached(s, qualityText(s))) tags.push("Cached");
  const junk = junkClass(t);
  if (junk) tags.push(junk);
  return tags;
}

export function flavorTags(s: Stream): string[] {
  return flavorTagsIn(s, rowText(s));
}

const SEEDER_CAP = 1_000_000;
const INT64_MAX_DIGITS = "9223372036854775807";

/** The colon or emoji seeder count ("Seeders: 47", "👤 47"), read the way the app rankers read it: a count
 *  past the largest whole number they hold is no count, any other is capped at a million. */
function seederCount(t: string): number | null {
  for (const re of SEEDER_COUNT_RES) {
    const match = re.exec(t);
    if (!match) continue;
    const digits = match[0].replace(/[^0-9]/g, "").replace(/^0+(?=[0-9])/, "");
    const tooLarge =
      digits.length > INT64_MAX_DIGITS.length || (digits.length === INT64_MAX_DIGITS.length && digits > INT64_MAX_DIGITS);
    return tooLarge ? null : Math.min(Number(digits), SEEDER_CAP);
  }
  return null;
}

function displaySeedersIn(t: string): number | null {
  const counted = seederCount(t);
  if (counted !== null) return counted;
  const match = DISPLAY_SEEDERS_RE.exec(t);
  return match ? Math.min(Number(match[1]), SEEDER_CAP) : null;
}

/** The seeder count a row shows: the colon or emoji count first, else "Seeds 212 Peers 19". Display only. */
export function displaySeeders(s: Stream): number | null {
  return displaySeedersIn(withoutRowNoise(measurementText(s)));
}

// ---- Source list sort (Add-on / Best / Size / Seeders) -----------------------------------------------------

/** Even a whole season pack is a few terabytes at most; a bigger number in provider text is not a file size. */
const SIZE_SORT_CEILING_GB = 10_000;

/** The file size a Size sort orders by, in GB: the stated GB, else MB, else 0 so an unknown size sorts last. A
 *  number no file could be is read as unknown too, so junk never jumps to the top. */
export function sizeForSort(s: Stream): number {
  return statedSize(measurementText(s))?.gb ?? 0;
}

/** A second file must respect every stated size. Sorting still shows one
 *  label, and byte hints use the existing decimal GB limit. */
export function exceedsCopySizeLimit(s: Stream, maxGB: number): boolean {
  return maxGB > 0 && ((s.behaviorHints?.videoSize ?? 0) > maxGB * 1e9 ||
    !!statedSize(measurementText(s), "first", maxGB));
}

/** Byte hints and human-readable labels must be compared in the same unit across episode mirrors. */
export function episodeSizeBytes(s: Stream): number {
  const bytes = s.behaviorHints?.videoSize;
  return bytes && Number.isSafeInteger(bytes) && bytes > 0 && bytes <= SIZE_SORT_CEILING_GB * 1024 ** 3 ?
    bytes : statedSize(measurementText(s))?.bytes ?? 0;
}

/** The seeder count a Seeders sort orders by: the count the row shows, else -1 so an unknown count sorts last. */
export function seedersForSort(s: Stream): number {
  return displaySeeders(s) ?? -1;
}

/** The rows in the chosen order: Best keeps the ranked order; Size and Seeders sort largest first, keeping the
 *  ranked order between equals. Returns a new array, so each row keeps its own add-on and index. */
export function sortedSourceRows<T extends { stream: Stream }>(
  rows: readonly T[], sort: SourceSort | string, supplied?: readonly RankedGroup[],
): T[] {
  if ((sort === "addon" || sort === "best") && supplied) {
    // Keep the original indexes used by click validation. Only the requested positions
    // come from this projection, so sorting cannot introduce hidden or revoked rows.
    const positions = new Map<Stream, number>();
    let next = 0;
    for (const group of supplied) for (const stream of group.streams) positions.set(stream, next++);
    return [...rows].sort((a, b) =>
      (positions.get(a.stream) ?? next) - (positions.get(b.stream) ?? next));
  }
  const key = sort === "size" ? sizeForSort : sort === "seeders" ? seedersForSort : null;
  if (!key) return [...rows];
  return rows
    .map((row, index) => ({ row, index, value: key(row.stream) }))
    .sort((a, b) => b.value - a.value || a.index - b.index)
    .map(({ row }) => row);
}

/** "1 seeder", "1,402 seeders": grouped the same way on every platform, whatever the browser's locale. */
export function seedersText(n: number): string {
  if (n === 1) return "1 seeder";
  return `${String(n).replace(/\B(?=(\d{3})+(?!\d))/g, ",")} seeders`;
}

// Audio language markers per code, the app rankers' table: whole words by substring, short tokens (up to
// three characters, flags and CJK included) at boundaries. Sorted by code.
const LANGUAGE_TOKENS: ReadonlyArray<readonly [string, readonly string[]]> = [
  ["ar", ["arabic", "العربية"]],
  ["de", ["german", "deutsch"]],
  ["en", ["english", "🇬🇧", "🇺🇸"]],
  ["es", ["spanish", "español", "espanol", "castellano", "latino"]],
  ["fr", ["french", "français", "francais", "truefrench", "vostfr"]],
  ["hi", ["hindi", "🇮🇳"]],
  ["it", ["italian", "italiano"]],
  ["ja", ["japanese", "日本", "日本語"]],
  ["ko", ["korean", "한국", "korsub"]],
  ["pt", ["portuguese", "português", "portugues", "dublado", "legendado"]],
  ["ru", ["russian", "русск"]],
  ["zh", ["chinese", "mandarin", "cantonese", "中文", "中字", "国语", "粤语", "简体", "繁體"]],
];

function escapeRegExp(text: string): string {
  return text.replace(/[.*+?^${}()|[\]\\]/g, "\\$&");
}

// Tokens in the table that name subtitles, not audio: Korean, French and Portuguese subtitles. The apps skip
// them when they read audio (claimsAudioLanguage there), so the row does too.
const SUBTITLE_CONTEXT_TOKENS: ReadonlySet<string> = new Set(["korsub", "vostfr", "legendado"]);

type LanguageMatchers = ReadonlyArray<readonly [string, ReadonlyArray<(t: string) => boolean>]>;

/** Whole words by substring, short tokens (up to three characters) at boundaries, as the app rankers read them. */
function languageMatchers(keep: (token: string) => boolean): LanguageMatchers {
  return LANGUAGE_TOKENS.map(([code, tokens]) => [
    code,
    tokens.filter(keep).map((token) => {
      if (Array.from(token).length > 3) return (t: string) => t.includes(token);
      const re = boundedPattern(escapeRegExp(token));
      return (t: string) => re.test(t);
    }),
  ]);
}

const AUDIO_LANGUAGE_MATCHERS = languageMatchers((token) => !SUBTITLE_CONTEXT_TOKENS.has(token));
// Every token, subtitle tags included: "names this language at all" (claimsLanguage in the apps).
const ANY_LANGUAGE_MATCHERS = languageMatchers(() => true);

// The first year or resolution in a release name. The title comes before it, the technical tags after.
const TECHNICAL_TAGS_START_RE = /(?:19|20)\d{2}|2160p?|1080p?|720p?|480p?/;

/** The text from the first year or resolution onward, where audio language tags live (technicalTags in the
 *  apps). The whole text when there is no such marker. */
function technicalTags(t: string): string {
  const start = TECHNICAL_TAGS_START_RE.exec(t)?.index;
  return start === undefined ? t : t.slice(start);
}

/** The technical tags of a stream, its name and the rest first passed through `clean`: the one reading the
 *  audio language filter and the row facts share. An add-on name often carries only the quality
 *  ("Torrentio\n1080p") ahead of the release name, so when the rest has its own year or resolution the title
 *  words between the two are skipped too, and "The.French.Dispatch.2021" claims no French. Tags in the name
 *  after its quality still count. Otherwise it reads the joined text as technicalTags does. */
function streamTechnicalTags(s: Stream, clean: (text: string) => string = (text) => text): string {
  return releaseTags(...nameAndRest(s, clean));
}

function releaseTags(name: string, rest: string): string {
  const nameStart = TECHNICAL_TAGS_START_RE.exec(name)?.index;
  const restStart = TECHNICAL_TAGS_START_RE.exec(rest)?.index;
  if (nameStart !== undefined && restStart !== undefined) return `${name.slice(nameStart)} ${rest.slice(restStart)}`;
  return technicalTags([name, rest].filter(Boolean).join(" "));
}

/** The audio language codes a row shows, sorted, read the way the apps read audio: only in the technical
 *  tags (see streamTechnicalTags), so a title word ("The English Patient") is not a language, and without the
 *  subtitle tags. */
function audioLanguageCodes(tags: string): string[] {
  return AUDIO_LANGUAGE_MATCHERS.filter(([, matchers]) => matchers.some((claims) => claims(tags))).map(([code]) => code);
}

// Three-letter language tags can contradict a spelled-out audio claim. They
// are not sufficient by themselves to infer the audio language of a release.
const AUDIO_ISO_CODES: Readonly<Record<string, string>> = {
  ara: "ar", deu: "de", ger: "de", eng: "en", spa: "es", fre: "fr", fra: "fr", hin: "hi",
  ita: "it", jpn: "ja", kor: "ko", por: "pt", rus: "ru", zho: "zh", chi: "zh",
  tam: "ta", tel: "te", mal: "ml", kan: "kn", mar: "mr", pan: "pa", ben: "bn", urd: "ur", guj: "gu",
};

// A link or a positive add-on claim can inform the instant filter. Neither proves an account cache hit.
function negativeCacheClaim(text: string): boolean {
  // Affirmative download labels describe a ready link. Leave every
  // other negative signal visible, including a transfer to a service.
  const pendingDownload = text.includes("download") && /(?<![a-z0-9])download(?![a-z0-9])/.test(text.replace(
    /\b(?:ready[ \t]+to[ \t]+download|direct[ \t]+download|download[ \t]+ready)\b(?![ \t]+(?:to|into|on)\b)/g, ""));
  return pendingDownload || text.includes("⏳") || text.includes("⬇") || text.includes("uncached") || text.includes("not ready") ||
    text.includes("❌") || text.includes("🎟") || PENDING_SERVICE.test(text) ||
    /(?<![a-z0-9])(?:not[ ._-]+(?:yet[ ._-]+)?(?:in[ ._-]+)?(?:cached?|available|ready|instant)|cache[: ._-]+miss)(?![a-z0-9])/.test(text) ||
    /(?:^|[⚡\]|:·{\n])[ \t]*(?:downloading|waiting|pending|queued|unavailable)[ \t]*(?=$|[|:·}\n])/u.test(text) ||
    /(?:^|[^a-z0-9])(?:not|non|no|un)[\s_-]*(?:yet[\s_-]*)?(?:cached?|instant|ready)(?![a-z0-9])/.test(text) ||
    /(?:^|[^a-z0-9])(?:cache[\s_-]*(?:miss|pending)|(?:cached?|instant)[:\s=_-]*[\[(]?\s*(?:false|no|0))(?![a-z0-9])/.test(text);
}

function instantTier(stream: Stream, text: string): "direct" | "cached" | null {
  if (!stream.url || !/^https?:\/\//i.test(stream.url) || stream.behaviorHints?.notWebReady) return null;
  if (!isCached(stream, text)) return null;
  const cached = text.includes("⚡") || text.includes("+]") || bounded(text, "cached|instant");
  if (!cached && cacheMarker(text)) return null;
  return cached ? "cached" : "direct";
}

// Keep authored fields separate. “The Waiting Game” and [HDR10+] are ordinary title and video text.
// A negative status wins over an add-on marker, even when the status appears inside a template.
const INSTANT_CLAIM = new RegExp(String.raw`⚡|\[(?:(?:${DEBRID_CODES}|putio)\+|instant|cached)\]|(?:^|\n)[ \t]*(?:cached|instant)[ \t]*(?:$|\n)`, "u");
const PENDING_SERVICE = new RegExp(String.raw`\[(?:${DEBRID_CODES}|putio)(?:\s+u|🔄)\]`, "u");

export function linkAvailability(stream: Stream): "Web link" | "Instant per add-on" | null {
  if (hasArchive(stream) || !stream.url || stream.ytId || stream.externalUrl) return null;
  if (!instantTier(stream, qualityText(stream))) return null;
  const clean = measurementText(stream).replaceAll("\0", "\n").replace(CONTAINER_EXTENSION_RE, "");
  if (/[{}]/.test(clean)) return null;
  if (INSTANT_CLAIM.test(clean) || DEBRID_INSTANT_RE.test(clean)) return "Instant per add-on";
  return stream.infoHash ? null : "Web link";
}

// These names are outside the display filter's language table. Keep them
// usable for a matching viewer without treating them as absent for others.
const episodeLanguages: Readonly<Record<string, string>> = {
  tamil: "ta", telugu: "te", malayalam: "ml", kannada: "kn", marathi: "mr", punjabi: "pa", bengali: "bn",
  urdu: "ur", gujarati: "gu", dutch: "nl", polish: "pl", turkish: "tr", thai: "th", vietnamese: "vi",
  indonesian: "id", swedish: "sv", danish: "da", finnish: "fi", norwegian: "no",
  czech: "cs", cze: "cs", ces: "cs", cs: "cs", cz: "cs",
  hungarian: "hu", ukrainian: "uk", greek: "el", romanian: "ro",
};

// Extra file labels are episode evidence, not global preferences for films.
const episodeAudioLabels: Readonly<Record<string,string>> = {
  ...episodeLanguages,
  croatian:"hr", serbian:"sr", bulgarian:"bg", slovak:"sk", icelandic:"is", hebrew:"he", flemish:"nl",
  vff:"fr", vfi:"fr", vfq:"fr", vf2:"fr"
};
const episodeAudioCodes = new Set(Object.values(episodeAudioLabels));

// A configurable episode group can omit its language column entirely. Only
// whole language labels can account for that difference, never arbitrary tags.
export function episodeGroupLanguage(field: string): string | undefined {
  const token = field.trim().toLowerCase();
  if (/^(?:unknown|und|multi|dual(?: audio)?)$/.test(token)) return "";
  if (SUBTITLE_CONTEXT_TOKENS.has(token)) return;
  if (Object.prototype.hasOwnProperty.call(episodeAudioLabels, token)) return episodeAudioLabels[token];
  if (Object.prototype.hasOwnProperty.call(AUDIO_ISO_CODES, token)) return AUDIO_ISO_CODES[token];
  return LANGUAGE_TOKENS.find(([code, tokens]) => code === token || tokens.includes(token))?.[0];
}

const UNSUPPORTED_LANGUAGE = boundedPattern(Object.keys(episodeLanguages).join("|"));
const EPISODE_LABEL = /s[ ._-]*\d+[ ._-]*e[ ._-]*\d+|(?:^|[^a-z0-9])(?:\d{1,3}x\d{1,4}|(?:e|ep|episode|season)[ ._-]*\d+)/i;
const AUDIO_FORMAT = /^(?:(?:aac|e?ac-?3|dts(?:-hd(?: ma)?)?|truehd|flac|ddp?)\s*)?(?:[1-9]\.[01](?:\.[246])?)?(?:\s+\d{1,4}\s*kbps)?$/;

// Some add-ons put the audio field before the release name. Never feed arbitrary
// title words back into technicalTags, or a film called "French" would change tracks.
function episodeAudio(stream: Stream): { language: string; standalone: boolean } | null | undefined {
  let declared: string | undefined, standalone = false;
  for (const field of [stream.name, stream.title, stream.description, stream.behaviorHints?.filename]) {
    if (typeof field !== "string" || !/(?:audio|language)/i.test(field)) continue;
    for (const line of field.split(/[\r\n]/)) {
      const label = /(?<![a-z0-9])(?:audio|languages?)(?:\s*[:=：＝._\p{Pd}]|\s+(?=\S)|(?=[[(]))/iu.exec(line);
      if (!label) continue;
      const tag = line.slice(label.index + label[0].length).trim().toLowerCase().replaceAll("\ufe0f", "")
        .replace(/^\[([^\]]+)\]$|^\(([^)]+)\)$/, "$1$2").trim();
      const audio = /^audio/i.test(label[0]);
      if (audio && tag && AUDIO_FORMAT.test(tag)) continue;
      const match = LANGUAGE_TOKENS.find(([code, tokens]) =>
        tag === code || AUDIO_ISO_CODES[tag] === code || tokens.includes(tag));
      if (!match || SUBTITLE_CONTEXT_TOKENS.has(tag) || tag === "中字" || (declared && declared !== match[0])) return null;
      declared = match[0];
      if (audio && !line.slice(0, label.index).trim() && /[:=：＝]$/.test(label[0])) standalone = true;
    }
  }
  return declared ? { language: declared, standalone } : undefined;
}

// A slash can separate two member numbers or just introduce a size or format.
export function additionalEpisode(text: string): boolean {
  const more = /^[ ._]*(?:[/+&-]|to)[ ._]*((?:s\d+[ ._-]*)?ep?[ ._-]*)?(\d+)(?![a-z0-9])/i.exec(text);
  if (!more || more[1]) return !!more;
  const rest = text.slice(more[0].length);
  if (/^[1-9]$/.test(more[2]) && /^\.[0-2](?:\.[2468])?(?=\s|$)/.test(rest)) return false;
  return !/^(?:[.,]\d+)?[ \t-]*(?:[kmgt]i?b(?:ps|\/s)?|bits?|fps|hz|seeders?|peers?)\b/i.test(rest);
}

// A title can begin with a number: "S02E03 - 24 Hours". When the catalogue
// prints that very title, its number is not a second episode.
function afterTitle(tail: string, episode: Video): string {
  if (!/^[ ._]*-[ ._]*\d/.test(tail)) return tail;
  const title = catalogueWords(episode.title ?? "");
  // One or two digits alone could be the second episode. "1984" or "24 Hours" cannot.
  if (!/^\d/.test(title) || /^\d{1,2}$/.test(title)) return tail;
  const match = new RegExp("^[ ._]*-[ ._]*" + title.split(" ").join("[ ._-]+"), "iu").exec(tail);
  if (!match) return tail;
  const rest = tail.slice(match[0].length);
  if (!rest) return rest;
  // A release tag can end a title but cannot hide a second number ("24 Hours.BD - 05").
  const tag = /^[ ._[(]+(?:\d{3,4}[pi]|[48]k|web(?:dl|rip)?|[hs]dtv|dvd(?:rip)?|bd(?:rip)?|remux|blu[ ._-]?ray|hevc|[hx]\.?26[45]|mp4|mkv|m4v|webm|avi|mov)\b/i.exec(rest);
  if (!tag || /^[ ._+-]+\d{1,3}(?:$|[ ._-]+(?:mkv|mp4|m4v|webm|avi|mov)\b)/i.test(rest.slice(tag[0].length))) return tail;
  return rest;
}

// Independently of the audio marker, reject a different episode in the listing
// or URL. A separately verified pack is handled by exactAudioMember instead.
export function conflictingEpisode(text: string, episode: Video, allowTitle = false): boolean {
  let titleStart: number | undefined;
  for (const claim of text.matchAll(/(?:s[ ._-]*(\d+)[ ._-]*e(?:p(?:isode)?)?[ ._-]*|(?<![a-z0-9])(\d{1,3})x|(?<![a-z0-9])(?:e|ep|episode)[ ._-]*)(\d+)/gi)) {
    const season = claim[1] ?? claim[2];
    // A numbered file can end its title with "Episode" or "Ep" before a
    // picture tag. Keep bare numbers, E markers and full coordinates strict.
    if (titleStart !== undefined && !season &&
        /^ep(?:isode)?[ ._-]+(?:(?:2160|1440|1080|720|576|540|480|360|240)[pi]|[48]k)(?![a-z0-9])/i.test(text.slice(claim.index)) &&
        !/[\r\n/]/.test(text.slice(titleStart, claim.index))) continue;
    if (allowTitle && season) titleStart = claim.index! + claim[0].length;
    const tail = afterTitle(text.slice(claim.index! + claim[0].length), episode);
    if ((season && +season !== episode.season) || +claim[3] !== episode.episode ||
        /^(?:e\d|[ ._]*(?:[-+&]|to)[ ._]*(?:e|\d))/i.test(tail) || additionalEpisode(tail)) return true;
  }
  return false;
}

const shortEpisode = (name: string, value: string) => /^e$/i.test(name) && /^\d{1,5}$/.test(value);
const signedDeadline = /^[1-9](?:\d{9}|\d{12})$/;

// Coordinates can only corroborate an independently selected episode. Fail closed
// on partial pairs, repeated aliases and an E used as both an index and a deadline.
export function matchesFileQuery(url: URL, episode: Video | null | undefined, policy: "ordinary" | "signed" = "ordinary"): boolean {
  if (!url.search) return true;
  let seenSeason = false, seenEpisode = false, seenE = false, opaqueS = false;
  const fields = policy === "signed" ? new Set<string>() : undefined;
  for (const [name, value] of url.searchParams) {
    const key = name.toLowerCase();
    if (key === "e") {
      if (seenE || (!shortEpisode(key, value) && !signedDeadline.test(value))) return false;
      seenE = true;
    }
    // An opaque signature named s is not a season when there are no coordinates.
    // Keep it in the URL. Never accept it for signed-only file renewal.
    if (!fields && key === "s" && /[a-z]/i.test(value) && /^[a-z0-9_-]{1,2048}={0,2}$/i.test(value)) {
      if (opaqueS) return false;
      opaqueS = true;
      continue;
    }
    if (episode && /^(?:file(?:name)?|name|path)$/.test(key)) {
      if (conflictingEpisode(value, episode)) return false;
      for (const match of value.matchAll(/(?<![a-z0-9])(?:season|s)[ ._-]*(\d+)(?![a-z0-9])/gi)) {
        if (+match[1] !== episode.season) return false;
      }
    }
    if (key === "s" || key === "season") {
      if (seenSeason || !/^\d{1,4}$/.test(value) || +value !== episode?.season) return false;
      seenSeason = true;
    } else if (key === "episode" || shortEpisode(key, value)) {
      if (seenEpisode || !/^\d{1,5}$/.test(value) || +value < 1 || +value !== episode?.episode) return false;
      seenEpisode = true;
    } else if (fields) {
      const expiry = /^(?:e|expires?|expiry|exp)$/.test(key);
      const field = expiry ? "expiry" : key;
      if (fields.has(field) || (expiry ? !signedDeadline.test(value)
        : !/^(?:sig|signature|token)$/.test(key) || !/^[a-z0-9_-]{1,2048}={0,2}$/i.test(value))) return false;
      fields.add(field);
    }
  }
  return seenSeason === seenEpisode && !(opaqueS && seenSeason);
}

/** A signed source may expire during a long pause or the optional cinema intro.
 * Check every declared deadline so a later one cannot conceal an earlier one. */
export function sourceExpired(url: URL, now = Date.now(), episode?: Video | null): boolean {
  for (const [name, value] of url.searchParams) {
    if (episode && shortEpisode(name, value) && matchesFileQuery(url, episode)) continue;
    if (/^(?:e|expires?|expiry|exp)$/i.test(name) && /^\d+$/.test(value)) {
      const expires = Number(value);
      if ((expires < 1e12 ? expires * 1000 : expires) <= now) return true;
    } else if (/^x-(?:amz|goog)-expires$/i.test(name)) {
      const key = name.slice(0, -7).toLowerCase() + "date";
      const starts = [...url.searchParams].filter(([field]) => field.toLowerCase() === key);
      const stamp = starts[0]?.[1]?.match(/^(\d{4})(\d\d)(\d\d)T(\d\d)(\d\d)(\d\d)Z$/);
      if (starts.length !== 1 || !stamp || !/^\d{1,6}$/.test(value) || +value < 1 || +value > 604800) return true;
      const issued = Date.parse(stamp[1] + "-" + stamp[2] + "-" + stamp[3] + "T" + stamp[4] + ":" + stamp[5] + ":" + stamp[6] + "Z");
      if (!Number.isFinite(issued) || issued + Number(value) * 1000 <= now) return true;
    }
  }
  return false;
}

// A long signed code changes letter case and digit runs much more often than
// a readable title. An initial capital followed by lowercase is not a change.
function codeTransitions(value: string) {
  return value.match(/[a-z](?=[A-Z0-9])|[A-Z](?=\d)|\d(?=[a-zA-Z])/g)?.length ?? 0;
}

function opaqueSeasonCode(value: string) {
  return value.length >= 20 && codeTransitions(value) * 100 >= (value.length - 1) * 28;
}

// A fixed-width download key, or one of the three provider playback
// fields, can contain a stray E4, S4 or 3x07. Keep complete coordinates,
// readable folders and labels. Never use the masked path as a locator.
function addressCodeLabels(directory: string) {
  if (!/^\/api\/v1\/debrid\/playback\/[\w-]{43}\/-\/[\w-]{43}\/[\w-]{22}\/$/.test(directory) &&
      !/^\/(?:(?:d|dl|dld|download)\/)?(?:[\w-]{13}|[\w-]{16}|[\w-]{22}|[\w-]{32}|[\w-]{43}|[\w-]{120})\/$/.test(directory)) return directory;
  return directory.replace(/[\w-]{13,}/g, code => {
    if (!/[a-z]/.test(code) || !/[A-Z]/.test(code) ||
        /^(?:ep?\d+|\d+x\d+)[_-]|[_-](?:ep?\d+|\d+x\d+)$/i.test(code) ||
        /s\d+[_-]*e(?:p(?:isode)?)?[_-]*\d+|(?:^|[_-])(?:season|episode|complete|web|sample|trailer|pack|bonus|extras?)(?:[_-]|$)/i.test(code)) return code;
    const changes = codeTransitions(code);
    if (changes < 3 || changes * 5 < code.length - 1) return code;
    return code.replace(/(?<![a-z0-9])(?:e[_-]?\d+|\d{1,3}x\d+|s\d+(?![a-z0-9]))/gi, marker => "_".repeat(marker.length));
  });
}

// Interpret only the labels. Keep the returned URL and every independent
// episode, identity, delivery and signed query check on the original address.
export function providerEpisodeFile(row: Stream, url: URL, episode: Video, renewal = false, advance = false) {
  const end = url.pathname.lastIndexOf("/") + 1;
  const directory = url.pathname.slice(0, end);
  if (url.protocol !== "https:" || url.port || url.hash || url.username || url.password ||
      row.url !== url.href || /%(?:25|2f|5c|23|3f)/i.test(url.pathname) ||
      directory.split("/").some(part => part.length > 4096)) return;
  const proxy = /^\/api\/v1\/proxy\/[eu]\.[\w-]+={0,2}\.[\w-]+={0,2}\/$/.test(directory);
  const playback = /^\/api\/v1\/debrid\/playback\/[\w-]+={0,2}\/-\/[\w-]+={0,2}\/(?:[\w-]+={0,2}\/)?$/.test(directory);
  const engine = !renewal && /^\/api\/v1\/engine\/stream\/[\w-]{20,4096}$/.test(url.pathname);
  const { filename, bingeGroup, videoSize, videoHash } = row.behaviorHints ?? {};
  const sized = typeof videoSize === "number" && Number.isSafeInteger(videoSize) && videoSize > 0;
  const hashed = typeof videoHash === "string" && /^(?!0+$)[a-f0-9]{16}$/i.test(videoHash);
  if (typeof filename !== "string" || filename.length > 1024 || !/\.(?:mp4|m4v|mkv|webm|mov)$/i.test(filename) ||
      (!engine && decodeURIComponent(url.pathname.slice(end)) !== filename)) return;
  const member = /^(.+?)[ ._-]s(\d{1,3})e(\d{1,4})(?=[ ._])/i.exec(filename);
  if (!member || +member[2] !== episode.season || +member[3] !== episode.episode) return;
  const direct = !/(?:^|\/)(?:api|proxy|resolve|redirect|play(?:back)?|debrid|stream|download|requestdl)(?:[./_-]|$)/i.test(directory);
  const kind = proxy ? "proxy" : playback ? "playback" : "direct";
  const webKind = renewal && (playback || direct) && /\.(?:mp4|m4v|mov|webm)$/i.test(filename) &&
    !url.hostname.endsWith(".stremio.rocks") && isWebReady(row) ? kind : undefined;
  // Other browser containers can veto a delivery switch, but only MP4 may
  // move a masked route across hosts or interpret a signed provider code.
  const progressive = !!webKind && /\.mp4$/i.test(filename);
  if (url.search && (!webKind || !matchesFileQuery(url, episode, "signed"))) return;
  // A hash alone can identify a mounted file. Knowing the delivery kind
  // can veto a switch even without permission to ignore a code fragment.
  const numbered = advance && !renewal && (proxy || playback) && !url.search;
  const labelled = numbered && videoSize === undefined && videoHash === undefined &&
    !!resolutionOf({name:filename}) && !!releaseClassScore({name:filename});
  const verified = typeof bingeGroup === "string" && !!bingeGroup.trim() &&
    (sized || (hashed && (proxy || playback) && !url.search) || labelled);
  if (!verified || (url.search && !progressive)) return webKind ? { path: decodeURIComponent(url.pathname), webKind } : undefined;
  // Sentences and readable folders are never codes. Only the two explicit
  // provider formats also have short mixed-case fields and sample-like keys.
  const prefix = engine ? url.pathname : decodeURIComponent(directory);
  let sample = false;
  const labels = addressCodeLabels(prefix).replace(/[\w-]+/g, code => {
    if (!labelled && proxy && code === "sample") { sample = true; return "______"; }
    if (!/(?:s\d{1,4}|sample)(?:[_-]|$)/i.test(code)) return code;
    const compact = (proxy || playback) && /(?:^|[_-])(?:[a-z]\d*[A-Z]|[A-Z]\d+[a-z])[a-zA-Z0-9]?(?=[_-]|$)/.test(code);
    if (!(compact && code.length < 20) && !opaqueSeasonCode(code)) return code;
    // Only the known slots of a fully named new episode can place a
    // random season fragment against either edge of a provider code.
    if (numbered) code = code.replace(/(?<=^|[_-])s\d{1,4}(?![_-]+e(?:p(?:isode)?)?(?![a-z]))(?=[_-]|$)/gi,
      word => "_".repeat(word.length));
    if (labelled) return code;
    return code.replace(/(?<=[a-z0-9][_-])(?:s\d{1,4}(?![_-]+e(?:p(?:isode)?)?(?![a-z]))|sample)(?=[_-][a-z0-9])/gi, word => {
      if (/^sample$/i.test(word)) {
        if (!compact) return word;
        sample = true;
      }
      return "_".repeat(word.length);
    });
  });
  return { path: labels + (engine ? "" : filename), route: url.origin + "/" + kind, webKind,
    masked: labels !== prefix, movable: progressive && sized && !sample };
}

/** A deliberate resume names the video but not a release. Refuse contradictory file labels
 *  without requiring an add-on to supply language or binge metadata for a first selection. */
export function matchesResumeFile(row: Stream, episode: Video | null, title?: string): boolean {
  return matchesDirectFile(row, episode, "incoming", undefined, title);
}

// Random codes are not labels. Keep every readable folder and the file name.
function withoutAddressCodes(path: string, row: Stream) {
  const end = path.lastIndexOf("/") + 1;
  const folders = path.slice(0, end).replace(/^(\/api\/v1\/proxy\/)[eu]\.[\w-]+={0,2}\.[\w-]+={0,2}\//, "$1_/")
    .replace(/\/(?:[a-f0-9]{32}|[a-f0-9]{40}|[a-f0-9]{64}|[a-f0-9]{8}(?:-[a-f0-9]{4}){3}-[a-f0-9]{12})(?=\/)/gi, "/_");
  const leaf = path.slice(end);
  // An opaque delivery ID may start with E and a digit. Only the final ID
  // can stand aside for a separately printed media file. Inspect that file,
  // every other label and the readable folders below as usual.
  const file = row.behaviorHints?.filename;
  if (typeof file === "string" && /\.(?:mp4|m4v|webm|mov|mkv)$/i.test(file) &&
      [row.title, row.description].some(text => typeof text === "string" &&
        text.split(/[\r\n]/).some(line => line.trim() === file)) &&
      /^(?:[a-f0-9]{32}|[a-f0-9]{40}|[a-f0-9]{64}|[a-f0-9]{8}(?:-[a-f0-9]{4}){3}-[a-f0-9]{12})(?:\.(?:mp4|m4v|webm|mov|mkv))?$/i.test(leaf))
    return folders + "_";
  return folders + leaf;
}

// Exempt only the catalogue name in this exact, independently numbered
// or dated file. Keep all folders, suffixes and other members visible.
export function catalogueLabels(row: Stream, episode?: Video | null, title?: string) {
  const keep = (value: string) => value;
  const file = row.behaviorHints?.filename;
  if (typeof title !== "string" || !title || typeof file !== "string" || !file || file.length > 1024 ||
      (!/\b(?:samples?|trailers?|preview|extras?|bonus|packs?|complete)\b/i.test(catalogueWords(title)) &&
        (episode || !/\be$/i.test(catalogueWords(title)))) ||
      !/\.(?:mp4|m4v|webm|mov|mkv)$/i.test(file) || /[\\/\p{Cc}]/u.test(file)) return keep;
  const member = episode ? /^(.+?)[ ._-]+(?:s(\d{1,3})e(\d{1,4})|(\d{1,3})x(\d{1,4}))(?=[ ._])/i.exec(file) :
    /^(.+?)[ ._-]+(?:19|20)\d\d(?=[ ._])/.exec(file);
  if (!member || (episode && (+(member[2] ?? member[4]) !== episode.season ||
      +(member[3] ?? member[5]) !== episode.episode))) return keep;
  const prefix = episode && catalogueWords(member[1]) !== catalogueWords(title)
    ? member[1].replace(/[ ._-]+(?:19|20)\d\d$/, "") : member[1];
  if (catalogueWords(prefix) !== catalogueWords(title)) return keep;
  try {
    if (!row.url || decodeURIComponent(new URL(row.url).pathname.split("/").pop()!) !== file) return keep;
  } catch { return keep; }
  const lower = file.toLowerCase(), rest = file.slice(prefix.length).toLowerCase();
  return (value: string) => value.toLowerCase().replaceAll(lower, () => rest);
}

// Only a separate heading above the printed, independently named file can
// describe its collection. Keep paths, file names and all other labels intact.
export function withoutCollectionHeadings(row: Stream, episode: Video | null): Stream {
  const file = row.behaviorHints?.filename;
  const fields = [row.title, row.description];
  if (!row.url || typeof file !== "string" || file.length > 1024 || /[\\/\p{Cc}]/u.test(file) ||
      fields.some(field => field != null && typeof field !== "string") || !fields.some(field => field?.includes(file)) ||
      !/\.(?:mp4|m4v|webm|mov|mkv)$/i.test(file) || releaseClassScore({name:file}) <= 0) return row;
  const height = resolutionOf({name:file});
  if (!height) return row;
  const marker = episode ? /^(.+?)[ ._-]s(\d{1,3})e(\d{1,4})(?=[ ._])/i.exec(file) :
    /^(.+)[ ._-](?:19|20)\d\d(?=[ ._])/.exec(file);
  if (!marker || (episode ? +marker[2] !== episode.season || +marker[3] !== episode.episode ||
      conflictingEpisode(file, episode) : EPISODE_LABEL.test(file))) return row;
  try {
    const url = new URL(row.url);
    if (url.protocol !== "https:" || url.username || url.password || url.hash ||
        /%(?:25|2f|5c|23|3f)/i.test(url.pathname) || decodeURIComponent(url.pathname.split("/").pop()!) !== file ||
        !matchesFileQuery(url, episode, "signed")) return row;
  } catch { return row; }
  const words = (value: string) => value.toLowerCase().replace(/[ ._-]+/g, " ").trim();
  const title = words(marker[1]);
  const heading = (line: string) => {
    let text = line.trim().replace(/^📦\s*/u, "").toLowerCase();
    const quality = /[ ._]+(\d{3,4}p)$/i.exec(text);
    if (quality) {
      if (resolutionOf({name:quality[1]}) !== height) return false;
      text = text.slice(0,quality.index);
    }
    const prefix = /^(.+?)[ ._-]+(?=s\d|trilogy |complete |collection )/.exec(text);
    if (prefix && words(prefix[1]) === title) text = text.slice(prefix[0].length);
    if (!episode) return /^(?:trilogy pack|complete (?:collection|trilogy)|collection \+ extras)$/.test(text);
    if (/^s\d{1,3}(?:\s+s\d{1,3})+$/.test(text)) {
      return text.split(/\s+/).some(part => +part.slice(1) === episode.season);
    }
    const span = /^s(\d{1,3})e(\d{1,4})\s*-\s*e?(\d{1,4})$/.exec(text);
    if (span) return +span[1] === episode.season && +span[2] > 0 && +span[2] < +span[3] &&
      +span[2] <= episode.episode! && episode.episode! <= +span[3];
    const disc = /^s(\d{1,3})\s+disc\s+[1-9]\d?$/.exec(text);
    if (disc) return +disc[1] === episode.season;
    const count = /^(\d{1,4})\s+of\s+(\d{1,4})$/.exec(text);
    return !!count && +count[1] > 0 && +count[1] === episode.episode && +count[1] <= +count[2];
  };
  const printed = (line: string) => line.trim().replace(/^(?:📄|file:|name:)\s*/iu,"") === file;
  const lines = fields.map(field => field?.split(/(?<=\n)/) ?? []);
  const all = lines.flat();
  if (all.some(line => /\.(?:mp4|m4v|webm|mov|mkv|avi)\b/i.test(line) && !printed(line))) return row;
  const member = all.findIndex(printed);
  if (member < 0) return row;
  // A separate pair of measurements is not a second file. Only ignore
  // the pack total once the URL, printed member and file hint agree.
  const packSize = /^(\s*(?:size:\s*)?\d+(?:\.\d+)?\s*[mg]i?b)\s*[,|·]\s*pack:?\s*\d+(?:\.\d+)?\s*[mgt]i?b(?=\s*$)/i;
  let index = 0;
  const [cleanTitle, description] = lines.map((field, i) => fields[i] == null ? fields[i] :
    field.filter(line => index++ >= member || !heading(line)).map(line => line.replace(packSize, "$1")).join(""));
  return cleanTitle === row.title && description === row.description ? row : { ...row, title:cleanTitle, description };
}

function collectionHeading(line: string, season: number) {
  const range = /(?<![a-z0-9])(?:seasons?|s)[ ._]*0*(\d{1,2})[ ._]*(?:-|to|\+|&|,)[ ._]*(?:seasons?|s)?[ ._]*0*(\d{1,2})(?![a-z0-9])/gi;
  const kept = line.replace(range, (match, from, to) => +from <= season && season <= +to ? " " : match);
  const numbered = kept !== line || new RegExp("(?<![a-z0-9])(?:season|s)[ ._-]*0*" + season + "(?![a-z0-9])").test(line) || /(?<![a-z0-9])complete(?![a-z0-9])/.test(line);
  return numbered ? kept.replace(/(?<![a-z0-9])(?:season[ ._]+)?pack(?![a-z0-9])/g, " ").replace(/(?:\+|&|with|incl(?:uding)?\.?)[ ._]*(?:extras?|bonus)(?![a-z0-9])/g, " ") :
    /^[^\p{L}\p{N}]*season[ ._]+pack[^\p{L}\p{N}]*$/u.test(line) ? " " : kept;
}

// A played link supplies file identity only. It is never reopened after the episode ends.
export function matchesDirectFile(row: Stream, episode: Video | null, use: "played" | "incoming" | "renewal",
  action?: "advance", title?: string): boolean {
  if ("archive" in row || !linkAvailability(row) || row.behaviorHints?.notWebReady ||
      (use !== "renewal" && !isWebReady(row))) return false;
  try {
    const url = new URL(row.url!);
    if (url.username || url.password || !matchesFileQuery(url, episode) ||
        (use !== "played" && sourceExpired(url, Date.now(), episode))) return false;
    // A signed label needs the same query and container proof as a renewal.
    const member = episode && providerEpisodeFile(row, url, episode, use === "renewal" || !!url.search);
    const members = [member?.path ?? decodeURIComponent(url.pathname)];
    for (const [name, value] of url.searchParams) {
      if (/^(?:file(?:name)?|name|path)$/i.test(name)) members.push(value);
    }
    const hints = row.behaviorHints;
    if (!episode && typeof hints?.filename === "string" && /[ ._-](?:19|20)\d\d[ ._]/.test(hints.filename) &&
        typeof hints.bingeGroup === "string" && hints.bingeGroup.trim() && Number.isSafeInteger(hints.videoSize) &&
        (hints.videoSize ?? 0) > 0 && members[0].endsWith("/" + hints.filename)) {
      const start = members[0].lastIndexOf("/") + 1;
      members[0] = addressCodeLabels(members[0].slice(0, start)) + members[0].slice(start);
    }
    members[0] = withoutAddressCodes(members[0], row);
    const listed = row.behaviorHints?.filename;
    const own = episode && typeof listed === "string" && new RegExp("[ ._-]s0*" + episode.season + "e0*" + episode.episode + "(?=[ ._])", "i").test(listed);
    // A heading may describe the collection that holds this exactly named
    // episode. Drop only a season range that includes it and a pack label.
    const headings = (value: string) => !own ? value : value.split("\n").map(line => line.includes(listed.toLowerCase()) || /e\d/.test(line) ? line :
      collectionHeading(line, episode.season!)).join("\n");
    const text = catalogueLabels(row, episode, title)(headings(reportedText(withoutCollectionHeadings(row, episode), "\n")) +
      "\n" + members.join("\n").toLowerCase());
    if (members.some(member => /\.(?:torrent|nzb|rar|zip|7z|tar|tgz)$/i.test(member.trim())) ||
        bounded(text, "sample|trailer|preview|extras?|bonus|pack")) return false;
    for (const match of text.matchAll(/(?<![a-z0-9])(?:season|s)[ ._-]*(\d+)(?![a-z0-9])/g)) {
      if (Number(match[1]) !== episode?.season) return false;
    }
    return episode ? !conflictingEpisode(text, episode, action === "advance" && use !== "renewal") : !EPISODE_LABEL.test(text);
  } catch { return false; }
}

// Extra evidence is only usable for this exact member. A pack label alone, a
// different range, an alternative episode or a second file is insufficient.
function exactAudioMember(stream: Stream, episode: Video, language: string, path: string): boolean {
  const file = stream.behaviorHints?.filename;
  if (typeof file !== "string" || /[\\/\r\n]/.test(file)) return false;
  const member = /^(.+?)[ ._-]s(\d{1,3})e(\d{1,4})(?=[ ._])/i.exec(file);
  if (!member || +member[2] !== episode.season || +member[3] !== episode.episode || !episode.episode) return false;
  const suffix = file.slice(member[0].length);
  if (/^[ ._]*(?:[-+&]|to)[ ._]*(?:e|\d)/i.test(suffix)) return false;
  const untrusted = [member[1], suffix];
  for (const field of new Set([stream.name, stream.title, stream.description])) {
    if (typeof field !== "string" || !field) continue;
    const lines = field.split(/[\r\n]/).map(l => l.trim()).filter(l => l && !/^audio\s*[:=：＝]/i.test(l));
    if (lines[lines.length - 1] === file) {
      lines.pop();
      if (lines.length > 1) return false;
      if (lines.length) {
        const pack = /^(.+?)[ ._-]s(\d{1,3})e(\d{1,4})-e?(\d{1,4})$/i.exec(lines[0]);
        if (!pack || pack[1].toLowerCase() !== member[1].toLowerCase() || +pack[2] !== episode.season ||
            +pack[3] < 1 || +pack[3] > episode.episode || +pack[4] < episode.episode) return false;
      }
    } else untrusted.push(lines.join("\n"));
  }
  const rest = untrusted.join("\n").toLowerCase();
  if (EPISODE_LABEL.test(rest) || UNSUPPORTED_LANGUAGE.test(rest) || SUBTITLE_LABEL.test(rest) ||
      bounded(rest, "sample|trailer|preview|extras?|bonus|episode|season|pack|cc|sdh|multi|dual")) return false;
  if (audioLanguageCodes(rest).some(code => code !== language)) return false;
  for (const [tag] of rest.matchAll(/(?<![a-z0-9])[a-z]{3}(?![a-z0-9])/g)) {
    if (AUDIO_ISO_CODES[tag] && AUDIO_ISO_CODES[tag] !== language) return false;
  }
  const labels = path.endsWith("/" + file) ? path.slice(0, -file.length) : path;
  return !EPISODE_LABEL.test(labels);
}

/** Only unambiguous, instant rows can be considered for automatic playback. A cache
 *  marker on a raw torrent never turns it into a ready HTTP file. */
export function continuityFacts(stream: Stream, episode?: Video | null,
  use: "played" | "incoming" = "played", action?: "advance"): { language: string; tier: "direct" | "cached" } | null {
  return continuityEvidence(stream, episode, false, use, undefined, action);
}

// Only a genuinely absent declaration can use an observed track. Keep every veto
// in the normal parser, including conflicting fields outside the technical tags.
export function englishDirectEvidence(stream: Stream, episode: Video, path: string, seriesPrefix?: string): "declared" | "absent" | null {
  // A filename often occurs in both the description and the hints. Remove the
  // verified title only from copies of that exact file, never from other claims.
  const file = seriesPrefix && stream.behaviorHints?.filename?.toLowerCase();
  const audioText = (text: string) => file && seriesPrefix
    ? text.replaceAll(file, () => file.slice(seriesPrefix.length)) : text;
  const facts = continuityEvidence(stream, episode, true, "played", audioText, "advance");
  if (!facts || facts.tier !== "direct" || (facts.language && facts.language !== "en")) return null;
  const text = audioText(reportedText(stream, "\n") + "\n" + path.toLowerCase());
  const outsideName = [stream.title, stream.description, stream.behaviorHints?.filename, path].join("\n").toLowerCase();
  if (DEBRID_TAG_RE.test(outsideName) || DEBRID_SERVICE_NAME_RE.test(outsideName) ||
      UNSUPPORTED_LANGUAGE.test(text) || SUBTITLE_LABEL.test(text) || isMultiLanguage(text) ||
      bounded(text, "dub|dubbed|subbed|subs?|und|unknown|commentary|multi|dual|fr|es|de|ja|zh|hi|it|ru|pt|ko|ar") ||
      bounded(text, "nl|nld|dut|pl|pol|tr|tur|th|tha|vi|vie|ind|sv|swe|da|dan|fi|fin|nor|nb|nn|cy|cym|wel") ||
      audioLanguageCodes(text).some(code => code !== "en") ||
      /[\u{1f1e6}-\u{1f1ff}]/u.test(text.replace(/🇬🇧|🇺🇸/gu, ""))) return null;
  for (const [tag] of text.matchAll(/(?<![a-z0-9])[a-z]{3}(?![a-z0-9])/g)) {
    if (AUDIO_ISO_CODES[tag] && AUDIO_ISO_CODES[tag] !== "en") return null;
  }
  return facts.language ? "declared" : "absent";
}

// A store abbreviation, subtitle or optional commentary is not a declaration
// of the main audio. Use the same evidence for My audio and episode handoffs.
function withoutSecondaryLanguages(text: string): string {
  return text.replace(/(?<![a-z0-9])it(?=[ ._-]+web[ ._-]*(?:dl|rip|[hx]26[45]|hevc|avc))/g, "")
    .replace(/(?:\b(?:subs?|subtitles?|captions?)|💬)\s+(?:[a-z]{2,12}|vf2)(?![a-z0-9])/gu, "")
    .replace(/(?<![a-z0-9])(?:subs?|subtitles?|captions?)[._-]+((?:[a-z]{2,12}|vf2))(?![a-z0-9])/g,
      (match, token) => episodeGroupLanguage(token) ? "" : match)
    // Providers may print the next audio field on the same line without a separator.
    .replace(/(?<![a-z0-9])(?:sub(?:s|titles?)?|captions?)\s*[:=][^\r\n]*?(?=[\r\n]|(?<![a-z0-9])(?:audio|languages?)\s*[:=]|$)/g, "")
    .replace(/(?<![a-z0-9])(?:sub(?:bed)?[ ._-]*(?:[a-z]{2,12}|vf2)|(?:[a-z]{2,12}|vf2)[ ._-]+(?:subbed|subs?|subtitles?|captions?|commentary))(?![a-z0-9])/g, "");
}

const AUDIO_CHAPTER = /(?:s[ ._-]*\d+[ ._-]*e(?:p(?:isode)?)?[ ._-]*\d+|\d{1,3}x\d+| - \d+)(?![a-z0-9])/i;

// Only split a formatter heading from the exact, independently identified
// final member. Keep each folder visible to the ordinary episode checks.
export function headingLines(field: string | undefined, file?: string) {
  if (!field || !file || !/\.(?:mp4|m4v|mkv|webm|avi|mov)$/i.test(file)) return field;
  // An aggregate heading may name the show in several languages before
  // the season and chapter spans. Keep each name visible for edition checks.
  if (/\bs\d+-\d+e\d+-\d+/i.test(field)) field = field.replace(/\s+\/\s+(?=[^\r\n]*\bs\d+-\d+e\d+-\d+)/ig,"\n");
  if (!field.includes(file)) return field;
  return field.split(/\r?\n/).map(line => {
    const text = line.trimEnd();
    if (!text.endsWith(file)) return line;
    const before = text.slice(0, -file.length);
    const heading = before.replace(/(?:\s*(?:\/|┈*➤|→|»|>|[|•·])|\s+-)\s*$/u, "");
    if (!heading || heading === before) return line;
    return heading.replace(/\/(?=\s*(?:season\s*\d|s\d+|specials?\b|featurettes?\b))/ig, "\n") + "\n" + file;
  }).join("\n");
}

const foldTitle = (text: string) => text.normalize("NFD").replace(/\p{M}/gu, "").replace(/['’]/g,"").replace(/&/g," and ");
export function catalogueWords(value: string) {
  return foldTitle(value.normalize("NFKD").toLowerCase()).replace(/ø/g, "o").replace(/ł/g, "l")
    .replace(/ß/g, "ss").replace(/ı/g, "i").replace(/æ/g, "ae").replace(/œ/g, "oe")
    .replace(/[^\p{L}\p{N}]+/gu, " ").trim();
}

function titleWords(title?: string, episode = false): RegExp | undefined {
  if (!title) return;
  const name = episode ? title.replace(/\s+(?:\(\d+\)|part\s+\d+)$/i, "") : title;
  const words = foldTitle(name.toLowerCase()).match(/[\p{L}\p{N}]+/gu);
  if (words?.length) return new RegExp("(?<![\\p{L}\\p{N}])" + words.join("[^\\p{L}\\p{N}]+") + "(?![\\p{L}\\p{N}])", "u");
}

function episodeAudioLabel(word: string) {
  const code = episodeGroupLanguage(word);
  if (code !== undefined) return LANGUAGE_TOKENS.find(([id]) => id === code)?.[1][0] ?? word;
}

// The shared audio parser folds case. Keep the release badges in the slot
// after a chapter number distinct from ordinary words in that chapter's title.
function chapterBadges(row: Stream, file?: string) {
  const badges = new Set<string>();
  for (const field of [row.name, row.title, row.description, row.behaviorHints?.filename, file]) {
    if (typeof field !== "string") continue;
    for (const line of field.split(/[\r\n/]/)) {
      const chapter = AUDIO_CHAPTER.exec(line);
      if (!chapter) continue;
      const tail = line.slice(chapter.index + chapter[0].length).split(TECHNICAL_TAGS_START_RE,1)[0];
      for (const word of tail.match(/[\p{L}\p{N}]+/gu) ?? []) {
        if (/^[a-z]?[A-Z][A-Z0-9]{1,14}$/.test(word)) badges.add(word.toLowerCase());
      }
    }
  }
  return badges;
}

function pictureAudio(text: string, badges?: ReadonlySet<string>) {
  const height = /(?<![a-z0-9])(?:2160|1080|720|480)[pi]?(?![a-z0-9])/.exec(text);
  const labels: string[] = [];
  if (height) {
    // Retain dotted codecs and channel layouts as one technical tag.
    const words = text.slice(0, height.index).match(/[hx]\.26[45]|(?:aac|e?ac3|ddp?)?[1-9]\.[01](?:\.[246])?|[\p{L}\p{N}]+/gu) ?? [];
    let technical = false, phrase = false, claim = "";
    for (const word of words.reverse()) {
      const label = word.length >= 3 && episodeAudioLabel(word);
      if (label) {
        labels.push(label);
        claim = word;
      } else if (badges?.has(word) || AUDIO_FORMAT.test(word) || audioFormatTag(word) || videoCodecTag(word) ||
          hdrLabel(word) || isDolbyVisionDisplay(word) || /^(?:proper|repack|sdr|(?:8|10|12)bit|audio|languages?)$/.test(word) ||
          /^(?:amzn|nf|dsnp|atvp|hulu|hmax|web|dl|webrip|bluray)$/.test(word)) {
        technical = true;
      } else {
        phrase = true;
        break;
      }
    }
    // A phrase like "Going Dutch" or a name like "Ben" needs independent
    // evidence. Keep release badges, technical context and mixed audio.
    if (badges && !technical && labels.length === 1 && !badges.has(claim) &&
        (phrase || Object.prototype.hasOwnProperty.call(AUDIO_ISO_CODES, claim))) labels.length = 0;
  }
  return { tags:height ? text.slice(height.index) : text, labels };
}

// Keep the original technical and episode evidence in the season heading.
export function seasonAudio(tail: string) {
  const { labels } = pictureAudio(withoutSecondaryLanguages(tail.toLowerCase()));
  return [tail, ...labels].join(" ");
}

function episodeAudioSuffix(prefix: string, suffix: string, title: RegExp | undefined, badges: ReadonlySet<string>): string {
  if (title) {
    const folded = foldTitle(suffix), named = title.exec(folded);
    if (named && !/[\p{L}\p{N}]/u.test(folded.slice(0, named.index))) suffix = folded.slice(named.index + named[0].length);
  }
  // GERMAN.DL states dual audio with only German identified. WEB-DL
  // is a source tag and says nothing about a second spoken language.
  const { tags, labels } = pictureAudio(suffix.replace(/(?<![a-z0-9])german\.dl(?![a-z0-9])/g, "german.dual"), badges);
  // Only an explicit, separated field may contribute a language from
  // ahead of the series name, as in "Audio: French > Show.S01E02...".
  const leading = /^[\s\p{Extended_Pictographic}\uFE0F]*(?:folder|audio|languages?)\b[\s:=]*([\p{L}\p{N}]+)\s*[>»→|•·]/u.exec(prefix);
  const field = leading && episodeAudioLabel(leading[1]);
  if (field) labels.push(field);
  return [tags, ...labels].join(" ");
}

type EpisodeContext = { video: Video; series?: string };

// Match a whole title in a presentation position, not in an Audio field
// or in a technical suffix. A formatter can join or separate its words.
function episodeAudioText({series, video}: EpisodeContext) {
  const key = (value: string) => foldTitle(value.toLowerCase()).replace(/^[^\p{L}\p{N}]+/u,"").replace(/^the[ ._-]+/,"")
    .replace(/[^\p{L}\p{N}]+/gu,"");
  const withoutYear = (text: string) => text.replace(/[ ._(-]+(?:19|20)\d\d\)?[ ._-]*$/,"");
  const show = key(withoutYear(series ?? "")), title = key(video.title || video.name || "");
  return (line: string, file?: string) => {
    // The credit after the technical tags is not an audio field.
    // A preceding .Dutch-Team language slot remains visible.
    if (AUDIO_CHAPTER.test(line)) line = line.replace(/-[a-z][a-z0-9_]{1,39}(?=\.(?:mkv|mp4|m4v|webm|avi|mov)$)/i, "");
    line = line.replace(/(?<![a-z0-9])(?:vostfr|korsub|legendado)(?![a-z0-9])/gi, " ");
    if (/^\s*🔊/u.test(line)) return line.replace(/^\s*🔊\s*/u,"audio: ");
    const marker = /(?<![a-z0-9])(?:s(?:easons?[ ._:-]*)?\d+(?:[ ._-]*ep?\d+)?|\d+x\d+|ep?\d+)(?![a-z0-9])/i.exec(line);
    const before = line.slice(0,marker?.index);
    const prefix = before.replace(/^[^\p{L}\p{N}]*?(?:title\s*:|🎬|📺)\s*/iu,"").trim();
    const name = key(withoutYear(prefix));
    if (!marker) {
      if (name && (name === show || name === title) && (prefix !== line.trim() || /\p{L}\s+\p{L}/u.test(prefix))) return "";
      return line;
    }
    const after = line.slice(marker.index+marker[0].length);
    // The printed title may join the catalogue and the verified member's
    // local name. Only suppress a pair of whole names in the title slot.
    if (typeof file === "string" && show && name !== show && name.includes(show)) {
      const leaf = file.slice(file.lastIndexOf("/") + 1);
      const chapter = AUDIO_CHAPTER.exec(leaf);
      const local = chapter && key(withoutYear(leaf.slice(0,chapter.index)));
      if (local && (name === local + show || name === show + local ||
          name === local + "aka" + show || name === show + "aka" + local)) return marker[0] + after;
    }
    const repeated = show && name === show && /^\s*[•·|]/.test(after) && key(after) === show;
    return (show && name === show ? "" : before) + marker[0] + (repeated ? "" : after);
  };
}

// A bracketed language on a season heading is independent of any
// translated show name. Never read the team's credit in a filename.
export function seasonBadge(line: string) {
  const tag = /^(?:www\.\S+\s+-\s+)?\[([\p{L}]{3,})\]\s+.*?(?<![a-z0-9])s(?:easons?[ ._-]*)?\d+(?![a-z0-9])/iu.exec(line.trim());
  return tag && episodeAudioLabel(tag[1].toLowerCase());
}

// Keep the catalogue context local to My audio. Other filters and the visible
// source list must still receive the provider's original text.
function episodeAudioFields(context: EpisodeContext) {
  const read = episodeAudioText(context);
  const series = titleWords(context.series);
  const title = titleWords(context.video.title || context.video.name, true);
  return (field: string, file: string | undefined, badges: ReadonlySet<string>) => headingLines(field, file)!.split(/\r?\n/).map(line => {
    const badge = seasonBadge(line);
    line = read(line, file);
    const chapter = AUDIO_CHAPTER.exec(line);
    const prefix = line.slice(0, chapter?.index);
    const clean = chapter && series ? foldTitle(prefix).replace(series, "") : prefix;
    if (!chapter) {
      const season = /(?<![a-z0-9])s(?:eason[ ._-]*)?\d+(?![a-z0-9])/.exec(clean);
      return season ? clean.slice(0, season.index) + seasonAudio(clean.slice(season.index)) +
        (badge ? " audio: " + badge : "") : line;
    }
    const suffix = line.slice(chapter.index + chapter[0].length);
    const tag = clean.trim(), label = tag.length >= 3 && clean !== prefix && episodeAudioLabel(tag);
    return [clean, chapter[0], episodeAudioSuffix(prefix, suffix, title, badges), label ? "audio: " + label : ""].join(" ");
  }).join("\n");
}

// This release has already played. Read only technical tags and explicit audio fields:
// an episode title, subtitle language or unreadable rendition is not an audio veto.
export function episodeMemberFacts(stream: Stream, episode: Video, path: string, series?: string) {
  const tier = instantTier(stream, qualityText(stream));
  if (!tier || !linkAvailability(stream)) return null;
  const file = episodeFileFacts(stream, episode, path, series);
  return file && { ...file, tier };
}

// When the full named-member check isn't available, keep the neighbouring
// number visible as a potential double episode.
function withoutChapterAnnotation(text: string, episode?: Video) {
  return text.replace(/(s[ ._-]*\d+[ ._-]*e(?:p(?:isode)?)?[ ._-]*\d+|\b\d{1,3}x\d+)[ ._\t-]*\(e(\d+)\)/gi,
    (match, chapter, extra) => episode && +extra === episode.episode! + 1 ? match : chapter);
}

/** Coordinates and audio declarations shared with a separately verified desktop file. */
export function episodeFileFacts(stream: Stream, episode: Video, path: string, series?: string) {
  const parts = path.toLowerCase().split("/");
  const tail = parts.slice(-2);
  // A hex storage folder can start with an E. Never strip versioned episode
  // numbers (e.g. E03v2) from the filename or any add-on declarations.
  if (tail.length > 1 && /^e\d+[a-df][a-f0-9]+$/.test(tail[0])) tail.shift();
  if (tail.length > 1 && /^[a-z]{2}$/.test(tail[0])) tail.shift();
  const text = reportedText(stream, "\n") + "\n" + tail.join("/");
  // An explicitly auxiliary-only track cannot stand in for missing main audio.
  // Keep incidental subtitle and optional commentary descriptions separate.
  if (/\b(?:commentary|audio[ ._-]+descriptions?|descriptive[ ._-]+audio)(?:[ ._-]+track)?[ ._-]+only\b/.test(text) ||
      /\bonly[ ._-]+(?:[a-z]+[ ._-]+){0,2}(?:commentary|audio[ ._-]+descriptions?|descriptive[ ._-]+audio)\b/.test(text)) return null;
  // A deep folder can still name a different episode explicitly. Ignore bare
  // storage identifiers there, including same-length strings with a digit prefix.
  const folders = parts.slice(0, -2).filter(part => /s[ ._-]*\d+[ ._-]*e\d+|\b\d{1,3}x\d+|^(?:season|s)[ ._-]*\d+(?![a-z0-9])/.test(part));
  // UUID components can look like episode labels. A parenthesized absolute number
  // after an explicit season/episode is an annotation, never a second file.
  const coordinates = withoutChapterAnnotation([text, ...folders].join("\n").replace(/\b[a-f0-9]{8}-(?:[a-f0-9]{4}-){3}[a-f0-9]{12}\b/g, "")
    .replace(/\[[a-f0-9]{8}\]/g, "")
    // Between a chapter number and a title, "-" and "To" need not be
    // range markers. Leave other chapter numbers and bare ranges visible.
    .replace(/(s[ ._-]*\d+[ ._-]*e\d+|\b\d{1,3}x\d+)[ ._]*(?:-|to)[ ._]*(?=e(?!\d)|\d{3,4}[pi]|\d+(?:[.,]\d+)?[ \t]*[kmgt]i?b\b|\d[ \t]+\p{L}|\d{3,5}[ \t]+-[ \t]+\p{L})/gu, "$1 "));
  if (conflictingEpisode(coordinates, episode, true)) return null;
  for (const claim of coordinates.matchAll(/(?<![a-z0-9])(?:(\d+)(?:st|nd|rd|th)[ ._-]+season|(?:season|s)[ ._-]*(\d+))(?![a-z0-9])/g)) {
    if (+(claim[1] ?? claim[2]) !== episode.season) return null;
  }
  const title = (episode.title || episode.name)?.trim().toLowerCase();
  const extra = /^[ ._-]+(samples?|trailers?|preview|extras?|bonus)(?![a-z0-9])/;
  const standalone = /^(?:[ ._()[\]-]*(?:\d{3,4}[pi]?|4k|uhd|web|blu[ ._-]*ray|[hx]26[45]|hevc|mp4|mkv|m4v|webm|avi|mov)(?![a-z0-9])|[ ._-]*$)/;
  const episodeTitle = titleWords(title, true);
  const read = episodeAudioText({ video:episode, series });
  const badges = chapterBadges(stream, path);
  let bonus = false;
  const tags = text.split(/[\r\n/]/).map(line => {
    // A trailing clip marker may look like the release team's credit.
    // Check the original member before stripping that credit for audio.
    if (AUDIO_CHAPTER.test(line) && /[-_](?:samples?|trailers?|preview|extras?|bonus)\.(?:mkv|mp4|m4v|webm|avi|mov)$/.test(line)) bonus = true;
    const audio = read(withoutSecondaryLanguages(line), stream.behaviorHints?.filename ?? tail[tail.length-1]);
    // A show name can itself include a year or a language.
    const numbered = AUDIO_CHAPTER.exec(audio);
    let suffix = numbered ? audio.slice(numbered.index + numbered[0].length) : audio;
    const heading = numbered && extra.exec(suffix);
    if (heading) {
      suffix = suffix.slice(heading[0].length);
      if (standalone.test(suffix) && title !== heading[1]) bonus = true;
    }
    if (numbered) suffix = episodeAudioSuffix(audio.slice(0, numbered.index), suffix, episodeTitle, badges);
    // Unpunctuated prose may contain "It" or "de". A full language name
    // still counts unless it belongs to a distinct episode title.
    if (!/\b(?:audio|lang(?:uage)?|dub(?:bed)?|multi|dual|only|subs?|commentary)\b/.test(suffix)) {
      if (numbered && /^\s+-\s+\p{L}+(?:\s+\p{L}+){2,}$/u.test(suffix)) return "";
      if (/^[\p{L}'’]+(?:\s+[\p{L}'’]+){2,}$/u.test(suffix)) return suffix.replace(/\b[a-z]{2}\b/g, "");
    }
    // A multi-word chapter title can end in "Pack" even without a picture
    // label. Keep standalone pack claims, season packs and range vetoes.
    return technicalTags(numbered && !bounded(suffix, "season|complete|batch")
      ? suffix.replace(/(\p{L}{2,}[ ._-]+)pack(?=[ ._-]+(?:web[ ._-]?(?:dl|rip)|blu[ ._-]?ray|[hx]26[45]|hevc)\b)/u, "$1") : suffix);
  }).join("\n");
  if (bonus || bounded(tags, "samples?|trailers?|preview|extras?|bonus|pack|commentary")) return null;
  const languages = new Set(audioLanguageCodes(tags));
  for (const [flag, code] of resumeFlags) if (tags.includes(flag)) languages.add(code);
  // A service can put the language badge before the height. Require the
  // entire prefix to be labels, so title words never become a track claim.
  const prefix = read((stream.name ?? "").toLowerCase()).split(TECHNICAL_TAGS_START_RE, 1)[0]
    .replace(DEBRID_TAG_RE, "").replace(/[✅⚡🌐•]/gu, " ").trim();
  const labels = prefix.split(/[\s,|+]+/).map(episodeGroupLanguage);
  if (!labels.includes(undefined)) for (const code of labels) if (code) languages.add(code);
  for (const [token] of tags.matchAll(/(?<![a-z0-9])[a-z][a-z0-9]{1,11}(?![a-z0-9])/g)) {
    if (Object.prototype.hasOwnProperty.call(episodeAudioLabels, token)) languages.add(episodeAudioLabels[token]);
    else if (Object.prototype.hasOwnProperty.call(AUDIO_ISO_CODES, token)) languages.add(AUDIO_ISO_CODES[token]);
    else if (LANGUAGE_TOKENS.some(([code]) => code === token)) languages.add(token);
  }
  const mixed = isMultiLanguage(tags) || languages.size > 1;
  const service = DEBRID_TAG_RE.exec(text)?.[1];
  return { languages, mixed, service };
}

export function conflictingResolutions(stream: Stream) {
  const measures = measurementText(stream);
  const sizes = new Set<string>();
  for (const match of measures.matchAll(HEIGHT)) if (isHeight(measures, match)) sizes.add(match[1]);
  if (bounded(measures, "4k|uhd")) sizes.add("2160");
  return sizes.size > 1;
}

function continuityEvidence(stream: Stream, episode: Video | null | undefined, allowAbsent: boolean,
  use: "played" | "incoming", audioText?: (text: string) => string, action?: "advance") {
  if (hasArchive(stream)) return null;
  const text = qualityText(stream);
  const tier = instantTier(stream, text);
  if (!tier) return null;
  if (stream.infoHash !== undefined && (typeof stream.infoHash !== "string" ||
    !/^[a-f0-9]{40}$/i.test(stream.infoHash) || !Number.isSafeInteger(stream.fileIdx) || stream.fileIdx! < 0)) return null;
  if (conflictingResolutions(stream)) return null;
  const tags = streamTechnicalTags(stream, audioText ? text => withoutRowNoise(audioText(text)) : withoutRowNoise);
  if (isMultiLanguage(tags) || bounded(tags, "(?:hard|soft)?sub(?:s|bed|titles?)?|vostfr|korsub|legendado")) return null;
  if (bounded(text, "dub|dubbed") && isMultiLanguage(text)) return null;
  // A second language outside the row parser's supported set is still a conflict.
  if (UNSUPPORTED_LANGUAGE.test(tags)) return null;
  const languages = audioLanguageCodes(tags);
  let path = "";
  if (stream.url && (episode || stream.url.includes("?"))) {
    try {
      const url = new URL(stream.url);
      if (!matchesFileQuery(url, episode) || (use === "incoming" && sourceExpired(url, Date.now(), episode))) return null;
      if (episode) path = providerEpisodeFile(stream, url, episode)?.path ?? decodeURIComponent(url.pathname);
    } catch { return null; }
  }
  if (episode) {
    const track = episodeAudio(stream);
    if (track === null || (track && languages.some(code => code !== track.language))) return null;
    if (track?.standalone && (!languages.length || EPISODE_LABEL.test(text))) {
      if (!exactAudioMember(stream, episode, track.language, path)) return null;
      if (!languages.length) languages.push(track.language);
    } else if (conflictingEpisode(withoutChapterAnnotation(text, episode), episode, action === "advance") ||
        conflictingEpisode(withoutChapterAnnotation(path, episode), episode, action === "advance")) return null;
  }
  if (allowAbsent && !languages.length) {
    return { language: "", tier };
  }
  if (languages.length !== 1) return null;
  for (const [token] of tags.matchAll(/(?<![a-z0-9])[a-z]{3}(?![a-z0-9])/g)) {
    const code = AUDIO_ISO_CODES[token];
    if (code && code !== languages[0]) return null;
  }
  return { language: languages[0], tier };
}

const RANGE_TAGS: ReadonlySet<string> = new Set(["DV", "HDR10+", "HDR10", "HDR"]);
const AUDIO_TAGS: ReadonlySet<string> = new Set(["Atmos", "TrueHD", "DTS-HD MA", "DTS-HD", "DTS", "DD+", "DD", "AAC"]);
const CHANNEL_TAGS: ReadonlySet<string> = new Set(["7.1", "5.1"]);
const CLASS_TAGS: ReadonlySet<string> = new Set(["Remux", "BluRay", "WEB"]);
const CODEC_TAGS: ReadonlySet<string> = new Set(["HEVC", "AV1", "H.264"]);
const JUNK_WORDS: ReadonlyMap<string, string> = new Map([
  ["CAM", "CAM"],
  ["TS", "TELESYNC"],
  ["TC", "TELECINE"],
  ["SCR", "SCREENER"],
  ["Workprint", "WORKPRINT"],
  ["R5", "R5"],
  ["Upscaled", "UPSCALED"],
]);
const MAX_RANGE_PILLS = 2;
const FACTS_SEPARATOR = " · ";

/** What one source row shows after the add-on and TORRENT badges. */
export interface SourceRowFacts {
  /** The quality pill ("4K", "1080p"), or null when the quality is unknown: no pill. */
  quality: string | null;
  /** Up to two range pills, then the audio pill ("ATMOS 7.1") or a plain junk word ("TELESYNC"). */
  pills: string[];
  /** Source class, codec, size, seeders (torrents only) and the advertised audio languages. */
  facts: string[];
  /** The facts joined for the row's quiet line, empty when there are none. */
  factsLine: string;
  /** Legacy cross-client parsing includes direct links. Display rows require account evidence instead. */
  showsCached: boolean;
  linkLabel?: "Web link" | "Instant per add-on";
  /** Optional player guidance. Never part of a saved badge. */
  reason?: string;
}

/** The viewer's audio languages first, in the viewer's own order, then the rest in sorted order. */
function viewerLanguageFirst(codes: string[], viewerLangs: string | readonly string[]): string[] {
  const given = typeof viewerLangs === "string" ? [viewerLangs] : viewerLangs;
  const viewer = [...new Set(given.map((code) => code.trim().toLowerCase()))];
  const lead = viewer.filter((code) => codes.includes(code));
  return [...lead, ...codes.filter((code) => !lead.includes(code))];
}

/** The language a row lists first: the audio language setting, or the browser's own language when that
 *  setting is Original (""), the way the apps fall back to the device languages. "" when neither is known. */
export function rowViewerLanguage(audioLang: string): string {
  const browser = typeof navigator === "undefined" ? "" : navigator.language || navigator.languages?.[0] || "";
  return languageSubtag(audioLang) || languageSubtag(browser);
}

/** "en-GB" and "pt_BR" read as "en" and "pt". */
function languageSubtag(tag: string): string {
  return tag.trim().toLowerCase().split(/[-_]/)[0] ?? "";
}

/** One parse of a stream into its row pills and facts. `viewerLang` (see rowViewerLanguage, "" when none), or
 *  a list of the viewer's languages in their order, leads the advertised language codes. */
export function rowFacts(s: Stream, viewerLang: string | readonly string[] = "",
  display?: "live"): SourceRowFacts {
  const t = rowText(s);
  const tags = flavorTagsIn(s, t);
  const label = qualityLabel(s);
  const junkWord = tags.map((tag) => JUNK_WORDS.get(tag)).find((word) => word !== undefined) ?? null;
  const format = tags.find((tag) => AUDIO_TAGS.has(tag));
  const channels = tags.find((tag) => CHANNEL_TAGS.has(tag));
  // The audio pill names a format, with its channels when known; channels alone draw no pill.
  const audioPill = format ? [format.toUpperCase(), channels].filter((part) => part).join(" ") : "";
  const lastPill = junkWord ?? audioPill;
  const pills = [...tags.filter((tag) => RANGE_TAGS.has(tag)).slice(0, MAX_RANGE_PILLS), ...(lastPill ? [lastPill] : [])];

  const measures = withoutRowNoise(measurementText(s));
  const size = statedSize(measures)?.label ?? null;
  // Retain the shared v1 parser for ordering and fixtures. Web only receives cache hits.
  // An absent hit or an add-on's text cannot establish an uncached swarm for this viewer.
  const seeders = !display && isTorrent(s) ? displaySeedersIn(measures) : null;
  const languages = viewerLanguageFirst(audioLanguageCodes(streamTechnicalTags(s, withoutRowNoise)), viewerLang);
  const facts = [
    ...tags.filter((tag) => CLASS_TAGS.has(tag)),
    ...tags.filter((tag) => CODEC_TAGS.has(tag)),
    ...(size ? [size] : []),
    ...(seeders !== null ? [seedersText(seeders)] : []),
    ...(languages.length ? [languages.map((code) => code.toUpperCase()).join(" ")] : []),
  ];
  return {
    quality: label === "Other" ? null : label,
    pills,
    facts,
    factsLine: facts.join(FACTS_SEPARATOR),
    showsCached: !display && tags.includes("Cached"),
    ...(display && s.url && /^https?:\/\//i.test(s.url) && !s.ytId && !s.externalUrl
      ? { linkLabel: linkAvailability(s) ?? "Web link" } : {}),
  };
}

// ---- Spoken row facts (the row's screen reader label) -------------------------------------------

const SPOKEN_FORMATS: ReadonlyMap<string, string> = new Map([
  ["DV", "Dolby Vision"],
  ["HDR10+", "HDR10 plus"],
  ["ATMOS", "Dolby Atmos"],
  ["TRUEHD", "Dolby TrueHD"],
  ["DTS-HD MA", "DTS-HD Master Audio"],
  ["DD+", "Dolby Digital Plus"],
  ["DD", "Dolby Digital"],
  ["CAM", "cam"],
  ["TELESYNC", "telesync"],
  ["TELECINE", "telecine"],
  ["SCREENER", "screener"],
  ["WORKPRINT", "workprint"],
  ["UPSCALED", "upscaled"],
  ["BluRay", "Blu-ray"],
  ["WEB", "web"],
]);
const LANGUAGE_NAMES: ReadonlyMap<string, string> = new Map([
  ["AR", "Arabic"],
  ["DE", "German"],
  ["EN", "English"],
  ["ES", "Spanish"],
  ["FR", "French"],
  ["HI", "Hindi"],
  ["IT", "Italian"],
  ["JA", "Japanese"],
  ["KO", "Korean"],
  ["PT", "Portuguese"],
  ["RU", "Russian"],
  ["ZH", "Chinese"],
]);

function spokenPiece(piece: string): string {
  const audio = /^(.+) ([57]\.1)$/.exec(piece);
  if (audio) return `${SPOKEN_FORMATS.get(audio[1]) ?? audio[1]} ${audio[2]}`;
  const size = /^([0-9.]+) (GB|MB)$/.exec(piece);
  if (size) return `${size[1]} ${size[2] === "GB" ? "gigabytes" : "megabytes"}`;
  const codes = piece.split(" ");
  if (codes.every((code) => LANGUAGE_NAMES.has(code))) {
    return codes.map((code) => LANGUAGE_NAMES.get(code) ?? code).join(", ");
  }
  return SPOKEN_FORMATS.get(piece) ?? piece;
}

/** The row's pills and facts with formats spelled out for a screen reader, in the Apple rows' words:
 *  "Dolby Vision, HDR10 plus, Dolby Atmos 5.1, web, HEVC, 18.4 gigabytes, 212 seeders, English, Spanish". */
export function spokenRowFacts(facts: SourceRowFacts): string {
  return [...facts.pills, ...facts.facts].map(spokenPiece).join(", ");
}

// ---- Source filtering (the Streams settings group) ----------------------------------------------

/** CAM / telesync / screener markers - hidden by the Safety filter (moderate+). */
const CAM_RE = /(?<![a-z0-9])(?:cam|cam[ .\-_]?rip|hdcam|ts|telesync|tele[ .\-_]?cine|tc|hdts|scr|screener|workprint|wp)(?![a-z0-9])/;

/** Only inspect the technical tags after the title and year or episode. */
export function cinemaCopy(tags: string): boolean {
  // These are only the technical tags. A WEB-DL label must not cancel
  // out a separate CAM marker when looking for a replacement.
  if (CAM_RE.test(tags)) return true;
  const junk = junkClass(tags);
  return junk !== null && junk !== "R5" && junk !== "Upscaled";
}

/** Outright fake / spam markers - hidden by the Safety filter at the strict level. */
const FAKE_RE = /(?<![a-z0-9])(?:fake|spam|virus|password)(?![a-z0-9])/;

function isAV1(t: string): boolean {
  return /(?<![a-z0-9])av1(?![a-z0-9])/.test(t);
}

function isHDRish(t: string): boolean {
  return hdrLabel(t) !== null || isDolbyVisionDisplay(t);
}

/** A torrent source advertising zero seeders (so it would never start). Torrents are unplayable on web
 *  regardless, but this still prunes them from the surfaced (greyed) list when the user asks. */
function isDeadTorrent(s: Stream): boolean {
  if (!isTorrent(s)) return false;
  const t = measurementText(s);
  return /(?<![a-z0-9])0\s*(?:seed|seeds|seeders|peers)(?![a-z0-9])/.test(t) || /👤\s*0(?![0-9])/.test(t);
}

const claimed = (matchers: ReadonlyArray<(t: string) => boolean>, t: string): boolean => matchers.some((claims) => claims(t));

/** Country flags in the text: a flag is a pair of regional indicator symbols, whatever the country. */
function flagCount(t: string): number {
  let symbols = 0;
  for (const char of t) {
    const code = char.codePointAt(0) ?? 0;
    if (code >= 0x1f1e6 && code <= 0x1f1ff) symbols++;
  }
  return Math.floor(symbols / 2);
}

/** A release naming several audio languages: multi or dual, two languages, or two flags. */
function isMultiLanguage(t: string): boolean {
  if (t.includes("multi") || t.includes("dual")) return true;
  if (ANY_LANGUAGE_MATCHERS.filter(([, matchers]) => claimed(matchers, t)).length >= 2) return true;
  return flagCount(t) >= 2;
}

/** The release clearly has one audio language that is not the viewer's (languageScore < 0 in the Apple app). A
 *  release naming the viewer's language, several languages or none is kept, and so is everything when the
 *  viewer's language is one the parser cannot read. Only the technical tags count (streamTechnicalTags, as the
 *  row facts read them), so a title word is no claim. */
function singleForeignAudio(s: Stream, viewerLang: string, episodeFields?: (text: string) => string): boolean {
  const viewer = ANY_LANGUAGE_MATCHERS.find(([code]) => code === viewerLang);
  // Check for the viewer's language and multilingual audio only after
  // removing subtitle claims from each independently supplied field.
  const labels: string[] = [];
  const [name, rest] = nameAndRest(s, text => {
    const clean = withoutSecondaryLanguages(text);
    const field = episodeFields ? episodeFields(clean) : clean;
    // A separate audio list may precede the filename and its resolution.
    for (const label of field.matchAll(/(?<![a-z0-9])(?:audio|languages?)\s*[:=]([^\r\n·•]*)/g)) labels.push(label[1]);
    return field;
  });
  const audio = name + " " + rest;
  if ((!viewer && !episodeFields) || (viewer && claimed(viewer[1], audio)) || isMultiLanguage(audio)) return false;
  const tags = [releaseTags(name, rest), ...labels].join(" ");
  if (!episodeFields && !UNSUPPORTED_LANGUAGE.test(tags)) {
    return AUDIO_LANGUAGE_MATCHERS.some(([code, matchers]) => code !== viewerLang && claimed(matchers, tags));
  }
  const languages = new Set(audioLanguageCodes(tags));
  const names = episodeFields ? episodeAudioLabels : episodeLanguages;
  for (const [token] of tags.matchAll(/(?<![a-z0-9])[a-z][a-z0-9]{1,11}(?![a-z0-9])/g)) {
    if (Object.prototype.hasOwnProperty.call(names, token)) languages.add(names[token]);
  }
  return languages.size === 1 && !languages.has(viewerLang);
}

/** The Hide or Require field as one case-insensitive pattern, or null when it is empty or does not compile (a
 *  broken pattern filters nothing, as in the apps). */
function userPattern(raw: unknown): RegExp | null {
  const pattern = typeof raw === "string" ? raw.trim() : "";
  if (!pattern) return null;
  try {
    return new RegExp(pattern, "i");
  } catch {
    return null;
  }
}

function csvWords(raw: string): string[] {
  return raw
    .split(",")
    .map((w) => w.trim().toLowerCase())
    .filter(Boolean);
}

const negated = (text: string, index: number): boolean =>
  /(?:^|[^a-z0-9])(?:no|not|without|non)[ ._-]*$/.test(text.slice(Math.max(0, index - 24), index));
const LOW_QUALITY_TAG = /(?<![a-z0-9])(?:hd[ ._-]?cam(?:[ ._-]?rip)?|cam[ ._-]?rip|hd[ ._-]?ts|tele[ ._-]?(?:sync|cine)|screener|workprint|sdtv)(?![a-z0-9])/g;
const SHORT_QUALITY_TAG = /(?<![a-z0-9])(?:sd|cam|ts|tc|scr|wp)(?![a-z0-9])/g;
const RELEASE_START = /(?<![a-z0-9])(?:(?:19|20)\d\d|(?:2160|1440|1080|720|576|540|480|360|240)[pi]|4k|uhd)(?![a-z0-9])/;

/** Automatic choices only. Short markers inside a title, a .ts container, a size and SDR are not release tags. */
export function automaticQualityAllowed(stream: Stream, episode?: Video): boolean {
  if (hasArchive(stream)) return false;
  for (const field of [stream.name, stream.title, stream.description, stream.behaviorHints?.filename]) {
    if (typeof field !== "string") continue;
    const text = withoutRowNoise(lowerText([field]).replace(/\.ts(?=\.[a-z0-9])/g, " ts")).trim();
    for (const height of text.matchAll(HEIGHT)) {
      if (Number(height[1]) <= 576 && isHeight(text, height) && !negated(text, height.index) &&
          (height[0] !== height[1] || Number(height[1]) >= 480)) return false;
    }
    for (const tag of text.matchAll(LOW_QUALITY_TAG)) if (!negated(text, tag.index)) return false;
    const start = text.search(RELEASE_START);
    for (const tag of text.matchAll(SHORT_QUALITY_TAG)) {
      if (negated(text, tag.index)) continue;
      const rest = text.slice(tag.index + tag[0].length);
      // A chapter can be called "Cam". Match only its complete catalogue
      // title between the episode number and an independent picture tag.
      if (episode && tag[0] === (episode.title || episode.name)?.trim().toLowerCase() &&
          /s\d+e\d+[ ._-]+$/.test(text.slice(0,tag.index)) && /^[ ._-]+(?:2160|1440|1080|720)p\b/.test(rest)) continue;
      if (episode && /(?:^|\n)\s*$/.test(text.slice(0,tag.index)) && /^\s*\n/.test(rest)) return false;
      const technical = start >= 0 ? tag.index >= start : !rest;
      if (technical || /^[ ._-]+(?:2160|1440|1080|720)p\b/.test(rest)) return false;
    }
  }
  return true;
}

/** Keep missing details distinct from a zero-byte file, a transfer rate or a language match. */
function statedSizeGB(stream: Stream): number | null {
  return statedSize(measurementText(stream), "first")?.gb ?? null;
}

// Read fields independently. A quality in the add-on name does not turn a movie
// title into a language label. A flag or subtitle label alone proves no audio.
const audioLabels = LANGUAGE_TOKENS.flatMap(([code, tokens]) => tokens
  .filter(token => !SUBTITLE_CONTEXT_TOKENS.has(token) && !flagCount(token) && token !== "dublado")
  .map(token => ({ code, pattern: boundedPattern(escapeRegExp(token)) })));
const episodeLabels = [...audioLabels, ...Object.entries(episodeAudioLabels).map(([name,code]) => ({ code, pattern:boundedPattern(name) }))];

const SUBTITLE_LABEL = boundedPattern("(?:hard|soft)?sub(?:s|bed|titles?)?|vostfr|korsub|legendado|中字|字幕|简体|繁體");
const AUDIO_LABEL = boundedPattern("audio|dubbed");

export function statedAudio(stream: Stream, separateSubtitles = false, episodeFields?: (text: string) => string): ReadonlySet<string> {
  const languages = new Set<string>();
  for (const field of [stream.name, stream.title, stream.description, stream.behaviorHints?.filename]) {
    if (typeof field !== "string") continue;
    const text = field.toLowerCase();
    const audio = separateSubtitles ? withoutSecondaryLanguages(text.replace(/(?:💬|📝|📜|🔤|🔠|🗨)[^\r\n]*/gu, "")) : text;
    const clean = withoutRowNoise(episodeFields ? episodeFields(audio) : audio);
    const hasSubtitleList = SUBTITLE_LABEL.test(clean);
    for (const label of clean.split(/[·|•\n]+|(?=\b(?:audio|subs?|subtitles?)\s*:)/)) {
      const text = separateSubtitles ? label.replace(voiceDecorators, "") : label.trim();
      const start = text.search(RELEASE_START);
      const audio = text.search(AUDIO_LABEL);
      const tags = start < 0 ? text : text.slice(audio >= 0 ? Math.min(start, audio) : start);
      if (!tags || SUBTITLE_LABEL.test(tags) || (hasSubtitleList && !AUDIO_LABEL.test(tags))) continue;
      const explicit = start >= 0 || AUDIO_LABEL.test(tags);
      for (const { code, pattern } of episodeFields ? episodeLabels : audioLabels) {
        const match = pattern.exec(tags);
        if (match && (explicit || match[0] === tags) && !negated(tags, match.index)) languages.add(code);
      }
    }
  }
  return languages;
}

const voiceDecorators = /^[\s🌐🌍🌎🌏🔈🔉🔊🎧🎙🗣\uFE0F]+|[\s🌐🌍🌎🌏🔈🔉🔊🎧🎙🗣\uFE0F]+$/gu;
const resumeFlags = new Map([
  ["🇫🇷", "fr"], ["🇮🇹", "it"], ["🇩🇪", "de"], ["🇪🇸", "es"], ["🇯🇵", "ja"], ["🇵🇹", "pt"],
  ["🇧🇷", "pt"], ["🇰🇷", "ko"], ["🇷🇺", "ru"], ["🇨🇳", "zh"],
]);

// Only for ranking a fresh Continue Watching listing. A compact flag or
// group label is a hint, never evidence of a decoded or selected track.
export function resumeAudio(row: Stream): ReadonlySet<string> {
  const found = new Set(statedAudio(row, true));
  function labels(text: string, group = false) {
    // Require a complete list. A title like "It" is not a language,
    // and a listing flag must not be lost beside a spelled-out name.
    const list = text.replace(voiceDecorators, "").replace(/^(?:audio|languages?)\s*[:=]\s*/i, "");
    const tokens = list.split(/[\s|,+&/·•⸱∙・]+/u).filter(Boolean);
    if (!group && tokens.length === 1 && !/\p{Regional_Indicator}/u.test(list) && list === text.trim()) return;
    const codes = tokens.map(token => resumeFlags.get(token) ?? episodeGroupLanguage(token));
    if (!codes.includes(undefined)) for (const code of codes) if (code) found.add(code);
  }
  for (const field of [row.name, row.title, row.description]) {
    if (typeof field !== "string") continue;
    for (const line of field.split(/[\r\n]/)) {
      const speech = line.split(/(?:💬|📝|📜|🔤|🔠|🗨|\b(?:subs?|subtitles?|captions?)\s*[:=])/iu, 1)[0];
      if (!SUBTITLE_LABEL.test(speech)) labels(speech);
    }
  }
  const group = row.behaviorHints?.bingeGroup;
  if (!found.size && typeof group === "string") {
    for (const field of group.split("|").slice(1)) labels(field, true);
  }
  return found;
}

export interface UnknownEffects {
  before: number;
  after: number;
  quality: number;
  size: number;
  audio: number;
}

/** Apply the user's Streams settings (filters) to the raw add-on responses, before ranking/grouping.
 *  Returns groups with the same shape but pruned `streams`. Filters that only make sense for torrents
 *  (dead-torrent, direct-links-only) still run so the surfaced/greyed torrent list honours them too. */
export function applyStreamFilters(groups: StreamGroup[], s: Settings,
  local?: SourcePreferences, effects?: UnknownEffects, rejected?: WeakMap<Stream, string>, episode?: EpisodeContext): StreamGroup[] {
  // Pattern mode reads each field as one pattern; otherwise they are comma separated plain words. Any one
  // Hide word hides a source and any one Require word keeps it, as the Apple and Android apps read the same
  // synced words (the Require field is "Only words" there).
  const patterns = s.keywordsAreRegex === true;
  const hide = patterns ? [] : csvWords(s.hideWords);
  const need = patterns ? [] : csvWords(s.requireWords);
  const hidePattern = patterns ? userPattern(s.hideWords) : null;
  const needPattern = patterns ? userPattern(s.requireWords) : null;
  const viewerLang = s.preferredAudioOnly ? rowViewerLanguage(s.audioLang ?? "") : "";
  const supportedLanguage = !!viewerLang && (LANGUAGE_TOKENS.some(([code]) => code === viewerLang) ||
    (!!episode && episodeAudioCodes.has(viewerLang)));
  const readAudio = supportedLanguage && episode ? episodeAudioFields(episode) : undefined;
  const exclude = (stream: Stream, reason: string) => {
    rejected?.set(stream, reason);
    return false;
  };
  const filterOne = (stream: Stream): boolean => {
    if (hasArchive(stream)) return exclude(stream, "Archive unavailable");
    const t = qualityText(stream);
    if (s.directLinksOnly && isTorrent(stream)) return exclude(stream, "Direct links only");
    if (s.instantOnly && !linkAvailability(stream)) return exclude(stream, "No instant link reported");
    if (s.hideDeadTorrents && isDeadTorrent(stream)) return exclude(stream, "Hidden by the torrent filter");
    if (s.hdrOnly && !isHDRish(t)) return exclude(stream, "HDR required");
    if (s.hideAV1 && isAV1(t)) return exclude(stream, "AV1 hidden");
    if (s.safetyFilter !== "off" && CAM_RE.test(t)) return exclude(stream, "Hidden by the safety filter");
    if (s.safetyFilter === "strict" && FAKE_RE.test(t)) return exclude(stream, "Hidden by the strict safety filter");
    if (s.maxQuality) {
      const r = resolutionOf(stream);
      if (r !== null && r > s.maxQuality) return exclude(stream, "Above your quality limit");
    }
    if (s.maxFileSizeGB) {
      const gb = local?.hideUnknownSize ? statedSizeGB(stream) ?? 0 : sizeGB(measurementText(stream));
      if (gb > 0 && gb > s.maxFileSizeGB) return exclude(stream, "Above your file size limit");
    }
    if (s.minResolution) {
      const r = resolutionOf(stream);
      if (r !== null && r < s.minResolution) return exclude(stream, "Below your minimum quality"); // a floor on stated quality; unstated is kept
    }
    // When both filters apply, subtitles cannot supply the viewer's
    // language or erase a real audio label on the same file.
    const file = stream.behaviorHints?.filename;
    const badges = readAudio && chapterBadges(stream);
    const audioFields = readAudio && badges &&
      ((text: string) => readAudio(text, typeof file === "string" ? file.toLowerCase() : undefined, badges));
    const languages = local?.hideUnknownAudio ? statedAudio(stream, supportedLanguage, audioFields) : null;
    if (supportedLanguage) {
      // Match the measured episode choice. A generic language badge cannot
      // turn a single-language numbered file into a multilingual release.
      const member = episode && typeof file === "string" && AUDIO_CHAPTER.test(file) &&
        /\.(?:mkv|mp4|m4v|webm|avi|mov)$/i.test(file) ? episodeFileFacts({},episode.video,file,episode.series) : null;
      const foreign = member?.languages.size ? !member.mixed && !member.languages.has(viewerLang) :
        languages ? languages.size === 1 && !languages.has(viewerLang) : singleForeignAudio(stream, viewerLang, audioFields);
      if (foreign) return exclude(stream, "Only another audio language reported");
    }
    if (hide.length && hide.some((w) => t.includes(w))) return exclude(stream, "Matches a Hide rule");
    if (need.length && !need.some((w) => t.includes(w))) return exclude(stream, "No required term found");
    if (hidePattern?.test(t)) return exclude(stream, "Matches a Hide rule");
    if (needPattern && !needPattern.test(t)) return exclude(stream, "Required pattern missing");

    // Measure each enabled check against the same playable set. A row missing
    // two fields counts against both, but leaves the result only once.
    const quality = s.hideUnknownResolution && resolutionOf(stream) === null;
    const size = local?.hideUnknownSize && statedSizeGB(stream) === null;
    const audio = languages?.size === 0;
    const keep = !quality && !size && !audio;
    if (effects && isPlayable(stream)) {
      effects.before++;
      if (quality) effects.quality++;
      if (size) effects.size++;
      if (audio) effects.audio++;
      if (keep) effects.after++;
    }
    if (!keep && rejected) rejected.set(stream, [
      quality && "Quality unknown", size && "File size unknown", audio && "Audio language unknown",
    ].filter(Boolean).join(" · "));
    return keep;
  };
  return groups.map((g) => ({ ...g, streams: g.streams.filter(filterOne) }));
}
