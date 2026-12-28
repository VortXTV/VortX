import { canonicalJSONHashSync as digest } from "./nativeProfileEvents";
import { sessionOwner } from "./vault";

const base = "vortx.web.season-subtitles.v1.";
const prefix = (account?: string) => base + digest(account?.toLowerCase() ?? null, "season-caption-account-v1") + ".";

export function seasonSubtitleSlot(account: string | undefined, id: string, binding?: string, selection?: string) {
  const viewer = binding ? [id, binding, selection] : [id, null];
  return prefix(account) + (binding ? "native." : "local.") + digest(viewer, "season-caption-viewer-v1") + ".";
}

function removeSlots(start: string, keep = new Set<string>()) {
  try {
    for (let i = localStorage.length - 1; i >= 0; --i) {
      const key = localStorage.key(i);
      if (!key?.startsWith(start) || keep.has(key.slice(0, key.lastIndexOf(".") + 1))) continue;
      try { localStorage.removeItem(key); } catch { /* Other copies may still be removable. */ }
    }
  } catch { /* Never delay a profile or account change. */ }
}

/** Changing accounts, including adopting a guest browser, retires every device copy. */
export function purgeSeasonSubtitles() { removeSlots(base); }

export function forgetSeasonSubtitles(id: string) {
  removeSlots(seasonSubtitleSlot(sessionOwner().session?.account.id, id));
}

export function retireSeasonSubtitles(account: string, roster: { id: string; nativeBinding?: string; recommendationSlot?: string }[]) {
  const keep = new Set<string>();
  for (const { id, nativeBinding, recommendationSlot } of roster) {
    if (nativeBinding && recommendationSlot) keep.add(seasonSubtitleSlot(account, id, nativeBinding, recommendationSlot));
  }
  removeSlots(prefix(account) + "native.", keep);
}
