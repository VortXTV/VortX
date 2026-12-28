import type { captureNativeTracks, NativeTrack } from "./desktop";
import { audioPick, compatibleScript, languagePick, trackLanguage } from "./subtitleLanguageFilter";
import type { trackPlan } from "./trackPreferences";

type Kind = NativeTrack["kind"];
type Options = ReturnType<typeof trackPlan>;
type Driver = ReturnType<typeof captureNativeTracks>;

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
  return [(row.kind === "audio" ? "Audio " : "Subtitle ") + row.id,
    tag && tag !== "und" ? tag.toUpperCase() : "Language unknown",
    row.default && "Default", row.original && "Original", row.forced && "Forced",
    row.sdh && "SDH", row.commentary && "Commentary", row.descriptive && "Audio description",
  ].filter(Boolean).join(" · ");
}

/** Only native, in-file tracks. No labels, filenames, or external resources cross the shell boundary. */
export function nativeTracks(menu: HTMLElement, driver: Driver, current: () => boolean, settings: () => Options) {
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
  const live = () => !disposed && current() && host.isConnected && !document.hidden;
  function draw(rows: NativeTrack[], message: string) {
    if (status.textContent !== message) status.textContent = message;
    if (observed && JSON.stringify(observed) === JSON.stringify(rows)) {
      observed = rows;
      return;
    }
    const focused = controls.contains(document.activeElement) ? (document.activeElement as HTMLElement)?.dataset.nativeTrack : undefined;
    observed = rows;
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
        if (menu.hidden || !live() || busy || !observed || !button.isConnected || !controls.contains(button) || !driver) return;
        manual.add(kind);
        refused.delete(kind);
        busy = true;
        status.textContent = "Switching track…";
        void driver.select(observed, kind, id).then(result => {
          busy = false;
          if (live()) {
            if (result) observeInventory(result);
            report(result);
          }
        });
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
    // Compare both kinds before either switch. A refused audio switch can end this poll early.
    for (const kind of ["audio", "sub"] as const) {
      if (manual.has(kind) || !rows.some(row => row.kind === kind)) continue;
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
        if (manual.has(kind) || !rows.some(row => row.kind === kind)) continue;
        const active = (list: NativeTrack[]) => list.find(row => row.kind === kind && row.selected)?.id;
        const id = automatic(rows, kind, settings());
        if (id === undefined || id === (active(rows) ?? 0)) {
          refused.delete(kind);
          continue;
        }
        // Do not repeatedly ask a player to make a switch it could not confirm. A new
        // inventory or an explicit menu selection can still try the desired track.
        const request = JSON.stringify([id, rows.filter(row => row.kind === kind)]);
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
    } finally { busy = false; }
  }
  if (driver) {
    status.textContent = "Reading audio and subtitles…";
    void refresh();
  } else status.textContent = "Audio and subtitles are managed by the native player on this desktop. Use the web player for a second local caption file.";
  return { refresh, dispose(detach = true) { disposed = true; observed = undefined; if (detach) host.remove(); } };
}
