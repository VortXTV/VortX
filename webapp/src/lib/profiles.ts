// Local per-device profiles - the web twin of the Apple app's Profiles. Each profile keeps its own look
// (accent, background, text size) and languages; switching a profile applies them live. This MVP layer
// sits ON TOP of lib/settings.ts (the live applied layer): switching loads a profile's snapshot into the
// active Settings, and editing a look/language setting while a profile is active saves back to it. Stored
// locally (localStorage); the account-synced roster (doc.vortx.profiles) + per-profile library + PIN are
// the next phases. No engine, no account dependency - works signed out.

import { getSettings, applySettingsSnapshot, onSettingsChange, type Settings, type Background, type SubtitlesMode } from "./settings";
import { BADGE_DEFAULTS, BADGE_KEYS, PROFILE_BADGE_SYNC, badgeSettings, badgeLookFromProfile, profileBadgeFields, type BadgeSettings } from "./sourceBadgeSettings";
import { canonicalJSONHashSync } from "./nativeProfileEvents";
import { nativeLandscapeCards, recommendationRestricted } from "./nativeSyncProjection";
import { SUBTITLE_TIMING_STORE_KEY } from "./subtitleTimingContract";
import { liveTimeKeys } from "./liveWatchTime";
import { forgetLiveProfile, localAgendaKey, nativeAgendaKey, removeLiveSlot } from "./liveGuide";
import { forgetSeasonSubtitles, retireSeasonSubtitles } from "./seasonSubtitleStore";
import { forgetAccountHistory, forgetLocalHistory, movieCountKeys } from "./watchHistoryDevice";
import { canDisplaySavedPosters, captureSessionOwnership, sessionOwner, type Session } from "./vault";

/** The subset of Settings a profile owns (its "look" + preferred languages). */
type ProfileLook = BadgeSettings & Pick<Settings, "accentID" | "background" | "textScale" | "audioLang" | "subtitleLang" | "subtitlesMode">;

export interface Profile {
  id: string;
  name: string;
  avatar: string; // a single emoji glyph
  look: ProfileLook;
  /** Native PIN/parental enforcement is unavailable here; never open that profile's resources. */
  restricted?: boolean;
  kids?: boolean;
  /** Credential-free native account-binding revision; local look intent never crosses a rebind. */
  nativeBinding?: string;
  nativeBadgeRevision?: number;
  nativeLandscapeCards?: boolean;
  /** The legacy roster reuses its local owner ID between accounts. Only its owner holds this digest. */
  badgeAccount?: string;
  /** Device-only identity of the local or bound viewer for hidden recommendations. */
  recommendationSlot?: string;
  /** Last roster confirmed this device may play, even without a writable settings slot. */
  playbackOnly?: true;
  /** The remote main can change behind a fixed local ID. Contains no PIN or policy data. */
  playbackMain?: string;
}

export const PROFILE_AVATARS = [
  "🦊", "🐼", "🐨", "🐯", "🦁", "🐸", "🐙", "🦄", "🐲", "🌸", "⚡", "🎬", "🎮", "🍿", "🚀", "👾",
] as const;

const KEY = "vortx.web.profiles.v1";
const ACTIVE_KEY = "vortx.web.activeProfile.v1";
const NATIVE_LOOK_DEFAULTS: ProfileLook = { ...BADGE_DEFAULTS, accentID: "ember", background: "warm", textScale: 1, audioLang: "", subtitleLang: "", subtitlesMode: "always" };

const listeners = new Set<() => void>();
let nativeLookPusher: ((profileId: string, binding: string, patch: Partial<ProfileLook>) => void) | undefined;
export function registerNativeLookSyncPusher(pusher: typeof nativeLookPusher): void { nativeLookPusher = pusher; }
// A local restore or retained overlay is not a new, approved badge edit.
function writableNativeLook(look: Partial<ProfileLook>): Partial<ProfileLook> {
  const patch = { ...look };
  for (const key of BADGE_KEYS) delete patch[key];
  return patch;
}
export function pendingNativeLookIntent(profileId: string, binding: string): Partial<ProfileLook> {
  return writableNativeLook(nativeLookIntent(profileId, binding));
}
export function retireNativeLookIntent(scope: string, profileId: string, binding: string, accepted: Partial<ProfileLook>): void {
  if (nativeScope !== scope) return;
  const pending = nativeLookIntent(profileId, binding);
  for (const key of Object.keys(accepted) as (keyof ProfileLook)[]) if (pending[key] === accepted[key]) delete pending[key];
  try {
    const key = nativeLookKey(profileId, binding);
    if (Object.keys(pending).length) localStorage.setItem(key, JSON.stringify(pending)); else localStorage.removeItem(key);
  } catch { /* A live newer edit must never be retired by this receipt. */ }
}
let cache: Profile[] | null = null;
let temporaryGuest: Profile | undefined;
let nativeRoster: Profile[] | null = null;
let nativeScope = "";
const activeKey = (): string => nativeRoster ? `${ACTIVE_KEY}.${nativeScope}` : ACTIVE_KEY;
export function hasNativeProfiles(): boolean { return nativeScope !== ""; }
export function blockNativeProfiles(scope: string): void {
  nativeScope = scope;
  if (nativeRoster) nativeRoster = nativeRoster.map((profile) => ({ ...profile, restricted: true }));
}

// Retain only values actually sent for this binding. Omission, including from older
// devices, leaves the last selection in place. Imported preferences stay local.
function projectedLook(profile: { id: string; binding: string; restricted: boolean; badgeRevision?: number;
    look: Partial<ProfileLook>; pendingBadges?: Partial<BadgeSettings> }): Partial<ProfileLook> {
  const local = nativeLookIntent(profile.id, profile.binding);
  if (profile.restricted) return writableNativeLook(local);
  const key = nativeLookKey(profile.id, profile.binding) + ".received";
  let received: Partial<BadgeSettings> = {};
  try { received = badgeLookFromProfile(JSON.parse(localStorage.getItem(key) ?? "{}")); } catch { /* optional mirror */ }
  if (PROFILE_BADGE_SYNC && profile.badgeRevision !== undefined) {
    for (const field of BADGE_KEYS) {
      if (!(field in profile.look) || received[field] === profile.look[field]) continue;
      if (profile.pendingBadges?.[field] === undefined) delete local[field];
      Object.assign(received, { [field]: profile.look[field] });
    }
    try {
      const source = nativeLookKey(profile.id, profile.binding);
      if (Object.keys(local).length) localStorage.setItem(source, JSON.stringify(local));
      else localStorage.removeItem(source);
      localStorage.setItem(key, JSON.stringify(profileBadgeFields(received)));
    } catch { /* Local mirroring is optional. */ }
  }
  return { ...received, ...local };
}

type BoundViewer = { id: string; binding: string; kids?: boolean; restricted: boolean; [recommendationRestricted]?: true };
const recommendationPrefix = (scope: string) =>
  "vortx.web.home.hidden.native." + canonicalJSONHashSync(scope, "hidden-scope-v1") + ".";

function nativeRecommendationSlot(scope: string, profile: BoundViewer, roster: BoundViewer[]): string | undefined {
  const chain: [string, string][] = [];
  let row: BoundViewer | undefined = profile;
  while (row) {
    const { id, binding } = row;
    if (!binding || row.kids || row.restricted || row[recommendationRestricted] || chain.some(([seen]) => seen === id)) return;
    chain.push([id, binding]);
    let account: { kind?: string; value?: unknown } | undefined;
    try { account = JSON.parse(binding)?.account; } catch { /* Opaque local binding. */ }
    if (account?.kind !== "shared") return recommendationPrefix(scope) + canonicalJSONHashSync(chain, "hidden-binding-v1");
    const parent: unknown = account.value;
    if (typeof parent !== "string") return;
    const canonical: string = /^[a-f0-9]{8}-(?:[a-f0-9]{4}-){3}[a-f0-9]{12}$/i.test(parent) ? parent.toUpperCase() : parent;
    row = roster.find(candidate => candidate.id === canonical);
  }
}

// A roster can drop and later reuse an identical binding, even across page loads.
const failedRetirements = new Set<string>();
const shortcutModes = (base: string) => [base + ".web", base + ".tv", base + ".native"];
const localShortcutKeys = (slot: unknown[]) =>
  shortcutModes("vortx.web.playback-shortcuts." + canonicalJSONHashSync(slot, "playback-shortcuts-v1"));
export function liveLineupRetired(key: string): boolean { return failedRetirements.has(key); }

// A station policy predates personal labels. Retire only its private fields,
// keeping the established visibility rules and order in their original slot.
function retireNativeLineup(key: string, prefix: string, keep: Set<string>): void {
  try {
    const raw = localStorage.getItem(key);
    if (!raw || raw.length > 2_500_000) return;
    const saved = JSON.parse(raw);
    if (typeof saved?.stamp !== "string" || !saved.stamp.startsWith(prefix) ||
        (keep.has(saved.stamp.slice(0, -65)) && !failedRetirements.has(key))) return;
    if (localStorage.getItem(key) !== raw) return;
    if (key.includes(".groups.")) localStorage.removeItem(key);
    else {
      delete saved.stamp;
      delete saved.edits;
      localStorage.setItem(key, JSON.stringify(saved));
    }
    failedRetirements.delete(key);
  } catch {
    // Never overwrite a hide policy with a tombstone, even if storage is full.
    failedRetirements.add(key);
  }
}

export function nativeOfflineKey(slot: string, session: Session | null): string {
  const generation = canonicalJSONHashSync(session ? Array.from(session.dataKey) : null, "offline-generation-v1");
  return slot + "." + generation + ".offline";
}

export function titleChoicesRetired(key: string): boolean { return failedRetirements.has(key); }

// Never let one denied deletion prevent the others, or revive Auto on a reused binding.
function retireTitleChoices(key: string) {
  try {
    if (localStorage.getItem(key) !== null) localStorage.removeItem(key);
    failedRetirements.delete(key);
  } catch {
    failedRetirements.add(key);
    try { localStorage.setItem(key, "retired"); } catch { /* In-memory refusal stays in force. */ }
  }
}

export function offlineGrant(key: string): boolean {
  return !failedRetirements.has(key) && localStorage.getItem(key) !== "retired";
}

// Withdraw the opaque slot synchronously, even when deleting the database must
// wait for a browser transaction in another window. Never reopen by profile ID.
function retireOffline(key: string) {
  let slot: string | null = null;
  try {
    slot = localStorage.getItem(key);
    if (slot !== null) localStorage.removeItem(key);
    failedRetirements.delete(key);
  } catch {
    failedRetirements.add(key);
    try { localStorage.setItem(key, "retired"); } catch { /* Keep the grant blocked. */ }
  }
  if (slot && /^[a-f0-9]{8}-(?:[a-f0-9]{4}-){3}[a-f0-9]{12}$/.test(slot)) {
    try { indexedDB.deleteDatabase(key + "." + slot); } catch { /* The slot is already inaccessible. */ }
  }
}

function retireNativeRecommendations(scope: string, roster: Profile[]) {
  const prefix = recommendationPrefix(scope);
  const session = sessionOwner().session;
  const keep = new Set(roster.flatMap(row => row.recommendationSlot
    ? [row.recommendationSlot, nativeOfflineKey(row.recommendationSlot, session), row.recommendationSlot + ".sound", row.recommendationSlot + ".choices", row.recommendationSlot + ".advisories", row.recommendationSlot + ".post-play", row.recommendationSlot + ".shortlist", row.recommendationSlot + ".filters",
      row.recommendationSlot + ".up-next", row.recommendationSlot + ".cinema-intro", row.recommendationSlot + ".draws", row.recommendationSlot + ".tracks", row.recommendationSlot + ".posters", row.recommendationSlot + ".caption-presets", row.recommendationSlot + ".reading", row.recommendationSlot + ".scenes", nativeAgendaKey(row.recommendationSlot), nativeAgendaKey(row.recommendationSlot) + ".guide", nativeAgendaKey(row.recommendationSlot) + ".recordings", nativeAgendaKey(row.recommendationSlot) + ".stations",
      ...liveTimeKeys(nativeAgendaKey(row.recommendationSlot)), ...shortcutModes(row.recommendationSlot + ".shortcuts")] : []));
  try {
    for (let index = localStorage.length - 1; index >= 0; index--) {
      const key = localStorage.key(index);
      if (key && /^vortx\.live\.lineup\.v1\.[a-f0-9]{64}\.(?:groups\.)?[a-f0-9]{64}$/.test(key)) {
        retireNativeLineup(key, prefix, keep);
        continue;
      }
      if (!key || (!key.startsWith(prefix) && !key.startsWith(nativeAgendaKey(prefix))) ||
          (keep.has(key) && !failedRetirements.has(key))) continue;
      if (key.endsWith(".offline")) { retireOffline(key); continue; }
      try {
        removeLiveSlot(key);
        failedRetirements.delete(key);
      } catch {
        failedRetirements.add(key);
        try { localStorage.setItem(key, "retired"); } catch { /* Keep the slot unavailable in this window. */ }
      }
    }
  } catch { /* The active roster still restricts access to its own live bindings. */ }
}

// The active id alone can outlive the roster that selected it. Keep a comparison
// for an unrestricted viewer, never a copy of the roster or its permissions.
const playbackKey = (scope: string) => "vortx.web.playback-viewer.v1." + scope;
// A return to the same ID after a deliberate switch is a new viewer session.
let playbackSelection = 0;
export const playbackSelectionRevision = () => playbackSelection;
if (typeof window !== "undefined") window.addEventListener?.("storage", (event: StorageEvent) => {
  const account = sessionOwner().session?.account.id;
  if (!event.key || event.key === activeKey() ||
      account && event.key === ACTIVE_KEY + ".account." + account.toLowerCase()) playbackSelection++;
});
function rememberNativePlayback(implicitMain?: string) {
  if (!nativeRoster || !nativeScope) return;
  try {
    const active = localStorage.getItem(activeKey());
    const selected = nativeRoster.find(row => row.id === (active ?? implicitMain));
    const key = playbackKey(nativeScope);
    if (!selected || selected.restricted || selected.kids || !selected.nativeBinding || !selected.recommendationSlot) {
      // A locked or unbound viewer cannot bridge a future reload.
      try { if (localStorage.getItem(key) === null) return; }
      catch { /* Still revoke an unreadable comparison if storage permits. */ }
      localStorage.removeItem(key);
      return;
    }
    // Compare the implicit main on restart without writing a selection.
    const receipt = (active === null ? "main:" : "") +
      nativePlaybackIdentity(nativeScope, selected.id, selected.nativeBinding);
    if (localStorage.getItem(key) !== receipt) localStorage.setItem(key, receipt);
  } catch { /* A missing comparison cannot confirm a secondary viewer. */ }
}

export function nativePlaybackIdentity(scope: string, id: string, binding: string) {
  return canonicalJSONHashSync([scope, id, binding], "native-playback-v1");
}

export function savedNativePlayback(scope: string) {
  try {
    const id = localStorage.getItem(ACTIVE_KEY + "." + scope);
    const identity = localStorage.getItem(playbackKey(scope));
    if (id === null && identity?.startsWith("main:")) return { id: "", identity: identity.slice(5) };
    return id && identity && !identity.startsWith("main:") ? { id, identity } : undefined;
  } catch { return; }
}

/** Accepted native roster is authoritative, including deletions; legacy local profiles stay intact. */
export function setNativeProfiles(scope: string, roster: (SyncedProfile & { look: Partial<ProfileLook>; restricted: boolean; binding: string; [recommendationRestricted]?: true;
  [nativeLandscapeCards]?: boolean; badgeRevision?: number; pendingBadges?: Partial<BadgeSettings> })[] | null): boolean {
  const previous = JSON.stringify(nativeRoster);
  nativeScope = scope;
  nativeRoster = roster ? roster.map((profile) => ({ id: profile.id, name: profile.name,
    avatar: profile.avatar || "🍿", kids: profile.kids, look: { ...NATIVE_LOOK_DEFAULTS, ...Object.fromEntries(Object.keys(NATIVE_LOOK_DEFAULTS)
      .filter((key) => key in profile.look).map((key) => [key, profile.look[key as keyof ProfileLook]])),
      ...projectedLook(profile) }, restricted: profile.restricted, nativeBinding: profile.binding,
    recommendationSlot: nativeRecommendationSlot(scope, profile, roster),
    nativeLandscapeCards: profile[nativeLandscapeCards], nativeBadgeRevision: profile.badgeRevision })) : null;
  if (nativeRoster && (!nativeRoster.some((profile) => profile.id === activeProfileId() && !profile.restricted))) {
    try { localStorage.setItem(activeKey(), nativeRoster.find((profile) => !profile.restricted)?.id ?? nativeRoster[0].id); } catch { /* optional */ }
  }
  rememberNativePlayback(roster?.[0]?.main ? roster[0].id : undefined);
  const changed = previous !== JSON.stringify(nativeRoster);
  if (roster && nativeRoster && scope.startsWith("account.")) {
    if (changed) {
      forgetAccountHistory(scope.slice(8), roster, nativeRoster.map(row => row.recommendationSlot));
      retireSeasonSubtitles(scope.slice(8), nativeRoster);
    }
    if (changed || failedRetirements.size) {
      forgetAccountSeriesData(scope.slice(8), roster);
      retireNativeRecommendations(scope, nativeRoster);
    }
  }
  return changed;
}

/** Snapshot the look fields out of the live Settings (used to seed a new profile / the default). */
function lookFromSettings(s: Settings = getSettings()): ProfileLook {
  return {
    ...badgeSettings(s),
    accentID: s.accentID,
    background: s.background,
    textScale: s.textScale,
    audioLang: s.audioLang,
    subtitleLang: s.subtitleLang,
    subtitlesMode: s.subtitlesMode,
  };
}

function randomId(): string {
  // crypto is a guaranteed browser global; randomUUID where available, else random bytes (never Math.random).
  if (typeof crypto.randomUUID === "function") return crypto.randomUUID();
  const b = crypto.getRandomValues(new Uint8Array(16));
  return Array.from(b, (x: number) => x.toString(16).padStart(2, "0")).join("");
}

function persist(profiles: Profile[]): void {
  if (nativeRoster) {
    for (const profile of profiles) {
      const previous = nativeRoster.find((row) => row.id === profile.id);
      if (!previous || !profile.nativeBinding || previous.restricted) continue;
      const patch = nativeLookIntent(profile.id, profile.nativeBinding);
      const changed: Partial<ProfileLook> = {};
      for (const key of Object.keys(profile.look) as (keyof ProfileLook)[]) {
        if (previous.look[key] !== profile.look[key]) {
          Object.assign(patch, { [key]: profile.look[key] }); Object.assign(changed, { [key]: profile.look[key] });
        }
      }
      try { if (Object.keys(patch).length) localStorage.setItem(nativeLookKey(profile.id, profile.nativeBinding), JSON.stringify(patch)); }
      catch { /* Network journal and current live look remain available when storage is blocked. */ }
      const writable = PROFILE_BADGE_SYNC && previous.nativeBadgeRevision !== undefined &&
        previous.nativeBinding === profile.nativeBinding && profile.id === activeProfileId() && !previous.kids
        ? changed : writableNativeLook(changed);
      if (Object.keys(writable).length) nativeLookPusher?.(profile.id, profile.nativeBinding, writable);
    }
    nativeRoster = profiles;
    listeners.forEach((fn) => fn());
    return; // Native display edits must never overwrite the signed-out/local roster.
  }
  cache = profiles;
  try {
    localStorage.setItem(KEY, JSON.stringify(profiles));
    temporaryGuest = undefined;
  } catch {
    /* private mode / quota: keep the in-memory roster for this session */
  }
  listeners.forEach((fn) => fn());
}

function nativeLookKey(profileId: string, binding: string): string {
  return `${KEY}.look-intent.${encodeURIComponent(nativeScope)}.${profileId}.${encodeURIComponent(binding)}`;
}
function nativeLookIntent(profileId: string, binding: string): Partial<ProfileLook> {
  try {
    const raw = JSON.parse(localStorage.getItem(nativeLookKey(profileId, binding)) ?? "{}");
    const defaults = NATIVE_LOOK_DEFAULTS;
    return Object.fromEntries(Object.keys(defaults).filter((key) => typeof raw[key] === typeof defaults[key as keyof ProfileLook])
      .map((key) => [key, raw[key]]));
  } catch { return {}; }
}

/** The profile roster. Seeds a single default profile (snapshotting the current settings) on first read,
 *  so there is always at least one profile and the owner's existing look is preserved. */
export function profiles(): Profile[] {
  if (nativeRoster) return nativeRoster;
  if (cache) return cache;
  let parsed: Profile[] = [];
  let firstVisit = false;
  try {
    const raw = localStorage.getItem(KEY);
    firstVisit = raw === null;
    parsed = raw ? (JSON.parse(raw) as Profile[]) : [];
  } catch {
    parsed = [];
  }
  const valid = Array.isArray(parsed) ? parsed.filter((p) => p && typeof p.id === "string" && typeof p.name === "string") : [];
  if (!valid.length) {
    const def: Profile = { id: randomId(), name: "You", avatar: PROFILE_AVATARS[0], look: lookFromSettings() };
    cache = [def];
    if (firstVisit) temporaryGuest = def;
    persist(cache);
    return cache;
  }
  cache = valid.map(p => ({ ...p, look: { ...p.look, ...badgeSettings(p.look ?? {}) } }));
  return cache;
}

/** A guest created and selected in a different tab can be absent from this tab's
 *  cache. Accept only an append to the same local roster. Never seed, persist,
 *  apply settings or replace a native/account roster from a storage notification. */
export function acceptNewLocalViewer(): void {
  if (!cache?.length || nativeScope || nativeRoster) return;
  const { mode, revision } = sessionOwner();
  if (mode !== "guest" || !canDisplaySavedPosters(revision)) return;
  try {
    const id = localStorage.getItem(ACTIVE_KEY);
    if (!id || cache.some(row => row.id === id)) return;
    const rows: Profile[] = JSON.parse(localStorage.getItem(KEY) ?? "null");
    if (!Array.isArray(rows) || rows.length <= cache.length ||
        rows.some(row => !row || typeof row.id !== "string" || !row.id.trim() || typeof row.name !== "string" ||
          row.restricted || row.nativeBinding !== undefined || row.badgeAccount !== undefined) ||
        new Set(rows.map(row => row.id)).size !== rows.length ||
        cache.some((old, index) => old.id !== rows[index].id || !!old.kids !== !!rows[index].kids ||
          old.restricted || old.badgeAccount !== undefined || old.nativeBinding !== undefined)) return;
    const added = rows.slice(cache.length);
    if (!added.some(row => row.id === id) || added.some(row => row.kids || typeof row.avatar !== "string" ||
        !row.look || typeof row.look !== "object" || Array.isArray(row.look))) return;
    cache = [...cache, ...added.map(row => ({ ...row, look: { ...row.look, ...badgeSettings(row.look) } }))];
  } catch { /* Invalid or unavailable storage cannot authorise a viewer. */ }
}

/** The owner profile (index 0) - it uses the base storage keys (its library/history is the un-namespaced
 *  set + the account-synced one), so existing data is never orphaned by introducing profiles. */
export function isOwnerProfile(id: string): boolean {
  return profiles()[0]?.id === id;
}

export function activeProfileId(): string {
  const list = profiles();
  let id = "";
  try {
    id = localStorage.getItem(activeKey()) ?? "";
  } catch {
    id = "";
  }
  return list.some((p) => p.id === id) ? id : list[0].id;
}

export function activeProfile(): Profile {
  const id = activeProfileId();
  return profiles().find((p) => p.id === id) ?? profiles()[0];
}

/** A second tab may have restricted or removed this profile while our roster is cached.
 *  Discover previews require agreement without changing the active profile or its cache. */
export function canPreviewDiscover(profile: Profile): boolean {
  if (profile.kids || profile.restricted) return false;
  if (nativeScope || nativeRoster) return nativeRoster?.includes(profile) ?? false;
  try {
    const rows: unknown = JSON.parse(localStorage.getItem(KEY) ?? "null");
    if (!Array.isArray(rows) || rows[0]?.badgeAccount !== cache?.[0]?.badgeAccount) return false;
    const matches = rows.filter(row => row?.id === profile.id);
    const [saved] = matches;
    return matches.length === 1 && typeof saved.name === "string" && !saved.kids && !saved.restricted &&
      saved.badgeAccount === profile.badgeAccount;
  } catch {
    return false;
  }
}

/** Storage scope for per-profile data: "" for the owner (base keys), else the profile id. Consumed by
 *  store.ts to namespace library / continue-watching / recent searches per profile. */
export function activeScope(): string {
  const id = activeProfileId();
  return isOwnerProfile(id) ? "" : id;
}

/** Only the default created in this tab on an empty first visit may keep
 *  browsing after its roster write failed. This never supplies a storage key. */
export function temporaryGuestProfile(): Profile | null {
  const guest = temporaryGuest;
  if (!guest || nativeScope || nativeRoster || cache?.length !== 1 || cache[0] !== guest ||
      guest.kids || guest.restricted || guest.badgeAccount || guest.nativeBinding) return null;
  try {
    return localStorage.getItem(KEY) === null && localStorage.getItem(ACTIVE_KEY) === null ? guest : null;
  } catch {
    return null;
  }
}

/** Read the active key once. Navigation can fall back to Owner, but a failed or
 *  stale selection cannot authorise a library or progress edit. */
export function selectedStorageProfile(initialise = false, purpose: "storage" | "playback" = "storage"): {
  id: string; owner: boolean; kids: boolean; nativeScope: string; binding?: string;
} | null {
  try {
    if (!!nativeRoster !== !!nativeScope) return null;
    const selected = localStorage.getItem(activeKey());
    const raw = nativeRoster ? null : localStorage.getItem(KEY);
    if (initialise && !nativeRoster && !cache && selected === null && raw === null) {
      profiles(); // First visit only. Require the new roster to have persisted.
      return selectedStorageProfile(false, purpose);
    }
    const live: Profile[] = nativeRoster ?? JSON.parse(raw ?? "null");
    if (!Array.isArray(live) || !live.length) return null;
    const roster = nativeRoster ?? cache ?? live;
    if (live[0]?.id !== roster[0]?.id || live[0]?.badgeAccount !== roster[0]?.badgeAccount) return null;
    const id = selected ?? roster[0]?.id;
    if (!id || typeof id !== "string") return null;
    const cached = roster.find(row => row?.id === id);
    const kids = !!cached?.kids;
    for (const rows of [roster, live]) {
      const matches = rows.filter(row => row?.id === id);
      if (matches.length !== 1 || !!matches[0].kids !== kids || matches[0].restricted || typeof matches[0].name !== "string") return null;
      // Another tab can retire or replace a legacy account owner without
      // changing the local id. A rename or appearance edit keeps the slot.
      if (rows !== roster && cached && (matches[0].recommendationSlot !== cached.recommendationSlot ||
          matches[0].playbackOnly !== cached.playbackOnly || matches[0].playbackMain !== cached.playbackMain)) return null;
      // Unknown limits still apply after reload. An unchanged local Kids
      // profile can play with temporary controls but gets no adult settings.
      if (purpose === "playback" && !nativeRoster && !knownLocalFields(matches[0])) return null;
    }
    return { id, owner: roster[0].id === id, kids, nativeScope, binding: nativeRoster?.find(row => row.id === id)?.nativeBinding };
  } catch {
    return null;
  }
}

/** Called only after a positive local selection. A second tab can replace the synced
 *  main viewer without changing this browser's owner ID or its cached roster. */
// The thin legacy profile omits remote limits. Validate both the local shape and the
// latest admitted roster, and forget choices when the account reuses a local row.
function knownLocalFields(row: Profile) {
  return (row.playbackOnly === undefined || row.playbackOnly === true) &&
    (row.playbackMain === undefined || /^[0-9a-f]{64}$/.test(row.playbackMain)) &&
    Object.keys(row).every(key =>
    ["id", "name", "avatar", "look", "kids", "restricted", "badgeAccount", "recommendationSlot", "playbackOnly", "playbackMain"].includes(key));
}

function unrestrictedLocal(row: Profile) {
  return !row.kids && !row.restricted && knownLocalFields(row);
}

// An opaque account prefix lets sign-out clear saved words for every local profile.
const glossaryPrefix = (account?: string) => "vortx.web.caption-reading." +
  canonicalJSONHashSync(account?.toLowerCase() ?? null, "caption-reading-account-v1") + ".";
export function localGlossaryKey(account: string | undefined, id: string) {
  return glossaryPrefix(account) + canonicalJSONHashSync(id, "caption-reading-viewer-v1");
}

// Names can contain private text. Isolate them from the old anonymous quick slots and device backups.
const captionPresetPrefix = (account?: string) => "vortx.web.caption-presets." +
  canonicalJSONHashSync(account?.toLowerCase() ?? null, "caption-presets-account-v1") + ".";
export function localCaptionPresetsKey(account: string | undefined, id: string) {
  return captionPresetPrefix(account) + canonicalJSONHashSync(id, "caption-presets-viewer-v1");
}

function forgetCaptionPresets(key: string) {
  try { localStorage.removeItem(key); }
  catch {
    try { localStorage.setItem(key, "[]"); }
    catch { failedRetirements.add(key); return; }
  }
  failedRetirements.delete(key);
}

function preferenceKeys(account: string, id: string, owner: boolean): string[] {
  const slot = [account, id, null, owner ? "captions" : "captions." + id];
  const keys = ["home.hidden", "night-sound", "playback-choices", "advisories", "up-next", "cinema-intro", "player-posters", "scene-care", "post-play", "source-shortlist", "source-filters", "caption-style", "track-preferences"].map(name =>
    "vortx.web." + name + "." + canonicalJSONHashSync(slot, name + "-v1"));
  return [...keys, keys[0] + ".draws", localAgendaKey(id, account, owner), localAgendaKey(id, account, owner) + ".guide", localAgendaKey(id, account, owner) + ".recordings", localAgendaKey(id, account, owner) + ".stations",
    ...liveTimeKeys(localAgendaKey(id, account, owner)), localGlossaryKey(account, id), localCaptionPresetsKey(account, id), ...movieCountKeys(account, id), ...localShortcutKeys(slot)];
}

// A browser-only account can have local viewers even when older versions retired
// their recommendations. Scope playback and Up Next to the browser owner. A sparse
// document cannot undo an app roster or a deletion.
let browserOwner: { revision: number; id: string; key: string; slot: string } | undefined;
const unavailableOwners = new Set<string>();
export function observeBrowserOwner(webOnly: boolean): void {
  const prior = browserOwner;
  browserOwner = undefined;
  const { session, revision } = sessionOwner();
  if (!session || !captureSessionOwnership(session)()) return;
  const account = session.account.id.toLowerCase();
  const key = "vortx.web.up-next.owner." + canonicalJSONHashSync(account, "browser-owner-v1");
  try {
    const stamp = localStorage.getItem(key);
    if (!webOnly) {
      if (stamp !== "managed") localStorage.setItem(key, "managed");
      return;
    }
    if (stamp === "managed" || unavailableOwners.has(key) || nativeRoster || nativeScope) return;
    const rows = profiles();
    if (!rows.length || !unrestrictedLocal(rows[0])) return;
    const id = rows[0].id;
    const slot = canonicalJSONHashSync([account, id], "browser-up-next-v1");
    if (stamp === null) localStorage.setItem(key, slot);
    if (localStorage.getItem(key) !== slot) return;
    browserOwner = { revision, id, key, slot };
    if (prior?.slot !== slot || prior.revision !== revision) queueMicrotask(() => {
      if (typeof window !== "undefined" && browserOwner?.revision === revision && browserOwner.slot === slot &&
          browserUpNextSlot(activeProfileId())) {
        window.dispatchEvent(new CustomEvent("vortx:profile-changed", { detail: { fromSync: true } }));
      }
    });
  } catch { unavailableOwners.add(key); }
}

export function browserUpNextSlot(id: string): string | null {
  const owner = browserOwner;
  if (!owner || nativeRoster || nativeScope) return null;
  try {
    const { session, revision } = sessionOwner();
    if (!session || owner.revision !== revision || !captureSessionOwnership(session)() ||
        localStorage.getItem(owner.key) !== owner.slot) return null;
    const badge = canonicalJSONHashSync(session.account.id, "badge-account-v1");
    const valid = (rows: Profile[]) => Array.isArray(rows) && rows[0]?.id === owner.id &&
      rows[0].badgeAccount === badge && unrestrictedLocal(rows[0]) &&
      rows.filter(row => row?.id === owner.id).length === 1;
    const selected = selectedStorageProfile(false, "playback");
    if (selected?.id !== id || selected.kids || !valid(profiles()) ||
        !valid(JSON.parse(localStorage.getItem(KEY) ?? "null"))) return null;
    return id === owner.id ? owner.slot : canonicalJSONHashSync([owner.slot, id], "browser-up-next-v1");
  } catch { return null; }
}

export function localRecommendationSlot(id: string): string | null {
  if (nativeRoster) {
    const key = nativeRoster.find(row => row.id === id)?.recommendationSlot;
    return key && !failedRetirements.has(key) && !failedRetirements.has(key + ".choices") && !failedRetirements.has(key + ".reading") && !failedRetirements.has(key + ".caption-presets") &&
      !failedRetirements.has(key + ".sound") && !failedRetirements.has(key + ".up-next") && !failedRetirements.has(key + ".cinema-intro") && !failedRetirements.has(key + ".scenes") && !failedRetirements.has(key + ".advisories") && !failedRetirements.has(key + ".draws") &&
      !failedRetirements.has(key + ".posters") && !failedRetirements.has(key + ".post-play") &&
      !failedRetirements.has(key + ".tracks") && !failedRetirements.has(key + ".shortlist") && !failedRetirements.has(key + ".filters") && !failedRetirements.has(nativeAgendaKey(key)) &&
      !failedRetirements.has(nativeAgendaKey(key) + ".guide") && !failedRetirements.has(nativeAgendaKey(key) + ".recordings") &&
      !failedRetirements.has(nativeAgendaKey(key) + ".stations") &&
      !liveTimeKeys(nativeAgendaKey(key)).some(file => failedRetirements.has(file)) &&
      !shortcutModes(key + ".shortcuts").some(mode => failedRetirements.has(mode)) ? key : null;
  }
  try {
    const live: Profile[] = JSON.parse(localStorage.getItem(KEY) ?? "null");
    const row = live.find(p => p?.id === id);
    const slot = row?.recommendationSlot ?? "";
    if (!row || !unrestrictedLocal(row) || typeof slot !== "string" || (slot && !/^[a-f0-9-]{32,64}$/.test(slot))) return null;
    const account = sessionOwner().session?.account.id;
    if (failedRetirements.size && failedRetirements.has(localCaptionPresetsKey(account, id))) return null;
    if (account && ((copyAccess && !copyAccess(id)) ||
        (failedRetirements.size && preferenceKeys(account, id, row === live[0]).some(key => failedRetirements.has(key))))) return null;
    if (cache && (cache.find(p => p.id === id)?.recommendationSlot ?? "") !== slot) return null;
    return slot;
  } catch { return null; }
}

/** A retained local row alone cannot authorise an account. Native slots include the
 *  positively projected parental restrictions and every shared account binding. */
export function movieCountSlot(id: string): string | null {
  if (!nativeRoster && sessionOwner().session && !copyAccess) return null;
  return localRecommendationSlot(id);
}

/** The browser's own progress is independent of recommendation and history permissions. */
export function ownProgressSlot(id: string): string | null {
  return movieCountSlot(id) ?? browserUpNextSlot(id);
}

export function savedPosterProfile(scope: string) {
  const selected = selectedStorageProfile();
  return selected && !selected.kids && selected.nativeScope === scope ? selected : null;
}

/** Switch the active profile and apply its look + languages to the live Settings. */
export function setActiveProfile(id: string): void {
  const p = profiles().find((x) => x.id === id);
  if (!p || p.restricted) return;
  try {
    const previous = activeProfileId();
    localStorage.setItem(activeKey(), id);
    if (previous !== id) playbackSelection++;
    rememberNativePlayback();
  } catch {
    /* best-effort */
  }
  applySettingsSnapshot({ ...p.look }); // re-themes live via applySettings
  listeners.forEach((fn) => fn());
  // Library, Continue Watching, and Home read per-profile (scoped) storage, so the active route must
  // re-render against the new profile's space. main.ts listens for this and re-renders.
  if (typeof window !== "undefined") window.dispatchEvent(new Event("vortx:profile-changed"));
}

/** Create a new profile seeded from the current look, switch to it, and return it. */
export function addProfile(name: string, avatar: string): Profile {
  if (hasNativeProfiles()) throw new Error("Manage account profiles in VortX; native profile edit events are not supported here yet.");
  const p: Profile = { id: randomId(), name: name.trim() || "New profile", avatar, look: { ...lookFromSettings(), ...BADGE_DEFAULTS } };
  persist([...profiles(), p]);
  localProfileCreated?.(p.id);
  setActiveProfile(p.id);
  return p;
}

let copyAccess: ((id: string) => (() => boolean) | null) | undefined;
let localProfileCreated: ((id: string) => void) | undefined;
// A local revision can only keep an already mounted playback control alive.
// It is never a recommendation slot or a grant to read or write profile data.
let playbackRevision: ((id: string) => number | undefined) | undefined;
export const retainedPlaybackRevision = (id: string) => playbackRevision?.(id);

export function registerProfileCopyAccess(check: typeof copyAccess, created: typeof localProfileCreated, held?: typeof playbackRevision): void {
  copyAccess = check;
  localProfileCreated = created;
  playbackRevision = held;
}

/** A copy always appends a fresh local row. Keep the selected profile and live
 *  Settings untouched. Publish the row only after every new slot reads back. */
export function prepareProfileCopy(source: Profile, account: string) {
  const eligible = copyAccess?.(source.id);
  if (!eligible) return null;
  const list = profiles();
  const selected = selectedStorageProfile();
  const raw = localStorage.getItem(KEY);
  const active = localStorage.getItem(ACTIVE_KEY);
  if (!raw || nativeRoster || nativeScope || !selected || selected.id !== source.id || selected.kids ||
      source.restricted || source.kids || source.nativeBinding !== undefined || !list.includes(source) ||
      list[0].badgeAccount !== canonicalJSONHashSync(account, "badge-account-v1")) return null;
  // A newer client may have added a lock or a binding the local reader does not understand.
  if (!unrestrictedLocal(source)) return null;
  const rows: Profile[] = JSON.parse(raw);
  if (!Array.isArray(rows) || rows.length !== list.length || new Set(rows.map(p => p.id)).size !== rows.length ||
      rows.some((row, i) => JSON.stringify({ ...row, look: { ...row.look, ...badgeSettings(row.look ?? {}) } }) !== JSON.stringify(list[i]))) return null;
  const current = (expected = raw) => eligible() && cache === list && !nativeRoster && !nativeScope &&
    localStorage.getItem(ACTIVE_KEY) === active && localStorage.getItem(KEY) === expected;
  return {
    current,
    create(name: string, appearance: Pick<ProfileLook, "accentID" | "background" | "textScale"> | undefined,
      slots: { home?: string; layout?: string; theme?: string }, admitted: () => boolean): Profile | null {
      const id = randomId();
      if (!id || list.some(row => row.id === id)) return null;
      const look = { ...NATIVE_LOOK_DEFAULTS, accentID: "vortx" };
      if (appearance) {
        look.accentID = appearance.accentID;
        look.background = appearance.background;
        look.textScale = appearance.textScale;
      }
      const profile: Profile = { id, name: name.trim().slice(0, 24) || "New profile",
        avatar: PROFILE_AVATARS[list.length % PROFILE_AVATARS.length], look };
      const binding = canonicalJSONHashSync([account, id, null], "home-viewer-v1");
      const theme = canonicalJSONHashSync([account, id, null, `captions.${id}`], "theme-colours-v1");
      const values: [string, string | undefined][] = [
        ["vortx.web.home.v1." + binding, slots.home],
        ["vortx.web.catalog-layout.v1." + binding, slots.layout],
        ["vortx.web.theme-colours." + theme, slots.theme],
      ];
      // Append to the original encoding so unrelated rows retain unknown fields and number precision.
      const next = raw.slice(0, raw.lastIndexOf("]")) + "," + JSON.stringify(profile) + "]";
      const written = new Map<string, string>();
      const valid = () => admitted() && current(written.get(KEY)) &&
        [...written].every(([key, value]) => localStorage.getItem(key) === value);
      try {
        if (values.some(([key]) => localStorage.getItem(key) !== null)) return null;
        for (const [key, value] of [...values, [KEY, next] as const]) {
          if (value === undefined) continue;
          if (!valid() || localStorage.getItem(key) !== (key === KEY ? raw : null)) throw new Error();
          written.set(key, value);
          localStorage.setItem(key, value);
        }
        if (!valid()) throw new Error();
      } catch {
        // Never overwrite an intervening edit or delete anything except our own exact value.
        for (const [key, value] of [...written].reverse()) {
          try {
            if (localStorage.getItem(key) !== value) continue;
            if (key === KEY) localStorage.setItem(KEY, raw);
            else localStorage.removeItem(key);
          } catch { /* Report an unconfirmed write even if storage also refused cleanup. */ }
        }
        return null;
      }
      cache = [...list, profile];
      localProfileCreated?.(id);
      for (const notify of listeners) {
        try { notify(); } catch { /* A repaint cannot undo the verified append. */ }
      }
      return profile;
    },
  };
}

/** Rename / re-avatar a profile (not its look - that follows the live Settings while active). */
export function updateProfileMeta(id: string, patch: { name?: string; avatar?: string }): void {
  if (hasNativeProfiles()) return;
  persist(
    profiles().map((p) =>
      p.id === id ? { ...p, name: (patch.name ?? p.name).trim() || p.name, avatar: patch.avatar ?? p.avatar } : p,
    ),
  );
}

const seriesDomains = { videos: "videos", "playback-queue": "playback-queue", "view-layout": "view-layout", "detail-view": "detail-view", "series-mixes": "series-mix", "episode-choices": "episode-choices", "episode-links": "episode-links", "title-skips": "title-skips", offline: "offline" };
type SeriesCollection = keyof typeof seriesDomains;
const seriesPrefix = (collection: SeriesCollection, account?: string) => "vortx.web." + collection + ".v1." +
  canonicalJSONHashSync(account?.toLowerCase() ?? null, seriesDomains[collection] + "-account-v1") + ".";

export function seriesLocalKey(collection: SeriesCollection, session: Session | null, id: string, binding?: string): string {
  // A reset may reuse the account and profile IDs. A token refresh keeps the same data generation.
  const generation = session ? Array.from(session.dataKey) : null;
  return seriesPrefix(collection, session?.account.id) + (binding ? "native." : "local.") +
    canonicalJSONHashSync([id, binding ?? null, generation], seriesDomains[collection] + "-profile-v1");
}

export function seriesMixKey(session: Session | null, id: string, binding?: string): string {
  return seriesLocalKey("series-mixes", session, id, binding);
}

/** A new native binding must never inherit a former viewer's named mixes or episode labels. */
export function forgetAccountSeriesData(account: string, roster?: { id: string; binding: string }[]): void {
  const session = roster ? sessionOwner().session : null;
  if (roster && session?.account.id.toLowerCase() !== account.toLowerCase()) return;
  if (!roster) {
    const localWords = glossaryPrefix(account);
    const presets = captionPresetPrefix(account);
    const nativeWords = recommendationPrefix("account." + account.toLowerCase());
    try {
      for (let i = localStorage.length - 1; i >= 0; i--) {
        const key = localStorage.key(i);
        if (!key) continue;
        if (key.startsWith(nativeWords) && key.endsWith(".offline")) retireOffline(key);
        if (key.startsWith(presets) || (key.startsWith(nativeWords) && key.endsWith(".caption-presets"))) {
          forgetCaptionPresets(key);
        } else if (key.startsWith(localWords) || (key.startsWith(nativeWords) && key.endsWith(".reading"))) {
          try { localStorage.removeItem(key); } catch { /* Continue clearing the other viewer records. */ }
        }
      }
    } catch { /* The active binding still controls access when storage refuses deletion. */ }
  }
  for (const collection of Object.keys(seriesDomains) as SeriesCollection[]) {
    const prefix = seriesPrefix(collection, account) + (roster ? "native." : "");
    const guarded = collection === "title-skips" || collection === "view-layout" || collection === "episode-links" || collection === "playback-queue" || collection === "videos";
    const keep = new Set(roster?.filter(row => !guarded ||
      nativeRoster?.some(viewer => viewer.id === row.id && !!viewer.recommendationSlot))
      .map(row => seriesLocalKey(collection, session, row.id, row.binding)));
    try {
      for (let i = localStorage.length - 1; i >= 0; i--) {
        const key = localStorage.key(i);
        if (key?.startsWith(prefix) && (!keep.has(key) || failedRetirements.has(key))) {
          if (collection === "offline") retireOffline(key);
          else if (guarded) retireTitleChoices(key);
          else localStorage.removeItem(key);
        }
      }
    } catch { /* A stale binding cannot be selected even when storage refuses deletion. */ }
  }
}

/** A deleted secondary may be reimported with the same id. Derive its playback keys
 *  even when another profile is selected. Keep other accounts and native bindings intact. */
function forgetLocalPlayback(id: string): void {
  try {
    const { session, revision, mode } = sessionOwner();
    const owns = session ? captureSessionOwnership(session) : () => mode === "guest" && canDisplaySavedPosters(revision);
    if (!owns()) return;
    retireOffline(seriesLocalKey("offline", session, id));
    if (!owns()) return;
    try { localStorage.removeItem(seriesMixKey(session, id)); } catch { /* Continue with other settings. */ }
    if (!owns()) return;
    try { localStorage.removeItem(seriesLocalKey("episode-choices", session, id)); } catch { /* Continue with other settings. */ }
    if (!owns()) return;
    retireTitleChoices(seriesLocalKey("title-skips", session, id));
    if (!owns()) return;
    retireTitleChoices(seriesLocalKey("view-layout", session, id));
    if (owns()) retireTitleChoices(seriesLocalKey("playback-queue", session, id));
    if (owns()) retireTitleChoices(seriesLocalKey("videos", session, id));
    try { localStorage.removeItem(seriesLocalKey("detail-view", session, id)); } catch { /* Continue with other settings. */ }
    if (!owns()) return;
    retireTitleChoices(seriesLocalKey("episode-links", session, id));
    const home = canonicalJSONHashSync([session?.account.id ?? null, id, null], "home-viewer-v1");
    if (!owns()) return;
    // A local secondary has an empty native scope, no binding and is never the owner.
    // A restored ID must not revive an opt-in or a different viewer's searches.
    const account = session?.account.id;
    forgetCaptionPresets(localCaptionPresetsKey(account, id));
    const binding = canonicalJSONHashSync([account ?? null, id, null], "addon-order-viewer-v1");
    const search = canonicalJSONHashSync([binding, "", false], "addon-search-viewer-v1");
    const recent = account
      ? "vortx.web.account-recent." + canonicalJSONHashSync([account, id, "", null, false], "recent-search-viewer-v1")
      : "vortx.web.recent.v1." + id;
    for (const key of ["vortx.web.catalog-layout.v1." + home, "vortx.web.home.v1." + home,
      "vortx.web.addon-search." + search, recent, localGlossaryKey(account, id)]) {
      if (!owns()) return;
      try { localStorage.removeItem(key); } catch { /* Continue with the remaining keys. */ }
    }
    // An imported secondary with this ID must opt back into optional title lookups.
    const checks = canonicalJSONHashSync([session?.account.id ?? null, id, null], "source-checks-v1");
    if (!owns()) return;
    try { localStorage.removeItem("vortx.source-checks." + checks); } catch { /* Keep clearing other profile data. */ }
    // Mirror viewerLocal with the non-owner slot from captionStyleProfile.
    const slot = [session?.account.id ?? null, id, null, `captions.${id}`];
    for (const key of [...localShortcutKeys(slot), "vortx.web.caption-style." + canonicalJSONHashSync(slot, "caption-style-v1")]) {
      if (!owns()) return;
      try { localStorage.removeItem(key); }
      catch { try { localStorage.setItem(key, "retired"); } catch { /* Other modes may still be removable. */ } }
    }
    const choices = "vortx.web.playback-choices." + canonicalJSONHashSync(slot, "playback-choices-v1");
    if (!owns()) return;
    try { localStorage.removeItem(choices); } catch { /* Continue with the remaining keys. */ }
    const advisories = "vortx.web.advisories." + canonicalJSONHashSync(slot, "advisories-v1");
    if (!owns()) return;
    try { localStorage.removeItem(advisories); } catch { /* Continue with the other device preferences. */ }
    if (!owns()) return;
    try { localStorage.removeItem("vortx.web.post-play." + canonicalJSONHashSync(slot, "post-play-v1")); }
    catch { /* Continue with the remaining preferences. */ }
    const intro = "vortx.web.cinema-intro." + canonicalJSONHashSync(slot, "cinema-intro-v1");
    if (!owns()) return;
    try { localStorage.removeItem(intro); } catch { /* Continue with the other device preferences. */ }
    if (!owns()) return;
    try { localStorage.removeItem("vortx.web.up-next." + canonicalJSONHashSync(slot, "up-next-v1")); }
    catch { /* Continue with the remaining preferences. */ }
    const hidden = "vortx.web.home.hidden." + canonicalJSONHashSync(slot, "home.hidden-v1");
    if (!owns()) return;
    try { localStorage.removeItem(hidden); } catch { /* Continue with the other device preferences. */ }
    if (!owns()) return;
    try { localStorage.removeItem(hidden + ".draws"); } catch { /* Continue with the other device preferences. */ }
    const theme = "vortx.web.theme-colours." + canonicalJSONHashSync(slot, "theme-colours-v1");
    if (!owns()) return;
    try { localStorage.removeItem(theme); } catch { /* Keep clearing the other local preferences. */ }
    const alerts = "vortx.web.episode-alerts." + canonicalJSONHashSync(slot, "episode-alerts-v1") + ".";
    const scenes = "vortx.web.scene-care." + canonicalJSONHashSync(slot, "scene-care-v1");
    if (!owns()) return;
    try { localStorage.removeItem(scenes); } catch { /* Continue with other preferences. */ }
    const skipKey = "vortx.web.auto-skip-kinds." + canonicalJSONHashSync(slot, "auto-skip-kinds-v1");
    if (!owns()) return;
    try { localStorage.removeItem(skipKey); } catch { /* Continue with the saved moments. */ }
    if (!owns()) return;
    try { localStorage.removeItem("vortx.web.player-posters." + canonicalJSONHashSync(slot, "player-posters-v1")); } catch { /* Continue. */ }
    if (!owns()) return;
    const tracks = "vortx.web.track-preferences." + canonicalJSONHashSync(slot, "track-preferences-v1");
    try { localStorage.removeItem(tracks); }
    catch { if (owns()) try { localStorage.setItem(tracks, "{}"); } catch { /* Storage unavailable. */ } }
    try { localStorage.removeItem("vortx.web.night-sound." + canonicalJSONHashSync(slot, "night-sound-v1")); } catch { /* Continue. */ }
    const layout = "vortx.web.settings-order." + canonicalJSONHashSync(slot, "settings-order-v1");
    if (!owns()) return;
    try { localStorage.removeItem(layout); } catch { /* Continue with the remaining preferences. */ }
    if (!owns()) return;
    try { localStorage.removeItem("vortx.web.source-filters." + canonicalJSONHashSync(slot, "source-filters-v1")); }
    catch { /* Continue with the other device preferences. */ }
    const shortlist = "vortx.web.source-shortlist." + canonicalJSONHashSync(slot, "source-shortlist-v1");
    if (!owns()) return;
    try { localStorage.removeItem(shortlist); } catch { /* Continue with the remaining preferences. */ }
    const badges = "vortx.web.source-badges." + canonicalJSONHashSync(slot, "source-badges-v1");
    if (!owns()) return;
    try { localStorage.removeItem(badges); } catch { /* Continue with the saved moments. */ }
    const digest = canonicalJSONHashSync(slot, "saved-moments-v1");
    const prefix = `vortx.web.saved-moments.${digest}.`;
    for (let i = localStorage.length - 1; i >= 0; i--) {
      const key = localStorage.key(i);
      if (!key) continue;
      const base = key.startsWith(alerts) ? alerts : prefix;
      if (!key.startsWith(base) || !/^[a-f0-9]{64}$/.test(key.slice(base.length))) continue;
      if (!owns()) return;
      try { localStorage.removeItem(key); } catch { /* Other files may still be removable. */ }
    }
  } catch { /* Refused storage must not prevent profile deletion. */ }
}

/** Delete a profile. The owner (index 0) cannot be deleted; deleting the active one falls back to the owner. */
export function deleteProfile(id: string): void {
  if (hasNativeProfiles()) return;
  if (isOwnerProfile(id) || profiles().length <= 1) return;
  const wasActive = activeProfileId() === id;
  const next = profiles().filter((p) => p.id !== id);
  if (next.length + 1 === profiles().length) {
    forgetLocalPlayback(id);
    forgetLocalHistory(id);
    forgetSeasonSubtitles(id);
  }
  persist(next);
  // Its saved subtitle timing (device-local, under store.ts's `${base}.${scope}` key) goes with it.
  try { localStorage.removeItem(`${SUBTITLE_TIMING_STORE_KEY}.${id}`); } catch { /* storage unavailable */ }
  // So do its Live TV favourites, recent channels and reminders.
  forgetLiveProfile(id);
  if (wasActive) setActiveProfile(next[0].id);
}

/** Preserve an overlay across reloads only when the stored browser roster belongs to this account. */
export function bindBadgeAccount(id: string | undefined): { owner: BadgeSettings; active: BadgeSettings } {
  const account = id ? canonicalJSONHashSync(id, "badge-account-v1") : undefined;
  const rows = profiles();
  if (rows[0].badgeAccount !== account) {
    persist(rows.map((p, index) => ({
      ...p, badgeAccount: index === 0 ? account : undefined, playbackOnly: undefined, playbackMain: undefined, look: { ...p.look, ...BADGE_DEFAULTS },
    })));
  }
  return { owner: badgeSettings(profiles()[0].look), active: badgeSettings(activeProfile().look) };
}

// Backups contain just the three display fields, keyed by a digest of the existing
// profile and account binding. Do not export names, account IDs or native intent data.
function badgeOwner(p: Profile): string {
  const scope = nativeScope || profiles()[0].badgeAccount || "";
  return canonicalJSONHashSync([scope, p.id, p.nativeBinding ?? ""], "source-badges-v1");
}

export function backupBadgeLooks(): Record<string, BadgeSettings> {
  if (nativeScope && !nativeRoster) return {};
  return Object.fromEntries(profiles().filter(p => !p.restricted).map(p => [badgeOwner(p), badgeSettings(p.look)]));
}

// Plan writes for store.ts to apply and roll back with the rest of a local import.
// Derive every storage key locally. A file cannot create a profile or select another binding.
export function planBadgeRestore(saved: unknown): { active: BadgeSettings; writes: Record<string, string> } {
  const writes: Record<string, string> = {};
  if (nativeScope && !nativeRoster) return { active: BADGE_DEFAULTS, writes };
  const activeId = activeProfileId();
  let active = badgeSettings(activeProfile().look);
  if (!saved || typeof saved !== "object" || Array.isArray(saved)) return { active, writes };
  const restored = new Map<string, BadgeSettings>();
  for (const p of profiles()) {
    const entry = (saved as Record<string, Partial<BadgeSettings>>)[badgeOwner(p)];
    if (p.restricted || !entry || typeof entry !== "object" || Array.isArray(entry)) continue;
    const look = badgeSettings(entry);
    if (p.id === activeId) active = look;
    if (nativeRoster && p.nativeBinding) {
      const key = nativeLookKey(p.id, p.nativeBinding);
      writes[key] = JSON.stringify({ ...JSON.parse(localStorage.getItem(key) ?? "{}"), ...look });
    } else if (!nativeRoster) restored.set(p.id, look);
  }
  if (restored.size) {
    const rows: Profile[] = JSON.parse(localStorage.getItem(KEY) ?? "[]");
    writes[KEY] = JSON.stringify(rows.map(p => restored.has(p.id)
      ? { ...p, look: { ...p.look, ...restored.get(p.id) } } : p));
  }
  return { active, writes };
}

/** A synced profile from the account doc (doc.vortx.profiles, normalized by account.ts): the roster the
 *  Apple app emits and the dashboard reads. Only the fields the web roster needs today. */
export interface SyncedProfile {
  id: string;
  name: string;
  main?: boolean;
  avatar?: string;
  kids?: boolean;
}

/** Reconcile the account-synced roster into the local profile store, so a signed-in user finally sees
 *  their real multi-profile roster instead of just the local "You". The synced MAIN profile maps onto the
 *  local owner (index 0, base storage, keeping its local id so existing owner data is never orphaned);
 *  each secondary synced profile becomes an overlay profile keyed by its SYNCED id, so its scoped library
 *  + continue-watching (written by store.mergeLibraryForScope/mergeContinueWatchingForScope under that id)
 *  line up. Names + avatars come from the roster; per-profile look sync is a later phase, so an existing
 *  profile keeps its local look and a new one is seeded from the current settings. Purely-local profiles
 *  not in the roster are preserved (a read-only sync never deletes them). Returns true if anything changed. */
export function mergeSyncedProfiles(roster: SyncedProfile[], admitted?: ReadonlySet<string>, playbackOnly?: ReadonlySet<string>): boolean {
  const valid = (Array.isArray(roster) ? roster : []).filter(
    (p) => p && typeof p.id === "string" && typeof p.name === "string",
  );
  if (!valid.length && !admitted) return false;
  const local = profiles();
  const owner = local[0];
  const main = valid.find((p) => p.main) ?? valid[0] ?? owner;
  const byId = new Map(local.map((p) => [p.id, p] as const));
  const next: Profile[] = [];
  // Owner row: keep the local id + base storage, adopt the synced main's name/avatar.
  const recommendationSlot = !valid.length ? owner.recommendationSlot :
    main.id === owner.id ? undefined : canonicalJSONHashSync(JSON.stringify(main.id), "home-main-v1");
  next.push({ ...owner, recommendationSlot, kids: main.kids, name: main.name.trim() || owner.name, avatar: main.avatar || owner.avatar });
  // Secondary synced profiles, keyed by their synced id (so scoped storage matches).
  for (const sp of valid) {
    if (sp.id === main.id) continue;
    const existing = byId.get(sp.id);
    next.push({
      ...existing, // A slim summary cannot clear a local lock or a newer protection marker.
      id: sp.id,
      recommendationSlot: existing && existing.recommendationSlot !== "retired" ? existing.recommendationSlot : randomId(),
      kids: sp.kids,
      name: sp.name.trim() || existing?.name || "Profile",
      avatar: sp.avatar || existing?.avatar || PROFILE_AVATARS[next.length % PROFILE_AVATARS.length],
      look: existing?.look ?? { ...lookFromSettings(), ...BADGE_DEFAULTS },
    });
  }
  // Keep purely-local overlay profiles the synced roster does not include.
  for (const p of local.slice(1)) {
    if (!next.some((n) => n.id === p.id)) next.push(p);
  }
  const session = admitted && sessionOwner().session;
  if (session && admitted) {
    const owns = captureSessionOwnership(session);
    for (const [index, row] of next.entries()) {
      const denied = !admitted.has(row.id) || !unrestrictedLocal(row);
      const replaced = index === 0 && owner.recommendationSlot !== row.recommendationSlot;
      // A retired slot can also mean a restriction, a deleted viewer or a
      // changed PIN. Only explicit playback confirmation survives a reload.
      if (denied) {
        const retained = playbackOnly?.has(row.id);
        next[index] = { ...row, recommendationSlot: "retired", playbackOnly: retained || undefined,
          playbackMain: retained && index === 0 && valid.length
            ? canonicalJSONHashSync(JSON.stringify(main.id), "home-main-v1") : undefined };
      } else if (row.playbackOnly || index === 0 && valid.length) {
        // Equal remote and local IDs have no recommendation slot. Remember
        // that observed main too, so a replacement cannot reuse its play.
        next[index] = { ...row, playbackOnly: undefined, playbackMain: index === 0 && valid.length && !row.recommendationSlot
          ? canonicalJSONHashSync(JSON.stringify(main.id), "home-main-v1") : undefined };
      }
      if (!denied && !replaced && !failedRetirements.size) continue;
      if ((denied || replaced) && owns()) {
        retireOffline(seriesLocalKey("offline", session, row.id));
        forgetSeasonSubtitles(row.id);
      }
      for (const collection of ["title-skips", "view-layout", "episode-links", "playback-queue", "videos"] as const) {
        const key = seriesLocalKey(collection, session, row.id);
        if ((denied || replaced || failedRetirements.has(key)) && owns()) retireTitleChoices(key);
      }
      for (const key of preferenceKeys(session.account.id, row.id, index === 0)) {
        if (!denied && !replaced && !failedRetirements.has(key)) continue;
        if (!owns()) return false;
        try {
          if (localStorage.getItem(key) !== null) removeLiveSlot(key);
          failedRetirements.delete(key);
        } catch {
          failedRetirements.add(key);
          try { localStorage.setItem(key, "retired"); } catch { /* unavailable until a successful purge */ }
        }
      }
    }
  }
  if (JSON.stringify(next) === JSON.stringify(local)) return false;
  persist(next);
  return true;
}

export function onProfilesChange(fn: () => void): () => void {
  listeners.add(fn);
  return () => listeners.delete(fn);
}

// Save look/language edits back to the ACTIVE profile, so each profile remembers its own appearance. This
// is idempotent during a switch (we apply the new profile's look, which then saves back to the same
// profile). Registered once at module load.
onSettingsChange((s) => {
  const id = activeProfileId();
  const look = lookFromSettings(s);
  const list = profiles();
  const cur = list.find((p) => p.id === id);
  if (!cur) return;
  // Only write if the look actually changed, to avoid churn.
  if (JSON.stringify(cur.look) === JSON.stringify(look)) return;
  persist(list.map((p) => (p.id === id ? { ...p, look } : p)));
});

export type { Background, SubtitlesMode, ProfileLook };
