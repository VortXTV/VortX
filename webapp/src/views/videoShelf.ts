import { isDesktop } from "../lib/desktop";
import { escapeHtml } from "../lib/dom";
import { LIVE_LOCKS_KEY } from "../lib/liveLocks";
import { onSessionAuthority } from "../lib/vault";
import { viewerStorageChanged } from "../lib/viewerLocal";
import { parseVideoLink, videoIdentity, videoLabel, videoLimit, videoLink, videoShelf, type VideoEntry } from "../lib/videoShelf";

const groups = { next: "Up next", saved: "Saved videos", channel: "Channels", playlist: "Playlists" };
const group = (row: VideoEntry) => row.queued ? "next" : row.kind === "video" ? "saved" : row.kind;
const title = (row: VideoEntry) => escapeHtml(row.label || row.id);
const button = (op: string, label: string, attrs = "") =>
  `<button type="button" class="chip" data-video-op="${op}" ${attrs}>${label}</button>`;
const unavailable = "Couldn’t read Videos. Check this profile and device storage, then reopen Library.";

export const videoShelfMount = '<section id="video-shelf" aria-label="Videos" hidden></section>';

export function mountVideoShelf(board: HTMLElement, signal: AbortSignal) {
  const shelf = videoShelf();
  const root = board.querySelector<HTMLElement>("#video-shelf");
  if (!root || !shelf) return;
  root.hidden = false;
  root.innerHTML = button("toggle", "Videos", 'aria-expanded="false" aria-controls="video-collection"') +
    '<div id="video-collection" hidden></div>';
  const toggle = root.querySelector("button")!;
  const panel = root.querySelector<HTMLElement>("#video-collection")!;
  let file: ReturnType<typeof shelf.read>;
  function close() {
    panel.hidden = true;
    panel.innerHTML = "";
    file = undefined;
    toggle.setAttribute("aria-expanded", "false");
  }
  function retire() { close(); root?.remove(); }
  function current() {
    if (!signal.aborted && root?.isConnected && shelf?.current() && (!file || file.matches())) return true;
    retire();
    return false;
  }
  const off = onSessionAuthority(retire);
  signal.addEventListener("abort", () => { off(); retire(); }, { once: true });
  window.addEventListener("vortx:profile-changed", retire, { signal });
  window.addEventListener("vortx:account-sync-changed", current, { signal });
  window.addEventListener("vortx:addons-changed", current, { signal });
  window.addEventListener("pagehide", close, { signal });
  window.addEventListener("storage", event => {
    if (viewerStorageChanged(event) || event.key === LIVE_LOCKS_KEY) retire();
    else if (event.key === shelf.key) { close(); current(); }
  }, { signal });
  root.addEventListener("keydown", event => {
    if (event.repeat && event.key === "Enter" && (event.target as HTMLElement).closest("button")) event.preventDefault();
    if (event.key !== "Escape" || event.isComposing || panel.hidden) return;
    event.preventDefault();
    event.stopPropagation();
    if (!event.repeat) panel.querySelector<HTMLButtonElement>("[data-video-back]")?.click();
  });
  toggle.addEventListener("click", () => {
    if (!current()) return;
    if (!panel.hidden) return close();
    file = shelf.read();
    if (!current()) return;
    toggle.setAttribute("aria-expanded", "true");
    panel.hidden = false;
    panel.innerHTML = button("close", "Close videos", "data-video-back") + (file
      ? "<div data-video-tools></div><div data-video-prompt hidden></div>"
      : `<p role="status">${unavailable}</p>`);
    const back = panel.querySelector("button")!;
    back.addEventListener("click", () => { close(); toggle.focus(); });
    if (!file) return back.focus();
    const snapshot = file;
    const tv = document.documentElement.classList.contains("tv");
    const browser = !tv && !isDesktop();
    const tools = panel.querySelector<HTMLElement>("[data-video-tools]")!;
    const prompt = panel.querySelector<HTMLElement>("[data-video-prompt]")!;
    tools.innerHTML = snapshot.damaged
      ? '<p role="status">This profile’s saved Videos data is unreadable. Clear it to start again on this device.</p>' +
        button("clear", "Clear unreadable videos")
      : `<p>Save videos, channels and playlists for this profile on this device. YouTube handles playback. No subscriptions or watch progress sync.</p>
      <div class="video-actions">
        <label>YouTube link or video ID<input class="search-input" data-video-input maxlength="1024" autocomplete="off" autocapitalize="off" spellcheck="false"></label>
        <label>Label (optional)<input class="search-input" data-video-label maxlength="80" autocomplete="off"></label>
        ${button("add", "Save")}
      </div>
      <div class="video-actions">
        <label>Find in Videos<input class="search-input" data-video-search type="search" maxlength="80" autocomplete="off"></label>
        ${button("clear", "Clear all")}
      </div>
      <p role="status"></p><div data-video-results></div>`;
    const status = tools.querySelector<HTMLElement>('[role="status"]')!;
    const clear = tools.querySelector<HTMLButtonElement>('[data-video-op="clear"]')!;
    let entries = snapshot.entries;
    if (snapshot.damaged) {
      clear.addEventListener("click", () => { if (panel.contains(clear) && current()) show(clear); });
      return back.focus();
    }
    const input = tools.querySelector<HTMLInputElement>("[data-video-input]")!;
    const label = tools.querySelector<HTMLInputElement>("[data-video-label]")!;
    const search = tools.querySelector<HTMLInputElement>("[data-video-search]")!;
    const results = tools.querySelector<HTMLElement>("[data-video-results]")!;
    function draw() {
      const query = search.value?.trim().toLowerCase();
      clear.disabled = !entries.length;
      results.innerHTML = Object.entries(groups).map(([name, heading]) => {
        const rows = entries.filter(row => group(row) === name &&
          (!query || (row.label + " " + row.id).toLowerCase().includes(query))).sort((a, b) => +b.pinned - +a.pinned);
        if (!rows.length) return "";
        return `<section data-video-group="${name}"><h3>${heading} · ${rows.length}</h3>` + rows.map((row, i) =>
          `<div data-video-row="${entries.indexOf(row)}" role="group" aria-label="${title(row)}">
            <strong data-video-title dir="auto">${title(row)}</strong>
            <div class="video-actions">
            ${browser ? button("open", "Open on YouTube") : ""}${button("link", tv ? "Show YouTube QR" : "Show YouTube link")}
            ${row.queued ? "" : button("pin", row.pinned ? "Unpin" : "Pin", `aria-pressed="${row.pinned}"`)}
            ${row.kind === "video" ? button("queue", row.queued ? "Move to saved" : "Add to up next") : ""}
            ${!query && rows[i - 1]?.pinned === row.pinned ? button("up", "Move up") : ""}
            ${!query && rows[i + 1]?.pinned === row.pinned ? button("down", "Move down") : ""}
            ${button("remove", "Remove")}</div></div>`).join("") + "</section>";
      }).join("") || `<p>${entries.length ? "No matching videos, channels or playlists." : "Your video shelf is empty."}</p>`;
    }
    function save(next: VideoEntry[], focus?: VideoEntry) {
      if (!snapshot.save(next)) {
        if (current()) status.textContent = "Couldn’t save. Check available device storage and try again.";
        return;
      }
      if (snapshot.damaged) { close(); return toggle.focus(); }
      if (next.length > entries.length) input.value = label.value = search.value = "";
      entries = next;
      status.textContent = "Saved on this device.";
      draw();
      (focus && results.querySelector<HTMLButtonElement>(`[data-video-row="${entries.indexOf(focus)}"] button`) || input).focus();
    }
    function show(action: HTMLElement, row?: VideoEntry, link?: string) {
      back.removeAttribute("data-video-back");
      tools.hidden = true;
      prompt.hidden = false;
      prompt.innerHTML = (link ? `<p>Open this link in YouTube on your device.</p><p dir="ltr">${link}</p>
        ${button("copy", "Copy link")}<p role="status"></p>` :
        `<p>${row ? "Remove “" + title(row) + "” from Videos?" : "Clear all videos, channels and playlists for this profile on this device?"}</p>
        ${button("confirm", row ? "Remove" : "Clear all")}`) + button("cancel", link ? "Back to videos" : "Cancel", "data-video-back");
      const cancel = prompt.querySelector<HTMLButtonElement>("[data-video-back]")!;
      const live = () => panel.contains(cancel) && current();
      const dismiss = () => {
        back.setAttribute("data-video-back", "");
        prompt.hidden = true;
        prompt.innerHTML = "";
        tools.hidden = false;
        action.focus();
      };
      cancel.addEventListener("click", () => { if (live()) dismiss(); });
      cancel.focus();
      prompt.querySelector('[data-video-op="confirm"]')?.addEventListener("click", () => {
        if (!live()) return;
        dismiss();
        save(row ? entries.filter(entry => entry !== row) : []);
      });
      if (!link) return;
      prompt.querySelector('[data-video-op="copy"]')!.addEventListener("click", async () => {
        if (!live()) return;
        let message = "Link copied.";
        try { await navigator.clipboard.writeText(link); } catch { message = "Copy unavailable. Use the link above."; }
        if (live()) prompt.querySelector('[role="status"]')!.textContent = message;
      });
      if (tv) void import("qrcode/lib/browser.js").then(qr => live() ? qr.default.toCanvas(link, { width: 320 }) : undefined).then(canvas => {
        if (!canvas || !live()) return;
        canvas.removeAttribute("style");
        canvas.setAttribute("role", "img");
        canvas.setAttribute("aria-label", "Scan to open this YouTube link");
        prompt.insertBefore(canvas, cancel);
      }).catch(() => { /* The canonical link remains available. */ });
    }
    search.addEventListener("input", () => { if (current()) { status.textContent = ""; draw(); } });
    tools.addEventListener("click", event => {
      const action = (event.target as HTMLElement).closest<HTMLButtonElement>("[data-video-op]");
      if (!action || tools.hidden || !panel.contains(tools) || !current()) return;
      const op = action.dataset.videoOp;
      if (op === "clear") return show(action);
      if (op === "add") {
        const target = parseVideoLink(input.value);
        const name = videoLabel(label.value ?? "");
        if (!target) return status.textContent = "Use a YouTube video ID or an official HTTPS video, channel or playlist link.";
        if (name === undefined) return status.textContent = "Use a plain label of up to 80 characters without links.";
        if (entries.some(row => videoIdentity(row) === videoIdentity(target))) return status.textContent = "Already saved in Videos.";
        if (entries.length >= videoLimit) return status.textContent = "Videos is full. Remove an item to save another.";
        return save([...entries, { ...target, label: name, pinned: false, queued: false }]);
      }
      const index = Number(action.closest("[data-video-row]")?.getAttribute("data-video-row"));
      const row = entries[index];
      const link = row && videoLink(row);
      if (!link) return;
      if (op === "open" && browser) {
        try { window.open(link, "_blank", "noopener,noreferrer"); } catch { return show(action, row, link); }
        return status.textContent = "If YouTube didn’t open, choose Show YouTube link.";
      }
      if (op === "link") return show(action, row, link);
      if (op === "remove") return show(action, row);
      if (op === "pin" && !row.queued) {
        const updated = { ...row, pinned: !row.pinned };
        return save(entries.map(entry => entry === row ? updated : entry), updated);
      }
      if (op === "queue" && row.kind === "video") {
        const updated = { ...row, queued: !row.queued, pinned: false };
        return save([...entries.filter(entry => entry !== row), updated], updated);
      }
      if (op !== "up" && op !== "down") return;
      const peers = entries.filter(entry => group(entry) === group(row) && entry.pinned === row.pinned);
      const other = entries.indexOf(peers[peers.indexOf(row) + (op === "up" ? -1 : 1)]);
      if (other < 0) return;
      const next = entries.slice();
      [next[index], next[other]] = [next[other], next[index]];
      save(next, row);
    });
    draw();
    input.focus();
  });
}
