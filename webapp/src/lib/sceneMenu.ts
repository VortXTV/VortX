import { canonicalJSONHashSync } from "./nativeProfileEvents";
import { onProfilesChange } from "./profiles";
import { onSessionAuthority } from "./vault";
import { viewerLocal, viewerStorageChanged } from "./viewerLocal";

export type SceneKind = "warn" | "mute" | "skip";
export type SceneRange = { startMs: number; endMs: number; kind: SceneKind };
export type ScenePlan = { enabled: boolean; ranges: SceneRange[]; words: string[] };
export type SceneIdentity = readonly (string | number | null)[];
const names = { warn: "Warn", mute: "Mute", skip: "Skip" };
const empty = (): ScenePlan => ({ enabled: true, ranges: [], words: [] });
const validWord = /^[\p{L}\p{M}\p{N}_]+(?:['’-][\p{L}\p{M}\p{N}_]+)*$/u;
const hasWord = (word: unknown) => typeof word === "string" && word.length <= 64 && validWord.test(word);
const maxDuration = 604800000;
function valid(plan: ScenePlan, duration: number): boolean {
  return !!plan && typeof plan.enabled === "boolean" && Array.isArray(plan.words) && plan.words.length <= 64 &&
    plan.words.every(hasWord) && Array.isArray(plan.ranges) && plan.ranges.length <= 100 &&
    plan.ranges.every((r, i, rows) => r && ["warn", "mute", "skip"].includes(r.kind) &&
      Number.isSafeInteger(r.startMs) && Number.isSafeInteger(r.endMs) &&
      r.startMs >= (i ? rows[i - 1].endMs : 0) && r.endMs <= duration && r.endMs - r.startMs >= 1000);
}

// Use integer milliseconds in the editor, storage and the desktop transport.
function parse(value: string) {
  const text = value.trim();
  if (!/^\d{1,6}(?::[0-5]\d){0,2}(?:\.\d{1,3})?$/.test(text)) return NaN;
  return Math.round(text.split(":").reduce((seconds, field) => 60 * seconds + Number(field), 0) * 1000);
}
function label(ms: number) {
  return Math.floor(ms / 60000) + ":" + String(Math.floor(ms / 1000) % 60).padStart(2, "0") +
    (ms % 1000 ? "." + String(ms % 1000).padStart(3, "0") : "");
}

type Driver = {
  captions: boolean;
  current(): boolean;
  now(): number | Promise<number | undefined> | undefined;
  changed(plan: ScenePlan, duration: number): void;
};

/** One menu for local video and the native overlay. A file key contains no title,
 *  account name, URL or progress. Visiting or playing alone never writes a key. */
export function sceneMenu(menu: HTMLElement, identity: SceneIdentity, driver: Driver) {
  const viewer = viewerLocal("scene-care");
  if (!viewer) return;
  const root = document.createElement("div");
  root.hidden = true;
  const button = (key: string, text: string, attrs = "") =>
    `<button type="button" role="menuitem" class="pl-menu-item" data-scene="${key}" ${attrs}>${text}</button>`;
  const input = (key: string, text: string, max: number) =>
    `<label class="pl-menu-item">${text}<input type="text" data-scene="${key}" aria-label="${text}" maxlength="${max}"
       spellcheck="false" autocomplete="off" autocapitalize="off" autocorrect="off"
       style="width:55%;min-width:0;min-height:2.75rem;color:inherit;background:transparent;border:1px solid currentColor;border-radius:.4rem;padding:.4rem;font:inherit"></label>`;
  root.innerHTML = button("tools", "Personal scenes", 'aria-expanded="false" aria-controls="pl-scenes"') +
    `<div id="pl-scenes" role="group" aria-label="Personal scenes" hidden>
      <div class="pl-menu-empty">Only the ranges you choose, for this file and profile on this device. Timing can vary. No scenes are detected automatically.</div>
      ${button("toggle", "Turn off personal scenes")}
      <div data-scene="list"></div>
      ${button("undo", "Undo last change", "hidden")}
      <div class="pl-menu-empty" data-scene="hint"></div>
      ${input("start", "Start", 18)}${button("start-now", "Use current time for start")}
      ${input("end", "End", 18)}${button("end-now", "Use current time for end")}
      ${button("warn", "Warn")}${button("mute", "Mute")}${button("skip", "Skip")}
      ${button("cancel", "Cancel edit", "hidden")}
      <div class="pl-menu-empty">A seek into a range lets you watch it. Skip yields to repeat, other skip controls and protected scenes.</div>
      ${driver.captions ? `<div class="pl-menu-empty">Mask whole words in writable text captions. Separate words with commas. Image captions and some tracks cannot change. Your list stays on this device.</div>
        ${input("words", "Words to mask", 4096)}${button("apply", "Apply word list")}${button("clear", "Clear word list")}` :
        '<div class="pl-menu-empty">Caption masking requires browser text captions.</div>'}
      <div class="pl-menu-empty" data-scene="status" role="status" aria-live="polite"></div>
    </div>`;
  menu.insertBefore(root, menu.querySelector("#pl-menu-choices"));
  const get = (key: string) => root.querySelector<HTMLElement>(`[data-scene="${key}"]`)!;
  const body = root.querySelector<HTMLElement>("#pl-scenes")!;
  const start = get("start") as HTMLInputElement, end = get("end") as HTMLInputElement;
  const words = get("words") as HTMLInputElement | null, tools = get("tools");
  let files: Record<string, ScenePlan> = {}, digest = "";
  let duration = 0, key = "", raw: string | null = null, disposed = false, busy = false, version = 0;
  let plan = empty(), undo: ScenePlan | undefined, editing: number | undefined;
  const note = (message: string) => { get("status").textContent = message; };
  const current = () => !disposed && menu.isConnected && viewer.current() && driver.current();
  const canEdit = () => !!key && !root.hidden && !menu.hidden && !document.hidden && current();
  const cancel = () => {
    editing = undefined;
    start.value = end.value = "";
    get("cancel").hidden = true;
    get("hint").textContent = "Add a range of at least one second. Enter seconds or minutes:seconds, then choose an action.";
  };
  function render() {
    cancel();
    const count = plan.ranges.length;
    const active = !!(count || plan.words.length);
    tools.textContent = "Personal scenes" + (active ? plan.enabled ? " · On" : " · Off" : "");
    get("toggle").hidden = !active;
    get("toggle").textContent = plan.enabled ? "Turn off personal scenes" : "Turn on personal scenes";
    get("undo").hidden = !undo;
    if (words) words.value = plan.words.join(", ");
    get("list").innerHTML = plan.ranges.map(({ startMs, endMs, kind }, index) => {
      const text = names[kind] + " · " + label(startMs) + " – " + label(endMs);
      return button("edit-" + index, "Edit " + text) + button("remove-" + index, "Remove " + text);
    }).join("");
  }
  function reset() {
    version++;
    files = {};
    raw = null;
    key = "";
    duration = 0;
    plan = empty();
    undo = undefined;
    root.hidden = body.hidden = true;
    tools.setAttribute("aria-expanded", "false");
    render();
    note("");
  }
  function load(ms: number, force = false) {
    if (disposed || !Number.isSafeInteger(ms) || ms <= 0 || ms > maxDuration || !current()) return false;
    if (!force && key && ms === duration) return true;
    reset();
    try {
      const slot = viewer!.key;
      digest = canonicalJSONHashSync([slot, identity, ms], "scene-file-v1");
      const value = localStorage.getItem(slot);
      if (value && value.length > 524288) return false;
      files = value === null ? {} : JSON.parse(value);
      if (!files || typeof files !== "object" || Array.isArray(files) ||
          Object.keys(files).some(key => !/^[a-f0-9]{64}$/.test(key))) return false;
      const saved = Object.prototype.hasOwnProperty.call(files, digest) ? files[digest] : empty();
      if (!valid(saved, ms) || (!driver.captions && saved.words.length) || !current()) return false;
      duration = ms;
      raw = value;
      key = slot;
      plan = saved;
    } catch { return false; }
    render();
    root.hidden = false;
    driver.changed(plan, duration);
    return true;
  }
  function save(next: ScenePlan, message: string, reverting = false) {
    if (!canEdit()) return;
    if (!valid(next, duration)) return note("Use up to 100 non-overlapping ranges and 64 words of up to 64 characters.");
    const changed = { ...files };
    if (next.ranges.length || next.words.length) changed[digest] = next;
    else delete changed[digest];
    const text = Object.keys(changed).length ? JSON.stringify(changed) : null;
    if (text && text.length > 524288) return note("Scene storage is full. Remove a saved range first.");
    try {
      if (localStorage.getItem(key) !== raw || !canEdit()) return note("Scenes changed elsewhere. Reopen the player to edit.");
      if (text === null) localStorage.removeItem(key);
      else localStorage.setItem(key, text);
      if (localStorage.getItem(key) !== text || !canEdit()) throw Error();
    } catch { return note("Could not save on this device. Check storage and try again."); }
    version++;
    undo = reverting ? undefined : plan;
    files = changed;
    raw = text;
    plan = next;
    render();
    note(message + (!plan.enabled ? " Personal scenes are off." : ""));
    if (document.activeElement?.closest("[hidden]") || !root.contains(document.activeElement)) {
      (undo ? get("undo") : tools).focus();
    }
    driver.changed(plan, duration);
  }
  const edited = () => { version++; };
  async function click(event: Event) {
    const target = (event.target as HTMLElement).closest<HTMLButtonElement>("button[data-scene]");
    if (!target || !root.contains(target) || target.closest("[hidden]") || !canEdit()) return;
    const action = target.dataset.scene!;
    note("");
    if (target === tools) {
      version++;
      body.hidden = !body.hidden;
      tools.setAttribute("aria-expanded", String(!body.hidden));
    } else if (action === "toggle") save({ ...plan, enabled: !plan.enabled }, plan.enabled ? "Personal scenes off." : "Personal scenes on.");
    else if (action === "undo" && undo) save(undo, "Change undone.", true);
    else if (action === "cancel") { edited(); cancel(); start.focus(); }
    else if (action === "start-now" || action === "end-now") {
      if (busy) return;
      const token = ++version;
      busy = true;
      try {
        const position = await driver.now();
        if (token !== version || !canEdit() || body.hidden) return;
        if (position === undefined || !Number.isSafeInteger(position) || position < 0 || position >= duration) {
          return note("Current position unavailable. Enter a time instead.");
        }
        const field = action === "start-now" ? start : end;
        field.value = label(position);
        note((field === start ? "Start " : "End ") + field.value);
      } finally { busy = false; }
    } else if (words && (action === "apply" || action === "clear")) {
      const list = action === "clear" ? [] : [...new Set(words.value.split(",").map(s => s.trim().normalize().toLowerCase()))];
      if (!list.every(hasWord)) return note("Enter individual words separated by commas.");
      save({ ...plan, words: list }, list.length ? "Word list saved." : "Word list cleared.");
    } else if (action.startsWith("edit-") || action.startsWith("remove-")) {
      const index = Number(action.split("-")[1]), row = plan.ranges[index];
      if (!row) return;
      if (action.startsWith("remove-")) return save({ ...plan, ranges: plan.ranges.filter(r => r !== row) }, "Range removed.");
      edited();
      editing = index;
      start.value = label(row.startMs);
      end.value = label(row.endMs);
      get("cancel").hidden = false;
      get("hint").textContent = "Editing " + names[row.kind] + ". Choose an action to save.";
      start.focus();
    } else if (action === "mute" || action === "skip" || action === "warn") {
      const startMs = parse(start.value), endMs = parse(end.value);
      if (!Number.isSafeInteger(startMs) || !Number.isSafeInteger(endMs) || endMs > duration || endMs - startMs < 1000) {
        return note("Choose a valid start and end at least one second apart within this file.");
      }
      const ranges = plan.ranges.filter((_, index) => index !== editing);
      if (ranges.some(r => r.startMs < endMs && startMs < r.endMs)) return note("This range overlaps another scene.");
      ranges.push({ startMs, endMs, kind: action });
      save({ ...plan, ranges: ranges.sort((a, b) => a.startMs - b.startMs) }, names[action] + " saved.");
    }
  }
  function revalidate() { if (!viewer!.current()) dispose(); }
  function storage(event: StorageEvent) {
    if (viewerStorageChanged(event)) dispose();
    else if (event.key === key && !load(duration, true)) dispose();
  }
  function dispose() {
    if (disposed) return;
    disposed = true;
    reset();
    root.removeEventListener("click", click);
    root.removeEventListener("input", edited);
    root.remove();
    offSession();
    offProfile();
    window.removeEventListener("storage", storage);
    window.removeEventListener("vortx:profile-changed", dispose);
    window.removeEventListener("vortx:library-changed", revalidate);
    window.removeEventListener("vortx:addons-changed", revalidate);
    window.removeEventListener("pagehide", dispose);
    driver.changed(plan, 0);
  }
  const offSession = onSessionAuthority(dispose);
  const offProfile = onProfilesChange(revalidate);
  window.addEventListener("storage", storage);
  window.addEventListener("vortx:profile-changed", dispose);
  window.addEventListener("vortx:library-changed", revalidate);
  window.addEventListener("vortx:addons-changed", revalidate);
  window.addEventListener("pagehide", dispose);
  root.addEventListener("click", click);
  root.addEventListener("input", edited);
  return { load, dispose, current, note, hide() { if (!disposed) reset(); } };
}
