import type { CatalogRef } from "../lib/addon";
import { openDiscoverDraws, publicDiscoveryPage } from "../lib/discoverDraws";
import { blankFilters, chooseTitle, compileFilters, discoverFacts, matchReason, moods, shortcutFilters, stages, statuses, type DiscoverFilters } from "../lib/discoverFilters";
import { escapeHtml } from "../lib/dom";
import { displayText } from "../lib/displayText";
import { navigate } from "../lib/router";
import type { MetaItem } from "../lib/types";
import { dismissDiscoverPreview, showDiscoverDialog } from "./discoverPreview";
import { layoutName } from "../lib/homeLayout";

type Entry = { item: MetaItem; card: HTMLElement; facts: ReturnType<typeof discoverFacts>; allowed: boolean };
const button = (action: string, label: string, extra = "") =>
  `<button class="chip" type="button" data-discover="${action}" ${extra}>${label}</button>`;
const field = (key: keyof DiscoverFilters | "name" | "shortcut", label: string, mode = "text") =>
  `<label>${label}<input type="text" data-filter="${key}" autocomplete="off" autocapitalize="none" spellcheck="false"
    maxlength="${key === "shortcut" ? 120 : key === "genre" || key === "name" ? 60 : mode === "text" ? 240 : 16}" inputmode="${mode}"></label>`;

function editor(series: boolean) {
  const kind = series ? "status" : "stage";
  const caption = series ? "Series status" : "Release stage";
  return `<div class="discover-filter-row">
      ${button("edit", "Filters", 'aria-expanded="false" aria-controls="discover-editor"')}
      ${button("clear", "Clear filters", "hidden")}
      ${button("draw", "Pick for me", "disabled")}
      ${button("why", "Why these titles?", 'aria-pressed="false" hidden')}
      ${button("share", "Preview share", 'aria-haspopup="dialog" hidden')}
      <span data-discover="count" class="muted" role="status"></span>
    </div>
    <div class="discover-filter-row" data-discover="result" hidden>
      <strong data-discover="choice" role="status" aria-live="polite"></strong>
      ${button("details", "View details")}${button("dismiss", "Dismiss")}
    </div>
    <section id="discover-editor" aria-label="Discover filters" hidden>
      <div data-discover="saved"></div>
      <div class="discover-filter-row discover-shortcuts">
        ${field("shortcut", "Offline shortcuts")}
        ${button("interpret", "Show filters")}
        ${[series ? "Acclaimed completed series" : "Something funny under 90 minutes", "Tense without anime", "Anthologies from 2020"]
          .map(text => button("example", text, `data-example="${text}"`)).join("")}
      </div>
      <div class="discover-filter-row" data-discover="limits" hidden></div>
      <p class="muted">Try a phrase above or combine a mood, year and time limit. Review the changes before applying.</p>
      <div class="discover-filter-row" role="group" aria-label="Mood by genre">
        <strong>Mood</strong>
        ${Object.entries(moods).map(([label, genres]) =>
          button("mood", label + " · " + genres.slice(0, 2).join(" or "), `data-mood="${label}" aria-pressed="false"`)).join("")}
      </div>
      ${(["anime", "anthology"] as const).map(tag => `<div class="discover-filter-row" role="group" aria-label="${tag}">
        <strong>${tag === "anime" ? "Anime" : "Anthology"}</strong>
        ${["", "include", "exclude"].map(rule => button(tag, rule ? rule === "include" ? "Include" : "Exclude" : "Any",
          `data-rule="${rule}" aria-pressed="${!rule}"`)).join("")}
      </div>`).join("")}
      <div class="discover-filter-row">
        ${button("acclaimed", "Acclaimed · 7.5+ and 1,000+ votes", 'aria-pressed="false"')}
        ${button("interests", "Use genres from my Library")}
      </div>
      <div class="discover-taste">
        ${field("keywordIn", "Include keyword tags (any)")}${field("keywordOut", "Exclude keyword tags")}
        ${field("likes", "Genres I like (any)")}${field("dislikes", "Genres I avoid")}
      </div>
      <p class="muted">Separate tags with commas. These filters need exact keyword or genre tags. Library uses saved titles in this catalog only.</p>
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
      <div class="discover-filter-row discover-store">${field("name", "Name this set")}${button("save", "Save and apply")}
        ${button("shelf", "Save to Home")}</div>
      <p class="muted">Saved filters stay with this profile and catalog on this device. Home shelves update from visible ${series ? "series" : "movie"} catalogs on Home. Use a unique shelf name up to 48 characters. Manage up to 12 shelves in Home layout.</p>
    </section>
    <div data-discover="feedback" role="status"></div>`;
}

function sharePreview(trigger: HTMLElement, selection: () => string) {
  const ids = selection();
  if (!ids) return;
  showDiscoverDialog(trigger, () => selection() === ids, `
    <div class="discover-preview-panel">
      <h2 id="discover-preview-title">Share preview</h2>
      <p>Only public IMDb title IDs and their type are included. Copy to share them yourself.</p>
      <pre data-share-ids>${ids}</pre>
      <div class="discover-preview-actions">
        <button class="chip" data-preview="back">Back to Discover</button>
        <button class="btn-primary" data-share-copy>Copy IDs</button>
      </div>
      <p role="status"></p>
    </div>`, (dialog, current, close) => {
      const status = dialog.querySelector<HTMLElement>('[role="status"]')!;
      for (const action of ["copy", "cut", "dragstart", "contextmenu"]) {
        dialog.addEventListener(action, event => { if (!current()) { event.preventDefault(); close(); } }, true);
      }
      dialog.querySelector("[data-share-copy]")!.addEventListener("click", async () => {
        if (!current()) { close(); return; }
        try {
          await navigator.clipboard.writeText(ids);
          if (current()) status.textContent = "Copied.";
        } catch { if (current()) status.textContent = "Clipboard unavailable. Select and copy the IDs above."; }
      });
    });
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
  let publishable = !!viewer.public;
  control("shelf").hidden = control("interests").hidden = !publishable;
  const kind = type === "series" ? "status" : "stage";
  const entries: Entry[] = [];
  const eligible = new Map<string, Entry>();
  let matches: Entry[] = [], chosen: Entry | undefined;
  let group = new Set<string>();
  let applied = blankFilters(), draft = blankFilters(), active = false, disposed = false;
  let explaining = false;
  let accepts = compileFilters(applied, type).matches!;
  let nextChange = Infinity, timer: ReturnType<typeof setTimeout> | undefined;
  const off = viewer.observe(check);
  function dispose() {
    if (disposed) return;
    disposed = true;
    clearTimeout(timer);
    for (const row of grid.querySelectorAll(".discover-facts, .discover-reason")) row.remove();
    entries.length = matches.length = 0;
    eligible.clear();
    group.clear();
    const slot = document.getElementById("family-picker-slot");
    if (slot) { slot.hidden = true; slot.textContent = ""; }
    if (document.querySelector(".family-picker")) dismissDiscoverPreview();
    dismissDiscoverPreview(control("share"));
    chosen = undefined;
    off();
    root.removeEventListener("click", click);
    root.removeEventListener("keydown", keydown);
    root.removeEventListener("input", paintToggles);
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
      control("shelf").disabled = true;
      control("saved").textContent = "Saved sets couldn’t be read. You can still filter loaded titles.";
    }
  }
  function paintToggles() {
    const year = input("minYear").value, minutes = input("maxMinutes").value;
    const clear = (key: string, label: string) => button("unset", label + " ×",
      `data-shortcut-clear="${key}" aria-label="Remove ${label}"`);
    const limits = control("limits");
    limits.innerHTML = (year === input("maxYear").value && /^[1-9]\d{3}$/.test(year) ? clear("year", year) : "") +
      (/^[1-9]\d{0,4}$/.test(minutes) ? clear("minutes", "Up to " + minutes + " min") : "");
    limits.hidden = !limits.children.length;
    for (const chip of panel.querySelectorAll<HTMLElement>("[data-mood], [data-rule], [data-discover=acclaimed]")) {
      const key = chip.dataset.discover as "mood" | "anime" | "anthology" | "acclaimed";
      const selected = key === "acclaimed" ? input("minRating").value === "7.5" && input("minVotes").value === "1000"
        : (chip.dataset.mood ?? chip.dataset.rule) === draft[key];
      chip.setAttribute("aria-pressed", String(selected));
      chip.classList.toggle("selected", selected);
    }
  }
  function changeDraft(values: Partial<DiscoverFilters>) {
    Object.assign(draft, values);
    for (const [key, value] of Object.entries(values)) {
      const field = input(key);
      if (field) field.value = value;
    }
    select(draft[kind]);
    paintToggles();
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
    paintToggles();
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
    control("why").hidden = !active;
    control("share").hidden = !active || !publishable;
    control("share").disabled = !active || !publishable || !matches.some(publicID);
    edit.classList.toggle("selected", active);
  }
  function publicID(entry: Entry) {
    return entry.allowed && (entry.facts.stage !== "Announced" || applied.stage === "Announced") &&
      /^tt(?!0+$)[0-9]{7,10}$/.test(entry.item.id);
  }
  function shareIDs() {
    return active && publishable && check() ? matches.filter(publicID).map(entry => type + " " + entry.item.id).join("\n") : "";
  }
  function explain(entry: Entry) {
    entry.card.querySelector(".discover-reason")?.remove();
    if (!active || !explaining || !entry.allowed) return;
    const reason = document.createElement("div");
    reason.className = "discover-reason muted";
    reason.textContent = matchReason(applied, entry.facts);
    entry.card.appendChild(reason);
  }
  function pick(choose: boolean) {
    chosen = choose ? chooseTitle(matches, chosen) : undefined;
    result.hidden = !chosen;
    control("choice").textContent = chosen ? [displayText(chosen.item.name), details(chosen)].filter(Boolean).join(" · ") : "";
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
    if (action === "share") return sharePreview(target, shareIDs);
    if (action === "unset") {
      changeDraft(target.dataset.shortcutClear === "year" ? { minYear: "", maxYear: "" } : { maxMinutes: "" });
      control("interpret").focus();
      return;
    }
    if (action === "why") {
      explaining = !explaining;
      target.setAttribute("aria-pressed", String(explaining));
      target.classList.toggle("selected", explaining);
      matches.forEach(explain);
      return;
    }
    if (action === "example" || action === "interpret") {
      if (target.dataset.example) input("shortcut").value = target.dataset.example;
      const changes = shortcutFilters(input("shortcut").value, type);
      if (!changes) {
        feedback.textContent = "Try a shortcut shown here for this type. Your filters haven’t changed.";
        input("shortcut").focus();
        return;
      }
      changeDraft(changes);
      feedback.textContent = "Draft updated. Review the highlighted filters before applying.";
      return;
    }
    if (action === "mood") return changeDraft({ mood: draft.mood === target.dataset.mood ? "" : target.dataset.mood });
    if (action === "anime" || action === "anthology") return changeDraft({ [action]: target.dataset.rule });
    if (action === "acclaimed") {
      const clear = target.getAttribute("aria-pressed") === "true";
      return changeDraft({ minRating: clear ? "" : "7.5", minVotes: clear ? "" : "1000" });
    }
    if (action === "interests") {
      const ids = viewer!.interests();
      const tags = new Set<string>();
      for (const { allowed, item, facts } of entries) {
        if (!allowed || !ids.has(item.id) || facts.type !== type) continue;
        for (const tag of facts.genres) if (tags.size < 4 && layoutName(tag) && !/[,?:=]/.test(tag)) tags.add(tag);
      }
      if (!tags.size) { feedback.textContent = "No saved titles with genre tags in these results yet."; return; }
      changeDraft({ likes: [...tags].join(", ") });
      input("likes").focus();
      return;
    }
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
    if (action === "save" || action === "shelf") {
      if (!filter.active) { feedback.textContent = "Choose at least one filter to save."; return; }
      const save = action === "shelf" ? viewer!.shelf : viewer!.save;
      if (!save(input("name").value.trim(), filter.values)) {
        feedback.textContent = action === "shelf" ? "Couldn’t save. Use a unique name up to 48 characters without links, or remove an older shelf." :
          "Couldn’t save. Use a new name and plain text without links, or remove an older set.";
        input("name").focus();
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
    if (action === "shelf") feedback.textContent = "Saved to Home. Reorder or remove shelves in Home layout.";
  }
  function project() {
    dismissDiscoverPreview(control("share"));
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
      explain(entry);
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
      if (chosen) control("choice").textContent = [displayText(chosen.item.name), details(chosen)].filter(Boolean).join(" · ");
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
      if (!event.repeat) control(event.target === input("shortcut") ? "interpret" : event.target === input("name") ? "save" : "apply").click();
    } else if (event.repeat && (event.key === "Enter" || event.key === " ") && (event.target as HTMLElement).tagName === "BUTTON") {
      event.preventDefault();
    }
  }
  saved();
  root.addEventListener("click", click);
  root.addEventListener("keydown", keydown);
  root.addEventListener("input", paintToggles);
  window.addEventListener("pageshow", check);
  window.addEventListener("hashchange", check);
  document.addEventListener("visibilitychange", check);
  return {
    dispose, check, admitted: () => !active || check(),
    groupMatches: () => check() ? group : undefined,
    observePage(rows: readonly unknown[], envelope: unknown, headers: Headers, redirected: boolean) {
      if (!check()) return false;
      if (publishable && !publicDiscoveryPage(envelope, headers, redirected)) {
        publishable = false;
        dismissDiscoverPreview(control("share"));
        control("share").hidden = control("shelf").hidden = control("interests").hidden = true;
      }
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
    pageAdded() { dismissDiscoverPreview(control("share")); count(); schedule(); },
    add(item: MetaItem, card: HTMLElement) {
      if (disposed) return !active;
      const entry = { item, card, facts: discoverFacts(item), allowed: viewer.catalog.allows(item) };
      entries.push(entry);
      if (entry.allowed) eligible.set(item.id, entry);
      const match = entry.allowed && accepts(entry.facts);
      if (match) {
        matches.push(entry);
        explain(entry);
        if (entry.facts.stage !== "Announced") group.add(item.id);
      }
      showFacts(entry);
      nextChange = Math.min(nextChange, entry.facts.next);
      return !active || match;
    },
  };
}
