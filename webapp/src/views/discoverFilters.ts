import type { CatalogRef } from "../lib/addon";
import { openDiscoverDraws } from "../lib/discoverDraws";
import { blankFilters, chooseTitle, compileFilters, discoverFacts, stages, statuses, type DiscoverFilters } from "../lib/discoverFilters";
import { escapeHtml } from "../lib/dom";
import { navigate } from "../lib/router";
import type { MetaItem } from "../lib/types";
import { dismissDiscoverPreview } from "./discoverPreview";

type Entry = { item: MetaItem; card: HTMLElement; facts: ReturnType<typeof discoverFacts>; allowed: boolean };
const button = (action: string, label: string, extra = "") =>
  `<button class="chip" type="button" data-discover="${action}" ${extra}>${label}</button>`;
const field = (key: keyof DiscoverFilters | "name", label: string, mode = "text") =>
  `<label>${label}<input type="text" data-filter="${key}" autocomplete="off" autocapitalize="none" spellcheck="false"
    maxlength="${key === "genre" || key === "name" ? 60 : mode === "text" ? 240 : 16}" inputmode="${mode}"></label>`;

function editor(series: boolean) {
  const kind = series ? "status" : "stage";
  const caption = series ? "Series status" : "Release stage";
  return `<div class="discover-filter-row">
      ${button("edit", "Filters", 'aria-expanded="false" aria-controls="discover-editor"')}
      ${button("clear", "Clear filters", "hidden")}
      ${button("draw", "Pick for me", "disabled")}
      <span data-discover="count" class="muted" role="status"></span>
    </div>
    <div class="discover-filter-row" data-discover="result" hidden>
      <strong data-discover="choice" role="status" aria-live="polite"></strong>
      ${button("details", "View details")}${button("dismiss", "Dismiss")}
    </div>
    <section id="discover-editor" aria-label="Discover filters" hidden>
      <div data-discover="saved"></div>
      <p id="discover-terms" class="muted">Separate phrases with commas. Match title, summary or the genres in Preview. Filters use only loaded titles in this catalog.</p>
      <div class="discover-fields" role="group" aria-labelledby="discover-terms">
        ${field("all", "All of these phrases")}${field("any", "Any of these phrases")}${field("exclude", "Exclude these phrases")}
      </div>
      <div class="discover-fields">
        ${field("genre", "Genre")}${field("minVotes", "Minimum votes", "numeric")}${field("minRating", "Minimum rating / 10", "decimal")}
        ${field("minYear", "Start year from", "numeric")}${field("maxYear", "Start year to", "numeric")}
        ${field("minMinutes", "Minimum minutes", "numeric")}${field("maxMinutes", "Maximum minutes", "numeric")}
      </div>
      <div class="discover-filter-row" role="group" aria-label="${caption}">
        <strong>${caption}</strong>
        ${["", ...(series ? statuses : stages)].map(value => button(kind, value || "Any", `data-value="${value}" aria-pressed="${!value}"`)).join("")}
      </div>
      <p class="muted">A filter needs stated metadata. Missing or conflicting facts won’t match.</p>
      <div class="discover-filter-row">
        ${button("apply", "Apply filters")}${button("apply-draw", "Apply and pick")}${button("cancel", "Cancel")}
      </div>
      <div class="discover-filter-row discover-store">${field("name", "Name this set")}${button("save", "Save and apply")}</div>
      <p class="muted">Saved filters stay on this device for this profile and catalog.</p>
    </section>
    <div data-discover="feedback" role="status"></div>`;
}

function details(entry: Entry): string {
  const { votes, status, stage } = entry.facts;
  return [status, stage, votes === null ? "" : votes.toLocaleString() + (votes === 1 ? " vote" : " votes")].filter(Boolean).join(" · ");
}

/** Keep the original poster nodes, in catalogue order. Draft edits never scan the grid, load
 * another page, change the hash or write anything. Only explicit Apply changes the result set. */
export function bindDiscoverFilters(root: HTMLElement, ref: CatalogRef, grid: HTMLElement,
  permitted: () => boolean, filterHero: (active: boolean) => void, withdraw: () => void) {
  const viewer = openDiscoverDraws(ref, permitted);
  if (!viewer) return;
  const type = ref.def.type;
  root.innerHTML = editor(type === "series");
  const control = (action: string) => root.querySelector<HTMLButtonElement>(`[data-discover="${action}"]`)!;
  const input = (key: string) => root.querySelector<HTMLInputElement>(`[data-filter="${key}"]`)!;
  const panel = root.querySelector<HTMLElement>("#discover-editor")!;
  const edit = control("edit"), draw = control("draw"), result = control("result"), feedback = control("feedback");
  const kind = type === "series" ? "status" : "stage";
  const entries: Entry[] = [];
  const eligible = new Map<string, Entry>();
  let matches: Entry[] = [], chosen: Entry | undefined;
  let group = new Set<string>();
  let applied = blankFilters(), draft = blankFilters(), active = false, disposed = false;
  let accepts = compileFilters(applied, type).matches!;
  let nextChange = Infinity, timer: ReturnType<typeof setTimeout> | undefined;
  const off = viewer.observe(check);
  function dispose() {
    if (disposed) return;
    disposed = true;
    clearTimeout(timer);
    for (const row of grid.querySelectorAll(".discover-facts")) row.remove();
    entries.length = matches.length = 0;
    eligible.clear();
    group.clear();
    const slot = document.getElementById("family-picker-slot");
    if (slot) { slot.hidden = true; slot.textContent = ""; }
    if (document.querySelector(".family-picker")) dismissDiscoverPreview();
    chosen = undefined;
    off();
    root.removeEventListener("click", click);
    root.removeEventListener("keydown", keydown);
    window.removeEventListener("pageshow", check);
    window.removeEventListener("hashchange", check);
    document.removeEventListener("visibilitychange", check);
    root.innerHTML = "";
    root.hidden = true;
  }
  function check() {
    if (!disposed && root.isConnected && viewer?.current() && (!viewer.readable || viewer.unchanged())) {
      if (Date.now() >= nextChange) refreshDates();
      return true;
    }
    if (!disposed && active) withdraw();
    dispose();
    return false;
  }
  function saved() {
    const rows = viewer!.saved();
    control("saved").innerHTML = !rows.length ? "" : "<strong>Saved filters</strong>" + rows.map(({ name }, index) => {
      const label = escapeHtml(name);
      return `<div class="discover-filter-row"><span>${label}</span>${
        ["saved-apply", "saved-draw", "remove"].map((key, i) => {
          const text = ["Apply", "Pick", "Remove"][i];
          return button(key, text, `data-index="${index}" aria-label="${text} ${label}"`);
        }).join("")}</div>`;
    }).join("");
    if (!viewer!.readable) {
      control("save").disabled = true;
      control("saved").textContent = "Saved sets couldn’t be read. You can still filter loaded titles.";
    }
  }
  function select(value: string) {
    draft[kind] = value;
    for (const choice of panel.querySelectorAll<HTMLElement>("[data-value]")) {
      const selected = choice.dataset.value === value;
      choice.setAttribute("aria-pressed", String(selected));
      choice.classList.toggle("selected", selected);
    }
  }
  function editing(open: boolean) {
    draft = { ...applied };
    for (const field of panel.querySelectorAll<HTMLInputElement>("input"))
      field.value = draft[field.dataset.filter as keyof DiscoverFilters] ?? "";
    select(draft[kind]);
    panel.hidden = !open;
    edit.setAttribute("aria-expanded", String(open));
    feedback.textContent = "";
    if (open) (panel.querySelector<HTMLElement>('[data-discover="saved-apply"]') ?? input("all")).focus();
    else edit.focus();
  }
  function count() {
    const total = entries.length;
    root.hidden = !total;
    control("count").textContent = active ? `${matches.length} of ${total} loaded titles match` : `${total} loaded`;
    draw.disabled = !matches.length || (!!chosen && matches.length === 1);
    draw.textContent = chosen ? (matches.length > 1 ? "Pick again" : "Only match") : "Pick for me";
    control("clear").hidden = !active;
    edit.classList.toggle("selected", active);
  }
  function pick(choose: boolean) {
    chosen = choose ? chooseTitle(matches, chosen) : undefined;
    result.hidden = !chosen;
    control("choice").textContent = chosen ? [chosen.item.name, details(chosen)].filter(Boolean).join(" · ") : "";
    if (choose && !chosen) feedback.textContent = "No matching titles to pick. Change filters or load more.";
    count();
    if (choose && chosen) (draw.disabled ? control("details") : draw).focus();
  }
  function click(event: Event) {
    const target = (event.target as HTMLElement).closest<HTMLButtonElement>("button");
    if (!target || target.disabled || target.closest("[hidden]") || !root.contains(target) || !check()) return;
    const action = target.dataset.discover;
    feedback.textContent = "";
    if (action === "edit") return editing(!!panel.hidden);
    if (action === "cancel") return editing(false);
    if (action === kind) return select(target.dataset.value!);
    if (action === "draw") return pick(true);
    if (action === "dismiss") { pick(false); draw.focus(); return; }
    if (action === "details") {
      if (chosen?.card.isConnected && grid.contains(chosen.card)) navigate({ name: "detail", type, id: chosen.item.id });
      return;
    }
    const row = viewer!.saved()[Number(target.dataset.index)];
    if (action === "remove" && row) {
      if (!viewer!.remove(row)) { feedback.textContent = "Couldn’t remove these filters. Try again."; return; }
      saved();
      (panel.querySelector<HTMLElement>('[data-discover="saved-apply"]') ?? input("all")).focus();
      feedback.textContent = "Saved set removed.";
      return;
    }
    for (const field of panel.querySelectorAll<HTMLInputElement>("input")) {
      const key = field.dataset.filter as keyof DiscoverFilters;
      if (key in draft) draft[key] = field.value;
    }
    const filter = compileFilters(action === "clear" ? blankFilters() : row ? row.filters : draft, type);
    if (!filter.values) { feedback.textContent = filter.error; return; }
    if (action === "save") {
      if (!filter.active) { feedback.textContent = "Choose at least one filter to save."; return; }
      if (!viewer!.save(input("name").value.trim(), filter.values)) {
        feedback.textContent = "Couldn’t save. Use a new name and plain text without links, or remove an older set.";
        return;
      }
      saved();
    }
    if (active !== filter.active) filterHero(filter.active);
    active = filter.active;
    applied = filter.values;
    accepts = filter.matches;
    project();
    editing(false);
    pick(action === "apply-draw" || action === "saved-draw");
    if (action === "save") feedback.textContent = "Filters saved on this device.";
  }
  function project() {
    // A held group vote belongs to the precise applied selection, including release dates.
    if (document.querySelector(".family-picker")) dismissDiscoverPreview();
    group = new Set();
    matches = [];
    let next: HTMLElement | null = null;
    // Reverse insertion preserves focusable nodes and their original page order.
    for (let i = entries.length - 1; i >= 0; --i) {
      const entry = entries[i];
      const match = entry.allowed && accepts(entry.facts);
      if (match) {
        matches.push(entry);
        if (entry.facts.stage !== "Announced") group.add(entry.item.id);
      }
      if (active && !match) {
        dismissDiscoverPreview(entry.card);
        entry.card.remove();
      } else {
        if (!entry.card.isConnected) grid.insertBefore(entry.card, next);
        next = entry.card;
      }
    }
    matches.reverse();
  }
  function showFacts(entry: Entry) {
    entry.card.querySelector(".discover-facts")?.remove();
    const facts = entry.allowed && entry.facts.type === type && details(entry);
    if (!facts) return;
    const text = document.createElement("div");
    text.className = "discover-facts muted";
    text.textContent = facts;
    entry.card.appendChild(text);
  }
  function schedule() {
    clearTimeout(timer);
    if (!Number.isFinite(nextChange)) return;
    const target = nextChange;
    timer = setTimeout(() => {
      if (check() && target === nextChange) schedule();
    }, Math.max(0, Math.min(nextChange - Date.now(), 2147483647)));
  }
  // Recheck on action too. An expired timer can be behind an input event after sleep.
  function refreshDates(withdrawn = false) {
    const now = Date.now();
    const focused = document.activeElement;
    nextChange = Infinity;
    for (const entry of entries) {
      if (entry.facts.next <= now) {
        entry.facts = discoverFacts(entry.item, now);
        showFacts(entry);
      }
      nextChange = Math.min(nextChange, entry.facts.next);
    }
    project();
    if (chosen && !matches.includes(chosen)) {
      pick(false);
      feedback.textContent = withdrawn ? "This title is no longer eligible. Pick again from the current matches." :
        "The release stage changed. Pick again from the current matches.";
    } else {
      if (chosen) control("choice").textContent = [chosen.item.name, details(chosen)].filter(Boolean).join(" · ");
      count();
    }
    if (focused && (!focused.isConnected || focused.closest("[hidden]"))) edit.focus();
    schedule();
  }
  function keydown(event: KeyboardEvent) {
    if (event.isComposing || event.keyCode === 229) return;
    if (event.key === "Escape" && !panel.hidden) {
      event.preventDefault();
      event.stopPropagation();
      if (!event.repeat && check()) editing(false);
    } else if (event.key === "Enter" && (event.target as HTMLElement).tagName === "INPUT") {
      event.preventDefault();
      if (!event.repeat) control(event.target === input("name") ? "save" : "apply").click();
    } else if (event.repeat && (event.key === "Enter" || event.key === " ") && (event.target as HTMLElement).tagName === "BUTTON") {
      event.preventDefault();
    }
  }
  saved();
  root.addEventListener("click", click);
  root.addEventListener("keydown", keydown);
  window.addEventListener("pageshow", check);
  window.addEventListener("hashchange", check);
  document.addEventListener("visibilitychange", check);
  return {
    dispose, check, admitted: () => !active || check(),
    groupMatches: () => check() ? group : undefined,
    observePage(rows: readonly unknown[]) {
      if (!check()) return false;
      let withdrawn = false;
      for (const id of viewer.catalog.observe(rows)) {
        const entry = eligible.get(id);
        if (!entry || viewer.catalog.allows(entry.item)) continue;
        eligible.delete(id);
        entry.allowed = false;
        showFacts(entry);
        withdrawn = true;
      }
      // A terminal page of repeats, or even one with no valid cards, can revoke an earlier pick.
      if (withdrawn) refreshDates(true);
      return true;
    },
    pageAdded() { count(); schedule(); },
    add(item: MetaItem, card: HTMLElement) {
      if (disposed) return !active;
      const entry = { item, card, facts: discoverFacts(item), allowed: viewer.catalog.allows(item) };
      entries.push(entry);
      if (entry.allowed) eligible.set(item.id, entry);
      const match = entry.allowed && accepts(entry.facts);
      if (match) {
        matches.push(entry);
        if (entry.facts.stage !== "Announced") group.add(item.id);
      }
      showFacts(entry);
      nextChange = Math.min(nextChange, entry.facts.next);
      return !active || match;
    },
  };
}
