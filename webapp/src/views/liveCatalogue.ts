import { displayText } from "../lib/displayText";
import { supportsResource, type CatalogRef } from "../lib/addon";
import { addonOrder, affectsAddonOrder } from "../lib/addonOrder";
import { channelsFrom, isLiveType, liveGroupNames, onLiveMemoryPurged } from "../lib/liveGuide";
import { LiveLineup } from "../lib/liveLineup";
import { sourcePreferenceProfile } from "../lib/store";
import type { Addon, MetaItem } from "../lib/types";
import { onSessionAuthority, sessionOwner } from "../lib/vault";

// A label belongs to this response only. Keep provider metadata (including
// Library titles and the keys used by previews) free of private local edits.
const labels = new WeakMap<MetaItem, { name: string; current: () => boolean }>();
export function catalogueName(item: MetaItem): string {
  return catalogueCaption(item, displayText(item.name));
}

export function catalogueCaption(item: MetaItem, provider: string): string {
  const local = labels.get(item);
  return local?.current() ? local.name : provider || "Untitled";
}

// Revoking the grant prevents future projection. A card already painted into
// the DOM must also disappear immediately, even during a slow catalogue reload.
export function watchLiveCatalogue(retire: () => void) {
  const keys = new Set<string>();
  let stop: (() => void) | undefined;
  const changed = ({ key }: StorageEvent) => {
    if (affectsAddonOrder(key) || key === "vortx.session.v1" || (key && keys.has(key))) retire();
  };
  return {
    watch(key: string) {
      keys.add(key);
      if (stop) return;
      const off = onSessionAuthority(retire);
      const forget = onLiveMemoryPurged(retire);
      window.addEventListener("storage", changed);
      window.addEventListener("vortx:profile-changed", retire);
      window.addEventListener("vortx:addons-changed", retire);
      stop = () => {
        off();
        forget();
        window.removeEventListener("storage", changed);
        window.removeEventListener("vortx:profile-changed", retire);
        window.removeEventListener("vortx:addons-changed", retire);
      };
    },
    dispose() { stop?.(); stop = undefined; keys.clear(); },
  };
}

export function liveCatalogue({ addon, def }: CatalogRef, items: MetaItem[], current: () => boolean,
  installed: Addon[] = [addon], monitor?: ReturnType<typeof watchLiveCatalogue>): MetaItem[] {
  const stations = items.filter(item => isLiveType(item.type));
  if (!stations.length) return items;
  const order = addonOrder(installed, "catalog");
  const account = sessionOwner().session?.account.id;
  const profile = order.bound && sourcePreferenceProfile(account);
  const id = addon.manifest.id;
  if (!profile || !order.addons.includes(addon) || typeof id !== "string" || !id.trim() || /[\ud800-\udfff]/u.test(id + addon.transportUrl)) return items;
  const lineup = new LiveLineup(localStorage, { ...profile, account }, addon.transportUrl,
    () => current() && order.current() && addon.manifest.id === id && !!addon.manifest.catalogs?.includes(def), id);
  if (!lineup.readable || !lineup.current()) return items.filter(item => !isLiveType(item.type));
  monitor?.watch(lineup.key);
  if (!lineup.customised) return items;
  const rows = channelsFrom([{ addonBase: addon.transportUrl, groupName: def.name, items: stations }]);
  const draft = lineup.draft(rows);
  draft.applyLabels();
  const visible = new Map(draft.visible().map(row => [JSON.stringify([row.type, row.id]), row.name]));
  const groups = new Set(draft.groups.filter(group => !draft.groupHidden(group)).map(group => group.label));
  const valid = () => lineup.current();
  return items.flatMap(item => {
    if (!isLiveType(item.type)) return [item];
    const name = visible.get(JSON.stringify([item.type, item.id]));
    // A duplicate can have its own withdrawn name or artwork in a hidden group.
    if (name === undefined || !liveGroupNames(item, def.name).some(label => groups.has(label))) return [];
    // Generic posters have no bound station route. Never attach a private alias
    // when another installed metadata provider could answer the same detail link.
    if (name === item.name || !supportsResource(addon, "meta", item.type, item.id) ||
        order.addons.some(peer => peer !== addon && supportsResource(peer, "meta", item.type, item.id))) return [item];
    const copy = { ...item };
    labels.set(copy, { name, current: valid });
    return [copy];
  });
}
