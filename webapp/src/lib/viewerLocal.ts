import { canonicalJSONHashSync } from "./nativeProfileEvents";
import { localRecommendationSlot } from "./profiles";
import { captionStyleProfile } from "./store";
import { seriesLocalKey } from "./profiles";
import { canDisplaySavedPosters, captureSessionOwnership, sessionOwner } from "./vault";

// A visible A → B → A change must retire A's old controls even before a storage event arrives.
let profileGeneration = 0;
let observed: string | null = null;
export function viewerStorageChanged(event: StorageEvent): boolean {
  const key = event.key;
  return key === null || key === "vortx.web.profiles.v1" || key === "vortx.web.activeProfile.v1" ||
    key?.startsWith("vortx.web.activeProfile.v1.");
}

if (typeof window !== "undefined") {
  window.addEventListener("vortx:profile-changed", () => { profileGeneration++; });
  // Events can arrive after the selection already switched back. Retire before mounted views refresh.
  window.addEventListener("storage", event => { if (viewerStorageChanged(event)) profileGeneration++; });
}

function observe(identity: string | null) {
  if (identity !== observed) profileGeneration++;
  observed = identity;
}

/** Device-only preferences share one positive profile selection, including the account projection's
 *  binding and storage slot. Keep the original caption digest intact, with a distinct domain for each preference. */
export function viewerLocal(namespace: "episode-choices" | "home.hidden" | "episode-alerts" | "caption-style" | "playback-rate" | "source-starts" | "source-marks" | "saved-moments" | "playback-sample" | "playback-choices" | "bad-source-auto-retry" | "auto-skip-kinds" | "theme-colours" | "source-badges" | "player-actions" | "settings-order" | "advisories") {
  const { session, revision, mode } = sessionOwner();
  if (mode === "blocked") { observe(null); return null; }
  const accountId = session?.account.id;
  const owns = session ? captureSessionOwnership(session) : () => mode === "guest" && canDisplaySavedPosters(revision);
  function selection() {
    const before = profileGeneration;
    try {
      const profile = captionStyleProfile(accountId);
      if (profile && owns()) {
        const live = sessionOwner();
        if (before === profileGeneration && live.revision === revision && live.mode === mode && live.session?.account.id === accountId) {
          observe(JSON.stringify([mode, revision, accountId, profile.id, profile.binding, profile.slot]));
          return profile;
        }
      }
    } catch { /* An unreadable selection also retires previously visible controls. */ }
    observe(null);
    return null;
  }
  const profile = selection();
  if (!profile) return null;
  const generation = profileGeneration;
  if (namespace === "episode-choices" && session && !session.dataKey?.length) return null;
  const choice = namespace === "playback-choices" || namespace === "advisories";
  const slot = choice ? localRecommendationSlot(profile.id) : undefined;
  if (slot === null) return null;
  const hash = canonicalJSONHashSync([accountId ?? null, profile.id, profile.binding ?? null, profile.slot], namespace + "-v1");
  return {
    id: profile.id, binding: profile.binding, slot,
    key: namespace === "episode-choices" ? seriesLocalKey(namespace, session, profile.id, profile.binding) :
      choice && profile.binding ? slot + (namespace === "advisories" ? ".advisories" : ".choices") : "vortx.web." + namespace + "." + hash,
    current() {
      return generation === profileGeneration && !!selection() && (!choice || localRecommendationSlot(profile.id) === slot) &&
        generation === profileGeneration;
    },
  };
}
