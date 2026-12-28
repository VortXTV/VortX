import { isolateDisplayText } from "../lib/displayText";
import { escapeHtml } from "../lib/dom";
import { LIVE_MEMBERSHIP_CHANGED } from "../lib/liveLocks";
import { playbackQueue, playlistLimit, playlistName, queueLimit, type QueueTarget, type QueueVisit } from "../lib/playbackQueue";
import { parseRoute } from "../lib/router";
import type { Addon } from "../lib/types";
import { blockHeldActivation } from "./sourceBadgeControls";

export interface QueueControls {
  busy(): boolean;
  open(visit: QueueVisit): boolean;
  returning?: QueueVisit["returning"];
}

const pageSize = 8;
const failure = "Could not save the change. Check this profile and device storage.";
const changed = "The queue changed. Review it before trying again.";
const unavailable = "Playback queue unavailable. Check your profile and device storage, then reopen Library.";
const label = (row: QueueTarget) => isolateDisplayText(row.name) + (row.type === "series" ? " · S" + row.season + "E" + row.episode : "");

function button(op: string, text: string, index = 0, disabled = false, description = text) {
  return `<button type="button" class="${op === "play" || op === "submit" ? "btn-primary" : "chip"}"
    data-queue="${op}" data-index="${index}" aria-label="${escapeHtml(description)}"${disabled ? " disabled" : ""}>${text}</button>`;
}

/** Library remains mounted behind Detail. Its previous private rows must disappear on every exit. */
export function mountPlaybackQueue(section: HTMLElement, addons: Addon[], controls: QueueControls, signal: AbortSignal) {
  const viewer = playbackQueue(addons);
  if (!viewer) return;
  const returning = controls.returning?.key === viewer.key ? controls.returning : undefined;
  let snapshot = viewer.read();
  let selected = returning?.list ?? -1;
  let page = Math.floor((returning?.index ?? 0) / pageSize);
  let dialog: "save" | "rename" | "delete" | "clear" | undefined;
  const mounted = () => !signal.aborted && section.isConnected && parseRoute().name === "library";
  const clear = () => { section.innerHTML = ""; section.hidden = true; snapshot = undefined; };
  const validName = (name: string) => playlistName(name) && !snapshot?.lists.some((list, i) =>
    i !== selected && list.name.toLowerCase() === name.toLowerCase());

  function paint(focus?: string, at = 0, message = "") {
    if (!mounted() || !viewer?.owns()) return clear();
    section.hidden = false;
    if (!snapshot?.current()) {
      section.innerHTML = `<p role="alert">${unavailable}</p>`;
      return;
    }
    const { queue, lists, available } = snapshot;
    const list = lists[selected];
    if (!list) selected = -1;
    const rows = list?.rows ?? queue;
    const heading = list ? isolateDisplayText(list.name) : "Playback queue";
    const title = `<h2 class="rail-title" id="queue-title">${escapeHtml(heading)} · ${rows.length}</h2>`;
    const hint = list ? "Edits save on this device. Playing a playlist leaves it intact." :
      "Only for this profile on this device. Play opens the title for source selection. Play next moves it to the front.";
    const count = rows.length;
    const full = queue.length >= queueLimit;
    page = Math.max(0, Math.min(page, Math.ceil(count / pageSize) - 1));
    const offset = page * pageSize;
    let body: string;
    if (dialog === "save" || dialog === "rename") {
      const name = list?.name ?? "";
      body = `<div class="queue-line"><label>Playlist name <input id="queue-name" class="field" maxlength="60"
        autocomplete="off" required aria-describedby="queue-help" value="${escapeHtml(name)}"></label>
        ${button("submit", "Save playlist", 0, !validName(name))}${button("cancel", "Cancel")}</div>
        <p id="queue-help">Choose a unique name of up to 60 characters.</p>`;
    } else if (dialog) {
      body = `<div class="queue-line"><strong>${list ? "Delete this playlist from this device?" : "Remove all upcoming items?"}</strong>
        ${button("cancel", "Cancel")}${button("confirm", list ? "Delete playlist" : "Clear queue")}</div>`;
    } else {
      const fits = (incoming: QueueTarget[], target: QueueTarget[]) => incoming.length > 0 &&
        incoming.length + target.length <= queueLimit && incoming.every(available);
      const actions = list ? button("cancel", "Back to queue") + button("append", "Add all to queue", 0, !fits(rows, queue)) +
        button("extend", "Add queue to playlist", 0, !fits(queue, rows)) + button("rename", "Rename") + button("delete", "Delete") :
        button("save", "Save as playlist", 0, !count || lists.length >= playlistLimit || !rows.every(available)) +
        button("clear", "Clear queue", 0, !count);
      const items = rows.slice(offset, offset + pageSize).map((row, n) => {
        const i = n + offset;
        const show = available(row);
        const name = show ? label(row) : "Unavailable title";
        const item = name + ", item " + (i + 1);
        return `<li class="queue-line"><strong>${i + 1}. ${escapeHtml(name)}</strong>
          ${show ? button("play", "Play", i, false, "Play " + item) +
            (list ? button("add", "Add to queue", i, full, "Add " + item + " to queue") : "") +
            button("next", "Play next", i, list ? full : !i, "Play next, " + item) +
            button("up", "↑", i, !i, "Move " + item + " up") +
            button("down", "↓", i, i === count - 1, "Move " + item + " down") : ""}
          ${button("remove", "Remove", i, false, "Remove " + item)}</li>`;
      }).join("");
      const pages = count > pageSize ? `<div class="queue-line">${button("prev", "Previous", 0, !page)}
        Page ${page + 1} of ${Math.ceil(count / pageSize)}${button("more", "Next page", 0, offset + pageSize >= count)}</div>` : "";
      const playlists = !list && lists.length ? '<h3>Saved playlists</h3>' + lists.map((entry, i) => {
        const name = isolateDisplayText(entry.name);
        return `<div class="queue-line"><strong>${escapeHtml(name)} · ${entry.rows.length}</strong>
          ${button("open", "Open", i, false, "Open playlist " + name)}</div>`;
      }).join("") : "";
      const empty = list ? "Add the playback queue to this playlist." : "Add a film or episode on its title page.";
      body = `<div class="queue-line">${actions}</div>
        ${full ? "<p>The queue is full. Remove an item to add another.</p>" : ""}
        ${list && count + queue.length > queueLimit ? "<p>A queue or playlist holds up to 100 items.</p>" : ""}
        ${items ? '<ol class="queue-stack">' + items + "</ol>" : "<p>" + empty + "</p>"}${pages}${playlists}`;
    }
    section.innerHTML = title + '<p role="status">' + escapeHtml(message || hint) + "</p>" + body;
    if (focus) {
      const selector = focus === "name" ? "#queue-name" : `[data-queue="${focus}"][data-index="${at}"]:not([disabled])`;
      (section.querySelector<HTMLElement>(selector) ?? section.querySelector<HTMLElement>('[data-queue="play"], [data-queue="cancel"]') ??
        section.querySelector<HTMLElement>("button:not([disabled])") ?? section).focus();
    }
  }

  function refresh() {
    if (!mounted() || !viewer?.owns()) return clear();
    if (snapshot?.current()) return;
    const focused = section.contains(document.activeElement);
    dialog = undefined;
    selected = -1;
    page = 0;
    snapshot = viewer.read();
    paint(focused ? "play" : undefined, 0, changed);
  }
  function action(node: HTMLButtonElement) {
    if (node.disabled || !section.contains(node) || !mounted() || controls.busy() || document.hidden) return;
    if (!snapshot?.current()) return refresh();
    const { queue, lists, available, save, enqueue, visit } = snapshot;
    const list = lists[selected];
    const rows = list?.rows ?? queue;
    const op = node.dataset.queue, index = Number(node.dataset.index);
    function finish(ok: boolean, target: string, at: number, message: string) {
      if (!ok) {
        if (!snapshot?.current()) return refresh();
        const status = section.querySelector('[role="status"]');
        if (status) status.textContent = failure;
        return;
      }
      dialog = undefined;
      snapshot = viewer?.read();
      page = Math.floor(at / pageSize);
      paint(target, at, message);
    }
    function edit(next: QueueTarget[]) {
      return list ? save(queue, lists.map((entry, i) => i === selected ? { ...entry, rows: next } : entry)) : save(next, lists);
    }
    if (op === "cancel") {
      const focus = dialog ?? "open", index = dialog ? 0 : selected;
      if (!dialog) { selected = -1; page = 0; }
      dialog = undefined;
      return paint(focus, index);
    }
    if (dialog === "clear" || dialog === "delete") {
      if (op !== "confirm") return;
      const ok = list ? save(queue, lists.filter((_, i) => i !== selected)) : save([], lists);
      if (ok) selected = -1;
      return finish(ok, "play", 0, list ? "Playlist deleted." : "Queue cleared.");
    }
    if (dialog) {
      const name = section.querySelector<HTMLInputElement>("#queue-name")?.value.trim();
      if (op !== "submit" || !name || !validName(name) || (!list && (!queue.length || !queue.every(available)))) return;
      return finish(save(queue, list ? lists.map((entry, i) => i === selected ? { ...entry, name } : entry) :
        [...lists, { name, rows: queue }]), list ? "rename" : "open", list ? 0 : lists.length, "Playlist saved on this device.");
    }
    if (op === "save" || op === "rename" || op === "delete" || op === "clear") {
      dialog = op;
      return paint(op === "save" || op === "rename" ? "name" : "cancel");
    }
    if (op === "open" && lists[index]) {
      selected = index;
      page = 0;
      return paint("play");
    }
    if (op === "prev" || op === "more") {
      page += op === "prev" ? -1 : 1;
      return paint("play", page * pageSize);
    }
    if (op === "append" && list) {
      const ok = enqueue(rows);
      if (ok) selected = -1;
      return finish(ok, "play", queue.length, "Playlist added to the queue.");
    }
    if (op === "extend" && list && queue.length && queue.every(available))
      return finish(edit([...rows, ...queue]), "play", rows.length, "Queue added to the playlist.");
    const row = rows[index];
    if (!row) return;
    const next = rows.slice();
    next.splice(index, 1);
    if (op === "remove") return finish(edit(next), "play", Math.max(0, Math.min(index, next.length - 1)), "Item removed.");
    if (!available(row)) return;
    if (op === "play") {
      const choice = visit(index, selected);
      if (!choice) return refresh();
      if (!controls.open(choice)) {
        const status = section.querySelector('[role="status"]');
        if (status) status.textContent = "Could not open this item. Reopen Library and try again.";
      }
      return;
    }
    if (list && (op === "add" || op === "next"))
      return finish(enqueue([row], op === "next"), op, index, op === "next" ? "First in the queue." : "Added to the queue.");
    if (op !== "next" && op !== "up" && op !== "down") return;
    const to = op === "next" ? 0 : index + (op === "up" ? -1 : 1);
    if (!rows[to]) return;
    next.splice(to, 0, row);
    const focus = op === "next" ? "play" : to === 0 ? "down" : to === rows.length - 1 ? "up" : op;
    finish(edit(next), focus, to, "Moved to position " + (to + 1) + ".");
  }

  section.addEventListener("input", () => {
    const button = section.querySelector<HTMLButtonElement>('[data-queue="submit"]');
    const name = section.querySelector<HTMLInputElement>("#queue-name")?.value.trim() ?? "";
    if (button) button.disabled = !validName(name);
  });
  section.addEventListener("keydown", event => {
    blockHeldActivation(event);
    if (event.repeat || event.isComposing || event.keyCode === 229) return;
    if (event.key === "Escape" || (event.key === "Enter" && (event.target as HTMLElement).id === "queue-name")) {
      const op = event.key === "Escape" ? "cancel" : "submit";
      const button = section.querySelector<HTMLButtonElement>(`[data-queue="${op}"]`);
      if (button) { event.preventDefault(); event.stopPropagation(); action(button); }
    }
  });
  section.addEventListener("click", event => {
    const node = (event.target as HTMLElement).closest<HTMLButtonElement>("button[data-queue]");
    if (node) action(node);
  });
  const off = viewer.observe(refresh);
  for (const event of ["pageshow", "vortx:library-changed", LIVE_MEMBERSHIP_CHANGED]) window.addEventListener(event, refresh, { signal });
  window.addEventListener("storage", event => {
    if (!event.key || event.key === viewer.key || event.key.startsWith("vortx.web.")) refresh();
  }, { signal });
  signal.addEventListener("abort", () => { off(); clear(); }, { once: true });
  paint(returning ? "play" : undefined, returning?.index, returning?.failed ? "Playback started. Could not update the queue." : "");
}
