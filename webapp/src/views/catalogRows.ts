import { browseArtwork } from "../lib/browsePresentation";
import { recommendationCard, recommendationFacts } from "../lib/familyPicker";
import type { HomeLayout, RowStyle } from "../lib/homeLayout";
import { episodeHasAired, isSchedule } from "../lib/series";
import type { MetaItem } from "../lib/types";

export type MountedTitle = { card: HTMLElement; item: MetaItem };
type Cell = {
  card: HTMLElement; row: number; admitted: boolean; title: boolean; key?: string; day?: number; cover?: string;
  poster: string; original: string; backdrop: string; shape?: MetaItem["posterShape"];
};
type Rail = {
  section: HTMLElement; position: number; wide: boolean; order?: RowStyle["order"];
  provider: Cell[]; shown: Cell[]; more: boolean;
};

export const ordinary = (type: string) => type === "movie" || type === "series";

// A catalogue card can still be displayed in place without permission to
// represent a title outside that row. Check provider flags and both hint spellings.
export function previewAllowed(value: unknown, schedule?: "calendar"): boolean {
  if (!recommendationFacts(value, schedule)) return false;
  const row = value as Record<string, unknown>;
  for (const fields of [row, row.behaviorHints, row.behaviourHints]) {
    if (!fields || typeof fields !== "object") continue;
    for (const [key, flag] of Object.entries(fields)) {
      const field = key.replace(/[\s_.-]/g, "").toLowerCase();
      if (/^(?:canplay|allowplayback|playbackallowed|isplayable|playable)$/.test(field) && flag !== true && flag !== 1) return false;
      if (/^(?:is|has|contains)?(?:locked|pending|notinterested|spoilers?|spoilerart|spoilerimage|parentalcontrol)$/.test(field) &&
          flag !== false && flag !== 0) return false;
    }
  }
  return true;
}

function safeCover(item: MetaItem): boolean {
  const url = item.poster;
  if (!url || url.length > 2048 || (item.posterShape !== undefined && item.posterShape !== "poster") ||
      !/^https:\/\/[a-z0-9.-]+\/[a-z0-9._~/-]+$/i.test(url) || /(?:^|\/)\.{1,2}(?:\/|$)/.test(url) ||
      /(?:^|[./_-])(?:stills?|thumbnails?|thumbs?|episodes?|s\d+e\d+|landscape|backdrops?|backgrounds?|fanart|spoilers?)(?:[./_-]|$)/i.test(url)) return false;
  const raw = item as MetaItem & Record<string, unknown>;
  if ([item.background, item.logo, raw.thumbnail, raw.still, raw.stillPath, raw.backdrop].includes(url) ||
      raw.episode != null || raw.season != null || raw.episodeId != null) return false;
  if (item.videos != null && (!Array.isArray(item.videos) || item.videos.length > 256 ||
      item.videos.some(video => video?.thumbnail === url))) return false;
  try { return !!new URL(url).hostname; } catch { return false; }
}

// The calendar day is enough to rank a title. Never borrow an episode or import date.
function releaseDay(item: MetaItem): number | undefined {
  const fields = item as MetaItem & Record<string, unknown>;
  const dates = [fields.released, fields.releaseDate, fields.release_date, fields.first_air_date, item.releaseInfo];
  for (const raw of dates) {
    if (typeof raw !== "string" || raw.length > 48) continue;
    const value = raw.trim();
    if (value.length >= 10 && episodeHasAired({ id: item.id, released: value }, Infinity)) {
      return Number(value.slice(0, 10).replaceAll("-", ""));
    }
  }
  for (const raw of [item.releaseInfo, fields.year, ...dates]) {
    if (typeof raw !== "string" && typeof raw !== "number") continue;
    const year = /^([1-9]\d{3})(?:\s*[-–—]\s*(?:\d{4})?)?$/.exec(String(raw).trim());
    if (year) return Number(year[1]) * 10000 + 101;
  }
}

function cell(row: number, { card, item }: MountedTitle, allowed: boolean): Cell {
  const title = ordinary(item.type) && !isSchedule(item);
  const eligible = allowed && title && recommendationCard(item, item.type) && previewAllowed(item);
  const poster = card.querySelector("img.poster-art")?.getAttribute("data-poster-src") ?? "";
  return { row, card, title, admitted: !card.hidden, poster, original: poster ? item.poster! : "", shape: item.posterShape,
    key: eligible ? JSON.stringify([item.type, item.id]) : undefined,
    cover: eligible && safeCover(item) ? poster : undefined,
    day: title ? releaseDay(item) : undefined,
    backdrop: title && item.posterShape !== "landscape" ? browseArtwork(item.background, true) : "" };
}

// Swap just the image. Detail, save, watched badges and focus keep the same anchor.
function artwork(entry: Cell, wide: boolean, deferred: boolean, current: () => boolean) {
  const { card, poster, backdrop, shape } = entry;
  const url = (wide && backdrop) || poster;
  let image = card.querySelector<HTMLImageElement>("img.poster-art");
  const empty = card.querySelector<HTMLElement>(".poster-art-empty");
  if (empty) empty.hidden = !!url;
  if (!url) { image?.remove(); return; }
  if (!image) {
    image = document.createElement("img");
    image.className = "poster-art";
    image.setAttribute("referrerpolicy", "no-referrer");
    image.setAttribute("loading", "lazy");
    image.setAttribute("decoding", "async");
    image.setAttribute("alt", "");
    card.insertBefore(image, empty);
  }
  const fit = url === poster && (shape === "square" || wide !== (shape === "landscape"));
  image.classList.toggle("catalog-fit", fit);
  // The card menu saves the original cover, even when a backdrop fills the wide slot.
  if (entry.original !== url) image.setAttribute("data-poster-original", entry.original);
  else image.removeAttribute("data-poster-original");
  const attr = deferred && !image.hasAttribute("src") ? "data-poster-src" : "src";
  if (attr === "src") image.removeAttribute("data-poster-src");
  if (image.getAttribute(attr) !== url) image.setAttribute(attr, url);
  image.onerror = wide && backdrop && poster && url !== poster ? () => {
    image.onerror = null;
    if (!image.isConnected || image.closest("[hidden]") || !current()) return;
    image.classList.add("catalog-fit");
    image.setAttribute("src", poster);
  } : null;
}

function rank(rail: Rail, batch?: Cell[]) {
  const { provider, order } = rail;
  if (order) {
    const direction = order === "latest" ? -1 : 1;
    const compare = (a: Cell, b: Cell) =>
      a.day === undefined ? Number(b.day !== undefined) : b.day === undefined ? -1 : direction * (a.day - b.day);
    // Sort only a changed preference or a fresh page. Older cards win equal days.
    const prior = batch ? rail.shown.filter(c => c.title) : [];
    const fresh = (batch ?? provider).filter(c => c.title).sort(compare);
    let i = 0;
    let j = 0;
    // Leave schedules or stations at their original provider positions.
    rail.shown = provider.map(c => {
      if (!c.title) return c;
      return j >= fresh.length || i < prior.length && compare(prior[i], fresh[j]) <= 0 ? prior[i++] : fresh[j++];
    });
  } else rail.shown = provider;
  const body = provider[0]?.card.parentNode;
  if (!body) return;
  const focus = document.activeElement;
  rail.shown.forEach(({ card }, i) => {
    if (body.children[i] !== card) body.insertBefore(card, body.children[i]);
  });
  if (focus && focus !== document.activeElement && body.contains(focus)) (focus as HTMLElement).focus();
}

/** Maintain a winner per exact typed identity. A page compares just its new cards.
 *  A layout or watched-filter change rebuilds winners in displayed order. */
export function catalogRows(keys: string[], sections: (HTMLElement | null | undefined)[], profileWide: boolean,
  current: () => boolean, trackImage?: (card: HTMLElement) => void) {
  const rails = new Map<number, Rail>(), winners = new Map<string, Cell>();
  let hideRepeats = false;
  function compete(entry: Cell, rail: Rail, touched: Set<number>) {
    let hidden = !entry.admitted;
    if (!hidden && hideRepeats && entry.key && rail.position >= 0) {
      const first = winners.get(entry.key);
      if (first && rails.get(first.row)!.position < rail.position) hidden = true;
      else {
        if (first) {
          const focused = first.card === document.activeElement;
          first.card.hidden = true;
          touched.add(first.row);
          if (focused) entry.card.focus();
        }
        winners.set(entry.key, entry);
      }
    }
    if (entry.card.hidden !== hidden) entry.card.hidden = hidden;
  }
  function finish(touched: Set<number>) {
    for (const i of touched) {
      const { section, provider, more } = rails.get(i)!;
      const empty = !more && !provider.some(c => !c.card.hidden);
      section.classList.toggle("rail-empty", empty);
      section.classList.toggle("home-filtered", empty && !!provider.length && !provider.some(c => c.admitted));
    }
  }
  function arrange(order: number[], saved: HomeLayout, watchChanged = false) {
    winners.clear();
    const refreshPins = hideRepeats || saved.hideRepeats === true;
    hideRepeats = saved.hideRepeats === true;
    const touched = new Set<number>();
    order.forEach((i, position) => {
      const section = sections[i]!;
      const style = saved.rowStyles?.[keys[i]];
      const wide = style?.artwork ? style.artwork === "landscape" : profileWide;
      let rail = rails.get(i);
      if (!rail) {
        rail = { section, position, wide, order: style?.order, provider: [], shown: [], more: true };
        rails.set(i, rail);
      }
      rail.position = section.hidden || section.closest<HTMLElement>(".home-folder-rows")?.hidden ? -1 : position;
      section.classList.toggle("catalog-wide", wide);
      if (rail.order !== style?.order) { rail.order = style?.order; rank(rail); }
      for (const entry of rail.provider) {
        if (watchChanged) entry.admitted = !entry.card.hidden;
        compete(entry, rail, touched);
        if (rail.wide !== wide && entry.title) {
          artwork(entry, wide, !!trackImage, current);
          trackImage?.(entry.card);
        }
      }
      rail.wide = wide;
      touched.add(i);
    });
    finish(touched);
    return refreshPins;
  }
  function append(i: number, batch: MountedTitle[], more: boolean, allowed: boolean) {
    const rail = rails.get(i)!;
    const touched = new Set([i]);
    const added = batch.map(title => cell(i, title, allowed));
    rail.more = more;
    for (const entry of added) {
      rail.provider.push(entry);
      compete(entry, rail, touched);
      artwork(entry, rail.wide, !!trackImage, current);
      trackImage?.(entry.card);
    }
    if (rail.order && batch.length) rank(rail, added);
    else if (!rail.order) rail.shown = rail.provider;
    finish(touched);
    const fresh = rail.order && added.length > 1 ? new Set(added) : null;
    const first = (fresh ? rail.shown.find(c => fresh.has(c) && !c.card.hidden) :
      added.find(c => !c.card.hidden))?.card;
    let last: HTMLElement | undefined;
    for (let n = rail.shown.length - 1; n >= 0; n--) {
      if (!rail.shown[n].card.hidden) { last = rail.shown[n].card; break; }
    }
    return { first, last, touched };
  }
  function covers(rows: number[], target: HTMLElement) {
    const urls = new Set<string>();
    for (const i of rows) {
      const rail = rails.get(i);
      if (!rail || rail.section.hidden) continue;
      for (const entry of rail.shown) {
        if (entry.cover && !entry.card.hidden) urls.add(entry.cover);
        if (urls.size === 3) break;
      }
      if (urls.size === 3) break;
    }
    const previous = Array.from(target.querySelectorAll("img"));
    if (previous.length === urls.size && [...urls].every((url, i) =>
      (previous[i].getAttribute("src") ?? previous[i].getAttribute("data-poster-src")) === url)) return;
    target.innerHTML = "";
    for (const url of urls) {
      const tile = document.createElement("span");
      const image = document.createElement("img");
      image.setAttribute("loading", "lazy");
      image.setAttribute("decoding", "async");
      image.setAttribute("referrerpolicy", "no-referrer");
      image.setAttribute("alt", "");
      image.onerror = () => tile.remove();
      image.setAttribute(trackImage ? "data-poster-src" : "src", url);
      tile.appendChild(image);
      target.appendChild(tile);
      trackImage?.(tile);
    }
  }
  // A reload can move a duplicate ahead of the card used to open Detail.
  // Only follow the visible winner of that exact, still admitted card.
  function restoreCard(i: number, href: string) {
    const origin = rails.get(i)?.provider.find(entry => entry.admitted && entry.card.getAttribute("href") === href);
    if (!origin?.key || !hideRepeats) return;
    const winner = winners.get(origin.key)?.card;
    if (winner?.getAttribute("href") === href && !winner.closest("[hidden]")) winner.focus();
  }
  return { arrange, append, covers, restoreCard, clear: (i: number) => rails.delete(i) };
}
