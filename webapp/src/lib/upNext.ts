import { viewerLocal } from "./viewerLocal";
import type { Video } from "./types";

export const upNextLabels = {
  autoplay: "Autoplay next episode",
  title: "Up next title",
  description: "Up next description",
  artwork: "Up next artwork",
  countdown: "Up next countdown",
  compact: "Compact Up next prompt",
};
export type UpNextField = keyof typeof upNextLabels;
type Preferences = Record<UpNextField, boolean>;
const defaults: Preferences = { autoplay: true, title: true, description: true, artwork: true, countdown: true, compact: false };
const privateDefaults: Preferences = { ...defaults, autoplay: false, title: false, description: false, artwork: false };

function preferences(raw: string | null): Preferences {
  if (raw === null) return defaults;
  try {
    const saved = raw.length <= 160 && JSON.parse(raw);
    if (saved && Object.keys(saved).length === Object.keys(defaults).length &&
        Object.keys(defaults).every(key => typeof saved[key] === "boolean")) return saved;
  } catch { /* An unreadable record cannot authorise playback or disclose details. */ }
  return privateDefaults;
}

/** A switch belongs to the displayed record. A running episode can see withdrawals
 * immediately but cannot inherit another viewer's preferences. */
export function upNextSettings(id: string, binding?: string) {
  try {
    const viewer = viewerLocal("up-next");
    if (!viewer || viewer.id !== id || viewer.binding !== binding) return null;
    const raw = localStorage.getItem(viewer.key);
    if (!viewer.current()) return null;
    const values = preferences(raw);
    return {
      values,
      read() {
        try {
          const latest = localStorage.getItem(viewer.key);
          return viewer.current() ? latest === raw ? values : preferences(latest) : null;
        } catch { return null; }
      },
      toggle(field?: string) {
        if (!field || !Object.prototype.hasOwnProperty.call(defaults, field)) return false;
        try {
          if (!viewer.current() || localStorage.getItem(viewer.key) !== raw || !viewer.current()) return false;
          const next = JSON.stringify({ ...values, [field]: !values[field as UpNextField] });
          localStorage.setItem(viewer.key, next);
          return localStorage.getItem(viewer.key) === next && viewer.current();
        } catch { return false; }
      },
    };
  } catch { return null; }
}

export interface UpNextCard {
  code: string;
  title?: string;
  description?: string;
  artwork?: string;
  countdown: boolean;
  compact: boolean;
  autoplay: boolean;
}

export interface UpNext {
  read(): UpNextCard | null;
  automatic(): boolean;
  choose(current?: () => boolean): void;
}

/** Only display fields cross the control boundary. No hidden thumbnail request,
 * title attribute, alt text or announcement can recover a concealed field. */
export function upNextCard(video: Video, settings: Preferences, readable: boolean): UpNextCard {
  const { countdown, compact, autoplay } = settings;
  const card: UpNextCard = { code: `S${video.season}E${video.episode}`, countdown, compact, autoplay };
  if (!readable) return card;
  if (settings.title) card.title = (video.title || video.name)?.trim().slice(0, 160);
  if (settings.description) card.description = (video.overview || video.description)?.trim().slice(0, 320);
  if (settings.artwork && video.thumbnail && video.thumbnail.length <= 2048) {
    try {
      const url = new URL(video.thumbnail);
      if (url.protocol === "https:" && !url.username && !url.password) card.artwork = url.href;
    } catch { /* A bad still must not hide the actions. */ }
  }
  return card;
}
