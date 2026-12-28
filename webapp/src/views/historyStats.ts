import { showLiveTime } from "./liveWatchTime";
import { onLiveMemoryPurged } from "../lib/liveGuide";
import { displayText } from "../lib/displayText";
import { escapeHtml } from "../lib/dom";
import { LIVE_LOCKS_KEY, liveLocks } from "../lib/liveLocks";
import { episodeFilter, episodeLabel, historyStats, searchText } from "../lib/historyStats";
import type { openWatchHistory } from "../lib/store";
import { onSessionAuthority } from "../lib/vault";
import type { HistoryEntry } from "../lib/watchHistoryFile";

type Index = ReturnType<typeof historyStats>;
const number = new Intl.NumberFormat();
const dateFormat = (options: Intl.DateTimeFormatOptions) =>
  new Intl.DateTimeFormat(undefined, { ...options, timeZone: "UTC", calendar: "gregory" });
const fullDate = dateFormat({ weekday: "long", year: "numeric", month: "long", day: "numeric" });
const shortDate = dateFormat({ year: "numeric", month: "short", day: "numeric" });
const monthName = dateFormat({ year: "numeric", month: "long" });
const weekday = dateFormat({ weekday: "short" });
const isoDay = (time: number) => new Date(time).toISOString().slice(0, 10);
const amount = (count: number) => number.format(count) + (count === 1 ? " record" : " records");
const pageSize = 10;
const dayOffsets = new Map([["ArrowLeft", -1], ["ArrowRight", 1], ["ArrowUp", -7], ["ArrowDown", 7]]);

export const statsMount = '<div class="history-stats" data-history-stats hidden></div>';

/** Both entry points are disclosures. Never load a history file on a Library
 * visit, keep a snapshot across visits or put the viewer's query in a URL. */
export function mountHistoryStats(host: HTMLElement, archive: ReturnType<typeof openWatchHistory>,
  signal: AbortSignal, beforeOpen?: () => void) {
  const root = host.querySelector<HTMLElement>("[data-history-stats]");
  const access = archive?.openStats();
  if (!root || !access) return;
  root.innerHTML = `
    <button type="button" class="chip" data-stats-open aria-controls="history-stats" aria-expanded="false">Stats</button>
    <section id="history-stats" data-stats-body aria-label="Watch history stats" hidden></section>`;
  root.hidden = false;
  const toggle = root.querySelector<HTMLButtonElement>("[data-stats-open]")!;
  const body = root.querySelector<HTMLElement>("[data-stats-body]")!;
  let opened: AbortController | undefined;
  const clear = () => {
    opened?.abort();
    opened = undefined;
    body.hidden = true;
    body.textContent = "";
    toggle.setAttribute("aria-expanded", "false");
  };
  const retire = () => { clear(); root.hidden = true; };
  const current = () => {
    if (!signal.aborted && root.isConnected && access.current()) {
      root.hidden = false;
      return true;
    }
    retire();
    return false;
  };
  const close = () => { clear(); toggle.focus(); };
  const off = onSessionAuthority(retire);
  signal.addEventListener("abort", () => { off(); retire(); }, { once: true });
  window.addEventListener("vortx:profile-changed", retire, { signal });
  window.addEventListener("vortx:account-sync-changed", current, { signal });
  body.addEventListener("keydown", event => {
    if (event.isComposing || event.key !== "Escape") return;
    event.preventDefault();
    event.stopPropagation();
    if (!event.repeat) body.querySelector<HTMLButtonElement>("[data-stats-back]")?.click();
  });
  toggle.addEventListener("click", () => {
    if (!current()) return;
    if (!body.hidden) return close();
    beforeOpen?.();
    opened = new AbortController();
    const options = { signal: opened.signal };
    const forget = onLiveMemoryPurged(clear);
    options.signal.addEventListener("abort", forget, { once: true });
    for (const event of ["pagehide", "vortx:history-changed", "vortx:progress-removed", "vortx:library-changed", "vortx:addons-changed"]) {
      window.addEventListener(event, clear, options);
    }
    window.addEventListener("storage", ({ key }) => {
      if (!key || key === "vortx.session.v1" || key === "vortx.web.profiles.v1" || key.startsWith("vortx.web.activeProfile.v1")) retire();
      else if (key === LIVE_LOCKS_KEY || key.startsWith("vortx.history.") || key.startsWith("vortx.web.cw.") || key.startsWith("vortx.live.") ||
          key.startsWith("vortx.web.addons.") || key.startsWith("vortx.web.addon-order.")) clear();
    }, options);
    body.hidden = false;
    toggle.setAttribute("aria-expanded", "true");
    try {
      const snapshot = access.read();
      const locks = liveLocks();
      const entries = locks.restricted ? snapshot.entries.filter(row =>
        locks.allowsTitle({ id: row.metaId }) && locks.allowsTitle({ id: row.videoId }) &&
        locks.allowsTitle({ id: snapshot.canonical?.(row.metaId) })) : snapshot.entries;
      const data = historyStats({ ...snapshot, entries });
      if (!current() || body.hidden) return;
      // All handlers referencing a snapshot belong to the disposable subtree.
      const content = body.appendChild(document.createElement("div"));
      const mounted = () => current() && body.contains(content);
      showStats(content, data, mounted, close);
      showLiveTime(content, access.liveTime, mounted, options.signal);
    } catch {
      if (!current() || body.hidden) return;
      body.innerHTML = `<p role="status">Could not read history. Check browser storage and reopen Stats.</p>
        <button class="chip" type="button" data-stats-back>Close stats</button><section data-live-time></section>`;
      const back = body.querySelector<HTMLButtonElement>("[data-stats-back]")!;
      back.addEventListener("click", close);
      showLiveTime(body, access.liveTime, () => current() && body.contains(back), options.signal);
      back.focus();
    }
  });
  return clear;
}

function showStats(root: HTMLElement, index: Index, current: () => boolean, close: () => void) {
  const totals = [
    ["records", "Records", index.records], ["days", "Days", index.days.size],
    ["titles", "Titles", index.titles.length], ["episodes", "Episodes", index.episodes],
    ["marks", "Marked watched", index.marks], ["progress", "In progress", index.records - index.marks],
  ] as const;
  root.innerHTML = `
    <div class="stats-tools">
      <h2>On-demand history</h2>
      <button type="button" class="chip" data-stats-back>Close stats</button>
    </div>
    <dl class="stats-totals">${totals.map(([key, label, count]) =>
      `<div><dt>${label}</dt><dd data-stats-count="${key}">${number.format(count)}</dd></div>`).join("")}</dl>
    <p>Latest dated record per movie, series or episode, in UTC. Includes imports and watched marks, which may be manual.
      Episodes count distinct episode numbers within each series and season, including progress.
      On-demand watch time, individual sessions and genre totals are unavailable.</p>
    ${index.skipped ? `<p>${amount(index.skipped)} left out because the date is in the future or the record is unsupported.</p>` : ""}
    ${index.records ? '' : '<p role="status">No dated records for this profile. You can manage watch history in Settings.</p>'}
    <section data-live-time aria-label="Live TV viewing"></section>
    ${index.records ? `<div class="stats-tools" role="group" aria-label="History view">
      <h3>On-demand records</h3>
      <button type="button" class="chip" data-stats-act="calendar">Calendar</button>
      <button type="button" class="chip" data-stats-act="titles">By title</button>
    </div>
    <div class="stats-detail">
      <div data-stats-calendar></div>
      <div class="stats-results">
        <h3 data-stats-heading aria-live="polite" aria-atomic="true"></h3>
        <input type="search" class="field" data-stats-search maxlength="120" autocomplete="off" spellcheck="false" hidden>
        <div data-stats-list><p data-stats-status role="status"></p><div data-stats-rows></div></div>
      </div>
    </div>` : ''}`;
  const find = <T extends HTMLElement = HTMLElement>(name: string) => root.querySelector<T>(`[data-stats-${name}]`)!;
  const back = find("back");
  back.focus();
  if (!index.records) { back.addEventListener("click", close); return; }
  const action = (name: string) => root.querySelector<HTMLButtonElement>(`[data-stats-act="${name}"]`)!;
  const calendar = find("calendar"), heading = find("heading"), list = find("rows"), search = find<HTMLInputElement>("search");
  const latest = index.titles[0][0].watchedAt.slice(0, 10);
  const today = isoDay(Date.now());
  let day = latest, byTitle = false, page = 0;
  let detail: { rows: HistoryEntry[]; page: number; query: string; focus: number } | undefined;
  let visible: HistoryEntry[][] = [];

  function drawList() {
    const term = searchText(search.value || "");
    const rows = detail?.rows ?? index.days.get(day) ?? [];
    const titles = byTitle && !detail;
    const matches = titles ? (term ? index.titles.filter(group => group.some(row => searchText(row.title).includes(term))) : index.titles)
      : (term ? rows.filter(episodeFilter(term)) : rows);
    const start = page * pageSize, end = Math.min(start + pageSize, matches.length);
    visible = matches.slice(start, end).map(item => Array.isArray(item) ? item : [item]);
    find("status").textContent = matches.length ? `${number.format(start + 1)}–${number.format(end)} of ${number.format(matches.length)}`
      : term ? "No matching records." : "No records for this day.";
    list.innerHTML = `<ol start="${start + 1}">${visible.map((group, i) => {
        const row = group[0], date = shortDate.format(Date.parse(row.watchedAt));
        const label = titles ? `${row.type === "movie" ? "Movie" : "Series"} · ${amount(group.length)} · ${date}`
          : `${episodeLabel(row)} · ${row.watched ? "Marked watched" : "In progress"}`;
        const primary = detail ? date : displayText(row.title);
        return `<li><button type="button" data-stats-record="${i}">
          <strong dir="auto">${escapeHtml(primary)}</strong><span>${escapeHtml(label)}</span>
          <span class="stats-link">${detail ? "Show day" : "Title history"} ›</span>
        </button></li>`;
      }).join("")}</ol>
      ${matches.length > pageSize ? `<div class="stats-tools">
        <button type="button" class="chip" data-stats-act="previous"${!page ? " disabled" : ""}>Previous</button>
        <button type="button" class="chip" data-stats-act="next"${end === matches.length ? " disabled" : ""}>Next</button>
      </div>` : ""}`;
  }

  function draw() {
    back.textContent = detail ? (byTitle ? "Back to titles" : "Back to calendar") : "Close stats";
    action("calendar").setAttribute("aria-pressed", String(!detail && !byTitle));
    action("titles").setAttribute("aria-pressed", String(!detail && byTitle));
    calendar.hidden = !!detail || byTitle;
    search.hidden = !calendar.hidden;
    const label = detail ? "Find a season, episode or date" : "Find a title";
    search.placeholder = label;
    search.setAttribute("aria-label", label);
    const total = index.days.get(day)?.length ?? 0, marks = index.dayMarks.get(day) ?? 0;
    heading.textContent = detail ? displayText(detail.rows[0].title) + " · " + amount(detail.rows.length)
      : byTitle ? "Titles by latest record" : fullDate.format(Date.parse(day)) + " · " + amount(total) +
        (total ? ` · ${number.format(marks)} marked · ${number.format(total - marks)} in progress` : "");
    calendar.innerHTML = calendar.hidden ? "" : monthGrid(index, day, today);
    drawList();
  }
  function selectDate(next: string, restore?: string) {
    day = next;
    detail = undefined;
    byTitle = false;
    page = 0;
    search.value = "";
    draw();
    const control = restore && action(restore);
    if (control && !control.disabled) control.focus();
    else calendar.querySelector<HTMLButtonElement>('[aria-pressed="true"]')?.focus();
  }
  function moveMonth(delta: number, restore?: string) {
    const [year, month] = day.split("-").map(Number);
    const target = isoDay(Date.UTC(year, month - 1 + delta, 1)).slice(0, 7);
    if (target < "1970-01") return;
    const prefix = target > today.slice(0, 7) ? today.slice(0, 7) : target;
    let next = prefix + "-01";
    for (let i = 31; i >= 1; i--) {
      const key = prefix + "-" + String(i).padStart(2, "0");
      if (index.days.has(key)) { next = key; break; }
    }
    selectDate(next, restore);
  }
  search.addEventListener("input", () => { if (current()) { page = 0; drawList(); } });
  back.addEventListener("click", () => {
    if (!current()) return;
    if (!detail) return close();
    const saved = detail;
    detail = undefined;
    search.value = saved.query;
    page = saved.page;
    draw();
    list.querySelector<HTMLElement>(`[data-stats-record="${saved.focus}"]`)?.focus();
  });
  root.addEventListener("click", event => {
    if (!(event.target instanceof HTMLElement) || !current()) return;
    const button = event.target.closest("button");
    if (!button || button.disabled) return;
    const { statsOn, statsAct, statsRecord } = button.dataset;
    if (statsOn) return selectDate(statsOn);
    if (statsRecord !== undefined) {
      const row = visible[Number(statsRecord)]?.[0];
      if (!row) return;
      if (detail) return selectDate(row.watchedAt.slice(0, 10));
      detail = { rows: index.titleFor(row), page, query: search.value || "", focus: Number(statsRecord) };
      page = 0;
      search.value = "";
      draw();
      back.focus();
      return;
    }
    switch (statsAct) {
      case "previous-year": return moveMonth(-12, statsAct);
      case "next-year": return moveMonth(12, statsAct);
      case "previous-month": return moveMonth(-1, statsAct);
      case "next-month": return moveMonth(1, statsAct);
      case "latest": return selectDate(latest);
      case "calendar": return selectDate(day);
      case "titles":
        byTitle = true;
        detail = undefined;
        page = 0;
        search.value = "";
        draw();
        search.focus();
        return;
      case "previous":
      case "next":
        page += statsAct === "next" ? 1 : -1;
        drawList();
        find("record").focus();
    }
  });
  calendar.addEventListener("keydown", event => {
    if (!(event.target instanceof HTMLElement) || !event.target.dataset.statsOn ||
        event.altKey || event.metaKey || event.ctrlKey || event.isComposing || !current()) return;
    const shift = dayOffsets.get(event.key);
    if (shift !== undefined) {
      event.preventDefault();
      const step = Math.abs(shift) === 1 && globalThis.getComputedStyle?.(calendar).direction === "rtl" ? -shift : shift;
      const next = isoDay(Date.parse(event.target.dataset.statsOn) + step * 86400000);
      if (next > today || next < "1970-01-01") return;
      const withinMonth = calendar.querySelector<HTMLButtonElement>(`[data-stats-on="${next}"]`);
      if (!withinMonth) return selectDate(next);
      calendar.querySelector('[tabindex="0"]')?.setAttribute("tabindex", "-1");
      withinMonth.setAttribute("tabindex", "0");
      withinMonth.focus();
    } else if (event.key === "PageUp" || event.key === "PageDown") {
      event.preventDefault();
      moveMonth((event.key === "PageUp" ? -1 : 1) * (event.shiftKey ? 12 : 1));
    }
  });
  draw();
}

function monthGrid(index: Index, day: string, today: string) {
  const [year, month] = day.split("-").map(Number);
  const start = Date.UTC(year, month - 1, 1), last = new Date(Date.UTC(year, month, 0)).getUTCDate();
  const offset = (new Date(start).getUTCDay() + 6) % 7;
  const monthKey = day.slice(0, 7);
  const shift = (name: string, text: string, disabled: boolean) =>
    `<button type="button" class="chip" data-stats-act="${name}"${disabled ? " disabled" : ""}>${text}</button>`;
  const days = Array.from({ length: last }, (_, i) => {
    const time = start + i * 86400000, key = isoDay(time), count = index.days.get(key)?.length ?? 0;
    const label = fullDate.format(time) + " · " + amount(count);
    return `<button type="button" data-stats-on="${key}" aria-pressed="${key === day}" aria-label="${escapeHtml(label)}"
      tabindex="${key === day ? 0 : -1}"${key === today ? ' aria-current="date"' : ""}${key > today ? " disabled" : ""}>
      ${number.format(i + 1)}${count ? `<small aria-hidden="true">${count > 99 ? "99+" : number.format(count)}</small>` : ""}
    </button>`;
  });
  return `<div class="stats-tools">
      ${shift("previous-year", "Previous year", year <= 1970)}
      ${shift("next-year", "Next year", year >= Number(today.slice(0, 4)))}
      ${shift("latest", "Latest record", false)}
    </div>
    <div class="stats-tools">
      ${shift("previous-month", "Previous month", monthKey === "1970-01")}
      ${shift("next-month", "Next month", monthKey === today.slice(0, 7))}
    </div>
    <h3 aria-live="polite">${escapeHtml(monthName.format(start))}</h3>
    <p>${amount(index.periods.get(monthKey) ?? 0)} this month · ${amount(index.periods.get(day.slice(0, 4)) ?? 0)} this year</p>
    <div class="stats-grid" role="group" aria-label="Days in UTC">
      ${Array.from({ length: 7 }, (_, i) => `<span aria-hidden="true">${escapeHtml(weekday.format(Date.UTC(2024, 0, 1 + i)))}</span>`).join("")}
      ${'<span aria-hidden="true"></span>'.repeat(offset)}${days.join("")}
    </div>`;
}
