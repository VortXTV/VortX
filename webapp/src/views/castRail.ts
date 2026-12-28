import { supportsResource, type RecommendationPage, type RecommendationRead } from "../lib/addon";
import { matchCast, type CastMatch } from "../lib/castMatches";
import { escapeHtml } from "../lib/dom";
import { displayText, plainDisplayText } from "../lib/displayText";
import { recommendationFacts } from "../lib/familyPicker";
import { hiddenRecommendations } from "../lib/hiddenRecommendations";
import { openHomeChoices, pickKey } from "../lib/homeChoices";
import { navigate, parseRoute } from "../lib/router";
import type { Addon, MetaItem } from "../lib/types";
import { blockHeldActivation } from "./sourceBadgeControls";

type Selection = { filters: string[]; target: string; verified?: string };
type Visit = Selection & {
  type: string;
  from: string;
  keys: string[];
  access: NonNullable<ReturnType<typeof castAccess>>;
};
let visit: Visit | undefined;

export function forgetCastVisit() { visit = undefined; }

function castAccess(owner: RecommendationRead["owner"], transport: string, source: RecommendationPage) {
  const viewer = hiddenRecommendations(), home = openHomeChoices();
  if (!viewer || !home) return;
  return {
    exclusions() {
      if (!owner(transport) || !source.current() || !home.current() || !home.reload()) return;
      const list = viewer.read();
      if (list) return new Set([...home.choices.dismissed, ...list.entries.map(row => row.key)]);
    },
    observe(check: () => void, signal: AbortSignal) {
      const off = viewer.observe(check);
      const storage = ({ key }: StorageEvent) => {
        if (!key || key === home.key || key === "vortx.web.hiddenRails.v1" || key.startsWith("vortx.web.catalog-layout.v1.")) check();
      };
      if (typeof window !== "undefined") window.addEventListener?.("storage", storage);
      signal.addEventListener("abort", () => {
        off();
        if (typeof window !== "undefined") window.removeEventListener?.("storage", storage);
      }, { once: true });
    },
  };
}

/** Only an intentional, still-admitted hop can put Back on a detail page. A shared link
 *  never carries the previous title, the viewer's filters or permission to restore them. */
export function castPage(type: string, id: string) {
  const previous = visit;
  if (previous?.type === type && (id === previous.from || id === previous.target)) {
    const current = () => {
      const excluded = previous.access.exclusions();
      return visit === previous && !!excluded && !previous.keys.some(key => excluded.has(key));
    };
    if (!current()) {
      forgetCastVisit();
      return { blocked: true };
    }
    if (id === previous.target) return {
      back() {
        if (current()) navigate({ name: "detail", type, id: previous.from });
        else navigate({ name: "home" });
      },
      watch(remove: () => void, signal: AbortSignal) {
        previous.access.observe(() => {
          if (visit === previous && !current()) { forgetCastVisit(); remove(); }
        }, signal);
      },
    };
    forgetCastVisit();
    return { restore: { filters: previous.filters, target: previous.target, verified: previous.verified } };
  }
  forgetCastVisit();
  return {};
}

function safeName(value: string) {
  return !!value?.trim() && value.length <= 180 &&
    !/[\p{Cc}\p{Cf}]|:\/\/|(?:magnet|file|data):|(?:auth|token|password|key)=/iu.test(value);
}

function allowed(item: MetaItem, providers: Addon[]) {
  const tmdb = item.type === "movie" ? /^tmdb:(?:movie:)?[1-9]\d{0,11}$/ : /^tmdb:(?:(?:tv|series|show):)?[1-9]\d{0,11}$/;
  if (!recommendationFacts(item) || (item.type !== "movie" && item.type !== "series") ||
      /^(?:imdb:)?tt\d+:/i.test(item.id) || (/^tmdb:/i.test(item.id) && !tmdb.test(item.id)) ||
      !/^[a-z0-9][a-z0-9.:_-]{0,159}$/i.test(item.id) || /^(?:magnet|data|file|https?|javascript):/i.test(item.id) ||
      !safeName(item.name) || !safeName(plainDisplayText(item.name))) return false;
  return providers.some(addon => supportsResource(addon, "meta", item.type, item.id));
}

function reason(row: CastMatch, filters: string[]) {
  const selected = row.people.filter(person => filters.includes(person.key));
  const rest = row.people.filter(person => !filters.includes(person.key));
  const names = [...selected, ...rest].slice(0, 2).map(person => displayText(person.name)).join(" and ");
  const others = row.people.length > 2 ? " +" + (row.people.length - 2) : "";
  return "With " + names + others + (row.genres.length ? " · " + row.genres.map(displayText).join(", ") : "");
}

/** Build once per admitted response. Filter presses and dismissals update only this shelf. */
export function castRail(seed: MetaItem, titles: MetaItem[], providers: Addon[], request: RecommendationRead,
  page: RecommendationPage, restore: Selection | undefined, covered: () => boolean) {
  if (!seed.detailCredits?.cast.length || !allowed(seed, providers)) return;
  const source = providers.find(provider => supportsResource(provider, "meta", seed.type, seed.id));
  const access = source && castAccess(request.owner, source.transportUrl, page);
  if (!access) return;
  const keysFor = (item: MetaItem) => page.aliases(item.id).map(id => pickKey({ type: item.type, id, name: "" }));
  const seedKeys = keysFor(seed);
  const candidates = titles.filter(item => item.type === seed.type && allowed(item, providers));
  const seen = new Set(seedKeys);
  const matches = matchCast(seed, candidates)
    .flatMap(match => {
      const keys = keysFor(match.item);
      if (keys.some(key => seen.has(key))) return [];
      keys.forEach(key => seen.add(key));
      return [{ ...match, keys }];
    });
  const people = [...new Map(matches.flatMap(row => row.people.map(person => [person.key, person] as const))).values()];
  let filters = restore?.filters ?? [];
  // A person opened from a credit is a stronger claim than ordinary cast discovery.
  // Keep that exact ID requirement on redraw, selection and Back until explicitly cleared.
  let verified = restore?.verified;
  const selected = (row: CastMatch) => filters.every(key => row.people.some(person =>
    key === person.key && (key !== verified || person.verified)));
  let root: HTMLElement | null = null;

  function visible() {
    if (request.signal.aborted || !request.current() || !allowed(seed, providers)) return;
    const excluded = access?.exclusions();
    if (!excluded || seedKeys.some(key => excluded.has(key))) return;
    return matches.filter(row => !row.keys.some(key => excluded.has(key)));
  }

  function draw() {
    if (!root?.isConnected) return;
    const rows = visible();
    if (!rows) { root.remove(); return; }
    const before = root.contains(document.activeElement) ? (document.activeElement as HTMLElement).dataset : null;
    const available = new Set(rows.flatMap(row => row.people.map(person => person.key)));
    filters = filters.filter(key => key === verified || available.has(key));
    const results = rows.filter(selected);
    const status = !rows.length ? "No shared cast verified in these results. Try another title."
      : !results.length && verified ? "No matching verified appearances. Clear the performer filter to browse all."
      : !results.length ? "No titles feature both. Choose one name to see more."
      : results.length === 1 ? "1 title" : results.length + " titles";
    root.querySelector<HTMLElement>("[data-cast-choices]")!.innerHTML = available.size > 1 || verified
      ? `<p id="cast-hint">${verified ? "Verified appearances. Clear the selected performer to browse all." :
        "Choose up to two performers to find titles they share."}</p>
        <div class="rail cast-filters" role="group" aria-labelledby="cast-hint">
          ${people.map(({ key, name }, i) => !available.has(key) && key !== verified ? "" :
            `<button type="button" class="chip" data-action="cast-filter" data-cast-filter="${i}"
              aria-pressed="${filters.includes(key)}"${filters.length === 2 && !filters.includes(key) ? " disabled" : ""}>${escapeHtml(displayText(name))}</button>`).join("")}
        </div>` : "";
    root.querySelector<HTMLElement>('[role="status"]')!.textContent = status;
    root.querySelector<HTMLElement>("[data-cast-results]")!.innerHTML = results.length
      ? `<div class="rail" role="list">${results.map(row =>
        `<div role="listitem"><button type="button" class="cast-card" data-action="cast-target" data-cast-target="${matches.indexOf(row)}">
          <strong>${escapeHtml(displayText(row.item.name))}</strong><span>${escapeHtml(reason(row, filters))}</span>
        </button></div>`).join("")}</div>` : "";
    const focused = restore && matches.findIndex(row => row.item.id === restore?.target);
    restore = undefined;
    const target = focused ?? before?.castTarget;
    if (!covered() && (before || focused !== undefined)) {
      const button = target !== undefined ? root.querySelector<HTMLElement>(`[data-cast-target="${target}"]`)
        : root.querySelector<HTMLElement>(`[data-cast-filter="${before?.castFilter}"]`);
      const next = button ?? root.querySelector<HTMLElement>("button");
      next?.focus({ preventScroll: true });
      next?.scrollIntoView({ block: "nearest", inline: "nearest" });
    }
  }

  function activate(event: Event) {
    const button = (event.target as HTMLElement)?.closest<HTMLButtonElement>("button");
    if (!button || !root?.contains(button) || !button.isConnected || covered()) return;
    event.stopPropagation();
    const page = parseRoute();
    if (page.name !== "detail" || page.type !== seed.type || page.id !== seed.id) return;
    const rows = visible();
    if (!rows) { root.remove(); return; }
    const person = people[Number(button.dataset.castFilter)];
    if (person && (person.key === verified || rows.some(row => row.people.some(p => p.key === person.key)))) {
      if (person.key === verified) verified = undefined;
      if (filters.length === 2 && !filters.includes(person.key)) return;
      filters = filters.includes(person.key) ? filters.filter(key => key !== person.key) : [...filters, person.key];
      draw();
      return;
    }
    const row = matches[Number(button.dataset.castTarget)];
    if (!row || !rows.includes(row) || !selected(row) || !allowed(row.item, providers)) return draw();
    visit = { type: seed.type, from: seed.id, target: row.item.id, filters, verified, access: access!, keys: [...seedKeys, ...row.keys] };
    navigate({ name: "detail", type: row.item.type, id: row.item.id });
  }

  access.observe(draw, request.signal);
  request.signal.addEventListener("abort", () => {
    root?.remove();
    root = null;
  }, { once: true });
  function linkedIDs() {
    return new Set(visible()?.flatMap(row => row.people.filter(p => p.verified).map(p => p.key)));
  }
  return {
    linkedIDs,
    showPerson(ids: string[]) {
      const keys = linkedIDs();
      const key = ids.find(id => keys.has(id));
      if (!key || !root?.isConnected || covered()) return;
      verified = key;
      filters = [key];
      draw();
      const target = root.querySelector<HTMLElement>('[data-cast-filter][aria-pressed="true"], [data-cast-target]');
      target?.focus({ preventScroll: true });
      target?.scrollIntoView({ block: "nearest", inline: "nearest" });
    },
    html: `<section class="rail-section detail-rail" data-cast-matches aria-labelledby="rail-cast">
      <h2 class="rail-title" id="rail-cast">More with this cast</h2>
      <div data-cast-choices></div>
      <p role="status" aria-atomic="true"></p>
      <div data-cast-results></div>
    </section>`,
    mount(host: HTMLElement) {
      root = host.querySelector("[data-cast-matches]");
      root?.addEventListener("keydown", blockHeldActivation);
      root?.addEventListener("click", activate);
      const returning = !!restore;
      draw();
      return returning && !!root?.contains(document.activeElement);
    },
  };
}
