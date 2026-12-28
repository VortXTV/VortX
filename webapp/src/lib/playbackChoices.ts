import type { viewerLocal } from "./viewerLocal";

export const playbackOptions = ["linger", "contrast", "frames"] as const;
export type PlaybackOption = typeof playbackOptions[number];
export const previewDensities = ["off", "light", "standard", "dense"] as const;
export const previewDelays = [0, 250, 500, 1000] as const;
export type PreviewSettings = { density: typeof previewDensities[number]; delay: typeof previewDelays[number] };
const defaults: PreviewSettings = { density: "standard", delay: 0 };

function valid(value: PreviewSettings): boolean {
  return !!value && previewDensities.includes(value.density) && previewDelays.includes(value.delay) &&
    JSON.stringify({ density: value.density, delay: value.delay }) === JSON.stringify(value);
}

/** The check and seek controls share this viewer's existing device-only slot. Undo removes
 *  only the checked override and preserves preview choices. A stale review cannot overwrite
 *  an intervening edit. Old records without preview choices keep instant local previews. */
export function playbackChoices(viewer: ReturnType<typeof viewerLocal>) {
  if (!viewer) return;
  try {
    const raw = localStorage.getItem(viewer.key);
    if (!viewer.current() || (raw && raw.length > 160)) return;
    const { revision, applied, previews } = raw === null ? { revision: 0, applied: [] } : JSON.parse(raw);
    if (!Number.isSafeInteger(revision) || revision < 0 || revision >= Number.MAX_SAFE_INTEGER ||
        !Array.isArray(applied) || new Set(applied).size !== applied.length ||
        !applied.every(key => playbackOptions.includes(key)) || (previews !== undefined && !valid(previews)) ||
        (raw !== null && JSON.stringify({ revision, applied, previews }) !== raw)) return;
    const active = new Set<PlaybackOption>(applied);
    const selected: PreviewSettings = previews ?? defaults;
    const current = () => viewer.current() && localStorage.getItem(viewer.key) === raw && viewer.current();
    const save = (next: Set<PlaybackOption>, settings: PreviewSettings | undefined) => {
      try {
        if (!current()) return false;
        const value = JSON.stringify({ revision: revision + 1, applied: playbackOptions.filter(key => next.has(key)), previews: settings });
        localStorage.setItem(viewer.key, value);
        return viewer.current() && localStorage.getItem(viewer.key) === value && viewer.current();
      } catch { return false; }
    };
    return {
      active,
      previews: { ...selected },
      current,
      save: (next: Set<PlaybackOption>) => save(next, previews),
      tune(field: "density" | "delay", value?: string) {
        const next = field === "density" ? { ...selected, density: previewDensities.find(v => v === value) } :
          { ...selected, delay: previewDelays.find(v => String(v) === value) };
        if (next.density === undefined || next.delay === undefined) return false;
        return save(active, { density: next.density, delay: next.delay });
      },
    };
  } catch { return; }
}
