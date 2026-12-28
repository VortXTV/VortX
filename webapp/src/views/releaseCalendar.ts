import { affectsAddonOrder } from "../lib/addonOrder";
import { escapeHtml as html } from "../lib/dom";
import { calendarPreferences, reminderTime } from "../lib/episodeAlerts";
import { LIVE_MEMBERSHIP_CHANGED, liveLocks } from "../lib/liveLocks";
import { calendarRows, localDay, period, type Release } from "../lib/releaseCalendar";
import { getSettings } from "../lib/settings";
import { hashFor, parseRoute } from "../lib/router";
import type { Addon } from "../lib/types";
import { onSessionAuthority } from "../lib/vault";

export interface CalendarBroadcast {
  key: string;
  label: string;
  start: number;
  end: number;
  expires: number;
  preferred: boolean;
  remember?: () => boolean;
  watch?: () => boolean;
  reminded?: boolean;
  remind?: () => boolean;
}

export interface CalendarGuide {
  current(): boolean;
  listings(rows: Release[], now: number): Map<string, CalendarBroadcast[]>;
}

const pageSize = 12;
const weekday = (iso: string, format: Intl.DateTimeFormatOptions) =>
  new Date(iso + "T00:00:00Z").toLocaleDateString([], { timeZone: "UTC", calendar: "gregory", ...format });
const full = (day: string) => weekday(day, { day: "numeric", month: "long", year: "numeric", weekday: "short" });
const clock = (time: number) => new Date(time).toLocaleTimeString([], { hour: "numeric", minute: "2-digit", timeZoneName: "short" });
const caption = (row: Release, concealed: boolean) => row.video
  ? [row.name, "S" + row.video.season + " E" + row.video.episode, !concealed && row.video.title].filter(Boolean).join(" · ") : row.name;

export const calendarMount = '<div data-release-calendar hidden></div>';
export const calendarPanel = '<section id="release-calendar" aria-label="Upcoming releases"></section>';

export function mountLibraryCalendar(board: HTMLElement, addons: Addon[], signal: AbortSignal) {
  const host = board.querySelector<HTMLElement>("[data-release-calendar]");
  const access = calendarPreferences();
  if (!host || !access || !liveLocks().available) return;
  host.innerHTML = '<button type="button" class="chip" data-calendar-open aria-controls="release-calendar" aria-expanded="false">Upcoming · Calendar</button>' + calendarPanel;
  const root = host.querySelector<HTMLElement>("#release-calendar")!;
  const opener = host.querySelector<HTMLButtonElement>("[data-calendar-open]")!;
  let sheet: ReturnType<typeof showReleaseCalendar>;
  root.hidden = true;
  host.hidden = false;
  function close() {
    sheet?.dispose();
    sheet = undefined;
    root.hidden = true;
    opener.setAttribute("aria-expanded", "false");
    if (!signal.aborted && access?.current() && root.isConnected) opener.focus();
  }
  const retire = () => { host.hidden = true; close(); };
  const off = onSessionAuthority(retire);
  signal.addEventListener("abort", () => { off(); retire(); }, { once: true });
  window.addEventListener("vortx:profile-changed", retire, { signal });
  opener.addEventListener("click", () => {
    if (signal.aborted || !opener.isConnected || document.hidden || !access.current() || parseRoute().name !== "library") return retire();
    if (sheet) return close();
    root.hidden = false;
    opener.setAttribute("aria-expanded", "true");
    sheet = showReleaseCalendar(root, addons, close);
  });
}

/** The same foreground calendar is available in Library and in the live guide.
 * Only a still-mounted guide can supply station actions. */
export function showReleaseCalendar(root: HTMLElement, addons: Addon[], close: () => void, guide?: CalendarGuide) {
  const owner = calendarPreferences();
  if (!owner) { close(); return; }
  const life = new AbortController();
  const options = { signal: life.signal };
  const valid = () => !life.signal.aborted && root.isConnected && owner.current() && liveLocks().available &&
    (guide ? guide.current() : parseRoute().name === "library");
  let anchor: string | undefined, day = "", month = false, page = 0, note = "";
  const filters = { kind: "", provider: "", region: "" };
  let reveal: Release["slot"] | undefined;
  let timer: ReturnType<typeof setTimeout> | undefined;
  let actions: (() => void)[] = [];
  let previous = "";
  const end = () => { clearTimeout(timer); life.abort(); actions = []; root.textContent = ""; };
  const retire = () => { if (!life.signal.aborted) { end(); root.hidden = true; } };
  const off = onSessionAuthority(retire);
  life.signal.addEventListener("abort", off, { once: true });
  const reset = () => { day = ""; page = 0; reveal = undefined; };
  const itemCurrent = (row: Release) => valid() && !document.hidden &&
    calendarRows(addons).some(r => r.slot === row.slot && r.day === row.day);
  function draw() {
    clearTimeout(timer);
    if (!valid()) return retire();
    if (document.hidden) { reveal = undefined; root.textContent = previous = ""; actions = []; return; }
    const preferences = calendarPreferences();
    if (!preferences) return retire();
    const active = document.activeElement;
    const focus = active && root.contains(active) ? active.getAttribute("data-seat") : null;
    const now = Date.now(), today = localDay(now);
    const days = period(anchor ?? today, month);
    const rows = calendarRows(addons, now);
    const last = days[days.length - 1];
    let next = new Date(new Date(now).setHours(24, 0, 0, 0)).getTime();
    actions = [];
    function button(op: string, label: string, action: () => void, pressed?: boolean, seat = "", extra = "") {
      const index = actions.push(action) - 1;
      return '<button type="button" class="chip" data-cal="' + op + '" data-op="' + index + '" data-seat="' + op + '-' + html(seat) + '"' +
        (pressed === undefined ? "" : ' aria-pressed="' + pressed + '"') + extra + '>' + html(label) + '</button>';
    }
    function filter(field: keyof typeof filters, label: string) {
      const values = new Map<string, string>();
      for (const row of rows) {
        const value = row[field];
        if (value) values.set(value, field === "provider" ? row.providerName : value);
      }
      if (!values.has(filters[field])) filters[field] = "";
      if (!values.size) return "";
      const ordered = [...values].sort((a, b) => a[1].localeCompare(b[1], undefined, { numeric: true }));
      return '<div class="stats-tools" role="group" aria-label="' + label + '"><strong>' + label + '</strong>' +
        [["", "All"], ...ordered].map(([value, text]) =>
          button(field, text, () => { filters[field] = value; reset(); }, filters[field] === value, value)).join("") + '</div>';
    }
    const controls = filter("kind", "Release kind") + filter("provider", "Provider") + filter("region", "Region");
    const matching = rows.filter(row => row.day >= days[0] && row.day <= last &&
      (!filters.kind || row.kind === filters.kind) && (!filters.region || row.region === filters.region) &&
      (!filters.provider || row.provider === filters.provider));
    const counts = new Map<string, number>();
    for (const row of matching) counts.set(row.day, (counts.get(row.day) ?? 0) + 1);
    const shown = day ? matching.filter(row => row.day === day) : matching;
    page = Math.min(page, Math.max(0, Math.ceil(shown.length / pageSize) - 1));
    const subset = shown.slice(page * pageSize, (page + 1) * pageSize);
    const broadcasts = guide?.listings(subset, now);
    const schedule = (at: number) => { if (at > now) next = Math.min(next, at); };
    function operation(row: Release, change: () => boolean, message: string) {
      if (!itemCurrent(row) || !change()) note = "Could not apply this change. Check the listing and device storage.";
      else note = message;
    }
    const protectedView = getSettings("episode-preview").spoilerSafe !== false;
    function card(row: Release) {
      const { slot, providerName, description, proof } = row;
      const covered = protectedView && !!row.video && (!!row.video.title || !!description);
      const concealed = covered && reveal !== slot;
      const preview = covered ? button("reveal", concealed ? "Reveal episode details" : "Hide episode details",
        () => { if (itemCurrent(row)) reveal = concealed ? slot : undefined; }, !concealed, slot.key) : "";
      const when = typeof slot.when === "string" ? "All day" : clock(slot.when);
      const detail = () => {
        if (itemCurrent(row)) location.hash = hashFor({ name: "detail", type: row.type, id: row.id,
          season: row.video?.season, episode: row.video?.episode });
      };
      const selected = preferences!.selected(slot.key);
      const at = reminderTime(slot.when);
      schedule(at);
      if (proof) schedule(proof.at + 15 * 60_000);
      const reminder = preferences!.enabled && at > now ? button("remind",
        selected ? "Cancel release reminder" : typeof slot.when === "string" ? "Remind me at 09:00 local" : "Remind me",
        () => operation(row, () => preferences!.toggle(slot), selected ? "Release reminder cancelled." : "Release reminder set."),
        selected, slot.key) : "";
      const channels = broadcasts?.get(slot.key) ?? [];
      const stations = channels.map(item => {
        const key = slot.key + item.key;
        schedule(item.start); schedule(item.end); schedule(item.expires);
        return '<div class="stats-tools"><span>' + html(item.label + " · " + clock(item.start) + " – " + clock(item.end)) + '</span>' +
          (item.watch ? button("watch", "Open live channel", () => operation(row, item.watch!, ""), undefined, key) : "") +
          (item.remind ? button("programme", item.reminded ? "Cancel programme reminder" : "Programme reminder",
            () => operation(row, item.remind!, item.reminded ? "Programme reminder cancelled." : "Programme reminder set."), item.reminded, key) : "") +
          (item.remember ? button("channel", item.preferred ? "Forget station" : "Remember station",
            () => operation(row, item.remember!, item.preferred ? "Station cleared." : "Station saved for this title."), item.preferred, key) : "") +
          '</div>';
      }).join("");
      const terms = [full(row.day), when, row.kind, providerName, row.region].filter(Boolean).join(" · ");
      return '<li data-release-row><span class="small muted">' + html(terms) + '</span><h3 dir="auto">' + html(caption(row, concealed)) +
        '</h3>' + (description && !concealed ? '<p dir="auto">' + html(description) + '</p>' : "") +
        (proof ? '<p><strong>First verified ' + proof.tier + '</strong> · Played on this device at ' + html(clock(proof.at)) + '</p>' : "") +
        '<div class="stats-tools">' + button("detail", "Details", detail, undefined, slot.key) + preview + reminder + '</div>' + stations + '</li>';
    }
    const move = (step: number) => { anchor = period(anchor ?? today, month, step)[0]; reset(); };
    const start = days[0];
    const label = month ? weekday(start, { month: "long", year: "numeric" }) : full(start) + " – " + full(last);
    const gap = (new Date(start + "T00:00:00Z").getUTCDay() + 6) % 7;
    const cells = days.map(iso => {
      const count = counts.get(iso) ?? 0;
      return button("day", String(Number(iso.slice(-2))) + (count ? " · " + count : ""), () => { day = day === iso ? "" : iso; page = 0; reveal = undefined; },
        day === iso, iso, ' aria-label="' + html(full(iso) + ", " + count + (count === 1 ? " release" : " releases")) + '"' +
          (iso === today ? ' aria-current="date"' : ""));
    }).join("");
    const heading = (day ? full(day) : label) + " · " + shown.length + (shown.length === 1 ? " release" : " releases");
    const empty = !addons.length ? "No add-ons loaded. Check Add-ons and reopen Calendar."
      : !rows.length ? "No release dates loaded for saved titles. Open a saved movie or series to refresh its dates."
      : "No releases for these dates and filters.";
    const view = '<div class="stats-tools"><h2>Upcoming releases</h2>' +
      button("close", guide ? "Back to Live" : "Close calendar", close) + '</div>' +
      '<p class="muted">Library and Watchlist dates loaded in this session. Times are local. A release date does not confirm streaming availability.</p>' +
      '<div class="stats-tools">' + button("week", "Week", () => { month = false; reset(); }, !month) +
      button("month", "Month", () => { month = true; reset(); }, month) +
      button("prev", month ? "Previous month" : "Previous week", () => move(-1)) +
      button("today", "Today", () => { anchor = undefined; reset(); }) +
      button("next", month ? "Next month" : "Next week", () => move(1)) +
      button("reset", "Clear filters", () => { filters.kind = filters.provider = filters.region = ""; reset(); }) + '</div>' +
      '<div class="stats-detail"><div><h3>' + html(label) + '</h3><div class="stats-grid" role="group" aria-label="Release dates">' +
      period(start, false).map(iso => '<span>' + html(weekday(iso, { weekday: "short" })) + '</span>').join("") +
      '<span aria-hidden="true"></span>'.repeat(gap) + cells + '</div>' + controls + '<div class="stats-tools">' +
      button("quality", "Verified HD and 4K · " + (preferences.quality ? "On" : "Off"), () => {
        if (!preferences.toggleQuality()) note = "Could not save. Reopen Calendar and try again.";
      }, !!preferences.quality) + '</div>' +
      '<p class="small muted">Shows the first measured HD or 4K playback on this device for 15 minutes. No searches or notifications.</p>' +
      '<p class="small muted">' + (preferences.enabled ? "In-app release reminders follow your daily limit and quiet hours."
        : "To set release reminders, turn on New episode alerts in Settings.") + '</p>' +
      '<p class="small muted">' + (guide ? "Only current listings from the TV guide are linked." : "For matching programmes, open Calendar in Live after viewing the TV guide.") +
      '</p></div><div><h3 role="status" aria-atomic="true">' + html(note || heading) + '</h3>' +
      (subset.length ? '<ol>' + subset.map(card).join("") + '</ol>' : '<p>' + empty + '</p>') +
      '<div class="stats-tools">' + (page ? button("previous-page", "Previous releases", () => page--) : "") +
      ((page + 1) * pageSize < shown.length ? button("next-page", "More releases", () => page++) : "") + '</div></div></div>';
    if (!valid()) return retire();
    if (view !== previous) {
      root.innerHTML = previous = view;
      if (focus) {
        const match = [...root.querySelectorAll<HTMLElement>("[data-seat]")].find(button => button.dataset.seat === focus);
        (match ?? root.querySelector<HTMLElement>('[data-cal="close"]'))?.focus();
      }
    }
    timer = setTimeout(draw, Math.min(60_000, Math.max(1, next - now)));
  }
  root.addEventListener("click", event => {
    const node = (event.target as HTMLElement | null)?.closest<HTMLElement>("[data-cal]");
    if (!node || !root.contains(node) || document.hidden) return;
    if (!valid()) return retire();
    note = "";
    actions[Number(node.dataset.op)]?.();
    if (!life.signal.aborted) draw();
  }, options);
  root.addEventListener("keydown", event => {
    if (life.signal.aborted || event.isComposing) return;
    if (event.key === "Escape" || (event.repeat && (event.key === "Enter" || event.key === " "))) {
      event.preventDefault(); event.stopPropagation();
      if (!event.repeat) close();
      return;
    }
    const shift = new Map([["ArrowUp", -7], ["ArrowDown", 7], ["ArrowLeft", -1], ["ArrowRight", 1]]).get(event.key);
    if (!shift) return;
    const step = Math.abs(shift) === 1 && globalThis.getComputedStyle?.(root).direction === "rtl" ? -shift : shift;
    const buttons = [...root.querySelectorAll<HTMLElement>('[data-cal="day"]')];
    const index = buttons.findIndex(button => button === event.target);
    if (index >= 0 && buttons[index + step]) { event.preventDefault(); buttons[index + step].focus(); }
  }, options);
  for (const name of ["focus", "pageshow", "vortx:library-changed", "vortx:account-sync-changed", LIVE_MEMBERSHIP_CHANGED])
    window.addEventListener(name, draw, options);
  window.addEventListener("pagehide", () => {
    clearTimeout(timer); reveal = undefined; actions = []; root.textContent = previous = "";
  }, options);
  window.addEventListener("hashchange", () => { if (!valid()) retire(); }, options);
  for (const name of ["vortx:profile-changed", "vortx:addons-changed"]) window.addEventListener(name, retire, options);
  window.addEventListener("storage", ({ key }) => {
    if (affectsAddonOrder(key)) retire();
    else if (key === "vortx.web.settings.v1") { reveal = undefined; draw(); }
    else if (key === owner.key || key?.startsWith("vortx.web.library.v1") || guide) draw();
  }, options);
  document.addEventListener("visibilitychange", draw, options);
  draw();
  root.querySelector<HTMLElement>('[data-cal="close"]')?.focus();
  return { refresh: draw, dispose: end };
}
