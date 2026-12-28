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

  constructor(body: HTMLElement, playlists: LivePlaylist[]) {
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
        <h2 id="live-editor-title">${escapeHtml(title)}</h2>
      </div>
      <p class="muted small">${escapeHtml(this.playlist!.label)} · Only for this profile on this device. ${group
        ? "Hiding a channel hides it in every group. Shared channels follow the first visible group’s order."
        : "A channel stays visible if another group shows it. Hiding channels does not restrict access."}</p>
      <div class="live-guide-bar">
        <button type="button" class="btn-primary" data-action="live-apply-list">Save changes</button>
        ${group ? "" : `<button type="button" class="chip${draft.hideNew ? " selected" : ""}" data-action="live-list-new"
          aria-pressed="${draft.hideNew}">Hide new groups · ${draft.hideNew ? "On" : "Off"}</button>
          <button type="button" class="chip" data-action="live-list-reset">Reset playlist</button>`}
      </div>
      <p class="muted small" role="status" id="live-list-note">${group && draft.groupHidden(group)
        ? "This group is hidden. Show it in Groups to see its channels here in Live." : ""}</p>
      <input type="search" id="live-list-filter" class="field" placeholder="${search}" aria-label="${search}"
        maxlength="100" autocomplete="off" spellcheck="false" value="${escapeHtml(this.query)}">
      <div id="live-list-rows"></div>
    </section>`;
    this.paintRows();
  }

  private paintRows(focus?: string): void {
    const draft = this.draft!, group = this.group;
    const rows = group ? group.channels : draft.groups;
    const query = guideText(this.query);
    const display = (row: LiveGuideChannel | LiveGroup) =>
      group && "stationKey" in row ? row.groups?.get(group.label)?.name ?? row.name : row.name;
    const matches = query ? rows.flatMap((row, i) => guideText(display(row)).includes(query) ? [i] : []) : null;
    const total = matches?.length ?? rows.length;
    const end = Math.min(total, this.offset + PAGE);
    const host = this.body.querySelector<HTMLElement>("#live-list-rows")!;
    let content = "";
    for (let i = this.offset; i < end; i++) {
      const index = matches?.[i] ?? i;
      const row = rows[index], name = escapeHtml(display(row));
      const hidden = "channels" in row ? draft.groupHidden(row) : draft.channelHidden(row);
      const label = hidden ? "Show" : "Hide";
      const move = (up: boolean) => `<button type="button" class="chip" data-action="live-list-${up ? "up" : "down"}"
        data-index="${index}" aria-label="Move ${name} ${up ? "up" : "down"}" ${(up ? !index : index === rows.length - 1) ? "disabled" : ""}>
        <span aria-hidden="true">${up ? "↑" : "↓"}</span></button>`;
      content += `<div class="live-edit-row" role="listitem" aria-posinset="${i + 1}" aria-setsize="${total}">
        <div class="live-edit-name"><strong>${name}</strong>
          <span class="muted small">${hidden ? "Hidden" : group && draft.groupHidden(group) ? "Group hidden" : "Shown"}</span></div>
        <div class="live-guide-bar">
          ${"channels" in row ? `<button class="chip" type="button" data-action="live-list-channels" data-index="${index}"
            aria-label="Manage channels in ${name}">Channels (${row.channels.length})</button>` : ""}
          <button class="chip" type="button" data-action="live-list-toggle" data-index="${index}" aria-label="${label} ${name}">${label}</button>
          ${!query && rows.length > 1 ? move(true) + move(false) : ""}
        </div>
      </div>`;
    }
    const pagination = total > PAGE ? `<div class="live-guide-bar">
      <button class="chip" type="button" data-action="live-list-prev" ${this.offset ? "" : "disabled"}>Previous page</button>
      <button class="chip" type="button" data-action="live-list-next" ${end < total ? "" : "disabled"}>Next page</button></div>` : "";
    host.innerHTML = `<p class="muted small" role="status">${total ? `${this.offset + 1}–${end} of ${total} ${group ? "channels" : "groups"}` : "No matches."}
      ${query ? "Clear the search to reorder." : ""}</p><div role="list">${content}</div>${pagination}`;
    if (focus) (host.querySelector<HTMLElement>(focus) ?? host.querySelector<HTMLElement>(action("toggle")))?.focus();
  }

  search(value: string): void {
    if (!this.draft) return;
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
    if (op === "live-list-back" && !group) return true;
    if (!draft || !this.playlist) return false;
    if (op === "live-apply-list") {
      if (this.playlist.lineup.save(draft)) return true;
      this.body.querySelector<HTMLElement>("#live-list-note")!.textContent =
        "Could not save changes on this device. Check available storage and try again.";
      this.body.querySelector<HTMLElement>('[data-action="live-apply-list"]')?.focus();
    } else if (op === "live-list-back" && group) {
      const back = draft.groups.indexOf(group);
      this.group = null;
      this.query = this.groupQuery;
      this.offset = this.groupOffset;
      this.render();
      this.body.querySelector<HTMLElement>(action("channels") + '[data-index="' + back + '"]')?.focus();
    } else if (op === "live-list-channels" && !group && draft.groups[index]) {
      this.group = draft.groups[index];
      this.groupQuery = this.query;
      this.groupOffset = this.offset;
      this.query = "";
      this.offset = 0;
      this.render();
      this.body.querySelector<HTMLElement>(action("toggle"))?.focus();
    } else if (op === "live-list-new" || op === "live-list-reset") {
      const reset = op === "live-list-reset";
      if (reset) {
        this.draft = draft.reset();
        this.offset = 0;
        this.query = "";
      } else draft.toggleNew();
      this.render();
      this.body.querySelector<HTMLElement>("#live-list-note")!.textContent = reset
        ? "Save changes to show all groups and channels in playlist order."
        : draft.hideNew ? "Groups first seen after this change will be hidden." : "New groups will be shown.";
      this.body.querySelector<HTMLElement>(action(reset ? "reset" : "new"))?.focus();
    } else if (op === "live-list-next" || op === "live-list-prev") {
      this.offset += op === "live-list-next" ? PAGE : -PAGE;
      this.paintRows(action("toggle"));
    } else if (op === "live-list-toggle") {
      if (!(group ? group.channels : draft.groups)[index]) return false;
      if (group) draft.toggleChannel(group.channels[index]);
      else draft.toggleGroup(draft.groups[index]);
      this.paintRows(action("toggle") + '[data-index="' + index + '"]');
    } else if (op === "live-list-up" || op === "live-list-down") {
      const step = op === "live-list-up" ? -1 : 1;
      draft.move(group, index, step);
      const to = index + step;
      this.offset = Math.floor(to / PAGE) * PAGE;
      const edge = !to || to === (group ? group.channels : draft.groups).length - 1;
      this.paintRows(action(edge ? "toggle" : step === -1 ? "up" : "down") + '[data-index="' + to + '"]');
    }
    return false;
  }
}
