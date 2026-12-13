import { canonicalJSONHashSync } from "./nativeProfileEvents";
import { sourcePreferenceProfile } from "./store";
import { canDisplaySavedPosters, sessionOwner } from "./vault";

/** Only canonical series IDs with a corroborating episode route may create a slot.
 *  A supplied title, playback URL or subtitle ID must never become a storage key. */
export function seriesSubtitles(item: { type: string; id: string; resumeId?: string } | undefined,
  episode: { season?: number; episode?: number } | undefined, ownsPlay: () => boolean) {
  const season = episode?.season, number = episode?.episode;
  if (item?.type !== "series" || typeof item.id !== "string" ||
      !/^(?:tt\d{7,10}|tmdb:(?:(?:tv|show|series):)?[1-9]\d{0,9}|(?:kitsu|anilist|mal|anidb):[1-9]\d{0,9})$/.test(item.id) ||
      typeof season !== "number" || !Number.isInteger(season) || season < 0 || season > 9999 ||
      typeof number !== "number" || !Number.isInteger(number) || number <= 0 || number > 9999 ||
      item.resumeId !== item.id + ":" + season + ":" + number) return;
  try {
    const { session, revision } = sessionOwner();
    const viewer = () => {
      if (!ownsPlay() || !canDisplaySavedPosters(revision)) return;
      const profile = sourcePreferenceProfile(session?.account.id);
      if (profile) return canonicalJSONHashSync([session?.account.id ?? null, profile.id, profile.binding ?? null], "series-viewer-v1");
    };
    const binding = viewer();
    if (!binding) return;
    const storage = "vortx.web.series-subs.v1." + binding;
    const show = canonicalJSONHashSync([binding, item.id], "series-title-v1");
    let raw = localStorage.getItem(storage);
    if (raw && raw.length > 16384) return;
    const rows = raw === null ? [] : JSON.parse(raw);
    if (!Array.isArray(rows) || rows.length > 100 || rows.some(pair => !Array.isArray(pair) || pair.length !== 2 ||
        pair.some(value => typeof value !== "string" || !/^[a-f0-9]{64}$/.test(value)))) return;
    let choices = new Map<string, string>(rows);
    if (choices.size !== rows.length) return;
    let retired = false;
    function current() {
      if (retired) return false;
      try {
        if (viewer() === binding && localStorage.getItem(storage) === raw) return true;
      } catch { /* An unavailable viewer cannot own a remembered choice. */ }
      retired = true;
      return false;
    }
    return {
      current, get choice() { return current() ? choices.get(show) : undefined; },
      track(identity: readonly string[]) { return canonicalJSONHashSync([show, ...identity], "series-subtitle-v1"); },
      save(choice: string | null) {
        if (!current() || (choice !== null && !/^[a-f0-9]{64}$/.test(choice))) return false;
        const next = new Map(choices);
        next.delete(show);
        if (choice) next.set(show, choice);
        const rows = [...next].slice(-100);
        const text = rows.length ? JSON.stringify(rows) : null;
        try {
          if (text === null) localStorage.removeItem(storage);
          else localStorage.setItem(storage, text);
          if (viewer() !== binding || localStorage.getItem(storage) !== text) return false;
          choices = new Map(rows);
          raw = text;
          return true;
        } catch { return false; }
      },
    };
  } catch { return; }
}
