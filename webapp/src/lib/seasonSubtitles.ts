import { canonicalJSONHashSync as digest } from "./nativeProfileEvents";
import { localRecommendationSlot, onProfilesChange } from "./profiles";
import { seasonSubtitleSlot } from "./seasonSubtitleStore";
import { isSchedule } from "./series";
import { cuesToVtt, parseSubtitle } from "./subtitleCues";
import { readSubtitleFile, type OwnSubtitleFile, type SubtitleFileInput } from "./subtitleFile";
import { baseLanguage } from "./subtitleLanguageFilter";
import { VIEWER_FILE_MAX_BYTES } from "./subtitleTimingContract";
import { onSessionAuthority, sessionOwner } from "./vault";
import { viewerLocal, viewerStorageChanged } from "./viewerLocal";
import { MAX_EPISODE, MAX_SEASON } from "./vortxLink";
import type { Video } from "./types";

const MAX_FILES = 64, MAX_BYTES = 16 * 1024 * 1024;
const MAX_STORAGE = 3 * 1024 * 1024;
const HASH = /^[a-f0-9]{64}$/;
type StoredFile = [string, string, string, string, string]; // episode digest, file key, language, normalised WebVTT, checksum
type Title = { id: string; type: string };
type Row = { label: string; episode: number | null; lang: string };
export type SeasonSubtitles = NonNullable<ReturnType<typeof seasonSubtitles>>;
export type SeasonReview = NonNullable<Awaited<ReturnType<SeasonSubtitles["review"]>>>;

function safeName(file: SubtitleFileInput) {
  return typeof file.name === "string" && file.name.length <= 255 && !/[\p{Cc}\p{Cf}\\/:?\uD800-\uDFFF]/u.test(file.name) &&
    /\.(srt|vtt|ass|ssa)$/i.test(file.name) && Number.isSafeInteger(file.size) && file.size > 0 && file.size <= VIEWER_FILE_MAX_BYTES;
}

/** A single explicit pair is evidence. A bare integer, a date or part of a range is not. */
function suggested(name: string, season: number, show: string) {
  const stem = name.slice(0, name.lastIndexOf(".")).toLowerCase();
  const ids = /(?:^|[^a-z0-9])(?:(tt\d+)|(tvdb|tmdb|kitsu|anilist|mal|anidb)[ ._-]*(?:(?:tv|show|series)[ ._-]*)?(\d+))(?=[^a-z0-9]|$)/g;
  for (const id of stem.matchAll(ids)) {
    if ((id[1] ?? id[2] + ":" + id[3]) !== show.replace(/:(?:tv|show|series):/, ":")) return null;
  }
  const pair = /(?:^|[^a-z0-9])(?:s(?:eason)?[ ._-]*(\d{1,4})[ ._-]*e(?:p(?:isode)?)?[ ._-]*(\d{1,5})|(\d{1,4})x(\d{1,5}))(?=[^a-z0-9]|$)/;
  const hit = pair.exec(stem);
  if (!hit || Number(hit[1] ?? hit[3]) !== season) return null;
  const tail = stem.slice(hit.index + hit[0].length);
  const rest = stem.slice(0, hit.index) + " " + tail;
  if (/(?:^|[^a-z0-9])(?:(?:s(?:eason)?|e(?:p(?:isode)?)?)[ ._-]*\d|\d+x\d+)/.test(rest) ||
      /^[ ._-]*(?:[+&–—,~]|and|to|thru|through)?[ ._-]*\d+(?![a-z0-9])/.test(tail)) return null;
  return Number(hit[2] ?? hit[4]);
}

function language(name: string) {
  const suffix = /\.([a-z]{2,3})(?:[-_][a-z]{2})?(?:\.(?:sdh|cc|forced))?\.[a-z]+$/i.exec(name);
  const code = baseLanguage(suffix?.[1] ?? "");
  return /^(en|es|fr|de|it|pt|ru|ja|ko|zh|hi|ar)$/.test(code) ? code : "";
}

export function seasonTrackAllowed(file: OwnSubtitleFile, settings: { subtitlesMode: string; subtitleLang: string; subtitleFallbackLang?: string }) {
  if (settings.subtitlesMode !== "always") return false;
  const primary = baseLanguage(settings.subtitleLang);
  return !primary || (!!file.lang && (file.lang === primary || file.lang === baseLanguage(settings.subtitleFallbackLang ?? "")));
}

/** Capture the checked listing and positive viewer selection before opening a file picker.
 *  Only the public series route plus the complete season and episode route can identify a copy. */
export function seasonSubtitles(item: Title, season: number, videos: readonly Video[], owns: () => boolean) {
  if (item.type !== "series" || isSchedule(item) || !Number.isInteger(season) || season < 0 || season > MAX_SEASON ||
      !/^(?:tt(?!0+$)\d{1,10}|(?:tmdb|tvdb):(?:(?:tv|show|series):)?[1-9]\d{0,9}|(?:kitsu|anilist|mal|anidb):[1-9]\d{0,9})$/.test(item.id)) return;
  const show = item.id;
  const ids = new Set<string>(), numbers = new Set<number>(), duplicates = new Set<string>();
  for (const video of videos) {
    if (ids.has(video.id)) duplicates.add(video.id);
    ids.add(video.id);
    if (video.season === season && video.episode !== undefined) {
      if (numbers.has(video.episode)) duplicates.add(show + ":" + season + ":" + video.episode);
      numbers.add(video.episode);
    }
  }
  const admitted = new Map<number, Video>();
  const address = (n: number) => show + ":" + season + ":" + n;
  for (const video of videos) {
    const n = video.episode;
    if (video.season === season && n !== undefined && Number.isInteger(n) && n > 0 && n <= MAX_EPISODE &&
        !duplicates.has(video.id) && video.id === address(n) && !isSchedule({ type: "series", ...video })) admitted.set(n, video);
  }
  const episodes = [...admitted.keys()].sort((a, b) => a - b);
  if (!episodes.length || !owns()) return;
  const viewer = viewerLocal("season-subtitles");
  if (!viewer) return;
  // A legacy account can replace its main viewer while keeping the local owner's id.
  // Require its positively unlocked roster slot, including the native parent chain.
  const selection = localRecommendationSlot(viewer.id);
  if (selection === null) return;
  const { session } = sessionOwner();
  const slot = seasonSubtitleSlot(session?.account.id, viewer.id, viewer.binding, selection);
  const key = slot + digest([viewer.key, selection, session ? Array.from(session.dataKey) : null, show, season],
    "season-caption-show-v1");
  const identity = (n: number) => digest([key, address(n)], "season-caption-episode-v1");
  const valid = (n: number) => {
    const video = admitted.get(n);
    return !!video && video.id === address(n) && video.episode === n && video.season === season;
  };
  const current = () => item.id === show && item.type === "series" && !isSchedule(item) && owns() &&
    viewer.current() && localRecommendationSlot(viewer.id) === selection;
  const watch = (retire: () => void) => {
    const off = onSessionAuthority(retire);
    const check = () => { if (!current()) retire(); };
    const offProfiles = onProfilesChange(check);
    window.addEventListener("vortx:addons-changed", check);
    const storage = (event: StorageEvent) => { if (viewerStorageChanged(event) || event.key === key) retire(); };
    window.addEventListener("storage", storage);
    window.addEventListener("vortx:profile-changed", retire);
    return () => {
      off();
      offProfiles();
      window.removeEventListener("vortx:addons-changed", check);
      window.removeEventListener("storage", storage);
      window.removeEventListener("vortx:profile-changed", retire);
    };
  };

  // One atomic replacement, so a quota failure cannot save half a review. No original bytes,
  // headers, file names, directory metadata or titles are retained. Revalidate before playback.
  function snapshot() {
    try {
      if (!current()) return;
      const raw = localStorage.getItem(key);
      if ((raw?.length ?? 0) > MAX_STORAGE || !current()) return;
      const files: StoredFile[] = raw === null ? [] : JSON.parse(raw);
      if (!Array.isArray(files) || files.length > MAX_FILES || files.some(file =>
        !Array.isArray(file) || file.length !== 5 || file.some(value => typeof value !== "string") ||
        !HASH.test(file[0]) || !HASH.test(file[4]) || !/^file:[0-9a-f]{64}$/.test(file[1]) || !/^(?:[a-z]{2})?$/.test(file[2]) ||
        !file[3].startsWith("WEBVTT\n\n"))) return;
      const copies = new Map(files.map(file => [file[0], file]));
      if (copies.size !== files.length) return;
      return { raw, copies };
    } catch { return; }
  }
  function write(raw: string | null, copies: Map<string, StoredFile>) {
    try {
      const data = copies.size ? JSON.stringify([...copies.values()]) : null;
      if (copies.size > MAX_FILES || (data && data.length > MAX_STORAGE) ||
          !current() || localStorage.getItem(key) !== raw || !current()) return false;
      if (data === null) localStorage.removeItem(key);
      else localStorage.setItem(key, data);
      return current() && localStorage.getItem(key) === data;
    } catch { return false; }
  }
  function read(n: number): OwnSubtitleFile | undefined {
    if (!valid(n)) return;
    const file = snapshot()?.copies.get(identity(n));
    if (!file) return;
    const [, key, lang, vtt] = file;
    if (digest(file.slice(0, 4), "season-caption-copy-v1") !== file[4]) return;
    const parsed = parseSubtitle(vtt);
    if (!parsed || cuesToVtt(parsed.cues) !== vtt || !current()) return;
    return { key, lang, label: "Season file · S" + season + "E" + n, cues: parsed.cues, vtt };
  }
  function remove(n: number | "all") {
    try {
      if (!current()) return false;
      if (n === "all") return write(localStorage.getItem(key), new Map());
      const view = snapshot();
      return !!view && valid(n) && view.copies.delete(identity(n)) && write(view.raw, view.copies);
    } catch { return false; }
  }
  function saved() {
    const view = snapshot();
    if (!view) return;
    return { count: view.copies.size, episodes: episodes.filter(n => view.copies.has(identity(n))) };
  }
  async function review(files: readonly SubtitleFileInput[], live = () => true) {
    const view = snapshot();
    if (!view || !live() || !files.length || files.length > 2048) return;
    const selected = files.filter(safeName);
    if (selected.length > MAX_FILES || selected.reduce((bytes, file) => bytes + file.size, 0) > MAX_BYTES) return;
    const rows: Row[] = [];
    const copies: OwnSubtitleFile[] = [];
    const counts = new Map<number, number>();
    let remaining = MAX_BYTES;
    for (const file of selected) {
      if (!live() || !current()) return;
      const result = await readSubtitleFile({ name: file.name, size: file.size, async arrayBuffer() {
        const bytes = await file.arrayBuffer();
        if (bytes.byteLength !== file.size) throw Error();
        return bytes;
      } });
      if (!live() || !current()) return;
      if (!result.ok) continue;
      remaining -= result.sub.vtt.length;
      if (remaining < 0) return;
      const n = suggested(file.name, season, show);
      if (n !== null) counts.set(n, (counts.get(n) ?? 0) + 1);
      rows.push({ label: result.sub.label, episode: n, lang: language(file.name) });
      copies.push(result.sub);
    }
    for (const row of rows) {
      if (row.episode !== null && (!valid(row.episode) || counts.get(row.episode) !== 1)) row.episode = null;
    }
    let committed = false;
    function save(choices: readonly (number | null)[]) {
      if (!view || committed || !live() || !current() || choices.length !== copies.length) return false;
      const next = new Map(view.copies);
      const used = new Set<number>();
      for (const [index, n] of choices.entries()) {
        if (n === null) continue;
        if (!valid(n) || used.has(n)) return false;
        used.add(n);
        const own = copies[index], id = identity(n);
        const fileKey = own.key.startsWith("file:#") ? "file:" + digest(own.vtt, "season-caption-file-v1") : own.key;
        const copy: [string, string, string, string] = [id, fileKey, rows[index].lang, own.vtt];
        next.set(id, [...copy, digest(copy, "season-caption-copy-v1")]);
      }
      return committed = used.size > 0 && write(view.raw, next);
    }
    return { rows, skipped: files.length - rows.length, save };
  }
  return { episodes, season, current, watch, saved, review, read, remove,
    matches: (item: { type: string; id: string; resumeId?: string }, n: number) =>
      item.type === "series" && item.id === show && valid(n) && item.resumeId === address(n) && current() };
}
