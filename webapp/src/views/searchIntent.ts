import { supportsResource, type CatalogRef } from "../lib/addon";
import { escapeHtml as html } from "../lib/dom";
import { displayText, plainDisplayText } from "../lib/displayText";
import { familySource, recommendationIndex } from "../lib/familyPicker";
import { hiddenRecommendations } from "../lib/hiddenRecommendations";
import { openHomeChoices, openHomeViewer, pickKey } from "../lib/homeChoices";
import { exportGuard, recommendationVisible } from "../lib/homeLayout";
import { foldTitle, nearbyPerson, searchCompetition, searchFacts, searchPageKey, searchVisit, type Facet, type SearchFacts, type SearchVisit } from "../lib/searchIntent";
import type { Addon, MetaItem } from "../lib/types";

type Hit = SearchFacts & { source: number };
type Page = { source: number; items: MetaItem[] };
const facets: Record<Facet, string> = { type: "Media type", year: "Year", region: "Region of origin", season: "Season" };
const keys = Object.keys(facets) as Facet[];
const batch = 40;
const values = (hit: Hit, key: Facet) => {
  const field = hit[key];
  return Array.isArray(field) ? field : field ? [field] : [];
};
const command = (key: string, label: string) =>
  `<button type="button" class="chip" data-refine="${key}">${html(label)}</button>`;

interface SearchAccess {
  query: string;
  refs: CatalogRef[];
  labels: string[];
  installed: Addon[];
  dedicated: boolean;
  current(): boolean;
  owner(): boolean;
  open(visit: SearchVisit): boolean;
  hideSuggestions(): void;
}

// A refinement belongs to this query only. Keep page references on arrival, without scanning
// aliases, reading the Library or building another grid until the viewer opens the controls.
export function bindSearchIntent(grid: HTMLElement, access: SearchAccess) {
  const toggle = document.getElementById("search-refine"), panel = document.getElementById("search-refinements");
  if (!toggle || !panel) return;
  const pages: Page[] = [];
  let editor: ReturnType<typeof edit>;
  const close = (focus = false) => {
    editor?.stop();
    editor = undefined;
    panel.hidden = true;
    panel.textContent = "";
    grid.hidden = false;
    toggle.setAttribute("aria-expanded", "false");
    // A revoked editor must never uncover the previous viewer's grid beneath it.
    if (grid.isConnected && !access.current()) {
      toggle.hidden = true;
      grid.textContent = "";
      const wrap = document.getElementById("search-more-wrap");
      if (wrap) wrap.textContent = "";
    } else if (focus && !toggle.hidden) toggle.focus();
  };
  const press = () => {
    if (!panel.hidden) return close(true);
    if (!access.current()) return;
    access.hideSuggestions();
    panel.hidden = false;
    grid.hidden = true;
    toggle.setAttribute("aria-expanded", "true");
    editor = edit(panel, access, pages, close);
    if (editor) editor.draw();
    else {
      panel.innerHTML = `<p role="status">Refinements are unavailable for this profile.</p>${command("close", "Close")}`;
      panel.querySelector("button")?.addEventListener("click", () => close(true));
    }
    panel.querySelector<HTMLElement>("input, button")?.focus();
  };
  toggle.hidden = false;
  toggle.addEventListener("click", press);
  return {
    append(source: number, items: MetaItem[]) {
      if (items.length) pages.push({ source, items });
    },
    refresh() { editor?.draw(); },
    get open() { return !panel.hidden; },
    get buttons() { return panel.querySelectorAll<HTMLButtonElement>("[data-search-hit]"); },
    dispose() {
      toggle.removeEventListener("click", press);
      toggle.hidden = true;
      close();
      pages.length = 0;
    },
  };
}

function edit(panel: HTMLElement, access: SearchAccess, pages: Page[], close: (focus?: boolean) => void) {
  const hidden = hiddenRecommendations(), home = openHomeChoices(), viewer = openHomeViewer();
  const picks = hidden?.read(), profile = viewer?.current();
  if (!hidden || !home || !viewer || !picks || !profile) return;
  const { refs, labels, query, owner, dedicated } = access;
  const publishable = exportGuard(access.installed);
  const safe = (raw: string) => {
    if (!publishable(raw)) return false;
    const label = plainDisplayText(raw);
    return !!label.trim() && (label === raw || publishable(label));
  };
  const excluded = new Set([...picks.entries.map(entry => entry.key), ...home.choices.dismissed]);
  const eligible = (ref: CatalogRef) => recommendationVisible(ref, viewer) &&
    familySource(ref.addon.manifest) && familySource(ref.def);
  const permitted = refs.map(eligible);
  const saved = dedicated ? [] : profile.saves();
  const original = JSON.stringify(saved);
  const allowed = () => {
    const active = viewer.current();
    const denied = hidden.read();
    return !!active && !!denied && owner() && home.ownsChoices() &&
      denied.entries.length === picks.entries.length && denied.entries.every(entry => excluded.has(entry.key)) &&
      refs.every((ref, i) => !permitted[i] || eligible(ref));
  };
  const current = () => access.current() && allowed() && (dedicated || JSON.stringify(viewer.current()?.saves()) === original);
  const rows: Hit[] = [], library: Hit[] = [];
  const seen = new Map<string, Hit>();
  const visibility = { movie: recommendationIndex(), series: recommendationIndex() };
  let consumed = 0, stopped = false;
  function admit(item: MetaItem, source: number) {
    if (item.type !== "movie" && item.type !== "series") return;
    const index = visibility[item.type];
    const facts = searchFacts(item, safe);
    // Share only vetoes across proven aliases. Different cuts and years remain separate results.
    const ids = index.observe(item, facts ? { age: null, rating: null, year: null, day: null } : null);
    if (!facts) return;
    if (excluded.size) for (const id of ids) {
      if (excluded.has(pickKey({ ...item, id }))) { index.observe(item, null); return; }
    }
    const key = source + "/" + searchPageKey(item);
    const prior = seen.get(key);
    if (prior) {
      prior.aliases = [...new Set([...prior.aliases, ...facts.aliases])].slice(0, 32);
      prior.titles = [item.name, ...prior.aliases].map(foldTitle);
      return;
    }
    const hit = { ...facts, source };
    seen.set(key, hit);
    (source === -1 ? library : rows).push(hit);
  }
  const visible = (hit: Hit) => !visibility[hit.item.type === "movie" ? "movie" : "series"].group(hit.item.id)?.blocked;
  for (const item of saved) admit(item, -1);

  panel.innerHTML = `
    <div class="search-local-bar">
      <label>Title or alternate name<input id="search-alternate" type="text" dir="auto" autocomplete="off" maxlength="180"
        aria-describedby="search-scope" aria-controls="search-hits" /></label>
      ${command("reset", "Reset")}${command("close", "Close")}
    </div>
    <p id="search-scope">Filter loaded movies and series${dedicated ? " from this catalogue" : " and matching Library titles"} on this device. A selected filter needs known details.</p>
    <div id="search-facets" class="search-local-bar"></div>
    <div id="search-options" class="search-local-bar" role="group"></div>
    <div id="search-hints" class="search-local-bar"></div>
    <p id="search-count" role="status" aria-live="polite" aria-atomic="true"></p>
    <ul id="search-hits"></ul>
    ${command("more", "Show more matches")}`;
  const input = panel.querySelector<HTMLInputElement>("#search-alternate")!;
  input.value = "";
  const field = panel.querySelector<HTMLElement>("#search-facets")!;
  const choices = panel.querySelector<HTMLElement>("#search-options")!;
  const hints = panel.querySelector<HTMLElement>("#search-hints")!;
  const output = panel.querySelector<HTMLElement>("#search-count")!;
  const list = panel.querySelector<HTMLElement>("#search-hits")!;
  const more = panel.querySelector<HTMLElement>('[data-refine="more"]')!;
  const selected = new Map<Facet, string>();
  let active: Facet | undefined, person = "", suggestion = "", limit = batch;
  let offered: string[] = [], matches: Hit[] = [];
  const originalQuery = query.length <= 180 ? foldTitle(query) : "";
  function* people() { for (const hit of rows) if (visible(hit)) yield* hit.people; }

  function summary(hit: Hit, needle: string, position: number) {
    const parts = [hit.type === "Movies" ? "Movie" : "Series", hit.year || "Year unknown",
      hit.region.map(displayText).join(", ") || "Region unknown", ...hit.versions.map(displayText)];
    if (hit.evidence.has("video") || hit.evidence.has("edition/cutid") || hit.evidence.has("edition/editionid"))
      parts.push("Result " + position);
    if (hit.type === "Series") {
      if (hit.episodes.size && hit.episodes.size <= 3) {
        for (const number of hit.episodes.keys()) parts.push("S" + number.replace("/", " E"));
      } else {
        parts.push(hit.season.length ? "Season " + hit.season.join(", ") : "Season unknown");
        if (hit.episodes.size) parts.push(hit.episodes.size + " listed episodes");
      }
    }
    const alias = hit.aliases.find(value => needle && foldTitle(value).includes(needle)) ?? hit.aliases[0];
    const provider = hit.source === -1 ? "Library" : labels[hit.source];
    return `<strong>${html(displayText(hit.item.name))}</strong>
      ${alias ? `<span>Also known as ${html(displayText(alias))}</span>` : ""}
      <span>${html(parts.join(" · "))}</span><span>${html(provider)}</span>`;
  }

  function focusFacet(key: string) {
    const button = field.querySelector<HTMLButtonElement>(`[data-facet="${key}"]`);
    (button && !button.disabled ? button : input).focus();
  }

  function draw() {
    if (stopped) return;
    if (!current()) return close();
    const focused = document.activeElement;
    const previous = matches[Number(focused?.getAttribute("data-search-hit") ?? -1)];
    const focusKey = focused?.getAttribute("data-facet");
    const action = focused?.getAttribute("data-refine");
    const pick = offered[Number(focused?.getAttribute("data-pick") ?? -1)];
    while (consumed < pages.length) {
      const { source, items } = pages[consumed++];
      if (permitted[source]) for (const item of items) admit(item, source);
    }
    const needle = foldTitle(input.value);
    const local = needle || originalQuery;
    const pool = rows.filter(visible).concat(library.filter(hit => local && visible(hit) && hit.titles.some(name => name.includes(local))));
    if (person && !pool.some(hit => hit.people.includes(person))) person = "";
    const options = (key: Facet) => [...new Set(pool.flatMap(hit => values(hit, key)))].sort((a, b) =>
      key === "year" ? +b - +a : key === "season" ? +a - +b : a.localeCompare(b));
    const available = active ? options(active) : [];
    if (active && !available.length && !selected.has(active)) active = undefined;
    field.innerHTML = keys.map(key => {
      const known = pool.some(hit => values(hit, key).length) || selected.has(key);
      if (!known && key === "season") return "";
      return `<button type="button" class="chip" data-facet="${key}" aria-expanded="${active === key}"
        aria-controls="search-options"${known ? "" : " disabled"}>${facets[key]} · ${html(displayText(selected.get(key)) || (known ? "Any" : "Unknown"))}</button>`;
    }).join("");
    offered = active ? ["", ...available] : [];
    choices.setAttribute("aria-label", active ? facets[active] : "Filter options");
    choices.innerHTML = offered.map((value, index) =>
      `<button type="button" class="chip" data-pick="${index}" aria-pressed="${value === (selected.get(active!) ?? "")}">${html(displayText(value) || "Any")}</button>`
    ).join("");
    const text = input.value.trim() || query;
    suggestion = !person && !pool.some(hit => hit.titles.includes(local)) ? nearbyPerson(text, people()) ?? "" : "";
    hints.innerHTML = (person ? command("person", "Remove person · " + displayText(person)) :
      suggestion ? command("person", "Show titles with " + displayText(suggestion) + "?") : "") +
      (!needle && originalQuery && pool.some(hit => hit.aliases.some(value => foldTitle(value).includes(originalQuery)))
        ? command("alias", "Match alternate names for “" + query + "”") : "");
    matches = pool.filter(hit => (!input.value.trim() || !!needle && hit.titles.some(name => name.includes(needle))) &&
      (!person || hit.people.includes(person)) && keys.every(key => !selected.has(key) || values(hit, key).includes(selected.get(key)!)));
    output.textContent = matches.length ? `${matches.length} matching ${matches.length === 1 ? "title" : "titles"}` :
      "No matching titles yet. Reset the filters or load another page if available.";
    list.innerHTML = matches.slice(0, limit).map((hit, index) =>
      `<li><button type="button" data-search-hit="${index}">${summary(hit, local, index + 1)}</button></li>`).join("");
    more.hidden = matches.length <= limit;
    if (previous) (list.querySelector<HTMLElement>(`[data-search-hit="${matches.indexOf(previous)}"]`) ?? input).focus();
    else if (focusKey) focusFacet(focusKey);
    else if (pick != null) {
      const button = choices.querySelector<HTMLButtonElement>(`[data-pick="${offered.indexOf(pick)}"]`);
      (button && !button.disabled ? button : input).focus();
    }
    else if (action === "person" || action === "alias") (hints.querySelector("button") ?? input).focus();
  }

  function clicked(event: Event) {
    const button = (event.target as Element).closest("button");
    if (!button || !panel.contains(button) || button.disabled) return;
    if (!current()) return close();
    const { refine, facet, pick, searchHit } = button.dataset;
    if (refine === "close") return close(true);
    if (searchHit != null) {
      const hit = matches[Number(searchHit)];
      if (!hit || document.hidden) return;
      const addon = refs[hit.source]?.addon;
      const provider = addon && supportsResource(addon, "meta", hit.item.type, hit.item.id) ? addon : undefined;
      const group = rows.filter(peer => peer.item.type === hit.item.type && peer.item.id === hit.item.id && visible(peer));
      const status = searchCompetition(hit, group);
      if (status === "ambiguous") {
        output.textContent = "This result lacks distinguishing details. Choose a labelled edition.";
        return;
      }
      if (!access.open(searchVisit(hit, provider, allowed, safe, status === "competing")))
        output.textContent = "Could not open this title. Try again.";
      return;
    }
    if (refine === "more") {
      const first = limit;
      limit += batch;
      draw();
      list.querySelector<HTMLElement>(`[data-search-hit="${first}"]`)?.focus();
      return;
    }
    limit = batch;
    if (facet) {
      active = active === facet ? undefined : facet as Facet;
      draw();
      choices.querySelector<HTMLElement>('[aria-pressed="true"]')?.focus();
      return;
    }
    if (active && pick != null) {
      const key = active, value = offered[Number(pick)];
      if (value) selected.set(key, value);
      else selected.delete(key);
      active = undefined;
      draw();
      focusFacet(key);
      return;
    }
    if (refine === "reset") { selected.clear(); person = ""; input.value = ""; }
    else if (refine === "person") { person = person ? "" : suggestion; input.value = ""; }
    else if (refine === "alias") { input.value = query; person = ""; }
    active = undefined;
    draw();
  }
  const cancel = (event: KeyboardEvent) => {
    if (event.key !== "Escape" || event.isComposing || event.repeat) return;
    event.preventDefault();
    close(true);
  };
  const revoke = () => close(panel.contains(document.activeElement));
  const storage = ({ key }: StorageEvent) => {
    if (!key || key.startsWith("vortx.web.library.v1") || key.startsWith("vortx.web.catalog-layout.") ||
        key === "vortx.web.hiddenRails.v1" || key === home.key || key.startsWith("vortx.web.addon-order.")) revoke();
  };
  const unsubscribe = hidden.observe(revoke);
  window.addEventListener("storage", storage);
  window.addEventListener("vortx:library-changed", revoke);
  input.addEventListener("input", () => { active = undefined; person = ""; limit = batch; draw(); });
  panel.addEventListener("click", clicked);
  panel.addEventListener("keydown", cancel);
  return { draw, stop() {
    stopped = true;
    unsubscribe();
    window.removeEventListener("storage", storage);
    window.removeEventListener("vortx:library-changed", revoke);
    panel.removeEventListener("click", clicked);
    panel.removeEventListener("keydown", cancel);
  } };
}
