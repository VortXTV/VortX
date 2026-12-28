import { escapeHtml, httpUrl } from "../lib/dom";
import { guideText } from "../lib/liveGuide";
import { eventLabel } from "../lib/liveAgenda";
import { defaultGuide, guideLimitNote, type GuideCorrections, type GuideSettings, type GuideStation } from "../lib/guideCorrections";
import { guideLanguage, preferredText, readGuideFile, type XmlListing } from "../lib/xmlGuide";

const PAGE = 24;
const signed = (minutes: number) => (minutes > 0 ? "+" : "") + minutes;
type Choice = { key: string; label: string };
type Picker = "listing" | "art";
const control = (op: string) => '[data-action="live-correct-' + op + '"]';
const button = (op: string, label: string, extra = "") =>
  `<button class="chip" type="button" data-action="live-correct-${op}" ${extra}>${escapeHtml(label)}</button>`;

/** All edits, including a replacement file, are a single draft until Save. Focus
 * returns to the same channel and chooser page after a remote Back press. */
export class GuideEditor {
  private body: HTMLElement;
  private store: GuideCorrections;
  private draft: GuideSettings;
  private selected?: GuideStation;
  private picker?: Picker;
  private query = "";
  private offset = 0;
  private previous = { query: "", offset: 0 };
  private rows: Choice[] = [];
  private fields = new Set<string>();
  private reading = false;
  private alive: () => boolean;

  constructor(body: HTMLElement, store: GuideCorrections, alive: () => boolean) {
    this.body = body;
    this.store = store;
    this.alive = alive;
    const { stations, sources } = store.settings;
    this.draft = { ...store.settings, stations: { ...stations }, sources: { ...sources } };
    this.render();
    this.focus("station");
  }

  private focus(op: string, index?: number): void {
    const target = control(op) + (index === undefined ? "" : '[data-index="' + index + '"]');
    (this.body.querySelector<HTMLElement>(target) ?? this.body.querySelector<HTMLElement>("#live-clear"))?.focus();
  }

  private note(message: string): void {
    const note = this.body.querySelector<HTMLElement>("#live-list-note");
    if (note) note.textContent = message;
  }

  private update(key: string, changes: GuideSettings["stations"][string]) {
    const entry = { ...this.draft.stations[key], ...changes };
    if (!entry.minutes) delete entry.minutes;
    if (!entry.listing) delete entry.listing;
    if (!entry.art) delete entry.art;
    if (Object.keys(entry).length) this.draft.stations[key] = entry;
    else delete this.draft.stations[key];
  }

  private replaceFile(rows: XmlListing[]) {
    this.draft.local = rows;
    delete this.draft.sources.xml;
    for (const [key, edit] of Object.entries(this.draft.stations)) {
      if (edit.listing?.startsWith("xml.")) this.update(key, { listing: undefined });
    }
    this.render();
    this.focus("station");
    this.note(rows.length ? "Choose a channel and match it to an imported listing. Save to keep this file’s listings." :
      "File and its matches removed from the draft.");
  }

  private async read(input: HTMLInputElement) {
    const file = input.files?.[0];
    if (!file || this.reading || !this.alive() || !this.store.current()) return;
    this.reading = true;
    this.note("Reading guide… Use Back to cancel.");
    const current = () => input.isConnected && this.body.contains(input) && this.alive() && this.store.current();
    try {
      const rows = await readGuideFile(file);
      if (current()) this.replaceFile(rows);
    } catch {
      if (current()) {
        input.value = "";
        this.note("Could not import this guide. Use a UTF-8 XMLTV file up to 1 MB with channel names and start and stop times with UTC offsets.");
      }
    } finally { this.reading = false; }
  }

  private preferences(): string {
    const { local, language, favourites } = this.draft;
    const summary = local.length ? `${local.length} ${local.length === 1 ? "listing" : "listings"} · ${local.reduce((n, row) => n + row.shows.length, 0)} programmes`
      : "No file selected";
    return `<div class="live-edit-row">
      <label class="live-edit-name" for="live-guide-language">Preferred XMLTV language
        <span class="muted small">Language code such as en or pt-BR. Leave blank to use the first title.</span></label>
      <input class="field" id="live-guide-language" autocomplete="off" spellcheck="false" maxlength="30" value="${escapeHtml(language)}">
      ${button("favourites", "Open guide on favourites", 'aria-pressed="' + favourites + '"')}
    </div>
    <div class="live-edit-row">
      <label class="live-edit-name" for="live-guide-file">Local XMLTV · ${summary}
        <span class="muted small">Choose a UTF-8 file up to 1 MB with explicit time offsets. Replacing it clears its channel matches.
        Titles and descriptions stay on this device. You can also use another visible channel’s listings.</span></label>
      <input type="file" id="live-guide-file" accept=".xml,.xmltv,application/xml,text/xml">
      ${local.length ? button("remove-file", "Remove file") : ""}
    </div>`;
  }

  private shifts(kind: "source" | "station", value: number) {
    const label = kind === "source" ? "Listing source" : "This channel";
    return `<div class="live-edit-row" role="group" aria-label="${label} shift">
      <label class="live-edit-name" for="live-shift-${kind}">${label} · minutes</label>
      ${button("minus-" + kind, "−15", 'aria-label="Move ' + label.toLowerCase() + ' 15 minutes earlier"')}
      <input class="field" id="live-shift-${kind}" maxlength="4" autocomplete="off" value="${signed(value)}">
      ${button("plus-" + kind, "+15", 'aria-label="Move ' + label.toLowerCase() + ' 15 minutes later"')}
      ${button("reset-" + kind, "Reset", 'aria-label="Reset ' + label.toLowerCase() + ' shift"')}
    </div>`;
  }

  private form(station: GuideStation): string {
    const edit = this.draft.stations[station.key];
    const { source, local, donor } = this.store.sourceOf(station, this.draft);
    const listing = local ? "XMLTV · " + eventLabel(preferredText(local.names, this.draft.language), "Channel") :
      donor?.label ?? (edit?.listing ? "Unavailable · using original" : "Original listing");
    const art = this.store.artwork(station.channel, this.draft);
    const logo = edit?.art ? this.store.stations.get(edit.art)?.label ?? "Unavailable · using original" : "Original logo";
    return `<div class="live-edit-row">
      <div class="live-edit-name"><strong>Programme listing</strong><bdi>${escapeHtml(listing)}</bdi></div>
      ${button("listing", "Choose listing")}${edit?.listing ? button("unlink", "Use original listing") : ""}
    </div>
    <div class="live-edit-row">
      ${art ? `<img class="live-logo" referrerpolicy="no-referrer" src="${escapeHtml(art)}" alt="">` : ""}
      <div class="live-edit-name"><strong>Channel artwork</strong><bdi>${escapeHtml(logo)}</bdi></div>
      ${button("art", "Choose logo")}${edit?.art ? button("original-art", "Use original logo") : ""}
    </div>
    ${!source ? '<p class="muted small">Choose another listing or use the original before adjusting times.</p>' : `
    <p class="muted small">A source shift applies to every channel using that listing source. Both shifts add up.
      Enter −720 to +720 minutes. Positive shifts move listings later.</p>
    ${this.shifts("source", this.draft.sources[source] ?? 0)}
    ${this.shifts("station", edit?.minutes ?? 0)}
    <p role="status" id="live-correction-preview"></p>`}`;
  }

  private preview(): void {
    const station = this.selected, target = this.body.querySelector<HTMLElement>("#live-correction-preview");
    if (!station || !target) return;
    if (this.fields.size) { target.textContent = ""; return; }
    const { minutes } = this.store.sourceOf(station, this.draft);
    const schedule = this.store.schedule(station.channel, this.draft);
    const show = schedule?.state === "loaded" && (schedule.list.find(row => row.end > Date.now()) ?? schedule.list[0]);
    const time = (at: number) => new Date(at).toLocaleString([], {
      weekday: "short", day: "numeric", month: "short", hour: "numeric", minute: "2-digit", timeZoneName: "short",
    });
    target.textContent = "Total " + signed(minutes) + " min · " + (show
      ? eventLabel(show.title) + " · " + time(show.start - minutes * 60_000) + " → " + time(show.start)
      : "No preview available. Open the source in the TV guide to load listings.");
  }

  private render() {
    const station = this.selected, picker = this.picker;
    const title = picker ? (picker === "listing" ? "Choose listing" : "Choose logo") :
      station ? station.label : "Edit TV guide";
    const back = picker ? "Back to channel" : station ? "Back to channels" : "Cancel";
    this.body.innerHTML = `<section id="live-editor" class="live-corrections" aria-labelledby="live-editor-title">
      <div class="live-guide-bar">
        ${button("back", back, 'id="live-clear"')}
        <h2 id="live-editor-title"><bdi>${escapeHtml(title)}</bdi></h2>
      </div>
      <p class="muted small">Guide edits apply to this profile on this device. They change the displayed schedule only.
        Playback and existing reminders use the original source times.</p>
      <p role="status" id="live-list-note" class="muted small"></p>
      ${picker ? "" : station ? this.form(station) : this.preferences()}
      ${picker ? "" : `<div class="live-guide-bar">
        <button type="button" class="btn-primary" data-action="live-correct-save">Save guide</button>
        ${station ? button("cancel", "Discard changes") : button("reset", "Reset all guide edits")}
      </div>`}
      ${!station || picker ? `<input id="live-list-filter" type="search" class="field" maxlength="100" autocomplete="off"
        aria-label="Search channels and listings" placeholder="Search channels and listings" value="${escapeHtml(this.query)}">
        <div id="live-list-rows"></div>` : ""}
    </section>`;
    const file = this.body.querySelector<HTMLInputElement>("#live-guide-file");
    file?.addEventListener("change", () => void this.read(file));
    if (!station || picker) this.draw();
    else this.preview();
  }

  private draw() {
    const query = guideText(this.query), choices: Choice[] = [];
    if (this.picker === "listing") {
      this.draft.local.forEach((row, index) => choices.push({ key: row.key, label: eventLabel(preferredText(row.names, this.draft.language), "Channel") +
        " · XMLTV " + (index + 1) + " · " + row.shows.length + " programmes" }));
    }
    for (const station of this.store.stations.values()) {
      if (this.selected === station || (this.picker === "art" && !httpUrl(station.channel.logo)) ||
          (this.picker === "listing" && station.channel.noSchedule)) continue;
      choices.push(station);
    }
    this.rows = query ? choices.filter(choice => guideText(choice.label).includes(query)) : choices;
    const end = Math.min(this.offset + PAGE, this.rows.length), total = this.rows.length;
    const count = total ? `${this.offset + 1}–${end} of ${total}` : "No matches. Check your visible channels or load more in Live.";
    const rows = this.rows.slice(this.offset, end).map(({ key, label }, index) => {
      const edited = !this.picker && this.draft.stations[key];
      return `<div class="live-edit-row" role="listitem" aria-setsize="${total}" aria-posinset="${this.offset + index + 1}">
        <div class="live-edit-name"><bdi>${escapeHtml(label)}</bdi>${edited ? '<span class="muted small">Edited</span>' : ""}</div>
        ${button(this.picker ? "pick" : "station", this.picker ? "Use" : "Edit",
          `data-index="${this.offset + index}" aria-label="${this.picker ? "Use" : "Edit"} ${escapeHtml(label)}"`)}
      </div>`;
    }).join("");
    this.body.querySelector<HTMLElement>("#live-list-rows")!.innerHTML = `<p role="status" class="muted small">${count}</p>
      <div role="list">${rows}</div>${total > PAGE ? `<div class="live-guide-bar">
        ${button("prev", "Previous page", this.offset ? "" : "disabled")}
        ${button("next", "Next page", end < total ? "" : "disabled")}</div>` : ""}`;
  }

  search(value: string): void {
    this.offset = 0;
    this.query = value.slice(0, 100);
    this.draw();
  }

  private shift(kind: string, minutes: number) {
    const station = this.selected!;
    if (kind === "station") this.update(station.key, { minutes });
    else {
      const { source } = this.store.sourceOf(station, this.draft);
      if (!source) return;
      if (minutes) this.draft.sources[source] = minutes;
      else delete this.draft.sources[source];
    }
  }

  input(input: HTMLInputElement): void {
    if (input.id === "live-list-filter") return this.search(input.value);
    if (input.id === "live-guide-language") {
      const value = input.value.trim().toLowerCase();
      if (guideLanguage(value)) this.draft.language = value;
      else return this.invalid(input, "Use a language code such as en or pt-BR.");
    } else if (this.selected && /^live-shift-(source|station)$/.test(input.id)) {
      const value = input.value.trim().replace(/^−/, "-");
      if (!/^[+-]?\d{1,3}$/.test(value) || Math.abs(Number(value)) > 720)
        return this.invalid(input, "Enter whole minutes from −720 to +720.");
      this.shift(input.id.slice(11), Number(value));
    } else return;
    this.fields.delete(input.id);
    input.removeAttribute("aria-invalid");
    if (!this.fields.size) this.note("");
    this.preview();
  }

  private invalid(input: HTMLInputElement, message: string) {
    this.fields.add(input.id);
    input.setAttribute("aria-invalid", "true");
    this.note(message);
    this.preview();
  }

  handle(node: HTMLElement): boolean | "saved" {
    if (!this.body.contains(node) || node.hasAttribute("disabled")) return false;
    const op = node.dataset.action?.replace(/^live-correct-/, "");
    const station = this.selected;
    if (op === "cancel" || (op === "back" && !station)) return true;
    if (!op || this.reading) return false;
    const step = /^(minus|plus|reset)-(station|source)$/.exec(op);
    if (step && station) {
      const [, direction, kind] = step;
      const input = this.body.querySelector<HTMLInputElement>("#live-shift-" + kind)!;
      const source = this.store.sourceOf(station, this.draft).source;
      const minutes = (kind === "station" ? this.draft.stations[station.key]?.minutes : this.draft.sources[source]) ?? 0;
      input.value = signed(direction === "reset" ? 0 : Math.max(-720, Math.min(720, minutes + (direction === "plus" ? 15 : -15))));
      this.input(input);
      return false;
    }
    if (op === "reset") {
      this.draft = defaultGuide();
      this.fields.clear();
      this.render();
      this.note("Guide edits cleared from the draft. Save to confirm or cancel to undo.");
      this.focus("save");
      return false;
    }
    if (this.fields.size) {
      this.body.querySelector<HTMLElement>('[aria-invalid="true"]')?.focus();
      return false;
    }
    const index = Number(node.dataset.index);
    if (op === "save") {
      if (this.store.save(this.draft)) return "saved";
      this.note(this.store.fits(this.draft) ? "Could not save guide settings. Check device storage or reopen Live." : guideLimitNote);
    } else if (op === "remove-file") this.replaceFile([]);
    else if (op === "favourites") {
      this.draft.favourites = !this.draft.favourites;
      node.setAttribute("aria-pressed", String(this.draft.favourites));
      node.classList.toggle("selected", this.draft.favourites);
    } else if (op === "station" && this.rows[index]) {
      this.selected = this.store.stations.get(this.rows[index].key);
      this.render();
      this.focus("listing");
    } else if (op === "listing" || op === "art") {
      this.previous = { query: this.query, offset: this.offset };
      this.offset = 0;
      this.query = "";
      this.picker = op;
      this.render();
      this.focus("pick");
    } else if (this.picker && station && (op === "back" || (op === "pick" && this.rows[index]))) {
      const picker = this.picker;
      if (op === "pick") this.update(station.key, { [picker]: this.rows[index].key });
      this.picker = undefined;
      this.query = this.previous.query;
      this.offset = this.previous.offset;
      this.render();
      this.focus(picker);
    } else if (op === "back" && station) {
      this.selected = undefined;
      this.render();
      this.focus("station", this.rows.findIndex(row => row.key === station.key));
    } else if (station && (op === "unlink" || op === "original-art")) {
      const field = op === "unlink" ? "listing" : "art";
      this.update(station.key, { [field]: undefined });
      this.render();
      this.focus(field);
    } else if (op === "next" || op === "prev") {
      const offset = this.offset + (op === "next" ? PAGE : -PAGE);
      if (offset >= 0 && offset < this.rows.length) {
        this.offset = offset;
        this.draw();
        this.focus(this.picker ? "pick" : "station");
      }
    }
    return false;
  }
}
