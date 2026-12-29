import { displayText } from "../lib/displayText";
import { escapeHtml } from "../lib/dom";
import { importLimit, type HomeLayout, type LayoutPreview, type RowStyle } from "../lib/homeLayout";

const orders = { provider: "Provider order", latest: "Latest first", earliest: "Earliest first" };
const shapes = { default: "Profile default", portrait: "Portrait", landscape: "Landscape" };

export function styleSummary(style: RowStyle | undefined, wide: boolean) {
  return orders[style?.order ?? "provider"] + " · " + shapes[style?.artwork ?? (wide ? "landscape" : "portrait")];
}

export function dashboardShell(): string {
  return `<section class="catalog-dashboard" id="catalog-dashboard" aria-labelledby="catalog-heading" hidden>
    <header class="layout-line">
      <div class="layout-caption"><h2 id="catalog-heading">Home layout</h2>
        <p>Changes appear on Home immediately and stay with this profile on this device.</p></div>
      <button class="board-unhide" type="button" id="xperience-export">Export folders</button>
      <button class="board-unhide" type="button" id="catalog-reset">Reset layout</button>
      <button class="board-unhide" type="button" id="catalog-done">Done</button>
    </header>
    <section id="catalog-presentation" class="layout-preview" aria-labelledby="catalog-presentation-label" hidden>
      <h3 id="catalog-presentation-label">Movies and series</h3>
      <button type="button" id="catalog-repeats" class="board-unhide" aria-pressed="false" aria-describedby="catalog-repeat-help">Hide repeats</button>
      <p id="catalog-repeat-help">Keep each title in its first visible catalogue. Closed folders and titles waiting for Load more don’t count.</p>
      <p>Choose order and artwork on each row below. Release order uses loaded titles and puts unknown dates last. Profile default follows your poster orientation in Appearance.</p>
    </section>
    <section id="home-watch-options" class="layout-preview" aria-labelledby="home-watch-label" hidden>
      <h3 id="home-watch-label">Watched on Home</h3>
      <div class="layout-line" role="group" aria-labelledby="home-watch-label" aria-describedby="home-watch-help">
        <button type="button" class="board-unhide" id="home-watch-show">Show</button>
        <button type="button" class="board-unhide" id="home-watch-dim">Dim</button>
        <button type="button" class="board-unhide" id="home-watch-hide">Hide</button>
      </div>
      <p id="home-watch-help">Applies to finished titles in catalogues and Top Picks. Watching an episode keeps the series visible.</p>
      <div class="layout-line">
        <button type="button" class="board-unhide" id="home-cw-split">Split Continue Watching by type</button>
        <button type="button" class="board-unhide" id="home-watch-recent" aria-describedby="home-recent-help">Show Recently Watched</button>
      </div>
      <p id="home-recent-help">Uses confirmed profile history and completions recorded in this session. File imports stay in Watch history.</p>
    </section>
    <section id="home-release-options" class="layout-preview" aria-labelledby="release-heading" hidden>
      <h3 id="release-heading">Latest releases</h3>
      <p id="release-help">Choose rows for releases from today and yesterday. Only visible titles count. Hidden rows and closed folders stay out. Reset layout keeps these choices.</p>
      <div class="layout-line" id="release-sources" role="group" aria-labelledby="release-heading" aria-describedby="release-help"></div>
      <div class="layout-line">
        <button type="button" class="board-unhide" id="release-all" aria-pressed="false">All visible rows</button>
        <button type="button" class="board-unhide" id="release-clear" hidden>Turn off</button>
        <span id="release-status" role="status"></span>
      </div>
    </section>
    <section id="home-shelf-options" class="layout-preview" aria-labelledby="shelf-heading" hidden>
      <h3 id="shelf-heading">Discover shelves</h3>
      <p>Save a filter from Discover to add a shelf. Shelves update from loaded titles in visible Home catalogs. Reset layout keeps these shelves.</p>
      <div id="shelf-list"></div>
      <p id="shelf-status" role="status"></p>
    </section>
    <section class="layout-preview" aria-label="Home preview">
      <h3>View on Home</h3>
      <div id="catalog-preview"></div>
    </section>
    <div id="xperience-export-panel" hidden>
      <p>Share this JSON only with people you trust. It includes your folder names, public catalogue IDs and selected genres.</p>
      <textarea class="search-input" id="xperience-output" rows="4" readonly aria-label="Exported Xperience folders"></textarea>
      <a class="board-unhide" id="xperience-download" download="VortX-folders.json">Download JSON</a>
    </div>
    <div class="layout-sources">
      <section><h3>Folders</h3>
        <div class="layout-line">
          <input id="folder-new" class="search-input" aria-label="New folder name" placeholder="Folder name" maxlength="60" autocomplete="off">
          <button class="board-unhide" type="button" id="folder-add">Create folder</button>
        </div>
        <p>Use Move to folder on a catalogue. Removing a folder returns its rows to Home.</p>
      </section>
      <section id="catalog-bingecat"></section>
      <section><h3>Xperience</h3>
        <p>Choose or paste a collection or profile export up to 512 KB. Import folders, pins and supported genres for installed catalogues.</p>
        <input type="file" id="xperience-file" accept=".json,application/json" aria-label="Xperience JSON file">
        <textarea class="search-input" rows="2" id="xperience-text" autocomplete="off" autocapitalize="off" spellcheck="false"
          aria-label="Paste Xperience JSON" placeholder="Paste Xperience JSON"></textarea>
        <div id="xperience-summary" role="status"></div>
        <div class="layout-line">
          <button id="xperience-preview" class="board-unhide" type="button">Preview</button>
          <button id="xperience-apply" class="board-unhide" type="button" hidden>Apply folders</button>
          <button id="xperience-cancel" class="board-unhide" type="button">Cancel</button>
        </div>
      </section>
    </div>
    <p id="catalog-status" role="status"></p>
    <div id="catalog-list"></div>
  </section>`;
}

export function bindImport(current: () => boolean, parse: (text: string) => LayoutPreview, status: HTMLElement,
  commit: (preview: LayoutPreview) => boolean) {
  const file = document.getElementById("xperience-file") as HTMLInputElement;
  const text = document.getElementById("xperience-text") as HTMLTextAreaElement;
  const summary = document.getElementById("xperience-summary")!;
  const apply = document.getElementById("xperience-apply")!;
  let preview: LayoutPreview | undefined, generation = 0;

  function clear(wipe = true) {
    generation++;
    preview = undefined;
    summary.textContent = "";
    apply.hidden = true;
    file.value = "";
    if (wipe) text.value = "";
  }
  function show(raw: string) {
    if (!current()) return;
    try {
      preview = parse(raw);
      const rows = preview.groups.reduce((count, group) => count + group.rows.length, 0);
      const filters = Object.values(preview.genres);
      const genre = filters.length ? " Genres · " + filters.join(", ") + "." : "";
      const skipped = preview.skipped ? ` Skipped ${preview.skipped} hidden, unavailable, repeated or filtered sources.` : "";
      summary.textContent = `Move ${rows} matching row${rows === 1 ? "" : "s"} into ${preview.groups.map(group => group.name).join(", ")}.${genre}${skipped}`;
      status.textContent = "";
      apply.hidden = false;
      apply.focus();
    } catch {
      status.textContent = "Check the export and its 512 KB limit. At least one visible installed catalogue must match unambiguously.";
    }
  }
  text.addEventListener("input", () => clear(false));
  document.getElementById("xperience-preview")!.addEventListener("click", () => {
    const raw = text.value;
    clear();
    show(raw);
  });
  file.addEventListener("change", async () => {
    const selected = file.files?.[0];
    clear();
    if (!selected || !current()) return;
    if (!selected.size || selected.size > importLimit) {
      status.textContent = "Choose a non-empty JSON file up to 512 KB.";
      return;
    }
    const mine = generation;
    try {
      const bytes = await selected.arrayBuffer();
      if (mine !== generation || !current()) return;
      show(new TextDecoder("utf-8", { fatal: true }).decode(bytes));
    } catch {
      if (mine === generation && current()) status.textContent = "Could not read this JSON file.";
    }
  });
  file.addEventListener("cancel", () => clear());
  document.getElementById("xperience-cancel")!.addEventListener("click", () => {
    clear();
    status.textContent = "Import cancelled.";
    text.focus();
  });
  apply.addEventListener("click", () => {
    if (!preview || !current()) return;
    if (commit(preview)) { clear(); document.getElementById("catalog-done")?.focus(); }
  });
  return clear;
}

interface Entry {
  key: string;
  number: number;
  name: string;
  source: string;
  group?: number;
  folder?: boolean;
  presentation?: boolean;
  genre?: { expanded: boolean; options?: string[]; selected?: string };
  first: boolean;
  last: boolean;
}

export function layoutEntry(saved: HomeLayout, entry: Entry, choosing: boolean): string {
  const { key, name, number, source, folder, group, genre } = entry;
  const pinned = saved.pinned.includes(key), hidden = saved.hidden.includes(key);
  const folderHidden = group !== undefined && saved.hidden.includes(saved.folders[group].id);
  const prefix = folder ? "folder" : "catalog";
  const id = (action: string) => `${prefix}-${action}-${number}`;
  const button = (action: string, label: string, extra = "") =>
    `<button type="button" class="board-unhide" id="${id(action)}" ${extra}>${label}</button>`;
  const input = escapeHtml(folder ? name : saved.names[key] ?? "");
  const style = saved.rowStyles?.[key];
  const choices = (title: string, labels: Record<string, string>, selected: string) =>
    `<div class="layout-line catalog-choices" role="group" aria-label="${title} for ${escapeHtml(name)}">
      <span>${title}</span>${Object.entries(labels).map(([action, label]) =>
        button(action, label, `aria-pressed="${action === selected}"`)).join("")}</div>`;
  return `<section class="layout-entry${group !== undefined ? " layout-member" : ""}" aria-labelledby="${id("label")}">
    <div class="layout-line">
      <div class="layout-caption"><h3 id="${id("label")}">${escapeHtml(name)}</h3>
      <p>${escapeHtml(source)}${hidden ? " · Hidden" : folderHidden ? " · Folder hidden" : ""}${pinned ? " · Pinned" : ""}</p></div>
      <div class="layout-line layout-actions">
        ${genre ? button("genre", "Genre", `aria-label="Genre for ${escapeHtml(name)}" aria-expanded="${genre.expanded}"`) : ""}
        ${button("pin", pinned ? "Unpin" : "Pin", `aria-pressed="${pinned}"`)}
        ${button("up", "Move up", entry.first ? "disabled" : "")}
        ${button("down", "Move down", entry.last ? "disabled" : "")}
        ${folder ? button("visibility", hidden ? "Show folder" : "Hide folder") + button("remove", "Remove folder") :
          button("visibility", hidden ? "Show" : "Hide") +
          button("folder", group === undefined ? "Move to folder" : "Change folder", `aria-expanded="${choosing}"`)}
      </div>
    </div>
    ${genre?.expanded ? `<div class="layout-line layout-genres" role="group" aria-label="Choose a genre for ${escapeHtml(name)}">
      ${genre.options ? genre.options.map((option, i) =>
        `<button type="button" class="board-unhide" id="${id("pick")}-${i}" data-genre-choice="${escapeHtml(option)}" aria-pressed="${option === genre.selected}">${escapeHtml(displayText(option))}</button>`).join("") :
        `<input class="search-input" id="${id("custom")}" maxlength="60" autocomplete="off" spellcheck="false"
          aria-label="Genre for ${escapeHtml(name)}" placeholder="Genre name" value="${escapeHtml(genre.selected ?? "")}">
        ${button("applygenre", "Apply genre")}`}
      ${saved.genres?.[key] ? button("clear", "Clear genre") : ""}
      ${button("cancelgenre", "Cancel", "data-genre-cancel")}
    </div>` : ""}
    ${choosing ? `<div class="layout-line layout-destinations" role="group" aria-label="Choose a destination">
      ${group !== undefined ? button("out", "Move to Home") : ""}
      ${saved.folders.map((target, i) => i === group ? "" :
        `<button type="button" class="board-unhide" id="catalog-into-${i}">${escapeHtml(target.name)}</button>`).join("")}
      ${button("cancel", "Cancel")}
    </div>` : ""}
    ${entry.presentation ? `<div class="layout-line catalog-style">
      ${choices("Order", orders, style?.order ?? "provider")}
      ${choices("Artwork", shapes, style?.artwork ?? "default")}
    </div>` : ""}
    <div class="layout-line layout-rename">
      <input class="search-input" id="${id("name")}" maxlength="60" autocomplete="off" value="${input}"
        aria-label="${folder ? "Folder name" : "Row name, leave blank to restore"}" placeholder="${escapeHtml(name)}">
      ${button("save", "Save name")}
    </div>
  </section>`;
}
