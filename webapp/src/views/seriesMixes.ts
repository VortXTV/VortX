import { fetchMeta } from "../lib/addon";
import { affectsAddonOrder, captureMetadataScope } from "../lib/addonOrder";
import { escapeHtml } from "../lib/dom";
import { capturePosterViewer } from "../lib/posterOwner";
import { seriesMixKey } from "../lib/profiles";
import { parseRoute, type Route } from "../lib/router";
import { matchesSeries } from "../lib/series";
import { mixCatalogue, mixCollection, mixLimit, mixModes, mixName, pickMixEpisode, playedMix, rotation,
  type MixShow, type SeriesMix } from "../lib/seriesMix";
import { browserLibraryItems, captureProgressAdmission, completedEpisodeIds, nativeWatchlistItems, openWatchHistory,
  homeProfile, sourcePreferenceProfile } from "../lib/store";
import type { Addon } from "../lib/types";
import { onSessionAuthority, sessionOwner } from "../lib/vault";
import { viewerStorageChanged } from "../lib/viewerLocal";

/** One deliberate Library → Detail handoff. A refresh or a shared watch link carries no mix. */
export interface MixVisit {
  route: Extract<Route, { name: "detail" }>;
  videoId: string;
  returning: { key: string; index: number; failed: boolean };
  current(): boolean;
  played(): void;
}
export interface MixControls {
  busy(): boolean;
  open(visit: MixVisit): void;
  returning?: MixVisit["returning"];
}

const modes = Object.keys(mixModes) as MixShow["mode"][];
const pageSize = 8;
let release: (() => void) | undefined;

function button(op: string, text: string, index = 0, disabled = false, label = text) {
  const primary = ["next", "save", "open"].includes(op);
  return `<button type="button" class="${primary ? "btn-primary" : "chip"}" data-mix="${op}" data-index="${index}"
    aria-label="${escapeHtml(label)}"${disabled ? " disabled" : ""}>${escapeHtml(text)}</button>`;
}

/** Use only confirmed completions, including the current account projection. Imported
 *  watch-history files never decide which episode the viewer should open. */
function completed(series: string, ids: string[], viewer: { id: string; binding?: string }) {
  const done = completedEpisodeIds(series, ids);
  const history = openWatchHistory(viewer.id, viewer.binding)?.confirmed();
  if (!history) return done;
  const canonical = history.canonical ?? ((value: string) => value);
  const parent = canonical(series), watched = new Set<string>();
  for (const row of history.entries) {
    if (row.type !== "series" || !row.watched || canonical(row.metaId) !== parent) continue;
    const video = canonical(row.videoId, row.metaId);
    if (row.at > Math.max(history.retired.get(parent) ?? 0, history.retired.get(video) ?? 0)) watched.add(video);
  }
  for (const id of ids) if (watched.has(canonical(id, series))) done.add(id);
  return done;
}

export function mountSeriesMixes(host: HTMLElement, addons: Addon[], controls?: MixControls) {
  release?.();
  const section = host.querySelector?.<HTMLElement>("#series-mixes");
  if (!section || !controls) return;
  const { session } = sessionOwner();
  const account = session?.account.id;
  const viewer = sourcePreferenceProfile(account);
  const owner = capturePosterViewer();
  if (!viewer || !owner()) return;
  const key = seriesMixKey(session, viewer.id, viewer.binding);
  const collection = mixCollection(key, () => owner() && !!sourcePreferenceProfile(account));
  section.hidden = false;
  if (!collection) {
    section.innerHTML = '<h2 class="rail-title" id="mix-title">Series Mixes</h2><p role="status">Mixes unavailable. Check browser storage and reopen Library.</p>';
    return;
  }

  const catalogue = () => {
    const enrolled = new Set(collection.rows.flatMap(mix => mix.shows.map(row => row.key)));
    const profile = homeProfile(account);
    const canonical = viewer.binding ? profile?.confirmedHistory()?.canonical : undefined;
    return mixCatalogue([...(profile?.saves() ?? []), ...nativeWatchlistItems()], browserLibraryItems(), enrolled, canonical);
  };
  let titles = catalogue();
  let index = -1, page = 0, deleting = false;
  let draft: SeriesMix | undefined;
  let pending: AbortController | undefined;
  let preview: MixVisit | undefined;
  const returning = controls.returning?.key === key ? controls.returning : undefined;
  let message = returning?.failed ? "Could not save mix progress. Check browser storage." : "";
  const current = () => release === dispose && section.isConnected && parseRoute().name === "library" && collection.current();
  const selected = () => collection.rows[index];
  const nameOf = (row: MixShow) => titles.get(row.key)?.name ?? "No longer saved";
  const available = (mix: SeriesMix) => mix.shows.filter(row => titles.has(row.key)).length;
  const valid = (mix: SeriesMix) => mixName(mix.name.trim()) && mix.shows.length >= 2 && available(mix) === mix.shows.length &&
    !collection.rows.some((row, i) => i !== index && row.name.toLowerCase() === mix.name.trim().toLowerCase());
  const choices = () => [...titles].filter(([key]) => !draft?.shows.some(row => row.key === key));

  function cancel() {
    pending?.abort();
    pending = undefined;
    preview = undefined;
    draft = undefined;
    deleting = false;
    message = "";
  }

  function editor(mix: SeriesMix) {
    const rows = mix.shows.map((row, i) => {
      const name = nameOf(row);
      return `<li class="mix-line"><strong>${i + 1}. ${escapeHtml(name)}</strong>
        ${button("mode", mixModes[row.mode] + " ↻", i, false, "Change mode for " + name + ", " + mixModes[row.mode])}
        ${button("up", "↑", i, i === 0, "Move " + name + " up")}${button("down", "↓", i, i === mix.shows.length - 1, "Move " + name + " down")}
        ${button("remove", "Remove", i, false, "Remove " + name + " from mix")}</li>`;
    }).join("");
    const options = choices();
    page = Math.max(0, Math.min(page, Math.ceil(options.length / pageSize) - 1));
    const offset = page * pageSize;
    const add = options.slice(offset, offset + pageSize).map(([, item], i) =>
      button("add", "+ " + item.name, offset + i, mix.shows.length >= mixLimit, "Add " + item.name)).join("");
    return `<label class="mix-line">Mix name <input class="field" id="mix-name" maxlength="60" autocomplete="off" required
         value="${escapeHtml(mix.name)}" aria-describedby="mix-hint"></label>
      <p id="mix-hint">Choose 2–20 saved series and a unique name. Switch each series between In order, Shuffle and Unwatched.</p>
      <ol class="mix-stack">${rows}</ol>
      <div class="mix-line">${button("save", "Save mix", 0, !valid(mix))}${button("cancel", "Cancel")}
        ${mix.shows.some(row => row.last) ? button("reset", "Reset rotation") : ""}</div>
      ${add ? `<div class="mix-line" role="group" aria-label="Add saved series">${add}</div>` : ""}
      ${options.length > pageSize ? `<div class="mix-line">${button("prev", "Previous", 0, !page)}
        Page ${page + 1} of ${Math.ceil(options.length / pageSize)}${button("more", "More series", 0, offset + pageSize >= options.length)}</div>` : ""}`;
  }

  const list = () => {
    return collection.rows.map((mix, i) => {
      const name = escapeHtml(mix.name);
      if (i === index && deleting) return `<div class="mix-line"><strong>Delete “${name}” from this device?</strong>
        ${button("cancel", "Cancel")}${button("confirm", "Delete mix")}</div>`;
      if (i === index && pending) return `<div class="mix-line"><strong>${name}</strong> Finding an episode… ${button("cancel", "Cancel")}</div>`;
      if (i === index && preview) {
        const { id, season, episode } = preview.route;
        const title = [...titles.values()].find(row => row.id === id)?.name ?? "";
        return `<div class="mix-line"><strong>${name} · ${escapeHtml(title)} · S${season}E${episode}</strong>
            ${button("open", "Open episode")}${button("redraw", "Redraw")}${button("cancel", "Cancel")}</div>`;
      }
      const action = mix.after ? "Next episode" : "Start mix";
      const summary = mix.shows.map(row => nameOf(row)).join(" · ");
      return `<div class="mix-line"><strong>${name}<small>${escapeHtml(summary)}</small></strong>
        ${button("next", action, i, available(mix) < 2, action + " for " + mix.name)}
        ${button("edit", "Edit", i, false, "Edit " + mix.name)}${button("delete", "Delete", i, false, "Delete " + mix.name)}</div>`;
    }).join("");
  };

  function paint(focus?: string, i = 0) {
    if (!section || !collection || !current()) return;
    const help = titles.size < 2 ? "Save at least two series in this profile. Older browser bookmarks may need to be saved again." :
      "Preview one episode at a time. Watch it on the title page, then return here for the next series.";
    section.innerHTML = `<div class="rail-head library-head"><h2 class="rail-title" id="mix-title">Series Mixes</h2>
      ${draft ? "" : button("new", "New mix", 0, collection.rows.length >= mixLimit || titles.size < 2)}</div>
      <p role="status">${escapeHtml(message || (draft ? "Changes stay on this device." : help))}</p>
      <div class="mix-stack">${draft ? editor(draft) : list()}</div>`;
    if (focus) {
      const selector = focus === "name" ? "#mix-name" : `[data-mix="${focus}"][data-index="${i}"]:not([disabled])`;
      (section.querySelector<HTMLElement>(selector) ?? section.querySelector<HTMLElement>('[data-mix="cancel"], [data-mix="new"]:not([disabled])'))?.focus();
    }
  }

  function save(next: SeriesMix[]) {
    if (!collection?.save(next)) {
      message = "Could not save this mix. Check browser storage and reopen Library.";
      return paint("cancel");
    }
    cancel();
    titles = catalogue();
    paint(index < next.length ? "next" : "new", index < next.length ? index : 0);
  }

  async function draw(after?: string) {
    if (!controls || !collection || !viewer || !section) return;
    const mix = selected();
    const grant = captureMetadataScope(), admitted = captureProgressAdmission();
    if (!grant?.() || !admitted() || !mix || available(mix) < 2 || controls.busy()) {
      message = "This mix is unavailable. Check your profile, saved series and add-ons.";
      return paint("next", index);
    }
    const task = pending = new AbortController();
    const timeout = setTimeout(() => task.abort(), 15000);
    const active = () => pending === task && !task.signal.aborted && current() && !controls.busy() && grant() && admitted();
    paint("cancel");
    try {
      for (const row of rotation(mix, after)) {
        if (!active()) break;
        const target = titles.get(row.key);
        if (!target || !catalogue().has(row.key)) continue;
        const meta = await fetchMeta(addons, "series", target.id, { owner: grant, current: active, signal: task.signal });
        if (!active()) break;
        if (!meta || !matchesSeries(target, meta)) continue;
        const video = pickMixEpisode(meta, row, ids => completed(target.id, ids, viewer));
        if (!video) continue;
        const { season, episode } = video;
        const eligible = () => {
          try {
            if (!collection.current() || !grant() || !admitted()) return false;
            const now = catalogue();
            return now.has(row.key) && mix.shows.filter(entry => now.has(entry.key)).length >= 2 &&
              (row.mode !== "unwatched" || !completed(target.id, [video.id], viewer).has(video.id)) &&
              collection.current() && grant() && admitted();
          } catch { return false; }
        };
        if (!eligible()) continue;
        const returning = { key, index, failed: false };
        let advanced = false;
        preview = {
          route: { name: "detail", type: "series", id: target.id, season, episode },
          videoId: video.id, current: eligible, returning,
          played() {
            if (advanced || !eligible()) return;
            advanced = true;
            returning.failed = !collection.save(collection.rows.map(entry => entry === mix ? playedMix(mix, row, video) : entry));
          },
        };
        break;
      }
    } catch { /* A provider may be offline or return malformed metadata. */ }
    finally {
      clearTimeout(timeout);
      if (pending === task && current()) {
        const focused = section.contains(document.activeElement);
        pending = undefined;
        if (!preview) message = "No eligible episodes found. Check your saved series and add-ons, then try again.";
        paint(focused ? preview ? "open" : "next" : undefined, preview ? 0 : index);
      }
    }
  }

  const onInput = (event: Event) => {
    if (!current() || !draft || (event.target as HTMLElement).id !== "mix-name") return;
    draft.name = (event.target as HTMLInputElement).value;
    const submit = section.querySelector<HTMLButtonElement>('[data-mix="save"]');
    if (submit) submit.disabled = !valid(draft);
  };
  const onKey = (event: KeyboardEvent) => {
    if (event.key === "Escape" && !event.repeat && current() && (draft || deleting || preview || pending)) {
      event.preventDefault();
      section.querySelector<HTMLButtonElement>('[data-mix="cancel"]')?.click();
    }
  };
  const onClick = (event: MouseEvent) => {
    const node = (event.target as HTMLElement).closest<HTMLButtonElement>("button[data-mix]");
    if (!node || node.disabled || !section.contains(node) || !current() || controls.busy()) return;
    const op = node.dataset.mix, i = Number(node.dataset.index);
    if (op === "open" && preview) {
      if (preview.current()) return controls.open(preview);
      cancel();
      message = "The selection changed. Preview another episode.";
      return paint("next", index);
    }
    if (op === "redraw" && preview) {
      const id = preview.route.id;
      const after = selected().shows.find(row => titles.get(row.key)?.id === id)?.key;
      cancel();
      return void draw(after);
    }
    if (op === "cancel") {
      cancel();
      return paint(index < collection.rows.length ? "edit" : "new", index < collection.rows.length ? index : 0);
    }
    if (op === "confirm" && deleting) return save(collection.rows.filter((_, n) => n !== index));
    if (draft) {
      const rows = draft.shows;
      const row = rows[i];
      if (op === "save") {
        titles = catalogue();
        if (!valid(draft)) return paint("name");
        const next = collection.rows.slice();
        next[index] = { ...draft, name: draft.name.trim() };
        return save(next);
      }
      if (op === "add" && rows.length < mixLimit) {
        const entry = choices()[i];
        if (!entry) return;
        rows.push({ key: entry[0], mode: "ordered" });
        return paint("mode", rows.length - 1);
      }
      if (op === "prev" || op === "more") { page += op === "prev" ? -1 : 1; return paint("add", page * pageSize); }
      if (op === "reset") {
        delete draft.after;
        for (const entry of rows) delete entry.last;
        return paint("save");
      }
      if (!row) return;
      if (op === "remove") {
        rows.splice(i, 1);
        if (draft.after === row.key) delete draft.after;
        return paint(rows.length ? "mode" : "add", Math.max(0, i - 1));
      }
      if (op === "mode") {
        row.mode = modes[(modes.indexOf(row.mode) + 1) % modes.length];
        delete row.last;
        return paint("mode", i);
      }
      const to = i + (op === "up" ? -1 : 1);
      if ((op === "up" || op === "down") && rows[to]) {
        [rows[i], rows[to]] = [rows[to], rows[i]];
        return paint("mode", to);
      }
      return;
    }
    cancel();
    titles = catalogue();
    index = op === "new" ? collection.rows.length : i;
    if (op === "next") return void draw();
    if (op === "delete") { deleting = true; return paint("cancel"); }
    if (op === "edit" || op === "new") {
      const mix = selected();
      draft = mix ? { ...mix, shows: mix.shows.map(row => ({ ...row })) } : { name: "", shows: [] };
      page = 0;
      paint("name");
    }
  };

  function refresh() {
    if (!current()) return dispose();
    cancel();
    titles = catalogue();
    paint();
  }
  function storage(event: StorageEvent) {
    if (viewerStorageChanged(event)) return dispose();
    if (event.key === key && !collection?.current()) {
      if (!owner() || parseRoute().name !== "library") return dispose();
      return mountSeriesMixes(host, addons, controls);
    }
    if (affectsAddonOrder(event.key) || event.key?.startsWith("vortx.web.library.")) refresh();
  }
  function leave() {
    if (parseRoute().name !== "library") dispose();
  }
  const stop = onSessionAuthority(dispose);
  function dispose() {
    cancel();
    stop();
    window.removeEventListener("hashchange", leave);
    window.removeEventListener("vortx:profile-changed", dispose);
    window.removeEventListener("vortx:addons-changed", dispose);
    window.removeEventListener("vortx:library-changed", refresh);
    window.removeEventListener("storage", storage);
    if (release === dispose) release = undefined;
    if (section) {
      section.removeEventListener("input", onInput);
      section.removeEventListener("keydown", onKey);
      section.removeEventListener("click", onClick);
      section.innerHTML = "";
      section.hidden = true;
    }
  }
  release = dispose;
  section.addEventListener("input", onInput);
  section.addEventListener("keydown", onKey);
  section.addEventListener("click", onClick);
  window.addEventListener("hashchange", leave);
  window.addEventListener("vortx:profile-changed", dispose);
  window.addEventListener("vortx:addons-changed", dispose);
  window.addEventListener("vortx:library-changed", refresh);
  window.addEventListener("storage", storage);
  if (returning && collection.rows[returning.index]) paint("next", returning.index);
  else paint();
}
