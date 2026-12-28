import { DEFAULT_AUTO_SKIP_DELAY_SECONDS, effectiveAutoSkipDelay, type AutoSkipKinds } from "./autoSkip";
import { canonicalJSONHashSync } from "./nativeProfileEvents";
import type { PlayerBrowse } from "./playerBrowse";
import type { SkipSegment } from "./playerControls";
import { episodeHasAired, isSchedule } from "./series";
import { viewerLocal } from "./viewerLocal";
import { titleChoicesRetired } from "./profiles";
import { MAX_EPISODE, MAX_SEASON } from "./vortxLink";

export const skipKinds = ["intro", "recap", "credits"] as const;
export const skipModes = ["inherit", "auto", "ask", "never"] as const;
type Kind = typeof skipKinds[number];
type Mode = typeof skipModes[number];
export type TitleSkips = Record<Kind, Mode> & { prompts: Record<Kind, boolean>; agreement: boolean };
export const inheritedSkips: TitleSkips = {
  intro: "inherit", recap: "inherit", credits: "inherit",
  prompts: { intro: true, recap: true, credits: true }, agreement: false,
};

type PlayingItem = { id: string; type: string; resumeId?: string };

/** Detail owns the projected listing. Never derive a title from display text or a stream. */
export function titleSkipTarget(playing?: PlayingItem, browse?: PlayerBrowse) {
  if (!playing || !browse) return;
  const { item, episode } = browse;
  const { id, type, resumeId } = playing;
  if (!item || item.id !== id || item.type !== type || isSchedule(item) ||
      (type !== "movie" && type !== "series")) return;
  const imdb = /^(?:imdb:)?(tt(?!0+$)\d{7,8})$/.exec(id);
  const tmdb = (type === "movie" ? /^tmdb:(?:movie:)?([1-9]\d{0,9})$/ :
    /^tmdb:(?:(?:tv|series|show):)?([1-9]\d{0,9})$/).exec(id);
  const canonical = imdb?.[1] ?? (tmdb ? "tmdb:" + tmdb[1] : /^(?:kitsu|anilist|anidb|mal):[1-9]\d{0,9}$/.test(id) ? id : null);
  if (!canonical) return;
  const season = episode?.season, number = episode?.episode;
  if (type === "movie") {
    if (episode || resumeId !== undefined && resumeId !== id) return;
  } else if (!episode || !resumeId || episode.id !== resumeId || resumeId === id ||
      season === undefined || !Number.isSafeInteger(season) || season < 0 || season > MAX_SEASON ||
      number === undefined || !Number.isSafeInteger(number) || number < 1 || number > MAX_EPISODE ||
      !episodeHasAired(episode) || !/^[\p{L}\p{N}._:-]{1,256}$/u.test(resumeId) ||
      /^(?:(?:imdb:)?tt\d+|tmdb:|kitsu:|anilist:|anidb:|mal:)/i.test(resumeId) && resumeId !== id + ":" + season + ":" + number) return;
  return {
    type, canonical,
    current() {
      if (!browse.current() || browse.timingAllowed?.() === false || playing.id !== id || playing.type !== type ||
          playing.resumeId !== resumeId || browse.item !== item || item.id !== id || item.type !== type ||
          browse.episode !== episode || isSchedule(item)) return false;
      if (!episode) return true;
      if (episode.id !== resumeId || episode.season !== season || episode.episode !== number) return false;
      const rows = browse.episodes().filter(row => row.id === resumeId || row.season === season && row.episode === number);
      return rows.length === 1 && rows[0] === episode;
    },
  };
}
export type TitleSkipTarget = NonNullable<ReturnType<typeof titleSkipTarget>>;

export function titleSkipDelay(segment: SkipSegment | null, defaults: { delay: number; kinds?: AutoSkipKinds },
  policy?: TitleSkips | null) {
  const { delay, kinds } = defaults;
  if (!segment || segment.manualOnly || segment.agreement === "conflict") return 0;
  if (segment.kind === "preview" || policy === undefined) return effectiveAutoSkipDelay(segment, delay, kinds);
  if (!policy || policy.agreement && segment.agreement !== "agreed") return 0;
  const mode = policy[segment.kind];
  if (mode === "inherit") return effectiveAutoSkipDelay(segment, delay, kinds);
  return mode === "auto" && segment.manualOnly === false ? delay || DEFAULT_AUTO_SKIP_DELAY_SECONDS : 0;
}

export function showSkipPrompt(segment: SkipSegment, policy?: TitleSkips | null) {
  return !policy || segment.kind === "preview" || policy[segment.kind] !== "never" && policy.prompts[segment.kind];
}

type Records = Record<string, TitleSkips>;
const limit = 524288;
function valid(value: TitleSkips) {
  return Object.keys(value).length === 5 && typeof value.agreement === "boolean" &&
    Object.keys(value.prompts).length === 3 &&
    skipKinds.every(kind => skipModes.includes(value[kind]) && typeof value.prompts[kind] === "boolean");
}
function parse(raw: string | null): Records | null {
  if (raw === null) return {};
  if (raw.length > limit) return null;
  try {
    const records: Records = JSON.parse(raw);
    if (!records || typeof records !== "object" || Array.isArray(records)) return null;
    for (const [key, value] of Object.entries(records)) {
      if (!/^[a-f0-9]{64}$/.test(key) || !valid(value)) return null;
    }
    return records;
  } catch { return null; }
}

/** One local record per authorised viewer. Opening a menu and playing never write it. */
export function titleSkipStore(target: TitleSkipTarget, mounted: () => boolean) {
  const viewer = viewerLocal("title-skips");
  if (!viewer) return;
  const { key } = viewer;
  const title = canonicalJSONHashSync([key, viewer.slot, target.type, target.canonical], "skip-title-v1");
  const current = () => mounted() && viewer.current() && target.current() && !titleChoicesRetired(key);
  let raw: string | null | undefined, records: Records | null = null;
  function read() {
    try {
      if (!current()) return;
      const text = localStorage.getItem(key);
      if (!current()) return;
      if (text !== raw) {
        raw = text;
        records = parse(text);
      }
      return { policy: records && (records[title] ?? inheritedSkips), saved: !!records?.[title], any: text !== null };
    } catch { return; }
  }
  function save(next: TitleSkips | "forget") {
    try {
      if (!current() || raw === undefined || next !== "forget" && (!records || !valid(next))) return false;
      const changed = next === "forget" ? {} : { ...records };
      if (next !== "forget") {
        if (next.agreement || skipKinds.some(k => next[k] !== "inherit" || !next.prompts[k])) changed[title] = next;
        else delete changed[title];
      }
      const text = Object.keys(changed).length ? JSON.stringify(changed) : null;
      if (text && text.length > limit || localStorage.getItem(key) !== raw || !current()) return false;
      if (text) localStorage.setItem(key, text);
      else localStorage.removeItem(key);
      if (localStorage.getItem(key) !== text || !current()) return false;
      raw = text;
      records = changed;
      return true;
    } catch { return false; }
  }
  return { key, read, save };
}
