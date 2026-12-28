import { displayText } from "../lib/displayText";
import { escapeHtml } from "../lib/dom";
import { guideText, type LiveGuideChannel } from "../lib/liveGuide";
import type { LiveGroup, LiveGroupChoices } from "../lib/liveLineup";

const PAGE = 24;
const selector = (op: string, i?: number) =>
  `[data-action="live-group-${op}"]${i === undefined ? "" : `[data-index="${i}"]`}`;

/** The group chooser only receives the already visible projection. Favourites
 * are arranged across playlists without changing membership or recent history. */
export class GroupPicker {
  private body: HTMLElement;
  private groups: LiveGroup[];
  private choices: LiveGroupChoices;
  private favourites: LiveGuideChannel[];
  private original: LiveGuideChannel[];
  private keys: readonly string[];
  private active: string;
  private ordering = false;
  private offset = 0;
  private query = "";
  private back = { offset: 0, query: "" };
  selected?: string;

  constructor(body: HTMLElement, groups: LiveGroup[], choices: LiveGroupChoices, favourites: LiveGuideChannel[],
    keys: readonly string[], active: string) {
    this.body = body;
    this.groups = groups;
    this.choices = choices;
    this.original = favourites;
    this.keys = keys;
    this.favourites = choices.arrange([...favourites]);
    this.active = active;
    const index = groups.findIndex(group => group.key === active);
    if (index >= 0) this.offset = Math.floor(index / PAGE) * PAGE;
    this.render();
    this.focus(index >= 0 ? "choose" : "all", index >= 0 ? index : undefined);
  }

  private focus(action: string, index?: number): void {
    (this.body.querySelector<HTMLElement>(selector(action, index)) ?? this.body.querySelector<HTMLElement>("#live-clear"))?.focus();
  }

  private note(message: string): void {
    this.body.querySelector<HTMLElement>("#live-list-note")!.textContent = message;
  }

  private render(): void {
    const ordering = this.ordering;
    this.body.innerHTML = `<section id="live-editor" aria-labelledby="live-editor-title">
      <div class="live-guide-bar">
        <button class="chip" id="live-clear" type="button" data-action="live-group-back">${ordering ? "Cancel" : "Back to Live"}</button>
        <h2 id="live-editor-title">${ordering ? "Favourite order" : "Channel groups"}</h2>
      </div>
      <p class="small muted">${ordering ? "Reorder your visible favourites on this device. New favourites appear at the end." :
        "Live remembers your last group. One group can also appear on Home when its channels are available there."}</p>
      <div class="live-guide-bar">
        ${ordering ? `<button class="btn-primary" type="button" data-action="live-group-save">Save order</button>
          <button class="chip" type="button" data-action="live-group-reset">Use order added</button>` :
          `<button class="chip" type="button" data-action="live-group-all" aria-pressed="${!this.active}">All channels</button>
          ${this.choices.home ? '<button class="chip" type="button" data-action="live-group-clear">Remove Home row</button>' : ""}
          ${this.favourites.length > 1 ? '<button class="chip" type="button" data-action="live-group-favourites">Arrange favourites</button>' : ""}`}
      </div>
      <p class="small muted" role="status" id="live-list-note"></p>
      ${ordering ? "" : `<input id="live-list-filter" type="search" class="field" placeholder="Find a group" aria-label="Find a group"
        autocomplete="off" spellcheck="false" maxlength="100" value="${escapeHtml(this.query)}">`}
      <div id="live-list-rows"></div>
    </section>`;
    this.draw();
  }

  private draw(): void {
    const query = guideText(this.query);
    const rows = this.ordering ? this.favourites : this.groups;
    const matches = query ? rows.flatMap((row, i) => guideText(row.name).includes(query) ? [i] : []) : undefined;
    const total = matches?.length ?? rows.length, end = Math.min(this.offset + PAGE, total);
    let content = "";
    for (let i = this.offset; i < end; i++) {
      const index = matches?.[i] ?? i;
      const row = rows[index], name = escapeHtml(displayText(row.name));
      const button = (op: string, label: string, pressed?: boolean, disabled = false) =>
        `<button type="button" class="chip" data-action="live-group-${op}" data-index="${index}" aria-label="${label} ${name}"
          ${pressed === undefined ? "" : `aria-pressed="${pressed}"`} ${disabled ? "disabled" : ""}>${label}</button>`;
      const group = "channels" in row ? row : undefined;
      const pinned = group?.key === this.choices.home;
      content += `<div class="live-edit-row" role="listitem" aria-posinset="${i + 1}" aria-setsize="${total}">
        <div class="live-edit-name"><strong><bdi>${name}</bdi></strong>
          <span class="small muted">${group ? group.channels.length + " channels" : "Position " + (index + 1)}</span></div>
        <div class="live-guide-bar">${group ?
          button("choose", "Show", group.key === this.active) + button("pin", pinned ? "Remove from Home" : "Show on Home", pinned) :
          button("up", "Move up", undefined, !index) + button("down", "Move down", undefined, index === total - 1)}</div>
      </div>`;
    }
    this.body.querySelector<HTMLElement>("#live-list-rows")!.innerHTML = `<p class="muted small" role="status">${total
      ? (this.offset + 1) + "–" + end + " of " + total : "No matches."}</p><div role="list">${content}</div>
      ${total > PAGE ? `<div class="live-guide-bar">
        <button type="button" class="chip" data-action="live-group-prev" ${this.offset ? "" : "disabled"}>Previous page</button>
        <button type="button" class="chip" data-action="live-group-next" ${end < total ? "" : "disabled"}>Next page</button>
      </div>` : ""}`;
  }

  search(query: string): void {
    if (this.ordering) return;
    this.query = query.slice(0, 100);
    this.offset = 0;
    this.draw();
  }

  handle(node: HTMLElement): boolean {
    if (!this.body.contains(node) || node.hasAttribute("disabled")) return false;
    const action = node.dataset.action?.slice("live-group-".length);
    const index = Number(node.dataset.index), group = this.groups[index];
    const fail = () => this.note("Could not save on this device. Check available storage and try again.");
    if (action === "prev" || action === "next") {
      this.offset += action === "prev" ? -PAGE : PAGE;
      this.draw();
      this.focus(this.ordering ? this.offset ? "up" : "down" : "choose", this.offset);
    } else if (this.ordering) {
      if (action === "up" || action === "down") {
        const to = index + (action === "up" ? -1 : 1), rows = this.favourites;
        if (!rows[index] || !rows[to]) return false;
        [rows[index], rows[to]] = [rows[to], rows[index]];
        this.offset = Math.floor(to / PAGE) * PAGE;
        this.draw();
        this.focus(to === 0 ? "down" : to === rows.length - 1 ? "up" : action, to);
      } else if (action === "back" || action === "save" || action === "reset") {
        if ((action === "reset" && !this.choices.save({ favourites: [] })) ||
            (action === "save" && !this.choices.saveFavouriteOrder(this.favourites, this.keys))) {
          fail();
          return false;
        }
        this.ordering = false;
        this.favourites = this.choices.arrange([...this.original]);
        this.offset = this.back.offset;
        this.query = this.back.query;
        this.render();
        this.focus("favourites");
      }
    } else if (action === "back") return true;
    else if (action === "favourites") {
      this.ordering = true;
      this.back = { offset: this.offset, query: this.query };
      this.offset = 0;
      this.query = "";
      this.render();
      this.focus("down");
    } else if (action === "clear" || action === "pin" && group) {
      const home = action === "clear" || this.choices.home === group.key ? "" : group.key;
      if (this.choices.save({ home })) {
        this.render();
        this.note(home ? "Home row saved on this device." : "Home row removed.");
        if (action === "clear") this.focus("all"); else this.focus("pin", index);
      } else fail();
    } else if (action === "all" || action === "choose" && group) {
      this.selected = action === "all" ? "" : group.key;
      return true;
    }
    return false;
  }
}
