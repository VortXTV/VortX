import { escapeHtml } from "./dom";
import type { ControllerInputEvent } from "./gamepad";
import type { SeasonReview, SeasonSubtitles } from "./seasonSubtitles";

const handlers = new WeakMap<Element, (event: ControllerInputEvent) => boolean>();

/** Only our own focused modal can take input from the global controller dispatcher. */
export function seasonFilesGamepad() {
  const panel = document.activeElement?.closest("dialog[open]");
  return panel?.isConnected ? handlers.get(panel) : undefined;
}

type Options = {
  current(): boolean;
  changed?(episodes: readonly number[]): void;
  closed(restore: boolean): void;
  playback?: { episode: number; active(): boolean; toggle(): void };
};

const button = (id: string, text: string, detail = "", disabled = false) =>
  '<button type="button" data-season-file="' + id + '"' + (disabled ? " disabled" : "") + '><bdi>' + escapeHtml(text) +
  "</bdi>" + (detail ? "<span>" + escapeHtml(detail) + "</span>" : "") + "</button>";

/** The picker and its transient labels belong to one open review. A redraw of the
 *  underlying title or track list cannot submit a choice on the viewer's behalf. */
export function openSeasonFiles(host: HTMLElement, scope: SeasonSubtitles, options: Options) {
  if (!scope.current() || !options.current() || document.hidden) return;
  const panel = document.createElement("dialog");
  panel.className = "season-files";
  panel.setAttribute("aria-modal", "true");
  panel.setAttribute("aria-labelledby", "season-files-title");
  panel.innerHTML = '<header><h2 id="season-files-title">Season ' + scope.season + ' subtitles</h2>' +
    button("close", "Close") + '</header><p role="status" aria-live="polite"></p><div data-season-body></div>' +
    '<input type="file" hidden multiple accept=".srt,.vtt,.ass,.ssa">' +
    '<input type="file" hidden multiple webkitdirectory>';
  const [files, folder] = panel.querySelectorAll<HTMLInputElement>("input");
  const body = panel.querySelector<HTMLElement>("[data-season-body]")!;
  const status = panel.querySelector<HTMLElement>('[role="status"]')!;
  let review: SeasonReview | undefined;
  let assignments: (number | null)[] = [];
  let edit: number | undefined;
  let removing: number | "all" | undefined;
  let pending = false, closed = false;
  const live = () => !closed && panel.isConnected && options.current() && scope.current();
  const stop = scope.watch(() => finish(false));
  function finish(restore: boolean) {
    if (closed) return;
    closed = true;
    stop();
    review = undefined;
    assignments = [];
    window.removeEventListener("keydown", key, true);
    window.removeEventListener("pagehide", retire);
    window.removeEventListener("vortx:addons-changed", retire);
    handlers.delete(panel);
    panel.remove();
    options.closed(restore);
  }
  function retire() { finish(false); }
  function focus(id: string) { panel.querySelector<HTMLButtonElement>('[data-season-file="' + id + '"]')?.focus(); }
  const code = (n: number) => "S" + scope.season + "E" + n;
  function home(note = "") {
    review = undefined;
    edit = removing = undefined;
    assignments = [];
    const saved = scope.saved(), player = options.playback;
    const toggle = player && saved?.episodes.includes(player.episode) ?
      button("toggle", (player.active() ? "Turn off" : "Show") + " subtitles for " + code(player.episode)) : "";
    status.textContent = !saved ? "Device storage is unavailable or the saved copies are unreadable." : note ||
      "Choose SRT, VTT, ASS or SSA files. Review their episodes before saving copies for this profile on this device.";
    body.innerHTML = toggle + '<div class="season-choices">' + button("files", "Choose files", "", !saved) +
      ("webkitdirectory" in folder ? button("folder", "Choose folder", "", !saved) : "") + "</div>" +
      "<p>Up to 64 copies per season. Choose up to 8 MB per file and 16 MB per batch. Browser storage limits apply. Signing out clears saved copies.</p>" +
      (!saved || saved.count > 0 ? "<h3>Saved on this device</h3>" +
        (saved?.episodes.map(n => button("remove-" + n, "Remove copy for " + code(n))).join("") ?? "") +
        button("remove-all", "Remove all season copies") : "");
    focus(toggle ? "toggle" : saved ? "files" : "close");
  }
  function drawReview(focusIndex = 0) {
    if (!review) return;
    const saved = scope.saved();
    const count = assignments.filter(n => n !== null).length;
    const clashes = (n: number) => assignments.indexOf(n) !== assignments.lastIndexOf(n);
    const duplicate = assignments.some(n => n !== null && clashes(n));
    const rows = review.rows.map((row, i) => {
      const n = assignments[i];
      const label = n === null ? "Skip · choose an episode" : code(n) +
        (clashes(n) ? " · conflict" : saved?.episodes.includes(n) ? " · replaces saved copy" : "");
      return button("review-" + i, row.label, label);
    });
    status.textContent = (review.skipped ? review.skipped + " unsupported or unreadable files skipped. " : "") +
      (duplicate ? "Choose only one file per episode." : "Check each match. Select a file to change its episode or skip it.");
    body.innerHTML = rows.join("") + '<div class="season-choices">' + button("cancel", "Cancel") +
      button("save", "Save " + count + (count === 1 ? " copy" : " copies"), "", !count || duplicate || !saved) + "</div>";
    focus("review-" + focusIndex);
  }
  function back() {
    if (edit !== undefined) { const row = edit; edit = undefined; drawReview(row); }
    else if (review || removing !== undefined) home();
    else finish(true);
  }
  async function picked(list: FileList | null) {
    if (!live() || pending || review || removing !== undefined) return;
    if (!list?.length) return;
    const selected = list.length <= 2048 ? Array.from(list) : [];
    pending = true;
    body.innerHTML = "";
    status.textContent = "Checking subtitle files…";
    focus("close");
    try {
      review = await scope.review(selected, live);
      if (!live()) return retire();
      if (!review) return home("Check file sizes and device storage, or choose fewer files.");
      if (!review.rows.length) return home("No readable subtitle files. Choose SRT, VTT, ASS or SSA.");
      assignments = review.rows.map(row => row.episode);
      drawReview();
    } catch { if (live()) home("These files could not be opened."); }
    finally { pending = false; }
  }
  panel.addEventListener("click", event => {
    event.stopPropagation();
    const node = (event.target as HTMLElement).closest<HTMLButtonElement>("[data-season-file]");
    if (!node || node.disabled || !panel.contains(node) || document.hidden) return;
    const action = node.dataset.seasonFile!;
    if (action === "close") return finish(true);
    if (!live()) return retire();
    if (pending) return;
    if (action === "files" || action === "folder") {
      try { (action === "files" ? files : folder).click(); }
      catch { status.textContent = "File selection is unavailable on this device."; }
    } else if (action === "toggle") {
      options.playback?.toggle();
      home();
    } else if (action === "cancel") back();
    else if (action.startsWith("remove-")) {
      removing = action === "remove-all" ? "all" : Number(action.slice(7));
      status.textContent = (removing === "all" ? "Remove every saved copy for this season?" :
        "Remove the saved copy for " + code(removing) + "?") + " Your original files will stay unchanged.";
      body.innerHTML = button("cancel", "Cancel") + button("confirm", "Remove");
      focus("cancel");
    } else if (action === "confirm" && removing !== undefined) {
      if (!scope.remove(removing)) return home("Could not remove these copies. Try again.");
      options.changed?.(removing === "all" ? scope.episodes : [removing]);
      home("Saved copies removed.");
    } else if (review && action.startsWith("review-")) {
      const row = Number(action.slice(7));
      edit = row;
      status.textContent = review.rows[row].label;
      body.innerHTML = button("cancel", "Back") + button("skip", "Skip this file") +
        scope.episodes.map(n => button("episode-" + n, code(n),
          assignments[row] === n ? "Selected" : assignments.includes(n) ? "Already assigned" : "")).join("");
      focus(assignments[row] === null ? "skip" : "episode-" + assignments[row]);
    } else if (edit !== undefined && (action === "skip" || action.startsWith("episode-"))) {
      assignments[edit] = action === "skip" ? null : Number(action.slice(8));
      back();
    } else if (action === "save" && review && edit === undefined) {
      if (!review.save(assignments)) {
        status.textContent = "Could not save these copies. Check device storage or reopen the season and try fewer files.";
        return;
      }
      const selected = assignments.filter((n): n is number => n !== null);
      options.changed?.(selected);
      home("Saved " + selected.length + (selected.length === 1 ? " copy" : " copies") + " on this device.");
    }
  });
  function move(step: number, repeat: boolean, wrap = false) {
    const controls = [...panel.querySelectorAll<HTMLButtonElement>("button:not([disabled])")];
    const i = controls.findIndex(b => b === document.activeElement);
    if (i < 0) controls[0]?.focus();
    else if (step) controls[wrap ? (i + step + controls.length) % controls.length : i + step]?.focus();
    else if (!repeat) controls[i].click();
  }
  function key(event: KeyboardEvent) {
    if (event.defaultPrevented || event.altKey || event.ctrlKey || event.metaKey) return;
    const leave = ["Escape", "GoBack", "BrowserBack", "Backspace", "XF86Back"].includes(event.key) ||
      event.keyCode === 461 || event.keyCode === 10009;
    const select = ["Enter", "Select", " "].includes(event.key);
    event.stopImmediatePropagation();
    if (!leave && !select && !["Tab", "ArrowUp", "ArrowDown", "ArrowLeft", "ArrowRight"].includes(event.key)) return;
    event.preventDefault();
    if (leave) { if (!event.repeat) back(); }
    else if (event.key === "Tab") move(event.shiftKey ? -1 : 1, false, true);
    else move(select ? 0 : ["ArrowLeft", "ArrowUp"].includes(event.key) ? -1 : 1, event.repeat);
  }
  function gamepad({ action, repeat }: Pick<ControllerInputEvent, "action" | "repeat">) {
    if (!live() || document.hidden) return false;
    if (action === "back" && !repeat) back();
    if (action === "moveRight" || action === "moveDown") move(1, repeat);
    if (action === "moveLeft" || action === "moveUp") move(-1, repeat);
    if (action === "select") move(0, repeat);
    return true;
  }
  for (const input of [files, folder]) input.addEventListener("change", () => {
    void picked(input.files);
    input.value = "";
  });
  panel.addEventListener("cancel", event => { event.preventDefault(); back(); });
  handlers.set(panel, gamepad);
  host.appendChild(panel);
  if (typeof panel.showModal === "function") panel.showModal();
  else panel.setAttribute("open", "");
  window.addEventListener("keydown", key, true);
  window.addEventListener("pagehide", retire);
  window.addEventListener("vortx:addons-changed", retire);
  home();
  return { panel, back, gamepad, picked, dispose: retire };
}
