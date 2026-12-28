import { addonOrder, affectsAddonOrder } from "../lib/addonOrder";
import "../styles/live.css";
import type { Addon, MetaItem } from "../lib/types";
import { catalogRefs, catalogPages } from "../lib/addon";
import { escapeHtml, httpUrl } from "../lib/dom";
import { icon } from "../lib/icons";
import { acceptNewLocalViewer, activeProfileId, onProfilesChange } from "../lib/profiles";
import { sessionOwner } from "../lib/vault";
import { readProviderText } from "../lib/responseBytes";
import { hashFor, parseRoute } from "../lib/router";
import {
  LiveChannelNumbers, LiveLibraryPolicy, LiveNumberEntry, LivePrefs, LiveReminderPolicy, onLiveMemoryPurged,
  cells, channelsFrom, guideWindow, isLiveType, isOn, keyOf, marks, metaUrl, programmes, restartProgramme, segments, shiftedWindow,
} from "../lib/liveGuide";
import type { LiveChannelLookup, LiveGuideChannel, LiveGuideProgramme, LiveGuideWindow, LiveNumberState, LiveStorage } from "../lib/liveGuide";

// Live TV: the channels from every installed live catalog. Above them sit the profile's own Favourites and Recent
// channels with a Previous chip, and a TV guide view lays each channel's schedule across time (from its add-on's
// meta). In the guide, typing a channel number jumps to it. A reminder set in the guide shows as a banner here
// from two minutes before the programme; the web never asks for notification permission. The rules live in
// lib/liveGuide.ts, shared with Apple and Android.

const GUIDE_HOURS = 2;
const SCHEDULE_FRESH_MS = 15 * 60_000;
const SCHEDULE_RETRY_MS = 30_000;
const MAX_LOADS = 4;
const BANNER_TICK_MS = 15_000;

type Listing = { list: LiveGuideProgramme[]; stationVerified: boolean; attributed: boolean };
type Schedule = ({ state: "loaded"; at: number; failedAt?: number } & Listing) | { state: "none"; at: number };

let prefs: LivePrefs | null = null;
let channels: LiveGuideChannel[] = [];
let numbers = LiveChannelNumbers.lineup<LiveGuideChannel>([]);

function refreshNumbers(): void {
  const page = guideCurrent;
  const live = memory();
  if (!page?.current() || live.profileId !== activeProfileId()) {
    numbers = LiveChannelNumbers.lineup<LiveGuideChannel>([]);
    return;
  }
  numbers = page.bound
    ? live.numbering(channels, live.reminderBinding, sessionOwner().session?.account.id ?? null)
    : LiveChannelNumbers.lineup(channels);
}
let view: "channels" | "guide" = "channels";
let favouritesOnly = false;
let guideSpan: LiveGuideWindow = guideWindow(Date.now(), GUIDE_HOURS);
// Channel IDs can be reused by a different installation or viewer. Each loaded guide owns its own previews.
const schedules = new WeakMap<LiveGuideChannel, Schedule>();
const nextChange = new WeakMap<LiveGuideChannel, number>();
const pending = new WeakSet<LiveGuideChannel>();
const visibleRows = new Set<LiveGuideChannel>();
let rowObserver: IntersectionObserver | undefined;
interface LivePage {
  bound: boolean;
  current(): boolean;
  sources: { addonBase: string; cursor: ReturnType<typeof catalogPages> }[];
  reading: boolean;
}
let guideCurrent: LivePage | undefined;
let visit = 0;
function guideVisible(): boolean {
  return parseRoute().name === "live" && !!guideCurrent?.current();
}
let loads = 0;
const queue: LiveGuideChannel[] = [];
let entry: LiveNumberState = LiveNumberEntry.empty;
let missing: number | null = null;
let numberTimer = 0;
let bannerShown = "";
let teardown: (() => void) | null = null;

function liveRefs(addons: Addon[]) {
  return catalogRefs(addons).filter((r) => isLiveType(r.def.type));
}

function memory(): LivePrefs {
  if (!prefs) prefs = new LivePrefs(deviceStorage(), activeProfileId());
  return prefs;
}

// Kept for this visit when the browser refuses storage.
let visitOnly: Map<string, string> | null = null;

function deviceStorage(): LiveStorage {
  try {
    const storage = window.localStorage;
    void storage.length;
    return storage;
  } catch {
    const values = (visitOnly = new Map<string, string>());
    return { getItem: (k) => values.get(k) ?? null, setItem: (k, v) => void values.set(k, v), removeItem: (k) => void values.delete(k) };
  }
}

// Retire the listing before a profile bind can synchronously notify its observers.
function retireListing(): void {
  guideCurrent = undefined;
  numbers = LiveChannelNumbers.lineup<LiveGuideChannel>([]);
  channels = [];
  clearNumber();
  forgetRows();
  const more = document.getElementById("live-more-wrap");
  if (more) { more.innerHTML = ""; more.hidden = true; }
  if (document.getElementById("live-root")) paint();
}

onLiveMemoryPurged(() => {
  visit += 1;
  retireListing();
  visitOnly?.clear();
  prefs?.refresh();
});

/** Render the Live shell: a heading and either the channels (filled by loadLive) or, with no live add-on, an empty state. */
export function renderLive(host: HTMLElement, addons: Addon[]): void {
  teardown?.();
  visit += 1;
  channels = [];
  numbers = LiveChannelNumbers.lineup<LiveGuideChannel>([]);
  guideCurrent = undefined;
  forgetRows();
  bannerShown = "";
  entry = LiveNumberEntry.empty;
  missing = null;
  if (!liveRefs(addonOrder(addons, "catalog").addons).length) {
    host.innerHTML = `
      <div class="discover">
        <div class="discover-head"><h1 class="page-title">Live</h1></div>
        <div class="empty-state">
          <h2>No live channels yet</h2>
          <p>Live TV needs a channels add-on. Install one from Add-ons (any catalog that serves tv or
             channel content) and your channels will appear here.</p>
          <a class="chip" href="#/addons">Manage add-ons</a>
        </div>
      </div>`;
    return;
  }
  host.innerHTML = `
    <div class="discover live-page" id="live-root">
      <div class="discover-head"><h1 class="page-title">Live</h1></div>
      <div id="live-banner" role="status" aria-live="polite"></div>
      <div class="live-bar" id="live-bar"></div>
      <div id="live-body"><div class="grid" role="list">${skeleton()}</div></div>
      <div class="live-bar" id="live-more-wrap"></div>
      <div id="live-number" class="live-number" role="status" aria-live="assertive" hidden></div>
    </div>`;
}

/** Fetch the live catalogs, then paint and wire the page. */
export async function loadLive(addons: Addon[]): Promise<void> {
  const order = addonOrder(addons, "catalog");
  const refs = liveRefs(order.addons);
  const root = document.getElementById("live-root");
  if (!refs.length || !root) return;
  const issued = ++visit;
  const current = () => visit === issued && root.isConnected && order.current();
  const sources = refs.map(({ addon, def }) => ({
    addonBase: addon.transportUrl, cursor: catalogPages({ addon: { ...addon }, def: { ...def } }),
  }));
  const pages = await Promise.all(sources.map(source => source.cursor.read(current)));
  if (!current()) return;
  teardown?.();
  channels = channelsFrom(sources.map(({ addonBase }, i) => ({ addonBase, items: pages[i] ?? [] })));
  memory().bind(activeProfileId());
  guideCurrent = { bound: order.bound, current, sources, reading: false };
  clearNumber();
  refreshNumbers();
  wire(root);
  paint();
  paintMore(guideCurrent);
}

/** The current Live page stays underneath its Detail overlay. Only that page may offer neighbours. */
export function liveChannelLookup(type: string, id: string): LiveChannelLookup | undefined {
  const admitted = guideCurrent;
  if (!isLiveType(type) || !admitted || !admitted.bound || !admitted.current()) return;
  const lineup = channels;
  const visible = channels.filter(c => typeof c.type === "string" && isLiveType(c.type) && typeof c.id === "string" && c.id.trim() &&
    (view !== "guide" || !favouritesOnly || memory().isFavourite(favouriteKey(c))));
  const route = parseRoute();
  if (route.name !== "detail") return;
  const index = visible.findIndex(c => c.type === type && c.id === id &&
    (route.station ? c.stationKey === route.station : c.legacyKey !== undefined));
  if (index < 0) return;
  const selectedKey = route.station;
  let retired = false;
  const current = () => {
    const route = parseRoute();
    if (route.name !== "detail" || route.type !== type || route.id !== id || route.station !== selectedKey ||
        guideCurrent !== admitted || channels !== lineup || !admitted.current()) retired = true;
    return !retired;
  };
  if (!current()) return;
  const lookup: LiveChannelLookup = step => {
    const target = visible[index + step];
    if (!target || !current()) return;
    const schedule = schedules.get(target);
    const now = Date.now();
    const list = schedule?.state === "loaded" && schedule.failedAt === undefined &&
      now >= schedule.at && now - schedule.at < SCHEDULE_FRESH_MS ? schedule.list : [];
    const playing = list.find(p => isOn(p, now));
    const next = list.find(p => p.start > now);
    const label = [target.name, playing && "Now " + playing.title, next && "Next " + next.title].filter(Boolean).join(" · ");
    return { label, open() {
      if (!current()) return;
      retired = true;
      openChannel(target);
    } };
  };
  const station = visible[index];
  lookup.allowsSharedSources = station.legacyKey !== undefined;
  lookup.accepts = (key, transport) => key === station.stationKey && transport === station.addonBase && current();
  const linear = ["tv", "channel", "channels", "linear", "iptv", "live"].includes(type.toLowerCase());
  if (linear) {
    const live = memory(), viewer = live.profileId;
    lookup.confirmPlayback = () => {
      if (current() && viewer === live.profileId && viewer === activeProfileId() && channels.includes(station))
        live.recordOpened(station.stationKey, station.legacyKey);
    };
  }
  lookup.programme = (source, now) => {
    if (!linear || !current() || !source || station.addonBase !== source) return;
    const schedule = schedules.get(station);
    if (schedule?.state !== "loaded" || schedule.failedAt !== undefined || !schedule.attributed ||
        now < schedule.at || now - schedule.at >= SCHEDULE_FRESH_MS) return null;
    return restartProgramme(schedule.list, id, now) ?? null;
  };
  return lookup;
}

/** A different tab cannot send the profile-change event. Wire this at app startup
 *  so an empty or still-loading guide also gets the replacement viewer's add-ons. */
export function observeLiveStorage(reload: () => void): () => void {
  const changed = ({ key }: StorageEvent) => {
    if (!affectsAddonOrder(key) || parseRoute().name !== "live") return;
    visit += 1;
    teardown?.();
    retireListing();
    acceptNewLocalViewer();
    reload();
  };
  window.addEventListener("storage", changed);
  return () => window.removeEventListener("storage", changed);
}

function wire(root: HTMLElement): void {
  const alive = () => root.isConnected;
  const owner = guideCurrent;
  const onClick = (event: MouseEvent) => {
    if (!owner || owner !== guideCurrent || !alive() || !guideVisible()) {
      event.preventDefault();
      return;
    }
    handleClick(event);
  };
  const onKey = (event: KeyboardEvent) => { if (alive()) handleKey(event); else stop(); };
  const stopPrefs = memory().subscribe(() => { if (alive() && parseRoute().name === "live") paint(); });
  function checkViewer(): void {
    if (!alive() || !owner || owner !== guideCurrent) return;
    const viewer = activeProfileId();
    if (viewer !== memory().profileId || !owner.current()) retireListing();
    memory().bind(viewer);
  }
  const stopProfiles = onProfilesChange(checkViewer);
  const onRemoteProfile = (event: Event) => {
    if ((event as CustomEvent).detail?.fromSync || memory().profileId !== activeProfileId()) checkViewer();
  };
  window.addEventListener("vortx:profile-changed", onRemoteProfile);
  const timer = window.setInterval(() => {
    if (!alive()) return stop();
    if (owner !== guideCurrent || !guideVisible() || document.hidden) return;
    paintBanner();
    if (view === "guide") visibleRows.forEach(requestSchedule);
  }, BANNER_TICK_MS);
  root.addEventListener("click", onClick);
  document.addEventListener("keydown", onKey, true);
  function stop(): void {
    forgetRows();
    root.removeEventListener("click", onClick);
    document.removeEventListener("keydown", onKey, true);
    window.clearInterval(timer);
    window.clearTimeout(numberTimer);
    stopPrefs();
    stopProfiles();
    window.removeEventListener("vortx:profile-changed", onRemoteProfile);
    teardown = null;
  }
  teardown = stop;
}

function paint(): void {
  forgetRows();
  paintBanner();
  paintBar();
  const body = document.getElementById("live-body");
  if (!body) return;
  if (!channels.length) {
    body.innerHTML = `<p class="muted">No live channels available right now.</p>`;
    return;
  }
  body.innerHTML = view === "guide" ? guideMarkup() : channelsMarkup();
  if (view === "guide" && guideVisible()) observeRows(body);
}

// ---- The bar: Channels / TV guide, and the previous channel ---------------------------------------------------------

function paintBar(): void {
  const bar = document.getElementById("live-bar");
  if (!bar) return;
  const previousKey = memory().previousKey;
  const previous = previousKey ? LiveLibraryPolicy.channels([previousKey], channels)[0] : undefined;
  const tab = (id: typeof view, label: string) =>
    `<button class="chip${view === id ? " selected" : ""}" type="button" data-action="live-view" data-view="${id}" aria-pressed="${view === id}">${label}</button>`;
  bar.innerHTML = `
    ${tab("channels", "Channels")}${tab("guide", "TV guide")}
    ${previous ? `<a class="chip" href="${escapeHtml(detailHref(previous))}" data-action="live-open" data-key="${escapeHtml(keyOf(previous))}"
        aria-label="Previous channel, ${escapeHtml(previous.name)}">${icon("back")}Previous: ${escapeHtml(previous.name)}</a>` : ""}`;
}

/** Each control advances only its own catalogue. Never put a configured address in the DOM. */
function paintMore(page: LivePage): void {
  const wrap = document.getElementById("live-more-wrap");
  if (!wrap) return;
  wrap.innerHTML = page.sources.map(({ cursor }, index) => {
    if (cursor.done) return "";
    const label = cursor.failed ? "Retry channels" : "Load more channels";
    const source = page.sources.length > 1 ? " · Source " + (index + 1) : "";
    return '<button type="button" class="chip" data-action="live-more" data-provider="' +
      index + '">' + label + source + '</button>';
  }).join("");
  wrap.hidden = !wrap.querySelector("button");
}

async function moreChannels(action: HTMLElement): Promise<void> {
  const page = guideCurrent, wrap = document.getElementById("live-more-wrap");
  if (!page || page.reading || !wrap?.contains(action) || !guideVisible()) return;
  const source = page.sources[Number(action.dataset.provider)];
  if (!source || source.cursor.done) return;
  const current = () => guideCurrent === page && wrap.isConnected && guideVisible();
  page.reading = true;
  wrap.setAttribute("aria-busy", "true");
  const original = action.textContent;
  action.textContent = "Loading channels…";
  const controls = wrap.querySelectorAll("button");
  controls.forEach(control => control.setAttribute("aria-disabled", "true"));
  try {
    const items = await source.cursor.read(current);
    if (!items || !current()) return;
    const focused = document.activeElement instanceof HTMLElement ? document.activeElement : null;
    const rail = (node: HTMLElement) => node.closest("section[aria-labelledby]")?.getAttribute("aria-labelledby")
      ?? node.closest<HTMLElement>(".live-row")?.dataset.row;
    const originalRail = focused && rail(focused);
    const count = channels.length;
    if (items.length) {
      // Append in selection order so channel numbers stay put. Recompute legacy aliases
      // across providers and keep each existing station's own schedule and pending read.
      const next = channelsFrom([{ addonBase: source.addonBase, items }], channels);
      if (next.length > count || next.some((station, i) => station.providerNumbers !== channels[i]?.providerNumbers)) {
        channels = next.map((station, index) => {
          const existing = channels[index];
          if (!existing || existing.stationKey !== station.stationKey) return station;
          existing.legacyKey = station.legacyKey;
          existing.providerNumbers = station.providerNumbers;
          return existing;
        });
        clearNumber();
        refreshNumbers();
        paint();
      }
    }
    paintMore(page);
    if (!focused || focused.isConnected) return;
    const body = document.getElementById("live-body");
    const listing = body?.querySelector(view === "guide" ? ".live-grid" : '[aria-labelledby="live-all"]');
    const first = channels[count];
    const added = first && focused === action
      ? listing?.querySelector<HTMLElement>('[data-action="live-open"][data-key="' + first.stationKey + '"]') : null;
    const same = [...document.querySelectorAll<HTMLElement>("#live-root [data-action]")].find(control =>
      rail(control) === originalRail &&
      ["action", "provider", "key", "start", "view", "step"].every(key => control.dataset[key] === focused.dataset[key]));
    (added ?? same ?? wrap.querySelector("button") ?? body?.querySelector<HTMLElement>('[data-action="live-open"]'))?.focus();
  } finally {
    page.reading = false;
    wrap.removeAttribute("aria-busy");
    if (action.isConnected) action.textContent = original;
    controls.forEach(control => control.removeAttribute("aria-disabled"));
  }
}

// ---- Channels: Favourites, Recent channels, then every channel ------------------------------------------------------

function channelsMarkup(): string {
  const live = memory();
  const favourites = LiveLibraryPolicy.channels(live.favourites, channels);
  const recents = LiveLibraryPolicy.channels(live.recents, channels);
  const rail = (id: string, title: string, list: LiveGuideChannel[]) => list.length ? `
    <section class="rail-section" aria-labelledby="${id}">
      <h2 class="rail-title" id="${id}">${title}</h2>
      <div class="rail" role="list">${list.map(card).join("")}</div>
    </section>` : "";
  return `${rail("live-favourites", "Favourites", favourites)}${rail("live-recents", "Recent channels", recents)}
    <section class="rail-section" aria-labelledby="live-all">
      <h2 class="rail-title" id="live-all">All channels</h2>
      <div class="grid" role="list">${channels.map(card).join("")}</div>
    </section>`;
}

function card(channel: LiveGuideChannel): string {
  const name = escapeHtml(channel.name);
  const art = httpUrl(channel.logo);
  return `
    <div class="card-wrap live-card" role="listitem">
      <a class="poster" href="${escapeHtml(detailHref(channel))}" data-action="live-open" data-key="${escapeHtml(keyOf(channel))}" title="${name}">
        ${art ? `<img class="poster-art live-art" loading="lazy" referrerpolicy="no-referrer" src="${escapeHtml(art)}" alt="" />`
          : `<div class="poster-art live-art poster-art-empty" aria-hidden="true">${name.slice(0, 1)}</div>`}
        <span class="poster-name">${name}</span>
      </a>
      ${favouriteButton(channel, "live-fav")}
    </div>`;
}

function favouriteKey(channel: LiveGuideChannel): string {
  return channel.legacyKey && memory().isFavourite(channel.legacyKey) ? channel.legacyKey : channel.stationKey;
}

function favouriteButton(channel: LiveGuideChannel, cls: string): string {
  const on = memory().isFavourite(favouriteKey(channel));
  const label = `${on ? "Remove" : "Add"} ${channel.name} ${on ? "from" : "to"} favourites`;
  return `<button class="${cls}${on ? " on" : ""}" type="button" data-action="live-fav" data-key="${escapeHtml(keyOf(channel))}"
    aria-pressed="${on}" aria-label="${escapeHtml(label)}" title="${escapeHtml(label)}">${icon("star")}</button>`;
}

// ---- The guide --------------------------------------------------------------------------------------------------------

function guideMarkup(): string {
  const live = memory();
  const shown = favouritesOnly ? channels.filter((c) => live.isFavourite(favouriteKey(c))) : channels;
  const span = guideSpan.end - guideSpan.start;
  const now = Date.now();
  const ruler = marks(guideSpan).map((t) =>
    `<span style="left:${(((t - guideSpan.start) / span) * 100).toFixed(3)}%">${escapeHtml(time(t))}</span>`).join("");
  const nowLine = now >= guideSpan.start && now < guideSpan.end
    ? `<div class="live-now" style="left:${(((now - guideSpan.start) / span) * 100).toFixed(3)}%" aria-hidden="true"></div>` : "";
  const favouritesChip = live.favourites.length || favouritesOnly
    ? `<button class="chip${favouritesOnly ? " selected" : ""}" type="button" data-action="live-favs-only" aria-pressed="${favouritesOnly}">${icon("star")}Favourites</button>` : "";
  const rows = shown.length ? shown.map((c) => row(c, numbers.byKey.get(keyOf(c)), now)).join("")
    : `<p class="muted live-empty">No favourite channels yet. Use the star beside a channel to add it.</p>`;
  return `
    <div class="live-guide">
      ${numbers.conflict ? `<p class="muted small" role="status">Conflicting channel numbers use local shortcuts.</p>` : ""}
      <div class="live-guide-bar">
        <button class="chip" type="button" data-action="live-page" data-step="-3">Earlier</button>
        <button class="chip" type="button" data-action="live-page" data-step="0">Now</button>
        <button class="chip" type="button" data-action="live-page" data-step="3">Later</button>
        ${favouritesChip}
        <span class="muted small">${escapeHtml(new Date(guideSpan.start).toLocaleDateString([], { weekday: "long", day: "numeric", month: "long" }))}</span>
        <span class="muted small live-hint">Type a channel number to jump to it.</span>
      </div>
      <div class="live-grid">
        <div class="live-ruler" aria-hidden="true"><span class="live-ruler-pad"></span><div class="live-ruler-track">${ruler}</div></div>
        <div class="live-rows" role="list">${rows}<div class="live-now-wrap" aria-hidden="true">${nowLine}</div></div>
      </div>
    </div>`;
}

function row(channel: LiveGuideChannel, number: number | undefined, now: number): string {
  const key = escapeHtml(keyOf(channel));
  const art = httpUrl(channel.logo);
  return `
    <div class="live-row" role="listitem" data-row="${key}">
      <div class="live-chan">
        ${number === undefined ? "" : `<span class="live-num" aria-label="Channel ${number}">${number}</span>`}
        ${art ? `<img class="live-logo" loading="lazy" referrerpolicy="no-referrer" src="${escapeHtml(art)}" alt="" />` : ""}
        <span class="live-chan-name">${escapeHtml(channel.name)}</span>
        ${favouriteButton(channel, "live-fav-mini")}
      </div>
      <div class="live-track">${track(channel, now)}</div>
    </div>`;
}

function track(channel: LiveGuideChannel, now: number): string {
  const schedule = schedules.get(channel);
  const open = (label: string) => `<a class="live-cell live-cell-wide" href="${escapeHtml(detailHref(channel))}" data-action="live-open"
    data-key="${escapeHtml(keyOf(channel))}"><span class="live-cell-title">${label}</span></a>`;
  if (!schedule) return open("Loading the schedule");
  if (schedule.state === "none") return open(`Watch ${escapeHtml(channel.name)}`);
  const next = schedule.list.find(p => p.end > now);
  nextChange.set(channel, next ? (now < next.start ? next.start : next.end) : Infinity);
  const stale = !next || schedule.failedAt !== undefined || now - schedule.at >= SCHEDULE_FRESH_MS;
  const list = now < schedule.at ? [] : stale ? schedule.list.filter(p => p.end > now) : schedule.list;
  const laid = segments(cells(list, guideSpan, 100 / ((guideSpan.end - guideSpan.start) / 60_000), 1.5));
  if (!laid.some((s) => s.kind === "cell")) return open("Nothing listed in this window");
  const live = memory();
  return laid.map((segment) => {
    if (segment.kind === "gap") return "";
    const { programme, x, width } = segment.cell;
    const onAir = isOn(programme, now);
    const candidate = schedule.stationVerified && !stale
      ? LiveReminderPolicy.forProgramme(channel, programme, live.reminders) : undefined;
    const reminded = candidate && LiveReminderPolicy.slot(candidate, live.reminders) === "set";
    const range = `${time(programme.start)} to ${time(programme.end)}`;
    const label = `${programme.title}, ${range}${onAir ? ", on now" : ""}${reminded ? ", reminder set" : ""}`;
    const remind = candidate && LiveReminderPolicy.canRemind(programme, now)
      ? `<button class="live-remind${reminded ? " on" : ""}" type="button" data-action="live-remind" data-key="${escapeHtml(keyOf(channel))}"
          data-start="${programme.start}" aria-pressed="${reminded}" aria-label="${escapeHtml(`${reminded ? "Cancel reminder" : "Remind me"}: ${programme.title} at ${time(programme.start)}`)}">${BELL}</button>` : "";
    return `
      <div class="live-cell${onAir ? " on-air" : ""}" style="left:${x.toFixed(3)}%;width:${width.toFixed(3)}%">
        <a href="${escapeHtml(detailHref(channel))}" data-action="live-open" data-key="${escapeHtml(keyOf(channel))}" data-start="${programme.start}" aria-label="${escapeHtml(label)}">
          <span class="live-cell-title">${reminded ? BELL : ""}${escapeHtml(programme.title)}</span>
          <span class="live-cell-time">${escapeHtml(range)}</span>
        </a>${remind}
      </div>`;
  }).join("");
}

function forgetRows(): void {
  rowObserver?.disconnect();
  rowObserver = undefined;
  visibleRows.clear();
  for (const channel of queue.splice(0)) pending.delete(channel);
}

/** The same clock as the reminder banner rechecks only rows still in view. */
function observeRows(body: HTMLElement): void {
  const rows = [...body.querySelectorAll<HTMLElement>("[data-row]")];
  const listed = new Map(channels.map(channel => [keyOf(channel), channel]));
  const owner = guideCurrent;
  const visible = (node: HTMLElement, shown: boolean) => {
    if (!node.isConnected || !body.contains(node) || owner !== guideCurrent || view !== "guide") return;
    const channel = listed.get(node.dataset.row ?? "");
    if (!channel) return;
    if (!shown) { visibleRows.delete(channel); return; }
    visibleRows.add(channel);
    if (!document.hidden && guideVisible()) requestSchedule(channel);
  };
  if (!("IntersectionObserver" in window)) return rows.forEach(row => visible(row, true));
  const observer = new IntersectionObserver(entries => {
    if (observer !== rowObserver) return;
    for (const item of entries) visible(item.target as HTMLElement, item.isIntersecting);
  }, { rootMargin: "200px 0px" });
  rowObserver = observer;
  rows.forEach(node => observer.observe(node));
}

function requestSchedule(channel: LiveGuideChannel): void {
  if (pending.has(channel)) return;
  const previous = schedules.get(channel);
  const now = Date.now();
  if (previous) {
    const failed = previous.state === "none" ? previous.at : previous.failedAt;
    const age = now - (failed ?? previous.at);
    const exhausted = previous.state === "loaded" && previous.list[previous.list.length - 1].end <= now;
    if (age >= 0 && age < (failed === undefined ? SCHEDULE_FRESH_MS : SCHEDULE_RETRY_MS) &&
        (failed !== undefined || !exhausted)) {
      if (previous.state === "loaded" && now >= (nextChange.get(channel) ?? Infinity)) repaintRow(channel);
      return;
    }
  }
  pending.add(channel);
  if (previous?.state === "loaded" && (now < previous.at || now - previous.at >= SCHEDULE_FRESH_MS ||
      previous.list.some(p => p.end <= now))) {
    repaintRow(channel);
  }
  queue.push(channel);
  pump();
}

function pump(): void {
  while (loads < MAX_LOADS && queue.length) {
    const owner = guideCurrent;
    const channel = queue.shift() as LiveGuideChannel;
    if (!owner || view !== "guide" || !visibleRows.has(channel) || document.hidden || !guideVisible()) {
      pending.delete(channel);
      continue;
    }
    loads += 1;
    const binding = memory().reminderBinding;
    void loadSchedule(channel, owner.bound).then(response => {
      if (owner !== guideCurrent || !owner.current() || !channels.includes(channel)) return;
      const now = Date.now();
      const prior = schedules.get(channel);
      if (response?.list.some(p => p.end > now)) {
        schedules.set(channel, { state: "loaded", ...response, at: now });
        if (response.stationVerified && owner.bound && memory().profileId === activeProfileId())
          memory().reconcile(channel, response.list, binding, now);
      } else {
        // The last successful read keeps its original age. A retained row never authorises a restart.
        const keep = prior?.state === "loaded" && prior.at <= now ? prior.list.filter(p => p.end > now) : [];
        schedules.set(channel, prior?.state === "loaded" && keep.length
          ? { ...prior, list: keep, failedAt: now, stationVerified: false, attributed: false }
          : { state: "none", at: now });
      }
      if (guideVisible()) repaintRow(channel);
    }).finally(() => {
      pending.delete(channel);
      loads -= 1;
      pump();
    });
  }
}

async function loadSchedule(channel: LiveGuideChannel, bound: boolean): Promise<Listing | undefined> {
  const controller = new AbortController();
  const timer = window.setTimeout(() => controller.abort(), 15_000);
  try {
    const url = metaUrl(channel);
    if (!url) return;
    const response = await fetch(url, { signal: controller.signal, cache: "no-store", headers: { Accept: "application/json" } });
    if (!response.ok) return;
    const data = JSON.parse(await readProviderText(response, controller.signal)) as { meta?: MetaItem };
    const meta = data?.meta;
    if (!meta || ("id" in meta && meta.id !== channel.id) || ("type" in meta && meta.type !== channel.type)) return;
    // Manual slots require this station. Restart also needs an exact event and real boundaries.
    const stationVerified = !response.redirected && response.url === new URL(url).href &&
      !!channel.id && !!channel.type && meta.id === channel.id && meta.type === channel.type;
    const list = programmes(meta.videos, bound && stationVerified ? channel : undefined);
    const attributed = stationVerified && list.length === meta.videos?.length &&
      meta.videos.every(v => typeof v.id === "string" && !!v.id && typeof v.released === "string" &&
        /^\d{4}-\d\d-\d\dT(?:[01]\d|2[0-3]):[0-5]\d:[0-5]\d(?:\.0+)?(?:Z|[+-]\d\d:\d\d)$/.test(v.released) &&
        new Date(v.released.slice(0, 10)).toISOString().startsWith(v.released.slice(0, 10)));
    if (list.length) return { list, stationVerified, attributed };
  } catch {
    return;
  } finally {
    window.clearTimeout(timer);
  }
}

function repaintRow(channel: LiveGuideChannel): void {
  if (view !== "guide") return;
  const node = [...document.querySelectorAll<HTMLElement>("[data-row]")].find((n) => n.dataset.row === keyOf(channel));
  const target = node?.querySelector<HTMLElement>(".live-track");
  if (!target) return;
  const focus = document.activeElement instanceof HTMLElement && target.contains(document.activeElement)
    ? document.activeElement.dataset : undefined;
  target.innerHTML = track(channel, Date.now());
  if (focus) {
    const same = [...target.querySelectorAll<HTMLElement>("[data-action]")].find(link =>
      link.dataset.action === focus.action && link.dataset.start === focus.start);
    (same ?? target.querySelector<HTMLElement>('[data-action="live-open"]'))?.focus({ preventScroll: true });
  }
}

// ---- Typed channel numbers (the guide only) ---------------------------------------------------------------------------

function handleKey(event: KeyboardEvent): void {
  if (view !== "guide" || !guideVisible() || event.ctrlKey || event.metaKey || event.altKey) return;
  const target = event.target as HTMLElement | null;
  if (target && (target.isContentEditable || /^(INPUT|TEXTAREA|SELECT)$/.test(target.tagName))) return;
  if (/^[0-9]$/.test(event.key)) {
    event.preventDefault();
    missing = null;
    const step = LiveNumberEntry.type(entry, Number(event.key), Date.now(), channels.length, numbers.prefixes);
    entry = step.entry;
    if (step.ready !== null) commitNumber(); else waitForNumber();
  } else if (event.key === "Enter" && entry.digits) {
    event.preventDefault();
    event.stopImmediatePropagation();
    commitNumber();
  } else if (event.key === "Backspace" && entry.digits) {
    event.preventDefault();
    entry = LiveNumberEntry.deleteLast(entry);
    if (entry.digits) waitForNumber(); else window.clearTimeout(numberTimer);
    paintNumber();
  } else if (event.key === "Escape" && (entry.digits || missing !== null)) {
    event.preventDefault();
    event.stopImmediatePropagation();
    clearNumber();
  }
}

function waitForNumber(): void {
  window.clearTimeout(numberTimer);
  numberTimer = window.setTimeout(commitNumber, LiveNumberEntry.TIMEOUT_MS);
  paintNumber();
}

function commitNumber(): void {
  if (view !== "guide" || !guideVisible()) return clearNumber();
  window.clearTimeout(numberTimer);
  const number = LiveNumberEntry.number(entry);
  entry = LiveNumberEntry.empty;
  if (number === null) return paintNumber();
  const channel = numbers.byNumber.get(number);
  if (channel) {
    missing = null;
    paintNumber();
    openChannel(channel);
    return;
  }
  missing = number;
  paintNumber();
  numberTimer = window.setTimeout(clearNumber, 2_000);
}

function clearNumber(): void {
  window.clearTimeout(numberTimer);
  entry = LiveNumberEntry.empty;
  missing = null;
  paintNumber();
}

function paintNumber(): void {
  const node = document.getElementById("live-number");
  if (!node) return;
  const typed = LiveNumberEntry.number(entry);
  if (typed === null && missing === null) {
    node.hidden = true;
    node.innerHTML = "";
    return;
  }
  const preview = typed !== null ? numbers.byNumber.get(typed) : null;
  const caption = missing !== null ? `No channel ${missing}` : preview ? preview.name : "Channel number";
  node.hidden = false;
  node.innerHTML = `<span class="live-number-digits">${escapeHtml(entry.digits || String(missing))}</span>
    <span class="live-number-caption">${escapeHtml(caption)}</span>`;
}

// ---- Reminder banner --------------------------------------------------------------------------------------------------

// A moved occurrence keeps its identity, but actions belong to the exact displayed airing.
function bannerID(reminder: LivePrefs["reminders"][number]): string {
  return [LiveReminderPolicy.id(reminder), reminder.start, reminder.end].join(":");
}

function paintBanner(): void {
  const node = document.getElementById("live-banner");
  if (!node) return;
  const now = Date.now();
  const reminder = guideCurrent?.current() && memory().profileId === activeProfileId() ? memory().dueReminders(now)[0] : undefined;
  const started = !!reminder && reminder.start <= now;
  // Watch shows only while the channel is listed: its catalog may still be loading, or its add-on was removed.
  const listed = !!reminder && LiveLibraryPolicy.channels([reminder.channelKey], channels).length > 0;
  const shown = reminder ? `${bannerID(reminder)}:${started}:${listed}` : "";
  if (shown === bannerShown) return;
  bannerShown = shown;
  if (!reminder) {
    node.innerHTML = "";
    return;
  }
  const id = escapeHtml(bannerID(reminder));
  node.innerHTML = `
    <div class="live-banner">
      <span class="live-banner-icon" aria-hidden="true">${BELL}</span>
      <div class="live-banner-text">
        <strong>${started ? "On now" : "Starting soon"}</strong>
        <span class="live-banner-title">${escapeHtml(reminder.title)}</span>
        <span class="muted small">${escapeHtml(`${reminder.channelName} at ${time(reminder.start)}`)}</span>
        ${listed ? "" : `<span class="muted small">This channel is not available right now</span>`}
      </div>
      ${listed ? `<button class="btn-primary" type="button" data-action="live-watch" data-id="${id}">${icon("play")}Watch</button>` : ""}
      <button class="chip${listed ? "" : " selected"}" type="button" data-action="live-dismiss" data-id="${id}">Dismiss</button>
    </div>`;
}

// ---- Clicks -----------------------------------------------------------------------------------------------------------

function handleClick(event: MouseEvent): void {
  const node = (event.target as HTMLElement | null)?.closest<HTMLElement>("[data-action^='live-']");
  if (!node) return;
  const live = memory();
  switch (node.dataset.action) {
    case "live-more":
      void moreChannels(node);
      return;
    case "live-view":
      view = node.dataset.view === "guide" ? "guide" : "channels";
      if (view === "guide") guideSpan = guideWindow(Date.now(), GUIDE_HOURS);
      clearNumber();
      paint();
      return;
    case "live-page": {
      const step = Number(node.dataset.step);
      guideSpan = step ? shiftedWindow(guideSpan, step) : guideWindow(Date.now(), GUIDE_HOURS);
      paint();
      return;
    }
    case "live-favs-only":
      favouritesOnly = !favouritesOnly;
      paint();
      return;
    case "live-fav":
      event.preventDefault();
      const station = channels.find(c => c.stationKey === node.dataset.key);
      if (station) live.toggleFavourite(station.stationKey, station.legacyKey);
      refocus(node);
      return;
    case "live-remind": {
      event.preventDefault();
      const channel = channels.find((c) => keyOf(c) === node.dataset.key);
      const schedule = channel ? schedules.get(channel) : undefined;
      const now = Date.now();
      if (!channel || schedule?.state !== "loaded" || !schedule.stationVerified || schedule.failedAt !== undefined ||
          now < schedule.at || now - schedule.at >= SCHEDULE_FRESH_MS || live.profileId !== activeProfileId()) return;
      const programme = schedule.list.find((p) => p.start === Number(node.dataset.start));
      if (!programme || !LiveReminderPolicy.canRemind(programme, now)) return;
      const candidate = LiveReminderPolicy.forProgramme(channel, programme, live.reminders);
      if (!candidate || (LiveReminderPolicy.slot(candidate, live.reminders) === "set") !== (node.getAttribute("aria-pressed") === "true")) return;
      live.toggleReminder(candidate);
      refocus(node);
      return;
    }
    case "live-watch": {
      // The channel opens first; only then is the reminder used up. One that is not listed keeps its reminder.
      const reminder = live.reminders.find((r) => bannerID(r) === node.dataset.id);
      if (!reminder) return;
      const channel = live.watchReminder(reminder, (key) => LiveLibraryPolicy.channels([key], channels)[0]);
      if (channel) openChannel(channel);
      return;
    }
    case "live-dismiss": {
      const reminder = live.reminders.find((r) => bannerID(r) === node.dataset.id);
      if (reminder) live.dismissReminder(reminder);
      return;
    }
  }
}

/** After a repaint, put keyboard focus back on the same control so the star or bell keeps its place. */
function refocus(node: HTMLElement): void {
  const selector = `[data-action="${node.dataset.action}"][data-key="${CSS.escape(node.dataset.key ?? "")}"]` +
    (node.dataset.start ? `[data-start="${CSS.escape(node.dataset.start)}"]` : "");
  const row = node.closest<HTMLElement>(".live-row");
  const section = node.closest<HTMLElement>("section[aria-labelledby]");
  const scope = row ? `[data-row="${CSS.escape(row.dataset.row ?? "")}"] `
    : section ? `section[aria-labelledby="${CSS.escape(section.getAttribute("aria-labelledby") ?? "")}"] ` : "";
  const target = document.querySelector<HTMLElement>(`#live-body ${scope}${selector}`)
    ?? document.querySelector<HTMLElement>(`#live-body ${selector}`);
  target?.focus();
}

function openChannel(channel: LiveGuideChannel): void {
  location.hash = detailHref(channel);
}

function detailHref(channel: LiveGuideChannel): string {
  return hashFor({ name: "detail", type: channel.type, id: channel.id,
    station: guideCurrent?.bound || !channel.legacyKey ? channel.stationKey : undefined });
}

function time(ms: number): string {
  return new Date(ms).toLocaleTimeString([], { hour: "numeric", minute: "2-digit" });
}

const BELL = `<svg class="ico" viewBox="0 0 24 24" xmlns="http://www.w3.org/2000/svg" aria-hidden="true" focusable="false"><path fill="currentColor" d="M12 3a6 6 0 0 0-6 6v3.6L4.3 15.4A1 1 0 0 0 5.2 17h13.6a1 1 0 0 0 .9-1.6L18 12.6V9a6 6 0 0 0-6-6zm-2.4 15.5a2.5 2.5 0 0 0 4.8 0z"/></svg>`;

function skeleton(): string {
  return Array.from({ length: 12 })
    .map(() => `<div class="poster poster-skeleton" aria-hidden="true"><div class="poster-art"></div></div>`)
    .join("");
}

