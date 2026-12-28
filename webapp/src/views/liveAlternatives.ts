import { displayText } from "../lib/displayText";
import { escapeHtml } from "../lib/dom";
import { guideText } from "../lib/liveGuide";
import type { LiveAlternatives, AlternativeStation } from "../lib/liveAlternatives";

const PAGE = 24;
const control = (op: string, index?: number) =>
  '[data-action="live-alt-' + op + '"]' + (index === undefined ? "" : '[data-index="' + index + '"]');

/** Like the channel editor, keep a draft until Save and return to the same page on Back. */
export class AlternativeEditor {
  private body: HTMLElement;
  private links: LiveAlternatives;
  private stations: AlternativeStation[];
  private linked: Set<AlternativeStation>;
  private selected = new Set<AlternativeStation>();
  private parents = new Set<AlternativeStation>();
  private from?: AlternativeStation;
  private query = "";
  private offset = 0;
  private previous = { query: "", offset: 0 };
  private matches: AlternativeStation[] = [];

  constructor(body: HTMLElement, links: LiveAlternatives) {
    this.body = body;
    this.links = links;
    this.stations = links.stations;
    this.linked = links.linkedStations();
    this.render();
    this.focus("edit");
  }

  private focus(op: string, index?: number): void {
    (this.body.querySelector<HTMLElement>(control(op, index)) ?? this.body.querySelector<HTMLElement>("#live-clear"))?.focus();
  }

  private render(): void {
    const from = this.from;
    const title = from ? "Backups for " + escapeHtml(displayText(from.channel.name)) : "Channel backups";
    this.body.innerHTML = `<section id="live-editor" aria-labelledby="live-editor-title">
      <div class="live-guide-bar">
        <button type="button" class="chip" data-action="live-alt-back" id="live-clear">${from ? "Back to channels" : "Done"}</button>
        <h2 id="live-editor-title">${title}</h2>
      </div>
      <p class="muted small">${from ? escapeHtml(from.source) + " · Link a backup or unlink an existing channel. Back discards unsaved changes." :
        "Choose a primary channel, then link backups from your visible channels. Only for this profile on this device."}
        Switching opens the channel’s sources. Programmes may differ.</p>
      ${from ? `<div class="live-guide-bar">
        <button type="button" class="btn-primary" data-action="live-alt-save">Save changes</button>
        <button type="button" class="chip" data-action="live-alt-cancel">Cancel</button>
      </div>` : ""}
      <p role="status" id="live-list-note" class="muted small"></p>
      <input id="live-list-filter" class="field" type="search" autocomplete="off" spellcheck="false" maxlength="100"
        placeholder="Find a channel or source" aria-label="Find a channel or source" value="${escapeHtml(this.query)}">
      <div id="live-list-rows"></div>
    </section>`;
    this.filter();
  }

  private filter(): void {
    const query = guideText(this.query), first: AlternativeStation[] = [], rest: AlternativeStation[] = [];
    const linked = this.from ? this.selected : this.linked;
    for (const row of this.stations) {
      if (row === this.from || (query && !guideText(row.channel.name + " " + row.source).includes(query))) continue;
      (linked.has(row) ? first : rest).push(row);
    }
    this.matches = first.concat(rest);
    this.draw();
  }

  private draw(): void {
    const total = this.matches.length, end = Math.min(total, this.offset + PAGE);
    const items = this.matches.slice(this.offset, end).map((row, i) => {
      const name = escapeHtml(displayText(row.channel.name)), source = escapeHtml(row.source);
      const linked = this.selected.has(row);
      const status = this.from ? linked ? this.parents.has(row) ? "Primary" : "Backup" : "" : this.linked.has(row) ? "Linked" : "";
      const label = !this.from ? "Choose" : linked ? "Unlink" : "Link backup";
      return `<div class="live-edit-row" role="listitem" aria-posinset="${this.offset + i + 1}" aria-setsize="${total}">
        <div class="live-edit-name"><strong><bdi>${name}</bdi></strong>
          <span class="muted small">${source}${status ? " · " + status : ""}</span></div>
        <button type="button" class="chip${linked ? " selected" : ""}" data-action="live-alt-${this.from ? "toggle" : "edit"}"
          data-index="${row.index}" aria-label="${label} · ${name} · ${source}" ${this.from ? 'aria-pressed="' + linked + '"' : ""}>${label}</button>
      </div>`;
    }).join("");
    const range = total ? `${this.offset + 1}–${end} of ${total} channels` : this.query ? "No matches." :
      "Load more channels or check visible playlists. Backups need a channel with its own details and sources.";
    this.body.querySelector<HTMLElement>("#live-list-rows")!.innerHTML = `<p class="muted small" role="status">${range}</p>
      <div role="list">${items}</div>${total > PAGE ? `<div class="live-guide-bar">
        <button type="button" class="chip" data-action="live-alt-prev" ${this.offset ? "" : "disabled"}>Previous page</button>
        <button type="button" class="chip" data-action="live-alt-next" ${end < total ? "" : "disabled"}>Next page</button>
      </div>` : ""}`;
  }

  search(text: string): void {
    if (!this.links.current()) return;
    this.offset = 0;
    this.query = text.slice(0, 100);
    this.filter();
  }

  handle(node: HTMLElement): boolean | "saved" {
    if (!this.body.contains(node) || node.hasAttribute("disabled")) return false;
    const action = node.dataset.action;
    if (!this.links.current() || action === "live-alt-cancel") return true;
    const row = this.stations[Number(node.dataset.index)];
    if (action === "live-alt-back") {
      if (!this.from) return true;
      const from = this.from;
      this.from = undefined;
      this.selected.clear();
      this.parents.clear();
      this.offset = this.previous.offset;
      this.query = this.previous.query;
      this.render();
      this.focus("edit", from.index);
    } else if (action === "live-alt-edit" && !this.from && row) {
      this.previous = { query: this.query, offset: this.offset };
      this.query = "";
      this.offset = 0;
      this.from = row;
      for (const target of this.links.targets(row.channel)) {
        this.selected.add(target.row);
        if (target.primary) this.parents.add(target.row);
      }
      this.render();
      this.focus("toggle");
    } else if (action === "live-alt-toggle" && this.from && row && row !== this.from) {
      if (!this.selected.delete(row)) this.selected.add(row);
      this.draw();
      this.focus("toggle", row.index);
    } else if (action === "live-alt-save" && this.from) {
      if (this.links.save(this.from, this.selected)) return "saved";
      this.body.querySelector<HTMLElement>("#live-list-note")!.textContent =
        "Could not save channel backups on this device. Check storage or reopen Live.";
      this.focus("save");
    } else if (action === "live-alt-prev" || action === "live-alt-next") {
      const offset = this.offset + (action === "live-alt-next" ? PAGE : -PAGE);
      if (offset < 0 || offset >= this.matches.length) return false;
      this.offset = offset;
      this.draw();
      this.focus(this.from ? "toggle" : "edit");
    }
    return false;
  }
}
