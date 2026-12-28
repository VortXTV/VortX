import { displayText } from "../lib/displayText";
import { escapeHtml } from "../lib/dom";
import { guideText } from "../lib/liveGuide";
import { acceptsOnDemand, onDemandCorrections, onDemandGroups, type OnDemandGroup, type onDemandCatalogue } from "../lib/liveOnDemand";
import { forgetOnDemandVisit, openOnDemand } from "../lib/onDemandVisit";

const pageSize = 24;
type Catalogue = ReturnType<typeof onDemandCatalogue>;
type Filter = "all" | "movies" | "series";
const label = (type: string) => type === "movie" ? "Movie" : "Series";
const control = (name: string, text: string, index?: number, pressed?: boolean) =>
  `<button type="button" class="chip" data-action="live-vod-${name}"${name === "back" ? ' id="live-clear"' : ""}
    ${index === undefined ? "" : 'data-index="' + index + '"'}${pressed === undefined ? "" : ' aria-pressed="' + pressed + '"'}>${escapeHtml(text)}</button>`;

/** The guide remains mounted behind this browser. Each rail advances only
 * on request, and an explicit source choice opens that installation alone. */
export class OnDemandBrowser {
  private body: HTMLElement;
  private catalogue: Catalogue;
  private admitted: () => boolean;
  private controller = new AbortController();
  private mode: Filter = "all";
  private query = "";
  private offset = 0;
  private loading = false;
  private started = new Set<number>();
  private corrections = onDemandCorrections();
  private allowEdits: boolean;
  get storageKey() { return this.corrections?.key; }
  private groups: OnDemandGroup[] = [];
  private selected?: OnDemandGroup;
  private review = false;
  private source = 0;
  private opened = false;

  constructor(body: HTMLElement, catalogue: Catalogue, admitted: () => boolean, allowEdits: boolean) {
    this.allowEdits = allowEdits;
    this.body = body;
    this.catalogue = catalogue;
    this.admitted = admitted;
    this.list();
    this.focus("back");
  }

  current() {
    return !this.controller.signal.aborted && this.body.isConnected && this.admitted() && this.catalogue.current() &&
      (!this.corrections || this.corrections.current());
  }
  dispose() { this.controller.abort(); forgetOnDemandVisit(); }

  returning() { return this.opened; }

  resume() {
    this.opened = false;
    forgetOnDemandVisit();
    if (this.selected) this.focus("open", this.source);
    else this.focus("back");
  }

  private focus(action: string, index?: number) {
    const selector = `[data-action="live-vod-${action}"]` + (index === undefined ? "" : `[data-index="${index}"]`);
    (this.body.querySelector<HTMLElement>(selector) ?? this.body.querySelector<HTMLElement>("#live-clear"))?.focus();
  }

  async load(index?: number) {
    if (this.loading || this.selected || !this.current()) return;
    const rails = this.catalogue.rails;
    const batch = index !== undefined ? [index] : rails.flatMap((_, i) => this.started.has(i) ? [] : [i]).slice(0, 8);
    this.loading = true;
    this.draw();
    const current = () => this.current() && location.hash.startsWith("#/live");
    await Promise.all(batch.map(async i => {
      const rail = rails[i];
      if (!rail || rail.cursor.done || rail.blocked()) return;
      this.started.add(i);
      await rail.cursor.read(current, this.controller.signal);
    }));
    if (!current()) return;
    this.loading = false;
    this.draw();
  }

  private list() {
    this.review = false;
    this.selected = undefined;
    this.body.innerHTML = `<section id="live-editor" aria-labelledby="live-editor-title">
      <div class="live-guide-bar">${control("back", "Back to Live")}<h2 id="live-editor-title">On demand</h2></div>
      <p class="small muted">Movies and series from installed catalogues. Choose a title to compare sources.</p>
      <div class="live-guide-bar">
        ${control("all", "All titles", undefined, this.mode === "all")}
        ${control("movies", "Movies", undefined, this.mode === "movies")}
        ${control("series", "Series", undefined, this.mode === "series")}
        <input type="search" class="field" id="live-list-filter" aria-label="Find a title or source" placeholder="Find a title or source"
          maxlength="100" autocomplete="off" spellcheck="false" value="${escapeHtml(this.query)}">
      </div>
      <div id="live-list-rows"></div>
    </section>`;
    this.draw();
  }

  private draw() {
    const needle = guideText(this.query);
    this.groups = onDemandGroups(this.catalogue.rows(), this.corrections?.separate).filter(group =>
      group.rows.some(row => (this.mode === "all" || row.item.type === (this.mode === "movies" ? "movie" : "series")) &&
        (!needle || guideText(displayText(row.item.name) + " " + row.label).includes(needle))));
    const size = this.groups.length;
    if (this.offset >= size) this.offset = Math.max(0, Math.ceil(size / pageSize) - 1) * pageSize;
    const end = Math.min(size, this.offset + pageSize);
    const range = this.loading ? "Loading catalogues…" : size ? `${this.offset + 1}–${end} of ${size} titles` :
      needle ? "No matching titles." : "No eligible titles in the loaded catalogues.";
    const titles = this.groups.slice(this.offset, end).map(({ rows }, i) => {
      const { item, facts, label: provider } = rows[0];
      const sub = [label(item.type), facts.year, rows.length > 1 ? rows.length + " sources" : provider].filter(Boolean).join(" · ");
      return `<div role="listitem" aria-posinset="${this.offset + i + 1}" aria-setsize="${size}">
        <button class="live-edit-row live-vod-title" type="button" data-action="live-vod-title" data-index="${this.offset + i}">
          <span class="live-edit-name"><strong><bdi>${escapeHtml(displayText(item.name))}</bdi></strong>
            <span class="muted small">${escapeHtml(sub)}</span></span>
        </button></div>`;
    }).join("");
    const more = this.catalogue.rails.map((rail, i) => {
      if (!this.started.has(i)) return "";
      const title = rail.label + " · " + label(rail.type) + " · Catalogue " + (i + 1);
      if (rail.blocked()) return `<p class="muted small">${escapeHtml(title)} is unavailable.</p>`;
      if (rail.cursor.done) return "";
      return control("more", (rail.cursor.failed ? "Retry" : "Load more") + " · " + title, i);
    }).join("");
    const later = this.started.size < this.catalogue.rails.length;
    this.body.querySelector<HTMLElement>("#live-list-rows")!.innerHTML = `
      <p role="status" class="muted small">${range}</p>
      ${this.loading ? "" : `<div class="live-vod-grid" role="list">${titles}</div><div class="live-guide-bar">
        ${this.offset ? control("prev", "Previous page") : ""}${end < size ? control("next", "Next page") : ""}
        ${more}${later ? control("batch", "Load more catalogues") : ""}</div>`}`;
  }

  search(value: string) {
    if (!this.selected && this.current()) {
      this.query = value.slice(0, 100);
      this.offset = 0;
      this.draw();
    }
  }

  private compare(group: OnDemandGroup, review = false) {
    this.selected = group;
    this.review = review;
    const row = group.rows[0];
    const candidates = review && group.separate
      ? onDemandGroups(this.catalogue.rows(), new Set()).find(item => item.association === group.association)?.rows
      : group.rows;
    if (!candidates) return this.list();
    const action = group.separate ? "Restore match" : "Separate titles";
    const message = group.separate ? "These sources will appear together again." :
      "Each source will appear as a separate title. You can restore this match from any of them.";
    this.body.innerHTML = `<section id="live-editor" aria-labelledby="live-editor-title">
      <div class="live-guide-bar">${control("back", review ? "Cancel" : "Back to titles")}
        <h2 id="live-editor-title"><bdi>${escapeHtml(displayText(row.item.name))}</bdi></h2></div>
      <p class="small muted">${review ? message + " Saved for this profile on this device." :
        "Choose a source. If it’s unavailable, return here to try another. Library and Continue Watching stay unchanged."}</p>
      <div role="list">${candidates.map(({ item, label: provider, facts }, i) =>
        `<div role="listitem" class="live-edit-row"><div class="live-edit-name">
          <strong><bdi>${escapeHtml(displayText(item.name))}</bdi></strong>
          <span class="muted small">${escapeHtml([label(item.type), facts.year, provider].filter(Boolean).join(" · "))}</span>
        </div>${review ? "" : control("open", "Open · " + provider, i)}</div>`).join("")}</div>
      <p class="small muted" id="live-list-note" role="status"></p>
      ${group.association && this.allowEdits ? `<div class="live-guide-bar">${control(review ? "apply" : "review", review ? action : "Review match")}</div>` : ""}
    </section>`;
    this.focus(review ? "back" : "open");
  }

  cancelReview() {
    if (this.review && this.selected) this.compare(this.selected);
  }

  handle(node: HTMLElement): boolean {
    if (!this.body.contains(node) || !this.current() || document.hidden) return false;
    const op = node.dataset.action?.slice("live-vod-".length);
    const i = Number(node.dataset.index);
    if (op === "back") {
      if (!this.selected) return true;
      if (this.review) this.compare(this.selected);
      else {
        const index = this.groups.indexOf(this.selected);
        this.list();
        this.focus("title", index);
      }
    } else if (this.selected) {
      const group = this.selected;
      if (op === "open" && !this.review && group.rows[i]) {
        const row = group.rows[i];
        this.source = i;
        this.opened = true;
        openOnDemand(row.addon, row.item, () => this.current() && this.selected === group,
          meta => acceptsOnDemand(row, meta), row.visible);
      } else if (op === "review" && group.association) this.compare(group, true);
      else if (op === "apply" && this.review && group.association) {
        if (!this.allowEdits || !this.corrections?.save(group.association, !group.separate)) {
          this.body.querySelector<HTMLElement>("#live-list-note")!.textContent = "Could not save this match. Check device storage.";
          this.focus("back");
          return false;
        }
        this.list();
        const index = this.groups.findIndex(row => row.association === group.association);
        this.offset = Math.max(0, Math.floor(index / pageSize)) * pageSize;
        this.draw();
        this.focus("title", index);
      }
    } else if (op === "all" || op === "movies" || op === "series") {
      this.mode = op;
      this.offset = 0;
      this.list();
      this.focus(op);
    } else if (op === "title" && this.groups[i]) this.compare(this.groups[i]);
    else if (op === "next" || op === "prev") {
      this.offset += op === "next" ? pageSize : -pageSize;
      this.draw();
      this.focus("title");
    } else if (op === "batch" || op === "more") {
      this.focus("back");
      void this.load(op === "more" ? i : undefined);
    }
    return false;
  }
}

export class ProviderInfo {
  constructor(body: HTMLElement, rows: { label: string; facts: string[] }[]) {
    body.innerHTML = `<section id="live-editor" aria-labelledby="live-editor-title">
      <div class="live-guide-bar">
        <button type="button" class="chip" id="live-clear" data-action="live-info-back">Back to Live</button>
        <h2 id="live-editor-title">Source details</h2>
      </div>
      <p class="muted small">Reported by installed sources. Limits and status can change.</p>
      ${rows.map(({ label, facts }) => `<div class="live-edit-row"><div class="live-edit-name">
        <strong><bdi>${escapeHtml(label)}</bdi></strong><span>${escapeHtml(facts.join(" · "))}</span>
      </div></div>`).join("")}
    </section>`;
    body.querySelector<HTMLElement>("#live-clear")?.focus();
  }

  handle(node: HTMLElement) { return node.dataset.action === "live-info-back"; }
}
