import { browseMatcher, browseSelection, groupChoices, type BrowseSelection, type CatalogueFacts } from "../lib/catalogueIndex";
import { escapeHtml } from "../lib/dom";

const chip = (action: string, label: string, attrs = "") =>
  `<button class="chip" type="button" data-browse="${action}" ${attrs}>${escapeHtml(label)}</button>`;
const choice = (action: string, value: string, text = value || "Any") =>
  chip(action, text, `data-option="${escapeHtml(value)}" aria-pressed="false"`);
const group = (key: string, label: string, choices: string[]) =>
  `<div class="discover-filter-row" role="group" aria-label="${label}"><strong>${label}</strong>
    ${["", ...choices].map(option => choice(key, option, option === "Recent" ? "Last 30 days" : option || "Any")).join("")}
  </div>`;
const field = (key: string, label: string) =>
  `<label>${label}<input type="text" data-browse="${key}" maxlength="120" autocomplete="off" spellcheck="false"></label>`;

export const indexActions = `${chip("open", "Browse titles", 'aria-expanded="false" aria-controls="discover-index"')}
  ${chip("clear", "Clear browsing", "hidden")}`;

export const indexMarkup = (ownsWatch: boolean) => `<section id="discover-index" aria-label="Browse this catalogue" hidden>
  <p class="muted">Search loaded titles in this catalogue. Load more to include another page.
    Dates use UTC. ${ownsWatch ? "Played status comes from the provider and never changes your watch history."
      : "Watch status is unknown for this profile. Browsing never changes your watch history."}</p>
  <div class="index-fields">${field("title", "Title contains")}${field("person", "Credited name contains")}</div>
  ${group("role", "Credit", ["Cast", "Director", "Writer"])}
  ${group("played", "Watch status", ["Played", "Unwatched", "Unknown"])}
  ${group("added", "Added", ["Recent", "Unknown"])}
  ${group("released", "Released", ["Recent", "Unknown"])}
  <div data-browse="genres" class="discover-filter-row" role="group" aria-label="Genres"></div>
  <div class="discover-filter-row">
    ${chip("apply", "Show titles")}${chip("cancel", "Cancel")}
  </div>
  <div data-browse="initials" class="discover-filter-row" role="group" aria-label="Jump to initial"></div>
</section>`;

const groupSize = 24;

/** Draft text never drives a catalogue request. Apply or a jump projects the same poster nodes. */
export function bindCatalogueIndex(root: HTMLElement, rows: () => CatalogueFacts[], current: () => boolean,
  beforeOpen: () => void, apply: (jump: boolean) => void, restore?: BrowseSelection) {
  const panel = root.querySelector<HTMLElement>("#discover-index")!;
  const control = (name: string) => root.querySelector<HTMLInputElement>(`[data-browse="${name}"]`)!;
  const open = control("open");
  let selected = restore ?? browseSelection(), draft = { ...selected };
  const pages = { genres: 0, initials: 0 };
  let matches = browseMatcher(selected);

  function highlight() {
    for (const node of panel.querySelectorAll<HTMLElement>("[data-option]")) {
      const active = draft[node.dataset.browse as keyof BrowseSelection] === node.dataset.option;
      node.setAttribute("aria-pressed", String(active));
      node.classList.toggle("selected", active);
    }
  }
  function groups(reset = false) {
    if (panel.hidden) return;
    const options = groupChoices(rows());
    for (const section of ["genres", "initials"] as const) {
      const key = section === "genres" ? "genre" : "initial";
      const labels = [...options[section]].sort(([a], [b]) => a.localeCompare(b));
      const host = control(section);
      const focused = host.contains(document.activeElement) ? (document.activeElement as HTMLElement).dataset.option : undefined;
      if (reset) pages[section] = Math.max(0, Math.floor(labels.findIndex(([label]) => label === draft[key]) / groupSize));
      const page = pages[section] = Math.min(pages[section], Math.max(0, Math.ceil(labels.length / groupSize) - 1));
      const start = page * groupSize;
      const step = (amount: number, label: string) => chip(section + "-page", label, `data-step="${amount}"`);
      host.innerHTML = `<strong>${key === "genre" ? "Genre" : "Jump to initial"}</strong>` +
        choice(key, "", "All") + (page ? step(-1, "Previous") : "") +
        labels.slice(start, start + groupSize).map(([label, count]) => choice(key, label, `${label} (${count})`)).join("") +
        (start + groupSize < labels.length ? step(1, "Next") : "");
      host.hidden = key === "genre" && !labels.length && !draft.genre;
      if (focused !== undefined) ([...host.querySelectorAll<HTMLElement>("[data-option]")].find(node =>
        node.dataset.option === focused) ?? host.querySelector("button"))?.focus();
    }
    highlight();
  }
  function summary() {
    const active = Object.values(selected).some(Boolean);
    open.classList.toggle("selected", active);
    control("clear").hidden = !active;
    control("summary").textContent = [selected.initial, selected.title, selected.role, selected.person,
      selected.genre, selected.played, ...(["added", "released"] as const).map(key => {
        const label = key === "added" ? "Added" : "Released";
        return selected[key] ? label + (selected[key] === "Recent" ? " in last 30 days" : " date unknown") : "";
      })].filter(Boolean).join(" · ");
  }
  function editing(show: boolean) {
    if (show) beforeOpen();
    draft = { ...selected };
    panel.hidden = !show;
    open.setAttribute("aria-expanded", String(show));
    control("title").value = draft.title;
    control("person").value = draft.person;
    groups(true);
    (show ? control("title") : open).focus();
  }
  function click(event: Event) {
    const target = (event.target as HTMLElement).closest<HTMLButtonElement>("button[data-browse]");
    if (!target || !root.contains(target) || target.closest("[hidden]") || !current()) return;
    const action = target.dataset.browse!;
    if (action === "open") return editing(!!panel.hidden);
    if (action === "cancel") return editing(false);
    if (action === "genres-page" || action === "initials-page") {
      const section = action === "genres-page" ? "genres" : "initials";
      pages[section] += Number(target.dataset.step);
      groups();
      control(section).querySelectorAll<HTMLElement>("[data-option]")[1]?.focus();
      return;
    }
    if (target.dataset.option !== undefined) {
      draft[action as keyof BrowseSelection] = target.dataset.option;
      if (action !== "initial") return highlight();
    }
    draft.title = control("title").value.trim().slice(0, 120);
    draft.person = control("person").value.trim().slice(0, 120);
    selected = action === "clear" ? browseSelection() : draft;
    matches = browseMatcher(selected);
    editing(false);
    summary();
    apply(action === "initial");
  }
  function keydown(event: KeyboardEvent) {
    if (event.isComposing || event.keyCode === 229 || panel.hidden) return;
    const enter = event.key === "Enter" && (event.target as HTMLElement).tagName === "INPUT";
    if (enter || event.key === "Escape") {
      event.preventDefault();
      event.stopPropagation();
      if (!event.repeat) control(enter ? "apply" : "cancel").click();
    } else if (event.repeat && ["Enter", " "].includes(event.key)) event.preventDefault();
  }
  root.addEventListener("click", click);
  panel.addEventListener("keydown", keydown);
  summary();
  return {
    get selection() { return selected; },
    get active() { return Object.values(selected).some(Boolean); },
    get open() { return !panel.hidden; },
    accepts: (item: CatalogueFacts) => matches(item),
    close() { if (!panel.hidden) editing(false); },
    refresh() { matches = browseMatcher(selected); groups(); },
    dispose() { root.removeEventListener("click", click); panel.removeEventListener("keydown", keydown); },
  };
}
