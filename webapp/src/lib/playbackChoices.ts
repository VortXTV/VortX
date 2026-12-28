import type { viewerLocal } from "./viewerLocal";

export const playbackOptions = ["linger", "contrast", "frames"] as const;
export type PlaybackOption = typeof playbackOptions[number];

/** Only these overrides belong to the check. Undo removes one override, so it can never
 * restore a stale settings snapshot, alter a permission or change the user's source filters.
 * Keep an empty revision after undo so an old review cannot overwrite an intervening edit. */
export function playbackChoices(viewer: ReturnType<typeof viewerLocal>) {
  if (!viewer) return;
  try {
    const raw = localStorage.getItem(viewer.key);
    if (!viewer.current() || (raw && raw.length > 128)) return;
    const { revision, applied } = raw === null ? { revision: 0, applied: [] } : JSON.parse(raw);
    if (!Number.isSafeInteger(revision) || revision < 0 || revision >= Number.MAX_SAFE_INTEGER ||
        !Array.isArray(applied) || new Set(applied).size !== applied.length ||
        !applied.every(key => playbackOptions.includes(key)) ||
        (raw !== null && JSON.stringify({ revision, applied }) !== raw)) return;
    const active = new Set<PlaybackOption>(applied);
    return {
      active,
      save(next: Set<PlaybackOption>) {
        try {
          if (!viewer.current() || localStorage.getItem(viewer.key) !== raw || !viewer.current()) return false;
          const value = JSON.stringify({ revision: revision + 1, applied: playbackOptions.filter(key => next.has(key)) });
          localStorage.setItem(viewer.key, value);
          return viewer.current() && localStorage.getItem(viewer.key) === value && viewer.current();
        } catch { return false; }
      },
    };
  } catch { return; }
}
