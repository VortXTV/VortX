import type { captureNativeTracks, NativeTrack } from "./desktop";
import { audioPick, compatibleScript, keepingPreferredSubtitleLanguages, languagePick, trackLanguage } from "./subtitleLanguageFilter";
import type { trackPlan } from "./trackPreferences";

type Kind = NativeTrack["kind"];
type Options = ReturnType<typeof trackPlan>;
type Driver = ReturnType<typeof captureNativeTracks>;

function sameSubtitle(a?: NativeTrack, b?: NativeTrack) {
  return !!a && !!b && a.kind === "sub" && b.kind === "sub" && a.id === b.id && a.language === b.language &&
    (!a.format || !b.format || a.format === b.format) &&
    a.forced === b.forced && a.sdh === b.sdh && a.default === b.default && a.original === b.original &&
    a.commentary === b.commentary && a.descriptive === b.descriptive;
}
const selectedSubtitle = (rows: NativeTrack[]) => rows.find(row => row.kind === "sub" && row.selected);

function automatic(rows: NativeTrack[], kind: Kind, settings: Options) {
  if (kind === "audio") {
    const eligible = rows.filter(row => row.kind === kind && !row.commentary && !row.descriptive);
    return audioPick(eligible, settings)?.track.id;
  }
  if (settings.subtitlesMode === "off") return 0;
  const forced = settings.subtitlesMode === "forced";
  const eligible = rows.filter(row => row.kind === kind && row.forced === forced && !row.commentary &&
    compatibleScript(row, settings.subtitleLang, settings.subtitleFallbackLang));
  const active = eligible.find(row => row.selected);
  const tag = settings.subtitleLang || (settings.sdh !== "auto" ? active?.language : "");
  const preferred = languagePick(eligible, tag ?? "", settings.subtitleFallbackLang, settings.sdh);
  if (preferred) return preferred.track.id;
  if (forced) return (active ?? eligible.find(row => row.default) ?? eligible[0])?.id ?? 0;
  // With no matching dialogue, retain the native default, including a forced track.
}

function name(row: NativeTrack) {
  const tag = trackLanguage(row.language);
  const format = !row.format ? "Format unknown" :
    (["PGS", "VobSub", "DVB", "XSUB"].includes(row.format) ? "Bitmap" : "Text") + " · " + row.format;
  return [(row.kind === "audio" ? "Audio " : "Subtitle ") + row.id,
    tag && !/^(und|zxx|mul)(-|$)/.test(tag) ? tag.toUpperCase() : "Language unknown",
    row.default && "Default", row.original && "Original", row.forced && "Forced",
    row.sdh && "SDH", row.commentary && "Commentary", row.descriptive && "Audio description",
    row.kind === "sub" && row.selected && format + " · Playback only",
  ].filter(Boolean).join(" · ");
}

/** Only native, in-file tracks. No labels, filenames, or external resources cross the shell boundary. */
export function nativeTracks(menu: HTMLElement, driver: Driver, current: () => boolean, settings: () => Options,
  changed?: () => void) {
  const host = menu.appendChild(document.createElement("div"));
  const status = host.appendChild(document.createElement("div"));
  status.className = "pl-menu-empty";
  status.setAttribute("role", "status");
  const controls = host.appendChild(document.createElement("div"));
  const manual = new Set<Kind>();
  // A missing inventory clears the menu, but says nothing about a user's previous selection.
  const selections = new Map<Kind, number | undefined>();
  const refused = new Map<Kind, string>();
  let observed: NativeTrack[] | undefined;
  let busy = false, disposed = false;
  let lastSubtitle: NativeTrack | undefined, borrowed: NativeTrack | undefined;
  let revision = 0, restoring = false, borrowing = false;
  let queued: { id: number; row?: NativeTrack } | undefined;
  const live = () => !disposed && current() && host.isConnected && !document.hidden;
  function candidate(rows = observed) {
    if (!rows) return;
    const options = settings();
    const eligible = keepingPreferredSubtitleLanguages(rows.filter(row => row.kind === "sub" && !row.commentary &&
      !row.forced && compatibleScript(row, options.subtitleLang, options.subtitleFallbackLang)),
      options.subtitleLang, options.subOnlyPreferred, row => row.language, options.subtitleFallbackLang);
    return eligible.find(row => sameSubtitle(row, lastSubtitle)) ??
      languagePick(eligible, options.subtitleLang, options.subtitleFallbackLang, options.sdh)?.track ?? eligible[0];
  }
  function idle() {
    busy = false;
    borrowing = false;
    const wanted = queued;
    queued = undefined;
    if (wanted && observed && live() && (!wanted.id || observed.some(row => sameSubtitle(row, wanted.row)))) {
      choose("sub", wanted.id);
    } else if (restoring) void release();
  }
  function choose(kind: Kind, id: number) {
    if (!live() || !observed || !driver) return;
    if (busy) {
      // A press while the temporary switch is crossing the bridge still belongs to the viewer.
      if (kind === "sub" && (borrowing || borrowed || restoring)) {
        queued = { id, row: observed.find(row => row.kind === kind && row.id === id) };
      }
      return;
    }
    if (kind === "sub") {
      revision++;
      if (!id && !borrowed) lastSubtitle = selectedSubtitle(observed) ?? lastSubtitle;
      // The same track is already on. An explicit pick adopts it even if the reply is lost.
      if (borrowed?.id === id) borrowed = undefined;
      restoring = false;
    }
    manual.add(kind);
    refused.delete(kind);
    busy = true;
    status.textContent = "Switching track…";
    void driver.select(observed, kind, id).then(result => {
      if (kind === "sub") {
        if (result) borrowed = undefined;
        else if (borrowed) restoring = true;
      }
      if (live()) {
        if (result) {
          if (kind === "sub" && id) lastSubtitle = selectedSubtitle(result);
          observeInventory(result);
        }
        report(result);
      }
    }).finally(idle);
  }
  // Cleanup can outlive the menu. The session-bound driver also compares the complete
  // inventory immediately before changing the selection, so a newer choice wins.
  async function release() {
    revision++;
    if (busy) { restoring = true; return; }
    restoring = false;
    if (!borrowed || !driver) return;
    busy = true;
    const track = borrowed;
    try {
      let rows: NativeTrack[] | null = null;
      // A transient read failure or rejected Off is not proof that the loan ended.
      // Retry once, always against a fresh selection on this exact file.
      for (let attempt = 0; attempt < 2 && !queued; attempt++) {
        rows = await driver.read();
        if (!rows) continue;
        if (queued || !sameSubtitle(track, selectedSubtitle(rows))) break;
        rows = await driver.select(rows, "sub", 0);
        if (rows) break;
      }
      if (!rows) rows = await driver.read();
      if (rows && selectedSubtitle(rows) && !sameSubtitle(track, selectedSubtitle(rows))) manual.add("sub");
      borrowed = undefined;
      if (live()) report(rows);
    } finally { idle(); }
  }
  function prepare() {
    if (!live() || !driver || !observed || restoring) return;
    const track = borrowed ?? candidate();
    if (!track || (!borrowed && selectedSubtitle(observed))) return;
    const token = revision;
    const valid = () => token === revision && live() && sameSubtitle(candidate(), track);
    return { valid, show: async () => {
      if (!valid()) return false;
      if (borrowed) return sameSubtitle(borrowed, track);
      if (busy) return false;
      busy = borrowing = true;
      try {
        const before = await driver.read();
        if (!valid() || !before || selectedSubtitle(before) || !sameSubtitle(candidate(before), track)) {
          if (live()) report(before);
          return false;
        }
        // A dropped reply may follow an applied selection. Only reconcile the exact
        // expected inventory. A new stream list can also reject an obsolete command.
        const result = await driver.select(before, "sub", track.id);
        const rows = result ?? await driver.read();
        const matches = result || (rows && JSON.stringify(rows) === JSON.stringify(before.map(row =>
          row.kind === "sub" && row.id === track.id ? { ...row, selected: true } : row)));
        if (rows && matches && sameSubtitle(track, selectedSubtitle(rows))) borrowed = track;
        else if (rows) observeInventory(rows);
        if (live()) report(rows);
        if (!valid() && borrowed) restoring = true;
        return !!borrowed && !restoring;
      } finally { idle(); }
    } };
  }
  function draw(rows: NativeTrack[], message: string) {
    if (status.textContent !== message) status.textContent = message;
    if (observed && JSON.stringify(observed) === JSON.stringify(rows)) {
      observed = rows;
      return;
    }
    const focused = controls.contains(document.activeElement) ? (document.activeElement as HTMLElement)?.dataset.nativeTrack : undefined;
    observed = rows;
    if (!menu.hidden) changed?.();
    controls.textContent = "";
    const groups = new Map<Kind, HTMLElement>();
    const add = (kind: Kind, id: number, label: string, active: boolean) => {
      let group = groups.get(kind);
      if (!group) {
        group = controls.appendChild(document.createElement("div"));
        group.setAttribute("role", "group");
        group.setAttribute("aria-label", kind === "audio" ? "Audio" : "Embedded subtitles");
        groups.set(kind, group);
      }
      const button = group.appendChild(document.createElement("button"));
      button.type = "button";
      button.className = "pl-menu-item";
      button.setAttribute("data-native-track", kind + ":" + id);
      button.setAttribute("role", "menuitemradio");
      button.setAttribute("aria-checked", String(active));
      button.textContent = (active ? "✓ " : "") + label;
      button.addEventListener("click", () => {
        if (!menu.hidden && button.isConnected && controls.contains(button)) choose(kind, id);
      });
    };
    for (const row of rows) if (row.kind === "audio") add(row.kind, row.id, name(row), row.selected);
    const subs = rows.filter(row => row.kind === "sub");
    if (subs.length) add("sub", 0, "Embedded subtitles off", !subs.some(row => row.selected));
    for (const row of subs) add(row.kind, row.id, name(row), row.selected);
    if (focused && !menu.hidden) {
      const same = Array.from(controls.querySelectorAll("button")).find(button => button.dataset.nativeTrack === focused);
      (same ?? menu.querySelector<HTMLButtonElement>("button:not([hidden]):not([disabled])"))?.focus();
    }
  }
  function observeInventory(rows: NativeTrack[], switched?: Kind) {
    if (borrowed && !sameSubtitle(borrowed, selectedSubtitle(rows))) {
      borrowed = undefined;
      revision++;
      manual.add("sub");
    }
    // Compare both kinds before either switch. A refused audio switch can end this poll early.
    for (const kind of ["audio", "sub"] as const) {
      if ((borrowed && kind === "sub") || manual.has(kind) || !rows.some(row => row.kind === kind)) continue;
      const active = rows.find(row => row.kind === kind && row.selected)?.id;
      const prior = selections.get(kind);
      if (kind !== switched && selections.has(kind) && prior !== active &&
          (prior === undefined || rows.some(row => row.kind === kind && row.id === prior))) {
        manual.add(kind);
        refused.delete(kind);
      }
      selections.set(kind, active);
    }
  }
  function report(rows: NativeTrack[] | null) {
    draw(rows ?? [], !rows ? "Track selection unavailable. The native player keeps its current tracks." :
      !rows.length ? "No embedded audio or subtitle tracks reported." :
      borrowed ? "Temporary subtitles. Choose a subtitle to keep it on." :
      refused.size ? "Could not switch tracks automatically. Choose an embedded track below." :
      "Embedded tracks only. This native menu shows one subtitle at a time. Use the web player for a second local caption file.");
  }
  async function refresh() {
    if (!live() || busy || !driver) return;
    busy = true;
    try {
      let rows = await driver.read();
      if (!live()) return;
      if (!rows) return report(null);
      // A new stream list may add the preferred track. An external player change to the selection
      // alone is a manual choice. Never undo it on a timer or reinterpret an old row number.
      observeInventory(rows);
      for (const kind of ["audio", "sub"] as const) {
        if ((borrowed && kind === "sub") || manual.has(kind) || !rows.some(row => row.kind === kind)) continue;
        const active = (list: NativeTrack[]) => list.find(row => row.kind === kind && row.selected)?.id;
        const id = automatic(rows, kind, settings());
        if (id === undefined || id === (active(rows) ?? 0)) {
          refused.delete(kind);
          continue;
        }
        // Do not repeatedly ask a player to make a switch it could not confirm. A new
        // inventory or an explicit menu selection can still try the desired track.
        // A delayed format label changes the description, never the preferred selection.
        const candidates = rows.filter(row => row.kind === kind).map(({ format: _format, ...row }) => row);
        const request = JSON.stringify([id, candidates]);
        if (refused.get(kind) === request) continue;
        rows = await driver.select(rows, kind, id);
        if (!live()) return;
        if (!rows) {
          refused.set(kind, request);
          rows = await driver.read();
          if (!live()) return;
          if (rows) observeInventory(rows);
          return report(rows);
        }
        observeInventory(rows, kind);
        refused.delete(kind);
      }
      report(rows);
    } finally { idle(); }
  }
  if (driver) {
    status.textContent = "Reading audio and subtitles…";
    void refresh();
  } else status.textContent = "Audio and subtitles are managed by the native player on this desktop. Use the web player for a second local caption file.";
  return { refresh, rewind: driver && { prepare, release, available: () => live() && !!candidate() },
    dispose(detach = true) { disposed = true; void release(); observed = undefined; if (detach) host.remove(); } };
}
