import { displayText } from "../lib/displayText";
import { StationEdit } from "./liveStationEdit";
import { escapeHtml } from "../lib/dom";
import { guideText } from "../lib/liveGuide";
import type { LiveGuideChannel } from "../lib/liveGuide";
import type { LiveDraft, LiveGroup, LiveLineup } from "../lib/liveLineup";

export type LivePlaylist = { label: string; channels: LiveGuideChannel[]; lineup: LiveLineup };

const PAGE = 24;
const action = (name: string) => '[data-action="live-list-' + name + '"]';

/** Only the current page of rows is mounted, even for a playlist with thousands of stations. */
export class LiveEditor {
  private body: HTMLElement;
  private playlists: LivePlaylist[];
  private playlist?: LivePlaylist;
  private draft?: LiveDraft;
  private group: LiveGroup | null = null;
  private offset = 0;
  private query = "";
  private groupQuery = "";
  private groupOffset = 0;
  private form?: StationEdit;
  private opener = "";
  private undo?: LiveDraft;
  private selected = new Set<number>();
  private page: number[] = [];
  private occupied = new Set<number>();
  private inventory: LiveGuideChannel[];

  constructor(body: HTMLElement, playlists: LivePlaylist[], inventory: LiveGuideChannel[]) {
    this.inventory = inventory;
    this.body = body;
    this.playlists = playlists;
    if (playlists.length === 1) this.open(playlists[0]);
    else {
      body.innerHTML = `<section id="live-editor" aria-labelledby="live-editor-title">
        <h2 id="live-editor-title">Choose a playlist</h2>
        <div class="live-guide-bar">
          <button class="chip" type="button" id="live-clear" data-action="live-list-back">Cancel</button>
          ${playlists.map(({ label, channels }, index) =>
            `<button class="chip" type="button" data-action="live-list-source" data-index="${index}">${escapeHtml(label)} · ${channels.length} channels</button>`).join("")}
        </div>
      </section>`;
      body.querySelector<HTMLElement>(action("source"))?.focus();
    }
  }

  private open(playlist: LivePlaylist): void {
    this.playlist = playlist;
    this.draft = playlist.lineup.draft(playlist.channels);
    for (const row of this.inventory) {
      if (row.addonBase !== playlist.channels[0]?.addonBase) for (const n of row.providerNumbers ?? []) this.occupied.add(n);
    }
    for (const other of this.playlists) if (other !== playlist) {
      for (const n of other.lineup.numbers.values()) this.occupied.add(n);
    }
    this.render();
    this.body.querySelector<HTMLElement>(action("new"))?.focus();
  }

  private render(): void {
    const draft = this.draft!, group = this.group;
    const title = group ? group.name : "Manage channels";
    const search = group ? "Find a channel" : "Find a group";
    this.body.innerHTML = `<section id="live-editor" aria-labelledby="live-editor-title">
      <div class="live-guide-bar">
        <button class="chip" type="button" id="live-clear" data-action="live-list-back">${group ? "Back to groups" : "Cancel"}</button>
        <h2 id="live-editor-title">${escapeHtml(displayText(title))}</h2>
      </div>
      <p class="muted small">${escapeHtml(this.playlist!.label)} · Only for this profile on this device. ${group
        ? "Hiding a channel hides it in every group. Shared channels follow the first visible group’s order."
        : "A channel stays visible if another group shows it. Hiding channels does not restrict access."}</p>
      <div class="live-guide-bar">
        <button type="button" class="btn-primary" data-action="live-apply-list">Save changes</button>
        ${group ? "" : `<button type="button" class="chip${draft.hideNew ? " selected" : ""}" data-action="live-list-new"
          aria-pressed="${draft.hideNew}">Hide new groups · ${draft.hideNew ? "On" : "Off"}</button>
          <button type="button" class="chip" data-action="live-list-create">New group</button>
          <button type="button" class="chip" data-action="live-list-prefix">Remove prefix</button>
          <button type="button" class="chip" data-action="live-list-reset">Reset playlist</button>`}
        <button type="button" class="chip" data-action="live-list-undo" ${this.undo ? "" : "disabled"}>Undo</button>
      </div>
      <p class="muted small" role="status" id="live-list-note">${group && draft.groupHidden(group)
        ? "This group is hidden. Show it in Groups to see its channels here in Live." : ""}</p>
      ${group ? "" : this.personal()}
      <input type="search" id="live-list-filter" class="field" placeholder="${search}" aria-label="${search}"
        maxlength="100" autocomplete="off" spellcheck="false" value="${escapeHtml(this.query)}">
      <div id="live-list-rows"></div>
    </section>`;
    this.paintRows();
  }

  private personal(): string {
    const list = this.draft!.collections();
    if (!list.length) return "";
    return `<section aria-labelledby="live-personal"><h3 id="live-personal">Personal groups</h3>
      <p class="small muted">Choose a saved group in Live to show it on Home.</p>
      <div role="list">${list.map((row, i) => {
        const name = escapeHtml(row.name);
        const button = (op: string, label: string, disabled = false) => `<button class="chip" type="button" data-action="live-list-${op}"
          data-index="${i}" aria-label="${label} ${name}" ${disabled ? "disabled" : ""}>${label}</button>`;
        return `<div class="live-edit-row" role="listitem"><div class="live-edit-name"><strong><bdi>${name}</bdi></strong>
          <span class="small muted">${row.follow ? "Following a group" : "Hand-picked"} · ${row.channels.length} visible</span></div>
          <div class="live-guide-bar">${button("custom", "Edit")}${button("remove", "Remove")}
          ${list.length > 1 ? button("raise", "Move up", !i) + button("lower", "Move down", i === list.length - 1) : ""}</div></div>`;
      }).join("")}</div></section><h3>Provider groups</h3>`;
  }

  private focus(selector: string): void {
    (this.body.querySelector<HTMLElement>(selector) ?? this.body.querySelector<HTMLElement>("#live-list-filter"))?.focus();
  }

  private paintRows(focus?: string): void {
    const draft = this.draft!, group = this.group;
    const rows = group ? group.channels : draft.groups;
    const query = guideText(this.query);
    const display = (row: LiveGuideChannel | LiveGroup) =>
      group && "stationKey" in row ? draft.displayName(row, group) : row.name;
    const matches = query ? rows.flatMap((row, i) => guideText(display(row)).includes(query) ? [i] : []) : null;
    const total = matches?.length ?? rows.length;
    if (this.offset >= total) this.offset = Math.max(0, Math.ceil(total / PAGE) - 1) * PAGE;
    const end = Math.min(total, this.offset + PAGE);
    this.page = [];
    const host = this.body.querySelector<HTMLElement>("#live-list-rows")!;
    let content = "";
    for (let i = this.offset; i < end; i++) {
      const index = matches?.[i] ?? i;
      this.page.push(index);
      const row = rows[index], name = escapeHtml(displayText(display(row)));
      const chosen = this.selected.has(index);
      const number = "stationKey" in row && (draft.stationNumber(row) || row.providerNumbers?.[0]);
      const hidden = "channels" in row ? draft.groupHidden(row) : draft.channelHidden(row);
      const label = hidden ? "Show" : "Hide";
      const move = (up: boolean) => `<button type="button" class="chip" data-action="live-list-${up ? "up" : "down"}"
        data-index="${index}" aria-label="Move ${name} ${up ? "up" : "down"}" ${(up ? !index : index === rows.length - 1) ? "disabled" : ""}>
        <span aria-hidden="true">${up ? "↑" : "↓"}</span></button>`;
      content += `<div class="live-edit-row" role="listitem" aria-posinset="${i + 1}" aria-setsize="${total}">
        <div class="live-edit-name"><strong><bdi>${name}</bdi></strong>
          ${number ? `<span class="small muted">Channel ${number}</span>` : ""}
          <span class="muted small">${hidden ? "Hidden" : group && draft.groupHidden(group) ? "Group hidden" : "Shown"}</span></div>
        <div class="live-guide-bar">
          ${"channels" in row ? `<button class="chip" type="button" data-action="live-list-channels" data-index="${index}"
            aria-label="Manage channels in ${name}">Channels (${row.channels.length})</button>` : ""}
          <button class="chip" type="button" data-action="live-list-edit" data-index="${index}" aria-label="Edit ${name}">${group ? "Name &amp; number" : "Rename"}</button>
          ${!group && !hidden ? `<button class="chip" type="button" data-action="live-list-follow" data-index="${index}" aria-label="Follow ${name}">Follow</button>` : ""}
          <button class="chip" type="button" data-action="live-list-select" data-index="${index}" aria-pressed="${chosen}" aria-label="Select ${name}">${chosen ? "Selected" : "Select"}</button>
          <button class="chip" type="button" data-action="live-list-toggle" data-index="${index}" aria-label="${label} ${name}">${label}</button>
          ${!query && rows.length > 1 ? move(true) + move(false) : ""}
        </div>
      </div>`;
    }
    const pagination = total > PAGE ? `<div class="live-guide-bar">
      <button class="chip" type="button" data-action="live-list-prev" ${this.offset ? "" : "disabled"}>Previous page</button>
      <button class="chip" type="button" data-action="live-list-next" ${end < total ? "" : "disabled"}>Next page</button></div>` : "";
    host.innerHTML = `<p class="muted small" role="status">${total ? `${this.offset + 1}–${end} of ${total} ${group ? "channels" : "groups"}` : "No matches."}
      ${query ? "Clear the search to reorder." : ""}</p>
      <div class="live-guide-bar">
        ${total ? '<button class="chip" type="button" data-action="live-list-page">Select page</button>' : ""}
        ${this.selected.size ? `<span class="small" role="status">${this.selected.size} selected</span>
          <button class="chip" type="button" data-action="live-list-show-selected">Show selected</button>
          <button class="chip" type="button" data-action="live-list-hide-selected">Hide selected</button>
          <button class="chip" type="button" data-action="live-list-unselect">Clear selection</button>` : ""}
      </div>
      <div role="list">${content}</div>${pagination}`;
    if (focus) (host.querySelector<HTMLElement>(focus) ?? host.querySelector<HTMLElement>(action("toggle")))?.focus();
  }

  search(value: string): void {
    if (!this.draft) return;
    if (this.form) return this.form.search(value);
    this.query = value.slice(0, 100);
    this.offset = 0;
    this.paintRows();
  }

  /** A true result returns to the previously active Live surface. */
  handle(node: HTMLElement): boolean {
    if (!this.body.contains(node) || node.hasAttribute("disabled")) return false;
    const op = node.dataset.action, index = Number(node.dataset.index);
    const draft = this.draft, group = this.group;
    if (op === "live-list-source" && this.playlists[index]) this.open(this.playlists[index]);
    if (this.form) {
      const before = op === "live-list-accept" ? draft?.snapshot() : undefined;
      const result = this.form.handle(node);
      if (result === "applied") this.undo = before;
      if (result) {
        this.form = undefined;
        this.render();
        this.focus(this.opener);
      }
      return false;
    }
    if (op === "live-list-back" && !group) return true;
    if (!draft || !this.playlist) return false;
    const edit = op?.slice("live-list-".length);
    const selector = (name: string, i = index) => action(name) + (Number.isInteger(i) ? '[data-index="' + i + '"]' : "");
    if (edit === "prefix" || edit === "create" || edit === "follow" || edit === "edit" || edit === "custom") {
      this.opener = selector(edit);
      this.form = new StationEdit(this.body, draft, edit === "prefix" ? { kind: "prefix" } :
        edit === "edit" ? group ? { kind: "station", row: group.channels[index], group }
          : { kind: "rename", group: draft.groups[index] } :
        { kind: "personal", follow: edit === "follow" ? draft.groups[index] : undefined,
          existing: edit === "custom" ? draft.collections()[index] : undefined }, this.occupied);
      return false;
    }
    if (edit === "select" || edit === "page" || edit === "unselect") {
      if (edit === "unselect") this.selected.clear();
      else if (edit === "page") this.page.forEach(i => this.selected.add(i));
      else if (!this.selected.delete(index)) this.selected.add(index);
      this.paintRows(edit === "unselect" ? action("page") : selector(edit));
      return false;
    }
    if (edit === "remove" || edit === "raise" || edit === "lower") {
      const row = draft.collections()[index];
      if (!row) return false;
      this.undo = draft.snapshot();
      const step = edit === "raise" ? -1 : 1;
      if (edit === "remove") draft.removeCollection(row.key);
      else draft.moveCollection(index, step);
      this.render();
      this.focus(edit === "remove" ? action("undo") : selector("custom", index + step));
      return false;
    }
    if (edit === "show-selected" || edit === "hide-selected") {
      this.undo = draft.snapshot();
      const hide = edit === "hide-selected";
      for (const i of this.selected) {
        if (group) {
          const row = group.channels[i];
          if (row && draft.channelHidden(row) !== hide) draft.toggleChannel(row);
        } else {
          const row = draft.groups[i];
          if (row && draft.groupHidden(row) !== hide) draft.toggleGroup(row);
        }
      }
      this.selected.clear();
      this.render();
      this.focus(action("undo"));
      return false;
    }
    if (edit === "undo" && this.undo) {
      this.draft = this.undo;
      this.group = this.undo.groups.find(g => g.key === group?.key) ?? null;
      this.undo = undefined;
      this.selected.clear();
      this.render();
      this.focus(action("toggle"));
      return false;
    }
    if (op === "live-apply-list") {
      if (this.playlist.lineup.save(draft)) return true;
      this.body.querySelector<HTMLElement>("#live-list-note")!.textContent =
        "Could not save changes on this device. Check available storage and try again.";
      this.body.querySelector<HTMLElement>('[data-action="live-apply-list"]')?.focus();
    } else if (op === "live-list-back" && group) {
      const back = draft.groups.indexOf(group);
      this.group = null;
      this.selected.clear();
      this.query = this.groupQuery;
      this.offset = this.groupOffset;
      this.render();
      this.body.querySelector<HTMLElement>(action("channels") + '[data-index="' + back + '"]')?.focus();
    } else if (op === "live-list-channels" && !group && draft.groups[index]) {
      this.selected.clear();
      this.group = draft.groups[index];
      this.groupQuery = this.query;
      this.groupOffset = this.offset;
      this.query = "";
      this.offset = 0;
      this.render();
      this.body.querySelector<HTMLElement>(action("toggle"))?.focus();
    } else if (op === "live-list-new" || op === "live-list-reset") {
      this.undo = draft.snapshot();
      this.selected.clear();
      const reset = op === "live-list-reset";
      if (reset) {
        this.draft = draft.reset();
        this.offset = 0;
        this.query = "";
      } else draft.toggleNew();
      this.render();
      this.body.querySelector<HTMLElement>("#live-list-note")!.textContent = reset
        ? "Save changes to restore provider names, numbers and order, show hidden channels and remove personal groups."
        : draft.hideNew ? "Groups first seen after this change will be hidden." : "New groups will be shown.";
      this.body.querySelector<HTMLElement>(action(reset ? "reset" : "new"))?.focus();
    } else if (op === "live-list-next" || op === "live-list-prev") {
      this.offset += op === "live-list-next" ? PAGE : -PAGE;
      this.paintRows(action("toggle"));
    } else if (op === "live-list-toggle") {
      if (!(group ? group.channels : draft.groups)[index]) return false;
      this.undo = draft.snapshot();
      if (group) draft.toggleChannel(group.channels[index]);
      else draft.toggleGroup(draft.groups[index]);
      this.render();
      this.focus(selector("toggle"));
    } else if (op === "live-list-up" || op === "live-list-down") {
      const step = op === "live-list-up" ? -1 : 1;
      this.selected.clear();
      this.undo = draft.snapshot();
      draft.move(group, index, step);
      const to = index + step;
      this.offset = Math.floor(to / PAGE) * PAGE;
      const edge = !to || to === (group ? group.channels : draft.groups).length - 1;
      this.render();
      this.focus(selector(edge ? "toggle" : step === -1 ? "up" : "down", to));
    }
    return false;
  }
}
