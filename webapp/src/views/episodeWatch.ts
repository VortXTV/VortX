import { escapeHtml } from "../lib/dom";
import type { prefixInventory } from "../lib/episodePrefix";
import { activeProfile } from "../lib/profiles";
import { openWatchHistory, unplayedEpisodes } from "../lib/store";
import type { Video } from "../lib/types";
import { blockHeldActivation } from "./sourceBadgeControls";

type Inventory = NonNullable<ReturnType<typeof prefixInventory>>;

export function episodeWatchButton(inventory: Inventory | undefined, video: Video, marked = false): string {
  if (!inventory?.available(video)) return "";
  return `<div class="episode-watch">
    <button type="button" class="chip" data-action="mark-through" data-video-id="${escapeHtml(video.id)}"
      aria-expanded="false" aria-label="Mark watched through this episode, season ${video.season}, episode ${video.episode}">Mark watched through this episode</button>
    ${marked ? '<button type="button" class="chip" data-action="remove-mark" data-video-id="' + escapeHtml(video.id) +
      '" aria-expanded="false" aria-label="Remove watched mark for season ' + video.season + ', episode ' + video.episode + '">Remove watched mark</button>' : ""}
    <div class="episode-watch-note" role="status"></div></div>`;
}

const failed = "Could not save those marks. Check your profile and local storage, then try again.";
const quantity = (count: number) => count + (count === 1 ? " episode" : " episodes");

/** One inline confirmation per Detail. Removing a card (navigation, a new search,
 *  or a redraw) also invalidates an edit waiting for the history lock. */
export function bindEpisodeWatch(root: HTMLElement, series: string, inventory: Inventory, videos: Video[],
  current: () => boolean, saved: (id: string) => HTMLElement | undefined) {
  const dismiss = () => root.querySelector<HTMLButtonElement>("[data-cancel-prefix]")?.click();
  root.addEventListener("keydown", event => {
    if (event.key !== "Escape" || event.altKey || event.metaKey || event.ctrlKey || event.isComposing ||
        !root.querySelector("[data-cancel-prefix]")) return;
    event.preventDefault();
    event.stopPropagation();
    if (!event.repeat) dismiss();
  }, true);
  root.addEventListener("click", event => {
    const button = event.target instanceof HTMLElement ? event.target.closest<HTMLButtonElement>('[data-action="mark-through"],[data-action="remove-mark"]') : null;
    if (!button || !root.contains(button)) return;
    event.stopPropagation();
    const note = button.closest(".episode-watch")?.querySelector<HTMLElement>(".episode-watch-note");
    const anchor = videos.find(video => video.id === button.dataset.videoId);
    const opened = button.getAttribute("aria-expanded") === "true";
    dismiss();
    if (opened || !anchor || !note || !current() || !button.isConnected) return;
    const prefix = inventory.through(anchor);
    if (!prefix) return;
    const viewer = activeProfile();
    let live = true;
    const mounted = () => live && button.isConnected && root.contains(button) && current();
    try {
      const history = openWatchHistory(viewer.id, viewer.nativeBinding, mounted);
      if (!history || !globalThis.navigator?.locks) {
        note.textContent = "Local watch history is unavailable on this device.";
        return;
      }
      const removing = button.dataset.action === "remove-mark";
      if (!removing && !history.enabled()) {
        note.textContent = "To save watched marks, enable Remember future completions in Settings → Watch history.";
        return;
      }
      const draft = removing ? history.previewUnmark(series, anchor.id, () => inventory.available(anchor))
        : history.previewMarks(series, () => {
          const latest = inventory.through(anchor);
          if (!latest || latest.gaps !== prefix.gaps || latest.ids.length !== prefix.ids.length ||
              latest.ids.some((id, i) => id !== prefix.ids[i])) throw Error("Episode list changed");
          return unplayedEpisodes(series, latest.ids);
        });
      const gaps = prefix.gaps ? " Gaps in the listing are skipped. Only released episodes with a clear ID count." : "";
      if (!draft.count) {
        note.textContent = "No new episodes to mark. Existing history and resumes stay unchanged." + gaps;
        return;
      }
      const count = quantity(draft.count);
      button.setAttribute("aria-expanded", "true");
      const question = removing
        ? "Remove this episode’s watched mark for this profile on this device? Playback history and resumes stay unchanged."
        : `Mark ${count} through S${anchor.season}E${anchor.episode} as watched for this profile on this device? ` +
          "Resumes stay unchanged. Marks won’t add dates to your history or exports." + gaps;
      note.innerHTML = `<p id="prefix-question">${escapeHtml(question)} Trakt and SIMKL won’t receive these changes.</p>
        <button type="button" class="chip" data-cancel-prefix aria-describedby="prefix-question">Cancel</button>
        <button type="button" class="chip selected" data-confirm-prefix aria-describedby="prefix-question">${removing ? "Remove mark" : "Mark " + count}</button>`;
      const cancel = note.querySelector<HTMLButtonElement>("[data-cancel-prefix]")!;
      const confirm = note.querySelector<HTMLButtonElement>("[data-confirm-prefix]")!;
      const close = (message: string) => {
        live = false;
        button.setAttribute("aria-expanded", "false");
        note.textContent = message;
        if (button.isConnected && current()) button.focus();
      };
      note.addEventListener("keydown", blockHeldActivation);
      cancel.addEventListener("click", () => { if (note.contains(cancel)) close(""); });
      confirm.addEventListener("click", async () => {
        if (confirm.disabled || !mounted() || !note.contains(confirm)) return;
        confirm.disabled = true;
        confirm.textContent = "Saving…";
        cancel.focus();
        try {
          await draft.confirm();
          if (!mounted()) return;
          live = false;
          const refreshed = saved(anchor.id);
          if (refreshed) refreshed.textContent = removing ? "Watched mark removed." : "Marked " + count + " as watched on this device.";
        } catch {
          if (mounted()) close(failed);
        }
      });
      cancel.focus();
      note.scrollIntoView({ block: "nearest", inline: "nearest" });
    } catch {
      if (mounted()) note.textContent = failed;
    }
  });
}
