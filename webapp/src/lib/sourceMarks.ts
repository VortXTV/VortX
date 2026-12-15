import type { SourceRowFacts } from "./streamRanking";
import { viewerLocal, viewerStorageChanged } from "./viewerLocal";
import { onSessionAuthority } from "./vault";

export const marks = [
  { symbol: "★", label: "My star" },
  { symbol: "♥", label: "My heart" },
  { symbol: "◆", label: "My diamond" },
];

// Only exact tokens from the displayed details. Never inspect provider text, links or status.
const fields = {
  quality: ["4K", "1080p", "720p", "480p"],
  pills: ["DV", "HDR10+", "HDR10", "HDR"],
  facts: ["HEVC", "AV1", "H.264", "Remux", "BluRay", "WEB"],
};
export const markOptions = ["off", ...fields.quality, ...fields.pills, ...fields.facts];

export function matchingMarks(choices: string[] | null, row: SourceRowFacts) {
  return marks.filter((_, index) => {
    const value = choices?.[index];
    if (!value) return false;
    if (fields.quality.includes(value)) return row.quality === value;
    if (fields.pills.includes(value)) return row.pills.includes(value);
    return fields.facts.includes(value) && row.facts.includes(value);
  });
}

export function markExample(value: string): SourceRowFacts {
  return { quality: fields.quality.includes(value) ? value : null,
    pills: fields.pills.includes(value) ? [value] : [], facts: fields.facts.includes(value) ? [value] : [],
    showsCached: false, factsLine: "" };
}

/** One fixed slot per personal symbol. Unknown or newer records stay untouched. */
export function sourceMarks(owner: { id: string; nativeBinding?: string }) {
  const viewer = viewerLocal("source-marks");
  if (!viewer || viewer.id !== owner.id || viewer.binding !== owner.nativeBinding) return null;
  let raw: string | null;
  let values: string[];
  try {
    raw = localStorage.getItem(viewer.key);
    if (!viewer.current() || (raw && raw.length > 128)) return null;
    const list = raw === null ? marks.map(() => "off") : JSON.parse(raw);
    if (!Array.isArray(list) || list.length !== marks.length || !list.every(v => markOptions.includes(v))) return null;
    values = list;
  } catch { return null; }
  let retired = false;
  const current = (): boolean => {
    if (retired) return false;
    try {
      if (viewer.current() && localStorage.getItem(viewer.key) === raw && viewer.current()) return true;
    } catch { /* A failed read retires the old controls. */ }
    retired = true;
    return false;
  };
  return {
    choices: () => current() ? values.slice() : null,
    save(index: number, value: string): boolean {
      if (!Number.isInteger(index) || index < 0 || index >= marks.length || !markOptions.includes(value)) return false;
      const next = values.slice();
      next[index] = value;
      const text = next.every(v => v === "off") ? null : JSON.stringify(next);
      if (!current()) return false;
      try {
        if (text === null) localStorage.removeItem(viewer.key);
        else localStorage.setItem(viewer.key, text);
        raw = text;
        if (!current()) return false;
        values = next;
        return true;
      } catch { return false; }
    },
  };
}

// The page may still be mounted while its replacement waits for fresh manifests.
export function onMarkChange(check: () => void): void {
  if (typeof window === "undefined") return;
  onSessionAuthority(check);
  window.addEventListener?.("vortx:profile-changed", check);
  window.addEventListener?.("vortx:addons-changed", check);
  window.addEventListener?.("storage", event => {
    if (viewerStorageChanged(event) || event.key === "vortx.session.v1" || event.key?.startsWith("vortx.web.source-marks.")) check();
  });
}
