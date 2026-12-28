import type { LiveStorage } from "./liveGuide";
import { readStrictJson } from "./themeJson";
import { stationOffset } from "./stationDelay";

export type StationChoices = {
  language?: string;
  fit?: "contain" | "cover" | "fill";
  /** Non-negative Web Audio delay, milliseconds. */
  delay?: number;
};
export type StationSummary = { label: string; now?: string; next?: string };
export type StationGuide = StationSummary & {
  current(): boolean;
  enabled: boolean;
  recent: (StationSummary & { key: string; open(): boolean })[];
};
export type LiveStationPanel = {
  read(): StationChoices | undefined;
  save(change: StationChoices | null): boolean;
  guide(): StationGuide | undefined;
  confirm(): void;
  history(enabled: boolean): boolean;
};

const digest = (value: unknown) => typeof value === "string" && /^[a-f0-9]{64}$/.test(value);
const stationLanguage = (tag: string) => /^[a-z]{2,3}(?:-[a-z]{4})?(?:-[a-z]{2}|-[0-9]{3})?$/.test(tag) &&
  !/^(?:und|mul|zxx)(?:-|$)/.test(tag);
function valid(patch: StationChoices) {
  return !!patch && typeof patch === "object" && !Array.isArray(patch) &&
    Object.keys(patch).every(key => key === "language" || key === "fit" || key === "delay") &&
    (!("language" in patch) || typeof patch.language === "string" && stationLanguage(patch.language)) &&
    (!("fit" in patch) || patch.fit === "contain" || patch.fit === "cover" || patch.fit === "fill") &&
    (!("delay" in patch) || typeof patch.delay === "number" && stationOffset(patch.delay));
}

type File = { owner: string; recent: string[]; settings: [string, StationChoices][]; disabled?: true };
function decode(raw: string | null, owner: string): File | undefined {
  const empty: File = { owner, recent: [], settings: [] };
  if (raw === null) return empty;
  if (raw.length > 65536 || readStrictJson(raw, 5) === undefined) return;
  const data = JSON.parse(raw) as File;
  if (!data || !digest(data.owner) || Object.keys(data).length !== (data.disabled === true ? 4 : 3) ||
      !Array.isArray(data.recent) || (data.disabled && (data.recent.length || data.settings?.length)) ||
      data.recent.length > 10 || !data.recent.every(digest) || new Set(data.recent).size !== data.recent.length ||
      !Array.isArray(data.settings) || data.settings.length > 256 ||
      !data.settings.every(row => Array.isArray(row) && row.length === 2 && digest(row[0]) && valid(row[1])) ||
      new Map(data.settings).size !== data.settings.length) return;
  return data;
}

/** The guide still owns the history and its order. The short list of fingerprints
 * prevents a renamed channel or a replacement installation inheriting a recent. */
export function stationMemory(storage: LiveStorage, key: string, owner: string, current: () => boolean,
    forgetPrevious: () => boolean = () => true) {
  let snapshot: string | null | undefined;
  let file: File | undefined;
  try {
    if (digest(owner) && current()) {
      snapshot = storage.getItem(key);
      file = decode(snapshot, owner);
    }
  } catch { /* Keep playing when device memory is unavailable. */ }
  function read() {
    try {
      if (file && current() && storage.getItem(key) === snapshot && current()) return file;
    } catch { /* Never recreate a purged or unreadable slot. */ }
    file = undefined;
  }
  function write(next: File) {
    try {
      if (!read()) return false;
      const value = next.disabled || next.settings.length || next.recent.length ? JSON.stringify(next) : null;
      if (value === snapshot) return true;
      if (value === null) storage.removeItem(key);
      else storage.setItem(key, value);
      if (storage.getItem(key) !== value || !current()) return false;
      snapshot = value;
      file = next;
      return true;
    } catch { return false; }
  }
  // An account reset can reuse the same slot with a different data key.
  // Drop the previous generation only if the exact read still belongs to this viewer.
  if (file && file.owner !== owner && (!read() || !forgetPrevious() || !write({ owner, settings: [], recent: [] })))
    file = undefined;
  return {
    key,
    enabled() {
      const data = read();
      return data && !data.disabled;
    },
    reset(enabled: boolean, clear: () => boolean) {
      if (!read() || !clear()) return false;
      return write({ owner, settings: [], recent: [], ...(!enabled && { disabled: true }) });
    },
    forStation(identity: string, playing: () => boolean) {
      const active = () => digest(identity) && playing() ? read() : undefined;
      return {
        read() {
          const data = active();
          return data ? { ...data.settings.find(([id]) => id === identity)?.[1] } : undefined;
        },
        recent() { return active()?.recent; },
        confirm() {
          const data = active();
          if (data && !data.disabled && playing())
            write({ ...data, recent: [identity, ...data.recent.filter(key => key !== identity)].slice(0, 10) });
        },
        save(change: StationChoices | null): boolean {
          const data = active();
          if (!data || data.disabled || change !== null && !valid(change)) return false;
          const settings = data.settings.filter(([id]) => id !== identity);
          if (change) {
            const previous = data.settings.find(([id]) => id === identity)?.[1];
            settings.unshift([identity, { ...previous, ...change }]);
          }
          return playing() && write({ ...data, settings: settings.slice(0, 256) });
        },
      };
    },
  };
}
