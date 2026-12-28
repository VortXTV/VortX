import type { viewerLocal } from "./viewerLocal";

type Viewer = ReturnType<typeof viewerLocal>;
export type NightChoice = "auto" | "on" | "off";
// Mirrors for one title can replace the media element while the viewer is still watching.
export type NightMemory = { override?: { key: string; current(): boolean; choice: NightChoice } };
// Minutes since local midnight and an explicit allowlist of native receiver requests.
export type SoundSettings = { enabled: boolean; start: number; end: number; ceiling: number; codecs: number };
export type PlaybackSound = { night: boolean; ceiling: number; codecs: number };
export const soundCodecs = ["AC-3", "E-AC-3", "DTS / DTS-HD", "TrueHD"] as const;
const defaults: SoundSettings = { enabled: false, start: 1320, end: 420, ceiling: 100, codecs: 0 };
const listeners = new Set<(key: string) => void>();

function valid(value: SoundSettings): boolean {
  return !!value && typeof value.enabled === "boolean" &&
    [value.start, value.end].every(n => Number.isInteger(n) && n >= 0 && n < 1440) &&
    Number.isInteger(value.ceiling) && value.ceiling >= 5 && value.ceiling <= 100 && value.ceiling % 5 === 0 &&
    Number.isInteger(value.codecs) && value.codecs >= 0 && value.codecs < 1 << soundCodecs.length;
}

export function soundSettings(viewer: Viewer) {
  if (!viewer) return;
  try {
    const raw = localStorage.getItem(viewer.key);
    if (!viewer.current()) return;
    let value = { ...defaults };
    try {
      const saved = raw && raw.length < 192 && JSON.parse(raw);
      if (valid(saved) && (!viewer.localOwner || saved.owner === viewer.localOwner)) {
        const { enabled, start, end, ceiling, codecs } = saved;
        value = { enabled, start, end, ceiling, codecs };
      }
    } catch { /* A corrupt record cannot enable a schedule or bitstream request. */ }
    return {
      value,
      current: viewer.current,
      save(next: SoundSettings) {
        try {
          if (!valid(next) || !viewer.current() || localStorage.getItem(viewer.key) !== raw || !viewer.current()) return false;
          const { enabled, start, end, ceiling, codecs } = next;
          const encoded = JSON.stringify({ enabled, start, end, ceiling, codecs, owner: viewer.localOwner });
          localStorage.setItem(viewer.key, encoded);
          if (localStorage.getItem(viewer.key) !== encoded || !viewer.current()) return false;
          for (const changed of listeners) changed(viewer.key);
          return true;
        } catch { return false; }
      },
    };
  } catch { return; }
}

export function soundAt(settings: SoundSettings, choice: NightChoice, date = new Date(Date.now())): PlaybackSound {
  const { start, end, enabled, ceiling, codecs } = settings;
  const minute = date.getHours() * 60 + date.getMinutes();
  const inside = start < end ? minute >= start && minute < end : start > end && (minute >= start || minute < end);
  return { night: choice === "auto" ? enabled && inside : choice === "on", ceiling, codecs };
}

// HTML media provides a player gain, but no portable dynamic compressor or receiver controls.
export function soundLimit(sound: PlaybackSound) {
  return Math.min(sound.ceiling, sound.night ? 50 : 100) / 100;
}

/** One file owns the override. Read local time again after sleep, time-zone and daylight-saving changes. */
export function soundSession(viewer: Viewer, changed: (sound: PlaybackSound) => void, memory: NightMemory = {}) {
  if (memory.override && (!viewer || viewer.key !== memory.override.key || !memory.override.current() || !viewer.current())) {
    delete memory.override;
  }
  let settings = soundSettings(viewer)?.value ?? defaults;
  let choice: NightChoice = memory.override?.choice ?? "auto", disposed = false;
  let sound = soundAt(settings, choice);
  let timer: ReturnType<typeof setTimeout> | undefined;
  const clock = typeof globalThis.window?.setTimeout === "function" ? window : globalThis;
  const current = () => !disposed && !!viewer?.current();
  function schedule() {
    clock.clearTimeout(timer);
    if (settings.enabled && settings.start !== settings.end && choice === "auto" && !disposed)
      timer = clock.setTimeout(refresh, 60_000 - Date.now() % 60_000);
  }
  function refresh() {
    if (!current()) return;
    settings = soundSettings(viewer)?.value ?? settings;
    sound = soundAt(settings, choice);
    schedule();
    changed(sound);
  }
  const update = (key: string | null) => { if (key === viewer?.key || key === null) refresh(); };
  const storage = (event: StorageEvent) => update(event.key);
  if (viewer) {
    listeners.add(update);
    globalThis.window?.addEventListener?.("storage", storage);
    globalThis.window?.addEventListener?.("pageshow", refresh);
    document.addEventListener("visibilitychange", refresh);
    schedule();
  }
  return {
    current, refresh,
    state: () => sound,
    choice: () => choice,
    choose(value: string) {
      if (!current() || (value !== "auto" && value !== "on" && value !== "off")) return;
      if (value !== "auto" && viewer) memory.override = { key: viewer.key, current: viewer.current, choice: value };
      else delete memory.override;
      choice = value;
      refresh();
    },
    dispose() {
      disposed = true;
      clock.clearTimeout(timer);
      listeners.delete(update);
      globalThis.window?.removeEventListener?.("storage", storage);
      globalThis.window?.removeEventListener?.("pageshow", refresh);
      document.removeEventListener("visibilitychange", refresh);
    },
  };
}
