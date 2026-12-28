import { escapeHtml } from "../lib/dom";
import { mediaBytes } from "../lib/managedMedia";
import { matchLabels, offlineTitles } from "../lib/offlineMatches";
import type { OfflineItem } from "../lib/offlineInventory";

type State = "Verified" | "Changed" | "Incomplete" | "Missing";
export type RepairChoice = string | null | File;

export function describeMatch(item: OfflineItem, labels: Map<string, string>, available = true): string {
  if (!item.match?.current) return "No local match";
  const name = labels.get(item.match.current);
  if (!available || item.unavailable) return name ? "Original file was linked to " + name : "Original match unverified.";
  return name ? "Matched to " + name : "Match unverified. Check your saved titles and reopen series details.";
}

function options(rows: { name: string }[]) {
  return '<option value="">Choose…</option>' + rows.map((row, i) =>
    `<option value="${i}">${escapeHtml(row.name)}</option>`).join("");
}

/** Only a button press can submit an edit. Select values are indexes into this
 * exact screen, never IDs or values reinterpreted against a refreshed list. */
export function showOfflineRepair(root: HTMLElement, item: OfflineItem, label: string, state: State, writable: boolean,
  live: () => boolean, cancel: () => void, submit: (choice: RepairChoice) => void, picking: (resume?: () => void) => void) {
  const titles = offlineTitles([item]);
  if (!live()) return;
  const labels = matchLabels(titles);
  const undo = item.match?.undo;
  const verified = state === "Verified";
  const detail = verified ? "File verified" : state === "Changed" ? "File changed" :
    state === "Missing" ? "File missing" : "Incomplete copy";
  const history = item.position && verified ? "Saved position on this device" : "Watch history unknown";
  const summary = `<h2 id="repair-heading">Repair ${escapeHtml(label)}</h2>
    <p>${detail} · ${mediaBytes(item.expected ?? item.bytes)} · ${history}</p>
    <p>${escapeHtml(describeMatch(item, labels, verified))}</p>`;
  let actions = "";
  if (!writable) actions = "<p>This browser can’t protect changes across tabs. Close this review to keep your copy.</p>";
  else if (!verified) actions = `<p>Choose the original clear MP4 or M4V. A different cut must be imported separately.</p>
    <button class="chip" data-offline-reconnect>Reconnect original…</button>
    <input type="file" hidden data-offline-original accept="video/mp4,video/x-m4v,.mp4,.m4v">`;
  else actions = `<p>Only the link on this device changes. The original file and watch history stay as they are.</p>
    <p class="muted">Save a title in this profile to add it here. Open the series in Details to verify aired episodes.</p>
    ${titles.length ? `<label>Saved title<select class="settings-select" data-offline-title>${options(titles)}</select></label>
      <label hidden data-offline-episodes>Episode<select class="settings-select" data-offline-episode></select></label>
      <p role="status" data-offline-choice></p>` : "<p>No verified titles available.</p>"}
    <div class="offline-actions">
      ${titles.length ? '<button class="chip" data-offline-apply disabled>Apply match</button>' : ""}
      ${item.match?.current ? '<button class="chip" data-offline-unlink>Remove match</button>' : ""}
      ${undo !== undefined && (!undo || labels.has(undo)) ?
        '<button class="chip" data-offline-undo>Undo last change</button>' : ""}
    </div>
    ${undo ? `<p class="muted">${labels.has(undo) ? "Undo restores " + escapeHtml(labels.get(undo)!) :
      "Previous match unavailable. Check your saved titles and series details."}</p>` : ""}`;
  root.innerHTML = `<section class="offline-repair" aria-labelledby="repair-heading">${summary}
    <button class="chip" data-offline-cancel>Back</button>${actions}</section>`;
  const get = <T extends HTMLElement = HTMLButtonElement>(key: string) => root.querySelector<T>(`[data-offline-${key}]`)!;
  const back = get("cancel");
  const current = () => back.isConnected && live();
  back.onclick = () => { if (current()) cancel(); };
  back.focus();
  if (!writable) return;
  if (!verified) {
    const picker = get<HTMLInputElement>("original"), reconnect = get("reconnect");
    // Some mobile pickers send change before the page is visible again. Keep
    // only this chooser alive and defer all file checks until foreground.
    let waiting = false, selected: File | null | undefined;
    const finish = () => {
      if (!waiting || selected === undefined || !current()) return;
      const file = selected;
      selected = undefined;
      waiting = false;
      picking();
      if (file) submit(file);
      else reconnect.focus();
    };
    reconnect.onclick = () => {
      if (!current()) return;
      waiting = true;
      picking(finish);
      try { picker.click(); } catch {
        waiting = false;
        picking();
        reconnect.textContent = "File picker unavailable. Try again.";
      }
    };
    picker.onchange = () => {
      if (!waiting || !picker.isConnected) return;
      selected = picker.files?.length === 1 ? picker.files[0] : null;
      picker.value = "";
      finish();
    };
    picker.addEventListener("cancel", () => { selected = null; finish(); });
    return;
  }
  const remove = get("unlink"), restore = get("undo");
  if (remove) remove.onclick = () => { if (current()) submit(null); };
  if (restore) restore.onclick = () => { if (current()) submit("undo"); };
  if (!titles.length) return;
  const title = get<HTMLSelectElement>("title"), episode = get<HTMLSelectElement>("episode"), apply = get("apply");
  let selected: string | undefined;
  function choose(reset: boolean) {
    if (!current()) return;
    const row = title.value ? titles[Number(title.value)] : undefined;
    const units = row?.episodes;
    if (reset) {
      get("episodes").hidden = !units?.length;
      episode.innerHTML = options(units ?? []);
      episode.value = "";
    }
    selected = units ? episode.value ? units[Number(episode.value)]?.key : undefined : row?.key;
    apply.disabled = !selected || selected === item.match?.current;
    get("choice").textContent = selected ? selected === item.match?.current ? "Already matched." : labels.get(selected)! :
      units ? units.length ? "Choose an episode." : "No verified aired episodes. Open this series in Details first." : "";
  }
  title.onchange = () => choose(true);
  episode.onchange = () => choose(false);
  apply.onclick = () => { if (current() && selected && !apply.disabled) submit(selected); };
}
