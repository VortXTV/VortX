import { displayText, isolateDisplayText } from "./displayText";
import { displayPick } from "./hiddenRecommendations";
import { browseCatalog, browseIndex, episodePreview, rating, relatedTitles, sourceLines, sourceText,
  type BrowseSource, type PlayerBrowse, type SeasonExtras } from "./playerBrowse";
import { EPISODES_PER_PAGE, episodePage, guardEpisodeScroll, mountEpisodeTools, type EpisodeNavigation } from "./episodeNavigation";
import { mountEpisodeShuffle } from "./episodeShuffle";
import { episodeHasAired } from "./series";
import { getSettings } from "./settings";
import { onSessionAuthority } from "./vault";
import { playerPosterSetting, viewerStorageChanged } from "./viewerLocal";
import { STYLE } from "./sourceBadgeSettings";
import { badgePackEditor, badgePainter, packSettings, sourceBadgeSummary } from "./sourceBadges";
import type { MetaItem } from "./types";
import type { ControllerInputEvent } from "./gamepad";

function element<K extends keyof HTMLElementTagNameMap>(tag: K, name: string, text = "") {
  const node = document.createElement(tag);
  node.className = name;
  node.textContent = text;
  return node;
}

function button(name: string, label = "") {
  const node = element("button", name, label);
  node.type = "button";
  return node;
}

function image(box: HTMLElement, url?: string, focused = false) {
  if (typeof url !== "string" || !/^https?:\/\//i.test(url)) return;
  const img = element("img", "pb-image");
  img.alt = "";
  img.decoding = "async";
  img.loading = focused ? "eager" : "lazy";
  img.referrerPolicy = "no-referrer";
  img.src = url;
  box.append(img);
  return img;
}

function motion() {
  return document.documentElement.dataset.perf !== "reduced" && document.documentElement.dataset.lightweight !== "true" &&
    !(typeof matchMedia === "function" && matchMedia("(prefers-reduced-motion: reduce)").matches);
}

function slide(node: HTMLElement, offset: string, out = false) {
  if (!motion() || !node.animate) return;
  const edge = { transform: offset, opacity: 0 };
  const rest = { transform: "none", opacity: 1 };
  return node.animate(out ? [rest, edge] : [edge, rest], {
    duration: out ? 230 : 270,
    easing: out ? "cubic-bezier(.4,0,.8,.5)" : "cubic-bezier(.16,1,.3,1)",
  });
}

function sourceLabels() {
  const pack = badgePackEditor()?.pack();
  const settings = packSettings(getSettings(), pack);
  const style = settings[STYLE];
  if (!pack && style === "classic") return;
  const paint = style === "classic" ? undefined : badgePainter(settings);
  return (facts: ReturnType<BrowseSource["facts"]>) => sourceBadgeSummary(settings, facts, style, pack, paint);
}

function sourceButton(row: BrowseSource, summary: ReturnType<typeof sourceLabels>) {
  const node = button("pb-source");
  const { stream } = row;
  const facts = row.facts();
  const labels = element("span", "pb-facts");
  if (row.current) {
    node.setAttribute("aria-current", "true");
    labels.append(element("span", "pb-playing", "Playing"));
  }
  for (const fact of sourceLines(summary ? [facts.linkLabel] : [facts.quality, facts.linkLabel, ...facts.pills, ...facts.facts])) {
    labels.append(element("span", "pb-tag", fact));
  }
  if (row.release === "Unavailable" || row.release === "Played fine") {
    labels.append(element("span", row.release === "Unavailable" ? "pb-tag qtag-dead" : "pb-tag qtag-played", row.release));
  }
  if (summary) {
    const badges = element("span", "sb-style");
    badges.innerHTML = summary(facts);
    labels.append(badges);
  }
  const { label, description, file } = sourceText(stream, true);
  node.append(element("strong", "", isolateDisplayText(label) || "Source"), labels);
  const reason = row.explain?.();
  if (reason) node.append(element("span", "source-guidance", reason));
  if (description) node.append(element("span", "pb-line", isolateDisplayText(description)));
  if (file) node.append(element("span", "pb-line", file));
  return node;
}

type Mode = "titles" | "sources";
type Controls = {
  allowed: () => boolean; address?: string; seconds: () => number; show: () => void;
  fromMenu?: (invoker: HTMLElement) => (() => void) | undefined;
};

export function mountPlayerBrowser(host: HTMLElement, model: PlayerBrowse, controls: Controls) {
  const opener = host.querySelector<HTMLButtonElement>("#pl-browse");
  const sources = host.querySelector<HTMLButtonElement>("#pl-sources");
  let pane: HTMLElement | null = null;
  let closing: HTMLElement | undefined;
  let entrance: Animation | undefined;
  let context: { root: HTMLElement; close: (restore: boolean) => void } | undefined;
  const focus = (card?: HTMLElement, initial = false) => {
    if (!card) return;
    card.focus({ preventScroll: true });
    const smooth = !initial && pane?.classList.contains("pb-titles") && motion();
    card.scrollIntoView({ block: "nearest", inline: "nearest", behavior: smooth ? "smooth" : "instant" });
  };
  let cancel: AbortController | undefined;
  let invoker: HTMLButtonElement | null = null;
  let returnToMenu: (() => void) | undefined;
  let rows: HTMLElement[][] = [];
  let holdPick: ((card: HTMLButtonElement, key: string) => void) | undefined;
  let stepEpisodes: ((card: HTMLElement, delta: number) => boolean) | undefined;
  let target: HTMLButtonElement | null = null;
  let preview: ((reveal: boolean) => void) | undefined;
  const remembered = new Map<HTMLElement[], HTMLElement>();
  const hidden = new Set<HTMLElement>();
  const dismiss = (restore = true) => {
    if (!restore) { closing?.remove(); closing = undefined; }
    if (!pane) return false;
    if (context && restore) { context.close(true); return true; }
    context?.close(false);
    cancel?.abort();
    const shell = pane;
    pane = null;
    returnToMenu = undefined;
    const opening = entrance;
    entrance = undefined;
    let effect: Animation | undefined;
    if (restore && shell.classList.contains("pb-titles") && permitted() && motion()) {
      // Reverse the same timeline on a quick Back so the panel never jumps to full opacity.
      if (opening?.playState === "running") {
        if (opening.currentTime) {
          opening.reverse();
          effect = opening;
        }
      } else {
        effect = slide(shell.querySelector<HTMLElement>(".pb-panel")!, "translateY(12%)", true);
      }
    }
    if (effect) {
      closing = shell;
      shell.inert = true;
      const remove = () => { shell.remove(); if (closing === shell) closing = undefined; };
      effect.finished.then(remove, remove);
    } else shell.remove();
    preview = undefined;
    target = null;
    rows = [];
    stepEpisodes = holdPick = undefined;
    remembered.clear();
    for (const child of hidden) child.inert = false;
    hidden.clear();
    if (restore && !document.hidden && controls.allowed()) {
      controls.show();
      const target = invoker?.closest("[hidden]") ? host.querySelector<HTMLElement>("[data-player-more]") : invoker;
      target?.focus({ preventScroll: true });
    }
    invoker = null;
    return true;
  };
  const back = () => {
    if (context) return dismiss();
    const shuffle = pane?.querySelector<HTMLButtonElement>('[data-shuffle="toggle"][aria-expanded="true"]');
    if (shuffle) { shuffle.click(); return true; }
    const parent = returnToMenu;
    if (!parent) return dismiss();
    dismiss(false);
    if (permitted()) parent();
    return true;
  };
  const retire = () => { dismiss(false); };
  const permitted = () => host.isConnected && !document.hidden && controls.allowed() && model.current();

  function open(mode: Mode, remote = false, from?: HTMLElement) {
    if (pane) return false;
    const parent = from && controls.fromMenu?.(from);
    if (!permitted()) return false;
    closing?.remove();
    closing = undefined;
    returnToMenu = parent;
    invoker = mode === "sources" ? sources : opener;
    const shell = pane = element("div", "pb-overlay pb-" + mode);
    const surface = element("div", "pb-panel");
    const panel = mode === "titles" ? element("div", "pb-content") : surface;
    const heading = mode === "sources" ? "Choose a source" : displayText(model.item.name) || "Untitled";
    const close = button("pb-close", "×");
    close.setAttribute("aria-label", "Return to player");
    const bar = element("div", "pb-header");
    bar.append(element("h2", "", heading), close);
    const message = element("div", "pb-status");
    message.setAttribute("role", "status");
    surface.append(bar);
    if (panel !== surface) surface.append(panel);
    panel.append(message);
    shell.setAttribute("role", "dialog");
    shell.setAttribute("aria-modal", "true");
    shell.setAttribute("aria-label", heading);
    shell.append(surface);
    close.onclick = () => dismiss();
    shell.onclick = event => { if (event.target === shell) dismiss(); };
    for (const child of Array.from(host.children)) {
      if (child instanceof HTMLElement && !child.inert && child.tagName !== "VIDEO") {
        child.inert = true;
        hidden.add(child);
      }
    }
    host.append(shell);
    cancel = new AbortController();
    const signal = cancel.signal;
    const current = () => {
      if (pane !== shell || signal.aborted) return false;
      if (permitted()) return true;
      // Admission can change before the corresponding profile or installation event arrives.
      retire();
      return false;
    };
    const reveal = (card: HTMLButtonElement | null, draw?: (show: boolean) => void) => {
      if (target === card) return;
      preview?.(false);
      target = card;
      preview = draw;
      draw?.(true);
    };
    function row(title: string) {
      const section = element("section", "pb-rail");
      const rail = element("div", "pb-strip");
      section.append(element("h3", "", title), rail);
      panel.append(section);
      const buttons: HTMLButtonElement[] = [];
      rows.push(buttons);
      return { rail, buttons, section };
    }
    const leave = () => {
      if (!current()) return false;
      dismiss(false);
      return true;
    };
    close.focus({ preventScroll: true });
    if (mode === "sources") {
      const summary = sourceLabels();
      let only = !!model.compatibleOnly;
      const toggle = button("pb-more pb-compatible");
      const items: HTMLButtonElement[] = [];
      rows.push(items);
      if (model.compatibleOnly !== undefined) panel.append(toggle);
      let results: HTMLElement | undefined;
      function draw(initial: boolean) {
        const list = model.sources(controls.address, only);
        if (!current()) return;
        results?.remove();
        const cards = results = element("div", "pb-choices");
        panel.append(cards);
        items.length = 0;
        remembered.delete(items);
        if (model.compatibleOnly !== undefined) {
          toggle.textContent = only ? "Show all formats" : "Likely compatible only";
          toggle.setAttribute("aria-pressed", String(only));
          items.push(toggle);
        }
        const count = new Set(list.map(entry => entry.providerSlot ?? entry.addon)).size;
        message.textContent = list.length ? list.length + (list.length === 1 ? " source" : " sources") +
          " · " + count + (count === 1 ? " add-on" : " add-ons") +
          (only && getSettings().showSourceExplanations ? " · Estimated from reported formats" : "") :
          only ? "No likely compatible sources match. Show all formats to see other choices." :
            "No other sources are available with the current filters.";
        const more = button("pb-more", "More sources");
        let addon = "", index = 0;
        function append() {
          const first = items.length;
          const end = Math.min(index + 32, list.length);
          for (; index < end; index++) {
            const entry = list[index];
            const label = sourceText({ name: entry.addon }).label || "Add-on";
            if (label !== addon) cards.append(element("h3", "", addon = label));
            const card = sourceButton(entry, summary);
            card.onclick = () => {
              if (results !== cards || !current()) return;
              if (entry.current) { dismiss(); return; }
              if (entry.select(controls.seconds())) dismiss(false);
              else message.textContent = "These sources changed. Reopen Sources for the latest list.";
            };
            cards.append(card);
            items.push(card);
          }
          if (index < list.length) { cards.append(more); items.push(more); }
          if (initial && remote || index > 32) focus(items[first] ?? items[0]);
        }
        more.onclick = () => {
          if (results !== cards || !current()) return;
          more.remove();
          items.pop();
          append();
        };
        append();
        if (!initial) focus(toggle);
      }
      toggle.onclick = () => {
        if (!current()) return;
        only = !only;
        draw(false);
      };
      draw(true);
      return true;
    }

    const landscape = playerPosterSetting()?.landscape === true;
    shell.classList.toggle("pb-landscape", landscape);
    entrance = slide(surface, "translateY(12%)");
    // Use a real wide image when one exists. Keep a mismatched fallback intact, including its lettering.
    function artwork(box: HTMLElement, item: Pick<MetaItem, "poster" | "posterShape" | "background">,
        stills?: (string | undefined)[], focused = false) {
      const wide = landscape || !!stills;
      const widePoster = item.posterShape === "landscape";
      const poster = { url: item.poster, fit: widePoster !== wide || item.posterShape === "square" };
      const backdrop = { url: item.background, fit: !wide };
      const choices = wide && !widePoster ? [backdrop, poster] : [poster, backdrop];
      if (stills) choices.unshift(...stills.map(url => ({ url, fit: false })));
      const attempted = new Set<string>();
      const next = () => {
        const choice = choices.shift();
        if (!choice) return;
        if (!choice.url || attempted.has(choice.url)) return next();
        attempted.add(choice.url);
        const img = image(box, choice.url, focused);
        if (!img) return next();
        img.classList.toggle("pb-fit", choice.fit);
        img.addEventListener("error", () => {
          if (!box.contains(img) || !shell.contains(box) || !current()) return;
          img.remove();
          next();
        }, { once: true });
      };
      next();
    }
    const catalog = browseCatalog(model, signal);
    const { episodes, seasons, anchor } = browseIndex(model.episodes(), model.episode);
    if (episodes.length) {
      const shuffleRow: HTMLElement[] = [], orderRow: HTMLElement[] = [], searchRow: HTMLElement[] = [], rangeRow: HTMLElement[] = [];
      const nav: EpisodeNavigation = { query: "", page: Math.floor(anchor / EPISODES_PER_PAGE), order: "episode" };
      let home = episodes[anchor], season = home.season!;
      const toolsRoot = element("div", "episode-nav");
      if (episodes.length > 1) {
        panel.append(toolsRoot);
        rows.push(shuffleRow, orderRow, searchRow, rangeRow);
      }
      const { rail, buttons } = row("Episodes");
      guardEpisodeScroll(rail);
      const seen = model.watched(episodes);
      const readable = (ep: typeof episodes[number]) => model.spoilerSafe === false || ep === model.episode || seen.has(ep.id);
      let seating = true, stepping = false;
      const cache = new Map<number, SeasonExtras>();
      let load = 0;
      const render = new Map<typeof episodes[number], () => void>();
      const schedule = (season: number) => {
        window.clearTimeout(load);
        if (cache.has(season)) return;
        load = window.setTimeout(async () => {
          if (!current()) return;
          const details = await catalog.season(season);
          if (!current()) return;
          cache.set(season, details);
          render.forEach((refresh, ep) => { if (ep.season === season) refresh(); });
        }, 180);
      };
      signal.addEventListener("abort", () => window.clearTimeout(load), { once: true });
      const tools = episodes.length > 1 ? mountEpisodeTools(toolsRoot, nav, "rating", current, change => {
        const restore = change === "query" && !nav.query.trim();
        drawPage(0, false, restore ? home : undefined);
      }, () => buttons[0]) : null;
      if (tools) {
        const orders = toolsRoot.querySelector<HTMLElement>(".episode-order")!;
        toolsRoot.insertBefore(orders, toolsRoot.firstElementChild);
      }
      const shuffle = tools && model.shuffle && mountEpisodeShuffle(toolsRoot, model.shuffle, season, nav, current, {
        update(controls) {
          remembered.delete(shuffleRow);
          shuffleRow.splice(0, shuffleRow.length, ...controls);
        },
        play(video) { if (leave()) model.play(video); },
      });
      // Player key capture yields to native editing. Route only navigation and dismissal back into the drawer.
      tools?.field.addEventListener("keydown", event => {
        if (event.defaultPrevented || event.isComposing || event.keyCode === 229) return;
        if (["ArrowUp", "ArrowDown", "Tab", "Escape", "GoBack"].includes(event.key) && current() && key(event)) {
          event.preventDefault();
          event.stopPropagation();
        }
      });
      function addEpisode(ep: typeof episodes[number]) {
        const code = "S" + ep.season + " E" + ep.episode;
        const card = button("pb-card pb-episode");
        const mounted = () => rail.contains(card) && current();
        const box = element("span", "pb-art");
        const caption = element("span", "pb-caption");
        const title = element("strong", "", code);
        const aired = episodeHasAired(ep);
        const conceal = !readable(ep);
        if (ep === model.episode) card.setAttribute("aria-current", "true");
        if (!aired) card.setAttribute("aria-disabled", "true");
        card.append(box, title, caption);
        let shown: boolean | undefined, previous: SeasonExtras | undefined;
        const draw = (show: boolean) => {
          const extra = show ? cache.get(ep.season!) : undefined;
          if (shown === show && previous === extra) return;
          shown = show;
          previous = extra;
          box.replaceChildren();
          box.classList.toggle("pb-concealed", !show);
          if (show) {
            // Only revealed episodes may request stills. A broken still must not leave the card blank.
            artwork(box, model.item, [ep.thumbnail, extra?.images.get(ep.episode!)], card === target);
            const score = rating(ep.rating) || extra?.ratings.get(ep.episode!);
            if (score) box.append(element("span", "pb-score", "★ " + score));
          }
          const name = show && displayText(ep.title || ep.name);
          title.textContent = name ? code + " · " + name : code;
          caption.textContent = !aired ? "Upcoming" : show ? episodePreview(ep.overview || ep.description) : "";
        };
        const refresh = () => draw(!conceal || card === target);
        render.set(ep, refresh);
        refresh();
        const choose = () => {
          if (!mounted()) return;
          reveal(card, visible => draw(!conceal || visible));
          remembered.set(buttons, card);
          if (!nav.query.trim()) {
            home = ep;
            season = ep.season!;
            tools?.label(season);
            shuffle?.season(season);
          }
          schedule(ep.season!);
        };
        // Keep hover, keyboard and assistive focus on one real button. On touch
        // browsers a pointer press may move focus either before or after click.
        let firstTouch = false;
        let hovered = false;
        card.onpointerdown = e => { firstTouch = e.pointerType !== "mouse" && target !== card; };
        card.onpointercancel = () => { firstTouch = false; };
        // WebKit synthesises a mouse press on touch. Letting it blur an already
        // focused card here would remove the artwork underneath the second tap.
        card.onmousedown = event => { if (document.activeElement === card) event.preventDefault(); };
        card.onpointermove = e => {
          if (e.pointerType !== "mouse" || target === card || !mounted()) return;
          hovered = true;
          if (document.activeElement === card) choose();
          else card.focus({ preventScroll: true });
        };
        card.onpointerleave = e => {
          if (e.pointerType === "mouse" && hovered && document.activeElement === card) card.blur();
        };
        card.onfocus = event => {
          // A window can report the initial focus well after opening. Only an intentional move
          // within the drawer, including a step over a page boundary, lifts the cover.
          if (!seating && (hovered || stepping ||
              (event.relatedTarget instanceof HTMLElement && shell.contains(event.relatedTarget)))) choose();
        };
        card.onblur = () => {
          firstTouch = hovered = false;
          if (target === card) reveal(null);
        };
        card.onclick = () => {
          if (!mounted()) return;
          const revealOnly = conceal && (firstTouch || target !== card);
          firstTouch = false;
          if (revealOnly) {
            card.focus({ preventScroll: true });
            choose();
            return;
          }
          if (!aired) return;
          if (ep === model.episode) { dismiss(); return; }
          if (leave()) model.play(ep);
        };
        buttons.push(card);
        rail.append(card);
      }
      function position(index: number, focusNow: boolean, smooth = false) {
        const card = buttons[index] ?? buttons[0];
        if (!card) return;
        remembered.set(buttons, card);
        if (focusNow) {
          stepping = !seating;
          card.focus({ preventScroll: true });
          stepping = false;
        }
        if (!focusNow && toolsRoot.contains(document.activeElement)) {
          rail.scrollLeft = card.offsetLeft - buttons[0].offsetLeft;
        } else {
          card.scrollIntoView({ block: "nearest", inline: "start", behavior: smooth && motion() ? "smooth" : "instant" });
        }
      }
      let pageMotion: Animation | undefined;
      function drawPage(index: number, focusNow = false, anchor?: typeof home) {
        reveal(null);
        render.clear();
        remembered.delete(buttons);
        buttons.length = 0;
        rail.replaceChildren();
        const page = episodePage(episodes, season, nav, readable, true, seen, anchor);
        nav.page = page.page;
        if (anchor) index = page.offset;
        if (!nav.query.trim() && page.items[index]) {
          home = page.items[index];
          season = home.season!;
          shuffle?.season(season);
        }
        if (tools) {
          tools.paint(page, season);
          orderRow.splice(0, orderRow.length, ...[...tools.orders].filter(button => !button.hidden));
          const order = orderRow.find(button => button.getAttribute("aria-pressed") === "true");
          if (order) remembered.set(orderRow, order);
          searchRow.length = rangeRow.length = 0;
          searchRow.push(tools.field);
          if (!tools.clear.hidden) searchRow.push(tools.clear);
          remembered.set(searchRow, tools.field);
          remembered.delete(rangeRow);
          rangeRow.push(...tools.ranges.querySelectorAll("button"));
          const selected = rangeRow.find(control => control.getAttribute("aria-pressed") === "true");
          if (selected) remembered.set(rangeRow, selected);
        }
        page.items.forEach(addEpisode);
        position(index, focusNow);
        pageMotion?.cancel();
        if (!seating && !nav.query) pageMotion = slide(rail, "translateX(1rem)");
        stepEpisodes = (from, delta) => {
          const next = page.page + delta;
          if (!buttons.includes(from as HTMLButtonElement) || !current() || next < 0 || next >= page.pages) return false;
          nav.page = next;
          drawPage(delta < 0 ? EPISODES_PER_PAGE - 1 : 0, true);
          return true;
        };
      }
      const jump = (i: number, focusNow: boolean) => {
        home = episodes[i];
        season = home.season!;
        // Preserve the mounted cards and their focus when the sorted page already contains this episode.
        const index = !seating && !nav.query ? [...render.keys()].indexOf(home) : -1;
        nav.query = "";
        if (index >= 0) {
          reveal(null);
          tools?.label(season);
          shuffle?.season(season);
          position(index, focusNow, true);
        } else drawPage(0, focusNow, home);
        if (readable(home)) schedule(season);
      };
      // Seating the remote on Next is automatic and must leave its artwork covered.
      jump(anchor, true);
      seating = false;
      if (seasons.length > 1) {
        const list = row("Seasons");
        const art = new Map<number, HTMLElement>();
        const stills = new Map<number, string>();
        if (landscape) for (const ep of episodes) {
          if (!stills.has(ep.season!) && readable(ep) && episodeHasAired(ep) && ep.thumbnail) stills.set(ep.season!, ep.thumbnail);
        }
        for (const season of seasons) {
          const card = button("pb-card");
          const box = element("span", "pb-art");
          art.set(season, box);
          artwork(box, { ...model.item, background: stills.get(season) ?? model.item.background });
          card.append(box, element("strong", "", season === 0 ? "Specials" : "Season " + season));
          if (season === episodes[anchor].season) remembered.set(list.buttons, card);
          card.onclick = event => {
            if (!current()) return;
            remembered.set(list.buttons, card);
            jump(episodes.findIndex(ep => ep.season === season), !event.detail);
          };
          list.rail.append(card);
          list.buttons.push(card);
        }
        void catalog.posters().then(({ images, background }) => {
          if (!current()) return;
          for (const [season, box] of art) {
            const poster = images.get(season);
            if (landscape && (stills.has(season) || model.item.background || model.item.posterShape === "landscape")) continue;
            if (!poster && !(landscape && background)) continue;
            box.replaceChildren();
            artwork(box, { poster: poster ?? model.item.poster, background: model.item.background ?? background });
          }
        });
      }
    }
    let resolving = false;
    function movies(name: string, items: MetaItem[], active?: string) {
      if (!rows.length) message.textContent = "";
      const shelf = row(name);
      function movieCard(item: MetaItem) {
        const card = button("pb-card");
        const box = element("span", "pb-art");
        const background = landscape && active && catalog.guide && /^tt\d{5,12}$/.test(item.id)
          ? "https://images.metahub.space/background/big/" + item.id + "/img" : item.background;
        artwork(box, { ...item, background });
        if (!active) {
          const link = Array.isArray(item.links) && item.links.find(link =>
            typeof link?.category === "string" && link.category.toLowerCase() === "imdb");
          const raw = item as MetaItem & { rating?: unknown; vote_average?: unknown };
          const score = rating(item.imdbRating) || rating(link && link.name) || rating(raw.rating) || rating(raw.vote_average);
          if (score) box.append(element("span", "pb-score", "★ " + score));
        }
        const seen = active && catalog.guide?.completed?.has(item.id);
        card.append(box, element("strong", "", (seen ? "✓ " : "") + displayText(item.name)));
        if (active === item.id) card.setAttribute("aria-current", "true");
        card.onclick = async () => {
          if (context || resolving || !current() || !shelf.rail.contains(card)) return;
          if (!active && model.recommendations?.read()?.has(item) !== false) return;
          if (active === item.id) { dismiss(); return; }
          resolving = true;
          message.textContent = "Opening details…";
          const resolved = active ? await catalog.resolve(item) : item;
          resolving = false;
          if (!current()) return;
          if (!resolved) { message.textContent = "Couldn’t open this title. Try again."; return; }
          if (leave()) model.open(resolved);
        };
        shelf.buttons.push(card);
        return card;
      }
      if (!active) {
        const viewer = model.recommendations;
        const undoRow: HTMLButtonElement[] = [];
        rows.push(undoRow);
        let undo: string | undefined, hold: number | undefined;
        const cards = new Map<string, HTMLButtonElement>();
        const feedback = element("div", "pick-head");
        const note = element("span", "");
        note.setAttribute("role", "status");
        feedback.append(note);
        shelf.section.append(feedback);
        let keyPress: { card: HTMLButtonElement; key: string } | undefined;
        let pointer: PointerEvent | undefined;
        let consumeRelease = false;
        // Inerting the pressed card may retarget its compatibility click onto a newly opened action.
        shell.addEventListener("pointerdown", () => { consumeRelease = false; }, true);
        shell.addEventListener("click", event => {
          if (!consumeRelease || !event.detail) return;
          consumeRelease = false;
          event.preventDefault();
          event.stopImmediatePropagation();
          context?.root.querySelector("button")?.focus({ preventScroll: true });
        }, true);
        const clearHold = () => {
          window.clearTimeout(hold);
          hold = keyPress = pointer = undefined;
        };
        holdPick = (card, key) => {
          if (keyPress?.card === card && keyPress.key === key) return;
          clearHold();
          keyPress = { card, key };
          hold = window.setTimeout(() => {
            clearHold();
            if (current() && document.activeElement === card) options();
          }, 500);
        };
        shell.addEventListener("keyup", event => {
          if (event.key !== keyPress?.key) return;
          const { card } = keyPress;
          clearHold();
          event.preventDefault();
          if (current() && document.activeElement === card) card.click();
        });
        signal.addEventListener("abort", clearHold, { once: true });
        window.addEventListener("blur", clearHold, { signal });
        shell.addEventListener("scroll", () => { if (pointer) clearHold(); }, true);
        guardEpisodeScroll(shelf.rail);
        function draw() {
          if (!current()) return;
          clearHold();
          const wasInside = !!context || shelf.section.contains(document.activeElement);
          context?.close(false);
          const list = viewer?.read();
          remembered.delete(shelf.buttons);
          remembered.delete(undoRow);
          shelf.buttons.length = undoRow.length = 0;
          cards.clear();
          shelf.rail.textContent = "";
          feedback.querySelector("button")?.remove();
          note.textContent = "";
          if (!list) { shelf.section.hidden = true; if (wasInside) focus(close); return; }
          for (const item of items) {
            if (list.has(item)) continue;
            const pair = element("div", "pb-pick");
            const card = movieCard(item);
            const options = button("pb-options", "•••");
            const key = list.keyOf(item), label = displayPick(list.label(item));
            cards.set(key, card);
            card.setAttribute("aria-keyshortcuts", "Shift+F10");
            options.setAttribute("aria-label", "More options for " + label);
            options.setAttribute("aria-haspopup", "dialog");
            const show = () => {
              if (pointer) consumeRelease = true;
              clearHold();
              if (context || resolving || !current() || !shelf.rail.contains(card) || viewer?.read()?.has(item) !== false) return;
              const root = element("div", "pb-context");
              const menu = element("div", "pb-menu");
              const hide = button("pb-more", "Not interested");
              const back = button("pb-more", "Cancel");
              root.setAttribute("role", "dialog");
              root.setAttribute("aria-modal", "true");
              root.setAttribute("aria-label", "More options for " + label);
              hide.setAttribute("data-dismiss-pick", key);
              hide.setAttribute("aria-label", "Not interested in " + label);
              menu.append(element("strong", "", label), hide, back);
              root.append(menu);
              shell.append(root);
              surface.inert = true;
              const close = (restore: boolean) => {
                if (context?.root !== root) return;
                context = undefined;
                surface.inert = false;
                root.remove();
                if (restore && current()) focus(card);
              };
              context = { root, close };
              back.onclick = () => close(true);
              root.onclick = event => { if (event.target === root) close(true); };
              hide.onclick = () => {
                if (context?.root !== root || !current() || !shelf.rail.contains(card)) return;
                undo = key;
                if (!list.hide(item)) { undo = undefined; draw(); note.textContent = list.failure; }
              };
              slide(menu, "translateY(.5rem)");
              hide.focus({ preventScroll: true });
            };
            options.onclick = show;
            card.addEventListener("contextmenu", event => { event.preventDefault(); show(); });
            card.addEventListener("blur", () => { if (keyPress?.card === card) clearHold(); });
            card.addEventListener("pointerdown", event => {
              clearHold();
              if (event.button !== 0 || event.isPrimary === false) return;
              pointer = event;
              hold = window.setTimeout(show, 500);
            });
            card.addEventListener("pointermove", event => {
              if (pointer && Math.hypot(pointer.clientX - event.clientX, pointer.clientY - event.clientY) > 8) clearHold();
            });
            for (const event of ["pointerup", "pointercancel", "pointerleave"]) {
              card.addEventListener(event, () => { if (pointer) clearHold(); });
            }
            pair.append(card, options);
            shelf.rail.append(pair);
          }
          const last = list.entries.find(row => row.key === undo);
          if (last) {
            note.textContent = "Hidden from recommendations.";
            const restore = button("pb-more", "Undo");
            restore.setAttribute("data-undo-pick", "");
            restore.setAttribute("aria-label", "Undo hiding " + displayPick(last.label));
            restore.onclick = () => {
              if (!current() || !feedback.contains(restore)) return;
              if (list.undo(last.key)) focus(cards.get(last.key) ?? close);
              else { draw(); note.textContent = list.failure; }
            };
            undoRow.push(restore);
            feedback.append(restore);
          } else undo = undefined;
          shelf.section.hidden = !cards.size && !last;
          if (wasInside) focus(undoRow[0] ?? shelf.buttons[0] ?? close);
        }
        const off = viewer?.observe(draw);
        if (off) signal.addEventListener("abort", off, { once: true });
        draw();
      } else {
        for (const item of items) shelf.rail.append(movieCard(item));
      }
      const selected = items.findIndex(item => item.id === active);
      const start = shelf.buttons[selected + 1] ?? shelf.buttons[selected] ?? shelf.buttons[0];
      if (active) remembered.set(shelf.buttons, start);
      if (remote && rows[0] === shelf.buttons && document.activeElement === close) focus(start, true);
      else if (active) shelf.rail.scrollLeft = start.offsetLeft - shelf.buttons[0].offsetLeft;
      return shelf.buttons;
    }
    // Reuse the detail read even if the viewer opened the drawer before it finished.
    // Neither a slow collection nor a slow recommendation feed should delay the other rows.
    const movie = model.item.type === "movie";
    if (!rows.length) message.textContent = "Looking for titles…";
    const related = model.related().then(items => {
      if (!current()) return;
      const titles = relatedTitles(model.item, items, catalog.guide?.parts);
      if (titles.length) movies("More like this", titles);
    });
    const immediate = catalog.guide;
    if (immediate && current()) {
      const label = displayText(immediate.name) + (model.releaseOrder ? " · Release order" : " · Story order");
      const total = immediate.completed?.size;
      movies(label + (total === undefined ? "" : " · " + total + " watched"), immediate.parts, immediate.active);
    }
    const collection = movie && !immediate && catalog.group().then(group => {
      if (!group || !current()) return;
      const prior = panel.querySelector(".pb-rail");
      const buttons = movies(displayText(group.name), group.parts, group.active);
      if (prior && !prior.contains(document.activeElement) && !context && !panel.scrollTop) {
        panel.insertBefore(buttons[0].closest(".pb-rail")!, prior);
        rows.unshift(rows.pop()!);
      }
    });
    void Promise.allSettled([related, collection]).then(() => {
      if (current() && !rows.some(row => row.length)) message.textContent = movie ? "No related titles found." : "No episodes or related titles found.";
    });
    return true;
  }

  function options() {
    const button = document.activeElement?.closest(".pb-pick")?.querySelector<HTMLButtonElement>(".pb-options");
    if (!button || !pane?.contains(button)) return false;
    button.click();
    return true;
  }

  function move(direction: string, repeat = false) {
    if (!pane) return false;
    if ((direction === "Left" || direction === "Right") && globalThis.getComputedStyle?.(pane).direction === "rtl") {
      direction = direction === "Left" ? "Right" : "Left";
    }
    if (context) {
      const [hide, back] = context.root.querySelectorAll("button");
      focus(direction === "Left" || direction === "Up" ? hide : back);
      return true;
    }
    const close = pane.querySelector<HTMLButtonElement>(".pb-close")!;
    const active = document.activeElement as HTMLElement;
    const selected = active?.closest(".pb-pick")?.querySelector<HTMLElement>(".pb-card") ?? active;
    const available = rows.filter(row => row.length);
    const r = available.findIndex(row => row.includes(selected));
    const col = available[r]?.indexOf(selected) ?? -1;
    const sources = pane.classList.contains("pb-sources");
    const horizontal = direction === "Left" || direction === "Right";
    const delta = direction === "Right" || direction === "Down" ? 1 : -1;
    // Read a tall source in overlapping steps before moving past it. The sticky header
    // covers the top of the scrollport, and a remote cannot drag like a touch screen.
    if (sources && !horizontal && r >= 0 && selected.classList.contains("pb-source")) {
      const panel = pane.querySelector<HTMLElement>(".pb-panel")!;
      const top = pane.querySelector<HTMLElement>(".pb-header")!.getBoundingClientRect().bottom;
      const bottom = panel.getBoundingClientRect().bottom;
      const card = selected.getBoundingClientRect();
      const height = bottom - top;
      const remaining = delta > 0 ? card.bottom - bottom : top - card.top;
      if (height > 0 && card.height > height && remaining > 1) {
        panel.scrollTop += delta * Math.min(remaining, height * .8);
        return true;
      }
    }
    if (r >= 0) remembered.set(available[r], selected);
    const row = available[r < 0 ? 0 : r + delta];
    let next: HTMLElement | undefined;
    // Keep Left and Right for the caret. Reach Clear with Up, or Down when there is no result.
    if (r >= 0 && selected.classList.contains("episode-clear") && direction === "Up") next = close;
    else if (r >= 0 && selected.classList.contains("episode-query") && available[r][1] &&
        (direction === "Up" || direction === "Down" && !pane.querySelector(".pb-episode"))) next = available[r][1];
    else if (r < 0 && delta > 0 && row) next = remembered.get(row) || row[0];
    else if (r >= 0 && (horizontal || sources)) {
      next = available[r][col + delta];
      if (!next && horizontal && stepEpisodes?.(selected, delta)) return true;
    }
    else if (r >= 0 && !row && !repeat && direction === "Down" && options()) return true;
    else if (r >= 0 && row) next = remembered.get(row) || row[0];
    if (next) focus(next);
    else if (direction === "Up" && selected?.closest(".episode-nav")) close.focus();
    else if (direction === "Up") back();
    else if (r < 0) close.focus();
    return true;
  }

  function key(event: KeyboardEvent) {
    if (!pane) {
      // Close restores focus before the remote is released. Block a second activation of its launcher.
      if (event.repeat && ["Enter", "Select", " "].includes(event.key) &&
          event.target instanceof HTMLElement && host.contains(event.target) &&
          (event.target === opener || event.target === sources || event.target.hasAttribute("data-player-more"))) return true;
      if (event.key !== "ArrowDown" || event.repeat || !(event.target instanceof HTMLElement) ||
          !host.contains(event.target) || !event.target.closest(".pl-bar button, .native-transport button, #pl-browse") ||
          event.altKey || event.ctrlKey || event.metaKey || event.shiftKey) return false;
      return open("titles", true);
    }
    if (event.altKey || event.ctrlKey || event.metaKey) return false;
    if (event.key === "Escape" || event.key === "Backspace" || event.key === "GoBack") {
      if (!event.repeat) back();
      return true;
    }
    if (/^Arrow(Up|Down|Left|Right)$/.test(event.key)) return move(event.key.slice(5), event.repeat);
    if (event.key === "ContextMenu" || event.key === "F10" && event.shiftKey) {
      return !!context || event.repeat || options();
    }
    if (event.key === "Tab") {
      const all = Array.from((context?.root ?? pane).querySelectorAll<HTMLElement>("button, input")).filter(node => !node.closest("[hidden]"));
      const current = all.indexOf(document.activeElement as HTMLElement);
      focus(all[(current + (event.shiftKey ? -1 : 1) + all.length) % all.length]);
      return true;
    }
    if (["Select", "Enter", " "].includes(event.key)) {
      if (!event.repeat && document.activeElement instanceof HTMLButtonElement && pane.contains(document.activeElement)) {
        const card = document.activeElement;
        if (holdPick && card.classList.contains("pb-card") && card.closest(".pb-pick")) holdPick(card, event.key);
        else card.click();
      }
      return true;
    }
    return false;
  }
  const gamepad = ({ action, repeat }: Pick<ControllerInputEvent, "action" | "repeat">) => {
    if (!pane) return false;
    if (!repeat && action === "back") return back();
    if (!repeat && action === "info" && !context && options()) return true;
    if (action.startsWith("move")) return move(action.slice(4), repeat);
    if (!repeat && action === "select" && document.activeElement instanceof HTMLButtonElement &&
        pane.contains(document.activeElement)) document.activeElement.click();
    return true;
  };
  const checkOwner = () => { if ((pane || closing) && !permitted()) retire(); };
  const offOwner = onSessionAuthority(checkOwner);
  const storage = (event: StorageEvent) => {
    // The episode drawer caches the spoiler decision for every mounted card.
    if ((pane || closing) && (!event.key || event.key.startsWith("vortx.history.") || event.key.startsWith("vortx.web.cw.removed."))) {
      retire();
      return;
    }
    if (event.key === "vortx.session.v1" || viewerStorageChanged(event)) checkOwner();
  };
  window.addEventListener("storage", storage);
  const onTitles = (e: MouseEvent) => open("titles", e.detail === 0);
  const onSources = (e: MouseEvent) => open("sources", e.detail === 0, sources ?? undefined);
  opener?.addEventListener("click", onTitles);
  sources?.addEventListener("click", onSources);
  document.addEventListener("visibilitychange", retire);
  // A background refresh can rename this profile or update its library while
  // the user is choosing an episode. A deliberate switch always ends this panel.
  const onProfile = (event: Event) =>
    event instanceof CustomEvent && event.detail?.fromSync === true ? checkOwner() : retire();
  window.addEventListener("vortx:addons-changed", checkOwner);
  window.addEventListener("vortx:profile-changed", onProfile);
  return {
    open, key, dismiss, back, gamepad, panel: () => pane,
    dispose() {
      offOwner();
      window.removeEventListener("storage", storage);
      retire();
      sources?.removeEventListener("click", onSources);
      opener?.removeEventListener("click", onTitles);
      document.removeEventListener("visibilitychange", retire);
      window.removeEventListener("vortx:addons-changed", checkOwner);
      window.removeEventListener("vortx:profile-changed", onProfile);
    },
  };
}
