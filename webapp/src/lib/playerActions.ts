// Device-only presentation. A layout contains stable action names, never media, track or profile data.
const names = {
  sources: "Sources", subtitles: "Subtitles", frame: "Save frame", cast: "Cast", pip: "Picture in picture",
  info: "Playback info", quality: "Quality", audio: "Audio", speed: "Speed", aspect: "Aspect ratio", sleep: "Sleep timer",
};
type Action = keyof typeof names;
export type Shortcut = "info" | "quality" | "audio" | "speed" | "aspect" | "sleep";
type Layout = { bar: Action[]; more: Action[] };
const web: Layout = { bar: ["sources", "subtitles", "frame", "cast", "pip"], more: ["info", "quality", "audio", "speed", "aspect", "sleep"] };
const desktop: Layout = { bar: ["sources", "info"], more: [] };
const storageKey = (native: boolean) => native ? "vortx.web.player.native-actions.v1" : "vortx.web.player.actions.v1";

function load(native: boolean): Layout {
  const defaults = native ? desktop : web;
  try {
    const raw = localStorage.getItem(storageKey(native));
    if (!raw || raw.length > 4096) return defaults;
    const parsed = JSON.parse(raw);
    if (!Array.isArray(parsed?.bar) || !Array.isArray(parsed.more)) return defaults;
    const remaining = new Set([...defaults.bar, ...defaults.more]);
    const bar: Action[] = parsed.bar.filter((key: Action) => remaining.delete(key));
    const more: Action[] = parsed.more.filter((key: Action) => remaining.delete(key));
    // An older layout has no opinion about a new control. Use its stock location.
    return { bar: bar.concat(defaults.bar.filter(key => remaining.has(key))),
      more: more.concat(defaults.more.filter(key => remaining.has(key))) };
  } catch { return defaults; }
}

function editorFor(panel: HTMLElement, native: boolean, exit: () => void, available: (key: Action) => boolean,
  apply: (layout: Layout) => void, current: () => boolean) {
  let layout: Layout;
  const find = (op: string, key?: Action) => panel.querySelector<HTMLButtonElement>(
    `[data-organize="${op}"]` + (key ? `[data-control="${key}"]` : ""));
  const button = (op: string, text: string, key?: Action, disabled = false) =>
    `<button type="button" class="chip" data-organize="${op}"` +
    (key ? ` data-control="${key}" aria-label="${text} · ${names[key]}"` : "") +
    (disabled ? " disabled" : "") + `>${text}</button>`;
  const render = () => {
    const shown = layout.bar.filter(available);
    const more = layout.more.filter(available);
    const row = (key: Action, actions: string) =>
      `<div class="pa-row" role="group" aria-label="${names[key]}"><strong>${names[key]}</strong><div>${actions}</div></div>`;
    panel.innerHTML = `<div class="pa-row"><strong>Player controls</strong><div>${button("done", "Done")}${button("reset", "Reset")}</div></div>
      <p>Only supported actions appear during playback. Changes save on this device.</p>
      <div class="pa-preview" data-bar-preview>Play · ${shown.map(key => names[key] + " · ").join("")}More</div>
      <p role="status"></p><h3>On the player</h3>
      ${shown.map((key, i) => row(key, button("hide", "Move to More", key) +
        button("up", "Up", key, i === 0) + button("down", "Down", key, i === shown.length - 1))).join("") ||
        "<p>Playback controls and More stay on the player.</p>"}
      ${more.length ? "<h3>In More</h3>" + more.map(key => row(key, button("show", "Show on bar", key))).join("") : ""}`;
  };
  const open = () => {
    layout = load(native);
    panel.hidden = false;
    render();
    find("done")?.focus();
  };
  panel.addEventListener("click", event => {
    const control = (event.target as HTMLElement).closest<HTMLButtonElement>("[data-organize]");
    if (panel.hidden || !panel.isConnected || !control || !panel.contains(control) || control.disabled) return;
    const op = control.dataset.organize!;
    if (op === "done") return exit();
    if (!current()) {
      panel.querySelector('[role="status"]')!.textContent = "Reopen player controls for the current profile.";
      return;
    }
    const key = control.dataset.control as Action;
    const bar = [...layout.bar];
    const more = [...layout.more];
    const shown = bar.filter(available);
    const at = shown.indexOf(key);
    if (op === "show" && more.includes(key) && available(key)) {
      more.splice(more.indexOf(key), 1);
      bar.push(key);
    } else if (op === "hide" && at >= 0) {
      bar.splice(bar.indexOf(key), 1);
      more.push(key);
    } else if ((op === "up" || op === "down") && at >= 0) {
      const other = shown[at + (op === "up" ? -1 : 1)];
      if (!other) return;
      const a = bar.indexOf(key), b = bar.indexOf(other);
      [bar[a], bar[b]] = [bar[b], bar[a]];
    } else if (op !== "reset") return;
    try {
      const storage = storageKey(native);
      const value = op === "reset" ? null : JSON.stringify({ bar, more });
      if (value === null) localStorage.removeItem(storage);
      else localStorage.setItem(storage, value);
      if (localStorage.getItem(storage) !== value) throw Error();
    } catch {
      panel.querySelector('[role="status"]')!.textContent = "Could not save player controls on this device.";
      return;
    }
    layout = op === "reset" ? (native ? desktop : web) : { bar, more };
    apply(layout);
    render();
    const next = find(op === "show" ? "hide" : op === "hide" ? "show" : op, key);
    (next?.disabled ? find("hide", key) : next)?.focus();
    panel.querySelector('[role="status"]')!.textContent = op === "reset" ? "Default controls restored." :
      op === "hide" ? names[key] + " moved to More." : names[key] + " · Position " + (layout.bar.filter(available).indexOf(key) + 1);
  });
  const key = (event: KeyboardEvent) => {
    if (panel.hidden || event.altKey || event.ctrlKey || event.metaKey || event.isComposing) return false;
    const active = document.activeElement as HTMLButtonElement;
    if (["Escape", "GoBack", "Backspace"].includes(event.key)) {
      if (!event.repeat) exit();
    } else if (["Select", "Enter", " "].includes(event.key)) {
      if (!event.repeat && panel.contains(active)) active.click();
    } else if (event.key === "Tab") {
      const buttons = Array.from(panel.querySelectorAll<HTMLButtonElement>("button:not([disabled])"));
      buttons[(buttons.indexOf(active) + (event.shiftKey ? -1 : 1) + buttons.length) % buttons.length]?.focus();
    } else if (/^Arrow(Left|Right|Up|Down)$/.test(event.key)) {
      const rows = Array.from(panel.querySelectorAll<HTMLElement>(".pa-row"));
      const row = rows.findIndex(node => node.contains(active));
      if (row < 0) find("done")?.focus();
      else {
        const across = event.key === "ArrowLeft" || event.key === "ArrowRight";
        const offset = event.key === "ArrowLeft" || event.key === "ArrowUp" ? -1 : 1;
        const buttons = (i: number) => Array.from(rows[i]?.querySelectorAll<HTMLButtonElement>("button:not([disabled])") ?? []);
        const column = buttons(row).indexOf(active);
        if (across) buttons(row)[column + offset]?.focus();
        else (buttons(row + offset).find(b => b.dataset.organize === active.dataset.organize) ?? buttons(row + offset)[0])?.focus();
      }
    } else return false;
    return true;
  };
  return { open, key };
}

export function wirePlayerEditors(host: HTMLElement, desktopAvailable: boolean, canEdit: () => boolean) {
  const main = host.querySelector<HTMLButtonElement>('[data-action="player-controls"]');
  const panel = host.querySelector<HTMLElement>("[data-player-editor]");
  if (!main || !panel) return;
  const native = host.querySelector<HTMLButtonElement>('[data-action="native-player-controls"]');
  if (native) native.hidden = !desktopAvailable;
  let invoker = main;
  const close = () => {
    panel.hidden = true;
    invoker.setAttribute("aria-expanded", "false");
    invoker.focus();
  };
  for (const button of [main, native]) {
    if (!button || button.hidden) continue;
    button.disabled = !canEdit();
    button.addEventListener("click", () => {
      if (!panel.hidden && invoker === button) return close();
      if (button.disabled || !button.isConnected || !canEdit()) return;
      invoker.setAttribute("aria-expanded", "false");
      invoker = button;
      invoker.setAttribute("aria-expanded", "true");
      // Start a fresh editor for this mode so a desktop layout cannot overwrite a browser layout.
      const body = document.createElement("div");
      panel.textContent = "";
      panel.appendChild(body);
      panel.hidden = false;
      const editor = editorFor(body, button === native, close, () => true, () => {},
        () => !panel.closest("[hidden]") && !document.hidden && canEdit());
      body.addEventListener("keydown", event => {
        if (editor.key(event)) { event.preventDefault(); event.stopPropagation(); }
      });
      editor.open();
    });
  }
}

/** A panel owns Back before its focused control handles Enter or the page handles Escape. */
export function playerPanelBack(event: KeyboardEvent): boolean {
  if (event.altKey || event.ctrlKey || event.metaKey || event.shiftKey) return false;
  return event.code === "Escape" || ["Escape", "BrowserBack", "GoBack", "XF86Back", "Backspace"].includes(event.key) ||
    (["Enter", "Select", " "].includes(event.key) && event.target instanceof HTMLElement &&
      event.target.matches(".pl-back, .player-close"));
}

type BarOptions = {
  native: boolean;
  current: () => boolean;
  canEdit: () => boolean;
  close: () => void;
  eligible?: (key: Shortcut) => boolean;
  shortcut?: (key: Shortcut) => void;
};

/** Move the original nodes, including their feature checks and shortcut IDs. Menu shortcuts only
 *  open an existing section. They never perform media operations or create their own track lists. */
export function mountActionBar(host: HTMLElement, menu: HTMLElement, options: BarOptions) {
  const { native, current } = options;
  const bar = host.querySelector<HTMLElement>(native ? ".native-transport" : ".pl-bar")!;
  const more = bar.querySelector<HTMLButtonElement>("[data-player-more]")!;
  const edit = menu.querySelector<HTMLButtonElement>("[data-player-edit]")!;
  const secondary = menu.querySelector<HTMLElement>("[data-player-secondary]")!;
  const panel = document.createElement("section");
  panel.setAttribute("data-player-editor", "");
  panel.setAttribute("aria-label", "Player controls");
  panel.setAttribute("role", "dialog");
  panel.className = "pl-menu pa-editor";
  panel.hidden = true;
  host.appendChild(panel);

  const original = new Map<Action, { button: HTMLButtonElement; parent: HTMLElement; next: Element | null }>();
  const remember = (key: Action, selector: string) => {
    const button = host.querySelector<HTMLButtonElement>(selector);
    if (!button) return;
    const parent = button.parentNode as HTMLElement;
    const children = Array.from(parent.children);
    original.set(key, { button, parent, next: children[children.indexOf(button) + 1] ?? null });
  };
  remember("sources", "#pl-sources");
  if (native) remember("info", '[data-native-action="info"]');
  else {
    remember("subtitles", "#pl-subs-btn");
    remember("frame", "#pl-snap");
    remember("cast", "#pl-cast");
    remember("pip", "#pl-pip");
  }
  const available = (key: Action) => {
    const button = original.get(key)?.button;
    if (button) return !button.hidden && !button.disabled;
    return !native && web.more.includes(key) && !!options.eligible?.(key as Shortcut);
  };
  const quick = new Map<Shortcut, HTMLButtonElement>();
  const refresh = () => {
    for (const [key, button] of quick) {
      button.hidden = !available(key);
      if (button.hidden && document.activeElement === button) more.focus();
    }
  };
  let changed = false;
  const apply = (layout: Layout) => {
    for (const button of quick.values()) button.remove();
    quick.clear();
    const defaults = native ? desktop : web;
    const stock = layout.bar.join() === defaults.bar.join();
    bar.classList.toggle("pa-arranged", !stock);
    if (stock) {
      if (changed) {
        for (const { button, parent, next } of Array.from(original.values()).reverse()) {
          button.removeAttribute("role");
          parent.insertBefore(button, next);
        }
      }
      changed = false;
      return;
    }
    changed = true;
    for (const key of layout.bar) {
      let button = original.get(key)?.button;
      if (!button && !native && web.more.includes(key)) {
        const shortcut = key as Shortcut;
        button = document.createElement("button");
        button.type = "button";
        button.className = "pl-icon pa-quick";
        button.textContent = names[key];
        button.setAttribute("data-quick", key);
        button.setAttribute("aria-haspopup", key === "info" ? "dialog" : "menu");
        button.addEventListener("click", () => {
          if (current() && available(key) && bar.contains(button!)) options.shortcut?.(shortcut);
        });
        quick.set(shortcut, button);
      }
      if (button) {
        button.removeAttribute("role");
        bar.insertBefore(button, more);
      }
    }
    for (const key of layout.more) {
      const button = original.get(key)?.button;
      if (button) {
        button.setAttribute("role", "menuitem");
        secondary.appendChild(button);
      }
    }
    refresh();
  };
  const finish = () => {
    if (!current() || !options.canEdit()) return options.close();
    panel.hidden = true;
    menu.hidden = false;
    edit.focus();
  };
  const editor = editorFor(panel, native, finish, available, apply, () => current() && options.canEdit());
  edit.disabled = !options.canEdit();
  if (edit.disabled) edit.textContent = "Control editing unavailable for this profile";
  edit.addEventListener("click", () => {
    if (!current() || menu.hidden || edit.disabled || !options.canEdit()) return;
    menu.hidden = true;
    editor.open();
  });
  // Close before the original click handler checks whether the picture is clear for the action.
  secondary.addEventListener("click", event => {
    if (!current()) { event.stopImmediatePropagation(); return; }
    const button = (event.target as HTMLElement).closest("button");
    // A child panel needs to see its real launcher before the menu disappears.
    if (button?.matches('#pl-subs-btn, #pl-sources[aria-haspopup="dialog"], [data-native-action="info"]')) return;
    if (!menu.hidden && button) {
      options.close();
      more.focus();
    }
  }, true);
  apply(load(native));
  return {
    panel, more, refresh,
    dismissEditor() {
      if (panel.hidden) return false;
      finish();
      return true;
    },
    key: editor.key,
  };
}
