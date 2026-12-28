import { canonicalJSONHashSync } from "./nativeProfileEvents";
import type { Profile } from "./profiles";
import { episodeHasAired, sortedVideos } from "./series";
import type { Video } from "./types";
import { viewerLocal } from "./viewerLocal";
import { MAX_EPISODE, MAX_SEASON } from "./vortxLink";

export type EpisodeKind = "recap" | "filler";
type Flags = { hide: boolean; skip: boolean };
type Choices = Record<EpisodeKind, Flags> & { marks: Record<string, [string, EpisodeKind]> };

const empty = (): Choices => ({ recap: { hide: false, skip: false }, filler: { hide: false, skip: false }, marks: {} });
const isKind = (value: unknown): value is EpisodeKind => value === "recap" || value === "filler";
const edited = (value: Choices) => value.recap.hide || value.recap.skip || value.filler.hide || value.filler.skip ||
  Object.keys(value.marks).length > 0;
const limit = 2_000_000;

function decode(text: string | null): Choices | null {
  if (text === null) return empty();
  if (text.length > limit) return null;
  try {
    const data: Choices = JSON.parse(text);
    const valid = (v: Flags) => typeof v.hide === "boolean" && typeof v.skip === "boolean" && Object.keys(v).length === 2;
    if (Object.keys(data).length !== 3 || !valid(data.recap) || !valid(data.filler) ||
        typeof data.marks !== "object" || Array.isArray(data.marks)) return null;
    for (const [address, mark] of Object.entries(data.marks)) {
      if (!/^[a-f0-9]{64}:[1-9]\d{0,3}:[1-9]\d{0,4}$/.test(address) || !Array.isArray(mark) ||
          mark.length !== 2 || typeof mark[0] !== "string" || !/^[a-f0-9]{64}$/.test(mark[0]) || !isKind(mark[1])) return null;
    }
    return data;
  } catch { return null; }
}

export function episodeLabelIdentity(id: string, video: Video) {
  return canonicalJSONHashSync([id, video.id, video.season, video.episode], "episode-label-v1");
}

/** A snapshot belongs to a single viewer and a single revision. No title, URL, raw ID,
 *  progress or account document is stored. A failed read never hides an episode. */
export function episodeChoices(profile: Pick<Profile, "id" | "nativeBinding" | "kids" | "restricted">) {
  if (profile.kids || profile.restricted) return null;
  const viewer = viewerLocal("episode-choices");
  if (!viewer || viewer.id !== profile.id || viewer.binding !== profile.nativeBinding) return null;
  let raw: string | null;
  try { raw = localStorage.getItem(viewer.key); } catch { return null; }
  if (!viewer.current()) return null;
  const value = decode(raw);
  const flags = value ?? empty();

  function matches(text: string | null) {
    try { return viewer!.current() && localStorage.getItem(viewer!.key) === text && viewer!.current(); }
    catch { return false; }
  }
  let retired = false;
  function current() {
    if (!retired && !matches(raw)) retired = true;
    return !retired;
  }
  function save(next: Choices) {
    try {
      const text = edited(next) ? JSON.stringify(next) : null;
      if ((text && text.length > limit) || !current()) return false;
      if (text) localStorage.setItem(viewer!.key, text);
      else localStorage.removeItem(viewer!.key);
      retired = true;
      return matches(text);
    } catch { return false; }
  }
  function toggle(kind: EpisodeKind, flag: keyof Flags) {
    if (!value || !isKind(kind) || (flag !== "hide" && flag !== "skip")) return false;
    return save({ ...value, [kind]: { ...value[kind], [flag]: !value[kind][flag] } });
  }

  // Use the exact projected objects. A title, number or a provider's "recap" hint alone
  // cannot supply a classification. Hash only the addresses that actually have a label.
  function series(id: string, videos: Video[], live: WeakSet<Video>, ambiguous: Set<string>) {
    const prefix = canonicalJSONHashSync(id, "episode-series-v1") + ":";
    const address = (v: Video) => prefix + v.season + ":" + v.episode;
    const identity = (v: Video) => episodeLabelIdentity(id, v);
    const admitted = new Set(videos);
    const canMark = (v: Video) => !!value && admitted.has(v) && !live.has(v) && !ambiguous.has(v.id) &&
      !!v.id && Number.isSafeInteger(v.season) && v.season! > 0 && v.season! <= MAX_SEASON &&
      Number.isSafeInteger(v.episode) && v.episode! > 0 && v.episode! <= MAX_EPISODE && episodeHasAired(v);
    function kind(v: Video): EpisodeKind | undefined {
      const mark = flags.marks[address(v)];
      return mark && canMark(v) && mark[0] === identity(v) ? mark[1] : undefined;
    }
    function mark(video: Video, next: EpisodeKind) {
      if (!isKind(next) || !canMark(video)) return false;
      const marks = { ...flags.marks };
      if (kind(video) === next) delete marks[address(video)];
      else marks[address(video)] = [identity(video), next];
      return save({ ...flags, marks });
    }
    function applies(video: Video, flag: keyof Flags) {
      const label = kind(video);
      return !!label && flags[label][flag];
    }
    return { current, kind, mark, canMark, applies, toggle, flags };
  }
  function hidden(id: string, season: number, episode: number, identity: string) {
    const mark = flags.marks[canonicalJSONHashSync(id, "episode-series-v1") + ":" + season + ":" + episode];
    return !!mark && mark[0] === identity && flags[mark[1]].hide;
  }
  return { flags, current, hidden, invalid: !value, hasEdits: !value || edited(value), toggle, series, reset: () => save(empty()) };
}

export type EpisodeChoices = NonNullable<ReturnType<typeof episodeChoices>>;
export type SeriesChoices = ReturnType<EpisodeChoices["series"]>;

/** Walk the natural order, checking every intervening hop. Omission cannot bridge a
 *  missing episode, wrap after a finale or change navigation from a special. */
export function episodeSequence(videos: Video[], current: Video, omit?: (v: Video) => boolean): Video | "choose" | null {
  const special = current.season === 0;
  const ids = new Set<string>(), numbers = new Set<string>();
  for (const v of videos) {
    const number = v.season + ":" + v.episode;
    if (!Number.isSafeInteger(v.season) || !Number.isSafeInteger(v.episode) || v.season! < 0 || v.episode! <= 0 ||
        !v.id?.trim() || ids.has(v.id) || numbers.has(number)) return "choose";
    ids.add(v.id);
    numbers.add(number);
  }
  const ordered = sortedVideos(special ? videos : videos.filter(v => v.season! > 0));
  const index = ordered.indexOf(current);
  if (index < 0) return "choose";
  for (let i = index + 1; i < ordered.length; i++) {
    const prev = ordered[i - 1], next = ordered[i];
    const adjacent = prev.season === next.season ? next.episode === prev.episode! + 1 :
      next.season === prev.season! + 1 && next.episode === 1;
    if (!adjacent || !episodeHasAired(next)) return "choose";
    if (special || !omit?.(next)) return next;
  }
  return null;
}
