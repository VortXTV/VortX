import { sameIDs } from "../lib/castMatches";
import { creditsFor, creditsForEpisode, type DetailCredits, type DetailPerson } from "../lib/detailCredits";
import { detailMoney, detailPreferences, detailSections, originalArtwork, type DetailChoice, type DetailSection } from "../lib/detailPreferences";
import { escapeHtml } from "../lib/dom";
import { displayText, plainDisplayText, isolateDisplayText, displayReaderText } from "../lib/displayText";
import type { MetaItem, Video } from "../lib/types";
import { blockHeldActivation } from "./sourceBadgeControls";

type Sections = Partial<Record<DetailSection, string>>;
type Parts = {
  episodes?: string;
  related?: string;
  cast?: string;
  sources?: string;
  visible: () => Video[];
  linked?: ReadonlySet<string>;
};
const switches = { hideText: "Hide synopses", hideCast: "Hide cast and credits", originalArt: "Prefer original artwork" };
const text = (value: string) => `<bdi>${escapeHtml(value)}</bdi>`;
const more = (action: string, open: boolean, label: string, close: string) =>
  `<button class="chip" type="button" data-action="detail-${action}" aria-expanded="${open}">${open ? close : label}</button>`;
const parts = (person: DetailPerson) => person.roles.length ? " (" + person.roles.map(displayText).join(", ") + ")" : "";

function financials(meta: MetaItem) {
  const { budget, revenue } = detailMoney(meta);
  const line = (name: string, value?: string) => value ? `<div><dt>${name}</dt><dd>${text(value)}</dd></div>` : "";
  return budget || revenue ? `<dl class="detail-money">${line("Budget", budget)}${line("Revenue", revenue)}</dl>` : "";
}

/** One title visit. Temporary reveals are discarded on every episode change and
 *  never enter preferences, history, the player model or the address bar. */
export class DetailPresentation {
  private viewer = detailPreferences();
  private readonly original: ReturnType<typeof originalArtwork>;
  private readonly money: string;
  private sections: DetailSection[] = [];
  private options = false;
  private error = false;
  private expanded = false;
  private all = false;
  private revealed = false;
  private episode?: Video;
  private sheet?: DetailCredits;
  private selected?: DetailPerson;
  private visible?: () => Video[];
  private appearances: Video[] = [];
  private admit: () => boolean;
  constructor(meta: MetaItem, current: () => boolean) {
    this.original = originalArtwork(meta);
    this.money = financials(meta);
    this.admit = current;
  }

  get key() { return this.viewer?.key; }
  get hideText() { return !!this.viewer?.value.hideText; }
  get hideCast() { return !!this.viewer?.value.hideCast && !this.revealed; }
  get artwork() { return this.viewer?.value.originalArt && this.current() ? this.original : undefined; }
  get readingAppearances() { return !!this.selected; }
  current() { return this.admit() && (!this.viewer || this.viewer.current()); }
  refresh() {
    this.viewer = detailPreferences();
    this.reset();
  }

  private reset() {
    this.options = this.error = this.expanded = this.all = this.revealed = false;
    this.selected = undefined;
    this.appearances = [];
  }

  private choices() {
    const viewer = this.viewer;
    if (!viewer) return "";
    const button = more("options", this.options, "Detail options", "Done");
    if (!this.options) return `<div class="detail-tools">${button}</div>`;
    const toggle = (key: DetailChoice) => `<button type="button" class="chip" data-action="detail-choice" data-choice="${key}"
      aria-pressed="${viewer.value[key]}">${switches[key]} · ${viewer.value[key] ? "On" : "Off"}</button>`;
    const move = (key: DetailSection, step: number, disabled: boolean) => {
      const direction = step < 0 ? "up" : "down";
      return `<button type="button" class="chip" data-action="detail-move" data-section="${key}" data-step="${step}"
        aria-label="Move ${detailSections[key]} ${direction}"${disabled ? " disabled" : ""}>${step < 0 ? "Up" : "Down"}</button>`;
    };
    const order = this.sections.length < 2 ? "" : `<h3>Section order</h3><ol>${this.sections.map((key, i) =>
      `<li><span>${detailSections[key]}</span>${move(key, -1, !i)}${move(key, 1, i + 1 === this.sections.length)}</li>`).join("")}</ol>`;
    return `<section class="detail-tools detail-editor" aria-label="Detail options">
      <div>${button}<span class="small">For this profile on this device</span></div>
      ${viewer.invalid ? '<p role="alert">These preferences could not be read.</p>' :
        `<div>${toggle("hideText")}${toggle("hideCast")}${this.original && !this.episode ? toggle("originalArt") : ""}</div>${order}`}
      <button type="button" class="chip" data-action="detail-reset">Reset detail options</button>
      ${this.error ? '<p role="alert">Could not save. Check browser storage and try again.</p>' : ""}
    </section>`;
  }

  private synopsis(raw?: string) {
    const value = plainDisplayText(raw);
    if (!value.trim()) return "";
    const excerpt = value.slice(0, 260).split(/\r\n?|\n/, 4).join("\n").replace(/[\ud800-\udbff]$/, "");
    const long = value.length > 260 || value.split(/\r\n?|\n/, 5).length > 4;
    const closed = this.hideText && !this.expanded;
    const preview = long && this.expanded ? displayReaderText(raw)
      : isolateDisplayText(long ? excerpt.trimEnd() + "…" : value);
    const button = long || this.hideText ? more("synopsis", this.expanded, this.hideText ? "Show synopsis" : "Full synopsis",
      this.hideText ? "Hide synopsis" : "Show less") : "";
    const reader = long && this.expanded ? ' tabindex="0" data-detail-reader data-action="detail-reader" aria-label="Full synopsis"' : "";
    return `<div class="detail-synopsis">${closed ? "" : `<p class="desc t-body"${reader}>${text(preview)}</p>`}${button}</div>`;
  }

  private matches(person: DetailPerson, v: Video) {
    return v !== this.episode && this.sheet?.people.includes(person) &&
      creditsForEpisode(v)?.people.find(p => sameIDs(person.ids, p.ids));
  }

  private personDetails(person: DetailPerson, linked: boolean) {
    const items: string[] = [];
    for (const video of this.visible?.() ?? []) {
      const credit = this.matches(person, video);
      if (!credit) continue;
      const i = this.appearances.push(video) - 1;
      items.push(`<button type="button" class="chip" data-action="detail-appearance" data-index="${i}">
        S${video.season} E${video.episode}${text(parts(credit))}</button>`);
    }
    if (linked) items.push('<button type="button" class="chip" data-action="detail-cast">See related titles</button>');
    return `<span class="detail-appearances" role="group" aria-label="Appearances">
      ${items.length ? items.join("") : '<span role="status">No other visible appearances listed.</span>'}</span>`;
  }

  private credits(sheet: DetailCredits | undefined, link: Parts["linked"], series: boolean) {
    this.appearances = [];
    if (!sheet || !(sheet.people.length || sheet.directors.length || sheet.writers.length)) return "";
    if (this.hideCast) return `<div class="credits">${more("reveal", false, "Show credits", "")}</div>`;
    const line = (role: string, values: string[]) => values.length ?
      `<div class="credit"><span class="credit-role">${role}</span><span class="credit-names">${values.join(", ")}</span></div>` : "";
    const person = (p: DetailPerson) => {
      const linked = p.ids.some(id => link?.has(id));
      const label = text(displayText(p.name) + parts(p));
      if (!p.ids.length || !(series || linked)) return label;
      const selected = this.selected === p;
      return `<button type="button" class="detail-person" data-action="detail-person" data-index="${sheet.people.indexOf(p)}"
        aria-expanded="${selected}">${label}</button>${selected ? this.personDetails(p, linked) : ""}`;
    };
    const cast = sheet.people.filter(p => !p.guest), guests = sheet.people.filter(p => p.guest);
    const long = cast.length > 5 || guests.length > 5 || sheet.directors.length > 3 || sheet.writers.length > 3;
    const people = (items: DetailPerson[]) => items.slice(0, this.all ? items.length : 5).map(person);
    const names = (items: string[]) => items.slice(0, this.all ? items.length : 3).map(name => text(displayText(name)));
    return `<div class="credits">
      ${line("Cast", people(cast))}${line("Guest stars", people(guests))}
      ${line("Director", names(sheet.directors))}${line("Writer", names(sheet.writers))}
      ${long ? more("credits", this.all, "All credits", "Fewer credits") : ""}
      ${this.revealed ? more("reveal", true, "", "Hide credits") : ""}
    </div>`;
  }

  layout(meta: MetaItem, episode: Video | undefined, slots: Parts, concealed = false) {
    if (episode !== this.episode || concealed) { this.reset(); this.episode = episode; }
    this.visible = slots.visible;
    if (concealed || !this.current()) return (slots.sources ?? "") + (slots.episodes ?? "");
    if (this.viewer?.unavailable) return (slots.sources ?? "") +
      '<div class="detail-tools"><p role="status">Spoiler preferences unavailable. Text and cast are hidden.</p>' +
      '<button class="chip" type="button" data-action="detail-retry">Retry</button></div>' +
      (slots.episodes ?? "") + (slots.related ?? "");
    this.sheet = creditsFor(meta, episode);
    const overview = (meta as MetaItem & { overview?: unknown }).overview;
    const title = meta.description?.trim() ? meta.description : typeof overview === "string" ? overview : undefined;
    const sections: Sections = {
      synopsis: this.synopsis(episode ? episode.overview || episode.description : title),
      credits: this.credits(this.sheet, slots.linked, meta.type === "series"),
      facts: !episode ? this.money : "",
      episodes: slots.episodes,
      related: (this.hideCast ? "" : slots.cast ?? "") + (slots.related ?? ""),
    };
    const order = this.viewer?.value.order ?? Object.keys(detailSections) as DetailSection[];
    this.sections = order.filter(key => !!sections[key]);
    // Sources remain next to the actions that open them, independent of reading order.
    return (slots.sources ?? "") + this.choices() + this.sections.map(key => sections[key]).join("");
  }

  /** Resolve the press against this exact draw, rechecking eligibility at activation. */
  activate(node: HTMLElement, showCast?: (ids: string[]) => void): Video | undefined {
    if (!this.current() || node.hasAttribute("disabled")) return;
    const { action, index, choice, section, step } = node.dataset;
    if (action === "detail-retry") this.refresh();
    else if (action === "detail-options") { this.options = !this.options; this.error = false; }
    else if (action === "detail-synopsis") this.expanded = !this.expanded;
    else if (action === "detail-credits") { this.all = !this.all; this.selected = undefined; }
    else if (action === "detail-reveal") { this.revealed = !this.revealed; this.selected = undefined; }
    else if (action === "detail-person" && !this.hideCast) {
      const person = this.sheet?.people[Number(index)];
      this.selected = person?.ids.length && person !== this.selected ? person : undefined;
    } else if (action === "detail-appearance" && this.selected && !this.hideCast) {
      const video = this.appearances[Number(index)];
      if (video && this.visible?.().includes(video) && this.matches(this.selected, video)) {
        this.selected = undefined;
        return video;
      }
    } else if (action === "detail-cast" && this.selected && !this.hideCast) {
      showCast?.(this.selected.ids);
    } else if (this.options && this.viewer) {
      const next = { ...this.viewer.value };
      if (action === "detail-choice" && (choice === "hideText" || choice === "hideCast" ||
          (choice === "originalArt" && this.original && !this.episode))) next[choice] = !next[choice];
      else if (action === "detail-move" && (step === "1" || step === "-1")) {
        const key = section as DetailSection;
        const i = this.sections.indexOf(key), other = this.sections[i + Number(step)];
        if (i < 0 || !other) return;
        next.order = next.order.map(item => item === key ? other : item === other ? key : item);
      } else if (action !== "detail-reset") return;
      this.error = !this.viewer.save(action === "detail-reset" ? undefined : next);
      if (!this.error) {
        this.refresh();
        this.options = true;
      }
    }
  }
}

export function bindDetailReaders(host: HTMLElement) {
  for (const action of ["options", "person", "credits", "reveal", "synopsis"]) {
    const button = host.querySelector<HTMLButtonElement>(`[data-action="detail-${action}"][aria-expanded="true"]`);
    if (button) { button.id = "detail-reader-back"; break; }
  }
  for (const selector of [".detail-tools", ".detail-synopsis", ".credits"]) {
    host.querySelector<HTMLElement>(selector)?.addEventListener("keydown", event => {
      blockHeldActivation(event);
      if (event.key !== "Escape" || event.isComposing || event.altKey || event.ctrlKey || event.metaKey) return;
      const target = host.querySelector<HTMLButtonElement>('.trailer-overlay [data-action="close-trailer"]') ??
        host.querySelector<HTMLButtonElement>("#detail-reader-back");
      if (!target) return;
      event.preventDefault();
      event.stopPropagation();
      if (!event.repeat) target.click();
    });
  }
}
