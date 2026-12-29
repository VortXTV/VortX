import { canonicalJSONHashSync } from "./nativeProfileEvents";
import { CODEC_FACETS, NO_QUICK_FILTERS, RANGE_FACETS, type SourceQuickFilters } from "./sourceQuickFilters";
import { sessionOwner } from "./vault";
import { viewerLocal } from "./viewerLocal";

// The web list has two reported facets. No search, provider, compatibility estimate or cache assertion persists.
function valid(filters: SourceQuickFilters): boolean {
  return !!filters && Object.keys(filters).length === 3 && filters.cache === "all" &&
    (filters.range === null || RANGE_FACETS.some(option => option.id === filters.range)) &&
    (filters.codec === null || CODEC_FACETS.some(option => option.id === filters.codec));
}

/** A settings switch and a source list can only change the original viewer's current record. */
export function sourceFilterMemory(profile: {id: string; nativeBinding?: string; kids?: boolean; restricted?: boolean}) {
  if (profile.kids || profile.restricted) return null;
  const viewer = viewerLocal("source-filters");
  if (!viewer || viewer.id !== profile.id || viewer.binding !== profile.nativeBinding) return null;
  try {
    const { session } = sessionOwner();
    if (session && (!(session.dataKey instanceof Uint8Array) || session.dataKey.length !== 32)) return null;
    const owner = canonicalJSONHashSync([viewer.key, viewer.slot, session ? Array.from(session.dataKey) : null],
      "source-filters-viewer-v1");
    let raw = localStorage.getItem(viewer.key);
    if (!viewer.current() || (raw && raw.length > 256)) return null;
    const saved = raw === null ? null : JSON.parse(raw);
    if (raw !== null && (saved?.version !== 1 || typeof saved.owner !== "string" ||
        Object.keys(saved).length !== 3 || (saved.filters !== false && !valid(saved.filters)))) return null;
    let selection: SourceQuickFilters | false = saved?.owner === owner ? saved.filters : NO_QUICK_FILTERS;
    let retired = false;
    const current = () => {
      if (retired) return false;
      try { if (viewer.current() && localStorage.getItem(viewer.key) === raw && viewer.current()) return true; }
      catch { /* Stale controls stay retired if storage recovers. */ }
      retired = true;
      return false;
    };
    const write = (value: SourceQuickFilters | false) => {
      if (!current()) return false;
      try {
        const next = JSON.stringify({ version: 1, owner, filters: value });
        localStorage.setItem(viewer.key, next);
        raw = next;
        if (!current()) return false;
        selection = value;
        return true;
      } catch { return false; }
    };
    return {
      get enabled() { return selection !== false && current(); },
      filters(): SourceQuickFilters { return current() && selection ? selection : NO_QUICK_FILTERS; },
      toggle: () => write(selection === false ? NO_QUICK_FILTERS : false),
      save: (filters: SourceQuickFilters) => selection !== false && valid(filters) &&
        write({ cache: "all", range: filters.range, codec: filters.codec }),
    };
  } catch { return null; }
}
