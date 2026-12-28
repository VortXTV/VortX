import { escapeHtml } from "../lib/dom";
import { openHomeViewer } from "../lib/homeChoices";
import { filmAliases, filmOrder } from "../lib/filmOrder";
import { labelledMinutes, movieMinutes } from "../lib/libraryTime";
import type { ViewerHistory } from "../lib/nativeSyncProjection";
import { videoTitle } from "../lib/offlineInventory";
import { navigate } from "../lib/router";
import { episodeHasAired, isSchedule, sortedVideos } from "../lib/series";
import { completedEpisodeIds, nativeWatchlistItems, type CWEntry } from "../lib/store";
import { tripSize, type TripItem } from "../lib/tripQueue";
import type { MetaItem, Video } from "../lib/types";
import { onSessionAuthority } from "../lib/vault";
import { viewerStorageChanged } from "../lib/viewerLocal";
import { confirmedMovieIds } from "../lib/watchHistoryDevice";
import { historyId } from "../lib/watchHistoryFile";
import { mountTripReview, tripButton, tripChoices } from "./tripPlanner";

interface Title {
  meta: MetaItem;
  episode: Video | null;
  release: boolean;
  excluded(video: Video): boolean;
  accepts?: (id: string) => boolean;
  sizes(quality: number): number[];
  open(video: Video): void;
}
interface Choice extends TripItem {
  openLabel: string;
  movie?: MetaItem;
  episode?: Video;
}

const lengths = new WeakMap<Video, number>();
/** Keep only an explicit runtime for the exact projected episode. A series average is not a file length. */
export function noteEpisodeLengths(raw: Video[], projected: Video[]) {
  const videos = new Map(projected.map(row => [row.id, row]));
  for (const row of raw) {
    const video = videos.get(row?.id);
    if (!video || row.season !== video.season || row.episode !== video.episode) continue;
    const minutes = labelledMinutes((row as Video & { runtime?: unknown }).runtime);
    if (minutes && minutes <= 1440) lengths.set(video, minutes * 60_000);
  }
}

// This short-lived review contains only opaque catalogue IDs and numbers. It cannot schedule
// a transfer, change Watch, or match an imported file by name. Retire it on any viewer change.
function session(viewer: NonNullable<ReturnType<typeof openHomeViewer>>) {
  return { viewer, quality: 1080, estimates: new Map<string, number>(), plans: new Map<string, ReturnType<typeof tripChoices>>() };
}
let visit: ReturnType<typeof session> | undefined;
const panels = new Set<() => void>();
const refreshPanels = () => panels.forEach(update => update());
function forget() {
  visit = undefined;
  globalThis.window?.removeEventListener?.("storage", storageChanged);
  refreshPanels();
}
function storageChanged(event: StorageEvent) {
  if (viewerStorageChanged(event)) forget();
  else if (event.key?.startsWith("vortx.")) refreshPanels();
}
if (typeof window !== "undefined") {
  for (const event of ["pagehide", "vortx:profile-changed", "vortx:addons-changed"]) window.addEventListener(event, forget);
  for (const event of ["vortx:progress-removed", "vortx:history-changed", "vortx:account-sync-changed",
    "vortx:library-changed", "pageshow"]) window.addEventListener(event, refreshPanels);
  onSessionAuthority(forget);
}

function times(progress: CWEntry[], history: ViewerHistory) {
  const verified = new Map(history.entries.filter(row => !row.watched).map(row => [row.videoId, row]));
  const exact = new Map<string, CWEntry>();
  for (const row of progress) {
    if (row.nativeAccepted) {
      const entry = verified.get(row.resumeId);
      if (!entry || entry.metaId !== row.id || entry.type !== row.type || entry.at * 1000 !== row.updatedAt ||
          entry.durationMs !== Math.round(row.duration * 1000) || entry.offsetMs !== Math.round(row.position * 1000)) continue;
    }
    exact.set(JSON.stringify([row.type, row.id, row.resumeId]), row);
  }
  return (meta: MetaItem, video?: Video) => {
    const row = exact.get(JSON.stringify([meta.type, meta.id, video?.id ?? meta.id]));
    const known = video ? lengths.get(video) : (movieMinutes(meta) ?? 0) * 60_000;
    return { durationMs: row?.duration ? Math.round(row.duration * 1000) : known,
      positionMs: row ? Math.round(row.position * 1000) : 0 };
  };
}

function seriesRows(title: Title, history: ViewerHistory, timing: ReturnType<typeof times>) {
  const {meta, excluded, accepts} = title;
  const list = sortedVideos(meta.videos ?? []).filter(v => v.season && v.episode && historyId(v.id) &&
    !excluded(v) && episodeHasAired(v));
  const done = completedEpisodeIds(meta.id, list.map(v => v.id), accepts);
  const canonical = history.canonical ?? ((id: string) => id);
  const parent = canonical(meta.id);
  const watched = new Set<string>();
  for (const row of history.entries) {
    if (row.type !== "series" || !row.watched || canonical(row.metaId) !== parent) continue;
    const id = canonical(row.videoId, row.metaId);
    if (row.at > Math.max(history.retired.get(parent) ?? 0, history.retired.get(id) ?? 0)) watched.add(id);
  }
  return list.filter(v => !done.has(v.id) && !watched.has(canonical(v.id, meta.id))).map(video => ({
    key: JSON.stringify([meta.id, video.id, video.season, video.episode]),
    label: "S" + video.season + " E" + video.episode, ...timing(meta, video), episode: video,
    openLabel: video === title.episode ? "" : "Review episode",
  }));
}

export function mountWatchTrip(root: HTMLElement, signal: AbortSignal, valid: () => boolean, title?: Title) {
  const viewer = openHomeViewer();
  if (!viewer || !valid() || signal.aborted || (title && (!historyId(title.meta.id) || isSchedule(title.meta)))) return;
  if (!visit || !visit.viewer.current() || visit.viewer.binding !== viewer.binding) visit = session(viewer);
  const owner = visit;
  const series = title?.meta.type === "series";
  const order = title && !series ? filmOrder(title.meta, title.release) : null;
  const scope = JSON.stringify([order ? "collection" : title?.meta.type, order?.name ?? title?.meta.id]);
  let state = owner.plans.get(scope);
  if (!state) {
    state = tripChoices();
    if (owner.plans.size >= 64) owner.plans.clear();
    owner.plans.set(scope, state);
  }
  const current = () => owner === visit && !signal.aborted && valid() && !!viewer.current();
  let choices: Choice[] = [], failure = false;
  const active = () => choices.find(row => series ? row.episode === title?.episode : row.movie?.id === title?.meta.id);
  const estimate = (key: string) => JSON.stringify([key, owner.quality]);
  function read(): Choice[] {
    // A collapsed, untouched planner holds no watch data. Subscribe on the first review.
    globalThis.window?.addEventListener?.("storage", storageChanged);
    const profile = viewer?.current(), history = profile?.confirmedHistory();
    failure = !profile || !history;
    choices = [];
    if (!profile || !history || !current()) return choices;
    try {
      const timing = times(profile.libraryTimes().progress, history);
      if (title && series) choices = seriesRows(title, history, timing);
      else {
        const saved = [...profile.saves(), ...nativeWatchlistItems()].filter(row => row.type === "movie" &&
          !isSchedule(row) && historyId(row.id));
        const byId = new Map(saved.map(movie => [movie.id, movie]));
        const watched = confirmedMovieIds(history);
        const seen = new Set<string>();
        const movies = order?.parts ?? (title ? [title.meta] : saved);
        for (const movie of movies) {
          if (order && Number(movie.releaseInfo) > new Date().getFullYear()) continue;
          const aliases = filmAliases(movie), key = aliases[0];
          if (seen.has(key) || aliases.some(alias => watched.has(alias))) continue;
          seen.add(key);
          const here = title && aliases.includes(title.meta.id);
          const source = here ? title.meta : byId.get(movie.id) ?? movie;
          choices.push({key, label: videoTitle(movie.name, "movie"), ...timing(source), movie: source, openLabel: here ? "" : "Open film"});
        }
      }
      for (const row of choices) row.bytes = owner.estimates.get(estimate(row.key));
    } catch { choices = []; failure = true; }
    return choices;
  }

  const qualities = [720, 1080, 2160];
  let offered: {key: string; bytes: number} | undefined;
  const details = () => {
    const currentRow = active();
    const sizes = currentRow && title ? title.sizes(owner.quality) : [];
    const largest = sizes[sizes.length - 1];
    offered = currentRow && largest ? {key: estimate(currentRow.key), bytes: largest} : undefined;
    const options = qualities.map(height => tripButton("quality-" + height, height + "p", owner.quality === height)).join("");
    const action = largest ? tripButton("estimate", "Use " + tripSize(largest) + " estimate", currentRow?.bytes === largest) : "";
    const file = currentRow ? `<p><bdi>${escapeHtml(currentRow.label)}</bdi> · ${largest ? "Largest listed file at this quality." : "No confirmed file size listed at this quality."}
      ${action} ${currentRow.bytes ? tripButton("forget", "Clear estimate") : ""}</p>` : "";
    return `<p>${failure ? "Watch history unavailable. Reopen this view." : "Unwatched checklist · Estimates only. Open each title to review its file size."}
      Use an unmetered connection and check free space before saving. This player can’t verify metering or queue automatic saves.
      This checklist never deletes watched files. Changes last for this session.${!title ? " Open a series to plan episodes." : ""}</p>
      <div class="trip-line" role="group" aria-label="Trip quality">Trip quality · Playback stays unchanged ${options}</div>${file}`;
  };
  const panel = mountTripReview(root, {
    state, current, series, read, details,
    label: series ? "Plan unwatched episodes" : order ? "Collection checklist" : title ? "Plan this movie" : "Plan saved movies",
    choose(action) {
      if (action.startsWith("quality-")) {
        const quality = Number(action.slice(8));
        if (qualities.includes(quality)) owner.quality = quality;
        return;
      }
      const before = active();
      if (!before || !title) return;
      read();
      if (active()?.key !== before.key || !current()) return;
      const key = estimate(before.key);
      if (action === "forget") owner.estimates.delete(key);
      if (action === "estimate") {
        const sizes = title.sizes(owner.quality), bytes = sizes[sizes.length - 1];
        if (!bytes || offered?.key !== key || offered.bytes !== bytes || !current()) return;
        if (owner.estimates.size >= 512) owner.estimates.clear();
        owner.estimates.set(key, bytes);
      }
    },
    open(index) {
      const row = choices[index];
      if (!row || !current()) return;
      if (row.episode) title?.open(row.episode);
      else if (row.movie) navigate({name:"detail",type:"movie",id:row.movie.id});
    },
  });
  const refresh = () => {
    if (!root.isConnected || !current()) return dispose();
    if (document.hidden) root.textContent = "";
    else panel.refresh();
  };
  function dispose() {
    panels.delete(refresh);
    document.removeEventListener?.("visibilitychange", refresh);
    signal.removeEventListener("abort", dispose);
    panel.dispose();
  }
  panels.add(refresh);
  document.addEventListener?.("visibilitychange", refresh);
  signal.addEventListener("abort", dispose, {once:true});
  return {dispose, refresh};
}
