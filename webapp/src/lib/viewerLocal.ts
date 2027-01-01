import { canonicalJSONHashSync } from "./nativeProfileEvents";
import { activeProfile, localCaptionPresetsKey, localGlossaryKey, localRecommendationSlot, movieCountSlot } from "./profiles";
import { captionStyleProfile } from "./store";
import { browserUpNextSlot, retainedPlaybackRevision, seriesLocalKey } from "./profiles";
import { canDisplaySavedPosters, captureSessionOwnership, sessionOwner } from "./vault";

// A sync can redraw a different row or confirm the current viewer for the first
// time. Compare the selection at dispatch, so a later return cannot revive it.
type Selection = Omit<NonNullable<ReturnType<typeof captionStyleProfile>>, "slot">;

function syncIdentity(profile: Selection, revision: number, account?: string, event?: Event) {
  try {
    // Reuse the caller's verified selection. activeProfile() would read the active
    // key again and populate a fallback roster even for a read-only guest.
    let slot: string | null, badge: string | undefined, held: number | undefined;
    if (account && !profile.nativeScope) {
      const rows = JSON.parse(localStorage.getItem("vortx.web.profiles.v1") ?? "null");
      if (!Array.isArray(rows)) return;
      const matching = rows.filter(row => row?.id === profile.id);
      if (matching.length !== 1 || matching[0].kids || matching[0].restricted ||
          (rows[0]?.id === profile.id) !== profile.owner) return;
      badge = rows[0]?.badgeAccount;
      const browser = browserUpNextSlot(profile.id);
      slot = browser ?? matching[0].recommendationSlot ?? "";
      // The first account confirmation can grant an existing slot. Library
      // updates alone never change the rights of an already ungranted viewer.
      if (slot === "retired") held = retainedPlaybackRevision(profile.id);
      if (event && !browser && held === undefined && !(slot === "retired" && event.type === "vortx:addons-changed" &&
          (event as CustomEvent).detail.libraryOnly === true) && localRecommendationSlot(profile.id) !== slot) return;
    } else {
      slot = localRecommendationSlot(profile.id);
      if (slot === null) return;
    }
    return JSON.stringify([revision, account, profile.nativeScope, profile.id,
      profile.owner, profile.binding, badge, slot, held]);
  } catch { return; }
}

// Only an exact extension of the installed list can reuse its existing grants.
// A late event for a removal followed by reinstallation must still revoke them.
function appendedInstallations(event: StorageEvent): boolean {
  const { key, oldValue, newValue } = event;
  if (key !== "vortx.web.addons.v1" || !oldValue || !newValue || localStorage.getItem(key) !== newValue) return false;
  const before = JSON.parse(oldValue), after = JSON.parse(newValue);
  return Array.isArray(before) && before.length > 0 && Array.isArray(after) && before.length < after.length &&
    after.every(url => typeof url === "string" && url.trim()) && new Set(after).size === after.length &&
    before.every((url, index) => after[index] === url);
}

export function viewerRefresh(retire: () => void, installations?: (search: boolean) => string[], reordered?: () => void) {
  let original: string | undefined;
  let childPlayback: (() => boolean) | undefined;
  // Hold only opaque identities here. Each captured reader can use only
  // the transports it started with. Removing and re-adding one rotates its
  // identity without invalidating older readers that never admitted it.
  type Roster = Map<string, object>;
  const grants = new Map<boolean, Roster>();
  const digest = (urls: string[]) => [...new Set(urls)].map(url => canonicalJSONHashSync(url, "installed-refresh-v1"));
  const same = (a: Roster, b: string[]) => a.size === b.length && [...a.keys()].every((id, i) => id === b[i]);
  const issue = (ids: string[], before?: Roster): Roster => new Map(ids.map(id => [id, before?.get(id) ?? {}]));
  function revalidate() {
    if (installations) for (const [search, before] of grants) {
      const now = digest(installations(search));
      if (same(before, now)) continue;
      if (!reordered) return false;
      reordered();
      grants.set(search, issue(now, before));
    }
    return true;
  }
  const revoke = () => {
    original = undefined;
    childPlayback = undefined;
    grants.clear();
    retire();
  };
  return {
    capture(profile: Selection, revision: number, account?: string, urls?: string[], search = false, child?: () => boolean) {
      // Only a title the child opened explicitly can carry a playback grant.
      // The account keeps that grant in memory and revokes it on any change in access.
      const now = child ? JSON.stringify(["child", revision, account, profile.id]) : syncIdentity(profile, revision, account);
      const stamp = urls && digest(urls);
      if ((childPlayback && !childPlayback()) || (original !== undefined && original !== now) ||
          (stamp && grants.has(search) && !same(grants.get(search)!, stamp))) revoke();
      original = now;
      childPlayback = child;
      if (!stamp) return;
      const held = grants.get(search) ?? issue(stamp);
      grants.set(search, held);
      return (transport?: string) => {
        const active = grants.get(search);
        if (transport !== undefined) {
          const [id] = digest([transport]);
          return held.has(id) && active?.get(id) === held.get(id);
        }
        return active === held || !!active && [...held].every(([id, token]) => active.get(id) === token);
      };
    },
    changed(event: Event) {
      try {
        let preserve = installations && event.type === "storage" && appendedInstallations(event as StorageEvent);
        if (typeof CustomEvent !== "undefined" && event instanceof CustomEvent) {
          const detail = event.detail;
          preserve = detail && Object.keys(detail).length === 1 &&
            (event.type === "vortx:profile-changed" ? detail.fromSync === true :
              event.type === "vortx:addons-changed" && typeof detail.libraryOnly === "boolean");
        }
        if (original && preserve) {
          const { session, revision } = sessionOwner();
          const profile = captionStyleProfile(session?.account.id);
          const sameViewer = childPlayback ? childPlayback() : profile &&
            syncIdentity(profile, revision, session?.account.id, event) === original;
          if (sameViewer && canDisplaySavedPosters(revision) && revalidate()) return;
        }
      } catch { /* A failed read also retires the original grant. */ }
      revoke();
    },
  };
}

// A visible A → B → A change must retire A's old controls even before a storage event arrives.
let profileGeneration = 0;
let observed: string | null = null;
// Compare both event snapshots, not just today's selected id. A delayed
// switch away and back must still invalidate every previous reader.
export function preservesProfileRoster(event: StorageEvent): boolean {
  const { key, oldValue, newValue } = event;
  if (key !== "vortx.web.profiles.v1" || !oldValue || !newValue) return false;
  try {
    if (localStorage.getItem(key) !== newValue) return false;
    const before = JSON.parse(oldValue), after = JSON.parse(newValue);
    if (!Array.isArray(before) || !before.length || !Array.isArray(after) || before.length > after.length ||
        !after.every(row => typeof row?.id === "string" && row.id.trim() && typeof row.name === "string") ||
        new Set(after.map(row => row.id)).size !== after.length) return false;
    return before.every((row, i) => {
      const next = after[i];
      if (typeof row?.id !== "string" || !row.id || typeof row.name !== "string" ||
          typeof next?.name !== "string" || (row.avatar !== undefined && typeof row.avatar !== "string") ||
          (next.avatar !== undefined && typeof next.avatar !== "string")) return false;
      return JSON.stringify({ ...row, name:next.name, avatar:next.avatar }) === JSON.stringify(next);
    });
  } catch { return false; }
}

export function viewerStorageChanged(event: StorageEvent): boolean {
  const key = event.key;
  if (key === "vortx.web.profiles.v1") return !preservesProfileRoster(event);
  return key === null || key === "vortx.web.activeProfile.v1" || key?.startsWith("vortx.web.activeProfile.v1.");
}

const refresh = viewerRefresh(() => profileGeneration++);
if (typeof window !== "undefined") {
  window.addEventListener?.("vortx:profile-changed", refresh.changed);
  // Events can arrive after the selection already switched back. Retire before mounted views refresh.
  window.addEventListener?.("storage", event => { if (viewerStorageChanged(event)) profileGeneration++; });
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
  refresh.capture(profile, revision, accountId);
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
  const browser = namespace === "up-next" ? browserUpNextSlot(profile.id) : null;
  const readSlot = browser ? browserUpNextSlot :
    display || namespace === "cinema-intro" || guarded ? movieCountSlot : localRecommendationSlot;
  const slot = scoped ? readSlot(profile.id) : undefined;
  if (slot === null) return null;
  const hash = canonicalJSONHashSync([accountId ?? null, profile.id, profile.binding ?? null, profile.slot], namespace + "-v1");
  return {
    id: profile.id, binding: profile.binding, slot,
    // Keep the purgeable slot stable. A reset can reuse the account, profile and binding IDs.
    localOwner: generationBound && session
      ? canonicalJSONHashSync([hash, Array.from(session.dataKey)], namespace + "-owner-v1") : undefined,
    key: browser ? "vortx.web.up-next.browser." + browser : namespace === "service-health" ? hash + "." + slot : reading ? (profile.binding ? slot + ".reading" : localGlossaryKey(accountId, profile.id)) :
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
