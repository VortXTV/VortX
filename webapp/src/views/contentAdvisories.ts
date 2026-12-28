import { advisoryPreferences, categories, kinds, levels, metadataAdvisories, observeAdvisoryViewer,
  type Advisory, type Category, type StartAdvisory } from "../lib/contentAdvisories";
import type { MetaItem, Video } from "../lib/types";
import { isSchedule } from "../lib/series";
import { markFocus, restoreFocus } from "../lib/focusKeep";

const validId = (id: string) => typeof id === "string" && id.length <= 256 && !!id && id.trim() === id &&
  !/[\\/?#\p{Cc}\p{Cf}\ud800-\udfff]|^(?:magnet|data|file):/iu.test(id);

function summary(personal: Advisory[], supplied: Advisory[], hidden: Category[], reveal: boolean) {
  const visible = (rows: Advisory[]) => rows.filter(row => !hidden.includes(row.category));
  const own = visible(personal), selected = visible(supplied);
  const spoilers = new Set([...own, ...selected].filter(row => row.spoiler).map(row => row.category));
  const lines: string[] = [];
  for (const [source, rows] of [["Personal guide", own], ["Selected metadata", selected]] as const) {
    const shown = rows.filter(row => reveal || !spoilers.has(row.category));
    if (shown.length) lines.push(source + " · " + shown.map(row => categories[row.category] + " · " + row.severity).join(", "));
  }
  if (!reveal && spoilers.size) lines.push("Spoilers hidden");
  const partial = new Set([...own, ...selected].map(row => row.category)).size < kinds.length - hidden.length;
  return { lines, spoilers, partial };
}

function notice(host: HTMLElement, text: string, seconds: number, current: () => boolean) {
  const stage = host.querySelector<HTMLElement>(".pl-stage") ?? host;
  const root = document.createElement("aside");
  root.className = "advisory-notice";
  root.setAttribute("aria-label", "Content advisories");
  root.innerHTML = `<div role="status" aria-atomic="true"></div>
    <button type="button" aria-keyshortcuts="Escape" aria-label="Dismiss content advisories">Dismiss</button>`;
  stage.appendChild(root);
  root.querySelector("div")!.textContent = text;
  const timer = window.setTimeout(() => dismiss(), seconds * 1000);
  function dismiss() {
    const visible = root.isConnected;
    const restore = visible && root.contains(document.activeElement) && !document.hidden && current();
    window.clearTimeout(timer);
    root.remove();
    document.removeEventListener("visibilitychange", dismiss);
    window.removeEventListener("pagehide", dismiss);
    if (restore) host.querySelector<HTMLElement>(".pl-back, .player-close")?.focus({ preventScroll: true });
    return visible;
  }
  root.querySelector("button")!.addEventListener("click", e => { e.stopPropagation(); dismiss(); });
  document.addEventListener("visibilitychange", dismiss);
  window.addEventListener("pagehide", dismiss);
  return dismiss;
}

/** One detail visit owns the reveal, editor and first-play state. Never persist a viewing event.
 *  Keep observations beside projected episodes, outside library, progress and account metadata. */
export function detailAdvisories(meta: MetaItem, allowed: () => boolean) {
  if (!validId(meta.id) || (meta.type !== "movie" && meta.type !== "series") || isSchedule(meta)) return;
  const viewer = advisoryPreferences();
  if (!viewer?.choices.enabled || !allowed()) return;
  const prefs = viewer;
  const { id, type } = meta;
  const title = metadataAdvisories(meta);
  const episodes = new WeakMap<Video, Advisory[]>();
  const shown = new Set<string>();
  let currentSlot: HTMLElement | undefined;
  let dismiss: (() => boolean) | undefined;
  let target = "", reveal = false, edit = false, retired = false;
  const current = () => !retired && meta.id === id && meta.type === type && allowed() && prefs.current();
  const identity = (video: Video | null) => prefs.target([type, id, video?.id ?? null, video?.season ?? null, video?.episode ?? null]);
  const usable = (video: Video | null) => current() && (!video || episodes.has(video));
  function retire() {
    if (retired) return;
    retired = true;
    dismiss?.();
    currentSlot?.remove();
    offViewer();
    window.removeEventListener("pagehide", retire);
  }
  function verify() { if (!current()) retire(); }
  const offViewer = observeAdvisoryViewer(verify);
  window.addEventListener("pagehide", retire);

  function observeEpisodes(source: MetaItem, videos: Video[], blocked: Set<string>, live: WeakSet<Video>) {
    if (source.id !== id || type !== "series" || source.type !== type || isSchedule(source) || !Array.isArray(source.videos)) return;
    // seriesEpisodes has removed duplicate IDs, duplicate coordinates and mismatched named IDs.
    const raw = new Map(source.videos.filter(row => row && typeof row.id === "string").map(row => [row.id, row]));
    for (const video of videos) {
      const row = raw.get(video.id);
      if (row && row.season === video.season && row.episode === video.episode &&
          validId(video.id) && Number.isSafeInteger(video.season) && Number.isSafeInteger(video.episode) &&
          !blocked.has(video.id) && !live.has(video)) episodes.set(video, metadataAdvisories(row, id));
    }
  }
  const supplied = (video: Video | null) => video ? episodes.get(video) ?? [] : title;
  const scope = (video: Video | null) => video ? "Episode" : type === "series" ? "Series" : "Film";

  function paint(slot: HTMLElement, video: Video | null, unavailable: boolean, covered: () => boolean) {
    currentSlot = slot;
    slot.textContent = "";
    if (unavailable || !usable(video)) { reveal = edit = false; return; }
    const key = identity(video);
    if (key !== target) { target = key; reveal = edit = false; }
    const region = document.createElement("section");
    region.className = "content-advisories";
    region.setAttribute("aria-label", "Content advisories");
    slot.appendChild(region);
    const draw = (error = false) => {
      const { guides, hidden } = prefs.choices;
      const personal = guides[key] ?? [];
      const { lines, spoilers, partial } = summary(personal, supplied(video), hidden, reveal);
      if (edit) for (const row of personal) if (row.spoiler) spoilers.add(row.category);
      const controls = kinds.map(category => {
        const name = categories[category], row = personal.find(entry => entry.category === category);
        if (!reveal && spoilers.has(category)) return "";
        const label = row?.severity ?? "Unset";
        return `<div><button type="button" class="chip" data-action="advisory-level" data-category="${category}"
          aria-label="${name}, ${label}. Change severity">${name} · ${label}</button>${row ?
          `<button type="button" class="chip" data-action="advisory-spoiler" data-category="${category}"
            aria-label="Mark ${name} as a spoiler" aria-pressed="${row.spoiler}">Spoiler · ${row.spoiler ? "On" : "Off"}</button>` : ""}</div>`;
      }).join("");
      region.innerHTML = `<h3>Content advisories · ${scope(video)}</h3>
        <div role="status">${lines.map(line => `<p>${line}</p>`).join("") || "<p>Unavailable for the selected categories</p>"}
          ${error ? "<p>Could not save. Check device storage and reopen this page.</p>" : ""}</div>
        <p class="muted small">${partial && lines.length ? "Other selected categories unavailable. " : ""}Coverage may be incomplete.</p>
        <div class="advisory-actions">${spoilers.size ? `<button type="button" class="chip" data-action="advisory-reveal"
          aria-pressed="${reveal}">${reveal ? "Hide spoilers" : "Reveal spoilers"}</button>` : ""}
          <button type="button" class="chip" data-action="advisory-edit" aria-expanded="${edit}" aria-controls="advisory-editor">
            ${edit ? "Done" : "Edit personal guide"}</button></div>
        <div id="advisory-editor"${edit ? "" : " hidden"}>${edit ?
          `<p>Choose a category to cycle through Mild, Moderate, Severe and Unset. Changes save on this device for this ${scope(video).toLowerCase()} only.</p>${controls}` : ""}</div>`;
    };
    draw();
    region.addEventListener("click", event => {
      const button = (event.target as HTMLElement).closest<HTMLButtonElement>("button");
      if (!button || !region.contains(button)) return;
      event.stopPropagation();
      if (document.hidden || covered() || !region.isConnected || slot !== currentSlot || !usable(video) ||
          key !== identity(video) || !slot.contains(region)) return verify();
      const before = markFocus(region);
      const { action, category } = button.dataset;
      let saved = true;
      if (action === "advisory-reveal") reveal = !reveal;
      else if (action === "advisory-edit") edit = !edit;
      else if (edit && kinds.includes(category as Category)) {
        const list = prefs.choices.guides[key] ?? [];
        const row = list.find(entry => entry.category === category);
        const next = list.filter(entry => entry.category !== category);
        if (action === "advisory-level") {
          const severity = levels[row ? levels.indexOf(row.severity) + 1 : 0];
          if (severity) next.push({ category: category as Category, severity, spoiler: row?.spoiler ?? false });
        } else if (action === "advisory-spoiler" && row) {
          next.push({ ...row, spoiler: !row.spoiler });
        } else return;
        saved = prefs.update(key, next);
      }
      if (!current()) return retire();
      draw(!saved);
      restoreFocus(region, before);
      if (!region.contains(document.activeElement)) region.querySelector<HTMLElement>('[data-action="advisory-edit"]')?.focus();
    });
    region.addEventListener("keydown", event => {
      if (covered() || event.isComposing || event.altKey || event.ctrlKey || event.metaKey) return;
      if (event.repeat && ["Enter", " "].includes(event.key)) event.preventDefault();
      if (event.key !== "Escape" || (!edit && !reveal)) return;
      event.stopPropagation();
      event.preventDefault();
      if (!event.repeat) region.querySelector<HTMLButtonElement>(edit ? '[data-action="advisory-edit"]' : '[data-action="advisory-reveal"]')?.click();
    });
  }

  function start(video: Video | null): StartAdvisory | undefined {
    if (!usable(video) || (type === "series") !== !!video || !prefs.choices.seconds) return;
    const key = identity(video);
    return (host, playing, item) => {
      const active = () => item.type === type && item.id === id && (item.resumeId ?? id) === (video?.id ?? id) &&
        usable(video) && key === identity(video) && host.isConnected && playing();
      if (!active() || shown.has(key)) return;
      shown.add(key);
      if (document.hidden) return;
      const { hidden, guides, seconds } = prefs.choices;
      if (hidden.length === kinds.length) return;
      const { lines } = summary(guides[key] ?? [], supplied(video), hidden, false);
      const text = lines.length ? lines.join(". ") : "Unavailable for the selected categories";
      dismiss?.();
      dismiss = notice(host, `Content advisories · ${scope(video)}. ${text}`, seconds, active);
      return dismiss;
    };
  }
  // Even an explicit reveal on Detail never authorises revealing a spoiler during the intro.
  function cinemaGuidance() {
    if (type !== "movie" || !usable(null) || !prefs.choices.seconds) return;
    const { guides, hidden } = prefs.choices;
    const { lines } = summary(guides[identity(null)] ?? [], title, hidden, false);
    return lines.find(line => line.startsWith("Selected metadata"));
  }
  return { observeEpisodes, paint, start, retire, verify, cinemaGuidance };
}
