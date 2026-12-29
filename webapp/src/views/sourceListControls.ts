import { escapeHtml } from "../lib/dom";
import type { SourceSort } from "../lib/settings";
import {
  CODEC_FACETS,
  RANGE_FACETS,
  quickFiltersActive,
  type FacetOption,
  type SourceCodecFacet,
  type SourceQuickFilterIndex,
  type SourceQuickFilters,
  type SourceRangeFacet,
} from "../lib/sourceQuickFilters";
import type { RankedGroup } from "../lib/streamRanking";
import { usenetOrders, type UsenetOrder } from "../lib/usenetSort";

// The controls above a title's source list: the order (Add-on / Best / Size / Seeders), the range and codec list
// filters with their choices, a one-line note on what those filters mean, and the count of sources the Streams
// settings hide. Markup only: the Detail view owns the state and the clicks. Every control is a button so the
// TV remote can reach it.

/** Which list filter's choices are open under the controls. */
export type QuickMenu = "range" | "codec";

const SORT_CHOICES: readonly { id: SourceSort; label: string }[] = [
  { id: "addon", label: "Add-on" },
  { id: "best", label: "Best" },
  { id: "size", label: "Size" },
  { id: "seeders", label: "Seeders" },
];

const MENUS: Record<QuickMenu, { chip: string; all: string; spoken: string; options: readonly FacetOption<string>[] }> = {
  range: { chip: "Range", all: "All ranges", spoken: "Video range the add-on reports", options: RANGE_FACETS },
  codec: { chip: "Codec", all: "All codecs", spoken: "Video codec the add-on reports", options: CODEC_FACETS },
};

const LIST_ONLY_HELP =
  "List only: Watch and Quality are unchanged. Range and codec are what the add-on reports, not checked. Unknown means not stated, not SDR.";

/** The sort a control names, or null for anything else. */
export function sourceSortOf(raw: unknown): SourceSort | null {
  return SORT_CHOICES.find((choice) => choice.id === raw)?.id ?? null;
}

/** The list filter a control names, or null for anything else. */
export function quickMenuOf(raw: unknown): QuickMenu | null {
  return raw === "range" || raw === "codec" ? raw : null;
}

/** The list filters after choosing `facet` in `menu` ("" is All), or null when `facet` is not one of its choices. */
export function pickQuickFacet(filters: SourceQuickFilters, menu: QuickMenu, facet: string | undefined): SourceQuickFilters | null {
  if (facet === "") return menu === "range" ? { ...filters, range: null } : { ...filters, codec: null };
  const option = MENUS[menu].options.find((o) => o.id === facet);
  if (!option) return null;
  return menu === "range"
    ? { ...filters, range: option.id as SourceRangeFacet }
    : { ...filters, codec: option.id as SourceCodecFacet };
}

const countOf = (groups: readonly RankedGroup[]): number => groups.reduce((n, g) => n + g.streams.length, 0);

function chosenLabel(menu: QuickMenu, filters: SourceQuickFilters): string | null {
  const chosen = filters[menu];
  return chosen === null ? null : (MENUS[menu].options.find((o) => o.id === chosen)?.label ?? null);
}

function menuChip(menu: QuickMenu, filters: SourceQuickFilters, open: QuickMenu | null): string {
  const chosen = chosenLabel(menu, filters);
  return `<button class="chip${chosen ? " selected" : ""}" data-action="quick-menu" data-menu="${menu}" aria-expanded="${open === menu}">${
    escapeHtml(`${MENUS[menu].chip}: ${chosen ?? "All"}`)
  }</button>`;
}

/** The open filter's choices, each with how many sources it would list given the other filter. A choice with
 *  no sources is left out unless it is the one chosen, so the viewer can always see and undo it. */
function menuChoices(menu: QuickMenu, filters: SourceQuickFilters, index: SourceQuickFilterIndex<RankedGroup>): string {
  const { all, spoken, options } = MENUS[menu];
  const chosen = filters[menu];
  const counted = (facet: string | null): number => {
    const next = facet === null ? pickQuickFacet(filters, menu, "") : pickQuickFacet(filters, menu, facet);
    return next ? countOf(index.matchingGroups(next)) : 0;
  };
  const choice = (facet: string, label: string, count: number, on: boolean): string =>
    `<button class="chip${on ? " selected" : ""}" data-action="quick-pick" data-menu="${menu}" data-facet="${escapeHtml(facet)}" aria-pressed="${on}">${
      escapeHtml(`${label} (${count})`)
    }</button>`;
  const choices = options
    .map((option) => ({ option, count: counted(option.id) }))
    .filter(({ option, count }) => count > 0 || option.id === chosen)
    .map(({ option, count }) => choice(option.id, option.label, count, option.id === chosen))
    .join("");
  return `<div class="source-filter quick-options" role="group" aria-label="${escapeHtml(spoken)}">${
    choice("", all, counted(null), chosen === null)
  }${choices}</div>`;
}

export interface SourceToolsView {
  sort: SourceSort;
  otherSort?: SourceSort;
  usenet?: UsenetOrder;
  extra: number;
  limited: boolean;
  compatibleOnly?: boolean;
  showExplanations: boolean;
  filters: SourceQuickFilters;
  menu: QuickMenu | null;
  /** The listed groups before the range and codec filters, for the counts: only the chosen add-on's when one is. */
  index: SourceQuickFilterIndex<RankedGroup>;
}

/** The order buttons, the range and codec chips (plus Reset once one is used), the open choices, and the note. */
export function sourceTools(view: SourceToolsView): string {
  const active = quickFiltersActive(view.filters) || view.compatibleOnly;
  function sortButtons(sort: SourceSort, action: string, title: string): string {
    const buttons = SORT_CHOICES.map(({ id, label }) =>
      `<button class="seg${sort === id ? " selected" : ""}" data-action="${action}" data-sort="${id}" aria-pressed="${sort === id}">${label}</button>`
    ).join("");
    return `<div class="segmented" role="group" aria-label="${title}">${buttons}</div>`;
  }
  const order = view.otherSort
    ? `<span class="muted small">Instant filter</span>${sortButtons(view.sort, "source-sort", "Sort links matching the Instant filter")}
       <span class="muted small">Other sources</span>${sortButtons(view.otherSort, "source-other-sort", "Sort other sources")}`
    : sortButtons(view.sort, "source-sort", "Sort sources by");
  const usenet = view.usenet ? `<div class="source-quick usenet-order" role="group" aria-label="Sort direct Usenet links"${view.showExplanations ? ' aria-describedby="usenet-order-help"' : ""}>
      <span>Usenet</span>${usenetOrders.map(({ id, title }) =>
        `<button type="button" class="chip${view.usenet === id ? " selected" : ""}" data-action="usenet-sort" data-sort="${id}" aria-pressed="${view.usenet === id}">${title}</button>`
      ).join("")}
    </div>${view.showExplanations ? `<p class="source-guidance" id="usenet-order-help">${view.usenet === "availability"
      ? "Links marked instant by the add-on come first. This does not confirm a cache hit."
      : view.usenet === "status" ? "Previously played links come first when history is visible. Unavailable links come last."
      : view.usenet === "original" ? "Original follows the list order above. Only direct Usenet links move."
      : "Unknown sizes come last. Other sources keep their places."}</p>` : ""}` : "";
  const limit = view.extra ? `<button class="chip" data-action="source-limit" aria-pressed="${view.limited}">${view.limited
    ? "Show " + view.extra + " more" : view.otherSort ? "Top 3 per add-on in each group" : "Top 3 per add-on"}</button>` : "";
  const reset = active ? `<button class="chip" data-action="quick-reset">Reset list filters</button>` : "";
  const help = view.showExplanations && (active || view.menu) ? `<p class="muted small source-help">${escapeHtml(LIST_ONLY_HELP)}</p>` : "";
  return `<div class="source-tools">
      ${order}
      <button class="chip" data-action="source-separate" aria-pressed="${!!view.otherSort}">${view.otherSort ? "Combine sources" : "Group by Instant filter"}</button>${limit}
      <div class="source-quick" role="group" aria-label="Source list filters">${
        menuChip("range", view.filters, view.menu)}${menuChip("codec", view.filters, view.menu)}
        <button class="chip${view.compatibleOnly ? " selected" : ""}" data-action="source-compatible" aria-pressed="${!!view.compatibleOnly}">${view.compatibleOnly ? "Show all formats" : "Likely compatible only"}</button>${reset}</div>
    </div>${view.menu ? menuChoices(view.menu, view.filters, view.index) : ""}${help}${usenet}`;
}

/** "2 sources hidden by your filters." with Show them, or, while they are shown, how many and Hide them again. */
export function hiddenSourcesLine(hidden: number, showing: boolean): string {
  if (hidden <= 0) return "";
  const one = hidden === 1;
  const sources = one ? "1 source" : `${hidden} sources`;
  const text = showing ? `Showing ${sources} your filters would hide.` : `${sources} hidden by your filters.`;
  const button = showing ? (one ? "Hide it again" : "Hide them again") : one ? "Show it" : "Show them";
  return `<div class="source-hidden"><span class="muted small" role="status">${escapeHtml(text)}</span><button class="chip" data-action="show-filtered">${button}</button></div>`;
}

/** The note when the Streams settings hide every source for a title, with a way to see them anyway. */
export function allHiddenNote(hidden: number, showing: boolean): string {
  const text = hidden === 1
    ? "Your filters hide the only source for this title."
    : `Your filters hide all ${hidden} sources for this title.`;
  const show = showing ? "" : ` <button class="chip" data-action="show-filtered">Show anyway</button>`;
  return `<p class="stream-note">${escapeHtml(text)}${show} <a class="inline-link" href="#/settings">Change filters</a></p>`;
}
