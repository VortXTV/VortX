import { escapeHtml as html } from "../lib/dom";
import { guideText, isOn, type LiveGuideChannel } from "../lib/liveGuide";
import { agendaDay, agendaEvents, displayEvent, type AgendaEvent, type AgendaMemory, type AgendaStation, type Broadcast } from "../lib/liveAgenda";

const PAGE = 20;
const date = (ms: number) => new Date(ms).toLocaleDateString([], { weekday: "short", day: "numeric", month: "short", year: "numeric" });
const time = (ms: number) => new Date(ms).toLocaleTimeString([], { hour: "numeric", minute: "2-digit" });
const button = (op: string, label: string, extra = "") =>
  '<button type="button" class="chip" data-action="live-agenda-' + op + '" ' + extra + '>' + html(label) + '</button>';
const field = (id: string, label: string, value: string) =>
  '<label>' + label + '<input type="search" class="field" id="agenda-' + id + '" maxlength="80" ' +
  'autocomplete="off" spellcheck="false" value="' + html(value) + '"></label>';

function status({ show }: Broadcast, now: number): string {
  return now < show.start ? "Upcoming" : show.estimatedEnd ? "Started · end time unknown"
    : isOn(show, now) ? "On now" : "Ended";
}

function paging(total: number, start: number): string {
  if (total <= PAGE) return "";
  return '<div class="live-guide-bar">' + button("prev", "Previous page", start ? "" : "disabled") +
    (start + 1) + "–" + Math.min(start + PAGE, total) + " of " + total +
    button("next", "Next page", start + PAGE < total ? "" : "disabled") + '</div>';
}

/** An in-page view over visible stations. No provider reads or player decisions. */
export class LiveAgenda {
  readonly memory: AgendaMemory;
  private body: HTMLElement;
  private stations: AgendaStation[];
  private byKey: Map<string, AgendaStation>;
  private lifetime: number;
  private day?: number;
  private index = { events: [] as AgendaEvent[], truncated: false };
  private selected?: AgendaEvent;
  private choosing = false;
  private page = 0;
  private channelPage = 0;
  private broadcastPage = 0;
  private team = "";
  private league = "";
  private channel = "";
  private following = false;
  private note = "";
  private last = 0;
  private next = Infinity;
  private zone = 0;

  constructor(body: HTMLElement, stations: AgendaStation[], memory: AgendaMemory, lifetime: number) {
    this.body = body;
    this.stations = stations;
    this.byKey = new Map(stations.map(s => [s.key, s]));
    this.memory = memory;
    this.lifetime = lifetime;
    this.refresh();
    this.focus("today");
  }

  tick(now: number): void {
    if (now < this.last || now >= this.next || new Date(now).getTimezoneOffset() !== this.zone) this.refresh();
  }

  refresh(changed = false): void {
    if (changed) {
      this.memory.reload();
      this.note = "Channel or follow settings changed in another tab. The latest choices are shown.";
    }
    const now = Date.now();
    this.last = now;
    this.zone = new Date(now).getTimezoneOffset();
    this.next = agendaDay(now).end;
    this.index = agendaEvents(this.stations, agendaDay(this.day ?? now), now);
    for (const event of this.index.events) {
      for (const { show, station } of event.broadcasts) {
        for (const at of [show.start, show.end, (station.listing()?.at ?? 0) + this.lifetime])
          if (at > now) this.next = Math.min(this.next, at);
      }
    }
    if (this.selected) {
      this.selected = this.index.events.find(event => event.key === this.selected?.key);
      if (!this.selected) this.choosing = false;
    }
    this.paint();
  }

  private focus(op: string, index?: string): void {
    const target = '[data-action="live-agenda-' + op + '"]' + (index === undefined ? "" : '[data-index="' + index + '"]');
    (this.body.querySelector<HTMLElement>(target) ?? this.body.querySelector<HTMLElement>("#live-clear"))?.focus();
  }

  private pinned(event: AgendaEvent): boolean {
    return event.labels.some(l => this.memory.follows.has(l.key));
  }

  private matches(event: AgendaEvent, kind: "team" | "league", query: string): boolean {
    if (!query) return true;
    const labels = event.labels.filter(l => l.kind === kind);
    return labels.length ? labels.some(l => guideText(l.name).includes(query)) : guideText(event.title).includes(query);
  }

  private listing(): string {
    const day = agendaDay(this.day ?? Date.now());
    return '<div class="live-guide-bar" role="group" aria-label="Schedule day">' +
      button("prev-day", "Previous day") + button("today", "Today", 'aria-pressed="' + (this.day === undefined) + '"') +
      button("next-day", "Next day") + '<strong id="agenda-date" aria-live="polite">' + html(date(day.start)) + '</strong></div>' +
      '<div class="live-guide-bar agenda-filters">' + field("team", "Team", this.team) + field("league", "League", this.league) +
      button("following", "Following only", 'aria-pressed="' + this.following + '"') + button("reset", "Clear filters") + '</div>' +
      '<p class="muted small">Local time · Scores hidden. Filters use names or text in the guide title. ' +
      'Follow a team or league to pin its events on this device.</p>';
  }

  private fresh({ station, show, index }: Broadcast, now: number): boolean {
    const schedule = station.listing();
    return !!schedule?.stationVerified && schedule.list[index] === show && schedule.failedAt === undefined &&
      !show.ambiguousStart && !station.channel.noSchedule && now >= schedule.at && now - schedule.at < this.lifetime;
  }

  private live(row: Broadcast, now: number): boolean {
    return !row.show.estimatedEnd && isOn(row.show, now) && this.fresh(row, now);
  }

  // A saved broadcast cannot borrow a different channel's longer coverage.
  // Only an explicit correction outside the published choices uses the event window.
  private canOpen(event: AgendaEvent, station: AgendaStation, now: number): boolean {
    const own = event.broadcasts.find(row => row.station === station);
    return own ? this.live(own, now) :
      this.memory.channels.get(event.key) === station.key && event.broadcasts.some(row => this.live(row, now));
  }

  private details(event: AgendaEvent): string {
    const now = Date.now(), rows = event.broadcasts, first = rows[0].show;
    const correction = this.memory.channels.get(event.key);
    const saved = correction ? this.byKey.get(correction) : undefined;
    const canEdit = this.memory.editable && rows.some(row => this.fresh(row, now));
    const own = rows.find(row => row.station === saved);
    const others = rows.filter(row => row !== own);
    const follows = event.labels.map((label, i) => {
      const pinned = this.memory.follows.has(label.key);
      const kind = label.kind === "team" ? "Team" : "League";
      const name = (pinned ? "Unfollow " : "Follow ") + displayEvent(label.name);
      return button("follow", name + " · " + kind + (label.fromTitle ? " text from title" : ""),
        'data-index="' + i + '" aria-pressed="' + pinned + '"' + (this.memory.editable ? "" : " disabled"));
    }).join("");
    const channel = (station: AgendaStation, on: boolean, info: string) =>
      '<div class="live-edit-row">' + html(info) +
      (on && station.playable() ? button("open", "Open " + station.label, 'data-index="' + station.key + '"')
        : '<span>' + html(station.label) + '</span>') + '</div>';
    this.broadcastPage = Math.min(this.broadcastPage, Math.max(0, Math.ceil(others.length / PAGE) - 1));
    const start = this.broadcastPage * PAGE;
    const info = (row: Broadcast) => this.fresh(row, now) ? status(row, now) : "Listing unavailable · Check the TV guide";
    const choices = others.slice(start, start + PAGE).map(row => channel(row.station, this.live(row, now), info(row))).join("");
    return '<h2>' + html(displayEvent(event.title)) + '</h2><p>' + html(date(first.start) + " · " + time(first.start)) + '</p>' +
      '<div class="live-guide-bar">' + follows + '</div><h3>Channels</h3>' +
      (correction ? (saved?.playable() ? channel(saved, this.canOpen(event, saved, now), "Your choice" + (own ? " · " + info(own) : "")) : '<p>Saved channel unavailable.</p>') +
        button("remove", "Clear channel correction") : "") +
      '<div id="agenda-broadcasts" tabindex="-1">' + choices + '</div>' + paging(others.length, start) +
      (canEdit ? button("correct", "Choose a different channel") : "") +
      '<p class="muted small">Channel corrections apply to this event on this device. ' +
      'Open a channel while the event is on to choose playback.</p>';
  }

  private paint(): void {
    const active = document.activeElement instanceof HTMLElement && this.body.contains(document.activeElement) ? document.activeElement : null;
    const op = active?.dataset.action?.slice("live-agenda-".length);
    const middle = this.choosing ? '<h2>Choose a channel</h2><p>Save a channel for this event without starting playback.</p>' +
      field("channel", "Find a channel", this.channel) : this.selected ? this.details(this.selected) : this.listing();
    this.body.innerHTML = '<section id="live-agenda" aria-label="Sports schedule"><div class="live-guide-bar">' +
      button("back", this.choosing ? "Back to event" : this.selected ? "Back to schedule" : "Back to Live", 'id="live-clear"') +
      '<h2>Sports schedule</h2></div><p class="muted small" id="agenda-note" role="status">' +
      html(this.memory.editable ? this.note : "Follow and channel settings could not be read on this device.") +
      '</p>' + middle + '<div id="agenda-rows"></div></section>';
    this.paintRows();
    // A late response to the previous grid must not take over a TV keyboard or reset a caret.
    if (active?.tagName === "INPUT") {
      const replacement = this.body.querySelector<HTMLInputElement>("#" + active.id);
      if (replacement?.parentNode) {
        replacement.parentNode.insertBefore(active, replacement);
        replacement.remove();
        active.focus({ preventScroll: true });
      } else this.focus("back");
    } else if (op) this.focus(op, active?.dataset.index);
  }

  private paintRows(): void {
    const root = this.body.querySelector<HTMLElement>("#agenda-rows");
    if (!root || (this.selected && !this.choosing)) return;
    if (this.choosing) {
      const query = guideText(this.channel);
      const matches = this.stations.filter(row => row.playable() && guideText(row.label).includes(query));
      const start = this.channelPage * PAGE;
      root.innerHTML = '<p role="status">' + (matches.length ? matches.length + " channels" : "No matching channels.") + '</p>' +
        matches.slice(start, start + PAGE).map(row => button("choose", row.label, 'data-index="' + row.key + '"')).join("") +
        paging(matches.length, start);
      return;
    }
    const team = guideText(this.team), league = guideText(this.league);
    const pinned: AgendaEvent[] = [], rest: AgendaEvent[] = [];
    for (const row of this.index.events) {
      if (!this.matches(row, "team", team) || !this.matches(row, "league", league)) continue;
      if (this.pinned(row)) pinned.push(row);
      else if (!this.following) rest.push(row);
    }
    const matches = [...pinned, ...rest], now = Date.now();
    this.page = Math.min(this.page, Math.max(0, Math.ceil(matches.length / PAGE) - 1));
    const start = this.page * PAGE, day = agendaDay(this.day ?? now);
    root.innerHTML = '<p class="muted small" role="status">' +
      (matches.length ? matches.length + (matches.length === 1 ? " event." : " events.") : "No events for this day and filters.") +
      (this.index.truncated ? " This day is too large to show in full." : "") +
      ' Only schedules loaded in the TV guide are included.</p>' +
      '<div class="agenda-cards">' + matches.slice(start, start + PAGE).map(row => {
        const { broadcasts, title, key } = row;
        const first = broadcasts[0].show;
        const when = (first.start < day.start ? date(first.start) + " · " : "") + time(first.start);
        const label = broadcasts.length === 1 ? broadcasts[0].station.label : broadcasts.length + " channels";
        const league = row.labels.find(l => l.kind === "league");
        const statusRow = broadcasts.find(b => this.live(b, now)) ?? broadcasts.find(b => this.fresh(b, now));
        const info = statusRow ? status(statusRow, now) : "Check the TV guide";
        return '<button type="button" class="live-match" data-action="live-agenda-event" data-index="' + key + '">' +
          '<span>' + (this.pinned(row) ? "Pinned · " : "") + html(when + " · " + info) + '</span>' +
          '<strong>' + html(displayEvent(title)) + '</strong><span>' + html((league ? displayEvent(league.name) + " · " : "") + label) + '</span></button>';
      }).join("") + '</div>' + paging(matches.length, start) + button("guide", "Open TV guide");
  }

  search(input: HTMLInputElement): void {
    const value = input.value.slice(0, 80);
    if (this.choosing && input.id === "agenda-channel") { this.channel = value; this.channelPage = 0; }
    else if (!this.selected && input.id === "agenda-team") { this.team = value; this.page = 0; }
    else if (!this.selected && input.id === "agenda-league") { this.league = value; this.page = 0; }
    else return;
    this.paintRows();
  }

  handle(node: HTMLElement): "back" | "guide" | LiveGuideChannel | undefined {
    if (!this.body.contains(node) || document.hidden) return;
    const op = node.dataset.action?.slice("live-agenda-".length), index = node.dataset.index;
    const selected = this.selected, now = Date.now();
    this.note = "";
    if (["follow", "choose", "remove", "open"].includes(op ?? "") && this.memory.editable && !this.memory.current()) {
      this.refresh(true);
      return;
    }
    switch (op) {
      case "back":
        if (this.choosing) { this.choosing = false; this.paint(); this.focus("correct"); return; }
        if (!selected) return "back";
        this.selected = undefined;
        this.paint();
        this.focus("event", selected.key);
        return;
      case "guide": return "guide";
      case "prev-day": case "today": case "next-day":
        this.day = op === "today" ? undefined : agendaDay(this.day ?? now, op === "prev-day" ? -1 : 1).start;
        this.page = 0;
        this.refresh();
        return;
      case "following": this.following = !this.following; this.page = 0; break;
      case "reset": this.following = false; this.team = this.league = ""; this.page = 0; break;
      case "next": case "prev": {
        const delta = op === "next" ? 1 : -1;
        if (selected && !this.choosing) {
          this.broadcastPage += delta;
          this.paint();
          const list = this.body.querySelector<HTMLElement>("#agenda-broadcasts");
          (list?.querySelector<HTMLElement>("button") ?? list)?.focus();
          return;
        }
        if (this.choosing) this.channelPage += delta; else this.page += delta;
        this.paintRows();
        this.focus(this.choosing ? "choose" : "event");
        return;
      }
      case "event":
        this.broadcastPage = 0;
        this.selected = this.index.events.find(row => row.key === index);
        this.paint();
        this.focus("back");
        return;
      case "correct":
        this.choosing = true;
        this.channel = "";
        this.channelPage = 0;
        this.paint();
        this.focus("choose");
        return;
      case "follow": {
        const label = selected?.labels[Number(index)];
        if (!label || !this.memory.toggle(label.key)) this.note = "Could not save this follow. Check device storage or remove an old follow.";
        break;
      }
      case "choose": case "remove": {
        if (!selected || (op === "choose" && (!this.choosing || !index || !this.byKey.get(index)?.playable() ||
            !selected.broadcasts.some(row => this.fresh(row, now))))) { this.refresh(); return; }
        if (!this.memory.correct(selected.key, op === "choose" ? index : undefined)) {
          this.note = "Could not save this channel. Check device storage or clear an old correction.";
          break;
        }
        this.choosing = false;
        this.note = op === "choose" ? "Channel saved on this device." : "Channel correction cleared.";
        this.paint();
        this.focus("correct");
        return;
      }
      case "open": {
        const station = index && this.byKey.get(index);
        if (station && selected && station.playable() && this.canOpen(selected, station, now)) return station.channel;
        this.refresh();
        return;
      }
      default: return;
    }
    this.paint();
  }
}
