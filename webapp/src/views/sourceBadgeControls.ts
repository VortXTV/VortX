import { escapeHtml } from "../lib/dom";
import { accentById, type Settings } from "../lib/settings";
import { STYLE, TINTS, readTints } from "../lib/sourceBadgeSettings";
import { markExample, markOptions, marks, matchingMarks, type sourceMarks } from "../lib/sourceMarks";
import type { SourceRowFacts } from "../lib/streamRanking";
import { badgePainter, resolveBadge, sourceBadgeSummary, sourceBadgeData as data } from "../lib/sourceBadges";
import { colourNote } from "../lib/sourceBadgeColours";

const copy = data.userVisibleText;
const examples = {
  quality: resolveBadge("quality", "4K")!,
  range: resolveBadge("pill", "DV")!,
  audio: resolveBadge("pill", "ATMOS 5.1")!,
  sourceType: resolveBadge("fact", "Remux")!,
  codec: resolveBadge("fact", "HEVC")!,
  size: resolveBadge("fact", "18.4 GB")!,
  seeders: resolveBadge("fact", "87 seeders")!,
  languages: resolveBadge("fact", "EN FR")!,
  direct: resolveBadge("fact", "Direct")!,
};

export function badgeStyleControls(s: Settings): string {
  const preview = s[STYLE] === "classic" ? '<span class="qtag">DV</span>' : badgePainter(s)(examples.range);
  const choices = Object.entries(copy.settings.badgeStyleValues).map(([id, label]) =>
    `<button class="chip${id === s[STYLE] ? " selected" : ""}" data-action="badge-style" data-style="${id}" aria-pressed="${id === s[STYLE]}">${label}</button>`
  ).join("");
  return `<div class="sb-style" role="group" aria-label="${copy.settings.badgeStyleRow}">${preview}${choices}</div>`;
}

type MarkEditor = ReturnType<typeof sourceMarks>;

export function personalBadges(choices: string[] | null, facts: SourceRowFacts): string {
  return matchingMarks(choices, facts).map(mark =>
    `<span class="qtag" data-personal-mark><span aria-hidden="true">${mark.symbol}</span>&nbsp;${mark.label}</span>`
  ).join("");
}

function markPreview(s: Settings, values: string[], selected?: string): string {
  const example = selected && selected !== "off" ? selected : values.find(value => value !== "off");
  if (!example) return "Choose a detail to preview a badge.";
  const facts = markExample(example);
  return `Example ${sourceBadgeSummary(s, facts)}${personalBadges(values, facts)}`;
}

export function markControls(editor: MarkEditor, s: Settings): string {
  const values = editor?.choices();
  if (!values) return '<span class="settings-row-sub">Unavailable for this profile</span>';
  const fields = marks.map(({ symbol, label }, i) =>
    `<label class="sb-style"><span aria-hidden="true">${symbol}</span> ${label}
      <select class="settings-select" data-select="source-marks" data-mark="${i}" aria-label="${label} matches">
        ${markOptions.map(value => `<option value="${value}"${values[i] === value ? " selected" : ""}>${value === "off" ? "Off" : value}</option>`).join("")}
      </select></label>`).join("");
  return `<div data-mark-editor><div class="sb-style">${fields}</div>
    <span class="sb-sample small" role="status" data-mark-preview>${markPreview(s, values)}</span></div>`;
}

export function wireMarkControls(host: HTMLElement, editor: MarkEditor, s: Settings): void {
  const panel = host.querySelector<HTMLElement>("[data-mark-editor]");
  if (!panel || !editor) return;
  const preview = panel.querySelector<HTMLElement>("[data-mark-preview]")!;
  panel.querySelectorAll<HTMLSelectElement>("select[data-mark]").forEach((field, i) => {
    field.addEventListener("change", () => {
      if (!field.isConnected) return;
      const saved = editor.save(i, field.value);
      const values = editor.choices();
      if (!values) { panel.textContent = "Reopen Settings to see your badges."; return; }
      field.value = values[i];
      preview.innerHTML = saved ? markPreview(s, values, field.value) : "Could not save this badge on this browser.";
    });
  });
}

export function badgeColours(s: Settings): string {
  if (s[STYLE] !== "tinted") return "";
  const tints = readTints(s[TINTS]), paint = badgePainter(s), accent = accentById(s.accentID).base;
  const words = copy.colours;
  const categories = Object.entries(words.categories).map(([key, label]) => {
    const value = tints[key];
    const note = value ? colourNote(value, accent) : null;
    const message = note === "status" ? words.noteStatus : note === "vortxColour" ? words.noteVortxColour : "";
    const swatches = data.swatches.map(({name, hex}) =>
      `<button class="sb-swatch" data-action="badge-tint" data-category="${key}" data-tint="${hex}" style="--sw:${hex}" aria-label="${label}, ${name}" title="${name}" aria-pressed="${value === hex}"></button>`
    ).join("");
    return `<fieldset class="sb-colours"><legend>${label}</legend>
      <div class="sb-style">${paint(examples[key as keyof typeof examples])}
        <button class="chip${value ? "" : " selected"}" data-action="badge-tint" data-category="${key}" aria-pressed="${!value}" aria-label="${label}, ${words.automaticSpoken}">${words.automatic}</button>
        <label>${words.custom} <input type="color" data-action="badge-picker" data-colour="${key}" value="${value ?? accent}" aria-label="${label}, ${words.custom}"></label>
      </div>
      <div class="sb-swatches">${swatches}</div>
      ${message ? `<p class="settings-row-sub" role="status">${message}</p>` : ""}
    </fieldset>`;
  }).join("");
  return `<details class="sb-options"><summary tabindex="0">${words.title}</summary>
    <p class="settings-row-sub">${words.footer}</p>${categories}
    <button class="chip" data-action="badge-reset">${words.reset}</button></details>`;
}

export function badgeChoices(s: Settings, preview?: SourceRowFacts): string {
  const words = copy.chooser;
  const partial = { quality:"1080p", pills:[], facts:[], factsLine:"", showsCached:false };
  const first = preview ?? { ...partial, quality:"4K", pills:["DV","ATMOS 5.1"], facts:["HEVC","18.4 GB"] };
  const previews = (["plain","tinted"] as const).map(style => {
    const label = words[style];
    return `<div class="sb-choice"><div role="group" aria-label="${words.previewSpoken.replace("{style}", label)}">
      <div class="sb-sample"><span class="small muted">${preview ? "From your source list" : "Example"}</span>${sourceBadgeSummary(s, first, style)}</div>
      <div class="sb-sample"><span class="small muted">Example · Other details unknown</span>${sourceBadgeSummary(s, partial, style)}</div></div>
      <button class="btn-primary" data-choice="${style}">${label}</button></div>`;
  }).join("");
  return `<h2 id="sb-title">${words.title}</h2><p id="sb-body">${words.body}</p>
    <div class="sb-previews">${previews}</div>
    <button class="chip" data-choice="keep">${escapeHtml(words.keep)}</button>`;
}

// A short glyph is only needed when the full badge itself exceeds the text column.
// An invisible full run remains measurable while condensed, so wider rows restore it.
export function fitBadges(root: HTMLElement): ResizeObserver | undefined {
  if (typeof ResizeObserver === "undefined") return;
  const observer = new ResizeObserver(entries => {
    for (const { target, contentRect } of entries) {
      target.querySelectorAll<HTMLElement>(".sb-full").forEach(full => {
        const badge = full.parentElement!;
        const padding = 2 * parseFloat(getComputedStyle(badge).paddingLeft);
        badge.classList.toggle("sb-condensed", full.getBoundingClientRect().width + padding > contentRect.width);
      });
    }
  });
  root.querySelectorAll(".sb-row, .sb-sample").forEach(row => {
    if (row.querySelector(".sb-full")) observer.observe(row);
  });
  return observer;
}

export function blockHeldActivation(event: KeyboardEvent): void {
  if (event.repeat && (event.key === "Enter" || event.key === " ")) {
    event.preventDefault();
    event.stopPropagation();
  }
}

// The modal lives outside Detail. An asynchronous ratings or trailer redraw must not discard the choice.
export function openBadgeChooser(s: Settings, answer: (choice: string) => void, preview?: SourceRowFacts): () => void {
  const dialog = document.createElement("dialog");
  dialog.id = "source-badge-chooser";
  dialog.setAttribute("aria-labelledby", "sb-title");
  dialog.setAttribute("aria-describedby", "sb-body");
  dialog.innerHTML = badgeChoices(s, preview);
  const sizes = fitBadges(dialog);
  const page = location.href;
  const entry = { sourceBadges: true };
  let pushed = false;
  const pop = () => {
    pushed = false;
    finish(location.href === page ? "back" : undefined);
  };
  function finish(choice?: string) {
    if (!dialog.isConnected) return;
    window.removeEventListener("popstate", pop);
    sizes?.disconnect();
    dialog.close();
    dialog.remove();
    if (pushed && history.state?.sourceBadges && location.href === page) history.back();
    if (choice) answer(choice);
  }
  dialog.addEventListener("cancel", event => { event.preventDefault(); finish("back"); });
  dialog.addEventListener("keydown", blockHeldActivation);
  dialog.addEventListener("keydown", event => {
    if (["Escape", "Backspace", "BrowserBack", "GoBack", "XF86Back", "Menu", "ContextMenu"].includes(event.key)) {
      event.preventDefault();
      event.stopPropagation();
      finish("back");
    }
  });
  dialog.querySelectorAll<HTMLButtonElement>("[data-choice]").forEach(button =>
    button.addEventListener("click", () => finish(button.dataset.choice)));
  document.body.appendChild(dialog);
  dialog.showModal();
  dialog.querySelector<HTMLButtonElement>("button")?.focus();
  // A same-URL entry lets browser Back dismiss the chooser without leaving the source list.
  try {
    history.pushState(entry, "", page);
    pushed = true;
    window.addEventListener("popstate", pop);
  } catch { /* Some embedded browsers disable history. Escape and the remote still work. */ }
  return () => finish();
}
