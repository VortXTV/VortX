import type { Addon, MetaItem } from "./types";
import { liveLocks, type LiveLocks } from "./liveLocks";
import { canonicalJSONHashSync } from "./nativeProfileEvents";
import { canDisplaySavedPosters, sessionOwner } from "./vault";
import { CINEMETA_URL, loadAddon, type CommunityReview } from "./addon";
import { AddonHttpError, measureAddonReadiness } from "./serviceHealth";
import * as profileStore from "./profiles";
import { BADGE_KEYS } from "./sourceBadgeSettings";
import { nativeAddonIdentity, nativeLibraryMovieTail, nativeWatchHistory, watchOrderUnresolved, type NativeMediaItem, type NativeSyncProjection } from "./nativeSyncProjection";
import { historyArchive } from "./watchHistoryDevice";
import { episodeAddress } from "./watchHistoryFile";
import { libraryTiming, movieMinutes } from "./libraryTime";
import {
  canonicalPlaybackIdentity,
  continueWatchingIdentityKeys,
  episodeFinishKeys,
  episodeFinishForSeries,
  isEpisodeFinishKey,
  foldContinueWatching,
  identityKeysIntersect,
  type ContinueWatchingIdentity,
} from "./continue-watching-dedupe";

type NativePending = { addons: { url: string; added: boolean }[]; progress: Record<string, { entries: WebProgressEntry[]; tombstones: CWTombstone[] }>;
  watchlist?: { profileId: string; binding: string; id: string; type: string; value: Record<string, unknown> | null }[] };
let nativeProjection: NativeSyncProjection | null = null;
let nativeBlockedScope = "";
let nativePending: () => NativePending = () => ({ addons: [], progress: {} });
export function setNativeAccountProjection(view: NativeSyncProjection | null, pending?: () => NativePending): void {
  const changed = nativeProjection !== view || !!nativeBlockedScope;
  nativeProjection = view;
  nativeBlockedScope = "";
  if (pending) nativePending = pending;
  if (changed) notifyLibraryChanged();
}
export function blockNativeAccountProjection(scope: string): void {
  nativeBlockedScope = scope;
  notifyLibraryChanged();
}
function nativeProfile() {
  return nativeProjection?.profiles.find((profile) => profile.id === profileStore.activeProfileId()) ?? null;
}
function nativeKey(base: string): string {
  const profile = nativeProfile();
  if (!nativeProjection) return base;
  return nativeProfileKey(base, nativeProjection.scope, profile?.id ?? "blocked", profile?.binding ?? "blocked");
}
function nativeProfileKey(base: string, scope: string, profileId: string, binding: string): string {
  return `${base}.${encodeURIComponent(scope)}.${profileId}.${encodeURIComponent(binding)}`;
}
/** Preserve the original caption key without another read of the active profile. */
export function captionStyleProfile(accountId?: string) {
  const view = nativeProjection;
  const selected = sourcePreferenceProfile(accountId);
  if (!selected || view !== nativeProjection || nativeBlockedScope) return null;
  if (!view) return { ...selected, slot: scopedBaseKey("captions", selected.owner ? "" : selected.id) };
  if (!selected.binding) return null;
  return { ...selected, slot: nativeProfileKey("captions", view.scope, selected.id, selected.binding) };
}
export function nativeLibraryItems(): MetaItem[] {
  if (nativeBlockedScope) return [];
  const profile = nativeProfile();
  return profile && !profile.pending && !profile.locked && !profile.kids
    ? nativeLibraryRows(nativeProjection!, profile.id) : [];
}
function nativeLibraryRows(view: NativeSyncProjection, profileId: string): MetaItem[] {
  const locks = liveLocks();
  return (view.libraryByProfile[profileId] ?? []).filter((row) =>
    row.type !== "native_magnet" && row.type !== "torrent_playlist" && libraryText(row.id) && libraryText(row.type) &&
    locks.allowsTitle(row)) as MetaItem[];
}
export function nativeWatchlistItems(): MetaItem[] {
  if (nativeBlockedScope) return [];
  const profile = nativeProfile();
  if (!profile || profile.pending || profile.locked || profile.kids) return [];
  const rows = new Map((nativeProjection!.watchlistByProfile[profile.id] ?? []).map((item) => [`${item.type}|${item.id}`, item as MetaItem]));
  for (const edit of nativePending().watchlist ?? []) {
    if (edit.profileId !== profile.id || edit.binding !== profile.binding) continue;
    const key = `${edit.type}|${edit.id}`;
    if (edit.value === null) rows.delete(key);
    else rows.set(key, { id: edit.id, type: edit.type, name: typeof edit.value.name === "string" ? edit.value.name : edit.id,
      poster: typeof edit.value.poster === "string" ? edit.value.poster : undefined, source: "vortx", addedAt: edit.value.addedAt } as MetaItem);
  }
  const locks = liveLocks();
  return [...rows.values()].filter(row => locks.allowsTitle(row)).sort((a, b) => Number((b as any).addedAt ?? 0) - Number((a as any).addedAt ?? 0) || a.id.localeCompare(b.id));
}
export function hasNativeAccountProjection(): boolean { return nativeProjection !== null || !!nativeBlockedScope; }
let watchlistPusher: (item: MetaItem, added: boolean) => boolean = () => false;
export function registerWatchlistSyncPusher(fn: typeof watchlistPusher): void { watchlistPusher = fn; }
export function canEditAccountWatchlist(): boolean {
  const profile = nativeProfile();
  return !nativeBlockedScope && !!profile && !profile.pending && !profile.locked && !profile.kids;
}
export function inAccountWatchlist(id: string, type: string): boolean { return nativeWatchlistItems().some((item) => item.id === id && item.type === type); }
/** Distinct synced want-to-watch action. Browser Save and native library membership are unchanged. */
export function setAccountWatchlist(item: MetaItem, added: boolean): boolean {
  if (added && !inAccountWatchlist(item.id, item.type ?? "") && nativeWatchlistItems().length >= 1000) return false;
  return canEditAccountWatchlist() && watchlistPusher(item, added);
}

/** Per-profile storage key. The owner profile (scope "") uses the base key, so existing data, account
 *  hydration, and backup all stay on the canonical keys; overlay profiles get a suffixed key so each
 *  keeps its own local library and Continue Watching (the web twin of the apps' per-profile history). */
function scopedKey(base: string): string {
  if (nativeBlockedScope) return `${base}.blocked.${encodeURIComponent(nativeBlockedScope)}`;
  if (nativeProjection) return nativeKey(base);
  const scope = profileStore.activeScope();
  return scope ? `${base}.${scope}` : base;
}

/** The active profile's key for device-local data under `base` (the scopedKey scheme), or null while that
 *  profile's data is unavailable here: a blocked account, or an account profile that is missing, pending, PIN
 *  locked or a kids profile (the same rule as recent searches). */
export function profileLocalKey(base: string): string | null {
  if (nativeBlockedScope) return null;
  if (nativeProjection) {
    const profile = nativeProfile();
    if (!profile || profile.pending || profile.locked || profile.kids) return null;
  }
  return scopedKey(base);
}

/** Bind the local checks to one positively selected viewer, without navigation's owner fallback. */
export function sourcePreferenceProfile(accountId?: string) {
  const view = nativeProjection;
  if (nativeBlockedScope || (view && (!accountId || view.scope !== `account.${accountId.toLowerCase()}`))) return null;
  const selected = profileStore.savedPosterProfile(view?.scope ?? "");
  if (!selected || !view) return selected;
  const matches = view.profiles.filter(row => row.id === selected.id);
  const profile = matches[0];
  return matches.length === 1 && profile.binding && profile.binding === selected.binding &&
    !profile.pending && !profile.kids && !profile.locked ? selected : null;
}

/** A navigation fallback to Main is insufficient to change device restrictions. */
export function liveLockOwner(account: string, id: string): boolean {
  const viewer = sourcePreferenceProfile(account);
  if (!viewer || viewer.id !== id || !viewer.owner || profileStore.movieCountSlot(id) === null) return false;
  if (viewer.nativeScope && nativeProfile()?.main !== true) return false;
  const key = "vortx.web.activeProfile.v1" + (viewer.nativeScope ? "." + viewer.nativeScope : "");
  try { return localStorage.getItem(key) === id; } catch { return false; }
}

// The installed-add-on store. The web client has no account engine (that is the native app's job), so
// it keeps the list of installed add-on transport URLs in localStorage and resolves their manifests
// on boot. Cinemeta is always present so Home and Detail work out of the box; the user adds stream
// add-ons (debrid/direct) to get playable sources.

const STORAGE_KEY = "vortx.web.addons.v1";

/** The persisted transport URLs (manifest.json links), Cinemeta first, then user-added. */
export function installedUrls(purpose?: "search"): string[] {
  if (nativeBlockedScope) return [];
  const profile = nativeProfile();
  if (nativeProjection && !profile) return [];
  if (profile) {
    if (profile.pending || profile.locked || profile.kids) return [];
    const entries = nativeProjection!.addonsByProfile[profile.id] ?? [];
    const byIdentity = new Map(entries.map((entry) => [entry.identity, entry]));
    const urls = (nativeProjection!.addonOrderByProfile[profile.id] ?? []).map((key) => byIdentity.get(key)?.addon?.transportUrl as string)
      .filter((url) => typeof url === "string" && /^https:\/\//i.test(url));
    let edits: Record<string, { added: boolean; basis: string }> = {};
    // An unreadable edit may be a withdrawal. Never restore its provider for Search.
    try {
      edits = JSON.parse(localStorage.getItem(nativeKey(STORAGE_KEY + ".edits")) ?? "{}");
      if (purpose === "search" && (!edits || typeof edits !== "object" || Array.isArray(edits) ||
          Object.values(edits).some(edit => typeof edit?.added !== "boolean" || typeof edit.basis !== "string"))) return [];
    } catch { if (purpose === "search") return []; }
    const apply = (url: string, added: boolean): void => {
      const index = urls.findIndex((value) => addonIdentity(value) === addonIdentity(url));
      if (added && index < 0) urls.push(url);
      if (!added && index >= 0) urls.splice(index, 1);
    };
    for (const [url, edit] of Object.entries(edits)) {
      if (edit.basis === JSON.stringify(byIdentity.get(addonIdentity(url)) ?? null)) apply(url, edit.added);
    }
    // The owner/global add-on journal must never be projected into an own-account viewer.
    if (profile.main || nativeProjection!.addonsByProfile[profile.id] === nativeProjection!.ownerAddons) {
      for (const edit of nativePending().addons) apply(edit.url, edit.added);
    }
    const disabled = new Set((profile.settings.disabledAddons as string[]).map(nativeAddonIdentity));
    // The built-in metadata fallback does not authorise sending a search to a disabled installation.
    const defaults = purpose === "search" && disabled.has(nativeAddonIdentity(CINEMETA_URL)) ? [] : [CINEMETA_URL];
    return [...defaults, ...urls.filter((url) => url !== CINEMETA_URL && !disabled.has(nativeAddonIdentity(url)))];
  }
  let saved: string[] = [];
  try {
    const raw = localStorage.getItem(STORAGE_KEY);
    if (raw !== null) saved = JSON.parse(raw) as string[];
    if (purpose === "search" && (!Array.isArray(saved) || saved.some(url => typeof url !== "string"))) return [];
  } catch {
    if (purpose === "search") return [];
    saved = [];
  }
  const urls = Array.isArray(saved) ? saved.filter((u) => typeof u === "string") : [];
  return urls.includes(CINEMETA_URL) ? urls : [CINEMETA_URL, ...urls];
}

/** A shared installation grants access to its catalogue, never to its owner's watch flags.
 *  For native secondary viewers require a distinct live installation and an own-account binding. */
export function ownsCatalogueWatch(transport: string): boolean {
  try {
    const view = nativeProjection;
    const selected = sourcePreferenceProfile(sessionOwner().session?.account.id);
    if (!selected || nativeProjection !== view) return false;
    if (!view) {
      const saved = JSON.parse(localStorage.getItem(STORAGE_KEY) ?? "[]");
      return selected.owner && Array.isArray(saved) && saved.some(url =>
        typeof url === "string" && url.trim().replace(/^stremio:\/\//i, "https://") === transport);
    }
    const profile = nativeProfile();
    const entries = view.addonsByProfile[selected.id];
    const identity = nativeAddonIdentity(transport);
    if (!profile || profile.id !== selected.id || !view.ownerProfileId || !Array.isArray(view.ownerAddons) ||
        entries.filter(row => row.live && row.identity === identity && row.addon?.transportUrl === transport).length !== 1 ||
        !view.addonOrderByProfile[selected.id].includes(identity)) return false;
    if (profile.main) return selected.owner && profile.id === view.ownerProfileId &&
      view.ownerAddons.some(row => row.live && row.identity === identity && row.addon?.transportUrl === transport);
    const account = JSON.parse(profile.binding)?.account;
    return !selected.owner && profile.id !== view.ownerProfileId && account?.kind === "own" &&
      typeof account.value === "string" && !!account.value.trim() && entries !== view.ownerAddons &&
      !view.ownerAddons.some(row => row.identity === identity) &&
      !Object.entries(view.addonsByProfile).some(([id, list]) => id !== selected.id && list.some(row => row.identity === identity));
  } catch { return false; }
}

/** The default catalogue is pinned for ordinary navigation, even when the profile has
 *  disabled it. Optional requests must still honour that explicit choice. */
export function allowsFocusMetadata(): boolean {
  if (nativeBlockedScope) return false;
  if (!nativeProjection) return true;
  const profile = nativeProfile();
  if (!profile || profile.pending || profile.locked || profile.kids) return false;
  const disabled = profile.settings.disabledAddons;
  return Array.isArray(disabled) && disabled.every(url => typeof url === "string" &&
    nativeAddonIdentity(url) !== nativeAddonIdentity(CINEMETA_URL));
}

const addonIdentity = nativeAddonIdentity;
function rememberNativeAddonEdit(url: string, added: boolean): void {
  const profile = nativeProfile();
  if (!profile) return;
  const key = nativeKey(STORAGE_KEY + ".edits");
  try {
    const edits = JSON.parse(localStorage.getItem(key) ?? "{}");
    const entry = (nativeProjection!.addonsByProfile[profile.id] ?? []).find((entry) => entry.identity === addonIdentity(url));
    edits[url] = { added, basis: JSON.stringify(entry ?? null) };
    localStorage.setItem(key, JSON.stringify(edits));
  } catch { /* durable network intent is separately retained by account.ts */ }
}

/** Persist the transport URL list (keeping Cinemeta pinned first). */
function persist(urls: string[]): boolean {
  const deduped = Array.from(new Set(urls));
  try {
    localStorage.setItem(nativeProjection ? nativeKey(STORAGE_KEY) : STORAGE_KEY, JSON.stringify(deduped));
    return true;
  } catch {
    return false;
  }
}

// Keep the verified response through the immediate reload without writing approval into sync data.
const reviewed = new WeakSet<Addon>();
export function isReviewedCommunityAddon(addon: Addon): boolean { return reviewed.has(addon); }

/** Resolve every installed add-on's manifest, in parallel. Cinemeta failing is non-fatal (Home will
 *  show its own error); a user add-on failing is dropped from this session's list. */
export async function loadInstalledAddons(checked?: Addon): Promise<Addon[]> {
  const urls = installedUrls();
  const ready = measureAddonReadiness(urls.length);
  const results = await Promise.allSettled(urls.map(url =>
    checked?.transportUrl === url && reviewed.has(checked) ? checked : loadAddon(url)));
  const addons: Addon[] = [];
  for (const r of results) {
    if (r.status === "fulfilled") addons.push(r.value);
    else if (ready && r.reason instanceof AddonHttpError) ready.failed(r.reason.status);
  }
  ready?.finish(addons.length);
  return addons;
}

// When signed in, add/remove pushes the new installed list UP to the account (the doc.addons web sibling)
// so add-ons added on the web reach the user's other devices. The pusher is INJECTED by account.ts (which
// owns the session + the encrypted write) to avoid a store -> account import cycle; null when signed out.
// The pusher carries an explicit add/remove signal so the account write can maintain the removal
// tombstone (doc.removedAddons) precisely - never inferred by diffing the merged set (which would
// false-tombstone app-installed add-ons the webapp simply doesn't hold locally).
export interface AddonSyncHint { added?: string; removed?: string; descriptor?: Addon }
let addonsSyncPusher: ((hint?: AddonSyncHint) => void) | null = null;
let addonAdmission: (() => (() => boolean)) | null = null;
export function registerAddonsSyncPusher(fn: ((hint?: AddonSyncHint) => void) | null,
  admission: (() => (() => boolean)) | null = null): void {
  addonsSyncPusher = fn;
  addonAdmission = admission;
}

export class AddonEditUnavailable extends Error {}

export function addonEditNotice(): string | null {
  const protection = liveLocks();
  if (protection.protectedSettings && (!protection.available || installedUrls().some(protection.protects)))
    return "Live source edits are locked on this device. The signed-in owner can change this in Live.";
  if (nativeBlockedScope) return "Your add-ons are unavailable. Open Settings and select Sync now to retry.";
  if (!nativeProjection) return null;
  const profile = nativeProfile();
  if (!profile || profile.pending) return "Wait for this profile to sync, or open Settings and select Sync now.";
  if (profile.locked || profile.kids) return "Manage add-ons for this protected profile in the VortX app.";
  return null;
}

/** A shared viewer may still set personal priority and visibility. Only Main edits the shared list. */
export function addonMembershipNotice(): string | null {
  const notice = addonEditNotice();
  if (notice || !nativeProjection) return notice;
  const profile = nativeProfile();
  return profile && !profile.main && nativeProjection.ownerAddons &&
    nativeProjection.addonsByProfile?.[profile.id] === nativeProjection.ownerAddons
    ? "Switch to Main to install, configure or remove shared add-ons." : null;
}

/** Retain the reviewed installation across a queued click, even if its URL is reused. */
export function captureAddonRemoval(): (url: string) => boolean {
  const profile = nativeProfile();
  const scope = nativeProjection?.scope;
  const entries = profile ? nativeProjection?.addonsByProfile[profile.id] : undefined;
  return (url) => {
    if (scope !== nativeProjection?.scope || !installedUrls().includes(url)) return false;
    if (!profile) return !nativeProjection;
    const current = nativeProfile();
    if (!current || current.id !== profile.id || current.binding !== profile.binding) return false;
    const previous = entries?.find(row => row.addon?.transportUrl === url);
    const live = nativeProjection?.addonsByProfile[profile.id]?.find(row => row.addon?.transportUrl === url);
    return previous === live || JSON.stringify(previous) === JSON.stringify(live);
  };
}

function captureAddonEdit(isCurrent: () => boolean): () => void {
  const changed = "Account changed while loading this add-on. Please try again.";
  if (!isCurrent()) throw new AddonEditUnavailable(changed);
  const admitted = addonAdmission?.();
  const scope = nativeProjection?.scope;
  const profile = nativeProfile();
  return () => {
    if (!isCurrent() || (admitted && !admitted())) throw new AddonEditUnavailable(changed);
    const notice = addonMembershipNotice();
    if (notice) throw new AddonEditUnavailable(notice);
    const current = nativeProfile();
    if (scope !== nativeProjection?.scope || profile?.id !== current?.id || profile?.binding !== current?.binding) {
      throw new AddonEditUnavailable(changed);
    }
  };
}

/** Keep a private draft across a temporary recovery block only for the same unrestricted viewer. */
export function addonEditorKey(): string | null {
  const selected = profileStore.savedPosterProfile(nativeProjection?.scope ?? "");
  if (!selected) return null;
  if (!nativeProjection) return selected.id;
  const profile = nativeProfile();
  if (!profile || profile.binding !== selected.binding || profile.pending || profile.locked || profile.kids) return null;
  return nativeProfileKey(STORAGE_KEY, nativeProjection.scope, selected.id, profile.binding);
}

/** Disabled entries are omitted from installedUrls but must never look available for installation. */
export function communityExclusions(): Set<string> {
  const disabled = nativeProfile()?.settings.disabledAddons as string[] | undefined;
  const exclusions = new Set<string>();
  for (const url of [...installedUrls(), ...(disabled ?? [])]) {
    try { exclusions.add(new URL(url).href); } catch { /* Ignore malformed legacy entries. */ }
  }
  return exclusions;
}

/** Add a stream/catalog add-on by transport URL. Validates the manifest before persisting; returns
 *  the resolved Addon so the caller can refresh the UI. Throws if the URL is not a valid add-on. */
export async function addAddon(transportUrl: string, isCurrent: () => boolean = () => true, review?: CommunityReview): Promise<Addon> {
  const assertCurrent = captureAddonEdit(() => isCurrent() &&
    (!review || (!review.signal.aborted && !communityExclusions().has(transportUrl))));
  assertCurrent();
  const addon = await loadAddon(transportUrl.trim(), review); // validates scheme (https-only) + normalizes
  assertCurrent();
  rememberNativeAddonEdit(addon.transportUrl, true);
  const saved = persist([...installedUrls(), addon.transportUrl]);
  if (review) {
    if (!nativeProjection && !saved) throw new Error("Cannot save add-on");
    reviewed.add(addon);
  }
  addonsSyncPusher?.({ added: addon.transportUrl, descriptor: addon });
  return addon;
}

/** Remove an add-on by transport URL (Cinemeta cannot be removed - it backs Home + meta). */
export function removeAddon(transportUrl: string, isCurrent: () => boolean = () => true): boolean {
  if (transportUrl === CINEMETA_URL || !isCurrent()) return false;
  const admitted = addonAdmission?.();
  if (addonMembershipNotice() || (admitted && !admitted()) || !isCurrent()) return false;
  if (nativeProjection) {
    const profile = nativeProfile();
    if (!profile || !installedUrls().includes(transportUrl)) return false;
    const selected = nativeProjection.addonsByProfile[profile.id]?.find(row => row.addon?.transportUrl === transportUrl);
    if (selected?.addon?.flags?.protected === true) return false;
  }
  rememberNativeAddonEdit(transportUrl, false);
  persist(installedUrls().filter((u) => u !== transportUrl));
  addonsSyncPusher?.({ removed: transportUrl }); // push + write the removal tombstone so apps uninstall it
  return true;
}

// --- Library (saved titles) ---------------------------------------------------------------------
// A local watchlist, separate from the apps' account library (the web client has no account sync).
// Slim MetaItems (id/type/name/poster) are enough to render a poster card and link to Detail.
const LIBRARY_KEY = "vortx.web.library.v1";

// Legacy hydration unions several accounts into the same browser keys. Those rows alone
// cannot establish ownership. Keep only this session's positive evidence, never persist it.
const receivedSaves = new Map<string, Set<string>>();
const browserSaves = new Map<string, string>();
export function retirePosterSaves(): void {
  receivedSaves.clear();
  browserSaves.clear();
  homeProgress.clear();
}

function notifyLibraryChanged(): void {
  if (typeof window !== "undefined") window.dispatchEvent?.(new Event("vortx:library-changed"));
}

/** Saved titles, most-recently-added first. */
export function libraryItems(): MetaItem[] {
  const native = nativeLibraryItems();
  const local = browserLibraryItems();
  return [...native, ...local.filter((item) => !native.some((row) => row.id === item.id))];
}

/** An isolated UTF-16 surrogate would throw when the card's route is encoded. */
export function libraryText(value: unknown): value is string {
  return typeof value === "string" && !!value.trim() && !/[\uD800-\uDFFF]/u.test(value);
}

/** Browser cards and legacy sync share the same minimum fields. Omit a broken optional
 *  poster without losing the title. Keep the raw rows separate for edits. */
export function libraryItem(value: unknown): MetaItem | null {
  if (!value || typeof value !== "object" || Array.isArray(value)) return null;
  const { id, type, name, poster } = value as Record<string, unknown>;
  if (!libraryText(id) || !libraryText(type) || !libraryText(name)) return null;
  return libraryText(poster) && /^https?:\/\//i.test(poster) ? { id, type, name, poster } : { id, type, name };
}

type BrowserLibrary = { raw: string | null; rows: unknown[] };

/** Only an absent key is an empty library. Leave an unreadable document untouched. */
function readLibrary(key: string): BrowserLibrary | null {
  try {
    const raw = localStorage.getItem(key);
    const rows: unknown = raw === null ? [] : JSON.parse(raw);
    return Array.isArray(rows) ? { raw, rows } : null;
  } catch {
    return null;
  }
}

function writeLibrary(key: string, current: BrowserLibrary, rows: unknown[]): boolean {
  try {
    // A future field may carry a number that this browser rounded during JSON.parse.
    // Ignore formatting whitespace and equivalent string escapes, but refuse a lossy rewrite.
    const encoded = JSON.stringify(current.rows);
    if (current.raw !== null && current.raw !== encoded) {
      const compact = current.raw.replace(/"(?:[^"\\]|\\.)*"|\s+/g, part =>
        part.startsWith('"') ? JSON.stringify(JSON.parse(part)) : "");
      if (encoded !== compact) return false;
    }
    const next = JSON.stringify(rows);
    if (localStorage.getItem(key) !== current.raw) return false;
    localStorage.setItem(key, next);
    return localStorage.getItem(key) === next;
  } catch {
    return false;
  }
}

/** Resolve once for an entire edit. In particular the owner key cannot be inferred
 *  from a failed active-profile read between admission and persisting the edit. */
function mediaTarget(selected = profileStore.selectedStorageProfile(true)) {
  if (nativeBlockedScope) return null;
  const view = nativeProjection;
  if (!selected || (selected.nativeScope && selected.nativeScope !== view?.scope)) return null;
  const matches = view?.profiles.filter(row => row.id === selected.id);
  const profile = matches?.[0];
  if (view && (matches?.length !== 1 || !profile?.binding || profile.pending || profile.locked ||
      profile.kids || selected.kids || (selected.nativeScope && selected.binding !== profile.binding))) return null;
  const scope = selected.owner ? "" : selected.id;
  const key = (base: string) => view && profile ? nativeProfileKey(base, view.scope, profile.id, profile.binding)
    : scopedBaseKey(base, scope);
  return { id: selected.id, key, profile, scope, binding: profile?.binding, kids: selected.kids };
}

export function hasWatchClockWarning(): boolean {
  const viewer = mediaTarget(profileStore.selectedStorageProfile())?.profile;
  return !!viewer && watchOrderUnresolved(viewer);
}

/** Save remains browser-local; native Watchlist/Library are distinct received channels. */
export function browserLibraryItems(): MetaItem[] {
  return browserLibraryRows(mediaTarget()?.key(LIBRARY_KEY) ?? null);
}
// Browser bookmarks can remember a movie's displayed runtime without adding a
// field to an account projection, progress record or synced Library item.
function browserBookmark(value: unknown): MetaItem | null {
  const item = libraryItem(value);
  if (!item) return null;
  const minutes = movieMinutes(value as MetaItem);
  if (minutes) item.runtime = minutes + " min";
  return item;
}
function browserLibraryRows(key: string | null): MetaItem[] {
  const current = key && readLibrary(key);
  const locks = liveLocks();
  return current ? current.rows.flatMap(row => {
    const item = browserBookmark(row);
    return item && locks.allowsTitle(row) ? [item] : [];
  }) : [];
}

/** Capture one exact profile for a whole Home read. Never look the viewer up again
 *  through a helper that can default to the owner if storage becomes unavailable. */
export function homeProfile(accountId?: string) {
  const view = nativeProjection;
  if (nativeBlockedScope || (view && (!accountId || view.scope !== `account.${accountId.toLowerCase()}`))) return null;
  const selected = profileStore.savedPosterProfile(view?.scope ?? "");
  const target = mediaTarget(selected);
  if (!target || !selected) return null;
  const { key, profile } = target;
  return {
    identity: [accountId ?? null, selected.id, selected.binding ?? null],
    catalogLayout: profile?.catalogLayout,
    saves(): MetaItem[] {
      const slot = key(LIBRARY_KEY);
      const rows = browserLibraryRows(slot);
      if (view && profile) return [...nativeLibraryRows(view, profile.id), ...rows];
      const received = accountId ? receivedSaves.get(slot) : undefined;
      return rows.filter(({ type, id }) => browserSaves.get(JSON.stringify([slot, id])) === type ||
        received?.has(JSON.stringify([type, id])));
    },
    confirmedHistory() {
      try { return openWatchHistory(target.id, target.binding)?.confirmed() ?? null; }
      catch { return null; }
    },
    finishedEpisodes(series: string, ids: string[]) {
      try {
        const archive = openWatchHistory(target.id, target.binding);
        if (!archive) return null;
        const { ids: done, limited } = playedEpisodeIds(target, series, ids, "inventory");
        if (limited) return "limited" as const;
        for (const id of archive.markedEpisodes(series)) done.add(id);
        return done;
      } catch { return null; } // Unreadable finishes cannot mean that all episodes remain.
    },
    libraryTimes() {
      const older: CWEntry[] = [];
      const locks = liveLocks();
      const progress = profile ? foldContinueWatching(rawCW(target, undefined, older, locks), cwIdentity).concat(older)
        .filter(locks.allowsTitle) : this.history();
      return { progress, time: libraryTiming(progress, profile ? nativeWatchHistory(profile) : null) };
    },
    // A retained viewer may resume its own play. This does not make the
    // shared browser history available for recommendations.
    playbackHistory(): CWEntry[] {
      const temporary = heldProgress(target);
      const locks = liveLocks();
      let saved = this.history();
      if (temporary?.current.retainedPlayback) saved = rawCW(target, undefined, undefined, locks);
      else if (!profile && accountId && !awaitingNative?.()) {
        const acknowledged = acknowledgedPlays(key(CW_KEY));
        const confirmed = new Map(saved.map(row => [row.resumeId, progressProof(row)]));
        saved = rawCW(target, undefined, undefined, locks).filter(row =>
          confirmed.get(row.resumeId) === progressProof(row) || acknowledged?.(row));
      }
      const rows = displaySpots(target, temporary, saved);
      return foldContinueWatching(rows, cwIdentity).filter(locks.allowsTitle);
    },
    history(): CWEntry[] {
      if (awaitingNative?.()) return [];
      const known = profile ? undefined : viewerProgress(key(CW_KEY));
      const locks = liveLocks();
      const rows = profile ? rawCW(target, undefined, undefined, locks) : readCWKey(key(CW_KEY), key(CW_TOMBSTONE_KEY))
        .filter(row => known?.get(row.resumeId) === progressProof(row));
      return foldContinueWatching(rows, cwIdentity).filter(locks.allowsTitle);
    },
  };
}

/** Only explicit saves, without merging different media types that share an id. */
export function savedPosterItems(accountId: string | undefined): MetaItem[] {
  return homeProfile(accountId)?.saves() ?? [];
}

/** Whether a title id is currently saved. */
export function inLibrary(id: string): boolean {
  return browserLibraryItems().some((e) => e.id === id);
}

function changeBrowserSave(id: string, addIfMissing?: MetaItem): boolean {
  const target = mediaTarget();
  if (!target) return false;
  const key = target.key(LIBRARY_KEY);
  const current = readLibrary(key);
  if (!current) return false;
  const next = current.rows.filter(row => libraryItem(row)?.id !== id);
  if (next.length === current.rows.length) {
    if (!addIfMissing) return false;
    next.unshift(addIfMissing);
  }
  if (mediaTarget()?.key(LIBRARY_KEY) !== key || !writeLibrary(key, current, next)) return false;
  if (!target.profile && !target.kids) {
    const identity = JSON.stringify([key, id]);
    if (addIfMissing && next.length > current.rows.length) browserSaves.set(identity, addIfMissing.type);
    else browserSaves.delete(identity);
  }
  notifyLibraryChanged();
  return true;
}

/** Add or remove a title; return its actual membership even if storage rejected the edit. */
export function toggleLibrary(item: MetaItem): boolean {
  const valid = browserBookmark(item);
  if (!valid) return false;
  changeBrowserSave(valid.id, valid);
  return inLibrary(valid.id);
}

/** Merge synced add-on transport URLs into the installed list (union, https-only, Cinemeta stays first).
 *  Used by account hydration so a signed-in user's add-ons from their other VortX devices appear here.
 *  Never removes - read-only sync, so it can't clobber the account's own add-on set. */
export function mergeInstalledAddons(urls: string[]): boolean {
  const existing = new Set(installedUrls());
  const added = urls
    .filter((u): u is string => typeof u === "string" && /^https:\/\//i.test(u.trim()))
    .map((u) => u.trim())
    .filter((u) => !existing.has(u));
  if (!added.length) return false;
  persist([...installedUrls(), ...added]); // persist() de-dupes + pins Cinemeta first
  return true;
}

/** Prune tombstoned add-ons from the local installed list (read-down of doc.removedAddons). This is what
 *  makes a removal STICK across a sync: mergeInstalledAddons only ever unions, so an add-on the user
 *  deleted that still lives in another channel (the app's vortx.addons, a Stremio re-import) would be
 *  re-added and reappear as installed. Cinemeta is never pruned (it backs Home + meta). Returns true only
 *  when something was actually removed, so it can gate a re-render. */
export function pruneInstalledAddons(removedUrls: string[]): boolean {
  const remove = new Set(removedUrls.filter((u) => typeof u === "string" && u !== CINEMETA_URL));
  if (!remove.size) return false;
  const current = installedUrls();
  const next = current.filter((u) => !remove.has(u));
  if (next.length === current.length) return false; // nothing tombstoned was actually installed
  persist(next);
  return true;
}

/** Apply a synced add-on ORDER to the local list (read-down): take the synced order as canonical for the
 *  URLs we have installed, then append any local-only URLs in their current order (never drops a local
 *  add-on). Cinemeta stays pinned first so Home + meta always work. Persists + returns true only when the
 *  order actually changes, so it never triggers a redundant re-render. https-only, like mergeInstalledAddons. */
export function applyAddonOrder(orderedUrls: string[]): boolean {
  const cleanOrder = orderedUrls
    .filter((u): u is string => typeof u === "string" && /^https:\/\//i.test(u.trim()))
    .map((u) => u.trim());
  if (!cleanOrder.length) return false;
  const current = installedUrls();
  const currentSet = new Set(current);
  const ordered: string[] = [];
  const seen = new Set<string>([CINEMETA_URL]); // Cinemeta is pinned first below, never in the middle
  for (const u of cleanOrder) {
    if (currentSet.has(u) && !seen.has(u)) { ordered.push(u); seen.add(u); }
  }
  for (const u of current) {
    if (!seen.has(u)) { ordered.push(u); seen.add(u); }
  }
  const next = [CINEMETA_URL, ...ordered];
  if (next.length === current.length && next.every((u, i) => u === current[i])) return false;
  persist(next);
  return true;
}

/** Legacy account hydration always targets the owner, even when an overlay is active. */
export function mergeLibrary(items: unknown): boolean {
  return mergeLibraryForScope("", items);
}

// --- Hidden home rails --------------------------------------------------------------------------
// Catalog rails the user has hidden from Home (competitor-parity home customization; Stremio paywalls
// catalog hide/reorder). Keys are the catalog identity (type:id:addon). Local to this browser.
const HIDDEN_RAILS_KEY = "vortx.web.hiddenRails.v1";

function hiddenRailSet(): Set<string> {
  try {
    const raw = localStorage.getItem(HIDDEN_RAILS_KEY);
    const parsed: unknown = raw ? JSON.parse(raw) : [];
    return new Set(Array.isArray(parsed) ? (parsed as string[]) : []);
  } catch {
    return new Set();
  }
}

/** How many home rails are currently hidden (drives the "Show hidden" affordance in Settings). */
export function hiddenRailCount(): number {
  return hiddenRailSet().size;
}

export function isRailHidden(key: string): boolean {
  return hiddenRailSet().has(key);
}

/** Hide a rail by key (persisted; the Board skips it on its next render). */
export function hideRail(key: string): void {
  const set = hiddenRailSet();
  set.add(key);
  try {
    localStorage.setItem(HIDDEN_RAILS_KEY, JSON.stringify([...set]));
  } catch {
    /* storage disabled/full: best-effort */
  }
}

/** Restore every hidden rail. */
export function clearHiddenRails(): void {
  try {
    localStorage.removeItem(HIDDEN_RAILS_KEY);
  } catch {
    /* best-effort */
  }
}

// --- Continue Watching --------------------------------------------------------------------------
// In-progress titles, recorded by the player as you watch (position + duration). Storage is profile-scoped
// in this browser and the account layer mirrors its live entries. A title past 95% is treated as finished.
const CW_KEY = "vortx.web.cw.v1";
const CW_TOMBSTONE_KEY = "vortx.web.cw.removed.v1";

export interface CWEntry extends MetaItem {
  /** The actual PLAYED id the position belongs to: the episode id for a series, the title id for a movie.
   *  `id` (from MetaItem) stays the title/series id so the rail card links to the title's Detail and a
   *  series collapses to one card. Keying the position by resumeId stops one episode resuming at another's time. */
  resumeId: string;
  position: number;
  duration: number;
  updatedAt: number;
  nativeAccepted?: boolean;
  /** Local Home projection of a real finish, with no progress of its own. */
  upNextAfter?: string;
  /** Opaque release preference for this local successor, never a playable address. */
  upNextSource?: string;
}

export interface CWTombstone {
  keys: string[];
  removedAt: number;
}

function cwIdentity(entry: CWEntry): ContinueWatchingIdentity {
  return {
    id: entry.id,
    type: entry.type,
    aliases: [entry.resumeId],
    freshness: entry.updatedAt,
    hasValidProgress: !!entry.upNextAfter || entry.nativeAccepted === true ||
      Number.isFinite(entry.position) && Number.isFinite(entry.duration) && entry.position > 0 && entry.duration > 0,
  };
}

function readCWTombstones(key: string, strict = false): CWTombstone[] {
  try {
    const parsed: unknown = JSON.parse(localStorage.getItem(key) ?? "[]");
    if (!Array.isArray(parsed)) throw Error("Invalid finish records");
    const markers = (parsed as CWTombstone[]).filter(
      (entry) =>
        entry &&
        Array.isArray(entry.keys) &&
        entry.keys.every((value) => typeof value === "string") &&
        Number.isFinite(entry.removedAt),
    );
    if (strict && markers.length !== parsed.length) throw Error("Incomplete finish records");
    return markers;
  } catch (error) {
    if (strict) throw error;
    return [];
  }
}

export function isEpisodeFinish(marker: CWTombstone): boolean {
  return marker.keys.length > 0 && marker.keys.every(isEpisodeFinishKey);
}

export function isTombstoned(
  entry: Pick<CWEntry, "id" | "type" | "resumeId" | "updatedAt">,
  tombstones: CWTombstone[],
  pendingDismissals = false,
): boolean {
  if (!tombstones.length) return false;
  const identity = { id: entry.id, type: entry.type };
  const keys = continueWatchingIdentityKeys({ ...identity, aliases: [entry.resumeId] });
  for (const key of episodeFinishKeys(identity, entry.resumeId)) keys.add(key);
  const updatedAt = Number.isFinite(entry.updatedAt) ? entry.updatedAt : 0;
  return tombstones.some(
    (marker) => (marker.removedAt >= updatedAt || (pendingDismissals && !isEpisodeFinish(marker))) &&
      marker.keys.some((key) => keys.has(key)),
  );
}

function readCWKey(key: string, tombstoneKey: string): CWEntry[] {
  try {
    const raw = localStorage.getItem(key);
    const parsed: unknown = raw ? JSON.parse(raw) : [];
    if (!Array.isArray(parsed)) return [];
    const tombstones = readCWTombstones(tombstoneKey);
    return (parsed as CWEntry[])
      .filter(
        (entry) =>
          entry &&
          typeof entry.id === "string" &&
          typeof entry.type === "string" &&
          typeof entry.resumeId === "string",
      )
      .filter((entry) => !isTombstoned(entry, tombstones))
      .map(entry => { delete entry.upNextAfter; return entry; })
      .sort((a, b) => {
        const lhs = Number.isFinite(a.updatedAt) ? a.updatedAt : 0;
        const rhs = Number.isFinite(b.updatedAt) ? b.updatedAt : 0;
        return rhs - lhs;
      });
  } catch {
    return [];
  }
}

// Legacy progress from multiple viewers may share a browser key. Only confirmed
// plays and accepted sync entries in this session may explain recommendations.
const homeProgress = new Map<string, { viewer: string; proofs: Map<string, string> }>();
function progressProof(row: CWEntry): string {
  // A tied timestamp can leave a different viewer’s title or position on disk.
  return canonicalJSONHashSync(JSON.stringify([row.type, row.id, row.updatedAt, row.name, row.position, row.duration]), "history-row-v1");
}

function progressViewer(key: string) {
  const { session, mode, revision } = sessionOwner();
  if (mode === "blocked" || profileStore.hasNativeProfiles() || !canDisplaySavedPosters(revision)) return null;
  if (!session) {
    const selected = profileStore.selectedStorageProfile();
    return selected && !selected.kids && key === scopedBaseKey(CW_KEY, selected.owner ? "" : selected.id)
      ? JSON.stringify([revision, selected.id]) : null;
  }
  // Incoming progress may be for an inactive overlay. The base key belongs to
  // the admitted main, whose account identity can change under one local ID.
  const id = key === CW_KEY ? profileStore.profiles()[0]?.id : key.slice(CW_KEY.length + 1);
  const slot = id ? profileStore.ownProgressSlot(id) : null;
  return slot == null ? null : JSON.stringify([revision, session.account.id, id, slot]);
}

function viewerProgress(key: string) {
  const known = homeProgress.get(key);
  return known && known.viewer === progressViewer(key) ? known.proofs : undefined;
}

function rememberHomeProgress(key: string, rows: CWEntry[]): void {
  const viewer = progressViewer(key);
  if (!viewer) return;
  const previous = homeProgress.get(key);
  const proofs = previous?.viewer === viewer ? previous.proofs : new Map<string, string>();
  for (const row of rows.slice(0, 40)) {
    proofs.delete(row.resumeId);
    proofs.set(row.resumeId, progressProof(row));
    if (proofs.size > 40) proofs.delete(proofs.keys().next().value!);
  }
  homeProgress.set(key, { viewer, proofs });
  if (sessionOwner().session) acknowledgedPlays(key, rows);
}

// A shared browser row alone cannot start an account's Home card on reload.
// Remember only fingerprints of admitted rows, outside the history and sync stores.
function acknowledgedPlays(key: string, accepted?: CWEntry[]) {
  try {
    if (mediaTarget()?.key(CW_KEY) !== key || awaitingNative?.()) return;
    const viewer = progressOwner(key, accepted ? "update" : "read");
    if (!viewer || viewer.playbackOnly) return;
    const name = "vortx.web.continue-ack.v1." + viewer.owner;
    const raw = localStorage.getItem(name);
    const pairs: [string, string][] = raw && raw.length <= 6000 ? JSON.parse(raw) : [];
    if (!Array.isArray(pairs) || pairs.length > 40 || pairs.some(pair => !Array.isArray(pair) ||
        pair.length !== 2 || pair.some(v => typeof v !== "string" || !/^[0-9a-f]{64}$/.test(v)))) return;
    const known = new Map(pairs);
    const id = (row: CWEntry) => canonicalJSONHashSync(row.resumeId, "acknowledged-play-v1");
    if (!accepted) {
      // Older installations may have a file digest for this exact position.
      const files = sourceMemory(key);
      return (row: CWEntry) => known.get(id(row)) === progressProof(row) || !!files?.read(row);
    }
    for (const row of accepted.slice(0, 40)) {
      const stamp = id(row);
      known.delete(stamp);
      known.set(stamp, progressProof(row));
    }
    if (canDisplaySavedPosters(viewer.revision) && localStorage.getItem(name) === raw)
      localStorage.setItem(name, JSON.stringify([...known].slice(-40)));
  } catch { /* Without the receipt the card still opens Details. */ }
}

/** Files have a separate, device-only collection. Nothing in a file becomes a playback,
 *  progress, Library, Watchlist or account edit. Received account history is read-only. */
export function openWatchHistory(id: string, binding?: string, mounted: () => boolean = () => true) {
  function viewer(account?: string) {
    const selected = sourcePreferenceProfile(account);
    if (!selected || !nativeProjection) return selected;
    const profile = nativeProjection.profiles.find(row => row.id === selected.id);
    return profile && nativeWatchHistory(profile) ? selected : null;
  }
  return historyArchive(id, binding, viewer, (completedOnly) => {
    const target = mediaTarget(profileStore.selectedStorageProfile());
    if (!target || target.id !== id || target.binding !== binding || target.kids) return null;
    const { profile, key } = target;
    const native = profile ? nativeWatchHistory(profile) : null;
    if (profile && !native) return null;
    // Continue Watching is partial progress. Avoid scanning it for a film rail.
    if (completedOnly) return native ?? { entries: [], skipped: 0, retired: new Map<string, number>() };
    const entries = [...(native?.entries ?? [])];
    const known = profile ? undefined : viewerProgress(key(CW_KEY));
    for (const row of rawCW(target)) {
      // Shared historical browser keys have no owner evidence after reload.
      if (row.nativeAccepted || (!profile && known?.get(row.resumeId) !== progressProof(row))) continue;
      entries.push({ type: row.type, metaId: row.id, videoId: row.resumeId, title: row.name || row.id,
        at: Math.floor(row.updatedAt / 1000), watched: false, offsetMs: Math.round(row.position * 1000),
        durationMs: Math.round(row.duration * 1000), timesWatched: 0 });
    }
    return { entries, skipped: native?.skipped ?? 0, retired: native?.retired ?? new Map<string, number>(),
      canonical: native?.canonical, retiredEpisodeParents: native?.retiredEpisodeParents };
  }, mounted, () => profileStore.movieCountSlot(id));
}

/** Reuse the history viewer gate without parsing or promoting imported files. */
export function completedMovieIds(): ReadonlySet<string> | null {
  try {
    const target = mediaTarget(profileStore.selectedStorageProfile());
    if (!target || target.kids) return null;
    return openWatchHistory(target.id, target.binding)?.watchedMovies() ?? null;
  } catch { return null; }
}

function syncedRemovals(view: NativeSyncProjection, id: string): CWTombstone[] {
  return (view.watchRemovalsByProfile[id] ?? []).map((row) => {
    const played = canonicalPlaybackIdentity(row.resumeId, row.type);
    const episode = played && !continueWatchingIdentityKeys({ id: row.id, type: row.type }).has(played)
      ? episodeFinishKeys(row, row.resumeId) : new Set<string>();
    const keys = episode.size ? episode : continueWatchingIdentityKeys({ ...row, aliases: [row.resumeId, ...row.aliases] });
    return { keys: [...keys], removedAt: row.removedAt };
  });
}

/** Every stored progress entry (one per played id), most-recently-watched first. */
function rawCW(target = mediaTarget(), promotedFrom?: Map<CWEntry, string>, libraryMovies?: CWEntry[], locks?: LiveLocks): CWEntry[] {
  if (nativeBlockedScope || !target) return [];
  const { profile, key: keyFor } = target;
  if (profile) {
    if (profile.pending || profile.locked || profile.kids) return [];
    const view = nativeProjection!;
    const localTombstones = readCWTombstones(keyFor(CW_TOMBSTONE_KEY));
    const scope = profile.main ? "" : profile.id;
    const pending = nativePending().progress[scope];
    const pendingRemovals = pending?.tombstones ?? [];
    const finishes = [...localTombstones, ...pendingRemovals].filter(isEpisodeFinish);
    const fromNative = (row: NativeMediaItem): CWEntry => ({
      id: row.id, type: row.type!, name: row.name, poster: row.poster, resumeId: row.resumeId || row.id,
      position: (row.t ?? 0) / 1000, duration: (row.d ?? 0) / 1000, updatedAt: (row.updatedAt ?? 0) * 1000, nativeAccepted: true,
    });
    const remote: CWEntry[] = [];
    for (const row of view.continueByProfile[profile.id] ?? []) {
      if (typeof row.type !== "string" || (locks && !locks.allowsTitle(row))) continue;
      const winner = fromNative(row);
      if (!isTombstoned(winner, finishes)) {
        remote.push(winner);
        continue;
      }
      for (const alternate of view.episodeAlternatesByProfile?.[profile.id]?.[row.id] ?? []) {
        if (alternate.type !== row.type || (locks && !locks.allowsTitle(alternate))) continue;
        // An opaque video ID is unique only within its original title. Check that
        // provider's marks before promoting the episode to the visible title.
        const original = fromNative(alternate);
        if (original.id !== row.id && (isTombstoned(original, localTombstones) ||
            isTombstoned(original, pendingRemovals, true))) continue;
        const next = { ...original, id: row.id };
        if (isTombstoned(next, finishes)) continue;
        if (original.id !== next.id) promotedFrom?.set(next, original.id);
        remote.push(next);
        break;
      }
    }
    const queued: CWEntry[] = (pending?.entries ?? []).map((row) => ({ id: row.id, type: row.type, name: row.name || row.id,
      poster: row.poster, resumeId: row.v, position: row.t, duration: row.d, updatedAt: row.lastWatched }));
    const byKey = new Map<string, CWEntry>();
    // Older writes copied the entire rail into local storage. A native-only row is
    // authoritative only while it still appears in the current account projection.
    const local = readCWKey(keyFor(CW_KEY), keyFor(CW_TOMBSTONE_KEY)).filter(row => !row.nativeAccepted);
    // Only browser positions need the native removal history. Synced entries already applied it.
    const tombstones = local.length ? [...localTombstones, ...syncedRemovals(view, profile.id)] : [];
    // Only a Library read includes movies beyond the Home cap. Run them through
    // the same dismissal, queued-edit and fresh local position checks as the rail.
    const older = libraryMovies ? nativeLibraryMovieTail(profile).filter(row => !locks || locks.allowsTitle(row)).map(fromNative) : [];
    for (const row of [...remote, ...older, ...local, ...queued]) {
      const key = canonicalPlaybackIdentity(row.resumeId, row.type) ?? row.resumeId;
      const dirty = queued.includes(row);
      // A pending title dismissal owns the overlay until acknowledged. A finish yields to a newer rewatch.
      const pendingRemoval = isTombstoned(row, pendingRemovals, !dirty);
      // Native visibility has already applied the exact causal tie rules in the adapter. Only
      // explicit browser removals may overlay it; synthesized native removals filter local rows.
      if (pendingRemoval || (!dirty && isTombstoned(row, row.nativeAccepted ? localTombstones : tombstones))) continue;
      const previous = byKey.get(key);
      if (!previous || row.updatedAt > previous.updatedAt || dirty) {
        // A live browser position can supersede the native offset for that exact episode.
        // Keep its source only during this read, never from local or journal metadata.
        if (promotedFrom && previous && previous.id === row.id && previous.type === row.type && previous.resumeId === row.resumeId) {
          const source = promotedFrom.get(previous);
          if (source) promotedFrom.set(row, source);
        }
        byKey.set(key, row);
      }
    }
    // These exact movie winners need neither episode folding nor another sort.
    if (libraryMovies) for (const row of older) {
      const key = canonicalPlaybackIdentity(row.resumeId, row.type) ?? row.resumeId;
      if (byKey.get(key) !== row) continue;
      libraryMovies.push(row);
      byKey.delete(key);
    }
    return [...byKey.values()].sort((a, b) => b.updatedAt - a.updatedAt);
  }
  if (awaitingNative?.() || target.kids && sessionOwner().session) return [];
  return readCWKey(keyFor(CW_KEY), keyFor(CW_TOMBSTONE_KEY));
}

// Up next is a local suggestion, never a zero-second watch. Keep it apart from
// the synced progress rows and require the exact finish that published it.
type ProgressTarget = NonNullable<ReturnType<typeof mediaTarget>>;
function nextCards(target: ProgressTarget, current: CWEntry[], update?: { id: string; next?: CWEntry }): CWEntry[] {
  try {
    if (target.kids || hasWatchClockWarning()) return [];
    const viewer = progressOwner(target.key(CW_KEY));
    if (!viewer) return [];
    const name = "vortx.web.continue-next.v1." + viewer.owner;
    const raw = localStorage.getItem(name);
    if (!raw && !update?.next) return [];
    const rows: CWEntry[] = raw && raw.length < 256 * 1024 ? JSON.parse(raw) : [];
    if (!Array.isArray(rows)) return [];
    const listed = readCWTombstones(target.key(CW_TOMBSTONE_KEY));
    const markers = target.profile ? [...listed, ...syncedRemovals(nativeProjection!, target.id)] : listed;
    const removed = target.profile ? nativePending().progress[target.scope]?.tombstones ?? [] : [];
    const cards = rows.slice(0, 40).filter(row => {
      if (!row || row.id === update?.id || row.type !== "series" || row.nativeAccepted ||
          typeof row.name !== "string" || (row.poster != null && typeof row.poster !== "string") ||
          !row.upNextAfter || !episodeAddress(row.id, row.upNextAfter) || !episodeAddress(row.id, row.resumeId) ||
          row.resumeId === row.upNextAfter || row.position !== 0 || row.duration !== 0 ||
          !Number.isSafeInteger(row.updatedAt) || isTombstoned(row, markers) || isTombstoned(row, removed, true)) return false;
      const finished = episodeFinishKeys(row, row.upNextAfter);
      return listed.some(marker => marker.removedAt === row.updatedAt && marker.keys.some(key => finished.has(key))) &&
        !current.some(real => real.type === "series" && real.id === row.id &&
          (real.resumeId === row.resumeId || real.updatedAt >= row.updatedAt));
    });
    if (update && localStorage.getItem(name) === raw && canDisplaySavedPosters(viewer.revision)) {
      if (update.next) cards.unshift(update.next);
      if (cards.length) localStorage.setItem(name, JSON.stringify(cards.slice(0, 40)));
      else localStorage.removeItem(name);
    }
    return cards;
  } catch { return []; }
}

// Temporary playback (including before account confirmation) has no durable
// settings slot. Keep these rows and any unconfirmed choices in memory.
type HeldProgress = {
  id: string; current: ViewerAdmission; rows: { row: CWEntry; file?: string; sought?: boolean }[];
  awaitingProjection?: boolean;
  starting?: CWEntry;
  savedKey?: string | null;
  hidden?: Map<string, number>;
};
let held: HeldProgress | undefined;
function heldProgress(target = mediaTarget()): HeldProgress | undefined {
  if (!target || !sessionOwner().session) return;
  // A pending native viewer has a provisional browser id. Only the grant
  // that checked the saved account, selected id and binding can bridge it.
  if (target.profile) {
    if (!held?.awaitingProjection || !held.current.confirmed?.() || nativeProfile() !== target.profile) return;
    if (!held.rows.length) return held.hidden?.size ? held : undefined;
    const markers = [...readCWTombstones(target.key(CW_TOMBSTONE_KEY)), ...syncedRemovals(nativeProjection!, target.id)];
    const pending = nativePending().progress[target.scope]?.tombstones ?? [];
    held.rows = held.rows.filter(({ row }) => !isTombstoned(row, markers) && !isTombstoned(row, pending, true));
    if (!held.rows.length && !held.hidden?.size) held = undefined;
    return held;
  }
  if (held && !held.current()) held = undefined;
  if (held?.id === target.id) return held;
  // A saved native selection has no binding in the generic browser store.
  // Until projection, keep its play local and isolated from the base owner.
  if (awaitingNative?.()) {
    const current = progressAdmission?.(true);
    if (current?.()) return held = { id: target.id, current, rows: [], awaitingProjection:true };
    return;
  }
  // A child can resume an opened title but has no Home or journal grant.
  if (target.kids) {
    const current = progressAdmission?.(true).childPlayback;
    if (current?.()) return held = { id: target.id, current, rows: [] };
    return;
  }
  if (!profileStore.profiles().some(row => row.id === target.id && row.recommendationSlot === "retired")) return;
  const admitted = progressAdmission?.(true);
  // An old Home read or a revoked grant cannot fall back to the shared key.
  if (admitted && (mediaTarget()?.id !== target.id || !admitted() &&
      (profileStore.retainedPlaybackRevision(target.id) !== undefined || canRecordProgress?.(target.id) === false))) {
    return { id: target.id, current: () => false, rows: [] };
  }
  const current = admitted?.retainedPlayback;
  if (current?.()) return held = { id: target.id, current, rows: [] };
}

const playedKey = (row: Pick<CWEntry, "type" | "resumeId">) =>
  canonicalPlaybackIdentity(row.resumeId, row.type) ?? JSON.stringify([row.type, row.resumeId]);

// Before the first account reply, only the saved, unrestricted viewer's
// exact local playback key can supply a spot. Never use the shared browser
// key or pass these rows to history, recommendations or the sync journal.
function savedPlaybackRows(temporary: HeldProgress): CWEntry[] {
  try {
    if (!temporary.current.confirmed || temporary.current.childPlayback || temporary.current.retainedPlayback ||
        nativeProjection || nativeBlockedScope || !temporary.current()) return [];
    const { session, revision, mode } = sessionOwner();
    if (!session || mode !== "persisted" || !canDisplaySavedPosters(revision)) return [];
    if (temporary.savedKey === undefined) {
      const scope = "account." + session.account.id.toLowerCase();
      const saved = profileStore.savedNativePlayback(scope);
      if (!saved) return [];
      const prefix = CW_KEY + "." + encodeURIComponent(scope) + ".";
      temporary.savedKey = null;
      for (let i = 0; i < localStorage.length; i++) {
        const key = localStorage.key(i);
        if (!key?.startsWith(prefix)) continue;
        const end = key.indexOf(".", prefix.length);
        if (end <= prefix.length) continue;
        const id = key.slice(prefix.length, end);
        if (saved.id && saved.id !== id) continue;
        const binding = decodeURIComponent(key.slice(end + 1));
        if (!binding || key !== nativeProfileKey(CW_KEY, scope, id, binding) ||
            profileStore.nativePlaybackIdentity(scope, id, binding) !== saved.identity) continue;
        temporary.savedKey = key;
        break;
      }
    }
    const key = temporary.savedKey;
    if (!key || !temporary.current()) return [];
    return readCWKey(key, CW_TOMBSTONE_KEY + key.slice(CW_KEY.length)).filter(row =>
      !row.nativeAccepted && (row.type === "movie" ? row.resumeId === row.id : row.type === "series") &&
      Number.isFinite(row.updatedAt) && Number.isFinite(row.duration) && Number.isFinite(row.position) &&
      row.position > 0 && row.position < row.duration * 0.95);
  } catch { return []; }
}

// Only the playback UI reads these unconfirmed positions. Account sync, history
// and recommendations continue to use rawCW. A later admitted play supersedes
// the browser copy. No provisional tick may publish a progress edit on its own.
const waitingSources = new WeakMap<CWEntry, string>();
type WaitingSpot = HeldProgress["rows"][number] & { next?: string };
function waitingSpots(target: ProgressTarget, edit?: {
  remove: (row: CWEntry) => boolean; put?: WaitingSpot;
}): WaitingSpot[] {
  try {
    const { session, mode, revision } = sessionOwner();
    if (!session || mode !== "persisted" || session.dataKey?.length !== 32 || !canDisplaySavedPosters(revision) ||
        target.kids || nativeBlockedScope) return [];
    const selected = profileStore.selectedStorageProfile(false, "playback");
    if (!selected || selected.id !== target.id || selected.kids || selected.binding !== target.binding) return [];
    const scope = "account." + session.account.id.toLowerCase();
    let viewer: unknown;
    if (target.profile && target.binding && selected.nativeScope === scope) {
      const saved = profileStore.savedNativePlayback(scope);
      if (!saved || (saved.id ? saved.id !== target.id : !selected.owner) ||
          saved.identity !== profileStore.nativePlaybackIdentity(scope, target.id, target.binding)) return [];
      viewer = [saved.id, saved.identity];
    } else if (awaitingNative?.()) {
      const pending = heldProgress(target);
      if (!pending?.awaitingProjection || !pending.current() || pending.current.retainedPlayback || pending.current.childPlayback) return [];
      const saved = profileStore.savedNativePlayback(scope);
      if (!saved) return [];
      viewer = [saved.id, saved.identity];
    } else {
      const roster = profileStore.profiles(), row = roster.find(entry => entry.id === target.id);
      if (selected.nativeScope || !row || row.playbackOnly || row.recommendationSlot === "retired" ||
          roster[0]?.badgeAccount !== canonicalJSONHashSync(session.account.id, "badge-account-v1")) return [];
      viewer = [row.id, selected.owner, row.recommendationSlot ?? null, row.playbackMain ?? null];
    }
    const key = "vortx.web.waiting-progress.v1." + canonicalJSONHashSync(
      [session.account.id, Array.from(session.dataKey), viewer], "waiting-playback-v1");
    const raw = localStorage.getItem(key);
    if (!raw && !edit?.put) return [];
    const rows: WaitingSpot[] = [];
    if (raw && raw.length <= 256 * 1024) {
      const decoded = JSON.parse(raw);
      if (!Array.isArray(decoded) || decoded.length > 40) return [];
      const markers = target.profile
        ? [...readCWTombstones(target.key(CW_TOMBSTONE_KEY)), ...syncedRemovals(nativeProjection!, target.id)]
        : readCWTombstones(target.key(CW_TOMBSTONE_KEY));
      const removals = target.profile ? nativePending().progress[target.scope]?.tombstones ?? [] : [];
      for (const spot of decoded) {
        if (!spot?.row) continue;
        const { id, type, name, resumeId, position, duration, updatedAt } = spot.row;
        const finished = type === "series" && episodeAddress(id, resumeId) && position === duration && duration > 0;
        if (!id || typeof id !== "string" || typeof name !== "string" || !resumeId || typeof resumeId !== "string" ||
            !(type === "series" || (type === "movie" && resumeId === id)) || !Number.isFinite(updatedAt) ||
            !Number.isFinite(position) || !Number.isFinite(duration) || position < 0 || (!finished && position >= duration * 0.95)) continue;
        const row = { id, type, name, resumeId, position, duration, updatedAt };
        if (isTombstoned(row, markers) || isTombstoned(row, removals, true)) continue;
        if (edit?.remove(row)) {
          // A second exit signal can carry an older decoder sample.
          const put = edit.put?.row;
          if (!finished && put && put.position < put.duration &&
              (updatedAt > put.updatedAt || position > put.position)) return [];
          continue;
        }
        const file = typeof spot.file === "string" && sourceChoice.test(spot.file) ? spot.file : undefined;
        if (file) waitingSources.set(row, file);
        const next = finished && spot.next !== resumeId && episodeAddress(id, spot.next) ? spot.next : undefined;
        const card = next && { ...row, resumeId: next };
        rows.push({ row, file, sought: spot.sought === true,
          next: card && !edit?.remove(card) && !isTombstoned(card, markers) && !isTombstoned(card, removals, true) ? next : undefined });
      }
    }
    if (edit && canDisplaySavedPosters(revision) && localStorage.getItem(key) === raw) {
      if (edit.put) {
        const { row: { poster, ...row }, file, sought, next } = edit.put;
        rows.unshift({ row, file, sought, next });
      }
      const next = JSON.stringify(rows.slice(0, 40));
      if (!rows.length) localStorage.removeItem(key);
      else if (next.length <= 256 * 1024 && next !== raw) localStorage.setItem(key, next);
    }
    return rows;
  } catch { return []; }
}

function displaySpots(target: ProgressTarget | null, temporary: HeldProgress | undefined, saved: CWEntry[]) {
  if (!target || (temporary && !temporary.current())) return [];
  if (temporary?.awaitingProjection && awaitingNative?.()) saved = savedPlaybackRows(temporary);
  const waiting = waitingSpots(target);
  if (waiting.length) {
    // A local finish only changes playback UI. It cannot remove another
    // device's later rewatch or create a zero-second watch in account sync.
    const active = waiting.filter(({ row }) => row.position < row.duration);
    for (const { row, next, file } of waiting) {
      if (row.position !== row.duration) continue;
      saved = saved.filter(other => playedKey(other) !== playedKey(row) || other.updatedAt > row.updatedAt);
      if (!next || hasWatchClockWarning() || waiting.some(other => other.row.resumeId === next) ||
          saved.some(other => other.id === row.id && other.type === row.type && other.updatedAt > row.updatedAt)) continue;
      active.push({ row: { ...row, resumeId: next, position: 0, duration: 0,
        upNextAfter: row.resumeId, upNextSource: file } });
    }
    saved = mergeSpots(active, saved, true);
  }
  return temporary ? withLocalProgress(temporary, saved) : saved;
}

// Keep all resume points. Only the final rail folds episodes into one card per
// series. An unconfirmed finish can hide a spot here but cannot write a tombstone.
function withLocalProgress(temporary: HeldProgress, saved: CWEntry[]): CWEntry[] {
  if (!temporary.current()) return [];
  const usable = saved.filter(row => {
    const hidden = temporary.hidden?.get(playedKey(row));
    return hidden === undefined || temporary.awaitingProjection && row.updatedAt > hidden;
  });
  return mergeSpots(temporary.rows, usable, temporary.awaitingProjection);
}

function mergeSpots(rows: HeldProgress["rows"], usable: CWEntry[], awaitingProjection = false) {
  const spots = new Set(usable.filter(row => row.position > 0).map(playedKey));
  // A provisional clock started without the account's position. Only a
  // deliberate seek can move that exact title backwards on confirmation.
  const local = rows.filter(({ row, sought }) =>
    (!row.upNextAfter || !spots.has(playedKey(row))) && (!awaitingProjection ||
      !usable.some(other => playedKey(other) === playedKey(row) && (other.updatedAt > row.updatedAt ||
        (other.updatedAt === row.updatedAt && (other.id !== row.id || other.resumeId !== row.resumeId ||
          other.type !== row.type || !sought && other.position >= row.position)) ||
        (!sought && other.id === row.id && other.type === row.type && other.resumeId === row.resumeId &&
          other.position > row.position))))).map(({ row }) => row);
  const seen = new Set(local.map(playedKey));
  return [...local, ...usable.filter(row => !seen.has(playedKey(row)))].sort((a, b) => b.updatedAt - a.updatedAt);
}

// A Kids title can use its exact saved episode or film. The shared owner,
// alias matching, Home, recommendation history and uploads stay out.
function episodeProgress(target = mediaTarget(), requested?: (row: CWEntry) => boolean) {
  const temporary = heldProgress(target);
  if (target?.kids && sessionOwner().session) {
    if (!requested || !temporary?.current.childPlayback?.() || temporary.awaitingProjection) return [];
    const keys = progressKeys(target.scope, true);
    if (!keys) return [];
    const own = readCWKey(keys.key, keys.tombstoneKey).filter(row =>
      !row.nativeAccepted && Number.isFinite(row.updatedAt) && Number.isFinite(row.duration) &&
      Number.isFinite(row.position) && row.position >= 0 && row.position < row.duration * 0.95);
    const locks = liveLocks();
    return withLocalProgress(temporary, own).filter(row => childTitle(row) && requested(row) && locks.allowsTitle(row));
  }
  return displaySpots(target, temporary, rawCW(target));
}

function visibleProgress(target: ProgressTarget, rows: CWEntry[]) {
  const temporary = heldProgress(target);
  const visible = displaySpots(target, temporary, rows);
  // An unfinished play held before sync belongs only to that title.
  // After confirmation it cannot hide other series' verified successors.
  if (temporary && !target.profile && !(temporary.awaitingProjection && temporary.current.confirmed?.())) return visible;
  const next = nextCards(target, visible);
  return next.length ? [...visible, ...next].sort((a, b) => b.updatedAt - a.updatedAt) : visible;
}

/** In-progress titles for the rail, most-recent first, collapsed to ONE card per title (a series with
 *  several watched episodes shows once and links to its Detail). */
export function continueWatching(): CWEntry[] {
  const locks = liveLocks();
  const target = mediaTarget();
  if (!target || (target.kids && sessionOwner().session)) return [];
  const rows = rawCW(target, undefined, undefined, locks);
  return foldContinueWatching(visibleProgress(target, rows), cwIdentity).filter(locks.allowsTitle);
}

/** The saved resume position (seconds) for a PLAYED id (episode id for a series), or 0 if none. */
export function cwPosition(resumeId: string): number {
  return (
    episodeProgress(mediaTarget(), row => row.resumeId === resumeId).find((entry) => playedKey(entry) === playedKey({ resumeId, type: entry.type }))
      ?.position ?? 0
  );
}

/** Index this viewer's newest positions once. Provider aliases can depend on the stored media type. */
export function cwProgressForEpisodes(resumeIds: readonly string[]): number[] {
  const target = mediaTarget();
  if (target?.kids && sessionOwner().session) {
    const rows = episodeProgress(target, row => row.type === "series" && resumeIds.includes(row.resumeId));
    return resumeIds.map(id => {
      const entry = rows.find(row => row.resumeId === id);
      return entry && entry.duration > 0 ? Math.min(1, entry.position / entry.duration) : 0;
    });
  }
  const entries = episodeProgress(target);
  const types = new Set<string>();
  const newest = new Map<string, number>();
  entries.forEach((entry, index) => {
    const key = canonicalPlaybackIdentity(entry.resumeId, entry.type);
    if (!key || newest.has(key)) return;
    types.add(entry.type);
    newest.set(key, index);
  });
  return resumeIds.map((id) => {
    let index = entries.length;
    for (const type of types) {
      const key = canonicalPlaybackIdentity(id, type);
      if (key) index = Math.min(index, newest.get(key) ?? index);
    }
    const e = entries[index];
    return e && e.duration > 0 ? Math.min(1, e.position / e.duration) : 0;
  });
}

/** A bulk edit never overrides a resume, including a zero-duration one or an
 *  older browser position which lacks the proof required for a history export. */
export function unplayedEpisodes(seriesId: string, ids: readonly string[]): string[] {
  const target = mediaTarget(profileStore.selectedStorageProfile());
  if (!target || target.kids || (target.profile && watchOrderUnresolved(target.profile))) return [];
  // Browsing may recover from a failed read by showing an empty rail. An edit
  // cannot take that as evidence that there is no existing viewer decision.
  const local: CWEntry[] = JSON.parse(localStorage.getItem(target.key(CW_KEY)) ?? "[]");
  if (!Array.isArray(local) || local.some(row => typeof row?.resumeId !== "string" || typeof row.type !== "string")) {
    throw Error("Unreadable progress");
  }
  const rows = target.profile ? [...local, ...rawCW(target)] : local;
  const decisions = new Set(rows.map(row => canonicalPlaybackIdentity(row.resumeId, row.type)));
  if (decisions.has(canonicalPlaybackIdentity(seriesId, "series"))) return [];
  const finished = playedEpisodeIds(target, seriesId, ids, true).ids;
  return ids.filter(id => !finished.has(id) && !decisions.has(canonicalPlaybackIdentity(id, "series")));
}

/** Only this viewer's exact finishes and explicit local decisions lift the spoiler cover. */
export function completedEpisodeIds(seriesId: string, resumeIds: readonly string[],
  acceptMark?: (id: string) => boolean, manual?: Set<string>): Set<string> {
  manual?.clear();
  const target = mediaTarget();
  if (!target || target.kids || !seriesId) return new Set();
  const result = playedEpisodeIds(target, seriesId, resumeIds).ids;
  for (const { row } of waitingSpots(target)) {
    if (row.id === seriesId && row.position === row.duration && resumeIds.includes(row.resumeId)) result.add(row.resumeId);
  }
  // A mark is for display. Preserve the actual playback evidence used by Series Mixes.
  if (!acceptMark) return result;
  try {
    const marks = openWatchHistory(target.id, target.binding)?.markedEpisodes(seriesId);
    if (marks?.size) for (const id of resumeIds) if (marks.has(id) && acceptMark(id)) {
      result.add(id);
      manual?.add(id);
    }
  } catch { /* An unavailable optional archive cannot establish a manual mark. */ }
  return result;
}

const episodeFinishLimit = 100;

function playedEpisodeIds(target: NonNullable<ReturnType<typeof mediaTarget>>, seriesId: string,
  resumeIds: readonly string[], strict: boolean | "inventory" = false) {
  const result = new Set<string>();
  const markers = readCWTombstones(target.key(CW_TOMBSTONE_KEY), !!strict).filter(isEpisodeFinish);
  // The log is bounded across all titles. Once full, absence can mean eviction.
  // A pending copy of a local finish must not count toward the limit twice.
  let limited = markers.length >= episodeFinishLimit;
  if (target.profile) {
    const scope = target.profile.main ? "" : target.profile.id;
    const pending = (nativePending().progress[scope]?.tombstones ?? []).filter(isEpisodeFinish);
    limited ||= pending.length >= episodeFinishLimit;
    markers.push(...pending);
  }
  const finished = new Set(markers.flatMap(marker => marker.keys));
  if (finished.size) {
    const title = { id: seriesId, type: "series" };
    const missing = strict === "inventory" ? new Set([...finished].filter(key => episodeFinishForSeries(key, seriesId))) : null;
    for (const id of resumeIds) {
      for (const key of episodeFinishKeys(title, id)) if (finished.has(key)) {
        result.add(id);
        missing?.delete(key);
      }
    }
    if (missing?.size) throw Error("Incomplete episode listing");
  }
  return { ids: result, limited };
}

/** The PLAYED id to resume for a title (e.g. the last-watched episode id of a series), or null if the
 *  title has no in-progress entry. Drives the series "Resume S#E#" hero action. */
export function cwResumeId(titleId: string): string | null {
  const target = mediaTarget();
  if (target?.kids && sessionOwner().session) {
    return episodeProgress(target, row => row.id === titleId)[0]?.resumeId ?? null;
  }
  return (
    continueWatching().find((entry) =>
      identityKeysIntersect(
        continueWatchingIdentityKeys(cwIdentity(entry)),
        continueWatchingIdentityKeys({ id: titleId, type: entry.type }),
      ),
    )?.resumeId ?? null
  );
}

// Write-up trigger: fires after any local CW change so the account can push the active profile's web
// watch-progress up to the bilateral doc.webProgress field (debounced in account.ts), making what you
// watch on the web reach your apps and other browsers. No-op signed out.
export interface ProgressSyncHint { entry?: CWEntry; removal?: CWTombstone; scope: string; binding?: string }
let cwSyncPusher: ((hint?: ProgressSyncHint) => void) | null = null;
type ViewerAdmission = (() => boolean) & { confirmed?: () => boolean; refreshed?: () => boolean; retainedPlayback?: () => boolean; childPlayback?: () => boolean };
let progressAdmission: ((mounted: boolean) => ViewerAdmission) | null = null;
/** An opted-in movie play keeps the exact viewer and consent from before playback.
 *  Import, clear, off/on and viewer changes cannot confer credit at the end. */
export function captureProgressAdmission(item?: { id: string; type: string; resumeId?: string }, mounted = false):
  ViewerAdmission & { movieEnd?: () => void; confirmedPosition?: () => number | undefined } {
  const admitted: ViewerAdmission = progressAdmission?.(mounted) ?? (() => true);
  if (mounted && item && admitted.confirmed && admitted()) {
    const { id, type, resumeId = id } = item;
    const exact = (row: CWEntry) => row.id === id && row.type === type && row.resumeId === resumeId;
    const native = awaitingNative?.();
    const local = native ? null : mediaTarget();
    // A returning browser can start with a local spot even when another
    // device is further on. Keep ticks local until the first answer.
    if (local && !local.profile && !local.kids) {
      const temporary = heldProgress(local);
      if (!temporary || temporary.current()) {
        held = { ...(temporary ?? { id: local.id, rows: [] }), current: admitted, awaitingProjection: true };
      }
    }
    if (native || (held?.current === admitted && !admitted.retainedPlayback)) {
      const pending = heldProgress();
      if (pending?.awaitingProjection) pending.starting = episodeProgress().find(exact);
      return Object.assign(admitted, {
        confirmedPosition() {
          if (!admitted.confirmed?.()) return;
          const target = mediaTarget();
          if (!target || target.kids || (native && !target.profile)) return 0;
          // A newer sync can update the rail, but never retarget a viewer seek that already landed.
          if (heldProgress(target)?.rows.some(({ row, sought }) => sought && exact(row))) return 0;
          return episodeProgress().find(exact)?.position ?? 0;
        },
      });
    }
  }
  if (item?.type !== "movie" || (item.resumeId ?? item.id) !== item.id) return admitted;
  try {
    const id = item.id;
    const selected = sourcePreferenceProfile(sessionOwner().session?.account.id);
    if (!selected || !admitted()) return admitted;
    const archive = openWatchHistory(selected.id, selected.binding);
    const original = archive?.movieCounts();
    if (!archive || !original?.on) return admitted;
    let ended = false;
    return Object.assign(() => admitted(), {
      confirmed: admitted.confirmed,
      movieEnd() {
        if (ended) return;
        ended = true;
        try {
          if (!admitted() || !original.current() || item.id !== id || item.type !== "movie" ||
              (item.resumeId ?? id) !== id) return;
          const live = archive.movieCounts();
          if (live?.on && live.grant === original.grant && admitted()) live.finish(id);
        } catch { /* Losing optional local counts must not interrupt playback. */ }
      },
    });
  } catch { return admitted; }
}
let canRecordProgress: ((id: string) => boolean) | undefined;
let awaitingNative: (() => boolean) | undefined;
export function registerCwSyncPusher(fn: ((hint?: ProgressSyncHint) => void) | null,
  admission: ((mounted: boolean) => ViewerAdmission) | null = null, canRecord?: (id: string) => boolean,
  pending?: () => boolean): void {
  awaitingNative = pending;
  cwSyncPusher = fn;
  progressAdmission = admission;
  canRecordProgress = canRecord;
}

/** One bilateral web-progress entry, the shape both the app and other web clients read out of
 *  doc.webProgress: id = display id, v = played id (episode), t/d = seconds, lastWatched = epoch ms. */
export interface WebProgressEntry {
  id: string;
  type: string;
  v: string;
  t: number;
  d: number;
  lastWatched: number;
  name?: string;
  poster?: string;
}

/** The ACTIVE profile's local Continue Watching mapped into the bilateral webProgress entry shape. The
 *  account pusher reads this for the current scope and writes it under doc.webProgress.owner (owner) or
 *  .byProfile[profileId] (overlay). cwEntriesFrom on the read side consumes the same shape verbatim. */
export function webProgressEntries(): WebProgressEntry[] {
  return rawCW().map((e) => ({
    id: e.id,
    type: e.type,
    v: e.resumeId,
    t: e.position,
    d: e.duration,
    lastWatched: e.updatedAt,
    name: e.name,
    poster: e.poster,
  }));
}

/** The ACTIVE profile's timestamped removal/finished records for bilateral account sync. */
export function webProgressTombstones(): CWTombstone[] {
  const target = mediaTarget();
  return target && !(target.kids && sessionOwner().session) && !awaitingNative?.() ? readCWTombstones(target.key(CW_TOMBSTONE_KEY)) : [];
}

export function mergeCWTombstones(left: CWTombstone[], right: CWTombstone[]): CWTombstone[] {
  const merged: CWTombstone[] = [];
  for (const candidate of [...left, ...right]) {
    if (!candidate || !Array.isArray(candidate.keys) || !Number.isFinite(candidate.removedAt)) continue;
    const keys = new Set(candidate.keys.filter((key) => typeof key === "string"));
    if (!keys.size || (candidate.keys.some(isEpisodeFinishKey) && !isEpisodeFinish(candidate))) continue;
    let removedAt = candidate.removedAt;
    for (let i = merged.length - 1; i >= 0; i -= 1) {
      const existing = merged[i];
      if (!existing.keys.some((key) => keys.has(key))) continue;
      existing.keys.forEach((key) => keys.add(key));
      removedAt = Math.max(removedAt, existing.removedAt);
      merged.splice(i, 1);
    }
    merged.push({ keys: [...keys].sort(), removedAt });
  }
  // A run through a long season must not evict deliberate title dismissals.
  let episodes = 0, titles = 0;
  return merged.sort((a, b) => b.removedAt - a.removedAt)
    .filter((marker) => isEpisodeFinish(marker) ? ++episodes <= episodeFinishLimit : ++titles <= 100);
}

function writeCWTombstone(key: string, keys: Set<string>, removedAt: number): void {
  const next = mergeCWTombstones(readCWTombstones(key), [{ keys: [...keys], removedAt }]);
  try {
    localStorage.setItem(key, JSON.stringify(next));
  } catch {
    /* storage disabled or full: the local live-set removal still applies */
  }
}

// Keep file choices outside the progress document, account journal and portable backup.
// File and optional provider digests per local position. A dismissal, finish or eviction retires that choice.
type SourceMemoryMode = "read" | "update" | "create";
function progressOwner(key: string, source?: SourceMemoryMode) {
  const { session, revision } = sessionOwner();
  const viewer = sourcePreferenceProfile(session?.account.id);
  if (!viewer || !canDisplaySavedPosters(revision) || (session && session.dataKey?.length !== 32)) return;
  let slot = profileStore.ownProgressSlot(viewer.id);
  // A read may use the last unrestricted app binding before the first
  // document arrives. Writes and account permissions still need a live grant.
  if (slot === null && source === "read" && session && !viewer.nativeScope && !awaitingNative?.() &&
      key === scopedBaseKey(CW_KEY, viewer.owner ? "" : viewer.id)) {
    const roster = profileStore.profiles(), row = roster.find(entry => entry.id === viewer.id);
    const play = progressAdmission?.(true);
    if (row && !row.playbackOnly && !row.restricted && row.recommendationSlot !== "retired" &&
        roster[0]?.badgeAccount === canonicalJSONHashSync(session.account.id, "badge-account-v1") &&
        play?.confirmed && !play.confirmed() && play()) slot = row.recommendationSlot ?? "";
  }
  const playbackOnly = slot === null;
  if (playbackOnly) {
    if (!source || !session || viewer.nativeScope || awaitingNative?.() ||
        key !== scopedBaseKey(CW_KEY, viewer.owner ? "" : viewer.id)) return;
    const play = progressAdmission?.(true);
    if (!play?.retainedPlayback?.()) return;
    // Before the first reply, a returning viewer may read only the file
    // bound to their saved position. Writes still need the live grant.
    const returning = source === "read" && play.confirmed && !play.confirmed();
    if (!returning && (profileStore.retainedPlaybackRevision(viewer.id) === undefined || !canRecordProgress?.(viewer.id))) return;
    const row = profileStore.profiles().find(row => row.id === viewer.id);
    if (!row?.playbackOnly || row.kids || (viewer.owner && !row.playbackMain)) return;
    slot = "playback." + (row.playbackMain ?? viewer.id);
  }
  const owner = canonicalJSONHashSync([key, viewer.id, viewer.binding ?? null, slot, session?.account.id ?? null,
    session ? Array.from(session.dataKey) : null], "continue-source-viewer-v1");
  return { owner, revision, playbackOnly };
}

const sourceChoice = /^[0-9a-f]{64}(?::[0-9a-f]{64}){0,2}$|^[0-9a-f]{64}:[0-9a-f]{64}(?:(?::[0-9a-f]{64}){4}(?::v[0-9a-f]{64})?|:a[0-9a-f]{64}(?=:h))?(?::h(?:2160|1440|1080|720|576|540|480|360|240)u?)?$/;
function sourceMemory(key: string, mode: SourceMemoryMode = "read") {
  const viewer = progressOwner(key, mode);
  if (!viewer) return;
  const { owner, revision } = viewer;
  const name = "vortx.web.continue-source.v1." + owner;
  const raw = localStorage.getItem(name);
  // Forty entries with the optional catalogue witness and height fit in 21 KiB.
  if ((!raw && mode !== "create") || (raw && raw.length > 21 * 1024)) return;
  const files: Record<string, string> = JSON.parse(raw ?? "{}");
  const digest = /^[0-9a-f]{64}$/;
  // Retain older one-, two-, three- and six-digest preferences. A new
  // height can follow the file and provider, tagged audio or a named release.
  if (!files || typeof files !== "object" || Array.isArray(files) ||
    Object.entries(files).some(([id, value]) => !digest.test(id) || typeof value !== "string" || !sourceChoice.test(value))) return;
  const stamp = (row: CWEntry) => canonicalJSONHashSync([row.type, row.id, row.resumeId, row.updatedAt,
    row.position, row.duration], "continue-source-position-v1");
  return {
    playbackOnly: viewer.playbackOnly,
    read: (entry: CWEntry) => files[stamp(entry)],
    update(rows: CWEntry[], source?: string) {
      if (mode === "read" || !raw && !source) return;
      const next: Record<string, string> = {};
      for (const row of rows) {
        const id = stamp(row);
        if (files[id]) next[id] = files[id];
      }
      if (rows.length && source && sourceChoice.test(source)) next[stamp(rows[0])] = source;
      if (!canDisplaySavedPosters(revision) || localStorage.getItem(name) !== raw) return;
      if (Object.keys(next).length) localStorage.setItem(name, JSON.stringify(next));
      else localStorage.removeItem(name);
    },
  };
}

export function cwSource(type: string, id: string, resumeId: string, follows?: (previous: string) => boolean): string | undefined {
  try {
    const target = mediaTarget();
    if (!target || target.kids || hasWatchClockWarning()) return;
    const temporary = heldProgress(target);
    const exact = (row: CWEntry) => row.type === type && row.id === id && row.resumeId === resumeId;
    const local = temporary?.rows.find(({ row }) => exact(row));
    const held = local && (!target.profile || episodeProgress().includes(local.row)) ? local : undefined;
    // Home folds a series to one card. A previous episode can still own a
    // different saved file, tied to its exact position and the current viewer.
    const played = held ? undefined : episodeProgress(target).find(exact);
    if (played && !liveLocks().allowsTitle(played)) return;
    if (played && waitingSources.has(played)) return waitingSources.get(played);
    if (played?.upNextAfter && played.upNextSource) return follows?.(played.upNextAfter) ? played.upNextSource : undefined;
    const files = held ? undefined : sourceMemory(target.key(CW_KEY));
    if (temporary && !target.profile && !held && !files?.playbackOnly &&
        (!temporary.awaitingProjection || awaitingNative?.())) return;
    if (!held && !files && !follows) return;
    const row = held?.row ?? played ?? continueWatching().find(exact);
    // Only the release ranking pass can reuse a finished episode's choice.
    // A playhead lookup or a fast exact-link retry must never see it.
    if (row?.upNextAfter) {
      const file = held?.file ?? row.upNextSource;
      return typeof file === "string" && sourceChoice.test(file) && follows?.(row.upNextAfter) ? file : undefined;
    }
    if (held) return held.file;
    if (row && row.position > 0 && row.duration > 0 && row.position < row.duration * 0.95)
      return files?.read(row);
  } catch { return; }
}

/** Record playback progress for `item` (its `resumeId` is the played id, defaulting to the display id);
 *  drops that played id once past 95% (finished). */
export function recordProgress(
  item: { id: string; type: string; name: string; poster?: string; resumeId?: string },
  position: number,
  duration: number,
  admitted: () => boolean = () => true,
  source?: string,
  nextAfterFinish?: () => string | undefined,
  confirmedSeek = false,
  leaving = false,
  pauseTime?: number,
): void {
  // Opening clocks report zero before a resume settles. Only a confirmed
  // viewer seek can deliberately replace a saved position with zero.
  if (!isFinite(position) || position < 0 || (position === 0 && !confirmedSeek) || !isFinite(duration) || duration <= 0) return;
  const target = mediaTarget();
  if (!target || !admitted()) return;
  const temporary = heldProgress(target);
  if (temporary && (target.profile || temporary.awaitingProjection && temporary.current.confirmed?.())) {
    // Across a reload a protected local slot alone cannot prove that the
    // PIN is unchanged. Never jump to an incoming spot on that evidence.
    if (!target.profile && temporary.current.retainedPlayback && !confirmedSeek &&
        rawCW(target).some(row => row.id === item.id && row.type === item.type &&
          row.resumeId === (item.resumeId ?? item.id) && row.position > position)) return;
    // The next bound tick supersedes the provisional position. Never
    // journal or retime an earlier sample as part of receiving a document.
    const played = playedKey({ type:item.type, resumeId:item.resumeId ?? item.id });
    temporary.hidden?.delete(played);
    temporary.rows = temporary.rows.filter(({ row }) => playedKey(row) !== played &&
      !(row.upNextAfter && row.id === item.id && row.type === item.type));
    if (!temporary.rows.length && !temporary.hidden?.size) held = undefined;
  } else if (temporary) {
    const { id, type, name, poster } = item;
    const resumeId = item.resumeId ?? id;
    const finished = position >= duration * 0.95;
    let next: string | undefined;
    if (finished && type === "series" && episodeAddress(id, resumeId)) {
      try { next = nextAfterFinish?.(); } catch { /* No confirmed successor. */ }
    }
    if (!temporary.current() || !admitted()) return;
    const played = playedKey({ resumeId, type });
    const rows = temporary.rows.filter(({ row }) => playedKey(row) !== played &&
      (!row.upNextAfter || row.id !== id || row.type !== type));
    if (finished) (temporary.hidden ??= new Map()).set(played, Date.now());
    else temporary.hidden?.delete(played);
    const start = temporary.starting;
    const prior = !finished && start && !start.upNextAfter && start.id === id && start.type === type &&
      start.resumeId === resumeId ? start : undefined;
    // A tentative clock can move the viewer forward but cannot date an
    // existing row later than another device's activity during the outage.
    const title = { id, type, name, poster, updatedAt: prior?.updatedAt ?? pauseTime ?? Date.now() };
    if (!finished && (position > 0 || confirmedSeek)) {
      rows.unshift({ row: { ...title, resumeId, position, duration },
        sought: confirmedSeek || temporary.rows.some(old => old.sought && old.row.id === id &&
          old.row.type === type && old.row.resumeId === resumeId),
        file: source && sourceChoice.test(source) ? source : undefined });
    } else if (next && next !== resumeId && episodeAddress(id, next) &&
        !rows.some(({ row }) => playedKey(row) === playedKey({ resumeId: next, type }))) {
      rows.unshift({ row: { ...title, resumeId: next, position: 0, duration: 0, upNextAfter: resumeId },
        file: source && sourceChoice.test(source) ? source : undefined });
    }
    temporary.rows = rows.slice(0, 40);
    if (temporary.awaitingProjection) {
      if ((leaving || finished) && !temporary.current.retainedPlayback && !temporary.current.childPlayback) {
        const end = finished && type === "series" && episodeAddress(id, resumeId);
        const put = end ? { row: { ...title, resumeId, position: duration, duration },
          file: source && sourceChoice.test(source) ? source : undefined,
          next: rows[0]?.row.upNextAfter === resumeId ? next : undefined } : finished ? undefined : rows[0];
        if (!prior || position >= prior.position) waitingSpots(target, { remove: row => playedKey(row) === played, put });
      }
      return;
    }
  }
  if (awaitingNative?.()) return;
  if (target.kids && sessionOwner().session) {
    const { id, type, resumeId = id } = item;
    if (!temporary?.current.childPlayback?.() || !childTitle({ id, type, resumeId })) return;
    // Before the roster arrives a returning child can read their own slot.
    // Keep new ticks in this sitting until a live grant confirms the viewer.
    if (temporary.current.confirmed && !temporary.current.confirmed()) return;
    const keys = progressKeys(target.scope, true);
    if (!keys) return;
    const { key, tombstoneKey: removed } = keys;
    const other = readCWKey(key, removed).filter(row =>
      row.id !== id || row.type !== type || row.resumeId !== resumeId);
    if (!temporary.current() || !admitted()) return;
    const updatedAt = pauseTime ?? Date.now();
    if (pauseTime !== undefined && (readCWKey(keys.key, removed).some(row =>
        row.type === type && row.resumeId === resumeId && row.updatedAt > updatedAt) ||
        isTombstoned({ id, type, resumeId, updatedAt }, readCWTombstones(removed)))) return;
    if (position >= duration * 0.95) {
      const marker = type === "series" ? episodeFinishKeys({ id, type }, resumeId) : continueWatchingIdentityKeys({ id, type });
      writeCWTombstone(removed, marker, updatedAt);
    } else {
      other.unshift({ id, type, resumeId, name: id, position, duration, updatedAt });
    }
    try { localStorage.setItem(key, JSON.stringify(other.slice(0, 40))); } catch { /* This sitting still has the position. */ }
    return;
  }
  // A prior local selection can resume while the first reply is outstanding,
  // but only a live account grant can journal progress for that profile.
  if (canRecordProgress?.(target.id) === false) return;
  const { key, scope, binding } = target;
  const played = playedKey({ type: item.type, resumeId: item.resumeId ?? item.id });
  waitingSpots(target, { remove: row => playedKey(row) === played });
  const resumeId = item.resumeId ?? item.id;
  const resumeKey = canonicalPlaybackIdentity(resumeId, item.type);
  const finished = position / duration >= 0.95;
  const promotedFrom = finished && target.profile ? new Map<CWEntry, string>() : undefined;
  const current = rawCW(target, promotedFrom);
  if (mediaTarget()?.key(CW_KEY) !== key(CW_KEY)) return;
  if (finished) {
    const previous = current.find((entry) => canonicalPlaybackIdentity(entry.resumeId, entry.type) === resumeKey);
    const seed = { id: item.id, type: item.type, aliases: previous ? [previous.id, resumeId] : [resumeId] };
    const episode = episodeFinishKeys(seed, resumeId);
    // The native winner can disappear after the browser finishes its promoted sibling.
    // Bind only the selected source and display title, never the entire identity group.
    if (previous?.id === item.id && previous.type === item.type && previous.resumeId === resumeId) {
      const original = promotedFrom?.get(previous);
      if (original) for (const key of episodeFinishKeys({ id: original, type: item.type }, resumeId)) episode.add(key);
    }
    const removalKeys = episode.size ? episode : titleRemovalKeys(seed, current);
    const removal = { keys: [...removalKeys], removedAt: Date.now() };
    persistCW(key(CW_KEY), current.filter((row) => !isTombstoned(row, [removal])));
    writeCWTombstone(key(CW_TOMBSTONE_KEY), removalKeys, removal.removedAt);
    if (episode.size && (!temporary || target.profile || temporary.awaitingProjection && temporary.current.confirmed?.())) try {
      const next = nextAfterFinish?.();
      const canOffer = next && next !== resumeId && episodeAddress(item.id, resumeId) && episodeAddress(item.id, next) &&
        !current.some(row => row.type === item.type && row.id === item.id && row.resumeId === next) &&
        !completedEpisodeIds(item.id, [next]).has(next) &&
        (previous || !isTombstoned({ ...item, resumeId, updatedAt: 0 }, readCWTombstones(key(CW_TOMBSTONE_KEY)).filter(row => !isEpisodeFinish(row))));
      nextCards(target, current, { id: item.id, next: canOffer ? {
        id: item.id, type: item.type, name: item.name, poster: item.poster, resumeId: next,
        position: 0, duration: 0, updatedAt: removal.removedAt, upNextAfter: resumeId,
        upNextSource: source && sourceChoice.test(source) ? source : undefined,
      } : undefined });
    } catch { /* A retiring listing cannot veto a real finish. */ }
    // A file import never triggers this path. Only an actual end and explicit consent can add a completion.
    if (!target.kids && position >= duration && (item.type === "movie" || item.type === "series")) {
      try {
        // The old player can close as soon as this event returns. Across the storage lock,
        // recheck the viewer who accepted the end, independently of that player's lifetime.
        const history = admitted() ? openWatchHistory(target.id, binding) : null;
        void history?.complete({ type: item.type, metaId: item.id, videoId: resumeId, title: item.name || item.id,
          watchedAt: new Date(removal.removedAt).toISOString(), watched: true, offsetMs: 0,
          durationMs: Math.round(duration * 1000), timesWatched: 1 }, captureProgressAdmission()).catch(() => {});
      } catch { /* File storage must not interrupt playback or its existing progress write. */ }
    }
    cwSyncPusher?.({ scope, binding, removal });
    if (typeof window !== "undefined") window.dispatchEvent?.(new Event("vortx:progress-removed"));
    return;
  }
  // Confirming the viewer can publish a pause, but the reply itself is not a new play.
  if (pauseTime !== undefined) {
    const sample = { ...item, resumeId, updatedAt: pauseTime };
    if (current.some(row => playedKey(row) === played && row.updatedAt > pauseTime) ||
        isTombstoned(sample, readCWTombstones(key(CW_TOMBSTONE_KEY))) ||
        (target.profile && (isTombstoned(sample, syncedRemovals(nativeProjection!, target.id)) ||
          isTombstoned(sample, nativePending().progress[scope]?.tombstones ?? [], true)))) return;
  }
  const others = current.filter((entry) => !entry.nativeAccepted && canonicalPlaybackIdentity(entry.resumeId, entry.type) !== resumeKey);
  const entry: CWEntry = {
    id: item.id,
    type: item.type,
    name: item.name,
    poster: item.poster,
    resumeId,
    position,
    duration,
    updatedAt: pauseTime ?? Date.now(),
  };
  persistCW(key(CW_KEY), [entry, ...others].slice(0, 40), target.profile || target.kids ? undefined : entry, source);
  if (entry.type === "series") nextCards(target, current, { id: entry.id });
  cwSyncPusher?.({ scope, binding, entry }); // capture this edit and its scope before a later profile switch
}

function titleRemovalKeys(seed: ContinueWatchingIdentity, entries: CWEntry[]): Set<string> {
  const removalKeys = continueWatchingIdentityKeys(seed);
  // Complete the alias component before deleting, including a late bridge row.
  let changed = true;
  while (changed) {
    changed = false;
    for (const entry of entries) {
      const keys = continueWatchingIdentityKeys(cwIdentity(entry));
      if (!identityKeysIntersect(removalKeys, keys)) continue;
      for (const key of keys) {
        if (!removalKeys.has(key)) {
          removalKeys.add(key);
          changed = true;
        }
      }
    }
  }
  return removalKeys;
}

/** Remove a title from Continue Watching (every played-id entry that shares this display id). */
export function clearProgress(id: string, type?: string): void {
  const target = mediaTarget();
  if (!target || (target.kids && sessionOwner().session)) return;
  const temporary = heldProgress(target);
  if (temporary && !temporary.current()) return;
  const { key, scope, binding } = target;
  const entries = rawCW(target);
  const rows = foldContinueWatching(visibleProgress(target, entries), cwIdentity);
  const visible = type === undefined
    ? rows.find(entry => entry.id === id) ?? rows.find(entry => entry.id.trim().toLowerCase() === id.trim().toLowerCase())
    : rows.find(entry => entry.type === type && entry.id === id);
  if (!visible) return;
  const removedLocal = titleRemovalKeys(cwIdentity(visible), [...entries, visible]);
  waitingSpots(target, { remove: row => identityKeysIntersect(removedLocal, continueWatchingIdentityKeys(cwIdentity(row))) });
  if (temporary) {
    const saved = temporary.awaitingProjection && awaitingNative?.() ? savedPlaybackRows(temporary) : entries;
    const known = [...saved, ...temporary.rows.map(({ row }) => row)];
    const removed = titleRemovalKeys(cwIdentity(visible), known);
    const matches = (row: CWEntry) => identityKeysIntersect(removed, continueWatchingIdentityKeys(cwIdentity(row)));
    for (const row of known) if (matches(row)) (temporary.hidden ??= new Map()).set(playedKey(row), Date.now());
    temporary.rows = temporary.rows.filter(({ row }) => !matches(row));
    if (awaitingNative?.() || canRecordProgress?.(target.id) === false) return;
  }
  const removalKeys = titleRemovalKeys(cwIdentity(visible), entries);
  if (visible.type === "series") nextCards(target, entries, { id: visible.id });
  if (mediaTarget()?.key(CW_KEY) !== key(CW_KEY)) return;
  persistCW(key(CW_KEY), entries.filter((entry) => !identityKeysIntersect(removalKeys, continueWatchingIdentityKeys(cwIdentity(entry)))));
  const tombstoneKey = key(CW_TOMBSTONE_KEY);
  const removedAt = Date.now();
  writeCWTombstone(tombstoneKey, removalKeys, removedAt);
  cwSyncPusher?.({ scope, binding, removal: { keys: [...removalKeys], removedAt } });
  if (typeof window !== "undefined") window.dispatchEvent?.(new Event("vortx:progress-removed"));
}

function persistCW(key: string, entries: CWEntry[], played?: CWEntry, source?: string): void {
  try {
    const local = entries.filter(row => !row.nativeAccepted);
    localStorage.setItem(key, JSON.stringify(local));
    if (played) rememberHomeProgress(key, [played]);
    sourceMemory(key, source ? "create" : "update")?.update(local, source);
  } catch {
    /* storage disabled or full: best-effort */
  }
}

/** Merge externally-sourced Continue Watching entries (derived from the synced account library's watch
 *  progress) into the OWNER (base) store - account watch history belongs to the owner, never an active
 *  overlay profile, mirroring how mergeLibrary always targets the base key. Union by canonical resumeId; a fresher
 *  local entry (newer updatedAt) is never clobbered. Only in-progress entries (0 < position/duration <
 *  0.95) are kept. Returns whether anything changed (so the caller can trigger a re-render). */
export function mergeContinueWatching(entries: CWEntry[], afterAdmission?: (() => void)[]): boolean {
  return mergeContinueWatchingForScope("", entries, afterAdmission);
}

function mergeContinueWatchingAt(key: string, tombstoneKey: string, entries: CWEntry[], afterAdmission?: (() => void)[]): boolean {
  const tombstones = readCWTombstones(tombstoneKey);
  const incoming = entries.filter(
    (entry) =>
      entry &&
      typeof entry.id === "string" &&
      typeof entry.type === "string" &&
      typeof entry.resumeId === "string" &&
      entry.duration > 0 &&
      entry.position > 0 &&
      entry.position / entry.duration < 0.95 &&
      !isTombstoned(entry, tombstones),
  );
  if (!incoming.length) return false;
  const existing = readCWKey(key, tombstoneKey);
  const byResume = new Map<string, CWEntry>();
  let changed = false;
  const merge = (entry: CWEntry, incomingEntry: boolean) => {
    const resumeKey = canonicalPlaybackIdentity(entry.resumeId, entry.type) ??
      `${entry.type.trim().toLowerCase()}\u001f${entry.resumeId.trim().toLowerCase()}`;
    const current = byResume.get(resumeKey);
    if (!current) {
      byResume.set(resumeKey, entry);
      if (incomingEntry) changed = true;
      return;
    }
    if (entry.updatedAt > current.updatedAt) {
      byResume.set(resumeKey, entry);
      changed = true;
    }
  };
  for (const entry of existing) merge(entry, false);
  for (const entry of incoming) merge(entry, true);
  // Canonical variants already present on disk collapse on the next real merge too.
  if (byResume.size < existing.length) changed = true;
  const next = [...byResume.values()].sort((a, b) => b.updatedAt - a.updatedAt).slice(0, 40);
  if (changed) {
    try { localStorage.setItem(key, JSON.stringify(next)); }
    catch { return false; }
  }
  // Confirm only exact received winners. A stale projection must neither displace
  // this visit's newer proof nor vouch for a different viewer's on-disk row.
  const winners = new Map(next.map(row => [row.resumeId, row]));
  const accepted = new Set<CWEntry>();
  for (const entry of incoming) {
    const winner = winners.get(entry.resumeId);
    if (winner && (entry === winner || (entry.updatedAt === winner.updatedAt &&
        progressProof(entry) === progressProof(winner)))) accepted.add(winner);
  }
  if (accepted.size && key.startsWith(CW_KEY)) {
    const confirm = () => rememberHomeProgress(key, [...accepted]);
    if (afterAdmission) afterAdmission.push(confirm);
    else confirm();
  }
  return changed;
}

// --- Per-profile (scoped) hydration -------------------------------------------------------------
// Account hydration of a SECONDARY (overlay) profile's synced library / continue-watching writes into
// that profile's own scoped key (LIBRARY_KEY.<scope> / CW_KEY.<scope>), matching scopedKey()'s scheme,
// so switching to that profile shows its own titles + resume points. scope "" targets the owner (base
// key). Read-only union (existing local entries win); never deletes. Returns whether anything changed.

function childTitle(row: Pick<CWEntry, "id" | "type" | "resumeId">): boolean {
  return row.type === "movie" ? !!row.id && row.resumeId === row.id :
    row.type === "series" && episodeAddress(row.id, row.resumeId);
}

function childProgressKey(account: string, scope: string, main?: string) {
  return "vortx.web.kids-progress.v1." + canonicalJSONHashSync([account, scope, main ?? null], "kids-progress-v1");
}

// Sync can receive an inactive child's rows. Keep them apart from legacy
// adult and PIN slots even when the local owner ID or an overlay ID is reused.
function progressKeys(scope: string, childOnly = false) {
  const session = sessionOwner().session;
  if (session && !profileStore.hasNativeProfiles()) {
    const roster = profileStore.profiles();
    const row = scope ? roster.find(candidate => candidate.id === scope) : roster[0];
    if (row?.kids) {
      if (!row.playbackOnly || (scope ? row === roster[0] : !row.playbackMain) ||
          roster[0]?.badgeAccount !== canonicalJSONHashSync(session.account.id, "badge-account-v1")) return;
      const key = childProgressKey(session.account.id, scope, row.playbackMain);
      return { key, tombstoneKey: key + ".removed" };
    }
  }
  if (!childOnly) return { key: scopedBaseKey(CW_KEY, scope), tombstoneKey: scopedBaseKey(CW_TOMBSTONE_KEY, scope) };
}

function scopedBaseKey(base: string, scope: string): string {
  // Legacy mains share one local ID. A protected main must never read another
  // viewer's positions or dismissals when the account replaces its owner.
  if (!scope && (base === CW_KEY || base === CW_TOMBSTONE_KEY)) {
    const account = sessionOwner().session?.account.id;
    const main = account && !profileStore.hasNativeProfiles() && profileStore.profiles()[0];
    if (main && main.playbackOnly && main.playbackMain) {
      const slot = canonicalJSONHashSync([account, main.playbackMain], "playback-progress-v1");
      return base + ".held." + slot;
    }
  }
  return scope ? `${base}.${scope}` : base;
}

/** Merge a profile's synced library into its scoped key (union by id, existing wins). */
export function mergeLibraryForScope(scope: string, items: unknown): boolean {
  const key = scopedBaseKey(LIBRARY_KEY, scope);
  // The owner section starts each incoming document, before any profile overlays.
  const previous = scope ? receivedSaves.has(key) : receivedSaves.size > 0;
  if (!scope) receivedSaves.clear();
  const received = new Set<string>();
  const incoming = Array.isArray(items) ? items : [];
  const current = incoming.length ? readLibrary(key) : null;
  const seen = new Set(current?.rows.map(row => libraryItem(row)?.id));
  const additions: MetaItem[] = [];
  for (const row of incoming) {
    const item = libraryItem(row);
    if (!item) continue;
    received.add(JSON.stringify([item.type, item.id]));
    if (seen.has(item.id)) continue;
    seen.add(item.id);
    additions.push(item);
  }
  const changed = !!current && additions.length > 0 && writeLibrary(key, current, [...current.rows, ...additions]);
  if (received.size) receivedSaves.set(key, received);
  else receivedSaves.delete(key);
  if (previous || received.size) notifyLibraryChanged();
  return changed;
}

/** Merge a profile's synced continue-watching into its scoped key (union by resumeId, fresher wins). */
export function mergeContinueWatchingForScope(scope: string, entries: CWEntry[], afterAdmission?: (() => void)[]): boolean {
  const keys = progressKeys(scope);
  if (!keys) return false;
  // The account has one row per profile, even after a Kids change. Don't
  // copy a known position across roles. A fresh TV position can still win.
  const session = sessionOwner().session;
  if (session && entries.length && !profileStore.hasNativeProfiles()) {
    const roster = profileStore.profiles();
    const row = scope ? roster.find(candidate => candidate.id === scope) : roster[0];
    if (row && roster[0]?.badgeAccount === canonicalJSONHashSync(session.account.id, "badge-account-v1")) {
      const other: CWEntry[] = [];
      if (row.kids) {
        const grown = new Set([scope ? CW_KEY + "." + scope : CW_KEY, scopedBaseKey(CW_KEY, scope)]);
        for (const key of grown) other.push(...readCWKey(key, CW_TOMBSTONE_KEY + key.slice(CW_KEY.length)));
      } else {
        const main = scope ? undefined : row.playbackMain ?? row.recommendationSlot;
        const key = childProgressKey(session.account.id, scope, main);
        other.push(...readCWKey(key, key + ".removed"));
      }
      if (other.length) entries = entries.filter(entry => entry && !other.some(prior =>
        prior.type === entry.type && prior.resumeId === entry.resumeId && prior.updatedAt >= entry.updatedAt));
    }
  }
  return mergeContinueWatchingAt(keys.key, keys.tombstoneKey, entries, afterAdmission);
}

/** Merge remote timestamped removals before live hydration, then prune any now-covered local rows. */
export function mergeContinueWatchingTombstonesForScope(scope: string, incoming: CWTombstone[]): boolean {
  const keys = progressKeys(scope);
  if (!keys) return false;
  const { key, tombstoneKey } = keys;
  const existing = readCWTombstones(tombstoneKey);
  const next = mergeCWTombstones(existing, incoming);
  const tombstonesChanged = JSON.stringify(next) !== JSON.stringify(existing);
  if (tombstonesChanged) {
    try {
      localStorage.setItem(tombstoneKey, JSON.stringify(next));
    } catch {
      return false;
    }
  }
  const raw = readCWKey(key, tombstoneKey);
  let storedCount = 0;
  try {
    const parsed: unknown = JSON.parse(localStorage.getItem(key) ?? "[]");
    storedCount = Array.isArray(parsed) ? parsed.length : 0;
  } catch {
    storedCount = 0;
  }
  const pruned = raw.length !== storedCount;
  if (pruned) {
    try {
      localStorage.setItem(key, JSON.stringify(raw));
    } catch {
      return tombstonesChanged;
    }
  }
  return tombstonesChanged || pruned;
}

// --- Recent searches ----------------------------------------------------------------------------
// The last few search queries, newest first, so the Search page can offer one-tap repeats. Local only.
const RECENT_KEY = "vortx.web.recent.v1";
const RECENT_MAX = 8;

/** Legacy local slots belong to guests. A signed-in viewer may already be active before
 * its native projection arrives, so the presence of a projection cannot identify a guest. */
function recentTarget() {
  const { session, revision } = sessionOwner();
  const account = session?.account.id;
  const selected = sourcePreferenceProfile(account);
  if (!selected || !canDisplaySavedPosters(revision)) return null;
  const key = account
    ? "vortx.web.account-recent." + canonicalJSONHashSync([account, selected.id, selected.nativeScope,
        selected.binding ?? null, selected.owner], "recent-search-viewer-v1")
    : scopedBaseKey(RECENT_KEY, selected.owner ? "" : selected.id);
  const legacy = selected.nativeScope && selected.binding
    ? nativeProfileKey(RECENT_KEY, selected.nativeScope, selected.id, selected.binding) : null;
  const current = () => {
    const active = sourcePreferenceProfile(account);
    return active?.id === selected.id && active.binding === selected.binding && active.owner === selected.owner &&
      active.nativeScope === selected.nativeScope && canDisplaySavedPosters(revision);
  };
  return { key, legacy, current };
}

function readRecent(target: NonNullable<ReturnType<typeof recentTarget>>): string[] {
  const raw = localStorage.getItem(target.key) ?? (target.legacy && localStorage.getItem(target.legacy));
  const parsed: unknown = raw ? JSON.parse(raw) : [];
  return Array.isArray(parsed) && target.current() ? parsed.filter(s => typeof s === "string") : [];
}

/** Recent search queries, newest first. */
export function recentSearches(): string[] {
  try {
    const target = recentTarget();
    return target ? readRecent(target) : [];
  } catch { return []; }
}

/** Record a search query (trimmed, de-duped case-insensitively, capped). */
export function addRecentSearch(query: string): void {
  const q = query.trim();
  if (!q) return;
  try {
    const target = recentTarget();
    if (!target) return;
    const next = [q, ...readRecent(target).filter(s => s.toLowerCase() !== q.toLowerCase())].slice(0, RECENT_MAX);
    if (target.current()) localStorage.setItem(target.key, JSON.stringify(next));
  } catch { /* Storage disabled or full. */ }
}

/** Remove a title from the Library by id (the rail × control). */
export function removeFromLibrary(id: string): boolean {
  return changeBrowserSave(id);
}

// ---- Backup & Restore (export / import the local data as a JSON file) ----
// Mirrors the apps' Backup & Restore. The account session token is deliberately excluded (it is not
// portable data; the account itself syncs server-side). Import overwrites these keys, then the caller
// reloads so every module re-reads fresh state.

const BACKUP_KEYS = [
  "vortx.web.settings.v1",
  "vortx.web.addons.v1",
  "vortx.web.library.v1",
  "vortx.web.cw.v1",
  "vortx.web.cw.removed.v1",
  "vortx.web.recent.v1",
];

// Browser permissions never travel in a backup. Restore only explicit choices from the
// destination's own settings snapshot. Missing or damaged local values default to off.
function keepBrowserPermissions(settings: object, previous: string | null = null): void {
  const target = settings as Record<string, unknown>;
  let local: Record<string, unknown> = {};
  if (previous) {
    try {
      const saved = JSON.parse(previous);
      if (saved && typeof saved === "object" && !Array.isArray(saved)) local = saved;
    } catch { /* No usable local choice. */ }
  }
  for (const key of ["onlineSkipSuggestions", "trailerAutoplayAllowed", "trailerAutoplaySound"]) {
    if (Object.prototype.hasOwnProperty.call(local, key) && typeof local[key] === "boolean") target[key] = local[key];
    else delete target[key];
  }
}

/** Serialize the local data (settings, add-ons, library, continue-watching, recent) to a JSON string.
 *  Metadata API keys (MDBList/TMDB) are REDACTED so the plaintext file is safe to store/share - they are
 *  re-enterable after restore. Add-on transport URLs can also embed debrid keys, so the file is flagged
 *  credential-bearing for the export UI to warn on. */
export function exportBackup(): string {
  const data: Record<string, unknown> = {};
  const locks = liveLocks();
  for (const key of BACKUP_KEYS) {
    if (key === STORAGE_KEY && (locks.protectedSettings || locks.restricted)) continue;
    if (key === RECENT_KEY && recentTarget()?.key !== RECENT_KEY) continue;
    const raw = localStorage.getItem(key);
    if (raw == null) continue;
    try {
      const value = JSON.parse(raw);
      data[key] = locks.restricted && (key === LIBRARY_KEY || key === CW_KEY) && Array.isArray(value)
        ? value.filter(row => libraryText(row?.type) && libraryText(row?.id) && locks.allowsTitle(row)) : value;
    } catch {
      // skip a corrupt key rather than fail the whole export
    }
  }
  let redactedKeys = false;
  const settings = data["vortx.web.settings.v1"];
  if (settings && typeof settings === "object" && !Array.isArray(settings)) {
    keepBrowserPermissions(settings);
    for (const k of ["mdblistKey", "tmdbKey"] as const) {
      if ((settings as Record<string, unknown>)[k]) {
        (settings as Record<string, unknown>)[k] = "";
        redactedKeys = true;
      }
    }
  }
  return JSON.stringify(
    {
      app: "vortx-web",
      version: 1,
      redactedKeys,
      badgeProfiles: settings && typeof settings === "object" && BADGE_KEYS.some(key => key in settings)
        ? profileStore.backupBadgeLooks() : undefined,
      note: "Keep this file private: add-on URLs can contain your debrid keys. Metadata API keys are redacted; re-add them after restoring.",
      data,
    },
    null,
    2,
  );
}

/** Type-check one backup value before it is written to localStorage (defends against a malformed or
 *  hostile import injecting unexpected shapes). */
function validBackupValue(key: string, val: unknown): boolean {
  switch (key) {
    case "vortx.web.settings.v1":
      return !!val && typeof val === "object" && !Array.isArray(val);
    case "vortx.web.addons.v1":
      // https-only: a hostile backup file can't inject http/javascript:/data: add-on URLs.
      return Array.isArray(val) && val.every((u) => typeof u === "string" && /^https:\/\//i.test(u));
    case "vortx.web.recent.v1":
      return Array.isArray(val) && val.every((s) => typeof s === "string");
    case "vortx.web.library.v1":
    case "vortx.web.cw.v1":
      return Array.isArray(val) && val.every((e) => !!e && typeof e === "object" && !Array.isArray(e));
    case "vortx.web.cw.removed.v1":
      return Array.isArray(val) && val.every((e) => {
        if (!e || typeof e !== "object" || Array.isArray(e)) return false;
        const tombstone = e as Record<string, unknown>;
        return Array.isArray(tombstone.keys) &&
          tombstone.keys.every((key) => typeof key === "string") &&
          typeof tombstone.removedAt === "number" && Number.isFinite(tombstone.removedAt);
      });
    default:
      return false;
  }
}

/** Validate all present slots before writing. If a write fails, undo completed local writes where
 *  the slot still contains the value this import wrote. */
export function importBackup(json: string): boolean {
  const touched: { key: string; previous: string | null; next: string }[] = [];
  try {
    if (json.length > 5_000_000) return false; // 5 MB sanity cap
    const parsed = JSON.parse(json) as { data?: Record<string, unknown>; badgeProfiles?: unknown };
    const data = parsed?.data;
    if (!data || typeof data !== "object" || Array.isArray(data)) return false;
    const keys = BACKUP_KEYS.filter((key) => Object.prototype.hasOwnProperty.call(data, key));
    if (!keys.length || keys.some((key) => !validBackupValue(key, data[key]))) return false;
    if (keys.includes(STORAGE_KEY) && liveLocks().protectedSettings) return false;
    const settings = data["vortx.web.settings.v1"];
    const writes: Record<string, string> = {};
    if (settings && typeof settings === "object") {
      const plan = profileStore.planBadgeRestore(parsed.badgeProfiles);
      Object.assign(settings, plan.active);
      Object.assign(writes, plan.writes);
    }
    for (const key of keys) {
      if (key === RECENT_KEY && recentTarget()?.key !== RECENT_KEY) continue;
      writes[key] = JSON.stringify(data[key]);
    }
    const changes = Object.entries(writes).map(([key, next]) => ({ key, previous: localStorage.getItem(key), next }));
    for (const change of changes) {
      if (change.key === "vortx.web.settings.v1" && settings && typeof settings === "object") {
        keepBrowserPermissions(settings, change.previous);
        change.next = JSON.stringify(settings);
      }
      touched.push(change);
      localStorage.setItem(change.key, change.next);
    }
    return true;
  } catch {
    for (const { key, previous, next } of touched.reverse()) {
      try {
        if (localStorage.getItem(key) !== next) continue;
        if (previous === null) localStorage.removeItem(key);
        else localStorage.setItem(key, previous);
      } catch { /* An unavailable store cannot be repaired from this tab. */ }
    }
    return false;
  }
}
