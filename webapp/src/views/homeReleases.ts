import { canonicalPlaybackIdentity } from "../lib/continue-watching-dedupe";
import { escapeHtml } from "../lib/dom";
import type { openHomeChoices } from "../lib/homeChoices";
import { bindPosterOwner } from "../lib/posterOwner";
import { episodeHasAired, isSchedule } from "../lib/series";
import type { MetaItem } from "../lib/types";
import { recommendationViewerAllowed } from "../lib/homeLayout";
import { selectedStorageProfile } from "../lib/profiles";
import { previewAllowed } from "./catalogRows";

type Source = { i: number; key: string; type: string; label: string; row: HTMLElement };
type Release = { item: MetaItem; date: string; identity: string };
type Card = { release: Release; at: number; day: string; key: string; node: Element };

// Treat provider namespaces as title routes, never as opaque fallbacks for
// episodes or contradictory media types. Preserve the spelling of other IDs.
function titleIdentity(id: string, type: string): string | null {
  const value = id.toLowerCase();
  if (/^(?:imdb:|tt\d)/.test(value)) {
    if (!/^(?:imdb:)?tt(?!0+$)\d{1,10}$/.test(value)) return null;
  } else if (/^(?:tmdb|tvdb):/.test(value)) {
    const match = /^(?:tmdb|tvdb):(?:(movie|series|tv|show):)?([1-9]\d{0,9})$/.exec(value);
    if (!match || (match[1] && (match[1] === "movie") !== (type === "movie"))) return null;
    if (value.startsWith("tvdb:")) return JSON.stringify([type, "tvdb:" + match[2]]);
  } else if (/^(?:kitsu|anilist|mal|anidb):/.test(value)) {
    if (!/^[a-z]+:[1-9]\d{0,9}$/.test(value)) return null;
  } else return JSON.stringify([type, id]);
  return canonicalPlaybackIdentity(id, type);
}

// Accept only a real calendar day or an offset-bearing instant. A year, ingestion
// time, schedule or episode is not evidence of a title's release.
function release(item: MetaItem): Release | undefined {
  const { type, id, name, poster } = item;
  if ((type !== "movie" && type !== "series") || isSchedule(item) || id !== id.trim() ||
      /[\u0000-\u001f\u007f]|:\/\//.test(id) || /[\u0000-\u001f\u007f]|:\/\//.test(name)) return;
  const fields = item as MetaItem & { released?: unknown; releaseDate?: unknown; release_date?: unknown; first_air_date?: unknown };
  // Skip sparse aliases (often just a year). A full primary date is authoritative
  // even when it is invalid or outside the window.
  const raw = [fields.released, fields.releaseDate, fields.release_date, fields.first_air_date, item.releaseInfo]
    .find((value): value is string => typeof value === "string" && value.trim().length >= 10);
  if (!raw || !episodeHasAired({ id, released: raw }, Infinity)) return;
  const date = raw.trim();
  if (/[+-](?:14:(?!00)|1[5-8]:)/.test(date)) return;
  const identity = titleIdentity(id, type);
  if (identity && previewAllowed(item, "calendar")) return { item: { type, id, name, poster }, date, identity };
}

function dayStart(now: number, offset: number) {
  const local = new Date(now);
  return new Date(local.getFullYear(), local.getMonth(), local.getDate() + offset).getTime();
}

// Bare ISO dates otherwise parse as UTC and move to the previous day west of Greenwich.
function releaseTime(date: string) {
  return Date.parse(date.length === 10 ? date + "T00:00:00" : date);
}

function project(sources: Source[], mounted: WeakMap<Element, Release>, now: number) {
  const today = dayStart(now, 0), yesterday = dayStart(now, -1);
  let next = Infinity;
  const cards = new Map<string, Card>();
  for (const source of sources) {
    for (const node of source.row.querySelectorAll("a.poster:not([hidden])")) {
      const release = mounted.get(node);
      if (!release || release.item.type !== source.type) continue;
      const { date, identity } = release;
      const at = releaseTime(date);
      if (!Number.isFinite(at) || at < yesterday) continue;
      if (at > now) { next = Math.min(next, at); continue; }
      const prior = cards.get(identity);
      if (prior && prior.at >= at) continue;
      if (prior) cards.delete(identity); // Keep the winning source's position among equal dates.
      cards.set(identity, { release, at, key: source.key, node, day: at >= today ? "Today" : "Yesterday" });
    }
  }
  if (cards.size) next = Math.min(next, dayStart(now, 1));
  return { cards: [...cards.values()].sort((a, b) => b.at - a.at).slice(0, 24), next };
}

/** Only cards actually mounted by Home enter the projection. Rows own their own
 * requests and cursors. Dropping a row also drops its dates and poster metadata. */
export function bindHomeReleases(viewer: NonNullable<ReturnType<typeof openHomeChoices>>, rows: (selected?: string[]) => Source[] | null,
  poster: (item: MetaItem) => string, watch: { decorate(card: HTMLElement): boolean }) {
  const host = document.getElementById("home-releases")!;
  const editor = document.getElementById("home-release-options")!;
  const buttons = document.getElementById("release-sources")!;
  const all = document.getElementById("release-all")!;
  const clear = document.getElementById("release-clear")!;
  const status = document.getElementById("release-status")!;
  const edit = document.getElementById("edit-catalogs")!;
  if (!host || !editor || !buttons || !all || !clear || !status || !edit) return;
  const mounted = new WeakMap<Element, Release>();
  const viewerID = selectedStorageProfile()?.id;
  const automatic = () => viewer.choices.releases === "all";
  const selection = (sources: Source[]) => {
    const selected = viewer.releaseSources;
    return selected === "all" ? sources.map(row => row.key) : selected ?? [];
  };
  const editing = () => edit.getAttribute("aria-expanded") === "true";
  let timer: number | undefined;
  let shown: Card[] = [];
  let disposed = false;
  let selectedRows = new Set<number>();
  let batchHasDate = false;
  let buttonMarkup = "";
  const available = (includeAll = false) => {
    const selected = viewer.releaseSources;
    if (disposed || !host.isConnected || !selected || !viewerID ||
        !viewer.ownsChoices() || !recommendationViewerAllowed(viewerID)) return null;
    return rows(includeAll || selected === "all" ? undefined : selected);
  };
  bindPosterOwner(host, () => {
    const admitted = available();
    if (!admitted) return false;
    const keys = new Set(admitted.map(source => source.key));
    // A tab waking from sleep may receive an action before its delayed rollover timer.
    const now = Date.now(), yesterday = dayStart(now, -1);
    const current = shown.every(card => {
      const at = releaseTime(card.release.date);
      return at >= yesterday && at <= now && keys.has(card.key) && card.node.isConnected && !card.node.closest("[hidden]");
    });
    if (!current) refresh();
    return current;
  });

  function controls(sources: Source[]) {
    if (!editing()) return;
    const selected = selection(sources);
    all.setAttribute("aria-pressed", String(automatic()));
    const active = document.activeElement;
    const prior = active && buttons.contains(active) ? active.id : "";
    editor.hidden = !sources.length && !selected.length && !automatic();
    const counts = new Map<string, number>();
    for (const { label } of sources) counts.set(label, (counts.get(label) ?? 0) + 1);
    const html = sources.map(({ i, key, label }) => {
      const pressed = selected.includes(key);
      const title = counts.get(label) === 1 ? label : label + " · Row " + (i + 1);
      const check = pressed ? '<span aria-hidden="true">✓&nbsp;</span>' : "";
      return `<button type="button" class="board-unhide" id="release-source-${i}" data-release="${i}" aria-pressed="${pressed}">${check}${escapeHtml(title)}</button>`;
    }).join("");
    if (buttonMarkup !== html) buttons.innerHTML = buttonMarkup = html;
    clear.hidden = !selected.length && !automatic();
    const summary = clear.hidden ? "Off" : shown.length ? `${selected.length} selected` : "No recent releases in the visible rows.";
    if (status.textContent !== summary) status.textContent = summary;
    if ((prior && !active?.isConnected) || (active === clear && clear.hidden)) {
      (document.getElementById(prior) ?? buttons.querySelector("button") ?? edit)?.focus();
    }
  }

  function paint(cards: Card[]) {
    if (shown.length !== cards.length || cards.some((card, i) =>
      shown[i].release !== card.release || shown[i].day !== card.day)) {
      const active = document.activeElement;
      const index = Array.from(host.querySelectorAll("a.poster")).findIndex(node => node === active);
      host.innerHTML = cards.length ? `<h2 class="rail-title" id="rail-releases">Latest releases</h2>
        <div class="rail" role="list">${cards.map(({ release }) => poster(release.item)).join("")}</div>` : "";
      host.hidden = !cards.length;
      const links = Array.from(host.querySelectorAll<HTMLElement>("a.poster"));
      links.forEach((link, i) => {
        // These copies open normal Detail, but must not start another metadata lookup on dwell.
        link.removeAttribute("data-focus-movie");
        const label = document.createElement("span");
        label.className = "release-day";
        label.textContent = cards[i].day;
        link.appendChild(label);
      });
      if (index >= 0) {
        const same = links.find(link => link.getAttribute("href") === active?.getAttribute("href"));
        (same ?? links[Math.min(index, links.length - 1)] ?? edit)?.focus();
      }
      shown = cards;
    }
    for (const link of host.querySelectorAll<HTMLElement>("a.poster")) watch.decorate(link);
  }

  function refresh() {
    if (timer !== undefined) window.clearTimeout(timer);
    timer = undefined;
    if (disposed) return;
    if (!editing() && buttonMarkup) buttons.innerHTML = buttonMarkup = "";
    if (!editing() && !viewer.releaseSources?.length && !shown.length) return;
    const sources = available(editing());
    if (!sources) {
      paint([]);
      buttons.innerHTML = buttonMarkup = "";
      editor.hidden = true;
      return;
    }
    let selected = sources;
    if (editing() && !automatic()) {
      const lookup = new Map(sources.map(row => [row.key, row]));
      selected = selection(sources).flatMap(key => lookup.get(key) ?? []);
    }
    selectedRows = new Set(selected.map(source => source.i));
    const now = Date.now();
    const { cards, next } = project(selected, mounted, now);
    paint(cards);
    controls(sources);
    // Civil days can be 23 or 25 hours. Also pick up clock and zone changes while open.
    if (Number.isFinite(next) && !document.hidden) timer = window.setTimeout(refresh, Math.min(60_000, next - now));
  }

  editor.addEventListener("click", event => {
    const button = (event.target as HTMLElement).closest("button");
    if (!button?.isConnected || !editing()) return;
    const sources = available(true);
    if (!sources) return;
    const key = sources.find(source => source.i === Number(button.dataset.release))?.key;
    if (!key && button !== clear && button !== all) return;
    const prior = selection(sources);
    const next = button === all ? "all" : !key ? [] : prior.includes(key) ? prior.filter(value => value !== key) : [...prior, key];
    if (next.length > 512 || !viewer.save({ ...viewer.choices, releases: next.length ? next : undefined })) {
      status.textContent = "Could not save. Reload Home and try again.";
      return;
    }
    refresh();
  });
  const storage = ({ key }: StorageEvent) => {
    if (key === viewer.key || key === "vortx.web.hiddenRails.v1") refresh();
  };
  edit.addEventListener("click", refresh);
  window.addEventListener("storage", storage);
  window.addEventListener("focus", refresh);
  window.addEventListener("pageshow", refresh);
  document.addEventListener("visibilitychange", refresh);
  refresh();
  return {
    refresh,
    rendered(i: number) {
      // Tracking and mounting a page are synchronous. Loading undated or
      // historical catalogues shouldn't rescan every previously mounted row.
      const changed = batchHasDate && (automatic() || selectedRows.has(i));
      batchHasDate = false;
      if (changed) refresh();
      else if (editing()) {
        const sources = available(true);
        if (sources) controls(sources);
      }
    },
    track(card: HTMLElement, item: MetaItem) {
      const candidate = release(item);
      if (!candidate) return;
      mounted.set(card, candidate);
      batchHasDate ||= releaseTime(candidate.date) >= dayStart(Date.now(), -1);
    },
    dispose() {
      disposed = true;
      if (timer !== undefined) window.clearTimeout(timer);
      edit.removeEventListener("click", refresh);
      window.removeEventListener("storage", storage);
      window.removeEventListener("focus", refresh);
      window.removeEventListener("pageshow", refresh);
      document.removeEventListener("visibilitychange", refresh);
    },
  };
}
