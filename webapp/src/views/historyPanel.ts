import { displayText } from "../lib/displayText";
import { mountHistoryStats, statsMount } from "./historyStats";
import { openWatchHistory } from "../lib/store";
import { historyByteLimit, historyFile, type HistoryEntry } from "../lib/watchHistoryFile";
import { onSessionAuthority } from "../lib/vault";

export function historyPanel() {
  return `
    <div data-history-panel>
      ${statsMount}
      <div class="settings-actions">
        <button class="chip" data-history-json>Export JSON</button>
        <button class="chip" data-history-csv>Export CSV</button>
        <button class="chip" data-history-choose>Import history</button>
        <input type="file" accept=".csv,.json,application/json,text/csv,text/comma-separated-values,application/csv" data-history-input hidden />
        <button type="button" class="chip" data-history-trakt aria-describedby="history-trakt-help">Import Trakt history</button>
        <input type="file" accept=".json,application/json" data-history-trakt-input hidden />
        <button class="chip" data-history-view aria-expanded="false">View history</button>
      </div>
      <p id="history-trakt-help" class="settings-footer">Choose a downloaded Trakt history JSON file. Only completed movies and episodes with IMDb IDs can be matched. Imports stay in this browser. No tracker connection is needed.</p>
      <div class="settings-actions">
        <button class="chip" data-history-record aria-pressed="false">Remember future completions on this device</button>
        <button class="chip chip-danger" data-history-clear>Clear local history</button>
      </div>
      <div class="settings-actions" data-history-counts hidden>
        <button type="button" class="chip" data-history-rewatches aria-pressed="false" aria-describedby="rewatch-help">Count and show movie rewatches</button>
        <p class="settings-footer" id="rewatch-help">Count movies you watch at least 80% of and finish in one play on this device. See totals from the second play on posters and in Details. Imports stay separate. Turning this off deletes the counts.</p>
      </div>
      <p class="settings-footer" role="status" id="history-status" data-history-status></p>
      <div class="settings-actions">
        <button class="chip selected" data-history-confirm aria-describedby="history-status" hidden></button>
        <button class="chip" data-history-cancel hidden>Cancel</button>
      </div>
      <div data-history-results hidden>
        <input class="field" type="search" aria-label="Find a title in history" placeholder="Find a title" data-history-search />
        <ol data-history-list></ol>
        <div class="settings-actions">
          <button class="chip" data-history-previous>Previous</button>
          <button class="chip" data-history-next>Next</button>
        </div>
      </div>
    </div>`;
}

export function wireHistoryPanel(host: HTMLElement, id: string, binding?: string): () => void {
  const root = host.querySelector<HTMLElement>("[data-history-panel]");
  if (!root) return () => {};
  const get = <T extends HTMLElement = HTMLButtonElement>(name: string) => root.querySelector<T>("[data-history-" + name + "]")!;
  const input = get<HTMLInputElement>("input"), status = get<HTMLParagraphElement>("status"),
    list = get<HTMLOListElement>("list"), results = get<HTMLDivElement>("results");
  const trackerInput = get<HTMLInputElement>("trakt-input");
  const confirm = get("confirm"), cancel = get("cancel"), view = get("view"), record = get("record");
  const search = get<HTMLInputElement>("search"), buttons = () => root.querySelectorAll<HTMLButtonElement>("button");
  const lifetime = new AbortController();
  const archive = openWatchHistory(id, binding, () => input.isConnected && !lifetime.signal.aborted);
  let draft: (() => Promise<void>) | null = null;
  let visible: HistoryEntry[] = [];
  let revision = 0, page = 0;
  let clearStats: (() => void) | undefined;
  const reset = () => {
    revision++;
    clearStats?.();
    draft = null;
    confirm.hidden = cancel.hidden = true;
    input.value = trackerInput.value = search.value = list.textContent = "";
    results.hidden = true;
    view.setAttribute("aria-expanded", "false");
    view.textContent = "View history";
    visible = [];
    page = 0;
  };
  const invalidate = () => {
    reset();
    get("counts").hidden = true;
    get("rewatches").setAttribute("aria-pressed", "false");
    buttons().forEach(button => { button.disabled = true; });
    status.textContent = "Watch history is unavailable. Check your profile and reopen Settings.";
  };
  if (!archive) { invalidate(); return () => {}; }
  function current() {
    if (!lifetime.signal.aborted && input.isConnected && archive?.current()) return true;
    invalidate();
    return false;
  }
  const counter = get("rewatches");
  let counts: ReturnType<typeof archive.movieCounts>;
  const setRecording = () => {
    counts = archive.movieCounts();
    get("counts").hidden = !counts;
    counter.setAttribute("aria-pressed", String(!!counts?.on));
    counter.classList.toggle("selected", !!counts?.on);
    const on = archive.enabled();
    record.setAttribute("aria-pressed", String(on));
    record.classList.toggle("selected", on);
    record.textContent = on ? "Remembering completions on this device" : "Remember future completions on this device";
  };
  try { setRecording(); } catch { invalidate(); return () => {}; }
  clearStats = mountHistoryStats(root, archive, lifetime.signal, () => { reset(); status.textContent = ""; });
  const changed = () => {
    if (!current()) return;
    reset();
    status.textContent = "";
    try { setRecording(); } catch { invalidate(); }
  };
  const unsubscribe = onSessionAuthority(invalidate);
  for (const event of ["vortx:profile-changed", "vortx:progress-removed", "vortx:library-changed", "pagehide"]) {
    window.addEventListener(event, changed, { signal: lifetime.signal });
  }
  window.addEventListener("storage", event => {
    if (event.key === null || event.key.startsWith("vortx.history.") || !current()) changed();
    else if (event.key.endsWith(".rewatches")) {
      try { setRecording(); } catch { invalidate(); }
    }
  }, { signal: lifetime.signal });

  const warn = (skipped: number) => skipped ? " " + skipped + " unsupported records left out." : "";
  const draw = () => {
    if (!current()) return;
    const term = search.value.trim().toLocaleLowerCase();
    const rows = visible.filter(entry => entry.title.toLocaleLowerCase().includes(term));
    list.textContent = "";
    const start = page * 10;
    list.start = start + 1;
    for (const row of rows.slice(start, start + 10)) {
      const li = document.createElement("li");
      const episode = row.metaId === row.videoId ? "" : " · " + row.videoId.slice(row.metaId.length + 1);
      const progress = row.watched ? "Watched" : Math.floor(row.offsetMs / 60000) + " min in";
      li.textContent = displayText(row.title) + episode + " · " + row.watchedAt.slice(0, 10) + " · " + progress;
      list.appendChild(li);
    }
    get("previous").disabled = !page;
    get("next").disabled = start + 10 >= rows.length;
    status.textContent = rows.length ? (start + 1) + " to " + Math.min(start + 10, rows.length) + " of " + rows.length : "No matching history.";
  };
  search.addEventListener("input", () => { page = 0; draw(); });
  get("previous").addEventListener("click", () => { page--; draw(); });
  get("next").addEventListener("click", () => { page++; draw(); });
  view.addEventListener("click", () => {
    if (!current()) return;
    const open = results.hidden;
    reset();
    status.textContent = "";
    if (!open) return;
    try {
      const data = archive.read();
      if (!current()) return;
      visible = data.entries;
      results.hidden = false;
      view.setAttribute("aria-expanded", "true");
      view.textContent = "Hide history";
      draw();
      status.textContent += warn(data.skipped);
    } catch { status.textContent = "Could not read history. Check your profile and browser storage."; }
  });
  for (const format of ["csv", "json"] as const) get(format).addEventListener("click", () => {
    if (!current()) return;
    reset();
    try {
      const { entries, skipped } = archive.read();
      if (!entries.length) { status.textContent = "No history available to export." + warn(skipped); return; }
      const data = historyFile(entries, format);
      if (!current()) return;
      const blob = new Blob([data], { type: format === "csv" ? "text/csv;charset=utf-8" : "application/json" });
      const link = document.createElement("a");
      const url = URL.createObjectURL(blob);
      link.href = url;
      link.download = "vortx-watch-history." + format;
      try { link.click(); } finally { setTimeout(() => URL.revokeObjectURL(url), 1000); }
      status.textContent = "Prepared " + entries.length + " records. Keep the file private." + warn(skipped);
    } catch { status.textContent = "Could not export history. Check storage and the 16 MiB file limit."; }
  });
  const ask = (message: string, label: string, action: () => Promise<void>) => {
    status.textContent = message;
    confirm.textContent = label;
    confirm.hidden = cancel.hidden = false;
    draft = action;
    confirm.focus();
  };
  let returnTo = view;
  for (const tracker of [false, true]) {
    const picker = tracker ? trackerInput : input;
    const button = get(tracker ? "trakt" : "choose");
    button.addEventListener("click", () => {
      if (!current()) return;
      reset();
      status.textContent = "";
      picker.click();
    });
    picker.addEventListener("change", async () => {
      const file = picker.files?.[0];
      if (!file || !current()) return;
      reset();
      if (file.size > historyByteLimit) { status.textContent = "Choose a history file of 16 MiB or less."; return; }
      const ticket = revision;
      status.textContent = "Checking history…";
      try {
        const bytes = new Uint8Array(await file.arrayBuffer());
        if (ticket !== revision || !current()) return;
        const plan = archive.preview(bytes, tracker ? "trakt" : "vortx");
        returnTo = button;
        if (tracker) {
          const summary = "Trakt history · " + plan.accepted + " eligible movies or episodes, " +
            plan.plays + " completed plays, " + plan.duplicates + " duplicate plays, " + plan.skipped + " unavailable records, " + plan.unchanged + " unchanged.";
          if (!plan.accepted) { status.textContent = summary; return; }
          ask(summary + " Merge into this profile on this device?", "Import Trakt history", plan.confirm);
        } else {
          if (!plan.accepted) { status.textContent = "No new records to import. " + plan.ignored + " left unchanged."; return; }
          ask("Add or update " + plan.accepted + " records for this profile on this device? " + plan.ignored + " left unchanged.",
            "Merge history", plan.confirm);
        }
      } catch {
        if (ticket === revision && current()) status.textContent = tracker
          ? "Could not read that file. Choose a Trakt history JSON array with up to 50,000 records."
          : "Could not read that file. Choose VortX history in CSV or JSON format.";
      }
    });
  }
  get("clear").addEventListener("click", () => {
    if (!current()) return;
    reset();
    returnTo = get("clear");
    ask("Delete this profile’s local history, including imports, watched marks, movie counts and live time, and turn off both completion and live time tracking? Account history and Continue Watching stay unchanged.",
      "Delete local copy", archive.clear);
  });
  async function apply(action: () => Promise<void>) {
    reset();
    const ticket = revision;
    buttons().forEach(button => { button.disabled = true; });
    try {
      await action();
      if (ticket === revision && current()) status.textContent = "Watch history updated on this device.";
    } catch {
      if (ticket === revision && current()) status.textContent = "Could not save. Check profile and browser storage, then try again.";
    } finally {
      if (current()) {
        buttons().forEach(button => { button.disabled = false; });
        try { setRecording(); } catch { invalidate(); }
      }
    }
  }
  counter.addEventListener("click", () => {
    if (!current() || !counts) return;
    const enabled = !counts.on;
    const saved = counts.setEnabled(enabled);
    if (!current()) return;
    try { setRecording(); } catch { return invalidate(); }
    status.textContent = !saved ? "Could not save movie counts. Check this profile and device storage." :
      enabled ? "Movie counts are on for this device." : "Movie counts deleted.";
  });
  record.addEventListener("click", () => {
    if (!current()) return;
    const on = record.getAttribute("aria-pressed") === "true";
    void apply(() => archive.record(!on));
  });
  confirm.addEventListener("click", () => { if (draft && current()) void apply(draft); });
  cancel.addEventListener("click", () => { reset(); status.textContent = ""; returnTo.focus(); });
  return () => { lifetime.abort(); unsubscribe(); reset(); };
}
