import { browseCatalog, browseIndex, episodePreview, rating, relatedTitles, sourceLines,
  type BrowseSource, type PlayerBrowse, type SeasonExtras } from "./playerBrowse";
import { EPISODES_PER_PAGE, episodePage, guardEpisodeScroll, mountEpisodeTools, type EpisodeNavigation } from "./episodeNavigation";
import { episodeHasAired } from "./series";
import { getSettings } from "./settings";
import { onSessionAuthority } from "./vault";
import { viewerStorageChanged } from "./viewerLocal";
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
  if (!url || !/^https?:\/\//i.test(url)) return;
  const img = element("img", "pb-image");
  img.alt = "";
  img.loading = focused ? "eager" : "lazy";
  img.referrerPolicy = "no-referrer";
  img.src = url;
  box.append(img);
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
  const [name, ...lines] = sourceLines([stream.name, stream.title, stream.description, stream.behaviorHints?.filename]);
  node.append(element("strong", "", name || "Source"), labels);
  const reason = row.explain?.();
  if (reason) node.append(element("span", "source-guidance", reason));
  for (const line of lines) node.append(element("span", "pb-line", line));
  return node;
}

type Mode = "titles" | "sources";
type Controls = { allowed: () => boolean; address?: string; seconds: () => number; show: () => void };

export function mountPlayerBrowser(host: HTMLElement, model: PlayerBrowse, controls: Controls) {
  const opener = host.querySelector<HTMLButtonElement>("#pl-browse");
  const sources = host.querySelector<HTMLButtonElement>("#pl-sources");
  let pane: HTMLElement | null = null;
  let cancel: AbortController | undefined;
  let invoker: HTMLButtonElement | null = null;
  let rows: HTMLElement[][] = [];
  let stepEpisodes: ((card: HTMLElement, delta: number) => boolean) | undefined;
  let target: HTMLButtonElement | null = null;
  let preview: ((reveal: boolean) => void) | undefined;
  const remembered = new Map<HTMLElement[], HTMLElement>();
  const hidden = new Set<HTMLElement>();
  const dismiss = (restore = true) => {
    if (!pane) return false;
    cancel?.abort();
    pane.remove();
    pane = null;
    preview = undefined;
    target = null;
    rows = [];
    stepEpisodes = undefined;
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
  const retire = () => { dismiss(false); };
  const permitted = () => host.isConnected && !document.hidden && controls.allowed() && model.current();

  function open(mode: Mode, remote = false) {
    if (pane || !permitted()) return false;
    invoker = mode === "sources" ? sources : opener;
    const shell = pane = element("div", "pb-overlay pb-" + mode);
    const panel = element("div", "pb-panel");
    const heading = mode === "sources" ? "Choose a source" : model.item.name;
    const close = button("pb-close", "×");
    close.setAttribute("aria-label", "Return to player");
    const bar = element("div", "pb-header");
    bar.append(element("h2", "", heading), close);
    const message = element("div", "pb-status");
    message.setAttribute("role", "status");
    panel.append(bar, message);
    shell.setAttribute("role", "dialog");
    shell.setAttribute("aria-modal", "true");
    shell.setAttribute("aria-label", heading);
    shell.append(panel);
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
    const focus = (card?: HTMLElement) => {
      if (!card) return;
      card.focus({ preventScroll: true });
      card.scrollIntoView({ block: "nearest", inline: "nearest" });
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
          " · " + count + (count === 1 ? " add-on" : " add-ons") + (only ? " · Estimated from reported formats" : "") :
          only ? "No likely compatible sources match. Show all formats to see other choices." :
            "No other sources are available with the current filters.";
        const more = button("pb-more", "More sources");
        let addon = "", index = 0;
        function append() {
          const first = items.length;
          const end = Math.min(index + 32, list.length);
          for (; index < end; index++) {
            const entry = list[index];
            const label = sourceLines([entry.addon])[0] || "Add-on";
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

    const catalog = browseCatalog(model, signal);
    const { episodes, seasons, anchor } = browseIndex(model.episodes(), model.episode);
    if (episodes.length) {
      const searchRow: HTMLElement[] = [], rangeRow: HTMLElement[] = [];
      const nav: EpisodeNavigation = { query: "", page: Math.floor(anchor / EPISODES_PER_PAGE), order: "episode" };
      let home = anchor, season = episodes[anchor].season!;
      const toolsRoot = element("div", "episode-nav");
      if (episodes.length > 1) {
        panel.append(toolsRoot);
        rows.push(searchRow, rangeRow);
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
      const tools = episodes.length > 1 ? mountEpisodeTools(toolsRoot, nav, false, current, change => {
        if (!nav.query.trim()) {
          if (change === "page") {
            home = nav.page * EPISODES_PER_PAGE;
            season = episodes[home].season!;
          } else nav.page = Math.floor(home / EPISODES_PER_PAGE);
        }
        drawPage(nav.query.trim() ? 0 : home % EPISODES_PER_PAGE);
      }, () => buttons[0]) : null;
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
        const draw = (show: boolean) => {
          box.replaceChildren();
          box.classList.toggle("pb-concealed", !show);
          if (show) {
            const extra = cache.get(ep.season!);
            image(box, ep.thumbnail || extra?.images.get(ep.episode!), card === target);
            const score = rating(ep.rating) || extra?.ratings.get(ep.episode!);
            if (score) box.append(element("span", "pb-score", "★ " + score));
          }
          const name = show && (ep.title || ep.name);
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
          if (!nav.query.trim() && season !== ep.season) {
            home = episodes.indexOf(ep);
            season = ep.season!;
            tools?.label(season);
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
      function drawPage(index: number, focusNow = false) {
        reveal(null);
        render.clear();
        remembered.delete(buttons);
        buttons.length = 0;
        rail.replaceChildren();
        const page = episodePage(episodes, season, nav, readable, true);
        if (tools) {
          tools.paint(page, season);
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
        const card = buttons[index] ?? buttons[0];
        if (card) {
          remembered.set(buttons, card);
          rail.scrollLeft = card.offsetLeft - buttons[0].offsetLeft;
          if (focusNow) {
            stepping = !seating;
            focus(card);
            stepping = false;
          }
        }
        stepEpisodes = (from, delta) => {
          const next = page.page + delta;
          if (!buttons.includes(from as HTMLButtonElement) || !current() || next < 0 || next >= page.pages) return false;
          nav.page = next;
          drawPage(delta < 0 ? EPISODES_PER_PAGE - 1 : 0, true);
          return true;
        };
      }
      const jump = (i: number, focusNow: boolean) => {
        home = i;
        season = episodes[i].season!;
        nav.query = "";
        nav.page = Math.floor(i / EPISODES_PER_PAGE);
        drawPage(i % EPISODES_PER_PAGE, focusNow);
        rail.scrollIntoView({ block: "nearest" });
        schedule(season);
      };
      // Seating the remote on Next is automatic and must leave its artwork covered.
      jump(anchor, true);
      seating = false;
      if (seasons.length > 1) {
        const list = row("Seasons");
        const art = new Map<number, HTMLElement>();
        for (const season of seasons) {
          const card = button("pb-card");
          const box = element("span", "pb-art");
          art.set(season, box);
          image(box, model.item.poster);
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
        void catalog.posters().then(posters => {
          if (!current()) return;
          for (const [season, url] of posters) {
            const box = art.get(season);
            if (box) { box.replaceChildren(); image(box, url); }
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
        image(box, item.poster);
        const seen = active && catalog.guide?.completed?.has(item.id);
        card.append(box, element("strong", "", seen ? "✓ " + item.name : item.name));
        if (active === item.id) card.setAttribute("aria-current", "true");
        card.onclick = async () => {
          if (resolving || !current() || !shelf.rail.contains(card)) return;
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
        const actions: HTMLButtonElement[] = [], undoRow: HTMLButtonElement[] = [];
        rows.push(actions, undoRow);
        let undo: string | undefined;
        const feedback = element("div", "pick-head");
        const note = element("span", "");
        note.setAttribute("role", "status");
        feedback.append(note);
        shelf.section.append(feedback);
        function draw() {
          if (!current()) return;
          const wasInside = shelf.section.contains(document.activeElement);
          const list = viewer?.read();
          remembered.delete(shelf.buttons);
          remembered.delete(actions);
          remembered.delete(undoRow);
          shelf.buttons.length = actions.length = undoRow.length = 0;
          shelf.rail.textContent = "";
          feedback.querySelector("button")?.remove();
          note.textContent = "";
          if (!list) { shelf.section.hidden = true; if (wasInside) focus(close); return; }
          for (const item of items) {
            if (list.has(item)) continue;
            const pair = element("div", "pb-pick");
            const hide = button("board-unhide", "Not interested");
            const key = list.keyOf(item);
            hide.setAttribute("data-dismiss-pick", key);
            hide.setAttribute("aria-label", "Not interested in " + list.label(item));
            hide.onclick = () => {
              if (!current() || !shelf.rail.contains(hide)) return;
              undo = key;
              if (!list.hide(item)) { undo = undefined; draw(); note.textContent = list.failure; }
            };
            pair.append(movieCard(item), hide);
            actions.push(hide);
            shelf.rail.append(pair);
          }
          const last = list.entries.find(row => row.key === undo);
          if (last) {
            note.textContent = "Hidden from recommendations.";
            const restore = button("board-unhide", "Undo");
            restore.setAttribute("data-undo-pick", "");
            restore.setAttribute("aria-label", "Undo hiding " + last.label);
            restore.onclick = () => {
              if (!current() || !feedback.contains(restore)) return;
              if (list.undo(last.key)) focus(actions.find(b => b.dataset.dismissPick === last.key) ?? close);
              else { draw(); note.textContent = list.failure; }
            };
            undoRow.push(restore);
            feedback.append(restore);
          } else undo = undefined;
          shelf.section.hidden = !actions.length && !last;
          if (wasInside) focus(undoRow[0] ?? actions[0] ?? close);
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
      if (remote && rows[0] === shelf.buttons && document.activeElement === close) focus(start);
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
      const label = immediate.name + (model.releaseOrder ? " · Release order" : " · Story order");
      const total = immediate.completed?.size;
      movies(label + (total === undefined ? "" : " · " + total + " watched"), immediate.parts, immediate.active);
    }
    const collection = movie && !immediate && catalog.group().then(group => {
      if (!group || !current()) return;
      const prior = panel.querySelector(".pb-rail");
      const buttons = movies(group.name, group.parts, group.active);
      if (prior) {
        panel.insertBefore(buttons[0].closest(".pb-rail")!, prior);
        rows.unshift(rows.pop()!);
      }
    });
    void Promise.allSettled([related, collection]).then(() => {
      if (current() && !rows.some(row => row.length)) message.textContent = movie ? "No related titles found." : "No episodes or related titles found.";
    });
    return true;
  }

  function move(direction: string) {
    if (!pane) return false;
    const close = pane.querySelector<HTMLButtonElement>(".pb-close")!;
    const selected = document.activeElement as HTMLElement;
    const available = rows.filter(row => row.length);
    const r = available.findIndex(row => row.includes(selected));
    const col = available[r]?.indexOf(selected) ?? -1;
    const sources = pane.classList.contains("pb-sources");
    const horizontal = direction === "Left" || direction === "Right";
    const delta = direction === "Right" || direction === "Down" ? 1 : -1;
    if (r >= 0) remembered.set(available[r], selected);
    const row = available[r < 0 ? 0 : r + delta];
    let next: HTMLElement | undefined;
    // Keep Left and Right for the caret. Reach Clear with Up, or Down when there is no result.
    if (r >= 0 && selected.classList.contains("episode-query") &&
        (direction === "Up" || direction === "Down" && !pane.querySelector(".pb-episode"))) next = available[r][1];
    else if (r < 0 && delta > 0 && row) next = remembered.get(row) || row[0];
    else if (r >= 0 && (horizontal || sources)) {
      next = available[r][col + delta];
      if (!next && horizontal && stepEpisodes?.(selected, delta)) return true;
    }
    else if (r >= 0 && row && selected.closest(".pb-pick") && row[col]?.closest(".pb-pick")) next = row[col];
    else if (r >= 0 && row) next = remembered.get(row) || row[0];
    if (next) {
      next.focus({ preventScroll: true });
      next.scrollIntoView({ block: "nearest", inline: "nearest" });
    } else if (direction === "Up" && (selected?.classList.contains("episode-query") ||
        selected?.classList.contains("episode-clear"))) close.focus();
    else if (direction === "Up") dismiss();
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
      if (!event.repeat) dismiss();
      return true;
    }
    if (/^Arrow(Up|Down|Left|Right)$/.test(event.key)) return move(event.key.slice(5));
    if (event.key === "Tab") {
      const all = Array.from(pane.querySelectorAll<HTMLElement>("button, input")).filter(node => !node.closest("[hidden]"));
      const current = all.indexOf(document.activeElement as HTMLElement);
      all[(current + (event.shiftKey ? -1 : 1) + all.length) % all.length]?.focus();
      return true;
    }
    if (["Select", "Enter", " "].includes(event.key)) {
      if (!event.repeat && document.activeElement instanceof HTMLButtonElement && pane.contains(document.activeElement)) {
        document.activeElement.click();
      }
      return true;
    }
    return false;
  }
  const gamepad = ({ action, repeat }: Pick<ControllerInputEvent, "action" | "repeat">) => {
    if (!pane) return false;
    if (action.startsWith("move")) return move(action.slice(4));
    if (!repeat && action === "select" && document.activeElement instanceof HTMLButtonElement &&
        pane.contains(document.activeElement)) document.activeElement.click();
    return true;
  };
  const checkOwner = () => { if (pane && !permitted()) retire(); };
  const offOwner = onSessionAuthority(checkOwner);
  const storage = (event: StorageEvent) => {
    // The episode drawer caches the spoiler decision for every mounted card.
    if (pane && (!event.key || event.key.startsWith("vortx.history.") || event.key.startsWith("vortx.web.cw.removed."))) {
      retire();
      return;
    }
    if (event.key === "vortx.session.v1" || viewerStorageChanged(event)) checkOwner();
  };
  window.addEventListener("storage", storage);
  const onTitles = (e: MouseEvent) => open("titles", e.detail === 0);
  const onSources = (e: MouseEvent) => open("sources", e.detail === 0);
  opener?.addEventListener("click", onTitles);
  sources?.addEventListener("click", onSources);
  document.addEventListener("visibilitychange", retire);
  window.addEventListener("vortx:addons-changed", retire);
  window.addEventListener("vortx:profile-changed", retire);
  return {
    open, key, dismiss, gamepad, panel: () => pane,
    dispose() {
      offOwner();
      window.removeEventListener("storage", storage);
      retire();
      sources?.removeEventListener("click", onSources);
      opener?.removeEventListener("click", onTitles);
      document.removeEventListener("visibilitychange", retire);
      window.removeEventListener("vortx:addons-changed", retire);
      window.removeEventListener("vortx:profile-changed", retire);
    },
  };
}
