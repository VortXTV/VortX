import { displayText, plainDisplayText } from "../lib/displayText";
import { acceptsCatalog, catalogRefs, supportsCatalogGenre, supportsResource, type CatalogRef } from "../lib/addon";
import { escapeHtml } from "../lib/dom";
import { catalogKey, freshHomeDefaults, openHomeViewer } from "../lib/homeChoices";
import {
  blankLayout, catalogueLabel, exportFolders, exportGuard, folderID, importXperience, isBingeCat, layoutGenre, layoutName,
  readLayout, visibleBingeSearch, type HomeLayout, type HomeFolder,
} from "../lib/homeLayout";
import { newProfileEditEventID } from "../lib/nativeProfileEvents";
import { catalogLayoutDigest } from "../lib/nativeSyncProjection";
import { isRailHidden } from "../lib/store";
import type { Addon } from "../lib/types";
import { playerPosterSetting, viewerLocal } from "../lib/viewerLocal";
import { bindImport, layoutEntry, styleSummary } from "./catalogDashboard";
import { catalogRows, ordinary, previewAllowed, type MountedTitle } from "./catalogRows";

// Detail overlays the mounted board. Remember only its initiating cell, for that board's lifetime.
const returns = new WeakMap<HTMLElement, { binding: string; folder?: string; row: string; href: string }>();

// A local Home read must not initialise the navigation roster. A different tab may
// be about to select a newly created Kids profile. Only native Auto needs that roster.
function profileLandscape(): boolean {
  const posters = viewerLocal("player-posters");
  if (!posters) return false;
  if (posters.binding) return playerPosterSetting()?.landscape === true;
  try { return localStorage.getItem(posters.key) === "landscape" && posters.current(); }
  catch { return false; }
}

function hiddenRows(saved: HomeLayout) {
  const hidden = new Set(saved.hidden);
  for (const folder of saved.folders) {
    if (hidden.has(folder.id)) for (const key of folder.rows) hidden.add(key);
  }
  return hidden;
}

/** Installation and request indices never change, even when mounted rows change parents.
 *  Synced exclusions precede local layout and are not editable here. */
export function catalogLayout(refs: CatalogRef[], addons: Addon[]) {
  const viewer = openHomeViewer();
  const previous = document.getElementById("home-catalogs");
  const back = previous ? returns.get(previous) : undefined;
  const received = viewer?.catalogLayout;
  const keys = refs.map(catalogKey);
  const wire = received ? refs.map(({ addon, def }) => catalogLayoutDigest([addon.transportUrl, def.type, def.id].join("|"))) : [];
  const rank = new Map<string, number>();
  received?.order.forEach((key, index) => { if (!rank.has(key)) rank.set(key, index); });
  const excluded = new Set(received?.hidden), blocked = new Set<number>();
  wire.forEach((key, i) => { if (excluded.has(key)) blocked.add(i); });
  const indices = refs.map((_, i) => i).sort((a, b) => (rank.get(wire[a]) ?? Infinity) - (rank.get(wire[b]) ?? Infinity));
  const hidden = new Set(blocked);
  const required = refs.map(({ def }) => !acceptsCatalog(def, "browse"));
  indices.forEach(i => { if (required[i]) hidden.add(i); });
  const genres = new Map<number, string>();
  const fallback = { indices, hidden, blocked, genres, editable: false, names: {} as Record<number, string>,
    readable: () => false, allowedGenre: () => false, bind: () => {} };
  if (!viewer) return fallback;
  const key = "vortx.web.catalog-layout.v1." + viewer.binding;
  const legacyKey = "vortx.web.hiddenRails.v1", discovery = JSON.stringify(received);
  let raw: string | null, legacyHidden: string | null;
  let saved: HomeLayout;
  try {
    raw = localStorage.getItem(key);
    legacyHidden = localStorage.getItem(legacyKey);
    const parsed = readLayout(raw);
    if (!parsed) return fallback;
    saved = raw === null && !received && legacyHidden === null && freshHomeDefaults("vortx.web.home.v1." + viewer.binding)
      ? { ...parsed, hideRepeats: true, freshDefaults: true } : parsed;
  } catch { return fallback; }
  const publishable = exportGuard(addons);
  const safeGenre = (value: string) => layoutGenre(value, publishable) && layoutGenre(plainDisplayText(value), publishable);
  const allowedGenre = (i: number, genre: string) => safeGenre(genre) &&
    supportsCatalogGenre(refs[i], genre) && keys[i] === catalogKey(refs[i]);
  // A queued page can resume before another tab's visibility change delivers its storage event.
  const readable = () => {
    try { return localStorage.getItem(key) === raw; } catch { return false; }
  };
  const needsGenre = (i: number) => {
    const genre = saved.genres?.[keys[i]];
    return genre ? !allowedGenre(i, genre) : required[i];
  };
  const names: Record<number, string | undefined> = {};
  const initiallyHidden = hiddenRows(saved);
  indices.forEach(i => {
    names[i] = saved.names[keys[i]];
    const genre = saved.genres?.[keys[i]];
    if (genre) genres.set(i, genre);
    if (blocked.has(i) || initiallyHidden.has(keys[i]) || needsGenre(i)) hidden.add(i);
    else hidden.delete(i);
  });

  // Ambiguous or oversized manifests disable edits, but never cancel saved exclusions or filters.
  if (refs.length > 512 || new Set(keys).size !== keys.length) return { ...fallback, readable, allowedGenre };

  function bind(current: () => boolean, title: (ref: CatalogRef) => string, visibility: (index: number, hide: boolean, changed: boolean) => void,
    retire: () => void, resetWatch: () => void, refreshReleases: (repeatsChanged?: boolean) => void,
    trackImage?: (card: HTMLElement) => void) {
    const edit = document.getElementById("edit-catalogs")!, dashboard = document.getElementById("catalog-dashboard")!;
    const list = document.getElementById("catalog-list")!, home = document.getElementById("home-catalogs")!;
    const status = document.getElementById("catalog-status")!, binge = document.getElementById("catalog-bingecat")!;
    if (!edit || !dashboard || !home || !list || !status || !binge) return;
    const rows = refs.map((_, i) => document.getElementById("rail-" + i)?.closest<HTMLElement>(".rail-section"));
    const available = indices.filter(i => rows[i]);
    const index = new Map(available.map(i => [keys[i], i]));
    const managed = (i: number) => ordinary(refs[i].def.type);
    const profileWide = profileLandscape();
    const panels = new Map<HTMLElement, number[]>();
    let displayed: number[] = [];
    const repeats = document.getElementById("catalog-repeats")!;
    document.getElementById("catalog-presentation")!.hidden = !available.some(managed);
    // Removing a hidden installation from the candidates must not silently retarget its
    // portable coordinates to another installation with the same catalogue.
    const coordinates = ({ addon, def }: CatalogRef) => JSON.stringify([addon.manifest.id, def.type, def.id]);
    const unavailable = new Set(refs.filter((_, i) => !rows[i]).map(coordinates));
    const safeRefs = available.map(i => refs[i]).filter(ref => !unavailable.has(coordinates(ref)));
    const active = () => current() && document.getElementById("edit-catalogs") === edit && !!viewer?.current();
    const presentation = catalogRows(keys, rows, profileWide, () => active() && readable(), trackImage);
    const installed = addons.filter(addon => isBingeCat(addon.transportUrl));
    const bingeRows = available.filter(i => installed.includes(refs[i].addon));
    const browse = new Set(catalogRefs(installed).map(ref => ref.def));
    const groupID = folderID(["bingecat"]);
    let editing = false, choosing: number | undefined, filtering: number | undefined, opened: string | undefined;
    const binding = viewer!.binding;
    const returning = back?.binding === binding && index.has(back.row) && !hidden.has(index.get(back.row)!) &&
      saved.folders.find(f => f.rows.includes(back.row))?.id === back.folder ? back : undefined;
    if (returning) opened = returning.folder;
    home.addEventListener("click", event => {
      if (!active() || event.defaultPrevented || event.ctrlKey || event.metaKey || event.shiftKey || event.altKey) return;
      const card = (event.target as HTMLElement).closest("a.poster");
      if (!card || card.closest("[hidden]")) return;
      const row = card?.closest(".rail-section");
      const i = rows.findIndex(candidate => candidate === row);
      const href = card?.getAttribute("href");
      if (i >= 0 && href) {
        returns.set(home, { binding, folder: folderOf(keys[i])?.id, row: keys[i], href });
      }
    });
    // Missing options means the declared extra accepts text. An explicit empty list permits no values.
    const genreOptions = (i: number) => supportsCatalogGenre(refs[i])
      ? refs[i].def.extra?.find(extra => extra.name === "genre")?.options ?? undefined : [];
    const canChoose = (options?: string[]) => !options || options.some(value => safeGenre(value));
    const name = (i: number) => {
      const label = saved.names[keys[i]] ?? title(refs[i]);
      const genre = saved.genres?.[keys[i]];
      if (!genre) return required[i] ? label + (canChoose(genreOptions(i)) ? " · Choose a genre" : " · Genre unavailable") : label;
      if (!safeGenre(genre)) return label + " · Genre unavailable";
      return label + " · " + displayText(genre) + (allowedGenre(i, genre) ? "" : " (unavailable)");
    };
    const parents = new Map<string, HomeFolder>(), folderIndex = new Map<string, number>();
    let pinned = new Set<string>();
    const byPin = (a: string, b: string) => Number(pinned.has(b)) - Number(pinned.has(a));
    const pinsFirst = (ids: string[]) => [...ids.filter(id => pinned.has(id)), ...ids.filter(id => !pinned.has(id))];
    const members = (folder: HomeFolder) => pinsFirst(folder.rows.filter(key => index.has(key)));
    const folderOf = (id: string) => parents.get(id);
    const roots = () => {
      const all = new Set([...saved.order, ...available.map(i => keys[i]), ...saved.folders.map(folder => folder.id)]);
      return pinsFirst([...all].filter(id => folderIndex.has(id) || (index.has(id) && !folderOf(id))));
    };

    const output = document.getElementById("xperience-output") as HTMLTextAreaElement;
    const panel = document.getElementById("xperience-export-panel")!;
    const download = document.getElementById("xperience-download") as HTMLAnchorElement;
    let url: string | undefined;
    function clearExport() {
      if (url) URL.revokeObjectURL(url);
      url = undefined;
      download.removeAttribute("href");
      output.value = "";
      panel.hidden = true;
    }
    function portable() {
      const folders = roots().flatMap(id => {
        const group = saved.folders.find(folder => folder.id === id);
        return group && !saved.hidden.includes(id) ? [{ ...group, rows: members(group).filter(key => !saved.hidden.includes(key)) }] : [];
      });
      return exportFolders(safeRefs, folders, saved.pinned, addons, saved.genres);
    }
    function canShare(event: Event): boolean {
      try {
        if (editing && active() && readable() && localStorage.getItem(legacyKey) === legacyHidden &&
            JSON.stringify(viewer?.current()?.catalogLayout) === discovery &&
            (event.currentTarget !== panel || output.value === portable().json)) return true;
      } catch { /* An unreadable visibility grant cannot release a prepared file. */ }
      event.preventDefault();
      clearExport();
      status.textContent = "Home has changed. Reload Home before exporting.";
      return false;
    }
    // Recheck a prepared file or selection before the browser can copy or save it.
    for (const action of ["click", "auxclick", "copy", "cut", "dragstart", "contextmenu"]) {
      panel.addEventListener(action, canShare, true);
    }
    document.getElementById("xperience-export")!.addEventListener("click", event => {
      if (!canShare(event)) return;
      clearExport();
      const { json, omitted: skipped } = portable();
      const missing = saved.folders.flatMap(group => group.rows).filter(key => !index.has(key)).length;
      const omitted = skipped + available.length - safeRefs.length + missing;
      const omissions = omitted ? ` ${omitted} ungrouped, hidden, unavailable, ambiguous or private catalogue${omitted === 1 ? "" : "s"} omitted.` : "";
      status.textContent = (json ? "Ready to share." : "No portable folders available.") + omissions;
      if (!json) return;
      output.value = json;
      panel.hidden = false;
      try {
        url = URL.createObjectURL(new Blob([json], { type: "application/json" }));
        download.setAttribute("href", url);
        download.hidden = false;
      } catch { download.hidden = true; }
      output.focus();
      output.select?.();
    });

    function commit(next: HomeLayout, message: string, focus?: string): boolean {
      if (!active()) return false;
      try {
        const text = JSON.stringify(next);
        if (!readLayout(text) || localStorage.getItem(key) !== raw) throw new Error();
        localStorage.setItem(key, text);
        if (localStorage.getItem(key) !== text || !active()) throw new Error();
        raw = text;
        saved = next;
      } catch {
        status.textContent = "Could not save. Reload Home and try again.";
        return false;
      }
      choosing = filtering = undefined;
      clearImport();
      clearExport();
      paintHome();
      if (editing) paintEditor(focus);
      status.textContent = message;
      return true;
    }

    const parseImport = (text: string) => importXperience(text, safeRefs, saved, addons);
    const clearImport = bindImport(() => editing && active(), parseImport, status, ({ groups, genres: importedGenres }) => {
      for (const [key, genre] of Object.entries(importedGenres)) {
        const i = index.get(key);
        if (i === undefined || !allowedGenre(i, genre)) {
          status.textContent = "An imported genre is unavailable. Preview the file again.";
          return false;
        }
      }
      const ids = groups.map(group => group.id);
      const moved = new Set(groups.flatMap(group => group.rows));
      const kept = saved.folders.filter(group => !ids.includes(group.id))
        .map(group => ({ ...group, rows: group.rows.filter(row => !moved.has(row)) }));
      const imported = groups.map(({ id, name, rows }) => {
        const original = saved.folders.find(group => group.id === id);
        const retained = original?.rows.filter(key => !moved.has(key)) ?? [];
        return { id, name, rows: [...rows, ...retained] };
      });
      const genres = { ...saved.genres };
      for (const key of moved) {
        if (importedGenres[key]) genres[key] = importedGenres[key];
        else delete genres[key];
      }
      return commit({ ...saved, genres, folders: [...kept, ...imported],
        pinned: [...saved.pinned.filter(id => !ids.includes(id)), ...groups.filter(group => group.pin).map(group => group.id)],
        order: [...ids, ...saved.order.filter(id => !ids.includes(id))] }, "Xperience folders applied.");
    });

    function showEmptyState(panel: HTMLElement) {
      const message = panel.querySelector<HTMLElement>(".folder-empty")!;
      message.hidden = !!panel.querySelector(".rail-section:not([hidden]):not(.rail-empty)");
      const folder = panel.closest<HTMLElement>(".home-folder");
      if (!folder) return;
      folder.hidden = !panel.querySelector(".rail-section:not([hidden])") ||
        (!message.hidden && !!panel.querySelector(".home-filtered:not([hidden])"));
      if (folder.hidden && !panel.hidden) {
        opened = undefined;
        panel.hidden = true;
        folder.querySelector("[data-home-folder]")?.setAttribute("aria-expanded", "false");
      }
    }

    function updatePanel(panel: HTMLElement) {
      showEmptyState(panel);
      const target = panel.closest(".home-folder")?.querySelector<HTMLElement>(".folder-covers");
      if (target) presentation.covers(panels.get(panel) ?? [], target);
    }

    function arrange(watchChanged = false) {
      const refreshPins = presentation.arrange(displayed, saved, watchChanged);
      for (const panel of panels.keys()) updatePanel(panel);
      return refreshPins;
    }

    function paintHome() {
      pinned = new Set(saved.pinned);
      parents.clear();
      folderIndex.clear();
      panels.clear();
      displayed = [];
      saved.folders.forEach((folder, i) => {
        folderIndex.set(folder.id, i);
        folder.rows.forEach(key => parents.set(key, folder));
      });
      repeats.setAttribute("aria-pressed", String(saved.hideRepeats === true));
      if (!refs.length) return;
      home.innerHTML = "";
      const removed = hiddenRows(saved);
      for (const i of available) {
        const row = rows[i]!, label = name(i);
        row.querySelector(".rail-title")!.textContent = label;
        row.querySelector(".rail-hide")!.setAttribute("aria-label", "Hide " + label);
        const addon = refs[i].addon.manifest.name;
        row.querySelector("[data-feature]")!.setAttribute("aria-label", "Feature " + label + " from " + (catalogueLabel(addon, "catalogue")));
        row.hidden = removed.has(keys[i]) || needsGenre(i);
      }
      if (available.some(i => !removed.has(keys[i]) && rows[i]!.hidden)) {
        const notice = document.createElement("p");
        notice.id = "home-genre-notice";
        notice.className = "muted";
        notice.setAttribute("role", "status");
        notice.textContent = "Some catalogues need a genre or no longer offer your selection. Check Home layout.";
        home.appendChild(notice);
      }
      for (const id of roots()) {
        const i = index.get(id);
        if (i !== undefined) {
          home.appendChild(rows[i]!);
          if (managed(i)) displayed.push(i);
          continue;
        }
        const number = folderIndex.get(id)!;
        const group = saved.folders[number];
        const all = members(group).map(key => index.get(key)!);
        displayed.push(...all.filter(managed));
        const shown = all.filter(i => !rows[i]!.hidden);
        const section = document.createElement("section");
        section.className = "home-folder";
        section.hidden = !shown.length;
        section.innerHTML = `<h2><button type="button" class="home-folder-toggle" id="home-folder-${number}" data-home-folder
          aria-expanded="${opened === id && !!shown.length}" aria-controls="home-folder-rows-${number}">
          <span class="folder-covers"></span>
          <span class="layout-caption"><strong>${escapeHtml(group.name)}</strong>
            <span>${escapeHtml(shown.slice(0, 3).map(name).join(" · "))}</span></span>
          <span>${shown.length} row${shown.length === 1 ? "" : "s"}</span>
          <span aria-hidden="true" class="folder-chevron">›</span></button></h2>
          <div class="home-folder-rows" id="home-folder-rows-${number}" role="group" aria-labelledby="home-folder-${number}">
            <p role="status" class="folder-empty muted" hidden>No titles are available in this folder right now.</p>
          </div>`;
        const panel = section.querySelector<HTMLElement>(".home-folder-rows")!;
        const button = section.querySelector("button")!;
        panel.hidden = opened !== id || !shown.length;
        for (const i of all) panel.appendChild(rows[i]!);
        panels.set(panel, all);
        button.addEventListener("click", () => {
          if (!active() || !button.isConnected) return;
          const open = panel.hidden;
          const previous = home.querySelector<HTMLElement>('[data-home-folder][aria-expanded="true"]');
          if (previous) {
            previous.setAttribute("aria-expanded", "false");
            document.getElementById(previous.getAttribute("aria-controls")!)!.hidden = true;
          }
          opened = open ? id : undefined;
          panel.hidden = !open;
          button.setAttribute("aria-expanded", String(open));
          arrange();
          if (open) {
            const first = shown.find(i => !rows[i]!.classList.contains("rail-empty"));
            (first !== undefined && rows[first]!.querySelector<HTMLElement>("a.poster:not([hidden]), .catalog-more") || button).focus();
          } else button.focus();
          refreshReleases(saved.hideRepeats);
        });
        home.appendChild(section);
      }
      for (const i of available) {
        const hide = rows[i]!.hidden === true;
        const genre = saved.genres?.[keys[i]];
        const changed = genres.get(i) !== genre;
        if (hidden.has(i) === hide && !changed) continue;
        if (changed) presentation.clear(i);
        if (genre) genres.set(i, genre); else genres.delete(i);
        if (hide) hidden.add(i); else hidden.delete(i);
        visibility(i, hide, changed);
      }
      refreshReleases(arrange());
    }

    const admittedLayout = JSON.stringify(received);
    function releaseRows(selected?: string[]) {
      if (!active() || JSON.stringify(viewer!.current()?.catalogLayout) !== admittedLayout) return null;
      try { if (localStorage.getItem(key) !== raw) return null; } catch { return null; }
      const candidates = selected ? selected.flatMap(key => index.get(key) ?? []) : available;
      return candidates.flatMap(i => {
        const row = rows[i]!, { addon, def } = refs[i];
        if ((def.type !== "movie" && def.type !== "series") || !row.isConnected || row.closest("[hidden]") ||
            row.classList.contains("rail-empty") || hidden.has(i) || keys[i] !== catalogKey(refs[i]) ||
            isRailHidden([def.type, def.id, addon.manifest.id ?? ""].join(":"))) return [];
        const genre = genres.get(i);
        if (!previewAllowed(def) || !previewAllowed(addon.manifest) ||
            !addon.manifest.catalogs?.includes(def) || !supportsResource(addon, "catalog", def.type) ||
            !(genre ? supportsCatalogGenre(refs[i], genre) : acceptsCatalog(def, "browse"))) return [];
        const title = name(i);
        const label = layoutName(title.replace(/[\u2066-\u2069]/g, "")) ? title : def.type === "movie" ? "Movies" : "Series";
        const source = catalogueLabel(addon.manifest.name, "Catalogue");
        return [{ i, key: keys[i], type: def.type, label: label + " · " + source, row }];
      });
    }

    function previewOrder(ids: string[]) {
      const preview = document.getElementById("catalog-preview")!;
      const focus = document.activeElement;
      const previous = focus && preview.contains(focus) ? focus.id : undefined;
      preview.innerHTML = "";
      for (const id of ids) {
        const i = index.get(id);
        const number = folderIndex.get(id);
        const group = number === undefined ? undefined : saved.folders[number];
        const section = i === undefined ? null : rows[i];
        const opener = group ? document.getElementById("home-folder-" + number) : null;
        if (section?.hidden || section?.classList.contains("rail-empty") || (group && !opener) || opener?.closest("[hidden]")) continue;
        const button = document.createElement("button");
        button.id = group ? "preview-folder-" + number : "preview-row-" + i;
        button.type = "button";
        button.className = "board-unhide";
        button.textContent = group ? group.name + " · Folder" : name(i!) +
          (managed(i!) ? " · " + styleSummary(saved.rowStyles?.[id], profileWide) : "");
        button.addEventListener("click", () => {
          if (!active() || !editing || !button.isConnected) return;
          edit.click();
          if (opener) {
            if (opener.getAttribute("aria-expanded") === "true") opener.focus();
            else opener.click();
          } else (section?.querySelector<HTMLElement>("a.poster:not([hidden]), .catalog-more") ?? edit).focus();
        });
        preview.appendChild(button);
      }
      if (!preview.children.length) preview.textContent = "No catalogues are visible.";
      if (previous) (document.getElementById(previous) ?? preview.querySelector("button") ?? repeats).focus();
    }

    function paintEditor(focus?: string) {
      const searchable = visibleBingeSearch(installed, saved, received?.hidden);
      const onlySearch = searchable.filter(ref => !browse.has(ref.def)).length;
      const ungrouped = bingeRows.filter(i => !folderOf(keys[i]));
      binge.innerHTML = `<h3>BingeCat</h3>${installed.length ?
        `<p>${bingeRows.length} Home row${bingeRows.length === 1 ? "" : "s"} · ${onlySearch} search-only</p>
        ${ungrouped.length ? '<button type="button" class="board-unhide" id="bingecat-group">Group catalogues</button>' :
          bingeRows.length ? '<p>All catalogues are in folders.</p>' : '<p>No browseable catalogues.</p>'}
        ${searchable.length ? '<a class="board-unhide" id="bingecat-search" href="#/bingecat/">Search BingeCat</a>' : ""}` :
        `<p>Copy your personal manifest from BingeCat and add it through Add-ons.</p>
        <div class="layout-line"><a href="https://bingecat.com/stremio/configure" target="_blank" rel="noopener noreferrer">Set up BingeCat</a>
        <a class="board-unhide" href="#/addons" id="bingecat-install">Open Add-ons</a></div>`}`;
      document.getElementById("bingecat-group")?.addEventListener("click", () => {
        if (!editing || !ungrouped.length) return;
        const next = [...saved.folders], existing = next.findIndex(group => group.id === groupID);
        const group = next[existing] ?? { id: groupID, name: "BingeCat", rows: [] };
        const number = existing < 0 ? next.length : existing;
        next[number] = { ...group, rows: [...group.rows, ...ungrouped.map(i => keys[i])] };
        commit({ ...saved, folders: next }, "BingeCat catalogues grouped.", "folder-name-" + number);
      });
      function entries(ids: string[], group?: number): string {
        return ids.map((key, i) => {
          const flags = { key, first: !i || byPin(ids[i - 1], key) !== 0, last: i === ids.length - 1 || byPin(key, ids[i + 1]) !== 0 };
          const row = index.get(key);
          if (row !== undefined) {
            const addon = refs[row].addon;
            const source = catalogueLabel(addon.manifest.name, "Catalogue");
            const selected = saved.genres?.[key];
            const options = genreOptions(row);
            const expanded = filtering === row;
            const genre = selected || canChoose(options) ? {
              expanded, selected: selected && safeGenre(selected) ? selected : undefined,
              options: expanded && options ? [...new Set(options.filter(value => safeGenre(value)))] : undefined,
            } : undefined;
            return layoutEntry(saved, { ...flags, number: row, name: name(row), group, genre, presentation: managed(row),
              source: source + " · Add-on " + (addons.indexOf(addon) + 1) }, choosing === row);
          }
          const number = folderIndex.get(key)!;
          const folder = saved.folders[number], children = members(folder);
          return layoutEntry(saved, { ...flags, number, name: folder.name, folder: true,
            source: `Folder · ${children.length} row${children.length === 1 ? "" : "s"}` }, false) + entries(children, number);
        }).join("");
      }
      const order = roots();
      previewOrder(order);
      list.innerHTML = entries(order);
      if (focus) {
        const target = document.getElementById(focus) as HTMLButtonElement | null;
        (target?.disabled ? target.closest(".layout-entry")?.querySelector("button") : target)?.focus();
      }
    }

    function toggleHidden(i: number, folder = false) {
      const id = folder ? saved.folders[i].id : keys[i];
      const hide = !saved.hidden.includes(id);
      const next = hide ? [...saved.hidden, id] : saved.hidden.filter(value => value !== id);
      const label = folder ? "Folder" : "Row";
      return commit({ ...saved, hidden: next }, label + (hide ? " hidden." : " shown."), (folder ? "folder" : "catalog") + "-visibility-" + i);
    }

    function move(id: string, offset: number, focus: string) {
      const folder = folderOf(id);
      const order = folder ? members(folder) : roots();
      const from = order.indexOf(id), to = from + offset;
      if (from < 0 || to < 0 || to >= order.length || byPin(order[to], id) !== 0) return;
      [order[from], order[to]] = [order[to], order[from]];
      const retain = (prior: string[]) => [...order, ...prior.filter(key => !order.includes(key))];
      const change = folder ? { folders: saved.folders.map(f => f === folder ? { ...f, rows: retain(f.rows) } : f) }
        : { order: retain(saved.order) };
      commit({ ...saved, ...change }, `Moved to ${to + 1} of ${order.length}.`, focus);
    }

    list.addEventListener("keydown", event => {
      if (event.key !== "Enter" || event.defaultPrevented || event.isComposing || event.repeat || filtering === undefined) return;
      const input = document.getElementById("catalog-custom-" + filtering) as HTMLInputElement | null;
      if (!input?.value.trim() || event.target !== input) return;
      event.preventDefault();
      document.getElementById("catalog-applygenre-" + filtering)?.click();
    });

    list.addEventListener("click", event => {
      const button = (event.target as HTMLElement).closest("button");
      if (!editing || !active() || !button?.isConnected || button.disabled) return;
      const [kind, action, suffix] = button.id.split("-");
      const i = Number(suffix), folder = kind === "folder";
      const id = folder ? saved.folders[i]?.id : keys[i];
      if (action === "into" || action === "out") {
        if (choosing === undefined || (action === "into" && !saved.folders[i])) return;
        const item = keys[choosing];
        const folders = saved.folders.map((group, n) => ({ ...group,
          rows: action === "into" && i === n ? [...group.rows, item] : group.rows.filter(key => key !== item) }));
        commit({ ...saved, folders }, "Catalogue moved.", "catalog-folder-" + choosing);
        return;
      }
      if (!id) return;
      if (!folder && managed(i) && ["provider", "earliest", "latest", "default", "portrait", "landscape"].includes(action)) {
        const rowStyles = { ...saved.rowStyles };
        const style = { ...rowStyles[id] };
        if (action === "provider") delete style.order;
        else if (action === "latest" || action === "earliest") style.order = action;
        else if (action === "default") delete style.artwork;
        else if (action === "portrait" || action === "landscape") style.artwork = action;
        if (style.order || style.artwork) rowStyles[id] = style;
        else delete rowStyles[id];
        commit({ ...saved, rowStyles }, name(i) + " · " + styleSummary(style, profileWide), button.id);
        return;
      }
      if (action === "genre" || action === "cancelgenre") {
        choosing = undefined;
        filtering = filtering === i ? undefined : i;
        paintEditor(filtering === undefined ? "catalog-genre-" + i : undefined);
        const menu = list.querySelector<HTMLElement>(".layout-genres");
        (menu?.querySelector<HTMLElement>('[aria-pressed="true"]') ?? menu?.querySelector<HTMLElement>("input, button"))?.focus();
        return;
      }
      if (action === "pick" || action === "applygenre" || action === "clear") {
        if (folder || filtering !== i) return;
        const input = document.getElementById("catalog-custom-" + i) as HTMLInputElement | null;
        const value = action === "clear" ? undefined : input?.value.trim() ?? button.dataset.genreChoice ?? "";
        if (catalogKey(refs[i]) !== id || !refs[i].addon.manifest.catalogs?.includes(refs[i].def) ||
            (value !== undefined && !allowedGenre(i, value))) {
          status.textContent = input ? "Enter a short, supported genre without a link or access key." : "This genre is unavailable. Reload Home.";
          input?.focus();
          return;
        }
        const genres = { ...saved.genres };
        if (value === undefined) delete genres[id]; else genres[id] = value;
        const focus = value === undefined && !canChoose(genreOptions(i)) ? "catalog-pin-" + i : "catalog-genre-" + i;
        commit({ ...saved, genres }, value ? "Genre applied." : "Genre cleared.", focus);
        return;
      }
      if (action === "up" || action === "down") move(id, action === "up" ? -1 : 1, button.id);
      if (action === "pin") {
        const pinned = saved.pinned.includes(id) ? saved.pinned.filter(key => key !== id) : [...saved.pinned, id];
        commit({ ...saved, pinned }, pinned.includes(id) ? "Pinned." : "Unpinned.", button.id);
      }
      if (action === "visibility") toggleHidden(i, folder);
      if (action === "folder" || action === "cancel") {
        if (!saved.folders.length) { status.textContent = "Create a folder first."; document.getElementById("folder-new")!.focus(); return; }
        filtering = undefined;
        choosing = choosing === i ? undefined : i;
        paintEditor(choosing === undefined ? "catalog-folder-" + i : undefined);
        if (choosing !== undefined) list.querySelector<HTMLElement>(".layout-destinations")?.querySelector("button")?.focus();
      }
      if (action === "remove") {
        commit({ ...saved, folders: saved.folders.filter(group => group.id !== id),
          order: saved.order.filter(key => key !== id), pinned: saved.pinned.filter(key => key !== id),
          hidden: saved.hidden.filter(key => key !== id) },
          "Folder removed. Its catalogues are back on Home.", "folder-new");
      }
      if (action === "save") {
        const input = document.getElementById(kind + "-name-" + i) as HTMLInputElement;
        const value = input.value.trim();
        if ((folder || value) && !layoutName(value)) {
          status.textContent = "Use a short name without a link or access key.";
          input.focus();
          return;
        }
        if (folder) {
          const folders = saved.folders.map(group => group.id === id ? { ...group, name: value } : group);
          commit({ ...saved, folders }, "Folder renamed.", button.id);
        } else {
          const names = { ...saved.names };
          if (value) names[id] = value; else delete names[id];
          commit({ ...saved, names }, value ? "Row renamed." : "Original name restored.", button.id);
        }
      }
    });

    edit.hidden = false;
    edit.addEventListener("click", () => {
      if (!active()) return;
      editing = !editing;
      dashboard.hidden = !editing;
      edit.setAttribute("aria-expanded", String(editing));
      edit.textContent = editing ? "Done editing" : "Home layout";
      status.textContent = "";
      if (editing) {
        paintEditor("catalog-done");
      } else {
        choosing = filtering = undefined;
        clearImport();
        clearExport();
        edit.focus();
      }
    });
    document.getElementById("catalog-done")!.addEventListener("click", () => edit.click());
    repeats.addEventListener("click", () => {
      if (editing) commit({ ...saved, hideRepeats: !saved.hideRepeats },
        saved.hideRepeats ? "Repeats shown." : "Repeats hidden.", repeats.id);
    });
    document.getElementById("catalog-reset")!.addEventListener("click", () => {
      const reset = { ...blankLayout(), hideRepeats: !received, freshDefaults: saved.freshDefaults };
      if (editing && commit(reset, received ? "Synced Home layout restored." : "Home layout reset.", "catalog-reset")) resetWatch();
    });
    document.getElementById("folder-add")!.addEventListener("click", () => {
      if (!editing || !active()) return;
      const input = document.getElementById("folder-new") as HTMLInputElement;
      const value = input.value.trim();
      if (!layoutName(value)) { status.textContent = "Enter a short folder name without a link or access key."; input.focus(); return; }
      const group = { id: folderID(["local", newProfileEditEventID()]), name: value, rows: [] };
      if (commit({ ...saved, folders: [...saved.folders, group] }, "Folder created. Move a catalogue into it.", "folder-add")) input.value = "";
    });
    for (const i of available) {
      rows[i]!.querySelector(".rail-hide")!.addEventListener("click", () => {
        if (toggleHidden(i)) edit.focus();
      });
    }
    const escape = (event: KeyboardEvent) => {
      if (event.key !== "Escape" || event.defaultPrevented || !active()) return;
      if (editing) (list.querySelector<HTMLElement>("[data-genre-cancel]") ?? edit).click();
      else home.querySelector<HTMLElement>('[data-home-folder][aria-expanded="true"]')?.click();
    };
    const storage = (event: StorageEvent) => { if (event.key === key) retire(); };
    window.addEventListener("storage", storage);
    document.addEventListener("keydown", escape);
    paintHome();
    const origin = returning?.folder ? home.querySelector<HTMLElement>('[data-home-folder][aria-expanded="true"]') :
      returning ? edit : null;
    origin?.focus();
    return {
      releaseRows,
      managed,
      refreshWatch() {
        arrange(true);
        if (editing) previewOrder(roots());
      },
      withdrawn(i: number) {
        if (!active() || !genres.has(i) || allowedGenre(i, genres.get(i)!)) return;
        paintHome();
        if (editing) paintEditor("catalog-genre-" + i);
        status.textContent = "This genre is unavailable. Clear it or choose another genre.";
      },
      rendered(i: number, batch: MountedTitle[], more: boolean) {
        const { addon, def } = refs[i];
        const result = managed(i) ? presentation.append(i, batch, more,
          previewAllowed(def) && previewAllowed(addon.manifest)) : undefined;
        const panel = rows[i]?.closest<HTMLElement>(".home-folder-rows");
        if (panel) updatePanel(panel);
        if (result && result.touched.size > 1) {
          const changed = new Set<HTMLElement>();
          for (const n of result.touched) {
            const group = rows[n]?.closest<HTMLElement>(".home-folder-rows");
            if (group && group !== panel) changed.add(group);
          }
          for (const group of changed) updatePanel(group);
          refreshReleases(true);
        }
        if (editing && (rows[i]?.classList.contains("rail-empty") || (result?.touched.size ?? 0) > 1)) previewOrder(roots());
        if (!returning || !origin || document.activeElement !== origin || returning.row !== keys[i] || !active()) return result;
        const cards = rows[i]?.querySelectorAll<HTMLElement>("a.poster:not([hidden])") ?? [];
        const original = Array.from(cards).find(card => card.getAttribute("href") === returning.href);
        if (original) original.focus();
        else presentation.restoreCard(i, returning.href);
        return result;
      },
      dispose() {
        clearImport();
        clearExport();
        window.removeEventListener("storage", storage);
        document.removeEventListener("keydown", escape);
      },
    };
  }
  return { indices, names, hidden, blocked, genres, readable, allowedGenre, bind, editable: true };
}
