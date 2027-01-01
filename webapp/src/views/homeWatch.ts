import { continueOptions, continueRows, type ContinueView } from "../lib/continueView";
import { editContinueOptions } from "./continueCards";
import { bindMovieWatchBadges } from "./movieWatchBadges";
import { bindPosterOwner, capturePosterViewer } from "../lib/posterOwner";
import { continueWatchingIdentityKeys } from "../lib/continue-watching-dedupe";
import type { HomeWatchOptions, openHomeChoices } from "../lib/homeChoices";
import type { HistoryPlayback, ViewerHistory } from "../lib/nativeSyncProjection";
import { hashFor } from "../lib/router";
import { sessionOwner } from "../lib/vault";
import { captureProgressAdmission, continueWatching, cwSource, hasNativeAccountProjection, hasWatchClockWarning, type CWEntry } from "../lib/store";
import type { MetaItem } from "../lib/types";
import { historyEntry } from "../lib/watchHistoryFile";

type Viewer = ReturnType<typeof openHomeChoices>;
const defaults: HomeWatchOptions = { visibility: "show", split: false, recent: false };
const modes = ["show", "dim", "hide"] as const;

function options(viewer: Viewer) {
  const value = viewer?.choices.watch;
  return value && modes.includes(value.visibility) && typeof value.split === "boolean" && typeof value.recent === "boolean"
    ? value : defaults;
}

const href = ({ id, type }: MetaItem) => hashFor({ name: "detail", type, id });

/** Only the press on a painted progress card carries this offer. A title URL never does. */
export interface ResumeVisit {
  entry: CWEntry;
  latest?: () => CWEntry | undefined;
  chooseSource?: boolean;
  current: () => boolean;
}

function resumeVisit(entry: CWEntry, viewer: NonNullable<Viewer>): ResumeVisit | undefined {
  const { id, type, resumeId, position, duration, updatedAt, nativeAccepted, upNextAfter } = entry;
  if (!id.trim() || !resumeId.trim() || (type !== "movie" && type !== "series") ||
      !Number.isFinite(position) || !Number.isFinite(duration) || !Number.isFinite(updatedAt) ||
      position < 0 || duration < 0 || (duration && position > duration) ||
      (nativeAccepted ? !hasNativeAccountProjection() : !upNextAfter && (!position || !duration)) ||
      (type === "movie" && resumeId !== id)) return;
  // The tap owns a playback grant. Like Watch, it can cross the same
  // viewer's first sync without acquiring profile or history permissions.
  const admitted = captureProgressAdmission(undefined, true);
  const action = continueOptions(options(viewer).row).action;
  if (action === "details") return;
  const file = cwSource(type, id, resumeId);
  const latest = (atPress = false) => {
    const live = viewer.current();
    if (!live || !viewer.ownsChoices() || action !== continueOptions(options(viewer).row).action ||
        !admitted() || hasWatchClockWarning()) return;
    const same = (row: CWEntry) => row.type === type && row.id === id && row.resumeId === resumeId &&
      row.nativeAccepted === nativeAccepted && row.upNextAfter === upNextAfter && row.duration === duration;
    const current = continueWatching().find(same);
    if (!current) return;
    // The visible card must still be exact when pressed. Once admitted, a
    // newer local seek can move either way within that same unfinished file.
    if (current.position !== position || current.updatedAt !== updatedAt) {
      if (atPress || upNextAfter || position >= duration * 0.95 || current.updatedAt < updatedAt ||
          !Number.isFinite(current.updatedAt) || !Number.isFinite(current.position) ||
          current.position <= 0 || current.position >= duration * 0.95 || cwSource(type, id, resumeId) !== file) return;
    }
    if (upNextAfter) return current;
    if (nativeAccepted) {
      // Native display metadata can name a different episode from its watch key. A conflict
      // is skipped by the read-only history projection. Zero offsets have no history entry.
      const history = live.confirmedHistory();
      if (history && (!history.skipped || history.entries.some(row => !row.watched && row.type === type &&
        row.metaId === id && row.videoId === resumeId && row.at * 1000 === current.updatedAt &&
        row.offsetMs / 1000 === current.position))) return current;
      return;
    }
    // Shared legacy browser keys cannot establish that a signed-in viewer owns a previous session's plays.
    if (!sessionOwner().session || hasNativeAccountProjection() || live.playbackHistory().some(row =>
      same(row) && row.position === current.position && row.updatedAt === current.updatedAt)) return current;
    return;
  };
  if (latest(true)) return { entry, latest, current: () => !!latest(), chooseSource: action === "sources" };
}

/** Index one accepted snapshot. Only an exact, typed title completion can
 *  filter a catalogue. Episode ends can still name a recently watched show. */
function watchIndex(source: ViewerHistory | null, progress: CWEntry[], recent: boolean) {
  const watched = new Set<string>(), titles: MetaItem[] = [];
  if (!source) return { watched, titles };
  const canonical = source.canonical ?? ((id: string) => id);
  const key = (type: string, id: string) => JSON.stringify([type, canonical(id)]);
  // Broader aliases may protect a rewatch. Only the precise detail link below
  // can establish permission to remove a particular catalogue card.
  const active = new Set(progress.flatMap(row => [...continueWatchingIdentityKeys({
    type: row.type, id: canonical(row.id), aliases: [row.id, row.resumeId],
  })]));
  const latest = new Map<string, HistoryPlayback>();
  const now = Date.now();
  for (const row of source.entries) {
    if ((row.type !== "movie" && row.type !== "series") || !row.metaId || !row.videoId) continue;
    const identity = key(row.type, row.metaId);
    if (row.at <= (source.retired.get(canonical(row.metaId)) ?? 0) ||
        row.at <= (source.retired.get(canonical(row.videoId, row.metaId)) ?? 0)) continue;
    const prior = latest.get(identity);
    if (!prior || row.at > prior.at || (row.at === prior.at && !row.watched)) latest.set(identity, row);
  }
  const finished = [];
  for (const row of latest.values()) {
    if (!row.watched) continue;
    if (active.size && [...continueWatchingIdentityKeys({ type: row.type, id: canonical(row.metaId) })]
      .some(key => active.has(key))) continue;
    // Use the existing safe title, video identity and clock rules. In particular a
    // URL, missing kind or unrelated episode cannot become a clickable Home card.
    try { historyEntry({ ...row, watchedAt: new Date(row.at * 1000).toISOString() }, now); }
    catch { continue; }
    const item = { id: row.metaId, type: row.type, name: row.title };
    if (row.videoId === row.metaId) watched.add(href(item));
    if (recent) finished.push({ item, at: row.at });
  }
  if (recent) {
    finished.sort((a, b) => b.at - a.at);
    for (const row of finished.slice(0, 20)) titles.push(row.item);
  }
  return { watched, titles };
}

/** The board owns one set of controls and one index. Paging only inspects the
 *  appended DOM nodes. A preference change can reuse every loaded poster. */
export function bindHomeWatch(viewer: Viewer, current: () => boolean,
  rails: (rows: CWEntry[], split: boolean, recent: MetaItem[], view?: ContinueView, expanded?: boolean) => string,
  changed: () => void,
  resume?: (visit: ResumeVisit) => void) {
  const host = document.getElementById("home-viewing");
  const editor = document.getElementById("home-watch-options");
  const edit = document.getElementById("edit-catalogs");
  const status = document.getElementById("catalog-status");
  let saved = options(viewer);
  let expanded = false;
  let wake: number | undefined;
  let painted = new Map<string, CWEntry>();
  let watched = new Set<string>();
  const active = () => !!host?.isConnected && current() && (!viewer || !!viewer.current());
  if (host) bindPosterOwner(host, viewer ? () => !!viewer.current() : capturePosterViewer());
  const board = host?.closest<HTMLElement>(".board");
  const badges = board && viewer ? bindMovieWatchBadges(board) : undefined;
  const filtering = () => saved.visibility !== "show" || saved.recent;
  const control = (name: string) => document.getElementById("home-" + name);

  function paintRails(host: HTMLElement, progress: CWEntry[], titles: MetaItem[], view?: ContinueView) {
    const focus = document.activeElement;
    const wasInside = !!focus && host.contains(focus);
    const previous = wasInside && (focus.closest(".card-wrap")?.querySelector("a.poster") ?? focus).getAttribute("href");
    painted = new Map((view ? [...view.rows, ...view.unknown] : progress).map(row => [href(row), row]));
    host.innerHTML = rails(progress, saved.split, titles, view, expanded);
    if (wake !== undefined) window.clearTimeout(wake);
    wake = undefined;
    if (view && Number.isFinite(view.wake) && !document.hidden) {
      wake = window.setTimeout(() => refresh(), Math.min(2_147_000_000, Math.max(1, view.wake - Date.now())));
    }
    badges?.paint(host);
    host.hidden = !host.children.length;
    if (wasInside) {
      const option = focus.id?.startsWith("cw-") && document.getElementById(focus.id);
      if (option && host.contains(option)) { option.focus(); return; }
      const links = Array.from(host.querySelectorAll<HTMLElement>("a.poster"));
      const same = links.find(link => link.getAttribute("href") === previous);
      const action = focus.classList.contains("card-remove") ? ".card-remove"
        : focus.classList.contains("card-details") ? ".card-details" : null;
      const control = action && same?.closest(".card-wrap")?.querySelector<HTMLElement>(action);
      (control || same || links[0] || edit)?.focus();
    }
  }

  function refresh(paint = true) {
    if (!host || !active()) return false;
    const progress = continueWatching();
    const live = viewer?.current();
    const source = filtering() || (paint && progress.some(row => row.nativeAccepted || row.type === "series"))
      ? live?.confirmedHistory() ?? null : null;
    const index = watchIndex(filtering() ? source : null, progress, saved.recent);
    let view: ContinueView | undefined;
    if (paint && live && progress.length) {
      const uncertain = hasWatchClockWarning();
      // Shared legacy keys cannot lend times or episode counts to a signed-in viewer.
      const known = sessionOwner().session && !hasNativeAccountProjection()
        ? new Map(live.playbackHistory().map(row => [href(row), row])) : null;
      view = continueRows(progress, saved.row, source, live.finishedEpisodes, Date.now(), row => {
        if (uncertain) return false;
        if (!known || row.upNextAfter) return true;
        const proof = known.get(href(row));
        return !!proof && proof.resumeId === row.resumeId && proof.updatedAt === row.updatedAt &&
          proof.duration === row.duration && proof.position === row.position;
      });
    }
    if (!active()) return false;
    watched = index.watched;
    if (paint) paintRails(host, progress, index.titles, view);
    if (!viewer || !editor) return true;
    editor.hidden = false;
    for (const mode of modes) control("watch-" + mode)?.setAttribute("aria-pressed", String(saved.visibility === mode));
    control("cw-split")?.setAttribute("aria-pressed", String(saved.split));
    control("watch-recent")?.setAttribute("aria-pressed", String(saved.recent));
    return true;
  }

  function save(next: HomeWatchOptions) {
    if (!viewer || !active()) return false;
    if (saved.visibility === next.visibility && saved.split === next.split && saved.recent === next.recent && saved.row === next.row) return true;
    if (!viewer.save({ ...viewer.choices, watch: next === defaults ? undefined : next })) {
      const message = next.row !== saved.row ? document.getElementById("cw-status") :
        edit?.getAttribute("aria-expanded") === "true" ? status : document.getElementById("home-status");
      if (message) message.textContent = "Could not save. Reload Home and try again.";
      return false;
    }
    const repaint = next.visibility !== saved.visibility;
    const rebuild = next.recent !== saved.recent || next.split !== saved.split || next.row !== saved.row;
    saved = next;
    if (!refresh(rebuild)) return false;
    if (repaint) { badges?.refresh(); changed(); }
    if (status && next !== defaults) status.textContent = "Home watch options saved.";
    return true;
  }

  if (viewer && editor) {
    editor.addEventListener("click", event => {
      if (edit?.getAttribute("aria-expanded") !== "true") return;
      const id = (event.target as HTMLElement).closest("button")?.id;
      for (const mode of modes) if (id === "home-watch-" + mode) save({ ...saved, visibility: mode });
      if (id === "home-cw-split") save({ ...saved, split: !saved.split });
      if (id === "home-watch-recent") save({ ...saved, recent: !saved.recent });
    });
  }
  host?.addEventListener("click", event => {
    // A click may beat the storage event for a profile switch. Do not let an
    // outgoing rail remove progress from the newly selected viewer.
    if (!active()) { event.preventDefault(); event.stopPropagation(); return; }
    const button = (event.target as HTMLElement).closest<HTMLElement>("[data-cw]");
    if (viewer && button && host.contains(button)) {
      event.preventDefault();
      const field = button.dataset.cw!;
      if (field === "options") {
        expanded = !expanded;
        button.setAttribute("aria-expanded", String(expanded));
        const panel = document.getElementById("cw-preferences");
        if (panel) panel.hidden = !expanded;
      } else if (!button.closest("[hidden]")) {
        const row = editContinueOptions(continueOptions(saved.row), field);
        if (row) save({ ...saved, row });
      }
      return;
    }
    const card = (event.target as HTMLElement).closest<HTMLAnchorElement>(".card-wrap a.poster");
    if (resume && card && viewer && !event.defaultPrevented && !event.altKey && !event.metaKey &&
        !event.shiftKey && !event.ctrlKey && !event.button && host.contains(card)) {
      // A touch hold can produce a trailing click on the poster underneath the menu.
      if (document.body.querySelector(".ctx-menu")) { event.preventDefault(); event.stopPropagation(); return; }
      const entry = painted.get(card.getAttribute("href") ?? "");
      const visit = entry && resumeVisit(entry, viewer);
      if (visit) {
        event.preventDefault();
        resume(visit);
        return;
      }
    }
    if ((event.target as HTMLElement).closest("#home-hide-recent") && save({ ...saved, recent: false })) {
      (edit && !edit.hidden ? edit : document.getElementById("featured-auto"))?.focus();
    }
  });

  const update = () => {
    if (refresh() && saved.visibility !== "show") changed();
  };
  const storage = ({ key }: StorageEvent) => {
    if (key?.startsWith("vortx.history.v1.") || key?.startsWith("vortx.web.cw.")) update();
  };
  const projection = () => { if (hasNativeAccountProjection()) update(); };
  const visibility = () => {
    if (document.hidden) {
      if (wake !== undefined) window.clearTimeout(wake);
      wake = undefined;
    } else if (viewer) refresh();
  };
  document.addEventListener?.("visibilitychange", visibility);
  refresh();
  window.addEventListener("vortx:library-changed", projection);
  window.addEventListener("vortx:progress-removed", update);
  window.addEventListener("storage", storage);
  return {
    hidden: (item: MetaItem) => saved.visibility === "hide" && watched.has(href(item)),
    decorate(card: HTMLElement) {
      const done = saved.visibility !== "show" && watched.has(card.getAttribute("href") ?? "");
      const dim = done && saved.visibility === "dim";
      if (card.hidden !== (done && !dim)) card.hidden = done && !dim;
      if (dim !== card.classList.contains("home-watched")) {
        card.classList.toggle("home-watched", dim);
        const name = card.querySelector(".poster-name");
        if (name && dim) {
          const check = document.createElement("span");
          check.setAttribute("role", "img");
          check.setAttribute("aria-label", "Watched");
          check.textContent = "✓ ";
          name.insertBefore(check, name.firstChild);
        } else name?.querySelector('[aria-label="Watched"]')?.remove();
      }
      badges?.decorate(card);
      return !card.hidden;
    },
    reset: () => save(defaults),
    dispose() {
      badges?.dispose();
      if (wake !== undefined) window.clearTimeout(wake);
      document.removeEventListener?.("visibilitychange", visibility);
      window.removeEventListener("vortx:library-changed", projection);
      window.removeEventListener("vortx:progress-removed", update);
      window.removeEventListener("storage", storage);
    },
  };
}
