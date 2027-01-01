// Account/session sync for the webapp, read by the nav, Login and Settings. It owns:
//   - the single in-memory session cache (so callers don't re-read localStorage on every render),
//   - the boot-time validation (loadSession then GET /v1/auth/me, clearing on a definite 401),
//   - sign-out and a subscribe/notify bus,
//   - bounded socket/conditional-poll receive and foreground catch-up, and
//   - an account-scoped journal of explicit edits, ACKed only after serialized successful writes.
// vault.ts owns session persistence and encrypted transport. Journals carry no session/key/socket URL.

import { BADGE_DEFAULTS, BADGE_KEYS, badgeLookFromProfile, profileBadgeFields, profileBadgeRevision } from "./sourceBadgeSettings";
import { isEpisodeFinishKey } from "./continue-watching-dedupe";
import { clearSession, refreshedSameSession, validateSession, migrateSession, sessionOwner, startSessionAuthority, onSessionAuthority, captureSessionOwnership, completeAuthAttempt, fetchSync, connectSyncSocket, mutateSyncDoc, SyncUpgradeRequiredError, SyncSessionExpiredError, type Session, type AuthAttempt, type AuthResult } from "./vault";
import {
  mergeInstalledAddons,
  pruneInstalledAddons,
  applyAddonOrder,
  registerAddonsSyncPusher,
  registerCwSyncPusher,
  registerWatchlistSyncPusher,
  webProgressEntries,
  webProgressTombstones,
  installedUrls,
  libraryItem,
  libraryText,
  mergeLibrary,
  mergeContinueWatching,
  mergeLibraryForScope,
  mergeContinueWatchingForScope,
  mergeContinueWatchingTombstonesForScope,
  mergeCWTombstones,
  isEpisodeFinish,
  isTombstoned,
  setNativeAccountProjection,
  blockNativeAccountProjection,
  type CWEntry,
  type CWTombstone,
  type WebProgressEntry,
} from "./store";
import {
  mergeSyncedProfiles,
  observeBrowserOwner,
  browserUpNextSlot,
  bindBadgeAccount,
  profiles as localProfiles,
  selectedStorageProfile,
  forgetAccountSeriesData,
  temporaryGuestProfile,
  activeProfileId,
  isOwnerProfile,
  onProfilesChange,
  setNativeProfiles,
  savedNativePlayback,
  playbackSelectionRevision,
  nativePlaybackIdentity,
  blockNativeProfiles,
  hasNativeProfiles,
  registerNativeLookSyncPusher,
  registerProfileCopyAccess,
  retireNativeLookIntent,
  pendingNativeLookIntent,
  type ProfileLook,
  type SyncedProfile,
} from "./profiles";
import { getSettings, applySettingsSnapshot, onSettingsChange, type Settings } from "./settings";
import {
  settingsPatchFromDoc,
  mergeWebappSettingsPatchIntoProfile,
  effectiveMainSettings,
  mainProfileId,
} from "./syncSettings";
import { CINEMETA_URL, loadAddon } from "./addon";
import { addonImportAdmission, applyAddonIntents } from "./addonRemovals";
import { projectNativeSync, recommendationRestricted, type NativeSyncProjection } from "./nativeSyncProjection";
import { HOST_MAX_CLOCK, applyHostIntent, createHostIntent, hostSettingField, watchlistField, watchlistValue, type HostIntent, type HostTarget } from "./nativeHostEdits";
import { applyProfileIntent, createProfileIntent, nativeBadgeBasis, profileIntentAcknowledged, applyAddonEventIntent, addonEventAcknowledged, addonIdentity, type ProfileIntent, type AddonEventIntent } from "./nativeBrowserEvents";
import { canonicalJSON, canonicalJSONHashSync } from "./nativeProfileEvents";
import { purgeSeasonSubtitles } from "./seasonSubtitleStore";
import { purgeAllSubtitleTiming } from "./subtitleTimingStore";
import { purgeAllLiveMemory } from "./liveGuide";
import { forgetAccountHistory } from "./watchHistoryDevice";
let appliedNativeProjection: NativeSyncProjection | null = null;
function nativeSettingsTarget(profile: NativeSyncProjection["profiles"][number]): string { return `${profile.id}|${profile.binding}`; }

// The in-memory cache. `undefined` = not yet hydrated from storage; `null` = hydrated, signed out.
// We lazily hydrate from loadSession() on first read so a hard reload restores the signed-in state.
let cached: Session | null | undefined = undefined;
let observedAuthorityRevision = -1;

type Listener = (session: Session | null) => void;
const listeners = new Set<Listener>();

/** Vault has already recorded the historical transition before these fallible consumers run. */
function setSession(next: Session | null): void {
  // Saved subtitle timing and the Live TV memory are device-local and keyed by profile, and the owner's key is the
  // same in every account: sign-out and another account adopting the browser remove them. Not the first hydration
  // at launch.
  const previousAccount = cached === undefined ? undefined : cached?.account.id.toLowerCase() ?? null;
  if (previousAccount !== undefined && previousAccount !== (next?.account.id.toLowerCase() ?? null)) {
    purgeAllSubtitleTiming();
    purgeSeasonSubtitles();
    purgeAllLiveMemory();
    if (previousAccount) {
      forgetAccountHistory(previousAccount);
      forgetAccountSeriesData(previousAccount);
    }
  }
  cached = next;
  copyAccess = undefined;
  createdHere.clear();
  try { bindSettingsSyncState(next); } catch { /* retained intents remain; authority is not rolled back */ }
  if (next && sessionOwner().mode === "blocked") {
    appliedNativeProjection = null;
    const scope = `account.${next.account.id.toLowerCase()}`;
    blockNativeAccountProjection(scope);
    blockNativeProfiles(scope);
  }
  // A revision change invalidates the old receiver even when A's token/key bytes compare equal.
  if (receiveState) disposeReceiver(receiveState);
  receiveState = null;
  try { bindReceiveSession(next); } catch { /* no receive authority inferred from callback success */ }
  notify();
}
function reconcileAuthority(origin?: AuthAttempt): void {
  const state = sessionOwner();
  if (state.revision === observedAuthorityRevision && cached !== undefined) return;
  const previous = observedAuthorityRevision;
  observedAuthorityRevision = state.revision;
  // A slow boot-time /me verifies the same local viewer. Rebind just the
  // pending play, leaving edits and in-flight reads on the old revision.
  const first = settingsSyncState.playbackOwner;
  if (first && !first.current && first.revision === previous && refreshedSameSession(origin, previous)) {
    first.revision = state.revision;
  }
  setSession(state.session);
  if (first && !first.current && first.revision === state.revision) notifyPlaybackViewer(first);
}
/** Known blocked/memory owners remain accounts; availability is checked by captured ownership guards. */
export function currentSession(): Session | null {
  reconcileAuthority();
  return cached ?? null;
}

/** Whether there is a stored session on this device (best-effort, not server-validated). */
export function isSignedIn(): boolean {
  return currentSession() !== null;
}

/** The label for the signed-in chip: the username if present, else the email, else null. */
export function accountDisplay(): string | null {
  const s = currentSession();
  if (!s) return null;
  return s.account.username || s.account.email || null;
}

/** Boot guard: hydrate the session, then validate it once with the server (GET /v1/auth/me). On a
 *  definite 401 (token revoked/expired) the session is cleared; a network blip keeps it (validateSession
 *  is lenient). On success it refreshes account fields and re-persists. Returns the live session or
 *  null. Safe to call once at startup, before painting the nav. */
export async function ensureValidSession(): Promise<Session | null> {
  startSessionAuthority();
  const initial = currentSession();
  if (!initial || !captureSessionOwnership(initial)()) return initial;
  // Explicit owned-legacy compatibility; loadSession/ownership reads never migrate.
  await migrateSession();
  const session = currentSession();
  if (!session) return null;
  const owns = captureSessionOwnership(session);
  const result = await validateSession(session);
  if (result === "invalid" && owns()) await signOut();
  reconcileAuthority();
  return currentSession();
}
/** Only the opaque attempt's privately authenticated candidate may be adopted. */
export async function adoptSession(attempt: AuthAttempt): Promise<AuthResult> {
  const result = await completeAuthAttempt(attempt);
  reconcileAuthority();
  return result;
}

/** Pull a string transport URL out of a synced add-on entry (the app emits {transportUrl,name}; the web
 *  Stremio import emits plain strings or {transportUrl}). */
function addonUrl(a: unknown): string | null {
  if (typeof a === "string") return a;
  if (a && typeof a === "object" && typeof (a as { transportUrl?: unknown }).transportUrl === "string") {
    return (a as { transportUrl: string }).transportUrl;
  }
  return null;
}

/** Coerce an unknown to an array of plain objects (the loose synced-doc shape). */
function asObjArr(v: unknown): Record<string, unknown>[] {
  return Array.isArray(v) ? (v.filter((x) => x && typeof x === "object") as Record<string, unknown>[]) : [];
}

function progressSeconds(value: unknown): number {
  const seconds = typeof value === "number" || typeof value === "string" ? Number(value) : NaN;
  return Number.isFinite(seconds) ? seconds : 0;
}

// All progress decisions compare milliseconds, including older seconds and ISO clocks.
function progressClock(value: unknown): number {
  const stamp = typeof value === "string" ? Date.parse(value)
    : typeof value === "number" ? (value < 1e12 ? value * 1000 : value) : 0;
  return Number.isFinite(stamp) && stamp > 0 ? stamp : 0;
}

/** Map synced library items (carrying t/d seconds + lastWatched + v resumeId) to CW entries. Shared by
 *  the owner library and each per-profile (byProfile) library so the logic stays in one place. */
function cwEntriesFrom(items: unknown): CWEntry[] {
  const arr = asObjArr(items);
  const out: CWEntry[] = [];
  arr.forEach((it, i) => {
    const item = libraryItem(it);
    if (!item || (it.v != null && it.v !== "" && !libraryText(it.v))) return;
    const t = progressSeconds(it.t), d = progressSeconds(it.d);
    if (t <= 0 || d <= 0 || t / d >= 0.95) return;
    // lastWatched may be an ISO string OR an epoch (seconds or ms). Missing/unparseable clocks retain
    // source order in the non-positive range. Never synthesize wall-clock freshness: doing that would
    // make an undated stale account row newer than a real local removal tombstone.
    const updatedAt = progressClock(it.lastWatched) || -i;
    out.push({
      ...item,
      resumeId: typeof it.v === "string" && it.v ? it.v : item.id, // overlay items carry the resume episode id
      position: t,
      duration: d,
      updatedAt,
    });
  });
  return out;
}

/** Build the web profile roster from the synced doc, mirroring the dashboard's normalizeDoc essentials:
 *  read vortx.profiles, collapse duplicate "main" rows (the duplicate-Main bug), drop deletedProfiles
 *  tombstones unconditionally, and overlay doc.profileEdits ONLY when it is newer than the mirror
 *  (editedAt > vortx.updatedAt) so a stale web edit never masks a newer device change. Returns the slim
 *  roster the web store needs. */
function rosterFromDoc(vortx: Record<string, unknown>, doc: Record<string, unknown>): SyncedProfile[] {
  let roster: SyncedProfile[] = asObjArr(vortx.profiles)
    .filter((p) => p.id != null)
    .map((p, i) => {
      const st = p.settings && typeof p.settings === "object" ? (p.settings as Record<string, unknown>) : {};
      const avatar = typeof st.avatar === "string" && st.avatar.trim() ? st.avatar.trim() : undefined;
      return { id: String(p.id), name: String(p.name ?? `Profile ${i + 1}`), main: !!p.main || i === 0, avatar, kids: st.isKids === true };
    });
  const mains = roster.filter((p) => p.main);
  if (mains.length > 1) {
    const drop = new Set(mains.slice(1).map((p) => p.id));
    roster = roster.filter((p) => !drop.has(p.id));
  }
  const tombIds = new Set((Array.isArray(vortx.deletedProfiles) ? vortx.deletedProfiles : []).map((x) => String(x)));
  if (tombIds.size) roster = roster.filter((p) => !tombIds.has(p.id));
  const edits = doc.profileEdits && typeof doc.profileEdits === "object" ? (doc.profileEdits as Record<string, unknown>) : null;
  if (edits && (Number(edits.editedAt) || 0) > (Number(vortx.updatedAt) || 0) && Array.isArray(edits.roster)) {
    const byId = new Map(roster.map((p) => [p.id, p] as const));
    for (const raw of edits.roster) {
      if (!raw || typeof raw !== "object") continue;
      const e = raw as Record<string, unknown>;
      if (e.id == null) continue;
      const id = String(e.id);
      if (tombIds.has(id)) continue;
      if (e.deleted) { byId.delete(id); continue; }
      const base = byId.get(id);
      const settings = e.settings as Record<string, unknown> | undefined;
      const kids = typeof settings?.isKids === "boolean" ? settings.isKids : base?.kids;
      if (base) byId.set(id, { ...base, kids, name: typeof e.name === "string" && e.name ? e.name : base.name });
      else byId.set(id, { id, name: String(e.name ?? "Profile"), main: false, kids });
    }
    roster = [...byId.values()];
  }
  return roster;
}

// The slim legacy roster omits PINs and retains absent or deleted overlays.
// Require a current, positively unlocked adult summary. Never retain PIN material.
type HeldViewer = { stamp: string; version: number };
let heldVersion = 0;
let copyAccess: {
  revision: number;
  allowed: Set<string>;
  playbackOnly: Set<string>;
  kidsPlayback: Set<string>;
  held: Map<string, HeldViewer>;
  main: { local: string; remote: string };
} | undefined;
const createdHere = new Set<string>();

function reviewCopyAccess(vortx: Record<string, unknown>, doc: Record<string, unknown>, roster: SyncedProfile[],
  previous?: typeof copyAccess): typeof copyAccess {
  const summary = vortx.profiles;
  const main = roster.find(row => row.main)?.id;
  if (!Array.isArray(summary) || !main || main !== mainProfileId(doc) || summary[0]?.main !== true ||
      summary.filter(row => row?.main).length !== 1) return;
  // Other clients fold UUID casing. Reject ambiguous spellings across carriers
  // without equating unrelated, case-sensitive opaque IDs.
  const aliases = new Map<string, string>();
  function observeID(value: unknown): value is string {
    if (typeof value !== "string" || !value.trim()) return false;
    if (!/^[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}$/i.test(value)) return true;
    const key = value.toLowerCase();
    if (aliases.has(key) && aliases.get(key) !== value) return false;
    aliases.set(key, value);
    return true;
  }
  const local = localProfiles();
  if (!local.every(row => observeID(row.id)) || ![...createdHere].every(observeID)) return;
  const owner = local[0].id;
  const edits = doc.profileEdits as Record<string, unknown> | undefined;
  const denied = new Set<string>();
  const restricted = new Set<string>();
  // A Kids summary may authorize opening a title with ordinary defaults.
  // Every supplied roster must agree. Never reuse its adult preference slot.
  const kids = new Set(summary.filter(row => row?.settings?.isKids === true && row.locked === false)
    .map(row => row.id));
  const protectedRows = new Map<string, string[]>();
  if (vortx.deletedProfiles !== undefined && !Array.isArray(vortx.deletedProfiles)) return;
  for (const id of vortx.deletedProfiles ?? []) {
    if (!observeID(id)) return;
    createdHere.delete(id);
    denied.add(id);
    restricted.add(id);
  }
  for (const list of [summary, vortx.roster, edits?.roster]) {
    if (list === undefined) continue;
    if (!Array.isArray(list)) return;
    const seen = new Set<string>();
    for (const row of list) {
      if (!row || !observeID(row.id) || seen.has(row.id)) return;
      seen.add(row.id);
      // A local row claimed by an account can never fall back to its old device grant.
      createdHere.delete(row.id);
      if ((row.main || row.isOwner) && row.id !== main) return;
      // Apple and Android repeat the summary's protection marker as "pin"
      // in the full roster. Only an exact repeat is covered by the summary.
      const repeatsProtection = list === vortx.roster && typeof row.pin === "string" && row.pin.length > 0 &&
        summary.some(item => item?.id === row.id && item.pinHash === row.pin);
      const limited = (row.pin && !repeatsProtection) || row.pending || row.deleted || row.restricted || row.kids || row.isKids ||
        row.settings?.isKids || row.settings?.kids || row.settings?.restricted || row.parental?.kids ||
        row.parental?.maturityCeiling != null || row.maturityCeiling != null || row.parental?.pin != null ||
        (row.parental?.locked !== undefined && row.parental.locked !== false);
      if (row.locked || row.pinHash || limited) denied.add(row.id);
      if (kids.has(row.id) && (row.pending || row.deleted || row.restricted || row.settings?.restricted ||
          row.pin || row.pinHash || row.parental?.pin != null || row.parental?.maturityCeiling != null ||
          row.maturityCeiling != null || [row.parental?.locked, row.locked].some(v => v !== undefined && v !== false) ||
          [row.kids, row.isKids, row.settings?.isKids, row.settings?.kids, row.parental?.kids]
            .some(v => v !== undefined && v !== true))) kids.delete(row.id);
      if (limited || row.locked && !row.pinHash && !repeatsProtection ||
          row.pinHash !== undefined && (typeof row.pinHash !== "string" || repeatsProtection && row.pinHash !== row.pin) ||
          row.locked !== undefined && typeof row.locked !== "boolean") restricted.add(row.id);
      // Legacy overlay rows omit profile protection. Compare the account's
      // existing opaque marker in memory only. Never retain a PIN or write a
      // new marker to storage, and never add this viewer to the allowed set.
      if (!limited && typeof row.pinHash === "string" && row.pinHash) {
        const markers = protectedRows.get(row.id) ?? [];
        markers.push(canonicalJSONHashSync([row.id, row.locked ?? null, row.pinHash,
          row.kids ?? null, row.isKids ?? null, row.settings?.isKids ?? null], "legacy-playing-viewer-v1"));
        protectedRows.set(row.id, markers);
      }
    }
  }
  const present = new Set(roster.map(row => row.id));
  const allowed = new Set<string>(), playbackOnly = new Set<string>(), held = new Map<string, HeldViewer>();
  const kidsPlayback = new Set<string>();
  const revision = sessionOwner().revision;
  // Even a sparse summary can identify a replacement main. Preserve the
  // identity through a rename, never through A → B → A or a new session.
  const sameMain = previous?.revision === revision && previous.main.local === owner && previous.main.remote === main;
  for (const row of summary) {
    if (row.id === owner && row.id !== main) return;
    const localId = row.id === main ? owner : row.id;
    const markers = protectedRows.get(row.id);
    if (markers && present.has(row.id) && !restricted.has(row.id) && !restricted.has(localId) &&
        typeof row.pinHash === "string" && row.pinHash) {
      const stamp = markers.join(":");
      const last = previous?.revision === revision ? previous.held.get(localId) : undefined;
      held.set(localId, last?.stamp === stamp ? last : { stamp, version: ++heldVersion });
    }
    const limited = denied.has(row.id) || denied.has(localId);
    if (!present.has(row.id)) continue;
    if (kids.has(row.id) && (!previous || sameMain && previous.kidsPlayback.has(localId)) &&
        !(Array.isArray(vortx.deletedProfiles) && vortx.deletedProfiles.includes(row.id)) &&
        (row.id === localId || !denied.has(localId)) && roster.some(p => p.id === row.id && p.kids)) {
      kidsPlayback.add(localId);
    }
    if (!limited && row.locked === false && row.settings?.isKids === false && (row.pinHash === undefined || row.pinHash === "")) {
      allowed.add(localId);
    } else if ((!limited || held.has(localId)) &&
        (!previous || (sameMain && previous.playbackOnly.has(localId) && previous.held.get(localId) === held.get(localId)))) {
      // A sparse legacy summary or unchanged protected viewer can retain
      // ordinary playback only. Never downgrade a revoked grant into one.
      playbackOnly.add(localId);
    }
  }
  // A restriction followed by an unlock must not revive an old request,
  // even if the player did not read the intermediate roster.
  const sameGrant = sameMain && previous.allowed.has(owner) === allowed.has(owner) &&
    previous.playbackOnly.has(owner) === playbackOnly.has(owner);
  return { revision, allowed, playbackOnly, kidsPlayback, held, main: sameGrant ? previous.main : { local: owner, remote: main } };
}

function captureProfileCopyAccess(id: string) {
  const { revision, session } = sessionOwner();
  const review = copyAccess;
  if (!session || !sameSession(settingsSyncState.session, session)) return null;
  const owns = captureSessionOwnership(session);
  const current = () => {
    const status = accountSyncStatus();
    return !hasNativeProfiles() && !status.projectionPending && !status.upgradeRequired &&
      !status.reconnectRequired && !status.unavailable && copyAccess === review &&
      (review ? review.revision === revision && (review.allowed.has(id) || createdHere.has(id))
        : !!status.empty && createdHere.has(id)) && owns();
  };
  return current() ? current : null;
}

/** Apply a decrypted sync document to local state (READ-ONLY merge: add-ons, library, metadata keys).
 *  Pure (no network) so it is unit-testable; hydrateFromAccount fetches the doc then calls this. Tolerant
 *  of any missing/odd key - a partial or foreign doc never throws. */
type ProjectionOutcome = "applied" | "partial" | "unavailable";
type PendingHistory = { confirm: (() => void)[]; grant?: typeof copyAccess; notify?: () => void };
let latestProjection = Symbol();
// Synchronous theme reads during legacy hydration can see an unchanged viewer's
// revision. This receipt never authorizes playback, progress or profile edits.
let paintingViewer: { projection: symbol; revision: number; id: string; version: number } | undefined;

export function applySyncDoc(doc: Record<string, unknown> | null | undefined): boolean {
  return applySyncDocument(doc) === "applied";
}

function applySyncDocument(doc: Record<string, unknown> | null | undefined, pending?: PendingHistory): ProjectionOutcome {
  const projection = latestProjection = Symbol();
  const first = settingsSyncState.playbackOwner;
  if (first && !first.current) {
    const before = selectedStorageProfile(false, "playback");
    const saved = localProfiles().find(row => row.id === first.local);
    const native = first.native && savedNativePlayback(first.native.scope);
    if (!before || before.owner !== first.owner || before.kids !== first.kids || before.nativeScope || before.id !== first.local ||
        saved?.recommendationSlot !== first.slot || saved?.playbackMain !== first.playbackMain ||
        first.native && (native?.id !== first.native.id || native.identity !== first.native.identity)) {
      settingsSyncState.playbackOwner = null;
    }
  }
  const previousAccess = copyAccess;
  settingsSyncState.localPlayback = undefined;
  copyAccess = undefined;
  if (!doc || typeof doc !== "object") {
    createdHere.clear();
    return "unavailable";
  }
  // Web add-on edits also write deletion clocks inside vortx. A roster, a
  // tombstone or an unknown account format must never look like a fresh owner.
  const mirror = doc.vortx;
  const webOnly = !Array.isArray(doc) && Object.keys(doc).every(key =>
    ["addons", "removedAddons", "webAddonRemovals", "webProgress", "apiKeys", "vortx"].includes(key)) &&
    (!("vortx" in doc) || !!mirror && typeof mirror === "object" && !Array.isArray(mirror) &&
      Object.keys(mirror).every(key => key === "deletedAddons" || key === "deletedAddonsTs"));
  observeBrowserOwner(webOnly);
  discardTransferredIntents(settingsSyncState);
  settingsSyncState.legacyBadgeProfile = false;
  if (Object.prototype.hasOwnProperty.call(doc, "nativeSync")) {
    createdHere.clear();
    try {
      const session = settingsSyncState.session;
      if (!session) return "unavailable";
      const view = projectNativeSync(doc, `account.${session.account.id.toLowerCase()}`)!;
      withSuppressedUp(() => applyNativeProjection(view, doc));
      return view.unsupported ? "partial" : "applied";
    } catch {
      const session = settingsSyncState.session;
      if (session) {
        const scope = `account.${session.account.id.toLowerCase()}`;
        blockNativeAccountProjection(scope); blockNativeProfiles(scope);
        window.dispatchEvent(new Event("vortx:addons-changed"));
      }
      return "unavailable"; // Present-invalid is not absence, nor permission to activate stale/unscoped data.
    }
  }
  appliedNativeProjection = null;
  setNativeAccountProjection(null);
  setNativeProfiles("", null);
  const revision = sessionOwner().revision;
  const current = () => projection === latestProjection && sessionOwner().revision === revision;
  try { withSuppressedUp(() => applySyncDocLocally(doc, previousAccess, current, pending)); }
  finally { if (paintingViewer?.projection === projection) paintingViewer = undefined; }
  if (current()) settingsSyncState.legacyBadgeProfile = mainProfileId(doc) !== null;
  return "applied";
}

function nativeSettingsPatch(profile: NativeSyncProjection["profiles"][number]): Partial<Settings> {
  const patch = settingsPatchFromDoc({ vortx: { profiles: [{ id: profile.id, main: true, settings: profile.settings }] } });
  for (const key of BADGE_KEYS) delete patch[key]; // Flat backup keys are never profile authority.
  return profileBadgeRevision(profile) === undefined ? patch : { ...patch, ...badgeLookFromProfile(profile.settings) };
}

// Watch and library updates still refresh the page, but do not replace
// the viewer's installed sources while an episode is playing.
function nativeSourceState(view: NativeSyncProjection): string {
  const { libraryByProfile, continueByProfile, episodeAlternatesByProfile, watchBasisByProfile,
    watchRemovalsByProfile, watchlistByProfile, ...sources } = view;
  return JSON.stringify(sources);
}

function applyNativeProjection(view: NativeSyncProjection, doc: Record<string, unknown>): void {
  const previous = appliedNativeProjection;
  const changed = JSON.stringify(previous) !== JSON.stringify(view);
  appliedNativeProjection = view;
  // A legacy look edit cannot migrate into a native profile with a different binding.
  // Keep its local profile snapshot and retire only the unsupported outbound fields.
  let retiredBadges = false;
  for (const key of BADGE_KEYS) {
    if (!settingsSyncState.pendingKeys.delete(key)) continue;
    settingsSyncState.nativeSettingKeys.delete(key);
    delete settingsSyncState.nativeSettingBindings[key];
    retiredBadges = true;
  }
  if (retiredBadges) {
    if (!settingsSyncState.pendingKeys.size) settingsSyncState.pendingSettings = null;
    persistIntents(settingsSyncState);
  }
  setNativeAccountProjection(view, () => ({
    addons: Object.values(settingsSyncState.addonIntents).filter((intent) =>
      intent.profileId === view.ownerProfileId && view.profiles.find((profile) => profile.main)?.binding === intent.binding),
    progress: Object.fromEntries(Object.values(settingsSyncState.progressIntents).filter(({ scope, binding }) => {
      const profile = view.profiles.find((profile) => profile.main ? scope === "" : profile.id === scope);
      return !!profile && profile.binding === binding;
    }).map(intent => [intent.scope, intent])),
    watchlist: Object.values(settingsSyncState.hostIntents).filter((edit) => !edit.intent.global && Object.keys(edit.intent.fields)[0].startsWith("watchlist.")).flatMap(({ intent }) =>
      Object.values(intent.fields).map((value) => {
        const field = Object.keys(intent.fields)[0], parts = field.split(".");
        const token = parts[2].replace(/-/g, "+").replace(/_/g, "/");
        return { profileId: intent.target.profileId, binding: intent.target.binding, type: parts[1],
          id: atob(token + "=".repeat((4 - token.length % 4) % 4)), value: value as Record<string, unknown> | null };
      })),
  }));
  const rosterChanged = setNativeProfiles(view.scope, [...view.profiles].sort((a, b) => Number(b.main) - Number(a.main) || a.id.localeCompare(b.id))
    .map((profile) => ({ ...profile, look: nativeSettingsPatch(profile), badgeRevision: profileBadgeRevision(profile),
      pendingBadges: settingsSyncState.profileIntents[JSON.stringify(hostTarget(view, profile))]?.look,
      restricted: profile.pending || profile.locked || profile.kids })));
  observePlaybackOwner();
  settingsSyncState.profileAtLastChange = activeProfileId();
  const owner = view.profiles.find((profile) => profile.main)!;
  // Migrate already-durable local look overlays into the same target-bound outbound journal.
  // A projection/hydration is not a new edit: only explicit retained look bytes are recovered.
  let recovered = false;
  for (const profile of view.profiles) {
    const target = hostTarget(view, profile), look = pendingNativeLookIntent(profile.id, profile.binding);
    if (Object.keys(look).length && !settingsSyncState.profileIntents[JSON.stringify(target)]) {
      queueProfileLook(settingsSyncState, profile.id, profile.binding, look); recovered = true;
    }
  }
  // Recover the previously durable supported settings slice only under its originally captured
  // binding. Receiving a different slot is never permission to retarget a queued action.
  const restored = { ...settingsSyncState.retainedNativeSettings[nativeSettingsTarget(owner)] };
  for (const key of settingsSyncState.pendingKeys) if (settingsSyncState.pendingSettings &&
    settingsSyncState.nativeSettingBindings[key] === nativeSettingsTarget(owner)) Object.assign(restored, { [key]: settingsSyncState.pendingSettings[key] });
  for (const [rawKey, value] of Object.entries(restored)) {
    const key = rawKey as keyof Settings, field = hostSettingField(key);
    if (!field) continue;
    if (settingsSyncState.pendingKeys.has(key) && settingsSyncState.nativeSettingBindings[key] !== nativeSettingsTarget(owner)) continue;
    const target = hostTarget(view, owner), id = JSON.stringify([target, true, field]);
    if (!settingsSyncState.hostIntents[id]) { queueHostSetting(settingsSyncState, key, value); persistIntents(settingsSyncState); scheduleIntentPush(settingsSyncState, 350); }
  }
  if (Object.keys(restored).some((key) => PLAYBACK_SETTING_KEYS.includes(key as keyof Settings)) &&
    !Object.values(settingsSyncState.hostIntents).some((edit) => !edit.intent.global && "playback" in edit.intent.fields && edit.intent.target.binding === owner.binding)) {
    queuePlaybackSettings(settingsSyncState, { ...settingsSyncState.ownerSettingsSnapshot, ...restored }, Object.keys(restored) as (keyof Settings)[]);
    recovered = true;
  }
  if (recovered) { persistIntents(settingsSyncState); scheduleIntentPush(settingsSyncState, 350); }
  const keys = doc.apiKeys && typeof doc.apiKeys === "object" ? doc.apiKeys as Record<string, unknown> : {};
  const ownerPatch: Partial<Settings> = { ...ACCOUNT_SCOPED_SETTING_DEFAULTS, ...NATIVE_HOST_SETTING_DEFAULTS, ...view.globals, ...nativeSettingsPatch(owner),
    ...localProfiles().find((profile) => profile.id === owner.id)?.look, tmdbKey: typeof keys.tmdb === "string" ? keys.tmdb : "",
    mdblistKey: typeof keys.mdblist === "string" ? keys.mdblist : "" };
  Object.assign(ownerPatch, settingsSyncState.retainedNativeSettings[nativeSettingsTarget(owner)]);
  for (const key of settingsSyncState.pendingKeys) {
    if (settingsSyncState.pendingSettings && (!settingsSyncState.nativeSettingKeys.has(key) ||
      settingsSyncState.nativeSettingBindings[key] === nativeSettingsTarget(owner))) Object.assign(ownerPatch, { [key]: settingsSyncState.pendingSettings[key] });
  }
  const ownerSettings = mergeOwnerSettings(ownerPatch);
  const active = view.profiles.find((profile) => profile.id === activeProfileId())!;
  const activeLook: Partial<Settings> = localProfiles().find((profile) => profile.id === active.id)?.look ?? nativeSettingsPatch(active);
  const look = Object.fromEntries(PROFILE_SCOPED_SETTING_KEYS.filter((key) => key in activeLook).map((key) => [key, activeLook[key]]));
  applySettingsSnapshot(active.main ? ownerSettings : { ...sharedSettingsPatch(ownerSettings), ...look });
  if (changed || rosterChanged) {
    const libraryOnly = !rosterChanged && !!previous && nativeSourceState(previous) === nativeSourceState(view);
    window.dispatchEvent(new CustomEvent("vortx:addons-changed", { detail: { libraryOnly } }));
  }
  if (rosterChanged) window.dispatchEvent(new CustomEvent("vortx:profile-changed", { detail: { fromSync: true } }));
}

function applySyncDocLocally(doc: Record<string, unknown>, previous: typeof copyAccess, current: () => boolean, pending?: PendingHistory): void {
  const vortx = (doc.vortx && typeof doc.vortx === "object" ? doc.vortx : {}) as Record<string, unknown>;

  const roster = rosterFromDoc(vortx, doc);
  const reviewed = reviewCopyAccess(vortx, doc, roster, previous);
  const id = activeProfileId();
  const held = reviewed?.held.get(id);
  if (held && reviewed && reviewed.main === previous?.main && reviewed.playbackOnly.has(id) &&
      previous.held.get(id) === held && current()) {
    paintingViewer = { projection: latestProjection, revision: reviewed.revision, id, version: held.version };
  }

  let publishSettings: (() => void) | undefined;
  const afterMerge = (publish: () => void) => { publishSettings = publish; };

  // Settings read-down: metadata API keys (doc.apiKeys) + the app/dashboard per-profile appearance,
  // playback and stream-filter settings (doc.vortx.profiles[main].settings / doc.profileEdits). Merge
  // them into the owner's complete snapshot. Apply that snapshot live only while the owner is active:
  // account hydration must not replace an overlay profile's local look. The live application is wrapped
  // in suppressUp so hydration cannot bounce back up as a web-authored change (see the write-up below).
  const keys = (doc.apiKeys && typeof doc.apiKeys === "object" ? doc.apiKeys : {}) as Record<string, unknown>;
  const metadataPatch: Partial<Settings> = {
    tmdbKey: typeof keys.tmdb === "string" ? keys.tmdb : "",
    mdblistKey: typeof keys.mdblist === "string" ? keys.mdblist : "",
  };
  const settingsPatch = settingsPatchFromDoc(doc);
  const ownerPatch: Partial<Settings> = { ...metadataPatch, ...settingsPatch };
  // A pull can race a local edit or failed PUT. Keep that edit live until its durable intent is ACKed.
  for (const key of settingsSyncState.pendingKeys) {
    if (settingsSyncState.pendingSettings) Object.assign(ownerPatch, { [key]: settingsSyncState.pendingSettings[key] });
  }
  if (Object.keys(ownerPatch).length) {
    const ownerSettings = mergeOwnerSettings(ownerPatch);
    if (isOwnerProfile(activeProfileId())) {
      applySettingsSnapshot(ownerSettings, afterMerge);
    } else {
      const sharedPatch = sharedSettingsPatch(ownerPatch);
      if (Object.keys(sharedPatch).length) {
        applySettingsSnapshot(sharedPatch, afterMerge);
      }
    }
  }

  // A synchronous listener may already have installed another
  // document. Never attribute the remainder of this receive to its replacement.
  if (!current()) return;
  // Add-ons: the app summary (vortx.addons: [{transportUrl,name}]) + the web Stremio import (doc.addons).
  // Membership union first (never drops a local add-on), then apply the synced ORDER (vortx order wins,
  // Cinemeta stays pinned first).
  const urls: string[] = [];
  for (const a of Array.isArray(vortx.addons) ? vortx.addons : []) {
    const u = addonUrl(a);
    if (u) urls.push(u);
  }
  for (const a of Array.isArray(doc.addons) ? doc.addons : []) {
    const u = addonUrl(a);
    if (u) urls.push(u);
  }
  // Removal set: a URL deleted on ANY surface. mergeInstalledAddons only ever UNIONs, so without subtracting
  // this a deleted add-on still in vortx.addons (app channel), a Stremio re-import, or one removed on an
  // Apple device would be added straight back - THAT is the "I removed YouTube/Watch Hub but it keeps coming
  // back" bug. Three sources, all folded (matching the app's own union): doc.removedAddons keys (this web
  // stack's tombstones) + doc.webAddonRemovals (the flat mirror) + doc.vortx.deletedAddons (removals done in
  // the Apple app). Normalize (trim+lowercase) BOTH sides so casing differences can't cause a miss - the app
  // keys its tombstones the same way. Re-adding a URL clears the web tombstone (add wins LWW).
  const { removed: removedNorm, deferred } = addonImportAdmission(
    doc, urls, settingsSyncState.session?.account.id, canonicalJSONHashSync);
  for (const intent of Object.values(settingsSyncState.addonIntents)) {
    const normalized = normalizeAddonUrl(intent.url);
    if (intent.added) { removedNorm.delete(normalized); deferred.delete(normalized); urls.push(intent.url); }
    else removedNorm.add(normalized);
  }
  const liveUrls = urls.filter((u) => !removedNorm.has(normalizeAddonUrl(u)) && !deferred.has(normalizeAddonUrl(u)));
  const addedChanged = mergeInstalledAddons(liveUrls);
  const toPrune = removedNorm.size ? installedUrls().filter((u) => removedNorm.has(normalizeAddonUrl(u))) : [];
  const prunedChanged = toPrune.length ? pruneInstalledAddons(toPrune) : false;
  const addonsChanged = addedChanged || prunedChanged;
  const orderChanged = applyAddonOrder(liveUrls);

  // Owner library (vortx.library: [{id,name,type,poster,t,d,lastWatched,v,...}]). The app emits t/d in
  // seconds (the dashboard + now the web app derive Continue Watching from each item's progress).
  const libraryChanged = mergeLibrary(vortx.library);
  if (!current()) return;

  // Profiles roster + per-profile (byProfile) library/CW. Without this the webapp only ever showed the
  // local "You" profile and never the user's real synced roster, and secondary profiles had empty
  // libraries. Ports the dashboard normalizeDoc essentials (roster + tombstones + profileEdits overlay)
  // and writes each profile's library/CW into its own scoped store keys. Read-only: never deletes.
  copyAccess = reviewed;
  paintingViewer = undefined;
  // Roster and library notifications can synchronously install a different grant.
  if (pending) pending.grant = copyAccess;
  const afterAdmission = pending?.confirm;
  if (!copyAccess) createdHere.clear(); // A sparse or ambiguous claim cannot preserve device provenance.
  const admitted = new Set([...(copyAccess?.allowed ?? []), ...createdHere]);
  const playbackOnly = new Set(copyAccess?.kidsPlayback);
  if (copyAccess) for (const id of copyAccess.held.keys()) {
    if (copyAccess.playbackOnly.has(id)) playbackOnly.add(id);
  }
  const rosterChanged = !browserUpNextSlot(activeProfileId()) && mergeSyncedProfiles(roster, admitted, playbackOnly);
  if (!current()) return;
  observePlaybackOwner();
  // Apply markers before live rows. Native clients interpret removed.byProfile as
  // whole-title dismissals, so played-episode finishes travel in a separate sibling.
  const webProg = doc.webProgress && typeof doc.webProgress === "object" ? (doc.webProgress as Record<string, unknown>) : null;
  const removed = markerSlots(webProg?.removed), finished = markerSlots(webProg?.finished);
  let cwChanged = mergeContinueWatchingTombstonesForScope("", progressMarkers(removed.owner, finished.owner));
  const viewers = new Set([...Object.keys(removed.byProfile ?? {}), ...Object.keys(finished.byProfile ?? {})]);
  for (const pid of viewers) {
    if (!pid) continue;
    const markers = progressMarkers(removed.byProfile?.[pid], finished.byProfile?.[pid]);
    if (mergeContinueWatchingTombstonesForScope(pid, markers)) cwChanged = true;
  }
  // The local owner ID may now represent a different main. Bind the received
  // progress proof only after the current roster and its grants are installed.
  if (mergeContinueWatching([...cwEntriesFrom(vortx.continueWatching), ...cwEntriesFrom(vortx.library)], afterAdmission)) cwChanged = true;
  // First paint can use a cached roster before its permissions arrive. Refresh even if
  // the names and IDs were unchanged, once the current viewer is positively admitted.
  const active = activeProfileId();
  const grantArrived = !previous && !!copyAccess && (admitted.has(active) || playbackOnly.has(active));
  const protectionChanged = previous?.held.get(active) !== copyAccess?.held.get(active);
  let byProfileChanged = false;
  const byProfile = vortx.byProfile && typeof vortx.byProfile === "object" ? (vortx.byProfile as Record<string, unknown>) : null;
  if (byProfile) {
    for (const pid of Object.keys(byProfile)) {
      const bp = byProfile[pid];
      if (!bp || typeof bp !== "object") continue;
      const rec = bp as Record<string, unknown>;
      // Apple writes the same timestamped canonical-key removals beside this profile's library. Fold them
      // before its live rows, in addition to webProgress.removed above, so either surface can dismiss safely.
      if (mergeContinueWatchingTombstonesForScope(pid, tombstonesFrom(rec.removed))) byProfileChanged = true;
      if (mergeLibraryForScope(pid, rec.library)) byProfileChanged = true;
      if (!current()) return;
      const cwSrc = Array.isArray(rec.continueWatching) ? rec.continueWatching : rec.library;
      if (mergeContinueWatchingForScope(pid, cwEntriesFrom(cwSrc), afterAdmission)) byProfileChanged = true;
    }
  }

  // Web-written watch progress (the bilateral doc.webProgress field this client also WRITES). Shape:
  // { editedAt, owner: [entry], byProfile: { <overlayId>: [entry] } }, entry = {id,type,v,t,d,lastWatched}.
  // Mirrors the app's "owner top-level, overlays under byProfile" convention so the owner's web progress
  // merges into the base scope (not a phantom scope keyed by the owner's profile id). Merging it back means
  // what you watched on one browser shows on another even before the apps round-trip it into vortx.library.
  if (webProg) {
    if (Array.isArray(webProg.owner) && mergeContinueWatching(cwEntriesFrom(webProg.owner), afterAdmission)) cwChanged = true;
    const wpBy = webProg.byProfile && typeof webProg.byProfile === "object" ? (webProg.byProfile as Record<string, unknown>) : null;
    if (wpBy) {
      for (const pid of Object.keys(wpBy)) {
        if (mergeContinueWatchingForScope(pid, cwEntriesFrom(wpBy[pid]), afterAdmission)) byProfileChanged = true;
      }
    }
  }

  // A stopped video has no next timeupdate to repair controls withdrawn by
  // a transient empty grant. Paint once, under the actual viewer of this reply.
  if (!current()) return;
  publishSettings?.();
  if (!current()) return;
  // Re-render: any add-on/library/CW change reloads the nav; a roster change repaints the profile switcher
  // and the scoped Home/Library/Continue-Watching for the active profile.
  const notify = () => {
    if (typeof window === "undefined") return;
    if (addonsChanged || orderChanged || libraryChanged || cwChanged || rosterChanged || byProfileChanged) {
      const libraryOnly = !addonsChanged && !orderChanged && !rosterChanged;
      window.dispatchEvent(new CustomEvent("vortx:addons-changed", { detail: { libraryOnly } }));
    }
    if (rosterChanged || grantArrived || protectionChanged) window.dispatchEvent(new CustomEvent("vortx:profile-changed", { detail: { fromSync: true } }));
  };
  // Listeners recheck local access synchronously. On recovery publish the
  // new roster only once the previous read error no longer masks its grant.
  if (pending && pending.grant) pending.notify = notify;
  else notify();
}

function markerSlots(value: unknown): { owner?: unknown; byProfile?: Record<string, unknown> } {
  if (!value || typeof value !== "object" || Array.isArray(value)) return {};
  const { owner, byProfile } = value as Record<string, unknown>;
  return { owner, byProfile: byProfile && typeof byProfile === "object" && !Array.isArray(byProfile)
    ? byProfile as Record<string, unknown> : undefined };
}

function progressMarkers(removed: unknown, finished: unknown): CWTombstone[] {
  return [...tombstonesFrom(removed), ...tombstonesFrom(finished).filter(isEpisodeFinish)];
}

function tombstonesFrom(value: unknown): CWTombstone[] {
  if (!Array.isArray(value)) return [];
  return value.filter((entry): entry is CWTombstone => {
    if (!entry || typeof entry !== "object") return false;
    const record = entry as Record<string, unknown>;
    return Array.isArray(record.keys) && record.keys.every((key) => typeof key === "string") &&
      typeof record.removedAt === "number" && Number.isFinite(record.removedAt);
  });
}

/** After sign-in, pull the account's encrypted sync document and apply it locally, so the user's add-ons,
 *  library, and metadata keys come over from their other VortX devices. Fail-soft: a missing or
 *  undecryptable doc never blocks sign-in. */
export async function hydrateFromAccount(session: Session): Promise<void> {
  if (receiveState && sameSession(receiveState.session, session)) {
    await requestAccountPull(receiveState);
    return;
  }
  const ownsStoredSession = captureStoredSession(session);
  const isCurrent = () => sameSession(settingsSyncState.session, session) && settingsSyncState.ownsStoredSession() && ownsStoredSession();
  try {
    const status = await fetchSync(session, { isCurrent });
    if (isCurrent() && status.contents && !status.decryptFailed) applySyncDoc(status.contents);
    else if (isCurrent() && !status.synced) {
      observeBrowserOwner(true);
      observePlaybackOwner();
    }
  } catch {
    // network / decrypt failure: sign-in still succeeds with local state.
  }
}

interface ReceiveState {
  session: Session;
  ownsStoredSession: () => boolean;
  receivedVersion?: number;
  appliedVersion?: number;
  projection?: ProjectionOutcome;
  readProblem?: "unavailable" | "reconnect";
  empty?: true;
  pull: Promise<void> | null;
  pullAgain: boolean;
  fullRead: boolean;
  abort: AbortController | null;
  socket: WebSocket | null;
  pollTimer?: ReturnType<typeof setTimeout>;
  reconnectTimer?: ReturnType<typeof setTimeout>;
  reconnectAttempt: number;
}

let receiveStarted = false;
let receiveState: ReceiveState | null = null;

function syncIsActive(): boolean {
  return (typeof document === "undefined" || document.visibilityState !== "hidden") &&
    (typeof navigator === "undefined" || navigator.onLine !== false);
}

function isCurrentReceiver(state: ReceiveState): boolean {
  return receiveStarted && receiveState === state && sameSession(settingsSyncState.session, state.session) && state.ownsStoredSession();
}

function disposeReceiver(state: ReceiveState): void {
  if (state.pollTimer) clearTimeout(state.pollTimer);
  if (state.reconnectTimer) clearTimeout(state.reconnectTimer);
  state.pollTimer = state.reconnectTimer = undefined;
  state.abort?.abort();
  if (state.socket) {
    state.socket.onopen = state.socket.onmessage = state.socket.onerror = state.socket.onclose = null;
    state.socket.close();
    state.socket = null;
  }
}

function bindReceiveSession(session: Session | null): void {
  if (!receiveStarted) return;
  if (session && receiveState && sameSession(receiveState.session, session)) return;
  if (receiveState) disposeReceiver(receiveState);
  receiveState = session ? {
    session: { ...session, account: { ...session.account }, dataKey: session.dataKey.slice() },
    ownsStoredSession: captureStoredSession(session),
    pull: null, pullAgain: false, fullRead: false, abort: null, socket: null, reconnectAttempt: 0,
  } : null;
  if (receiveState) resumeReceiver(receiveState, true);
  notifyReceiveStatus();
}

function resumeReceiver(state: ReceiveState, flushWrites = false): void {
  if (!isCurrentReceiver(state) || !syncIsActive()) return;
  discardTransferredIntents(settingsSyncState);
  if (!settingsSyncState.writeQueued && restoreIntents(settingsSyncState, true)) {
    withSuppressedUp(() => applySettingsSnapshot(isOwnerProfile(activeProfileId())
      ? settingsSyncState.ownerSettingsSnapshot : sharedSettingsPatch(settingsSyncState.ownerSettingsSnapshot)));
    persistIntents(settingsSyncState);
    scheduleIntentPush(settingsSyncState, 350);
  }
  for (const key of settingsSyncState.journalOwners) claimJournal(settingsSyncState, key);
  void requestAccountPull(state, flushWrites && state.projection === "unavailable");
  connectReceiver(state);
  if (!state.pollTimer) state.pollTimer = setTimeout(() => {
    state.pollTimer = undefined;
    resumeReceiver(state);
  }, 3_000);
  if (flushWrites && hasPendingIntents(settingsSyncState)) {
    if (settingsSyncState.pushTimer) clearTimeout(settingsSyncState.pushTimer);
    queueSettingsPush(settingsSyncState);
  }
}

// Sample the clipped window anew, even at the cap. Only the nominal delay doubles.
function reconnectDelayMs(attempt: number, random: () => number = Math.random): number {
  const baseMs = Math.min(30_000, 1_000 * 2 ** Math.min(attempt, 5));
  const lower = Math.max(1_000, baseMs * 0.75);
  const upper = Math.min(30_000, baseMs * 1.25);
  const sample = Math.max(0, Math.min(1 - Number.EPSILON, random()));
  return lower + Math.floor(sample * (upper - lower + 1));
}

function connectReceiver(state: ReceiveState): void {
  if (state.socket || state.reconnectTimer || typeof WebSocket === "undefined") return;
  const retry = (): void => {
    if (!isCurrentReceiver(state) || !syncIsActive() || state.reconnectTimer) return;
    state.reconnectTimer = setTimeout(() => {
      state.reconnectTimer = undefined;
      if (isCurrentReceiver(state) && syncIsActive()) connectReceiver(state);
    }, reconnectDelayMs(state.reconnectAttempt++));
  };
  try {
    const socket = connectSyncSocket(state.session);
    state.socket = socket;
    socket.onopen = () => {
      if (!isCurrentReceiver(state) || state.socket !== socket) return;
      state.reconnectAttempt = 0;
      void requestAccountPull(state); // closes the write-between-initial-GET-and-socket-open gap
    };
    socket.onmessage = (event) => {
      if (!isCurrentReceiver(state) || state.socket !== socket || !syncIsActive()) return;
      try {
        const message = JSON.parse(String(event.data));
        if (message.type === "updated" && Number.isSafeInteger(message.version) &&
          (state.receivedVersion === undefined || message.version > state.receivedVersion)) {
          void requestAccountPull(state);
        }
      } catch { /* Invalid notifications carry no account content and cannot trigger application. */ }
    };
    socket.onclose = () => {
      if (state.socket !== socket) return;
      state.socket = null;
      retry();
    };
    socket.onerror = () => {
      if (state.socket !== socket) return;
      state.socket = null;
      socket.onclose = null;
      socket.close();
      retry();
    };
  } catch { retry(); }
}

function requestAccountPull(state: ReceiveState, fullRead = false): Promise<void> {
  if (!isCurrentReceiver(state) || !syncIsActive()) return Promise.resolve();
  state.fullRead ||= fullRead;
  if (state.pull) {
    state.pullAgain = true;
    return state.pull;
  }
  const run = async (): Promise<void> => {
    do {
      state.pullAgain = false;
      const version = state.fullRead ? undefined : state.receivedVersion;
      state.fullRead = false;
      const abort = new AbortController();
      state.abort = abort;
      const deadline = setTimeout(() => abort.abort(), 15_000);
      try {
        const status = await fetchSync(state.session, { version, signal: abort.signal,
          isCurrent: () => isCurrentReceiver(state) && syncIsActive() });
        if (!isCurrentReceiver(state) || !syncIsActive() || abort.signal.aborted) return;
        if (status.decryptFailed) {
          state.readProblem = "unavailable";
        } else if (status.unchanged) {
          state.readProblem = undefined;
        } else if (status.contents && (state.receivedVersion === undefined || status.version! >= state.receivedVersion)) {
          recordAccountProjection(state, status.contents, status.version);
        } else if (!status.synced && state.receivedVersion === undefined) {
          state.readProblem = undefined;
          state.empty = true;
          observeBrowserOwner(true);
          observePlaybackOwner();
        } else {
          state.readProblem = "unavailable";
        }
        notifyReceiveStatus();
      } catch (error) {
        if (isCurrentReceiver(state) && syncIsActive()) {
          state.readProblem = error instanceof SyncSessionExpiredError ? "reconnect" : "unavailable";
          notifyReceiveStatus();
        }
      }
      finally {
        clearTimeout(deadline);
        if (state.abort === abort) state.abort = null;
      }
    } while (state.pullAgain && isCurrentReceiver(state) && syncIsActive());
  };
  state.pull = run().finally(() => { state.pull = null; });
  return state.pull;
}

function recordAccountProjection(state: ReceiveState, contents: Record<string, unknown>, version?: number): void {
  const recovering = !!state.readProblem || (state.projection !== undefined && state.projection !== "applied");
  // A failed receive still blocks every profile until a later projection succeeds.
  // Publish and confirm this projection only, never replay the document.
  const proofs: PendingHistory | undefined = recovering ? { confirm: [] } : undefined;
  const projection = applySyncDocument(contents, proofs);
  state.readProblem = undefined;
  state.empty = undefined;
  state.projection = projection;
  state.receivedVersion = version;
  if (projection === "applied") {
    state.appliedVersion = version;
    if (proofs?.notify && proofs.grant === copyAccess && isCurrentReceiver(state)) withSuppressedUp(proofs.notify);
    // The notifications themselves may have changed the grant.
    if (proofs && copyAccess && proofs.grant === copyAccess && isCurrentReceiver(state)) {
      for (const confirm of proofs.confirm) confirm();
    }
  }
  if (recovering && projection === "applied" && copyAccess && typeof window !== "undefined") {
    window.dispatchEvent(new CustomEvent("vortx:profile-changed", { detail: { fromSync: true } }));
  }
}

/** A user-requested read retries projection even when the server revision has not changed. */
export function retryAccountSync(): Promise<void> {
  const state = receiveState;
  return state ? requestAccountPull(state, true) : Promise.resolve();
}

/** One automatic receiving lifecycle for this page. Account/token changes retire old callbacks. */
export function startAccountSync(): () => void {
  startSessionAuthority();
  reconcileAuthority();
  receiveStarted = true;
  bindReceiveSession(currentSession());
  const catchUp = (): void => {
    if (!receiveState) return;
    if (syncIsActive()) resumeReceiver(receiveState, true);
    else disposeReceiver(receiveState);
  };
  const pause = (): void => {
    if (receiveState) disposeReceiver(receiveState);
    releaseJournals(settingsSyncState);
  };
  window.addEventListener("online", catchUp);
  window.addEventListener("offline", catchUp);
  window.addEventListener("pageshow", catchUp);
  window.addEventListener("pagehide", pause);
  document.addEventListener("visibilitychange", catchUp);
  return () => {
    receiveStarted = false;
    if (receiveState) disposeReceiver(receiveState);
    receiveState = null;
    window.removeEventListener("online", catchUp);
    window.removeEventListener("offline", catchUp);
    window.removeEventListener("pageshow", catchUp);
    window.removeEventListener("pagehide", pause);
    document.removeEventListener("visibilitychange", catchUp);
  };
}

export function accountSyncStatus(): { receivedVersion?: number; appliedVersion?: number; projectionPending: boolean;
  upgradeRequired?: true; reconnectRequired?: true; unavailable?: true; empty?: true } {
  const state = receiveState;
  return { receivedVersion: state?.receivedVersion, appliedVersion: state?.appliedVersion,
    projectionPending: state?.projection !== undefined && state.projection !== "applied",
    ...(settingsSyncState.upgradeRequired ? { upgradeRequired: true as const } : {}),
    ...(settingsSyncState.writeReconnectRequired || state?.readProblem === "reconnect" || sessionOwner().mode === "blocked" ? { reconnectRequired: true as const } : {}),
    ...(state?.readProblem === "unavailable" || state?.projection === "unavailable" ? { unavailable: true as const } : {}),
    ...(state?.empty ? { empty: true as const } : {}) };
}

function notifyReceiveStatus(): void {
  if (typeof window !== "undefined") window.dispatchEvent(new Event("vortx:account-sync-changed"));
}

// --- Two-way sync: push web-authored changes back to the account --------------------------------
// The webapp writes ONLY web-owned sibling keys: doc.profileEdits (the main profile's settings),
// doc.addons (installed add-ons) and doc.webProgress. It NEVER writes doc.vortx.* (app-authoritative). Every write
// goes through mutateSyncDoc (optimistic concurrency: read version, merge, PUT version+1, retry on a
// stale-version rejection) so a concurrent app/device write is never clobbered.

const SETTINGS_PUSH_DELAY = 800;
const SETTINGS_RETRY_DELAY = 1_000;
const API_KEY_SETTING_KEYS: readonly (keyof Settings)[] = ["tmdbKey", "mdblistKey"];
const NATIVE_HOST_SETTING_DEFAULTS: Partial<Settings> = { autoplayTrailers: true, directLinksOnly: false, performance: "auto" };
// These are exactly the fields this module hydrates from and writes to the account document. Resetting
// them on an identity change prevents account A from remaining live while account B is still hydrating.
// Settings absent here are device-local and intentionally survive the transition.
const ACCOUNT_SCOPED_SETTING_DEFAULTS: Partial<Settings> = {
  ...BADGE_DEFAULTS,
  accentID: "vortx",
  background: "warm",
  textScale: 1,
  audioLang: "",
  subtitleLang: "",
  subtitlesMode: "always",
  tmdbKey: "",
  mdblistKey: "",
  subtitleScale: 1,
  useAddonOrder: false,
  sourceOrder: ["debrid", "usenet", "torrent", "direct"],
  safetyFilter: "off",
  hideWords: "",
  requireWords: "",
  instantOnly: false,
  hideDeadTorrents: false,
  hdrOnly: false,
  hideAV1: false,
  maxQuality: 0,
  maxFileSizeGB: 0,
  subtitleFont: "modern",
  subtitleColor: "white",
  subtitleEdge: "outline",
};

// Settings the account decides that this browser reads but never writes: Match words as patterns says how the
// synced Hide and Require words read (see settingsPatchFromDoc). Reset with the account-scoped settings on an
// identity change, and never queued for the account, so it is in none of the sync lists.
const ACCOUNT_READ_SETTING_DEFAULTS: Partial<Settings> = {
  keywordsAreRegex: false,
};

interface SettingsSyncState {
  legacyBadgeProfile: boolean;
  localPlayback?: { id: string; kids: boolean };
  awaitingNative?: { selection: number; id: string; identity: string };
  playbackOwner?: {
    local: string; owner: boolean; slot?: string; playbackMain?: string; revision: number; selection: number; protected: boolean; kids: boolean;
    native?: { scope: string; id: string; identity: string };
    current?: () => boolean;
  } | null;
  session: Session | null;
  requiresStoredSession: boolean;
  ownsStoredSession: () => boolean;
  suppressUpDepth: number;
  pushTimer: ReturnType<typeof setTimeout> | undefined;
  pendingKeys: Set<keyof Settings>;
  nativeSettingKeys: Set<keyof Settings>;
  nativeSettingBindings: Partial<Record<keyof Settings, string>>;
  retainedNativeSettings: Record<string, Partial<Settings>>;
  pendingSettings: Settings | null;
  writeQueued: boolean;
  profileAtLastChange: string;
  ownerSettingsSnapshot: Settings;
  addonIntents: Record<string, AddonIntent>;
  progressIntents: Record<string, ProgressIntent & { scope: string }>;
  hostIntents: Record<string, QueuedHostEdit>;
  profileIntents: Record<string, QueuedProfileEdit>;
  addonEvents: Record<string, QueuedAddonEvent>;
  hostCounter: number;
  revision: number;
  retryAttempt: number;
  upgradeRequired: boolean;
  writeReconnectRequired: boolean;
  journalSources: Map<string, string>;
  journalOwners: Set<string>;
}

interface AddonIntent { url: string; added: boolean; at: number; revision: number; profileId?: string; binding?: string;
  descriptor?: { transportUrl: string; name: string; manifest: unknown } }
interface ProgressIntent { entries: WebProgressEntry[]; tombstones: CWTombstone[]; revision: number; binding?: string; scope?: string }
interface QueuedHostEdit { intent: HostIntent; revision: number; settingKey?: keyof Settings; settingValues?: Partial<Settings> }
interface QueuedProfileEdit { intent: ProfileIntent; revision: number; look: Partial<ProfileLook> }
interface QueuedAddonEvent { intent: AddonEventIntent; revision: number; revisions: Record<string, number> }
function hostIntentKey(intent: HostIntent): string {
  return JSON.stringify([intent.target, intent.global, Object.keys(intent.fields)[0]]);
}
function hostAddress(intent: HostIntent): string {
  return JSON.stringify([intent.target.scope, intent.global, intent.global ? "globals" : intent.target.profileId, Object.keys(intent.fields)[0]]);
}
function hostTarget(view: NativeSyncProjection, profile: NativeSyncProjection["profiles"][number]): HostTarget {
  return { scope: view.scope, ownerProfileId: view.ownerProfileId, profileId: profile.id, binding: profile.binding };
}
function enqueueHostEdit(state: SettingsSyncState, edit: QueuedHostEdit): void {
  const incoming = edit.intent;
  // Public host globals/profile Watchlist have one address, not separate native own-slot buckets.
  // A new explicit action may supersede that address's older intent without retargeting either
  // capture. Otherwise returning to an old binding could replay an obsolete user choice.
  for (const [key, old] of Object.entries(state.hostIntents)) {
    if (hostAddress(old.intent) === hostAddress(incoming)) delete state.hostIntents[key];
  }
  if (edit.settingKey) for (const [target, delta] of Object.entries(state.retainedNativeSettings)) {
    delete delta[edit.settingKey];
    if (!Object.keys(delta).length) delete state.retainedNativeSettings[target];
  }
  state.hostIntents[hostIntentKey(incoming)] = edit;
}
function queueHostSetting(state: SettingsSyncState, key: keyof Settings, value: unknown): void {
  const field = hostSettingField(key), view = appliedNativeProjection;
  if (!field || !view) return;
  const owner = view.profiles.find((profile) => profile.main)!;
  const intent = createHostIntent(hostTarget(view, owner), { [field]: value }, true, journalPageId);
  enqueueHostEdit(state, { intent, revision: ++state.revision, settingKey: key });
}

const PLAYBACK_SETTING_KEYS: readonly (keyof Settings)[] = ["subtitleScale", "subtitleFont", "subtitleColor", "subtitleEdge", "useAddonOrder", "sourceOrder", "safetyFilter", "instantOnly", "hideDeadTorrents", "hdrOnly", "hideAV1", "hideWords", "requireWords", "maxQuality", "maxFileSizeGB"];
function queuePlaybackSettings(state: SettingsSyncState, snapshot: Settings, keys: readonly (keyof Settings)[]): void {
  const view = appliedNativeProjection, changed = keys.filter((key) => PLAYBACK_SETTING_KEYS.includes(key));
  if (!view || !changed.length) return;
  const owner = view.profiles.find((profile) => profile.main)!;
  const target = hostTarget(view, owner);
  const old = Object.values(state.hostIntents).find((edit) => !edit.intent.global && edit.intent.target.profileId === target.profileId
    && edit.intent.target.binding === target.binding && "playback" in edit.intent.fields);
  const patch = mergeWebappSettingsPatchIntoProfile({}, snapshot, changed).playback as Record<string, unknown>;
  const values = { ...old?.settingValues, ...Object.fromEntries(changed.map((key) => [key, snapshot[key]])) };
  const intent = createHostIntent(target, { playback: { ...(old?.intent.fields.playback as Record<string, unknown> ?? {}), ...patch } }, false, journalPageId);
  enqueueHostEdit(state, { intent, revision: ++state.revision, settingValues: values });
}

function queueProfileLook(state: SettingsSyncState, profileId: string, binding: string, look: Partial<ProfileLook>): void {
  const view = appliedNativeProjection, profile = view?.profiles.find((row) => row.id === profileId && row.binding === binding);
  if (!state.session || !view || !profile || profile.pending || profile.locked || profile.kids) return;
  const target = hostTarget(view, profile), id = JSON.stringify(target), prior = state.profileIntents[id];
  const revision = profileBadgeRevision(profile), basis = nativeBadgeBasis(profile);
  const complete = { ...prior?.look };
  if (prior?.intent.badgeBase !== basis) for (const key of BADGE_KEYS) delete complete[key];
  if (BADGE_KEYS.some(key => key in look) && (revision === undefined || profileId !== activeProfileId())) return;
  Object.assign(complete, look);
  const settings = nativeLookSettings(complete);
  const badgeRevision = BADGE_KEYS.some(key => key in complete) ? revision : undefined;
  const intent = createProfileIntent(target, settings, badgeRevision, badgeRevision !== undefined ? basis : undefined);
  state.profileIntents[id] = { intent, revision: ++state.revision, look: complete };
}
function nativeLookSettings(complete: Partial<ProfileLook>): Record<string, any> {
  const settings: Record<string, any> = profileBadgeFields(complete), playback: Record<string, unknown> = {};
  if (complete.accentID !== undefined) settings.accent = complete.accentID;
  if (complete.background !== undefined) settings.oled = complete.background === "oled";
  if (complete.textScale !== undefined) settings.textScale = complete.textScale;
  if (complete.audioLang !== undefined) playback.audioLang = complete.audioLang;
  if (complete.subtitleLang !== undefined) playback.subtitleLang = complete.subtitleLang;
  if (complete.subtitlesMode !== undefined) playback.forced = complete.subtitlesMode;
  if (Object.keys(playback).length) settings.playback = playback;
  return settings;
}
registerNativeLookSyncPusher((profileId, binding, patch) => {
  const state = settingsSyncState;
  if (state.suppressUpDepth > 0) return;
  discardTransferredIntents(state);
  queueProfileLook(state, profileId, binding, patch);
  persistIntents(state); scheduleIntentPush(state, SETTINGS_PUSH_DELAY);
});

registerWatchlistSyncPusher((item, added) => {
  const state = settingsSyncState, view = appliedNativeProjection;
  const profile = view?.profiles.find((profile) => profile.id === activeProfileId());
  if (!state.session || !view || !profile || profile.pending || profile.locked || profile.kids) return false;
  discardTransferredIntents(state);
  try {
    const field = watchlistField(item.id, item.type ?? ""), value = added ? watchlistValue(item, Date.now() / 1000) : null;
    const intent = createHostIntent(hostTarget(view, profile), { [field]: value }, false, journalPageId);
    enqueueHostEdit(state, { intent, revision: ++state.revision });
    persistIntents(state);
    scheduleIntentPush(state, 350);
    window.dispatchEvent(new Event("vortx:watchlist-changed"));
    return true;
  } catch { return false; }
});

let journalClientId: string | undefined;
function randomSyncId(): string {
  if (typeof crypto.randomUUID === "function") return crypto.randomUUID();
  const value = crypto.getRandomValues(new Uint8Array(16)); value[6] = (value[6] & 15) | 64; value[8] = (value[8] & 63) | 128;
  const hex = Array.from(value, (byte) => byte.toString(16).padStart(2, "0")).join("");
  return `${hex.slice(0, 8)}-${hex.slice(8, 12)}-${hex.slice(12, 16)}-${hex.slice(16, 20)}-${hex.slice(20)}`;
}
const journalPageId = randomSyncId();

function journalOwner(key: string): { id?: string; until?: number } {
  try { return JSON.parse(localStorage.getItem(key + ".owner") ?? "{}"); } catch { return {}; }
}

function claimJournal(state: SettingsSyncState, key: string): boolean {
  const owner = journalOwner(key);
  if (owner.id !== journalPageId && Number(owner.until) > Date.now()) return false;
  try {
    localStorage.setItem(key + ".owner", JSON.stringify({ id: journalPageId, until: Date.now() + 30_000 }));
    state.journalOwners.add(key);
  } catch { /* Storage unavailable: the current tab still retains its in-memory intent. */ }
  return true;
}

function ownsJournals(state: SettingsSyncState): boolean {
  return [...state.journalOwners].every((key) => {
    const owner = journalOwner(key);
    try { return owner.id === journalPageId || (owner.id === undefined && localStorage.getItem(key) !== null); }
    catch { return true; /* Storage unavailable: keep this page's in-memory queue. */ }
  });
}

function releaseJournals(state: SettingsSyncState): void {
  for (const key of state.journalOwners) {
    if (journalOwner(key).id !== journalPageId) continue;
    // Keep the ownership receipt after ACK. A suspended older page must see that its journal
    // transferred, even after the recovering page removes the completed journal itself.
    try { localStorage.setItem(key + ".owner", JSON.stringify({ id: journalPageId, until: 0 })); }
    catch { /* lease will expire */ }
  }
}

function discardTransferredIntents(state: SettingsSyncState): void {
  if (ownsJournals(state)) return;
  // Another page recovered this inactive page's exact durable journal. Its writer now owns those
  // intents; this page must not replay an older copy when it resumes or accepts a fresh edit.
  state.pendingKeys.clear(); state.pendingSettings = null;
  state.nativeSettingKeys.clear();
  state.nativeSettingBindings = {};
  state.hostIntents = {}; state.hostCounter = 0; state.profileIntents = {}; state.addonEvents = {};
  state.retainedNativeSettings = {};
  state.addonIntents = Object.create(null); state.progressIntents = Object.create(null);
  state.journalSources.clear(); state.journalOwners.clear();
}

function journalKey(session: Session): string {
  if (!journalClientId) {
    try { journalClientId = sessionStorage.getItem("vortx.web.sync-client.v1") ?? undefined; } catch { /* optional */ }
    journalClientId ??= randomSyncId();
    try { sessionStorage.setItem("vortx.web.sync-client.v1", journalClientId); } catch { /* in-memory queue remains */ }
  }
  const prefix = "vortx.web.sync-intents.v1." + encodeURIComponent(session.account.id) + ".";
  let key = prefix + journalClientId;
  const owner = journalOwner(key);
  if (owner.id !== journalPageId && Number(owner.until) > Date.now()) {
    journalClientId = randomSyncId();
    try { sessionStorage.setItem("vortx.web.sync-client.v1", journalClientId); } catch { /* optional */ }
    key = prefix + journalClientId;
  }
  return key;
}

// Only explicit account edits go in this journal. It carries no token, data key, or socket URL.
// A synchronous write happens before scheduling network work, including before pagehide/reload.
function persistIntents(state: SettingsSyncState): void {
  if (!state.session) return;
  const settings: Partial<Settings> = {};
  for (const key of state.pendingKeys) {
    if (state.pendingSettings) Object.assign(settings, { [key]: state.pendingSettings[key] });
  }
  try {
    if (!hasPendingIntents(state)) {
      localStorage.removeItem(journalKey(state.session));
      for (const [key, raw] of state.journalSources) {
        if (localStorage.getItem(key) === raw) localStorage.removeItem(key);
      }
      state.journalSources.clear();
      releaseJournals(state);
      state.journalOwners.clear();
    } else {
      const key = journalKey(state.session);
      claimJournal(state, key);
      localStorage.setItem(key, JSON.stringify({
        accountId: state.session.account.id, editedAt: Date.now(),
        settings, nativeSettingKeys: [...state.nativeSettingKeys], nativeSettingBindings: state.nativeSettingBindings,
        retainedNativeSettings: state.retainedNativeSettings,
        addons: state.addonIntents, progress: state.progressIntents, revision: state.revision,
        host: state.hostIntents, hostCounter: state.hostCounter, profile: state.profileIntents, addonEvents: state.addonEvents,
      }));
      // Transfer only after the complete merged checkpoint is durable. Older source bytes must
      // not outlive this receipt: otherwise a partial ACK or explicit supersession could replay
      // their obsolete edits on the next reload. Keep ownership receipts fencing older pages.
      for (const [source, raw] of state.journalSources) {
        if (source !== key && localStorage.getItem(source) === raw) localStorage.removeItem(source);
      }
      state.journalSources.clear();
    }
  } catch { /* Storage unavailable: retain the live queue and retry while the tab remains open. */ }
}

function restoreIntents(state: SettingsSyncState, onlyOrphans = false): boolean {
  if (!state.session) return false;
  try {
    const liveHostAddresses = new Set(Object.values(state.hostIntents).map((edit) => hostAddress(edit.intent)));
    const keys = new Set([journalKey(state.session)]);
    const prefix = "vortx.web.sync-intents.v1.";
    for (let i = 0; i < localStorage.length; i++) {
      const key = localStorage.key(i);
      if (key?.startsWith(prefix)) keys.add(key);
    }
    const journals = [...keys].flatMap((key) => {
      try {
        const raw = localStorage.getItem(key);
        if (!raw) return [];
        const saved = JSON.parse(raw);
        if (onlyOrphans && journalOwner(key).id === journalPageId) return [];
        return saved.accountId === state.session!.account.id && claimJournal(state, key) ? [{ key, raw, saved }] : [];
      } catch { return []; }
    }).sort((a, b) => (Number(a.saved.editedAt) || 0) - (Number(b.saved.editedAt) || 0));
    const snapshot = copySettings(state.ownerSettingsSnapshot);
    for (const { key: sourceKey, raw, saved } of journals) {
      state.journalSources.set(sourceKey, raw);
      state.revision = Math.max(state.revision, Number(saved.revision) || 0);
      if (Number.isSafeInteger(saved.hostCounter) && saved.hostCounter >= 0) state.hostCounter = Math.max(state.hostCounter, saved.hostCounter);
      if (saved.settings && typeof saved.settings === "object") {
        for (const key of Object.keys(saved.settings) as (keyof Settings)[]) {
          const value = saved.settings[key];
          if ((onlyOrphans && state.pendingKeys.has(key)) || !(key in snapshot) || (key === "sourceOrder"
            ? !Array.isArray(value) || !value.every((v: unknown) => typeof v === "string")
            : typeof value !== typeof snapshot[key])) continue;
          Object.assign(snapshot, { [key]: value });
          state.pendingKeys.add(key);
          if (Array.isArray(saved.nativeSettingKeys) && saved.nativeSettingKeys.includes(key)) state.nativeSettingKeys.add(key);
          if (typeof saved.nativeSettingBindings?.[key] === "string") state.nativeSettingBindings[key] = saved.nativeSettingBindings[key];
        }
      }
      if (state.pendingKeys.size) {
        state.pendingSettings = snapshot;
        state.ownerSettingsSnapshot = snapshot;
      }
      for (const [target, raw] of Object.entries(saved.retainedNativeSettings ?? {})) {
        if (!raw || typeof raw !== "object" || Array.isArray(raw)) continue;
        const delta: Partial<Settings> = {};
        for (const [key, value] of Object.entries(raw)) {
          if (key in snapshot && (key === "sourceOrder" ? Array.isArray(value) && value.every((item) => typeof item === "string")
            : typeof value === typeof snapshot[key as keyof Settings])) Object.assign(delta, { [key]: value });
        }
        if (Object.keys(delta).length) state.retainedNativeSettings[target] = { ...state.retainedNativeSettings[target], ...delta };
      }
      for (const value of Object.values(saved.addons ?? {})) {
        const intent = value as AddonIntent;
        if (typeof intent?.url !== "string" || typeof intent.added !== "boolean" || !Number.isFinite(intent.at)) continue;
        const key = addonIntentKey(intent);
        if (!state.addonIntents[key] || state.addonIntents[key].at <= intent.at) state.addonIntents[key] = intent;
      }
      for (const [key, value] of Object.entries(saved.progress ?? {})) {
        const intent = value as ProgressIntent;
        if (!intent || !Array.isArray(intent.entries) || !Array.isArray(intent.tombstones) ||
            (intent.scope !== undefined && typeof intent.scope !== "string") ||
            (intent.binding !== undefined && (typeof intent.binding !== "string" || !intent.binding))) continue;
        // Legacy journals used the bare scope as key and archived other bindings under an
        // arbitrary key with an explicit scope. Never infer a binding from the active viewer.
        queueProgress(state, intent.scope ?? key, intent.binding, intent.entries, tombstonesFrom(intent.tombstones));
      }
      for (const raw of Object.values(saved.host ?? {})) {
        try {
          const edit = raw as QueuedHostEdit, captured = edit.intent;
          if (captured.target.scope !== `account.${state.session.account.id.toLowerCase()}` || !Number.isSafeInteger(edit.revision)) continue;
          const intent = createHostIntent(captured.target, captured.fields, captured.global, captured.actor);
          if (Object.keys(intent.fields).length !== 1) continue;
          if (captured.registers) intent.registers = captured.registers;
          if (captured.accepted === true) intent.accepted = true;
          const settingKey = edit.settingKey && hostSettingField(edit.settingKey) === Object.keys(intent.fields)[0] ? edit.settingKey : undefined;
          const settingValues = !intent.global && "playback" in intent.fields && edit.settingValues ? edit.settingValues : undefined;
          if (settingValues && Object.keys(settingValues).some((key) => !PLAYBACK_SETTING_KEYS.includes(key as keyof Settings))) continue;
          if (settingValues) {
            const wire = mergeWebappSettingsPatchIntoProfile({}, { ...state.ownerSettingsSnapshot, ...settingValues }, Object.keys(settingValues) as (keyof Settings)[]).playback;
            if (JSON.stringify(Object.entries(wire as Record<string, unknown>).sort()) !== JSON.stringify(Object.entries(intent.fields.playback as Record<string, unknown>).sort())) continue;
          }
          if (intent.global && !settingKey) continue;
          if (onlyOrphans && liveHostAddresses.has(hostAddress(intent))) continue;
          // Journals are already ordered by editedAt; per-page revision counters are not a
          // cross-page clock. Keep the latest restored address, not every old binding capture.
          enqueueHostEdit(state, { intent, revision: edit.revision, settingKey, settingValues });
        } catch { /* Invalid durable DTO cannot become a native host edit. */ }
      }
      for (const raw of Object.values(saved.profile ?? {})) {
        try {
          const edit = raw as QueuedProfileEdit;
          if (edit.intent.target.scope !== `account.${state.session.account.id.toLowerCase()}` || !Number.isSafeInteger(edit.revision)) continue;
          const intent = createProfileIntent(edit.intent.target, edit.intent.settings, edit.intent.badgeRevision, edit.intent.badgeBase);
          if (!edit.look || Object.keys(edit.look).some((key) => !PROFILE_SCOPED_SETTING_KEYS.includes(key as keyof Settings))
            || JSON.stringify(createProfileIntent(edit.intent.target, nativeLookSettings(edit.look), edit.intent.badgeRevision, edit.intent.badgeBase).settings) !== JSON.stringify(intent.settings)) continue;
          if (edit.intent.event) intent.event = edit.intent.event;
          const id = JSON.stringify(intent.target);
          if (!onlyOrphans || !state.profileIntents[id]) state.profileIntents[id] = { intent, revision: edit.revision, look: edit.look };
        } catch { /* Invalid stored intent cannot author a native event. */ }
      }
      for (const [id, raw] of Object.entries(saved.addonEvents ?? {})) {
        const edit = raw as QueuedAddonEvent;
        if (edit?.intent?.target?.scope === `account.${state.session.account.id.toLowerCase()}` && Array.isArray(edit.intent.mutations)
          && (!onlyOrphans || !state.addonEvents[id])) state.addonEvents[id] = edit;
      }
    }
    return journals.length > 0;
  } catch { return false; /* Invalid journals cannot become an account write. */ }
}

let settingsSyncState: SettingsSyncState;
// Every settings mutation, including one queued under a refreshed session, runs after the previous one.
// Jobs still verify their captured state before starting, so a queued write from a departed account drops.
let settingsWriteTail: Promise<void> = Promise.resolve();

/** Bind async readers to the descriptor and key owned when they start. In-memory callers
 *  may omit storage entirely; a present but unowned descriptor never grants that exception. */
function hasSessionDescriptor(): boolean {
  return sessionOwner().mode !== "memory"; // denied reads are never absence/memory permission
}
function captureStoredSession(session: Session, requireStored = false): () => boolean {
  const owns = captureSessionOwnership(session);
  return () => (!requireStored || sessionOwner().mode === "persisted") && owns();
}

function sameSession(a: Session | null, b: Session | null): boolean {
  if (a === b) return true;
  if (!sameAccountScope(a, b) || !a || !b || a.token !== b.token) {
    return false;
  }
  return true;
}

function sameAccountScope(a: Session | null, b: Session | null): boolean {
  if (a === b) return true;
  if (!a || !b || a.account.id !== b.account.id || a.dataKey.length !== b.dataKey.length) return false;
  return a.dataKey.every((byte, index) => byte === b.dataKey[index]);
}

function copySettings(settings: Settings): Settings {
  return { ...settings, sourceOrder: [...settings.sourceOrder] };
}

// profiles.ts owns these fields per profile. Every other Settings field is shared
// account state even while an overlay is active.
const PROFILE_SCOPED_SETTING_KEYS: readonly (keyof Settings)[] = [
  "accentID",
  ...BADGE_KEYS,
  "background",
  "textScale",
  "audioLang",
  "subtitleLang",
  "subtitlesMode",
];

function sharedSettingsPatch(settings: Partial<Settings>): Partial<Settings> {
  const shared = { ...settings };
  for (const key of PROFILE_SCOPED_SETTING_KEYS) delete shared[key];
  if (shared.sourceOrder) shared.sourceOrder = [...shared.sourceOrder];
  return shared;
}

function changedSettingKeys(a: Settings, b: Settings): (keyof Settings)[] {
  return (Object.keys(b) as (keyof Settings)[]).filter((key) => {
    if (key === "sourceOrder") return JSON.stringify(a.sourceOrder) !== JSON.stringify(b.sourceOrder);
    return a[key] !== b[key];
  });
}

function initialOwnerSettings(): Settings {
  const live = getSettings();
  const ownerLook = localProfiles()[0]?.look;
  return copySettings(ownerLook ? { ...live, ...ownerLook } : live);
}

function createSettingsSyncState(session: Session | null, ownerSnapshot?: Settings): SettingsSyncState {
  const requiresStoredSession = !!session && hasSessionDescriptor();
  const state: SettingsSyncState = {
    legacyBadgeProfile: false,
    session,
    requiresStoredSession,
    ownsStoredSession: session ? captureStoredSession(session, requiresStoredSession) : () => true,
    suppressUpDepth: 0,
    pushTimer: undefined,
    pendingKeys: new Set<keyof Settings>(),
    nativeSettingKeys: new Set<keyof Settings>(),
    nativeSettingBindings: {},
    retainedNativeSettings: {},
    pendingSettings: null,
    writeQueued: false,
    profileAtLastChange: activeProfileId(),
    ownerSettingsSnapshot: copySettings(ownerSnapshot ?? initialOwnerSettings()),
    addonIntents: Object.create(null), progressIntents: Object.create(null), hostIntents: Object.create(null), profileIntents: Object.create(null), addonEvents: Object.create(null), hostCounter: 0, revision: 0, retryAttempt: 0, upgradeRequired: false, writeReconnectRequired: false,
    journalSources: new Map(),
    journalOwners: new Set(),
  };
  restoreIntents(state);
  return state;
}

settingsSyncState = createSettingsSyncState(null);

function bindSettingsSyncState(session: Session | null): void {
  if (sameAccountScope(settingsSyncState.session, session)) {
    // A second tab sees the shared descriptor without the first tab's session
    // key. Only a real guest may clear an old account's badge preferences.
    if (!session && sessionOwner().mode === "guest" && localProfiles()[0]?.badgeAccount) {
      const badges = bindBadgeAccount(undefined);
      withSuppressedUp(() => applySettingsSnapshot(badges.active));
      mergeOwnerSettings(badges.owner);
    }
    if (!sameSession(settingsSyncState.session, session)) settingsSyncState.writeReconnectRequired = false;
    settingsSyncState.requiresStoredSession ||= !!session && hasSessionDescriptor();
    settingsSyncState.session = session;
    settingsSyncState.ownsStoredSession = session ? captureStoredSession(session, settingsSyncState.requiresStoredSession) : () => true;
    return;
  }
  if (settingsSyncState.pushTimer) clearTimeout(settingsSyncState.pushTimer);
  const nativeHostReset = appliedNativeProjection ? NATIVE_HOST_SETTING_DEFAULTS : {};
  appliedNativeProjection = null;
  setNativeAccountProjection(null);
  setNativeProfiles("", null);
  releaseJournals(settingsSyncState);
  // Sample the saved owner before binding the new account. A retired settings
  // slot grants no edits, but a returning viewer can still open a title offline.
  const prior = session && !settingsSyncState.session && localProfiles()[0]?.badgeAccount ===
    canonicalJSONHashSync(session.account.id, "badge-account-v1") ? selectedStorageProfile(false, "playback") : null;
  const badges = bindBadgeAccount(session?.account.id);
  let resetSnapshot: Settings | undefined;
  withSuppressedUp(() => {
    resetSnapshot = applySettingsSnapshot({
      ...ACCOUNT_SCOPED_SETTING_DEFAULTS,
      ...ACCOUNT_READ_SETTING_DEFAULTS,
      ...badges.active,
      ...nativeHostReset,
      sourceOrder: [...(ACCOUNT_SCOPED_SETTING_DEFAULTS.sourceOrder ?? [])],
    });
  });
  settingsSyncState = createSettingsSyncState(session, { ...resetSnapshot!, ...badges.owner });
  const pendingViewer = session && savedNativePlayback("account." + session.account.id.toLowerCase());
  if (pendingViewer) settingsSyncState.awaitingNative = { ...pendingViewer, selection: playbackSelectionRevision() };
  if (prior && !prior.nativeScope && localProfiles().some(row =>
      row.id === prior.id && row.recommendationSlot === "retired" && row.playbackOnly === true)) {
    settingsSyncState.localPlayback = { id: prior.id, kids: prior.kids };
  }
  if (session) {
    const active = isOwnerProfile(activeProfileId()) ? {} : badges.active;
    withSuppressedUp(() => applySettingsSnapshot({ ...settingsSyncState.ownerSettingsSnapshot, ...active }));
    scheduleIntentPush(settingsSyncState, 350);
  }
}

// Guard so settings applied by read-down hydration do not immediately echo back up as a web edit.
function withSuppressedUp(fn: () => void): void {
  const state = settingsSyncState;
  state.suppressUpDepth += 1;
  try {
    fn();
  } finally {
    state.suppressUpDepth -= 1;
  }
}

function rememberOwnerSettings(settings: Settings): void {
  settingsSyncState.ownerSettingsSnapshot = copySettings(settings);
}

function mergeOwnerSettings(patch: Partial<Settings>): Settings {
  const ownerSettingsSnapshot = settingsSyncState.ownerSettingsSnapshot;
  const next = {
    ...ownerSettingsSnapshot,
    ...patch,
    sourceOrder: patch.sourceOrder ? [...patch.sourceOrder] : [...ownerSettingsSnapshot.sourceOrder],
  };
  rememberOwnerSettings(next);
  return next;
}

function restoreOwnerSettings(): void {
  withSuppressedUp(() => applySettingsSnapshot(copySettings(settingsSyncState.ownerSettingsSnapshot)));
}

onProfilesChange(() => {
  const state = settingsSyncState;
  if (hasNativeProfiles() && !state.session) return; // Retired page/module cannot restore another account's owner snapshot.
  const profileId = activeProfileId();
  if (profileId === state.profileAtLastChange) return;
  state.profileAtLastChange = profileId;
  if (isOwnerProfile(profileId)) restoreOwnerSettings();
});

/** Build the roster carried by a settings write from the latest effective account state. The app mirror
 *  supplies the acknowledged base. A newer web roster overlays it row by row and retains every pending
 *  web-only field, row, and tombstone. The caller then changes only the main row's settings. */
function rosterForSettingsWrite(
  doc: Record<string, unknown>,
  mainId: string,
  mergedSettings: Record<string, unknown>,
): Record<string, unknown>[] {
  const vortx = (doc.vortx && typeof doc.vortx === "object" ? doc.vortx : {}) as Record<string, unknown>;
  const edits =
    doc.profileEdits && typeof doc.profileEdits === "object"
      ? (doc.profileEdits as Record<string, unknown>)
      : {};
  const order: string[] = [];
  const byId = new Map<string, Record<string, unknown>>();
  const put = (row: Record<string, unknown>): void => {
    if (row.id == null) return;
    const id = String(row.id);
    if (!byId.has(id)) order.push(id);
    byId.set(id, { ...(byId.get(id) ?? {}), ...row, id });
  };

  for (const profile of asObjArr(vortx.profiles)) {
    if (profile.id == null) continue;
    put({ id: String(profile.id), name: String(profile.name ?? "Profile") });
  }
  const editsAreEffective = (Number(edits.editedAt) || 0) > (Number(vortx.updatedAt) || 0);
  if (editsAreEffective) {
    for (const row of asObjArr(edits.roster)) put(row);
  }

  const main = byId.get(mainId) ?? { id: mainId, name: "Profile" };
  byId.set(mainId, { ...main, settings: mergedSettings });
  if (!order.includes(mainId)) order.unshift(mainId);
  return order.map((id) => byId.get(id)!);
}

const PROVIDER_METADATA_FIELDS = new Set(["tmdb", "mdblist", "fanart"]);
const PROVIDER_OAUTH_GROUPS = [["traktAccess", "traktRefresh", "traktExpiry"], ["simklAccess", "simklExpiry"]];
const PROVIDER_REGISTER_FIELDS = new Set([
  ...PROVIDER_METADATA_FIELDS, "realDebrid", "allDebrid", "premiumize", "torBox", ...PROVIDER_OAUTH_GROUPS.flat(),
]);

type ProviderRegister = { clock: number; actor: string; value: string | null };

function providerRecord(value: unknown): Record<string, unknown> | null {
  return value !== null && typeof value === "object" && !Array.isArray(value) ? value as Record<string, unknown> : null;
}

function providerEditUnavailable(): never {
  throw new Error("This account's provider keys cannot be edited safely here; the edit remains queued.");
}

function validProviderActor(value: unknown): value is string {
  return typeof value === "string" && value.length === 36 && /^[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}$/.test(value);
}

function validProviderValue(value: unknown): value is string | null {
  return value === null || (typeof value === "string" && value.length > 0 && !/[\uD800-\uDFFF]/u.test(value));
}

function readProviderRegisters(value: unknown, scope: string): Record<string, ProviderRegister> {
  const carrier = providerRecord(value) ?? providerEditUnavailable();
  const fields = providerRecord(carrier.fields) ?? providerEditUnavailable();
  if (Object.keys(carrier).length !== 3 || carrier.schemaVersion !== 1 || carrier.scope !== scope) {
    providerEditUnavailable();
  }
  const registers: Record<string, ProviderRegister> = Object.create(null);
  for (const [key, raw] of Object.entries(fields)) {
    const register = providerRecord(raw) ?? providerEditUnavailable();
    const { clock, actor, value } = register;
    if (!PROVIDER_REGISTER_FIELDS.has(key) || Object.keys(register).length !== 3
        || typeof clock !== "number" || !Number.isSafeInteger(clock) || clock < 0 || clock > HOST_MAX_CLOCK
        || !validProviderActor(actor) || !validProviderValue(value)) {
      providerEditUnavailable();
    }
    if (key.endsWith("Expiry") && value !== null) {
      const seconds = Number(value);
      if (!Number.isSafeInteger(seconds) || seconds < 0 || String(seconds) !== value) providerEditUnavailable();
    }
    registers[key] = { clock, actor, value };
  }
  for (const group of PROVIDER_OAUTH_GROUPS) {
    const values = group.map((key) => registers[key]).filter(Boolean);
    if (values.length > 0 && (values.length !== group.length || values.some(({ clock, actor, value }) =>
      clock !== values[0].clock || actor !== values[0].actor || (value === null) !== (values[0].value === null)))) {
      providerEditUnavailable();
    }
  }
  return registers;
}

/** Write a browser-owned metadata key and its native register in one encrypted CAS mutation. */
export function writeApiKeys(
  doc: Record<string, unknown>, edits: Record<string, string | null>, scope: string, actor: string,
): void {
  const changes = Object.entries(edits);
  if (!changes.length) return;
  if (!validProviderActor(actor) || changes.some(([key, value]) =>
    (key !== "tmdb" && key !== "mdblist") || !validProviderValue(value))) providerEditUnavailable();

  // Only an absent carrier denotes a legacy account. Existing incompatible values are retained.
  const registers = Object.prototype.hasOwnProperty.call(doc, "nativeProviderCredentials")
    ? readProviderRegisters(doc.nativeProviderCredentials, scope) : undefined;
  const clock = registers ? Math.max(0, ...Object.values(registers).map((entry) => entry.clock)) : 0;
  if (registers && clock >= HOST_MAX_CLOCK) providerEditUnavailable();

  const existingKeys = Object.prototype.hasOwnProperty.call(doc, "apiKeys")
    ? providerRecord(doc.apiKeys) ?? providerEditUnavailable() : {};
  const existingMetadata = Object.prototype.hasOwnProperty.call(existingKeys, "metadata")
    ? providerRecord(existingKeys.metadata) ?? providerEditUnavailable() : undefined;
  const apiKeys = { ...existingKeys };
  const metadata = { ...existingMetadata };
  for (const [key, value] of changes) {
    if (value === null) {
      delete apiKeys[key];
      delete metadata[key];
    } else {
      apiKeys[key] = value;
      if (registers || existingMetadata) metadata[key] = value;
    }
    if (registers) registers[key] = { clock: clock + 1, actor, value };
  }
  if (existingMetadata || Object.keys(metadata).length > 0) apiKeys.metadata = metadata;
  if (registers) doc.nativeProviderCredentials = { schemaVersion: 1, scope, fields: registers };
  doc.apiKeys = apiKeys;
}

/** Push the changed webapp settings up to the MAIN profile via doc.profileEdits (dashboard-compatible shape).
 *  Delta-merges the main settings onto the latest effective app plus web roster, preserving unrelated
 *  profile edits and settings. Profile settings no-op when there is no synced main profile, while
 *  API-key deltas remain independent. */
async function pushSettings(
  session: Session,
  s: Settings,
  changedKeys: readonly (keyof Settings)[],
  isCurrent: () => boolean = () => true,
  nativeCaptured = false,
): Promise<void> {
  await mutateSyncDoc(session, (doc) => {
    const changed = new Set(changedKeys);
    if (("nativeSync" in doc || nativeCaptured) && changedKeys.some((key) => !API_KEY_SETTING_KEYS.includes(key))) {
      // Historical profileEdits is not a causal native edit event. Keep explicit native intent
      // durable until a compatible event writer exists; a successful legacy PUT is not its ACK.
      throw new Error("Native profile settings require a compatible edit event; intent remains queued.");
    }
    const mainId = mainProfileId(doc);
    if (!mainId && changedKeys.some((key) => key in ACCOUNT_SCOPED_SETTING_DEFAULTS && !API_KEY_SETTING_KEYS.includes(key))) {
      throw new Error("Account profile projection is not available; settings intent remains queued.");
    }
    if (mainId && changedKeys.some((key) => !API_KEY_SETTING_KEYS.includes(key))) {
      const edits = (doc.profileEdits && typeof doc.profileEdits === "object" ? doc.profileEdits : {}) as Record<string, unknown>;
      const base = effectiveMainSettings(doc); // freshest known main settings (app mirror + newer overlay)
      const merged = mergeWebappSettingsPatchIntoProfile(base, s, changedKeys);
      if (JSON.stringify(merged) !== JSON.stringify(base)) {
        doc.profileEdits = {
          ...edits,
          editedAt: Date.now(),
          roster: rosterForSettingsWrite(doc, mainId, merged),
          libraryAdds: (edits as Record<string, unknown>).libraryAdds ?? {},
        };
      }
    }

    if (changed.has("tmdbKey") || changed.has("mdblistKey")) {
      const edits: Record<string, string | null> = {};
      if (changed.has("tmdbKey")) edits.tmdb = s.tmdbKey || null;
      if (changed.has("mdblistKey")) edits.mdblist = s.mdblistKey || null;
      writeApiKeys(doc, edits, `account.${session.account.id.toLowerCase()}`, journalPageId);
    }
  }, isCurrent);
}

async function pushHostEdit(state: SettingsSyncState, edit: QueuedHostEdit, isSessionCurrent: () => boolean): Promise<{ contents: Record<string, unknown>; version?: number }> {
  const session = state.session!;
  const isCurrent = () => isSessionCurrent() && state.hostIntents[hostIntentKey(edit.intent)] === edit;
  await mutateSyncDoc(session, (doc) => {
    const result = applyHostIntent(doc, edit.intent, state.hostCounter);
    state.hostCounter = result.counter;
    persistIntents(state); // Retain actor/clock/value before any uncertain transport completion.
    return result.alreadyApplied ? false : undefined;
  }, isCurrent, {
    rejected: () => { delete edit.intent.registers; delete edit.intent.accepted; persistIntents(state); },
    accepted: () => { edit.intent.accepted = true; persistIntents(state); },
  });
  if (!isCurrent()) throw new Error("Account session changed.");
  const readback = await fetchSync(session, { isCurrent });
  if (!isCurrent() || readback.decryptFailed || !readback.contents) throw new Error("Waiting for the account edit receipt.");
  const receipt = applyHostIntent(readback.contents, edit.intent, state.hostCounter);
  if (!receipt.alreadyApplied) throw new Error("Waiting for the account edit receipt.");
  state.hostCounter = receipt.counter;
  return { contents: readback.contents, version: readback.version };
}

async function pushProfileEdit(state: SettingsSyncState, edit: QueuedProfileEdit, isSessionCurrent: () => boolean): Promise<{ contents: Record<string, unknown>; version?: number }> {
  const session = state.session!, id = JSON.stringify(edit.intent.target);
  const isCurrent = () => isSessionCurrent() && state.profileIntents[id] === edit;
  await mutateSyncDoc(session, async (doc) => {
    const changed = await applyProfileIntent(doc, edit.intent);
    persistIntents(state); // Freeze immutable event bytes before transport can become uncertain.
    return changed ? undefined : false;
  }, isCurrent);
  const readback = await fetchSync(session, { isCurrent });
  if (!isCurrent() || !readback.contents || !profileIntentAcknowledged(readback.contents, edit.intent)) throw new Error("Waiting for native profile receipt.");
  return { contents: readback.contents, version: readback.version };
}

async function pushNativeAddonEvent(state: SettingsSyncState, addons: AddonIntent[], isSessionCurrent: () => boolean): Promise<{ contents: Record<string, unknown>; version?: number }> {
  const session = state.session!, view = appliedNativeProjection;
  const profile = view?.profiles.find((row) => row.main);
  if (!view || !profile || addons.some((intent) => intent.profileId !== profile.id || intent.binding !== profile.binding)) throw new Error("Native owner add-on target changed; intent remains queued.");
  const target = hostTarget(view, profile), id = JSON.stringify(target), revisions = Object.fromEntries(addons.map((intent) => [addonIntentKey(intent), intent.revision]));
  let edit = state.addonEvents[id];
  if (!edit || canonicalJSON(edit.revisions) !== canonicalJSON(revisions)) {
    edit = { intent: { target, mutations: addons.map((intent) => ({ url: intent.url, added: intent.added, descriptor: intent.descriptor })) }, revision: ++state.revision, revisions };
    state.addonEvents[id] = edit; persistIntents(state);
  }
  // Per-page revisions can collide across recovered journals. A frozen source must represent
  // these exact queued effects, not merely share their revision numbers. Never repair/rebuild
  // mismatched uncertain bytes and subsequently retire a different user's pending add-on.
  const effect = (mutation: { url: string; added: boolean; descriptor?: { manifest: unknown } }) =>
    [addonIdentity(mutation.url), mutation.added, mutation.added ? mutation.descriptor?.manifest ?? null : null];
  const effects = (mutations: typeof addons | AddonEventIntent["mutations"]) => mutations.map(effect).sort((a, b) => String(a[0]).localeCompare(String(b[0])));
  if (canonicalJSON(edit.intent.target) !== canonicalJSON(target) || canonicalJSON(effects(edit.intent.mutations)) !== canonicalJSON(effects(addons))) {
    throw new Error("Recovered add-on source does not match its queued target; intent remains retained.");
  }
  const captured = edit, isCurrent = () => isSessionCurrent() && state.addonEvents[id] === captured;
  await mutateSyncDoc(session, (doc) => {
    const changed = applyAddonEventIntent(doc, captured.intent);
    persistIntents(state);
    return changed ? undefined : false;
  }, isCurrent);
  const readback = await fetchSync(session, { isCurrent });
  if (!isCurrent() || !readback.contents || !addonEventAcknowledged(readback.contents, captured.intent)) throw new Error("Waiting for native add-on receipt.");
  if (state.addonEvents[id] === captured) delete state.addonEvents[id];
  return { contents: readback.contents, version: readback.version };
}

function applyHostReadback(readback: { contents: Record<string, unknown>; version?: number }, session: Session): void {
  // Apply this authenticated read after retiring its optimistic overlay. Delayed receive reads
  // below this revision are fenced, including a socket-triggered GET started before the PUT.
  if (!receiveState || readback.version === undefined || receiveState.receivedVersion === undefined || readback.version >= receiveState.receivedVersion) {
    if (receiveState && sameSession(receiveState.session, session)) {
      recordAccountProjection(receiveState, readback.contents, readback.version);
    } else {
      applySyncDoc(readback.contents);
    }
  }
}

/** Tombstone-identity normalization: trim + lowercase, byte-for-byte matching the app's
 *  AddonTombstones.normalize, so a URL the web writes into doc.webAddonRemovals matches what the app
 *  compares its installed add-ons against. */
function normalizeAddonUrl(u: string): string {
  return u.trim().toLowerCase();
}

// Descriptor membership preserves case-sensitive path/query/credential bytes. Legacy tombstones
// continue to use their established normalization until every client supports exact membership.
function addonMembershipKey(u: string): string {
  const value = u.trim();
  const match = /^([a-z][a-z0-9+.-]*):\/\/([^/?#]+)([\s\S]*)$/i.exec(value);
  if (!match) return value;
  const authority = match[2];
  const split = authority.lastIndexOf("@");
  const credentials = split >= 0 ? authority.slice(0, split + 1) : "";
  const host = authority.slice(split + 1).toLowerCase();
  return `${match[1].toLowerCase()}://${credentials}${host}${match[3]}`;
}
function addonIntentKey(intent: AddonIntent): string {
  return addonMembershipKey(intent.url) + (intent.binding ? `|${intent.profileId}|${intent.binding}` : "");
}

/** Push the webapp's installed add-ons up to the account (the doc.addons web sibling), so add-ons added
 *  on the web reach the user's other devices AND the native apps. Cinemeta is excluded (a universal
 *  built-in). Serialized + coalesced by the caller. Fail-soft. */
async function pushAddons(
  session: Session,
  intents: AddonIntent[],
  isCurrent: () => boolean,
): Promise<void> {
    const historyOwner = session.account.id;
    // Pre-resolve each URL's FULL manifest (async, outside the mutate): the app installs from doc.addons
    // network-free and DROPS any entry without a manifest, so a URL-only entry would never reach the apps.
    const resolved = new Map<string, { transportUrl: string; name: string; manifest: unknown }>();
    for (const intent of intents) if (intent.descriptor) resolved.set(intent.url, intent.descriptor);
    await Promise.all(
      intents
        .filter((intent) => intent.added && !intent.descriptor && intent.url !== CINEMETA_URL)
        .map(async ({ url: u }) => {
          try {
            const a = await loadAddon(u);
            resolved.set(u, { transportUrl: a.transportUrl, name: a.manifest.name, manifest: a.manifest });
          } catch {
            /* leave unresolved; handled inside the mutate (preserve prior descriptor or skip) */
          }
        }),
    );
    let candidate: Record<string, unknown> | undefined;
    await mutateSyncDoc(session, (doc) => {
      // doc.addons is the WEB-ONLY sibling channel. Exclude app-owned URLs (doc.vortx.addons): the webapp's
      const native = intents.some((intent) => intent.binding) ? projectNativeSync(doc, `account.${session.account.id.toLowerCase()}`) : null;
      if (intents.some((intent) => intent.binding) && !native) throw new Error("Native add-on target is unavailable; intent remains queued.");
      if (native) for (const intent of intents) {
        const owner = native.profiles.find((profile) => profile.main)!;
        if (intent.profileId && (intent.profileId !== owner.id || intent.binding !== owner.binding)) {
          throw new Error("Native add-on target changed or requires an own-account event; intent remains queued.");
        }
      }
      if ("nativeSync" in doc) {
        // The retained doc.addons aggregate is only an import baseline once nativeSync exists.
        // Native membership needs a public webAddonEdits event/receipt, not a legacy PUT ACK.
        throw new Error("Native add-ons require compatible causal edit events; intent remains queued.");
      }
      // installedUrls includes app add-ons it hydrated in, and copying them here makes the dashboard's
      // diff-based setAddons false-tombstone an untouched app add-on. (audit: web-pollutes-doc.addons)
      const vortx = (doc.vortx && typeof doc.vortx === "object" ? doc.vortx : {}) as Record<string, unknown>;
      const appUrls = new Set(
        (Array.isArray(vortx.addons) ? vortx.addons : []).map((a) => addonUrl(a)).filter(Boolean) as string[],
      );
      const priorByUrl = new Map<string, { transportUrl: string; name?: string; manifest?: unknown }>();
      for (const a of Array.isArray(doc.addons) ? doc.addons : []) {
        const u = addonUrl(a);
        if (u) priorByUrl.set(u, a as { transportUrl: string; name?: string; manifest?: unknown });
      }
      // Change only explicit membership intent. A device's inherited store must not overwrite remote
      // additions or copy account A's add-ons into a newly signed-in account B.
      const descriptors: unknown[] = [...(Array.isArray(doc.addons) ? doc.addons : [])];
      for (const intent of intents) {
        const u = intent.url;
        if (u === CINEMETA_URL) continue;
        for (let i = descriptors.length - 1; i >= 0; i--) {
          const priorUrl = addonUrl(descriptors[i]);
          if (priorUrl && addonMembershipKey(priorUrl) === addonMembershipKey(u)) descriptors.splice(i, 1);
        }
        if (!intent.added || appUrls.has(u)) continue;
        const prior = priorByUrl.get(u);
        const descriptor = resolved.get(u) ?? (prior?.manifest ? prior : undefined);
        if (!descriptor) throw new Error("Add-on manifest unavailable; retry pending install.");
        descriptors.push({ ...(prior && typeof prior === "object" ? prior : {}), ...descriptor });
      }
      doc.addons = descriptors;

      // Removal tombstones, from the EXPLICIT add/remove hints (never inferred by diffing, which would
      // false-tombstone app add-ons). doc.removedAddons {url: epochMs} is the web-internal record (carries
      // timestamps so a re-add can clear it). doc.webAddonRemovals is the flat string[] the APP reads and
      // folds into its uninstall set (VortXSyncManager: "web agent owns this write; we only READ it").
      for (const intent of intents) {
        applyAddonIntents(doc, intent.added ? { added: [intent.url] } : { removed: [intent.url] }, intent.at);
      }
      candidate = doc;
    }, isCurrent, {
      rejected: () => { candidate = undefined; },
      accepted: () => {
        // Legacy PUT has no readback. Before retiring the journal, remember the accepted
        // candidate's winning clocks, including newer peer edits that outran our intent.
        if (candidate && isCurrent()) addonImportAdmission(candidate, [], historyOwner, canonicalJSONHashSync);
      },
    });
}

// Capture exact add/remove intent and the already validated manifest before scheduling any upload.
registerAddonsSyncPusher((hint) => {
  if (!currentSession() || settingsSyncState.suppressUpDepth > 0) return;
  const state = settingsSyncState;
  discardTransferredIntents(state);
  const url = hint?.added ?? hint?.removed;
  if (!url) return;
  const active = appliedNativeProjection?.profiles.find((profile) => profile.id === activeProfileId());
  if (appliedNativeProjection && (!active || (!active.main &&
    appliedNativeProjection.addonsByProfile[active.id] === appliedNativeProjection.ownerAddons))) return;
  const intent: AddonIntent = { url, added: !!hint?.added, profileId: active?.id, binding: active?.binding,
    at: Date.now(), revision: ++state.revision };
  const key = addonIntentKey(intent);
  state.addonIntents[key] = { ...intent,
    at: Math.max(Date.now(), (state.addonIntents[key]?.at ?? 0) + 1), revision: ++state.revision,
    descriptor: hint?.descriptor ? { transportUrl: hint.descriptor.transportUrl,
      name: hint.descriptor.manifest.name, manifest: hint.descriptor.manifest } : undefined };
  persistIntents(state);
  scheduleIntentPush(state, 350);
}, () => {
  const session = currentSession();
  const state = settingsSyncState;
  const profileId = activeProfileId();
  const binding = appliedNativeProjection?.profiles.find((profile) => profile.id === profileId)?.binding;
  return () => state === settingsSyncState && sameSession(state.session, session) && state.ownsStoredSession() &&
    activeProfileId() === profileId && appliedNativeProjection?.profiles.find((profile) => profile.id === profileId)?.binding === binding;
});

// Push the ACTIVE profile's web watch-progress up to the bilateral doc.webProgress field. Owner progress
// goes top-level (doc.webProgress.owner) to match the app's convention; overlay progress under
// .byProfile[profileId]. The app merges this into watch history (LWW by lastWatched), NEVER into
// libraryItem. Fail-soft. (Read-down lives in applySyncDoc.)
async function pushWebProgress(session: Session,
  scope = isOwnerProfile(activeProfileId()) ? "" : activeProfileId(),
  intent: ProgressIntent = { entries: webProgressEntries(), tombstones: webProgressTombstones(), revision: 0 },
  isCurrent: () => boolean = () => true,
): Promise<void> {
    const { entries, tombstones } = intent;
    const owner = scope === "";
    const pid = scope;
    await mutateSyncDoc(session, (doc) => {
      const native = intent.binding ? projectNativeSync(doc, `account.${session.account.id.toLowerCase()}`) : null;
      if (intent.binding && !native) throw new Error("Native progress target is unavailable; intent remains queued.");
      if (native) {
        const profile = native.profiles.find((profile) => owner ? profile.main : profile.id === scope);
        if (!profile || profile.pending || (intent.binding && profile.binding !== intent.binding)) {
          throw new Error("Native progress binding changed; intent remains queued for its original account slot.");
        }
        // webProgress entries lack the native watch operation/source witness. Do not retire a
        // durable own-slot edit merely because an unused legacy sibling PUT was accepted.
        throw new Error("Native watch progress requires compatible causal sync support; browser intent remains queued.");
      }
      if ("nativeSync" in doc) throw new Error("Unbound browser watch progress cannot be attributed to a native account slot; intent remains queued.");
      const wp: Record<string, unknown> =
        doc.webProgress && typeof doc.webProgress === "object" ? (doc.webProgress as Record<string, unknown>) : {};
      const prior = owner
        ? wp.owner
        : wp.byProfile && typeof wp.byProfile === "object"
          ? (wp.byProfile as Record<string, unknown>)[pid]
          : undefined;
      const markers: CWTombstone[] = [];
      for (const field of ["removed", "finished"] as const) {
        const source = wp[field];
        const slots = markerSlots(source);
        const previous = owner ? slots.owner : slots.byProfile?.[pid];
        const mine = tombstones.filter((marker) => isEpisodeFinish(marker) === (field === "finished"));
        const known = tombstonesFrom(previous).filter(marker => marker.keys.length > 0 &&
          (field === "finished" ? isEpisodeFinish(marker) : !marker.keys.some(isEpisodeFinishKey)));
        const next = mergeCWTombstones(known, mine);
        markers.push(...next);
        if (!mine.length) continue;
        // Never replace a different version's unrecognized marker channel.
        if (source != null && (typeof source !== "object" || Array.isArray(source) ||
            (!owner && "byProfile" in source && source.byProfile != null && !slots.byProfile)) ||
            (previous != null && (!Array.isArray(previous) || previous.length !== known.length ||
              known.some(marker => Object.keys(marker).some(key => key !== "keys" && key !== "removedAt"))))) {
          throw new Error("Unrecognized progress markers; intent remains queued.");
        }
        wp[field] = { ...(source as object), ...(owner ? { owner: next } : { byProfile: { ...slots.byProfile, [pid]: next } }) };
      }
      const merged = mergeWebProgress(prior, entries, markers);
      if (owner) wp.owner = merged;
      else wp.byProfile = { ...markerSlots(wp).byProfile, [pid]: merged };
      wp.editedAt = Date.now();
      doc.webProgress = wp;
    }, isCurrent);
}

export const __continueWatchingSyncTestHooks = { pushWebProgress, mergeWebProgress };

// Union the doc's existing web-progress entries with this device's, keyed by id+played-id, keeping the
// fresher lastWatched. Without this, a full-array overwrite would let two browsers clobber each other's
// progress (LWW on the array instead of per title). Pure - returns a new array, never mutates inputs.
function mergeWebProgress(prior: unknown, mine: WebProgressEntry[], tombstones: CWTombstone[] = []): WebProgressEntry[] {
  const byKey = new Map<string, (typeof mine)[number]>();
  const take = (e: unknown): void => {
    if (!e || typeof e !== "object") return;
    const r = e as Record<string, unknown>;
    // Older account documents use a missing played ID for movies and numeric strings
    // for seconds. Match the read side when rewriting an unrelated episode.
    const played = r.v == null || r.v === "" ? r.id : r.v;
    if (typeof r.id !== "string" || typeof played !== "string") return;
    const key = JSON.stringify([r.id, played]);
    const lastWatched = progressClock(r.lastWatched);
    const type = typeof r.type === "string" ? r.type : "";
    if (isTombstoned({ id: r.id, type, resumeId: played, updatedAt: lastWatched }, tombstones)) return;
    const existing = byKey.get(key);
    if (!existing || lastWatched >= existing.lastWatched) {
      byKey.set(key, {
        ...existing,
        ...r,
        id: r.id,
        type,
        v: played,
        t: progressSeconds(r.t),
        d: progressSeconds(r.d),
        lastWatched,
        name: typeof r.name === "string" ? r.name : undefined,
        poster: typeof r.poster === "string" ? r.poster : undefined,
      });
    }
  };
  if (Array.isArray(prior)) prior.forEach(take);
  mine.forEach(take);
  return Array.from(byKey.values())
    .sort((a, b) => b.lastWatched - a.lastWatched)
    .slice(0, 100); // cap the synced array; locally we still keep the 40 most-recent per the CW store
}

// A profile ID can survive a native account-slot replacement. Live edits and recovered tabs
// must fold by the same exact destination, with a distinct bucket for unbound legacy edits.
function queueProgress(state: SettingsSyncState, scope: string, binding: string | undefined,
  entries: WebProgressEntry[], removals: CWTombstone[]): void {
  const key = JSON.stringify([scope, binding ?? null]);
  const prior = state.progressIntents[key];
  const tombstones = mergeCWTombstones(prior?.tombstones ?? [], removals);
  state.progressIntents[key] = {
    entries: mergeWebProgress(prior?.entries, entries, tombstones),
    tombstones, revision: ++state.revision, binding, scope,
  };
}

// recordProgress fires ~every 5s during playback. Journal the edited row immediately and send within
// one second; a profile switch, failed PUT or closed page cannot lose or retarget that snapshot.
const WEBPROGRESS_PUSH_DELAY = 1_000;
registerCwSyncPusher((hint) => {
  if (settingsSyncState.suppressUpDepth > 0) return; // hydration merges CW too; don't echo synced progress back up
  if (!currentSession()) return; // signed out: progress stays local
  if (!hint) return; // automatic writes only carry the explicit edit, never an inherited account store
  const state = settingsSyncState;
  // Use the exact target of the accepted local edit. A second selection can fail
  // or already name a different viewer by the time storage returns.
  const { scope, binding } = hint;
  discardTransferredIntents(state);
  const entries = hint.entry ? [{ id: hint.entry.id, type: hint.entry.type, v: hint.entry.resumeId,
    t: hint.entry.position, d: hint.entry.duration, lastWatched: hint.entry.updatedAt,
    name: hint.entry.name, poster: hint.entry.poster }] : [];
  queueProgress(state, scope, binding, entries, hint.removal ? [hint.removal] : []);
  persistIntents(state);
  scheduleIntentPush(state, WEBPROGRESS_PUSH_DELAY);
}, captureViewer, id => settingsSyncState.localPlayback?.id !== id &&
    (!copyAccess || copyAccess.allowed.has(id) || copyAccess.playbackOnly.has(id) || createdHere.has(id)),
  () => !!settingsSyncState.awaitingNative && !hasNativeProfiles());

// The first account reply can replace a local owner with its account ID.
// Only an already mounted play can cross that boundary. Never give earlier
// lists, edits or queued progress a new target, or restore a revoked grant.
const mainPlaybackSlot = (id: string) => canonicalJSONHashSync(JSON.stringify(id), "home-main-v1");

// The sign-in check and the first projection may arrive seconds apart. Only a
// mounted episode may recheck its own providers across those two boundaries.
function notifyPlaybackViewer(first: NonNullable<SettingsSyncState["playbackOwner"]>) {
  if (typeof window !== "undefined" && settingsSyncState.playbackOwner === first) {
    window.dispatchEvent(new Event("vortx:playback-viewer-checked"));
  }
}

function observePlaybackOwner() {
  const state = settingsSyncState;
  const first = state.playbackOwner;
  state.playbackOwner = null;
  if (hasNativeProfiles() || copyAccess || browserUpNextSlot(activeProfileId())) state.awaitingNative = undefined;
  if (!first || first.revision !== sessionOwner().revision || first.selection !== playbackSelectionRevision()) return;
  const selected = selectedStorageProfile(false, "playback");
  if (!selected || selected.kids !== first.kids) return;
  const id = selected.id;
  if (selected.nativeScope) {
    const row = appliedNativeProjection?.profiles.find(row => row.id === id);
    if (!row || row[recommendationRestricted] || row.binding !== selected.binding || first.protected || first.kids) return;
    if (first.native) {
      if ((first.native.id ? first.native.id !== id : !row.main) ||
          first.native.identity !== nativePlaybackIdentity(selected.nativeScope, id, row.binding)) return;
    } else {
      const main = first.slot ?? first.playbackMain;
      if (!row.main || !first.owner || main && main !== mainPlaybackSlot(id)) return;
    }
  } else {
    if (first.native || first.local !== id || first.owner !== selected.owner) return;
    if (copyAccess) {
      if (first.protected !== copyAccess.held.has(id)) return;
      if (first.kids ? !copyAccess.kidsPlayback.has(id) :
          !copyAccess.allowed.has(id) && !copyAccess.playbackOnly.has(id)) return;
      const main = first.slot === "retired" ? first.playbackMain : first.slot ?? first.playbackMain;
      if (first.owner && (copyAccess.main.local !== id || main && main !== mainPlaybackSlot(copyAccess.main.remote))) return;
    } else if (first.protected || first.kids || !browserUpNextSlot(id)) return;
  }
  const initial = !first.current;
  first.current ??= captureViewer();
  if (first.current()) {
    state.playbackOwner = first;
    if (initial) queueMicrotask(() => notifyPlaybackViewer(first));
  }
}

function captureViewer(mounted = false): (() => boolean) & { confirmed?: () => boolean; refreshed?: () => boolean; retainedPlayback?: () => boolean; childPlayback?: () => boolean } {
  const session = currentSession(), state = settingsSyncState, selected = selectedStorageProfile(false, "playback");
  // Legacy mains reuse the same local ID. Keep the binding from playback
  // start, even when a roster update leaves the player on screen.
  const legacySlot = () => session && selected && !selected.nativeScope
    ? localProfiles().find(row => row.id === selected.id)?.recommendationSlot : undefined;
  const originalSlot = legacySlot();
  const selection = playbackSelectionRevision();
  const local = state.localPlayback;
  const returning = local && session && selected && !selected.nativeScope && originalSlot === "retired" &&
    selected.id === local.id && selected.kids === local.kids && (() =>
      sameSession(session, state.session) && state.ownsStoredSession());
  const permitted = () => {
    if (!session) return sessionOwner().mode === "guest";
    if (!selected || selected.nativeScope) return true;
    if (!copyAccess) return originalSlot !== "retired" || !!browserUpNextSlot(selected.id) ||
      !!returning && returning() && state.localPlayback === local;
    const id = selected.id;
    return copyAccess.revision === sessionOwner().revision &&
      (selected.kids ? copyAccess.kidsPlayback.has(id) :
        copyAccess.allowed.has(id) || copyAccess.playbackOnly.has(id) || createdHere.has(id));
  };
  const initiallyPermitted = permitted();
  // Several protected legacy mains share the same local id and retired slot.
  // Bind both progress and end-of-episode removals to the presented viewer.
  const heldViewer = () => session && selected && !selected.nativeScope ? heldViewerVersion(selected.id) : undefined;
  const originalViewer = heldViewer();
  const legacyMain = () => session && selected && !selected.nativeScope && copyAccess?.main.local === selected.id
    ? copyAccess.main : undefined;
  const originalMain = legacyMain();
  let first: SettingsSyncState["playbackOwner"];
  if (mounted && initiallyPermitted && session && selected && !selected.nativeScope &&
      !copyAccess && !browserUpNextSlot(selected.id) && (!selected.kids || returning) &&
      state.playbackOwner !== null && !state.playbackOwner?.current) {
    const revision = sessionOwner().revision;
    const scope = "account." + session.account.id.toLowerCase();
    const saved = savedNativePlayback(scope);
    const pending = state.awaitingNative;
    // A local selection made while the roster is on its way cannot claim
    // the last native viewer, even if the viewer switches away and back.
    if (pending ? pending.selection === selection && saved?.id === pending.id &&
        saved.identity === pending.identity : !saved) {
      if (state.playbackOwner && state.playbackOwner.selection !== selection) state.playbackOwner = undefined;
      const candidate = state.playbackOwner ??= {
        local: selected.id, owner: selected.owner, kids: selected.kids, protected: !!returning && !selected.kids,
        slot: originalSlot, playbackMain: localProfiles().find(row => row.id === selected.id)?.playbackMain,
        revision, selection, native: saved ? { scope, ...saved } : undefined,
      };
      if (candidate.local === selected.id && candidate.slot === originalSlot && candidate.revision === revision) first = candidate;
    }
  }
  const guest = !selected && !session && sessionOwner().mode === "guest" ? temporaryGuestProfile() : null;
  const current = () => {
    if (state !== settingsSyncState || !sameAccountScope(state.session, session) ||
        selection !== playbackSelectionRevision()) return false;
    if (first && (state.playbackOwner !== first || first.revision !== sessionOwner().revision)) return false;
    if (first?.current) return first.current();
    if (first?.native) {
      const saved = savedNativePlayback(first.native.scope);
      if (!saved || saved.id !== first.native.id || saved.identity !== first.native.identity) return false;
    }
    if (!selected) return !!guest && sessionOwner().mode === "guest" && temporaryGuestProfile() === guest;
    if (!initiallyPermitted || !permitted()) return false;
    const live = selectedStorageProfile(false, "playback");
    return live?.id === selected.id && live.owner === selected.owner && live.nativeScope === selected.nativeScope &&
      live.binding === selected.binding && live.kids === selected.kids && legacySlot() === originalSlot &&
      heldViewer() === originalViewer && legacyMain() === originalMain;
  };
  const revision = first?.revision;
  const grant = first ? Object.assign(current, {
    confirmed: () => !!first.current && current(),
    refreshed: () => !first.current && first.revision !== revision && current(),
  }) : current;
  if (mounted && initiallyPermitted && selected?.kids && !selected.nativeScope &&
      (returning || copyAccess?.kidsPlayback.has(selected.id))) {
    return Object.assign(grant, { childPlayback: current });
  }
  // A PIN-protected legacy viewer has no durable settings slot. The mounted
  // episode can use ordinary playback defaults only for the same retained grant.
  if (mounted && selected && !selected.kids && originalSlot === "retired" && initiallyPermitted &&
      (returning || originalViewer !== undefined && copyAccess?.playbackOnly.has(selected.id))) {
    return Object.assign(grant, { retainedPlayback: current });
  }
  return grant;
}
if (typeof window !== "undefined") {
  window.addEventListener("pagehide", () => {
    if (settingsSyncState.pushTimer) clearTimeout(settingsSyncState.pushTimer);
    queueSettingsPush(settingsSyncState); // durable intent survives even when pagehide fetch is canceled
  });
}

function syncableSettingsKeys(
  changedKeys: readonly (keyof Settings)[],
): (keyof Settings)[] {
  // Explicit edits are durable even while the first account GET is pending. The writer separately
  // waits for a usable main-profile projection; hydration never manufactures a dirty key.
  return changedKeys.filter((key) => key in ACCOUNT_SCOPED_SETTING_DEFAULTS || (!!appliedNativeProjection && key in NATIVE_HOST_SETTING_DEFAULTS));
}

function queueSettingsPush(state: SettingsSyncState): void {
  state.pushTimer = undefined;
  discardTransferredIntents(state);
  if (state !== settingsSyncState || !state.session || state.upgradeRequired || state.writeReconnectRequired || !hasPendingIntents(state) || state.writeQueued) return;
  const session = state.session;
  state.writeQueued = true;

  const write = async (): Promise<void> => {
    const isCurrent = () => state === settingsSyncState && !state.upgradeRequired && !state.writeReconnectRequired &&
      sameSession(state.session, session) && state.ownsStoredSession() && ownsJournals(state);
    let failed = Object.keys(state.retainedNativeSettings).length > 0;
    const attempt = async (job: () => Promise<void>): Promise<void> => {
      try { if (isCurrent()) await job(); } catch (error) {
        failed = true;
        if (isCurrent() && (error instanceof SyncUpgradeRequiredError || error instanceof SyncSessionExpiredError)) {
          state.upgradeRequired = error instanceof SyncUpgradeRequiredError;
          state.writeReconnectRequired = error instanceof SyncSessionExpiredError;
          persistIntents(state);
          notifyReceiveStatus();
        }
      }
    };
    try {
      for (const [id, edit] of Object.entries(state.hostIntents)) await attempt(async () => {
        if (!edit.intent.global && "playback" in edit.intent.fields && Object.values(state.profileIntents).some((profile) =>
          profile.intent.target.profileId === edit.intent.target.profileId && profile.intent.target.binding === edit.intent.target.binding
          && profile.intent.event && profile.intent.settings.playback)) throw new Error("Waiting for the earlier profile playback receipt.");
        const readback = await pushHostEdit(state, edit, isCurrent);
        if (!isCurrent()) throw new Error("Account session changed.");
        if (state.hostIntents[id]?.revision === edit.revision) delete state.hostIntents[id];
        if (edit.settingKey) {
          const key = edit.settingKey, value = Object.values(edit.intent.fields)[0];
          const target = `${edit.intent.target.profileId}|${edit.intent.target.binding}`;
          if (state.nativeSettingBindings[key] === target && JSON.stringify(state.pendingSettings?.[key]) === JSON.stringify(value)) {
            state.pendingKeys.delete(key); state.nativeSettingKeys.delete(key); delete state.nativeSettingBindings[key];
          }
          if (JSON.stringify(state.retainedNativeSettings[target]?.[key]) === JSON.stringify(value)) {
            delete state.retainedNativeSettings[target][key];
            if (!Object.keys(state.retainedNativeSettings[target]).length) delete state.retainedNativeSettings[target];
          }
          if (!state.pendingKeys.size) state.pendingSettings = null;
        }
        if (edit.settingValues) {
          const target = `${edit.intent.target.profileId}|${edit.intent.target.binding}`;
          for (const [rawKey, value] of Object.entries(edit.settingValues)) {
            const key = rawKey as keyof Settings;
            if (state.nativeSettingBindings[key] === target && JSON.stringify(state.pendingSettings?.[key]) === JSON.stringify(value)) {
              state.pendingKeys.delete(key); state.nativeSettingKeys.delete(key); delete state.nativeSettingBindings[key];
            }
            if (JSON.stringify(state.retainedNativeSettings[target]?.[key]) === JSON.stringify(value)) delete state.retainedNativeSettings[target][key];
          }
          if (!Object.keys(state.retainedNativeSettings[target] ?? {}).length) delete state.retainedNativeSettings[target];
          if (!state.pendingKeys.size) state.pendingSettings = null;
        }
        persistIntents(state);
        withSuppressedUp(() => applyHostReadback(readback, session));
        notifyReceiveStatus();
        window.dispatchEvent(new Event("vortx:watchlist-changed"));
      });
      for (const [id, edit] of Object.entries(state.profileIntents)) await attempt(async () => {
        if (!edit.intent.event && edit.intent.settings.playback && Object.values(state.hostIntents).some((host) => !host.intent.global && "playback" in host.intent.fields
          && host.intent.target.profileId === edit.intent.target.profileId && host.intent.target.binding === edit.intent.target.binding)) throw new Error("Waiting for the earlier host playback receipt.");
        const readback = await pushProfileEdit(state, edit, isCurrent);
        if (!isCurrent() || state.profileIntents[id] !== edit) throw new Error("Account profile intent changed.");
        delete state.profileIntents[id];
        retireNativeLookIntent(edit.intent.target.scope, edit.intent.target.profileId, edit.intent.target.binding, edit.look);
        const target = `${edit.intent.target.profileId}|${edit.intent.target.binding}`;
        for (const [rawKey, value] of Object.entries(edit.look)) {
          const key = rawKey as keyof Settings;
          if (state.nativeSettingBindings[key] === target && JSON.stringify(state.pendingSettings?.[key]) === JSON.stringify(value)) {
            state.pendingKeys.delete(key); state.nativeSettingKeys.delete(key); delete state.nativeSettingBindings[key];
          }
          if (JSON.stringify(state.retainedNativeSettings[target]?.[key]) === JSON.stringify(value)) delete state.retainedNativeSettings[target][key];
        }
        if (!Object.keys(state.retainedNativeSettings[target] ?? {}).length) delete state.retainedNativeSettings[target];
        if (!state.pendingKeys.size) state.pendingSettings = null;
        persistIntents(state); withSuppressedUp(() => applyHostReadback(readback, session)); notifyReceiveStatus();
      });
      // Independent supported API-key deltas must not be starved by a held native settings edit.
      for (const changedKeys of [[...state.pendingKeys].filter((key) => API_KEY_SETTING_KEYS.includes(key)),
        [...state.pendingKeys].filter((key) => !API_KEY_SETTING_KEYS.includes(key) && !(state.nativeSettingKeys.has(key) &&
          (hostSettingField(key) || PLAYBACK_SETTING_KEYS.includes(key) || PROFILE_SCOPED_SETTING_KEYS.includes(key))))]) if (state.pendingSettings && changedKeys.length) {
        await attempt(async () => {
          if (!state.pendingSettings) return;
          const snapshot = copySettings(state.pendingSettings);
          await pushSettings(session, snapshot, changedKeys, isCurrent, changedKeys.some((key) => state.nativeSettingKeys.has(key)));
          if (!isCurrent()) throw new Error("Account session changed.");
          for (const key of changedKeys) {
            if (JSON.stringify(state.pendingSettings?.[key]) === JSON.stringify(snapshot[key])) {
              state.pendingKeys.delete(key); state.nativeSettingKeys.delete(key);
              delete state.nativeSettingBindings[key];
            }
          }
          if (!state.pendingKeys.size) state.pendingSettings = null;
          persistIntents(state);
        });
      }
      const addonGroups = new Map<string, AddonIntent[]>();
      for (const intent of Object.values(state.addonIntents)) {
        const target = JSON.stringify([intent.profileId, intent.binding]);
        addonGroups.set(target, [...(addonGroups.get(target) ?? []), intent]);
      }
      // A held own-slot target cannot block independently supported owner/global membership.
      for (const addons of addonGroups.values()) {
        await attempt(async () => {
          const readback = addons.some((intent) => intent.binding) ? await pushNativeAddonEvent(state, addons, isCurrent) : undefined;
          if (!readback) await pushAddons(session, addons, isCurrent);
          if (!isCurrent()) throw new Error("Account session changed.");
          for (const intent of addons) {
            const key = addonIntentKey(intent);
            if (state.addonIntents[key]?.revision === intent.revision) delete state.addonIntents[key];
          }
          persistIntents(state);
          if (readback) withSuppressedUp(() => applyHostReadback(readback, session));
        });
      }
      for (const [key, intent] of Object.entries(state.progressIntents)) {
        await attempt(async () => {
          await pushWebProgress(session, intent.scope, intent, isCurrent);
          if (!isCurrent()) throw new Error("Account session changed.");
          if (state.progressIntents[key]?.revision === intent.revision) delete state.progressIntents[key];
          persistIntents(state);
        });
      }
      if (!failed) state.retryAttempt = 0;
    } catch {
      failed = true; // Unacknowledged intent never leaves the journal, including across reload/sign-out.
    } finally {
      state.writeQueued = false;
      if (state === settingsSyncState && state.session && !state.upgradeRequired && !state.writeReconnectRequired && hasPendingIntents(state)) {
        scheduleIntentPush(state, failed
          ? Math.min(30_000, SETTINGS_RETRY_DELAY * 2 ** Math.min(state.retryAttempt++, 5))
          : 350);
      }
    }
  };
  settingsWriteTail = settingsWriteTail.then(write, write);
}

function hasPendingIntents(state: SettingsSyncState): boolean {
  return state.pendingKeys.size > 0 || Object.keys(state.retainedNativeSettings).length > 0 || Object.keys(state.hostIntents).length > 0 || Object.keys(state.profileIntents).length > 0 || Object.keys(state.addonEvents).length > 0 || Object.keys(state.addonIntents).length > 0 || Object.keys(state.progressIntents).length > 0;
}

function scheduleIntentPush(state: SettingsSyncState, delay: number): void {
  if (state !== settingsSyncState || !state.session || state.upgradeRequired || state.writeReconnectRequired || !hasPendingIntents(state) || state.pushTimer) return;
  state.pushTimer = setTimeout(() => queueSettingsPush(state), delay);
}

function scheduleSettingsPush(
  state: SettingsSyncState,
  settings: Settings,
  changedKeys: readonly (keyof Settings)[],
): void {
  const next = copySettings(settings);
  // Unrelated live fields may belong to a newly selected binding; never overwrite older dirty
  // values when this action changed only a metadata key or another independent preference.
  for (const key of state.pendingKeys) if (state.pendingSettings) Object.assign(next, { [key]: state.pendingSettings[key] });
  const target = appliedNativeProjection ? nativeSettingsTarget(appliedNativeProjection.profiles.find((profile) => profile.main)!) : undefined;
  for (const key of changedKeys) {
    const previousTarget = state.nativeSettingBindings[key];
    if (previousTarget && target !== previousTarget && state.pendingSettings) {
      state.retainedNativeSettings[previousTarget] = { ...state.retainedNativeSettings[previousTarget], [key]: state.pendingSettings[key] };
    }
    Object.assign(next, { [key]: settings[key] });
    state.pendingKeys.add(key);
    if (target && !API_KEY_SETTING_KEYS.includes(key)) {
      state.nativeSettingKeys.add(key);
      state.nativeSettingBindings[key] = target;
      if (hostSettingField(key)) queueHostSetting(state, key, settings[key]);
    }
  }
  state.pendingSettings = next;
  if (target) queuePlaybackSettings(state, next, changedKeys);
  persistIntents(state);
  if (state.pushTimer) clearTimeout(state.pushTimer);
  state.pushTimer = undefined;
  if (state.upgradeRequired || state.writeReconnectRequired) return;
  state.pushTimer = setTimeout(() => queueSettingsPush(state), SETTINGS_PUSH_DELAY);
}

onSettingsChange((next) => {
  const state = settingsSyncState;
  if (hasNativeProfiles() && !state.session) return;
  discardTransferredIntents(state);
  const profileId = activeProfileId();
  const switchedProfile = profileId !== state.profileAtLastChange;
  state.profileAtLastChange = profileId;
  if (state.suppressUpDepth > 0) {
    if (isOwnerProfile(profileId)) rememberOwnerSettings(next);
    return; // hydration applied this, not the user; don't echo it back up
  }
  if (switchedProfile) {
    if (isOwnerProfile(profileId)) restoreOwnerSettings();
    return; // applying another profile's local snapshot is not a settings edit
  }
  const previousOwner = state.ownerSettingsSnapshot;
  const ownerNext = isOwnerProfile(profileId)
    ? copySettings(next)
    : mergeOwnerSettings(sharedSettingsPatch(next));
  const changedKeys = changedSettingKeys(previousOwner, ownerNext);
  if (!changedKeys.length) {
    return; // the overlay changed only its profile-scoped fields
  }
  rememberOwnerSettings(ownerNext);
  const syncableKeys = syncableSettingsKeys(changedKeys).filter((key) => {
    if (BADGE_KEYS.some(badge => badge === key)) return state.legacyBadgeProfile;
    return !appliedNativeProjection || !PROFILE_SCOPED_SETTING_KEYS.includes(key);
  });
  if (!syncableKeys.length) return;
  const session = currentSession();
  if (!session || state !== settingsSyncState || !sameSession(state.session, session)) return;
  scheduleSettingsPush(state, ownerNext, syncableKeys);
});

/** Sign out: clear storage, reset the cache, and notify subscribers so the nav drops back to signed-out. */
export function signOut(): Promise<AuthResult> {
  // clearSession retires authority synchronously, before waiting for the cooperative lock.
  const completion = clearSession();
  reconcileAuthority();
  return completion;
}

/** Subscribe to sign-in / sign-out. Fires once immediately with the current session, then on every
 *  change. Returns an unsubscribe function. */
export function subscribe(listener: Listener): () => void {
  listeners.add(listener);
  listener(currentSession());
  return () => {
    listeners.delete(listener);
  };
}

function notify(): void {
  const value = cached ?? null;
  for (const listener of listeners) { try { listener(value); } catch { /* isolated UI effect */ } }
}

function heldViewerVersion(id: string) {
  const { session, revision } = sessionOwner();
  return session && copyAccess?.revision === revision && sameSession(settingsSyncState.session, session) ?
    copyAccess.held.get(id)?.version : undefined;
}

// Pure subscription registration; no credential read/write at module import.
registerProfileCopyAccess(captureProfileCopyAccess, id => {
  if (settingsSyncState.session && !hasNativeProfiles()) createdHere.add(id);
}, id => {
  const pending = paintingViewer;
  if (!copyAccess && pending?.projection === latestProjection && pending.id === id &&
      sessionOwner().revision === pending.revision) return pending.version;
  return heldViewerVersion(id);
});
onSessionAuthority(reconcileAuthority);
