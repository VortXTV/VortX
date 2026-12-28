import { escapeHtml } from "../lib/dom";
import { guideText, type LiveGuideChannel } from "../lib/liveGuide";
import type { LiveDraft, LiveGroup, PersonalGroup } from "../lib/liveLineup";

const PAGE = 24;
type Form = { kind: "station"; row: LiveGuideChannel; group: LiveGroup } | { kind: "rename"; group: LiveGroup } |
  { kind: "prefix" } | { kind: "personal"; existing?: PersonalGroup; follow?: LiveGroup };

/** A nested form is tentative even within the playlist draft. Back never applies a field. */
export class StationEdit {
  private body: HTMLElement;
  private draft: LiveDraft;
  private form: Form;
  private name: HTMLInputElement;
  private number?: HTMLInputElement;
  private visible: LiveGuideChannel[] = [];
  private sources: LiveGroup[] = [];
  private selected = new Set<LiveGuideChannel>();
  private follow?: LiveGroup;
  private mode: "pick" | "order" | "follow" = "pick";
  private offset = 0;
  private query = "";
  private occupied: ReadonlySet<number>;
  private preview?: string;

  constructor(body: HTMLElement, draft: LiveDraft, form: Form, occupied: ReadonlySet<number>) {
    this.body = body;
    this.draft = draft;
    this.form = form;
    this.occupied = occupied;
    const prefix = form.kind === "prefix", personal = form.kind === "personal";
    const title = prefix ? "Remove a channel prefix" : form.kind === "station" ? draft.displayName(form.row, form.group) :
      form.kind === "rename" ? form.group.name : form.existing ? "Edit personal group" : "New personal group";
    const hint = prefix ? "Remove matching text from the start of provider names. Custom names and empty results stay unchanged." :
      personal ? "Follow a provider group as it changes, or pick visible channels in the order you want." :
      "Leave a field empty to use the provider setting. These changes apply to this playlist on this device.";
    const value = prefix ? draft.prefix : form.kind === "station" ? draft.stationName(form.row) : form.kind === "rename"
      ? draft.groupName(form.group) : form.existing?.name ?? "";
    body.innerHTML = `<section id="live-editor" aria-labelledby="live-editor-title">
      <div class="live-guide-bar">
        <button class="chip" type="button" id="live-clear" data-action="live-list-back">Cancel</button>
        <h2 id="live-editor-title"><bdi>${escapeHtml(title)}</bdi></h2>
      </div>
      <p class="small muted">${hint}</p>
      <div class="live-guide-bar live-edit-fields">
        <label>${prefix ? "Prefix to remove" : form.kind === "station" ? "Channel name" : "Group name"}
          <input type="text" class="field" id="live-list-name" autocomplete="off" spellcheck="false" maxlength="${prefix ? 32 : 80}"></label>
        ${form.kind === "station" ? `<label>Channel number (1–9999)
          <input type="text" class="field" id="live-list-number" inputmode="numeric" maxlength="4" autocomplete="off"></label>` : ""}
      </div>
      <div class="live-guide-bar">
        ${prefix ? '<button class="chip" type="button" data-action="live-list-preview">Preview</button>' : ""}
        <button class="btn-primary" type="button" data-action="live-list-accept">Apply to draft</button>
        ${personal ? "" : '<button class="chip" type="button" data-action="live-list-default">Restore defaults</button>'}
      </div>
      <p class="small muted" role="status" id="live-list-note"></p>
      ${personal ? `<div class="live-guide-bar" id="live-pick-mode"></div>
        <input id="live-list-filter" type="search" class="field" aria-label="Filter choices" placeholder="Filter choices"
          autocomplete="off" spellcheck="false" maxlength="100">
        <div id="live-list-rows"></div>` : ""}
    </section>`;
    this.name = body.querySelector<HTMLInputElement>("#live-list-name")!;
    this.name.value = value;
    if (form.kind === "station") {
      this.number = body.querySelector<HTMLInputElement>("#live-list-number")!;
      this.number.value = draft.stationNumber(form.row);
    }
    if (personal) {
      this.visible = draft.visible();
      const admitted = new Set(this.visible);
      this.sources = draft.groups.filter(g => !draft.groupHidden(g) && g.channels.some(row => admitted.has(row)));
      this.follow = form.follow ?? this.sources.find(g => g.key === form.existing?.follow);
      this.mode = form.follow || form.existing?.follow ? "follow" : "pick";
      this.selected = new Set(form.existing?.channels);
      this.draw();
    }
    this.name.focus();
  }

  private note(text: string): void { this.body.querySelector<HTMLElement>("#live-list-note")!.textContent = text; }

  search(text: string): void {
    if (this.form.kind !== "personal") return;
    this.offset = 0;
    this.query = text.slice(0, 100);
    this.draw();
  }

  private draw(focus?: string, index?: number): void {
    const following = this.mode === "follow", ordering = this.mode === "order";
    const mode = (id: string, title: string) => `<button class="chip" type="button" data-action="live-list-mode-${id}"
      aria-pressed="${this.mode === id}">${title}</button>`;
    this.body.querySelector<HTMLElement>("#live-pick-mode")!.innerHTML =
      mode("pick", "Pick channels") + mode("order", "In order (" + this.selected.size + ")") + mode("follow", "Follow group");
    const rows = following ? this.sources : ordering ? [...this.selected] : this.visible;
    const query = guideText(this.query);
    const title = (row: LiveGuideChannel | LiveGroup) => "channels" in row ? row.name : this.draft.displayName(row);
    const indexes = query ? rows.flatMap((row, i) => guideText(title(row)).includes(query) ? [i] : []) : undefined;
    const total = indexes?.length ?? rows.length, end = Math.min(total, this.offset + PAGE);
    let markup = "";
    for (let i = this.offset; i < end; i++) {
      const index = indexes?.[i] ?? i, row = rows[index], name = escapeHtml(title(row));
      const pressed = "channels" in row ? row === this.follow : this.selected.has(row);
      const move = (up: boolean) => `<button type="button" class="chip" data-index="${index}"
        data-action="live-list-pick-${up ? "up" : "down"}" aria-label="Move ${name} ${up ? "up" : "down"}"
        ${up ? index === 0 ? "disabled" : "" : index === total - 1 ? "disabled" : ""}>${up ? "↑" : "↓"}</button>`;
      const action = following ? pressed ? "Following" : "Follow" : pressed ? "Remove" : "Add";
      markup += `<div class="live-edit-row" role="listitem" aria-posinset="${i + 1}" aria-setsize="${total}">
        <strong class="live-edit-name"><bdi>${name}</bdi></strong>
        ${ordering && !query ? move(true) + move(false) : ""}
        <button class="chip" type="button" data-action="live-list-pick" data-index="${index}"
          aria-pressed="${pressed}" aria-label="${action} ${name}">${action}</button></div>`;
    }
    this.body.querySelector<HTMLElement>("#live-list-rows")!.innerHTML = `<p class="small muted" role="status">${total
      ? (this.offset + 1) + "–" + end + " of " + total : ordering ? "Pick channels to put them in order." : "No matches."}
      ${following ? this.follow ? "Following " + escapeHtml(this.follow.name) : "Choose a visible group." : this.selected.size + " selected."}
      ${ordering && query ? "Clear the search to reorder." : ""}</p>
      <div role="list">${markup}</div>
      ${total > PAGE ? `<div class="live-guide-bar">
        <button class="chip" type="button" data-action="live-list-prev" ${this.offset ? "" : "disabled"}>Previous page</button>
        <button class="chip" type="button" data-action="live-list-next" ${end < total ? "" : "disabled"}>Next page</button>
      </div>` : ""}`;
    if (focus) (this.body.querySelector<HTMLElement>(`[data-action="live-list-${focus}"]${index === undefined ? "" : `[data-index="${index}"]`}`)
      ?? this.body.querySelector<HTMLElement>('[data-action="live-list-pick"]') ?? this.name).focus();
  }

  handle(node: HTMLElement): "cancel" | "applied" | undefined {
    const action = node.dataset.action?.slice("live-list-".length), index = Number(node.dataset.index);
    const form = this.form, draft = this.draft;
    if (action === "back") return "cancel";
    if (action === "default") {
      this.name.value = "";
      if (this.number) this.number.value = "";
      this.note("Apply to draft to restore the defaults.");
      this.name.focus();
    } else if (action === "preview" && form.kind === "prefix") {
      this.preview = this.name.value;
      this.note(draft.preview(this.preview));
    } else if (action === "accept") {
      const value = this.name.value;
      if (form.kind === "prefix" && value && this.preview !== value) {
        this.note("Preview the new prefix before applying.");
        this.body.querySelector<HTMLElement>('[data-action="live-list-preview"]')?.focus();
        return;
      }
      const issue = form.kind === "station" ? draft.editStation(form.row, value, this.number!.value, this.occupied) :
        form.kind === "rename" ? draft.rename(form.group, value) : form.kind === "prefix" ? draft.setPrefix(value) :
        this.mode === "follow" && !this.follow ? "Choose a visible group." :
        draft.setCollection(form.existing?.key, value, this.mode === "follow" ? this.follow! : [...this.selected]);
      if (!issue) return "applied";
      this.note(issue);
      (issue.includes("number") && this.number || this.name).focus();
    } else if (form.kind === "personal") {
      if (action === "mode-follow" || action === "mode-pick" || action === "mode-order") {
        this.mode = action === "mode-follow" ? "follow" : action === "mode-pick" ? "pick" : "order";
        this.body.querySelector<HTMLInputElement>("#live-list-filter")!.value = this.query = "";
        this.offset = 0;
        this.draw(action);
      } else if (action === "prev" || action === "next") {
        this.offset += action === "next" ? PAGE : -PAGE;
        this.draw("pick");
      } else if (action === "pick") {
        if (this.mode === "follow") this.follow = this.sources[index];
        else {
          const row = this.mode === "order" ? [...this.selected][index] : this.visible[index];
          if (!row) return;
          if (!this.selected.delete(row)) this.selected.add(row);
          if (this.mode === "order" && this.offset && this.selected.size <= this.offset) this.offset -= PAGE;
        }
        this.draw("pick", index);
      } else if ((action === "pick-up" || action === "pick-down") && this.mode === "order") {
        const list = [...this.selected], to = index + (action === "pick-up" ? -1 : 1);
        if (!list[index] || !list[to]) return;
        [list[index], list[to]] = [list[to], list[index]];
        this.selected = new Set(list);
        this.offset = Math.floor(to / PAGE) * PAGE;
        this.draw(!to || to === list.length - 1 ? "pick" : action, to);
      }
    }
  }
}
