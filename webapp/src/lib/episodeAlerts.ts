import { isDesktop } from "./desktop";
import { canonicalJSONHashSync, newProfileEditEventID } from "./nativeProfileEvents";
import { episodeHasAired, isSchedule } from "./series";
import type { MetaItem, Video } from "./types";
import { installedUrls, nativeWatchlistItems, savedPosterItems } from "./store";
import { liveLocks, LIVE_LOCKS_KEY } from "./liveLocks";
import { onSessionAuthority, sessionOwner } from "./vault";
import { recommendationViewerAllowed } from "./homeLayout";
import { localRecommendationSlot } from "./profiles";
import { viewerLocal, viewerStorageChanged } from "./viewerLocal";

// No catalogue scans or push subscriptions. Keep just the selected series' opaque keys,
// numbered episode slots and precise instants from Details. Never persist names or artwork.
type Slot = { number: string; at: number };
type Series = { key: string; pending: Slot[]; seen: string[] };
type Preferences = { revision: number; enabled: boolean; cap: number; quiet: boolean; from: number; until: number };
export type ReleaseSlot = { key: string; title: string; installation: string; when: number | string };
type Schedule = Preferences & { day: number; sent: number; series: Series[]; calendar?: ReleaseSlot[]; qualityGrant?: string };
const defaults: Schedule = { revision: 0, enabled: false, cap: 0, quiet: false, from: 22, until: 7, day: 0, sent: 0, series: [] };
const prefix = "vortx.web.episode-alerts.";
const grace = 5 * 60_000;
export const ALERT_CAPS = [1, 3, 5, 0];
const hour = (n: number) => Number.isInteger(n) && n >= 0 && n < 24;
const numbered = (n: string) => typeof n === "string" && /^[1-9]\d{0,6}:[1-9]\d{0,6}$/.test(n);

function validSeries(row: Series): boolean {
  if (typeof row.key !== "string" || !/^[0-9a-f]{64}$/.test(row.key) ||
      !Array.isArray(row.seen) || !row.seen.every(numbered) || !Array.isArray(row.pending)) return false;
  const seen = new Set(row.seen);
  return row.pending.every(slot => numbered(slot.number) && Number.isSafeInteger(slot.at) && slot.at > 0 &&
    slot.at <= 253402300799999 && !seen.has(slot.number));
}

// An all-day release has no supplied instant. Only the reminder is timed, at
// 09:00 in the viewer's current zone, even after a clock or time zone change.
export function reminderTime(when: ReleaseSlot["when"]) {
  return typeof when === "number" ? when : Date.parse(when + "T09:00:00");
}
const digest = (value: unknown) => typeof value === "string" && /^[a-f0-9]{64}$/.test(value);
function validRelease(row: ReleaseSlot) {
  return digest(row.key) && digest(row.title) && digest(row.installation) && (typeof row.when === "string"
    ? /^\d{4}-\d\d-\d\d$/.test(row.when) && episodeHasAired({ id: "", released: row.when }, Infinity)
    : Number.isSafeInteger(row.when) && row.when > 0 && row.when <= 253402300799999);
}

function decode(raw: string | null): Schedule {
  if (!raw || raw.length > 1_000_000) return defaults;
  try {
    const s: Schedule = JSON.parse(raw);
    if (Number.isSafeInteger(s.revision) && s.revision > 0 && typeof s.enabled === "boolean" &&
        ALERT_CAPS.includes(s.cap) && typeof s.quiet === "boolean" &&
        hour(s.from) && hour(s.until) && s.from !== s.until && Number.isSafeInteger(s.day) && s.day >= 0 &&
        Number.isSafeInteger(s.sent) && s.sent >= 0 && Array.isArray(s.series) && (s.enabled || !s.series.length) &&
        s.series.every(validSeries) &&
        (s.qualityGrant === undefined || (typeof s.qualityGrant === "string" &&
          /^[a-f0-9]{8}-[a-f0-9]{4}-4[a-f0-9]{3}-[89ab][a-f0-9]{3}-[a-f0-9]{12}$/i.test(s.qualityGrant))) &&
        (s.calendar === undefined || (s.enabled && Array.isArray(s.calendar) && s.calendar.length <= 256 &&
          s.calendar.every(validRelease) && new Set(s.calendar.map(row => row.key)).size === s.calendar.length))) return s;
  } catch { /* Invalid records never enable alerts. An explicit new opt-in replaces the damaged record. */ }
  return defaults;
}

function ownerTag() {
  // A reset can retain the account ID. Scope the queue to its data generation even on a cold start.
  const { session } = sessionOwner();
  return canonicalJSONHashSync(session ? [session.account.id, Array.from(session.dataKey)] : null, "episode-alert-owner-v1");
}

// A storage failure must not allow the old date to fire in this tab. Keep the
// veto scoped to the exact viewer and slot until a clean schedule is persisted.
const retired = new Map<string, Set<string>>();
const slotVersion = (slot: ReleaseSlot) => slot.key + ":" + slot.when;
let reschedule: (() => void) | undefined;
function record() {
  try {
    const viewer = viewerLocal("episode-alerts");
    if (!viewer) return null;
    const key = viewer.key + "." + ownerTag();
    const raw = localStorage.getItem(key);
    if (!viewer.current()) return null;
    const value = decode(raw);
    const blocked = retired.get(key);
    if (blocked && value.calendar) value.calendar = value.calendar.filter(slot => !blocked.has(slotVersion(slot)));
    return {
      viewer, key, value,
      save(next: Schedule, refresh = true) {
        try {
          const denied = retired.get(key);
          if (denied && next.calendar?.some(slot => denied.has(slotVersion(slot)))) return false;
          const text = JSON.stringify(next);
          if (text.length > 1_000_000 || !viewer.current() || localStorage.getItem(key) !== raw || !viewer.current()) return false;
          if (raw !== text) localStorage.setItem(key, text);
          if (!viewer.current() || localStorage.getItem(key) !== text || !viewer.current()) return false;
          if (denied === retired.get(key)) retired.delete(key);
          if (refresh && raw !== text) reschedule?.();
          return true;
        } catch { return false; }
      },
    };
  } catch { return null; }
}

function browser() {
  try {
    if (document.documentElement.classList.contains("tv") || isDesktop()) return;
    const api = window.Notification;
    if (api?.permission !== "denied") return api;
  } catch { /* In-app only. */ }
}

export function episodeAlertSettings() {
  const original = record();
  if (!original) return null;
  const { viewer, value } = original;
  return {
    viewer, value, browser: !!browser(),
    edit(action: string, choice?: string) {
      if (!viewer.current()) return false;
      const latest = record();
      if (!latest || latest.key !== original.key || !viewer.current()) return false;
      const next = { ...latest.value, revision: latest.value.revision + 1 };
      // A timer can have consumed slots since paint. Merge only the visible preferences.
      if (value.revision !== latest.value.revision || value.enabled !== next.enabled || value.cap !== next.cap ||
          value.quiet !== next.quiet || value.from !== next.from || value.until !== next.until) return false;
      if (action === "toggle-alerts") {
        next.enabled = !next.enabled;
        if (!next.enabled) { next.series = []; delete next.calendar; }
      } else if (!next.enabled) return false;
      else if (action === "alert-cap" && ALERT_CAPS.some(n => String(n) === choice)) next.cap = Number(choice);
      else if (action === "alert-quiet") next.quiet = !next.quiet;
      else if ((action === "alert-from" || action === "alert-until") && next.quiet && (choice === "1" || choice === "-1")) {
        const field = action === "alert-from" ? "from" : "until";
        do { next[field] = (next[field] + Number(choice) + 24) % 24; } while (next.from === next.until);
      } else return false;
      // Do not give a pending quiet or capped slot another chance under a new policy.
      const now = Date.now();
      if (next.enabled && value.enabled) {
        const spent = consume(latest.value, now, now).next;
        next.series = spent.series;
        next.calendar = spent.calendar;
      }
      if (!latest.save(next)) return false;
      // The sole permission request follows an explicit press on this profile's master switch.
      if (!value.enabled && next.enabled && viewer.current()) {
        try {
          const notifications = browser();
          if (notifications?.permission === "default") void notifications.requestPermission()?.catch(() => {});
        } catch { /* The in-app notice still works. */ }
      }
      return true;
    },
  };
}

export const releaseTitle = (item: Pick<MetaItem, "type" | "id">) =>
  canonicalJSONHashSync([item.type, item.id], "release-title-v1");
export const releaseInstallation = (transport: string) =>
  canonicalJSONHashSync(transport.trim().replace(/^stremio:\/\//i, "https://"), "release-install-v1");

function admitted(id: string) {
  try { return localRecommendationSlot(id) !== null && recommendationViewerAllowed(id); } catch { return false; }
}

// An installation or saved title can disappear without the calendar being open.
function retained(rows: ReleaseSlot[]) {
  if (!rows.length) return rows;
  const viewer = viewerLocal("episode-alerts");
  if (!viewer || !admitted(viewer.id)) return [];
  const locks = liveLocks();
  if (!locks.available) return [];
  const saved = [...savedPosterItems(sessionOwner().session?.account.id), ...nativeWatchlistItems()];
  const titles = new Set(saved.filter(locks.allowsTitle).map(releaseTitle));
  const sources = new Set(installedUrls("search").map(releaseInstallation));
  return locks.current() && viewer.current() && admitted(viewer.id) ? rows.filter(r => titles.has(r.title) && sources.has(r.installation)) : [];
}

// Refused storage must not keep granting fresh observations in this tab.
const withdrawn = new Set<string>();

/** Share the private viewer record and daily budget. Neither calendar control
 * enables the master switch or asks for system notification permission. */
export function calendarPreferences() {
  const entry = record();
  if (!entry || !admitted(entry.viewer.id)) return;
  const current = () => entry.viewer.current() && admitted(entry.viewer.id);
  const { value } = entry;
  const queue = value.calendar ?? [];
  const quality = value.qualityGrant && !withdrawn.has(value.qualityGrant) ? value.qualityGrant : undefined;
  return {
    enabled: value.enabled, quality, key: entry.key, current,
    selected: (key: string) => current() && queue.some(r => r.key === key),
    toggleQuality() {
      try {
        if (!current()) return false;
        const saved = entry.save({ ...value, revision: value.revision + 1,
          qualityGrant: quality ? undefined : newProfileEditEventID() });
        if (!saved && quality) withdrawn.add(quality);
        if (saved && value.qualityGrant) withdrawn.delete(value.qualityGrant);
        return saved;
      } catch { return false; }
    },
    toggle(slot: ReleaseSlot) {
      if (!value.enabled || !validRelease(slot) || !current()) return false;
      const remove = queue.some(row => row.key === slot.key);
      if (!remove && (queue.length >= 256 || !(reminderTime(slot.when) > Date.now()) || !retained([slot]).length)) return false;
      const calendar = remove ? queue.filter(row => row.key !== slot.key) : [...queue, slot];
      return entry.save({ ...value, calendar });
    },
  };
}

// Detail replaces a title's schedule. A sparse Home card can only correct
// dates it supplies or retire slots from its own previous projection.
export function reconcileCalendar(installation: string, updates: Map<string, ReleaseSlot[] | null>,
    detail: boolean, previous: Set<string>) {
  if (!updates.size) return;
  const entry = record();
  const queue = entry?.value.calendar;
  if (!entry || !admitted(entry.viewer.id)) return;
  if (!queue?.some(row => updates.has(row.title) && row.installation === installation)) {
    // Retry a refused withdrawal on the next observation, before a returned
    // date can be selected again. record() already excluded the retired slots.
    if (retired.has(entry.key)) entry.save(entry.value, false);
    return;
  }
  const now = Date.now();
  const calendar = queue.flatMap(slot => {
    const rows = updates.get(slot.title);
    if (rows === undefined || slot.installation !== installation) return [slot];
    if (rows === null) return [];
    const next = rows.find(r => r.key === slot.key);
    if (!detail && !next && !previous.has(slot.key)) return [slot];
    return next && reminderTime(slot.when) > now && reminderTime(next.when) > now ? [next] : [];
  });
  if (!entry.save({ ...entry.value, calendar })) {
    const survivors = new Set(calendar.map(slotVersion));
    const denied = retired.get(entry.key) ?? new Set<string>();
    for (const slot of queue) if (!survivors.has(slotVersion(slot))) denied.add(slotVersion(slot));
    if (denied.size) retired.set(entry.key, denied);
  }
}

/** Bind once to the validated original listing. A later render or an alternate add-on
 *  cannot insert a reminder or turn a stale control into a grant for another viewer. */
export function seriesAlerts(meta: MetaItem, live: WeakSet<Video>) {
  if (meta.type !== "series" || !meta.id) return null;
  const original = record();
  if (!original?.value.enabled) return null;
  const key = canonicalJSONHashSync([original.key, meta.id], "episode-alert-series-v1");
  const find = (s: Schedule) => s.series.find(row => row.key === key);
  const existing = find(original.value);
  const schedule = isSchedule(meta);
  const seen = new Set(existing?.seen);
  const now = Date.now();
  // A hidden page or a pending cross-tab lock can delay the clock. Retire the old
  // due slots before a change in airtime can bring them back after quiet hours.
  for (const slot of existing?.pending ?? []) if (slot.at <= now) seen.add(slot.number);
  const pending: Slot[] = [];
  for (const video of schedule ? [] : meta.videos ?? []) {
    if (!video.season || !video.episode || live.has(video) || !video.released?.includes("T") ||
        !episodeHasAired(video, Number.MAX_SAFE_INTEGER)) continue;
    const at = Date.parse(video.released);
    const number = video.season + ":" + video.episode;
    if (at > now && numbered(number) && !seen.has(number)) pending.push({ number, at });
  }
  pending.sort((a, b) => a.at - b.at);
  // A refreshed listing replaces withdrawn or corrected times, including an empty listing.
  if (existing && !original.save({ ...original.value, series: original.value.series.map(row =>
    row === existing ? { ...row, pending, seen: [...seen] } : row) })) return null;
  if (schedule) return null;
  let selected = !!existing;
  return {
    get selected() { return selected; },
    get scheduled() { return pending.some(slot => slot.at > Date.now()); },
    current: original.viewer.current,
    toggle() {
      if (!original.viewer.current()) return false;
      const latest = record();
      if (!latest?.value.enabled || latest.key !== original.key || !original.viewer.current() ||
          latest.value.revision !== original.value.revision ||
          !!find(latest.value) !== selected) return false;
      const series = selected ? latest.value.series.filter(row => row.key !== key)
        : [...latest.value.series, { key, seen: [], pending: pending.filter(slot => slot.at > Date.now()) }];
      if (!latest.save({ ...latest.value, series })) return false;
      selected = !selected;
      return true;
    },
  };
}

function localDay(at: number) {
  const d = new Date(at);
  return d.getFullYear() * 10000 + (d.getMonth() + 1) * 100 + d.getDate();
}

function quiet(s: Preferences, at: number) {
  const h = new Date(at).getHours();
  return s.quiet && (s.from < s.until ? h >= s.from && h < s.until : h >= s.from || h < s.until);
}

// Consume a due batch before presenting one private notice. Quiet, capped or stale
// batches are also spent, including when a browser resumes after midnight.
function consume(s: Schedule, now: number, after: number) {
  const day = localDay(now);
  const sent = day > s.day ? 0 : s.sent;
  let due = false;
  const series = s.series.map(row => {
    const seen = [...row.seen];
    const pending = row.pending.filter(slot => {
      if (slot.at > now) return true;
      seen.push(slot.number);
      if (slot.at > after && now - slot.at < grace && localDay(slot.at) === day && !quiet(s, slot.at)) due = true;
      return false;
    });
    // Each spent number costs less than its pending slot. Keep it within the same record budget
    // so a corrected airtime cannot revive the first episodes in a large batch.
    return { key: row.key, pending, seen };
  });
  let release = false;
  const calendar = s.calendar && retained(s.calendar).filter(slot => {
    const at = reminderTime(slot.when);
    if (at > now) return true;
    if (at > after && now - at < grace && localDay(at) === day && !quiet(s, at)) release = true;
    return false;
  });
  const show = (due || release) && day >= s.day && !quiet(s, now) && (!s.cap || sent < s.cap);
  return { show, release: release && !due, next: { ...s, series, calendar, day: Math.max(day, s.day), sent: sent + Number(show) } };
}

/** One foreground clock. On launch or resume read only the active viewer's local queue.
 *  Keep idle tabs asleep until the next known airtime or an actual change. */
export function startEpisodeAlerts(region: HTMLElement): void {
  let wake: ReturnType<typeof setTimeout> | undefined;
  let clear: ReturnType<typeof setTimeout> | undefined;
  let notification: Notification | undefined;
  let claim: AbortController | undefined;
  let suspended = false, generation = 0, after = 0, activated = false;
  let account = ownerTag();
  let active: string | undefined;
  const dismiss = () => {
    clearTimeout(clear);
    region.textContent = "";
    try { notification?.close(); } catch { /* Already closed. */ }
    notification = undefined;
  };
  const announce = (release: boolean) => {
    dismiss();
    const body = release ? "A saved title has a release scheduled today." : "A new episode of a series you follow is scheduled to air now.";
    try {
      const api = release ? undefined : browser();
      if (api?.permission === "granted") notification = new api("VortX", { body, tag: "episode-reminder" });
    } catch { /* Some browsers expose Notification but do not support its constructor. */ }
    if (!notification) region.textContent = body;
    clear = setTimeout(dismiss, 10_000);
  };
  const visible = () => !suspended && document.visibilityState !== "hidden";
  const check = () => {
    const token = ++generation;
    claim?.abort();
    claim = undefined;
    clearTimeout(wake);
    const entry = record();
    if (active !== entry?.key) {
      if (activated) after = Date.now();
      if (entry) activated = true;
      active = entry?.key;
      dismiss();
    }
    if (!entry?.value.enabled || !visible()) { dismiss(); return; }
    let first = Infinity;
    for (const row of entry.value.series) for (const slot of row.pending) first = Math.min(first, slot.at);
    let civil = false;
    if (entry.value.calendar?.length) {
      const calendar = retained(entry.value.calendar);
      if (calendar.length !== entry.value.calendar.length && !entry.save({ ...entry.value, calendar }, false)) return;
      for (const slot of calendar) {
        civil ||= typeof slot.when === "string";
        first = Math.min(first, reminderTime(slot.when));
      }
    }
    if (!Number.isFinite(first)) return;
    const delay = first - Date.now();
    if (delay > 0) {
      wake = setTimeout(() => {
        if (token === generation && entry.viewer.current()) check();
      }, Math.min(delay, civil ? 60_000 : 2_147_000_000));
      return;
    }
    const deliver = () => {
      if (token !== generation || !visible() || !entry.viewer.current()) return;
      claim = undefined;
      const fresh = record();
      if (!fresh?.value.enabled || fresh.key !== entry.key || fresh.value.revision !== entry.value.revision ||
          !entry.viewer.current()) return;
      const { show, release, next } = consume(fresh.value, Date.now(), after);
      if (!fresh.save(next, false)) return;
      if (show && token === generation && visible() && fresh.viewer.current() && (!release || admitted(fresh.viewer.id))) announce(release);
      check();
    };
    // Other tabs use the same viewer key. Re-read under the lock before spending the cap.
    try {
      if (typeof globalThis.navigator?.locks?.request === "function") {
        const request = claim = new AbortController();
        void navigator.locks.request(entry.key, { mode: "exclusive", signal: request.signal }, deliver).catch(() => {
          if (claim === request && !request.signal.aborted) deliver();
        });
        return;
      }
    } catch { /* Older TV shells can expose an unavailable lock manager. */ }
    deliver();
  };
  reschedule = () => { dismiss(); check(); };
  window.addEventListener("pagehide", () => { suspended = true; check(); });
  window.addEventListener("pageshow", () => { suspended = false; check(); });
  window.addEventListener("focus", check);
  document.addEventListener("visibilitychange", check);
  window.addEventListener("vortx:profile-changed", check);
  window.addEventListener("vortx:addons-changed", check);
  window.addEventListener("vortx:library-changed", check);
  window.addEventListener("storage", event => {
    if (viewerStorageChanged(event) || event.key === active || event.key === LIVE_LOCKS_KEY ||
        event.key?.startsWith("vortx.web.addons.v1") || event.key?.startsWith("vortx.web.library.v1")) { dismiss(); check(); }
  });
  onSessionAuthority(() => {
    dismiss();
    const previous = account;
    account = ownerTag();
    if (account !== previous || sessionOwner().mode === "blocked") {
      try {
        for (let i = localStorage.length - 1; i >= 0; i--) {
          const key = localStorage.key(i);
          if (key?.startsWith(prefix) && key.endsWith("." + previous)) localStorage.removeItem(key);
        }
      } catch { /* The old viewer's guards are already retired. */ }
    }
    check();
  });
  check();
}
