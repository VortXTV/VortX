import { breakAt, validBreaks, type Recording, type RecordingBreak, type RecordingStore } from "../lib/liveRecordingStore";

function stamp(ms: number) {
  const seconds = Math.floor(ms / 1000);
  return Math.floor(seconds / 60) + ":" + String(seconds % 60).padStart(2, "0") + "." + String(ms % 1000).padStart(3, "0");
}

/** Only mounted alongside the local saved player. Time events update controls, never playback. */
export function mountRecordingBreaks(host: HTMLElement, video: HTMLVideoElement, store: RecordingStore,
    file: Recording, allowed: () => boolean, button: (name: string, label: string, index?: number) => string) {
  const length = Math.floor(file.durations.reduce((a, b) => a + b, 0) * 1000);
  let ranges: RecordingBreak[] = [], undo: RecordingBreak[] | undefined;
  let draft: number | undefined, back: number | undefined;
  let open = false, busy = true, disposed = false, message = "";
  let previous: unknown[] = [];
  const live = () => !disposed && host.isConnected && video.isConnected && allowed();
  const limit = () => Math.min(length, Math.floor(video.duration * 1000));
  function position(target?: number) {
    const here = Math.floor(video.currentTime * 1000), end = limit();
    if (video.seeking || video.readyState < 1 || !Number.isFinite(video.duration) ||
        !Number.isSafeInteger(here) || here < 0 || here >= end) return;
    const to = target ?? here;
    if (!Number.isSafeInteger(to) || to < 0 || to >= end) return;
    for (let i = 0; i < video.seekable.length; i++) {
      if (video.seekable.start(i) * 1000 <= Math.min(here, to) &&
          Math.max(here, to) < video.seekable.end(i) * 1000) return here;
    }
  }
  function active() {
    if (!ranges.length) return;
    const current = position();
    if (current === undefined) return;
    const span = breakAt(ranges, current, limit());
    if (span && position(span[1]) !== undefined) return span;
  }
  function render() {
    if (busy || !(video.readyState >= 1) || !live()) return;
    const span = active(), unavailable = open && position() === undefined;
    const state = [open, unavailable, span, back, draft, ranges, undo, message];
    if (state.every((value, i) => value === previous[i])) return;
    previous = state;
    let html = button("breaks", open ? "Hide breaks" : "Breaks");
    if (span) html += button("break-skip", "Skip break", ranges.indexOf(span));
    if (back !== undefined) html += button("break-back", "Undo skip");
    if (open) {
      html += button("break-mark", draft === undefined ? "Mark break start" : "Mark break end");
      if (draft !== undefined) html += button("break-cancel", "Cancel start · " + stamp(draft));
      if (undo) html += button("break-undo", "Undo edit");
      if (ranges.length) html += button("break-clear", "Clear breaks");
      html += '</div><div class="live-guide-bar">';
      html += ranges.map(([start, end], index) => button("break-remove", "Remove " + stamp(start) + " – " + stamp(end), index)).join("");
    }
    const hint = unavailable ? "Breaks need a seekable playback position." :
      open ? "Mark the start and end as you watch. Skip a break to resume at its end. Saved on this device." : "";
    html = '<div class="live-guide-bar">' + html + '</div><div class="muted small" role="status">' + (message || hint) + "</div>";
    const focus = document.activeElement instanceof HTMLElement && host.contains(document.activeElement)
      ? document.activeElement.dataset : undefined;
    host.innerHTML = html;
    const toggle = host.querySelector<HTMLElement>('[data-record="breaks"]')!;
    toggle.setAttribute("aria-expanded", String(open));
    if (focus) {
      const buttons = [...host.querySelectorAll<HTMLElement>("button")];
      (buttons.find(node => node.dataset.record === focus.record && node.dataset.value === focus.value) ?? toggle).focus();
    }
  }
  async function act(name: string, index: number) {
    if (busy || !live()) return;
    message = "";
    busy = true;
    try {
      if (name === "breaks") { open = !open; draft = undefined; return; }
      if (name === "break-cancel") { draft = undefined; return; }
      if (name === "break-skip" || name === "break-back") {
        // A press can cross into the next break before the next timeupdate.
        const span = ranges[index];
        if (name === "break-skip" && (!span || active() !== span)) return;
        const fresh = await store.breaks(file, live);
        if (!live()) return;
        if (!validBreaks(fresh, length) || JSON.stringify(fresh) !== JSON.stringify(ranges)) {
          ranges = validBreaks(fresh, length) ? fresh : [];
          back = undo = draft = undefined;
          message = "Saved breaks have changed.";
          return;
        }
        if (name === "break-back") {
          if (back !== undefined && position(back) !== undefined) { video.currentTime = back / 1000; back = undefined; }
          else message = "That position is unavailable.";
          return;
        }
        if (!span || active() !== span) return;
        const here = position(span[1]);
        if (here === undefined) return;
        video.currentTime = span[1] / 1000;
        back = here;
        void video.play().catch(() => { if (live()) { message = "Choose Play to resume."; render(); } });
        return;
      }
      if (!open) return;
      let next: RecordingBreak[] | undefined;
      if (name === "break-mark") {
        const here = position(draft);
        if (here === undefined) { message = "Choose a seekable position in the recording."; return; }
        if (draft === undefined) {
          if (ranges.length >= 64 || active()) { message = "Choose an unmarked position. Up to 64 breaks per recording."; return; }
          draft = here;
          return;
        }
        next = [...ranges, [draft, here] as RecordingBreak].sort((a, b) => a[0] - b[0]);
        if (!validBreaks(next, limit())) { message = "Choose a later end without overlapping another break."; return; }
      } else if (name === "break-undo") next = undo;
      else if (name === "break-remove" && ranges[index]) next = ranges.filter((_, i) => i !== index);
      else if (name === "break-clear") next = [];
      if (!next) return;
      const saved = await store.breaks(file, live, next);
      if (!live()) return;
      undo = name === "break-undo" ? undefined : ranges;
      ranges = saved;
      draft = back = undefined;
    } catch { message = "Couldn’t complete the break action. Check playback and device storage."; }
    finally { busy = false; render(); }
  }
  const events = ["timeupdate", "durationchange", "progress", "seeked", "loadedmetadata"];
  for (const event of events) video.addEventListener(event, render);
  async function load() {
    try {
      const saved = await store.breaks(file, live);
      if (live() && validBreaks(saved, length)) ranges = saved;
    } catch { message = "Saved breaks are unavailable."; }
    finally { busy = false; render(); }
  }
  void load();
  return { act, collapse() {
    if (!open || busy || !live()) return false;
    open = false;
    draft = undefined;
    message = "";
    render();
    return true;
  }, dispose() {
    disposed = true;
    for (const event of events) video.removeEventListener(event, render);
  } };
}
