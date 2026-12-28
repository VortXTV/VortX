import { escapeHtml } from "../lib/dom";
import type { BadgePack } from "../lib/sourceBadgePack";
import { sourceBadgeSummary } from "../lib/sourceBadges";
import {
  pickShortlist, shortlistEditor, shortlistIndex, sourceTier, streamCost, tierKey, tierMatches,
  type ShortlistInput, type ShortlistPreferences, type ShortlistRow, type SourceMedia, type sourceMeasurements,
} from "../lib/sourceShortlist";
import type { Stream } from "../lib/types";
import type { SourceRow } from "../lib/sourcePaging";
import type { SourceRowFacts } from "../lib/streamRanking";
import { focusedControl, restoreControlFocus } from "./detailFocus";

type Measurements = ReturnType<typeof sourceMeasurements>;
type Input = ShortlistInput & {
  loading: boolean;
  pack?: BadgePack | null;
  current(): boolean;
  host(): HTMLElement | null;
};

function dataLabel(rate?: number) {
  if (!rate) return "";
  const amount = rate < .01 ? "under 0.01" : String(Number(rate.toFixed(2)));
  return "Est. " + amount + " GB/h";
}

function tracksLabel(measured?: SourceMedia) {
  if (!measured) return "";
  return [
    measured.audio.length && "Embedded audio " + measured.audio.join(", "),
    measured.captions.length && "Embedded subtitles " + measured.captions.join(", "),
  ].filter(Boolean).join(" · ");
}

function tierLabel(t: ReturnType<typeof sourceTier>) {
  return [t.quality, t.range, t.codec, t.instant && "Instant per add-on", t.language && "Embedded CC " + t.language]
    .filter(Boolean).join(" · ");
}

// The same names can occur on two installations. A fixed ordinal also distinguishes
// rows when an untrusted name resembles an address, key or provider configuration.
function rowLabel(row: SourceRow, input: Input) {
  const name = row.group.addon.trim();
  const provider = /^[\p{L}\p{M}\p{N} _+-]{1,48}$/u.test(name) && !/[a-z0-9_-]{24,}/i.test(name) ? name : "Add-on";
  return `${provider} · Add-on ${input.groups.indexOf(row.group) + 1} · Source ${row.index + 1}`;
}

function sourceIdentity(row: ShortlistRow) {
  const s = row.stream, h = s.behaviorHints;
  // Only already validated scalar inputs. Nested add-on extensions and sidecars
  // are untrusted and must never be serialised for an offer.
  return JSON.stringify([row.group.base, row.group.addon, row.index, s.url, s.name, s.title, s.description,
    s.infoHash, s.fileIdx, h?.filename, h?.bingeGroup, h?.notWebReady,
    typeof h?.videoHash === "string" ? h.videoHash : null, Number.isSafeInteger(h?.videoSize) ? h?.videoSize : null]);
}

function button(task: string, label: string, value = "", selected?: boolean, disabled = false) {
  const pressed = selected === undefined ? "" : task === "open" ? ` aria-expanded="${selected}"` : ` aria-pressed="${selected}"`;
  return `<button type="button" class="chip" data-action="source-shortlist" data-task="${task}"
    data-value="${escapeHtml(value)}"${pressed}${disabled ? " disabled" : ""}>${escapeHtml(label)}</button>`;
}

const wish = (task: string, value?: string) => ({ action: "source-shortlist", task, ...(value === undefined ? {} : { value }) });
const distinct = (values: (string | undefined)[]) => [...new Set(values.filter((s): s is string => !!s))];

export function sourceShortlist(profile: Parameters<typeof shortlistEditor>[0], media: Measurements) {
  const editor = shortlistEditor(profile);
  if (!editor) return;
  const index = shortlistIndex(media);
  let open = false, draft = sourceTier("");
  let deadline: number | undefined;
  let retire = () => {};

  const project = (input: Input) => {
    retire();
    let timer: ReturnType<typeof setTimeout> | undefined;
    let live = true, problem = "";
    let review: ShortlistRow | undefined;
    const current = () => live && input.current() && editor.current();
    retire = () => {
      live = false;
      clearTimeout(timer);
    };
    let pool: ReturnType<typeof index.collect> | undefined;
    // Keep the default closed control free of per-row work. Configuration edits and the
    // deadline only redraw the small panel, leaving manual rows, query and focus mounted.
    const choices = () => pool ??= index.collect(input);
    const settings = input.settings;
    const prefs = () => editor.value;
    const compact = () => prefs().layout === "default" ? settings.compactLabels : prefs().layout === "compact";
    const extra = (stream: Stream) => {
      const p = prefs();
      if (!live || (!p.showCost && !p.showTracks)) return "";
      const measured = media.get(stream);
      return [
        p.showCost && dataLabel(streamCost(stream, measured?.seconds ?? input.seconds, input.episode)),
        p.showTracks && tracksLabel(measured),
      ].filter(Boolean).join(" · ");
    };
    const fallbackExample = () => {
      for (const group of input.groups) {
        const index = group.streams.findIndex(input.allowed);
        if (index < 0) continue;
        const stream = group.streams[index];
        const facts = input.presentation?.(stream);
        if (facts) return { group, stream, index, facts };
      }
    };
    const summary = (row: { facts: SourceRowFacts }) => sourceBadgeSummary(settings, row.facts, undefined, input.pack);
    const wait = () => !!input.loading && (deadline ??= Date.now() + 5000) > Date.now();
    let used: ShortlistPreferences | undefined;
    let selected: ReturnType<typeof pickShortlist>;
    const candidate = () => {
      const next = prefs();
      if (used !== next) {
        used = next;
        selected = next.enabled ? pickShortlist(choices(), next) : undefined;
      }
      return selected;
    };
    const offer = () => {
      clearTimeout(timer);
      if (!prefs().enabled) return "";
      const chosen = candidate();
      if (chosen?.tier !== 1 && wait()) {
        timer = setTimeout(() => {
          if (!current()) return;
          const panel = input.host()?.querySelector<HTMLElement>("[data-shortlist-offer]");
          if (panel) panel.innerHTML = offer();
        }, Math.max(1, deadline! - Date.now()));
        return '<span role="status">Looking for tier 1 for up to 5 seconds. You can choose a source below now.</span>';
      }
      if (!chosen) return '<span role="status">No eligible match at Watch quality. Choose a source below or change the filters.</span>';
      const { row, tier } = chosen;
      const fallback = tier !== 1;
      const label = tier ? "Tier " + tier : "Best available outside your tiers";
      if (fallback && !review) {
        return `<span role="status">Tier 1 unavailable. ${label} is available.</span>
          ${button("fallback", tier ? "Review tier " + tier : "Review another match")}`;
      }
      const cost = prefs().preferData || prefs().showCost ? dataLabel(row.cost) || "Usage unknown" : "";
      const note = [cost, prefs().showTracks && tracksLabel(row.measured)].filter(Boolean).join(" · ");
      return `<div class="shortlist-description" role="status"><strong>${label} · ${escapeHtml(rowLabel(row, input))}</strong>
          <div class="stream-meta">${summary(row)}</div>
          <span class="small">${escapeHtml([row.facts.linkLabel, note].filter(Boolean).join(" · "))}</span></div>
        ${review ? button("cancel", "Cancel") + button("play", "Play this source") : button("review", "Review source")}`;
    };
    const controls = () => {
      const p = prefs(), available = choices(), rows = available.rows;
      if (!available.qualities.includes(draft.quality)) draft = sourceTier(available.qualities[0] ?? "");
      const eligible = rows.filter(r => r.quality === draft.quality);
      const availableCodecs = distinct(eligible.map(r => r.codec));
      const availableRanges = distinct(eligible.flatMap(r => r.ranges));
      const captions = distinct(eligible.flatMap(r => r.measured?.captions ?? []));
      const instant = eligible.some(r => r.instant);
      const matched = eligible.find(r => tierMatches(r, draft));
      const duplicate = p.tiers.some(t => tierKey(t) === tierKey(draft));
      const tiers = p.tiers.map((t,i) => {
        const number = String(i+1);
        return `<li><span>${escapeHtml(tierLabel(t))}${rows.some(r => tierMatches(r,t)) ? "" : " · No match"}</span>
          ${i ? button("up", "Move tier " + number + " up", String(i)) : ""}
          ${button("remove", "Remove tier " + number, String(i))}</li>`;
      }).join("");
      const facet = (field: "range" | "codec" | "language", label: string, values: string[]) =>
        values.length || draft[field] ? `<div class="source-quick" role="group" aria-label="${label}">
          ${button(field, "Any " + label.toLowerCase(), "", !draft[field])}
          ${values.map(v => button(field, v, v, draft[field] === v)).join("")}</div>` : "";
      const builder = available.qualities.length && p.tiers.length < 3
        ? `<div class="source-quick" role="group" aria-label="Available resolutions">
            ${available.qualities.map(q => button("quality", q, q, draft.quality === q)).join("")}</div>
          ${facet("range", "Range", availableRanges)}${facet("codec", "Codec", availableCodecs)}
          ${facet("language", "Embedded subtitles", captions)}
          <div class="source-quick">${instant || draft.instant ? button("instant", "Instant per add-on only", "", draft.instant) : ""}
            ${button("add", !p.tiers.length ? "Add tier and turn on" : "Add tier " + (p.tiers.length + 1), "", undefined, duplicate || !matched)}
            ${duplicate ? '<span class="small">Already in your tiers</span>' : !matched ? '<span class="small">No match</span>' : ""}
          </div>` : "";
      const example = matched ?? rows[0] ?? fallbackExample();
      const preview = example ? `<div class="shortlist-preview" data-shortlist-preview aria-live="polite">
          <strong>${compact() ? "Compact" : "Full"} preview</strong>
          <div class="stream-meta">${summary(example)}</div>
          ${compact() ? "" : `<span>${escapeHtml(rowLabel(example,input))}</span>`}
          <span>${escapeHtml(extra(example.stream))}</span></div>` : "";
      return `<div class="shortlist-settings">
        <div class="shortlist-rules"><strong>Priority tiers</strong>
          <p class="muted small">Up to three, tried in order for this profile on this device. Only available links with clear audio at Watch quality qualify.</p>
          ${tiers ? `<ol>${tiers}</ol>` : ""}
          ${!available.qualities.length ? '<p class="small">No eligible resolutions in this list.</p>' : ""}
          ${builder}
          <div class="source-quick">${tiers ? button("enabled", p.enabled ? "Shortlist on" : "Shortlist off", "", p.enabled) : ""}
          ${button("cheaper", "Prefer lower GB/h", "", p.preferData)}</div>
        </div>
        <div class="shortlist-format"><strong>Source rows</strong>
          <div class="source-quick" role="group" aria-label="Source row layout">
            ${button("layout","Use settings","default",p.layout==="default")}
            ${button("layout","Compact","compact",p.layout==="compact")}${button("layout","Full","full",p.layout==="full")}
          </div>
          <div class="source-quick">${button("cost","Estimated GB/h","",p.showCost)}
            ${button("tracks","Embedded languages","",p.showTracks)}</div>
          ${preview}
          <p class="muted small">Usage needs the exact file size and a known runtime. Embedded languages appear only after the player reports them for this file.</p>
        </div></div>`;
    };

    let identity = "";
    const markup = () => {
      const selected = candidate();
      identity = selected ? sourceIdentity(selected.row) : "";
      return `<div class="shortlist-heading">
          ${button("open", open ? "Close shortlist settings" : "Shortlist & display", "", open)}
          <div data-shortlist-offer>${offer()}</div></div>
        ${problem ? `<p role="alert">${problem}</p>` : ""}${open ? controls() : ""}`;
    };
    const press = (node: HTMLElement): ShortlistRow | "redraw" | undefined => {
      const panel = node.closest<HTMLElement>("[data-shortlist]");
      if (!panel || panel.hidden || (node as HTMLButtonElement).disabled || !current()) return;
      const {task, value = ""} = node.dataset;
      const p = prefs(), chosen = candidate();
      const tiers = p.tiers.slice();
      let next: ShortlistPreferences | undefined;
      let focus = wish(task ?? "open", value);
      problem = "";
      if (task === "play") {
        if (!review || review !== chosen?.row || review.group.streams[review.index] !== review.stream ||
            !input.groups.includes(review.group) || identity !== sourceIdentity(review) || !input.allowed(review.stream)) return "redraw";
        const accepted = review;
        review = undefined;
        return accepted;
      }
      review = undefined;
      if (task === "review" || task === "fallback") {
        if (!chosen || (task === "review") !== (chosen.tier === 1) || (task === "fallback" && wait()) ||
            identity !== sourceIdentity(chosen.row)) return "redraw";
        review = chosen.row;
        focus = wish("cancel");
      } else if (task === "cancel") focus = wish(chosen?.tier === 1 ? "review" : "fallback");
      else if (task === "open") open = !open;
      else if (!open) return;
      else if (task === "quality") draft = sourceTier(value);
      else if (task === "range" || task === "codec" || task === "language") draft = {...draft, [task]: value};
      else if (task === "instant") draft = {...draft, instant: !draft.instant};
      else if (task === "add" && tiers.length < 3 && choices().rows.some(r => tierMatches(r, draft))) {
        next = { ...p, enabled: true, tiers: [...tiers, draft] };
        focus = wish("enabled");
      } else if (task === "remove" || task === "up") {
        const at = Number(value);
        if (!tiers[at]) return;
        if (task === "remove") tiers.splice(at,1);
        else if (at > 0) [tiers[at-1],tiers[at]] = [tiers[at],tiers[at-1]];
        next = { ...p, tiers, enabled: p.enabled && !!tiers.length };
        focus = tiers.length ? wish("remove", String(Math.max(0, at-1))) : wish("quality");
      } else if (task === "enabled") next = {...p, enabled: !p.enabled};
      else if (task === "cheaper") next = {...p, preferData: !p.preferData};
      else if (task === "cost") next = {...p, showCost: !p.showCost};
      else if (task === "tracks") next = {...p, showTracks: !p.showTracks};
      else if (task === "layout" && (value === "default" || value === "compact" || value === "full")) next = {...p, layout:value};
      if (next) {
        if (!editor.save(next)) problem = "Could not save your choices. Check storage and reopen Sources.";
        else if (task === "layout" || task === "cost" || task === "tracks") return "redraw";
      }
      if (!current()) return "redraw";
      const previous = focusedControl(panel);
      panel.innerHTML = markup();
      restoreControlFocus(panel, previous, [focus, wish("open")]);
    };
    return { html: `<section class="source-shortlist" data-shortlist aria-label="Source shortlist">${markup()}</section>`,
      disarm() {
        review = undefined;
        clearTimeout(timer);
        // The media gesture completes before any cosmetic work. On Back, another
        // Play always needs a new review, including after a manual selection.
        queueMicrotask(() => {
          if (!live) return;
          const panel = input.host()?.querySelector<HTMLElement>("[data-shortlist-offer]");
          if (panel?.querySelector('[data-task="play"]')) panel.innerHTML = offer();
        });
      },
      press, compact: compact(), extra, current };
  };
  return { current: editor.current, retire: () => retire(), project };
}
