import { canonicalJSONHashSync } from "./nativeProfileEvents";
import { activeProfile, localCaptionPresetsKey, localGlossaryKey, localRecommendationSlot, movieCountSlot } from "./profiles";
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
export function viewerLocal(namespace: "music" | "player-display" | "view-layout" | "detail-view" | "night-sound" | "offline" | "live-recordings" | "cinema-intro" | "episode-choices" | "episode-links" | "title-skips" | "home.hidden" | "episode-alerts" | "caption-style" | "caption-presets" | "playback-rate" | "source-starts" | "source-marks" | "saved-moments" | "playback-sample" | "playback-choices" | "up-next" | "post-play" | "bad-source-auto-retry" | "auto-skip-kinds" | "theme-colours" | "source-badges" | "source-shortlist" | "source-filters" | "player-actions" | "playback-shortcuts" | "settings-order" | "advisories" | "player-posters" | "season-subtitles" | "scene-care" | "caption-reading" | "track-preferences" | "service-health") {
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
  const generationBound = namespace === "caption-presets" || namespace === "night-sound";
  if ((namespace === "detail-view" || namespace === "episode-choices" || generationBound) && session && !session.dataKey?.length) return null;
  const reading = namespace === "caption-reading";
  const presets = namespace === "caption-presets";
  const choice = presets || namespace === "night-sound" || namespace === "track-preferences" || namespace === "up-next" || namespace === "cinema-intro" || namespace === "playback-shortcuts" || reading || namespace === "source-shortlist" || namespace === "source-filters" || namespace === "post-play" || namespace === "scene-care" || namespace === "playback-choices" || namespace === "advisories" || namespace === "player-posters";
  const series = namespace === "title-skips" || namespace === "view-layout" || namespace === "episode-links";
  const guarded = series || namespace === "music";
  const display = namespace === "player-display";
  if (display && session?.dataKey?.length !== 32 || guarded && session && session.dataKey?.length !== 32) return null;
  const scoped = display || choice || guarded || namespace === "service-health";
  const readSlot = display || namespace === "cinema-intro" || guarded ? movieCountSlot : localRecommendationSlot;
  const slot = scoped ? readSlot(profile.id) : undefined;
  if (slot === null) return null;
  const hash = canonicalJSONHashSync([accountId ?? null, profile.id, profile.binding ?? null, profile.slot], namespace + "-v1");
  return {
    id: profile.id, binding: profile.binding, slot,
    // Keep the purgeable slot stable. A reset can reuse the account, profile and binding IDs.
    localOwner: generationBound && session
      ? canonicalJSONHashSync([hash, Array.from(session.dataKey)], namespace + "-owner-v1") : undefined,
    key: namespace === "service-health" ? hash + "." + slot : reading ? (profile.binding ? slot + ".reading" : localGlossaryKey(accountId, profile.id)) :
      presets ? (profile.binding ? slot + ".caption-presets" : localCaptionPresetsKey(accountId, profile.id)) :
      namespace === "detail-view" || namespace === "episode-choices" || series ? seriesLocalKey(namespace, session, profile.id, profile.binding) :
      choice && profile.binding ? slot + (namespace === "night-sound" ? ".sound" : namespace === "track-preferences" ? ".tracks" : namespace === "up-next" ? ".up-next" : namespace === "cinema-intro" ? ".cinema-intro" : namespace === "playback-shortcuts" ? ".shortcuts" : namespace === "source-shortlist" ? ".shortlist" : namespace === "source-filters" ? ".filters" : namespace === "post-play" ? ".post-play" : namespace === "scene-care" ? ".scenes" : namespace === "advisories" ? ".advisories" : namespace === "player-posters" ? ".posters" : ".choices") : "vortx.web." + namespace + "." + hash,
    current() {
      return generation === profileGeneration && !!selection() && (!scoped || readSlot(profile.id) === slot) &&
        generation === profileGeneration;
    },
  };
}

/** A device override for this viewer. Auto follows the native preference without editing it. */
export function playerPosterSetting() {
  const viewer = viewerLocal("player-posters");
  if (!viewer) return null;
  const profile = activeProfile();
  if (viewer.id !== profile.id || viewer.binding !== profile.nativeBinding) return null;
  try {
    const raw = localStorage.getItem(viewer.key);
    if (!viewer.current()) return null;
    const value = raw === "landscape" || raw === "portrait" ? raw : "auto";
    const landscape = value === "landscape" || value === "auto" && !!viewer.binding && profile.nativeLandscapeCards === true;
    return { value, landscape, save(next?: string) {
      try {
        if (!viewer.current() || localStorage.getItem(viewer.key) !== raw || !viewer.current()) return false;
        if (next === "auto") localStorage.removeItem(viewer.key);
        else if (next === "landscape" || next === "portrait") localStorage.setItem(viewer.key, next);
        else return false;
        return localStorage.getItem(viewer.key) === (next === "auto" ? null : next) && viewer.current();
      } catch { return false; }
    } };
  } catch { return null; }
}
