import { canonicalJSONHashSync } from "./nativeProfileEvents";
import { onSessionAuthority, sessionOwner } from "./vault";
import { onProfilesChange } from "./profiles";
import { viewerLocal } from "./viewerLocal";

export const categories = {
  violence: "Violence", nudity: "Sex and nudity", language: "Language",
  substances: "Substances", frightening: "Frightening scenes",
};
export const levels = ["Mild", "Moderate", "Severe"] as const;
export const durations = [0, 5, 10, 15];
export type Category = keyof typeof categories;
export type Advisory = { category: Category; severity: typeof levels[number]; spoiler: boolean };
export const kinds = Object.keys(categories) as Category[];
export type StartAdvisory = (host: HTMLElement, current: () => boolean,
  item: { id: string; type: string; resumeId?: string }) => (() => boolean) | undefined;

export function observeAdvisoryViewer(verify: () => void) {
  const offSession = onSessionAuthority(verify), offProfile = onProfilesChange(verify);
  const events = ["vortx:profile-changed", "vortx:addons-changed"];
  for (const event of events) window.addEventListener(event, verify);
  return () => {
    offSession();
    offProfile();
    for (const event of events) window.removeEventListener(event, verify);
  };
}

const aliases: Record<Category, string[]> = {
  violence: ["violence", "violence and gore", "violence & gore"],
  nudity: ["sex and nudity", "sex & nudity"],
  language: ["language", "profanity"],
  substances: ["substances", "alcohol, drugs and smoking", "alcohol, drugs & smoking"],
  frightening: ["frightening scenes", "frightening and intense scenes", "frightening & intense scenes"],
};

// Only the selected metadata object can supply these observations. Discard prose, URLs, scores,
// unknown levels and conflicting entries. Even a non-spoiler duplicate cannot reveal a spoiler.
export function metadataAdvisories(item: { id: string; season?: number; episode?: number }, parent?: string): Advisory[] {
  const raw = item as Record<string, unknown>;
  const observations = new Map<Category, Advisory | null>();
  function read(label: unknown, level: unknown, row: Record<string, unknown>) {
    // A nested record can narrow the target, never redirect it to a different title or episode.
    if ((row.titleId !== undefined && row.titleId !== (parent ?? item.id)) ||
        (row.videoId !== undefined && row.videoId !== item.id) ||
        (row.episodeId !== undefined && (!parent || row.episodeId !== item.id)) ||
        (row.season !== undefined && (!parent || row.season !== item.season)) ||
        (row.episode !== undefined && (!parent || row.episode !== item.episode))) return;
    const markers = [row.spoiler, row.isSpoiler];
    const invalid = markers.some(flag => flag !== undefined && typeof flag !== "boolean");
    if (typeof label !== "string" || label.length > 64) return;
    const category = kinds.find(key => aliases[key].includes(label.trim().toLowerCase()));
    if (!category) return;
    const severity = typeof level === "string" && level.length <= 16 &&
      levels.find(value => value.toLowerCase() === level.trim().toLowerCase());
    const previous = observations.get(category);
    if (!severity || invalid || previous === null ||
        (previous && previous.severity !== severity)) {
      observations.set(category, null);
    } else {
      observations.set(category, { category, severity, spoiler: previous?.spoiler === true || markers.includes(true) });
    }
  }
  for (const rows of [raw.contentAdvisories, raw.parentsGuide]) {
    if (!Array.isArray(rows)) continue;
    if (rows.length > 32) return [];
    for (const row of rows) {
      if (!row || typeof row !== "object" || Array.isArray(row)) continue;
      read(row.category, row.severity, row);
    }
  }
  if (Array.isArray(raw.links)) {
    if (raw.links.length > 256) return [];
    for (const link of raw.links) {
      if (typeof link?.category !== "string" || !/^content advisor(?:y|ies)$/i.test(link.category) ||
          typeof link.name !== "string" || link.name.length > 85) continue;
      const match = /^([^:\r\n]+):\s*(mild|moderate|severe)$/i.exec(link.name);
      if (match) read(match[1], match[2], link);
    }
  }
  return kinds.flatMap(key => observations.get(key) ?? []);
}

type Choices = { enabled: boolean; seconds: number; hidden: Category[]; guides: Record<string, Advisory[]> };
const digest = (value: unknown) => typeof value === "string" && /^[0-9a-f]{64}$/.test(value);
function valid(value: Choices) {
  return typeof value?.enabled === "boolean" && durations.includes(value.seconds) &&
    Array.isArray(value.hidden) && value.hidden.every(k => kinds.includes(k)) &&
    new Set(value.hidden).size === value.hidden.length &&
    !!value.guides && typeof value.guides === "object" && !Array.isArray(value.guides) &&
    Object.entries(value.guides).every(([id, list]) => digest(id) && Array.isArray(list) &&
      list.length > 0 && list.length <= kinds.length && list.every(row => kinds.includes(row?.category) &&
        levels.includes(row.severity) && typeof row.spoiler === "boolean" && Object.keys(row).length === 3) &&
      new Set(list.map(row => row.category)).size === list.length);
}

// Store only fixed categories and per-viewer target digests. Merely viewing or playing never writes.
// The vault generation is part of ownership even if a reset reuses the same account and profile IDs.
export function advisoryPreferences() {
  try {
    const selected = viewerLocal("advisories");
    if (!selected) return;
    const viewer = selected;
    const { session } = sessionOwner();
    if (session && (!(session.dataKey instanceof Uint8Array) || session.dataKey.length !== 32)) return;
    const owner = canonicalJSONHashSync([viewer.key, viewer.slot, session ? Array.from(session.dataKey) : null], "guide-owner-v1");
    let raw = localStorage.getItem(viewer.key);
    if (!viewer.current() || (raw && raw.length > 131072)) return;
    let choices: Choices = { enabled: false, seconds: 10, hidden: [], guides: {} };
    if (raw !== null && !(viewer.binding && raw === "retired")) {
      const stored = JSON.parse(raw);
      if (!digest(stored?.owner) || !valid(stored) || Object.keys(stored).length !== 5) return;
      if (stored.owner === owner) choices = stored;
    }
    const current = () => {
      try { return viewer.current() && localStorage.getItem(viewer.key) === raw && viewer.current(); }
      catch { return false; }
    };
    function save(next: Choices) {
      try {
        const encoded = JSON.stringify({ ...next, owner });
        if (encoded.length > 131072 || !valid(next) || !current()) return false;
        localStorage.setItem(viewer.key, encoded);
        raw = encoded;
        if (!current()) return false;
        choices = next;
        return true;
      } catch { return false; }
    }
    return {
      id: viewer.id, binding: viewer.binding, current,
      get choices() { return choices; },
      target: (identity: unknown[]) => canonicalJSONHashSync([owner, ...identity], "guide-item-v1"),
      configure(action: string, data: DOMStringMap) {
        const { hidden, enabled } = choices;
        if (action === "toggle-advisories") return save({ ...choices, enabled: !enabled });
        if (!enabled) return false;
        if (action === "advisory-seconds") {
          const seconds = durations.find(value => String(value) === data.seconds);
          return seconds !== undefined && save({ ...choices, seconds });
        }
        const key = data.category as Category;
        if (action !== "advisory-category" || !kinds.includes(key)) return false;
        return save({ ...choices, hidden: hidden.includes(key) ? hidden.filter(k => k !== key) : [...hidden, key] });
      },
      update(id: string, rows: Advisory[]) {
        const guides = { ...choices.guides };
        if (rows.length) guides[id] = rows;
        else delete guides[id];
        return choices.enabled && save({ ...choices, guides });
      },
    };
  } catch { return; }
}
