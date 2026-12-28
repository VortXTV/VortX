import { providerName } from "../lib/homeLayout";
import { displayText, displayInitial } from "../lib/displayText";
import { addonOrder, affectsAddonOrder } from "../lib/addonOrder";
import "../styles/live.css";
import type { Addon, MetaItem } from "../lib/types";
import { admitsCatalogType, catalogRefs, catalogPages, recordingInstallationDenied, stationPermitted, supportsResource } from "../lib/addon";
import { hideStation, stationAllowed, stationHeaders } from "../lib/liveMultiviewPolicy";
import { escapeHtml, httpUrl } from "../lib/dom";
import { icon } from "../lib/icons";
import { acceptNewLocalViewer, activeProfileId, onProfilesChange } from "../lib/profiles";
import { onSessionAuthority, sessionOwner } from "../lib/vault";
import { beginLiveMembership, forgetLiveMembership, liveLocks, LIVE_LOCKS_KEY, type LiveLocks } from "../lib/liveLocks";
import { LiveLockEditor, type LockPlaylist } from "./liveLockEditor";
import { liveLockOwner, openWatchHistory, sourcePreferenceProfile } from "../lib/store";
import { provideLiveChannels } from "../lib/liveWatchTime";
import { hiddenRecommendations } from "../lib/hiddenRecommendations";
import { LiveGroupChoices, LiveLineup, type LiveGroup } from "../lib/liveLineup";
import { GroupPicker } from "./liveGroups";
import { onDemandCatalogue, onDemandRefs, providerDetails, providerLabel } from "../lib/liveOnDemand";
import { OnDemandBrowser, ProviderInfo } from "./liveOnDemand";
import { liveTransfer } from "../lib/liveTransfer";
import { TransferEditor } from "./liveTransfer";
import { takeHomeGroup } from "./liveHome";
import { stationMemory, type LiveStationPanel } from "../lib/liveStation";
import { LiveAlternatives, linearStation } from "../lib/liveAlternatives";
import { AlternativeEditor } from "./liveAlternatives";
import { LiveEditor } from "./liveEditor";
import { AgendaMemory, displayEvent, type AgendaStation } from "../lib/liveAgenda";
import { calendarPanel, showReleaseCalendar } from "./releaseCalendar";
import { releaseGuide } from "./releaseGuide";
import { LiveAgenda } from "./liveAgenda";
import { observeWallSchedule, wallSource, wallStations } from "../lib/liveMultiview";
import { readStrictJson } from "../lib/themeJson";
import { openMultiview } from "./liveMultiview";
import { showRecordings } from "./liveRecordings";
import { recordingOwner } from "../lib/liveRecordingStore";
import { canonicalJSONHashSync } from "../lib/nativeProfileEvents";
import type { LivePlaylist } from "./liveEditor";
import { readProviderText } from "../lib/responseBytes";
import { GuideEditor } from "./guideEditor";
import { GuideCorrections, guideLimitNote, type Listing, type Schedule } from "../lib/guideCorrections";
import { hashFor, parseRoute, replaceRoute } from "../lib/router";
import {
  LiveChannelNumbers, LiveLibraryPolicy, LiveNumberEntry, LivePrefs, LiveReminderPolicy, LIVE_FAVOURITES_KEY, onLiveMemoryPurged,
  cells, channelsFrom, guideText, guideWindow, hasEventTag, isLiveType, isOn, keyOf, marks, metaUrl, programmes,
  localAgendaKey, nativeAgendaKey, recordingDenied, recordingHeaders, recordingVeto, restartProgramme, scheduleDisabled, segments, shiftedWindow,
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
const GUIDE_SIZE_KEY = "vortx.web.guide-size.v1";
const GUIDE_SIZES = ["compact", "standard", "large"] as const;
const RESULT_PAGE = 24;
const CHANNEL_PAGE = 200;

type GuideSize = typeof GUIDE_SIZES[number];
function readSize(): GuideSize {
  try {
    const size = localStorage.getItem(GUIDE_SIZE_KEY);
    if (size === "compact" || size === "large") return size;
  } catch { /* Storage is optional. */ }
  return "standard";
}

type Selection = { channel: LiveGuideChannel; show: LiveGuideProgramme; index: number; anchor?: number };
function browseState() {
  return { query: "", sport: false, populated: false, limit: RESULT_PAGE, offset: 0, selected: undefined as Selection | undefined,
    size: readSize(), temporary: false, nextUpdate: Infinity };
}
let browse = browseState();
function finding(): boolean { return browse.sport || !!browse.query.trim(); }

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
  // Hidden stations retain reservations and still participate in contested numbers.
  numbers = page.bound
    ? live.numbering(page.all, live.reminderBinding, sessionOwner().session?.account.id ?? null)
    : LiveChannelNumbers.lineup(channels);
  // Keep automatic reservations independent of the reversible local overrides.
  if (page.shortcuts.size) numbers = LiveChannelNumbers.lineup(page.all, numbers.reserved, [], page.shortcuts);
  if (page.all.length !== channels.length) {
    numbers.prefixes.clear();
    for (const [n, channel] of numbers.byNumber) {
      if (!page.visibleKeys.has(channel.stationKey)) numbers.byNumber.delete(n);
      else for (let p = Math.floor(n / 10); p; p = Math.floor(p / 10)) numbers.prefixes.add(p);
    }
  }
}
let view: "channels" | "guide" = "channels";
let favouritesOnly = false;
let followingNow = true;
let guideSpan: LiveGuideWindow = guideWindow(Date.now(), GUIDE_HOURS);
// Channel IDs can be reused by a different installation or viewer. Each loaded guide owns its own previews.
const schedules = new WeakMap<LiveGuideChannel, Schedule>();
const recordingVetoes = new WeakMap<LiveGuideChannel, ReturnType<typeof recordingVeto>>();
const nextChange = new WeakMap<LiveGuideChannel, number>();
const pending = new WeakSet<LiveGuideChannel>();
const visibleRows = new Set<LiveGuideChannel>();
let rowObserver: IntersectionObserver | undefined;
interface LivePage {
  bound: boolean;
  locks: LiveLocks;
  installed: Addon[];
  providers: Addon[];
  reports: Map<Addon, ReturnType<typeof providerDetails>>;
  installations: { addon: Addon; current(): boolean }[];
  lockPlaylists: LockPlaylist[];
  listed(): boolean;
  current(): boolean;
  groups: LiveGroup[];
  group: string;
  visible: LiveGuideChannel[];
  choices?: LiveGroupChoices;
  shortcuts: Map<string, number>;
  sources: { addonBase: string; manifestId: string; category?: string; groupName?: string; label: string;
    wall: ReturnType<typeof wallSource>;
    permitsRecording(channel: LiveGuideChannel): boolean;
    permitsPanel(channel: LiveGuideChannel): boolean;
    refusedIds: Set<string>;
    supports: (channel: LiveGuideChannel) => boolean;
    hasSchedule: (item: MetaItem) => boolean; cursor: ReturnType<typeof catalogPages> }[];
  reading: boolean;
  all: LiveGuideChannel[];
  playlists: (LivePlaylist & { supports: (channel: LiveGuideChannel) => boolean })[];
  alternatives?: LiveAlternatives;
  switched?: { from: LiveGuideChannel; target: LiveGuideChannel };
  recentTarget?: LiveGuideChannel;
  history?: ReturnType<typeof stationMemory>;
  visibleKeys: Set<string>;
  filtering: boolean;
  corrections?: GuideCorrections;
  editor?: LiveEditor | AlternativeEditor | GroupPicker | GuideEditor | LiveLockEditor | TransferEditor | ProviderInfo | OnDemandBrowser;
  agenda?: LiveAgenda;
  calendar?: ReturnType<typeof showReleaseCalendar>;
  agendaFromSport?: boolean;
  closeWall?: () => void;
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
  return catalogRefs(addons, "live").filter(({ addon, def }) => isLiveType(def.type) && admitsCatalogType(addon, def.type));
}

function memory(): LivePrefs {
  if (!prefs) prefs = new LivePrefs(deviceStorage(), activeProfileId());
  return prefs;
}

/** The guide, shortcuts, reminders and player neighbours all consume this same projection.
 *  Only the editor and the catalogue cursor see the complete station list. */
function projectLineup(page: LivePage, opening?: { home?: string }): void {
  if (!page.current()) return;
  // Never retain the text of a removed or hidden guide after replacing the projection.
  if (browse.selected) {
    const { channel, show, index } = browse.selected;
    const original = schedules.get(channel);
    if (original?.state !== "loaded" || original.list[index] !== show) browse.selected = undefined;
  }
  page.playlists = [];
  page.groups = [];
  page.shortcuts.clear();
  page.choices = undefined;
  page.lockPlaylists = [];
  page.alternatives = undefined;
  page.corrections = undefined;
  page.switched = undefined;
  page.recentTarget = undefined;
  page.history = undefined;
  page.filtering = page.locks.restricted;
  const account = sessionOwner().session?.account.id;
  const profile = page.bound && sourcePreferenceProfile(account);
  const incomplete = page.sources.filter(source => !source.cursor.done).map(source => source.addonBase);
  const permitted = page.locks.visible(page.all, incomplete, page.installations);
  let next = permitted;
  if (profile && profile.id === memory().profileId && page.current()) {
    page.choices = new LiveGroupChoices(localStorage, { ...profile, account }, page.current);
    const owner = account && liveLockOwner(account, profile.id) ? hiddenRecommendations() : null;
    const bySource = new Map<string, LiveGuideChannel[]>();
    // An installed playlist can be temporarily empty or fail to load. Its saved
    // visibility still covers reminders for stations missing from that page.
    for (const source of page.sources) bySource.set(source.addonBase, []);
    for (const row of permitted) {
      bySource.get(row.addonBase)?.push(row);
    }
    const ordered = new Map<string, LiveGuideChannel[]>(), visible = new Set<LiveGuideChannel>();
    for (const source of page.sources) {
      const rows = bySource.get(source.addonBase);
      if (!rows) continue;
      bySource.delete(source.addonBase);
      if (typeof source.manifestId !== "string" || !source.manifestId.trim() ||
          /[\uD800-\uDFFF]/u.test(source.manifestId + source.addonBase)) continue;
      const lineup = new LiveLineup(localStorage, { ...profile, account }, source.addonBase, page.current, source.manifestId);
      if (!page.current()) return;
      const playlist = { label: source.label, channels: rows, lineup, supports: source.supports };
      page.playlists.push(playlist);
      if (account && owner && owner.id === profile.id && owner.binding === profile.binding) {
        const locks = page.locks.editor(source.addonBase,
          canonicalJSONHashSync([owner.owner, lineup.sourceDigest], "live-lock-owner-v1"),
          () => page === guideCurrent && page.current() && owner.current() && liveLockOwner(account, profile.id) &&
            lineup.current() && !document.hidden && parseRoute().name === "live");
        if (locks) page.lockPlaylists.push({ ...playlist, locks });
      }
      const draft = lineup.draft(rows);
      draft.applyLabels();
      const shown = draft.visible();
      if (lineup.editable) {
        for (const [key, number] of lineup.numbers) page.shortcuts.set(key, number);
        for (const group of draft.visibleGroups(shown)) {
          if (page.playlists.length > 1 || bySource.size) group.name += " · " + source.label;
          page.groups.push(group);
        }
      }
      if (!lineup.customised) continue;
      page.filtering ||= draft.filtering;
      for (const row of shown) visible.add(row);
      ordered.set(source.addonBase, shown.slice().reverse());
    }
    // Preserve other providers' positions, including when a page appended a mix of sources.
    if (ordered.size) {
      next = [];
      for (const row of permitted) {
        const list = ordered.get(row.addonBase);
        if (!list) next.push(row);
        else if (visible.has(row)) next.push(list.pop()!);
      }
    }
  }
  if (!page.current()) return;
  page.visible = next;
  if (opening) page.group = opening.home && opening.home === page.choices?.home ? opening.home : page.choices?.last ?? "";
  const selected = page.groups.find(group => group.key === page.group);
  page.group = selected?.key ?? "";
  page.filtering ||= !!selected;
  channels = selected?.channels ?? next;
  page.visibleKeys = new Set<string>();
  for (const row of channels) {
    page.visibleKeys.add(row.stationKey);
    if (row.legacyKey && !page.locks.restricted) page.visibleKeys.add(row.legacyKey);
  }
  if (browse.selected && !page.visibleKeys.has(browse.selected.channel.stationKey)) browse.selected = undefined;
  clearNumber();
  refreshNumbers();
  if (profile && profile.id === memory().profileId && page.playlists.length && page.current()) {
    const viewer = hiddenRecommendations();
    if (viewer?.id === profile.id && viewer.binding === profile.binding && viewer.current()) {
      const key = profile.nativeScope ? nativeAgendaKey(viewer.key) : localAgendaKey(profile.id, account, profile.owner);
      page.history = stationMemory(localStorage, key + ".stations", viewer.owner,
        () => page === guideCurrent && sameLineup(page) && viewer.current(),
        () => memory().profileId === profile.id && memory().clearRecents());
    }
    const sources = new Map(page.playlists.map(p => [p.channels[0]?.addonBase, p]));
    page.alternatives = new LiveAlternatives(localStorage, { ...profile, account },
      () => page === guideCurrent && sameLineup(page), channels, sources, numbers.byKey);
    if (viewer && viewer.id === profile.id && viewer.binding === profile.binding && viewer.current()) {
      const positions = new Map(page.playlists.map((p, i) => [p.channels[0]?.addonBase, i + 1]));
      page.corrections = new GuideCorrections(localStorage, { ...profile, account }, viewer.owner,
        () => page === guideCurrent && sameLineup(page) && viewer.current(), page.visible, sources, channel => {
          const number = numbers.byKey.get(channel.stationKey);
          return displayEvent(channel.name, "Channel") + " · Source " + positions.get(channel.addonBase) +
            (number ? " · Channel " + number : "");
        }, channel => schedules.get(channel));
    }
  }
}

// A locked group can gain an alias on another rail. Bind playback to the
// exact installation that supplied the visible station and every inspected rail.
function stationInstallation(page: LivePage, station: LiveGuideChannel): () => boolean {
  if (!page.locks.hasGroupLock(station.addonBase)) return () => true;
  const source = page.installations.find(item => item.addon.transportUrl === station.addonBase);
  return () => !!source?.current();
}

function sameLineup(page: LivePage): boolean {
  return page.current() && (!page.choices?.editable || page.choices.current()) &&
    page.playlists.every(playlist => playlist.lineup.current());
}

function returnToLive(page: LivePage, changedElsewhere = false, savedGuide = false): void {
  page.closeWall?.();
  const from = page.editor instanceof TransferEditor ? "transfer" : page.editor instanceof ProviderInfo ? "provider-info" :
    page.editor instanceof OnDemandBrowser ? "vod" : "";
  if (page.editor instanceof OnDemandBrowser) page.editor.dispose();
  const locking = page.editor instanceof LiveLockEditor;
  const guide = page.editor instanceof GuideEditor;
  const backups = page.editor instanceof AlternativeEditor;
  const groups = page.editor instanceof GroupPicker;
  page.editor = undefined;
  page.agenda = undefined;
  page.calendar?.dispose();
  page.calendar = undefined;
  if (!page.current()) return retireListing();
  if (changedElsewhere || savedGuide) browse.selected = undefined;
  projectLineup(page);
  if (!page.current()) return retireListing();
  if (savedGuide) {
    browse.offset = 0;
    favouritesOnly = !!page.corrections?.settings.favourites;
  }
  paint();
  paintMore(page);
  const opener = from ? '[data-action="live-' + from + '"]' : locking ? '[data-action="live-locks"]' : guide ? '[data-action="live-guide-edit"]' : groups ? '[data-action="live-groups"]' : backups ? '[data-action="live-alternatives"]' : '[data-action="live-organise"]';
  (document.querySelector<HTMLElement>(opener) ?? document.querySelector<HTMLElement>('#live-bar button'))?.focus();
  const note = document.getElementById("live-lineup-note");
  if (note && changedElsewhere) note.textContent = "Channel settings changed in another tab. The latest settings are shown.";
}

function checkLineup(page: LivePage): boolean {
  if (sameLineup(page) && (!page.corrections?.editable || page.corrections.current()) &&
      (!page.agenda?.memory.editable || page.agenda.memory.admitted()) &&
      (!(page.editor instanceof OnDemandBrowser) || page.editor.current()) &&
      (!(page.editor instanceof AlternativeEditor) || page.alternatives?.current())) return true;
  if (page === guideCurrent) returnToLive(page, true);
  return false;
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
  // A pending pointer activation can outlive the delegated handler when the
  // new viewer replaces the guide. Retire the destination with the grant.
  document.getElementById("live-root")?.querySelectorAll<HTMLAnchorElement>("a[data-action]").forEach(link => {
    link.removeAttribute("href");
    link.addEventListener("click", event => event.preventDefault());
  });
  guideCurrent?.closeWall?.();
  guideCurrent?.calendar?.dispose();
  if (guideCurrent?.editor instanceof OnDemandBrowser) guideCurrent.editor.dispose();
  guideCurrent = undefined;
  browse = browseState();
  favouritesOnly = false;
  followingNow = true;
  numbers = LiveChannelNumbers.lineup<LiveGuideChannel>([]);
  channels = [];
  clearNumber();
  forgetRows();
  const more = document.getElementById("live-more-wrap");
  if (more) { more.innerHTML = ""; more.hidden = true; }
  if (document.getElementById("live-root")) paint();
}

onLiveMemoryPurged(() => {
  forgetLiveMembership();
  visit += 1;
  retireListing();
  visitOnly?.clear();
  prefs?.refresh();
});

/** Render the Live shell: a heading and either the channels (filled by loadLive) or, with no live add-on, an empty state. */
export function renderLive(host: HTMLElement, addons: Addon[]): void {
  if (guideCurrent?.editor instanceof OnDemandBrowser && guideCurrent.installed === addons &&
      host.contains(document.getElementById("live-root")) && guideCurrent.editor.current() && guideCurrent.editor.returning()) {
    guideCurrent.editor.resume();
    return;
  }
  beginLiveMembership();
  teardown?.();
  visit += 1;
  browse = browseState();
  if (followingNow) guideSpan = guideWindow(Date.now(), GUIDE_HOURS);
  channels = [];
  numbers = LiveChannelNumbers.lineup<LiveGuideChannel>([]);
  guideCurrent = undefined;
  forgetRows();
  bannerShown = "";
  entry = LiveNumberEntry.empty;
  missing = null;
  if (!liveLocks().available) {
    host.innerHTML = '<div class="discover"><h1 class="page-title">Live</h1><p role="alert">Channel locks could not be checked. Check storage on this device and reopen Live.</p></div>';
    return;
  }
  const order = addonOrder(addons, "catalog");
  if (!liveRefs(order.addons).length && !(order.bound && onDemandRefs(order.addons, addons).length)) {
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
  if (!root || guideCurrent?.editor instanceof OnDemandBrowser) return;
  const home = takeHomeGroup();
  const issued = ++visit;
  beginLiveMembership();
  const locks = liveLocks();
  const counts = new Map<string, number>();
  for (const addon of addons) counts.set(addon.transportUrl, (counts.get(addon.transportUrl) ?? 0) + 1);
  // The guide can be unmounted before the next catalogue reads its vetoes. Keep
  // the original viewer and every declared live rail bound to this installation.
  const installations = order.addons.map(addon => {
    const { transportUrl, manifest } = addon;
    const { id, version } = manifest;
    const rails = refs.filter(ref => ref.addon === addon).map(ref => ref.def);
    const declarations = () => manifest.catalogs?.filter(def => isLiveType(def.type)) ?? [];
    const stamp = JSON.stringify(rails);
    let retired = counts.get(transportUrl) !== 1 || !order.bound || !rails.length || !id?.trim();
    return { addon, current() {
      if (retired) return false;
      const live = declarations();
      retired = !order.current() || addon.transportUrl !== transportUrl || addon.manifest !== manifest ||
        manifest.id !== id || manifest.version !== version || live.length !== rails.length ||
        !live.every((def, i) => def === rails[i] && admitsCatalogType(addon, def.type)) || JSON.stringify(live) !== stamp;
      return !retired;
    } };
  });
  const reports = new Map(order.addons.filter(addon => counts.get(addon.transportUrl) === 1)
    .map(addon => [addon, providerDetails(addon.manifest)]));
  const sources = refs.map(({ addon, def }, index) => {
    const { transportUrl, manifest } = addon;
    const { id: manifestId, version } = manifest;
    const { type, id, name } = def;
    const position = manifest.catalogs?.indexOf(def) ?? -1;
    const wall = wallSource(addon, def, counts.get(transportUrl) === 1);
    const refused = new Set<string>(), hidden = new Set<string>(), refusedIds = new Set<string>();
    let blocked = false, withheld = false;
    const label = providerName(manifest.name);
    return {
      addonBase: transportUrl, manifestId, wall, refusedIds, category: /^(?:sports?|events?)$/i.test(type) ? type : name,
      groupName: name, label: "Source " + (index + 1) + (label ? " · " + label : ""),
      current: () => addon.transportUrl === transportUrl && addon.manifest === manifest && manifest.id === manifestId && manifest.version === version &&
        manifest.catalogs?.[position] === def && def.id === id && def.type === type && def.name === name,
      permitsPanel: (channel: LiveGuideChannel) => !withheld && stationPermitted(addon, channel.type, channel.id, def) &&
        !hidden.has(JSON.stringify([channel.type, channel.id])),
      permitsRecording: (channel: LiveGuideChannel) => !blocked && !recordingInstallationDenied(addon, channel.type, channel.id, def) &&
        !recordingDenied(def) && !refused.has(JSON.stringify([channel.type, channel.id])),
      // A backup switches to this exact installation. A metadata-only catalogue
      // cannot authorise another installation to answer for the same channel ID.
      supports: (channel: LiveGuideChannel) => counts.get(transportUrl) === 1 &&
        supportsResource(addon, "meta", channel.type, channel.id) && supportsResource(addon, "stream", channel.type, channel.id),
      hasSchedule: (item: MetaItem) => supportsResource(addon, "meta", item.type, item.id),
      // Duplicate cards can contribute another group or withdraw the schedule.
      cursor: catalogPages({ addon: { ...addon }, def: { ...def } }, undefined, {
        liveGuide: true, retainDuplicate: () => true, reported: reports.get(addon)?.observe,
        observePage(rows, envelope, headers, strict, redirected) {
          locks.observe(transportUrl, rows, name, strict && !redirected);
          wall.observe(rows, envelope, headers, strict, redirected);
          blocked ||= !strict || redirected || recordingDenied(envelope) || !recordingHeaders(key => headers.get(key));
          withheld ||= !strict || redirected || !stationAllowed(envelope) || !stationHeaders(headers);
          for (const row of rows) {
            if (!row || typeof row !== "object" || !("id" in row) || typeof row.id !== "string") continue;
            const category = "type" in row && typeof row.type === "string" && row.type.trim() ? row.type : type;
            const key = JSON.stringify([category, row.id]);
            if (recordingDenied(row)) refused.add(key);
            if (!stationAllowed(row)) {
              hidden.add(key);
              if (isLiveType(category)) refusedIds.add(row.id);
            }
          }
        },
      }),
    };
  });
  const listed = () => visit === issued && locks.available && locks.current() && order.current() && sources.every(source => source.current());
  const current = () => root.isConnected && listed();
  const pages = await Promise.all(sources.map(source => source.cursor.read(current)));
  if (!current()) return;
  teardown?.();
  const all = channelsFrom(sources.map((source, i) => ({ ...source, items: pages[i] ?? [] })));
  // An edit made while this page was closed can precede its storage event.
  if (prefs && !visitOnly && !prefs.favouriteTransfer().current()) prefs = null;
  memory().bind(activeProfileId());
  guideCurrent = { bound: order.bound, listed, current, locks, installed: addons, providers: order.addons, reports, installations, lockPlaylists: [], sources, reading: false, all, playlists: [], visibleKeys: new Set(), filtering: false,
    groups: [], group: "", visible: [], shortcuts: new Map() };
  projectLineup(guideCurrent, { home: home?.current() ? home.group : undefined });
  favouritesOnly = !!guideCurrent.corrections?.settings.favourites;
  const fromHome = home && home.current() && guideCurrent.choices?.home === home.group ? home : undefined;
  if (!current()) return retireListing();
  if (fromHome) {
    view = "channels";
    favouritesOnly = false;
  }
  wire(root);
  paint();
  paintMore(guideCurrent);
  if (location.hash === "#/live?edit=guide" && guideCurrent.corrections?.editable) {
    replaceRoute({ name: "live" });
    view = "guide";
    openGuideEditor(guideCurrent);
  } else if (fromHome?.station && fromHome.current() && guideVisible() && sameLineup(guideCurrent)) {
    const station = guideCurrent.group === fromHome.group && channels.find(row => row.stationKey === fromHome.station);
    if (station) openChannel(station);
    else {
      const status = document.getElementById("live-lineup-note");
      if (status) status.textContent = "Channel unavailable. Try loading more channels.";
    }
  }
}

// Leaving the guide removes its DOM. Stats may still resolve opaque IDs against
// this visit's catalogue, after reapplying the current viewer's hide rules.
function measurable(page: LivePage, station: LiveGuideChannel, list: LivePage["playlists"][number]) {
  return list.lineup.editable && !station.ambiguousStation && !station.recordingDenied && linearStation(station.type) &&
    stationAllowed(station) && list.channels[0]?.addonBase === station.addonBase && list.supports(station) &&
    page.sources.every(source => source.addonBase !== station.addonBase ||
      source.permitsPanel(station) && source.permitsRecording(station));
}

provideLiveChannels(wanted => {
  const page = guideCurrent;
  const account = sessionOwner().session?.account.id;
  const profile = page?.bound && page.listed() && sourcePreferenceProfile(account);
  if (!profile || profile.id !== memory().profileId) return;
  const labels = new Map<string, string>();
  for (const [index, list] of page.playlists.entries()) {
    const base = list.channels[0]?.addonBase;
    const source = base && page.sources.find(row => row.addonBase === base);
    if (!source || !list.lineup.editable) continue;
    const lineup = new LiveLineup(localStorage, { ...profile, account }, base, page.listed, source.manifestId);
    if (!lineup.editable || lineup.sourceDigest !== list.lineup.sourceDigest) continue;
    const draft = lineup.draft(list.channels);
    for (const row of draft.visible()) {
      const id = row.stationKey + "." + lineup.sourceDigest;
      if (!wanted.has(id) || !measurable(page, row, list)) continue;
      const name = displayEvent(draft.displayName(row), "") || "Live channel";
      const number = numbers.byKey.get(row.stationKey);
      labels.set(id, name + (number ? " · Channel " + number : "") +
        (page.playlists.length > 1 ? " · Source " + (index + 1) : ""));
    }
    if (!lineup.current()) return;
  }
  return guideCurrent === page && page.listed() ? labels : undefined;
});

/** The current Live page stays underneath its Detail overlay. Only that page may offer neighbours. */
export function liveChannelLookup(type: string, id: string): LiveChannelLookup | undefined {
  const admitted = guideCurrent;
  if (!isLiveType(type) || !admitted || !admitted.bound || admitted.editor || !sameLineup(admitted)) return;
  const lineup = channels;
  const route = parseRoute();
  if (route.name !== "detail" || (admitted.locks.restricted && !route.station)) return;
  if (admitted.switched?.target.stationKey !== route.station) admitted.switched = undefined;
  if (admitted.recentTarget?.stationKey !== route.station) admitted.recentTarget = undefined;
  const switched = admitted.switched, links = admitted.alternatives;
  const ordered = view === "guide" ? guideChannels() : channels;
  const visible = ordered.filter(c => typeof c.type === "string" && isLiveType(c.type) && typeof c.id === "string" && c.id.trim());
  if (switched && channels.includes(switched.target) && !visible.includes(switched.target)) visible.push(switched.target);
  // Previous and reminder actions can address a precise channel outside the guide's
  // favourites filter. Admit only that station within the current, authorised group.
  if (route.station && view === "guide" && favouritesOnly &&
      !visible.some(row => row.stationKey === route.station)) {
    const exact = lineup.find(c => c.stationKey === route.station && c.type === type && c.id === id);
    if (exact) visible.splice(0, visible.length, exact);
  }
  const index = visible.findIndex(c => c.type === type && c.id === id &&
    (route.station ? c.stationKey === route.station : c.legacyKey !== undefined));
  if (index < 0) return;
  const station = visible[index];
  const installed = stationInstallation(admitted, station);
  const selectedKey = route.station;
  const linear = linearStation(type);
  const linkedRoute = !!selectedKey && linear;
  // A storage notification may arrive after a second tab has linked this station.
  // The same grant covers initial provider selection and every queued read.
  const grant = linkedRoute && links?.editable ? links : undefined;
  const currentListing = () => switched ? grant?.connected(switched.from, switched.target)
    : grant ? grant.current() : sameLineup(admitted);
  let retired = false;
  const current = () => {
    const route = parseRoute();
    if (route.name !== "detail" || route.type !== type || route.id !== id || route.station !== selectedKey ||
        guideCurrent !== admitted || admitted.editor || channels !== lineup || !currentListing() || !installed()) retired = true;
    return !retired;
  };
  if (!current()) return;
  const lookup: LiveChannelLookup = step => {
    const target = visible[index + step];
    if (!target || !current()) return;
    const schedule = schedules.get(target);
    const now = Date.now();
    const list = !target.noSchedule && schedule?.state === "loaded" && schedule.failedAt === undefined &&
      now >= schedule.at && now - schedule.at < SCHEDULE_FRESH_MS ? schedule.list : [];
    const playing = list.find(p => !p.estimatedEnd && !p.ambiguousStart && isOn(p, now));
    const next = list.find(p => p.start > now);
    const label = [stationLabel(target), playing && "Now " + programmeLabel(target, playing, playing.title, schedule), next && "Next " + programmeLabel(target, next, next.title, schedule)].filter(Boolean).join(" · ");
    return { label, open() {
      if (!current()) return;
      retired = true;
      openChannel(target);
    } };
  };
  // Loading a primary must never ask its backup for sources (or vice versa).
  lookup.allowsSharedSources = !admitted.locks.restricted && !switched && !admitted.recentTarget && !admitted.calendar && station.legacyKey !== undefined && (!linkedRoute || !!grant && !grant.hasLink(station));
  lookup.accepts = (key, transport) => key === station.stationKey && transport === station.addonBase && current();
  if (linear) {
    const live = memory(), viewer = live.profileId;
    if (links && selectedKey === station.stationKey) lookup.alternatives = () => {
      if (!current() || viewer !== live.profileId || viewer !== activeProfileId()) return [];
      return links.targets(station).map(({ row, primary }) => {
        const target = row.channel, schedule = schedules.get(target), now = Date.now();
        const playing = !target.noSchedule && schedule?.state === "loaded" && schedule.attributed &&
          schedule.failedAt === undefined && now >= schedule.at && now - schedule.at < SCHEDULE_FRESH_MS
          ? restartProgramme(schedule.list, target.id, now) : undefined;
        return { key: target.stationKey, label: stationLabel(target), primary,
          detail: row.source + (playing ? " · Now " + programmeLabel(target, playing, playing.title, schedule) : " · Programme unavailable"),
          open() {
            if (document.hidden || !current() || !links.connected(station, target)) return false;
            retired = true;
            admitted.switched = { from: station, target };
            openChannel(target);
            return true;
          } };
      });
    };
    // The ordinary channel page may already know the exact programme. Keep it
    // local to this lookup and out of the recording and restart permissions.
    let detail: Schedule | undefined;
    if (grant && selectedKey === station.stationKey) lookup.stationMeta = (source, meta) => {
      if (!current() || source !== station.addonBase || meta.id !== station.id || meta.type !== station.type ||
          station.noSchedule || schedules.has(station) || scheduleDisabled(meta) || !Array.isArray(meta.videos)) return;
      try {
        const list = programmes(meta.videos, station);
        if (list.length && attributedSchedule(list, meta)) detail = { state: "loaded", list, at: Date.now(),
          stationVerified: true, attributed: true, eventChannel: hasEventTag(meta) };
      } catch { /* A malformed schedule must never affect source selection. */ }
    };
    if (grant && selectedKey === station.stationKey) lookup.panel = (source, playing) => {
      if (source !== station.addonBase || !playing() || !current()) return;
      return stationPanel(admitted, station, visible, live, detail, () => playing() && current(), target => {
        retired = true;
        admitted.recentTarget = target;
        openChannel(target);
      });
    };
    if (selectedKey === station.stationKey) lookup.watchTime = source => {
      try {
        if (source !== station.addonBase || !current() || admitted.closeWall) return;
        const list = admitted.playlists.find(row => row.channels[0]?.addonBase === source);
        const profile = sourcePreferenceProfile(sessionOwner().session?.account.id);
        if (!list || !profile || profile.id !== viewer || !measurable(admitted, station, list)) return;
        const stats = openWatchHistory(viewer, profile.binding)?.openStats();
        const save = stats?.liveTime()?.sink(station.stationKey + "." + list.lineup.sourceDigest);
        return save && ((at, elapsed) => current() && !admitted.closeWall && measurable(admitted, station, list) &&
          !recordingVetoes.get(station)?.(at - elapsed, at) && save(at, elapsed));
      } catch { return; }
    };
    lookup.confirmPlayback = () => {
      if (current() && viewer === live.profileId && viewer === activeProfileId() && channels.includes(station) && admitted.history?.enabled())
        live.recordOpened(station.stationKey, station.legacyKey);
    };
  }
  if (linear && selectedKey === station.stationKey && recordingChannel(admitted, station)) {
    lookup.recording = source => {
      const owner = recordingOwner();
      if (!owner || source !== station.addonBase || !current()) return;
      const guide = schedules.get(station), now = Date.now();
      const verified = guide?.state === "loaded" && guide.attributed && guide.failedAt === undefined &&
        now >= guide.at && now - guide.at < SCHEDULE_FRESH_MS && !station.noSchedule;
      const valid = () => owner.current() && current() && recordingChannel(admitted, station) && source === station.addonBase &&
        !recordingVetoes.get(station)?.(Date.now());
      const key = recordingKey(admitted, station);
      const list = verified ? guide.list.map(show => recordingShow(key, show)) : [];
      return { station: key, owner, current: valid,
        permits: (start, end) => !recordingVetoes.get(station)?.(start, end),
        programmes: (approvedAt = Date.now()) => verified && valid() && schedules.get(station) === guide && !station.noSchedule &&
          approvedAt >= guide.at && approvedAt - guide.at < SCHEDULE_FRESH_MS ? list : [] };
    };
  }
  lookup.programme = (source, now) => {
    if (!linear || !current() || !source || station.addonBase !== source) return;
    const schedule = schedules.get(station);
    if (station.noSchedule || schedule?.state !== "loaded" || schedule.failedAt !== undefined || !schedule.attributed ||
        now < schedule.at || now - schedule.at >= SCHEDULE_FRESH_MS) return null;
    return restartProgramme(schedule.list, id, now) ?? null;
  };
  return lookup;
}

function stationText(value: unknown) {
  return typeof value === "string" && value.length <= 512 && !!value.trim() &&
    !/[\p{Cc}\p{Cf}\uD800-\uDFFF]|:\/\/|(?:magnet|data|file):|(?:auth|token|api[_-]?key|password)=/iu.test(value);
}

/** Only use this page’s fresh, attributed guide. A programme may change while a
 * TV selection is focused, even when its printed title stays the same. */
function stationAiring(channel: LiveGuideChannel, now: number, detail?: Schedule) {
  const cached = schedules.get(channel) ?? detail;
  const list = !channel.noSchedule && cached?.state === "loaded" && cached.attributed &&
    cached.failedAt === undefined && cached.at <= now && now - cached.at < SCHEDULE_FRESH_MS ? cached.list : [];
  const present = restartProgramme(list, channel.id, now);
  const following = list.find(row => row.start > now);
  const known = (row?: LiveGuideProgramme) => row?.occurrence?.stationKey === channel.stationKey &&
    !row.ambiguousStart && stationText(row.title) && stationAllowed(row) ? row : undefined;
  const on = known(present), next = known(following);
  const label = (show: LiveGuideProgramme) => (show.event ?? (channel.eventChannel ||
    (cached?.state === "loaded" && cached.eventChannel))) ? displayEvent(show.title) : displayText(show.title);
  const summary = { label: stationLabel(channel), now: on && label(on), next: next && label(next) };
  return { summary, on, next, matches(at: number): boolean {
    const other = stationAiring(channel, at, detail);
    return other.on === on && other.next === next;
  } };
}

function stationPanel(page: LivePage, station: LiveGuideChannel, visible: LiveGuideChannel[], live: LivePrefs,
    detail: Schedule | undefined, current: () => boolean, select: (channel: LiveGuideChannel) => void): LiveStationPanel | undefined {
  const history = page.history;
  if (!history) return;
  const playlists = new Map(page.playlists.map(p => [p.channels[0]?.addonBase, p]));
  const permitted = (channel: LiveGuideChannel) => {
    const playlist = playlists.get(channel.addonBase);
    return !!playlist?.lineup.editable && playlist.supports(channel) && page.visibleKeys.has(channel.stationKey) &&
      !channel.ambiguousStation && linearStation(channel.type) && stationText(channel.id) && stationText(channel.name) &&
      (channel.logo == null || typeof channel.logo === "string" && channel.logo.length <= 4096 &&
        !/[\uD800-\uDFFF]/u.test(channel.logo)) &&
      stationAllowed(channel) && page.sources.every(source => source.addonBase !== channel.addonBase || source.permitsPanel(channel));
  };
  const fingerprint = (channel: LiveGuideChannel) => canonicalJSONHashSync([
    playlists.get(channel.addonBase)?.lineup.sourceDigest, channel.stationKey, channel.name.trim().normalize(),
    channel.logo?.trim() || null, [...channel.providerNumbers ?? []].sort((a, b) => a - b),
  ], "station-presentation-v1");
  if (!permitted(station)) return;
  const identity = fingerprint(station);
  const admitted = () => current() && page.history === history && live.profileId === activeProfileId() &&
    permitted(station) && identity === fingerprint(station);
  const memory = history.forStation(identity, admitted);
  if (!memory.read()) return;
  const recent = () => {
    const confirmed = memory.recent();
    if (!confirmed?.length) return [];
    const keys = live.confirmedRecents().filter(id => id.startsWith("station.") && id !== station.stationKey);
    return LiveLibraryPolicy.channels(keys, visible).filter(row => permitted(row) && confirmed.includes(fingerprint(row)))
      .slice(0, LiveLibraryPolicy.RECENT_LIMIT - 1);
  };
  return {
    read: memory.read, save: memory.save, confirm: memory.confirm,
    history: enabled => !document.hidden && admitted() && history.reset(enabled, () => admitted() && live.clearRecents()),
    guide() {
      if (!memory.read() || document.hidden) return;
      const now = Date.now(), selected = stationAiring(station, now, detail);
      const rows = recent().map(target => {
        const preview = stationAiring(target, now);
        const key = fingerprint(target);
        return { ...preview.summary, key, open() {
          const at = Date.now();
          if (document.hidden || !recent().includes(target) || key !== fingerprint(target) ||
              !selected.matches(at) || !preview.matches(at) || !admitted()) return false;
          select(target);
          return true;
        } };
      });
      const enabled = history.enabled();
      const current = () => !document.hidden && admitted() && enabled === history.enabled() && selected.matches(Date.now());
      return enabled !== undefined && admitted() ? { ...selected.summary, current, enabled, recent: enabled ? rows : [] } : undefined;
    },
  };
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
    if (!owner || owner.closeWall || owner !== guideCurrent || !alive() || parseRoute().name !== "live" || !checkLineup(owner)) {
      event.preventDefault();
      return;
    }
    handleClick(event);
  };
  const onKey = (event: KeyboardEvent) => { if (alive()) handleKey(event); else stop(); };
  const onInput = (event: Event) => {
    const input = event.target as HTMLInputElement;
    if (owner?.agenda && owner === guideCurrent && guideVisible()) {
      if (checkLineup(owner)) owner.agenda.search(input);
      return;
    }
    if (owner?.editor instanceof GuideEditor && owner === guideCurrent && guideVisible()) {
      if (checkLineup(owner)) owner.editor.input(input);
      return;
    }
    if (owner?.editor && owner === guideCurrent && guideVisible() && input.id === "live-list-filter") {
      if ("search" in owner.editor && checkLineup(owner)) owner.editor.search(input.value);
      return;
    }
    if (input.id !== "live-filter" || !guideVisible() || owner !== guideCurrent) return;
    clearNumber();
    browse.query = input.value.slice(0, 100);
    browse.selected = undefined;
    browse.limit = RESULT_PAGE;
    paintBrowse();
  };
  const stopPrefs = memory().subscribe(() => {
    if (alive() && parseRoute().name === "live") paintKeepingFocus();
  });
  function checkViewer(): void {
    if (!alive() || !owner || owner !== guideCurrent) return;
    const viewer = activeProfileId();
    if (viewer !== memory().profileId || !owner.current() ||
        (owner.agenda?.memory.editable && !owner.agenda.memory.admitted()) ||
        (owner.corrections?.editable && !owner.corrections.admitted())) retireListing();
    memory().bind(viewer);
  }
  const stopProfiles = onProfilesChange(checkViewer);
  const stopSession = onSessionAuthority(checkViewer);
  const onLineup = ({ key }: StorageEvent) => {
    if (!alive() || !owner || owner !== guideCurrent) return;
    if (key === LIVE_LOCKS_KEY || key === null) {
      if (!owner.current()) retireListing();
      return;
    }
    if (owner.corrections?.editable && (affectsAddonOrder(key) || key === "vortx.session.v1")) {
      checkViewer();
      return;
    }
    if (key === owner.corrections?.key || owner.editor instanceof OnDemandBrowser && key === owner.editor.storageKey) {
      if (parseRoute().name !== "live") return retireListing();
      return returnToLive(owner, true);
    }
    if (owner.agenda && key === owner.agenda.memory.key) {
      if (parseRoute().name !== "live") return retireListing();
      if (checkLineup(owner)) owner.agenda.refresh(true);
      return;
    }
    if (key === owner.history?.key || key === "vortx.live.recents." + memory().profileId ||
        key === LIVE_FAVOURITES_KEY + "." + memory().profileId) {
      if (parseRoute().name !== "live") return retireListing();
      prefs = null;
      returnToLive(owner, true);
      return;
    }
    if (key === owner.alternatives?.key) {
      if (parseRoute().name !== "live") return retireListing();
      if (!(owner.editor instanceof LiveEditor || owner.editor instanceof LiveLockEditor)) returnToLive(owner, true);
      return;
    }
    if (key !== owner.choices?.key && !owner.playlists.some(p => p.lineup.key === key)) return;
    if (parseRoute().name === "live") checkLineup(owner);
    else retireListing();
  };
  // A backgrounded review is discarded. Restoring a page never restores its confirmation.
  function cancelReview(): void {
    if (owner && owner === guideCurrent && owner.editor && "cancelReview" in owner.editor && alive())
      owner.editor.cancelReview();
  }
  document.addEventListener("visibilitychange", cancelReview);
  window.addEventListener("pagehide", cancelReview);
  window.addEventListener("hashchange", cancelReview);
  window.addEventListener("storage", onLineup);
  window.addEventListener("vortx:addons-changed", checkViewer);
  window.addEventListener("vortx:profile-changed", checkViewer);
  const timer = window.setInterval(() => {
    if (!alive()) return stop();
    if (owner !== guideCurrent || owner?.editor || owner?.closeWall || !guideVisible() || document.hidden) return;
    if (owner?.calendar) return;
    if (owner?.agenda) {
      if (checkLineup(owner)) owner.agenda.tick(Date.now());
      return;
    }
    paintBanner();
    if (view !== "guide") return;
    const now = Date.now();
    if (now >= browse.nextUpdate) paintBrowse();
    if (finding() || browse.selected) return;
    if (followingNow && (now < guideSpan.start || now >= guideSpan.end)) {
      const focus = document.activeElement instanceof HTMLElement ? document.activeElement : null;
      const row = focus?.closest<HTMLElement>(".live-row")?.dataset.row;
      guideSpan = guideWindow(now, GUIDE_HOURS);
      paint();
      if (focus && !focus.isConnected) {
        const target = row ? [...root.querySelectorAll<HTMLElement>("[data-row]")].find(node => node.dataset.row === row)
          ?.querySelector<HTMLElement>('.on-air a, [data-action="live-open"][data-start]') : null;
        (target ?? root.querySelector<HTMLElement>('[data-step="0"]'))?.focus();
      }
      return;
    }
    const marker = root.querySelector<HTMLElement>(".live-now-wrap");
    if (marker) marker.innerHTML = nowLine(now);
    visibleRows.forEach(requestRow);
  }, BANNER_TICK_MS);
  root.addEventListener("click", onClick);
  root.addEventListener("input", onInput);
  document.addEventListener("keydown", onKey, true);
  function stop(): void {
    owner?.closeWall?.();
    owner?.calendar?.dispose();
    if (owner?.editor instanceof OnDemandBrowser) owner.editor.dispose();
    forgetRows();
    root.removeEventListener("click", onClick);
    root.removeEventListener("input", onInput);
    document.removeEventListener("keydown", onKey, true);
    window.clearInterval(timer);
    window.clearTimeout(numberTimer);
    stopPrefs();
    stopProfiles();
    stopSession();
    document.removeEventListener("visibilitychange", cancelReview);
    window.removeEventListener("pagehide", cancelReview);
    window.removeEventListener("hashchange", cancelReview);
    window.removeEventListener("storage", onLineup);
    window.removeEventListener("vortx:addons-changed", checkViewer);
    window.removeEventListener("vortx:profile-changed", checkViewer);
    teardown = null;
  }
  teardown = stop;
}

function paint(): void {
  if (guideCurrent?.editor || guideCurrent?.agenda || guideCurrent?.calendar || guideCurrent?.closeWall) return;
  forgetRows();
  paintBanner();
  paintBar();
  const body = document.getElementById("live-body");
  if (!body) return;
  if (!channels.length) {
    body.innerHTML = `<p class="muted">${guideCurrent?.all.length
      ? guideCurrent.locks.restricted ? "No channels are available with the current settings."
        : "All channels are hidden. Use Manage channels to show them again." : "No live channels available right now."}</p>`;
    return;
  }
  // A catalogue page can arrive while someone is editing the local search field.
  const input = body.querySelector<HTMLInputElement>("#live-filter");
  const typing = input && document.activeElement === input && input.value === browse.query;
  const start = typing ? input.selectionStart : null, end = typing ? input.selectionEnd : null;
  body.innerHTML = view === "guide" ? guideMarkup() : channelsMarkup();
  if (view === "guide" && guideVisible()) {
    const replacement = typing ? body.querySelector<HTMLInputElement>("#live-filter") : null;
    if (typing && replacement?.parentNode) {
      replacement.parentNode.insertBefore(input, replacement);
      replacement.remove();
      input.focus({ preventScroll: true });
      if (start !== null && end !== null) input.setSelectionRange?.(start, end);
    }
    paintBrowse();
    observeRows(body);
  }
}

// ---- The bar: Channels / TV guide, and the previous channel ---------------------------------------------------------

// Keep the established route and reminder identity stable. A replacement installation
// at the same address must not inherit saved files, series matches or completed events.
function recordingKey(page: LivePage, station: LiveGuideChannel): string {
  const source = page.sources.find(row => row.addonBase === station.addonBase);
  return "station." + canonicalJSONHashSync([station.stationKey, source?.manifestId], "recording-station-v1");
}

function recordingShow(key: string, show: LiveGuideProgramme): LiveGuideProgramme {
  if (!show.occurrence) return show;
  return { ...show, occurrence: { stationKey: key, event: canonicalJSONHashSync([key, show.occurrence.event]) },
    seriesKey: show.seriesKey && canonicalJSONHashSync([key, show.seriesKey], "recorded-series-v1") };
}

function recordingChannel(page: LivePage, station: LiveGuideChannel): boolean {
  return page.bound && page.visibleKeys.has(station.stationKey) && !station.ambiguousStation && !station.recordingDenied &&
    linearStation(station.type) && page.sources.every(source => source.addonBase !== station.addonBase || source.permitsRecording(station)) &&
    page.playlists.some(list => list.lineup.editable && list.channels[0]?.addonBase === station.addonBase && list.supports(station));
}

function sourceEditsLocked(page: LivePage): boolean {
  return page.locks.protectedSettings && page.sources.some(source => page.locks.protects(source.addonBase));
}

// A hidden station, disputed title or provider veto also covers aliases in
// a mixed playlist. Never let an unrelated installation supply that veto.
function stationVisibility(page: LivePage) {
  const displayed = new Set(page.visible);
  const denied = new Map<string, Set<string>>();
  for (const source of page.sources) {
    if (!denied.has(source.addonBase)) denied.set(source.addonBase, new Set());
    for (const id of source.refusedIds) denied.get(source.addonBase)!.add(id);
  }
  for (const row of page.all) {
    if (!displayed.has(row) || row.ambiguousStation || !stationAllowed(row) ||
        page.sources.some(source => source.addonBase === row.addonBase && !source.permitsPanel(row)))
      denied.get(row.addonBase)?.add(row.id);
  }
  return new Map([...denied].map(([base, ids]) => [base, page.locks.avoidsStations(base, ids)]));
}

function infoRows(page: LivePage) {
  const available = new Set([...page.sources.map(row => row.addonBase),
    ...onDemandRefs(page.providers, page.installed).map(ref => ref.addon.transportUrl)]);
  return page.providers.flatMap((addon, i) => {
    if (!available.has(addon.transportUrl)) return [];
    const facts = page.reports.get(addon)?.facts() ?? [];
    return facts.length ? [{ label: providerLabel(addon, i), facts }] : [];
  });
}

function paintBar(): void {
  const bar = document.getElementById("live-bar");
  if (!bar) return;
  const history = guideCurrent?.history?.enabled();
  const previousKey = history ? memory().previousKey : null;
  const previous = previousKey ? LiveLibraryPolicy.channels([previousKey], channels)[0] : undefined;
  const playlists = guideCurrent?.playlists ?? [];
  const editing = !guideCurrent || !sourceEditsLocked(guideCurrent);
  const tab = (id: typeof view, label: string) =>
    `<button class="chip${view === id ? " selected" : ""}" type="button" data-action="live-view" data-view="${id}" aria-pressed="${view === id}">${label}</button>`;
  bar.innerHTML = `
    ${tab("channels", "Channels")}${tab("guide", "TV guide")}
    ${guideCurrent?.bound ? '<button class="chip" type="button" data-action="live-calendar">Upcoming · Calendar</button>' : ""}
    ${guideCurrent?.bound && onDemandRefs(guideCurrent.providers, guideCurrent.installed).length ?
      '<button class="chip" type="button" data-action="live-vod">On demand</button>' : ""}
    ${guideCurrent?.bound && infoRows(guideCurrent).length ?
      '<button class="chip" type="button" data-action="live-provider-info">Source details</button>' : ""}
    ${editing && guideCurrent?.choices?.editable && playlists.some(p => p.lineup.editable && p.channels.length) ?
      '<button class="chip" type="button" data-action="live-transfer">Transfer favourites and groups</button>' : ""}
    ${guideCurrent?.bound ? '<button class="chip" type="button" data-action="live-agenda">Sports schedule</button>' : ""}
    ${guideCurrent?.lockPlaylists.length ? '<button class="chip" type="button" data-action="live-locks">Channel locks</button>' : ""}
    ${editing && guideCurrent?.corrections?.editable && guideCurrent.corrections.stations.size
      ? '<button class="chip" type="button" data-action="live-guide-edit">Edit TV guide</button>' : ""}
    ${guideCurrent?.bound && channels.length ? '<button class="chip" type="button" data-action="live-multiview" aria-haspopup="dialog">Multiview</button>' : ""}
    ${editing && guideCurrent?.choices?.editable && (guideCurrent.groups.length || guideCurrent.choices.home)
      ? `<button class="chip" type="button" data-action="live-groups">Groups · ${escapeHtml(displayText(guideCurrent.groups.find(g => g.key === guideCurrent?.group)?.name) || "All channels")}</button>` : ""}
    ${editing && playlists.some(p => p.lineup.editable) ? '<button class="chip" type="button" data-action="live-organise">Manage channels</button>' : ""}
    ${editing && guideCurrent?.alternatives?.editable && channels.length > 1
      ? '<button class="chip" type="button" data-action="live-alternatives">Channel backups</button>' : ""}
    ${history !== undefined ? `<button type="button" class="chip" data-action="live-history" aria-pressed="${history}"
      aria-describedby="live-history-help">Remember channels · ${history ? "On" : "Off"}</button>
      ${history ? '<button type="button" class="chip" data-action="live-history-clear">Clear channel history and choices</button>' : ""}
      <span id="live-history-help" class="muted small">Turning off clears recent channels and playback choices on this device.</span>` : ""}
    ${guideCurrent?.bound && recordingOwner()
      ? '<button class="chip" type="button" data-action="live-recordings" aria-haspopup="dialog">Recordings</button>' : ""}
    <span class="muted small" role="status" id="live-lineup-note">${playlists.some(p => !p.lineup.editable) || guideCurrent?.alternatives?.editable === false || guideCurrent?.corrections?.editable === false
      ? "Some channel settings could not be read on this device." : ""}</span>
    ${previous ? `<a class="chip" href="${escapeHtml(detailHref(previous))}" data-action="live-open" data-key="${escapeHtml(keyOf(previous))}"
        aria-label="Previous channel, ${escapeHtml(stationLabel(previous))}">${icon("back")}Previous: ${escapeHtml(stationLabel(previous))}</a>` : ""}`;
}

/** Each control advances only its own catalogue. Never put a configured address in the DOM. */
function paintMore(page: LivePage): void {
  const wrap = document.getElementById("live-more-wrap");
  if (!wrap) return;
  const checking = page.sources.some(source => !source.cursor.done && page.locks.hasGroupLock(source.addonBase));
  const note = checking ? '<span role="status" class="muted small">Load or retry the remaining pages to check locked groups. This playlist stays hidden until then.</span>' : "";
  wrap.innerHTML = note + page.sources.map(({ cursor }, index) => {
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
  if (!page || page.editor || page.reading || !wrap?.contains(action) || !guideVisible()) return;
  const source = page.sources[Number(action.dataset.provider)];
  if (!source || source.cursor.done) return;
  const current = () => guideCurrent === page && wrap.isConnected && guideVisible();
  page.reading = true;
  const manage = document.querySelector<HTMLButtonElement>('[data-action="live-organise"]');
  const backups = document.querySelector<HTMLButtonElement>('[data-action="live-alternatives"]');
  if (manage) manage.disabled = true;
  if (backups) backups.disabled = true;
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
    const selected = focused?.closest("#live-programme") ? browse.selected : undefined;
    const count = page.all.length;
    let projected = false;
    if (items.length) {
      // Append in selection order so channel numbers stay put. Recompute legacy aliases
      // across providers and keep each existing station's own schedule and pending read.
      const next = channelsFrom([{ ...source, items }], page.all);
      if (next.length > count || next.some((station, i) => station.providerNumbers !== page.all[i]?.providerNumbers ||
          station.groups?.size !== page.all[i]?.groups?.size || station.eventChannel !== page.all[i].eventChannel ||
          station.recordingDenied !== page.all[i].recordingDenied ||
          station.noSchedule !== page.all[i].noSchedule || station.ambiguousStation !== page.all[i].ambiguousStation)) {
        page.all = next.map((station, index) => {
          const existing = page.all[index];
          if (!existing || existing.stationKey !== station.stationKey) return station;
          existing.legacyKey = station.legacyKey;
          existing.providerNumbers = station.providerNumbers;
          existing.groups = station.groups;
          existing.eventChannel = station.eventChannel;
          existing.noSchedule = station.noSchedule;
          existing.recordingDenied = station.recordingDenied;
          existing.ambiguousStation = station.ambiguousStation;
          if (station.noSchedule) {
            schedules.delete(existing);
            nextChange.delete(existing);
            if (browse.selected?.channel === existing) browse.selected = undefined;
          }
          return existing;
        });
        projectLineup(page);
        projected = true;
        if (!current()) return;
        if (focused === action && !finding() && !browse.selected) {
          const added = new Set(page.all.slice(count));
          const position = (view === "guide" ? guideChannels() : channels).findIndex(row => added.has(row));
          if (position >= 0) browse.offset = Math.floor(position / CHANNEL_PAGE) * CHANNEL_PAGE;
        }
        paint();
      }
    }
    // An empty or unchanged last page can finish checking an entire playlist.
    if (!projected && source.cursor.done && page.locks.hasGroupLock(source.addonBase)) {
      projectLineup(page);
      if (!current()) return;
      paint();
    }
    paintMore(page);
    if (!focused || focused.isConnected) return;
    if (selected && !browse.selected) return restoreProgrammeFocus(selected);
    const body = document.getElementById("live-body");
    const listing = body?.querySelector(view === "guide" ? ".live-grid" : '[aria-labelledby="live-all"]');
    const first = page.all.slice(count).find(c => page.visibleKeys.has(c.stationKey));
    const added = first && focused === action && !finding() && !browse.selected
      ? listing?.querySelector<HTMLElement>('[data-action="live-open"][data-key="' + first.stationKey + '"]') : null;
    const same = [...document.querySelectorAll<HTMLElement>("#live-root [data-action]")].find(control =>
      rail(control) === originalRail &&
      ["action", "provider", "key", "start", "view", "step", "size", "index"].every(key => control.dataset[key] === focused.dataset[key]));
    (added ?? same ?? wrap.querySelector("button") ?? body?.querySelector<HTMLElement>(
      '#live-programme [data-action], #live-results [data-action], [data-action="live-open"]')
      ?? document.querySelector<HTMLElement>('[data-action="live-organise"]'))?.focus();
  } finally {
    page.reading = false;
    if (manage) manage.disabled = false;
    if (backups) backups.disabled = false;
    wrap.removeAttribute("aria-busy");
    if (action.isConnected) action.textContent = original;
    controls.forEach(control => control.removeAttribute("aria-disabled"));
  }
}

// ---- Channels: Favourites, Recent channels, then every channel ------------------------------------------------------

/** Local pages only bound the DOM. Numbers, search and neighbours use the full visible list. */
function channelPage(list: LiveGuideChannel[]) {
  if (browse.offset >= list.length) browse.offset = Math.max(0, Math.ceil(list.length / CHANNEL_PAGE) - 1) * CHANNEL_PAGE;
  const end = Math.min(list.length, browse.offset + CHANNEL_PAGE);
  const nav = list.length <= CHANNEL_PAGE ? "" : `<div class="live-guide-bar live-range" role="group" aria-label="Channel pages">
    <button class="chip" type="button" data-action="live-range-prev" ${browse.offset ? "" : "disabled"}>Previous channels</button>
    <span class="muted small">${browse.offset + 1}–${end} of ${list.length}</span>
    <button class="chip" type="button" data-action="live-range-next" ${end < list.length ? "" : "disabled"}>Next channels</button>
  </div>`;
  return { rows: list.slice(browse.offset, end), nav };
}

function orderedFavourites(rows: LiveGuideChannel[]): LiveGuideChannel[] {
  const favourites = LiveLibraryPolicy.channels(memory().favourites, rows);
  return guideCurrent?.choices?.arrange(favourites) ?? favourites;
}

function channelsMarkup(): string {
  const live = memory();
  const favourites = orderedFavourites(channels);
  const recents = guideCurrent?.history?.enabled() ? LiveLibraryPolicy.channels(live.recents, channels) : [];
  const page = channelPage(channels);
  const rail = (id: string, title: string, list: LiveGuideChannel[]) => list.length ? `
    <section class="rail-section" aria-labelledby="${id}">
      <h2 class="rail-title" id="${id}">${title}</h2>
      <div class="rail" role="list">${list.map(card).join("")}</div>
    </section>` : "";
  return `${rail("live-favourites", "Favourites", favourites)}${rail("live-recents", "Recent channels", recents)}
    <section class="rail-section" aria-labelledby="live-all">
      <h2 class="rail-title" id="live-all">${escapeHtml(displayText(guideCurrent?.groups.find(g => g.key === guideCurrent?.group)?.name) || "All channels")}</h2>
      <p class="small muted">Enter a channel number to open it.</p>
      ${page.nav}<div class="grid" role="list">${page.rows.map(card).join("")}</div>${page.nav}
    </section>`;
}

function card(channel: LiveGuideChannel): string {
  const label = stationLabel(channel);
  const name = escapeHtml(label);
  const number = numbers.byKey.get(channel.stationKey);
  const art = guideCurrent?.corrections?.artwork(channel) ?? httpUrl(channel.logo);
  return `
    <div class="card-wrap live-card" role="listitem">
      <a class="poster" href="${escapeHtml(detailHref(channel))}" data-action="live-open" data-key="${escapeHtml(keyOf(channel))}" title="${name}">
        ${art ? `<img class="poster-art live-art" loading="lazy" referrerpolicy="no-referrer" src="${escapeHtml(art)}" alt="" />`
          : `<div class="poster-art live-art poster-art-empty" aria-hidden="true">${escapeHtml(displayInitial(label))}</div>`}
        ${number === undefined ? "" : `<span class="live-card-number" aria-label="Channel ${number}">${number}</span>`}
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
  const label = `${on ? "Remove" : "Add"} ${stationLabel(channel)} ${on ? "from" : "to"} favourites`;
  return `<button class="${cls}${on ? " on" : ""}" type="button" data-action="live-fav" data-key="${escapeHtml(keyOf(channel))}"
    aria-pressed="${on}" aria-label="${escapeHtml(label)}" title="${escapeHtml(label)}">${icon("star")}</button>`;
}

// ---- The guide --------------------------------------------------------------------------------------------------------

function guideChannels(): LiveGuideChannel[] {
  return favouritesOnly ? orderedFavourites(channels) : channels;
}

// Playback, reminders and the sports agenda always consult the original schedule.
function displaySchedule(channel: LiveGuideChannel): Schedule | undefined {
  return guideCurrent?.corrections ? guideCurrent.corrections.schedule(channel) : schedules.get(channel);
}

function listedGuideChannels(): LiveGuideChannel[] {
  const rows = guideChannels();
  return browse.populated ? rows.filter(channel => displaySchedule(channel)?.state === "loaded") : rows;
}

function nowLine(now: number): string {
  if (now < guideSpan.start || now >= guideSpan.end) return "";
  const percent = ((now - guideSpan.start) / (guideSpan.end - guideSpan.start)) * 100;
  return `<div class="live-now" style="left:${percent.toFixed(3)}%" aria-hidden="true"></div>`;
}

function guideDate(): string {
  return new Date(guideSpan.start).toLocaleDateString([], { weekday: "short", day: "numeric", month: "short" });
}

function rulerMarkup(): string {
  const span = guideSpan.end - guideSpan.start;
  return marks(guideSpan).map((t) =>
    `<span style="left:${(((t - guideSpan.start) / span) * 100).toFixed(3)}%">${escapeHtml(time(t))}</span>`).join("");
}

function guideMarkup(): string {
  const live = memory();
  const { rows: shown, nav } = channelPage(listedGuideChannels());
  const now = Date.now();
  const sizes = GUIDE_SIZES.map(size =>
    `<button type="button" class="chip${browse.size === size ? " selected" : ""}" data-action="live-size" data-size="${size}"
      aria-pressed="${browse.size === size}">${size[0].toUpperCase() + size.slice(1)}</button>`).join("");
  const favouritesChip = live.favourites.length || favouritesOnly
    ? `<button class="chip${favouritesOnly ? " selected" : ""}" type="button" data-action="live-favs-only" aria-pressed="${favouritesOnly}">${icon("star")}Favourites</button>` : "";
  const rows = shown.length ? shown.map((c) => row(c, numbers.byKey.get(keyOf(c)), now)).join("")
    : browse.populated ? `<p class="muted live-empty">No listings loaded. Turn off Listed only to load more channels.</p>`
    : `<p class="muted live-empty">No favourite channels yet. Use the star beside a channel to add it.</p>`;
  return `
    <div class="live-guide" data-size="${browse.size}">
      <p class="muted small" role="status" id="live-limit-note" hidden>${guideLimitNote}</p>
      ${numbers.conflict ? `<p class="muted small" role="status">Conflicting channel numbers use local shortcuts.</p>` : ""}
      <div class="live-guide-bar">
        <input type="search" class="field" id="live-filter" aria-label="Find a programme or channel"
          placeholder="Programme or channel" maxlength="100" autocomplete="off" spellcheck="false" value="${escapeHtml(browse.query)}">
        <button type="button" class="chip" data-action="live-sport" aria-pressed="false">Sport &amp; live events</button>
        ${guideCurrent?.bound ? '<button type="button" class="chip" data-action="live-agenda" id="live-agenda-link" hidden>Day-by-day schedule</button>' : ""}
        ${favouritesChip}
        <button class="chip${browse.populated ? " selected" : ""}" type="button" data-action="live-populated"
          aria-label="Show only channels with loaded listings" aria-pressed="${browse.populated}">Listed only</button>
        <button type="button" class="chip" data-action="live-clear" id="live-clear" aria-label="Clear search and events" hidden>Clear</button>
      </div>
      <div class="live-guide-bar">
        <div class="live-guide-bar" id="live-time-nav">
          <button class="chip" type="button" data-action="live-page" data-step="-3">Earlier</button>
          <button class="chip" type="button" data-action="live-page" data-step="0">Now</button>
          <button class="chip" type="button" data-action="live-page" data-step="3">Later</button>
          <span class="muted small" id="live-date">${escapeHtml(guideDate())}</span>
        </div>
        <div class="live-guide-bar live-size" role="group" aria-label="Guide size on this device">
          <span class="muted small">Guide size</span>${sizes}
          <span id="live-size-note" class="muted small" role="status">${browse.temporary ? "For this visit only" : ""}</span>
        </div>
      </div>
      <section id="live-programme" aria-labelledby="live-programme-title" hidden></section>
      <div id="live-results" hidden></div>
      ${nav}
      <div class="live-grid" role="region" aria-label="Programme schedule" tabindex="0">
        <div class="live-ruler" aria-hidden="true"><span class="live-ruler-pad"></span><div class="live-ruler-track">${rulerMarkup()}</div></div>
        <div class="live-rows" role="list">${rows}<div class="live-now-wrap" aria-hidden="true">${nowLine(now)}</div></div>
      </div>
      ${nav}
      <span class="muted small live-hint">Type a channel number to jump to it.</span>
    </div>`;
}

function setSize(size: GuideSize): void {
  browse.size = size;
  try {
    if (size === "standard") localStorage.removeItem(GUIDE_SIZE_KEY);
    else localStorage.setItem(GUIDE_SIZE_KEY, size);
    browse.temporary = false;
  } catch { browse.temporary = true; }
  const guide = document.querySelector<HTMLElement>("#live-body .live-guide");
  if (!guide) return;
  guide.setAttribute("data-size", size);
  for (const choice of guide.querySelectorAll<HTMLElement>('[data-action="live-size"]')) {
    const selected = choice.dataset.size === size;
    choice.setAttribute("aria-pressed", String(selected));
    choice.classList.toggle("selected", selected);
  }
  const note = document.getElementById("live-size-note");
  if (note) note.textContent = browse.temporary ? "For this visit only" : "";
}

function programmeRange(show: LiveGuideProgramme): string {
  return show.estimatedEnd ? `From ${time(show.start)}` : `${time(show.start)} to ${time(show.end)}`;
}

function statusOf(show: LiveGuideProgramme, now: number): string {
  if (now < show.start) return "Upcoming";
  if (show.estimatedEnd) return now >= show.end ? "Earlier listing" : "Started";
  return now < show.end ? "On now" : "Ended";
}

function airing(show: LiveGuideProgramme): string {
  const date = new Date(show.start).toLocaleDateString([], { weekday: "short", day: "numeric", month: "short" });
  return escapeHtml(`${date} · ${programmeRange(show)}`);
}

/** Scan only the current viewer's existing line-up and schedules. Never fetch to fill search results. */
function searchResults(now: number): string {
  const query = guideText(browse.query);
  const playing: Selection[] = [], upcoming: Selection[] = [], started: Selection[] = [], earlier: Selection[] = [];
  const matches: LiveGuideChannel[] = [];
  for (const channel of listedGuideChannels()) {
    const schedule = displaySchedule(channel);
    const eventChannel = channel.eventChannel || (schedule?.state === "loaded" && schedule.eventChannel);
    const station = !query || String(numbers.byKey.get(channel.stationKey) ?? "") === query ||
      (!eventChannel && guideText(channel.name).includes(query)) || guideText(stationLabel(channel)).includes(query);
    if (station && (!browse.sport || eventChannel)) matches.push(channel);
    if (schedule?.state !== "loaded" || now < schedule.at) continue;
    let future = 0;
    for (let index = 0; index < schedule.list.length; index++) {
      const show = schedule.list[index];
      if (show.repeated || (show.end <= now && !query) || (browse.sport && !(show.event ?? eventChannel)) ||
          (!station && ((show.event ?? eventChannel) || !guideText(show.title).includes(query)) &&
            !guideText(programmeLabel(channel, show)).includes(query))) continue;
      if (show.end <= now) {
        earlier.push({ channel, show, index });
        continue;
      }
      const current = isOn(show, now);
      browse.nextUpdate = Math.min(browse.nextUpdate, current ? show.end : show.start);
      const section = !current ? upcoming : show.estimatedEnd ? started : playing;
      section.push({ channel, show, index });
      // Each station is already chronological. Later items cannot enter this page.
      if (!current && ++future > browse.limit) break;
    }
  }
  // Array.sort is stable: simultaneous events keep catalogue order, including provider ties.
  upcoming.sort((a, b) => a.show.start - b.show.start);
  earlier.sort((a, b) => b.show.start - a.show.start);
  const group = (id: string, title: string, rows: Selection[]) => rows.length ? `
    <section id="${id}" aria-label="${title}"><h2>${title}</h2>
      ${rows.slice(0, browse.limit).map(({ channel, show, index }) => `
        <button type="button" class="live-match" data-action="live-show" data-key="${escapeHtml(channel.stationKey)}"
          data-index="${index}" data-start="${show.start}">
          <strong>${escapeHtml(programmeLabel(channel, show))}</strong>
          <span>${escapeHtml(stationLabel(channel))} · ${airing(show)}</span>
        </button>`).join("")}
    </section>` : "";
  const stations = matches.length ? `
    <section id="live-matching-channels" aria-label="Channels"><h2>Channels</h2>
      <div class="live-guide-bar">${matches.slice(0, browse.limit).map(c =>
        `<a class="chip" href="${escapeHtml(detailHref(c))}" data-action="live-open" data-key="${escapeHtml(c.stationKey)}">${escapeHtml(stationLabel(c))}</a>`).join("")}</div>
    </section>` : "";
  const count = playing.length + upcoming.length + started.length + earlier.length + matches.length;
  const more = Math.max(playing.length, upcoming.length, started.length, earlier.length, matches.length) > browse.limit;
  return `<p class="small muted" role="status">${count ? "" : "No matches. "}${favouritesOnly ? "Favourites only. " : ""}Search covers listed channels and schedules loaded in the TV guide.</p>
    ${group("live-on-air", "On now", playing)}${group("live-upcoming", "Upcoming", upcoming)}
    ${group("live-started", "Started · end time unknown", started)}${group("live-earlier", "Earlier listings", earlier)}${stations}
    ${more ? '<button type="button" class="chip" data-action="live-results-more">Show more matches</button>' : ""}`;
}

function freshSelection({ channel, show, index }: Selection, now: number) {
  const schedule = displaySchedule(channel);
  if (!channel.noSchedule && schedule?.state === "loaded" && schedule.stationVerified &&
      schedule.failedAt === undefined && now >= schedule.at && now - schedule.at < SCHEDULE_FRESH_MS &&
      schedule.list[index] === show && !show.ambiguousStart &&
      guideCurrent?.bound && memory().profileId === activeProfileId()) return schedule;
}

/** The timeline fits one cell at a time. Keep competing listings reachable without
 * turning a tied programme into a verified action or mounting thousands of overlapping buttons. */
function concurrentListings(selected: Selection): number[] {
  const { channel, show, index } = selected;
  const schedule = displaySchedule(channel);
  if (schedule?.state !== "loaded" || schedule.list[index] !== show ||
      (!show.ambiguousStart && !schedule.corrected)) return [];
  const slots: number[] = [];
  schedule.list.forEach((row, i) => {
    if (!row.repeated && row.start < show.end && row.end > show.start) slots.push(i);
  });
  return slots;
}

function programmeDetails(selected: Selection, now: number): string {
  const { channel, show } = selected;
  const schedule = freshSelection(selected, now);
  const displayed = displaySchedule(channel);
  const corrected = displayed?.state === "loaded" && displayed.corrected;
  const slots = concurrentListings(selected), position = slots.indexOf(selected.index);
  const status = statusOf(show, now);
  const onAir = !show.estimatedEnd && isOn(show, now);
  const canRestart = schedule?.attributed && /^(tv|channel|channels|linear|iptv|live)$/i.test(channel.type) &&
    restartProgramme(schedule.list, channel.id, now) === show;
  const live = memory();
  const candidate = schedule && LiveReminderPolicy.canRemind(show, now)
    ? LiveReminderPolicy.forProgramme(channel, show, live.reminders) : undefined;
  const reminded = candidate && LiveReminderPolicy.slot(candidate, live.reminders) === "set";
  browse.nextUpdate = Math.min(now < show.start ? show.start : onAir ? show.end : Infinity,
    schedule ? schedule.at + SCHEDULE_FRESH_MS : Infinity);
  return `<div class="live-guide-bar">
      <button class="chip" type="button" data-action="live-close">${icon("back")}${finding() ? "Back to results" : "Back to guide"}</button>
      <span class="muted">${status} · ${escapeHtml(stationLabel(channel))} · ${airing(show)}</span>
    </div>
    ${slots.length > 1 ? `<div class="live-guide-bar" role="group" aria-label="Overlapping listings">
      <button type="button" class="chip" data-action="live-slot-prev" ${position > 0 ? "" : "disabled"}>Previous listing</button>
      <span role="status">Listing ${position + 1} of ${slots.length} at this time</span>
      <button type="button" class="chip" data-action="live-slot-next" ${position + 1 < slots.length ? "" : "disabled"}>Next listing</button>
    </div>` : ""}
    <h2 id="live-programme-title">${escapeHtml(programmeLabel(channel, show))}</h2>
    ${show.overview ? `<p>${escapeHtml(programmeLabel(channel, show, show.overview))}</p>` : ""}
    ${show.estimatedEnd ? '<p class="small muted">The schedule does not list an end time.</p>' : ""}
    ${!show.estimatedEnd && now >= show.end ? '<p class="small muted">This guide has no catch-up link for this programme.</p>' : ""}
    ${corrected ? '<p class="small muted">Edited guide · for reference only. Open the station to watch its live channel.</p>' :
      !schedule ? '<p class="small muted">This listing could not be verified. Check the latest guide.</p>' : ""}
    ${canRestart ? '<p class="small muted">If the stream covers the start, choose Restart programme in the player.</p>' : ""}
    ${schedule && onAir ? `<a class="btn-primary" data-action="live-channel" href="${escapeHtml(detailHref(channel))}">Open live channel</a>` : ""}
    ${schedule?.attributed && show.occurrence && !show.recordingDenied && !show.estimatedEnd && now < show.end && guideCurrent &&
      recordingChannel(guideCurrent, channel) && recordingOwner()
      ? '<button class="chip" type="button" data-action="live-schedule-recording" aria-haspopup="dialog">Schedule recording</button>' : ""}
    ${candidate ? `<button class="chip" type="button" data-action="live-remind" data-key="${escapeHtml(channel.stationKey)}"
      data-start="${show.start}" aria-pressed="${reminded}">${BELL}${reminded ? "Cancel reminder" : "Remind me"}</button>` : ""}`;
}

/** The hidden grid does not poll. Catch it up from the cached listings before exposing it again. */
function revealTimeline(grid: HTMLElement, now: number): void {
  const span = followingNow ? guideWindow(now, GUIDE_HOURS) : guideSpan;
  const shifted = span.start !== guideSpan.start;
  if (shifted) {
    guideSpan = span;
    const date = document.getElementById("live-date"), ruler = grid.querySelector(".live-ruler-track");
    if (date) date.textContent = guideDate();
    if (ruler) ruler.innerHTML = rulerMarkup();
    grid.scrollLeft = 0;
  }
  const marker = grid.querySelector(".live-now-wrap");
  if (marker) marker.innerHTML = nowLine(now);
  const rows = new Map([...grid.querySelectorAll<HTMLElement>("[data-row]")].map(row => [row.dataset.row, row]));
  for (const channel of channels) {
    const schedule = displaySchedule(channel);
    if (schedule?.state !== "loaded" || (!shifted && now >= schedule.at && now - schedule.at < SCHEDULE_FRESH_MS &&
        now < (nextChange.get(channel) ?? Infinity))) continue;
    const target = rows.get(channel.stationKey)?.querySelector(".live-track");
    if (target) target.innerHTML = track(channel, now);
  }
}

function paintBrowse(expanded = false): void {
  const details = document.getElementById("live-programme"), results = document.getElementById("live-results");
  const grid = document.querySelector<HTMLElement>("#live-body .live-grid");
  if (!grid || !details || !results) return;
  const active = document.activeElement instanceof HTMLElement ? document.activeElement : null;
  const focused = active && (details.contains(active) || results.contains(active)) ? active.dataset : null;
  const now = Date.now();
  browse.nextUpdate = Infinity;
  const sport = document.querySelector<HTMLElement>('#live-body [data-action="live-sport"]');
  sport?.classList.toggle("selected", browse.sport);
  sport?.setAttribute("aria-pressed", String(browse.sport));
  const agendaLink = document.getElementById("live-agenda-link");
  if (agendaLink) agendaLink.hidden = !browse.sport;
  const clear = document.getElementById("live-clear");
  if (clear) clear.hidden = !finding();
  const hideGrid = finding() || !!browse.selected;
  if (grid.hidden && !hideGrid) revealTimeline(grid, now);
  grid.hidden = hideGrid;
  for (const range of document.querySelectorAll<HTMLElement>("#live-body .live-range")) range.hidden = hideGrid;
  const nav = document.getElementById("live-time-nav");
  if (nav) nav.hidden = grid.hidden;
  details.hidden = !browse.selected;
  results.hidden = !!browse.selected || !finding();
  details.innerHTML = browse.selected ? programmeDetails(browse.selected, now) : "";
  results.innerHTML = results.hidden ? "" : searchResults(now);
  const limit = document.getElementById("live-limit-note");
  if (limit) limit.hidden = !guideCurrent?.corrections?.limited;
  if (expanded) {
    for (const section of results.querySelectorAll("section")) {
      const added = section.querySelectorAll<HTMLElement>("[data-action]")[browse.limit - RESULT_PAGE];
      if (added) { added.focus(); return; }
    }
  }
  if (focused) {
    const region = browse.selected ? details : results;
    const same = [...region.querySelectorAll<HTMLElement>("[data-action]")].find(control =>
      ["action", "key", "start", "index"].every(key => control.dataset[key] === focused[key]));
    (same ?? region.querySelector<HTMLElement>("[data-action]") ?? sport)?.focus();
  }
}

function closeProgramme(): void {
  const selected = browse.selected;
  if (!selected) return;
  browse.selected = undefined;
  paintBrowse();
  restoreProgrammeFocus(selected);
}

function restoreProgrammeFocus(selected: Selection): void {
  const region = finding() ? "#live-results" : ".live-grid";
  const index = selected.anchor ?? selected.index;
  const schedule = displaySchedule(selected.channel);
  const start = selected.anchor !== undefined && schedule?.state === "loaded"
    ? schedule.list[index]?.start : selected.show.start;
  const target = [...document.querySelectorAll<HTMLElement>(region + " [data-start]")].find(control =>
    control.dataset.key === selected.channel.stationKey && Number(control.dataset.start) === start &&
    (!finding() || Number(control.dataset.index) === index));
  const station = !target && !finding() ? [...document.querySelectorAll<HTMLElement>(".live-grid [data-row]")]
    .find(row => row.dataset.row === selected.channel.stationKey) : null;
  (target ?? station?.querySelector<HTMLElement>(".on-air a") ?? station?.querySelector<HTMLElement>(".live-chan-name")
    ?? document.getElementById("live-filter"))?.focus();
}

function clearSearch(): void {
  browse.query = "";
  browse.sport = false;
  browse.selected = undefined;
  browse.limit = RESULT_PAGE;
  const field = document.querySelector<HTMLInputElement>("#live-filter");
  if (field) field.value = "";
  paintBrowse();
  field?.focus();
}

function row(channel: LiveGuideChannel, number: number | undefined, now: number): string {
  const key = escapeHtml(keyOf(channel));
  const art = guideCurrent?.corrections?.artwork(channel) ?? httpUrl(channel.logo);
  return `
    <div class="live-row" role="listitem" data-row="${key}">
      <div class="live-chan">
        ${number === undefined ? "" : `<span class="live-num" aria-label="Channel ${number}">${number}</span>`}
        ${art ? `<img class="live-logo" loading="lazy" referrerpolicy="no-referrer" src="${escapeHtml(art)}" alt="" />` : ""}
        <a class="live-chan-name" href="${escapeHtml(detailHref(channel))}" data-action="live-open" data-key="${key}"
          aria-label="Open live channel ${escapeHtml(stationLabel(channel))}">${escapeHtml(stationLabel(channel))}</a>
        ${favouriteButton(channel, "live-fav-mini")}
      </div>
      <div class="live-track">${track(channel, now)}</div>
    </div>`;
}

function track(channel: LiveGuideChannel, now: number): string {
  const schedule = displaySchedule(channel);
  const open = (label: string) => `<a class="live-cell live-cell-wide" href="${escapeHtml(detailHref(channel))}" data-action="live-open"
    data-key="${escapeHtml(keyOf(channel))}"><span class="live-cell-title">${label}</span></a>`;
  if (schedule?.state === "none" && schedule.limited) return open(guideLimitNote);
  if ((channel.noSchedule && schedule?.state !== "loaded") || schedule?.state === "none") return open(`Watch ${escapeHtml(stationLabel(channel))}`);
  if (!schedule) return open("Loading the schedule");
  const next = schedule.list.find(p => p.end > now);
  nextChange.set(channel, next ? (now < next.start ? next.start : next.end) : Infinity);
  const stale = !next || schedule.failedAt !== undefined || now - schedule.at >= SCHEDULE_FRESH_MS;
  const list = now < schedule.at ? [] : schedule.list.filter(p => !p.repeated && (!followingNow || p.end > (schedule.failedAt ?? schedule.at)));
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
    const range = programmeRange(programme);
    const title = programmeLabel(channel, programme);
    const label = `${stationLabel(channel)}, ${title}, ${range}, ${statusOf(programme, now)}${reminded ? ", reminder set" : ""}. Programme details`;
    const remind = candidate && LiveReminderPolicy.canRemind(programme, now)
      ? `<button class="live-remind${reminded ? " on" : ""}" type="button" data-action="live-remind" data-key="${escapeHtml(keyOf(channel))}"
          data-start="${programme.start}" aria-pressed="${reminded}" aria-label="${escapeHtml(`${reminded ? "Cancel reminder" : "Remind me"}: ${title} at ${time(programme.start)}`)}">${BELL}</button>` : "";
    return `
      <div class="live-cell${onAir ? " on-air" : ""}${programme.estimatedEnd ? " unknown-end" : ""}" style="left:${x.toFixed(3)}%;width:${width.toFixed(3)}%">
        <a href="${escapeHtml(detailHref(channel))}" data-action="live-open" data-key="${escapeHtml(keyOf(channel))}" data-start="${programme.start}" aria-label="${escapeHtml(label)}">
          <span class="live-cell-title">${reminded ? BELL : ""}${escapeHtml(title)}</span>
          <span class="live-cell-time">${escapeHtml(time(programme.start))}${programme.estimatedEnd ? "" : `<span> to ${escapeHtml(time(programme.end))}</span>`}</span>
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
    if (!document.hidden && !finding() && !browse.selected && guideVisible()) requestRow(channel);
  };
  if (!("IntersectionObserver" in window)) return rows.forEach(row => visible(row, true));
  const observer = new IntersectionObserver(entries => {
    if (observer !== rowObserver) return;
    for (const item of entries) visible(item.target as HTMLElement, item.isIntersecting);
  }, { rootMargin: "200px 0px" });
  rowObserver = observer;
  rows.forEach(node => observer.observe(node));
}

// Both the station and its explicitly selected listing use the ordinary limited queue.
// Never follow a second link or expand a search into background reads.
function requestRow(channel: LiveGuideChannel): void {
  if (Date.now() >= (nextChange.get(channel) ?? Infinity)) repaintRow(channel);
  requestSchedule(channel);
  const donor = guideCurrent?.corrections?.donor(channel);
  if (donor) requestSchedule(donor);
}

function requestedByRow(owner: LivePage, channel: LiveGuideChannel): boolean {
  if (visibleRows.has(channel)) return true;
  const corrections = owner.corrections;
  return !!corrections?.targets(channel).some(row => visibleRows.has(row)) && corrections.current();
}

function requestSchedule(channel: LiveGuideChannel): void {
  if (channel.noSchedule || pending.has(channel)) return;
  const previous = schedules.get(channel);
  const now = Date.now();
  if (previous) {
    const failed = previous.state === "none" ? previous.at : previous.failedAt;
    const age = now - (failed ?? previous.at);
    const last = previous.state === "loaded" ? previous.list[previous.list.length - 1].end : 0;
    const exhausted = last > previous.at && last <= now;
    if (age >= 0 && age < (failed === undefined ? SCHEDULE_FRESH_MS : SCHEDULE_RETRY_MS) &&
        (failed !== undefined || !exhausted)) return;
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
    if (!owner || view !== "guide" || channel.noSchedule || finding() || browse.selected ||
        !requestedByRow(owner, channel) || document.hidden || !guideVisible()) {
      pending.delete(channel);
      continue;
    }
    loads += 1;
    const binding = memory().reminderBinding;
    void loadSchedule(channel, owner.bound, owner.locks).then(response => {
      if (owner !== guideCurrent || !owner.current() || channel.noSchedule ||
          (!channels.includes(channel) && !requestedByRow(owner, channel))) return;
      const now = Date.now();
      const prior = schedules.get(channel);
      const upcoming = response && response !== "disabled" && response.list.some(p => p.end > now);
      if (response === "disabled") {
        // A verified opt-out supersedes any retained listing for this visit.
        channel.noSchedule = true;
        schedules.delete(channel);
        nextChange.delete(channel);
      } else if (response && (upcoming || prior?.state !== "loaded" || !prior.list.some(p => p.end > now))) {
        // A historical document can reuse tomorrow's event ID. Never let it move
        // or delete a future reminder, or confer replay authority.
        schedules.set(channel, { state: "loaded", ...response, at: now, attributed: !!upcoming && response.attributed });
        if (upcoming && response.stationVerified && owner.bound && memory().profileId === activeProfileId())
          memory().reconcile(channel, response.list, binding, now);
      } else {
        // The last successful read keeps its original age. A retained row never authorises a restart.
        const keep = prior?.state === "loaded" && prior.at <= now ? prior.list : [];
        schedules.set(channel, prior?.state === "loaded" && keep.length
          ? { ...prior, list: keep, failedAt: now, stationVerified: false, attributed: false }
          : { state: "none", at: now });
      }
      if (guideVisible()) {
        if (owner.calendar) {
          if (checkLineup(owner)) owner.calendar.refresh();
          return;
        }
        if (owner.agenda) {
          if (checkLineup(owner)) owner.agenda.refresh();
          return;
        }
        if (owner.editor) return;
        const mapped = owner.corrections?.targets(channel) ?? [];
        const selected = browse.selected;
        if (selected && (mapped.includes(selected.channel) || (channel.noSchedule && selected.channel === channel))) {
          const updated = displaySchedule(selected.channel);
          if (updated?.state !== "loaded" || updated.list[selected.index] !== selected.show) {
            repaintRow(selected.channel);
            closeProgramme();
          }
        }
        if (browse.populated && (mapped.length || (prior?.state === "loaded") !== (schedules.get(channel)?.state === "loaded")) &&
            refreshListedRows()) return;
        repaintRow(channel);
        for (const target of mapped) repaintRow(target);
        if (finding() || browse.selected?.channel === channel) paintBrowse();
      }
    }).finally(() => {
      pending.delete(channel);
      loads -= 1;
      pump();
    });
  }
}

function attributedSchedule(list: LiveGuideProgramme[], meta: MetaItem) {
  return list.length === meta.videos?.length &&
    meta.videos.every(v => typeof v.id === "string" && !!v.id && typeof v.released === "string" &&
      /^\d{4}-\d\d-\d\dT(?:[01]\d|2[0-3]):[0-5]\d:[0-5]\d(?:\.0+)?(?:Z|[+-]\d\d:\d\d)$/.test(v.released) &&
      new Date(v.released.slice(0, 10)).toISOString().startsWith(v.released.slice(0, 10)));
}

async function loadSchedule(channel: LiveGuideChannel, bound: boolean, locks: LiveLocks): Promise<Listing | "disabled" | undefined> {
  const controller = new AbortController();
  const timer = window.setTimeout(() => controller.abort(), 15_000);
  try {
    const url = metaUrl(channel);
    if (!url) return;
    const response = await fetch(url, { signal: controller.signal, cache: "no-store", headers: { Accept: "application/json" } });
    if (response.redirected || !recordingHeaders(key => response.headers.get(key))) channel.recordingDenied = true;
    if (response.redirected || !stationHeaders(response.headers)) hideStation(channel);
    // A provider can lower its limit without supplying a programme, including on an error.
    observeWallSchedule(channel, response.headers, !response.redirected);
    const text = await readProviderText(response, controller.signal);
    if (!text.trim()) return;
    const strict = readStrictJson(text, 12) !== undefined;
    if (!strict) {
      channel.recordingDenied = true;
      observeWallSchedule(channel, response.headers, false);
    }
    const data = JSON.parse(text) as { meta?: MetaItem };
    const meta = data?.meta;
    if (recordingDenied(data) || (meta && recordingDenied(meta))) channel.recordingDenied = true;
    if (!strict || !stationAllowed(data) || (meta && !stationAllowed(meta))) hideStation(channel);
    observeWallSchedule(channel, response.headers, strict, data, meta);
    if (!response.ok || !meta || ("id" in meta && meta.id !== channel.id) || ("type" in meta && meta.type !== channel.type)) return;
    if (!locks.stationResponse(channel.addonBase)(meta) || !locks.current()) return;
    // Manual slots require this station. Restart also needs an exact event and real boundaries.
    const stationVerified = !response.redirected && response.url === new URL(url).href &&
      !!channel.id && !!channel.type && meta.id === channel.id && meta.type === channel.type;
    const list = programmes(meta.videos, bound && stationVerified ? channel : undefined);
    if (Array.isArray(meta.videos) && meta.videos.some(recordingDenied))
      recordingVetoes.set(channel, recordingVeto(meta.videos, list));
    if (scheduleDisabled(meta)) return stationVerified ? "disabled" : undefined;
    const attributed = stationVerified && attributedSchedule(list, meta);
    if (list.length) return { list, stationVerified, attributed, eventChannel: stationVerified && hasEventTag(meta) };
  } catch {
    return;
  } finally {
    window.clearTimeout(timer);
  }
}

/** A read issued before Listed only was enabled can arrive after the row disappeared. */
function refreshListedRows(): boolean {
  const grid = document.querySelector<HTMLElement>("#live-body .live-grid");
  if (!grid) return false;
  const mounted = [...grid.querySelectorAll<HTMLElement>("[data-row]")];
  const expected = listedGuideChannels().slice(browse.offset, browse.offset + CHANNEL_PAGE);
  if (expected.length === mounted.length && mounted.every((row, i) => row.dataset.row === expected[i].stationKey)) return false;
  paintKeepingFocus();
  return true;
}

function paintKeepingFocus(): void {
  const active = document.activeElement instanceof HTMLElement ? document.activeElement : null;
  const scroll = document.querySelector<HTMLElement>("#live-body .live-grid")?.scrollLeft;
  paint();
  const updated = document.querySelector<HTMLElement>("#live-body .live-grid");
  if (updated && scroll !== undefined) updated.scrollLeft = scroll;
  if (active && !active.isConnected) {
    const same = [...document.querySelectorAll<HTMLElement>("#live-root [data-action]")].find(control =>
      !control.closest("[hidden]") && ["action", "key", "start", "step", "index", "size", "view"].every(key =>
        control.dataset[key] === active.dataset[key]));
    (same ?? document.querySelector<HTMLElement>('[data-action="live-populated"]'))?.focus({ preventScroll: true });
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

// ---- Keyboard and remote channel numbers ---------------------------------------------------------------------------

function handleKey(event: KeyboardEvent): void {
  if (guideCurrent?.closeWall || document.getElementById("live-recordings")) return;
  // Some remotes report the platform Back code and Escape on the same keydown.
  if (event.key === "Escape" && event.defaultPrevented) return;
  // Native buttons also repeat on desktop. A redraw may have moved focus to
  // another action, or Back may already have returned to a previous search.
  if (event.repeat && !event.isComposing && (event.key === "Escape" ||
      (event.key === "Enter" && (event.target as HTMLElement | null)?.dataset?.action?.startsWith("live-"))) && guideVisible()) {
    event.preventDefault();
    event.stopImmediatePropagation();
    return;
  }
  if (guideCurrent?.calendar && guideVisible()) {
    if (event.key === "Escape" && !event.isComposing) {
      event.preventDefault();
      event.stopImmediatePropagation();
      if (!event.repeat) document.querySelector<HTMLElement>('#release-calendar [data-cal="close"]')?.click();
    }
    return;
  }
  if ((guideCurrent?.editor || guideCurrent?.agenda) && guideVisible()) {
    if (event.key === "Escape" && !event.isComposing) {
      event.preventDefault();
      event.stopImmediatePropagation();
      if (!event.repeat) document.getElementById("live-clear")?.click();
    }
    return;
  }
  if (!guideVisible() || event.ctrlKey || event.metaKey || event.altKey || event.isComposing) return;
  const target = event.target as HTMLElement | null;
  if (event.key === "Escape" && !event.isComposing && (browse.selected || finding()) && !entry.digits && missing === null) {
    event.preventDefault();
    event.stopImmediatePropagation();
    if (browse.selected) closeProgramme(); else clearSearch();
    return;
  }
  if (target && (target.isContentEditable || /^(INPUT|TEXTAREA|SELECT)$/.test(target.tagName))) return;
  const code = event.keyCode;
  const legacy = (!event.key || event.key === "Unidentified") && !event.shiftKey;
  const digit = /^[0-9]$/.test(event.key) ? Number(event.key) : legacy && code >= 48 && code <= 57 ? code - 48 :
    legacy && code >= 96 && code <= 105 ? code - 96 : undefined;
  if (digit !== undefined) {
    event.preventDefault();
    if (event.repeat || !guideCurrent || !checkLineup(guideCurrent)) return;
    missing = null;
    const step = LiveNumberEntry.type(entry, digit, Date.now(), channels.length, numbers.prefixes);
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

function numberedStation(number: number): LiveGuideChannel | undefined {
  const station = numbers.byNumber.get(number);
  if (view === "guide" && station && !listedGuideChannels().includes(station)) return;
  return station;
}

function commitNumber(): void {
  if (!guideVisible() || !guideCurrent || guideCurrent.editor || guideCurrent.agenda || !checkLineup(guideCurrent)) return clearNumber();
  window.clearTimeout(numberTimer);
  const number = LiveNumberEntry.number(entry);
  entry = LiveNumberEntry.empty;
  if (number === null) return paintNumber();
  const channel = numberedStation(number);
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
  const preview = typed !== null ? numberedStation(typed) : null;
  const caption = missing !== null ? `No channel ${missing}` : preview ? stationLabel(preview) : "Channel number";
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
  const page = guideCurrent;
  const reminder = page?.current() && memory().profileId === activeProfileId()
    ? memory().dueReminders(now).find(row => !page.filtering || page.visibleKeys.has(row.channelKey)) : undefined;
  const started = !!reminder && reminder.start <= now;
  // Watch shows only while the channel is listed: its catalog may still be loading, or its add-on was removed.
  const station = reminder && LiveLibraryPolicy.channels([reminder.channelKey], channels)[0];
  const listed = !!station;
  const shown = reminder ? `${bannerID(reminder)}:${started}:${listed}:${station?.name ?? ""}` : "";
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
        <span class="live-banner-title">${escapeHtml(displayEvent(reminder.title))}</span>
        <span class="muted small">${escapeHtml(`${station ? stationLabel(station) : "Live channel"} at ${time(reminder.start)}`)}</span>
        ${listed ? "" : `<span class="muted small">This channel is not available right now</span>`}
      </div>
      ${listed ? `<button class="btn-primary" type="button" data-action="live-watch" data-id="${id}">${icon("play")}Watch</button>` : ""}
      <button class="chip${listed ? "" : " selected"}" type="button" data-action="live-dismiss" data-id="${id}">Dismiss</button>
    </div>`;
}

/** Reuse the current, lock-filtered lineup. The calendar neither starts nor
 * renews guide requests, and opening a station uses the ordinary Detail flow. */
function openReleaseGuide(page: LivePage) {
  const body = document.getElementById("live-body");
  const account = sessionOwner().session?.account.id;
  const profile = page.bound && sourcePreferenceProfile(account);
  const viewer = hiddenRecommendations();
  const live = memory(), lineup = channels;
  if (!body || !profile || page.reading || !viewer || viewer.id !== profile.id || viewer.binding !== profile.binding) return;
  const current = () => page === guideCurrent && lineup === channels && guideVisible() && sameLineup(page) &&
    live === memory() && live.profileId === profile.id && viewer.current() &&
    (!page.corrections?.editable || page.corrections.current()) && (!page.alternatives?.editable || page.alternatives.current());
  if (!current()) return;
  const choices = new AgendaMemory(localStorage, { ...profile, account }, current, viewer.owner);
  const sources = new Map(page.playlists.map((playlist, i) => [playlist.channels[0]?.addonBase, { playlist, index: i + 1 }]));
  const stations = (view === "guide" ? guideChannels() : channels).flatMap(channel => {
    const source = sources.get(channel.addonBase);
    if (!source?.playlist.lineup.readable || !linearStation(channel.type) || channel.ambiguousStation ||
        !stationText(channel.id) || !stationText(channel.name)) return [];
    const installed = stationInstallation(page, channel);
    const key = canonicalJSONHashSync([source.playlist.lineup.sourceDigest, channel.stationKey], "release-channel-v1");
    return [{ key, channel, label: stationLabel(channel) + " · Source " + source.index, open: () => openChannel(channel),
      listing() {
        if (channel.noSchedule || !page.visibleKeys.has(channel.stationKey) || !stationAllowed(channel) ||
            !installed() || !source.playlist.supports(channel) ||
            !page.sources.every(row => row.addonBase !== channel.addonBase || row.permitsPanel(channel))) return;
        const original = schedules.get(channel);
        return original && displaySchedule(channel) === original ? original : undefined;
      },
    }];
  });
  const guide = releaseGuide(current, stations, live, choices, SCHEDULE_FRESH_MS);
  if (!current()) return;
  clearNumber();
  forgetRows();
  bannerShown = "";
  for (const id of ["live-bar", "live-more-wrap", "live-banner"]) {
    const node = document.getElementById(id);
    if (node) node.innerHTML = "";
  }
  body.innerHTML = calendarPanel;
  const close = () => {
    page.calendar?.dispose();
    page.calendar = undefined;
    if (!current()) return retireListing();
    paint();
    paintMore(page);
    document.querySelector<HTMLElement>('[data-action="live-calendar"]')?.focus();
  };
  page.calendar = showReleaseCalendar(body.querySelector<HTMLElement>("#release-calendar")!,
    page.installations.map(row => row.addon), close, guide);
}

/** The agenda receives the same projected station instances as the visible guide.
 * A correction can point to a channel with no schedule, never a hidden installation. */
function openAgenda(page: LivePage, opener: HTMLElement): void {
  const body = document.getElementById("live-body");
  const account = sessionOwner().session?.account.id;
  const profile = page.bound && sourcePreferenceProfile(account);
  const current = () => page === guideCurrent && sameLineup(page) && memory().profileId === activeProfileId();
  if (!body || !profile || profile.id !== memory().profileId || page.reading || !current()) return;
  const sources = new Map(page.playlists.map((p, i) => [p.channels[0]?.addonBase, { ...p, number: i + 1 }]));
  const stations: AgendaStation[] = [];
  for (const channel of view === "guide" ? guideChannels() : channels) {
    const source = sources.get(channel.addonBase);
    if (!source?.lineup.readable || channel.ambiguousStation || !isLiveType(channel.type) || !channel.id.trim() ||
        channel.id.trim() !== channel.id || /[\uD800-\uDFFF]|:\/\/|(?:token|api[_-]?key|password)=/iu.test(channel.id)) continue;
    const number = numbers.byKey.get(channel.stationKey);
    const position = number ? "Channel " + number : "Position " + (stations.length + 1);
    const name = displayEvent(channel.name, "") || position;
    stations.push({
      channel,
      key: canonicalJSONHashSync([source.lineup.sourceDigest, channel.stationKey], "agenda-station-v1"),
      label: name + (name === position ? "" : " · " + position) + " · Source " + source.number,
      playable: () => !channel.noSchedule && source.supports(channel),
      listing() {
        const schedule = schedules.get(channel);
        return schedule?.state === "loaded" ? schedule : undefined;
      },
    });
  }
  // A visible guide alone cannot authorise private follows or channel corrections.
  const viewer = hiddenRecommendations();
  const settings = new AgendaMemory(localStorage, { ...profile, account }, () => current() &&
    viewer?.id === profile.id && viewer.binding === profile.binding && viewer.current(), viewer?.owner);
  if (!current()) return;
  page.agendaFromSport = body.contains(opener);
  clearNumber();
  forgetRows();
  bannerShown = "";
  for (const id of ["live-bar", "live-more-wrap", "live-banner"]) {
    const node = document.getElementById(id);
    if (node) node.innerHTML = "";
  }
  page.agenda = new LiveAgenda(body, stations, settings, SCHEDULE_FRESH_MS);
}

function handleAgenda(page: LivePage, node: HTMLElement): void {
  const result = page.agenda?.handle(node);
  if (!result || !checkLineup(page)) return;
  if (typeof result !== "string") {
    if (page.bound && !result.noSchedule && page.visibleKeys.has(result.stationKey) && memory().profileId === activeProfileId() &&
        (!page.alternatives?.editable || page.alternatives.current())) openChannel(result);
    return;
  }
  page.agenda = undefined;
  if (result === "guide") {
    view = "guide";
    browse.query = "";
    browse.sport = false;
    browse.selected = undefined;
    followingNow = true;
    guideSpan = guideWindow(Date.now(), GUIDE_HOURS);
  }
  paint();
  paintMore(page);
  const opener = result === "guide" ? "#live-filter" : page.agendaFromSport ? "#live-agenda-link" : '#live-bar [data-action="live-agenda"]';
  document.querySelector<HTMLElement>(opener)?.focus();
}

function stationLabel(channel: LiveGuideChannel): string {
  const schedule = schedules.get(channel);
  if (!channel.eventChannel && !(schedule?.state === "loaded" && schedule.eventChannel)) return displayText(channel.name) || "Live channel";
  const number = numbers.byKey.get(channel.stationKey);
  return displayEvent(channel.name, number ? "Event channel " + number : "Event channel");
}

function programmeLabel(channel: LiveGuideChannel, show: LiveGuideProgramme, text = show.title,
    schedule = displaySchedule(channel)): string {
  return (show.event ?? (channel.eventChannel || (schedule?.state === "loaded" && schedule.eventChannel))) ? displayEvent(text) : displayText(text);
}

function openGuideEditor(page: LivePage): void {
  const body = document.getElementById("live-body"), store = page.corrections;
  if (!body || page.reading || sourceEditsLocked(page) || !store?.current() || !store.stations.size || !guideVisible()) return;
  clearNumber();
  forgetRows();
  bannerShown = "";
  for (const id of ["live-bar", "live-more-wrap", "live-banner"]) {
    const node = document.getElementById(id);
    if (node) node.innerHTML = "";
  }
  const editor: GuideEditor = new GuideEditor(body, store, () =>
    guideVisible() && guideCurrent === page && page.editor === editor);
  page.editor = editor;
}

// ---- Clicks -----------------------------------------------------------------------------------------------------------

function selectGroup(page: LivePage, key: string): void {
  if (key && !page.groups.some(group => group.key === key)) return;
  page.group = key;
  const saved = page.choices?.save({ last: key });
  browse.offset = 0;
  browse.selected = undefined;
  browse.limit = RESULT_PAGE;
  returnToLive(page);
  const note = document.getElementById("live-lineup-note");
  if (note && !saved) note.textContent = "Group shown for this visit. Could not remember it on this device.";
}

function handleClick(event: MouseEvent): void {
  const node = (event.target as HTMLElement | null)?.closest<HTMLElement>("[data-action^='live-']");
  if (!node) return;
  const page = guideCurrent;
  if (page?.calendar) return;
  if (page?.agenda) return handleAgenda(page, node);
  if (page?.editor) {
    const guide = page.editor instanceof GuideEditor;
    const result = page.editor.handle(node);
    if (result && page.editor instanceof GroupPicker && page.editor.selected !== undefined) return selectGroup(page, page.editor.selected);
    if (result) returnToLive(page, false, guide && result === "saved");
    else if (!page.current()) retireListing();
    if ((result === "transferred" || result === "saved" || result === "locks-saved") && page === guideCurrent && page.current()) {
      const message = document.getElementById("live-lineup-note");
      if (message) message.textContent = result === "transferred" ? "Live favourites and groups merged on this device." :
        result === "locks-saved" ? "Channel locks saved on this device." : guide ? "TV guide saved on this device." : "Channel backups saved on this device.";
    }
    return;
  }
  const live = memory();
  switch (node.dataset.action) {
    case "live-history":
    case "live-history-clear": {
      const history = page?.history;
      const enabled = history?.enabled();
      const clear = node.dataset.action === "live-history-clear";
      if (!history || enabled === undefined || document.hidden || !node.isConnected ||
          (clear ? !enabled : String(enabled) !== node.getAttribute("aria-pressed"))) return;
      const changed = history.reset(clear || !enabled, () => live.clearRecents());
      paint();
      const note = document.getElementById("live-lineup-note");
      if (note) note.textContent = !changed ? "Couldn’t change channel history on this device." :
        clear ? "Recent channels and playback choices cleared." : enabled ? "Channel history cleared and turned off." : "Channel history on.";
      document.querySelector<HTMLElement>('[data-action="live-history"]')?.focus();
      return;
    }
    case "live-multiview": {
      if (!page?.bound || page.reading || page.closeWall || document.hidden || !node.isConnected) return;
      const lineup = channels;
      const current = () => page === guideCurrent && channels === lineup && guideVisible() && sameLineup(page) &&
        !page.editor && !page.reading && live.profileId === activeProfileId();
      const installed = new Set(page.playlists.filter(p => p.lineup.editable).map(p => p.channels[0]?.addonBase).filter((s): s is string => !!s));
      const stations = wallStations(view === "guide" ? guideChannels() : channels, page.sources.map(s => s.wall), installed, numbers.byKey,
        channel => current() && page.visibleKeys.has(channel.stationKey) && lineup.includes(channel) && stationInstallation(page, channel)());
      if (!current()) return;
      clearNumber();
      page.closeWall = openMultiview(node, stations, current, () => { page.closeWall = undefined; });
      return;
    }
    case "live-vod":
    case "live-provider-info":
    case "live-transfer": {
      const body = document.getElementById("live-body");
      if (!page?.bound || page.reading || !body || !node.isConnected || document.hidden) return;
      const current = () => page === guideCurrent && sameLineup(page) && live.profileId === activeProfileId();
      const action = node.dataset.action;
      const refs = action === "live-vod" ? onDemandRefs(page.providers, page.installed) : [];
      const info = action === "live-provider-info" ? infoRows(page) : [];
      const editable = () => current() && !document.hidden && guideVisible() && !sourceEditsLocked(page) &&
        !!page.choices?.current();
      let transfer;
      if (action === "live-transfer" && editable()) {
        const visibility = stationVisibility(page);
        const installed = new Map(page.installations.filter(source => source.current())
          .map(source => [source.addon.transportUrl, source]));
        const visible = page.visible.filter(row => installed.has(row.addonBase) && visibility.get(row.addonBase)?.(row));
        const grants = [...installed.values()].map(source => ({ source, stamp: JSON.stringify(source.addon) }));
        transfer = liveTransfer(page.playlists, visible, live, () => editable() &&
          grants.every(({ source, stamp }) => source.current() && JSON.stringify(source.addon) === stamp),
          rows => page.choices!.arrange(rows));
      }
      if (!refs.length && !info.length && !transfer) {
        const message = document.getElementById("live-lineup-note");
        if (message) message.textContent = "Settings or sources changed. Reopen Live to try again.";
        return;
      }
      clearNumber();
      forgetRows();
      bannerShown = "";
      for (const id of ["live-bar", "live-more-wrap", "live-banner"]) {
        const node = document.getElementById(id);
        if (node) node.innerHTML = "";
      }
      if (transfer) {
        const editor: TransferEditor = new TransferEditor(body, transfer, () => page.editor === editor && editable());
        page.editor = editor;
      } else if (info.length) page.editor = new ProviderInfo(body, info);
      else {
        const catalogue = onDemandCatalogue(refs, page.providers, page.reports, stationVisibility(page));
        const browser: OnDemandBrowser = new OnDemandBrowser(body, catalogue, () => page.editor === browser && current(),
          !sourceEditsLocked(page) && refs.every(ref => !page.locks.protects(ref.addon.transportUrl)));
        page.editor = browser;
        void browser.load();
      }
      return;
    }
    case "live-guide-edit":
      if (page) openGuideEditor(page);
      return;
    case "live-populated":
      browse.populated = !browse.populated;
      browse.selected = undefined;
      browse.offset = 0;
      clearNumber();
      paint();
      document.querySelector<HTMLElement>('[data-action="live-populated"]')?.focus();
      return;
    case "live-calendar":
      if (page && node.isConnected && !document.hidden) openReleaseGuide(page);
      return;
    case "live-agenda":
      if (page) openAgenda(page, node);
      return;
    case "live-groups":
    case "live-locks":
    case "live-alternatives":
    case "live-organise": {
      const body = document.getElementById("live-body");
      const options = page?.playlists.filter(playlist => playlist.lineup.editable);
      const locking = node.dataset.action === "live-locks";
      if (!page || page.reading || !options || !body ||
          (locking ? !page.lockPlaylists.length : sourceEditsLocked(page) || !options.length)) return;
      const backups = node.dataset.action === "live-alternatives" ? page.alternatives : undefined;
      if (backups && !backups.current()) return returnToLive(page, true);
      clearNumber();
      forgetRows();
      bannerShown = "";
      for (const id of ["live-bar", "live-more-wrap", "live-banner"]) {
        const node = document.getElementById(id);
        if (node) node.innerHTML = "";
      }
      page.editor = locking ? new LiveLockEditor(body, page.lockPlaylists) : node.dataset.action === "live-groups" && page.choices ?
        new GroupPicker(body, page.groups, page.choices, LiveLibraryPolicy.channels(live.favourites, page.visible), live.favourites, page.group) :
        backups ? new AlternativeEditor(body, backups) : new LiveEditor(body, options, page.locks.visible(page.all, page.sources.filter(s => !s.cursor.done).map(s => s.addonBase)));
      return;
    }
    case "live-schedule-recording":
    case "live-recordings": {
      if (!page?.bound || page.reading || !guideVisible() || !sameLineup(page)) return;
      const selected = node.dataset.action === "live-schedule-recording" ? browse.selected : undefined;
      const lineup = channels;
      const valid = () => page === guideCurrent && lineup === channels && guideVisible() && sameLineup(page) && !page.editor && !page.agenda;
      const eligible = () => !!selected && selected === browse.selected && !selected.show.estimatedEnd && !selected.show.recordingDenied &&
        selected.show.end > Date.now() && !!selected.show.occurrence && !!freshSelection(selected, Date.now())?.attributed &&
        recordingChannel(page, selected.channel);
      if (node.dataset.action === "live-schedule-recording" && !eligible()) return paintBrowse();
      clearNumber();
      const visible = new Map(channels.filter(channel => recordingChannel(page, channel))
        .map(channel => [recordingKey(page, channel), channel]));
      showRecordings(node, valid, (key, start, end) => {
        const channel = visible.get(key);
        if (!channel || !recordingChannel(page, channel) ||
            (start !== undefined && recordingVetoes.get(channel)?.(start, end))) return;
        return stationLabel(channel);
      }, selected && { show: recordingShow(recordingKey(page, selected.channel), selected.show), current: eligible });
      return;
    }
    case "live-size": {
      const size = GUIDE_SIZES.find(value => value === node.dataset.size);
      if (size) setSize(size);
      return;
    }
    case "live-sport":
      browse.sport = !browse.sport;
      browse.selected = undefined;
      browse.limit = RESULT_PAGE;
      clearNumber();
      paintBrowse();
      return;
    case "live-results-more":
      browse.limit += RESULT_PAGE;
      paintBrowse(true);
      return;
    case "live-clear":
      clearSearch();
      return;
    case "live-open":
    case "live-show": {
      if (!node.dataset.start) return;
      event.preventDefault();
      const channel = channels.find(c => c.stationKey === node.dataset.key);
      const schedule = channel && displaySchedule(channel);
      if (!channel || schedule?.state !== "loaded") return;
      const start = Number(node.dataset.start);
      const index = node.dataset.index === undefined ? schedule.list.findIndex(p => p.start === start) : Number(node.dataset.index);
      const show = schedule.list[index];
      if (!show || show.start !== start) return;
      clearNumber();
      browse.selected = { show, channel, index };
      paintBrowse();
      document.querySelector<HTMLElement>('#live-programme [data-action="live-close"]')?.focus();
      return;
    }
    case "live-slot-prev":
    case "live-slot-next": {
      const selected = browse.selected;
      if (!selected) return;
      const slots = concurrentListings(selected);
      const index = slots[slots.indexOf(selected.index) + (node.dataset.action === "live-slot-next" ? 1 : -1)];
      const schedule = displaySchedule(selected.channel);
      if (schedule?.state !== "loaded" || !schedule.list[index]) return;
      browse.selected = { ...selected, show: schedule.list[index], index, anchor: selected.anchor ?? selected.index };
      paintBrowse();
      (document.querySelector<HTMLElement>(`#live-programme [data-action="${node.dataset.action}"]:not([disabled])`) ??
        document.querySelector<HTMLElement>('#live-programme [data-action="live-close"]'))?.focus();
      return;
    }
    case "live-channel": {
      const now = Date.now();
      if (!browse.selected || browse.selected.show.estimatedEnd || !freshSelection(browse.selected, now) || !isOn(browse.selected.show, now) ||
          node.getAttribute("href") !== detailHref(browse.selected.channel)) {
        event.preventDefault();
        paintBrowse();
      }
      return;
    }
    case "live-close":
      closeProgramme();
      return;
    case "live-more":
      void moreChannels(node);
      return;
    case "live-view":
      view = node.dataset.view === "guide" ? "guide" : "channels";
      browse.offset = 0;
      browse.query = "";
      browse.sport = false;
      browse.selected = undefined;
      if (view === "guide") {
        followingNow = true;
        guideSpan = guideWindow(Date.now(), GUIDE_HOURS);
      }
      clearNumber();
      paint();
      document.querySelector<HTMLElement>(`#live-bar [data-view="${view}"]`)?.focus();
      return;
    case "live-range-prev":
    case "live-range-next": {
      const offset = browse.offset + (node.dataset.action === "live-range-next" ? CHANNEL_PAGE : -CHANNEL_PAGE);
      if (offset < 0 || offset >= (view === "guide" ? listedGuideChannels() : channels).length) return;
      browse.offset = offset;
      clearNumber();
      paint();
      document.querySelector<HTMLElement>(view === "guide" ? ".live-chan-name" : '[aria-labelledby="live-all"] .live-card a')?.focus();
      return;
    }
    case "live-page": {
      const step = Number(node.dataset.step);
      if (finding() || browse.selected) clearSearch();
      followingNow = !step;
      guideSpan = step ? shiftedWindow(guideSpan, step) : guideWindow(Date.now(), GUIDE_HOURS);
      paint();
      document.querySelector<HTMLElement>(`#live-body [data-step="${step}"]`)?.focus();
      return;
    }
    case "live-favs-only":
      favouritesOnly = !favouritesOnly;
      browse.offset = 0;
      browse.selected = undefined;
      paint();
      document.querySelector<HTMLElement>('#live-body [data-action="live-favs-only"]')?.focus();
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
      const schedule = channel ? displaySchedule(channel) : undefined;
      const now = Date.now();
      if (!channel || schedule?.state !== "loaded" || !schedule.stationVerified || schedule.failedAt !== undefined ||
          now < schedule.at || now - schedule.at >= SCHEDULE_FRESH_MS || live.profileId !== activeProfileId()) return;
      const programme = schedule.list.find((p) => p.start === Number(node.dataset.start));
      if (!programme || !LiveReminderPolicy.canRemind(programme, now)) return;
      if (node.closest("#live-programme") && (!browse.selected || !freshSelection(browse.selected, now) ||
          browse.selected.show !== programme || browse.selected.channel !== channel)) return;
      const candidate = LiveReminderPolicy.forProgramme(channel, programme, live.reminders);
      if (!candidate || (LiveReminderPolicy.slot(candidate, live.reminders) === "set") !== (node.getAttribute("aria-pressed") === "true")) return;
      live.toggleReminder(candidate);
      if (node.closest("#live-programme")) document.querySelector<HTMLElement>('#live-programme [data-action="live-remind"]')?.focus();
      else refocus(node);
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
  (target ?? document.querySelector<HTMLElement>('#live-body [data-action="live-favs-only"]'))?.focus();
}

function openChannel(channel: LiveGuideChannel): void {
  location.hash = detailHref(channel);
}

function detailHref(channel: LiveGuideChannel): string {
  return hashFor({ name: "detail", type: channel.type, id: channel.id,
    station: guideCurrent?.bound || !channel.legacyKey ? channel.stationKey : undefined });
}

function time(ms: number): string {
  // During a clock change the same local hour can occur twice.
  const offset = new Date(ms - 7200000).getTimezoneOffset() !== new Date(ms + 7200000).getTimezoneOffset();
  return new Date(ms).toLocaleTimeString([], { hour: "numeric", minute: "2-digit", ...(offset ? { timeZoneName: "short" } : {}) });
}

const BELL = `<svg class="ico" viewBox="0 0 24 24" xmlns="http://www.w3.org/2000/svg" aria-hidden="true" focusable="false"><path fill="currentColor" d="M12 3a6 6 0 0 0-6 6v3.6L4.3 15.4A1 1 0 0 0 5.2 17h13.6a1 1 0 0 0 .9-1.6L18 12.6V9a6 6 0 0 0-6-6zm-2.4 15.5a2.5 2.5 0 0 0 4.8 0z"/></svg>`;

function skeleton(): string {
  return Array.from({ length: 12 })
    .map(() => `<div class="poster poster-skeleton" aria-hidden="true"><div class="poster-art"></div></div>`)
    .join("");
}

