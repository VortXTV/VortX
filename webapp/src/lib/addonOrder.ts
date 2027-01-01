import type { Addon } from "./types";
import { preservesProfileRoster, viewerRefresh } from "./viewerLocal";
import { LIVE_LOCKS_KEY } from "./liveLocks";
import { searchChoices, searchStorageChanged } from "./addonSearch";
import { canonicalJSONHashSync } from "./nativeProfileEvents";
import { sourcePreferenceProfile, installedUrls, hasNativeAccountProjection, captureProgressAdmission } from "./store";
import { profiles, temporaryGuestProfile, activeProfile, hasNativeProfiles, selectedStorageProfile } from "./profiles";
import { canDisplaySavedPosters, captureSessionOwnership, sessionOwner } from "./vault";

export type AddonTask = "catalog" | "search" | "stream";

export function affectsAddonOrder(key: string | null): boolean {
  return !key || key === LIVE_LOCKS_KEY || key.startsWith("vortx.web.activeProfile.v1") || key === "vortx.web.profiles.v1" ||
    key.startsWith("vortx.web.addons.v1");
}

let generation = 0, orderRevision = 0;
const refresh = viewerRefresh(() => generation++, search => enabled(search ? "search" : undefined), () => orderRevision++);
if (typeof window !== "undefined") {
  window.addEventListener?.("vortx:profile-changed", refresh.changed);
  window.addEventListener?.("vortx:addons-changed", refresh.changed);
  window.addEventListener?.("storage", event => {
    if (preservesProfileRoster(event)) return;
    const { key } = event;
    if (affectsAddonOrder(key)) {
      refresh.changed(event);
      searchStorageChanged(null);
    } else searchStorageChanged(key);
  });
}

function enabled(task?: AddonTask): string[] {
  return installedUrls(task === "search" ? task : undefined).map(url => url.trim().replace(/^stremio:\/\//i, "https://"));
}

function retainRoster(urls: string[], retained: (() => boolean) | undefined, task?: AddonTask) {
  const revision = orderRevision;
  return () => {
    const now = enabled(task);
    if (revision === orderRevision && now.length === urls.length && urls.every((url, i) => now[i] === url)) return true;
    // Native projection notifies library observers before the add-on event.
    // A control read in that window may still use its own unchanged members.
    return (!task || task === "stream") && retained?.() === true && urls.every(url => now.includes(url));
  };
}

// Every metadata subscriber shares this generation, even for different providers or titles.
// A visible A → B → A switch must retire the first A before a delayed storage event arrives.
let metadataGrant: { digest: string } | undefined;

/** A read may outlive its page, but never its viewer or installation grant. A viewer without
 *  a verified binding can still use the page's normal admission, without joining other reads. */
export function captureMetadataScope(mounted?: string[]) {
  const { session, mode, revision } = sessionOwner();
  const account = session?.account.id;
  const profile = sourcePreferenceProfile(account);
  const owns = session ? captureSessionOwnership(session) : () => mode === "guest" && canDisplaySavedPosters(revision);
  if (!owns()) { metadataGrant = undefined; return () => false; }
  if (!profile) { metadataGrant = undefined; return undefined; }
  const urls = enabled();
  const retained = refresh.capture(profile, revision, account, urls);
  // Only a mounted episode can narrow the scope to its source and catalogue.
  // A metadata read and an unplayed list still depend on the entire roster.
  const installed = mounted === undefined ? retainRoster(urls, retained) :
    () => {
      const now = enabled();
      return mounted.length > 0 && mounted.every(url => now.includes(url) && retained?.(url) === true);
    };
  const captured = generation;
  const digest = canonicalJSONHashSync(JSON.stringify([mode, revision, account, profile.id, profile.binding,
    profile.owner, profile.nativeScope, captured]), "metadata-grant-v1");
  if (metadataGrant?.digest !== digest) metadataGrant = { digest };
  const grant = metadataGrant;
  let retired = false;
  return (transport?: string) => {
    if (retired || grant !== metadataGrant || (transport !== undefined && (!urls.includes(transport) || (mounted !== undefined && !mounted.includes(transport))))) return false;
    try {
      if (!installed()) { retired = true; return false; }
      const active = sourcePreferenceProfile(account);
      if (active?.id === profile.id && active.binding === profile.binding && active.owner === profile.owner &&
          active.nativeScope === profile.nativeScope &&
          owns() && sessionOwner().revision === revision && generation === captured) return grant === metadataGrant;
    } catch { /* An unreadable grant also retires every subscriber. */ }
    if (grant === metadataGrant) metadataGrant = undefined;
    return false;
  };
}

/** Backup roles are independent of priority. An unavailable or future record leaves
 *  every enabled installation in the ordinary parallel request. */
function streamRoles(key: string, addons: Addon[], identity: (addon: Addon) => string, admitted: () => boolean, editor: number) {
  try {
    const raw = localStorage.getItem(key);
    if (!admitted() || (raw && raw.length > 65536)) return null;
    const value = raw === null ? { needed: 2, ids: [] } : JSON.parse(raw);
    if (![1, 2, 3].includes(value?.needed) || !Array.isArray(value.ids) || Object.keys(value).length !== 2 ||
        !value.ids.every((id: unknown) => typeof id === "string" && /^[a-f0-9]{64}$/.test(id)) ||
        new Set(value.ids).size !== value.ids.length) return null;
    const ids = new Set(value.ids);
    const selected = new Set(ids.size ? addons.filter(addon => ids.has(identity(addon))) : []);
    let retired = false;
    function current(): boolean {
      if (retired) return false;
      try {
        if (localStorage.getItem(key) === raw && admitted()) return true;
      } catch { /* A failed read retires only this optional choice. */ }
      retired = true;
      return false;
    }
    function save(next: Addon[], needed: number): boolean {
      if (!current() || editor !== orderRevision || ![1, 2, 3].includes(needed) || next.some(row => !addons.includes(row))) return false;
      try {
        const text = !next.length && needed === 2 ? null : JSON.stringify({ needed, ids: next.map(identity) });
        if (text === null) localStorage.removeItem(key);
        else if (text.length <= 65536) localStorage.setItem(key, text);
        else return false;
        return localStorage.getItem(key) === text && admitted();
      } catch { return false; }
    }
    return { selected, needed: value.needed as number, current, save };
  } catch { return null; }
}

/** A saved preference can only rearrange supplied, enabled installations. Neither the list nor
 *  an installation's address is written to account settings, profiles or portable backups. */
export function addonOrder(input: Addon[], task: AddonTask, surface?: "discover" | "home" | "title") {
  const denied = { backups: null, search: null, addons: [] as Addon[], custom: false, editable: false, bound: false,
    current: () => false, save: (_next: Addon[] | null) => false };
  try {
    const urls = enabled(task);
    const allowed = new Set(urls);
    // Consume each enabled URL once, keeping the supplied manifest and its original position.
    const addons = input.filter(addon => allowed.delete(addon.transportUrl));
    const { session, mode, revision } = sessionOwner();
    if (mode === "blocked") return denied;
    const owns = session ? captureSessionOwnership(session) : () => mode === "guest" && canDisplaySavedPosters(revision);
    const account = session?.account.id;
    if (!owns()) return denied;
    // Only initialise an empty first visit. A missing selection must never fall back to Owner.
    if (!session && !hasNativeAccountProjection() && localStorage.getItem("vortx.web.profiles.v1") === null &&
        localStorage.getItem("vortx.web.activeProfile.v1") === null) profiles();
    const profile = sourcePreferenceProfile(account);
    const child = !profile && surface === "title" && task === "stream" && !hasNativeAccountProjection()
      ? selectedStorageProfile(false, "playback") : null;
    const childGrant = child?.kids && !child.nativeScope ? captureProgressAdmission(undefined, true) : undefined;
    const retained = profile ? refresh.capture(profile, revision, account, urls, task === "search")
      : child && childGrant?.childPlayback?.() ? refresh.capture(child, revision, account, urls, false, childGrant.childPlayback)
      : undefined;
    const captured = generation;
    const editor = orderRevision;
    const installed = retainRoster(urls, retained, task);
    function guard(matches: () => boolean, present = installed) {
      let retired = false;
      return () => {
        if (retired) return false;
        try {
          retired = !matches() || sessionOwner().revision !== revision || generation !== captured ||
            !owns() || !present();
        } catch { retired = true; }
        return !retired;
      };
    }
    if (!profile) {
      const guest = !session && !hasNativeAccountProjection() && temporaryGuestProfile();
      if (guest) {
        const current = guard(() => !hasNativeAccountProjection() && temporaryGuestProfile() === guest);
        return current() ? { ...denied, addons, current } : denied;
      }
      // Only an explicitly opened title can request streams for a local Kids
      // viewer. Use enabled providers in their original order, with no editor,
      // stored preferences, search, speculative fetch or backup privileges.
      if (child && childGrant) {
        const current = guard(() => {
          const active = selectedStorageProfile(false, "playback");
          return !hasNativeAccountProjection() && childGrant() && !!active?.kids &&
            !active.nativeScope && active.id === child.id;
        });
        return current() ? { ...denied, addons, current } : denied;
      }
      // Home may show enabled posters to the selected local Kids profile. It never
      // borrows an adult's recommendations, progress or saved catalogue order.
      if (surface === "home" && task === "catalog" && !hasNativeAccountProjection()) {
        const selected = selectedStorageProfile();
        if (!selected?.kids || selected.nativeScope) return denied;
        const current = guard(() => {
          const active = selectedStorageProfile();
          return !hasNativeAccountProjection() && !!active?.kids && !active.nativeScope && active.id === selected.id;
        });
        return current() ? { ...denied, addons, current } : denied;
      }
      // Discover also serves ordinary public posters to protected local viewers and an admitted
      // native roster. This exception never admits seeds, search text, streams or saved priorities.
      if (surface !== "discover" || task !== "catalog" || hasNativeAccountProjection()) return denied;
      const native = hasNativeProfiles();
      const viewer = activeProfile();
      const admitted = captureProgressAdmission();
      const current = guard(() => {
        if (hasNativeAccountProjection() || !admitted() || activeProfile() !== viewer) return false;
        if (native) return !!session && hasNativeProfiles() && !!viewer.nativeBinding;
        if (!viewer.kids && !viewer.restricted) return false;
        const roster = JSON.parse(localStorage.getItem("vortx.web.profiles.v1") ?? "null");
        const id = localStorage.getItem("vortx.web.activeProfile.v1") ?? roster?.[0]?.id;
        return Array.isArray(roster) && id === viewer.id && roster.filter(row => row?.id === id).length === 1;
      });
      return current() ? { ...denied, addons, current } : denied;
    }
    const binding = canonicalJSONHashSync([account ?? null, profile.id, profile.binding ?? null], "addon-order-viewer-v1");
    const key = `vortx.web.addon-order.${binding}.${task}`;
    const raw = localStorage.getItem(key);
    const sameOrder = () => {
      const active = sourcePreferenceProfile(account);
      return active?.id === profile.id && active.binding === profile.binding && active.owner === profile.owner &&
        active.nativeScope === profile.nativeScope && localStorage.getItem(key) === raw;
    };
    const admitted = guard(sameOrder);
    // An already matched next episode uses exactly one delivery installation.
    // The same account, order, backup settings and original grant must still own it.
    const backupKey = key + ".backups." + Number(profile.owner);
    const backupValue = task === "stream" ? localStorage.getItem(backupKey) : null;
    const retainStream = (url: string) => guard(sameOrder, () => task === "stream" &&
      urls.includes(url) && enabled(task).includes(url) && retained?.(url) === true &&
      localStorage.getItem(backupKey) === backupValue);
    const search = task === "search" ? searchChoices(
      canonicalJSONHashSync([binding, profile.nativeScope, profile.owner], "addon-search-viewer-v1"), addons, admitted,
    ) : null;
    const current = search?.current ?? admitted;
    if (!current()) return denied;
    const unreadable = { ...denied, addons, bound: true, current, search };
    let custom = false;
    const identity = (addon: Addon) => canonicalJSONHashSync([binding, addon.transportUrl], "addon-order-install-v1");
    if (raw !== null) {
      if (raw.length > 65536) return unreadable;
      let saved: unknown;
      try { saved = JSON.parse(raw); } catch { return unreadable; }
      if (!Array.isArray(saved) || !saved.every(id => typeof id === "string" && /^[a-f0-9]{64}$/.test(id)) ||
          new Set(saved).size !== saved.length) return unreadable;
      const ranks = new Map(saved.map((id, i) => [id, i]));
      const rank = new Map(addons.map(addon => [addon, ranks.get(identity(addon)) ?? saved.length]));
      custom = addons.some(addon => rank.get(addon)! < saved.length);
      addons.sort((a, b) => rank.get(a)! - rank.get(b)!);
    }
    function save(next: Addon[] | null): boolean {
      if (!current() || editor !== orderRevision) return false;
      try {
        const value = next && JSON.stringify(next.map(identity));
        if (value === null) localStorage.removeItem(key);
        else if (value.length <= 65536) localStorage.setItem(key, value);
        else return false;
        return localStorage.getItem(key) === value;
      } catch { return false; }
    }
    const backups = task === "stream" ? streamRoles(backupKey, addons, identity, current, editor) : null;
    // An unavailable optional preference permits the ordinary search. A changed viewer never does.
    if (task === "stream" && !current()) return denied;
    return { addons, custom, editable: true, bound: true, current, save, backups, search, ...(task === "stream" ? { retainStream } : {}) };
  } catch { return denied; }
}
