import { openHomeChoices } from "../lib/homeChoices";
import { openWatchHistory } from "../lib/store";
import { onSessionAuthority } from "../lib/vault";

const plural = typeof Intl !== "undefined" && Intl.PluralRules ? new Intl.PluralRules("en") : null;
const movieRoute = "#/detail/movie/";

/** A mounted surface owns one index. More pages and newly sorted cards only look up IDs. */
export function bindMovieWatchBadges(root: HTMLElement, detail?: { id: string; visible(): boolean }) {
  const viewer = openHomeChoices();
  const selection = viewer?.current();
  const id = selection?.identity[1];
  const archive = id && openWatchHistory(id, selection?.identity[2] ?? undefined);
  if (!viewer || !archive) return;
  const initial = archive.movieCounts();
  if (!initial?.on) return;
  let counts: ReturnType<typeof archive.movieCounts> = null;
  const lifetime = new AbortController();
  const clear = () => {
    counts = null;
    root.querySelectorAll(".movie-rewatch").forEach(node => node.remove());
  };
  function badge(node: HTMLElement, id: string, compact: boolean) {
    const count = counts?.count(id) ?? 0;
    if (count < 2) return;
    if (!counts?.permitted()) return clear();
    const number = count.toLocaleString();
    const label = "Watched " + number + (plural?.select(count) === "one" ? " time" : " times") + " on this device";
    const chip = document.createElement("span");
    chip.className = "movie-rewatch";
    if (compact) {
      chip.setAttribute("role", "img");
      chip.setAttribute("aria-label", label);
      chip.title = label;
    }
    chip.textContent = compact ? number + "×" : label;
    node.appendChild(chip);
  }
  function decorate(card: HTMLElement) {
    card.querySelector(".movie-rewatch")?.remove();
    if (!counts || card.hidden || !card.hasAttribute("data-focus-movie")) return;
    const href = card.getAttribute("href");
    if (!href?.startsWith(movieRoute)) return;
    try { badge(card, decodeURIComponent(href.slice(movieRoute.length)), true); }
    catch { /* A malformed link cannot identify a movie. */ }
  }
  function paint(container: HTMLElement = root) {
    if (!counts) return;
    if (!counts.permitted()) return clear();
    if (detail) {
      const title = container.querySelector<HTMLElement>(".detail-titleblock");
      title?.querySelector(".movie-rewatch")?.remove();
      if (title && detail.visible()) badge(title, detail.id, false);
    } else container.querySelectorAll<HTMLElement>("a.poster").forEach(decorate);
  }
  const display = (snapshot: typeof counts) => {
    const watch = viewer.choices.watch;
    if (watch !== undefined && watch?.visibility !== "show" && watch?.visibility !== "dim") return;
    if (snapshot?.on) counts = snapshot;
    paint();
  };
  const refresh = () => {
    clear();
    if (lifetime.signal.aborted || !root.isConnected || !viewer.reload() || !initial.current()) return;
    display(archive.movieCounts());
  };
  const options = { signal: lifetime.signal };
  const off = onSessionAuthority(clear);
  for (const event of ["vortx:movie-counts", "vortx:addons-changed", "vortx:library-changed", "pageshow"]) {
    window.addEventListener(event, refresh, options);
  }
  window.addEventListener("vortx:profile-changed", clear, options);
  window.addEventListener("pagehide", clear, options);
  window.addEventListener("storage", ({ key }) => {
    if (key === null || key === "vortx.session.v1" || key.startsWith("vortx.web.activeProfile.v1") ||
        key === "vortx.web.profiles.v1") clear();
    else if (key === viewer.key || key.endsWith(".rewatches")) refresh();
  }, options);
  display(initial);
  return { decorate, paint, refresh, dispose() { lifetime.abort(); off(); clear(); } };
}
